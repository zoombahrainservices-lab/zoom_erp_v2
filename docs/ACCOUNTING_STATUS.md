# Accounting implementation status

This checklist records what the desktop application can do now. It is not a claim that the old website has been copied in full.

## Working

| Requirement | Implementation | Acceptance |
| --- | --- | --- |
| Separate company books and user access | One personal login. Membership and role per company. Company-scoped API | Existing identity tests |
| Business groups and verticals | Group, legal company, and vertical are separate from customers and suppliers. Linking a company to a group is an explicit administrator action | `backend/tests/access.rs`: link and relink conflict |
| Vertical access | Every vertical, or selected verticals, per membership. Deny by default. Existing memberships got no vertical. A new vertical is not granted automatically. Changes take effect on the next request | Legacy membership has no vertical; revocation is immediate |
| Vertical scope on records | Quotations, invoices, receipts, opening balances, and manual journals. Copied to the journal at posting. A posted vertical cannot change. A vertical belongs to one company | Posted relabel rejected; cross-company vertical rejected |
| Server-side scope checks | Lists, details, create, edit, post, allocate, reverse, statements, aging, reports, PDFs, and searches. A hidden record returns 404 | Restricted user cannot list, open, post, or download another vertical's records |
| Unassigned history | Records from before verticals stay Unassigned. Visible only with every vertical | Restricted user gets 403 for the unassigned scope |
| Receipt allocation across verticals | Rejected: a receipt is allocated only to invoices in the same vertical | `allocation_vertical` returns 422 |
| Complete books | Whole-company trial balance, day book, and general ledger need every vertical. A vertical report is labelled as not complete | Restricted user gets `company_wide_required` |
| Group overview | One row per company, in its own currency. Not consolidated, no currency totals, no intercompany elimination. Figures only with every vertical | Group administrator without membership sees no figures |
| Access administration | Members, roles, vertical grants, effective permissions, users, companies, groups. No self-change. No grant outside the administrator's companies. Audit without passwords | Outside-scope and self-change rejected; audit has no password |
| Desktop context | Single sign-in, company and vertical selectors, context banner, unsaved-work warning, cleared on sign-out, last choice rechecked at sign-in. Home no longer posts sample data | `desktop/test/home_screen_test.dart` |
| BHD and three decimal places | Settings and exact decimal/BigInt money | Existing money tests |
| Financial years and open/closed periods | Fiscal periods, no silent dates, no overlap | Existing ledger tests |
| Chart of accounts | Types and reporting categories | Existing ledger tests |
| Manual journals | Draft, post, reverse, idempotency, audit | Existing ledger tests |
| Journal list | Date parameters are cast; a failed list is an error with Retry | `GET /journals?limit=25` returns 200 |
| Day book, general ledger, trial balance | Posted journals only, reversals keep their own dates | Posted-journal fixture |
| Company document details | Legal name, address, tax identifier, phone, email | Setup integration test |
| Control accounts | Role mapped to an owned account of the required type | Wrong type rejected; equity mapping saved |
| Document numbering | Prefix and next number per document kind; numbers do not move backward | `INV-10` then `INV-11` |
| Opening balances | One posted journal per account, offset to the mapped equity account, idempotent | Duplicate rejected; reversal allows another; trial balance shows 100.000 |
| Customers and suppliers | Organization plus contacts; customer, supplier, or both | A party with no role is rejected; other companies cannot read it |
| Sales quotations | Draft, issue, accept, cancel, and convert. A quotation does not post. Conversion is idempotent and keeps the source link and commercial snapshot | Isolated sales test |
| Customer invoices | Draft, issue, and cancel. Issue posts one balanced journal: debit receivables for the gross amount, credit each revenue account for net, credit output VAT where a line has tax | No-tax invoice `100.000` moves receivables and revenue by `100.000` |
| Customer receipts | Post, allocate, and reverse. The receipt debits cash or bank and credits receivables for the full amount, including any on-account remainder. Later allocation does not post cash or revenue again | `40.000` then `60.000` settles the invoice; reversing the first receipt reopens `40.000` |
| Statements and aging | Opening, activity, running balance, closing balance, outstanding invoices, and aging as of a selected date. Later receipts do not rewrite an earlier as-of balance | Statement and aging checked before and after each accounting date |
| Receivables reconciliation | Control-account balance, customer subledger, and the unassigned difference | Opening receivables without a customer stay in the difference |
| Supplier bills, expenses, and payments | A bill debits the classified cost, inventory, or asset account and recoverable input VAT, and credits accounts payable once. A payment debits the payable or employee reimbursement account and credits cash, including any advance. Allocation does not post the cost or the cash again. Draft bills can be cancelled. Posted bills stay until a supplier credit exists | `backend/tests/purchases.rs` |
| Supplier statement and aging | Opening, activity, closing balance, and historical aging for bills and payable openings. Unallocated payments are shown separately | Same purchases test: supplier closing `240.000` matches the aged outstanding |
| Party opening balances | A customer or supplier opening posts to the mapped control account and opening-balance equity, with its own document and due date. It is rejected when that control account already has an account-level opening | Same purchases test: `opening_double_count` |
| Profit, balance sheet, cash flow, and equity | Posted journals only. Gross profit is revenue minus cost of sales. Net profit includes operating expenses, other income and expenses, finance costs, and income-tax expense. Current earnings are included once. Cash flow is direct and reconciles to cash and bank. These are management statements | Same purchases test. The basis text says they are not IFRS-certified |

Opening balances and document numbers are not taken from account records. Numbers are allocated only when `allocate_document_number` runs inside a later document posting.

Invoice and receipt numbers are allocated inside the posting transaction. Opening a form does not consume a number. Paid, part-paid, and overdue are derived from allocations, the due date, and the outstanding amount. They do not post revenue again. A posted invoice cannot be edited or deleted until credit notes exist. Quantity uses up to four decimal places, prices and BHD amounts use three, and half-fils round away from zero. Discount is applied to the extended amount before tax. Invoice tax is the sum of the line taxes.

A receipt's on-account remainder is a credit in receivables for that customer. It reduces the customer statement and the control account immediately. It reduces a specific invoice only when allocated. Reversal reverses the cash journal in an open period, releases the allocations, and keeps the original dates.

Tax codes are company-configured. Standard rate is 10 percent, the Bahrain standard rate since 1 January 2022, and requires an output VAT liability account. Zero-rated, exempt, and out-of-scope codes use a zero rate and no output account. A missing tax code is rejected. It is not treated as zero-rated. The test invoice uses an explicit out-of-scope code, which is not a zero-rated supply.

Account-level opening balances are one journal per account and have no party. Customer and supplier statements exclude those. A party opening is a separate document. It is in the subledger and cannot be posted for a control account that already has an account-level opening. Historical standard VAT at 5 percent is not offered.

A standard tax code can also name an input VAT asset account. Recoverable tax on a purchase line posts to that account. Non-recoverable tax is added to the line's cost, inventory, or asset account. The accountant chooses recoverability on the line. The application does not decide which supplies are blocked.

Home shows posted bill totals and the mapped cash and bank balances. It does not post sample customers or invoices. Cash and bank show "Not configured" until those control accounts are mapped. A real zero is shown when the mapped account has no balance.

An inventory classification on a bill debits an inventory asset account. It does not create a stock quantity or post cost of sales. Cost of sales is posted only when the line account is an expense in the cost-of-sales category.

Customer invoice PDF uses the frozen customer and company details. The on-screen VAT heading is فاتورة ضريبية when a line is not out of scope. The downloaded PDF uses Helvetica and the English heading "Tax Invoice" or "Invoice".

## Not implemented

Consolidated group statements, intercompany transactions and elimination, and transfers between companies or verticals.

Customers, suppliers, the chart of accounts, tax codes, and settings are shared by the whole company. They are not restricted by vertical.

Credit notes, debit notes, and refunds that are distinct from receipt or payment reversal. Banking transfers, statement import, reconciliation, and cheques. Payroll. A VAT return and its working papers. Reverse charge. Foreign currency. Stock quantities and a selected costing method. Fixed assets and depreciation. Consolidation and eliminations. Period close and retained-earnings journals. PDF, Excel, and CSV for every new report. A restore proven in a separate database.

Profit and loss, the balance sheet, cash flow, and changes in equity exist as management reports. They are not an IFRS presentation and they do not close the year.

These VAT obligations are not implemented: the 15th-of-the-next-month issue deadline, a separate supply date, simplified-invoice selection, e-invoicing clearance, and Arabic text embedded in the downloaded PDF. Retention for 10 years, or 15 years for real estate, is an operational obligation and is not enforced by the application.

Cheques, loan schedules, fixed-asset registers, inventory costing, sales orders, and delivery notes are not treated as completed website features.

Payroll rules have not been taken from official sources, so payroll is not implemented. VAT return filing is not implemented. The standard rate and invoice-content checks above follow the NBR VAT FAQ at nbr.gov.bh/vat_faqs and nbr.gov.bh/vat_faqs/9a, reviewed with the July 2026 VAT General Guide notes. The application does not enforce a richer supply description than the line description that is entered.
