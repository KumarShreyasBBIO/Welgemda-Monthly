/* =====================================================================
   WELGEMDA MONTHLY - PRESCRIBER & ACCOUNT BREADTH (target HCPs, P1 / MDA HCO share)
   Deck slides: 3, 4, 8, 32
   Redshift: prod_bbio_0323_zdh_01 . bbio_us_mlbio_usr_r

   Population   = patients whose FIRST referral (f_crx_stat.rfrl_dt) is on/after 23-Nov-2026,
                  enrolled (earliest d_crx_ptnt.enrlt_dt, else first f_crx_stat.stat_dt) by the as-of date
   Months       = calendar months; Nov-26 (launch week, 23-30 Nov) is its own row
   As-of date   = last day of the report month (cal CTE)
   Launch to the end of each month. HCP -> HCO / tier / target flag via the LGMD MDB map (mdb CTE).
     target_hcps_writing        NAM target HCPs (nam_target_flg = 1) with >= 1 patient    / 2,336
     target_new_prescribers     NAM target HCPs whose first patient was in the month
     hcos_prescribing           distinct HCOs with >= 1 patient (Total HCOs Prescribing)
     p1_hcos_prescribing        P1 HCOs (incl. MDA) with >= 1 patient                    / 375  (P1 HCO Prescribing Share)
     mda_hcos_prescribing       MDA centers with >= 1 patient                            / 200  (MDA HCO Prescribing Share)
     depth_patients_per_hco     patients / hcos_prescribing
   Universe sizes are in cal (LGMD MDB, Aug 28, 2026).
   ===================================================================== */
WITH cal AS (
    SELECT (DATE_TRUNC('month', CURRENT_DATE)::date - 1) AS as_of,   -- last day of the report month (a January run -> 31-Dec-2026);
                                                                    -- hard-code e.g. DATE '2026-12-31' to rerun a month
           DATE '2026-11-23'                          AS launch,
           2336                                       AS target_hcp_universe,
           375                                        AS p1_hco_universe,
           200                                        AS mda_hco_universe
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
pts AS (
    SELECT ph.pat_id, ph.hcp_npi,
           DATE_TRUNC('month', ph.first_rfrl_dt)::date AS mth,
           d.hco_id, d.hco_priority, d.mda_flg, d.nam_target_flg
    FROM pop_hcp ph
    LEFT JOIN mdb d ON d.npi = ph.hcp_npi
    WHERE ph.hcp_npi IS NOT NULL
),
hcp_first AS (
    SELECT hcp_npi, MAX(nam_target_flg) AS tgt, MIN(mth) AS first_mth FROM pts GROUP BY hcp_npi
),
agg AS (
    SELECT m.mth,
           COUNT(DISTINCT CASE WHEN p.nam_target_flg = 1 THEN p.hcp_npi END)                    AS target_hcps_writing,
           COUNT(DISTINCT p.hco_id)                                                             AS hcos_prescribing,
           COUNT(DISTINCT CASE WHEN UPPER(p.hco_priority) IN ('P1', 'PRIORITY 1') THEN p.hco_id END) AS p1_hcos_prescribing,
           COUNT(DISTINCT CASE WHEN p.mda_flg = 1 THEN p.hco_id END)                            AS mda_hcos_prescribing,
           SUM(CASE WHEN p.hco_id IS NOT NULL THEN 1 ELSE 0 END)                                AS patients_mapped
    FROM months m
    LEFT JOIN pts p ON p.mth <= m.mth
    GROUP BY m.mth
),
tgt_new AS (
    SELECT first_mth AS mth, COUNT(*) AS target_new_prescribers FROM hcp_first WHERE tgt = 1 GROUP BY first_mth
)
SELECT TO_CHAR(a.mth, 'Mon-YY')                                                      AS month,
       a.mth                                                                         AS month_start,
       a.target_hcps_writing,
       ROUND(1.0 * a.target_hcps_writing / c.target_hcp_universe, 4)                  AS target_hcp_prescriber_share,
       COALESCE(t.target_new_prescribers, 0)                                         AS target_new_prescribers,
       a.hcos_prescribing,
       a.p1_hcos_prescribing,
       ROUND(1.0 * a.p1_hcos_prescribing / c.p1_hco_universe, 4)                      AS p1_hco_prescribing_share,
       a.mda_hcos_prescribing,
       ROUND(1.0 * a.mda_hcos_prescribing / c.mda_hco_universe, 4)                    AS mda_hco_prescribing_share,
       ROUND(1.0 * a.patients_mapped / NULLIF(a.hcos_prescribing, 0), 2)             AS depth_patients_per_hco
FROM agg a
CROSS JOIN cal c
LEFT JOIN tgt_new t ON t.mth = a.mth
ORDER BY a.mth
;
