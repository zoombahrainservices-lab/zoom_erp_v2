# Zoom ERP architecture audit

Analysis only. No source file was changed by this audit, no commit was made, and no row in `zoom_accounting` was written. Runtime checks used the already-running local processes, read-only SQL, library tests that do not open a database, and one widget test. Ignored HTTP tests that write `zoom_accounting_test` were not started, because that database is shared and the workspace `.env` names the staff database `zoom_accounting`.

The audited behaviour is the dirty working tree on commit `2baaeb10583acea77669ff3bc2ff0bcb3e6596dc` (`2baaeb1`, “Record the pending remote-session migration and the restart-safe shared client.”, 7 Nov 2026). Accounting, imports, documents, jobs, and migrations `0029` through `0070` are staged and uncommitted. A clean checkout of that commit does not contain the system staff are running.

Reviews: accounting and PostgreSQL, access and document privacy, imports and background work, Flutter and API integration, deployment and recovery. The lead re-read the receipt reversal functions, the generic journal trigger, the exchange-journal insert, the journal screen’s Delete button, and the expense-import commit loop, and resolved one disagreement between the import review and the Flutter review.

## What was inspected

| Piece | Identity | How |
| --- | --- | --- |
| Git | `2baaeb1`, dirty index | `git rev-parse HEAD`, `git log -1`, `git status --short` |
| Staff API | `zoom-accounting-backend.exe`, pid 25012, `127.0.0.1:8080`, built 2026-11-22T11:02:57Z, build `0.1.0+2baaeb1058-modified-2d4e60d55987` | Process, `GET /health`, `GET /db-health`, `GET /diagnostics` (401) |
| Staff web | `preview_proxy.dart` on `127.0.0.1:8090`, serving `desktop/build/web`, client `1.0.3+3-2baaeb1058-modified-9b1fc3e3a964`, built 2026-11-23T06:49:43Z | HTTP `build-manifest.json`, `downloads.json` |
| Business database | Docker `zoom-accounting-postgres`, PostgreSQL 18.6, database `zoom_accounting`, migration head 70, 0 failed | Read-only `psql` |
| Test database | `zoom_accounting_test`, head 70 | Read-only counts and one `EXPLAIN` |
| Older verify copy | `zoom_accounting_restore_verify`, head 61 | Read-only counts. Not restored again |
| Other API | `zoom_accounting_backend-retest.exe` on port 8083, database `zoom_accounting_test` | Not the staff release |
| Attachment root | `%LOCALAPPDATA%\ZoomAccounting\attachments` (`ATTACHMENT_DIR` unset) | Read-only presence counts. File contents were not opened |
| Not running | Packaged launcher port 55432, `cloudflared` | Process and listener check |

Generated builds were not read as source. `client/dist` and `desktop/build/web` were identified by manifest and by whether the string `allocation-import` is present. Database dumps were not loaded. Uploaded documents were not opened. Old checklists were treated as leads and checked against this tree.

## How a user action moves

```
Flutter screen (one registry: desktop/lib/shell/zoom_navigation.dart)
  → page in AccountingWorkspace (desktop/lib/workspace.dart)
  → company id in the URL, vertical scope on the request
  → Rust HTTP handler
       access::scope reloads membership every call
       password::allows checks the Rust role list
       Scope::require_visible / require_writable checks verticals
  → one database transaction
       SECURITY DEFINER *_as_session
       actor comes from the session token, not from a caller-supplied user id
       inner function posts the journal, document, allocations, and idempotency key
       triggers lock posted rows and restrict control accounts
  → reports read posted journals and document functions
```

There is no row-level security. `ENABLE ROW LEVEL SECURITY` does not appear in `backend/migrations`. Privacy that the API enforces is not enforced for a direct `zoom_app` connection.

| Concern | Where it is enforced |
| --- | --- |
| Company and role | Rust, on every request. SQL `role_allows` is a shorter, older list and is what posting functions call. |
| Vertical and CR | Rust for reads. SQL `actor_for_scope` / `actor_for_row` for posting. A party is visible to a limited member only when its CR is bound to one of their verticals. |
| Personal and salary documents | Rust only, and only on some handlers. The asset-document list, get, renewal counts, and attachment download use it. Staff detail, reminders, OCR text, review, and export do not use the same predicate. |
| Amounts and open-item caps | Inside the SQL function: `scale(amount) <= 3`, `FOR UPDATE` on the invoice or bill, `allocation_exceeds_invoice`. |
| Foreign exchange | Rust plans the rate before the transaction. Cash journal and exchange journal commit or roll back together on the receipt and payment endpoints. |
| Transaction boundary | One transaction per post or document reversal. The exchange journal is a second journal in that same transaction. |
| Client-only checks | Navigation hides buttons. They do not grant or deny the API. |

Decimals are `numeric` with scale at most 3 fils and a 17-digit cap (`backend/migrations/0002_ledger.sql`). Rates are `numeric(24, 12)`. Rust rounds fils half away from zero. Accounting currency is BHD. A foreign amount is never given rate 1 unless that rate was entered. The last foreign unit takes the remaining BHD so the document clears exactly. Rates lock on issue.

## What is already working

Keep these. They are the reason the simple cases balance.

- A customer receipt and a supplier payment post one cash journal at the carrying amount and, when the rates differ, one exchange journal for `cash − carrying`, in the same transaction (`backend/src/fx.rs`, `backend/migrations/0051_currency_and_document_read.sql`).
- `reverse_customer_receipt` and `reverse_supplier_payment` reverse both journals (`backend/migrations/0054_fx_reversal_and_expense_settlement.sql` 132–142 and 202–211). The same idempotency key returns the original reversal. A second key after success raises `receipt_reversed` or `payment_reversed`.
- `reverse_direct_expense` also reverses `fx_journal_id` (`backend/migrations/0062_record_removal.sql` 360–378).
- VAT stays on the invoice when a receipt is reversed. Project profit uses revenue ex VAT. Recoverable input VAT is not a project cost. Receipts are not in the profit query, so a receipt changes cash and outstanding and leaves profit unchanged.
- The invoice Project Summary and an opened job both call `job_figures` with no date window (`backend/src/jobs.rs`). Flutter prints the server figures. It does not subtract them again.
- For a project whose lines are ordinary expenses, each 100% on that project, and inside the selected dates, the invoice sidebar, the job, and Business Results use the same attribution. The MIT Event case in `backend/tests/jobs.rs` (`invoice_project_summary_matches_the_job_and_the_ledger`) expects revenue `3000.000`, cost `1000.000`, margin `2000.000` before and after a 1,500 receipt. That test was not executed in this audit.
- Expense import and Import Hub are one screen and one API. Preview writes staging tables only. Confirmation of an expense writes a draft and does not post a journal. A row that still has a review is not written.
- Membership is reloaded every request. A removed member does not keep a cached scope. Missing vertical access is returned as not found.
- Posting resolves the user from the session token and rejects a viewer (`backend/migrations/0019_session_actor.sql`). The older “pass any user id” posting path is closed in this tree.
- Supplier payments refuse a cash account that is not bank or cash (`require_money_account`). Customer receipts do not yet use that helper.
- PostgreSQL, the API, and the gateway listen on `127.0.0.1`. `/diagnostics` is 401 without a session. Startup refuses a database that is behind the binary. Every referenced live attachment and import file was present on disk. Both business and test databases are at migration 70 with zero failed migrations.

## Workflows

### 1. Foreign-currency invoice, two receipts, reverse one

The document path is consistent and was not executed against a database. The ignored test `foreign_invoice_settles_in_bhd_at_two_rates` (`backend/tests/sales.rs` 1908–2474) encodes it. For USD 110.00 at 0.376 (BHD 41.360), then USD 40.00 at 0.380 and USD 70.00 at 0.370, the source expects:

| Moment | Cash 1000 | Receivable 1200 | Gain 4900 | Loss 6900 | Foreign outstanding |
| --- | --- | --- | --- | --- | --- |
| After both receipts | Dr 41.100 | cleared | Cr 0.160 | Dr 0.420 | 0.00 |
| After reversing only the first receipt, same key twice | Dr 25.900 | Dr 15.040 | absent | Dr 0.420 | 40.00 |

Sales and VAT stay. The second call must add no journal. A balanced trial balance is not the check. The second receipt’s exchange journal must stay posted.

That is what `reverse_customer_receipt` does. The journal screen does not. **Delete** on a posted journal calls the generic reversal (`desktop/lib/journals_screen.dart` 1308–1317). For `source_kind = customer_receipt` or `supplier_payment`, `protect_sales_journal_reversal` marks the document reversed and releases allocations (`backend/migrations/0062_record_removal.sql` 253–297). It does not read `fx_journal_id`. The exchange journal is inserted with no `source_kind` (`backend/migrations/0051_currency_and_document_read.sql` 501–517), so the generic reversal accepts it on its own.

Staff who use **Delete** on the cash journal restore the invoice and the foreign outstanding, and leave the realized gain or loss, and the cash it posted, in the books. The receipt is then `reversed`, so the receipt screen cannot finish the exchange reversal. Staff who delete the exchange journal first remove the gain or loss while the receipt stays posted. A later receipt reversal then stops on `already_reversed`, and the foreign amount stays settled. The trial balance can still balance.

Retry of the document endpoint is safe. Retry of the journal **Delete** is not a substitute for it.

### 2. MIT Event profit

Expected profit is BHD 2,000 from BHD 3,000 revenue and BHD 1,000 eligible cost. A receipt must move cash and outstanding and leave profit at 2,000.

| Surface | What it asks | Simple case |
| --- | --- | --- |
| Invoice Project Summary | `GET .../invoices/{id}/project-summary` → `job_figures` with no from/to | Lifetime posted attribution |
| Opened job | `GET .../jobs/{id}` → the same `job_figures` | Same lifetime figures |
| Operations → Job profitability, and Reports → Job profitability | Same `JobsScreen`, `from` = 1 January this year, `to` = today | Year-to-date only |
| Business Results and its Excel/PDF | `ATTRIBUTION`, then `confirmed_percent`, `REPEATABLE READ` | Same posted lines when each line is 100% on one project and is not an asset |

There is no menu named Operations → Jobs. Projects → Projects opens the job list without dates. Opening a job from the profitability list drops the dates and shows lifetime figures again.

The four surfaces agree at BHD 2,000 when every cost is an ordinary recoverable expense, each allocation is 100% on that project, and every posting falls inside the profitability list’s year. The receipt is not in `ATTRIBUTION`. This equality was read from the SQL and from the test’s expected tuple. It was not loaded from `zoom_accounting`.

They diverge in three cases that are in the current code:

- A posting dated before 1 January changes the profitability list and does not change the invoice sidebar or the opened job.
- The job screen’s “As of” date filters cash only (`desktop/lib/job_workspace.dart` 144–167, `backend/src/jobs.rs` 1574–1610). A bill after that date still counts in job profit. Business Results for a range ending that day excludes it.
- An asset line stays in job cost and is forced to zero on Business Results (`backend/src/business_results.rs` 249–260). A line split two ways with no joint allocation is included on the job and gets `confirmed_percent` 0 on Business Results.

Cost is not a separate “eligible” field. Recoverable VAT is excluded. Non-recoverable VAT is included. The label still says “posted, ex VAT”.

### 3. Expense PDF through both entry points

Purchases → Expenses → Import records opens Import Hub with the type locked to expenses (`desktop/lib/purchases_screen.dart` 4644–4651). Import Hub opens the same `ImportScreen` and the same `companies/{companyId}/imports` API. There is no second expense parser.

| Step | Database effect |
| --- | --- |
| Upload and preview | `import_files`, `import_sheets`, `import_documents`, `import_issues`. No `direct_expenses`, no journal. Re-analysis deletes the staged documents and mints new idempotency keys. |
| Party or amount edit | Updates that staged row and sibling rows with the same party name. |
| Validate | Rewrites issues. A review is not a blocking error, so the session can become `validated`. |
| Confirm | Rows with a `review` issue are set back to `pending` and `write_expense` is not called (`backend/src/imports.rs` 1763–1780). Other rows become drafts. Drafts are not posted. |
| Supplier payments | Confirm sets the session `approved` and does not call `post_payment`. Posting is a later step and requires one posted bill. |

The lead re-read confirmed the disagreement between the two reviews. An unaccepted `total_difference` is not saved. The session is not aborted, because both session stops are guarded by `!expense_import` (`backend/src/imports.rs` 1702–1716). If another row is clean, the notice is “Imported N draft expenses. They are saved. They are not posted.” `N` does not include the pending row. If the mismatched row is the only row, the API returns 422 and the client shows the error.

Where each sample first goes wrong:

- Wrapped supplier name: the parser (`backend/src/import_parse.rs` 1911–1916 and 2190–2197). The note is copied onto the analysis. It is not an `import_issues` row, so confirm does not skip the row once the ordinary party review is cleared.
- Repeated party: the matcher (`backend/src/imports.rs` 3623–3641). One confirmation is copied onto every staged row with that name. A new party is created once, and only with a billing address.
- Mismatched total: validation (`backend/src/imports.rs` 3338–3369), not the parser. The row is skipped on confirm.
- Blank supplier on a paid row: the parser leaves the party empty, and the paid-payee rule is `optional` (`backend/src/import_analyze.rs` 1954–1956). No review is raised. The draft is saved with no payee.

A 22 Nov 2026 recount of the staff PDF, recorded in an earlier session and not repeated today, reported 510 expenses, 0 forbidden wrapped fragments, 0 file-total reviews, 148 party reviews, 362 blank payees, and 108 wrap notes. The fragment and round-off mechanisms are still present and covered by unit tests. The blank-payee and non-blocking wrap behaviour are still present. The staff PDF was not opened in this audit.

### 4. Restricted staff or vehicle document

Upload of a personal or salary type requires `manage_documents` (company administrator). The file is stored as `files/{company}/{attachment_id}` after a PDF/JPEG/PNG check. Download checks the parent document, the personal or salary flag, and `download_documents`. A viewer reaches only their own staff file. The asset-document list, its search, direct get, and renewal counts share that filter. Search does not look at OCR text.

The same document is not protected on every other surface. Staff get by id ignores vertical and returns the personal-document checklist. Reminder tasks are written by a synthetic administrator and titled with the document type and the person’s name. OCR text is stored without a sensitivity flag and can be read by any accountant who has the reading id. Review by id does not call the read check. Export by id does not call the vertical check. Staff and company documents are stored with `vertical_id` null, so the records list and the download URL disagree about who may see them.

An isolated restore, as the scripts are written, can prove that a dump plus the sidecar files match attachment and stamp checksums in `zoom_accounting_restore_verify`. It does not copy those bytes back to the directory the API reads, it does not compare membership or personal/salary flags, and it does not include `import_files`. The newest backup is `zoom_accounting-20261118-111850`: 9 file keys against 10 live references, and the leftover verify database is at migration 61. Live check, read-only: 10 referenced attachment and stamp paths exist, 0 missing; 24 import-file rows exist on disk, 0 missing. This audit did not run `Verify-Restore.ps1`.

### 5. Release visible to staff

| Layer | Stamp |
| --- | --- |
| Browser on port 8090 | Web client built 23 Nov 2026. `main.dart.js` contains `allocation-import`. |
| API on port 8080 | Debug binary built 22 Nov 2026, before migration 70. `allocation-import` and `0070_logistics` are absent from the exe. |
| `zoom_accounting` | Migration head 70, 0 failed. |
| Login-page installer | `downloads.json` offers setup 1.0.2. `ZoomAccounting-Client-Setup-1.0.3.exe` is in `client/dist` and is not listed. Its web assets were built 16 Nov 2026. |

`schema.status = api_older` is allowed to serve (`backend/src/diagnostics.rs` 125–142). The current process was not restarted after migration 70, so it did not even log that warning. No signed-in workflow was run. Login would write a session row.

Verification split:

- Source: release scripts, startup rules, backup and restore scripts, route list, posting and privacy code.
- API, unauthenticated: `/health` and `/db-health` returned 200. `/diagnostics` returned 401. Gateway manifests were read over HTTP.
- Widget test: one import-screen test passed. It shows the shared expense columns. It does not cover a wrapped name, a repeated party, or a mismatched total.
- Library tests: 3 access tests and 3 password tests passed.
- Real UI: not driven. No browser session. No Flutter Windows session.

## Findings

### ACC-01 — Journal Delete reverses a foreign receipt or supplier payment without the exchange journal

- Priority: P0
- Evidence: Confirmed in code. The lead re-read the functions below. Not reproduced on a database.
- Where: `desktop/lib/journals_screen.dart` 1308–1317. `backend/migrations/0062_record_removal.sql` 253–297. Contrast `backend/migrations/0054_fx_reversal_and_expense_settlement.sql` 132–142 and 202–211. Exchange insert with no `source_kind`: `backend/migrations/0051_currency_and_document_read.sql` 501–517. Expense reversal does include the exchange journal: `0062_record_removal.sql` 360–378.
- Workflow: foreign-currency receipt or supplier payment, reversed from the journal screen.
- Consequence: receivables or payables are restored and the realized gain or loss stays in cash. The document screen can no longer complete the reversal. Deleting the exchange journal first blocks the document reversal and leaves the foreign amount settled. The trial balance can still balance.
- Fix: reject a generic reversal of `customer_receipt`, `supplier_payment`, and of an exchange journal, unless the document function has set a transaction flag. That function already reverses both journals. Keep `reverse_direct_expense` as it is.
- Proving test: on `zoom_accounting_test` only, extend `foreign_invoice_settles_in_bhd_at_two_rates`. After the two receipts, `POST /journals/{fx_journal_id}/reverse` and `POST /journals/{receipt_journal_id}/reverse` are rejected and the balances are unchanged. The receipt reverse endpoint still produces the “after” row, and the same key a second time adds no journal.

### DEP-01 — The staff browser calls a route the running API does not contain

- Priority: P0
- Evidence: Confirmed in code and observed on the running local release. The screen was not clicked.
- Where: `backend/src/project_allocation_import.rs` 33–47. Served client `desktop/build/web/main.dart.js`. Running binary `backend/target/debug/zoom-accounting-backend.exe`.
- Workflow: project allocation import from the browser on port 8090.
- Consequence: the page posts to a route this process does not implement. The same process was built before migration 70 and before later edits to jobs, imports, and purchases. A restart of this exe would still be an older API against schema 70.
- Fix: rebuild the API from this tree and restart it before serving this web build. Refuse to listen when schema status is `api_older` or `mismatch` (`backend/src/diagnostics.rs` 125–142, `backend/src/lib.rs` 127–138).
- Proving test: after restart, a signed-in `GET /diagnostics` shows schema `current`, expected version 70, and the build id printed in the process log. `POST /companies/{id}/jobs/{id}/allocation-import/preview` with a fixture returns a review, not 404.

### ACC-02 — Document privacy is not the same check on every surface

- Priority: P1
- Evidence: Confirmed in code. The asset-list and vertical unit tests passed. The HTTP matrix was not run.
- Where:
  - Staff get ignores vertical and returns the personal checklist: `backend/src/operations.rs` 593–608 and 1874–1895. The list does filter, at 1930–1932.
  - Reminder titles: `backend/src/assets.rs` 1480–1487 and 4323–4490, listed by `backend/src/record_notes.rs` 554–600.
  - OCR text by id, no sensitivity column: `backend/src/assets.rs` 2870–2935.
  - Review, archive, hold, and export skip the read predicate: `backend/src/assets.rs` 2021–2161, `backend/src/operations.rs` 2765–2813.
  - Staff and company documents are stored with a null vertical: `backend/src/assets.rs` 2249–2252. The records list then uses the staff member’s vertical instead (`operations.rs` 2680–2693).
  - Asset report totals ignore vertical: `backend/src/assets.rs` 1735–1762.
  - No row policy, and `zoom_app` can select document text and database-mode file bytes: `backend/migrations/0041_assets_fleet.sql` 900–914, `0051_currency_and_document_read.sql` 529–548, `0010_payables.sql` 1986–1987.
- Workflow: restricted staff or vehicle document, from upload through reminder, search, and download.
- Consequence: an accountant or viewer who is correctly omitted from the document list can still learn the person, the document type, and the expiry from a reminder or from staff get, can read OCR text if they have the reading id, and can confirm or reject the document by id. An administrator can export a file the attachment URL would refuse. A stolen database login or a copy of the attachment directory bypasses the API checks. Fleet list search does not search OCR text, so that particular leak is not through the search box.
- Fix: one helper that requires company, vertical, personal, salary, and own-staff, and call it from get, download, review, archive, hold, export, reminders, and reading text. Store the staff member’s vertical on the document. Do not put the personal title in the activity summary.
- Proving test: on `zoom_accounting_test`, an accountant limited to one vertical receives 404 for another vertical’s staff get, for `GET /document-readings/{id}` of a personal file, and for `POST .../review` of that file. `assigned=all` does not contain the passport title. Roll the transaction back. Do not create users in `zoom_accounting`.

### REC-01 — Backup cannot put bytes, metadata, and permissions back into service together

- Priority: P1
- Evidence: Confirmed in code for the scripts. Live file presence was a read-only count. The restore script was not executed.
- Where: `scripts/Backup-Database.ps1` 41–173. `scripts/Verify-Restore.ps1` 24–193. `backend/src/attachments.rs` 89–107 and 100–106. `README.md` 159–171.
- Workflow: recover a restricted document after disk loss.
- Consequence: the dump holds membership and document flags. The sidecar holds filesystem attachment and stamp bytes. Nothing copies those bytes back to the directory the API reads, and the verify script does not count roles or personal/salary flags. Import originals are outside the backup: `import_files` stores a hash and a size, and the bytes live under `attachments/imports`. The newest backup is one file and nine migrations behind the live database. Today the live bytes are all present, so this is a recovery gap, not a current missing file.
- Fix: include `import_files` in the manifest. Add a restore that loads a chosen dump into a new database and the manifest into a new attachment directory, then compares checksums, membership, and sensitivity flags. Take a backup after migration 70 before the next release. Do not point that rehearsal at `zoom_accounting`.
- Proving test: `Verify-Restore.ps1` against a fresh backup prints `restore_verified=yes` and equal membership and sensitivity counts. A second API on another port downloads one known file with the original SHA-256.

### IMP-01 — A paid expense with a blank supplier can be saved, and a wrapped name does not block confirm

- Priority: P1
- Evidence: Confirmed in code. The blank-payee and wrap-note counts on the staff PDF are reported from 22 Nov 2026 and were not recounted.
- Where: `backend/src/import_parse.rs` 1735–1752, 1911–1916, and 2190–2197. `backend/src/import_analyze.rs` 185–192 and 1954–1956. `backend/src/imports.rs` 3490–3493, 1763–1769, and 4832–4837. `desktop/lib/import_screen.dart` 933–980.
- Workflow: expense PDF from either entry point.
- Consequence: a Paid row whose supplier was not placed in the party column becomes a draft with no payee. A supplier assembled from a wrapped line can be confirmed once the ordinary party review is cleared. A real total mismatch is skipped, but if other rows are clean the success sentence does not mention the skipped row. Staff can believe the whole file was saved.
- Fix: raise a review for an empty payee on a paid expense that has an invoice number, a description, or a non-zero total. Raise a `wrapped_party` review that stays until that row’s party decision is confirmed. Count pending rows in the notice, and do not use the success sentence when any selected row was left pending.
- Proving test: a paid row with an empty party and invoice `FIL-BLANK` produces a party review and zero `direct_expenses` after commit. A workbook that carries the wrap note stays `pending` for that row. A file with one `total_difference` row and one clean row reports both outcomes.

### FLU-01 — The client can show success, or drop edits, without a completed save

- Priority: P1
- Evidence: Confirmed in code. Not reproduced in the running UI.
- Where:
  - Company or page changes discard an open invoice, expense, or payment. `ZoomUnsavedGuard` is never constructed. Journal entry is the screen that reports unsaved work. `desktop/lib/work_context.dart` 110–171, `desktop/lib/ui/zoom_record_form.dart` 415 and 568–597, `desktop/lib/journals_screen.dart` 196–219.
  - A banking success line is not cleared when a later command fails: `desktop/lib/banking_screen.dart` 628–658 and 1139–1154.
  - “Expense draft saved.” remains when the later job link throws. “Draft saved.” remains when a stamp or signature fails: `desktop/lib/purchases_screen.dart` 1588–1822, `desktop/lib/sales_screen.dart` 3113–3544.
- Workflow: company switching, draft editing, banking reversal, expense and invoice save.
- Consequence: staff lose an unsaved invoice or payment with no warning. The other company’s books are not written. A later failed banking command can still show the previous success sentence. A draft can exist without the project link the screen implied had been saved. Posting is refused when the expense job link failed, so that case does not by itself post a journal.
- Fix: use `ZoomUnsavedGuard` on the sales, purchase, banking, and import editors. Clear the success line at the start of every write. Set the success sentence only after the job link, stamp, and attachment have finished.
- Proving test: a widget test that types into a new expense, switches company, and expects the unsaved dialog. A second test with a 200 on `POST expenses` and a 422 on the job link expects the error and no unqualified “Expense draft saved.” A third sets a successful bank reversal and then a 422, and expects `banking-status` to be absent.

### ACC-03 — Job profit is one formula on the simple case and three formulas after that

- Priority: P2
- Evidence: Confirmed in code. The MIT integration test and Business Results were not executed.
- Where: `backend/src/jobs.rs` 139–157, 1563–1635, and 2378–2493. `desktop/lib/jobs_screen.dart` 98–100 and 131–138. `desktop/lib/job_workspace.dart` 144–167 and 481–496. `backend/src/business_results.rs` 249–288 and 1184–1238.
- Workflow: MIT Event, and any project compared across the invoice sidebar, the job, the profitability list, and Business Results.
- Consequence: staff can see two profits for one project when a cost is in another year, when they use As of, when a cost is an asset, or when a line is split two ways. The receipt still does not change profit on any of these paths.
- Fix: pass the same date window into `job_figures`, the line list, and Business Results, and show that window on the invoice panel. Use one rule for assets and for ambiguous splits. Keep receipts out of income.
- Proving test: the existing MIT test, plus `GET /business-results?job_id={mit}&from=2026-01-01&to=2026-03-31` and `export=true`, both `attributed_profit` `2000.000` before and after the 1,500 receipt. Add one prior-year cost, one asset bill, and one two-way split, and assert the sidebar, the opened job, the list, and the export show the same number for the same window.

### ACC-04 — A customer receipt can debit an asset that is not cash or bank

- Priority: P2
- Evidence: Confirmed in code. The supplier-payment widget test was not re-run.
- Where: `backend/migrations/0007_sales.sql` 1249–1257. Supplier payments call `require_money_account` at `backend/src/purchases.rs` 1206 and 3270–3322.
- Workflow: customer receipt.
- Consequence: an API receipt can debit equipment or inventory and credit receivables. The payment screen no longer offers that mirror.
- Fix: call `require_money_account` before `post_customer_receipt`.
- Proving test: a receipt to equipment is rejected. A receipt to the cash account still posts one journal.

### ACC-05 — Realized exchange can be dated on a different day from the cash

- Priority: P2
- Evidence: Confirmed in code.
- Where: `backend/src/fx.rs` 1040–1074. Cash journal date: `backend/migrations/0007_sales.sql` 1302–1310.
- Workflow: foreign receipt or payment with a settlement-rate date other than the money date.
- Consequence: an as-of report between those dates shows the cash without the gain or loss. Both journals still commit or roll back together.
- Fix: post the exchange journal on the receipt or payment date. Keep the rate date on the settlement slice.
- Proving test: one receipt whose dates differ. An as-of on the day before the receipt shows neither journal.

### IMP-02 — Import identity, OCR limits, and reminders

- Priority: P2
- Evidence: Confirmed in code. The ignored import tests were not re-run. Tesseract was not probed.
- Where:
  - Re-analysis mints a new idempotency key, and a blank invoice is identified as `row-N`: `backend/src/imports.rs` 687–724 and 6973–6997.
  - Scanned PDFs OCR at most 8 pages and reject more than 30: `backend/src/import_parse.rs` 1205–1232.
  - The reminder loop is inside the API process: `backend/src/lib.rs` 161–171. A long outage drops missed asset offsets on purpose (`backend/src/assets_rules.rs` 336–354). Obligation reminders, including expenses, insert every offset that is already due, once each.
  - Vehicle batch upload does not call the local model: `backend/src/assets.rs` 2735–2769. Rules still reject an incomplete licence, policy, or inspection.
- Workflow: expense re-import, scanned PDFs, vehicle upload, document reminders.
- Consequence: a second import of a blank-invoice row can create another draft if the row number shifts. Pages after the eighth scanned page never become expenses. While the API is stopped, no reminder is created. A photographed vehicle file is accepted only when OCR and the rules extract the required fields. The model is not asked, which avoids a guessed plate and also means a ready model probe is not evidence that the batch reader used it.
- Fix: keep the idempotency key when the file hash and source key are unchanged. For a row with no invoice number, duplicate on date, category, amount, and description. OCR every page up to the 30-page cap, or name the skipped pages before any row is saved. Record the scheduler’s last success and show the gap. State on the vehicle batch response that inference was not run.
- Proving test: the existing `expense_duplicate_tests`, plus one ignored test that commits `row-52`, re-analyses, and shows whether a second draft appears. A nine-page image PDF asserts the ninth page is listed. `notice_offset` past both 60 and 30 days returns only the current offset.

### FLU-02 — Two entry points that look like the same record

- Priority: P2
- Evidence: Confirmed in code. One widget test passed for the shared expense columns.
- Where: supplier payment from the transaction register drops `recordId` (`desktop/lib/transactions_report_screen.dart` 394–395, `desktop/lib/workspace.dart` 607–626, `desktop/lib/purchases_screen.dart` 316–317). The transaction contact search passes `role: ''` (`transactions_report_screen.dart` 556–571), so the Customer/Supplier subtitle is not shown. The Result cell of an import shows only the first issue (`desktop/lib/import_screen.dart` 2747–2757).
- Workflow: supplier payments, transaction register, expense import review.
- Consequence: choosing a supplier payment opens the payment list, not that payment. A new payment from that list is a new post if the idempotency key is new. A party that is both customer and supplier is labelled like a customer. A row with a party review and a total mismatch shows one of them in the table. The sections below the table list both.
- Fix: pass `recordId` through for `supplier-payments`. Pass `role: 'all'` on the transaction register. Show every issue in the Result cell.
- Proving test: a workspace widget test loads `supplier-payments/{id}`. The existing party-search test pattern expects “Customer and Supplier” when the role is `all`.

### DEP-02 — Reports and PDF inflate

- Priority: P2
- Evidence: Confirmed in code. One small `EXPLAIN` was run on `zoom_accounting_test` only.
- Where: business-results export uses `LIMIT NULL` (`backend/src/business_results.rs` 1419 and 1628–1641). The transaction register loads the range with `fetch_all` and no SQL limit (`transactions_report.rs` 482–506). PDF inflate checks the 40 MiB cap after `read_to_end` (`import_parse.rs` 2564–2571). The staff API is the debug binary (`scripts/Zoom-Server.ps1` 74–76).
- Workflow: business results export, transaction register, compressed PDF import.
- Consequence: a long range is loaded into the API process before it is sliced. A highly compressed stream can allocate past the cap before it is discarded. The debug binary is what staff are calling.
- Fix: use the same 10,000-row refusal and a SQL limit that the sales and receivables exports already have. Stop the PDF decoder at the cap. Serve `cargo build --release`.
- Proving test: `EXPLAIN (ANALYZE, BUFFERS)` on a scratch copy with more than 10,000 journals, and a request that returns `export_too_large` without holding the full set. Do not run that against `zoom_accounting`.

### ACC-06 — SQL role list is behind the Rust role list

- Priority: P2
- Evidence: Confirmed in code. `cargo test --lib password::` passed. The SQL function was not executed. The old “viewer posts by supplying a user id” failure is closed in `0019_session_actor.sql` and in `backend/tests/posting_authority.rs`. That test was not re-run.
- Where: `backend/migrations/0019_session_actor.sql` 76–88. `backend/src/password.rs` 96–137.
- Workflow: any future privileged function that asks for a document or audit permission.
- Consequence: viewer posting still fails, because both lists include `write_journals` for administrator and accountant only. `view_personal_documents` and `view_audit` exist only in Rust. A new SQL function that asks for those names will reject a company administrator after the API has allowed the role.
- Fix: replace `role_allows` so it matches `permissions_for`, and test that the two lists are equal. Keep the document checks in the queries as well.
- Proving test: `role_allows('company_administrator', 'view_personal_documents')` is false today and must become true. `role_allows('viewer', 'write_journals')` must stay false. Re-run `posting_requires_the_login_session_not_a_supplied_user` on `zoom_accounting_test`.

### Smaller gaps

| Id | Priority | Evidence | Where | Consequence | Fix |
| --- | --- | --- | --- | --- | --- |
| A2-08 | P2 | Confirmed in code | `operations.rs` 648–671 and 917–946 | Attendance and hand-authored obligations are visible to every member with `read_ledger`. | Filter by the staff member’s vertical. |
| A2-09 | P2 | Confirmed in code | `imports.rs` 144–160 and 2195–2217 | An import original has no personal/salary class. Another importer in that vertical can download it. | Apply the document check, or limit download to the uploader, before this path is used for identity documents. |
| A2-12 | P2 | Confirmed in code | `ledger_http.rs` 154–215 | Company audit shows the id of a personal document the accountant cannot open. The file is not in the event. | Redact `asset_document` events unless the document check passes. |
| FLU-03 | P3 | Confirmed in code | `sales_screen.dart` 1680–1681 | A non-503 receipt-reversal error drops the idempotency key. The database still refuses a second reversal once the first succeeded. | Keep the key until the operation status says it was not recorded. Show “Deleted.” only when the returned state is `reversed`. |
| A2-11 | P3 | Confirmed in code | `operations.rs` 2705–2737 | A personal reference is masked on one list and full on get, for a caller who may already see the document. | Use one display rule. |
| DEP-03 | P1 for the installer, separate from the browser | Confirmed in code and by `GET /downloads.json` | `scripts/preview_proxy.dart` 79–88 | The login page offers setup 1.0.2. The 1.0.3 installer and the 23 Nov web build are different clients against one API. | Publish the installer built from the same web output the gateway serves. |
| OPS-01 | P3 | Confirmed in code | `deploy/Caddyfile` 10–19 | The unused Caddy file proxies a shorter path list than the Dart proxy that is actually listening. | Generate both from one route list, or remove the unused file. |
| OPS-02 | P3 | Read-only count | `attachments.rs` 1290–1322 | 13 files under `files/` are not referenced. All 10 referenced keys exist. | Review the unlisted-file report before deleting anything. |

DEP-03 is a release mismatch staff hit if they install from the login page. It is listed here so it is not lost beside the browser/API mismatch in DEP-01. Fix it in the same release as DEP-01.

## Previously reported failures

| Earlier report | Status on this tree |
| --- | --- |
| Viewer could post by passing a user id | Closed in code. `post_journal_as_session` uses the session token and `role_allows`. `backend/tests/posting_authority.rs` encodes the denial. Not re-run today. |
| Deferred control-account trigger exempted every posting function because `current_user` inside it is the owner | Closed in code. `backend/migrations/0024_control_account_sources.sql` tests `session_user`. |
| `zoom_app` could not reserve a supplier-payment idempotency key | Closed for create and post. `reserve_purchase_idempotency_as_session` is granted to `zoom_app`. The journal-screen reversal gap in ACC-01 is still open. |
| Supplier payment offered receivables | Closed in code by `require_money_account`. The widget test was not re-run. Customer receipts were not given the same rule (ACC-04). |
| Wrapped fragments became their own parties, and file totals failed on a signed round-off | Closed in the parser tests and in the 22 Nov recount (0 forbidden fragments, 0 file-total reviews). Not recounted today. A genuine remaining difference still raises a review and is not written. |
| Import auto-detect filed the wrong module | Rules are implemented in `backend/src/import_filing.rs` 100–178. The ignored test `import_auto_detect_files` was not run. Not closed by a fresh execution. |
| Vehicle document reading | Rules reject an incomplete paper. The batch HTTP path does not call the local model. A specific wrong plate was not reproduced. |
| 362 blank payees and 108 wrap notes | Still open. IMP-01. |

Features that exist only as a plan are not in the running tree. The external Cloudflare tunnel is a placeholder (`REPLACE_WITH_TUNNEL_ID`) and was not running. Treating `api_older` as a hard stop is a recommendation, not current behaviour.

## Commands and results

Repeat these without pointing a migrate, restore, or ignored test at `zoom_accounting`.

```text
git rev-parse HEAD
2baaeb10583acea77669ff3bc2ff0bcb3e6596dc

GET http://127.0.0.1:8080/health          200 {"status":"ok"}
GET http://127.0.0.1:8080/db-health       200 {"status":"ok"}
GET http://127.0.0.1:8080/diagnostics     401
GET http://127.0.0.1:8090/build-manifest.json
  client_build=1.0.3+3-2baaeb1058-modified-9b1fc3e3a964
  built_at=2026-11-23T06:49:43Z
```

API log: `build=0.1.0+2baaeb1058-modified-2d4e60d55987`, `built_at=2026-11-22T11:02:57Z`, `database=zoom_accounting`.

`findstr /C:allocation-import` on the running exe: not found. On `desktop\build\web\main.dart.js`: found. `findstr /C:0070_logistics` on the exe: not found. Schema query: business and test databases `head=70 count=70 failed=0`. Restore-verify database `head=61`.

Live attachment count, read-only: referenced 10, present 10, missing 0. Import rows present 24, missing 0. Newest backup overlap: live 10, backup 9, only on the live disk 1. `files/` on disk 23, unreferenced 13.

```text
cargo test --lib access::
3 passed; 0 failed (views_parse_strictly, selected_members_never_see_unassigned_or_other_verticals, complete_books_need_all_verticals)

cargo test --lib password::
3 passed; 0 failed (company_permissions_are_explicit, rejects_short_and_oversized_new_passwords, uses_the_owasp_argon2id_minimum)

flutter test test/import_screen_test.dart --name "import hub expense type uses the same review"
00:01 +1: All tests passed!
```

`EXPLAIN` of an invoice date sort on `zoom_accounting_test` was a sequential scan of 26 rows. That database has 26 sales invoices, 19 supplier bills, 10 direct expenses, and 235 journal lines. It is too small to judge a production plan.

Not run, and why:

- `foreign_invoice_settles_in_bhd_at_two_rates`, `invoice_project_summary_matches_the_job_and_the_ledger`, `import_auto_detect_files`, `posting_requires_the_login_session_not_a_supplied_user`, and the other ignored HTTP tests. They write `zoom_accounting_test`, and the workspace env names `zoom_accounting`. The tests abort unless the database name is `zoom_accounting_test`.
- `scripts/Verify-Restore.ps1`. It drops `zoom_accounting_restore_verify`.
- A signed-in browser or Flutter session. Login writes a session row. No widget test was run except the one import test above.
- The staff expense PDF was not opened. The 22 Nov recount was not repeated.
- `cargo test` of the diagnostics crate was not run, because it would rebuild the debug target the staff API is executing.

## Owner summary

Five findings matter before anything else.

1. **Delete on a foreign receipt or supplier payment leaves the exchange gain or loss in cash.** The receipt and payment screens reverse both journals. The journal screen reverses only the journal that was opened, then marks the document reversed, so the other journal is stranded. Staff who use Delete will see the invoice open again and the books still in balance, with the gain or loss still sitting on cash. Fix this before the next release. The proving test is `foreign_invoice_settles_in_bhd_at_two_rates` on `zoom_accounting_test`, plus a rejected generic reversal of each of the two journals.

2. **The browser staff are using is not the API that is listening.** The 23 Nov web client calls project allocation import. The 22 Nov API does not have that route, and it was built before migration 70. The database is already at 70. Staff who open that import get a failed request. The login page still offers the 1.0.2 installer. Rebuild and restart the API from this tree before serving this web build, and stop treating an older API as a healthy startup.

3. **A restricted staff document is hidden on its own list and visible around it.** An accountant who cannot download a passport can still open the staff record, see the checklist, read a reminder titled with that document, fetch OCR text by id, and confirm or reject the document. Fix the shared check before the next release. The list and the download path can stay as they are.

4. **The current backup cannot be put back into service as a complete set.** Live files are all present today. The newest backup is from 18 Nov, missing one live file and nine migrations, and it does not include import originals. The verify script checks a side database and does not restore the attachment directory or the permission rows. Take a backup of schema 70 and the attachment root before the next release. Add the restore step before relying on that backup.

5. **An expense file can save a paid row with no supplier, and the success line can hide a row that was left out.** Both expense buttons use one importer. A real total mismatch is not written. A blank payee is written. A wrapped supplier name is only a note. If one row is clean, the screen says the drafts were saved and does not mention the pending row. Raise those two reviews, and make the notice list what was left pending, before the next expense import.

Staff would experience this as a receipt that will not quite reverse, an import button that fails, a colleague’s document title on a task list, and an expense draft that has no supplier. They would not see an unbalanced trial balance from the reversal bug.

What can wait: aligning project-profit dates and the asset-cost rule, the eight-page OCR cap, report pagination, the SQL role catalogue, the vehicle model staying off on batch upload, the unused Caddy file, and the 13 unreferenced files. The simple MIT Event at BHD 2,000 is consistent across the sidebar, the job, and Business Results when the cost is an ordinary expense in the same year. Do not redesign that calculation.

Still open: the foreign-currency and MIT tests were not executed; no one signed in; the restore script was not run; the staff PDF was not recounted; import auto-detect was not re-run. Those checks belong on `zoom_accounting_test` and a scratch attachment directory, not on the staff database.
