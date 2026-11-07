# Implementation checklist

This is the working record for the remaining accounting scope. A row is complete only when the database, the Rust rules, a usable Windows workflow, the ledger effect, and a test agree. The application is not certified, not IFRS-compliant, and not production-ready.

## Baseline

| Check | Result |
| --- | --- |
| Source checkpoint | `bd919a1`, not pushed. This is the payables checkpoint before corrections. The correction work is not committed |
| Readable database backup | `backups\zoom_accounting-20261104-103118.dump`, 547,539 bytes, 49 tables, plus one filesystem attachment whose checksum matched |
| Restore into an isolated database | Restored into `zoom_accounting_restore_verify` on 4 November 2026 before any migration repair. Companies, journals, journal lines, invoices, receipts, bills, payments, organizations, attachments, migration count, and posted debit and credit fils matched `zoom_accounting`. Unbalanced journals: 0. The business database and the Docker volume were not replaced |
| Home sample posting | Removed. Home reads posted bills and mapped cash and bank accounts |
| Migrations `0010` through `0013` | Applied to `zoom_accounting` and `zoom_accounting_test`. No volume reset |
| Sales and access database tests | Passed on 3 November 2026 |
| Purchases database test | Passed again after corrections: `supplier_bills_payments_and_statements_post_once` |
| Sales database test | Passed again on 5 November 2026 after the settlement change: `sales_receipts_statements_and_aging_post_once` on `zoom_accounting_test` |
| Corrections database test | Passed again on 5 November 2026: `corrections_keep_originals_and_do_not_change_revenue_twice`, including a fully credited invoice and a `110.000` invoice with `40.000` receipt and `22.000` credit left at `48.000` |
| Sale statements client | On 5 November 2026 the company API on port 8080 was rebuilt and restarted. Unauthenticated `GET /companies/{id}/reports/receivables-activity` returns 401. `flutter test test/sales_screen_test.dart` passed, 3 tests. `scripts\Build-Web.ps1` completed with no `BACKEND_BASE_URL`. `flutter build windows --release` completed and produced `desktop\build\windows\x64\runner\Release\zoom_accounting.exe`. The browser opened `http://127.0.0.1:8090/` and showed the company sign-in page, with no demonstration banner. Automated typing did not reach the Flutter fields, so Recent activity, an invoice, a customer statement, and a receipt preview were not clicked. The Windows window that was already open was not restarted. No sample journal was posted to `zoom_accounting` |
| Migration `0003` checksum | Repaired on 4 November 2026. The applied file and the current SQL were the same posting functions. `Set-Content` had left a final CRLF, and `.gitattributes` later stored the file as LF only. The original bytes were restored. `0003_posting_functions.sql` is marked `-text` so checkout does not strip that CR. No checksum row was edited and no forward migration was added. Versions `0001`–`0014` match on `zoom_accounting`, `zoom_accounting_test`, the upgraded clone, and a fresh database |
| Flutter widget tests | 40 passed on 4 November 2026, including the adjustment unsaved-work test, a successful save, a rejected save that keeps the entries, and the warning before leaving the editor |
| Native Windows click-through | Release build, pointed only for this check at the isolated backend on `127.0.0.1:8081` and `zoom_accounting_test`. Signed in as `corrections.admin` to `Test Corrections Trading`. Home showed sales 260.000, purchases 190.000, to receive 170.000, to pay 80.000, and cash 50.000. Invoices showed INV-1 unpaid, INV-2 partly paid, and INV-3 paid. Another quantity credit on INV-1 was rejected and the correction count stayed 3. The invoice says a payment-proof upload does not post a journal. Purchase statement for Corrections Supplier through 04/11/2026 closed at 0.000 (bill, payment, supplier credit, supplier refund, second bill, second credit). The same statement through 09/04/2026 showed only the first bill and payment. Customer statement through 15/01/2026 closed at 110.000; through 20/01/2026 it showed INV-1 and CCN-1 and closed at 0.000; through 04/11/2026 it closed at 110.000 with outstanding and aging at 0.000. Trial balance as of 04/11/2026 was 160.000 = 160.000 (receivable 110, cash 50, output VAT 10, sales 150). Profit and loss for 01/01/2026–04/11/2026 was revenue 150.000, cost 0.000, net profit 150.000. Balance sheet assets 160.000 = liabilities 10.000 + equity 150.000. `corrections.other` signed in and the client showed “No companies are assigned to this account.” Refund buttons, the supplier Corrections form, a duplicate retry, and a vertical-limited user were not clicked. Those postings were already on the database from `corrections_keep_originals_and_do_not_change_revenue_twice`. Home “to receive” 170.000 is open invoice amounts and does not equal receivable 110.000 |

## 1. Payables and expenses

| Layer | State |
| --- | --- |
| Database | Bills, lines, expenses, payments, allocations, party openings, attachments, idempotency. Payable openings can be allocated |
| Rust | Draft, post, cancel, pay, allocate, reverse payment, party opening, statement, aging |
| Flutter | Purchase screen: bill, expense, payment, managed attachments, statement, aging, party opening |
| Ledger | Bill posts cost or asset and payable once. Payment settles the payable. Proven by the purchases test |
| Limits | Posted bills cannot be corrected until supplier credits exist. One line on the purchase form. No purchase PDF. Employee reimbursements use a supplier party, not a payroll record |

## 2. Corrections, credit notes, and refunds

| Layer | State |
| --- | --- |
| Database | Migrations `0011` to `0013`. Credit notes, additional charges, allocations, and cash refunds for customers and suppliers. Original documents and journals stay. Idempotency and source-document locks |
| Rust | Post, allocate, refund, reverse, and PDF. Statements, aging, and receivables reconciliation include the new documents. A refund does not post sales or cost |
| Flutter | Sale and Purchase have a Corrections area for a posted invoice or bill, a quantity or net-amount adjustment, PDF, and a cash refund of an unapplied credit |
| Ledger | Isolated test covers an unpaid full credit, a partly settled credit and refund, an unused receipt refund, an additional charge, a recoverable supplier credit and refund, a non-recoverable supplier credit, a repeated key, an excess credit, a closed date, and another company's 404 |
| Limits | A further charge cannot exceed the original line. Direct expenses have no correction document. The Windows client rejected an excess credit on INV-1 and showed the customer and supplier statements, including a statement dated before the first credit. It did not click a refund, a supplier correction form, or a duplicate retry. `corrections.other` has no company. A vertical-limited user was not signed in. The database test still covers the unclicked postings, the repeated key, the closed date, and another company's 404 |

## 3. Profit and financial statements

| Layer | State |
| --- | --- |
| Database | Uses posted journals and account categories. No closing journal |
| Rust | Profit and loss, balance sheet, cash flow, and changes in equity. Signed amounts are accepted |
| Flutter | Reports screen and Excel download for those four statements |
| Ledger | Purchases test: gross profit `-220.000`, net profit `-300.000`, balance sheet balances, cash flow closes at `-70.000`. On the isolated corrections company the Windows client showed trial balance 160.000 = 160.000, profit and loss net profit 150.000, and balance sheet assets 160.000 = liabilities 10.000 + equity 150.000 |
| Limits | Management basis only. No year-to-date selector beyond the dates entered. No comparative column on screen beyond the comparative net profit field. Do not also post a closing journal for the same earnings |

## 4. Banking and cheques

Migration `0023_banking.sql` adds the bank register, transfers, CSV statement import, reconciliation, and a cheque register. The general ledger remains the bank balance. Mapping an existing account does not post an opening journal. `0023` was applied with `psql` as `zoom_migrator` and recorded in `_sqlx_migrations` because `sqlx migrate` stopped on migration checksums. The stored checksums were the LF bytes. The working copies of migrations 1, 2, 4–15, and 19–21 had been saved as CRLF without a SQL change. Those files were rewritten as LF so the bytes match the stored checksums. No checksum row for versions 1–22 was edited, and those migration files were not otherwise changed. Migration 3 stays CRLF because that is how it was applied. On 5 November 2026, `scripts\Apply-Migrations.ps1` completed for `zoom_accounting` and `zoom_accounting_test`. Both databases still have versions 1–23, and the business company still has 14 journals and 30 journal lines. No new schema migration was added for transfer labels.

| Item | Result |
| --- | --- |
| Bank registers | Several accounts in one company. Name, bank, holder, account number, optional IBAN, BHD, linked ledger, active flag, and notes. The same ledger or the same bank and account number cannot be mapped twice. A used account cannot be deleted. Deactivation keeps its history. Lists mask the account number |
| Figures | Book balance as of a date, the latest finalized statement balance, unmatched statement lines, and outstanding book deposits and payments are labelled separately |
| Receipts and payments | The existing receipt, payment, and refund screens can select a registered bank. Posting still uses that bank's ledger account. A later statement match does not post the money again and does not allocate an invoice |
| Transfers | A same-day transfer debits the destination and credits the source. A transfer that clears later uses the mapped transfer-clearing account. Both statement sides can be matched on their own. A bank fee is a separate charge and does not change the principal. Transfers between legal companies are not included. Banking can classify a new entry as an internal transfer, a receipt, a payment, a refund, or a bank charge. The transfer form does not ask for a customer, a supplier, or an invoice. Two successive transfers stay two documents. An optional reference can point at an earlier transfer. The same amount alone does not merge them |
| Statements | CSV import asks for the date format and whether a debit is money out or money in. Raw and normalized values are kept. Import creates statement rows only. Preview and import do not take a document number. The same file and a lost response return the original batch. Two genuine rows with the same date, amount, and description stay for review |
| Reconciliation | One statement line can match one or several posted bank ledger lines, and several statement lines can match one ledger line, including a stated partial amount. Finalizing requires a difference of exactly `0.000`, every included statement line accounted for, and no unresolved duplicate. Reopening keeps the finalized snapshot. Closing a period is a separate action |
| Cheques | Incoming and outgoing cheques can be recorded with number, bank, party, amount, dates, source document, and audited status changes. Nothing in that register posts to the ledger or marks an invoice paid |
| Reports | Bank book, cash book, transfer register, transfers in transit, unmatched statement lines, outstanding deposits and payments, finalized reconciliation, and the cheque register. CSV and PDF use the same company and vertical scope as the screen. A vertical-limited book is labelled incomplete |
| Verification | `banking_registers_transfers_statements_and_reconciliation` passed on `zoom_accounting_test`. Two banking unit tests passed. `cargo clippy --all-targets -- -D warnings` passed. `flutter analyze` reported four existing info items in `design_screen.dart`. `flutter test test/banking_screen_test.dart` passed. `flutter build windows --release` and `flutter build web --release` completed. The web bundle does not contain a database URL, a session key, or `127.0.0.1:8080`. Business `zoom_accounting` has the schema and no new bank rows. After the migration it still has 1 company, 14 journals, 30 journal lines, 4 sales invoices, 3 customer receipts, 21 supplier bills, 0 supplier payments, 3 organizations, 3 attachments, posted debit and credit `24738.000`, and 0 unbalanced journals. The company API already running on port 8080 still returns 404 for a bank account because that process was not restarted. A Windows client pointed at a temporary test API on port 8081 opened the sign-in form. Injected keystrokes did not land in the Flutter fields, so the native walk through Banking was not completed. The browser preview still forwards to port 8080, so the banking screens were not clicked in the browser either |

Home still shows "Not configured" when cash or the default bank is unmapped. Extra registered banks show their own book balance and are not added again when they are already the mapped default bank.

## 5. VAT reporting

Not a return. Standard 10 percent, input and output accounts, and per-line recoverability exist. Supply date is stored and is not checked against a statutory tax point. No NBR submission API and no return was filed.

Official sources already recorded: NBR VAT FAQ at `nbr.gov.bh/vat_faqs` and `nbr.gov.bh/vat_faqs/9a`, reviewed with the July 2026 VAT General Guide notes. Those pages were not fetched again in this session.

## 6. Payroll

Not implemented. No deduction percentage was added. Official payroll sources were not checked in this session.

## 7. Foreign currency

Not implemented. BHD remains the company base currency.

## 8. Inventory accounting

A bill line can debit an inventory asset account. Quantities, receipts, issues, counts, and a costing method are not implemented. Purchasing stock does not post cost of sales.

## 9. Fixed assets

Not implemented. A bill line can debit an asset account. There is no register, depreciation, or disposal.

## 10. Group reporting

Unchanged. The group overview is not consolidation. No eliminations were added.

## 11. Downloads, audit, and period end

Excel remains available for the reports that were already downloaded, including the new statements through the same report screen. PDF and CSV were not added for payables or the new statements. Period close and retained-earnings journals are not implemented.

## 12. Backup, restore, and release validation

`scripts\Verify-Restore.ps1` restored `backups\zoom_accounting-20261104-103118.dump` into `zoom_accounting_restore_verify` before the migration repair. Counts matched, including 14 migrations and the one filesystem attachment. The same dump was restored into `zoom_accounting_migrate_check` and `Apply-Migrations` logic was run there first. It kept the data. A new database `zoom_accounting_fresh` received all 14 migrations. Function bodies and posting privileges matched the clone. One check constraint differs only in the parentheses PostgreSQL prints. `Apply-Migrations.ps1` then succeeded on `zoom_accounting` and `zoom_accounting_test`. Business counts stayed at 1 company, 4 journals, 9 journal lines, 3 invoices, 1 attachment, and 0 unbalanced journals. The Windows click-through used a temporary release build aimed at `127.0.0.1:8081`. That process was stopped. `flutter build windows` was then run with no `BACKEND_BASE_URL` override, and `app.so` contains `http://127.0.0.1:8080` only. The business backend on port 8080 was left running. Scheduled backups and the full acceptance fixture are not done.

## Architecture repair

Session-bound posting from migration `0019` stays in place. Migration `0020` registers draft bill and expense keys. Migration `0021` reserves those keys through the login session because the application role cannot call `purchase_take_idempotency` directly. The checkpoint before these two migrations is `backups\zoom_accounting-20261104-164848.dump`, restored and matched in `zoom_accounting_restore_verify`. After migration `0021`, `zoom_accounting` still has 20 supplier bills, 4 sales invoices, 11 journals, posted debit and credit `19918.700`, and `privileged_definitions_match()` true.

`lost_purchase_and_correction_responses_recover_without_duplicates` passed on `zoom_accounting_test`. It discarded the create, post, expense, payment, partial supplier credit, refund, and opening responses after commit. Repeating each request left one document, one journal, one payment allocation, and one refund application. Two concurrent identical bill creates left one draft. A changed payload on the same key returned 409. Another company, a membership limited to a different vertical, a revoked membership, and a revoked session did not receive the stored result. Authorization, sales, purchases, corrections, and ledger regression tests passed. `cargo fmt --check` and `cargo clippy --all-targets -- -D warnings` passed.

The Windows client shares `operation_recovery.dart` for bills, expenses, payments, openings, corrections, and refunds. A lost connection is treated as uncertain rather than a definitive failure. `flutter test` covered the key policy and the existing purchase widget layout. Those widget tests use a mock HTTP client. They are not the native retry check.

Still open: authoritative pricing and SQL equivalence, Home and control-account reconciliation, direct-expense corrections, typed API and client cleanup, session and report resource controls, attachment recovery and security checks, and scope-document consistency.

## 13. Flutter web and the local demonstration

The browser target uses the same screens and the same Rust API. It does not replace the Windows client. The source checkpoint before this work is `e236792`. The web changes are not committed.

| Check | Result |
| --- | --- |
| Release web build | `scripts\Build-Web.ps1` completed on 5 November 2026. No `BACKEND_BASE_URL` define. The built `main.dart.js` has no database URL, database password, session key, or `127.0.0.1:8080` |
| Compiled browser money check | Headless Chrome ran the dart2js output of `desktop\tool\browser_money_check.dart`. It printed `BROWSER_MONEY_OK`, including a difference of exactly `0.001` |
| Chrome widget runner | `flutter test --platform chrome test/money_test.dart` stayed at loading. CanvasKit `/canvaskit/chromium/canvaskit.wasm` returned 404 from the Flutter test server on Windows. The suite did not report a pass |
| Demonstration database | `zoom_accounting_demo` was created on the existing PostgreSQL container and migrated. Seed created fictional Harbour Demo Trading records and posted no journal. `zoom_accounting` was not copied. Immediately after preparation it still had 1 company, 12 journals, 4 sales invoices, and 21 supplier bills. At the end of this session the business database had 13 journals: one posted customer receipt dated 5 November 2026 at 07:42 UTC. The demonstration scripts did not send that request. The business API on port 8080 was already running |
| Windows build | `flutter build windows --release`, after loading the Visual C++ environment, completed. `desktop\build\windows\app.so` contains `http://127.0.0.1:8080` and does not contain `127.0.0.1:8082`. The first attempt in a shell without that compiler failed with `CMAKE_CXX_COMPILER` missing |
| Preview | The first preview returned the demonstration environment. It was then pointed at the company API on port 8080. `http://127.0.0.1:8090/health` matches `http://127.0.0.1:8080/health` and does not report a demonstration environment |
| Shared transaction testing | Not ready. The lost-response purchase and correction retry has a database test and was not clicked through in the browser or on the Windows purchase form |
| Unverified payment route | The working tree contains `POST /companies/{company}/invoices/{invoice}/record-payment` and a Sales “Mark as paid” action. This session did not call that route and did not click the action |

## 14. Monthly-close programme: baseline, migrations, and subledgers (5 November 2026)

Source checkpoints: `fb185e8` (all earlier uncommitted work, no secrets), `9d23630` (migration integrity), `39cb155` (subledger reconciliation). The project folder is `C:\Users\DELL\Desktop\zoom_erp_v2`. `C:\Users\DELL\Desktop\zoom-erp-v2` holds only an empty `scripts\init-app-role.sh` directory that Docker created from a mount path that did not exist.

### Baseline at the start of this work

| Item | Result |
| --- | --- |
| Running services | Business API: debug build of 12:55 on `127.0.0.1:8080`, role `zoom_app`, database `zoom_accounting`. Preview proxy on `127.0.0.1:8090` forwarding to 8080. Cloudflare Quick Tunnel to 8090 since 11:16. PostgreSQL 18.6 on loopback 5432. Windows release client built 10:41 and open, older than client edits up to 12:55. Web bundle built 12:57 |
| Schema | 23 migrations on `zoom_accounting` and `zoom_accounting_test`. 22 on `zoom_accounting_demo` |
| Ledger | 1 company, 2 verticals (REA, ADV), 17 posted journals, 36 lines, debit and credit `28271.100`, 0 unbalanced, journal numbers 1 to 17 without duplicates, nothing outside a fiscal period, no cross-company account or vertical. The only fiscal period is `test`, 2 to 20 November 2026 |
| Documents | 4 issued invoices, 4 posted and 1 reversed receipts, 7 posted, 12 draft, and 3 cancelled bills, 5 draft expenses, 1 draft quotation, 0 supplier payments |
| Attachments | 3 filesystem files, all present with matching SHA-256. The same 2.29 MB file is attached to one receipt and two bills |
| Privileged functions | `privileged_definitions_match()` true on business, test, and demo. It compares each database with hashes recorded in that same database, so it does not prove two databases agree |
| Backup | `backups\zoom_accounting-20261105-133220.dump` restored into `zoom_accounting_restore_verify`. Every count, both fils totals, 23 migrations, and the 3 attachment checksums matched |

### Migration integrity

| Finding | Evidence |
| --- | --- |
| Migration 1 checksum mismatch | Line endings only. Versions 1, 2, 4–15, and 19–21 on business and test hold the SHA-384 of the LF files, which equal every git commit. The demonstration database was migrated on 5 November from CRLF working copies of the same SQL, so its checksums differ. No checksum row was edited |
| Fresh clones would have failed | `.gitattributes` stored 0016–0018, 0022, and 0023 as LF while every database recorded CRLF. Migrations are now `-text`, so git keeps the exact bytes. A fresh clone with `core.autocrlf=true` reproduced all 23 business checksums |
| Stale embedded migrations | `sqlx::migrate!` embeds bytes at compile time and there was no `build.rs`. Added `backend/build.rs` with `rerun-if-changed=migrations` |
| Manual application of 0023 | Recorded with 0 ms on business and test. The business catalog is identical to a fresh install made by the normal runner: functions, owners, privileges, constraints, triggers, policies, function registry, and checksums. A restored pre-0023 backup upgraded through the runner matched apart from 12 restore artifacts (constraint parentheses and owner-only ACLs that `pg_dump` omits) |
| Test database 0023 provenance | Its 0023 row was written before the file's last edit. One function, `assert_transfer_ledger`, differed from business only by CR characters. The test database was rebuilt through the runner on 5 November and now matches |
| Demonstration database | It recorded CRLF checksums for 1, 2, 4–15, and 19–21 and could not be upgraded by the current runner. On the owner's instruction it was dropped and rebuilt with `Prepare-DemoDatabase.ps1` (24 migrations through the runner) and re-seeded with `Seed-DemoData.ps1` on 5 November 2026. The existing demo passwords were reused. The demonstration API was stopped again afterwards |
| Guard against recurrence | `backend/tests/migration_checksums.rs` pins all 23 applied checksums. Converting 0001 to CRLF made it fail. `scripts\Test-MigrationPath.ps1` proves a fresh install and a restored upgrade before deployment |

### Subledgers and control accounts

| Item | Result |
| --- | --- |
| Reconciliation reports | `GET /companies/{id}/reports/receivables-control` and `/payables-control`, `as_of` required. Document-derived party balances are matched to control-account lines through each document's journal and reversal journal. Each difference names its category, journal, document, party, and vertical. Unexplained difference is reported, not balanced away. A vertical report is labelled incomplete. The whole-company view needs every vertical |
| Reports screen | Receivables reconciliation and Payables reconciliation, with Excel from the same rows. A difference row opens its journal |
| Home | To Receive and To Pay show the control balance with open documents, unapplied receipts or payments, and credits, and say when the reconciliation has a difference. Total Sales is the server total of issued invoices in the dates. Total Purchases is posted bills only, over all bills |
| Earlier Home discrepancy | Cause: Home showed gross open invoices as "what customers owe". Not present in business data: receivables control `0.000` equals the subledger, and payables control `14006.100` equals the seven open bills, with no unattributed line (read-only check with the report SQL) |
| Wrong figures fixed | Bill list and bill outstanding ignored supplier credits. The bill list totals covered only the first 200 rows. Receipt and payment unallocated amounts ignored refunds and counted reversed receipts. On business the receipt list total unallocated was `1222.100` (reversed RCT-1) instead of `0.000`. All now use `bill_open_as_of`, `customer_receipt_unapplied`, and `supplier_payment_unapplied` |
| New control | Migration `0024` rejects, at commit, a newly posted journal touching receivables or payables control that is not a customer or supplier document: manual journals, account-level openings, bank adjustments. Reversals stay allowed. Existing postings are unchanged. Business has no posting of that kind. PostgreSQL 18 runs deferred triggers as the SECURITY DEFINER role that queued them, so the exemption is by `session_user`. Deployed to business on 5 November 2026 (see Deployment below) |
| Scope labels | Payables aging and supplier statements now use the report filter and return the scope label, like receivables |
| Regression fixed | An accountant could not issue an invoice when the JNL series was missing, because issuing tried to start the series with administrator rights. Issuing now continues without starting it |
| Verification | `cargo fmt --check`, `cargo clippy --all-targets -D warnings`, 35 unit tests, the checksum test, and all 21 database tests on `zoom_accounting_test` passed. `flutter analyze` shows 5 earlier infos only. `flutter test` 56 passed. `flutter build web --release -o build\web-verify` and `flutter build windows --debug` completed. The web bundle has no database URL, session key, or `127.0.0.1:8080`. No UI click-through against a running API |

### Deployment on 5 November 2026

| Step | Result |
| --- | --- |
| Public tunnel | The Cloudflare Quick Tunnel was stopped on the owner's instruction. The preview on `127.0.0.1:8090` stays local |
| Backup before deployment | `backups\zoom_accounting-20261105-150648.dump`, restore verified: 17 journals, 36 lines, `28271100` fils each side, 23 migrations, 3 attachment checksums. `Test-MigrationPath.ps1` upgraded it 23 to 24 through the runner. Upgrade and fresh install differed only by the 12 restore artifacts |
| Migration | The business API was stopped with no application session open and no posting since 12:49. `Apply-Migrations.ps1` applied 0024 to `zoom_accounting` (recorded by the runner, 11 ms, checksum `5f682fa3…2a7d`, same as fresh and test). Guard trigger present, `privileged_definitions_match()` true, totals unchanged. 0024 is now pinned in `migration_checksums.rs` |
| API | Restarted at 15:08 with `Start-Backend.ps1` from the current source. The new reconciliation routes return 401 without a session and an unknown route returns 404 |
| Web | `Build-Web.ps1` at 15:10. The preview serves the same `main.dart.js` as disk. No database URL, session key, or `127.0.0.1:8080` |
| Windows | `flutter build windows --release` at 15:12 after the client was closed. `Release\data\app.so` contains the new reports and `http://127.0.0.1:8080` |
| Not yet done | A signed-in click-through of Home and the two reconciliations against the business API, in Windows and in the browser |

## 15. Pricing, audit history, and diagnostics (5 November 2026)

Uncommitted work on top of `604e30e`. These three improvements do not complete sections 3 to 10; those keep the status recorded above. Migrations `0025` and `0026` were deployed to the business database on 5 November 2026 at 13:34 UTC (see Deployment below). `zoom_accounting_demo` is still at migration 24.

### Pricing and rounding

| Item | Result |
| --- | --- |
| Specification | `docs/PRICING.md` describes calculation version 1 as the code runs it: order of operations, half-away-from-zero to 3 decimals, per-line tax, tax-exclusive only, recoverable input VAT, proportional correction slices, and limits. PostgreSQL is authoritative for anything that posts |
| Shared golden cases | `docs/pricing_golden_cases.json` runs in the Rust unit tests, `desktop/test/pricing_golden_test.dart`, and `backend/tests/pricing.rs` against PostgreSQL. All three agree on every case, including half-fils boundaries, the maximum total, discounts, and correction remainders |
| Defect: API overflow | A very large quantity × price panicked the Rust API. Quantity is now limited to 999999999999.9999 like the database column, arithmetic is checked, and the API returns `amount_invalid` or `document_total_limit`. Flutter refuses the same inputs in the preview |
| Defect: SQL double rounding | `sales_line_amounts` computed `÷ 100` with numeric division, which rounds a percentage discount on a line above about 100,000,000 BHD twice. Such an invoice was refused at issue with `amounts_changed`; nothing posted wrongly. Migration `0025` multiplies by 0.01. The PostgreSQL golden test failed at 24 and passes at 25. Every stored invoice line and bill line with a recorded rate in business matches the 0025 formula (read-only check), so no existing amount would change |
| Issued documents | Not repriced. Only the draft recheck at issue uses the function |

### Audit history

| Item | Result |
| --- | --- |
| API | `GET /companies/{id}/audit-events`: newest first, keyset pagination (`cursor`, `limit` up to 100), filters `from` and `to` (RFC 3339 instants, `to` exclusive), `category`, `actor`, `search`, `vertical`. `GET /companies/{id}/audit-events.csv`: the same filters, at most 10,000 rows (otherwise 422 `export_too_large`), formula-safe cells. Each export is itself recorded as `audit_history_exported` |
| Access | New permission `view_audit` for company administrators and accountants, and only with every vertical (`company_wide_required`), because company-wide events have no vertical. Viewer 403, another company 404, no session 401, for the list and the export |
| Each row | Actor, target user, event, outcome, UTC time (shown in local time with its offset), document kind and number, journal number, vertical, reason, the original document or journal it corrects, and the journal that reversed it |
| Links | Derived from data that already exists: the journal's source document, `reversal_of_journal_id`, the original invoice or bill of a correction, and the document an attachment was linked to. No historical event was created. Events recorded before this work show only what they recorded |
| New events | `quotation_saved`, `sales_invoice_saved`, `supplier_bill_saved`, `supplier_bill_cancelled`, `direct_expense_saved`, and `audit_history_exported`. Quotation accept and cancel and invoice cancel now carry the document link. Details hold totals and versions, not party, bank, or credential data |
| Protection | `0026` revokes UPDATE, DELETE, and TRUNCATE on `security_audit_events` from `zoom_app`. A trigger refuses any change by a session other than the migration owner or a superuser, even if a grant is added back. The database stamps the time of each insert, so a backdated event is not possible. All verified in `backend/tests/audit.rs` |
| Limit | `zoom_app` can still insert events, because that is how the API records them. A compromised API process could add a false event, but not change or remove one |
| Platform administrators | `zoom_app` cannot set `is_platform_admin` or call `ensure_platform_admin_access`. `/admin/users` never creates a platform administrator. `/setup` is refused once any user exists. A platform administrator's automatic company access is recorded as `platform_company_access` under their username. Verified by `platform_administration_cannot_be_obtained_by_ordinary_users`. Unchanged: `create_first_administrator` makes a platform administrator if the users table is ever empty |
| Screen | Setup → Audit history, shown only to company administrators and accountants with every vertical. Date range, activity, vertical, username, and search, Show more, and Export CSV |

### About and diagnostics

| Item | Result |
| --- | --- |
| API build id | `backend/build.rs` sets package version, git commit (with `-modified` for uncommitted changes), and a fingerprint of `src`, `migrations`, `Cargo.toml`, `Cargo.lock`, and `build.rs`. `zoom-accounting-backend --version` prints it without reading configuration. Startup logs it |
| `GET /diagnostics` | Any signed-in user. API build, build time, uptime, business or demonstration, database name and reachability, applied migrations compared with the migrations compiled into the API (`current`, `pending`, `api_older`, `mismatch`, `failed`, `unreadable`), whether the API listens only on loopback, and whether the request carried Cloudflare or forwarding headers (reported as headers, not proof). No address, credential, path, or client IP |
| Startup guard | The API refuses to start when the database lacks a migration it includes, because new code writes the new audit columns. Run against business at 24, it stopped with "the database schema version could not be read, and this build needs migration 26. Back up, then run scripts/Apply-Migrations.ps1". Nothing was written |
| Second launch | Instead of `os error 10048`: "127.0.0.1:8080 is already in use, usually by a backend that is still running…". Checked against the test database while 8080 was held. `Start-Backend.ps1` now checks the port first, names the process, prints its build (running it with no settings, so a build too old to know `--version` cannot start a second server), and says whether backend files changed after it started. It never stops a process. Run against process 24676 it reported "a build too old to report its version" and older code |
| Client build id | `Build-Web.ps1` and the new `Build-Windows.ps1` compile in the pubspec version, commit, `-modified`, a fingerprint of `lib`, `assets`, `pubspec.*`, and the platform folder, and the build time. `flutter run` shows "Development run without a build id". `Build-Windows.ps1` refuses to build while that executable is open |
| About screen | "About and connection" on the sign-in pages and in the account menu. Application build, Windows or browser, and access (this computer, or the external host the page came from). When signed in it also shows the service build, start time, books, database, schema state, and listening scope |

### Verification

| Check | Result |
| --- | --- |
| Rust | `cargo fmt --check`, `cargo clippy --all-targets -D warnings`, 43 unit tests, the checksum test, and all 21 PostgreSQL tests on `zoom_accounting_test` (including `pricing`, both `audit` tests, and `diagnostics`) passed |
| Migration path | `Test-MigrationPath.ps1` with `backups\zoom_accounting-20261105-150648.dump`: fresh install 1–26 and restored upgrade 23 → 26 through the runner. Fresh and upgrade differ only by the 12 known restore artifacts. Business differs from fresh only by the 0025 and 0026 objects |
| Flutter | `flutter analyze`: the 5 earlier infos only. `flutter test`: 113 passed |
| Builds | Web `1.0.0+1-604e30e727-modified-3b04ac822812`, served by the preview on 8090, no database URL or session key in the bundle. Windows `1.0.0+1-604e30e727-modified-cbce32363f04` in `Release\data\app.so`. API `0.1.0+604e30e727-modified-6036fa2b4531`, now the running business API |
| UI | Widget tests with a mock HTTP client only. Audit history and About were not clicked through signed in, in Windows or in the browser. That needs the owner to sign in |

### Deployment (5 November 2026)

| Step | Result |
| --- | --- |
| Before | No open sessions, no audit event in the previous 30 minutes, newest journal 09:49 UTC, Windows app closed |
| Backup | `backups\zoom_accounting-20261105-163246.dump` with 3 attachment files. `Verify-Restore.ps1`: every count, both fils totals (`28271100`), 24 migrations, and all 3 attachments matched |
| Migration path | `Test-MigrationPath.ps1` with that dump: restored upgrade 24 → 26 and fresh install 1–26 through the runner, differing only by the 12 known restore artifacts. On the upgraded copy: 17 posted journals, `28271.100` both sides, 179 audit events, every invoice line equal to the 0025 formula |
| Apply | The business API (process 24676) was stopped, then `Apply-Migrations.ps1` applied 25 and 26 to `zoom_accounting` (`zoom_accounting_test` was already at 26) |
| Business afterwards | 26 migrations, all successful, checksums identical to the test database and to a fresh install. 17 posted journals, debit and credit `28271.100`, 179 audit events, every invoice line equal to the 0025 formula, `privileged_definitions_match()` true. `zoom_app` has INSERT but not UPDATE, DELETE, or TRUNCATE on `security_audit_events`, and the three audit triggers are present |
| API | Started through `Start-Backend.ps1` from `backend\target\debug`: process 7728, build `0.1.0+604e30e727-modified-6036fa2b4531`, built 13:34:09 UTC, listening on 127.0.0.1:8080. It passed the startup guard with no schema warning. `/health` 200, `/diagnostics` 401 without a session. A second `Start-Backend.ps1` reported "already running … as process 7728", the build, and "No backend file changed after it started. Nothing else was started". A launch that reached the bind printed the new "already in use" message |
| Checksums | 0025 and 0026 pinned in `backend/tests/migration_checksums.rs`; the test passes |
| Demonstration | `zoom_accounting_demo` is at 24. Not started since; the startup guard will refuse it as it refused business at 24, so run `Prepare-DemoDatabase.ps1` (which migrates it) before `Start-DemoBackend.ps1` |
| Tunnel | Not started |

## Decisions still required

- Correction of posted direct expenses (reversal and re-entry, or an expense credit document). Referred to the company's accountant on 5 November 2026.
- Year-end close: reporting carry-forward only, or an explicit retained-earnings closing journal. Referred to the company's accountant on 5 November 2026. Whichever is chosen, current earnings must not be counted twice.
- Platform administrators: the owner chose on 5 November 2026 to keep automatic company administrator access for platform administrators (migration 0009). Revoking one of those memberships does not last past the next sign-in.
- Audit history access: currently company administrators and accountants with every vertical. Confirm whether accountants should see user and access events, and whether a member limited to some verticals should get a history filtered to them (currently refused).
- Audit attribution: the runtime role can still insert audit events. Accept that, or move event recording into session-bound database functions like posting.
- Whether `create_first_administrator` should stay able to create a platform administrator when the users table is empty.
- Tax-inclusive prices and document-level tax rounding (see `docs/PRICING.md`). Neither is supported; either would be a new calculation version.

- Which purchases carry recoverable input VAT. The line flag is the accountant's choice.
- Whether employee reimbursements should remain a supplier payable or become part of payroll later.
- Cheque recognition, before any cheque can post or settle an invoice. The open choices are: whether a cheque changes the ledger when it is issued or received, or only when it clears; whether a post-dated cheque uses a clearing account; and how a bounced, cancelled, stopped, or replaced cheque is reversed.
- The inventory costing method, before stock quantities are posted.
- Ownership and consolidation method, before any group statement.
- Whether a year-end close journal will be used. The reports already include current earnings, so a close must not count them twice.
- Whether invited testers are on the office network or outside it, whether they will use computers, phone browsers, or both, and whether remote access should be a private VPN or an internet-accessible HTTPS address. No router change or public firewall port was opened. A Cloudflare Quick Tunnel to `http://127.0.0.1:8090`, which forwards to the business API, ran on 5 November 2026 and was stopped the same day because the sign-in has no MFA. Do not restart it until MFA and the other remote-access controls exist.
