/* =====================================================================
   WELGEMDA MONTHLY - NEW PATIENTS WRITTEN TO OUTCOME (+ pending PA / BV count)
   Deck slides: 3, 25
   Redshift: prod_bbio_0323_zdh_01 . bbio_us_mlbio_usr_r

   Population   = patients whose FIRST referral (f_crx_stat.rfrl_dt) is on/after 23-Nov-2026,
                  enrolled (earliest d_crx_ptnt.enrlt_dt, else first f_crx_stat.stat_dt) by the as-of date
   Months       = calendar months; Nov-26 (launch week, 23-30 Nov) is its own row
   As-of date   = last day of the report month (cal CTE)
   One row per NPW month x outcome; NPW month = first referral month (same patients as 01_NPW.sql).
   Outcome as of the as-of date, first match wins (deck order):
     1 Paid Fill   any PAID shipment
     2 PAP         any PAP shipment
     3 Approved    PA / appeal approved, no Paid or PAP shipment yet
     4 Abandoned   latest status / reason mentions ABANDON
     5 Denied      denial (or appeal) status with no later approval
     6 Cancelled   latest status / reason mentions CANCEL
     7 Pending     everything else; split into 'Pending - on QuickStart/Bridge' when the patient has
                   only free-goods shipments
   Exec summary 'patients pending PA or benefits verification' = the two Pending rows of all months.
   Latest status = d_crx_ptnt.ltst_stat, else latest f_crx_stat.stat_cd (daily 'HCP level details' logic).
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
shp AS (
    SELECT sh.pat_id,
           MAX(CASE WHEN REPLACE(UPPER(TRIM(sh.disp_typ)), ' ', '') = 'PAID' THEN 1 ELSE 0 END)  AS has_paid,
           MAX(CASE WHEN REPLACE(UPPER(TRIM(sh.disp_typ)), ' ', '') = 'PAP'  THEN 1 ELSE 0 END)  AS has_pap,
           MAX(CASE WHEN REPLACE(UPPER(TRIM(sh.disp_typ)), ' ', '') IN ('QUICKSTART', 'BRIDGE')
                    THEN 1 ELSE 0 END)                                                           AS has_qs_bridge
    FROM bbio_us_mlbio_usr_r.f_crx_shipt sh
    JOIN pop p ON p.pat_id = sh.pat_id
    CROSS JOIN cal c
    WHERE sh.ship_dt IS NOT NULL AND sh.ship_dt::date <= c.as_of
    GROUP BY sh.pat_id
),
ev AS (
    SELECT f.pat_id,
           MAX(CASE WHEN UPPER(TRIM(f.sub_stat_resn)) IN ('PA APPROVED', 'APPEAL APPROVED',
                        'PATIENT SERVICED BY HOSPTIAL PHARMACY', 'PATIENT SERVICED BY HOSPITAL PHARMACY')
                    THEN f.stat_dt::date END)                                                    AS last_appr_dt,
           MAX(CASE WHEN UPPER(TRIM(f.sub_stat_resn)) IN ('PAYER REJECTION', 'PA DENIED', 'DENIAL LETTER',
                        'INS DEEMED NOT MEDICALLY NECESSARY', 'PLAN LIMITATIONS EXCEEDED', 'APPEAL DENIED',
                        'MD DECLINED PA', 'MD DECLINED APPEAL', 'HCP DENIED REFILLS OR NEW RX')
                    THEN f.stat_dt::date END)                                                    AS last_deny_dt
    FROM bbio_us_mlbio_usr_r.f_crx_stat f
    JOIN pop p ON p.pat_id = f.pat_id
    CROSS JOIN cal c
    WHERE f.stat_dt IS NOT NULL AND f.stat_dt::date <= c.as_of
    GROUP BY f.pat_id
),
stat_ltst AS (                                     -- latest f_crx_stat row: status code + reason
    SELECT pat_id, stat_cd, sub_stat_resn
    FROM (
        SELECT f.pat_id, f.stat_cd, f.sub_stat_resn,
               ROW_NUMBER() OVER (PARTITION BY f.pat_id
                                  ORDER BY f.stat_dt DESC NULLS LAST, f.ptnt_stat_rnk DESC NULLS LAST,
                                           f.unq_rec_id DESC) AS rn
        FROM bbio_us_mlbio_usr_r.f_crx_stat f
        CROSS JOIN cal c
        WHERE f.pat_id IS NOT NULL AND f.stat_dt::date <= c.as_of
    ) x
    WHERE rn = 1
),
ptnt_stat AS (                                     -- d_crx_ptnt latest status (current snapshot)
    SELECT pat_id, ltst_stat
    FROM (
        SELECT crx_ptnt_id AS pat_id, ltst_stat,
               ROW_NUMBER() OVER (PARTITION BY crx_ptnt_id
                                  ORDER BY ltst_ptnt_stat_det_dt DESC NULLS LAST,
                                           dt_prcs_by_crx        DESC NULLS LAST) AS rn
        FROM bbio_us_mlbio_usr_r.d_crx_ptnt
        WHERE crx_ptnt_id IS NOT NULL AND NULLIF(TRIM(ltst_stat), '') IS NOT NULL
    ) x
    WHERE rn = 1
),
outcome AS (
    SELECT p.pat_id,
           DATE_TRUNC('month', p.first_rfrl_dt)::date AS mth,
           CASE
               WHEN s.has_paid = 1                                                       THEN 'Paid Fill'
               WHEN s.has_pap  = 1                                                       THEN 'PAP'
               WHEN e.last_appr_dt IS NOT NULL                                           THEN 'Approved'
               WHEN UPPER(COALESCE(ps.ltst_stat, sl.stat_cd, '') || ' ' || COALESCE(sl.sub_stat_resn, ''))
                    LIKE '%ABANDON%'                                                     THEN 'Abandoned'
               WHEN e.last_deny_dt IS NOT NULL                                           THEN 'Denied'
               WHEN UPPER(COALESCE(ps.ltst_stat, sl.stat_cd, '') || ' ' || COALESCE(sl.sub_stat_resn, ''))
                    LIKE '%CANCEL%'                                                      THEN 'Cancelled'
               WHEN s.has_qs_bridge = 1                                                  THEN 'Pending - on QuickStart/Bridge'
               ELSE 'Pending'
           END AS outcome
    FROM pop p
    LEFT JOIN shp       s  ON s.pat_id  = p.pat_id
    LEFT JOIN ev        e  ON e.pat_id  = p.pat_id
    LEFT JOIN stat_ltst sl ON sl.pat_id = p.pat_id
    LEFT JOIN ptnt_stat ps ON ps.pat_id = p.pat_id
),
outcomes AS (
              SELECT 1 AS sort_ord, 'Paid Fill' AS outcome
    UNION ALL SELECT 2, 'PAP'
    UNION ALL SELECT 3, 'Approved'
    UNION ALL SELECT 4, 'Abandoned'
    UNION ALL SELECT 5, 'Denied'
    UNION ALL SELECT 6, 'Cancelled'
    UNION ALL SELECT 7, 'Pending - on QuickStart/Bridge'
    UNION ALL SELECT 8, 'Pending'
)
SELECT TO_CHAR(m.mth, 'Mon-YY')                                                         AS npw_month,
       m.mth                                                                            AS month_start,
       k.outcome,
       COUNT(o.pat_id)                                                                  AS patients,
       ROUND(1.0 * COUNT(o.pat_id) / NULLIF(SUM(COUNT(o.pat_id)) OVER (PARTITION BY m.mth), 0), 4) AS pct_of_npw
FROM months m
CROSS JOIN outcomes k
LEFT JOIN outcome o ON o.mth = m.mth AND o.outcome = k.outcome
GROUP BY m.mth, k.outcome, k.sort_ord
ORDER BY m.mth, k.sort_ord
;
