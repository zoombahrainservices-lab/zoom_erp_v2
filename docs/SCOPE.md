# Zoom Accounting scope

The implemented accounting workflows, and the ones that are still absent, are recorded in `docs/ACCOUNTING_STATUS.md`. Banking, payroll, VAT returns, stock quantities, and fixed assets remain out of scope. Profit and loss and the balance sheet exist as management reports. They are not an IFRS presentation.

Journal posting is a tested double-entry engine for one company at a time. It is not a certified accounting system and it is not production-ready.

## Planned capabilities

- Multi-company accounting, with permissions enforced per company.
- Secure authentication and role-based authorization.
- Chart of accounts, fiscal periods, and manual journals are implemented for BHD with three decimal places.
- Exact decimal arithmetic. Bahraini dinar amounts are displayed to three decimal places.
- Atomic journal posting and full reversals are implemented.
- Posted entries stay protected from direct alteration by the application database role. Corrections are linked reversing entries.
- Audit history for successful financial changes is implemented.
- Customer invoices and credit notes.
- Supplier bills, expenses, receipts, and payments.
- Banking and reconciliation.
- A day book, general ledger, and trial balance are implemented from posted journals. Drafts are excluded. Reversals stay in the books on their own accounting dates. Printing and file export are not implemented.
- Profit and loss, including gross profit and net profit.
- Balance sheet.
- Bahrain VAT support, after the current official requirements are verified.
- A dashboard and reports derived from the authoritative posted ledger.
- Reports must account for original entries and their reversals by accounting date. A reversal does not mean the original is simply omitted.
- Backup and a tested restoration before live use.
- Later mobile clients using this same Rust API. There is no mobile client in the current milestone.
- A browser client using this same Flutter application and the same Rust API. It is an additional target, not a replacement accounting system.

## Boundaries that stay in place

- The desktop client talks only to the Rust API.
- PostgreSQL remains local to hardware under our control.
- There is no Next.js, React, Supabase, Firebase, cloud database, or external authentication provider in this plan. The browser client is the same Flutter application served locally for a separate demonstration database. PostgreSQL and attachment files are not exposed as public folders.
