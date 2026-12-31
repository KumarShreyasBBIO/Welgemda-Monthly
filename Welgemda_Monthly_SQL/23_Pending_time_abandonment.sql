/* =====================================================================
   WELGEMDA MONTHLY - TIME IN PENDING STATUS + NBRx ABANDONMENT RATE
   Deck slides: 41 (appendix)
   Redshift: prod_bbio_0323_zdh_01 . bbio_us_mlbio_usr_r

   Population   = patients whose FIRST referral (f_crx_stat.rfrl_dt) is on/after 23-Nov-2026,
                  enrolled (earliest d_crx_ptnt.enrlt_dt, else first f_crx_stat.stat_dt) by the as-of date
   Months       = calendar months; Nov-26 (launch week, 23-30 Nov) is its own row
   As-of date   = last day of the report month (cal CTE)
   By NPW month (first referral month, as 01_NPW.sql).
     pending end      first shipment (any program), else first CANCEL / ABANDON status (exit), else the
                      as-of date for patients still pending
     avg_days_pending average days from first referral to that end (deck: referral -> first ship or exit)
     still_pending    no shipment and no exit yet; split by the latest status reason
                      (BV / PA / missing info / other - text match, check with 00_Value_check.sql)
     abandoned        no shipment and an exit status (cancelled / abandoned)
     abandonment_rate abandoned / npw  ('% of new-to-brand scripts not dispensed')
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
first_ship AS (
    SELECT sh.pat_id, MIN(sh.ship_dt::date) AS first_ship_dt
    FROM bbio_us_mlbio_usr_r.f_crx_shipt sh
    JOIN pop p ON p.pat_id = sh.pat_id
    CROSS JOIN cal c
    WHERE sh.ship_dt IS NOT NULL AND sh.ship_dt::date <= c.as_of
    GROUP BY sh.pat_id
),
exit_st AS (                                       -- first cancel / abandon status
    SELECT f.pat_id, MIN(f.stat_dt::date) AS exit_dt
    FROM bbio_us_mlbio_usr_r.f_crx_stat f
    JOIN pop p ON p.pat_id = f.pat_id
    CROSS JOIN cal c
    WHERE f.stat_dt IS NOT NULL AND f.stat_dt::date <= c.as_of
      AND (UPPER(f.stat_cd) LIKE '%CANCEL%' OR UPPER(f.stat_cd) LIKE '%ABANDON%'
           OR UPPER(f.sub_stat_resn) LIKE '%CANCEL%' OR UPPER(f.sub_stat_resn) LIKE '%ABANDON%')
    GROUP BY f.pat_id
),
ltst AS (                                          -- latest status reason
    SELECT pat_id, UPPER(COALESCE(sub_stat_resn, '') || ' ' || COALESCE(stat_cd, '')) AS txt
    FROM (
        SELECT f.pat_id, f.sub_stat_resn, f.stat_cd,
               ROW_NUMBER() OVER (PARTITION BY f.pat_id
                                  ORDER BY f.stat_dt DESC NULLS LAST, f.ptnt_stat_rnk DESC NULLS LAST,
                                           f.unq_rec_id DESC) AS rn
        FROM bbio_us_mlbio_usr_r.f_crx_stat f
        CROSS JOIN cal c
        WHERE f.pat_id IS NOT NULL AND f.stat_dt::date <= c.as_of
    ) x
    WHERE rn = 1
),
pts AS (
    SELECT p.pat_id,
           DATE_TRUNC('month', p.first_rfrl_dt)::date AS mth,
           CASE WHEN fs.first_ship_dt IS NOT NULL THEN 'filled'
                WHEN ex.exit_dt IS NOT NULL       THEN 'abandoned'
                ELSE 'pending' END                AS st,
           DATEDIFF(day, p.first_rfrl_dt, COALESCE(fs.first_ship_dt, ex.exit_dt, c.as_of)) AS days_pending,
           CASE WHEN l.txt LIKE '%BENEFIT%' OR l.txt ~ '(^|[^A-Z])BV([^A-Z]|$)'       THEN 'BV'
                WHEN l.txt ~ '(^|[^A-Z])PA([^A-Z]|$)' OR l.txt LIKE '%PRIOR AUTH%'
                  OR l.txt LIKE '%APPEAL%'                                            THEN 'PA'
                WHEN l.txt LIKE '%MISSING%' OR l.txt LIKE '%INCOMPLETE%'              THEN 'Missing info'
                ELSE 'Other' END                  AS pending_reason
    FROM pop p
    CROSS JOIN cal c
    LEFT JOIN first_ship fs ON fs.pat_id = p.pat_id
    LEFT JOIN exit_st    ex ON ex.pat_id = p.pat_id
    LEFT JOIN ltst       l  ON l.pat_id  = p.pat_id
)
SELECT TO_CHAR(m.mth, 'Mon-YY')                                                         AS npw_month,
       m.mth                                                                            AS month_start,
       COUNT(t.pat_id)                                                                  AS npw,
       ROUND(AVG(t.days_pending::decimal(10,2)), 1)                                     AS avg_days_pending,
       ROUND(AVG(CASE WHEN t.st = 'filled' THEN t.days_pending::decimal(10,2) END), 1)  AS avg_days_pending_filled,
       SUM(CASE WHEN t.st = 'pending' THEN 1 ELSE 0 END)                                AS still_pending,
       SUM(CASE WHEN t.st = 'pending' AND t.pending_reason = 'BV'           THEN 1 ELSE 0 END) AS pending_bv,
       SUM(CASE WHEN t.st = 'pending' AND t.pending_reason = 'PA'           THEN 1 ELSE 0 END) AS pending_pa,
       SUM(CASE WHEN t.st = 'pending' AND t.pending_reason = 'Missing info' THEN 1 ELSE 0 END) AS pending_missing_info,
       SUM(CASE WHEN t.st = 'pending' AND t.pending_reason = 'Other'        THEN 1 ELSE 0 END) AS pending_other,
       SUM(CASE WHEN t.st = 'abandoned' THEN 1 ELSE 0 END)                              AS abandoned,
       ROUND(1.0 * SUM(CASE WHEN t.st = 'abandoned' THEN 1 ELSE 0 END) / NULLIF(COUNT(t.pat_id), 0), 4) AS abandonment_rate
FROM months m
LEFT JOIN pts t ON t.mth = m.mth
GROUP BY m.mth
ORDER BY m.mth
;
