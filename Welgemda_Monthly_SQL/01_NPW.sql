/* =====================================================================
   WELGEMDA MONTHLY - NEW PATIENTS WRITTEN + SP ENROLLMENT FORMS
   Deck slides: 3, 4, 7, 10
   Redshift: prod_bbio_0323_zdh_01 . bbio_us_mlbio_usr_r

   Population   = patients whose FIRST referral (f_crx_stat.rfrl_dt) is on/after 23-Nov-2026,
                  enrolled (earliest d_crx_ptnt.enrlt_dt, else first f_crx_stat.stat_dt) by the as-of date
   Months       = calendar months; Nov-26 (launch week, 23-30 Nov) is its own row
   As-of date   = last day of the report month (cal CTE)
   npw                 deck definition: patients dated by their FIRST REFERRAL date (slide 10 note)
   npw_by_enrollment   same patients dated by enrollment date (daily/weekly 'npw' basis), for reconciliation
   enrollment_forms    distinct (patient, referral date) referral records in the month, re-referrals included
                       -> proxy for 'SP enrollment forms received'; confirm with PANTHERx
   npw_ltd             cumulative npw (vs 526 YE'27 target)
   Source: weekly 04_Weekly_trends.sql (npw_by_referral / npw).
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
referrals AS (                                     -- every distinct referral record of a population patient
    SELECT DISTINCT f.pat_id, NULLIF(TRIM(f.rfrl_dt), '')::date AS rfrl_dt
    FROM bbio_us_mlbio_usr_r.f_crx_stat f
    JOIN pop p ON p.pat_id = f.pat_id
    WHERE NULLIF(TRIM(f.rfrl_dt), '') IS NOT NULL
),
ev AS (                                            -- one row per counted event: metric, month
    SELECT 'npw' AS m, DATE_TRUNC('month', first_rfrl_dt)::date AS mth FROM pop
    UNION ALL
    SELECT 'npw_enrl', DATE_TRUNC('month', enrl_dt)::date FROM pop
    UNION ALL
    SELECT 'forms', DATE_TRUNC('month', r.rfrl_dt)::date
    FROM referrals r CROSS JOIN cal c
    WHERE r.rfrl_dt BETWEEN c.launch AND c.as_of
),
agg AS (
    SELECT m.mth,
           SUM(CASE WHEN e.m = 'npw'      THEN 1 ELSE 0 END) AS npw,
           SUM(CASE WHEN e.m = 'npw_enrl' THEN 1 ELSE 0 END) AS npw_by_enrollment,
           SUM(CASE WHEN e.m = 'forms'    THEN 1 ELSE 0 END) AS enrollment_forms
    FROM months m
    LEFT JOIN ev e ON e.mth = m.mth
    GROUP BY m.mth
)
SELECT TO_CHAR(mth, 'Mon-YY')                                       AS month,
       mth                                                          AS month_start,
       npw,
       npw_by_enrollment,
    --    enrollment_forms,
       SUM(npw) OVER (ORDER BY mth ROWS UNBOUNDED PRECEDING)        AS npw_ltd
FROM agg
ORDER BY mth
;
