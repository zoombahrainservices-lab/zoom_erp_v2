# Zoom ERP architecture audit

Analysis of the checkout on 25 November 2026. No application code, migration, feature flag, configuration, deployment, or database row was changed. No commit was made.

`Zoom_ERP_Modular_Architecture_Plan.md` is not in this workspace or on the Desktop beside it. Intent was taken from `README.md`, `docs/SCOPE.md`, `docs/ACCOUNTING_STATUS.md`, `docs/IMPLEMENTATION_CHECKLIST.md`, `docs/CURRENT_ARCHITECTURE_AUDIT.md`, and `docs/REMEDIATION_RELEASE_CANDIDATE.md`, then checked against the files that are actually here. Those older documents disagree with the checkout. The checkout wins.

## Owner’s summary

**What works today, in the working tree.** One Flutter application talks to one Rust API, which is the only writer of PostgreSQL and of attachment files. Company, membership, and vertical are checked on each request. Customer invoices, receipts, supplier bills, direct expenses, payments, manual journals, day book, trial balance, and the management statements are implemented as draft, post, and reverse (or credit) flows with idempotency keys. Foreign-currency cash and the exchange difference are written in the same database transaction, and the exchange journal uses the cash journal’s date. A database trigger in migration `0071` refuses a generic journal reversal of a receipt, supplier payment, or direct expense that owns that journal. The Sales invoice pilot, when the server says it is on, opens the invoice list with one page of 50 rows and does not load the editor, the party catalog, or the PDF until someone edits or prints.

**What is only partial.** Proformas, sales orders, and delivery notes get numbers and do not post a journal. Cheques are a register and do not post. Asset sales are drafts. Business Results, the opened project, and the profitability list do not always use the same dates or the same rule for assets and split lines. Purchases still loads every party and every bill before the expense list. Home loads the day book and the profit-and-loss report together. The API pool is five connections, shared with imports and exports. Browser sign-in stores the session token in `sessionStorage` until sign-out or the tab closes. The Windows native build does not.

**What is still only planned, or stated in old docs and not true of this tree.** Consolidated group accounts, intercompany elimination, payroll, a VAT return, stock quantities, and period-close retained earnings are not in the menu. `docs/SCOPE.md` and `docs/ACCOUNTING_STATUS.md` still say foreign currency and fixed assets are absent. The code has both. There is no mobile client in use. Android and iOS folders are Flutter scaffolding.

**What makes shared devices slow.** Not the piloted invoice list. A prior local measurement of that list, which this audit did not repeat, was about 130–210 ms once warm, with one list request. Home still asks for the day book and profit and loss. Expenses still download the chart, every party, and every bill before the list. An import confirm and a Business Results export can hold one of the five database connections for a large read or a long save loop. Real staff PCs were not measured. Nothing was listening on the API, the website, or PostgreSQL during this audit, so those timings are not a live reading.

**Where work, privacy, or the books can go wrong.** The git commit does not contain the system. Rebuilding from `2baaeb1` drops migrations `0029` through `0071` and the modules staff use. A project can show two profits when a cost is an asset, is split, or falls outside the dates on one screen. Historical one-sided exchange reversals are listed and not repaired; whether any exist in the staff database was not rechecked, because the database was not reachable. There is no row-level security: a direct database login is not limited to one company. The API does apply company and vertical checks.

**What to do first.** Do not spread the invoice pilot yet. Keep the posting design. First make a reproducible build of this working tree, then stop Home, Expenses, and exports from competing with ordinary saves on five connections. Re-run the foreign-currency reversal and the project-profit comparison on a disposable database before treating those as closed.

---

## 1. Overall status and the five findings

| Piece | What this checkout is | What was verified on 25 Nov 2026 |
| --- | --- | --- |
| Git | Branch `master`, commit `2baaeb10583acea77669ff3bc2ff0bcb3e6596dc` (`2baaeb1`, 7 Nov 2026, “Record the pending remote-session migration and the restart-safe shared client.”). The index and working tree are dirty. | `git rev-parse`, `git status --short`, `git log -5 --oneline` |
| Source migrations | Files `0001` through `0070` are in the tree. `0071_fx_settlement_reversal.sql` is untracked. | Files present. No database was queried. |
| API | `backend/` crate `zoom-accounting-backend` 0.1.0. Entry `backend/src/lib.rs` `run` / `serve`. Router `backend/src/api.rs` `router`. Bind is loopback-only (`parse_loopback_bind`). | Code. Process was not running. |
| Clients | Flutter app in `desktop/` (Windows, web, plus unused Android/iOS scaffolds). Electron shell in `client/` version 1.0.3, NSIS x64, unsigned. Gateway `client/gateway.js` and `scripts/preview_proxy.dart`. | Code and `client/package.json`. No installer was launched. |
| Feature flag | `ZOOM_INVOICE_LIST_PILOT` = `on` or `off`. Unset means off (`invoice_list_pilot` in `backend/src/config.rs`). Advertised as `features.invoice_list_pilot` on each company. | Code. The flag’s live value is unknown because the API was down. |
| Tests run today | Invoice-list widget tests only. | 14 passed. See the appendix. |
| Runtime | Ports 8080, 8090, 8083, 8094, 5432, 5433, and 8091 were not listening. | Connection attempts failed. No write was attempted. |

The 7 Nov accounting note describes migration 27 and says foreign currency is not implemented. The 23 Nov remediation note describes a staff API and website switched to build `0.1.0+2baaeb1058-modified-f73edd4eca03` and web `1.0.3+3-2baaeb1058-modified-dbca752a0aeb`, with staff migration 71 applied. This audit could not see that process or that database. Those identities are prior claims, not a measurement from today.

Uncommitted work, summarized without file dumps: staged migrations `0029`–`0070` and the Rust and Flutter modules for sales, purchases, FX, imports, jobs, business results, assets, documents, and the Electron client; further unstaged edits in the same areas; untracked migration `0071`, `backend/src/document_access.rs`, invoice-list tests, and the 23 Nov remediation notes. A clean checkout of `2baaeb1` is not the application staff have been running.

### The five findings

1. **High. The commit is not the product.** Staff features live in uncommitted files. A rebuild or rollback from `2baaeb1` loses them. Reproduced from git.
2. **High. Home, Expenses, imports, and exports share five database connections, and the invoice pilot does not change that.** Confirmed in code. Staff-device time was not measured.
3. **High. One project can show two profits.** Dates, asset lines, and split allocations are not the same rule on the job and on Business Results. Confirmed in code. The fixture that expects 3,000 / 1,000 / 2,000 was not executed today.
4. **High, if any rows exist. One-sided exchange reversals are detected and not corrected.** The repair is in untracked migration `0071`. A 23 Nov copy was reported as zero rows. Today’s staff database was not read.
5. **Medium. A shared browser keeps the sign-in token until sign-out, and old status documents describe a smaller system than the code.** The invoice screen drops a late response after close and after a company change. That was widget-tested. A two-person sign-in on a real device was not.

---

## 2. Architecture and coverage

### How a staff action moves

```mermaid
flowchart TB
  subgraph clients [Clients on the staff PC]
    Win[Flutter Windows exe]
    Web[Flutter web]
    Electron[Electron 1.0.3 shell]
  end
  Gateway[Web or Electron gateway on loopback]
  API[Rust API one process]
  PG[(PostgreSQL)]
  Files[Attachment and import files]
  Win -->|HTTP bearer token| API
  Web --> Gateway
  Electron --> Gateway
  Gateway -->|same API| API
  API -->|company-scoped SQL transaction| PG
  API -->|PDF JPEG PNG under a managed directory| Files
  API -->|reminder loop every 15 minutes| PG
```

There is one server process. It serves every module. A reminder task runs inside that process (`serve` in `backend/src/lib.rs`). There is no separate worker, no message bus, and no row-level security (`ENABLE ROW LEVEL SECURITY` does not appear in `backend/migrations`).

| Concern | Owner |
| --- | --- |
| Identity | Rust `session` login, MFA, and logout. The database stores the session. The browser also keeps the token in `sessionStorage` (`desktop/lib/session_store_web.dart`). The Windows native store does not (`session_store_io.dart`). |
| Company scope | The company id is in the URL. `access::Scope` is loaded on the request. SQL functions take `p_company`. Parties, accounts, and tax codes are company-wide, not per vertical (`MASTER_DATA_POLICY` in `backend/src/access.rs`). |
| Business validation | Rust prepares amounts and foreign-exchange plans. PostgreSQL functions reject bad scale, closed periods, over-allocation, and control-account misuse. |
| Document status | The document row (`draft`, `issued`, `posted`, `reversed`, and the commercial states). The client only displays it. |
| Posting | PostgreSQL functions invoked as the session, not as a user id supplied by the client (`0019_session_actor.sql`). One transaction for the document, the cash journal, and any exchange journal. |
| File access | Rust `document_access` plus the attachment handlers. Files are not served as a public folder. |
| Reporting | Read-only SQL over posted journals and document functions. Drafts stay out of the day book. |

Duplicated ownership that still matters:

- The menu is one registry (`desktop/lib/shell/zoom_navigation.dart`), but Sales quotations, invoices, and receipts are one widget (`SalesScreen`), and bills, expenses, and payments are one widget (`PurchasesScreen`). Opening any of those areas constructs that whole screen.
- Display names for verticals live in `desktop/lib/verticals.dart`. The comment there says the server registry decides which codes exist. The client list does not.
- `password::permissions_for` in Rust includes document and audit permissions. `role_allows` in `0019_session_actor.sql` only knows `view_company`, `manage_accounting`, `manage_accounts`, `read_ledger`, and `write_journals`. Posting uses the short SQL list. A later SQL function that asks for `view_personal_documents` will reject an administrator the API would allow.
- Journal reversal and document reversal are two doors. Migration `0071` makes the generic door refuse a settlement journal. The document functions set `zoom.allow_settlement_reversal` and reverse both journals.

The invoice flag does not split the binary. `list_invoice_rows` is always registered (`sales_http.rs`). The flag only tells a new client to call it. An older client keeps calling `/invoices`, which still works.

### Companies, activities, projects

These are different records, not labels on one table.

- A legal company is a `companies` row, with registrations and premises (migrations `0055`, `0058`).
- A business group is optional and is not a set of consolidated books. `docs/SCOPE.md` still excludes elimination. The menu entry “All companies” opens a window only when the member has more than one company.
- A vertical is a trading activity of that company (client labels include Zoom Events, Zoom Real Estate, and the other codes in `verticals.dart`). Access is every vertical, or a selected set. Unassigned history is visible only with every vertical.
- A business activity (`business_activities`) and a project (`jobs`) are allocations on lines. Business Results requires one of: group, activity, customer, or project (`group_required` in `business_results.rs` `report`).
- An external-company classification is a CR / owning-company binding (migrations `0058` and `0059`), separate from the customer.

A count file stored with the invoice-pilot measurement (`tmp/invoice_pilot/results/db-before-off.txt`) lists 1 company, 8 verticals, 9 activities, 11 jobs, 273 sales invoices, 949 direct expenses, 1 supplier bill, 220 customer receipts, 495 journals, and migration 71. This audit did not re-query a database. Those figures match the 23 Nov staff baseline in `docs/REMEDIATION_RELEASE_CANDIDATE.md`. Treat them as that snapshot, not as a live census. No personal names from it are repeated here.

Where an allocation can be dropped:

- Importing an expense writes a draft and does not post. Business Results and the job read posted lines, so an accepted import is invisible in profit until someone posts it.
- An asset-classified line stays in job cost and is forced to zero in Business Results (`asset_line` in `business_results.rs`, then `CASE WHEN p.asset_line THEN 0 ELSE p.cost`).
- A line split more than one way without a joint allocation gets `confirmed_percent` 0 and disappears from Business Results, while the job still includes it.
- Job figures take Lifetime, As of, or Period (`FigureWindow` in `jobs.rs`). The profitability list and Business Results pass a date range. The invoice project summary can ask for lifetime. A cost outside the range changes one screen and not the other.
- Receipts are not in the profit query. Cash and outstanding move. Profit does not. That part is consistent.

### Module matrix

Staff entry points are the menu in `zoom_navigation.dart`, drawn by `AccountingWorkspace._page` in `desktop/lib/workspace.dart`. Authorization below is the API check, not the hidden button.

| Module | Staff entry point | Supported actions | Rust and database ownership | Authorization scope | Tests or runtime evidence | Status | Main gap |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Dashboard and day book | Overview, and Reports → Day book | Read posted journals and management totals | `reports::day_book`, `ledger_http` | `read_ledger`, vertical filter | Code. Not run today. | Partial | Day book returns every line in the dates. Home requests it together with profit and loss. |
| Business Results | Overview and Reports | Summary, detail, Excel/PDF export | `business_results::report` | `read_ledger`; project costs need the cost permission | Code. Fixture test not run today. | Partial | Asset lines and split lines do not match the job. Export has no row cap. |
| Activities | Overview → My activities | Assign and review | Activities tables, `business_results` | Company membership, vertical | Code. | Partial | Same profit rules as Business Results. |
| Sales invoices | Sales → Sales Invoices | Draft, issue, credit, list, print | `sales::create_invoice`, `issue_invoice`, `list_invoice_rows` | `read_ledger` / `write_journals`, vertical | Widget test, 14 passed today. Posting test not run. | Works end to end in code | Pilot is off unless the server flag is on. Older clients use the heavy list. |
| Quotations | Sales → Estimates / Quotations | Draft, issue, accept, cancel, convert | `sales` | Same as invoices | Existing sales tests, not run today. | Works end to end in code | Does not post a journal, by design. |
| Proformas, orders, delivery notes | Sales menu | Save, issue or confirm, convert | `commercial.rs`. Comment: issuing does not insert a journal. | Same company scope | Code. | Partial | They never hit the ledger. Stock is not updated. |
| Receipts | Sales → Payments Received, and Banking → Receipts | Post, allocate, reverse | `sales::post_receipt`, `reverse_receipt`, `fx::finish_receipt` | `write_journals`, same vertical as the invoice | Code, including `money_account_allowed`. DB test not run today. | Works end to end in code | Generic journal Delete is refused only after migration 71 is applied. |
| Other income | Sales → Other Income | Post one cash journal | `commercial::post_other_income` | `write_journals` | Code. | Partial | Separate from invoice settlement. |
| Fixed asset sales | Sales menu | Draft a link to an asset | `commercial` asset-sale drafts | Company, asset vertical | Code. | Partial | Does not post depreciation or disposal by itself. |
| Supplier bills | Purchases | Draft, post, credit | `purchases::post_bill` | `write_journals` | Code. Prior purchases tests not run. | Works end to end in code | Opening the screen still loads every party and every bill. |
| Direct expenses | Purchases → Expenses | Draft, allocate, post, reverse | `purchases::post_expense`, expense reversal including `fx_journal_id` | `write_journals` | Code. | Works end to end in code | Same preload. Paid rows with no supplier stay in import review; they are not posted from the import. |
| Supplier payments | Purchases and Banking | Post, allocate, reverse | `purchases::post_payment`, `fx::finish_payment` | `write_journals`, money account required | Code. | Works end to end in code | Same settlement-journal rule as receipts. |
| Supplier credits | Purchases | Credit a posted bill | `corrections` | `write_journals` | Code. | Works end to end in code | Direct expenses use their own reversal, not this document. |
| Parties | Parties menu | Customers, suppliers, statements, ageing | `ledger` organizations, statements | Company-wide master data. A limited vertical still cannot see another vertical’s documents. | Code. | Works end to end in code | The party list is not paged the way the invoice pilot is. Expenses download all of them. |
| Contacts | Contacts | Contact records | `contacts` | Company | Code. | Partial | Separate from the party books. |
| Banking | Banking menu | Accounts, transfers, statement import, reconciliation | `banking_http` | `read_ledger` / `write_journals`. A vertical bank book is labelled incomplete. | Code. Prior `banking` tests not run. | Partial | Statement import does not post. Cheques do not post. |
| Cheques | Banking → Cheques | Status register | Cheque tables | Company | Code and the accounting status note. | Partial | Does not pay an invoice. |
| Chart, periods, VAT codes, control accounts | Accounting menu | Maintain and map | `ledger`, `company_setup` | Accountants and administrators | Code. | Works end to end in code | VAT return filing is not built. |
| Journals | Accounting → Journal entries | Draft, post, reverse | `ledger::create_journal`, `post_journal`, `reverse_journal` | `write_journals`. Settlement journals redirect to the document. | Code. Widget coverage of the invoice list, not of journals, today. | Works end to end in code | `role_allows` is a shorter list than the Rust permissions. |
| Reports | Reports menu | Trial balance, P&L, balance sheet, cash flow, equity, transaction register, reconciliations | `reports`, `transactions_report`, `party_reconciliation`, `receivables` | Company-wide figures need every vertical | Code. | Partial | Transaction register uses `fetch_all` with no SQL limit (`transactions_report.rs`). |
| Projects | Projects, Operations, Reports → Job profitability | Open a job, see profit | `jobs::job_figures` | Vertical of the job | Code. Fixture not run today. | Partial | Three date bases. Profitability list is year-to-date unless changed. |
| Assets and fleet | Assets & Fleet, and Documents → Vehicles | Register, documents, renewals | `assets`, migrations `0041` | Document helper plus vertical | Code. Privacy test not run today. | Partial | No depreciation run. Several fleet items are `shown: false` and are not in the menu. |
| Staff and HR | Documents → Staff | Profiles and documents | `operations` | Personal and salary files use `document_access` | Code. | Partial | Attendance is `shown: false`. Payroll is not implemented. |
| Documents and renewals | Documents, Reminders | Upload, link, replace, remind | `attachments`, `assets` reminder loop | Download and review go through `document_access` | Code. | Partial | Reminders run only while the API process is up. No malware scan. |
| Import Hub | Import Hub, and Expenses → Import records | Upload, preview, review, accept, retry | `imports::post_approved`, `import_parse`, `expense_import` | Writers only | Code. Widget test not run today. | Partial | Confirm is a loop in the API. Preview must not post; expense confirm writes drafts only. |
| Settings, users, audit | Settings | Company profile, members, audit | `admin_http`, `audit` | Administrators; audit needs every vertical | Code. | Works end to end in code | Self-grant is rejected in the access design. Not re-tested today. |
| Sales returns | Sales → Credit notes | Credit a posted invoice | `corrections::post_customer` | `write_journals` | Code. | Works end to end in code | A posted invoice is not reversed as a raw journal. |
| Record removal | Delete draft / credit / reverse actions | Remove a draft or start the proper reversal | `removal` | Writers, company and vertical | Code. | Partial | Must not be used instead of the document reversal for FX. The journal screen now sends settlement journals to the document. |

Menu items with `shown: false` (attendance, fleet assignments, maintenance, renewals as their own items) are unreachable from the sidebar. Renewals are still reachable as documents and reminders.

Legacy paths: `/companies/{id}/invoices` remains for older clients. The retired `packaging/` launcher and its database port are described in the README as not this server. This audit did not start it.

---

## 3. Workflow traces

No disposable database was confirmed. PostgreSQL was not listening, and the workspace env is the staff database name. Write-path tests were not started. The traces are the code path. Outcomes that need a database are marked unverified.

### Sales invoice

1. Menu Sales → Sales Invoices builds `SalesScreen` with `invoiceListPilot` from `company.features` (`workspace.dart` `_page`, `auth_api.dart` `_company`).
2. If the flag is on and the area is invoices, `_load` calls `_openInvoiceList` (`sales_screen.dart`). That sets the list ready and calls `_loadList`, which GETs `companies/{id}/invoice-rows?limit=50`.
3. If the flag is off, `_load` first GETs organizations, accounts, the receivables control, tax codes, all invoices, all receipts, and the logo, then calls `_loadList` for `invoices` again.
4. Create draft: `sales_http::create_invoice` → `sales::create_invoice`. Issue: `sales::issue_invoice`, which posts one balanced journal inside the posting transaction. A number is taken in that transaction, not when the form opens.
5. Receipt: `sales_http::post_receipt` → `sales::post_receipt`. It rejects a cash account that is not money (`money_account_allowed` just before `post_customer_receipt_in_vertical_as_session`). `fx::finish_receipt` reads the cash journal date and posts the exchange difference on that date, in the same transaction.
6. Balance and ledger: invoice outstanding is total minus open receipt allocations minus credit allocations (`list_invoice_rows` SQL). The day book reads posted journals only (`reports::day_book`).
7. Correction: a credit note (`corrections::post_customer`), not a delete of the invoice journal. Receipt reversal: `sales::reverse_receipt` → `reverse_customer_receipt`, which sets `zoom.allow_settlement_reversal` and reverses cash and exchange (`0071_fx_settlement_reversal.sql`).
8. The journal screen shows **Open receipt** instead of **Delete** when `settlementDocumentKind` is set (`journals_screen.dart` `_settlementLabel`). The trigger `reject_generic_settlement_reversal` raises `settlement_journal_owned` otherwise.

Failure behaviour that is in the client: a second click of the same invoice-list read is not sent twice; a newer search wins; a lost edit is retried with the same key; company switch and dispose drop a late list (`sales_invoice_pilot_test.dart`, 14 passed). The database idempotency functions were not executed today.

**BHD example, unverified today.** The accounting status describes an invoice of `100.000` with no tax moving receivables and revenue by `100.000`, and amounts stored at scale 3 (`money.rs` rejects scale above 3). This audit did not post one.

**Foreign-currency example, unverified today.** `foreign_invoice_settles_in_bhd_at_two_rates` in `backend/tests/sales.rs` is the written case: a foreign invoice, two receipts at two rates, then reversal of only the first. The code path above is what that test calls. It was not run. The 23 Nov remediation note says a disposable run left cash Dr 25.900, receivables Dr 15.040, and the loss still posted, and that a generic reverse returned 409. That note is prior evidence, not a result from this audit.

**Reversal example, unverified today.** Same test and `reverse_customer_receipt`. Repeating the idempotency key returns the original reversal. A second key after success is `receipt_reversed`.

**Older client.** It never reads `invoice_list_pilot`, so it calls `/invoices` and then the editor catalogs. The server still answers. The flag does not turn the old route off, and it does not change posting.

### Purchase and expense

Purchases → Expenses builds `PurchasesScreen`. `_load` awaits accounts, every organization, tax codes, every bill, and control accounts before the expense page (`purchases_screen.dart` `_load`). The expense list itself is paged at 50 (`_expensePageSize`) only after that.

Enter and allocate: the expense body includes category, customer, activity, and job. Post: `purchases::post_expense`. Pay: `post_payment` after `require_money_account`. Correct: `reverse` on the expense, which includes the exchange journal. Reconcile: payables reconciliation is a report and does not post a clearing entry.

Import and manual expenses are not the same step. Manual post uses the purchase rules immediately. Import confirm calls `write_expense` only for rows `expense_hold` classifies as Write, and those rows are drafts (`imports.rs` around the `ExpenseHold::Write` branch). A paid row with an empty supplier and an invoice number, description, or non-zero total stays in review (`paid_expense_needs_payee_review` in `import_analyze.rs`). That is the same business rule only after a person posts the draft. Unverified on a file today.

### Import

Upload stores `import_files` and does not post. Identify and preview fill `import_documents` and `import_issues`. Re-analysis replaces staged documents. Accept runs `post_approved`. For expenses, rows in review are set back to pending and are not written. A clean row becomes a draft. Supplier-payment confirm does not call `post_payment`. Cancel mid-loop marks the session interrupted (`cancel_requested` in that loop).

The snapshot file lists 8,299 import documents and 24,192 import issues. If that copy is close to the staff database, Import Hub is a large read even when the user only wants expenses. Not re-counted today.

### Business Results

Assign on the document (activity or project on the line) → post the invoice or expense → open Business Results, which requires a group, activity, customer, or project → `report` starts a `REPEATABLE READ` transaction → detail rows use `confirmed_percent` and zero out asset lines → export sets the SQL limit to none (`page_bounds`: `if export { return Ok((None, 0)); }`).

The job screen can show lifetime or an As-of cash date while profit still includes later bills, depending on `FigureWindow`. Compare dates on the screen before comparing amounts. The fixture `invoice_project_summary_matches_the_job_and_the_ledger` was not executed. The 23 Nov note says a clicked job showed revenue 3000.000, cost 1000.000, profit 2000.000. That is prior evidence for the simple case only.

### Shared device

Staff A signs in. The browser writes the token to `sessionStorage` under `zoom-accounting-session`. The Windows exe does not. A slow invoice list is an abortable GET (`abortTrigger` in `sales_api.dart`). Sign-out (`home_screen.dart` `_signOut`) waits for `POST /logout`, then `_clearSession` clears the token and `sessionStorage` and drops `AccountingWorkspace`. Dispose calls `_abortList`. The widget test “a response after the screen closes is dropped” and “switching company drops the previous company's late rows” passed. The page key includes the company id (`KeyedSubtree` in `workspace.dart` `_content`), so a company change builds a new screen.

Not covered by that test: two real sign-ins; the browser Back button after sign-out; a non-pilot request, which is not aborted and only discarded if the widget is gone. Sign-out does not call `Navigator.popUntil`. Session expiry does (`_expired`). A route pushed on top of the shell (administration, group overview) is closed by Back before the sign-out button is visible. If staff A never signs out, staff B on the same Windows profile and the same Electron window inherits the session. That is the shared-device risk. No staff password was used.

### Documents and renewals

Upload checks PDF, JPEG, or PNG and stores `files/{company}/{attachment}`. Link the file to the parent document. Download calls `document_access::require` with `Download` (`attachments_http.rs`). Replace and archive keep the earlier file; an administrator replaces. The reminder loop in `serve` calls `process_due_reminders` and `process_due_obligations` every 15 minutes. If the API is stopped, no reminder is created. Dismiss or complete is a task update, not a deletion of the file. The helper is untracked (`document_access.rs`), so it is not in commit `2baaeb1`. The privacy HTTP test was not run today.

### Additional workflow: customer receipt reversal

Chosen because a foreign receipt is two journals, staff can open either from the journal list, and the books can still balance while the invoice is wrong. The invoice pilot does not touch this path. Evidence is the settlement trigger, `reverse_customer_receipt`, and the journal button that says Open receipt. The proving test was not run today. The 23 Nov note says the disposable database and a signed-in call both returned `settlement_journal_owned` for a generic reverse, and that a manual journal with no document still reversed. Unverified on the staff database.

---

## 4. Performance

Phases, from the code, not from a stopwatch this audit ran.

| Phase | What the current code does | Measured by this audit |
| --- | --- | --- |
| Cold launch | Flutter web inside Electron or the Windows exe. First paint is the shell, not data. | Not measured. |
| Sign-in | `POST /login`, then company list. Browser stores the token. | Not measured. A prior capture recorded three sign-in samples around 210–240 ms on a local test listener. Not repeated. |
| Home | Separate calls, including bank accounts, obligations, the asset dashboard, then day book and profit and loss for the same dates (`home_dashboard.dart` `_fetchSlice`). | Not measured. The same prior capture recorded 10 requests, about 38 KB, and about 485 ms. |
| Invoice list, pilot on | One `invoice-rows` request, limit 50. Editor data waits. | Widget-tested with a fake server, not timed. |
| Invoice list, pilot off | Catalogs, all invoices, all receipts, then the paged list. | Widget-tested. Not timed today. |
| Expense list | Full chart, all parties, all bills, then a page of 50. | Not measured. |
| Detail and editor | Invoice pilot loads support data on New or Edit. | Widget-tested: “New invoice loads the editor data it needs only then.” |
| Save and back | Draft save patches the row. Back keeps search and scroll. | Widget-tested. No database save. |

A list is usable in the pilot widget test when rows or a confirmed empty result are shown. A spinner is not treated as success there.

### What the flag selects

- Server: `ZOOM_INVOICE_LIST_PILOT=on` sets `features.invoice_list_pilot` true on every company in the session payload (`CompanyBody::new` in `api.rs`). It does not hide `/invoices` and it does not change SQL for posting.
- New client: `invoiceListPilot` true and area `invoices` uses `invoice-rows` and skips `_loadActivities` and the catalog preload (`sales_screen.dart` `initState` and `_load`).
- New client with the flag off, and any older client: the preload path. Filters, currency, order, and `read_ledger` are the same family of query parameters (`PageFilter` / `into_filter`) on both list functions. The row payload is narrower: list columns plus totals, not the full invoice document. Page size 50, order `created_at DESC, id DESC`. The totals still scan every matching invoice in that one query (the `totals` CTE in `list_invoice_rows`). There is no per-row HTTP call on the pilot list. PDF and attachments wait until the editor or the file action (`_showEditorFiles`).

### Prior timings, not this audit’s measurements

From `tmp/invoice_pilot/results/`, a staged Electron client built 24 Nov 2026 (`staff-release/build-info.json`), against `127.0.0.1:8083`, not port 8080. The measurement script refuses ports 8080 and 5432. Dataset described by the count file next to it: 273 invoices. This audit did not re-run it.

| Capture | Runs | What “done” means | Result |
| --- | --- | --- | --- |
| `final2-local.json` | 50 | Sales click to usable rows, pilot on, local | p50 133 ms, p95 198 ms, max 961 ms (the first sample). 1 list request, 16,852 bytes. |
| `final2-wan.json` | 50 | Same, with 40 ms delay added | p50 191 ms, p95 238 ms, max 1,021 ms. Same request count and size. |
| `release-local-on.json` | 5 | Flutter web release, viewer, pilot on | p50 210 ms, p95 280 ms. 1 list request, 2 requests in total. |
| `release-local-off.json` | 5 | Same client, pilot off | p50 284 ms, p95 370 ms. 2 list requests, 11 requests in total. |

Build mode for the release pair is recorded in the JSON as `flutter-web-release`. Device is this class of PC, not a staff workstation. Errors 0. Writes 0. These are before/after the flag on that listener only.

### Suspected bottlenecks, separate from those timings

- `lazy_pool` uses `max_connections(5)` (`backend/src/db.rs`). Day book, profit and loss, Business Results, and import confirm all use that pool. A long `REPEATABLE READ` report holds one connection until it finishes. Five concurrent heavy calls can make a save wait. Not observed live.
- Business Results export uses no SQL limit (`page_bounds`). The transaction register loads the range with `fetch_all` (`transactions_report.rs`).
- Expense open is sequential: parties, then bills, then the list. With the snapshot’s 286 organizations and 273 invoices, the invoice pilot removed this pattern for invoices only.
- The reminder loop and import parsing run in the same process. `spawn_blocking` is used for password hashing and some file review, so a large PDF can occupy a blocking thread. Not timed.
- Debug versus release of the staff API was not observable today. The 23 Nov note said a release binary was put on port 8080. That process was not running.

Real-device performance: unverified. No staff PC was set up.

---

## 5. Findings, fixes, and checks

### F1. The commit does not contain the system staff use

- What is wrong: `master` at `2baaeb1` plus a large uncommitted tree, including untracked migration `0071` and `document_access.rs`. Who: anyone who rebuilds, restores, or rolls back from git. Consequence: the rebuilt API will refuse a database that has later migrations, or an old binary will not serve the current schema (`startup_problem` refuses `pending`, `api_older`, and `mismatch`).
- Evidence: `git rev-parse HEAD`, `git status --short`. Level: reproduced.
- Severity: High. Recovery and rollback are unsafe until the tree that was tested is the tree that is stored.
- Smallest fix: review and commit this tree, or tag the exact candidate the 23 Nov note already built, and record the migration head beside it. Do not commit secrets. Effort: M, because the diff is the whole product since 7 Nov, not because the fix is a small patch.
- Check: a clean clone of that commit builds, `startup_schema` matches the migration files, and no required file is untracked.

### F2. Shared pool and heavy screens, which the invoice pilot does not fix

- What is wrong: five connections for every user. Home loads day book and profit and loss. Expenses load every party and every bill. Exports and the transaction register are uncapped. Who: everyone on that API, including someone only opening Sales. Consequence: an import or a wide report delays an ordinary save. The pilot only changes the Sales invoice GET.
- Evidence: `PgPoolOptions::new().max_connections(5)` in `lazy_pool`; `_load` in `purchases_screen.dart`; `_fetchSlice` in `home_dashboard.dart`; `page_bounds` when `export` is true; `fetch_all` in `transactions_report.rs`. Level: confirmed by code inspection. Live delay: requires verification.
- Severity: High. This is the shared-device wait, if the books are the size of the snapshot.
- Smallest fix: page the expense open the way invoices are paged; cap export with the same “too large” refusal other lists use; give reports a separate pool or a higher limit after measuring. Effort: M for the expense preload and the export cap. L if the pool change needs a load test.
- Check: with a disposable copy of the staff-sized data, open Expenses and time to first selectable row; start a Business Results export and a receipt save together; the save must not wait on the export. Do not use the staff database.

### F3. Project profit is not one number

- What is wrong: job figures and Business Results use different windows and different asset and split rules. Who: anyone comparing a project on the invoice, the job, and Business Results. Consequence: a decision about margin can use the wrong total while every screen is “posted, ex VAT”.
- Evidence: `FigureWindow` in `jobs.rs`; `asset_line` and `confirmed_percent` in `business_results.rs`. Level: confirmed by code inspection. The simple 2,000 case was not executed today.
- Severity: High for decisions, because the totals are money. The simple all-in-one-year expense case is consistent in the SQL and in the unrun test.
- Smallest fix: pass the same from/to into the invoice summary, the job, the list, and the export, and use one rule for assets and splits. Keep receipts out of profit. Effort: M.
- Check: the existing job fixture, plus one prior-year cost, one asset line, and one two-way split, on a disposable database. All four screens and the export show the same number for the same dates.

### F4. Historical one-sided exchange reversals are not repaired

- What is wrong: `settlement_one_sided_reversals` lists receipts, payments, and expenses whose cash journal and exchange journal were not reversed together. It does not update them. Who: the books, if any such row exists. Consequence: the invoice looks open or settled while the gain or loss is still in cash, and the trial balance can still balance.
- Evidence: `0071_fx_settlement_reversal.sql`, function `settlement_one_sided_reversals`. The new trigger blocks a repeat. Level: code confirmed. Whether staff rows exist: requires verification. A 23 Nov rehearsal on a copy reported a count of 0. This audit did not query.
- Severity: High if the count is not zero. The fix for new reversals is already in the migration. Rewriting old rows is a business decision.
- Smallest fix: read-only `SELECT COUNT(*) FROM settlement_one_sided_reversals(NULL)` on a backup or a disposable copy. If the count is not zero, an accountant decides the correcting documents. Do not auto-rewrite. Effort: S to count, M to correct if rows exist.
- Check: count is 0, or each returned document has a reviewed correction and the trial balance still balances.

### F5. Session token on a shared browser, and stale intent documents

- What is wrong: Electron is the Flutter web app. The token survives reload until sign-out. Staff who share a Windows profile share that window. `README.md`, `docs/SCOPE.md`, and `docs/ACCOUNTING_STATUS.md` still describe a smaller, older system (no FX, no assets, token never stored, migration 27). Who: the next person at the PC, and anyone deploying from the README. Consequence: a forgotten sign-out leaves the company open. A deploy done from the README misses the real schema.
- Evidence: `WebSessionStore` in `session_store_web.dart`; `AbsentSessionStore` in `session_store_io.dart`; `_signOut` / `_clearSession` in `home_screen.dart`. Widget tests for close and company switch passed. Level: code confirmed. A real two-user Back-button trial was not done.
- Severity: Medium. The API logout invalidates the server session when it succeeds. The local risk is a session left open, not a late invoice list painting the next user. The widget test shows that late list is dropped.
- Smallest fix: sign-out on a shared PC must be the habit until the shell locks; update the three docs to match the checkout; keep `popUntil` on sign-out as well as on expiry. Effort: S.
- Check: sign out, reload, and the login form is shown. Company A’s rows are not on company B. The README’s “not implemented” list matches the menu.

### What is already sound

- Posting is one transaction per document, with the actor taken from the session token.
- BHD scale is at most 3 in `money.rs`. Foreign cash and the exchange journal commit or roll back together, and the exchange journal is dated with the cash journal (`finish_receipt`).
- Customer receipts now call `money_account_allowed` before posting. Supplier payments already required a money account.
- The invoice list pilot’s client behaviour matches its tests: one list call, editor data on demand, late responses dropped, empty result confirmed.
- Startup refuses a schema that is behind, ahead, or checksum-mismatched (`startup_problem` plus the status check in `serve`).
- The service worker does not cache API responses (`desktop/web/zoom_service_worker.js`, `PRIVATE` path test).
- Company id stays in the URL from entry through post. A switched company builds a new page key, so the invoice list does not keep the previous company’s rows.

### Smaller gaps

| Item | Severity | Evidence level | Note |
| --- | --- | --- | --- |
| `role_allows` is behind the Rust permission list | Medium | Code | Posting of journals by a viewer still fails both lists. Document permissions exist only in Rust. |
| No row-level security | Medium | Code | A stolen `zoom_app` password reads every company. The API is not the only door. |
| Packaged default server | Medium | Code, `client/default-server.json` | The file is a non-loopback hostname, not `127.0.0.1`. The 23 Nov note said a fresh install used that default before settings were corrected. Staff profile was not the one installed. Do not publish an installer whose first launch is not the staff API. The hostname is omitted here. |
| Reminders die with the process | Low | Code | A stopped API creates no reminders. Offsets missed while stopped are not all back-filled. |
| Cheques, payroll, VAT return, stock, consolidation | Low as defects | Code and menu | They are absent on purpose. Do not describe them as working. |
| Intent file missing | Low | Search | `Zoom_ERP_Modular_Architecture_Plan.md` was not found. |

---

## 6. Roadmap

### Immediate

Depends on a backup before any staff migration or binary switch. Nothing in this audit changed ports 8080, 8090, or 5432. They were already stopped.

1. Read-only confirmation, on a copy if the staff server must stay untouched: migration head, failed migration count, and `settlement_one_sided_reversals`. Effort S. Rollback: none, it is a read.
2. Do not expand `ZOOM_INVOICE_LIST_PILOT` to other modules. Leave it on for Sales invoices only if the running server already has it on. Older clients keep working either way.
3. Cap Business Results export and stop the expense screen from loading every party and every bill before the first row. Effort M. Rollout: one API and one web build together, because the expense change is client and the export cap is server. Rollback: previous binary and previous web build. No migration required for those two changes.

### Next release

1. Store this working tree as the release commit, including `0071` and `document_access.rs`, after review. Effort M. Rollback of a bad commit is a revert, not a return to `2baaeb1` while the database is at 71.
2. One date window and one asset/split rule for project profit. Effort M. Needs the disposable fixture. Rollback is a code revert; it does not rewrite journals.
3. If the one-sided count is not zero, accountant-approved corrections. Effort M. Do not ship an automatic rewrite.
4. Align `role_allows` with `permissions_for`. Effort S. Test that a viewer still cannot post.
5. Replace the stale README and accounting status, and point the installer default at the staff server or force a first-run choice. Effort S. Do not overwrite `client/dist` until that choice is right.

### Later

Separate report load from the five-connection pool, move reminders out of the API process, add row-level security or an equivalent database grant review, and only then copy the invoice-list pattern to parties and expenses if a measurement shows those screens are still slow after the preload is gone. Effort L. Do not start this while F1 and F2 are open.

Client and server must ship together whenever the schema or a route changes. `serve` will not start on a mismatch, which is the right failure, and it means a partial copy looks like an outage. After staff have posted new transactions, rollback is restore-the-backup, not “run the old binary against the new schema.”

---

## 7. Verification appendix

Commands actually run:

```text
git rev-parse --abbrev-ref HEAD
master
git rev-parse HEAD
2baaeb10583acea77669ff3bc2ff0bcb3e6596dc
git status --short
git log -5 --oneline
```

Recent commits: `2baaeb1`, `ddbf3ba`, `604e30e`, `276ca88`, `39cb155`.

Listeners 8080, 8090, 8083, 8094, 5432, 5433, 8091: not listening. `GET http://127.0.0.1:8080/health`, `/db-health`, `/diagnostics`, and `GET http://127.0.0.1:8090/build-manifest.json` and `/downloads.json` failed with “Unable to connect to the remote server.”

```text
node -e  (summarise tmp/invoice_pilot/results JSON only)
final2-local n=50 p50=133 p95=198
final2-wan   n=50 p50=191 p95=238 rtt=40
release-local-on  p50=210 p95=280 runs=5
release-local-off p50=284 p95=370 runs=5
```

```text
cd desktop
flutter test test/sales_invoice_pilot_test.dart --reporter compact
14 passed, 0 failed
```

`flutter test` resolved the existing pubspec and downloaded packages into the pub cache. `desktop/pubspec.lock` was already staged before this audit. No application source, migration, flag, or database was edited.

Skipped, and why:

| Check | Why it was not run |
| --- | --- |
| `cargo test`, including `foreign_invoice_settles_in_bhd_at_two_rates` and the job-profit fixture | Those tests write a database. PostgreSQL was not listening. The staff database was not confirmed disposable. A backend compile was also avoided so a later start uses the tree as it is. |
| `scripts/Apply-Migrations.ps1`, backup, restore | They write. Out of scope for this audit. |
| Signed-in browser or staff PC | No server was running. The workspace rule is not to use the browser unless a local server is already up. Real-device times stay unverified. |
| Read of the staff schema | Would need a database password and a running server. Not required to finish the repository audit, and it was not available. |
| Full `flutter test` and a release build | Not needed. The invoice-list file is the relevant client check. |

---

## Recommendation

Do not expand the invoice pilot to other modules now. Fix the shared bottleneck first: the five-connection pool and the Home and Expenses screens that still load full catalogs and uncapped reports.

The pilot is a client choice, advertised by one server flag, between `invoice-rows` and the old invoice list. Posting, imports, day book, Business Results, and the pool are the same either way. An older client never takes the new path. The prior local measurement already shows the piloted list at about 130–210 ms on 273 invoices, while the code shows Expenses and Home still do the heavy work. The measurement that would change this choice is a timed Expenses open and a receipt save while a Business Results export or an import confirm is running, on a disposable copy of the staff-sized database. Until that exists, the code is enough to say the pilot is not the bottleneck.
