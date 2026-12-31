# Welgemda Monthly Performance Report – metric map and SQL

Redshift `prod_bbio_0323_zdh_01.bbio_us_mlbio_usr_r`. One file per metric, or per 2–3 closely related metrics. Each file runs on its own.

**Common rules (same as the weekly/daily queries)**
- Population: first referral (`f_crx_stat.rfrl_dt`) on/after 23-Nov-2026, enrolled by the as-of date.
- HCP: one per patient, by NPI. Enrolling HCP (`d_crx_ptnt.enroll_hcp_id` → `d_crx_hcp`), else the earliest `f_crx_stat` NPI.
- As-of date: last day of the report month. `cal` defaults to the last day of the previous month, so a January run gives 31-Dec. Hard-code `DATE '2026-12-31'` to rerun a month.
- Months are calendar months. Nov-26 (launch week, 23–30 Nov) is its own row; fold it into Dec-26 if the deck wants launch-to-December.

## Metrics, slide by slide

| Slide | Metric | File |
|---|---|---|
| 3 Exec discussion | Estimated net sales; demand-based sales; SP inventory effect | 14 |
| | New patients written (vs 31) | 01 |
| | New patients filled (vs 25); patients pending PA / BV | 02; 13 (Pending rows) |
| | Paid drug rate (vs 62%); patients started on QuickStart or Bridge | 08; 09 |
| | Cumulative (final) approval rate; initial PA approval rate | 11 |
| | Identified LGMD2I/R9 patients (vs ~800) | not in SP data (Komodo / Gx / field) |
| | Regions meeting NPW goal; HCPs / HCOs prescribing; P1 and MDA accounts | 19; 16; 20 (LGMD MDB) |
| 4 Key metric summary | Net sales, NPW, NPF | 14, 01, 02 |
| | Identified patients; reach to MDA centers | not in SP data (Komodo; Veeva CRM) |
| | P1 HCO prescribing share | 20 (LGMD MDB) |
| 5 Net sales bridge | Forecast → unit demand → paid rate → SP inventory → WAC → GtN | 14 (net, demand, inventory); 07/08 for units / paid rate; WAC and GtN steps are from Finance |
| 6 Net sales overview | Net sales by month, gross sales, net excl. inventory | 14 |
| 7 Tier 1 (1 of 2) | NPW, NPF, total patients on drug, units dispensed (28-day), net sales | 01, 02, 03, 07, 14 |
| | Identified patients, new Dx, genetic testing volume | not in SP data |
| 8 Tier 1 (2 of 2) | Paid drug rate | 08 |
| | Cumulative (final) approval rate | 11 |
| | Adherence (mean PDC) | 06 |
| | Persistence (cumulative discontinuation, launch cohort) | 05 |
| | Total HCPs prescribing; new prescribers | 16 |
| | P1 HCO and MDA HCO prescribing share | 20 (LGMD MDB) |
| 10 NPW | NPW by month; NPW by HCO priority; SP enrollment forms received | 01; 22 (LGMD MDB); 01 (`enrollment_forms`, a proxy) |
| 11 NPF | NPF by month; fill rate (NPF ÷ NPW) | 02 |
| 12 Patients on drug | Patients on drug at month-end; paid drug rate | 03; 08 |
| 13 Units filled | Units to new vs returning patients; TRx; units per patient; QuickStart/Bridge units; units by channel | 07; 08 |
| 14 Units by channel | Paid / Bridge / PAP / QuickStart units; free-goods rate | 08 |
| 16–17 Patient finding | Identified, estimated, at MDA centers, new Dx, genetic testing volume | not in SP data (Komodo, Gx lab) |
| 19 Adherence | Mean PDC; % of patients at PDC ≥85%; days between fills; patients measured | 06 |
| 21 Persistence | % of launch cohort still on therapy, by month since first fill | 05 |
| 22 Discontinuation | Cumulative discontinuation curve; 3/6/12-month milestones | 05 (rows m = 3, 6, 12) |
| | % discontinuation per month; discontinuation counts; discontinuation rate (% of NPF) | 04 |
| 24 Paid rate and programs | Paid drug rate | 08 |
| | QuickStart / Bridge / PAP use and average supply per patient | 09 |
| 25 NPW to outcome | Paid fill / PAP / Approved / Abandoned / Denied / Cancelled / Pending, by NPW month | 13 |
| 26 Time to fill | Average and median days, Rx → first fill; paid vs free-goods first fills | 10 |
| 27 PA approvals | PA funnel; initial approval rate; appeal rate; appeal success; cumulative approval rate | 11 |
| 28 Payer mix | % of paid units by payer channel | 12 |
| | Covered lives with favorable status | not in SP data (MMIT) |
| 30 Regional | Units and NPW by region, vs goal | 19 (LGMD MDB) |
| 31 Top HCPs / accounts | Top 10 prescribers; top 10 accounts (written, filled, pending, on drug) | 17; 18 (LGMD MDB) |
| 32 Breadth | Target HCPs writing (of 2,336); P1 HCOs (of 375); MDA centers (of 200); total and target HCOs; target new prescribers; depth | 20 + 16 (depth) |
| | Total HCPs prescribing; new prescribers | 16 |
| 33 New prescribers | New prescribers by HCP tier; tier penetration table; repeat rate (2+ patients) | 21 (LGMD MDB); 16 |
| 34–35 Field | Calls, reach, % profiled, FRM / PAL, RTEs | not in SP data (Veeva CRM / Analytics) |
| 37, 46 Market insights | Awareness, ATU, pre-launch KPIs | not in SP data (MR reports) |
| 40 Patient finding backup | Dx → therapy time, conversion of coded / Gx-tested patients | not in SP data (Komodo) |
| 41 Access backup | NBRx abandonment rate; time in pending status (split by reason) | 23 |
| | Cancelled patient rationale | 24 |
| 42 Days on hand | SP days on hand at month-end (estimate) | 15 |
| 43 NPF by region | NPF by region | 19 (LGMD MDB) |
| 44–45 | Speaker programs; digital | not in SP data |
| — | Status codes used by the queries | 00 (run once) |
| — | LGMD MDB mapping vs deck universe sizes | 25 (run once) |

## Things to confirm before the first run

1. **LGMD MDB map** (files 17–22): built from:
   - `d_hcp_mstr`: NPI, tier, `trgt_flg` as the NAM target flag, primary HCO and zip.
   - `d_affltn_mstr`: fallback HCP → HCO link, used only when the HCP has no primary HCO.
   - `d_hco_mstr`: account name, `prty`, and `mda_cntr_flg` (MDA centers count as P1).
   - `d_ztt`: zip → territory, with the NAM team preferred.
   - `d_grphy_hrchy`: territory → region, latest alignment cycle.

   Run `25_MDB_mapping_check.sql` to confirm the counts: P1 = 375, MDA = 200, P2 = 288, target HCPs = 2,336, the tier counts, and 3 regions / 24 territories.
2. **Days of supply**: computed as `quant_ship × 28` (files 03–06, 17, 18). Swap in a days-supply column if the feed has one.
3. **Status codes**: DC status (`DC` / `DISCONTINU%`), the PA-submitted code (any status containing the word "PA"), and cancel/abandon text matches. Check them with `00_Value_check.sql`.
4. **60-day rule lag**: a gap discontinuation is only known 60 days later, so the latest two months of files 04–06 restate in later runs.
5. **Persistence cohort**: starts on the launch date, so launch-week starts are kept. Set `cohort_start = DATE '2026-12-01'` in 05 to match the deck's "Dec-26 to Mar-27" exactly.
