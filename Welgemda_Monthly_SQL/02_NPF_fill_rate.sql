/* =====================================================================
   WELGEMDA MONTHLY - NEW PATIENTS FILLED + FILL RATE
   Deck slides: 3, 4, 7, 11
   Redshift: prod_bbio_0323_zdh_01 . bbio_us_mlbio_usr_r

   Population   = patients whose FIRST referral (f_crx_stat.rfrl_dt) is on/after 23-Nov-2026,
                  enrolled (earliest d_crx_ptnt.enrlt_dt, else first f_crx_stat.stat_dt) by the as-of date
   Months       = calendar months; Nov-26 (launch week, 23-30 Nov) is its own row
   As-of date   = last day of the report month (cal CTE)
   npf                  patients whose FIRST-EVER shipment (any program: Paid, QuickStart, Bridge, PAP) is in the month
                        (deck definition; weekly 04 'npf'. Note 01_KPIs 'fill' = first PAID shipment only)
   npw                  as 01_NPW.sql (first referral month)
   fill_rate_in_month   npf / npw of the same month (how the forecast fills: in the month written)
   cohort_filled        of the patients WRITTEN in the month, how many have filled by the as-of date
   cohort_fill_rate     cohort_filled / npw  -> slide 11 'Fill Rate by Enrolled Month' (vs ~81% forecast)
   npf_ltd              cumulative npf (vs 449 YE'27 target)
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
first_ship AS (                                    -- first-ever shipment per population patient, up to as-of
    SELECT sh.pat_id, MIN(sh.ship_dt::date) AS first_ship_dt
    FROM bbio_us_mlbio_usr_r.f_crx_shipt sh
    JOIN pop p ON p.pat_id = sh.pat_id
    CROSS JOIN cal c
    WHERE sh.ship_dt IS NOT NULL AND sh.ship_dt::date <= c.as_of
    GROUP BY sh.pat_id
),
pts AS (
    SELECT p.pat_id,
           DATE_TRUNC('month', p.first_rfrl_dt)::date  AS npw_mth,
           DATE_TRUNC('month', f.first_ship_dt)::date  AS npf_mth
    FROM pop p
    LEFT JOIN first_ship f ON f.pat_id = p.pat_id
),
agg AS (
    SELECT m.mth,
           SUM(CASE WHEN t.npf_mth = m.mth THEN 1 ELSE 0 END)                            AS npf,
           SUM(CASE WHEN t.npw_mth = m.mth THEN 1 ELSE 0 END)                            AS npw,
           SUM(CASE WHEN t.npw_mth = m.mth AND t.npf_mth IS NOT NULL THEN 1 ELSE 0 END)  AS cohort_filled
    FROM months m
    CROSS JOIN pts t
    GROUP BY m.mth
)
SELECT TO_CHAR(mth, 'Mon-YY')                                         AS month,
       mth                                                            AS month_start,
       npf,
       npw,
       ROUND(1.0 * npf / NULLIF(npw, 0), 4)                           AS fill_rate_in_month,
       cohort_filled,
       ROUND(1.0 * cohort_filled / NULLIF(npw, 0), 4)                 AS cohort_fill_rate,
       SUM(npf) OVER (ORDER BY mth ROWS UNBOUNDED PRECEDING)          AS npf_ltd
FROM agg
ORDER BY mth
;
