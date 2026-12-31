/* =====================================================================
   WELGEMDA MONTHLY - PAYER MIX - % OF PAID UNITS BY PAYER CHANNEL
   Deck slides: 28
   Redshift: prod_bbio_0323_zdh_01 . bbio_us_mlbio_usr_r

   Population   = patients whose FIRST referral (f_crx_stat.rfrl_dt) is on/after 23-Nov-2026,
                  enrolled (earliest d_crx_ptnt.enrlt_dt, else first f_crx_stat.stat_dt) by the as-of date
   Months       = calendar months; Nov-26 (launch week, 23-30 Nov) is its own row
   As-of date   = last day of the report month (cal CTE)
   Paid units (disp_typ = PAID) by month and payer channel.
   Payer = the shipment's prim_pyr_typ; if blank or manufacturer assistance, the patient's latest real
           payer on f_crx_stat (as weekly 09). Channel mapping = weekly 09 (Commercial / Medicare /
           Medicaid / Federal / Other / Unknown).
   pct_of_paid_units = share of the month's paid units.
   For the patient-based mix (Enrollments by payer type) keep weekly 05_Payer_mix.sql.
   ===================================================================== */
WITH cal AS (
    SELECT (DATE_TRUNC('month', CURRENT_DATE)::date - 1) AS as_of,   -- last day of the report month (a January run -> 31-Dec-2026);
                                                                    -- hard-code e.g. DATE '2026-12-31' to rerun a month
           DATE '2026-11-23'                          AS launch
),
months AS (                                        -- one row per calendar month, launch month .. report month
    SELECT DATEADD(month, k.n, DATE_TRUNC('month', c.launch))::date            AS mth,
           LAST_DAY(DATEADD(month, k.n, DATE_TRUNC('month', c.launch)))::date  AS mth_end
    FROM (SELECT ROW_NUMBER() OVER (ORDER BY pat_id) - 1 AS n
          FROM bbio_us_mlbio_usr_r.f_crx_stat LIMIT 60) k
    CROSS JOIN cal c
    WHERE DATEADD(month, k.n, DATE_TRUNC('month', c.launch)) <= c.as_of
),
first_rfrl AS (                                    -- f_crx_stat: first referral date per patient
    SELECT pat_id, MIN(NULLIF(TRIM(rfrl_dt), '')::date) AS first_rfrl_dt
    FROM bbio_us_mlbio_usr_r.f_crx_stat
    WHERE pat_id IS NOT NULL
    GROUP BY pat_id
),
enroll AS (                                        -- d_crx_ptnt: earliest enrollment date per patient
    SELECT crx_ptnt_id AS pat_id, MIN(enrlt_dt::date) AS enrl_dt
    FROM bbio_us_mlbio_usr_r.d_crx_ptnt
    WHERE crx_ptnt_id IS NOT NULL AND enrlt_dt IS NOT NULL
    GROUP BY crx_ptnt_id
),
first_stat AS (                                    -- f_crx_stat: first status date (enrollment fallback)
    SELECT pat_id, MIN(stat_dt::date) AS first_stts_dt
    FROM bbio_us_mlbio_usr_r.f_crx_stat
    WHERE pat_id IS NOT NULL AND stat_dt IS NOT NULL
    GROUP BY pat_id
),
pop AS (                                           -- POPULATION: first referral on/after launch, enrolled by the as-of date
    SELECT r.pat_id,
           r.first_rfrl_dt,
           COALESCE(e.enrl_dt, s.first_stts_dt) AS enrl_dt
    FROM first_rfrl r
    CROSS JOIN cal c
    LEFT JOIN enroll     e ON e.pat_id = r.pat_id
    LEFT JOIN first_stat s ON s.pat_id = r.pat_id
    WHERE r.first_rfrl_dt >= c.launch
      AND r.first_rfrl_dt <= c.as_of
      AND COALESCE(e.enrl_dt, s.first_stts_dt) <= c.as_of
),
pyr_stat AS (                                      -- latest real payer per patient on the status feed
    SELECT pat_id, prim_pyr_typ
    FROM (
        SELECT f.pat_id, f.prim_pyr_typ,
               ROW_NUMBER() OVER (PARTITION BY f.pat_id
                                  ORDER BY f.stat_dt DESC NULLS LAST, f.ptnt_stat_rnk ASC NULLS LAST,
                                           f.unq_rec_id DESC) AS rn
        FROM bbio_us_mlbio_usr_r.f_crx_stat f
        CROSS JOIN cal c
        WHERE f.pat_id IS NOT NULL
          AND NULLIF(TRIM(f.prim_pyr_typ), '') IS NOT NULL
          AND UPPER(f.prim_pyr_typ) NOT LIKE '%MANUFACTURER%'
          AND UPPER(f.prim_pyr_typ) NOT LIKE 'MFG%'
          AND f.stat_dt::date <= c.as_of
    ) x
    WHERE rn = 1
),
paid AS (
    SELECT sh.pat_id,
           DATE_TRUNC('month', sh.ship_dt::date)::date AS mth,
           COALESCE(sh.quant_ship, 0)                  AS units,
           COALESCE(CASE WHEN NULLIF(TRIM(sh.prim_pyr_typ), '') IS NOT NULL
                          AND UPPER(sh.prim_pyr_typ) NOT LIKE '%MANUFACTURER%'
                          AND UPPER(sh.prim_pyr_typ) NOT LIKE 'MFG%'
                         THEN sh.prim_pyr_typ END,
                    ps.prim_pyr_typ)                   AS pyr
    FROM bbio_us_mlbio_usr_r.f_crx_shipt sh
    JOIN pop p ON p.pat_id = sh.pat_id
    CROSS JOIN cal c
    LEFT JOIN pyr_stat ps ON ps.pat_id = sh.pat_id
    WHERE REPLACE(UPPER(TRIM(sh.disp_typ)), ' ', '') = 'PAID'
      AND sh.ship_dt IS NOT NULL
      AND sh.ship_dt::date <= c.as_of
),
cat AS (
    SELECT mth, pat_id, units,
           CASE
               WHEN pyr IS NULL                         THEN 'Unknown'
               WHEN UPPER(TRIM(pyr)) LIKE '%MEDICAID%'  THEN 'Medicaid'
               WHEN UPPER(TRIM(pyr)) LIKE '%MEDICARE%'  THEN 'Medicare'
               WHEN UPPER(TRIM(pyr)) = 'COMMERCIAL'     THEN 'Commercial'
               WHEN UPPER(TRIM(pyr)) LIKE '%FEDERAL%'
                 OR UPPER(TRIM(pyr)) IN ('VA', 'TRICARE', 'DOD') THEN 'Federal'
               ELSE 'Other'
           END AS payer_channel
    FROM paid
),
agg AS (
    SELECT mth, payer_channel, SUM(units) AS paid_units, COUNT(DISTINCT pat_id) AS patients
    FROM cat
    GROUP BY mth, payer_channel
)
SELECT TO_CHAR(a.mth, 'Mon-YY')                                                     AS month,
       a.mth                                                                        AS month_start,
       a.payer_channel,
       a.paid_units,
       ROUND(1.0 * a.paid_units / NULLIF(SUM(a.paid_units) OVER (PARTITION BY a.mth), 0), 4) AS pct_of_paid_units,
       a.patients
FROM agg a
JOIN months m ON m.mth = a.mth
ORDER BY a.mth,
         CASE a.payer_channel WHEN 'Commercial' THEN 1 WHEN 'Medicare' THEN 2 WHEN 'Medicaid' THEN 3
                              WHEN 'Federal' THEN 4 WHEN 'Other' THEN 5 ELSE 6 END
;
