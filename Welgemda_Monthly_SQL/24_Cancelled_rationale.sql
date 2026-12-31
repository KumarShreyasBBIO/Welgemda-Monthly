/* =====================================================================
   WELGEMDA MONTHLY - CANCELLED / DISCONTINUED PATIENT RATIONALE (top reasons)
   Deck slides: 41 (appendix)
   Redshift: prod_bbio_0323_zdh_01 . bbio_us_mlbio_usr_r

   Population   = patients whose FIRST referral (f_crx_stat.rfrl_dt) is on/after 23-Nov-2026,
                  enrolled (earliest d_crx_ptnt.enrlt_dt, else first f_crx_stat.stat_dt) by the as-of date
   Months       = calendar months; Nov-26 (launch week, 23-30 Nov) is its own row
   As-of date   = last day of the report month (cal CTE)
   Patients who had at least one shipment and then got a CANCEL / DISCONTINUE status ('cancelling refills').
   Reason = f_crx_stat.sub_stat_resn on that first cancel / discontinue status row; month = its status date.
   Top 3 per month on the slide: rank_in_month <= 3.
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
cx AS (                                            -- first cancel / discontinue status after the first shipment
    SELECT pat_id, stat_dt, reason
    FROM (
        SELECT f.pat_id, f.stat_dt::date AS stat_dt,
               COALESCE(INITCAP(NULLIF(TRIM(f.sub_stat_resn), '')), 'Not given') AS reason,
               ROW_NUMBER() OVER (PARTITION BY f.pat_id ORDER BY f.stat_dt, f.unq_rec_id) AS rn
        FROM bbio_us_mlbio_usr_r.f_crx_stat f
        JOIN first_ship s ON s.pat_id = f.pat_id
        CROSS JOIN cal c
        WHERE f.stat_dt::date BETWEEN s.first_ship_dt AND c.as_of
          AND (UPPER(f.stat_cd) LIKE '%CANCEL%' OR UPPER(f.stat_cd) LIKE 'DISCONTINU%'
               OR UPPER(TRIM(f.stat_cd)) = 'DC' OR UPPER(f.sub_stat_resn) LIKE '%DISCONTINU%')
    ) x
    WHERE rn = 1
),
agg AS (
    SELECT DATE_TRUNC('month', stat_dt)::date AS mth, reason, COUNT(*) AS patients
    FROM cx
    GROUP BY 1, 2
)
SELECT TO_CHAR(a.mth, 'Mon-YY')                                                    AS month,
       a.mth                                                                       AS month_start,
       a.reason,
       a.patients,
       ROW_NUMBER() OVER (PARTITION BY a.mth ORDER BY a.patients DESC, a.reason)   AS rank_in_month
FROM agg a
JOIN months m ON m.mth = a.mth
ORDER BY a.mth, rank_in_month
;
