/* =====================================================================
   WELGEMDA MONTHLY - TOTAL PATIENTS ON DRUG (END OF MONTH)
   Deck slides: 7, 12
   Redshift: prod_bbio_0323_zdh_01 . bbio_us_mlbio_usr_r

   Population   = patients whose FIRST referral (f_crx_stat.rfrl_dt) is on/after 23-Nov-2026,
                  enrolled (earliest d_crx_ptnt.enrlt_dt, else first f_crx_stat.stat_dt) by the as-of date
   Months       = calendar months; Nov-26 (launch week, 23-30 Nov) is its own row
   As-of date   = last day of the report month (cal CTE)
   On drug at month-end = shipped, not discontinued, and <= 60 days past the last day of supply
     last day of supply   = ship date + days of supply - 1, early refills shift forward (carry-over)
     days of supply       = quant_ship x 28 (1 unit = 28-day supply); swap if the feed has a days-supply column
     discontinued         = > 60 days past last day of supply, or DC status reported after the last
                            shipment and the supply has run out (deck 60-day rule, slide 48)
   Also shown: on time / late fill (1-7 days past) / at risk (8-60 days past) - all three are 'on drug'.
   A patient's state at each month-end uses only shipments and DC statuses up to that month-end.
   ===================================================================== */
WITH cal AS (
    SELECT (DATE_TRUNC('month', CURRENT_DATE)::date - 1) AS as_of,   -- last day of the report month (a January run -> 31-Dec-2026);
                                                                    -- hard-code e.g. DATE '2026-12-31' to rerun a month
           DATE '2026-11-23'                          AS launch,
           28                                         AS days_per_unit,
           60                                         AS dc_gap_days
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
ship_seq AS (                                      -- shipments with units, days of supply, next / previous ship date
    SELECT s.pat_id, s.ship_dt, s.unq_rec_id, s.channel, s.units,
           ROUND(s.units * c.days_per_unit)::int        AS days_sup,   -- swap for a days-supply column if the feed has one
           DATEDIFF(day, DATE '2000-01-01', s.ship_dt)  AS ship_n,
           ROW_NUMBER() OVER (PARTITION BY s.pat_id ORDER BY s.ship_dt, s.unq_rec_id) AS sq,
           LEAD(s.ship_dt) OVER (PARTITION BY s.pat_id ORDER BY s.ship_dt, s.unq_rec_id) AS next_ship_dt,
           LAG(s.ship_dt)  OVER (PARTITION BY s.pat_id ORDER BY s.ship_dt, s.unq_rec_id) AS prev_ship_dt
    FROM ship s
    CROSS JOIN cal c
    WHERE s.units > 0
),
ship_cum AS (
    SELECT q.*,
           SUM(q.days_sup) OVER (PARTITION BY q.pat_id ORDER BY q.sq ROWS UNBOUNDED PRECEDING) AS cum_days
    FROM ship_seq q
),
supply AS (                                        -- last day of supply per shipment; early refills shift forward:
    SELECT u.*,                                    --   end_n = cum_days_n + MAX over k<=n of (ship_k - 1 - cum_days_before_k)
           DATEADD(day,
                   u.cum_days + MAX(u.ship_n - 1 - (u.cum_days - u.days_sup))
                                OVER (PARTITION BY u.pat_id ORDER BY u.sq ROWS UNBOUNDED PRECEDING),
                   DATE '2000-01-01')::date AS supply_end
    FROM ship_cum u
),
dc_events AS (                                     -- SP-reported discontinuation (DC) status rows. Check the codes with 00_Value_check.sql
    SELECT DISTINCT f.pat_id, f.stat_dt::date AS dc_dt
    FROM bbio_us_mlbio_usr_r.f_crx_stat f
    JOIN pop p ON p.pat_id = f.pat_id
    CROSS JOIN cal c
    WHERE f.stat_dt IS NOT NULL
      AND f.stat_dt::date <= c.as_of
      AND (   UPPER(TRIM(f.stat_cd)) IN ('DC', 'DISCONTINUED')
           OR UPPER(TRIM(f.stat_cd))       LIKE 'DISCONTINU%'
           OR UPPER(TRIM(f.sub_stat_resn)) LIKE '%DISCONTINU%')
),
pm AS (                                            -- patient x month-end, shipments up to that month-end
    SELECT m.mth, m.mth_end, s.pat_id,
           MAX(s.supply_end) AS last_supply_end,
           MAX(s.ship_dt)    AS last_ship_dt
    FROM months m
    JOIN supply s ON s.ship_dt <= m.mth_end
    GROUP BY m.mth, m.mth_end, s.pat_id
),
pm_dc AS (                                         -- latest DC status up to each month-end
    SELECT m.mth, d.pat_id, MAX(d.dc_dt) AS dc_dt
    FROM months m
    JOIN dc_events d ON d.dc_dt <= m.mth_end
    GROUP BY m.mth, d.pat_id
),
state AS (
    SELECT pm.mth, pm.pat_id,
           CASE WHEN dc.dc_dt >= pm.last_ship_dt AND pm.last_supply_end <= pm.mth_end   THEN 'disc_dc'
                WHEN DATEDIFF(day, pm.last_supply_end, pm.mth_end) > c.dc_gap_days        THEN 'disc_gap'
                WHEN DATEDIFF(day, pm.last_supply_end, pm.mth_end) <= 0                   THEN 'on_time'
                WHEN DATEDIFF(day, pm.last_supply_end, pm.mth_end) <= 7                   THEN 'late_fill'
                ELSE 'at_risk'
           END AS st
    FROM pm
    CROSS JOIN cal c
    LEFT JOIN pm_dc dc ON dc.mth = pm.mth AND dc.pat_id = pm.pat_id
)
SELECT TO_CHAR(m.mth, 'Mon-YY')                                                        AS month,
       m.mth_end                                                                       AS month_end,
       SUM(CASE WHEN s.st IN ('on_time', 'late_fill', 'at_risk') THEN 1 ELSE 0 END)    AS patients_on_drug,
       SUM(CASE WHEN s.st = 'on_time'   THEN 1 ELSE 0 END)                             AS on_time,
       SUM(CASE WHEN s.st = 'late_fill' THEN 1 ELSE 0 END)                             AS late_fill_1_7_days,
       SUM(CASE WHEN s.st = 'at_risk'   THEN 1 ELSE 0 END)                             AS at_risk_8_60_days,
       SUM(CASE WHEN s.st = 'disc_dc'   THEN 1 ELSE 0 END)                             AS discontinued_dc_status,
       SUM(CASE WHEN s.st = 'disc_gap'  THEN 1 ELSE 0 END)                             AS discontinued_60_day_rule,
       COUNT(s.pat_id)                                                                 AS ever_filled
FROM months m
LEFT JOIN state s ON s.mth = m.mth
GROUP BY m.mth, m.mth_end
ORDER BY m.mth
;
