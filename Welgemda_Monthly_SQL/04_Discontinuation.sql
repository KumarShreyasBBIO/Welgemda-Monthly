/* =====================================================================
   WELGEMDA MONTHLY - DISCONTINUATION COUNTS, % PER MONTH, DISCONTINUATION RATE
   Deck slides: 22
   Redshift: prod_bbio_0323_zdh_01 . bbio_us_mlbio_usr_r

   Population   = patients whose FIRST referral (f_crx_stat.rfrl_dt) is on/after 23-Nov-2026,
                  enrolled (earliest d_crx_ptnt.enrlt_dt, else first f_crx_stat.stat_dt) by the as-of date
   Months       = calendar months; Nov-26 (launch week, 23-30 Nov) is its own row
   As-of date   = last day of the report month (cal CTE)
   Discontinuation date = last day of supply of the final shipment (60-day rule, slide 48):
     no refill within 60 days after the last day of supply, or DC status reported after the last shipment.
     First discontinuation per patient only.
   discontinued_in_month     patients whose discontinuation date falls in the month
   on_therapy_at_start       patients first filled before the month and not discontinued before it
   pct_disc_per_month        discontinued_in_month / on_therapy_at_start   (forecast 1.4% / month, year 1)
   discontinuation_rate      cumulative discontinued / all patients ever filled, at month-end (% of NPF)
   NOTE: the 60-day rule needs 60 days to mature, so the latest two months restate in later runs.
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
last_dc AS (                                       -- latest DC status per patient
    SELECT pat_id, MAX(dc_dt) AS dc_dt FROM dc_events GROUP BY pat_id
),
disc_candidates AS (                               -- 60-DAY RULE: discontinuation date = last day of supply of the final shipment
    SELECT s.pat_id, s.supply_end AS disc_dt, 'Gap > 60 days' AS disc_reason
    FROM supply s CROSS JOIN cal c
    WHERE (s.next_ship_dt IS NULL AND DATEDIFF(day, s.supply_end, c.as_of) > c.dc_gap_days)   -- no refill yet, > 60 days past
       OR DATEDIFF(day, s.supply_end, s.next_ship_dt) > c.dc_gap_days                        -- refill came > 60 days late
    UNION ALL
    SELECT s.pat_id, s.supply_end, 'DC status'                                               -- DC reported after the last shipment
    FROM supply s
    JOIN last_dc d ON d.pat_id = s.pat_id
    CROSS JOIN cal c
    WHERE s.next_ship_dt IS NULL
      AND d.dc_dt >= s.ship_dt
      AND s.supply_end <= c.as_of
),
first_disc AS (                                    -- first discontinuation per patient (later restarts ignored)
    SELECT pat_id, disc_dt, disc_reason
    FROM (SELECT d.*, ROW_NUMBER() OVER (PARTITION BY pat_id ORDER BY disc_dt, disc_reason) AS rn
          FROM disc_candidates d) x
    WHERE rn = 1
),
first_fill AS (                                    -- first shipment per patient
    SELECT pat_id, ship_dt AS first_ship_dt FROM supply WHERE sq = 1
),
pts AS (
    SELECT f.pat_id, f.first_ship_dt, d.disc_dt, d.disc_reason
    FROM first_fill f
    LEFT JOIN first_disc d ON d.pat_id = f.pat_id
),
agg AS (
    SELECT m.mth, m.mth_end,
           SUM(CASE WHEN t.disc_dt BETWEEN m.mth AND m.mth_end THEN 1 ELSE 0 END)              AS discontinued_in_month,
           SUM(CASE WHEN t.disc_dt BETWEEN m.mth AND m.mth_end
                     AND t.disc_reason = 'DC status' THEN 1 ELSE 0 END)                        AS disc_in_month_dc_status,
           SUM(CASE WHEN t.first_ship_dt < m.mth
                     AND (t.disc_dt IS NULL OR t.disc_dt >= m.mth) THEN 1 ELSE 0 END)          AS on_therapy_at_start,
           SUM(CASE WHEN t.disc_dt <= m.mth_end THEN 1 ELSE 0 END)                             AS discontinued_ltd,
           SUM(CASE WHEN t.first_ship_dt <= m.mth_end THEN 1 ELSE 0 END)                       AS ever_filled_ltd
    FROM months m
    CROSS JOIN pts t
    GROUP BY m.mth, m.mth_end
)
SELECT TO_CHAR(mth, 'Mon-YY')                                                AS month,
       mth_end                                                               AS month_end,
       discontinued_in_month,
       disc_in_month_dc_status,
       on_therapy_at_start,
       ROUND(1.0 * discontinued_in_month / NULLIF(on_therapy_at_start, 0), 4)  AS pct_disc_per_month,
       discontinued_ltd,
       ever_filled_ltd,
       ROUND(1.0 * discontinued_ltd / NULLIF(ever_filled_ltd, 0), 4)           AS discontinuation_rate
FROM agg
ORDER BY mth
;
