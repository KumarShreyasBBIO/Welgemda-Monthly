/* =====================================================================
   WELGEMDA MONTHLY - NET SALES, GROSS SALES, DEMAND-BASED SALES, SP INVENTORY EFFECT
   Deck slides: 3, 4, 5, 6, 7
   Redshift: prod_bbio_0323_zdh_01 . bbio_us_mlbio_usr_r

   Population   = patients whose FIRST referral (f_crx_stat.rfrl_dt) is on/after 23-Nov-2026,
                  enrolled (earliest d_crx_ptnt.enrlt_dt, else first f_crx_stat.stat_dt) by the as-of date
   Months       = calendar months; Nov-26 (launch week, 23-30 Nov) is its own row
   As-of date   = last day of the report month (cal CTE)
   Logic = weekly 10_Net_sales.sql (3PL f_crx_tpl_shipt, PAID units ordered by the SP x WAC, less GTN),
   rolled to calendar months, with the deck rule 'excludes product shipped on the last day of the period':
   an order line dated on a month's last day counts in the NEXT month (revenue on delivery).
     gross_sales_m          paid 3PL units x WAC, $M
     net_sales_m            gross x (1 - GTN), $M              -> deck 'estimated net sales'
     demand_paid_units      PAID units dispensed by the SP to patients (f_crx_shipt), by ship month
     demand_net_sales_m     demand_paid_units x WAC x (1 - GTN) -> 'demand-based net sales' / 'excl. inventory'
     sp_inventory_effect_m  net_sales_m - demand_net_sales_m
   Not rounded, so months add up. Population filter is NOT applied (3PL data has no patient).
   Note: the first month includes the initial SP stocking order.
   ===================================================================== */
WITH cal AS (
    SELECT (DATE_TRUNC('month', CURRENT_DATE)::date - 1) AS as_of,   -- last day of the report month (a January run -> 31-Dec-2026);
                                                                    -- hard-code e.g. DATE '2026-12-31' to rerun a month
           DATE '2026-11-23'                          AS launch,
           75446.58                                   AS wac_per_unit,
           0.15                                       AS gtn_pct
),
months AS (                                        -- one row per calendar month, launch month .. report month
    SELECT DATEADD(month, k.n, DATE_TRUNC('month', c.launch))::date            AS mth,
           LAST_DAY(DATEADD(month, k.n, DATE_TRUNC('month', c.launch)))::date  AS mth_end
    FROM (SELECT ROW_NUMBER() OVER (ORDER BY pat_id) - 1 AS n
          FROM bbio_us_mlbio_usr_r.f_crx_stat LIMIT 60) k
    CROSS JOIN cal c
    WHERE DATEADD(month, k.n, DATE_TRUNC('month', c.launch)) <= c.as_of
),
shipt_raw AS (                                     -- one row per order line: the latest load wins
    SELECT t.*,
           ROW_NUMBER() OVER (PARTITION BY t.ordr_num, t.prod_cd, COALESCE(t.invc_ln_num, t.crx_tpl_shipt_id)
                              ORDER BY t.load_dt DESC) AS rn
    FROM bbio_us_mlbio_usr_r.f_crx_tpl_shipt t
),
fin AS (
    SELECT COALESCE(r.ship_dt, r.invc_crtd_dt, r.load_dt::date)::date AS rpt_dt,
           r.ordr_stat,
           r.prod_cd,
           CASE WHEN r.ordr_typ_cd = 'FREE' OR r.cust_nm LIKE '% FG' THEN 'FREE_GOODS' ELSE 'PAID' END AS sale_cat,
           NULLIF(REPLACE(TRIM(r.qty), ',', ''), '')::DECIMAL(18,4) AS units
    FROM shipt_raw r
    WHERE r.rn = 1
      AND r.prod_cd IN ('82228-0009-56', '82228-0012-56')             -- 9g, 12g
      AND r.ordr_stat IN ('SHIPPED', 'ON HOLD', 'OPEN')
),
tpl AS (                                           -- last-day-of-month orders roll into the next month
    SELECT GREATEST(DATE_TRUNC('month', DATEADD(day, 1, f.rpt_dt))::date,
                    DATE_TRUNC('month', c.launch)::date) AS mth,      -- pre-launch stocking -> launch month
           SUM(CASE WHEN f.sale_cat = 'PAID' AND f.prod_cd = '82228-0009-56' THEN f.units ELSE 0 END) AS paid_units_9g,
           SUM(CASE WHEN f.sale_cat = 'PAID' AND f.prod_cd = '82228-0012-56' THEN f.units ELSE 0 END) AS paid_units_12g,
           SUM(CASE WHEN f.sale_cat = 'PAID' THEN f.units ELSE 0 END)                                 AS paid_units,
           SUM(CASE WHEN f.sale_cat = 'PAID' AND f.ordr_stat = 'SHIPPED' THEN f.units ELSE 0 END)     AS paid_units_shipped,
           SUM(CASE WHEN f.sale_cat = 'FREE_GOODS' THEN f.units ELSE 0 END)                           AS free_goods_units
    FROM fin f
    CROSS JOIN cal c
    WHERE f.rpt_dt <= c.as_of
    GROUP BY 1
),
demand AS (                                        -- SP PAID dispenses to patients
    SELECT DATE_TRUNC('month', sh.ship_dt::date)::date AS mth,
           SUM(COALESCE(sh.quant_ship, 0))             AS demand_paid_units
    FROM bbio_us_mlbio_usr_r.f_crx_shipt sh
    CROSS JOIN cal c
    WHERE REPLACE(UPPER(TRIM(sh.disp_typ)), ' ', '') = 'PAID'
      AND sh.ship_dt IS NOT NULL
      AND sh.ship_dt::date BETWEEN c.launch AND c.as_of
    GROUP BY 1
)
SELECT TO_CHAR(m.mth, 'Mon-YY')                                                                 AS month,
       m.mth                                                                                    AS month_start,
       COALESCE(t.paid_units_9g, 0)::int                                                        AS paid_units_9g,
       COALESCE(t.paid_units_12g, 0)::int                                                       AS paid_units_12g,
       COALESCE(t.paid_units, 0)::int                                                           AS paid_units_3pl,
       COALESCE(t.paid_units_shipped, 0)::int                                                   AS paid_units_3pl_shipped,
       COALESCE(t.free_goods_units, 0)::int                                                     AS free_goods_units_3pl,
       COALESCE(t.paid_units, 0)::float8 * c.wac_per_unit::float8 / 1000000                     AS gross_sales_m,
       COALESCE(t.paid_units, 0)::float8 * c.wac_per_unit::float8 * (1 - c.gtn_pct)::float8 / 1000000 AS net_sales_m,
       COALESCE(d.demand_paid_units, 0)                                                         AS demand_paid_units,
       COALESCE(d.demand_paid_units, 0)::float8 * c.wac_per_unit::float8 * (1 - c.gtn_pct)::float8 / 1000000 AS demand_net_sales_m,
       (COALESCE(t.paid_units, 0) - COALESCE(d.demand_paid_units, 0))::float8
           * c.wac_per_unit::float8 * (1 - c.gtn_pct)::float8 / 1000000                         AS sp_inventory_effect_m,
       SUM(COALESCE(t.paid_units, 0)::float8) OVER (ORDER BY m.mth ROWS UNBOUNDED PRECEDING)
           * c.wac_per_unit::float8 * (1 - c.gtn_pct)::float8 / 1000000                         AS net_sales_ltd_m
FROM months m
CROSS JOIN cal c
LEFT JOIN tpl    t ON t.mth = m.mth
LEFT JOIN demand d ON d.mth = m.mth
ORDER BY m.mth
;
