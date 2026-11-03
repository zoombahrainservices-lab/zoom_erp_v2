# Implementation checklist

This is the working record for the remaining accounting scope. A row is complete only when the database, the Rust rules, a usable Windows workflow, the ledger effect, and a test agree. The application is not certified, not IFRS-compliant, and not production-ready.

## Baseline

| Check | Result |
| --- | --- |
| Source checkpoint | `7047f04`, not pushed |
| Readable database backup | `backups\zoom_accounting-20261103-162642.dump`, listed with `pg_restore --list` on 3 November 2026 |
| Restore into an isolated database | Not done |
| Home sample posting | Removed. Home reads posted bills and mapped cash and bank accounts |
| Migration `0010_payables.sql` | Applied to `zoom_accounting` and `zoom_accounting_test`. No volume reset |
| Sales and access database tests | Passed on 3 November 2026 |
| Purchases database test | Passed: `supplier_bills_payments_and_statements_post_once` |
| Flutter home, books, and sales widget tests | Passed |
| Native Windows click-through | Not done. Restart the backend before using the new routes |

## 1. Payables and expenses

| Layer | State |
| --- | --- |
| Database | Bills, lines, expenses, payments, allocations, party openings, attachments, idempotency. Payable openings can be allocated |
| Rust | Draft, post, cancel, pay, allocate, reverse payment, party opening, statement, aging |
| Flutter | Purchase screen: bill, expense, payment, attachment path, statement, aging, party opening |
| Ledger | Bill posts cost or asset and payable once. Payment settles the payable. Proven by the purchases test |
| Limits | Posted bills cannot be corrected until supplier credits exist. One line on the purchase form. No purchase PDF. Employee reimbursements use a supplier party, not a payroll record |

## 2. Corrections, credit notes, and refunds

Not implemented. Posted invoices still cannot be corrected. Payment reversal is not a refund.

## 3. Profit and financial statements

| Layer | State |
| --- | --- |
| Database | Uses posted journals and account categories. No closing journal |
| Rust | Profit and loss, balance sheet, cash flow, and changes in equity. Signed amounts are accepted |
| Flutter | Reports screen and Excel download for those four statements |
| Ledger | Purchases test: gross profit `-220.000`, net profit `-300.000`, balance sheet balances, cash flow closes at `-70.000` |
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

The backup script exists and one dump was listed successfully. Restore into a separate database, scheduled backups, and the full acceptance fixture are not done.

## Decisions still required

- Which purchases carry recoverable input VAT. The line flag is the accountant's choice.
- Whether employee reimbursements should remain a supplier payable or become part of payroll later.
- The cheque recognition and clearance policy, before any cheque posting.
- The inventory costing method, before stock quantities are posted.
- Ownership and consolidation method, before any group statement.
- Whether a year-end close journal will be used. The reports already include current earnings, so a close must not count them twice.
