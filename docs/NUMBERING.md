# Document references

One PostgreSQL service allocates every implemented reference. Flutter reads `GET /companies/{id}/reference-registry`. It does not keep a second list of business codes. Logos and website text in the desktop app are presentation only.

## Format

A vertical reference is `ZGC-{VERTICAL}-{TYPE}-{YEAR}-{NUMBER}`.

An explicit group reference is `ZGC-{TYPE}-{YEAR}-{NUMBER}`.

`ZGC` is the group prefix and the group context. It is never repeated, so `ZGC-ZGC-INV` is rejected. A missing vertical is not silently numbered as the group.

Codes are uppercase. The number is at least six digits, starts at `000001`, and never uses `000000`. After `999999` the next value is `1000000`. The stored series value is a signed 64-bit integer. The largest value is `9223372036854775807`. The next allocation after that value returns `reference_series_exhausted` and does not wrap.

## Counter

One counter belongs to a workspace, a vertical code or the explicit group context, and a display type. The workspace is the company's business group. A company that is not linked to a group is its own workspace. Linking it later does not merge an old series.

The year is not part of the counter. `ZGC-EVN-INV-2026-000125` can be followed by `ZGC-EVN-INV-2027-000126`. A permitted backdated document still takes the next number and shows the year of its official date.

The owning legal company stays on the document and on the allocation. The reference does not grant access and does not merge books. Two companies in one workspace that use the same official vertical share that series, so the visible reference cannot be issued twice. Their journals stay in their own companies.

The complete new reference is unique in the workspace by a database constraint. Legacy numbers already stored on documents were not rewritten and were not forced into that constraint.

## Official codes

| Code | Name |
| --- | --- |
| REA | Zoom Real Estate |
| EVN | Zoom Events |
| ADV | Zoom Advertising |
| PRS | Zoom Professional Services |
| BCN | Zoom Business Consultancy |
| ECM | Zoom E-Commerce |
| SFS | Zoom Software Solutions |
| TSL | Zoom Technology Solutions |
| SPT | Zoom Sports |
| EDT | Zoom Education & Training |
| LOG | Zoom Logistics |
| WHS | Zoom Warehousing |
| ZGC | Zoom Group of Companies |

A company vertical is bound only when its stored code is exactly one of the non-group codes above. Names are not used. `ZGC` on a company vertical is recorded as a gap and is not bound. An administrator can bind another existing vertical explicitly. That binding cannot be changed later from this screen.

## Types and allocation

Registering a type does not implement its module. No payroll, stock, asset, transfer, operation, or proposal transactions were created.

| Code | Meaning | When the final number is allocated | Implemented |
| --- | --- | --- | --- |
| ORG | Party | Successful creation. One party keeps `ZGC-ORG-{NUMBER}` for customer, supplier, and every vertical. The number has no year and is not replaced once stored. | Yes |
| CON | Contact | Creation when a vertical or the group is supplied | Yes |
| OPS | Operation or job | Not allocated. A free-text operation reference is not this series | No |
| QTN | Quotation | Issue | Yes |
| PRP | Proposal | Would be issue | No |
| INV | Customer invoice | Issue, which posts the invoice | Yes |
| BIL | Supplier bill | Official post. `supplier_document_number` stays the supplier's own number | Yes |
| RCT | Customer receipt | Official post | Yes |
| PAY | Supplier payment | Official post | Yes |
| EXP | Expense | Official post | Yes |
| CRN | Customer credit note | Official post | Yes |
| SCN | Supplier credit note | Official post | Yes |
| DBN | Additional charge | Official post. Customer and supplier charges share this counter. The direction is stored on the allocation | Yes |
| CRF | Customer refund | Official post | Yes |
| SRF | Supplier refund | Official post | Yes |
| JNL | Journal business reference | Successful posting, when the context and series exist | Yes |
| TRF | Bank or cash transfer | Not allocated | No |
| PAYR | Payroll run | Not allocated | No |
| AST | Fixed asset | Not allocated | No |
| STK | Stock movement | Not allocated | No |
| ROP | Customer opening | Official post of a receivable party opening | Yes |
| POP | Supplier opening | Official post of a payable party opening | Yes |

A draft keeps its internal id and can be saved with no final number. The screen says `Draft — number assigned on issue/post`. Opening a screen, previewing a PDF, filtering, or rereading a list does not allocate. A predicted next number is not reserved.

A converted quotation keeps its quotation reference. The invoice receives an invoice reference and keeps the source link. The invoice journal keeps the company day-book `posted_number`. Its business reference is a `JNL` number when that series is ready. If the journal context or series is not ready, posting still succeeds and `business_reference` stays empty. That is intentional so an unassigned historical journal can post. It is not a second business series.

Financial documents take the year from the validated document date, including the open-period check that already applies. Contacts use the creation date in `Asia/Bahrain` when no document date is supplied. A party ID is `ZGC-ORG-{NUMBER}` and does not show a year. An assigned reference is stored. It is not rebuilt later.

## Concurrency and gaps

Allocation locks the series row inside the same transaction that finalizes the document. It does not use `MAX(number) + 1`. A rolled-back attempt does not consume a number. A committed number is not reused after cancellation, reversal, or correction. Two concurrent allocations cannot receive the same reference. Repeating the same source returns the original reference. The same idempotency key returns the original document. A reused key with different input is rejected.

Gaps are possible. A number that was committed and then voided is kept. This is not a promise of gapless numbering.

An administrator with access to the company and the vertical may initialize a series or advance its next number, with a reason of 8 to 200 characters. The next number cannot move backward, cannot pass an uninitialized type, and cannot start below a verified legacy high-water mark. There is no annual-reset action and no manual number field on an invoice or bill.

## Cutover

Migration `0015_reference_numbering.sql` copies `document_sequences` into `reference_legacy_counters` and journal counters into `reference_legacy_journal_counters`. It does not change a stored document number, journal link, attachment, or document date.

A series is seeded from a legacy counter only when every numbered document of that kind in the company has the same bound official code and none are unbound. The seed value is the legacy next number, not a count of rows. Mixed or unknown ownership is written to `reference_cutover_gaps` and left unchanged. Those rows are not assigned to Events or to the group.

The journal counter stores the last issued day-book number, so its high-water candidate is that number plus one. The document counter already stores the next number.

Company deletion removes that company's allocation rows. Deleting a vertical removes its reference binding. Neither action renumbers another company. Migrations `0016` and `0017` add those delete rules.

## What was checked

- `cargo clippy --all-targets -- -D warnings` passed.
- `flutter test` passed: 42 tests.
- `cargo test --offline --lib --bins` passed: 27 library tests. The admin and server binaries have no unit tests.
- Migrations `0015`, `0016`, and `0017` are applied to both `zoom_accounting` and `zoom_accounting_test`. No database was reset and no posted number was rewritten. `0016` and `0017` were applied only after the admin binary was rebuilt, because `sqlx::migrate!` embeds the migration files at compile time.
- `cargo test --test numbering -- --ignored` passed against `zoom_accounting_test`. It checked the official prefixes used by the fixture, separate vertical and type counters, the group format, 2026 then 2027 without a reset, a backdated 2025 number continuing the same counter, six-digit padding and `1000000`, rollback returning the same next number, an idempotent source, a decrease rejection, one party with two vertical references, a legacy `Q-9` left unchanged, workspace sharing between two companies, and a viewer rejected from changing a series.
- Ignored database tests also passed against `zoom_accounting_test`, one at a time: `access`, `attachments`, `company_setup`, `corrections`, `purchases`, and `sales`.

The Windows release build did not finish. The linker could not replace `desktop\build\windows\x64\runner\Release\zoom_accounting.exe` because that file is open (LNK1104). The running desktop app was left running. A native click-through was not performed.

## Limits

- Future type codes do not add those modules.
- A commercial document with no vertical and no explicit group context cannot be issued. Historical unassigned invoices cannot later receive a vertical because the vertical is locked after draft, so a credit note against that invoice cannot be numbered. The record is preserved. It is not assigned to a guessed vertical.
- Journal `posted_number` remains the company day-book integer. `business_reference` is the workspace series when it could be allocated.
- Customer and supplier additional charges share `DBN`.
- Legacy display values can still match across companies. New references cannot.
- An administrator of one company in a workspace can advance the shared series. That does not open the other company's books.
- The purchase screen no longer creates `BILL 1` sequences on first save. The series must be initialized in Records.
- Supplier group numbering uses the same `group_numbering` column. The purchase form does not yet send that flag. Invoices, quotations, receipts, and journals accept it.
- Numbering was not exercised in a live Windows session. The release build was blocked by the open `zoom_accounting.exe`. Use the manual test below after closing that app and rebuilding.

## Manual test

1. Start PostgreSQL, apply migrations, and start the backend with `scripts\Start-Backend.ps1`.
2. Open the Windows app and sign in to a disposable company.
3. Create vertical `EVN` if it does not exist. In Records, initialize `INV` at 1 with a reason. Confirm the example is informational.
4. Save an invoice draft. Confirm it says the number is assigned on issue. Issue it. Confirm the stored value is `ZGC-EVN-INV-{year}-000001` and a PDF shows that same value.
5. Issue a second invoice dated in another permitted year. Confirm the number is `000002`, not `000001`.
6. Confirm a supplier bill still shows the supplier's own invoice number separately from the internal `BIL` reference.
