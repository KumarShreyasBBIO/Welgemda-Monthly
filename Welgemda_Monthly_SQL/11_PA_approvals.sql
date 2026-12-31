/* =====================================================================
   WELGEMDA MONTHLY - PRIOR AUTHORIZATION FUNNEL + APPROVAL RATES
   Deck slides: 3, 8, 27
   Redshift: prod_bbio_0323_zdh_01 . bbio_us_mlbio_usr_r

   Population   = patients whose FIRST referral (f_crx_stat.rfrl_dt) is on/after 23-Nov-2026,
                  enrolled (earliest d_crx_ptnt.enrlt_dt, else first f_crx_stat.stat_dt) by the as-of date
   Months       = calendar months; Nov-26 (launch week, 23-30 Nov) is its own row
   As-of date   = last day of the report month (cal CTE)
   Status lists come from weekly 09_Approval_rates.sql (f_crx_stat.sub_stat_resn); check with 00_Value_check.sql.
     PA approval      PA APPROVED | PATIENT SERVICED BY HOSPITAL PHARMACY | first PAID shipment
     initial denial   PAYER REJECTION | PA DENIED | DENIAL LETTER | INS DEEMED NOT MEDICALLY NECESSARY |
                      PLAN LIMITATIONS EXCEEDED | MD DECLINED PA | MD DECLINED APPEAL | HCP DENIED REFILLS OR NEW RX
     appeal           APPEAL STARTED | APPEAL INITIATION WITH HCP | APPEAL SENT TO HCP | APPEAL APPROVED | APPEAL DENIED
                      (an appeal implies an earlier denial)
     PA submitted     any status mentioning PA as a word, or any of the above  <- CONFIRM the PA-submitted code
   Funnel, cumulative to each month-end (one patient counted once):
     approved_first_submission  PA approval with no denial on/before it
     denied_initially           denial (or appeal) on/before the first PA approval
     initial_decision           approved_first_submission + denied_initially
     appealed / approved_on_appeal / approved_after_denial (appeal or re-submission)
   Rates:
     initial_approval_rate      approved_first_submission / initial_decision           (Tier 2A, monthly)
     appeal_rate_of_denials     appealed / denied_initially                            (quarterly)
     appeal_success_rate        approved_on_appeal / appealed                          (quarterly)
     cumulative_approval_rate   (approved_first_submission + approved_after_denial) / initial_decision  (Tier 1)
                                -> same basis as weekly 09 'Approval %' (approved / decisions)
     *_in_month                 initial decisions made in the month only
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
st AS (                                            -- status rows of population patients, up to as-of
    SELECT f.pat_id, f.stat_dt::date AS stat_dt,
           UPPER(TRIM(f.sub_stat_resn)) AS rsn,
           UPPER(TRIM(f.stat_cd))       AS cd
    FROM bbio_us_mlbio_usr_r.f_crx_stat f
    JOIN pop p ON p.pat_id = f.pat_id
    CROSS JOIN cal c
    WHERE f.stat_dt IS NOT NULL AND f.stat_dt::date <= c.as_of
),
paid AS (                                          -- first PAID shipment = approval evidence
    SELECT sh.pat_id, MIN(sh.ship_dt::date) AS paid_dt
    FROM bbio_us_mlbio_usr_r.f_crx_shipt sh
    JOIN pop p ON p.pat_id = sh.pat_id
    CROSS JOIN cal c
    WHERE REPLACE(UPPER(TRIM(sh.disp_typ)), ' ', '') = 'PAID'
      AND sh.ship_dt::date <= c.as_of
    GROUP BY sh.pat_id
),
ev AS (                                            -- first date of each event per patient
    SELECT s.pat_id,
           MIN(CASE WHEN s.rsn IN ('PA APPROVED',
                                   'PATIENT SERVICED BY HOSPTIAL PHARMACY',
                                   'PATIENT SERVICED BY HOSPITAL PHARMACY') THEN s.stat_dt END)   AS pa_appr_dt,
           MIN(CASE WHEN s.rsn = 'APPEAL APPROVED' THEN s.stat_dt END)                           AS appeal_appr_dt,
           MIN(CASE WHEN s.rsn IN ('PAYER REJECTION', 'PA DENIED', 'DENIAL LETTER',
                                   'INS DEEMED NOT MEDICALLY NECESSARY', 'PLAN LIMITATIONS EXCEEDED',
                                   'MD DECLINED PA', 'MD DECLINED APPEAL',
                                   'HCP DENIED REFILLS OR NEW RX') THEN s.stat_dt END)            AS deny_dt,
           MIN(CASE WHEN s.rsn IN ('APPEAL STARTED', 'APPEAL INITIATION WITH HCP', 'APPEAL SENT TO HCP',
                                   'APPEAL APPROVED', 'APPEAL DENIED') THEN s.stat_dt END)        AS appeal_dt,
           MIN(CASE WHEN s.rsn ~ '(^|[^A-Z])PA([^A-Z]|$)'
                      OR s.cd  ~ '(^|[^A-Z])PA([^A-Z]|$)' THEN s.stat_dt END)                     AS pa_status_dt
    FROM st s
    GROUP BY s.pat_id
),
pt AS (
    SELECT p.pat_id,
           LEAST(e.pa_appr_dt, pd.paid_dt)                                          AS first_appr_dt,
           e.appeal_appr_dt,
           e.appeal_dt,
           LEAST(e.deny_dt, e.appeal_dt)                                            AS denial_dt,
           LEAST(e.pa_status_dt, e.pa_appr_dt, pd.paid_dt, e.deny_dt, e.appeal_dt)  AS pa_dt
    FROM pop p
    LEFT JOIN ev   e  ON e.pat_id  = p.pat_id
    LEFT JOIN paid pd ON pd.pat_id = p.pat_id
),
pt2 AS (
    SELECT t.*,
           CASE WHEN t.first_appr_dt IS NOT NULL
                 AND (t.denial_dt IS NULL OR t.denial_dt > t.first_appr_dt) THEN 1 ELSE 0 END  AS is_appr_first,
           CASE WHEN t.denial_dt IS NOT NULL
                 AND (t.first_appr_dt IS NULL OR t.denial_dt <= t.first_appr_dt) THEN 1 ELSE 0 END AS is_denied,
           LEAST(t.first_appr_dt, t.denial_dt)                                                  AS decision_dt
    FROM pt t
),
agg AS (
    SELECT m.mth, m.mth_end,
           SUM(CASE WHEN x.pa_dt <= m.mth_end THEN 1 ELSE 0 END)                                         AS pa_submitted,
           SUM(CASE WHEN x.is_appr_first = 1 AND x.first_appr_dt <= m.mth_end THEN 1 ELSE 0 END)          AS approved_first_submission,
           SUM(CASE WHEN x.is_denied = 1     AND x.denial_dt     <= m.mth_end THEN 1 ELSE 0 END)          AS denied_initially,
           SUM(CASE WHEN x.is_denied = 1     AND x.appeal_dt     <= m.mth_end THEN 1 ELSE 0 END)          AS appealed,
           SUM(CASE WHEN x.is_denied = 1     AND x.appeal_dt     <= m.mth_end
                     AND (x.appeal_appr_dt <= m.mth_end OR x.first_appr_dt <= m.mth_end) THEN 1 ELSE 0 END) AS approved_on_appeal,
           SUM(CASE WHEN x.is_denied = 1
                     AND (x.appeal_appr_dt <= m.mth_end OR x.first_appr_dt <= m.mth_end) THEN 1 ELSE 0 END) AS approved_after_denial,
           SUM(CASE WHEN x.decision_dt BETWEEN m.mth AND m.mth_end THEN 1 ELSE 0 END)                    AS initial_decisions_in_month,
           SUM(CASE WHEN x.decision_dt BETWEEN m.mth AND m.mth_end AND x.is_appr_first = 1
                    THEN 1 ELSE 0 END)                                                                   AS approved_first_in_month
    FROM months m
    CROSS JOIN pt2 x
    GROUP BY m.mth, m.mth_end
)
SELECT TO_CHAR(mth, 'Mon-YY')                                                                     AS month,
       mth_end                                                                                    AS month_end,
       pa_submitted,
       approved_first_submission + denied_initially                                               AS initial_decision,
       approved_first_submission,
       denied_initially,
       appealed,
       approved_on_appeal,
       approved_after_denial,
       ROUND(1.0 * approved_first_submission / NULLIF(approved_first_submission + denied_initially, 0), 4) AS initial_approval_rate,
       ROUND(1.0 * appealed / NULLIF(denied_initially, 0), 4)                                    AS appeal_rate_of_denials,
       ROUND(1.0 * approved_on_appeal / NULLIF(appealed, 0), 4)                                  AS appeal_success_rate,
       ROUND(1.0 * (approved_first_submission + approved_after_denial)
             / NULLIF(approved_first_submission + denied_initially, 0), 4)                       AS cumulative_approval_rate,
       initial_decisions_in_month,
       approved_first_in_month,
       ROUND(1.0 * approved_first_in_month / NULLIF(initial_decisions_in_month, 0), 4)           AS initial_approval_rate_in_month
FROM agg
ORDER BY mth
;
