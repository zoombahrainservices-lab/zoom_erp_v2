# Pricing and rounding specification (calculation version 1)

This describes what the code does today. It is the specification the server enforces. The shared golden cases are in `docs/pricing_golden_cases.json` and run against every implementation listed below.

## Where calculations happen

| Layer | Code | Role |
| --- | --- | --- |
| PostgreSQL | `sales_line_amounts` (migration 0007, made exact in 0025), `purchase_line_cost` (0010), `correction_slice` (0011) | Authoritative for anything that posts. Issuing an invoice and posting a bill or direct expense recompute every line with `sales_line_amounts` and reject the document with `amounts_changed` if a stored line or header total differs. Corrections are calculated only here. Issuing a quotation does not post and does not recompute; converting it creates an invoice draft that is rechecked when issued |
| Rust API | `backend/src/sales_math.rs` (`price_line`, `sum_lines`) | Calculates and stores draft line and header amounts for quotations, invoices, bills, and direct expenses |
| Flutter | `desktop/lib/sales_math.dart` (`priceSalesLine`, `sumSalesLines`, `purchaseLineCost`) | Preview only. Nothing the client calculates is sent as an amount; the server recalculates from quantity, price, discount, and tax code |

Issued and posted documents keep the amounts stored when they were issued or posted. Their lines cannot be changed by the application role, and nothing recalculates them. A later change to these rules must be a new calculation version (a new function and a version recorded on the document), not an edit of `sales_line_amounts`, because drafts are rechecked against that function when they are issued.

## Inputs

| Input | Rule | Too precise |
| --- | --- | --- |
| Quantity | Greater than 0, at most 4 decimal places, at most `999999999999.9999` | Rejected |
| Unit price | 0 or more, at most 3 decimal places (fils), at most `99999999999999999.999` | Rejected |
| Discount | `percent`: 0 to 100 with at most 4 decimal places. `amount`: BHD with at most 3 decimal places, not more than the line amount | Rejected |
| Tax rate | Taken from the tax code, never from the client. 0 to 100, at most 3 decimal places. Tax codes currently allow only `standard` at 10% and `zero_rated`, `exempt`, `out_of_scope` at 0% | — |
| Lines | 1 to 40 per document | — |

Entered amounts with more than three decimals are rejected and never rounded. Only calculated amounts are rounded.

## Line calculation, in order

1. Extended amount = round(quantity × unit price).
2. Discount = round(extended × percent ÷ 100) for a percentage, or the entered amount. The discount cannot exceed the extended amount.
3. Net = extended − discount.
4. Tax = round(net × tax rate ÷ 100).
5. Line total = net + tax.

`round` is to 3 decimal places with the half-fils midpoint rounded away from zero (`round(numeric, 3)` in PostgreSQL, `MidpointAwayFromZero` in Rust, integer half-up on non-negative fils in Dart). All inputs are non-negative, so away from zero and half up give the same result. The extended amount must not exceed `99999999999999999.999`.

Rounding is applied once, to the exact value. Before migration 0025, PostgreSQL computed `× percent ÷ 100` with numeric division, which keeps only about 16 significant digits, so a percentage discount above roughly 100,000,000 BHD could be rounded twice and differ from the API by one fils (for example a 0.0001% discount on 200000000000499.995 gave 200000000.001 instead of 200000000.000). Such a document was refused at issue with `amounts_changed`; nothing was posted with the wrong amount. Migration 0025 multiplies by 0.01 instead, which is exact. On 5 Nov 2026 every stored invoice line and every bill line with a recorded tax rate in the business database matched the 0025 formula exactly, so no existing amount changes. Tax at 10% or 0% was never affected. 0025 was applied to the business database on 5 Nov 2026, and the same check afterwards still found every invoice line equal to the formula.

The API rejects a quantity above `999999999999.9999` with `quantity_invalid`, matching the line table limit, and returns `amount_invalid` instead of failing when quantity × price is beyond the decimal range.

Prices are tax-exclusive. There is no tax-inclusive entry anywhere in the system. If tax-inclusive prices are needed, the back-calculation and its rounding are an accounting decision (see below).

## Document totals

Subtotal, discount, tax, and total are sums of the rounded line values. Tax is rounded on each line, not once on the document total, so three lines of `0.005` at 10% carry `0.003` tax, not `0.002`. The document total must be greater than zero and not more than `99999999999999999.999`, because the receivable or payable journal line carries the whole total and a journal line cannot exceed that amount. Earlier API builds saved drafts above that total, which could never be posted. They are now rejected when saved, and the preview shows the same error.

## Purchases

The same line calculation applies to supplier bills and direct expenses.

| Line | Purchase cost (debit) | Input VAT (debit) | Payable or payment (credit) |
| --- | --- | --- | --- |
| Recoverable | net | tax | total |
| Not recoverable | net + tax | 0 | total |

A line can be recoverable only when its tax code is `standard` with a rate above zero. The API and a database trigger silently treat any other recoverable flag as not recoverable. Whether a purchase's VAT is recoverable is the accountant's choice on each line; the system does not decide it.

## Credits and additional charges

Customer and supplier credits and additional charges are separate posted documents that refer to lines of an issued invoice or posted bill. They never change the original. Amounts are positive; the kind decides the direction. Negative quantities, prices, and amounts are rejected everywhere.

`correction_slice` calculates each correction line from the original line:

- By quantity: the quantity must not exceed the quantity not yet corrected by posted, unreversed documents of the same kind. Net = round(original net × quantity ÷ original quantity) and tax = round(original tax × quantity ÷ original quantity), each capped at what remains. When the quantity equals the remainder, the remaining net and tax are taken exactly.
- By amount: the net must not exceed the remaining net. Tax = round(original tax × net ÷ original net), capped at what remains. When the net equals the remainder, the remaining tax is taken exactly.

Tax on a correction is a share of the tax actually charged on the original line, not net × rate. Correcting a line in parts therefore always adds up to the original tax. Additional charges are limited in the same way, so charges against one line cannot in total exceed that line; a larger charge needs a new invoice or bill.

## Golden cases

`docs/pricing_golden_cases.json` holds the expected results. They run in:

- Rust: `cargo test pricing_golden` (unit test in `sales_math.rs`).
- Flutter: `flutter test test/pricing_golden_test.dart`.
- PostgreSQL: `cargo test --test pricing -- --ignored` against `zoom_accounting_test`, calling `sales_line_amounts`, `purchase_line_cost`, and `correction_slice`.

Error cases list the error code the API returns. The Flutter preview only checks that an error is shown. PostgreSQL's `sales_line_amounts` does not validate inputs (the API and table constraints do), so line and document error cases are not run there.

Cases with rates other than 10% or 0% check the formula only; no such tax code can be created today.

## Decisions not made

- Tax-inclusive pricing: not supported. If required, decide whether tax is round(gross × rate ÷ (100 + rate)) per line and whether the net absorbs the rounding.
- Document-level tax rounding instead of per-line rounding: not used. Changing it would be a new calculation version.
