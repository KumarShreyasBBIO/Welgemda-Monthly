/* =====================================================================
   WELGEMDA MONTHLY - UNITS BY DISTRIBUTION CHANNEL + PAID DRUG RATE + FREE-GOODS RATE
   Deck slides: 3, 8, 12, 13, 14, 24
   Redshift: prod_bbio_0323_zdh_01 . bbio_us_mlbio_usr_r

   Population   = patients whose FIRST referral (f_crx_stat.rfrl_dt) is on/after 23-Nov-2026,
                  enrolled (earliest d_crx_ptnt.enrlt_dt, else first f_crx_stat.stat_dt) by the as-of date
   Months       = calendar months; Nov-26 (launch week, 23-30 Nov) is its own row
   As-of date   = last day of the report month (cal CTE)
   Channel         = f_crx_shipt.disp_typ (Paid / QuickStart / Bridge / PAP; anything else -> other_units)
   paid_drug_rate  = Paid units / all units shipped   (Dec forecast 62% -> 86% YE'27)
   free_goods_rate = QuickStart + Bridge + PAP units / all units (= 1 - paid_drug_rate when other_units = 0)
   Source: daily 'units disp' channel mapping, by month.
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
           COALESCE(SUM(CASE WHEN s.channel = 'Paid'       THEN s.units END), 0)  AS paid_units,
           COALESCE(SUM(CASE WHEN s.channel = 'QuickStart' THEN s.units END), 0)  AS quickstart_units,
           COALESCE(SUM(CASE WHEN s.channel = 'Bridge'     THEN s.units END), 0)  AS bridge_units,
           COALESCE(SUM(CASE WHEN s.channel = 'PAP'        THEN s.units END), 0)  AS pap_units,
           COALESCE(SUM(CASE WHEN s.channel NOT IN ('Paid', 'QuickStart', 'Bridge', 'PAP')
                             THEN s.units END), 0)                                AS other_units,
           COALESCE(SUM(s.units), 0)                                              AS total_units
    FROM months m
    LEFT JOIN ship s ON DATE_TRUNC('month', s.ship_dt)::date = m.mth
    GROUP BY m.mth
)
SELECT TO_CHAR(mth, 'Mon-YY')                                                              AS month,
       mth                                                                                 AS month_start,
       paid_units, quickstart_units, bridge_units, pap_units, other_units, total_units,
       ROUND(1.0 * paid_units / NULLIF(total_units, 0), 4)                                 AS paid_drug_rate,
       ROUND(1.0 * (quickstart_units + bridge_units + pap_units) / NULLIF(total_units, 0), 4) AS free_goods_rate
FROM agg
ORDER BY mth
;
