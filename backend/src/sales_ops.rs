use std::str::FromStr;

use rust_decimal::Decimal;
use serde_json::{Value, json};
use sqlx::{PgConnection, PgPool};
use uuid::Uuid;

use super::{
    AllocationInput, DocumentInput, DocumentLine, Invoice, InvoicePaymentEvent, InvoiceRow,
    InvoiceSummary, LineInput, LinkedDocument, PreparedLine, Quotation, QuotationSummary, Receipt,
    ReceiptAllocation, ReceiptSummary, TaxCode,
};

#[path = "sales_reports.rs"]
mod reports;
use crate::ledger::{self, LedgerError};
use crate::money::{self, format_bhd};
use crate::sales_math::{self, DocumentTotals, format_money, format_places};
#[path = "sales_activity.rs"]
mod activity;
pub use activity::{activity_csv, activity_page};
pub use reports::{aging_csv, aging_report, reconciliation, statement, statement_csv};

pub(super) struct Header {
    pub(super) document_date: String,
    pub(super) secondary_date: Option<String>,
    pub(super) reference: String,
    pub(super) description: String,
    pub(super) operation_reference: String,
}

#[derive(sqlx::FromRow)]
pub(super) struct TaxCodeRow {
    id: Uuid,
    code: String,
    name: String,
    treatment: String,
    rate: String,
    output_account_id: Option<Uuid>,
    output_account_code: String,
    output_account_name: String,
    input_account_id: Option<Uuid>,
    input_account_code: String,
    input_account_name: String,
    active: bool,
}

impl TaxCodeRow {
    pub(super) fn into_code(self) -> TaxCode {
        TaxCode {
            id: self.id,
            code: self.code,
            name: self.name,
            treatment: self.treatment,
            rate: money_text(&self.rate),
            output_account_id: self.output_account_id,
            output_account_code: self.output_account_code,
            output_account_name: self.output_account_name,
            input_account_id: self.input_account_id,
            input_account_code: self.input_account_code,
            input_account_name: self.input_account_name,
            active: self.active,
        }
    }
}

#[derive(sqlx::FromRow)]
pub(super) struct QuotationSummaryRow {
    pub(super) id: Uuid,
    pub(super) quotation_date: String,
    document_number: Option<String>,
    state: String,
    customer_name: String,
    total: String,
    operation_reference: String,
    reference: String,
}

impl QuotationSummaryRow {
    pub(super) fn into_summary(self) -> QuotationSummary {
        QuotationSummary {
            id: self.id,
            quotation_date: self.quotation_date,
            document_number: self.document_number,
            state: self.state,
            customer_name: self.customer_name,
            total: money_text(&self.total),
            operation_reference: self.operation_reference,
            reference: self.reference,
        }
    }
}

#[derive(sqlx::FromRow)]
pub(super) struct InvoiceSummaryRow {
    pub(super) id: Uuid,
    invoice_date: String,
    due_date: String,
    document_number: Option<String>,
    state: String,
    customer_name: String,
    organization_id: Uuid,
    total: String,
    outstanding: String,
    allocated_receipts: String,
    applied_credits: String,
    delivery_note_count: i64,
    operation_reference: String,
    pub(super) created_at: String,
}

impl InvoiceSummaryRow {
    pub(super) fn page_cursor(&self, by_date: bool, due: bool) -> String {
        if !by_date {
            self.created_at.clone()
        } else if due {
            self.due_date.clone()
        } else {
            self.invoice_date.clone()
        }
    }

    pub(super) fn into_summary(self, today: &str) -> InvoiceSummary {
        let total = money_text(&self.total);
        let outstanding = money_text(&self.outstanding);
        let receipts = money_text(&self.allocated_receipts);
        let credits = money_text(&self.applied_credits);
        let (settlement, overdue) = settlement(
            &self.state,
            &total,
            &outstanding,
            &receipts,
            &credits,
            &self.due_date,
            today,
        );
        InvoiceSummary {
            id: self.id,
            invoice_date: self.invoice_date,
            due_date: self.due_date,
            document_number: self.document_number,
            state: self.state,
            settlement,
            overdue,
            customer_name: self.customer_name,
            organization_id: self.organization_id,
            total,
            outstanding,
            allocated_receipts: receipts,
            applied_credits: credits,
            delivery_note_count: self.delivery_note_count,
            operation_reference: self.operation_reference,
        }
    }
}

/// The totals for every matching invoice, joined to each row of the page.
/// An empty page still returns one row, with only the totals set.
#[derive(sqlx::FromRow)]
pub(super) struct InvoiceListRow {
    pub(super) total_count: i64,
    pub(super) total_amount: String,
    pub(super) total_outstanding: String,
    pub(super) today: String,
    id: Option<Uuid>,
    invoice_date: Option<String>,
    due_date: Option<String>,
    document_number: Option<String>,
    state: Option<String>,
    customer_name: Option<String>,
    total: Option<String>,
    outstanding: Option<String>,
    allocated_receipts: Option<String>,
    applied_credits: Option<String>,
    delivery_note_count: Option<i64>,
    created_at: Option<String>,
}

impl InvoiceListRow {
    /// The row and its page cursor, or `None` for the totals-only row.
    /// The cursor is the invoice date or due date when the list is sorted by that column.
    pub(super) fn into_row(
        self,
        today: &str,
        by_date: bool,
        due: bool,
    ) -> Option<(InvoiceRow, String)> {
        let id = self.id?;
        let state = self.state.unwrap_or_default();
        let due_date = self.due_date.unwrap_or_default();
        let total = money_text(self.total.as_deref().unwrap_or("0"));
        let outstanding = money_text(self.outstanding.as_deref().unwrap_or("0"));
        let receipts = money_text(self.allocated_receipts.as_deref().unwrap_or("0"));
        let credits = money_text(self.applied_credits.as_deref().unwrap_or("0"));
        let (settlement, overdue) = settlement(
            &state,
            &total,
            &outstanding,
            &receipts,
            &credits,
            &due_date,
            today,
        );
        let invoice_date = self.invoice_date.unwrap_or_default();
        let cursor = if !by_date {
            self.created_at.unwrap_or_default()
        } else if due {
            due_date.clone()
        } else {
            invoice_date.clone()
        };
        Some((
            InvoiceRow {
                id,
                invoice_date,
                due_date,
                document_number: self.document_number,
                state,
                settlement,
                overdue,
                customer_name: self.customer_name.unwrap_or_default(),
                total,
                outstanding,
                allocated_receipts: receipts,
                delivery_note_count: self.delivery_note_count.unwrap_or(0),
            },
            cursor,
        ))
    }
}

#[derive(sqlx::FromRow)]
pub(super) struct ReceiptSummaryRow {
    pub(super) id: Uuid,
    pub(super) receipt_date: String,
    document_number: String,
    state: String,
    customer_name: String,
    organization_id: Uuid,
    amount: String,
    unallocated_amount: String,
    reference: String,
    description: String,
    cash_account_name: String,
}

impl ReceiptSummaryRow {
    pub(super) fn into_summary(self) -> ReceiptSummary {
        ReceiptSummary {
            id: self.id,
            receipt_date: self.receipt_date,
            document_number: self.document_number,
            state: self.state,
            customer_name: self.customer_name,
            organization_id: self.organization_id,
            amount: money_text(&self.amount),
            unallocated_amount: money_text(&self.unallocated_amount),
            reference: self.reference,
            description: self.description,
            cash_account_name: self.cash_account_name,
        }
    }
}

pub(super) async fn load_tax_code(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    tax_code_id: Uuid,
) -> Result<TaxCode, LedgerError> {
    let row = sqlx::query_as::<_, TaxCodeRow>(
        "SELECT t.id, t.code, t.name, t.treatment, t.rate::text AS rate, t.output_account_id,
                COALESCE(a.code, '') AS output_account_code, COALESCE(a.name, '') AS output_account_name,
                t.input_account_id, COALESCE(i.code, '') AS input_account_code,
                COALESCE(i.name, '') AS input_account_name, t.active
         FROM tax_codes t
         LEFT JOIN accounting_accounts a ON a.id = t.output_account_id
         LEFT JOIN accounting_accounts i ON i.id = t.input_account_id
         WHERE t.id = $1 AND t.company_id = $2",
    )
    .bind(tax_code_id)
    .bind(company_id)
    .fetch_optional(&mut **tx)
    .await
    .map_err(ledger::database)?
    .ok_or(LedgerError::NotFound)?;
    Ok(row.into_code())
}

pub(super) async fn insert_quotation(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    actor: Uuid,
    input: &DocumentInput,
) -> Result<Uuid, LedgerError> {
    let header = commercial_header(tx, company_id, input, false).await?;
    let (lines, totals) = prepare_lines(
        tx,
        company_id,
        &input.lines,
        false,
        &input.currency,
        &input.document_date,
    )
    .await?;
    let id = sqlx::query_scalar::<_, Uuid>(
        "INSERT INTO sales_quotations (
            company_id, organization_id, contact_id, quotation_date, valid_until, reference,
            description, operation_reference, subtotal, discount_total, tax_total, total, created_by,
            vertical_id, group_numbering
         ) VALUES (
            $1, $2, $3, $4::date, $5::date, $6, $7, $8, $9::numeric, $10::numeric, $11::numeric, $12::numeric, $13,
            $14, $15
         ) RETURNING id",
    )
    .bind(company_id)
    .bind(input.organization_id)
    .bind(input.contact_id)
    .bind(&header.document_date)
    .bind(header.secondary_date.clone())
    .bind(&header.reference)
    .bind(&header.description)
    .bind(&header.operation_reference)
    .bind(format_money(totals.subtotal))
    .bind(format_money(totals.discount))
    .bind(format_money(totals.tax))
    .bind(format_money(totals.total))
    .bind(actor)
    .bind(input.vertical_id)
    .bind(input.group_numbering)
    .fetch_one(&mut **tx)
    .await
    .map_err(ledger::database)?;
    replace_quotation_lines(tx, id, &lines).await?;
    persist_currency(tx, company_id, "sales_quotation", id, input, &lines).await?;
    Ok(id)
}

pub(super) async fn require_company_bank(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    bank_account_id: Option<Uuid>,
) -> Result<(), LedgerError> {
    let Some(id) = bank_account_id else {
        return Ok(());
    };
    let found = sqlx::query_scalar::<_, bool>(
        "SELECT EXISTS(
            SELECT 1 FROM bank_accounts WHERE id = $1 AND company_id = $2
         )",
    )
    .bind(id)
    .bind(company_id)
    .fetch_one(&mut **tx)
    .await
    .map_err(ledger::database)?;
    if found {
        return Ok(());
    }
    Err(LedgerError::Validation(
        "bank_account_id",
        "Choose a bank account from Banking.",
    ))
}

pub(super) async fn insert_invoice(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    actor: Uuid,
    source_quotation_id: Option<Uuid>,
    input: &DocumentInput,
) -> Result<Uuid, LedgerError> {
    let header = commercial_header(tx, company_id, input, true).await?;
    let (lines, totals) = prepare_lines(
        tx,
        company_id,
        &input.lines,
        true,
        &input.currency,
        &input.document_date,
    )
    .await?;
    let due = header
        .secondary_date
        .clone()
        .ok_or(LedgerError::Validation(
            "due_before_invoice",
            "Enter a due date on or after the invoice date.",
        ))?;
    require_company_bank(&mut *tx, company_id, input.bank_account_id).await?;
    let id = sqlx::query_scalar::<_, Uuid>(
        "INSERT INTO sales_invoices (
            company_id, organization_id, contact_id, source_quotation_id, invoice_date, due_date,
            reference, description, operation_reference, subtotal, discount_total, tax_total, total, created_by,
            vertical_id, group_numbering, bank_account_id
         ) VALUES (
            $1, $2, $3, $4, $5::date, $6::date, $7, $8, $9, $10::numeric, $11::numeric, $12::numeric, $13::numeric, $14,
            $15, $16, $17
         ) RETURNING id",
    )
    .bind(company_id)
    .bind(input.organization_id)
    .bind(input.contact_id)
    .bind(source_quotation_id)
    .bind(&header.document_date)
    .bind(due)
    .bind(&header.reference)
    .bind(&header.description)
    .bind(&header.operation_reference)
    .bind(format_money(totals.subtotal))
    .bind(format_money(totals.discount))
    .bind(format_money(totals.tax))
    .bind(format_money(totals.total))
    .bind(actor)
    .bind(input.vertical_id)
    .bind(input.group_numbering)
    .bind(input.bank_account_id)
    .fetch_one(&mut **tx)
    .await
    .map_err(ledger::database)?;
    replace_invoice_lines(tx, id, &lines).await?;
    persist_currency(tx, company_id, "sales_invoice", id, input, &lines).await?;
    Ok(id)
}

pub(super) async fn commercial_header(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    input: &DocumentInput,
    require_due: bool,
) -> Result<Header, LedgerError> {
    if input.group_numbering && input.vertical_id.is_some() {
        return Err(LedgerError::Validation(
            "numbering_context_conflict",
            "A reference belongs to one vertical or to the group, not both.",
        ));
    }
    let document_date = ledger::parse_date(&input.document_date)?;
    let secondary_date = match input.secondary_date.as_deref().map(str::trim) {
        Some(value) if !value.is_empty() => Some(ledger::parse_date(value)?),
        _ if require_due => {
            return Err(LedgerError::Validation(
                "due_before_invoice",
                "Enter a due date on or after the invoice date.",
            ));
        }
        _ => None,
    };
    if let Some(second) = &secondary_date
        && second < &document_date
    {
        return Err(LedgerError::Validation(
            "due_before_invoice",
            "The due date cannot be before the document date.",
        ));
    }
    require_customer(tx, company_id, input.organization_id, input.contact_id).await?;
    Ok(Header {
        document_date,
        secondary_date,
        reference: limited(&input.reference, 40, "reference")?,
        description: limited(&input.description, 200, "description")?,
        operation_reference: limited(&input.operation_reference, 80, "operation_reference")?,
    })
}

pub(super) async fn prepare_lines(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    lines: &[LineInput],
    require_revenue: bool,
    currency: &crate::currencies::CurrencyInput,
    document_date: &str,
) -> Result<(Vec<PreparedLine>, DocumentTotals), LedgerError> {
    if lines.is_empty() {
        return Err(LedgerError::Validation(
            "no_lines",
            "Add at least one line.",
        ));
    }
    if lines.len() > 40 {
        return Err(LedgerError::Validation(
            "too_many_lines",
            "A document can contain at most 40 lines.",
        ));
    }
    let locked = crate::fx::lock_input(currency, document_date)?;
    let mut prepared = Vec::with_capacity(lines.len());
    let mut amounts = Vec::with_capacity(lines.len());
    for line in lines {
        let quantity = sales_math::parse_quantity(&line.quantity).map_err(math_error)?;
        let unit = clean_unit(&line.unit)?;
        let tax_rate = tax_rate(tx, company_id, line.tax_code_id).await?;
        if require_revenue {
            require_income(tx, company_id, line.revenue_account_id).await?;
        }
        let (unit_price, discount_value, priced, foreign) = if locked.code
            == crate::currencies::ACCOUNTING_CURRENCY
        {
            let unit_price = money::parse_amount(&line.unit_price).map_err(|_| {
                LedgerError::Validation(
                    "amount_invalid",
                    "Enter a non-negative decimal amount such as 100.000.",
                )
            })?;
            let discount_value = if line.discount_kind == "percent" {
                sales_math::parse_percent(&line.discount_value).map_err(math_error)?
            } else {
                money::parse_amount(&line.discount_value).map_err(|_| {
                    LedgerError::Validation(
                        "discount_invalid",
                        "The discount must be a percentage from 0 to 100 or an amount that does not exceed the line.",
                    )
                })?
            };
            let priced = sales_math::price_line(
                quantity,
                unit_price,
                &line.discount_kind,
                discount_value,
                tax_rate,
            )
            .map_err(math_error)?;
            (unit_price, discount_value, priced, None)
        } else {
            let foreign_price =
                crate::currencies::parse_foreign(&line.unit_price, locked.minor_units)
                    .map_err(crate::fx::invalid)?;
            let discount_value = if line.discount_kind == "percent" {
                sales_math::parse_percent(&line.discount_value).map_err(math_error)?
            } else {
                crate::currencies::parse_foreign(&line.discount_value, locked.minor_units)
                    .map_err(crate::fx::invalid)?
            };
            let converted = crate::currencies::convert_line(
                quantity,
                foreign_price,
                &line.discount_kind,
                discount_value,
                tax_rate,
                &locked,
            )
            .map_err(crate::fx::invalid)?;
            let foreign = crate::fx::StoredForeignLine {
                quantity,
                unit_price: foreign_price,
                discount_kind: line.discount_kind.clone(),
                discount_value,
                net: converted.foreign_net,
                tax: converted.foreign_tax,
            };
            (
                converted.bhd_unit_price,
                converted.bhd_discount_value,
                converted.amounts,
                Some(foreign),
            )
        };
        amounts.push(priced.clone());
        prepared.push(PreparedLine {
            description: required_text(&line.description, 200, "description")?,
            quantity,
            unit,
            unit_price,
            discount_kind: line.discount_kind.clone(),
            discount_value,
            tax_code_id: line.tax_code_id,
            revenue_account_id: line.revenue_account_id,
            amounts: priced,
            foreign,
        });
    }
    let totals = sales_math::sum_lines(&amounts).map_err(math_error)?;
    Ok((prepared, totals))
}

pub(super) async fn persist_currency(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    kind: &str,
    document_id: Uuid,
    input: &DocumentInput,
    lines: &[PreparedLine],
) -> Result<(), LedgerError> {
    let locked = crate::fx::lock_input(&input.currency, &input.document_date)?;
    let stored: Vec<_> = lines
        .iter()
        .filter_map(|line| line.foreign.clone())
        .collect();
    crate::fx::store(tx, company_id, kind, document_id, &locked, &stored, None).await
}

pub(super) async fn replace_quotation_lines(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    quotation_id: Uuid,
    lines: &[PreparedLine],
) -> Result<(), LedgerError> {
    sqlx::query("DELETE FROM sales_quotation_lines WHERE quotation_id = $1")
        .bind(quotation_id)
        .execute(&mut **tx)
        .await
        .map_err(ledger::database)?;
    for (index, line) in lines.iter().enumerate() {
        sqlx::query(
            "INSERT INTO sales_quotation_lines (
                quotation_id, line_number, description, quantity, unit, unit_price, discount_kind,
                discount_value, tax_code_id, extended_amount, discount_amount, net_amount,
                tax_amount, line_total
             ) VALUES (
                $1, $2, $3, $4::numeric, $5, $6::numeric, $7, $8::numeric, $9,
                $10::numeric, $11::numeric, $12::numeric, $13::numeric, $14::numeric
             )",
        )
        .bind(quotation_id)
        .bind((index + 1) as i32)
        .bind(&line.description)
        .bind(format_places(line.quantity, 4))
        .bind(&line.unit)
        .bind(format_money(line.unit_price))
        .bind(&line.discount_kind)
        .bind(discount_text(line))
        .bind(line.tax_code_id)
        .bind(format_money(line.amounts.extended))
        .bind(format_money(line.amounts.discount))
        .bind(format_money(line.amounts.net))
        .bind(format_money(line.amounts.tax))
        .bind(format_money(line.amounts.total))
        .execute(&mut **tx)
        .await
        .map_err(ledger::database)?;
    }
    Ok(())
}

pub(super) async fn replace_invoice_lines(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    invoice_id: Uuid,
    lines: &[PreparedLine],
) -> Result<(), LedgerError> {
    sqlx::query("DELETE FROM sales_invoice_lines WHERE invoice_id = $1")
        .bind(invoice_id)
        .execute(&mut **tx)
        .await
        .map_err(ledger::database)?;
    for (index, line) in lines.iter().enumerate() {
        sqlx::query(
            "INSERT INTO sales_invoice_lines (
                invoice_id, line_number, description, quantity, unit, unit_price, discount_kind,
                discount_value, tax_code_id, revenue_account_id, extended_amount, discount_amount,
                net_amount, tax_amount, line_total
             ) VALUES (
                $1, $2, $3, $4::numeric, $5, $6::numeric, $7, $8::numeric, $9, $10,
                $11::numeric, $12::numeric, $13::numeric, $14::numeric, $15::numeric
             )",
        )
        .bind(invoice_id)
        .bind((index + 1) as i32)
        .bind(&line.description)
        .bind(format_places(line.quantity, 4))
        .bind(&line.unit)
        .bind(format_money(line.unit_price))
        .bind(&line.discount_kind)
        .bind(discount_text(line))
        .bind(line.tax_code_id)
        .bind(line.revenue_account_id)
        .bind(format_money(line.amounts.extended))
        .bind(format_money(line.amounts.discount))
        .bind(format_money(line.amounts.net))
        .bind(format_money(line.amounts.tax))
        .bind(format_money(line.amounts.total))
        .execute(&mut **tx)
        .await
        .map_err(ledger::database)?;
    }
    Ok(())
}

pub(super) async fn load_quotation(
    conn: &mut PgConnection,
    company_id: Uuid,
    quotation_id: Uuid,
) -> Result<Quotation, LedgerError> {
    let header = sqlx::query_as::<_, QuotationHeader>(QUOTATION_HEADER)
        .bind(quotation_id)
        .bind(company_id)
        .fetch_optional(&mut *conn)
        .await
        .map_err(ledger::database)?
        .ok_or(LedgerError::NotFound)?;
    let lines = load_lines(
        conn,
        "SELECT l.line_number, l.description, trim(to_char(l.quantity, '999999999990.0000')) AS quantity,
                l.unit, trim(to_char(l.unit_price, '99999999999999990.000')) AS unit_price, l.discount_kind,
                CASE WHEN l.discount_kind = 'percent' THEN trim(to_char(l.discount_value, '990.0000'))
                     ELSE trim(to_char(l.discount_value, '99999999999999990.000')) END AS discount_value,
                l.tax_code_id, t.code AS tax_code, t.name AS tax_name,
                t.treatment AS tax_treatment, t.rate::text AS tax_rate,
                NULL::uuid AS revenue_account_id, '' AS revenue_account_code, '' AS revenue_account_name,
                l.extended_amount::text AS extended_amount, l.discount_amount::text AS discount_amount,
                l.net_amount::text AS net_amount, l.tax_amount::text AS tax_amount,
                l.line_total::text AS line_total
         FROM sales_quotation_lines l
         INNER JOIN tax_codes t ON t.id = l.tax_code_id
         WHERE l.quotation_id = $1
         ORDER BY l.line_number",
        quotation_id,
    )
    .await?;
    let mut quotation = header.into_quotation(lines);
    apply_currency(
        conn,
        "sales_quotation",
        quotation_id,
        &quotation.total,
        &mut quotation.currency,
        &mut quotation.lines,
    )
    .await?;
    Ok(quotation)
}

pub(super) async fn load_invoice(
    conn: &mut PgConnection,
    company_id: Uuid,
    invoice_id: Uuid,
    today: &str,
) -> Result<Invoice, LedgerError> {
    let header = sqlx::query_as::<_, InvoiceHeader>(INVOICE_HEADER)
        .bind(invoice_id)
        .bind(company_id)
        .fetch_optional(&mut *conn)
        .await
        .map_err(ledger::database)?
        .ok_or(LedgerError::NotFound)?;
    let lines = load_lines(conn, INVOICE_LINES, invoice_id).await?;
    let (outstanding, allocated_receipts, applied_credits) =
        sqlx::query_as::<_, (String, String, String)>(
            "SELECT CASE WHEN $2 = 'issued' THEN (
                    $3::numeric
                    - COALESCE((SELECT SUM(amount) FROM receipt_allocations
                                WHERE invoice_id = $1 AND release_date IS NULL), 0)
                    - COALESCE((SELECT SUM(amount) FROM customer_credit_allocations
                                WHERE invoice_id = $1 AND release_date IS NULL), 0)
                )::text ELSE '0.000' END,
                CASE WHEN $2 = 'issued' THEN COALESCE((
                    SELECT SUM(amount) FROM receipt_allocations
                    WHERE invoice_id = $1 AND release_date IS NULL
                ), 0)::text ELSE '0.000' END,
                CASE WHEN $2 = 'issued' THEN COALESCE((
                    SELECT SUM(amount) FROM customer_credit_allocations
                    WHERE invoice_id = $1 AND release_date IS NULL
                ), 0)::text ELSE '0.000' END",
        )
        .bind(invoice_id)
        .bind(&header.state)
        .bind(&header.total)
        .fetch_one(&mut *conn)
        .await
        .map_err(ledger::database)?;
    let receipts = load_linked_receipts(conn, invoice_id).await?;
    let corrections = load_linked_corrections(conn, invoice_id).await?;
    let payments = load_payment_history(conn, company_id, invoice_id).await?;
    let mut invoice = header.into_invoice(
        lines,
        money_text(&outstanding),
        money_text(&allocated_receipts),
        money_text(&applied_credits),
        receipts,
        corrections,
        payments,
        today,
    );
    apply_currency(
        conn,
        "sales_invoice",
        invoice_id,
        &invoice.total,
        &mut invoice.currency,
        &mut invoice.lines,
    )
    .await?;
    Ok(invoice)
}

pub(super) async fn load_receipt(
    conn: &mut PgConnection,
    company_id: Uuid,
    receipt_id: Uuid,
) -> Result<Receipt, LedgerError> {
    let header = sqlx::query_as::<_, ReceiptHeader>(RECEIPT_HEADER)
        .bind(receipt_id)
        .bind(company_id)
        .fetch_optional(&mut *conn)
        .await
        .map_err(ledger::database)?
        .ok_or(LedgerError::NotFound)?;
    let allocations = sqlx::query_as::<_, AllocationRow>(
        "SELECT a.id, a.invoice_id, i.document_number AS invoice_number, a.amount::text AS amount,
                a.allocation_date::text AS allocation_date, a.release_date::text AS release_date
         FROM receipt_allocations a
         INNER JOIN sales_invoices i ON i.id = a.invoice_id
         WHERE a.receipt_id = $1
         ORDER BY a.allocation_date, a.created_at, a.id",
    )
    .bind(receipt_id)
    .fetch_all(&mut *conn)
    .await
    .map_err(ledger::database)?;
    let mut receipt = header.into_receipt(allocations);
    let paid = sqlx::query_as::<_, (Option<String>, Option<Uuid>)>(
        "SELECT bhd_paid::text, fx_journal_id FROM customer_receipts WHERE id = $1 AND company_id = $2",
    )
    .bind(receipt_id)
    .bind(company_id)
    .fetch_optional(&mut *conn)
    .await
    .map_err(ledger::database)?;
    if let Some((amount, journal)) = paid {
        if let Some(amount) = amount {
            receipt.bhd_paid = money_text(&amount);
        }
        receipt.fx_journal_id = journal;
    }
    let slices = sqlx::query_as::<_, (Uuid, String, String, String, String)>(
        "SELECT s.allocation_id, s.foreign_amount::text, s.cash_amount::text, s.settlement_rate::text,
                c.currency_code
         FROM settlement_slices s
         INNER JOIN document_currencies c
           ON c.document_kind = s.document_kind AND c.document_id = s.document_id
         WHERE s.allocation_kind = 'customer_receipt' AND s.allocation_id = ANY($1::uuid[])",
    )
    .bind(receipt.allocations.iter().map(|row| row.id).collect::<Vec<_>>())
    .fetch_all(&mut *conn)
    .await
    .map_err(ledger::database)?;
    for allocation in &mut receipt.allocations {
        if let Some((_, foreign, cash, rate, code)) =
            slices.iter().find(|row| row.0 == allocation.id)
        {
            let foreign = Decimal::from_str(foreign).unwrap_or(Decimal::ZERO);
            let rate = Decimal::from_str(rate).unwrap_or(Decimal::ONE);
            let minor = crate::currencies::find(code)
                .and_then(|entry| entry.minor_units)
                .unwrap_or(2);
            allocation.foreign_amount = Some(crate::currencies::format_foreign(foreign, minor));
            allocation.cash_amount = Some(money_text(cash));
            allocation.settlement_rate = Some(crate::currencies::format_rate(rate));
            allocation.rate_direction = Some(crate::currencies::direction(code, rate));
        }
    }
    Ok(receipt)
}

async fn apply_currency(
    conn: &mut PgConnection,
    kind: &str,
    document_id: Uuid,
    bhd_total: &str,
    currency: &mut crate::currencies::CurrencyView,
    lines: &mut [DocumentLine],
) -> Result<(), LedgerError> {
    *currency = crate::fx::view(conn, kind, document_id, bhd_total).await?;
    let prices = crate::fx::foreign_prices(conn, kind, document_id).await?;
    for line in lines.iter_mut() {
        if let Some(found) = prices.iter().find(|row| row.0 == line.line_number) {
            line.foreign_unit_price = Some(found.1.clone());
            line.foreign_net = Some(found.2.clone());
            line.foreign_tax = Some(found.3.clone());
        }
    }
    Ok(())
}

pub(super) async fn current_date(pool: &PgPool) -> Result<String, LedgerError> {
    sqlx::query_scalar("SELECT CURRENT_DATE::text")
        .fetch_one(pool)
        .await
        .map_err(ledger::database)
}

pub(super) async fn draft_state(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    _table: &str,
    company_id: Uuid,
    document_id: Uuid,
) -> LedgerError {
    let state = sqlx::query_scalar::<_, String>(
        "SELECT state FROM sales_quotations WHERE id = $1 AND company_id = $2",
    )
    .bind(document_id)
    .bind(company_id)
    .fetch_optional(&mut **tx)
    .await
    .ok()
    .flatten();
    match state.as_deref() {
        Some("draft") => LedgerError::Conflict(
            "stale_version",
            "This draft was saved somewhere else. Review it before trying again.",
        ),
        Some(_) => LedgerError::Conflict(
            "quotation_locked",
            "This quotation can no longer be changed.",
        ),
        None => LedgerError::NotFound,
    }
}

/// Why a draft save matched no row: someone saved it first, or it was issued
/// or cancelled after the editor opened. Nothing was written.
pub(super) async fn invoice_save_miss(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    invoice_id: Uuid,
) -> LedgerError {
    match invoice_miss(tx, company_id, invoice_id).await {
        LedgerError::Conflict("stale_version", _) => LedgerError::Conflict(
            "stale_version",
            "Someone else saved this draft after you opened it. Your changes were not saved and are still on screen. Reload the draft to see the latest version, then apply your changes again.",
        ),
        LedgerError::Conflict("credit_note_required", _) => LedgerError::Conflict(
            "credit_note_required",
            "This invoice was issued or cancelled after you opened it, so the draft can no longer change. Your changes were not saved and are still on screen. Correct an issued invoice with a credit note.",
        ),
        other => other,
    }
}

pub(super) async fn invoice_miss(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    invoice_id: Uuid,
) -> LedgerError {
    let state = sqlx::query_scalar::<_, String>(
        "SELECT state FROM sales_invoices WHERE id = $1 AND company_id = $2",
    )
    .bind(invoice_id)
    .bind(company_id)
    .fetch_optional(&mut **tx)
    .await
    .ok()
    .flatten();
    match state.as_deref() {
        Some("draft") => LedgerError::Conflict(
            "stale_version",
            "This draft was saved somewhere else. Review it before trying again.",
        ),
        Some(_) => LedgerError::Conflict(
            "credit_note_required",
            "This invoice was posted before it could be deleted. Credit it instead. The original invoice stays.",
        ),
        None => LedgerError::NotFound,
    }
}

pub(super) async fn audit(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    event_type: &str,
    actor: Uuid,
    company_id: Uuid,
    journal_id: Option<Uuid>,
    detail: &str,
) -> Result<(), LedgerError> {
    sqlx::query(
        "INSERT INTO security_audit_events
            (event_type, outcome, actor_user_id, company_id, journal_id, detail)
         VALUES ($1, 'success', $2, $3, $4, $5)",
    )
    .bind(event_type)
    .bind(actor)
    .bind(company_id)
    .bind(journal_id)
    .bind(detail)
    .execute(&mut **tx)
    .await
    .map_err(ledger::database)?;
    Ok(())
}

pub(super) fn quotation_state_filter(state: Option<&str>) -> Result<Option<String>, LedgerError> {
    match state {
        None => Ok(None),
        Some(value)
            if matches!(
                value,
                "draft" | "issued" | "accepted" | "cancelled" | "converted"
            ) =>
        {
            Ok(Some(value.to_owned()))
        }
        Some(_) => Err(LedgerError::Validation(
            "quotation_state",
            "Quotation state must be draft, issued, accepted, cancelled, or converted.",
        )),
    }
}

pub(super) fn invoice_state_filter(state: Option<&str>) -> Result<Option<String>, LedgerError> {
    match state {
        None => Ok(None),
        Some(value) if matches!(value, "draft" | "issued" | "cancelled") => {
            Ok(Some(value.to_owned()))
        }
        Some(_) => Err(LedgerError::Validation(
            "invoice_state",
            "Invoice state must be draft, issued, or cancelled.",
        )),
    }
}

pub(super) fn receipt_state_filter(state: Option<&str>) -> Result<Option<String>, LedgerError> {
    match state {
        None => Ok(None),
        Some(value) if matches!(value, "posted" | "reversed") => Ok(Some(value.to_owned())),
        Some(_) => Err(LedgerError::Validation(
            "receipt_state",
            "Receipt state must be posted or reversed.",
        )),
    }
}

pub(super) fn optional_range(
    from: Option<&str>,
    to: Option<&str>,
) -> Result<(Option<String>, Option<String>), LedgerError> {
    let from = from.map(ledger::parse_date).transpose()?;
    let to = to.map(ledger::parse_date).transpose()?;
    if let (Some(from), Some(to)) = (&from, &to)
        && from > to
    {
        return Err(LedgerError::Validation(
            "date_range",
            "The start date cannot be after the end date.",
        ));
    }
    Ok((from, to))
}

pub(super) fn decode_cursor(
    cursor: Option<&str>,
) -> Result<(Option<String>, Option<Uuid>), LedgerError> {
    let Some(cursor) = cursor else {
        return Ok((None, None));
    };
    let Some((time, id)) = cursor.split_once('|') else {
        return Err(LedgerError::Validation(
            "invalid_cursor",
            "The page cursor is not valid.",
        ));
    };
    let id = Uuid::parse_str(id)
        .map_err(|_| LedgerError::Validation("invalid_cursor", "The page cursor is not valid."))?;
    Ok((Some(time.to_owned()), Some(id)))
}

pub(super) fn next_cursor(count: i64, limit: i64, last: Option<(&str, Uuid)>) -> Option<String> {
    if count == limit {
        last.map(|(time, id)| format!("{time}|{id}"))
    } else {
        None
    }
}

pub(super) fn canonical_money_text(value: &str) -> Result<String, LedgerError> {
    Ok(money_text(value))
}

pub(super) fn canonical_amount(input: &str) -> Result<String, LedgerError> {
    money::parse_amount(input).map(format_bhd).map_err(|_| {
        LedgerError::Validation(
            "amount_invalid",
            "Enter a non-negative decimal amount such as 100.000.",
        )
    })
}

pub(super) fn limited(input: &str, max: usize, code: &'static str) -> Result<String, LedgerError> {
    let value = input.trim();
    if value.chars().count() <= max {
        Ok(value.to_owned())
    } else {
        Err(LedgerError::Validation(
            code,
            "A text field is missing or too long.",
        ))
    }
}

pub(super) fn required_text(
    input: &str,
    max: usize,
    code: &'static str,
) -> Result<String, LedgerError> {
    let value = input.trim();
    if (1..=max).contains(&value.chars().count()) {
        Ok(value.to_owned())
    } else {
        Err(LedgerError::Validation(
            code,
            "A text field is missing or too long.",
        ))
    }
}

pub(super) fn clean_code(input: &str) -> Result<String, LedgerError> {
    let value = input.trim().to_ascii_uppercase();
    if (1..=12).contains(&value.len())
        && value
            .chars()
            .all(|character| character.is_ascii_alphanumeric())
    {
        Ok(value)
    } else {
        Err(LedgerError::Validation(
            "tax_code",
            "A tax code is 1-12 letters or digits.",
        ))
    }
}

pub(crate) fn clean_unit(input: &str) -> Result<String, LedgerError> {
    let mut value = input.trim().to_ascii_lowercase();
    if matches!(
        value.as_str(),
        "nos" | "nos." | "no." | "number" | "numbers" | "pc" | "piece" | "pieces"
    ) {
        value = "pcs".to_owned();
    }
    if value.is_empty() || value == "none" {
        return Ok(String::new());
    }
    const UNITS: &[&str] = &[
        "pcs", "box", "ltr", "kg", "g", "m", "sqm", "cbm", "hr", "day", "month", "set", "ctn",
        "pack", "roll", "pair", "trip", "ton",
    ];
    if UNITS.contains(&value.as_str()) {
        Ok(value)
    } else {
        Err(LedgerError::Validation(
            "unit",
            "Choose a unit, or leave it as none.",
        ))
    }
}

pub(super) fn canonical_rate(
    treatment: &str,
    rate: &str,
    output_account_id: Option<Uuid>,
) -> Result<String, LedgerError> {
    if rate.trim().is_empty() {
        return Err(LedgerError::Validation(
            "tax_code",
            "Enter the tax rate. A blank rate is not zero-rated.",
        ));
    }
    let parsed = sales_math::parse_rate(rate).map_err(|_| {
        LedgerError::Validation(
            "tax_code",
            "Enter the tax rate. A blank rate is not zero-rated.",
        )
    })?;
    match treatment {
        "standard" => {
            let formatted = format_places(parsed, 3);
            if output_account_id.is_none() || formatted != sales_math::BAHRAIN_STANDARD_VAT_RATE {
                return Err(LedgerError::Validation(
                    "tax_rate",
                    "The current Bahrain standard VAT rate is 10 percent and needs an output VAT liability account.",
                ));
            }
            Ok(formatted)
        }
        "zero_rated" | "exempt" | "out_of_scope" => {
            if !parsed.is_zero() || output_account_id.is_some() {
                return Err(LedgerError::Validation(
                    "tax_treatment",
                    "Zero-rated, exempt, and out-of-scope codes use a zero rate and no output tax account.",
                ));
            }
            Ok("0.000".to_owned())
        }
        _ => Err(LedgerError::Validation(
            "tax_treatment",
            "Choose standard, zero-rated, exempt, or out of scope.",
        )),
    }
}

pub(super) fn allocation_payload(allocations: &[AllocationInput]) -> Result<String, LedgerError> {
    let mut items = Vec::new();
    for allocation in allocations {
        let amount = canonical_amount(&allocation.amount)?;
        let parsed = Decimal::from_str(&amount).map_err(|_| LedgerError::Unavailable)?;
        if parsed <= Decimal::ZERO {
            return Err(LedgerError::Validation(
                "amount_invalid",
                "Enter an allocation amount greater than zero.",
            ));
        }
        items.push(json!({
            "invoice_id": allocation.invoice_id,
            "amount": amount
        }));
    }
    Ok(Value::Array(items).to_string())
}

pub(super) fn quotation_print_lines(document: &Quotation) -> Vec<String> {
    let mut lines = party_lines(
        "Quotation",
        document.document_number.as_deref().unwrap_or("Draft"),
        &document.quotation_date,
        document.valid_until.as_deref(),
        document,
    );
    lines.push(currency_line(&document.currency));
    push_commercial(
        &mut lines,
        &document.lines,
        &document.subtotal,
        &document.discount_total,
        &document.tax_total,
        &document.total,
    );
    if !document.operation_reference.is_empty() {
        lines.push(format!(
            "Operation reference: {}",
            document.operation_reference
        ));
    }
    lines
}

pub(super) fn invoice_print_lines(document: &Invoice) -> Vec<String> {
    let heading = if document
        .lines
        .iter()
        .any(|line| line.tax_treatment != "out_of_scope")
    {
        "Tax Invoice"
    } else {
        "Invoice"
    };
    let mut lines = vec![
        heading.to_owned(),
        format!(
            "Number: {}",
            document.document_number.as_deref().unwrap_or("Draft")
        ),
        format!("Invoice date: {}", document.invoice_date),
        format!("Due date: {}", document.due_date),
        format!("State: {}", document.state),
        format!("Settlement: {}", document.settlement),
        format!(
            "Outstanding: {}",
            crate::money::group_amount(&document.outstanding)
        ),
        format!(
            "Allocated receipts: {}",
            crate::money::group_amount(&document.allocated_receipts)
        ),
        format!(
            "Applied credits: {}",
            crate::money::group_amount(&document.applied_credits)
        ),
        currency_line(&document.currency),
    ];
    if document.state == "draft" {
        lines.insert(0, "DRAFT".to_owned());
    }
    lines.extend(company_customer(
        &document.company_legal_name,
        &document.company_address,
        &document.company_tax_identifier,
        &document.company_phone,
        &document.company_email,
        &document.customer_name,
        &document.customer_address,
        &document.customer_tax_identifier,
        &document.contact_name,
    ));
    if let Some(number) = &document.source_quotation_number {
        lines.push(format!("Source quotation: {number}"));
    }
    if !document.reference.is_empty() {
        lines.push(format!("Reference: {}", document.reference));
    }
    if !document.operation_reference.is_empty() {
        lines.push(format!(
            "Operation reference: {}",
            document.operation_reference
        ));
    }
    push_commercial(
        &mut lines,
        &document.lines,
        &document.subtotal,
        &document.discount_total,
        &document.tax_total,
        &document.total,
    );
    if !document.details_frozen {
        lines.push("Draft. This is not an issued tax invoice.".to_owned());
    }
    lines
}

pub(super) fn receipt_print_lines(document: &Receipt) -> Vec<String> {
    let mut lines = vec![
        "Receipt".to_owned(),
        format!("Number: {}", document.document_number),
        format!("Date: {}", document.receipt_date),
        format!("State: {}", document.state),
        format!("Amount: {}", crate::money::group_amount(&document.amount)),
        format!(
            "Allocated: {}",
            crate::money::group_amount(&document.allocated_total)
        ),
        format!(
            "Unallocated: {}",
            crate::money::group_amount(&document.unallocated_amount)
        ),
        format!(
            "BHD paid: {}",
            crate::money::group_amount(&document.bhd_paid)
        ),
        format!(
            "Carrying amount: {}",
            crate::money::group_amount(&document.amount)
        ),
        document.policy.clone(),
    ];
    lines.extend(company_customer(
        &document.company_legal_name,
        &document.company_address,
        &document.company_tax_identifier,
        &document.company_phone,
        &document.company_email,
        &document.customer_name,
        &document.customer_address,
        &document.customer_tax_identifier,
        "",
    ));
    if !document.reference.is_empty() {
        lines.push(format!("Reference: {}", document.reference));
    }
    lines.push(format!(
        "Cash account: {} {}",
        document.cash_account_code, document.cash_account_name
    ));
    for allocation in &document.allocations {
        lines.push(format!(
            "Allocation {} {} {} released {}",
            allocation.invoice_number.as_deref().unwrap_or(""),
            allocation.allocation_date,
            crate::money::group_amount(&allocation.amount),
            allocation.release_date.as_deref().unwrap_or("-")
        ));
    }
    if let Some(date) = &document.reversal_date {
        lines.push(format!(
            "Reversed on {date}: {}",
            document.reversal_reason.as_deref().unwrap_or("")
        ));
    }
    lines
}

pub(super) fn csv_cell(value: &str) -> String {
    let protected = if value.starts_with(['=', '+', '@']) {
        format!("'{value}")
    } else {
        value.to_owned()
    };
    if protected.contains([',', '"', '\n', '\r']) {
        format!("\"{}\"", protected.replace('"', "\"\""))
    } else {
        protected
    }
}

fn party_lines(
    title: &str,
    number: &str,
    date: &str,
    valid_until: Option<&str>,
    document: &Quotation,
) -> Vec<String> {
    let mut lines = vec![
        title.to_owned(),
        format!("Number: {number}"),
        format!("Date: {date}"),
        format!("State: {}", document.state),
    ];
    if let Some(valid) = valid_until {
        lines.push(format!("Valid until: {valid}"));
    }
    lines.extend(company_customer(
        &document.company_legal_name,
        &document.company_address,
        &document.company_tax_identifier,
        &document.company_phone,
        &document.company_email,
        &document.customer_name,
        &document.customer_address,
        &document.customer_tax_identifier,
        &document.contact_name,
    ));
    if !document.reference.is_empty() {
        lines.push(format!("Reference: {}", document.reference));
    }
    lines
}

#[allow(clippy::too_many_arguments)]
fn company_customer(
    legal_name: &str,
    address: &str,
    tax_identifier: &str,
    phone: &str,
    email: &str,
    customer_name: &str,
    customer_address: &str,
    customer_tax: &str,
    contact_name: &str,
) -> Vec<String> {
    vec![
        format!("Supplier: {legal_name}"),
        format!("Supplier address: {address}"),
        format!("Supplier VAT: {tax_identifier}"),
        format!("Supplier phone: {phone}"),
        format!("Supplier email: {email}"),
        format!("Customer: {customer_name}"),
        format!("Customer address: {customer_address}"),
        format!("Customer VAT: {customer_tax}"),
        format!("Contact: {contact_name}"),
    ]
}

fn push_commercial(
    lines: &mut Vec<String>,
    document_lines: &[DocumentLine],
    subtotal: &str,
    discount_total: &str,
    tax_total: &str,
    total: &str,
) {
    for line in document_lines {
        let price = crate::money::group_amount(
            line.foreign_unit_price
                .as_deref()
                .unwrap_or(&line.unit_price),
        );
        lines.push(format!(
            "{} qty {} price {} discount {} {} net {} tax {} {} total {}",
            line.description,
            line.quantity,
            price,
            line.discount_kind,
            crate::money::group_amount(&line.discount_value),
            crate::money::group_amount(line.foreign_net.as_deref().unwrap_or(&line.net_amount)),
            line.tax_treatment,
            crate::money::group_amount(&line.tax_amount),
            crate::money::group_amount(&line.line_total)
        ));
        if line.tax_treatment == "exempt" {
            lines.push(format!("{}: exempt from VAT", line.description));
        }
        if line.tax_treatment == "zero_rated" {
            lines.push(format!("{}: zero-rated VAT", line.description));
        }
    }
    lines.push(format!(
        "Subtotal: {}",
        crate::money::group_amount(subtotal)
    ));
    lines.push(format!(
        "Discount: {}",
        crate::money::group_amount(discount_total)
    ));
    lines.push(format!("Tax: {}", crate::money::group_amount(tax_total)));
    lines.push(format!("Total: {}", crate::money::group_amount(total)));
}

fn currency_line(currency: &crate::currencies::CurrencyView) -> String {
    if currency.code == "BHD" {
        return "Currency: BHD".to_owned();
    }
    format!(
        "Currency: {} · {} · VAT {} · tax point {} · foreign {} · BHD {}",
        currency.code,
        currency.rate_direction,
        currency.vat_direction,
        currency.tax_point_date,
        crate::money::group_amount(currency.foreign_total.as_deref().unwrap_or("")),
        crate::money::group_amount(&currency.bhd_equivalent)
    )
}

async fn load_lines(
    conn: &mut PgConnection,
    sql: &'static str,
    document_id: Uuid,
) -> Result<Vec<DocumentLine>, LedgerError> {
    let rows = sqlx::query_as::<_, LineRow>(sql)
        .bind(document_id)
        .fetch_all(&mut *conn)
        .await
        .map_err(ledger::database)?;
    Ok(rows.into_iter().map(LineRow::into_line).collect())
}

async fn require_customer(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    organization_id: Uuid,
    contact_id: Option<Uuid>,
) -> Result<(), LedgerError> {
    let customer = sqlx::query_scalar::<_, bool>(
        "SELECT is_customer AND active AND archived_at IS NULL FROM organizations WHERE id = $1 AND company_id = $2",
    )
    .bind(organization_id)
    .bind(company_id)
    .fetch_optional(&mut **tx)
    .await
    .map_err(ledger::database)?;
    if customer != Some(true) {
        return Err(LedgerError::Validation(
            "not_customer",
            "Choose an active customer.",
        ));
    }
    if let Some(contact_id) = contact_id {
        let matches = sqlx::query_scalar::<_, bool>(
            "SELECT EXISTS (SELECT 1 FROM organization_contacts WHERE id = $1 AND organization_id = $2)",
        )
        .bind(contact_id)
        .bind(organization_id)
        .fetch_one(&mut **tx)
        .await
        .map_err(ledger::database)?;
        if !matches {
            return Err(LedgerError::Validation(
                "contact_mismatch",
                "That contact does not belong to the selected customer.",
            ));
        }
    }
    Ok(())
}

async fn tax_rate(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    tax_code_id: Uuid,
) -> Result<Decimal, LedgerError> {
    let row = sqlx::query_as::<_, (Uuid, bool, String)>(
        "SELECT company_id, active, rate::text FROM tax_codes WHERE id = $1",
    )
    .bind(tax_code_id)
    .fetch_optional(&mut **tx)
    .await
    .map_err(ledger::database)?;
    let Some((owner, active, rate)) = row else {
        return Err(LedgerError::Validation(
            "tax_code",
            "Choose an active tax code. A missing code is not zero-rated.",
        ));
    };
    if owner != company_id || !active {
        return Err(LedgerError::Validation(
            "tax_code",
            "Choose an active tax code. A missing code is not zero-rated.",
        ));
    }
    Decimal::from_str(&rate).map_err(|_| LedgerError::Unavailable)
}

async fn require_income(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    account_id: Option<Uuid>,
) -> Result<(), LedgerError> {
    let Some(account_id) = account_id else {
        return Err(LedgerError::Validation(
            "revenue_account",
            "Each invoice line needs an active income account owned by this company.",
        ));
    };
    let row = sqlx::query_as::<_, (Uuid, String, bool)>(
        "SELECT company_id, account_type, active FROM accounting_accounts WHERE id = $1",
    )
    .bind(account_id)
    .fetch_optional(&mut **tx)
    .await
    .map_err(ledger::database)?;
    match row {
        Some((owner, account_type, true)) if owner == company_id && account_type == "income" => {
            Ok(())
        }
        _ => Err(LedgerError::Validation(
            "revenue_account",
            "Each invoice line needs an active income account owned by this company.",
        )),
    }
}

fn discount_text(line: &PreparedLine) -> String {
    if line.discount_kind == "percent" {
        format_places(line.discount_value, 4)
    } else {
        format_money(line.discount_value)
    }
}

fn money_text(value: &str) -> String {
    Decimal::from_str(value.trim())
        .map(format_bhd)
        .unwrap_or_else(|_| "0.000".to_owned())
}

fn math_error(code: &'static str) -> LedgerError {
    match code {
        "quantity_invalid" => LedgerError::Validation(
            "quantity_invalid",
            "Quantity must be greater than zero and use at most four decimal places.",
        ),
        "discount_invalid" | "discount_kind" | "discount_exceeds_line" => LedgerError::Validation(
            "discount_invalid",
            "The discount must be a percentage from 0 to 100 or an amount that does not exceed the line.",
        ),
        "no_lines" => LedgerError::Validation("no_lines", "Add at least one line."),
        "too_many_lines" => {
            LedgerError::Validation("too_many_lines", "A document can contain at most 40 lines.")
        }
        "invoice_total" => LedgerError::Validation(
            "invoice_total",
            "The document total must be greater than zero.",
        ),
        "document_total_limit" => LedgerError::Validation(
            "document_total_limit",
            "The document total cannot exceed 99999999999999999.999 BHD.",
        ),
        _ => LedgerError::Validation(
            "amount_invalid",
            "Enter a non-negative decimal amount such as 100.000.",
        ),
    }
}

pub(super) fn settlement(
    state: &str,
    total: &str,
    outstanding: &str,
    receipts: &str,
    credits: &str,
    due: &str,
    today: &str,
) -> (String, bool) {
    if state != "issued" {
        return (state.to_owned(), false);
    }
    let total = Decimal::from_str(total).unwrap_or(Decimal::ZERO);
    let outstanding = Decimal::from_str(outstanding).unwrap_or(Decimal::ZERO);
    let receipts = Decimal::from_str(receipts).unwrap_or(Decimal::ZERO);
    let credits = Decimal::from_str(credits).unwrap_or(Decimal::ZERO);
    let overdue = outstanding > Decimal::ZERO && due < today;
    let name = if outstanding.is_zero() && credits > Decimal::ZERO && receipts.is_zero() {
        "credited"
    } else if outstanding.is_zero() && credits > Decimal::ZERO {
        "settled"
    } else if outstanding.is_zero() {
        "paid"
    } else if outstanding < total && credits > Decimal::ZERO && receipts.is_zero() {
        "part_credited"
    } else if outstanding < total && credits > Decimal::ZERO {
        "part_settled"
    } else if outstanding < total {
        "part_paid"
    } else {
        "unpaid"
    };
    (name.to_owned(), overdue)
}

#[cfg(test)]
mod unit_tests {
    use super::{canonical_rate, clean_unit};
    use uuid::Uuid;

    #[test]
    fn nos_is_stored_as_pieces() {
        assert_eq!(clean_unit("Nos").unwrap(), "pcs");
        assert_eq!(clean_unit("Sqm").unwrap(), "sqm");
        assert_eq!(clean_unit("").unwrap(), "");
    }

    #[test]
    fn standard_vat_is_ten_percent_only() {
        let account = Some(Uuid::nil());
        assert_eq!(canonical_rate("standard", "10", account).unwrap(), "10.000");
        assert!(canonical_rate("standard", "5", account).is_err());
        assert!(canonical_rate("standard", "5.000", account).is_err());
        assert!(canonical_rate("standard", "10", None).is_err());
        assert_eq!(canonical_rate("zero_rated", "0", None).unwrap(), "0.000");
    }
}

#[cfg(test)]
mod settlement_tests {
    use super::settlement;

    #[test]
    fn receipt_and_credit_leave_a_partial_settlement() {
        let (name, overdue) = settlement(
            "issued",
            "110.000",
            "48.000",
            "40.000",
            "22.000",
            "2026-01-01",
            "2026-11-05",
        );
        assert_eq!(name, "part_settled");
        assert!(overdue);
    }

    #[test]
    fn a_fully_credited_invoice_is_not_cash_paid() {
        let (name, overdue) = settlement(
            "issued",
            "110.000",
            "0.000",
            "0.000",
            "110.000",
            "2026-01-01",
            "2026-11-05",
        );
        assert_eq!(name, "credited");
        assert!(!overdue);
    }

    #[test]
    fn drafts_are_not_overdue() {
        let (name, overdue) = settlement(
            "draft",
            "110.000",
            "0.000",
            "0.000",
            "0.000",
            "2026-01-01",
            "2026-11-05",
        );
        assert_eq!(name, "draft");
        assert!(!overdue);
    }
}

#[derive(sqlx::FromRow)]
struct LineRow {
    line_number: i32,
    description: String,
    quantity: String,
    unit: String,
    unit_price: String,
    discount_kind: String,
    discount_value: String,
    tax_code_id: Uuid,
    tax_code: String,
    tax_name: String,
    tax_treatment: String,
    tax_rate: String,
    revenue_account_id: Option<Uuid>,
    revenue_account_code: String,
    revenue_account_name: String,
    extended_amount: String,
    discount_amount: String,
    net_amount: String,
    tax_amount: String,
    line_total: String,
}

impl LineRow {
    fn into_line(self) -> DocumentLine {
        DocumentLine {
            line_number: self.line_number,
            description: self.description,
            quantity: self.quantity,
            unit: self.unit,
            unit_price: money_text(&self.unit_price),
            discount_kind: self.discount_kind,
            discount_value: self.discount_value,
            tax_code_id: self.tax_code_id,
            tax_code: self.tax_code,
            tax_name: self.tax_name,
            tax_treatment: self.tax_treatment,
            tax_rate: money_text(&self.tax_rate),
            revenue_account_id: self.revenue_account_id,
            revenue_account_code: self.revenue_account_code,
            revenue_account_name: self.revenue_account_name,
            extended_amount: money_text(&self.extended_amount),
            discount_amount: money_text(&self.discount_amount),
            net_amount: money_text(&self.net_amount),
            tax_amount: money_text(&self.tax_amount),
            line_total: money_text(&self.line_total),
            foreign_unit_price: None,
            foreign_net: None,
            foreign_tax: None,
        }
    }
}

const QUOTATION_HEADER: &str = "
SELECT q.id, q.vertical_id, v.code AS vertical_code, v.name AS vertical_name, q.organization_id, q.contact_id, q.state, q.version,
       q.quotation_date::text AS quotation_date, q.valid_until::text AS valid_until,
       q.reference, q.description, q.operation_reference, q.document_number,
       q.subtotal::text AS subtotal, q.discount_total::text AS discount_total,
       q.tax_total::text AS tax_total, q.total::text AS total,
       q.customer_name AS snapshot_customer_name, q.customer_address AS snapshot_customer_address,
       q.customer_tax_identifier AS snapshot_customer_tax_identifier,
       q.contact_name AS snapshot_contact_name, q.company_legal_name, q.company_address,
       q.company_tax_identifier, q.company_phone, q.company_email, q.converted_invoice_id,
       o.name AS party_name, o.billing_address AS party_address, o.tax_identifier AS party_tax_identifier,
       COALESCE(c.name, '') AS party_contact_name,
       COALESCE(s.legal_name, '') AS live_company_legal_name,
       COALESCE(s.address, '') AS live_company_address,
       COALESCE(s.tax_identifier, '') AS live_company_tax_identifier,
       COALESCE(s.phone, '') AS live_company_phone,
       COALESCE(s.email, '') AS live_company_email
FROM sales_quotations q
INNER JOIN organizations o ON o.id = q.organization_id
LEFT JOIN organization_contacts c ON c.id = q.contact_id
LEFT JOIN accounting_settings s ON s.company_id = q.company_id
LEFT JOIN business_verticals v ON v.id = q.vertical_id
WHERE q.id = $1 AND q.company_id = $2";

#[derive(sqlx::FromRow)]
struct QuotationHeader {
    id: Uuid,
    vertical_id: Option<Uuid>,
    vertical_code: Option<String>,
    vertical_name: Option<String>,
    organization_id: Uuid,
    contact_id: Option<Uuid>,
    state: String,
    version: i64,
    quotation_date: String,
    valid_until: Option<String>,
    reference: String,
    description: String,
    operation_reference: String,
    document_number: Option<String>,
    subtotal: String,
    discount_total: String,
    tax_total: String,
    total: String,
    snapshot_customer_name: String,
    snapshot_customer_address: String,
    snapshot_customer_tax_identifier: String,
    snapshot_contact_name: String,
    company_legal_name: String,
    company_address: String,
    company_tax_identifier: String,
    company_phone: String,
    company_email: String,
    converted_invoice_id: Option<Uuid>,
    party_name: String,
    party_address: String,
    party_tax_identifier: String,
    party_contact_name: String,
    live_company_legal_name: String,
    live_company_address: String,
    live_company_tax_identifier: String,
    live_company_phone: String,
    live_company_email: String,
}

impl QuotationHeader {
    fn into_quotation(self, lines: Vec<DocumentLine>) -> Quotation {
        let frozen = self.state != "draft";
        Quotation {
            id: self.id,
            vertical_id: self.vertical_id,
            vertical_code: self.vertical_code,
            vertical_name: self.vertical_name,
            organization_id: self.organization_id,
            contact_id: self.contact_id,
            state: self.state.clone(),
            version: self.version,
            quotation_date: self.quotation_date,
            valid_until: self.valid_until,
            reference: self.reference,
            description: self.description,
            operation_reference: self.operation_reference,
            document_number: self.document_number,
            subtotal: money_text(&self.subtotal),
            discount_total: money_text(&self.discount_total),
            tax_total: money_text(&self.tax_total),
            total: money_text(&self.total),
            customer_name: present(frozen, &self.snapshot_customer_name, &self.party_name),
            customer_address: present(frozen, &self.snapshot_customer_address, &self.party_address),
            customer_tax_identifier: present(
                frozen,
                &self.snapshot_customer_tax_identifier,
                &self.party_tax_identifier,
            ),
            contact_name: present(
                frozen,
                &self.snapshot_contact_name,
                &self.party_contact_name,
            ),
            company_legal_name: present(
                frozen,
                &self.company_legal_name,
                &self.live_company_legal_name,
            ),
            company_address: present(frozen, &self.company_address, &self.live_company_address),
            company_tax_identifier: present(
                frozen,
                &self.company_tax_identifier,
                &self.live_company_tax_identifier,
            ),
            company_phone: present(frozen, &self.company_phone, &self.live_company_phone),
            company_email: present(frozen, &self.company_email, &self.live_company_email),
            details_frozen: frozen,
            converted_invoice_id: self.converted_invoice_id,
            lines,
            currency: crate::currencies::CurrencyView::bhd(&money_text(&self.total)),
        }
    }
}

const INVOICE_HEADER: &str = "
SELECT i.id, i.vertical_id, v.code AS vertical_code, v.name AS vertical_name, i.organization_id, i.contact_id, i.source_quotation_id,
       q.document_number AS source_quotation_number, i.state, i.version,
       i.invoice_date::text AS invoice_date, i.due_date::text AS due_date, i.reference,
       i.description, i.operation_reference, i.document_number,
       i.subtotal::text AS subtotal, i.discount_total::text AS discount_total,
       i.tax_total::text AS tax_total, i.total::text AS total,
       i.customer_name AS snapshot_customer_name, i.customer_address AS snapshot_customer_address,
       i.customer_tax_identifier AS snapshot_customer_tax_identifier,
       i.contact_name AS snapshot_contact_name, i.company_legal_name, i.company_address,
       i.company_tax_identifier, i.company_phone, i.company_email, i.journal_id,
       j.posted_number AS journal_number, j.business_reference AS journal_reference,
       o.name AS party_name, o.billing_address AS party_address, o.tax_identifier AS party_tax_identifier,
       COALESCE(c.name, '') AS party_contact_name,
       COALESCE(s.legal_name, '') AS live_company_legal_name,
       COALESCE(s.address, '') AS live_company_address,
       COALESCE(s.tax_identifier, '') AS live_company_tax_identifier,
       COALESCE(s.phone, '') AS live_company_phone,
       COALESCE(s.email, '') AS live_company_email,
       i.bank_account_id,
       COALESCE(bk.display_name, '') AS bank_display_name,
       COALESCE(bk.bank_name, '') AS bank_name,
       COALESCE(bk.account_number, '') AS bank_account_number,
       COALESCE(bk.iban, '') AS bank_iban,
       COALESCE(bk.account_holder, '') AS bank_holder
FROM sales_invoices i
INNER JOIN organizations o ON o.id = i.organization_id
LEFT JOIN sales_quotations q ON q.id = i.source_quotation_id
LEFT JOIN organization_contacts c ON c.id = i.contact_id
LEFT JOIN accounting_settings s ON s.company_id = i.company_id
LEFT JOIN journals j ON j.id = i.journal_id
LEFT JOIN business_verticals v ON v.id = i.vertical_id
LEFT JOIN bank_accounts bk ON bk.id = i.bank_account_id
WHERE i.id = $1 AND i.company_id = $2";

const INVOICE_LINES: &str = "
SELECT l.line_number, l.description, trim(to_char(l.quantity, '999999999990.0000')) AS quantity,
       l.unit, trim(to_char(l.unit_price, '99999999999999990.000')) AS unit_price, l.discount_kind,
       CASE WHEN l.discount_kind = 'percent' THEN trim(to_char(l.discount_value, '990.0000'))
            ELSE trim(to_char(l.discount_value, '99999999999999990.000')) END AS discount_value,
       l.tax_code_id, COALESCE(l.tax_code, t.code) AS tax_code, COALESCE(l.tax_name, t.name) AS tax_name,
       COALESCE(l.tax_treatment, t.treatment) AS tax_treatment,
       COALESCE(l.tax_rate, t.rate)::text AS tax_rate, l.revenue_account_id,
       COALESCE(a.code, '') AS revenue_account_code, COALESCE(a.name, '') AS revenue_account_name,
       l.extended_amount::text AS extended_amount, l.discount_amount::text AS discount_amount,
       l.net_amount::text AS net_amount, l.tax_amount::text AS tax_amount, l.line_total::text AS line_total
FROM sales_invoice_lines l
INNER JOIN tax_codes t ON t.id = l.tax_code_id
LEFT JOIN accounting_accounts a ON a.id = l.revenue_account_id
WHERE l.invoice_id = $1
ORDER BY l.line_number";

#[derive(sqlx::FromRow)]
struct InvoiceHeader {
    id: Uuid,
    vertical_id: Option<Uuid>,
    vertical_code: Option<String>,
    vertical_name: Option<String>,
    organization_id: Uuid,
    contact_id: Option<Uuid>,
    source_quotation_id: Option<Uuid>,
    source_quotation_number: Option<String>,
    state: String,
    version: i64,
    invoice_date: String,
    due_date: String,
    reference: String,
    description: String,
    operation_reference: String,
    document_number: Option<String>,
    subtotal: String,
    discount_total: String,
    tax_total: String,
    total: String,
    snapshot_customer_name: String,
    snapshot_customer_address: String,
    snapshot_customer_tax_identifier: String,
    snapshot_contact_name: String,
    company_legal_name: String,
    company_address: String,
    company_tax_identifier: String,
    company_phone: String,
    company_email: String,
    journal_id: Option<Uuid>,
    journal_number: Option<i64>,
    journal_reference: Option<String>,
    party_name: String,
    party_address: String,
    party_tax_identifier: String,
    party_contact_name: String,
    live_company_legal_name: String,
    live_company_address: String,
    live_company_tax_identifier: String,
    live_company_phone: String,
    live_company_email: String,
    bank_account_id: Option<Uuid>,
    bank_display_name: String,
    bank_name: String,
    bank_account_number: String,
    bank_iban: String,
    bank_holder: String,
}

impl InvoiceHeader {
    #[allow(clippy::too_many_arguments)]
    fn into_invoice(
        self,
        lines: Vec<DocumentLine>,
        outstanding: String,
        allocated_receipts: String,
        applied_credits: String,
        linked_receipts: Vec<LinkedDocument>,
        linked_corrections: Vec<LinkedDocument>,
        payment_history: Vec<InvoicePaymentEvent>,
        today: &str,
    ) -> Invoice {
        let frozen = self.state == "issued";
        let total = money_text(&self.total);
        let (settlement, overdue) = settlement(
            &self.state,
            &total,
            &outstanding,
            &allocated_receipts,
            &applied_credits,
            &self.due_date,
            today,
        );
        Invoice {
            id: self.id,
            vertical_id: self.vertical_id,
            vertical_code: self.vertical_code,
            vertical_name: self.vertical_name,
            organization_id: self.organization_id,
            contact_id: self.contact_id,
            source_quotation_id: self.source_quotation_id,
            source_quotation_number: self.source_quotation_number,
            state: self.state,
            settlement,
            overdue,
            version: self.version,
            invoice_date: self.invoice_date,
            due_date: self.due_date,
            reference: self.reference,
            description: self.description,
            operation_reference: self.operation_reference,
            document_number: self.document_number,
            subtotal: money_text(&self.subtotal),
            discount_total: money_text(&self.discount_total),
            tax_total: money_text(&self.tax_total),
            total: total.clone(),
            outstanding,
            allocated_receipts,
            applied_credits,
            customer_name: present(frozen, &self.snapshot_customer_name, &self.party_name),
            customer_address: present(frozen, &self.snapshot_customer_address, &self.party_address),
            customer_tax_identifier: present(
                frozen,
                &self.snapshot_customer_tax_identifier,
                &self.party_tax_identifier,
            ),
            contact_name: present(
                frozen,
                &self.snapshot_contact_name,
                &self.party_contact_name,
            ),
            company_legal_name: present(
                frozen,
                &self.company_legal_name,
                &self.live_company_legal_name,
            ),
            company_address: present(frozen, &self.company_address, &self.live_company_address),
            company_tax_identifier: present(
                frozen,
                &self.company_tax_identifier,
                &self.live_company_tax_identifier,
            ),
            company_phone: present(frozen, &self.company_phone, &self.live_company_phone),
            company_email: present(frozen, &self.company_email, &self.live_company_email),
            details_frozen: frozen,
            journal_id: self.journal_id,
            journal_number: self.journal_number,
            journal_reference: self.journal_reference,
            bank_account_id: self.bank_account_id,
            bank_display_name: self.bank_display_name,
            bank_name: self.bank_name,
            bank_account_number: self.bank_account_number,
            bank_iban: self.bank_iban,
            bank_holder: self.bank_holder,
            lines,
            linked_receipts,
            linked_corrections,
            payment_history,
            currency: crate::currencies::CurrencyView::bhd(&total),
        }
    }
}

async fn load_payment_history(
    conn: &mut PgConnection,
    company_id: Uuid,
    invoice_id: Uuid,
) -> Result<Vec<InvoicePaymentEvent>, LedgerError> {
    let mut events = Vec::new();
    let receipts = sqlx::query_as::<_, (Uuid, String, String, String, String, Option<String>)>(
        "SELECT r.id, r.document_number, a.allocation_date::text, a.amount::text, r.state,
                a.release_date::text
         FROM receipt_allocations a
         INNER JOIN customer_receipts r ON r.id = a.receipt_id AND r.company_id = a.company_id
         WHERE a.company_id = $1 AND a.invoice_id = $2
         ORDER BY a.allocation_date, r.document_number, a.id",
    )
    .bind(company_id)
    .bind(invoice_id)
    .fetch_all(&mut *conn)
    .await
    .map_err(ledger::database)?;
    for (id, number, date, amount, state, released) in receipts {
        events.push(payment_event(
            "receipt",
            id,
            number.clone(),
            date,
            &amount,
            state.clone(),
            "Allocated to this invoice",
        ));
        if let Some(released) = released {
            events.push(payment_event(
                "reversal",
                id,
                number,
                released,
                &amount,
                "reversed".to_owned(),
                "Receipt allocation released",
            ));
        }
    }
    let credits =
        sqlx::query_as::<_, (Uuid, String, String, String, String, Option<String>, String)>(
            "SELECT c.id, c.document_number, a.allocation_date::text, a.amount::text, c.state,
                a.release_date::text, c.kind
         FROM customer_credit_allocations a
         INNER JOIN customer_corrections c ON c.id = a.correction_id AND c.company_id = a.company_id
         WHERE a.company_id = $1 AND a.invoice_id = $2
         ORDER BY a.allocation_date, c.document_number, a.id",
        )
        .bind(company_id)
        .bind(invoice_id)
        .fetch_all(&mut *conn)
        .await
        .map_err(ledger::database)?;
    for (id, number, date, amount, state, released, kind) in credits {
        let credit = kind == "credit";
        events.push(payment_event(
            if credit { "credit" } else { "charge" },
            id,
            number.clone(),
            date,
            &amount,
            state.clone(),
            if credit {
                "Credit allocated to this invoice"
            } else {
                "Additional charge allocated to this invoice"
            },
        ));
        if let Some(released) = released {
            events.push(payment_event(
                if credit {
                    "credit_release"
                } else {
                    "charge_release"
                },
                id,
                number,
                released,
                &amount,
                "reversed".to_owned(),
                if credit {
                    "Credit allocation released"
                } else {
                    "Charge allocation released"
                },
            ));
        }
    }
    let unallocated = sqlx::query_as::<_, (Uuid, String, String, String, String, String)>(
        "SELECT c.id, c.document_number, c.correction_date::text, c.total::text, c.state, c.kind
         FROM customer_corrections c
         WHERE c.company_id = $1 AND c.source_invoice_id = $2
           AND NOT EXISTS (
                SELECT 1 FROM customer_credit_allocations a WHERE a.correction_id = c.id
           )
         ORDER BY c.correction_date, c.document_number",
    )
    .bind(company_id)
    .bind(invoice_id)
    .fetch_all(&mut *conn)
    .await
    .map_err(ledger::database)?;
    for (id, number, date, amount, state, kind) in unallocated {
        let credit = kind == "credit";
        events.push(payment_event(
            if credit { "credit" } else { "charge" },
            id,
            number,
            date,
            &amount,
            state,
            if credit {
                "Credit note not yet allocated"
            } else {
                "Additional charge on this invoice"
            },
        ));
    }
    let refunds = sqlx::query_as::<
        _,
        (
            Uuid,
            String,
            String,
            String,
            String,
            Option<String>,
            Option<String>,
        ),
    >(
        "SELECT f.id, f.document_number, f.refund_date::text, app.amount::text, f.state,
                f.reversal_date::text, app.release_date::text
         FROM customer_refund_applications app
         INNER JOIN customer_refunds f ON f.id = app.refund_id AND f.company_id = app.company_id
         WHERE app.company_id = $1
           AND (
                app.receipt_id IN (
                    SELECT receipt_id FROM receipt_allocations
                    WHERE company_id = $1 AND invoice_id = $2
                )
                OR app.correction_id IN (
                    SELECT id FROM customer_corrections
                    WHERE company_id = $1 AND source_invoice_id = $2
                )
           )
         ORDER BY f.refund_date, f.document_number, app.id",
    )
    .bind(company_id)
    .bind(invoice_id)
    .fetch_all(&mut *conn)
    .await
    .map_err(ledger::database)?;
    for (id, number, date, amount, state, reversed, released) in refunds {
        events.push(payment_event(
            "refund",
            id,
            number.clone(),
            date,
            &amount,
            state.clone(),
            "Refund of a receipt or credit on this invoice",
        ));
        if let Some(released) = released {
            events.push(payment_event(
                "refund_reversal",
                id,
                number.clone(),
                released,
                &amount,
                "reversed".to_owned(),
                "Refund application released",
            ));
        } else if state == "reversed" {
            if let Some(reversed) = reversed {
                events.push(payment_event(
                    "refund_reversal",
                    id,
                    number,
                    reversed,
                    &amount,
                    "reversed".to_owned(),
                    "Refund reversed",
                ));
            }
        }
    }
    Ok(events)
}

fn payment_event(
    kind: &str,
    id: Uuid,
    number: String,
    date: String,
    amount: &str,
    state: String,
    note: &str,
) -> InvoicePaymentEvent {
    InvoicePaymentEvent {
        kind: kind.to_owned(),
        id,
        document_number: number,
        document_date: date,
        amount: money_text(amount),
        state,
        note: note.to_owned(),
    }
}

async fn load_linked_receipts(
    conn: &mut PgConnection,
    invoice_id: Uuid,
) -> Result<Vec<LinkedDocument>, LedgerError> {
    let rows = sqlx::query_as::<_, (Uuid, String, String, String, String)>(
        "SELECT r.id, r.document_number, r.receipt_date::text, a.amount::text, r.state
         FROM receipt_allocations a
         INNER JOIN customer_receipts r ON r.id = a.receipt_id
         WHERE a.invoice_id = $1 AND a.release_date IS NULL
         ORDER BY r.receipt_date, r.document_number",
    )
    .bind(invoice_id)
    .fetch_all(&mut *conn)
    .await
    .map_err(ledger::database)?;
    Ok(rows
        .into_iter()
        .map(|(id, number, date, amount, state)| LinkedDocument {
            id,
            document_type: "receipt".to_owned(),
            document_number: number,
            document_date: date,
            amount: money_text(&amount),
            state,
        })
        .collect())
}

async fn load_linked_corrections(
    conn: &mut PgConnection,
    invoice_id: Uuid,
) -> Result<Vec<LinkedDocument>, LedgerError> {
    let rows = sqlx::query_as::<_, (Uuid, String, String, String, String, String)>(
        "SELECT id, kind, document_number, correction_date::text, total::text, state
         FROM customer_corrections
         WHERE source_invoice_id = $1
         ORDER BY correction_date, document_number",
    )
    .bind(invoice_id)
    .fetch_all(&mut *conn)
    .await
    .map_err(ledger::database)?;
    Ok(rows
        .into_iter()
        .map(|(id, kind, number, date, amount, state)| LinkedDocument {
            id,
            document_type: if kind == "credit" {
                "credit".to_owned()
            } else {
                "charge".to_owned()
            },
            document_number: number,
            document_date: date,
            amount: money_text(&amount),
            state,
        })
        .collect())
}

const RECEIPT_HEADER: &str = "
SELECT r.id, r.vertical_id, v.code AS vertical_code, v.name AS vertical_name, r.organization_id, r.receipt_date::text AS receipt_date, r.document_number, r.state,
       r.amount::text AS amount, r.reference, r.description, r.cash_account_id,
       a.code AS cash_account_code, a.name AS cash_account_name, r.customer_name, r.customer_address,
       r.customer_tax_identifier, r.company_legal_name, r.company_address, r.company_tax_identifier,
       r.company_phone, r.company_email, r.journal_id, j.posted_number AS journal_number,
       r.reversal_journal_id, r.reversal_date::text AS reversal_date, r.reversal_reason,
       COALESCE(customer_receipt_unapplied(r.id), 0)::text AS unapplied_amount
FROM customer_receipts r
INNER JOIN accounting_accounts a ON a.id = r.cash_account_id
INNER JOIN journals j ON j.id = r.journal_id
LEFT JOIN business_verticals v ON v.id = r.vertical_id
WHERE r.id = $1 AND r.company_id = $2";

#[derive(sqlx::FromRow)]
struct ReceiptHeader {
    id: Uuid,
    vertical_id: Option<Uuid>,
    vertical_code: Option<String>,
    vertical_name: Option<String>,
    organization_id: Uuid,
    receipt_date: String,
    document_number: String,
    state: String,
    amount: String,
    reference: String,
    description: String,
    cash_account_id: Uuid,
    cash_account_code: String,
    cash_account_name: String,
    customer_name: String,
    customer_address: String,
    customer_tax_identifier: String,
    company_legal_name: String,
    company_address: String,
    company_tax_identifier: String,
    company_phone: String,
    company_email: String,
    journal_id: Uuid,
    journal_number: Option<i64>,
    reversal_journal_id: Option<Uuid>,
    reversal_date: Option<String>,
    reversal_reason: Option<String>,
    unapplied_amount: String,
}

#[derive(sqlx::FromRow)]
struct AllocationRow {
    id: Uuid,
    invoice_id: Uuid,
    invoice_number: Option<String>,
    amount: String,
    allocation_date: String,
    release_date: Option<String>,
}

impl ReceiptHeader {
    fn into_receipt(self, rows: Vec<AllocationRow>) -> Receipt {
        let mut allocated = Decimal::ZERO;
        let allocations = rows
            .into_iter()
            .map(|row| {
                let amount = money_text(&row.amount);
                if row.release_date.is_none() {
                    allocated += Decimal::from_str(&amount).unwrap_or(Decimal::ZERO);
                }
                ReceiptAllocation {
                    id: row.id,
                    invoice_id: row.invoice_id,
                    invoice_number: row.invoice_number,
                    amount,
                    allocation_date: row.allocation_date,
                    release_date: row.release_date,
                    foreign_amount: None,
                    cash_amount: None,
                    settlement_rate: None,
                    rate_direction: None,
                }
            })
            .collect();
        let amount = money_text(&self.amount);
        Receipt {
            id: self.id,
            vertical_id: self.vertical_id,
            vertical_code: self.vertical_code,
            vertical_name: self.vertical_name,
            organization_id: self.organization_id,
            receipt_date: self.receipt_date,
            document_number: self.document_number,
            state: self.state,
            amount: amount.clone(),
            allocated_total: format_bhd(allocated),
            unallocated_amount: money_text(&self.unapplied_amount),
            reference: self.reference,
            description: self.description,
            cash_account_id: self.cash_account_id,
            cash_account_code: self.cash_account_code,
            cash_account_name: self.cash_account_name,
            customer_name: self.customer_name,
            customer_address: self.customer_address,
            customer_tax_identifier: self.customer_tax_identifier,
            company_legal_name: self.company_legal_name,
            company_address: self.company_address,
            company_tax_identifier: self.company_tax_identifier,
            company_phone: self.company_phone,
            company_email: self.company_email,
            journal_id: self.journal_id,
            journal_number: self.journal_number,
            reversal_journal_id: self.reversal_journal_id,
            reversal_date: self.reversal_date,
            reversal_reason: self.reversal_reason,
            policy: super::ON_ACCOUNT_POLICY.to_owned(),
            allocations,
            bhd_paid: amount.clone(),
            fx_journal_id: None,
        }
    }
}

fn present(frozen: bool, snapshot: &str, live: &str) -> String {
    if frozen && !snapshot.is_empty() {
        snapshot.to_owned()
    } else {
        live.to_owned()
    }
}
