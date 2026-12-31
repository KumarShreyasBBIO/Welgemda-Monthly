/* =====================================================================
   WELGEMDA MONTHLY - DAYS ON HAND AT THE SP (estimate)
   Deck slides: 42 (appendix)
   Redshift: prod_bbio_0323_zdh_01 . bbio_us_mlbio_usr_r

   Population   = patients whose FIRST referral (f_crx_stat.rfrl_dt) is on/after 23-Nov-2026,
                  enrolled (earliest d_crx_ptnt.enrlt_dt, else first f_crx_stat.stat_dt) by the as-of date
   Months       = calendar months; Nov-26 (launch week, 23-30 Nov) is its own row
   As-of date   = last day of the report month (cal CTE)
   No SP inventory file is in the schema, so inventory is derived:
     sp_inventory_units   cumulative 3PL units SHIPPED to the SP (paid + free goods) - cumulative SP units
                          dispensed to patients (all programs), at month-end
     avg_daily_dispense   SP units dispensed in the month / days in the month
     days_on_hand         sp_inventory_units / avg_daily_dispense
   Replace with the PANTHERx inventory feed when available.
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
shipt_raw AS (
    SELECT t.*,
           ROW_NUMBER() OVER (PARTITION BY t.ordr_num, t.prod_cd, COALESCE(t.invc_ln_num, t.crx_tpl_shipt_id)
                              ORDER BY t.load_dt DESC) AS rn
    FROM bbio_us_mlbio_usr_r.f_crx_tpl_shipt t
),
tpl AS (                                           -- units shipped to the SP, by ship month
    SELECT GREATEST(DATE_TRUNC('month', COALESCE(r.ship_dt, r.invc_crtd_dt, r.load_dt::date)::date)::date,
                    DATE_TRUNC('month', c.launch)::date) AS mth,      -- pre-launch stocking -> launch month
           SUM(NULLIF(REPLACE(TRIM(r.qty), ',', ''), '')::DECIMAL(18,4))                       AS units_in
    FROM shipt_raw r
    CROSS JOIN cal c
    WHERE r.rn = 1
      AND r.prod_cd IN ('82228-0009-56', '82228-0012-56')
      AND r.ordr_stat = 'SHIPPED'
      AND COALESCE(r.ship_dt, r.invc_crtd_dt, r.load_dt::date)::date <= c.as_of
    GROUP BY 1
),
disp AS (                                          -- units dispensed by the SP, all programs
    SELECT DATE_TRUNC('month', sh.ship_dt::date)::date AS mth,
           SUM(COALESCE(sh.quant_ship, 0))             AS units_out
    FROM bbio_us_mlbio_usr_r.f_crx_shipt sh
    CROSS JOIN cal c
    WHERE sh.ship_dt IS NOT NULL AND sh.ship_dt::date <= c.as_of
    GROUP BY 1
),
agg AS (
    SELECT m.mth, m.mth_end,
           COALESCE(t.units_in, 0)  AS units_in,
           COALESCE(d.units_out, 0) AS units_out,
           SUM(COALESCE(t.units_in, 0) - COALESCE(d.units_out, 0))
               OVER (ORDER BY m.mth ROWS UNBOUNDED PRECEDING) AS sp_inventory_units
    FROM months m
    LEFT JOIN tpl  t ON t.mth = m.mth
    LEFT JOIN disp d ON d.mth = m.mth
)
SELECT TO_CHAR(mth, 'Mon-YY')                                                         AS month,
       mth_end                                                                        AS month_end,
       units_in::int                                                                  AS units_shipped_to_sp,
       units_out                                                                      AS units_dispensed,
       sp_inventory_units,
       ROUND(1.0 * units_out / DATE_PART(day, mth_end), 3)                            AS avg_daily_dispense,
       ROUND(1.0 * sp_inventory_units / NULLIF(1.0 * units_out / DATE_PART(day, mth_end), 0), 1) AS days_on_hand
FROM agg
ORDER BY mth
;
