use std::str::FromStr;

use rust_decimal::Decimal;
use serde::Serialize;
use serde_json::{Value, json};
use sqlx::PgPool;
use uuid::Uuid;

use crate::access::RowFilter;
use crate::ledger::{self, LedgerError};
use crate::money::format_bhd;
use crate::sales_pdf;

#[derive(Debug, Clone)]
pub struct LineInput {
    pub line_number: i32,
    pub basis: String,
    pub quantity: String,
    pub net_amount: String,
}

#[derive(Debug, Clone)]
pub struct RefundInput {
    pub correction_id: Option<Uuid>,
    pub advance_id: Option<Uuid>,
    pub amount: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct CorrectionLine {
    pub line_number: i32,
    pub basis: String,
    pub description: String,
    pub quantity: String,
    pub net_amount: String,
    pub tax_amount: String,
    pub line_total: String,
    pub tax_code: String,
    pub tax_treatment: String,
    pub tax_rate: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct Correction {
    pub id: Uuid,
    pub vertical_id: Option<Uuid>,
    pub organization_id: Uuid,
    pub source_id: Uuid,
    pub kind: String,
    pub correction_date: String,
    pub reference: String,
    pub description: String,
    pub document_number: String,
    pub state: String,
    pub net_total: String,
    pub tax_total: String,
    pub total: String,
    pub allocated: String,
    pub unapplied: String,
    pub journal_id: Uuid,
    pub reversal_journal_id: Option<Uuid>,
    pub party_name: String,
    pub meaning: String,
    pub lines: Vec<CorrectionLine>,
}

#[derive(Debug, Clone, Serialize)]
pub struct Refund {
    pub id: Uuid,
    pub vertical_id: Option<Uuid>,
    pub organization_id: Uuid,
    pub refund_date: String,
    pub amount: String,
    pub document_number: String,
    pub state: String,
    pub journal_id: Uuid,
    pub reversal_journal_id: Option<Uuid>,
    pub party_name: String,
    pub meaning: String,
    pub cash_account_id: Uuid,
}

pub async fn source_vertical(
    pool: &PgPool,
    company_id: Uuid,
    kind: &str,
    document_id: Uuid,
) -> Result<Option<Uuid>, LedgerError> {
    let sql: &'static str = match kind {
        "invoice" => "SELECT vertical_id FROM sales_invoices WHERE id = $1 AND company_id = $2",
        "receipt" => "SELECT vertical_id FROM customer_receipts WHERE id = $1 AND company_id = $2",
        "bill" => "SELECT vertical_id FROM supplier_bills WHERE id = $1 AND company_id = $2",
        "payment" => "SELECT vertical_id FROM supplier_payments WHERE id = $1 AND company_id = $2",
        "customer_correction" => {
            "SELECT vertical_id FROM customer_corrections WHERE id = $1 AND company_id = $2"
        }
        "supplier_correction" => {
            "SELECT vertical_id FROM supplier_corrections WHERE id = $1 AND company_id = $2"
        }
        "customer_refund" => {
            "SELECT vertical_id FROM customer_refunds WHERE id = $1 AND company_id = $2"
        }
        "supplier_refund" => {
            "SELECT vertical_id FROM supplier_refunds WHERE id = $1 AND company_id = $2"
        }
        _ => return Err(LedgerError::NotFound),
    };
    sqlx::query_scalar(sql)
        .bind(document_id)
        .bind(company_id)
        .fetch_optional(pool)
        .await
        .map_err(ledger::database)?
        .ok_or(LedgerError::NotFound)
}

#[allow(clippy::too_many_arguments)]
pub async fn post_customer(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    key: &str,
    invoice_id: Uuid,
    kind: &str,
    date: &str,
    reference: &str,
    description: &str,
    lines: &[LineInput],
) -> Result<Correction, LedgerError> {
    let series = match kind {
        "credit" => "CRN",
        "charge" => "DBN",
        _ => "",
    };
    if !series.is_empty() {
        if let Some((vertical_id, group_numbering)) = sqlx::query_as::<_, (Option<Uuid>, bool)>(
            "SELECT vertical_id, group_numbering FROM sales_invoices WHERE id = $1 AND company_id = $2",
        )
        .bind(invoice_id)
        .bind(company_id)
        .fetch_optional(pool)
        .await
        .map_err(ledger::database)?
        {
            crate::numbering::ensure_series_if_absent(
                pool,
                company_id,
                actor,
                vertical_id,
                group_numbering,
                &[series, "JNL"],
            )
            .await?;
        }
    }
    let id = post_side(
        pool,
        "SELECT correction_id FROM post_customer_correction_as_session($1, $2, $3, $4, $5, $6::date, $7, $8, $9::jsonb)",
        company_id,
        actor,
        key,
        invoice_id,
        kind,
        date,
        reference,
        description,
        lines,
    )
    .await?;
    if kind == "credit" {
        crate::fx::stamp_credit(
            pool,
            company_id,
            id,
            "sales_invoice",
            invoice_id,
            "customer_credit",
        )
        .await?;
    }
    customer(pool, company_id, id).await
}

#[allow(clippy::too_many_arguments)]
pub async fn post_supplier(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    key: &str,
    bill_id: Uuid,
    kind: &str,
    date: &str,
    reference: &str,
    description: &str,
    lines: &[LineInput],
) -> Result<Correction, LedgerError> {
    let id = post_side(
        pool,
        "SELECT correction_id FROM post_supplier_correction_as_session($1, $2, $3, $4, $5, $6::date, $7, $8, $9::jsonb)",
        company_id,
        actor,
        key,
        bill_id,
        kind,
        date,
        reference,
        description,
        lines,
    )
    .await?;
    if kind == "credit" {
        crate::fx::stamp_credit(
            pool,
            company_id,
            id,
            "supplier_bill",
            bill_id,
            "supplier_credit",
        )
        .await?;
    }
    supplier(pool, company_id, id).await
}

pub async fn customer(
    pool: &PgPool,
    company_id: Uuid,
    id: Uuid,
) -> Result<Correction, LedgerError> {
    load_customer(pool, company_id, id).await
}

pub async fn customer_refund(
    pool: &PgPool,
    company_id: Uuid,
    id: Uuid,
) -> Result<Refund, LedgerError> {
    load_customer_refund(pool, company_id, id).await
}

pub async fn supplier_refund(
    pool: &PgPool,
    company_id: Uuid,
    id: Uuid,
) -> Result<Refund, LedgerError> {
    load_supplier_refund(pool, company_id, id).await
}

pub async fn supplier(
    pool: &PgPool,
    company_id: Uuid,
    id: Uuid,
) -> Result<Correction, LedgerError> {
    load_supplier(pool, company_id, id).await
}

pub async fn list_customer(
    pool: &PgPool,
    company_id: Uuid,
    filter: &RowFilter,
) -> Result<Vec<Correction>, LedgerError> {
    let ids = sqlx::query_scalar::<_, Uuid>(
        "SELECT id FROM customer_corrections
         WHERE company_id = $1
           AND ($2::uuid[] IS NULL OR vertical_id = ANY($2::uuid[]) OR ($3::boolean AND vertical_id IS NULL))
         ORDER BY correction_date DESC, id DESC
         LIMIT 200",
    )
    .bind(company_id)
    .bind(filter.ids.clone())
    .bind(filter.unassigned)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    let mut rows = Vec::new();
    for id in ids {
        rows.push(load_customer(pool, company_id, id).await?);
    }
    Ok(rows)
}

pub async fn list_supplier(
    pool: &PgPool,
    company_id: Uuid,
    filter: &RowFilter,
) -> Result<Vec<Correction>, LedgerError> {
    let ids = sqlx::query_scalar::<_, Uuid>(
        "SELECT id FROM supplier_corrections
         WHERE company_id = $1
           AND ($2::uuid[] IS NULL OR vertical_id = ANY($2::uuid[]) OR ($3::boolean AND vertical_id IS NULL))
         ORDER BY correction_date DESC, id DESC
         LIMIT 200",
    )
    .bind(company_id)
    .bind(filter.ids.clone())
    .bind(filter.unassigned)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    let mut rows = Vec::new();
    for id in ids {
        rows.push(load_supplier(pool, company_id, id).await?);
    }
    Ok(rows)
}

#[allow(clippy::too_many_arguments)]
pub async fn allocate_customer(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    correction_id: Uuid,
    key: &str,
    date: &str,
    invoice_id: Uuid,
    amount: &str,
) -> Result<Correction, LedgerError> {
    let date = ledger::parse_date(date)?;
    let amount = canonical(amount)?;
    sqlx::query_scalar::<_, Uuid>(
        "SELECT allocate_customer_credit_as_session($1, $2, $3, $4, $5::date, $6::jsonb)",
    )
    .bind(company_id)
    .bind(correction_id)
    .bind(actor)
    .bind(key)
    .bind(date)
    .bind(json!([{"invoice_id": invoice_id, "amount": amount}]))
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    load_customer(pool, company_id, correction_id).await
}

#[allow(clippy::too_many_arguments)]
pub async fn allocate_supplier(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    correction_id: Uuid,
    key: &str,
    date: &str,
    bill_id: Uuid,
    amount: &str,
) -> Result<Correction, LedgerError> {
    let date = ledger::parse_date(date)?;
    let amount = canonical(amount)?;
    sqlx::query_scalar::<_, Uuid>(
        "SELECT allocate_supplier_credit_as_session($1, $2, $3, $4, $5::date, $6::jsonb)",
    )
    .bind(company_id)
    .bind(correction_id)
    .bind(actor)
    .bind(key)
    .bind(date)
    .bind(json!([{"bill_id": bill_id, "amount": amount}]))
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    load_supplier(pool, company_id, correction_id).await
}

#[allow(clippy::too_many_arguments)]
pub async fn reverse_customer(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    correction_id: Uuid,
    key: &str,
    date: &str,
    reason: &str,
) -> Result<Correction, LedgerError> {
    let date = ledger::parse_date(date)?;
    sqlx::query_scalar::<_, Uuid>(
        "SELECT correction_id FROM reverse_customer_correction_as_session($1, $2, $3, $4, $5::date, $6)",
    )
    .bind(company_id)
    .bind(correction_id)
    .bind(actor)
    .bind(key)
    .bind(date)
    .bind(reason)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    load_customer(pool, company_id, correction_id).await
}

#[allow(clippy::too_many_arguments)]
pub async fn reverse_supplier(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    correction_id: Uuid,
    key: &str,
    date: &str,
    reason: &str,
) -> Result<Correction, LedgerError> {
    let date = ledger::parse_date(date)?;
    sqlx::query_scalar::<_, Uuid>(
        "SELECT correction_id FROM reverse_supplier_correction_as_session($1, $2, $3, $4, $5::date, $6)",
    )
    .bind(company_id)
    .bind(correction_id)
    .bind(actor)
    .bind(key)
    .bind(date)
    .bind(reason)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    load_supplier(pool, company_id, correction_id).await
}

#[allow(clippy::too_many_arguments)]
pub async fn refund_customer(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    key: &str,
    organization_id: Uuid,
    date: &str,
    cash_account_id: Uuid,
    reference: &str,
    description: &str,
    applications: &[RefundInput],
) -> Result<Refund, LedgerError> {
    let id = refund_side(
        pool,
        "SELECT refund_id FROM post_customer_refund_as_session($1, $2, $3, $4, $5::date, $6, $7, $8, $9::jsonb)",
        company_id,
        actor,
        key,
        organization_id,
        date,
        cash_account_id,
        reference,
        description,
        applications,
        "correction_id",
        "receipt_id",
    )
    .await?;
    load_customer_refund(pool, company_id, id).await
}

#[allow(clippy::too_many_arguments)]
pub async fn refund_supplier(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    key: &str,
    organization_id: Uuid,
    date: &str,
    cash_account_id: Uuid,
    reference: &str,
    description: &str,
    applications: &[RefundInput],
) -> Result<Refund, LedgerError> {
    let id = refund_side(
        pool,
        "SELECT refund_id FROM post_supplier_refund_as_session($1, $2, $3, $4, $5::date, $6, $7, $8, $9::jsonb)",
        company_id,
        actor,
        key,
        organization_id,
        date,
        cash_account_id,
        reference,
        description,
        applications,
        "correction_id",
        "payment_id",
    )
    .await?;
    load_supplier_refund(pool, company_id, id).await
}

#[allow(clippy::too_many_arguments)]
pub async fn reverse_customer_refund(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    refund_id: Uuid,
    key: &str,
    date: &str,
    reason: &str,
) -> Result<Refund, LedgerError> {
    let date = ledger::parse_date(date)?;
    sqlx::query_scalar::<_, Uuid>(
        "SELECT refund_id FROM reverse_customer_refund_as_session($1, $2, $3, $4, $5::date, $6)",
    )
    .bind(company_id)
    .bind(refund_id)
    .bind(actor)
    .bind(key)
    .bind(date)
    .bind(reason)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    load_customer_refund(pool, company_id, refund_id).await
}

#[allow(clippy::too_many_arguments)]
pub async fn reverse_supplier_refund(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    refund_id: Uuid,
    key: &str,
    date: &str,
    reason: &str,
) -> Result<Refund, LedgerError> {
    let date = ledger::parse_date(date)?;
    sqlx::query_scalar::<_, Uuid>(
        "SELECT refund_id FROM reverse_supplier_refund_as_session($1, $2, $3, $4, $5::date, $6)",
    )
    .bind(company_id)
    .bind(refund_id)
    .bind(actor)
    .bind(key)
    .bind(date)
    .bind(reason)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    load_supplier_refund(pool, company_id, refund_id).await
}

#[allow(clippy::too_many_arguments)]
pub async fn apply_customer_receipt(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    receipt_id: Uuid,
    key: &str,
    date: &str,
    correction_id: Uuid,
    amount: &str,
) -> Result<(), LedgerError> {
    let date = ledger::parse_date(date)?;
    let amount = canonical(amount)?;
    sqlx::query_scalar::<_, Uuid>(
        "SELECT apply_customer_receipt_as_session($1, $2, $3, $4, $5::date, $6, $7::numeric)",
    )
    .bind(company_id)
    .bind(receipt_id)
    .bind(actor)
    .bind(key)
    .bind(date)
    .bind(correction_id)
    .bind(amount)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    Ok(())
}

#[allow(clippy::too_many_arguments)]
pub async fn apply_supplier_payment(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    payment_id: Uuid,
    key: &str,
    date: &str,
    correction_id: Uuid,
    amount: &str,
) -> Result<(), LedgerError> {
    let date = ledger::parse_date(date)?;
    let amount = canonical(amount)?;
    sqlx::query_scalar::<_, Uuid>(
        "SELECT apply_supplier_payment_as_session($1, $2, $3, $4, $5::date, $6, $7::numeric)",
    )
    .bind(company_id)
    .bind(payment_id)
    .bind(actor)
    .bind(key)
    .bind(date)
    .bind(correction_id)
    .bind(amount)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    Ok(())
}

pub fn pdf(document: &Correction) -> Vec<u8> {
    let mut lines = vec![
        document.meaning.clone(),
        format!("Number {}", document.document_number),
        format!("Date {}", document.correction_date),
        format!("Party {}", document.party_name),
        format!("State {}", document.state),
        format!(
            "Net {}  Tax {}  Total {}",
            crate::money::group_amount(&document.net_total),
            crate::money::group_amount(&document.tax_total),
            crate::money::group_amount(&document.total)
        ),
        format!("Journal {}", document.journal_id),
        format!(
            "Allocated {}  Unapplied {}",
            crate::money::group_amount(&document.allocated),
            crate::money::group_amount(&document.unapplied)
        ),
    ];
    for line in &document.lines {
        lines.push(format!(
            "{} {} qty {} net {} tax {} total {} {} {}",
            line.line_number,
            line.description,
            line.quantity,
            crate::money::group_amount(&line.net_amount),
            crate::money::group_amount(&line.tax_amount),
            crate::money::group_amount(&line.line_total),
            line.tax_code,
            line.tax_treatment
        ));
    }
    sales_pdf::render_pdf(&lines)
}

pub fn refund_pdf(document: &Refund) -> Vec<u8> {
    sales_pdf::render_pdf(&[
        document.meaning.clone(),
        format!("Number {}", document.document_number),
        format!("Date {}", document.refund_date),
        format!("Party {}", document.party_name),
        format!("Amount {}", crate::money::group_amount(&document.amount)),
        format!("State {}", document.state),
        format!("Journal {}", document.journal_id),
        "This refund settles a credit balance. It does not change revenue or cost.".to_owned(),
    ])
}

#[allow(clippy::too_many_arguments)]
async fn post_side(
    pool: &PgPool,
    sql: &'static str,
    company_id: Uuid,
    actor: &[u8],
    key: &str,
    source_id: Uuid,
    kind: &str,
    date: &str,
    reference: &str,
    description: &str,
    lines: &[LineInput],
) -> Result<Uuid, LedgerError> {
    ledger::validate_key(key)?;
    let date = ledger::parse_date(date)?;
    if lines.is_empty() {
        return Err(LedgerError::Validation(
            "no_lines",
            "Add at least one line.",
        ));
    }
    let payload = Value::Array(
        lines
            .iter()
            .map(|line| {
                json!({
                    "line_number": line.line_number,
                    "basis": line.basis,
                    "quantity": line.quantity,
                    "net_amount": line.net_amount,
                })
            })
            .collect(),
    );
    sqlx::query_scalar::<_, Uuid>(sql)
        .bind(company_id)
        .bind(actor)
        .bind(key)
        .bind(source_id)
        .bind(kind)
        .bind(date)
        .bind(reference)
        .bind(description)
        .bind(payload)
        .fetch_one(pool)
        .await
        .map_err(ledger::database)
}

#[allow(clippy::too_many_arguments)]
async fn refund_side(
    pool: &PgPool,
    sql: &'static str,
    company_id: Uuid,
    actor: &[u8],
    key: &str,
    organization_id: Uuid,
    date: &str,
    cash_account_id: Uuid,
    reference: &str,
    description: &str,
    applications: &[RefundInput],
    correction_key: &str,
    advance_key: &str,
) -> Result<Uuid, LedgerError> {
    ledger::validate_key(key)?;
    let date = ledger::parse_date(date)?;
    let payload = Value::Array(
        applications
            .iter()
            .map(|row| {
                json!({
                    correction_key: row.correction_id,
                    advance_key: row.advance_id,
                    "amount": row.amount,
                })
            })
            .collect(),
    );
    sqlx::query_scalar::<_, Uuid>(sql)
        .bind(company_id)
        .bind(actor)
        .bind(key)
        .bind(organization_id)
        .bind(date)
        .bind(cash_account_id)
        .bind(reference)
        .bind(description)
        .bind(payload)
        .fetch_one(pool)
        .await
        .map_err(ledger::database)
}

async fn load_customer(
    pool: &PgPool,
    company_id: Uuid,
    id: Uuid,
) -> Result<Correction, LedgerError> {
    let row = sqlx::query_as::<_, CorrectionRow>(
        "SELECT id, vertical_id, organization_id, source_invoice_id AS source_id, kind,
                correction_date::text, reference, description, document_number, state,
                net_total::text, tax_total::text, total::text, journal_id, reversal_journal_id,
                customer_name, meaning,
                COALESCE((SELECT SUM(amount) FROM customer_credit_allocations
                          WHERE correction_id = customer_corrections.id AND release_date IS NULL), 0)::text AS allocated,
                COALESCE(customer_credit_unapplied(id), customer_charge_open(id), 0)::text AS unapplied
         FROM customer_corrections WHERE id = $1 AND company_id = $2",
    )
    .bind(id)
    .bind(company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?
    .ok_or(LedgerError::NotFound)?;
    let lines = sqlx::query_as::<_, LineRow>(
        "SELECT line_number, basis, description, quantity::text, net_amount::text, tax_amount::text,
                line_total::text, tax_code, tax_treatment, tax_rate::text
         FROM customer_correction_lines WHERE correction_id = $1 ORDER BY line_number",
    )
    .bind(id)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    Ok(row.into_correction(lines))
}

async fn load_supplier(
    pool: &PgPool,
    company_id: Uuid,
    id: Uuid,
) -> Result<Correction, LedgerError> {
    let row = sqlx::query_as::<_, CorrectionRow>(
        "SELECT id, vertical_id, organization_id, source_bill_id AS source_id, kind,
                correction_date::text, reference, description, document_number, state,
                net_total::text, tax_total::text, total::text, journal_id, reversal_journal_id,
                supplier_name AS customer_name, meaning,
                COALESCE((SELECT SUM(amount) FROM supplier_credit_allocations
                          WHERE correction_id = supplier_corrections.id AND release_date IS NULL), 0)::text AS allocated,
                COALESCE(supplier_credit_unapplied(id), supplier_charge_open(id), 0)::text AS unapplied
         FROM supplier_corrections WHERE id = $1 AND company_id = $2",
    )
    .bind(id)
    .bind(company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?
    .ok_or(LedgerError::NotFound)?;
    let lines = sqlx::query_as::<_, LineRow>(
        "SELECT line_number, basis, description, quantity::text, net_amount::text, tax_amount::text,
                line_total::text, tax_code, tax_treatment, tax_rate::text
         FROM supplier_correction_lines WHERE correction_id = $1 ORDER BY line_number",
    )
    .bind(id)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    Ok(row.into_correction(lines))
}

async fn load_customer_refund(
    pool: &PgPool,
    company_id: Uuid,
    id: Uuid,
) -> Result<Refund, LedgerError> {
    sqlx::query_as::<_, RefundRow>(
        "SELECT id, vertical_id, organization_id, refund_date::text, amount::text, document_number,
                state, journal_id, reversal_journal_id, customer_name, meaning, cash_account_id
         FROM customer_refunds WHERE id = $1 AND company_id = $2",
    )
    .bind(id)
    .bind(company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?
    .map(RefundRow::into_refund)
    .ok_or(LedgerError::NotFound)
}

async fn load_supplier_refund(
    pool: &PgPool,
    company_id: Uuid,
    id: Uuid,
) -> Result<Refund, LedgerError> {
    sqlx::query_as::<_, RefundRow>(
        "SELECT id, vertical_id, organization_id, refund_date::text, amount::text, document_number,
                state, journal_id, reversal_journal_id, supplier_name AS customer_name, meaning, cash_account_id
         FROM supplier_refunds WHERE id = $1 AND company_id = $2",
    )
    .bind(id)
    .bind(company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?
    .map(RefundRow::into_refund)
    .ok_or(LedgerError::NotFound)
}

fn canonical(value: &str) -> Result<String, LedgerError> {
    let amount = crate::money::parse_amount(value).map_err(|_| {
        LedgerError::Validation(
            "amount_invalid",
            "Enter a non-negative decimal amount such as 100.000.",
        )
    })?;
    if amount <= Decimal::ZERO {
        return Err(LedgerError::Validation(
            "amount_invalid",
            "Enter an amount greater than zero.",
        ));
    }
    Ok(format_bhd(amount))
}

#[derive(sqlx::FromRow)]
struct CorrectionRow {
    id: Uuid,
    vertical_id: Option<Uuid>,
    organization_id: Uuid,
    source_id: Uuid,
    kind: String,
    correction_date: String,
    reference: String,
    description: String,
    document_number: String,
    state: String,
    net_total: String,
    tax_total: String,
    total: String,
    journal_id: Uuid,
    reversal_journal_id: Option<Uuid>,
    customer_name: String,
    meaning: String,
    allocated: String,
    unapplied: String,
}

impl CorrectionRow {
    fn into_correction(self, lines: Vec<LineRow>) -> Correction {
        Correction {
            id: self.id,
            vertical_id: self.vertical_id,
            organization_id: self.organization_id,
            source_id: self.source_id,
            kind: self.kind,
            correction_date: self.correction_date,
            reference: self.reference,
            description: self.description,
            document_number: self.document_number,
            state: self.state,
            net_total: money(&self.net_total),
            tax_total: money(&self.tax_total),
            total: money(&self.total),
            allocated: money(&self.allocated),
            unapplied: money(&self.unapplied),
            journal_id: self.journal_id,
            reversal_journal_id: self.reversal_journal_id,
            party_name: self.customer_name,
            meaning: self.meaning,
            lines: lines.into_iter().map(LineRow::into_line).collect(),
        }
    }
}

#[derive(sqlx::FromRow)]
struct LineRow {
    line_number: i32,
    basis: String,
    description: String,
    quantity: String,
    net_amount: String,
    tax_amount: String,
    line_total: String,
    tax_code: String,
    tax_treatment: String,
    tax_rate: String,
}

impl LineRow {
    fn into_line(self) -> CorrectionLine {
        CorrectionLine {
            line_number: self.line_number,
            basis: self.basis,
            description: self.description,
            quantity: self.quantity.trim().to_owned(),
            net_amount: money(&self.net_amount),
            tax_amount: money(&self.tax_amount),
            line_total: money(&self.line_total),
            tax_code: self.tax_code,
            tax_treatment: self.tax_treatment,
            tax_rate: self.tax_rate.trim().to_owned(),
        }
    }
}

#[derive(sqlx::FromRow)]
struct RefundRow {
    id: Uuid,
    vertical_id: Option<Uuid>,
    organization_id: Uuid,
    refund_date: String,
    amount: String,
    document_number: String,
    state: String,
    journal_id: Uuid,
    reversal_journal_id: Option<Uuid>,
    customer_name: String,
    meaning: String,
    cash_account_id: Uuid,
}

impl RefundRow {
    fn into_refund(self) -> Refund {
        Refund {
            id: self.id,
            vertical_id: self.vertical_id,
            organization_id: self.organization_id,
            refund_date: self.refund_date,
            amount: money(&self.amount),
            document_number: self.document_number,
            state: self.state,
            journal_id: self.journal_id,
            reversal_journal_id: self.reversal_journal_id,
            party_name: self.customer_name,
            meaning: self.meaning,
            cash_account_id: self.cash_account_id,
        }
    }
}

fn money(value: &str) -> String {
    format_bhd(Decimal::from_str(value.trim()).unwrap_or(Decimal::ZERO))
}
