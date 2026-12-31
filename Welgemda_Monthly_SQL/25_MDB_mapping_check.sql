/* =====================================================================
   WELGEMDA MONTHLY - LGMD MDB MAPPING CHECK (run once, not a deck metric)
   Checks the mdb CTE used by 17-22 against the deck's universe sizes:
     P1 HCOs (incl. MDA) 375, MDA centers 200, P2 288, NAM target HCPs 2,336,
     tiers 1H 422 / 1M 1,878 / 2H 152 / 2M 2,528 / 1L 10,131 / 2L 21,355 / 3 44,454,
     3 regions, 24 territories.
   Also lists the raw d_hco_mstr.prty and d_ztt.team values and how many of the
   Welgemda prescriber NPIs get an HCO / region.
   ===================================================================== */
WITH cal AS (
    SELECT (DATE_TRUNC('month', CURRENT_DATE)::date - 1) AS as_of,   -- last day of the report month (a January run -> 31-Dec-2026);
                                                                    -- hard-code e.g. DATE '2026-12-31' to rerun a month
           DATE '2026-11-23'                          AS launch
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
pres AS (SELECT DISTINCT hcp_npi FROM pop_hcp WHERE hcp_npi IS NOT NULL)
SELECT 'HCOs by priority (P1 incl. MDA)' AS chk, COALESCE(prty, '(blank)') AS val, COUNT(*) AS n,
       CASE prty WHEN 'P1' THEN '375' WHEN 'P2' THEN '288' END AS expected
FROM hco_n GROUP BY prty
UNION ALL
SELECT 'MDA centers', 'mda_cntr_flg = true', SUM(mda), '200' FROM hco_m
UNION ALL
SELECT 'Raw d_hco_mstr.prty', COALESCE(prty_raw, '(blank)'), COUNT(*), NULL FROM hco_m GROUP BY prty_raw
UNION ALL
SELECT 'NAM target HCPs', 'd_hcp_mstr.trgt_flg = true', SUM(nam_target_flg), '2336' FROM hcp_m
UNION ALL
SELECT 'Alt target HCPs', 'd_hcp_mstr.trgt_flg_2 = true',
       COUNT(DISTINCT CASE WHEN trgt_flg_2 IS TRUE THEN npi END), '2336' FROM bbio_us_mlbio_usr_r.d_hcp_mstr
UNION ALL
SELECT 'HCPs by tier', COALESCE(hcp_tier, '(blank)'), COUNT(*),
       CASE hcp_tier WHEN 'Tier 1H' THEN '422' WHEN 'Tier 1M' THEN '1878' WHEN 'Tier 2H' THEN '152'
                     WHEN 'Tier 2M' THEN '2528' WHEN 'Tier 1L' THEN '10131' WHEN 'Tier 2L' THEN '21355'
                     WHEN 'Tier 3' THEN '44454' END
FROM hcp_m GROUP BY hcp_tier
UNION ALL
SELECT 'd_ztt teams (zips)', COALESCE(team, '(blank)'), COUNT(*), NULL FROM bbio_us_mlbio_usr_r.d_ztt GROUP BY team
UNION ALL
SELECT 'Regions', COALESCE(region, '(blank)'), COUNT(DISTINCT territory), '3 regions / 24 territories'
FROM mdb WHERE territory IS NOT NULL GROUP BY region
UNION ALL
SELECT 'Prescriber NPIs', 'total', COUNT(*), NULL FROM pres
UNION ALL
SELECT 'Prescriber NPIs', 'with an MDB HCO', COUNT(m.hco_id), NULL
FROM pres p LEFT JOIN mdb m ON m.npi = p.hcp_npi
UNION ALL
SELECT 'Prescriber NPIs', 'with a region', COUNT(m.region), NULL
FROM pres p LEFT JOIN mdb m ON m.npi = p.hcp_npi
ORDER BY 1, 3 DESC
;
