/* =====================================================================
   WELGEMDA MONTHLY - TOTAL HCPs PRESCRIBING, NEW PRESCRIBERS, REPEAT RATE, DEPTH
   Deck slides: 3, 8, 32, 33
   Redshift: prod_bbio_0323_zdh_01 . bbio_us_mlbio_usr_r

   Population   = patients whose FIRST referral (f_crx_stat.rfrl_dt) is on/after 23-Nov-2026,
                  enrolled (earliest d_crx_ptnt.enrlt_dt, else first f_crx_stat.stat_dt) by the as-of date
   Months       = calendar months; Nov-26 (launch week, 23-30 Nov) is its own row
   As-of date   = last day of the report month (cal CTE)
   HCP = ONE HCP per patient by NPI (same rule as weekly 01-04): enrolling HCP's NPI via d_crx_hcp, else
         the NPI on the earliest f_crx_stat row that has one; Unknown HCP patients are left out.
   Patients dated by first referral month (NPW basis), so hcps_prescribing_ltd at the report month
   = 01_KPIs hcp_trialists.
     hcps_prescribing_ltd     distinct NPIs with >= 1 patient written, launch to month-end (Tier 1)
     hcps_writing_in_month    distinct NPIs with a patient written in the month
     new_prescribers          NPIs whose first patient was written in the month (first-time writers)
     repeat_prescribers_ltd   NPIs with >= 2 patients, launch to month-end; repeat_rate = / hcps_prescribing_ltd
     depth_patients_per_hcp   patients with an HCP / hcps_prescribing_ltd (weekly 'avg depth')
     depth_trx_per_hcp        shipments (TRx) of those patients / hcps_prescribing_ltd (deck: avg TRx per writing HCP)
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
pts AS (
    SELECT pat_id, hcp_npi, DATE_TRUNC('month', first_rfrl_dt)::date AS mth
    FROM pop_hcp
    WHERE hcp_npi IS NOT NULL
),
first_mth AS (
    SELECT hcp_npi, MIN(mth) AS first_mth FROM pts GROUP BY hcp_npi
),
trx AS (                                           -- shipments per patient up to each month-end
    SELECT sh.pat_id, sh.ship_dt::date AS ship_dt
    FROM bbio_us_mlbio_usr_r.f_crx_shipt sh
    JOIN pts p ON p.pat_id = sh.pat_id
    CROSS JOIN cal c
    WHERE sh.ship_dt IS NOT NULL AND sh.ship_dt::date <= c.as_of
),
per_hcp_ltd AS (                                   -- month-end x HCP: patients written so far
    SELECT m.mth, p.hcp_npi, COUNT(*) AS n
    FROM months m
    JOIN pts p ON p.mth <= m.mth
    GROUP BY m.mth, p.hcp_npi
),
ltd AS (
    SELECT mth,
           COUNT(*)                                AS hcps_prescribing_ltd,
           SUM(n)                                  AS patients_with_hcp_ltd,
           SUM(CASE WHEN n >= 2 THEN 1 ELSE 0 END) AS repeat_prescribers_ltd
    FROM per_hcp_ltd
    GROUP BY mth
),
in_month AS (
    SELECT m.mth,
           COUNT(DISTINCT p.hcp_npi) AS hcps_writing_in_month
    FROM months m
    JOIN pts p ON p.mth = m.mth
    GROUP BY m.mth
),
new_p AS (
    SELECT first_mth AS mth, COUNT(*) AS new_prescribers FROM first_mth GROUP BY first_mth
),
trx_ltd AS (
    SELECT m.mth, COUNT(*) AS trx_ltd
    FROM months m
    JOIN trx t ON t.ship_dt <= m.mth_end
    GROUP BY m.mth
)
SELECT TO_CHAR(m.mth, 'Mon-YY')                                                        AS month,
       m.mth                                                                           AS month_start,
       COALESCE(l.hcps_prescribing_ltd, 0)                                             AS hcps_prescribing_ltd,
       COALESCE(i.hcps_writing_in_month, 0)                                            AS hcps_writing_in_month,
       COALESCE(n.new_prescribers, 0)                                                  AS new_prescribers,
       COALESCE(l.repeat_prescribers_ltd, 0)                                           AS repeat_prescribers_ltd,
       ROUND(1.0 * l.repeat_prescribers_ltd / NULLIF(l.hcps_prescribing_ltd, 0), 4)    AS repeat_rate,
       ROUND(1.0 * l.patients_with_hcp_ltd  / NULLIF(l.hcps_prescribing_ltd, 0), 2)    AS depth_patients_per_hcp,
       ROUND(1.0 * t.trx_ltd                / NULLIF(l.hcps_prescribing_ltd, 0), 2)    AS depth_trx_per_hcp
FROM months m
LEFT JOIN ltd      l ON l.mth = m.mth
LEFT JOIN in_month i ON i.mth = m.mth
LEFT JOIN new_p    n ON n.mth = m.mth
LEFT JOIN trx_ltd  t ON t.mth = m.mth
ORDER BY m.mth
;
