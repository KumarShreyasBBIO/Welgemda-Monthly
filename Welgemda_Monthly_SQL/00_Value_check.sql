/* =====================================================================
   WELGEMDA MONTHLY - VALUE CHECK (run once, not a deck metric)
   Lists the distinct codes that the monthly queries match on, so the string lists in
   04/05/06 (DC status), 11 (PA / appeal statuses), 13 (outcomes) and 08 (disp_typ) can be confirmed.
   ===================================================================== */
SELECT 'f_crx_stat.stat_cd'       AS field, UPPER(TRIM(stat_cd))       AS value, COUNT(*) AS n_rows, COUNT(DISTINCT pat_id) AS n_patients
FROM bbio_us_mlbio_usr_r.f_crx_stat GROUP BY 1, 2
UNION ALL
SELECT 'f_crx_stat.sub_stat_resn', UPPER(TRIM(sub_stat_resn)), COUNT(*), COUNT(DISTINCT pat_id)
FROM bbio_us_mlbio_usr_r.f_crx_stat GROUP BY 1, 2
UNION ALL
SELECT 'd_crx_ptnt.ltst_stat',     UPPER(TRIM(ltst_stat)),     COUNT(*), COUNT(DISTINCT crx_ptnt_id)
FROM bbio_us_mlbio_usr_r.d_crx_ptnt GROUP BY 1, 2
UNION ALL
SELECT 'f_crx_shipt.disp_typ',     UPPER(TRIM(disp_typ)),      COUNT(*), COUNT(DISTINCT pat_id)
FROM bbio_us_mlbio_usr_r.f_crx_shipt GROUP BY 1, 2
UNION ALL
SELECT 'f_crx_shipt.prim_pyr_typ', UPPER(TRIM(prim_pyr_typ)),  COUNT(*), COUNT(DISTINCT pat_id)
FROM bbio_us_mlbio_usr_r.f_crx_shipt GROUP BY 1, 2
UNION ALL
SELECT 'f_crx_stat.prim_pyr_typ',  UPPER(TRIM(prim_pyr_typ)),  COUNT(*), COUNT(DISTINCT pat_id)
FROM bbio_us_mlbio_usr_r.f_crx_stat GROUP BY 1, 2
ORDER BY field, n_rows DESC
;
