# ERP current state and remaining work

Reviewed 29 November 2026. This is an analysis of the checkout and of the server already running on this machine. No staff row was inserted, updated, or deleted. No migration was applied to `zoom_accounting`. No process on ports 8080 or 8090 was restarted. The failed test compile that tried to replace the running API binary was denied by Windows and the health check afterwards still returned `{"status":"ok"}`.

## Owner's summary

**What staff can confidently use now.** The server on this machine is up. Staff can sign in and use the books that the running API actually implements: quotations, invoices, receipts, credit notes, supplier bills, expenses, supplier payments, banking, journals, the management reports, parties, import, staff documents, reminders, and ordinary projects. Ordinary projects already receive an OPS number such as `ZGC-LOG-OPS-2026-000006`. Thirteen projects exist, none of them linked to a quotation, so a project does not need a quotation. Pending is a legal status in the database, and the live list has planned, in progress, completed, and cancelled projects. No project is stored as pending yet.

**What is built and still awaiting integration or release.** Logistics shipments, the one-customer-invoice rule, recurring rent, and the “start ERP billing after manual invoices” date are in the working tree and passed on `zoom_accounting_test`. They are not in the API process that is listening, and the staff database has no `jobs.kind` column and no `recurring_agreements` table. The website being served on port 8090 is a later build and already shows “Logistics shipment” and “Recurring project”.

**What could cause wrong figures, lost work, or another client’s data.** The last backup is 23 November 2026. Five projects were created after it, including `ZGC-LOG-OPS-2026-000006`. Restoring that backup would drop them. A project with a budget and no posted cost document shows the budget as its cost. The project list totals only the rows it fetched, and it stops at 500. Client-statement privacy passed on the disposable database; it was not opened against staff data. The newer website and the older API are a live mismatch: the recurring preview route returns 404.

**The next three tasks, in order.**

1. Serve a website built from the same source as the API that is actually running, so the project form does not offer Logistics shipment or Recurring project until the server can save them.
2. Take a new database and attachment backup, and restore it into a disposable database. Confirm the five projects created after 23 November are in that restore, including the seven allocations on `ZGC-LOG-OPS-2026-000006`.
3. Release project types, recurring billing, and the project reports as one build, after a rehearsal on a copy of the staff database. The synthetic tests passed. A copy of staff data has not been migrated.

## 1. Version under review

| Item | Value |
| --- | --- |
| Branch | `master` |
| Commit | `2c214df05b4be5b3065898e8de3295e8e108f5d0` (28 November 2026, message `fixed`) |
| Uncommitted work | 35 modified files. Untracked: `backend/migrations/0072_project_pending_status.sql`, `0073_recurring_projects.sql`, `0074_agreement_billing_start.sql`, `backend/src/recurring_projects.rs`, `backend/tests/recurring_projects.rs` |
| Committed migration files | Through `0071_fx_settlement_reversal.sql` |
| Working-tree migration files | Through `0074_agreement_billing_start.sql` |
| Other worktrees | `C:\Users\DELL\Desktop\zoom_erp_v2_at_68266dd` at detached `68266dd`, migration file `0071`, no `recurring_projects.rs`. `C:\Users\DELL\Desktop\zoom_erp_v2_baseline` at `ccbd4f0` (`baseline/2026-11-25-product`), migration file `0071`, no recurring source. The project, report, and recurring work is in this checkout, not in those worktrees. |

A clean checkout of `2c214df` builds the committed product. It does not contain migrations 0072–0074 or the recurring module. The staff database is already at migration 72, and the checksum stored for 72 matches the SHA-384 of the untracked file `0072_project_pending_status.sql` (`25d231a84b3151faba25f99905bb9c32fd9b9560ea4f9c470fb3ca271d2547ab27c3b178c5540b8582e322e8268e7f48`). A binary built only from the commit would see that database as newer than itself and refuse to listen (`api_older` in `backend/src/diagnostics.rs`). A binary built from the current working tree expects migration 74, so it would also refuse to listen until 73 and 74 were applied. They were not applied.

`docs/NUMBERING.md` still says the OPS series is not allocated. Migration `0067_allocate_project_number.sql` allocates it, and the staff database already has OPS numbers. `docs/ACCOUNTING_STATUS.md` stops at the 7 November migration-27 baseline. It is not a description of this checkout.

## 2. What is running

Observed on this machine on 29 November 2026. This is the process on the staff ports. It is not the 23 November remediation candidate in `docs/REMEDIATION_RELEASE_CANDIDATE.md`, and it is not a release binary.

| Piece | Observed identity |
| --- | --- |
| PostgreSQL | Container `zoom-accounting-postgres`, image `postgres:18`, `127.0.0.1:5432`. Healthy. Port 5433 was closed. |
| Staff database | `zoom_accounting`, migration **72**, 72 applied rows. `jobs.kind` is absent. `recurring_agreements` is absent. `jobs_stage_check` allows `pending`, `planned`, `in_progress`, `done`, `cancelled`. |
| Disposable database | `zoom_accounting_test` on the same server, migration **74**. Tests wrote only companies named `Test Rent %` and `Test Jobs %`. After the tests, staff was still at 72 and the test database was still at 74. |
| API | `backend\target\debug\zoom-accounting-backend.exe`, last written 28 November 2026 12:43, listening on 8080. `GET /health` returned `{"status":"ok"}`. The file does not contain `logistics_shipment` or `recurring-project-preview`. |
| Website | `scripts\preview_proxy.dart` serving `desktop\build\web` and proxying to `http://127.0.0.1:8080`, listening on 8090. `client_build` `1.0.3+3-2c214df05b-modified-3781a01d9f94`, `built_at` `2026-11-28T14:18:04Z`. |
| Installers on disk | `client\dist\ZoomAccounting-Client-Setup-1.0.2.exe` (15 November 2026) and `ZoomAccounting-Client-Setup-1.0.3.exe` (16 November 2026). Neither was launched. Whether staff computers run them is unverified. |
| Last backup | `backups\zoom_accounting-20261123-155905.dump` and the matching attachment manifest, 23 November 2026 15:59. |

Route probe against the running API, with no session and a nil company id:

- `POST /companies/{id}/recurring-project-preview` returned **404**.
- `GET /companies/{id}/jobs/reports/summary` returned **401**. The summary route exists. The call was not signed in.
- `POST` to that summary route returned **405**.

`jobs_screen.dart` was saved at 17:17, after the API binary. The served `main.dart.js` contains the strings `Logistics shipment`, `Recurring project`, `All Projects Summary`, and `Assigned on save`. `sales_http.rs` and `ledger.rs` were also saved after the API binary, so those edits are not in the listening process. `document_access.rs`, `imports.rs`, and `project_portfolio_panel.dart` are older than the binary and can be in it.

The 23 November remediation record said the staff database was at migration 70 and the staff API was still the 22 November build. That record is out of date. Today’s process and migration 72 were read directly. No separate production host was found, so anything beyond this machine is unverified.

## 3. Business areas

Navigation is `desktop/lib/shell/zoom_navigation.dart`. Routes are mounted from `backend/src/api.rs`. “Release status” means the server observed above, not a passing test by itself.

| Module | What staff can do | What is missing or broken | Evidence | Release status |
| --- | --- | --- | --- | --- |
| Sales and quotations | Draft, issue, accept, cancel, and convert quotations. Issue invoices and credit notes. Proformas, sales orders, and delivery notes are numbered and do not post a journal. Other income posts one cash journal. | Asset-sale disposal does not post a ledger journal. Project PDFs and the tax-invoice PDF use Helvetica, which warned that it has no Unicode support during the widget tests. | `backend/src/sales_http.rs`, `backend/src/commercial.rs`, `desktop/lib/sales_screen.dart` | On the running API. This pass did not click the screens. Later edits in `sales_http.rs` are newer than the binary. |
| Invoices and receipts | Issue, allocate, reverse, and import. Foreign-currency settlement journals exist. Migration 71 is on the staff database. `settlement_one_sided_reversals(NULL)` returned 0 rows. | A receipt or payment reversal still has to be done from the document. Generic journal delete of a settlement journal is refused when that migration’s rule is in the binary that is running. The binary’s exact reversal path was not re-executed. | `backend/migrations/0071_fx_settlement_reversal.sql`, staff SQL count 0 | On the running database. Reversal click-through not repeated today. |
| Purchases and expenses | Supplier bills, direct expenses, supplier credits, and account reminders. Import can save expense drafts and hold rows that need review. | A posted direct expense still has no credit-note correction in the accounting status notes. That policy was not re-tested today. | `backend/src/purchases_http.rs`, `docs/ACCOUNTING_STATUS.md` | On the running API. Import changes in the working tree are the same age as files compiled into the 12:43 binary. |
| Supplier payments | Post, allocate, and reverse through the purchase and banking screens. | Same settlement-journal caution as receipts. | `backend/src/banking_http.rs`, `backend/src/purchases_http.rs` | On the running API. |
| Parties | Customers, suppliers, contacts, statements, and overdue customers. One party keeps a `ZGC-ORG` number. | Customers and suppliers are company-wide. They are not split by vertical. | `docs/NUMBERING.md`, `desktop/lib/shell/zoom_navigation.dart` | On the running API. |
| Banking | Bank accounts, transactions, transfers, CSV statement import, reconciliation, charges, and interest. | The cheque register records status and does not post. It does not mark an invoice paid. | `backend/src/banking_http.rs`, `docs/ACCOUNTING_STATUS.md` | On the running API. Cheque posting is unbuilt, not a broken posting path. |
| Accounting | Journals, chart of accounts, fiscal periods, VAT codes, control accounts, and openings. Day book, general ledger, and trial balance come from posted journals. | No VAT return, no year-end close, no retained-earnings journal. Profit and loss and the balance sheet are management reports. | `backend/src/ledger_http.rs`, `docs/SCOPE.md` | On the running API. `ledger.rs` on disk is newer than the binary. |
| Reports | Business results, day book, general ledger, trial balance, profit and loss, balance sheet, cash flow, changes in equity, transaction register, ageing, and control-account reconciliation. Excel/PDF exists on several of these screens. | Whole-company books require every vertical. A vertical report is labelled incomplete. | `desktop/lib/shell/zoom_navigation.dart`, `backend/src/business_results.rs` | On the running API. Not re-clicked today. |
| Projects | Create and edit ordinary projects, link invoices, bills, and expenses, and read job profit when the role includes `view_project_costs`. A blank project number is assigned on save from the OPS series. Existing codes such as `MIT-001` are kept when typed. | The served website offers Logistics shipment and Recurring project. The running API has no recurring route and no `jobs.kind` column. A project with no cost document shows its budget as the cost. The list stops at 500 rows and totals those rows. | `backend/src/jobs.rs`, staff stage counts, route probe | Ordinary projects are live. The two new types are not. |
| Business results | Posted income, cost, capital, cash, and outstanding balances for a period, with Excel and PDF of the loaded report. | Project reports reuse these rules. Rounding remainder on a split line stays at company level, outside every project. | `backend/src/project_reports.rs` header, `desktop/lib/business_results_screen.dart` | On the running API. |
| Import Hub | Invoices, bills, expenses, receipts, payments, parties, openings, staff, assets, and documents, after a review step. Receipt and payment import posts. The others save drafts or records. | A repeated file is held. That behaviour was not re-run today. The working tree’s import edits are older than the API binary, so they can be in it. | `desktop/lib/import_screen.dart`, `backend/src/imports.rs` | On the running API. |
| Assets and fleet | Asset register, vehicles, assignments, maintenance, renewals, and reports. | `depreciation_gap()` states that book value, depreciation, and disposal journals are not calculated. Retiring an asset does not post. Attendance, assignments, maintenance, and one renewals entry are hidden from the sidebar (`shown: false`) and still have screens. | `backend/src/assets.rs` around line 1026, `desktop/lib/shell/zoom_navigation.dart` | Register is live. Depreciation is unbuilt. |
| Staff | Staff records and documents. Viewers see staff and their own record. Salary and personal documents are a separate permission. | Privacy tests in the working tree were not re-run. The privacy source file is older than the API binary. | `backend/src/password.rs`, `backend/src/document_access.rs` | On the running API. Today’s privacy suite was not executed. |
| Documents | Company documents for administrators and accountants. PDF, JPEG, and PNG uploads. Reminders for renewals. | Files are not malware-scanned. WebP is only for older stored rows. | `docs/ACCOUNTING_STATUS.md`, `backend/src/attachments_http.rs` | On the running API. |
| Renewals and reminders | Document reminders, account reminders, and fleet renewal lists. | Recurring-rent collection and contract-renewal reminders exist only in the unreleased billing code. | `backend/src/operations.rs`, `backend/src/recurring_projects.rs` | Document reminders are live. Rent reminders are not. |
| Settings and permissions | Companies, verticals, users, roles, audit history, authenticator, branding, bank setup, and the connection screen. | Three roles: company administrator, accountant, and viewer. A viewer can read the ledger and cannot see project costs. There is no in-app backup screen. The Design page buttons do nothing (`onPressed: () {}`). | `backend/src/password.rs`, `desktop/lib/design_screen.dart` | Settings are live. Design is a gallery, not a workflow. |

Unbuilt, and correctly absent from the menu: payroll, stock quantities, a VAT return, consolidated group accounts, and cheque clearance. `docs/SCOPE.md` still says fixed assets and banking are out of scope. The menu and the asset routes are ahead of that document.

## 4. Project work

### Project numbers and quotations

The prefix is the OPS series: `ZGC-{VERTICAL}-OPS-{YEAR}-{NUMBER}`, or `ZGC-OPS-{YEAR}-{NUMBER}` when the save explicitly asks for a group number. `allocate_project_number` calls `allocate_document_number` for `future_operation` inside the same transaction as the insert (`backend/migrations/0067_allocate_project_number.sql`, `backend/src/jobs.rs`). The number is assigned when the project is saved with a blank code. Opening the form shows “Assigned on save” and does not consume a number. A typed code is stored as typed, so `t123` and `MIT-001` stay valid. If the next OPS number is already stored, allocation skips it. Staff data matches this: `ZGC-LOG-OPS-2026-000001` through `000009` and `ZGC-EVN-OPS-2026-000002`.

A quotation is optional. The staff database has 13 projects and 0 quotations linked to a project. Create does not require one. A quotation can be linked later, and a cancelled quotation is refused.

`project_customer_and_ops_numbers` passed on `zoom_accounting_test` (11.63s). It checks a kept legacy code, the skip from `000001` to `000002`, a group number, and an idempotency replay that returns the same project.

### Logistics

There is no route column and no Repeat button. A second save with a new idempotency key inserts another project and another OPS number. The same idempotency key returns the original project. Staff data already has 9 `ZGC-LOG-OPS` projects across 5 customers, and 2 of those customers have more than one project. That shows separate projects. It does not show a route, because none is stored.

The one-customer-invoice rule is in uncommitted migration 0073 and in `guard_project_invoice`. It applies only when `jobs.kind` is `logistics_shipment`. Supplier bills and expenses are not counted, so several courier costs can sit on one shipment. `recurring_rent_keeps_one_project_and_one_invoice_per_period` passed: a second invoice on one logistics shipment returns 409 `one_customer_invoice`, and an ordinary project accepts two invoices. That test created one logistics project. It did not create a second shipment, and it did not post courier bills.

The staff database has no `kind` column, so this rule is not in force. `ZGC-LOG-OPS-2026-000006` has two issued customer invoices allocated to it.

### Recurring rent

Implemented in `backend/src/recurring_projects.rs` and migrations 0073 and 0074. One agreement keeps one project number. Each period gets one draft invoice. A repeated scheduler run inserts nothing, because `recurring_billing_periods` is unique on company, project, and period date. Frequencies are monthly, quarterly, and yearly. Collection reminders use offsets −3, 0, and +3 days and follow the outstanding balance. A partial receipt leaves one active reminder with the reduced balance. Settling it completes that reminder. Ending the agreement, or passing the contract end, stops the next draft. A renewal reminder is a separate obligation. `agreement_start` can be earlier than `first_billing_date`. Periods before the first ERP billing date are not drafted, including months already invoiced by hand.

Passed on `zoom_accounting_test`, not on the staff database:

- Library: month-end and leap-day dates, preview due dates, billing-start skip, catch-up once per period (5 tests).
- `recurring_rent_keeps_one_project_and_one_invoice_per_period` (monthly schedule, duplicate run, contract end, logistics invoice rule).
- `erp_billing_start_skips_manually_invoiced_months`: agreement from 15 January, ERP billing from 15 November, one November draft, no October draft, partial receipt 200 of 500 leaving 300, settlement completing the reminder, quarterly 15 January and 15 April at 750 with a 250 receipt leaving 500, yearly 1 March 2026 and 1 March 2027.

The listening API returns 404 for the preview route. The staff database cannot store an agreement. The scheduler in `backend/src/lib.rs` is in the working tree and is not in the running binary.

### Projects list and All Projects Summary

Statuses in both the API and the client: Pending, Planned, In progress, Completed (`done`), Cancelled. The summary also accepts `active` (pending, planned, and in progress) and `completed` (stored as `done`). Live counts: planned 1, in progress 1, completed 7, cancelled 4, pending 0.

A failed list request sets an error and a retry, and does not replace a zero with that error. A viewer does not get cost columns (`costs_visible` false); the columns are omitted, and the API returns null totals. `postedFigure` shows an em dash for a null amount and shows `0.000` when the server sent zero. The list query itself uses `COALESCE`, so a project with no postings is sent as `0.000`, not as null. If there is no cost document, the cost used is the budget (`backend/src/jobs.rs` list SQL and `backend/src/project_finance.rs` `measured`). A blank budget then shows `0.000`. A budget of 1,000 with no bills shows 1,000. The summary margin is an em dash when income is zero (`the_shared_summary_uses_profit_over_income_and_a_dash_at_zero`); that unit test was not part of this run.

The summary totals are computed over every matching project, then the page is limited (`totals` CTE, then `LIMIT`/`OFFSET`). The on-screen line says the total covers every matching project, including other pages. The project list is different: `LIMIT 500`, and its total is the sum of the fetched rows. Staff have 13 projects, so the cap is not what they see today.

### Known nonzero project

`ZGC-LOG-OPS-2026-000006`, stage `done`, created 24 November 2026 10:16 Asia/Bahrain. Seven active `invoice_line` allocations, each 100 percent. Issued lines, net equal to the line total:

| Invoice | Line nets |
| --- | --- |
| `ZGC-REA-INV-2026-000032` | 25.000, 90.000, 60.000, 15.000 |
| `ZGC-REA-INV-2026-000033` | 25.000, 90.000, 80.000 |

Allocated issued net is 385.000. Both invoices are on this one project. `GET` of the summary route without a session returned 401. The project screen was not opened, and no staff session was created, so the figure on screen was not observed.

### Project reports and the six downloads

The six files, built in the client from the API payload:

| Download | File |
| --- | --- |
| All Projects Summary PDF | `buildPortfolioPdf` |
| All Projects Summary Excel | `buildPortfolioXlsx` |
| Complete Project Report PDF | `completeReportFilename` |
| Internal Financial Report PDF | `buildInternalReportPdf` |
| Internal Financial Report Excel | `buildInternalReportXlsx` |
| Client Statement PDF | `buildClientStatementPdf` |

There is no client-statement Excel. Preview buttons show the PDF and save only when Download is pressed.

`desktop/test/project_reports_test.dart`: 16 tests passed. They check file names for a full month and for a custom range `2026-03-01_to_2026-03-15`, numeric Excel amounts, PDF headers, no internal cost or profit in the client PDF, one summary request on View, a full-report request on download, custom dates sent and shown, an invalid range not exported, a late response ignored, Pending and Planned filters, and a failed load not exported.

`project_reports_match_business_results_and_keep_clients_apart` passed on `zoom_accounting_test` (14.91s). It checks report totals against business results, paging, a required client, 404 for a client who is not on the project, and that the statement keys do not include cost, profit, margin, supplier, or the internal note `INTERNAL-NOTE-DO-NOT-PRINT`.

Those checks ran against the working tree, on `zoom_accounting_test`. They did not run through the listening API, and they did not run in a signed-in browser.

## 5. Risks that matter to staff

**Financial accuracy.** Posted journals still drive the books. On the staff database, the one-sided settlement-reversal list is empty. Two live gaps remain. A project with no cost document displays its budget as cost, in the list and in All Projects Summary. `ZGC-LOG-OPS-2026-000006` carries two customer invoices; the one-invoice rule is not active, so today’s books are consistent with the running software and would change only for projects later marked `logistics_shipment`. Split-line rounding is kept at company level and is stated on the report.

**Company and vertical permissions.** The server still filters by company and vertical. Project costs require `view_project_costs`, which administrators and accountants have and viewers do not (`backend/src/password.rs`). The access suite was not re-run. The client-statement isolation test passed on synthetic data only.

**Shared-device sign-out.** The session token stays in memory. Sign-out calls `POST /logout`, clears the screen even if that call fails, and asks before discarding unsaved work (`desktop/lib/home_screen.dart`). Idle time defaults to 30 minutes (`SESSION_IDLE_SECS`). Closing the browser drops the token. An open tab on a shared PC stays signed in until idle or sign-out. This was not exercised on a shared device.

**Unsaved edits.** Leaving a page, company, or vertical asks first (`desktop/lib/work_context.dart`). A browser refresh has no `beforeunload` handler. The journal editor uses `PopScope`. Purchase and correction retries keep an idempotency key so a lost response can be checked. That recovery was not clicked.

**Duplicate posting and imports.** Document issue and project create use idempotency keys. Recurring periods are unique, and the second scheduler run in the test inserted nothing. Import duplicate tests were not re-run.

**Several staff at once.** Project-number allocation locks the series row. The project list caps at 500. No concurrent-user run was done.

**Backup and recovery.** `scripts/Backup-Database.ps1` dumps the database and copies attachment and import files that the database lists at that moment. Work after the dump is outside it. After 23 November 2026 16:00 +03 the staff database has 5 new projects and 0 new journals, invoices, and attachment rows:

- `ZGC-LOG-OPS-2026-000006` (24 November)
- `ZGC-LOG-OPS-2026-000007` (24 November)
- `ZGC-LOG-OPS-2026-000008` (24 November)
- `ZGC-EVN-OPS-2026-000002` (25 November)
- `ZGC-LOG-OPS-2026-000009` (28 November)

A restore of the 23 November backup would lose those projects and the allocations made with them. The invoices `ZGC-REA-INV-2026-000032` and `000033` were not dated in this check. No restore was run. The 23 November rehearsal in `docs/REMEDIATION_RELEASE_CANDIDATE.md` is a different backup generation.

**Browser and the Windows installer.** Staff who use port 8090 get the modified web build from 28 November 17:18 UTC, talking to the debug API from 12:43. That pairing was not a packed release. The Electron client does not assume localhost (`client/gateway.js`): a saved `server.json` wins, otherwise `default-server.json` is used, otherwise the user is told that no server is saved. The development `client/default-server.json` contains a Tailscale address. The staged copy `tmp/invoice_pilot/staff-release/app/default-server.json` has an empty server. The installers in `client\dist` were not opened, so first-run behaviour of those packages is unverified.

## 6. Backlog

### Before the next staff release

**1. Make the served website match the running API**

- Workflow: New project. The page offers Logistics shipment and Recurring project. The API that will receive the save does not implement them. The preview route returns 404.
- Evidence: `desktop/build/web/main.dart.js` strings; `POST .../recurring-project-preview` 404; API binary lacks `logistics_shipment`; staff database has no `jobs.kind`.
- Smallest useful fix: serve a web build from the same source as the listening API, so those two types are not on the form. Do not apply migrations 73 or 74 as part of this fix.
- Dependency: none. Do it before anyone uses the new form.
- Acceptance: the project form on port 8090 has no Logistics shipment or Recurring project choice. `GET /health` stays ok. Creating an ordinary project still returns an OPS number. The staff database stays at migration 72.

**2. Back up the work created since 23 November, and prove the restore**

- Workflow: recovery of projects and their invoice allocations.
- Evidence: `backups/zoom_accounting-20261123-155905.dump`. Five project codes listed above were created later. `000006` holds seven allocations and 385.000 of issued line net.
- Smallest useful fix: run the existing backup script for `zoom_accounting` and its attachment directory. Restore that dump into a new disposable database, not into `zoom_accounting` or `zoom_accounting_test`.
- Dependency: do this before any schema change.
- Acceptance: the disposable restore contains those five project codes and seven active allocations on `000006`. `zoom_accounting` is unchanged and still at migration 72. Attachment file counts match the new manifest.

**3. Rehearse migrations 73 and 74 on a copy of the staff database, then ship API and website together**

- Workflow: logistics shipments and recurring rent, including a lease that was invoiced by hand before Zoom starts billing.
- Evidence: tests listed in section 4 passed on `zoom_accounting_test`. Staff is at 72. `000006` already has two customer invoices. The one-invoice rule only fires when `kind` is `logistics_shipment`, so existing rows stay ordinary projects and keep both invoices.
- Smallest useful fix: restore the new backup into a disposable database, apply 73 and 74 there with the normal migrator, boot the working-tree API against that copy only, and sign in. Then, and only then, apply the same pair to staff and replace both the API and the website.
- Dependency: tasks 1 and 2. Task 1 can stay in place until this release replaces both sides.
- Acceptance: on the copy, two new shipments for one customer are two OPS numbers. Each accepts one customer invoice and more than one supplier bill. A repeated save with a new key is a new project. The same idempotency key is not. A monthly, quarterly, and yearly agreement drafts once per period. An agreement that starts in January and starts ERP billing on 15 November does not draft January through October. Existing `000006` still has both invoices. After the staff cutover, `GET /health` names the new build and the recurring preview route answers 401 when called with no session, not 404.

### Next development work

**4. Show budget and posted cost as different figures**

- Workflow: project list and All Projects Summary.
- Evidence: `backend/src/jobs.rs` list SQL and `backend/src/project_finance.rs` use `budget_cost` when no cost document exists.
- Smallest useful fix: label that amount as budget, or show posted cost as `0.000` and budget in its own column.
- Dependency: none, and it can ship with task 3.
- Acceptance: a project with budget 1,000.000 and no bills shows posted cost `0.000` and budget `1,000.000`. A project with a posted bill of 40.000 shows 40.000. A failed request still shows the error, not a zero.

**5. Sign in and read `ZGC-LOG-OPS-2026-000006` on the screen**

- Workflow: project list, project page, and All Projects Summary.
- Evidence: database lines total 385.000 net. The summary route exists. The screen was not opened.
- Smallest useful fix: one signed-in read on a disposable copy, not a code change, unless the screen disagrees with 385.000 of allocated issued net.
- Dependency: task 2’s copy is the safe place to do it. A read on the live server is also possible and was deliberately not done in this audit.
- Acceptance: the project page and the summary show the same posted income as the API for that project. Pending, Planned, In progress, Completed, and Cancelled are all offered. A stopped API shows an error. A project with no postings shows `0.000`, and a viewer does not see cost or profit.

**6. Rebuild the Windows installer from the same client build as the website**

- Workflow: a new PC’s first launch.
- Evidence: `client/gateway.js` refuses to assume localhost. `client/dist` installers are 15 and 16 November. They were not run. The served website is 28 November.
- Smallest useful fix: pack the installer from the released web build into a directory that is not the one the login page already serves, then install it into an empty test profile.
- Dependency: task 3, so the installer is not older than the server on day one.
- Acceptance: first launch with no `server.json` asks for the server or uses the approved preset. It does not open port 5432. After a server is saved, sign-in reaches the health endpoint of that server. The staff profile is not the test profile.

### Later enhancements

**7. Depreciation and asset disposal journals.** The asset screen already says they are not calculated (`backend/src/assets.rs`, `depreciation_gap`). Acceptance: a disposal posts a balanced journal and the balance sheet changes by that amount only.

**8. VAT return, payroll, stock, and group consolidation.** They are absent from the menu on purpose. Acceptance for each one is a posted document that the trial balance already includes, not a new report that ignores the journals.

**9. A repeat-shipment action and a route, if staff need them.** Separate projects already work. There is nowhere to store a route, so “same customer and same route” cannot be checked. Acceptance: Repeat creates a new OPS number, copies the customer, and does not copy the previous invoice.

**10. Project list past 500 rows.** The summary report already pages and totals every match. The list does not. Acceptance: with 501 projects, the list says it is showing 500 of 501, and its total matches the summary total for the same status filter.

**11. Arabic text in PDFs.** The widget run warned that Helvetica has no Unicode support. Acceptance: a project name or client name with Arabic letters is readable in the downloaded PDF.

**12. In-app backup.** Backup remains a script. Acceptance is still a restore into a disposable database, which task 2 already requires. An in-app button can wait until that restore is routine.

## 7. Checks that ran against this version

On `zoom_accounting_test` at `127.0.0.1:5432`, database name asserted by the tests, build directory `tmp\audit-target` so the running API binary was not replaced:

| Check | Result |
| --- | --- |
| `cargo test --lib recurring_projects::` | 5 passed |
| `cargo test --test recurring_projects -- --ignored` | 2 passed, 7.55s |
| `cargo test --test jobs project_customer_and_ops_numbers -- --ignored` | 1 passed, 11.63s |
| `cargo test --test jobs project_reports_match_business_results_and_keep_clients_apart -- --ignored` | 1 passed, 14.91s |
| `flutter test test/project_reports_test.dart` | 16 passed |

The first integration compile, aimed at `backend\target\debug`, failed with access denied while the live `zoom-accounting-backend.exe` was open. It did not replace that file. `GET /health` still returned ok.

Read-only on `zoom_accounting`: migration version, stage check, stage counts, quotation link count, LOG project and customer counts, allocations and invoice lines for `000006`, one-sided reversal count, and rows created after the 23 November backup. `zoom_accounting` was still at migration 72 after the tests.

## 8. Not verified

- The signed-in screen for `ZGC-LOG-OPS-2026-000006`, and whether it shows 385.000.
- A browser click through sales, banking, import, or sign-out.
- The full Rust suite, the access suite, and the import duplicate tests.
- A second logistics shipment created through the test, and a courier bill on a shipment. The one-invoice rejection was tested. Two shipments and several courier costs were read from the code and from live project counts, not from a shipment test.
- Whether the 15 and 16 November installers ask for a server on first run.
- A restore of any backup, including work created after 23 November.
- Any server other than this machine.
