/* =====================================================================
   WELGEMDA MONTHLY - QUICKSTART / BRIDGE / PAP PROGRAM USE
   Deck slides: 3, 24
   Redshift: prod_bbio_0323_zdh_01 . bbio_us_mlbio_usr_r

   Population   = patients whose FIRST referral (f_crx_stat.rfrl_dt) is on/after 23-Nov-2026,
                  enrolled (earliest d_crx_ptnt.enrlt_dt, else first f_crx_stat.stat_dt) by the as-of date
   Months       = calendar months; Nov-26 (launch week, 23-30 Nov) is its own row
   As-of date   = last day of the report month (cal CTE)
   One row per month x program (Paid, QuickStart, Bridge, PAP).
   new_pts_starting_on_program   new patients filled in the month whose FIRST shipment was this program
   pct_of_npf                    of all new patients filled in the month
                                 (forecast: QuickStart 30%, Bridge 5%, PAP 10% of year-1 new patients)
   patients_using_in_month       distinct patients with >= 1 shipment of this program in the month
   units_in_month                units of this program in the month
   avg_units_per_patient         units_in_month / patients_using_in_month ('avg monthly supply per patient')
   Exec summary 'XX patients started on QuickStart or Bridge' = sum of the QuickStart + Bridge
   new_pts_starting_on_program rows.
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
programs AS (
              SELECT 1 AS sort_ord, 'Paid' AS channel
    UNION ALL SELECT 2, 'QuickStart'
    UNION ALL SELECT 3, 'Bridge'
    UNION ALL SELECT 4, 'PAP'
),
npf AS (                                           -- new patients filled per month (first-ever shipment)
    SELECT DATE_TRUNC('month', ship_dt)::date AS mth, channel, COUNT(*) AS n
    FROM ship WHERE seq = 1
    GROUP BY 1, 2
),
npf_tot AS (
    SELECT mth, SUM(n) AS npf FROM npf GROUP BY mth
),
use_m AS (                                         -- program use in the month
    SELECT DATE_TRUNC('month', ship_dt)::date AS mth, channel,
           COUNT(DISTINCT pat_id) AS pts, SUM(units) AS units
    FROM ship
    GROUP BY 1, 2
)
SELECT TO_CHAR(m.mth, 'Mon-YY')                                       AS month,
       m.mth                                                          AS month_start,
       g.channel                                                      AS program,
       COALESCE(n.n, 0)                                               AS new_pts_starting_on_program,
       COALESCE(t.npf, 0)                                             AS npf,
       ROUND(1.0 * COALESCE(n.n, 0) / NULLIF(t.npf, 0), 4)            AS pct_of_npf,
       COALESCE(u.pts, 0)                                             AS patients_using_in_month,
       COALESCE(u.units, 0)                                           AS units_in_month,
       ROUND(1.0 * u.units / NULLIF(u.pts, 0), 2)                     AS avg_units_per_patient
FROM months m
CROSS JOIN programs g
LEFT JOIN npf     n ON n.mth = m.mth AND n.channel = g.channel
LEFT JOIN npf_tot t ON t.mth = m.mth
LEFT JOIN use_m   u ON u.mth = m.mth AND u.channel = g.channel
ORDER BY m.mth, g.sort_ord
;
