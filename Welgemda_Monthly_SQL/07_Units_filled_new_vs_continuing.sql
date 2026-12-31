/* =====================================================================
   WELGEMDA MONTHLY - UNITS FILLED (new vs continuing), TRx, UNITS PER PATIENT
   Deck slides: 7, 13
   Redshift: prod_bbio_0323_zdh_01 . bbio_us_mlbio_usr_r

   Population   = patients whose FIRST referral (f_crx_stat.rfrl_dt) is on/after 23-Nov-2026,
                  enrolled (earliest d_crx_ptnt.enrlt_dt, else first f_crx_stat.stat_dt) by the as-of date
   Months       = calendar months; Nov-26 (launch week, 23-30 Nov) is its own row
   As-of date   = last day of the report month (cal CTE)
   units                 SUM(f_crx_shipt.quant_ship) by ship month, all programs (1 unit = 28-day supply)
   Business rule (slide 13): a patient's FIRST-EVER shipment is 'new'; every later shipment, including a
   second one in the same month, is 'continuing'. Units follow the shipment.
   trx                   number of shipments (fills)
   units_per_patient     units / distinct patients shipped in the month
   units_free_goods      QuickStart + Bridge + PAP units ('XX QuickStart or Bridge' line uses qs + bridge)
   units_ltd             cumulative units (vs 2,776 YE'27 target)
   Source: weekly 04 'units' + daily 'units disp'.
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
ship AS (                                          -- f_crx_shipt: every shipment of a population patient, up to the as-of date
    SELECT sh.pat_id,
           sh.ship_dt::date               AS ship_dt,
           sh.unq_rec_id,
           CASE REPLACE(UPPER(TRIM(sh.disp_typ)), ' ', '')
                WHEN 'PAID'       THEN 'Paid'
                WHEN 'PAP'        THEN 'PAP'
                WHEN 'QUICKSTART' THEN 'QuickStart'
                WHEN 'BRIDGE'     THEN 'Bridge'
                ELSE COALESCE(INITCAP(NULLIF(TRIM(sh.disp_typ), '')), 'Unknown')
           END                      AS channel,
           COALESCE(sh.quant_ship, 0)     AS units,                 -- 1 unit = 28-day supply (forecast basis)
           ROW_NUMBER() OVER (PARTITION BY sh.pat_id
                              ORDER BY sh.ship_dt::date, sh.unq_rec_id) AS seq   -- 1 = patient's first-ever shipment
    FROM bbio_us_mlbio_usr_r.f_crx_shipt sh
    JOIN pop p ON p.pat_id = sh.pat_id
    CROSS JOIN cal c
    WHERE sh.ship_dt IS NOT NULL
      AND sh.ship_dt::date <= c.as_of
),
agg AS (
    SELECT m.mth,
           COALESCE(SUM(s.units), 0)                                                      AS units,
           COALESCE(SUM(CASE WHEN s.seq = 1 THEN s.units END), 0)                         AS units_new_patients,
           COALESCE(SUM(CASE WHEN s.seq > 1 THEN s.units END), 0)                         AS units_continuing_patients,
           COALESCE(SUM(CASE WHEN s.channel IN ('QuickStart', 'Bridge') THEN s.units END), 0) AS units_quickstart_bridge,
           COALESCE(SUM(CASE WHEN s.channel <> 'Paid' THEN s.units END), 0)               AS units_free_goods,
           COUNT(s.pat_id)                                                                AS trx,
           COUNT(DISTINCT s.pat_id)                                                       AS patients_shipped
    FROM months m
    LEFT JOIN ship s ON DATE_TRUNC('month', s.ship_dt)::date = m.mth
    GROUP BY m.mth
)
SELECT TO_CHAR(mth, 'Mon-YY')                                              AS month,
       mth                                                                 AS month_start,
       units,
       units_new_patients,
       units_continuing_patients,
       ROUND(1.0 * units_new_patients / NULLIF(units, 0), 4)               AS pct_units_new,
       units_quickstart_bridge,
       units_free_goods,
       trx,
       patients_shipped,
       ROUND(1.0 * units / NULLIF(patients_shipped, 0), 2)                 AS units_per_patient,
       SUM(units) OVER (ORDER BY mth ROWS UNBOUNDED PRECEDING)             AS units_ltd
FROM agg
ORDER BY mth
;
