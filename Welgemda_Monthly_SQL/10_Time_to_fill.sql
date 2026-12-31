/* =====================================================================
   WELGEMDA MONTHLY - TIME TO FILL (Rx-to-Fill)
   Deck slides: 26
   Redshift: prod_bbio_0323_zdh_01 . bbio_us_mlbio_usr_r

   Population   = patients whose FIRST referral (f_crx_stat.rfrl_dt) is on/after 23-Nov-2026,
                  enrolled (earliest d_crx_ptnt.enrlt_dt, else first f_crx_stat.stat_dt) by the as-of date
   Months       = calendar months; Nov-26 (launch week, 23-30 Nov) is its own row
   As-of date   = last day of the report month (cal CTE)
   Time to fill   = days from Rx (FIRST REFERRAL to PANTHERx) to FIRST shipment (any program),
                    new patients filled in the month (slide 26 definition)
   avg / median   all first fills; avg split by first-shipment type (Paid vs QuickStart / Bridge / PAP)
   avg_days_enrl_to_first_fill   from enrollment date instead (01_KPIs avg_days_to_fill uses enrollment
                                 -> first PAID fill, so it will differ)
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
ff AS (                                            -- one row per new patient filled
    SELECT s.pat_id,
           DATE_TRUNC('month', s.ship_dt)::date        AS mth,
           s.channel,
           DATEDIFF(day, p.first_rfrl_dt, s.ship_dt)   AS days_rx_to_fill,
           DATEDIFF(day, p.enrl_dt, s.ship_dt)         AS days_enrl_to_fill
    FROM ship s
    JOIN pop p ON p.pat_id = s.pat_id
    WHERE s.seq = 1
),
agg AS (                                           -- one MEDIAN only (Redshift: sort-based aggregates must share ORDER BY)
    SELECT mth,
           COUNT(*)                                                                         AS npf,
           AVG(days_rx_to_fill::decimal(10,2))                                              AS avg_days,
           MEDIAN(days_rx_to_fill)                                                          AS median_days,
           AVG(CASE WHEN channel = 'Paid'  THEN days_rx_to_fill::decimal(10,2) END)         AS avg_days_paid_first,
           SUM(CASE WHEN channel = 'Paid'  THEN 1 ELSE 0 END)                               AS n_paid_first,
           AVG(CASE WHEN channel <> 'Paid' THEN days_rx_to_fill::decimal(10,2) END)         AS avg_days_free_first,
           SUM(CASE WHEN channel <> 'Paid' THEN 1 ELSE 0 END)                               AS n_free_first,
           AVG(days_enrl_to_fill::decimal(10,2))                                            AS avg_days_enrl_to_first_fill
    FROM ff
    GROUP BY mth
)
SELECT TO_CHAR(m.mth, 'Mon-YY')                  AS month,
       m.mth                                     AS month_start,
       COALESCE(a.npf, 0)                        AS npf,
       ROUND(a.avg_days, 1)                      AS avg_days,
       a.median_days,
       ROUND(a.avg_days_paid_first, 1)           AS avg_days_paid_first,
       a.n_paid_first,
       ROUND(a.avg_days_free_first, 1)           AS avg_days_quickstart_bridge_pap_first,
       a.n_free_first,
       ROUND(a.avg_days_enrl_to_first_fill, 1)   AS avg_days_enrl_to_first_fill
FROM months m
LEFT JOIN agg a ON a.mth = m.mth
ORDER BY m.mth
;
