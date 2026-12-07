use std::str::FromStr;

use rust_decimal::Decimal;
use serde::Serialize;
use sha2::{Digest, Sha256};
use sqlx::PgPool;
use uuid::Uuid;

use crate::access::{ReportScope, RowFilter};
use crate::ledger::{self, LedgerError};
use crate::sales_math::{LineAmounts, format_money};
use crate::sales_pdf;

#[path = "sales_ops.rs"]
mod ops;
pub(crate) use ops::clean_unit;
use ops::*;
pub use ops::{
    activity_csv, activity_page, aging_csv, aging_report, reconciliation, statement, statement_csv,
};

pub(crate) const ON_ACCOUNT_POLICY: &str = "A customer receipt debits cash or bank and credits receivables for the full amount when it is posted. Any amount not allocated to invoices stays on account for that customer. Allocating it later does not post cash or revenue again.";
pub(crate) const OPENING_NOTE: &str = "Opening balances posted to receivables are not assigned to a customer. They are excluded from this statement and appear as the unassigned difference on receivables reconciliation.";

#[derive(Debug, Clone)]
pub struct LineInput {
    pub description: String,
    pub quantity: String,
    pub unit: String,
    pub unit_price: String,
    pub discount_kind: String,
    pub discount_value: String,
    pub tax_code_id: Uuid,
    pub revenue_account_id: Option<Uuid>,
}

#[derive(Debug, Clone)]
pub struct DocumentInput {
    pub vertical_id: Option<Uuid>,
    pub group_numbering: bool,
    pub vertical_code: Option<String>,
    pub organization_id: Uuid,
    pub contact_id: Option<Uuid>,
    pub document_date: String,
    pub secondary_date: Option<String>,
    pub reference: String,
    pub description: String,
    pub operation_reference: String,
    pub lines: Vec<LineInput>,
    pub idempotency_key: Option<String>,
    pub bank_account_id: Option<Uuid>,
    pub currency: crate::currencies::CurrencyInput,
    /// When true, `job_id` is the invoice project. `None` clears it.
    /// When false, an existing project is checked again and left in place.
    pub link_job: bool,
    pub job_id: Option<Uuid>,
}

#[derive(Debug, Clone)]
pub struct PageFilter<'a> {
    pub state: Option<&'a str>,
    pub organization_id: Option<Uuid>,
    pub from: Option<&'a str>,
    pub to: Option<&'a str>,
    pub cursor: Option<&'a str>,
    pub limit: i64,
    pub vertical: RowFilter,
    /// An escaped `ILIKE` pattern matched against number, party, and references.
    pub search: Option<String>,
    /// `invoice_date` (newest first) or `invoice_date_asc`. Absent keeps creation order.
    pub sort: Option<&'a str>,
}

#[derive(Debug, Serialize)]
pub struct TaxCode {
    pub id: Uuid,
    pub code: String,
    pub name: String,
    pub treatment: String,
    pub rate: String,
    pub output_account_id: Option<Uuid>,
    pub output_account_code: String,
    pub output_account_name: String,
    pub input_account_id: Option<Uuid>,
    pub input_account_code: String,
    pub input_account_name: String,
    pub active: bool,
}

#[derive(Debug, Serialize)]
pub struct DocumentLine {
    pub line_number: i32,
    pub description: String,
    pub quantity: String,
    pub unit: String,
    pub unit_price: String,
    pub discount_kind: String,
    pub discount_value: String,
    pub tax_code_id: Uuid,
    pub tax_code: String,
    pub tax_name: String,
    pub tax_treatment: String,
    pub tax_rate: String,
    pub revenue_account_id: Option<Uuid>,
    pub revenue_account_code: String,
    pub revenue_account_name: String,
    pub extended_amount: String,
    pub discount_amount: String,
    pub net_amount: String,
    pub tax_amount: String,
    pub line_total: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub foreign_unit_price: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub foreign_net: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub foreign_tax: Option<String>,
}

#[derive(Debug, Serialize)]
pub struct Quotation {
    pub id: Uuid,
    pub vertical_id: Option<Uuid>,
    pub vertical_code: Option<String>,
    pub vertical_name: Option<String>,
    pub organization_id: Uuid,
    pub contact_id: Option<Uuid>,
    pub state: String,
    pub version: i64,
    pub quotation_date: String,
    pub valid_until: Option<String>,
    pub reference: String,
    pub description: String,
    pub operation_reference: String,
    pub document_number: Option<String>,
    pub subtotal: String,
    pub discount_total: String,
    pub tax_total: String,
    pub total: String,
    pub customer_name: String,
    pub customer_address: String,
    pub customer_tax_identifier: String,
    pub contact_name: String,
    pub company_legal_name: String,
    pub company_address: String,
    pub company_tax_identifier: String,
    pub company_phone: String,
    pub company_email: String,
    pub details_frozen: bool,
    pub converted_invoice_id: Option<Uuid>,
    pub lines: Vec<DocumentLine>,
    pub currency: crate::currencies::CurrencyView,
}

#[derive(Debug, Serialize)]
pub struct QuotationSummary {
    pub id: Uuid,
    pub quotation_date: String,
    pub document_number: Option<String>,
    pub state: String,
    pub customer_name: String,
    pub total: String,
    pub operation_reference: String,
    pub reference: String,
}

#[derive(Debug, Serialize)]
pub struct QuotationPage {
    pub quotations: Vec<QuotationSummary>,
    pub next_cursor: Option<String>,
    pub total_count: i64,
    pub total_amount: String,
}

#[derive(Debug, Serialize)]
pub struct Invoice {
    pub id: Uuid,
    pub vertical_id: Option<Uuid>,
    pub vertical_code: Option<String>,
    pub vertical_name: Option<String>,
    pub organization_id: Uuid,
    pub contact_id: Option<Uuid>,
    pub source_quotation_id: Option<Uuid>,
    pub source_quotation_number: Option<String>,
    pub state: String,
    pub settlement: String,
    pub overdue: bool,
    pub version: i64,
    pub invoice_date: String,
    pub due_date: String,
    pub reference: String,
    pub description: String,
    pub operation_reference: String,
    pub document_number: Option<String>,
    pub subtotal: String,
    pub discount_total: String,
    pub tax_total: String,
    pub total: String,
    pub outstanding: String,
    pub allocated_receipts: String,
    pub applied_credits: String,
    pub customer_name: String,
    pub customer_address: String,
    pub customer_tax_identifier: String,
    pub contact_name: String,
    pub company_legal_name: String,
    pub company_address: String,
    pub company_tax_identifier: String,
    pub company_phone: String,
    pub company_email: String,
    pub details_frozen: bool,
    pub journal_id: Option<Uuid>,
    pub journal_number: Option<i64>,
    pub journal_reference: Option<String>,
    pub bank_account_id: Option<Uuid>,
    pub bank_display_name: String,
    pub bank_name: String,
    pub bank_account_number: String,
    pub bank_iban: String,
    pub bank_holder: String,
    pub lines: Vec<DocumentLine>,
    pub linked_receipts: Vec<LinkedDocument>,
    pub linked_corrections: Vec<LinkedDocument>,
    pub payment_history: Vec<InvoicePaymentEvent>,
    pub currency: crate::currencies::CurrencyView,
}

#[derive(Debug, Serialize)]
pub struct InvoiceSummary {
    pub id: Uuid,
    pub invoice_date: String,
    pub due_date: String,
    pub document_number: Option<String>,
    pub state: String,
    pub settlement: String,
    pub overdue: bool,
    pub customer_name: String,
    pub organization_id: Uuid,
    pub total: String,
    pub outstanding: String,
    pub allocated_receipts: String,
    pub applied_credits: String,
    pub delivery_note_count: i64,
    pub operation_reference: String,
}

/// One Sales invoice list row: only what the list shows and its row actions use.
#[derive(Debug, Serialize)]
pub struct InvoiceRow {
    pub id: Uuid,
    pub invoice_date: String,
    pub due_date: String,
    pub document_number: Option<String>,
    pub state: String,
    pub settlement: String,
    pub overdue: bool,
    pub customer_name: String,
    pub total: String,
    pub outstanding: String,
    pub allocated_receipts: String,
    pub delivery_note_count: i64,
}

/// A bounded page of [`InvoiceRow`]. The totals cover every invoice that
/// matches the filters, not only this page.
#[derive(Debug, Serialize)]
pub struct InvoiceRowPage {
    pub invoices: Vec<InvoiceRow>,
    pub next_cursor: Option<String>,
    pub total_count: i64,
    pub total_amount: String,
    pub total_outstanding: String,
}

#[derive(Debug, Serialize)]
pub struct PayableInvoice {
    pub id: Uuid,
    pub document_number: Option<String>,
    pub customer_name: String,
    pub organization_id: Uuid,
    pub currency_code: String,
    pub outstanding: String,
    pub foreign_outstanding: Option<String>,
    pub vertical_id: Option<Uuid>,
}

#[derive(Debug, Serialize)]
pub struct PayableInvoicePage {
    pub invoices: Vec<PayableInvoice>,
}

#[derive(Debug, Serialize)]
pub struct InvoicePage {
    pub invoices: Vec<InvoiceSummary>,
    pub next_cursor: Option<String>,
    pub total_count: i64,
    pub total_amount: String,
    pub total_outstanding: String,
}

#[derive(Debug, Serialize)]
pub struct ReceiptAllocation {
    pub id: Uuid,
    pub invoice_id: Uuid,
    pub invoice_number: Option<String>,
    pub amount: String,
    pub allocation_date: String,
    pub release_date: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub foreign_amount: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cash_amount: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub settlement_rate: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub rate_direction: Option<String>,
}

#[derive(Debug, Serialize)]
pub struct Receipt {
    pub id: Uuid,
    pub vertical_id: Option<Uuid>,
    pub vertical_code: Option<String>,
    pub vertical_name: Option<String>,
    pub organization_id: Uuid,
    pub receipt_date: String,
    pub document_number: String,
    pub state: String,
    pub amount: String,
    pub allocated_total: String,
    pub unallocated_amount: String,
    pub reference: String,
    pub description: String,
    pub cash_account_id: Uuid,
    pub cash_account_code: String,
    pub cash_account_name: String,
    pub customer_name: String,
    pub customer_address: String,
    pub customer_tax_identifier: String,
    pub company_legal_name: String,
    pub company_address: String,
    pub company_tax_identifier: String,
    pub company_phone: String,
    pub company_email: String,
    pub journal_id: Uuid,
    pub journal_number: Option<i64>,
    pub reversal_journal_id: Option<Uuid>,
    pub reversal_date: Option<String>,
    pub reversal_reason: Option<String>,
    pub policy: String,
    pub allocations: Vec<ReceiptAllocation>,
    pub bhd_paid: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fx_journal_id: Option<Uuid>,
}

#[derive(Debug, Serialize)]
pub struct ReceiptSummary {
    pub id: Uuid,
    pub receipt_date: String,
    pub document_number: String,
    pub state: String,
    pub customer_name: String,
    pub organization_id: Uuid,
    pub amount: String,
    pub unallocated_amount: String,
    pub reference: String,
    pub description: String,
    pub cash_account_name: String,
}

#[derive(Debug, Serialize)]
pub struct ReceiptPage {
    pub receipts: Vec<ReceiptSummary>,
    pub next_cursor: Option<String>,
    pub total_count: i64,
    pub total_amount: String,
    pub total_unallocated: String,
}

#[derive(Debug, Clone)]
pub struct AllocationInput {
    pub invoice_id: Uuid,
    pub amount: String,
    pub foreign_amount: Option<String>,
}

#[derive(Debug, Clone)]
pub struct ReceiptInput {
    pub vertical_id: Option<Uuid>,
    pub group_numbering: bool,
    pub organization_id: Uuid,
    pub receipt_date: String,
    pub cash_account_id: Uuid,
    pub amount: String,
    pub reference: String,
    pub description: String,
    pub allocations: Vec<AllocationInput>,
    pub settlement_rate: Option<String>,
    pub settlement_rate_date: Option<String>,
    pub settlement_rate_source: Option<String>,
    pub settlement_rate_note: Option<String>,
    pub bank_fee: Option<String>,
}

#[derive(Debug, Serialize)]
pub struct StatementLine {
    pub line_date: String,
    pub kind: String,
    pub document_id: Uuid,
    pub document_number: String,
    pub description: String,
    pub debit: String,
    pub credit: String,
    pub running_balance: String,
    pub journal_id: Option<Uuid>,
}

#[derive(Debug, Serialize)]
pub struct OutstandingInvoice {
    pub invoice_id: Uuid,
    pub document_number: String,
    pub invoice_date: String,
    pub due_date: String,
    pub total: String,
    pub outstanding: String,
}

#[derive(Debug, Serialize)]
pub struct Statement {
    pub organization_id: Uuid,
    pub customer_name: String,
    pub from: String,
    pub to: String,
    pub policy: String,
    pub opening_subledger_note: String,
    pub opening_balance: String,
    pub closing_balance: String,
    pub debit_total: String,
    pub credit_total: String,
    pub line_count: i64,
    pub lines: Vec<StatementLine>,
    pub next_cursor: Option<String>,
    pub outstanding: Vec<OutstandingInvoice>,
    pub outstanding_total: String,
    pub scope: Option<ReportScope>,
}

#[derive(Debug, Clone, Serialize)]
pub struct AgingRow {
    pub organization_id: Uuid,
    pub customer_name: String,
    pub invoice_id: Uuid,
    pub document_number: String,
    pub invoice_date: String,
    pub due_date: String,
    pub total: String,
    pub outstanding: String,
    pub bucket: String,
}

#[derive(Debug, Serialize)]
pub struct AgingReport {
    pub as_of: String,
    pub rows: Vec<AgingRow>,
    pub next_cursor: Option<String>,
    pub invoice_count: i64,
    pub current: String,
    pub days_1_30: String,
    pub days_31_60: String,
    pub days_61_90: String,
    pub days_over_90: String,
    pub outstanding_total: String,
    pub unallocated_receipts: String,
    pub opening_subledger_note: String,
    pub scope: Option<ReportScope>,
}

#[derive(Debug, Serialize)]
pub struct Reconciliation {
    pub as_of: String,
    pub control_account_id: Uuid,
    pub control_balance: String,
    pub customer_subledger_total: String,
    pub unassigned_balance: String,
    pub note: String,
    pub scope: Option<ReportScope>,
}

#[derive(Debug, Clone, Serialize)]
pub struct InvoicePaymentEvent {
    pub kind: String,
    pub id: Uuid,
    pub document_number: String,
    pub document_date: String,
    pub amount: String,
    pub state: String,
    pub note: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct LinkedDocument {
    pub id: Uuid,
    pub document_type: String,
    pub document_number: String,
    pub document_date: String,
    pub amount: String,
    pub state: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct ActivityRow {
    pub id: Uuid,
    pub document_type: String,
    pub document_date: String,
    pub document_number: String,
    pub reference: String,
    pub customer_name: String,
    pub organization_id: Uuid,
    pub total: String,
    pub allocated_receipts: String,
    pub credits: String,
    pub outstanding: String,
    pub state: String,
    pub settlement: String,
    pub overdue: bool,
    pub due_date: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct ActivitySummary {
    pub as_of: String,
    pub open_invoice_amount: String,
    pub overdue_invoice_amount: String,
    pub unapplied_customer_receipts: String,
    pub available_customer_credits: String,
    pub open_additional_charges: String,
    pub open_party_openings: String,
    pub net_customer_receivable: String,
    pub note: String,
}

#[derive(Debug, Clone)]
pub struct ActivityFilter<'a> {
    pub organization_id: Option<Uuid>,
    pub document_type: Option<&'a str>,
    pub document_status: Option<&'a str>,
    pub settlement: Option<&'a str>,
    pub overdue: Option<bool>,
    pub from: Option<&'a str>,
    pub to: Option<&'a str>,
    pub view: &'a str,
    pub as_of: &'a str,
    pub query: Option<&'a str>,
    pub cursor: Option<&'a str>,
    pub limit: i64,
    pub vertical: &'a RowFilter,
}

#[derive(Debug, Serialize)]
pub struct ActivityPage {
    pub rows: Vec<ActivityRow>,
    pub next_cursor: Option<String>,
    pub summary: ActivitySummary,
    pub reconciliation: Option<Reconciliation>,
    pub scope: Option<ReportScope>,
}

#[derive(Debug, Clone, Copy)]
pub enum DocumentKind {
    Quotation,
    Invoice,
    Receipt,
}

pub async fn document_vertical(
    pool: &PgPool,
    company_id: Uuid,
    kind: DocumentKind,
    document_id: Uuid,
) -> Result<Option<Uuid>, LedgerError> {
    let sql = match kind {
        DocumentKind::Quotation => {
            "SELECT vertical_id FROM sales_quotations WHERE id = $1 AND company_id = $2"
        }
        DocumentKind::Invoice => {
            "SELECT vertical_id FROM sales_invoices WHERE id = $1 AND company_id = $2"
        }
        DocumentKind::Receipt => {
            "SELECT vertical_id FROM customer_receipts WHERE id = $1 AND company_id = $2"
        }
    };
    sqlx::query_scalar::<_, Option<Uuid>>(sql)
        .bind(document_id)
        .bind(company_id)
        .fetch_optional(pool)
        .await
        .map_err(ledger::database)?
        .ok_or(LedgerError::NotFound)
}

struct PreparedLine {
    description: String,
    quantity: Decimal,
    unit: String,
    unit_price: Decimal,
    discount_kind: String,
    discount_value: Decimal,
    tax_code_id: Uuid,
    revenue_account_id: Option<Uuid>,
    amounts: LineAmounts,
    foreign: Option<crate::fx::StoredForeignLine>,
}

pub async fn list_tax_codes(pool: &PgPool, company_id: Uuid) -> Result<Vec<TaxCode>, LedgerError> {
    let rows = sqlx::query_as::<_, TaxCodeRow>(
        "SELECT t.id, t.code, t.name, t.treatment, t.rate::text AS rate, t.output_account_id,
                COALESCE(a.code, '') AS output_account_code,
                COALESCE(a.name, '') AS output_account_name,
                t.input_account_id,
                COALESCE(i.code, '') AS input_account_code,
                COALESCE(i.name, '') AS input_account_name, t.active
         FROM tax_codes t
         LEFT JOIN accounting_accounts a ON a.id = t.output_account_id
         LEFT JOIN accounting_accounts i ON i.id = t.input_account_id
         WHERE t.company_id = $1
         ORDER BY t.code",
    )
    .bind(company_id)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    Ok(rows.into_iter().map(TaxCodeRow::into_code).collect())
}

#[allow(clippy::too_many_arguments)]
pub async fn create_tax_code(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    code: &str,
    name: &str,
    treatment: &str,
    rate: &str,
    output_account_id: Option<Uuid>,
    input_account_id: Option<Uuid>,
) -> Result<TaxCode, LedgerError> {
    let code = clean_code(code)?;
    let name = required_text(name, 80, "tax_code")?;
    let rate = canonical_rate(treatment, rate, output_account_id)?;
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    let id = sqlx::query_scalar::<_, Uuid>(
        "INSERT INTO tax_codes (company_id, code, name, treatment, rate, output_account_id, input_account_id)
         VALUES ($1, $2, $3, $4, $5::numeric, $6, $7)
         RETURNING id",
    )
    .bind(company_id)
    .bind(code)
    .bind(name)
    .bind(treatment)
    .bind(rate)
    .bind(output_account_id)
    .bind(input_account_id)
    .fetch_one(&mut *tx)
    .await
    .map_err(ledger::database)?;
    audit(
        &mut tx,
        "tax_code_saved",
        actor,
        company_id,
        None,
        "tax code saved",
    )
    .await?;
    let tax_code = load_tax_code(&mut tx, company_id, id).await?;
    tx.commit().await.map_err(ledger::database)?;
    Ok(tax_code)
}

pub async fn update_tax_code(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    tax_code_id: Uuid,
    name: &str,
    active: bool,
    input_account_id: Option<Uuid>,
) -> Result<TaxCode, LedgerError> {
    let name = required_text(name, 80, "tax_code")?;
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    // A standard code made without an input VAT account forces every purchase
    // line to non-recoverable VAT. The missing account can be added once;
    // posted lines keep the account they were posted with.
    let current = sqlx::query_as::<_, (String, Option<Uuid>)>(
        "SELECT treatment, input_account_id FROM tax_codes
         WHERE id = $1 AND company_id = $2 FOR UPDATE",
    )
    .bind(tax_code_id)
    .bind(company_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(ledger::database)?
    .ok_or(LedgerError::NotFound)?;
    let input_account_id = match (input_account_id, current.1) {
        (None, existing) => existing,
        (Some(wanted), Some(existing)) if wanted == existing => Some(existing),
        (Some(_), Some(_)) => {
            return Err(LedgerError::Validation(
                "input_vat_account_set",
                "This VAT code already has an input VAT account. It cannot be replaced.",
            ));
        }
        (Some(wanted), None) if current.0 == "standard" => Some(wanted),
        (Some(_), None) => {
            return Err(LedgerError::Validation(
                "tax_treatment",
                "Only a standard-rated VAT code has an input VAT account.",
            ));
        }
    };
    sqlx::query(
        "UPDATE tax_codes SET name = $3, active = $4, input_account_id = $5
         WHERE id = $1 AND company_id = $2",
    )
    .bind(tax_code_id)
    .bind(company_id)
    .bind(name)
    .bind(active)
    .bind(input_account_id)
    .execute(&mut *tx)
    .await
    .map_err(ledger::database)?;
    audit(
        &mut tx,
        "tax_code_saved",
        actor,
        company_id,
        None,
        "tax code updated",
    )
    .await?;
    let tax_code = load_tax_code(&mut tx, company_id, tax_code_id).await?;
    tx.commit().await.map_err(ledger::database)?;
    Ok(tax_code)
}

pub async fn list_quotations(
    pool: &PgPool,
    company_id: Uuid,
    filter: PageFilter<'_>,
) -> Result<QuotationPage, LedgerError> {
    let state = quotation_state_filter(filter.state)?;
    let (from, to) = optional_range(filter.from, filter.to)?;
    let (cursor_time, cursor_id) = decode_cursor(filter.cursor)?;
    let limit = filter.limit.clamp(1, 10_000);
    let rows = sqlx::query_as::<_, QuotationSummaryRow>(
        "SELECT q.id, q.quotation_date::text AS quotation_date, q.document_number, q.state,
                CASE WHEN q.state = 'draft' OR q.customer_name = '' THEN o.name ELSE q.customer_name END AS customer_name,
                q.total::text AS total, q.operation_reference, q.reference
         FROM sales_quotations q
         INNER JOIN organizations o ON o.id = q.organization_id
         WHERE q.company_id = $1
           AND ($2::text IS NULL OR q.state = $2)
           AND ($3::uuid IS NULL OR q.organization_id = $3)
           AND ($4::date IS NULL OR q.quotation_date >= $4::date)
           AND ($5::date IS NULL OR q.quotation_date <= $5::date)
           AND ($6::date IS NULL OR (q.quotation_date, q.id) < ($6::date, $7::uuid))
           AND ($9::uuid[] IS NULL OR q.vertical_id = ANY($9::uuid[]) OR ($10::boolean AND q.vertical_id IS NULL))
           AND ($11::text IS NULL OR concat_ws(' ', q.document_number, q.customer_name, o.name, q.reference, q.operation_reference) ILIKE $11)
         ORDER BY q.quotation_date DESC, q.id DESC
         LIMIT $8",
    )
    .bind(company_id)
    .bind(state.clone())
    .bind(filter.organization_id)
    .bind(from.clone())
    .bind(to.clone())
    .bind(cursor_time)
    .bind(cursor_id)
    .bind(limit)
    .bind(filter.vertical.ids.clone())
    .bind(filter.vertical.unassigned)
    .bind(filter.search.as_deref())
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    let totals = sqlx::query_as::<_, (i64, String)>(
        "SELECT COUNT(*)::bigint, COALESCE(SUM(q.total), 0)::text
         FROM sales_quotations q
         INNER JOIN organizations o ON o.id = q.organization_id
         WHERE q.company_id = $1
           AND ($2::text IS NULL OR q.state = $2)
           AND ($3::uuid IS NULL OR q.organization_id = $3)
           AND ($4::date IS NULL OR q.quotation_date >= $4::date)
           AND ($5::date IS NULL OR q.quotation_date <= $5::date)
           AND ($6::uuid[] IS NULL OR q.vertical_id = ANY($6::uuid[]) OR ($7::boolean AND q.vertical_id IS NULL))
           AND ($8::text IS NULL OR concat_ws(' ', q.document_number, q.customer_name, o.name, q.reference, q.operation_reference) ILIKE $8)",
    )
    .bind(company_id)
    .bind(state)
    .bind(filter.organization_id)
    .bind(from)
    .bind(to)
    .bind(filter.vertical.ids.clone())
    .bind(filter.vertical.unassigned)
    .bind(filter.search.as_deref())
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    let next_cursor = next_cursor(
        rows.len() as i64,
        limit,
        rows.last().map(|row| (row.quotation_date.as_str(), row.id)),
    );
    Ok(QuotationPage {
        quotations: rows
            .into_iter()
            .map(QuotationSummaryRow::into_summary)
            .collect(),
        next_cursor,
        total_count: totals.0,
        total_amount: canonical_money_text(&totals.1)?,
    })
}

pub async fn quotation(
    pool: &PgPool,
    company_id: Uuid,
    quotation_id: Uuid,
) -> Result<Quotation, LedgerError> {
    let mut conn = pool.acquire().await.map_err(ledger::database)?;
    load_quotation(&mut conn, company_id, quotation_id).await
}

pub async fn create_quotation(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    session: &[u8],
    mut input: DocumentInput,
) -> Result<Quotation, LedgerError> {
    if let Some(key) = input.idempotency_key.as_deref() {
        ledger::validate_key(key)?;
    }
    apply_document_company(pool, company_id, session, &mut input).await?;
    let fingerprint = document_fingerprint(&input);
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    if let Some(existing) = reserve_sales(
        &mut tx,
        company_id,
        session,
        "create_quotation",
        &input.idempotency_key,
        &fingerprint,
        input.vertical_id,
    )
    .await?
    {
        let quotation = load_quotation(&mut tx, company_id, existing).await?;
        tx.commit().await.map_err(ledger::database)?;
        return Ok(quotation);
    }
    let id = insert_quotation(&mut tx, company_id, actor, &input).await?;
    store_sales(
        &mut tx,
        company_id,
        session,
        "create_quotation",
        &input.idempotency_key,
        &fingerprint,
        id,
    )
    .await?;
    let quotation = load_quotation(&mut tx, company_id, id).await?;
    crate::audit::record_document(
        &mut tx,
        "quotation_saved",
        actor,
        company_id,
        ("sales_quotation", id),
        &format!("draft created; total {} BHD", quotation.total),
    )
    .await?;
    tx.commit().await.map_err(ledger::database)?;
    Ok(quotation)
}

pub async fn update_quotation(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    session: &[u8],
    quotation_id: Uuid,
    version: i64,
    mut input: DocumentInput,
) -> Result<Quotation, LedgerError> {
    apply_document_company(pool, company_id, session, &mut input).await?;
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    let previous =
        crate::audit::draft_total(&mut tx, "sales_quotations", company_id, quotation_id).await?;
    let header = commercial_header(&mut tx, company_id, &input, false).await?;
    let prepared = prepare_lines(
        &mut tx,
        company_id,
        &input.lines,
        false,
        &input.currency,
        &input.document_date,
    )
    .await?;
    let updated = sqlx::query(
        "UPDATE sales_quotations
         SET organization_id = $4, contact_id = $5, quotation_date = $6::date, valid_until = $7::date,
             reference = $8, description = $9, operation_reference = $10,
             subtotal = $11::numeric, discount_total = $12::numeric, tax_total = $13::numeric,
             total = $14::numeric, vertical_id = $15, group_numbering = $16,
             version = version + 1, updated_at = now()
         WHERE id = $1 AND company_id = $2 AND state = 'draft' AND version = $3",
    )
    .bind(quotation_id)
    .bind(company_id)
    .bind(version)
    .bind(input.organization_id)
    .bind(input.contact_id)
    .bind(&header.document_date)
    .bind(header.secondary_date.clone())
    .bind(&header.reference)
    .bind(&header.description)
    .bind(&header.operation_reference)
    .bind(format_money(prepared.1.subtotal))
    .bind(format_money(prepared.1.discount))
    .bind(format_money(prepared.1.tax))
    .bind(format_money(prepared.1.total))
    .bind(input.vertical_id)
    .bind(input.group_numbering)
    .execute(&mut *tx)
    .await
    .map_err(ledger::database)?;
    if updated.rows_affected() == 0 {
        return Err(draft_state(&mut tx, "sales_quotations", company_id, quotation_id).await);
    }
    replace_quotation_lines(&mut tx, quotation_id, &prepared.0).await?;
    persist_currency(
        &mut tx,
        company_id,
        "sales_quotation",
        quotation_id,
        &input,
        &prepared.0,
    )
    .await?;
    let quotation = load_quotation(&mut tx, company_id, quotation_id).await?;
    crate::audit::record_document(
        &mut tx,
        "quotation_saved",
        actor,
        company_id,
        ("sales_quotation", quotation_id),
        &crate::audit::draft_change(quotation.version, previous.as_deref(), &quotation.total),
    )
    .await?;
    tx.commit().await.map_err(ledger::database)?;
    Ok(quotation)
}

pub async fn issue_quotation(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    quotation_id: Uuid,
    version: i64,
    key: &str,
) -> Result<Quotation, LedgerError> {
    ledger::validate_key(key)?;
    prepare_document_series(
        pool,
        company_id,
        actor,
        quotation_id,
        "sales_quotations",
        &["QTN"],
    )
    .await?;
    sqlx::query_scalar::<_, Uuid>(
        "SELECT quotation_id FROM issue_sales_quotation_as_session($1, $2, $3, $4, $5)",
    )
    .bind(company_id)
    .bind(quotation_id)
    .bind(actor)
    .bind(key)
    .bind(version)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    quotation(pool, company_id, quotation_id).await
}

pub async fn accept_quotation(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    quotation_id: Uuid,
) -> Result<Quotation, LedgerError> {
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    let state = sqlx::query_scalar::<_, String>(
        "SELECT state FROM sales_quotations WHERE id = $1 AND company_id = $2 FOR UPDATE",
    )
    .bind(quotation_id)
    .bind(company_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(ledger::database)?;
    match state.as_deref() {
        Some("accepted" | "converted") => {}
        Some("issued") => {
            sqlx::query(
                "UPDATE sales_quotations
                 SET state = 'accepted', version = version + 1, updated_at = now()
                 WHERE id = $1",
            )
            .bind(quotation_id)
            .execute(&mut *tx)
            .await
            .map_err(ledger::database)?;
            crate::audit::record_document(
                &mut tx,
                "quotation_accepted",
                actor,
                company_id,
                ("sales_quotation", quotation_id),
                "quotation accepted",
            )
            .await?;
        }
        Some(_) => {
            return Err(LedgerError::Conflict(
                "quotation_locked",
                "Issue the quotation before accepting it.",
            ));
        }
        None => return Err(LedgerError::NotFound),
    }
    let quotation = load_quotation(&mut tx, company_id, quotation_id).await?;
    tx.commit().await.map_err(ledger::database)?;
    Ok(quotation)
}

pub async fn cancel_quotation(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    quotation_id: Uuid,
    version: i64,
) -> Result<Quotation, LedgerError> {
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    let updated = sqlx::query(
        "UPDATE sales_quotations
         SET state = 'cancelled', version = version + 1, updated_at = now()
         WHERE id = $1 AND company_id = $2 AND version = $3
           AND state IN ('draft', 'issued', 'accepted')",
    )
    .bind(quotation_id)
    .bind(company_id)
    .bind(version)
    .execute(&mut *tx)
    .await
    .map_err(ledger::database)?;
    if updated.rows_affected() == 0 {
        return Err(draft_state(&mut tx, "sales_quotations", company_id, quotation_id).await);
    }
    crate::audit::record_document(
        &mut tx,
        "quotation_cancelled",
        actor,
        company_id,
        ("sales_quotation", quotation_id),
        "quotation cancelled",
    )
    .await?;
    let quotation = load_quotation(&mut tx, company_id, quotation_id).await?;
    tx.commit().await.map_err(ledger::database)?;
    Ok(quotation)
}

#[allow(clippy::too_many_arguments)]
pub async fn convert_quotation(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    quotation_id: Uuid,
    key: &str,
    invoice_date: &str,
    due_date: &str,
    revenue_account_id: Option<Uuid>,
) -> Result<Invoice, LedgerError> {
    ledger::validate_key(key)?;
    let invoice_date = ledger::parse_date(invoice_date)?;
    let due_date = ledger::parse_date(due_date)?;
    if due_date < invoice_date {
        return Err(LedgerError::Validation(
            "due_before_invoice",
            "The due date cannot be before the invoice date.",
        ));
    }
    let invoice_id = sqlx::query_scalar::<_, Uuid>(
        "SELECT invoice_id FROM convert_sales_quotation_as_session($1, $2, $3, $4, $5::date, $6::date, $7)",
    )
    .bind(company_id)
    .bind(quotation_id)
    .bind(actor)
    .bind(key)
    .bind(invoice_date)
    .bind(due_date)
    .bind(revenue_account_id)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    crate::fx::copy(
        &mut tx,
        "sales_quotation",
        quotation_id,
        "sales_invoice",
        invoice_id,
    )
    .await?;
    tx.commit().await.map_err(ledger::database)?;
    invoice(pool, company_id, invoice_id).await
}

struct InvoiceListOrder {
    by_date: bool,
    due: bool,
    newest_first: bool,
    cursor_created_at: Option<String>,
    cursor_id: Option<Uuid>,
    cursor_date: Option<String>,
}

/// Invoice lists page by creation time unless `sort` asks for a date column.
/// The cursor then follows that same key, so the next page continues the order.
fn invoice_list_order(filter: &PageFilter<'_>) -> Result<InvoiceListOrder, LedgerError> {
    let (by_date, due, newest_first) = match filter.sort {
        None => (false, false, true),
        Some("invoice_date") => (true, false, true),
        Some("invoice_date_asc") => (true, false, false),
        Some("due_date") => (true, true, true),
        Some("due_date_asc") => (true, true, false),
        Some(_) => {
            return Err(LedgerError::Validation(
                "invoice_sort",
                "Sort the invoice list by invoice date or due date.",
            ));
        }
    };
    let (cursor_time, cursor_id) = decode_cursor(filter.cursor)?;
    Ok(InvoiceListOrder {
        by_date,
        due,
        newest_first,
        cursor_created_at: if by_date { None } else { cursor_time.clone() },
        cursor_id,
        cursor_date: if by_date { cursor_time } else { None },
    })
}

pub async fn list_invoices(
    pool: &PgPool,
    company_id: Uuid,
    filter: PageFilter<'_>,
) -> Result<InvoicePage, LedgerError> {
    let state = invoice_state_filter(filter.state)?;
    let (from, to) = optional_range(filter.from, filter.to)?;
    let order = invoice_list_order(&filter)?;
    let limit = filter.limit.clamp(1, 10_000);
    let today = current_date(pool).await?;
    let rows = sqlx::query_as::<_, InvoiceSummaryRow>(
        "SELECT i.id, i.invoice_date::text AS invoice_date, i.due_date::text AS due_date,
                i.document_number, i.state,
                CASE WHEN i.state = 'draft' OR i.customer_name = '' THEN o.name ELSE i.customer_name END AS customer_name,
                i.organization_id, i.total::text AS total,
                CASE WHEN i.state = 'issued' THEN (
                    i.total
                    - COALESCE((SELECT SUM(amount) FROM receipt_allocations
                                WHERE invoice_id = i.id AND release_date IS NULL), 0)
                    - COALESCE((SELECT SUM(amount) FROM customer_credit_allocations
                                WHERE invoice_id = i.id AND release_date IS NULL), 0)
                )::text ELSE '0.000' END AS outstanding,
                CASE WHEN i.state = 'issued' THEN COALESCE((
                    SELECT SUM(amount) FROM receipt_allocations
                    WHERE invoice_id = i.id AND release_date IS NULL
                ), 0)::text ELSE '0.000' END AS allocated_receipts,
                CASE WHEN i.state = 'issued' THEN COALESCE((
                    SELECT SUM(amount) FROM customer_credit_allocations
                    WHERE invoice_id = i.id AND release_date IS NULL
                ), 0)::text ELSE '0.000' END AS applied_credits,
                (SELECT COUNT(*)::bigint FROM sales_delivery_notes d
                 WHERE d.company_id = i.company_id AND d.invoice_id = i.id
                   AND d.state <> 'cancelled') AS delivery_note_count,
                i.operation_reference, i.created_at::text AS created_at
         FROM sales_invoices i
         INNER JOIN organizations o ON o.id = i.organization_id
         WHERE i.company_id = $1
           AND (
             ($2::text IS NULL AND i.state <> 'cancelled' AND NOT (
                i.state = 'issued'
                AND COALESCE((SELECT SUM(amount) FROM receipt_allocations
                              WHERE invoice_id = i.id AND release_date IS NULL), 0) = 0
                AND COALESCE((SELECT SUM(amount) FROM customer_credit_allocations
                              WHERE invoice_id = i.id AND release_date IS NULL), 0) >= i.total
             ))
             OR ($2 = 'cancelled' AND (
                i.state = 'cancelled'
                OR (i.state = 'issued'
                    AND COALESCE((SELECT SUM(amount) FROM receipt_allocations
                                  WHERE invoice_id = i.id AND release_date IS NULL), 0) = 0
                    AND COALESCE((SELECT SUM(amount) FROM customer_credit_allocations
                                  WHERE invoice_id = i.id AND release_date IS NULL), 0) >= i.total)
             ))
             OR ($2 = 'issued' AND i.state = 'issued' AND NOT (
                COALESCE((SELECT SUM(amount) FROM receipt_allocations
                          WHERE invoice_id = i.id AND release_date IS NULL), 0) = 0
                AND COALESCE((SELECT SUM(amount) FROM customer_credit_allocations
                              WHERE invoice_id = i.id AND release_date IS NULL), 0) >= i.total
             ))
             OR ($2 IS NOT NULL AND $2 NOT IN ('cancelled', 'issued') AND i.state = $2)
           )
           AND ($3::uuid IS NULL OR i.organization_id = $3)
           AND ($4::date IS NULL OR i.invoice_date >= $4::date)
           AND ($5::date IS NULL OR i.invoice_date <= $5::date)
           AND (
             ($6::timestamptz IS NULL AND $14::date IS NULL)
             OR ($6::timestamptz IS NOT NULL
                 AND (i.created_at, i.id) < ($6::timestamptz, $7::uuid))
             OR ($14::date IS NOT NULL AND $13::boolean
                 AND ((CASE WHEN $15::boolean THEN i.due_date ELSE i.invoice_date END), i.id)
                     < ($14::date, $7::uuid))
             OR ($14::date IS NOT NULL AND NOT $13::boolean
                 AND ((CASE WHEN $15::boolean THEN i.due_date ELSE i.invoice_date END), i.id)
                     > ($14::date, $7::uuid))
           )
           AND ($9::uuid[] IS NULL OR i.vertical_id = ANY($9::uuid[]) OR ($10::boolean AND i.vertical_id IS NULL))
           AND ($11::text IS NULL OR concat_ws(' ', i.document_number, i.customer_name, o.name, i.reference, i.operation_reference) ILIKE $11)
         ORDER BY
           CASE WHEN NOT $12::boolean THEN i.created_at END DESC,
           CASE WHEN $12::boolean AND $13::boolean AND NOT $15::boolean THEN i.invoice_date END DESC,
           CASE WHEN $12::boolean AND $13::boolean AND $15::boolean THEN i.due_date END DESC,
           CASE WHEN $12::boolean AND NOT $13::boolean AND NOT $15::boolean THEN i.invoice_date END ASC,
           CASE WHEN $12::boolean AND NOT $13::boolean AND $15::boolean THEN i.due_date END ASC,
           CASE WHEN NOT $12::boolean OR $13::boolean THEN i.id END DESC,
           CASE WHEN $12::boolean AND NOT $13::boolean THEN i.id END ASC
         LIMIT $8",
    )
    .bind(company_id)
    .bind(state.clone())
    .bind(filter.organization_id)
    .bind(from.clone())
    .bind(to.clone())
    .bind(order.cursor_created_at)
    .bind(order.cursor_id)
    .bind(limit)
    .bind(filter.vertical.ids.clone())
    .bind(filter.vertical.unassigned)
    .bind(filter.search.as_deref())
    .bind(order.by_date)
    .bind(order.newest_first)
    .bind(order.cursor_date)
    .bind(order.due)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    let totals = sqlx::query_as::<_, (i64, String, String)>(
        "SELECT COUNT(*)::bigint, COALESCE(SUM(total), 0)::text,
                COALESCE(SUM(
                    CASE WHEN state = 'issued' THEN
                        total
                        - COALESCE((SELECT SUM(amount) FROM receipt_allocations
                                    WHERE invoice_id = sales_invoices.id AND release_date IS NULL), 0)
                        - COALESCE((SELECT SUM(amount) FROM customer_credit_allocations
                                    WHERE invoice_id = sales_invoices.id AND release_date IS NULL), 0)
                    ELSE 0 END
                ), 0)::text
         FROM sales_invoices
         WHERE company_id = $1
           AND (
             ($2::text IS NULL AND state <> 'cancelled' AND NOT (
                state = 'issued'
                AND COALESCE((SELECT SUM(amount) FROM receipt_allocations
                              WHERE invoice_id = sales_invoices.id AND release_date IS NULL), 0) = 0
                AND COALESCE((SELECT SUM(amount) FROM customer_credit_allocations
                              WHERE invoice_id = sales_invoices.id AND release_date IS NULL), 0) >= total
             ))
             OR ($2 = 'cancelled' AND (
                state = 'cancelled'
                OR (state = 'issued'
                    AND COALESCE((SELECT SUM(amount) FROM receipt_allocations
                                  WHERE invoice_id = sales_invoices.id AND release_date IS NULL), 0) = 0
                    AND COALESCE((SELECT SUM(amount) FROM customer_credit_allocations
                                  WHERE invoice_id = sales_invoices.id AND release_date IS NULL), 0) >= total)
             ))
             OR ($2 = 'issued' AND state = 'issued' AND NOT (
                COALESCE((SELECT SUM(amount) FROM receipt_allocations
                          WHERE invoice_id = sales_invoices.id AND release_date IS NULL), 0) = 0
                AND COALESCE((SELECT SUM(amount) FROM customer_credit_allocations
                              WHERE invoice_id = sales_invoices.id AND release_date IS NULL), 0) >= total
             ))
             OR ($2 IS NOT NULL AND $2 NOT IN ('cancelled', 'issued') AND state = $2)
           )
           AND ($3::uuid IS NULL OR organization_id = $3)
           AND ($4::date IS NULL OR invoice_date >= $4::date)
           AND ($5::date IS NULL OR invoice_date <= $5::date)
           AND ($6::uuid[] IS NULL OR vertical_id = ANY($6::uuid[]) OR ($7::boolean AND vertical_id IS NULL))
           AND ($8::text IS NULL OR concat_ws(' ', document_number, customer_name,
                (SELECT name FROM organizations WHERE id = sales_invoices.organization_id),
                reference, operation_reference) ILIKE $8)",
    )
    .bind(company_id)
    .bind(state)
    .bind(filter.organization_id)
    .bind(from)
    .bind(to)
    .bind(filter.vertical.ids.clone())
    .bind(filter.vertical.unassigned)
    .bind(filter.search.as_deref())
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    let mut last = None;
    let invoices = rows
        .into_iter()
        .map(|row| {
            let key = row.page_cursor(order.by_date, order.due);
            let id = row.id;
            last = Some((key, id));
            row.into_summary(&today)
        })
        .collect::<Vec<_>>();
    let next_cursor = next_cursor(
        invoices.len() as i64,
        limit,
        last.as_ref().map(|(time, id)| (time.as_str(), *id)),
    );
    Ok(InvoicePage {
        invoices,
        next_cursor,
        total_count: totals.0,
        total_amount: canonical_money_text(&totals.1)?,
        total_outstanding: canonical_money_text(&totals.2)?,
    })
}

/// The Sales invoice list in one query: the same filters, order, cursor, and
/// amounts as [`list_invoices`], with only the fields the list shows. Each
/// invoice's receipts and credits are summed once, and the totals cover every
/// matching invoice, whatever page is shown.
pub async fn list_invoice_rows(
    pool: &PgPool,
    company_id: Uuid,
    filter: PageFilter<'_>,
) -> Result<InvoiceRowPage, LedgerError> {
    let state = invoice_state_filter(filter.state)?;
    let (from, to) = optional_range(filter.from, filter.to)?;
    let order = invoice_list_order(&filter)?;
    let limit = filter.limit.clamp(1, 100);
    let rows = sqlx::query_as::<_, InvoiceListRow>(
        "WITH filtered AS (
             SELECT i.id, i.created_at, i.invoice_date, i.due_date, i.document_number, i.state,
                    i.total,
                    CASE WHEN i.state = 'draft' OR i.customer_name = '' THEN o.name
                         ELSE i.customer_name END AS customer_name,
                    COALESCE(r.amount, 0) AS receipts,
                    COALESCE(c.amount, 0) AS credits
             FROM sales_invoices i
             INNER JOIN organizations o ON o.id = i.organization_id
             LEFT JOIN LATERAL (
                 SELECT SUM(amount) AS amount FROM receipt_allocations
                 WHERE invoice_id = i.id AND release_date IS NULL
             ) r ON i.state = 'issued'
             LEFT JOIN LATERAL (
                 SELECT SUM(amount) AS amount FROM customer_credit_allocations
                 WHERE invoice_id = i.id AND release_date IS NULL
             ) c ON i.state = 'issued'
             WHERE i.company_id = $1
               AND ($3::uuid IS NULL OR i.organization_id = $3)
               AND ($4::date IS NULL OR i.invoice_date >= $4::date)
               AND ($5::date IS NULL OR i.invoice_date <= $5::date)
               AND ($8::uuid[] IS NULL OR i.vertical_id = ANY($8::uuid[])
                    OR ($9::boolean AND i.vertical_id IS NULL))
               AND ($10::text IS NULL OR concat_ws(' ', i.document_number, i.customer_name,
                    o.name, i.reference, i.operation_reference) ILIKE $10)
         ),
         scoped AS (
             SELECT * FROM filtered f
             WHERE ($2::text IS NULL AND f.state <> 'cancelled'
                    AND NOT (f.state = 'issued' AND f.receipts = 0 AND f.credits >= f.total))
                OR ($2 = 'cancelled' AND (f.state = 'cancelled'
                    OR (f.state = 'issued' AND f.receipts = 0 AND f.credits >= f.total)))
                OR ($2 = 'issued' AND f.state = 'issued'
                    AND NOT (f.receipts = 0 AND f.credits >= f.total))
                OR ($2 IS NOT NULL AND $2 NOT IN ('cancelled', 'issued') AND f.state = $2)
         ),
         totals AS (
             SELECT COUNT(*)::bigint AS total_count,
                    COALESCE(SUM(total), 0)::text AS total_amount,
                    COALESCE(SUM(CASE WHEN state = 'issued' THEN total - receipts - credits
                                      ELSE 0 END), 0)::text AS total_outstanding
             FROM scoped
         ),
         page AS (
             SELECT s.*,
                    (SELECT COUNT(*)::bigint FROM sales_delivery_notes d
                     WHERE d.company_id = $1 AND d.invoice_id = s.id
                       AND d.state <> 'cancelled') AS delivery_note_count
             FROM scoped s
             WHERE (
               ($6::timestamptz IS NULL AND $14::date IS NULL)
               OR ($6::timestamptz IS NOT NULL
                   AND (s.created_at, s.id) < ($6::timestamptz, $7::uuid))
               OR ($14::date IS NOT NULL AND $13::boolean
                   AND ((CASE WHEN $15::boolean THEN s.due_date ELSE s.invoice_date END), s.id)
                       < ($14::date, $7::uuid))
               OR ($14::date IS NOT NULL AND NOT $13::boolean
                   AND ((CASE WHEN $15::boolean THEN s.due_date ELSE s.invoice_date END), s.id)
                       > ($14::date, $7::uuid))
             )
             ORDER BY
               CASE WHEN NOT $12::boolean THEN s.created_at END DESC,
               CASE WHEN $12::boolean AND $13::boolean AND NOT $15::boolean THEN s.invoice_date END DESC,
               CASE WHEN $12::boolean AND $13::boolean AND $15::boolean THEN s.due_date END DESC,
               CASE WHEN $12::boolean AND NOT $13::boolean AND NOT $15::boolean THEN s.invoice_date END ASC,
               CASE WHEN $12::boolean AND NOT $13::boolean AND $15::boolean THEN s.due_date END ASC,
               CASE WHEN NOT $12::boolean OR $13::boolean THEN s.id END DESC,
               CASE WHEN $12::boolean AND NOT $13::boolean THEN s.id END ASC
             LIMIT $11
         )
         SELECT t.total_count, t.total_amount, t.total_outstanding, CURRENT_DATE::text AS today,
                p.id, p.invoice_date::text AS invoice_date, p.due_date::text AS due_date,
                p.document_number, p.state, p.customer_name, p.total::text AS total,
                (CASE WHEN p.state = 'issued' THEN p.total - p.receipts - p.credits
                      ELSE 0 END)::text AS outstanding,
                p.receipts::text AS allocated_receipts, p.credits::text AS applied_credits,
                p.delivery_note_count, p.created_at::text AS created_at
         FROM totals t
         LEFT JOIN page p ON true
         ORDER BY
           CASE WHEN NOT $12::boolean THEN p.created_at END DESC,
           CASE WHEN $12::boolean AND $13::boolean AND NOT $15::boolean THEN p.invoice_date END DESC,
           CASE WHEN $12::boolean AND $13::boolean AND $15::boolean THEN p.due_date END DESC,
           CASE WHEN $12::boolean AND NOT $13::boolean AND NOT $15::boolean THEN p.invoice_date END ASC,
           CASE WHEN $12::boolean AND NOT $13::boolean AND $15::boolean THEN p.due_date END ASC,
           CASE WHEN NOT $12::boolean OR $13::boolean THEN p.id END DESC,
           CASE WHEN $12::boolean AND NOT $13::boolean THEN p.id END ASC",
    )
    .bind(company_id)
    .bind(state)
    .bind(filter.organization_id)
    .bind(from)
    .bind(to)
    .bind(order.cursor_created_at)
    .bind(order.cursor_id)
    .bind(filter.vertical.ids.clone())
    .bind(filter.vertical.unassigned)
    .bind(filter.search.as_deref())
    .bind(limit)
    .bind(order.by_date)
    .bind(order.newest_first)
    .bind(order.cursor_date)
    .bind(order.due)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    let Some(first) = rows.first() else {
        return Err(LedgerError::Unavailable);
    };
    let total_count = first.total_count;
    let total_amount = canonical_money_text(&first.total_amount)?;
    let total_outstanding = canonical_money_text(&first.total_outstanding)?;
    let today = first.today.clone();
    let mut invoices = Vec::with_capacity(rows.len());
    let mut last = None;
    for row in rows {
        if let Some((invoice, cursor)) = row.into_row(&today, order.by_date, order.due) {
            last = Some((cursor, invoice.id));
            invoices.push(invoice);
        }
    }
    let next_cursor = next_cursor(
        invoices.len() as i64,
        limit,
        last.as_ref().map(|(time, id)| (time.as_str(), *id)),
    );
    Ok(InvoiceRowPage {
        invoices,
        next_cursor,
        total_count,
        total_amount,
        total_outstanding,
    })
}

pub async fn list_payable_invoices(
    pool: &PgPool,
    company_id: Uuid,
    filter: PageFilter<'_>,
) -> Result<PayableInvoicePage, LedgerError> {
    let limit = filter.limit.clamp(1, 25);
    let rows = sqlx::query_as::<
        _,
        (
            Uuid,
            Option<String>,
            String,
            Uuid,
            String,
            String,
            Option<String>,
            Option<Uuid>,
        ),
    >(
        "SELECT id, document_number, customer_name, organization_id, currency_code,
                outstanding::text, foreign_outstanding, vertical_id
         FROM (
             SELECT i.id, i.document_number,
                    CASE WHEN i.customer_name = '' THEN o.name ELSE i.customer_name END AS customer_name,
                    i.organization_id,
                    COALESCE(c.currency_code, 'BHD') AS currency_code,
                    i.total
                      - COALESCE((SELECT SUM(amount) FROM receipt_allocations
                                  WHERE invoice_id = i.id AND release_date IS NULL), 0)
                      - COALESCE((SELECT SUM(amount) FROM customer_credit_allocations
                                  WHERE invoice_id = i.id AND release_date IS NULL), 0)
                      AS outstanding,
                    CASE WHEN c.currency_code IS NULL OR c.currency_code = 'BHD' THEN NULL
                         ELSE (
                             c.foreign_total - COALESCE((
                                 SELECT SUM(s.foreign_amount) FROM settlement_slices s
                                 WHERE s.document_kind = 'sales_invoice'
                                   AND s.document_id = i.id
                                   AND s.released_on IS NULL
                             ), 0)
                         )::text
                    END AS foreign_outstanding,
                    i.vertical_id, i.created_at
             FROM sales_invoices i
             INNER JOIN organizations o ON o.id = i.organization_id
             LEFT JOIN document_currencies c
               ON c.document_kind = 'sales_invoice' AND c.document_id = i.id
             WHERE i.company_id = $1
               AND i.state = 'issued'
               AND ($2::uuid[] IS NULL OR i.vertical_id = ANY($2::uuid[]) OR ($3::boolean AND i.vertical_id IS NULL))
               AND ($4::text IS NULL OR concat_ws(' ', i.document_number, i.customer_name, o.name) ILIKE $4)
         ) open
         WHERE outstanding > 0
         ORDER BY created_at DESC, id DESC
         LIMIT $5",
    )
    .bind(company_id)
    .bind(filter.vertical.ids.clone())
    .bind(filter.vertical.unassigned)
    .bind(filter.search.as_deref())
    .bind(limit)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    let mut invoices = Vec::with_capacity(rows.len());
    for row in rows {
        invoices.push(PayableInvoice {
            id: row.0,
            document_number: row.1,
            customer_name: row.2,
            organization_id: row.3,
            currency_code: row.4,
            outstanding: canonical_money_text(&row.5)?,
            foreign_outstanding: row.6.map(trim_decimal_text),
            vertical_id: row.7,
        });
    }
    Ok(PayableInvoicePage { invoices })
}

fn trim_decimal_text(value: String) -> String {
    let trimmed = value.trim();
    if !trimmed.contains('.') {
        return trimmed.to_owned();
    }
    let stripped = trimmed.trim_end_matches('0').trim_end_matches('.');
    if stripped.is_empty() {
        "0".to_owned()
    } else {
        stripped.to_owned()
    }
}

pub async fn invoice(
    pool: &PgPool,
    company_id: Uuid,
    invoice_id: Uuid,
) -> Result<Invoice, LedgerError> {
    let mut conn = pool.acquire().await.map_err(ledger::database)?;
    let today = current_date(pool).await?;
    load_invoice(&mut conn, company_id, invoice_id, &today).await
}

pub async fn insert_draft(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    actor: Uuid,
    input: &DocumentInput,
) -> Result<Uuid, LedgerError> {
    ops::insert_invoice(tx, company_id, actor, None, input).await
}

pub async fn create_invoice(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    session: &[u8],
    mut input: DocumentInput,
) -> Result<Invoice, LedgerError> {
    if let Some(key) = input.idempotency_key.as_deref() {
        ledger::validate_key(key)?;
    }
    apply_document_company(pool, company_id, session, &mut input).await?;
    let fingerprint = document_fingerprint(&input);
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    if let Some(existing) = reserve_sales(
        &mut tx,
        company_id,
        session,
        "create_invoice",
        &input.idempotency_key,
        &fingerprint,
        input.vertical_id,
    )
    .await?
    {
        let today = current_date(pool).await?;
        let invoice = load_invoice(&mut tx, company_id, existing, &today).await?;
        tx.commit().await.map_err(ledger::database)?;
        return Ok(invoice);
    }
    let id = insert_invoice(&mut tx, company_id, actor, None, &input).await?;
    crate::jobs::assign_invoice_job(&mut tx, company_id, actor, id, input.link_job, input.job_id)
        .await?;
    store_sales(
        &mut tx,
        company_id,
        session,
        "create_invoice",
        &input.idempotency_key,
        &fingerprint,
        id,
    )
    .await?;
    let today = current_date(pool).await?;
    let invoice = load_invoice(&mut tx, company_id, id, &today).await?;
    crate::audit::record_document(
        &mut tx,
        "sales_invoice_saved",
        actor,
        company_id,
        ("sales_invoice", id),
        &format!("draft created; total {} BHD", invoice.total),
    )
    .await?;
    tx.commit().await.map_err(ledger::database)?;
    Ok(invoice)
}

pub async fn update_invoice(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    session: &[u8],
    invoice_id: Uuid,
    version: i64,
    mut input: DocumentInput,
) -> Result<Invoice, LedgerError> {
    apply_document_company(pool, company_id, session, &mut input).await?;
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    let previous =
        crate::audit::draft_total(&mut tx, "sales_invoices", company_id, invoice_id).await?;
    let header = commercial_header(&mut tx, company_id, &input, true).await?;
    let prepared = prepare_lines(
        &mut tx,
        company_id,
        &input.lines,
        true,
        &input.currency,
        &input.document_date,
    )
    .await?;
    require_company_bank(&mut tx, company_id, input.bank_account_id).await?;
    let updated = sqlx::query(
        "UPDATE sales_invoices
         SET organization_id = $4, contact_id = $5, invoice_date = $6::date, due_date = $7::date,
             reference = $8, description = $9, operation_reference = $10,
             subtotal = $11::numeric, discount_total = $12::numeric, tax_total = $13::numeric,
             total = $14::numeric, vertical_id = $15, group_numbering = $16,
             bank_account_id = $17,
             version = version + 1, updated_at = now()
         WHERE id = $1 AND company_id = $2 AND state = 'draft' AND version = $3",
    )
    .bind(invoice_id)
    .bind(company_id)
    .bind(version)
    .bind(input.organization_id)
    .bind(input.contact_id)
    .bind(&header.document_date)
    .bind(header.secondary_date.clone())
    .bind(&header.reference)
    .bind(&header.description)
    .bind(&header.operation_reference)
    .bind(format_money(prepared.1.subtotal))
    .bind(format_money(prepared.1.discount))
    .bind(format_money(prepared.1.tax))
    .bind(format_money(prepared.1.total))
    .bind(input.vertical_id)
    .bind(input.group_numbering)
    .bind(input.bank_account_id)
    .execute(&mut *tx)
    .await
    .map_err(ledger::database)?;
    if updated.rows_affected() == 0 {
        return Err(invoice_save_miss(&mut tx, company_id, invoice_id).await);
    }
    crate::jobs::assign_invoice_job(
        &mut tx,
        company_id,
        actor,
        invoice_id,
        input.link_job,
        input.job_id,
    )
    .await?;
    replace_invoice_lines(&mut tx, invoice_id, &prepared.0).await?;
    persist_currency(
        &mut tx,
        company_id,
        "sales_invoice",
        invoice_id,
        &input,
        &prepared.0,
    )
    .await?;
    let today = current_date(pool).await?;
    let invoice = load_invoice(&mut tx, company_id, invoice_id, &today).await?;
    crate::audit::record_document(
        &mut tx,
        "sales_invoice_saved",
        actor,
        company_id,
        ("sales_invoice", invoice_id),
        &crate::audit::draft_change(invoice.version, previous.as_deref(), &invoice.total),
    )
    .await?;
    tx.commit().await.map_err(ledger::database)?;
    Ok(invoice)
}

pub async fn issue_invoice(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    invoice_id: Uuid,
    version: i64,
    key: &str,
) -> Result<Invoice, LedgerError> {
    ledger::validate_key(key)?;
    prepare_document_series(
        pool,
        company_id,
        actor,
        invoice_id,
        "sales_invoices",
        &["INV", "JNL"],
    )
    .await?;
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    crate::fx::arm(&mut tx, "sales_invoice", invoice_id).await?;
    sqlx::query_scalar::<_, Uuid>(
        "SELECT invoice_id FROM issue_sales_invoice_as_session($1, $2, $3, $4, $5)",
    )
    .bind(company_id)
    .bind(invoice_id)
    .bind(actor)
    .bind(key)
    .bind(version)
    .fetch_one(&mut *tx)
    .await
    .map_err(ledger::database)?;
    crate::fx::lock(&mut *tx, "sales_invoice", invoice_id).await?;
    tx.commit().await.map_err(ledger::database)?;
    invoice(pool, company_id, invoice_id).await
}

fn document_fingerprint(input: &DocumentInput) -> String {
    let mut hasher = Sha256::new();
    let mut push = |value: &str| {
        hasher.update(value.as_bytes());
        hasher.update([0xff]);
    };
    push(&input.organization_id.to_string());
    push(
        &input
            .vertical_id
            .map(|id| id.to_string())
            .unwrap_or_default(),
    );
    push(input.vertical_code.as_deref().unwrap_or(""));
    push(&input.document_date);
    push(input.secondary_date.as_deref().unwrap_or(""));
    push(&input.reference);
    push(&input.description);
    push(&input.operation_reference);
    push(&input.currency.code);
    push(input.currency.accounting_rate.as_deref().unwrap_or(""));
    push(input.currency.vat_rate.as_deref().unwrap_or(""));
    push(input.currency.rate_date.as_deref().unwrap_or(""));
    if input.link_job {
        push("link_job");
        push(&input.job_id.map(|id| id.to_string()).unwrap_or_default());
    }
    for line in &input.lines {
        push(&line.description);
        push(&line.quantity);
        push(&line.unit_price);
        push(&line.discount_kind);
        push(&line.discount_value);
        push(&line.tax_code_id.to_string());
    }
    let digest = hasher.finalize();
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut encoded = String::with_capacity(digest.len() * 2);
    for byte in digest {
        encoded.push(HEX[(byte >> 4) as usize] as char);
        encoded.push(HEX[(byte & 0x0f) as usize] as char);
    }
    encoded
}

async fn reserve_sales(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    session: &[u8],
    action: &str,
    key: &Option<String>,
    fingerprint: &str,
    vertical_id: Option<Uuid>,
) -> Result<Option<Uuid>, LedgerError> {
    let Some(key) = key.as_deref() else {
        return Ok(None);
    };
    sqlx::query_scalar("SELECT reserve_sales_idempotency_as_session($1, $2, $3, $4, $5, $6)")
        .bind(company_id)
        .bind(session)
        .bind(action)
        .bind(key)
        .bind(fingerprint)
        .bind(vertical_id)
        .fetch_one(&mut **tx)
        .await
        .map_err(ledger::database)
}

async fn store_sales(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    session: &[u8],
    action: &str,
    key: &Option<String>,
    fingerprint: &str,
    document_id: Uuid,
) -> Result<(), LedgerError> {
    let Some(key) = key.as_deref() else {
        return Ok(());
    };
    sqlx::query_scalar::<_, Uuid>(
        "SELECT store_sales_idempotency_as_session($1, $2, $3, $4, $5, $6)",
    )
    .bind(company_id)
    .bind(session)
    .bind(action)
    .bind(key)
    .bind(fingerprint)
    .bind(document_id)
    .fetch_one(&mut **tx)
    .await
    .map_err(ledger::database)?;
    Ok(())
}

async fn apply_document_company(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    input: &mut DocumentInput,
) -> Result<(), LedgerError> {
    let (vertical_id, group_numbering) = crate::numbering::apply_company(
        pool,
        company_id,
        actor,
        input.group_numbering,
        input.vertical_id,
        input.vertical_code.as_deref(),
    )
    .await?;
    input.vertical_id = vertical_id;
    input.group_numbering = group_numbering;
    Ok(())
}

async fn prepare_document_series(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    document_id: Uuid,
    table: &str,
    document_types: &[&str],
) -> Result<(), LedgerError> {
    let row = match table {
        "sales_quotations" => {
            sqlx::query_as::<_, (Option<Uuid>, bool)>(
                "SELECT vertical_id, group_numbering FROM sales_quotations WHERE id = $1 AND company_id = $2",
            )
            .bind(document_id)
            .bind(company_id)
            .fetch_optional(pool)
            .await
        }
        _ => {
            sqlx::query_as::<_, (Option<Uuid>, bool)>(
                "SELECT vertical_id, group_numbering FROM sales_invoices WHERE id = $1 AND company_id = $2",
            )
            .bind(document_id)
            .bind(company_id)
            .fetch_optional(pool)
            .await
        }
    }
    .map_err(ledger::database)?
    .ok_or(LedgerError::NotFound)?;
    crate::numbering::ensure_series_if_absent(pool, company_id, actor, row.0, row.1, document_types)
        .await
}

pub async fn cancel_invoice(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    invoice_id: Uuid,
    version: i64,
) -> Result<Invoice, LedgerError> {
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    let updated = sqlx::query(
        "UPDATE sales_invoices
         SET state = 'cancelled', version = version + 1, updated_at = now()
         WHERE id = $1 AND company_id = $2 AND state = 'draft' AND version = $3",
    )
    .bind(invoice_id)
    .bind(company_id)
    .bind(version)
    .execute(&mut *tx)
    .await
    .map_err(ledger::database)?;
    if updated.rows_affected() == 0 {
        return Err(invoice_miss(&mut tx, company_id, invoice_id).await);
    }
    crate::audit::record_document(
        &mut tx,
        "sales_invoice_cancelled",
        actor,
        company_id,
        ("sales_invoice", invoice_id),
        "sales invoice cancelled",
    )
    .await?;
    let today = current_date(pool).await?;
    let invoice = load_invoice(&mut tx, company_id, invoice_id, &today).await?;
    tx.commit().await.map_err(ledger::database)?;
    Ok(invoice)
}

pub async fn list_receipts(
    pool: &PgPool,
    company_id: Uuid,
    filter: PageFilter<'_>,
) -> Result<ReceiptPage, LedgerError> {
    let state = receipt_state_filter(filter.state)?;
    let (from, to) = optional_range(filter.from, filter.to)?;
    let (cursor_time, cursor_id) = decode_cursor(filter.cursor)?;
    let limit = filter.limit.clamp(1, 10_000);
    let rows = sqlx::query_as::<_, ReceiptSummaryRow>(
        "SELECT r.id, r.receipt_date::text AS receipt_date, r.document_number, r.state,
                r.customer_name, r.organization_id, r.amount::text AS amount,
                COALESCE(customer_receipt_unapplied(r.id), 0)::text AS unallocated_amount,
                r.reference, r.description, COALESCE(a.name, '') AS cash_account_name
         FROM customer_receipts r
         LEFT JOIN accounting_accounts a ON a.id = r.cash_account_id
         WHERE r.company_id = $1
           AND ($2::text IS NULL OR r.state = $2)
           AND ($3::uuid IS NULL OR r.organization_id = $3)
           AND ($4::date IS NULL OR r.receipt_date >= $4::date)
           AND ($5::date IS NULL OR r.receipt_date <= $5::date)
           AND ($6::date IS NULL OR (r.receipt_date, r.id) < ($6::date, $7::uuid))
           AND ($9::uuid[] IS NULL OR r.vertical_id = ANY($9::uuid[]) OR ($10::boolean AND r.vertical_id IS NULL))
           AND ($11::text IS NULL OR concat_ws(' ', r.document_number, r.customer_name, r.reference, r.description) ILIKE $11)
         ORDER BY r.receipt_date DESC, r.id DESC
         LIMIT $8",
    )
    .bind(company_id)
    .bind(state.clone())
    .bind(filter.organization_id)
    .bind(from.clone())
    .bind(to.clone())
    .bind(cursor_time)
    .bind(cursor_id)
    .bind(limit)
    .bind(filter.vertical.ids.clone())
    .bind(filter.vertical.unassigned)
    .bind(filter.search.as_deref())
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    let totals = sqlx::query_as::<_, (i64, String, String)>(
        "SELECT COUNT(*)::bigint, COALESCE(SUM(amount), 0)::text,
                COALESCE(SUM(COALESCE(customer_receipt_unapplied(customer_receipts.id), 0)), 0)::text
         FROM customer_receipts
         WHERE company_id = $1
           AND ($2::text IS NULL OR state = $2)
           AND ($3::uuid IS NULL OR organization_id = $3)
           AND ($4::date IS NULL OR receipt_date >= $4::date)
           AND ($5::date IS NULL OR receipt_date <= $5::date)
           AND ($6::uuid[] IS NULL OR vertical_id = ANY($6::uuid[]) OR ($7::boolean AND vertical_id IS NULL))
           AND ($8::text IS NULL OR concat_ws(' ', document_number, customer_name, reference, description) ILIKE $8)",
    )
    .bind(company_id)
    .bind(state)
    .bind(filter.organization_id)
    .bind(from)
    .bind(to)
    .bind(filter.vertical.ids.clone())
    .bind(filter.vertical.unassigned)
    .bind(filter.search.as_deref())
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    let next_cursor = next_cursor(
        rows.len() as i64,
        limit,
        rows.last().map(|row| (row.receipt_date.as_str(), row.id)),
    );
    Ok(ReceiptPage {
        receipts: rows
            .into_iter()
            .map(ReceiptSummaryRow::into_summary)
            .collect(),
        next_cursor,
        total_count: totals.0,
        total_amount: canonical_money_text(&totals.1)?,
        total_unallocated: canonical_money_text(&totals.2)?,
    })
}

pub async fn receipt(
    pool: &PgPool,
    company_id: Uuid,
    receipt_id: Uuid,
) -> Result<Receipt, LedgerError> {
    let mut conn = pool.acquire().await.map_err(ledger::database)?;
    load_receipt(&mut conn, company_id, receipt_id).await
}

pub async fn vertical_shared_by_invoices(
    pool: &PgPool,
    company_id: Uuid,
    invoice_ids: &[Uuid],
) -> Result<Option<Uuid>, LedgerError> {
    if invoice_ids.is_empty() {
        return Ok(None);
    }
    let verticals = sqlx::query_scalar::<_, Option<Uuid>>(
        "SELECT DISTINCT vertical_id
         FROM sales_invoices
         WHERE company_id = $1 AND id = ANY($2::uuid[])",
    )
    .bind(company_id)
    .bind(invoice_ids)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    if verticals.len() > 1 {
        return Err(LedgerError::Validation(
            "receipt_company",
            "These invoices belong to different companies. Record one receipt for each company.",
        ));
    }
    Ok(verticals.first().copied().flatten())
}

pub async fn post_receipt(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    key: &str,
    input: ReceiptInput,
) -> Result<Receipt, LedgerError> {
    ledger::validate_key(key)?;
    let receipt_date = ledger::parse_date(&input.receipt_date)?;
    let reference = limited(&input.reference, 80, "reference")?;
    let description = limited(&input.description, 200, "description")?;
    let mut conn = pool.acquire().await.map_err(ledger::database)?;
    let replay_lines: Vec<(Uuid, &str, Option<&str>)> = input
        .allocations
        .iter()
        .map(|allocation| {
            (
                allocation.invoice_id,
                allocation.amount.as_str(),
                allocation.foreign_amount.as_deref(),
            )
        })
        .collect();
    if let Some(existing) = crate::fx::replay_customer_receipt(
        &mut conn,
        company_id,
        key,
        &receipt_date,
        input.cash_account_id,
        &input.amount,
        input.settlement_rate.as_deref(),
        &replay_lines,
    )
    .await?
    {
        return receipt(pool, company_id, existing).await;
    }
    if !crate::purchases::money_account_allowed(pool, company_id, input.cash_account_id).await? {
        return Err(LedgerError::Field {
            conflict: false,
            code: "cash_account",
            message: "Choose the bank or cash account the money arrives in. Accounts receivable cannot be used.",
            field: "cash_account_id".to_owned(),
        });
    }
    let slices: Vec<(Uuid, Option<&str>)> = input
        .allocations
        .iter()
        .map(|allocation| (allocation.invoice_id, allocation.foreign_amount.as_deref()))
        .collect();
    let plan = crate::fx::customer_plan(
        &mut conn,
        company_id,
        &input.amount,
        input.settlement_rate.as_deref(),
        input.settlement_rate_date.as_deref(),
        input.settlement_rate_source.as_deref(),
        input.settlement_rate_note.as_deref(),
        input.bank_fee.as_deref(),
        &slices,
    )
    .await?;
    drop(conn);
    let (amount, payload) = if let Some(plan) = &plan {
        let mut carrying = input.allocations.clone();
        for allocation in &mut carrying {
            let slice = plan
                .slices
                .iter()
                .find(|slice| slice.document_id == allocation.invoice_id);
            if let Some(slice) = slice {
                allocation.amount = format_money(slice.carrying);
            }
        }
        (format_money(plan.carrying), allocation_payload(&carrying)?)
    } else {
        (
            canonical_amount(&input.amount)?,
            allocation_payload(&input.allocations)?,
        )
    };
    crate::numbering::ensure_series_if_absent(
        pool,
        company_id,
        actor,
        input.vertical_id,
        input.group_numbering,
        &["RCT", "JNL"],
    )
    .await?;
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    let receipt_id = sqlx::query_scalar::<_, Uuid>(
        "SELECT posted.receipt_id
         FROM (SELECT set_config('zoom.group_numbering', CASE WHEN $12 THEN 'explicit' ELSE '' END, true) AS configured) AS context
         CROSS JOIN LATERAL (
            SELECT receipt_id FROM post_customer_receipt_in_vertical_as_session($1, $2, $3, $4, $5::date, $6, $7::numeric, $8, $9, $10::jsonb, $11)
            WHERE context.configured IS NOT NULL
         ) AS posted",
    )
    .bind(company_id)
    .bind(actor)
    .bind(key)
    .bind(input.organization_id)
    .bind(receipt_date)
    .bind(input.cash_account_id)
    .bind(&amount)
    .bind(reference)
    .bind(description)
    .bind(payload)
    .bind(input.vertical_id)
    .bind(input.group_numbering)
    .fetch_one(&mut *tx)
    .await
    .map_err(ledger::database)?;
    if let Some(plan) = &plan {
        crate::fx::finish_receipt(
            &mut tx,
            company_id,
            actor,
            receipt_id,
            input.cash_account_id,
            plan,
            key,
        )
        .await?;
    }
    tx.commit().await.map_err(ledger::database)?;
    receipt(pool, company_id, receipt_id).await
}

async fn reject_closed_or_over_allocated(
    pool: &PgPool,
    company_id: Uuid,
    invoice_id: Uuid,
    allocations: &[AllocationInput],
) -> Result<(), LedgerError> {
    let open_text: Option<String> = sqlx::query_scalar(
        "SELECT (
            total
            - COALESCE((SELECT SUM(amount) FROM receipt_allocations
                        WHERE invoice_id = sales_invoices.id AND release_date IS NULL), 0)
            - COALESCE((SELECT SUM(amount) FROM customer_credit_allocations
                        WHERE invoice_id = sales_invoices.id AND release_date IS NULL), 0)
         )::text
         FROM sales_invoices
         WHERE id = $1 AND company_id = $2 AND state = 'issued'",
    )
    .bind(invoice_id)
    .bind(company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?;
    let Some(open_text) = open_text else {
        return Err(LedgerError::Validation(
            "invoice_payment",
            "Only an issued invoice with a balance can be paid.",
        ));
    };
    let open = Decimal::from_str(open_text.trim())
        .map_err(|_| LedgerError::Validation("amount_invalid", "Enter the amount received."))?;
    if open <= Decimal::ZERO {
        return Err(LedgerError::Validation(
            "invoice_settled",
            "Only an issued invoice with a balance can be paid.",
        ));
    }
    let foreign = allocations.iter().any(|allocation| {
        allocation
            .foreign_amount
            .as_deref()
            .is_some_and(|value| !value.trim().is_empty())
    });
    if foreign {
        return Ok(());
    }
    let mut allocated = Decimal::ZERO;
    for allocation in allocations {
        let amount = Decimal::from_str(allocation.amount.trim())
            .map_err(|_| LedgerError::Validation("amount_invalid", "Enter the amount received."))?;
        if amount <= Decimal::ZERO {
            return Err(LedgerError::Validation(
                "amount_invalid",
                "Enter the amount received.",
            ));
        }
        allocated += amount;
    }
    if allocated > open {
        return Err(LedgerError::Conflict(
            "allocation_exceeds_invoice",
            "The allocation is larger than the invoice amount still outstanding.",
        ));
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
pub async fn record_invoice_payment(
    pool: &PgPool,
    company_id: Uuid,
    session: &[u8],
    invoice_id: Uuid,
    key: &str,
    receipt_date: &str,
    cash_account_id: Uuid,
    amount: &str,
    reference: &str,
    description: &str,
    organization_id: Option<Uuid>,
    allocations: Vec<AllocationInput>,
    settlement_rate: Option<String>,
    settlement_rate_date: Option<String>,
    settlement_rate_source: Option<String>,
    settlement_rate_note: Option<String>,
    bank_fee: Option<String>,
) -> Result<Receipt, LedgerError> {
    let row = sqlx::query_as::<_, (Option<Uuid>, bool, Option<Uuid>, String)>(
        "SELECT vertical_id, group_numbering, organization_id, state
         FROM sales_invoices WHERE id = $1 AND company_id = $2",
    )
    .bind(invoice_id)
    .bind(company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?
    .ok_or(LedgerError::NotFound)?;
    if row.3 != "issued" {
        return Err(LedgerError::Validation(
            "invoice_payment",
            "Only an issued invoice with a balance can be paid.",
        ));
    }
    let customer = row.2.ok_or(LedgerError::Validation(
        "invoice_payment",
        "This invoice has no customer.",
    ))?;
    if organization_id.is_some_and(|organization| organization != customer) {
        return Err(LedgerError::Validation(
            "invoice_customer",
            "The receipt must use the customer on the invoice.",
        ));
    }
    if allocations.is_empty()
        || allocations
            .iter()
            .any(|allocation| allocation.invoice_id != invoice_id)
    {
        return Err(LedgerError::Validation(
            "invoice_allocation",
            "Allocate this payment only to this invoice.",
        ));
    }
    let already_saved: Option<Uuid> = sqlx::query_scalar(
        "SELECT document_id FROM sales_idempotency_keys
         WHERE company_id = $1 AND action = 'post_receipt' AND idempotency_key = $2",
    )
    .bind(company_id)
    .bind(key)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?;
    if already_saved.is_none() {
        reject_closed_or_over_allocated(pool, company_id, invoice_id, &allocations).await?;
    }
    // The receipt uses the invoice's company. A missing file does not change that.
    let group_numbering = row.1 || row.0.is_none();
    let vertical_id = if group_numbering { None } else { row.0 };
    crate::numbering::ensure_series_if_absent(
        pool,
        company_id,
        session,
        vertical_id,
        group_numbering,
        &["RCT", "JNL"],
    )
    .await?;
    post_receipt(
        pool,
        company_id,
        session,
        key,
        ReceiptInput {
            vertical_id,
            group_numbering,
            organization_id: customer,
            receipt_date: receipt_date.to_owned(),
            cash_account_id,
            amount: amount.to_owned(),
            reference: reference.to_owned(),
            description: description.to_owned(),
            allocations,
            settlement_rate,
            settlement_rate_date,
            settlement_rate_source,
            settlement_rate_note,
            bank_fee,
        },
    )
    .await
}

pub async fn allocate_receipt(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    receipt_id: Uuid,
    key: &str,
    allocation_date: &str,
    allocations: Vec<AllocationInput>,
) -> Result<Receipt, LedgerError> {
    ledger::validate_key(key)?;
    let allocation_date = ledger::parse_date(allocation_date)?;
    let payload = allocation_payload(&allocations)?;
    sqlx::query_scalar::<_, Uuid>(
        "SELECT allocate_customer_receipt_as_session($1, $2, $3, $4, $5::date, $6::jsonb)",
    )
    .bind(company_id)
    .bind(receipt_id)
    .bind(actor)
    .bind(key)
    .bind(allocation_date)
    .bind(payload)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    receipt(pool, company_id, receipt_id).await
}

pub async fn reverse_receipt(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    receipt_id: Uuid,
    key: &str,
    reversal_date: &str,
    reason: &str,
) -> Result<Receipt, LedgerError> {
    ledger::validate_key(key)?;
    let reversal_date = ledger::parse_date(reversal_date)?;
    let reason = required_text(reason, 200, "reversal_reason")?;
    sqlx::query_scalar::<_, Uuid>(
        "SELECT receipt_id FROM reverse_customer_receipt_as_session($1, $2, $3, $4, $5::date, $6)",
    )
    .bind(company_id)
    .bind(receipt_id)
    .bind(actor)
    .bind(key)
    .bind(reversal_date)
    .bind(reason)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    receipt(pool, company_id, receipt_id).await
}

pub fn quotation_pdf(document: &Quotation) -> Vec<u8> {
    sales_pdf::render_pdf(&quotation_print_lines(document))
}

pub fn invoice_pdf(document: &Invoice) -> Vec<u8> {
    sales_pdf::render_pdf(&invoice_print_lines(document))
}

pub fn receipt_pdf(document: &Receipt) -> Vec<u8> {
    sales_pdf::render_pdf(&receipt_print_lines(document))
}

pub fn quotations_csv(page: &QuotationPage) -> String {
    let mut csv = String::from("date,number,state,customer,operation_reference,total\n");
    for row in &page.quotations {
        csv.push_str(&format!(
            "{},{},{},{},{},{}\n",
            row.quotation_date,
            csv_cell(row.document_number.as_deref().unwrap_or("")),
            row.state,
            csv_cell(&row.customer_name),
            csv_cell(&row.operation_reference),
            row.total
        ));
    }
    csv.push_str(&format!(
        "\ncount,{},amount,{}\n",
        page.total_count, page.total_amount
    ));
    csv
}

pub fn invoices_csv(page: &InvoicePage) -> String {
    let mut csv = String::from(
        "date,due,number,state,settlement,overdue,customer,operation_reference,total,outstanding,allocated_receipts,applied_credits\n",
    );
    for row in &page.invoices {
        csv.push_str(&format!(
            "{},{},{},{},{},{},{},{},{},{},{},{}\n",
            row.invoice_date,
            row.due_date,
            csv_cell(row.document_number.as_deref().unwrap_or("")),
            row.state,
            row.settlement,
            row.overdue,
            csv_cell(&row.customer_name),
            csv_cell(&row.operation_reference),
            row.total,
            row.outstanding,
            row.allocated_receipts,
            row.applied_credits
        ));
    }
    csv.push_str(&format!(
        "\ncount,{},amount,{},outstanding,{}\n",
        page.total_count, page.total_amount, page.total_outstanding
    ));
    csv
}

pub fn receipts_csv(page: &ReceiptPage) -> String {
    let mut csv = String::from(
        "date,number,state,customer,reference,amount,unallocated,description,received_in\n",
    );
    for row in &page.receipts {
        csv.push_str(&format!(
            "{},{},{},{},{},{},{},{},{}\n",
            row.receipt_date,
            csv_cell(&row.document_number),
            row.state,
            csv_cell(&row.customer_name),
            csv_cell(&row.reference),
            row.amount,
            row.unallocated_amount,
            csv_cell(&row.description),
            csv_cell(&row.cash_account_name)
        ));
    }
    csv.push_str(&format!(
        "\ncount,{},amount,{},unallocated,{}\n",
        page.total_count, page.total_amount, page.total_unallocated
    ));
    csv
}
