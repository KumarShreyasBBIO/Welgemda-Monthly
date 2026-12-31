/* =====================================================================
   WELGEMDA MONTHLY - TOP 10 PRESCRIBERS, LAUNCH TO DATE
   Deck slides: 31
   Redshift: prod_bbio_0323_zdh_01 . bbio_us_mlbio_usr_r

   Population   = patients whose FIRST referral (f_crx_stat.rfrl_dt) is on/after 23-Nov-2026,
                  enrolled (earliest d_crx_ptnt.enrlt_dt, else first f_crx_stat.stat_dt) by the as-of date
   Months       = calendar months; Nov-26 (launch week, 23-30 Nov) is its own row
   As-of date   = last day of the report month (cal CTE)
   HCP = one HCP per patient by NPI (weekly 03 rule); name/location as weekly 03_Top_repeat_prescribers.sql;
   PDRP opt-out -> 'PDRP Opt-out'. Not for field distribution.
     written   patients written (population)
     filled    patients with >= 1 shipment (any program)
     pending   written, not shipped, latest status not cancelled / abandoned / denied / discontinued
     on_drug   shipped, not discontinued, <= 60 days past last day of supply at the as-of date (as 03)
   account / mda / priority / area come from the LGMD MDB map (mdb CTE).
   ===================================================================== */
WITH cal AS (
    SELECT (DATE_TRUNC('month', CURRENT_DATE)::date - 1) AS as_of,   -- last day of the report month (a January run -> 31-Dec-2026);
                                                                    -- hard-code e.g. DATE '2026-12-31' to rerun a month
           DATE '2026-11-23'                          AS launch,
           28                                         AS days_per_unit,
           60                                         AS dc_gap_days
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
enrolling_hcp AS (                                 -- HCP rule 1: enroll_hcp_id on the earliest d_crx_ptnt row
    SELECT pat_id, enroll_hcp_id
    FROM (
        SELECT crx_ptnt_id AS pat_id, enroll_hcp_id,
               ROW_NUMBER() OVER (PARTITION BY crx_ptnt_id
                                  ORDER BY enrlt_dt NULLS LAST, enroll_hcp_id NULLS LAST) AS rn
        FROM bbio_us_mlbio_usr_r.d_crx_ptnt
        WHERE crx_ptnt_id IS NOT NULL
    ) x
    WHERE rn = 1
),
crx_hcp AS (                                       -- d_crx_hcp: one NPI + name per CRX HCP id
    SELECT crx_hcp_id,
           MAX(NULLIF(TRIM(hcp_npi::varchar), '')) AS npi,
           MAX(NULLIF(TRIM(COALESCE(hcp_frst_nm, '') || ' ' || COALESCE(hcp_last_nm, '')), '')) AS nm
    FROM bbio_us_mlbio_usr_r.d_crx_hcp
    GROUP BY crx_hcp_id
),
status_hcp AS (                                    -- HCP rule 2: earliest f_crx_stat row that carries an NPI
    SELECT pat_id, npi, nm, city, st
    FROM (
        SELECT pat_id,
               NULLIF(TRIM(phys_npi::varchar), '') AS npi,
               NULLIF(TRIM(COALESCE(phys_frst_nm, '') || ' ' || COALESCE(phys_lst_nm, '')), '') AS nm,
               NULLIF(TRIM(phys_city), '') AS city,
               NULLIF(TRIM(phys_st), '')   AS st,
               ROW_NUMBER() OVER (PARTITION BY pat_id
                                  ORDER BY stat_dt NULLS LAST, rfrl_src, phys_npi::varchar) AS rn
        FROM bbio_us_mlbio_usr_r.f_crx_stat
        WHERE pat_id IS NOT NULL
          AND NULLIF(TRIM(phys_npi::varchar), '') IS NOT NULL
    ) x
    WHERE rn = 1
),
pop_hcp AS (                                       -- population + ONE HCP NPI per patient (NULL = Unknown HCP)
    SELECT p.*,
           COALESCE(ch.npi, sh.npi)                               AS hcp_npi,
           CASE WHEN ch.npi IS NOT NULL THEN ch.nm ELSE sh.nm END AS hcp_nm,
           CASE WHEN ch.npi IS NULL THEN sh.city END              AS stat_city,
           CASE WHEN ch.npi IS NULL THEN sh.st   END              AS stat_st
    FROM pop p
    LEFT JOIN enrolling_hcp h  ON h.pat_id      = p.pat_id
    LEFT JOIN crx_hcp       ch ON ch.crx_hcp_id = h.enroll_hcp_id
    LEFT JOIN status_hcp    sh ON sh.pat_id     = p.pat_id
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
asof_state AS (                                    -- per patient at the as-of date: filled / on drug
    SELECT s.pat_id,
           MAX(s.supply_end) AS last_supply_end,
           MAX(s.ship_dt)    AS last_ship_dt
    FROM supply s
    GROUP BY s.pat_id
),
ltst_status AS (                                   -- latest status text (d_crx_ptnt, else f_crx_stat) for 'pending'
    SELECT p.pat_id,
           UPPER(COALESCE(dp.ltst_stat, '') || ' ' || COALESCE(fs.stat_cd, '') || ' ' || COALESCE(fs.sub_stat_resn, '')) AS txt
    FROM pop p
    LEFT JOIN (SELECT crx_ptnt_id AS pat_id, MAX(NULLIF(TRIM(ltst_stat), '')) AS ltst_stat
               FROM bbio_us_mlbio_usr_r.d_crx_ptnt GROUP BY crx_ptnt_id) dp ON dp.pat_id = p.pat_id
    LEFT JOIN (SELECT pat_id, stat_cd, sub_stat_resn,
                      ROW_NUMBER() OVER (PARTITION BY pat_id ORDER BY stat_dt DESC NULLS LAST,
                                         ptnt_stat_rnk DESC NULLS LAST, unq_rec_id DESC) AS rn
               FROM bbio_us_mlbio_usr_r.f_crx_stat WHERE pat_id IS NOT NULL) fs ON fs.pat_id = p.pat_id AND fs.rn = 1
),
pt_status AS (
    SELECT ph.pat_id, ph.hcp_npi, ph.hcp_nm, ph.stat_city, ph.stat_st,
           CASE WHEN a.pat_id IS NOT NULL THEN 1 ELSE 0 END                              AS filled,
           CASE WHEN a.pat_id IS NULL
                 AND ls.txt NOT LIKE '%CANCEL%' AND ls.txt NOT LIKE '%ABANDON%'
                 AND ls.txt NOT LIKE '%DENI%'   AND ls.txt NOT LIKE '%DISCONTINU%'
                THEN 1 ELSE 0 END                                                        AS pending,
           CASE WHEN a.pat_id IS NOT NULL
                 AND NOT COALESCE(dc.dc_dt >= a.last_ship_dt AND a.last_supply_end <= c.as_of, FALSE)
                 AND DATEDIFF(day, a.last_supply_end, c.as_of) <= c.dc_gap_days
                THEN 1 ELSE 0 END                                                        AS on_drug
    FROM pop_hcp ph
    CROSS JOIN cal c
    LEFT JOIN asof_state  a  ON a.pat_id  = ph.pat_id
    LEFT JOIN ltst_status ls ON ls.pat_id = ph.pat_id
    LEFT JOIN (SELECT pat_id, MAX(dc_dt) AS dc_dt FROM dc_events GROUP BY pat_id) dc ON dc.pat_id = ph.pat_id
),
hcp_master AS (
    SELECT npi::varchar AS npi,
           MAX(prmry_cty) AS cty, MAX(prmry_st) AS st,
           MAX(CASE WHEN pdrp_flg IS TRUE THEN 1 ELSE 0 END) AS pdrp
    FROM bbio_us_mlbio_usr_r.d_hcp_mstr
    WHERE npi IS NOT NULL
    GROUP BY npi::varchar
),
hcp_m AS (                                         -- LGMD MDB, HCP side: d_hcp_mstr, one row per NPI
    SELECT npi::varchar                                                       AS npi,
           MAX(mdm_id)                                                        AS hcp_mdm_id,
           MAX(NULLIF(TRIM(tier), ''))                                        AS hcp_tier,
           MAX(CASE WHEN trgt_flg IS TRUE THEN 1 ELSE 0 END)                  AS nam_target_flg,   -- check = 2,336 (25_MDB_mapping_check)
           MAX(COALESCE(NULLIF(TRIM(prmry_hco_mdm_id), ''),
                        NULLIF(TRIM(vod_prmry_hco_mdm_id), '')))              AS hco_mdm_id,       -- primary HCO
           MAX(LEFT(NULLIF(TRIM(prmry_zip_cd), ''), 5))                       AS zip5
    FROM bbio_us_mlbio_usr_r.d_hcp_mstr
    WHERE NULLIF(TRIM(npi::varchar), '') IS NOT NULL
    GROUP BY npi::varchar
),
hco_m AS (                                         -- LGMD MDB, HCO side: d_hco_mstr (931 accounts)
    SELECT mdm_id,
           MAX(acct_nm)                                                       AS acct_nm,
           MAX(CASE WHEN mda_cntr_flg IS TRUE THEN 1 ELSE 0 END)              AS mda,
           MAX(NULLIF(TRIM(prty), ''))                                        AS prty_raw
    FROM bbio_us_mlbio_usr_r.d_hco_mstr
    WHERE mdm_id IS NOT NULL
    GROUP BY mdm_id
),
hco_n AS (                                         -- priority normalised; MDA centers are P1 (deck: 'All P1 HCOs (incl. MDA)')
    SELECT mdm_id, acct_nm, mda,
           CASE WHEN mda = 1                                   THEN 'P1'
                WHEN prty_raw ~ '(^|[^0-9])1([^0-9]|$)'        THEN 'P1'
                WHEN prty_raw ~ '(^|[^0-9])2([^0-9]|$)'        THEN 'P2'
                WHEN prty_raw ~ '(^|[^0-9])3([^0-9]|$)'        THEN 'P3'
                WHEN UPPER(prty_raw) LIKE '%LONG%'             THEN 'Long Tail'
                ELSE prty_raw
           END AS prty
    FROM hco_m
),
afl AS (                                           -- fallback HCP -> HCO: d_affltn_mstr, parent must be an MDB account
    SELECT chld_mdm_id, prnt_mdm_id
    FROM (
        SELECT a.chld_mdm_id, a.prnt_mdm_id,
               ROW_NUMBER() OVER (PARTITION BY a.chld_mdm_id
                                  ORDER BY CASE WHEN UPPER(a.affltn_typ) LIKE '%PRIM%' THEN 0 ELSE 1 END,
                                           o.mda DESC, a.prnt_mdm_id) AS rn
        FROM bbio_us_mlbio_usr_r.d_affltn_mstr a
        JOIN hco_m o ON o.mdm_id = a.prnt_mdm_id
        WHERE a.chld_mdm_id IS NOT NULL
    ) x
    WHERE rn = 1
),
terr AS (                                          -- zip -> territory (d_ztt); NAM team preferred - check teams in 25_MDB_mapping_check
    SELECT zip, terr_id, territory
    FROM (
        SELECT LEFT(TRIM(zip), 5) AS zip, terr_id, territory,
               ROW_NUMBER() OVER (PARTITION BY LEFT(TRIM(zip), 5)
                                  ORDER BY CASE WHEN UPPER(team) LIKE '%NAM%' THEN 0 ELSE 1 END, terr_id) AS rn
        FROM bbio_us_mlbio_usr_r.d_ztt
        WHERE NULLIF(TRIM(zip), '') IS NOT NULL
    ) x
    WHERE rn = 1
),
grphy AS (                                         -- latest alignment cycle
    SELECT * FROM bbio_us_mlbio_usr_r.d_grphy_hrchy
    WHERE cycl_id = (SELECT MAX(cycl_id) FROM bbio_us_mlbio_usr_r.d_grphy_hrchy)
),
geo AS (                                           -- territory -> region = the level directly above the territory
    SELECT terr_cd, MAX(region) AS region
    FROM (
        SELECT pos_lvl4 AS terr_cd, pos_lvl3_nm AS region FROM grphy WHERE pos_lvl4 IS NOT NULL
        UNION ALL
        SELECT pos_lvl3, pos_lvl2_nm FROM grphy WHERE pos_lvl3 IS NOT NULL
        UNION ALL
        SELECT pos_lvl2, pos_lvl1_nm FROM grphy WHERE pos_lvl2 IS NOT NULL
    ) x
    GROUP BY terr_cd
),
mdb AS (                                           -- one row per NPI: HCO, priority, MDA, region, territory, tier, target
    SELECT h.npi,
           COALESCE(o1.mdm_id, o2.mdm_id)     AS hco_id,
           COALESCE(o1.acct_nm, o2.acct_nm)   AS hco_nm,
           COALESCE(o1.prty, o2.prty)         AS hco_priority,
           COALESCE(o1.mda, o2.mda)           AS mda_flg,
           INITCAP(g.region)                  AS region,
           t.territory,
           h.hcp_tier,
           h.nam_target_flg
    FROM hcp_m h
    LEFT JOIN hco_n o1 ON o1.mdm_id      = h.hco_mdm_id
    LEFT JOIN afl   a  ON a.chld_mdm_id  = h.hcp_mdm_id
    LEFT JOIN hco_n o2 ON o2.mdm_id      = a.prnt_mdm_id
    LEFT JOIN terr  t  ON t.zip          = h.zip5
    LEFT JOIN geo   g  ON g.terr_cd      = t.terr_id
),
per_hcp AS (
    SELECT t.hcp_npi,
           MAX(COALESCE(m.pdrp, 0))                                                      AS pdrp,
           MAX(COALESCE(t.hcp_nm, 'Unknown HCP'))                                        AS hcp_nm,
           MAX(CASE WHEN t.stat_city IS NOT NULL
                    THEN INITCAP(t.stat_city) || COALESCE(', ' || t.stat_st, '')
                    ELSE COALESCE(INITCAP(NULLIF(TRIM(m.cty), '')) || COALESCE(', ' || NULLIF(TRIM(m.st), ''), ''),
                                  'Unknown') END)                                         AS hcp_loc,
           COUNT(*)      AS written,
           SUM(filled)   AS filled,
           SUM(pending)  AS pending,
           SUM(on_drug)  AS on_drug
    FROM pt_status t
    LEFT JOIN hcp_master m ON m.npi = t.hcp_npi
    WHERE t.hcp_npi IS NOT NULL
    GROUP BY t.hcp_npi
),
ranked AS (
    SELECT h.*, ROW_NUMBER() OVER (ORDER BY h.written DESC, h.filled DESC, h.hcp_npi) AS rnk
    FROM per_hcp h
)
SELECT r.rnk                                                                 AS rank,
       CASE WHEN r.pdrp = 1 THEN 'PDRP Opt-out' ELSE r.hcp_nm  END            AS hcp,
       CASE WHEN r.pdrp = 1 THEN 'PDRP Opt-out' ELSE r.hcp_npi END            AS npi,
       CASE WHEN r.pdrp = 1 THEN 'PDRP Opt-out' ELSE r.hcp_loc END            AS location,
       COALESCE(d.hco_nm, 'Unmapped')                                        AS account,
       CASE d.mda_flg WHEN 1 THEN 'Y' WHEN 0 THEN 'N' ELSE '-' END           AS mda,
       r.written, r.filled, r.pending, r.on_drug,
       COALESCE(d.hco_priority, '-')                                         AS priority,
       COALESCE(d.region, '-')                                               AS area
FROM ranked r
LEFT JOIN mdb d ON d.npi = r.hcp_npi
WHERE r.rnk <= 10
ORDER BY r.rnk
;
