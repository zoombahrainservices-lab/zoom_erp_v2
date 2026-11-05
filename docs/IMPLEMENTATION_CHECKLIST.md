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
| Sales database test | Passed again after corrections: `sales_receipts_statements_and_aging_post_once` |
| Corrections database test | Passed: `corrections_keep_originals_and_do_not_change_revenue_twice` |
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

Not implemented. Cheque recognition is not chosen, so no cheque postings were added. Home no longer uses account code `1000` or a fixed bank zero.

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

## Decisions still required

- Which purchases carry recoverable input VAT. The line flag is the accountant's choice.
- Whether employee reimbursements should remain a supplier payable or become part of payroll later.
- The cheque recognition and clearance policy, before any cheque posting.
- The inventory costing method, before stock quantities are posted.
- Ownership and consolidation method, before any group statement.
- Whether a year-end close journal will be used. The reports already include current earnings, so a close must not count them twice.
