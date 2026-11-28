# Project allocation import — expected results

Status of this pass: the feature is not built. These files are fixtures and the expected-results spec only. No application source was changed. No rows were inserted.

Database proved before every read: `current_database()` returned `zoom_accounting_test` on local container `zoom-accounting-postgres` (`127.0.0.1:5432`). The business database was not opened.

Snapshot time: 2026-11-22. Counts below are that moment. Another test can change `zoom_accounting_test` afterwards, so a later run must take its own before-counts with `counts_readonly.sql`.

## Status words the tests must assert

Use these four labels exactly:

- Ready to link
- Needs review
- Already linked
- No match

They are not implemented on the project-allocation path. "Needs review" exists on other screens (company documents, assets, staff, vehicle OCR). It is not a project-allocation status today.

## Baseline: how a manual link appears in Project Summary

Profit is computed in `backend/src/jobs.rs`.

- Revenue is the posted invoice line `sales_invoice_lines.net_amount` (ex VAT), dated by the posted journal `accounting_date`. Issued invoices only (`sales_invoices.state = 'issued'` and `journals.state = 'posted'`). See `ATTRIBUTION` at lines 110–123.
- Cost is the posted bill or expense line. If `recoverable` is true the cost is `net_amount`; otherwise it is `line_total`. See lines 139–157. Every MIT cost line in this company is `recoverable = false`, and net equals gross, so the cost equals the document total.
- Profit (`margin` in the API) is revenue minus cost. Margin percent is `(revenue - cost) * 100 / revenue`, rounded to 2 decimals, or null when revenue is 0. See `job_figures` at lines 1566–1635.
- A line with an active `job_allocations` row uses that percent (`via = allocation`). If the line has no active allocation, the document header `job_id` takes 100 percent (`via = header`). A header share is suppressed once any allocation exists on that line. See lines 193–232.
- Drafts are excluded from actual profit. The profit query never reads a draft invoice, bill, or expense. `job_documents` still lists a draft that has a header job, with null revenue and cost (lines 1747–1760). The invoice panel says a draft is not counted yet (`desktop/lib/project_summary_panel.dart` lines 383–390). The job page says unposted linked documents do not count (`desktop/lib/job_workspace.dart` lines 403–410). The source dialog says "Draft, not counted" (lines 575–578 and 610).

Same figures are shown in two places:

- Invoice screen, `ProjectSummaryPanel` (`desktop/lib/project_summary_panel.dart`). Tiles: Invoiced (`profit.revenue`), Project Costs (`profit.cost`), Profit Before Overhead (`profit.margin`), Margin (`profit.margin_percent`). Loaded by `GET /companies/{company}/invoices/{invoice}/project-summary` (`invoice_project_summary`, `jobs.rs` lines 2381–2493).
- Project page, Overview (`desktop/lib/job_workspace.dart` lines 476–499). Labels: Revenue, Cost, Job profit, Margin. Loaded by `GET /companies/{company}/jobs/{job}`.

Opening a source row uses `document_id` from the line or document payload (`openJobSource`, `job_workspace.dart` lines 43–63). Customer invoices open `invoices` with that id. Supplier bills open `bills` with that id. Expenses open the expenses list and do not pass the id. The lines API still returns the original `document_id`. Assert the id from the API. Do not treat the expense screen's failure to open that id as a different document.

A manual invoice link and a manual expense link in this company:

| What | Document id | Number | How it is linked | Amount in the project |
| --- | --- | --- | --- | --- |
| Issued invoice, no header job | `1098f98e-af0d-4bf0-b139-8b8dbc552add` | `ZGC-EVN-INV-2026-000002` | `job_allocations` `c27b133f-2a43-4bcf-ab95-b5abc96f4efb`, `invoice_line` `1d5d2ba0-0d64-4872-b760-e590958215c3`, 100 percent, origin `manual` | Revenue 1500.000. UI "How" column: Shared 100% (`job_workspace.dart` lines 654–657). |
| Posted expense, no header job, blank payee and customer | `a7b5cc18-3024-4886-97d0-1c05f8c8c06e` | `ZGC-EVN-EXP-2026-000001` | `job_allocations` `2cf27a5b-349f-4282-89ac-4f40668fa467`, `expense_line` `f834a662-da8b-47d6-8362-bf962148dfa8`, 100 percent, origin `manual` | Cost 200.000. Related-documents party is blank because `organization_id` is null. |

Header links (no `job_allocations` row; UI "How" is Whole document):

| Document | Id | Number | Party | Amount |
| --- | --- | --- | --- | --- |
| Issued invoice | `93251858-f044-435b-88e9-896708de0146` | `ZGC-EVN-INV-2026-000001` | Customer MIT | Revenue 1500.000 |
| Posted photography bill | `fbda5205-808b-4599-80f1-f216ad7bf6e7` | `ZGC-EVN-BIL-2026-000001` | Payee Lens Studio, customer MIT | Cost 300.000 |
| Posted advertising bill | `9ae03b59-b307-4141-999a-339358ee0767` | `ZGC-EVN-BIL-2026-000002` | Payee AdWorks Media, customer MIT | Cost 500.000 |
| Posted photography check bill | `e4e07810-5f13-4096-9ecc-3b82367980fc` | `ZGC-EVN-BIL-2026-000004` | Payee Lens Studio, customer MIT | Cost 80.000 |
| Posted venue expense | `7e9583b2-8b08-4615-8241-74ce93fa33ac` | `ZGC-EVN-EXP-2026-000002` | Payee Gulf Venue Hire, customer MIT | Cost 150.000 |

Computed MIT-001 actual profit from those posted lines, not from the UI: revenue 3000.000, cost 1230.000, profit 1770.000, margin 59.00%. The extra 80.000 and 150.000 are why this is not 1000.000 / 2000.000 / 66.67%.

Drafts that must stay out of that profit:

- Bill `14828e97-f3cf-4067-aa11-2ba08b66f9e7`, supplier number `LS-DRAFT-PROOF`, Lens Studio, customer MIT, header job MIT-001, total 50.000, no journal.
- Expense `b56635d9-4f21-4b3e-907f-f1ea2e75a56d`, Gulf Venue Hire, customer MIT, header job MIT-002, total 40.000, no journal.

The service that confirmation must call, and must not replace, is the existing allocation writer:

- Whole posted document: `POST /companies/{company}/jobs/{job}/documents/link` (`link_document`, `jobs.rs` lines 2218–2376). It inserts 100 percent rows through `allocate_whole_document` (lines 2180–2211) and does not change the posted document or its journal. A repeat for the same job returns `changed: false`.
- A percent of one line: `POST /companies/{company}/jobs/{job}/allocations` (`add_allocation`, lines 2663–2725). Stored column is `job_allocations.percent`, not an amount. Money is `round(line * percent / 100, 3)`.
- A repeat of the same active line and job hits unique index `job_allocations_active_key` (`backend/migrations/0039_jobs_notes_activities.sql` lines 169–171). Shares of one line cannot exceed 100 percent (trigger at lines 179–198). Writers take `pg_advisory_xact_lock` on the document first (`lock_source`, `jobs.rs` lines 1885–1899).

`link_document` does not create invoices, bills, expenses, parties, or journals.

## MIT records that exist

Company `Zoom Project Summary Test`, id `263d069f-ae65-4186-83b4-c64db9be9239`. Currency in `accounting_settings.currency_code` is BHD. No `document_currencies` rows. Vertical `EVN` / Zoom Events, id `8274f398-321f-4337-8e15-6853c1ddb838`. A second vertical `LOG` / Zoom Logistics exists on the same company.

Customer MIT, id `2510f99b-d015-442d-b063-3ff7568d7716`, customer true, supplier false.

Projects, all with that customer:

| Code | Name | Job id | Stage |
| --- | --- | --- | --- |
| MIT-001 | MIT Event | `db8b441a-09b8-4e39-ae0d-2e047a9bcdcc` | in_progress |
| MIT-002 | MIT Gala Dinner | `5114d7ff-ea30-454b-945f-598e70039333` | in_progress |
| MIT-003 | MIT Product Launch | `9a75181c-4908-47cf-b6ba-31123a859856` | planned |

The four amounts are already posted. They are not one invoice plus three costs in the shape the feature brief names, and they are already attributed to MIT-001. They were not created in this pass.

| Brief | What is actually posted | Id | State | Payee | Customer | Reference | Amount |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Sales invoice 3000.000 | Two issued invoices of 1500.000. Together 3000.000. | `93251858-f044-435b-88e9-896708de0146` and `1098f98e-af0d-4bf0-b139-8b8dbc552add` | issued, journals posted | — | MIT | `mit-invoice-one`, `mit-invoice-two`. Internal `ZGC-EVN-INV-2026-000001` and `ZGC-EVN-INV-2026-000002` | 1500.000 each |
| Photography 300.000 paid to Lens Studio, customer MIT | Posted supplier bill, not an expense. Settled by supplier payment `MIT-PHOTO-PAY` for 300.000, payment id `465aedc7-2f3d-4ca8-8501-82eb91bc1f2d`. | `fbda5205-808b-4599-80f1-f216ad7bf6e7` | posted | Lens Studio `464809ee-99b1-4079-9aec-70733a50defe` | MIT | Supplier document `LENS-4471`. Internal `ZGC-EVN-BIL-2026-000001` | 300.000 |
| Souvenirs 200.000 | Posted paid direct expense. Description `MIT souvenirs`. Line `Souvenirs for MIT guests`. | `a7b5cc18-3024-4886-97d0-1c05f8c8c06e` | posted, settlement `paid` | blank | blank | reference blank. Internal `ZGC-EVN-EXP-2026-000001` | 200.000 |
| Advertising bill 500.000 | Posted supplier bill. | `9ae03b59-b307-4141-999a-339358ee0767` | posted | AdWorks Media | MIT | Supplier document `ADW-2026-118`. Internal `ZGC-EVN-BIL-2026-000002` | 500.000 |

There is no single 3000.000 invoice. Do not create one on this project: it would add a new invoice and a new journal.

The 3000 / 1000 / 2000 / 66.67 figure is the assertion in `backend/tests/jobs.rs` `invoice_project_summary_matches_the_job_and_the_ledger` (around lines 2617–2633) for a disposable company named `Test Jobs Project Summary`. That test builds two 1500 invoices, a 300 bill, a 500 bill, a 200 expense, and a 999 draft that is excluded. Its supplier is "Jobs Supplier", not Lens Studio. Running it deletes companies whose names start with `Test Jobs `. It does not delete `Zoom Project Summary Test`. It writes to `zoom_accounting_test`. Do not run it against `zoom_accounting`.

If a later test needs a clean 66.67 percent project, create a new company with the existing helpers in that test (`setup_books`, `draft_invoice`, `issue_lines`, `purchase`, `classify`, `issue_draft`, `link_whole`). Post with the existing issue/post routes. Link with `documents/link` or `allocations`. Do not insert journals by hand. Leave `Zoom Project Summary Test` unchanged.

On the current MIT Event, a successful import that only confirms the four amounts already attributed must leave profit at 1770.000 and margin at 59.00%. It must not move profit to 2000.000 unless the 80.000 and 150.000 header links are released first through `POST /companies/{company}/job-allocations/{id}/release` or by clearing the header on a draft before post. Those two extra documents have header jobs and no allocation ids, so release-by-allocation does not remove them. Do not invent a new way to clear a posted header job.

After any confirm, opening the source from Project Summary must show the same document ids as the table above.

## Counts at this snapshot

Company `Zoom Project Summary Test`:

| Table | Rows |
| --- | --- |
| sales_invoices | 2 |
| supplier_bills | 5 (4 posted, 1 draft) |
| direct_expenses | 4 (3 posted, 1 draft) |
| organizations (parties) | 4: MIT, Lens Studio, AdWorks Media, Gulf Venue Hire |
| journals | 11 |
| job_allocations, active | 4 |
| active allocations on MIT-001 | 2 (invoice two and the souvenirs expense) |
| active allocations on MIT-002 | 1 (60 percent of `GVH-0912`) |
| active allocations on MIT-003 | 1 (40 percent of `GVH-0912`) |

Whole test database, not a pass/fail baseline for this company: invoices 24, bills 20, expenses 10, parties 43, journals 112, job allocations 5, companies 38.

Header-linked documents do not add a `job_allocations` row. A later delta must count both `job_allocations` and header `job_id` values.

## Expected match status and database delta

Delta means new rows in `sales_invoices`, `supplier_bills`, `direct_expenses`, `organizations`, and `journals`, plus active `job_allocations` for MIT-001, MIT-002, and MIT-003. Every case expects zero new invoices, bills, expenses, parties, and journals.

| Case | File | Expected status | Allocation and profit delta |
| --- | --- | --- | --- |
| A | `A_happy_path.csv` | Already linked for all five rows. The two invoices, the 300 bill, the 200 expense, and the 500 bill are already fully attributed to MIT-001. | Active allocations stay 2 on MIT-001. Profit stays 1770.000. Not Ready to link. Confirming must not add rows. |
| B | `B_partial_allocation.csv` | Needs review. Show the 500.000 AdWorks bill beside a proposed 200.000 share (40 percent). Do not allocate 500.000. | No insert. A 40 percent `add_allocation` on this header-linked line would suppress the header 100 percent and cut MIT-001 cost by 300.000. That must not happen from import. |
| C | `C_date_amount_only.csv` | Needs review even when only one posted candidate exists. Show document number, date, payee, and amount. Two candidates must not be auto-picked. If neither 75.000 expense has been posted yet, the status is No match until they exist. | No auto insert. After an explicit confirm of one chosen document, one new active allocation and that document's cost only. |
| D | `D_repeated_references.csv` | Lens Studio row: Already linked to bill `fbda5205-808b-4599-80f1-f216ad7bf6e7`. AdWorks row with the same `LENS-4471`: No match. Do not attach the Lens Studio bill to AdWorks. | No new allocation. |
| E | `E_leading_zero.csv` | `00042`: No match until a posted document stores that exact text. `000001` / `ZGC-EVN-INV-2026-000001`: Already linked to invoice `93251858-f044-435b-88e9-896708de0146`. The stored number keeps its zeros. | No new rows. A later posted supplier number `00042` must match that text and its internal number, not `42`. |
| F | `F_conflicts.csv` | Needs review on every row. Show file value beside the ERP value (date 2026-11-10, currency BHD, total 1500.000, customer MIT). Never select `mit-invoice-two` or any other document. | No allocation write. |
| G | `G_supplier_cost_no_customer.csv` | No auto-match. Offer Find existing cost. After the user selects expense `9cc55e42-ab76-4af0-b58b-0347a49c3f83`, Ready to link. Payee stays AdWorks Media. Customer stays blank. | Before selection: no write. After explicit confirm: one active allocation at 100 percent, MIT-001 cost increases by 25.000, profit becomes 1745.000. No new expense or party. |
| H | `H_already_linked.csv` | Identical 60/40 venue shares, invoice two, and the souvenirs expense: Already linked. Show current shares and remaining 0 on `GVH-0912`. The 50.000 proposal on MIT-002: Needs review. | Repeat leaves `1b930544-70ea-4a9d-b547-37706405a50d` (60) and `70a80537-71c7-4875-82c1-1e2d3f7e387f` (40) unchanged. The 50 percent proposal must not call `replace_allocation`. |
| I | `I_no_match.csv` | No match. | No write. |
| J | No file. The company has 2 invoices. One invoice page is 25 on the API (`sales_http.rs` line 1217) and 50 in the sales screen. The job picker asks for 50 invoices or expenses and only the newest 200 bills, then shows 50 (`job_workspace.dart` lines 1175–1207; `purchases.rs` line 611). | A reference that is not on the first page is still Ready to link or Already linked. The matcher must query by reference, payee, and customer. It must not stop at the picker page. | No extra documents are created by the match itself. |
| K | `K_amount_column.csv` | Unspecified 500.000: Needs review. Do not decide that it is either the total or the share. Explicit whole-document 300.000 Lens Studio bill: Already linked. | No write. |
| L | `L_digital_invoice.pdf` | Digital text names `mit-invoice-one` and internal `ZGC-EVN-INV-2026-000001`. Expected status Already linked, same as A. Scanned OCR is not in this folder. | No write. |
| M | `M_draft_excluded.csv` | Not Ready to link for actual profit. The draft may be shown as not counted. If posted-profit matching ignores drafts, No match is correct. | Profit stays 1770.000. The draft stays draft. Journals stay 11. |
| N | No file. User `zps.viewer`, role `viewer`. | No confirm control. Profit figures hidden (`view_project_costs` is not granted to viewer, `password.rs` lines 130–135 and `jobs.rs` lines 3486–3500). `link_document` requires `write_journals`. A vertical grant for `LOG` only must not see `EVN` documents (404). | No write. |
| O | No file. Use expense `9cc55e42-ab76-4af0-b58b-0347a49c3f83` (25.000, nothing allocated, no header job) so the remaining share is 100 percent. Two writers both confirm 25.000. | One success. The other is rejected because the line would exceed 100 percent, or it sees the row already present. | Exactly one active allocation. Cost increases once, by 25.000. |
| P | No file. Confirm one new allocation, interrupt, retry the same confirm. | The retry reports Already linked or the same success payload. It must not look like a second link. | Exactly one active row for that line and job. `allocate_whole_document` already uses `ON CONFLICT DO NOTHING`. `add_allocation` does not; the import retry must treat the unique-index conflict as already recorded. |
| Q | Re-import `A_happy_path.csv` from the other entry point. | Already linked again. | Company invoices 2, bills 5, expenses 4, parties 4, journals 11. MIT-001 active allocations still 2. Profit still 1770.000. Zero new invoices, bills, expenses, parties, or journals. |

Case C is not seeded. Creating the two 75.000 expenses would add expenses and journals. This pass did not create them. Seed with the existing expense create and post routes, idempotency keys, and no project on the draft, then post. Do not insert into `direct_expenses` by SQL.

Case J is not seeded. Seeding more than one page would add invoices. Describe the page sizes above and search past the first page after the feature exists. Invoice and expense search is applied before `LIMIT`. Bill list has no search and stops at 200, which the new matcher must not copy.

## Entry points and sign-in

Project entry that exists: Projects → open MIT-001 → tab **Related documents** (`desktop/lib/job_workspace.dart` lines 439–443). The same page has **Share a posted document** (line 767). The invoice **Project Summary** has **Link to project** and **Link Existing Cost** (`project_summary_panel.dart` lines 312–320 and 413–426).

Import Hub exists: menu **Import Hub**, page `import-centre` (`desktop/lib/shell/zoom_navigation.dart` lines 229–240). Types come from `IMPORT_TYPES` in `backend/src/import_parse.rs` lines 150–192 (auto-detect, customers, suppliers, customer invoices, supplier bills, expenses, receipts, payments, and others). There is no Project allocations type. The second entry point is not built.

Sign-in procedure, without a shared password, is `README.md` under "Create the first administrator" and "First sign-in". The Windows app calls `http://127.0.0.1:8080` unless `BACKEND_BASE_URL` is set. `.env.example` sets `DATABASE_NAME=zoom_accounting` for that process. That is the business database. Do not sign the allocation test into it.

`GET /db-health` reports only `status: ok`. It does not name the database. `GET /diagnostics` returns `database.name`. A test API is safe to use only when that field is `zoom_accounting_test`.

Observed members of `Zoom Project Summary Test`, usernames only: `zps.admin` (company administrator) and `zps.viewer` (viewer). Their passwords are not in the repository. This pass did not sign in.

Terminal metadata: one terminal last started `scripts\Zoom-Server.ps1`, which is the company API. Earlier test-API launches on `127.0.0.1:8094` had ended failed. No server was started for this pass, and Project Summary was not opened in the UI.

## Commands for a later tester

Prove the database, then count. Do not point these commands at `zoom_accounting`.

```powershell
@'
SELECT current_database();
'@ | docker exec -i zoom-accounting-postgres sh -c "export PGPASSWORD=`$POSTGRES_PASSWORD; exec psql -X -At -v ON_ERROR_STOP=1 -d zoom_accounting_test -U `$POSTGRES_USER"
```

Stop if the only line is not `zoom_accounting_test`. Then:

```powershell
Get-Content .\test_fixtures\project_allocation_import\counts_readonly.sql | docker exec -i zoom-accounting-postgres sh -c "export PGPASSWORD=`$POSTGRES_PASSWORD; exec psql -X -v ON_ERROR_STOP=1 -d zoom_accounting_test -U `$POSTGRES_USER"
```

Widget coverage of the existing Project Summary panel, no database:

```powershell
cd .\desktop
flutter test test/project_summary_panel_test.dart
```

The ignored Rust test that asserts 3000.000 / 1000.000 / 2000.000 / 66.67 on a disposable company:

```powershell
cd .\backend
# Load env, then force the test database before cargo. Refuse if the name is anything else.
. ..\scripts\Import-BackendEnv.ps1
Import-ZoomMigratorEnv -EnvFile ..\.env
$env:DATABASE_NAME = 'zoom_accounting_test'
if ($env:DATABASE_NAME -ne 'zoom_accounting_test') { exit 1 }
cargo test --test jobs -- --ignored invoice_project_summary_matches_the_job_and_the_ledger
```

That test deletes companies named like `Test Jobs %` inside `zoom_accounting_test`. It does not delete `Zoom Project Summary Test`.

## Not verified

- The rendered Project Summary was not opened. The 1770.000 / 59.00% figures are computed from the same columns as `job_figures`, not read from the screen.
- `L_digital_invoice.pdf` was not passed through `pdftotext` or the import parser. The text is stored in PDF literal strings, which `pdf_text` in `import_parse.rs` (line 2703) reads. The content-stream `/Length` is 364 and matches the bytes between `stream` and `endstream`. There is no xref table, so a strict PDF reader may still reject it. The in-app scanner does not need the xref.
- A scanned PDF was not produced. OCR needs Poppler (`pdftoppm`) and Tesseract on PATH (`import_parse.rs` `SCAN_SETUP`, line 28). The tester must scan or photograph a page that contains one of the live references, drop that image or PDF on the import parser, and confirm the recognized reference still matches the original document id. This pass did not do that.
- Sign-in as `zps.admin` or `zps.viewer` was not exercised. Passwords are not in the repo.
- Case C and case J data were not created.
- No second writer besides `zps.admin` exists. Case O needs a second accountant membership on this company in `zoom_accounting_test` only, granted with `scripts\Invoke-Admin.ps1` after `DATABASE_NAME` is proved to be `zoom_accounting_test`.
