use rust_decimal::Decimal;
use serde::Serialize;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use sqlx::PgPool;
use uuid::Uuid;

use crate::access::{ReportScope, RowFilter};
use crate::ledger::{self, LedgerError};
use crate::money::{self, format_bhd};
use crate::sales_math::{self, format_money};

#[derive(Debug, Clone)]
pub struct PurchaseLineInput {
    pub description: String,
    pub quantity: String,
    pub unit_price: String,
    pub discount_kind: String,
    pub discount_value: String,
    pub tax_code_id: Uuid,
    /// Blank on an expense line: the server uses the category's account, or
    /// the company's only running-cost account (see `default_expense_account`).
    pub account_id: Option<Uuid>,
    pub classification: String,
    pub recoverable: bool,
}

#[derive(Debug, Clone)]
pub struct BillInput {
    pub vertical_id: Option<Uuid>,
    pub group_numbering: bool,
    pub vertical_code: Option<String>,
    pub organization_id: Uuid,
    pub contact_id: Option<Uuid>,
    pub bill_date: String,
    pub supply_date: Option<String>,
    pub due_date: String,
    pub supplier_document_number: String,
    pub reference: String,
    pub description: String,
    pub lines: Vec<PurchaseLineInput>,
    pub idempotency_key: Option<String>,
    pub category_id: Option<Uuid>,
    pub currency: crate::currencies::CurrencyInput,
}

#[derive(Debug, Clone)]
pub struct ExpenseInput {
    pub vertical_id: Option<Uuid>,
    pub vertical_code: Option<String>,
    pub group_numbering: bool,
    pub organization_id: Option<Uuid>,
    pub settlement: String,
    pub expense_date: String,
    pub cash_account_id: Option<Uuid>,
    pub reference: String,
    pub description: String,
    pub supplier_document_number: String,
    pub lines: Vec<PurchaseLineInput>,
    pub idempotency_key: Option<String>,
    pub category_id: Option<Uuid>,
    pub customer_organization_id: Option<Uuid>,
    pub currency: crate::currencies::CurrencyInput,
}

#[derive(Debug, Clone, Serialize)]
pub struct PurchaseLine {
    pub line_number: i32,
    pub description: String,
    pub quantity: String,
    pub unit_price: String,
    pub discount_kind: String,
    pub discount_value: String,
    pub tax_code_id: Uuid,
    pub account_id: Uuid,
    pub classification: String,
    pub recoverable: bool,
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

#[derive(Debug, Clone, Serialize)]
pub struct Bill {
    pub id: Uuid,
    pub vertical_id: Option<Uuid>,
    pub group_numbering: bool,
    pub organization_id: Uuid,
    pub state: String,
    pub version: i64,
    pub bill_date: String,
    pub supply_date: Option<String>,
    pub due_date: String,
    pub supplier_document_number: String,
    pub document_number: Option<String>,
    pub reference: String,
    pub description: String,
    pub subtotal: String,
    pub discount_total: String,
    pub tax_total: String,
    pub total: String,
    pub outstanding: String,
    pub supplier_name: String,
    pub journal_id: Option<Uuid>,
    pub journal_reference: Option<String>,
    pub category_id: Option<Uuid>,
    pub category_name: String,
    pub job_id: Option<Uuid>,
    pub activity_id: Option<Uuid>,
    pub lines: Vec<PurchaseLine>,
    pub currency: crate::currencies::CurrencyView,
}

#[derive(Debug, Clone, Serialize)]
pub struct BillPage {
    pub bills: Vec<BillSummary>,
    pub total_count: i64,
    pub total_amount: String,
    pub posted_amount: String,
    pub total_outstanding: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct BillSummary {
    pub id: Uuid,
    pub bill_date: String,
    pub due_date: String,
    pub document_number: Option<String>,
    pub supplier_document_number: String,
    pub state: String,
    pub supplier_name: String,
    pub organization_id: Uuid,
    pub total: String,
    pub outstanding: String,
}

#[derive(Debug, Clone)]
pub struct ExpenseListFilter {
    pub state: Option<String>,
    pub search: Option<String>,
    pub cursor: Option<String>,
    pub limit: i64,
    pub vertical: RowFilter,
    pub category_id: Option<Uuid>,
    pub uncategorised: bool,
    pub from: Option<String>,
    pub to: Option<String>,
    /// `expense_date` (newest first) or `expense_date_asc`. Absent keeps creation order.
    pub sort: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct ExpensePage {
    pub expenses: Vec<ExpenseSummary>,
    pub next_cursor: Option<String>,
    pub total_count: i64,
    pub total_amount: String,
    pub total_outstanding: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct ExpenseSummary {
    pub id: Uuid,
    pub expense_date: String,
    pub document_number: Option<String>,
    pub state: String,
    pub settlement: String,
    pub payee_name: String,
    pub category_name: String,
    pub reference: String,
    pub total: String,
    pub outstanding: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct Expense {
    pub id: Uuid,
    pub vertical_id: Option<Uuid>,
    pub organization_id: Option<Uuid>,
    pub settlement: String,
    pub state: String,
    pub version: i64,
    pub expense_date: String,
    pub document_number: Option<String>,
    pub total: String,
    pub outstanding: String,
    pub payee_name: String,
    pub journal_id: Option<Uuid>,
    pub category_id: Option<Uuid>,
    pub category_name: String,
    pub customer_organization_id: Option<Uuid>,
    pub customer_name: String,
    pub cash_account_id: Option<Uuid>,
    pub reference: String,
    pub description: String,
    pub supplier_document_number: String,
    pub subtotal: String,
    pub discount_total: String,
    pub tax_total: String,
    pub job_id: Option<Uuid>,
    pub activity_id: Option<Uuid>,
    pub lines: Vec<PurchaseLine>,
    pub currency: crate::currencies::CurrencyView,
}

#[derive(Debug, Clone)]
pub struct PaymentInput {
    pub vertical_id: Option<Uuid>,
    pub organization_id: Uuid,
    pub payment_date: String,
    pub cash_account_id: Uuid,
    pub amount: String,
    pub reference: String,
    pub description: String,
    pub liability_role: String,
    pub allocations: Vec<AllocationInput>,
    pub settlement_rate: Option<String>,
    pub settlement_rate_date: Option<String>,
    pub settlement_rate_source: Option<String>,
    pub settlement_rate_note: Option<String>,
    pub bank_fee: Option<String>,
}

#[derive(Debug, Clone)]
pub struct AllocationInput {
    pub target_id: Uuid,
    pub amount: String,
    pub foreign_amount: Option<String>,
    pub target_kind: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct Payment {
    pub id: Uuid,
    pub vertical_id: Option<Uuid>,
    pub organization_id: Uuid,
    pub liability_role: String,
    pub payment_date: String,
    pub document_number: String,
    pub state: String,
    pub amount: String,
    pub unallocated_amount: String,
    pub supplier_name: String,
    pub journal_id: Uuid,
    pub allocations: Vec<PaymentAllocation>,
}

#[derive(Debug, Clone, Serialize)]
pub struct PaymentAllocation {
    pub target_id: Uuid,
    pub amount: String,
    pub allocation_date: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct SupplierStatement {
    pub organization_id: Uuid,
    pub supplier_name: String,
    pub from: String,
    pub to: String,
    pub opening_balance: String,
    pub closing_balance: String,
    pub lines: Vec<StatementLine>,
    pub basis: &'static str,
    pub scope: Option<ReportScope>,
}

#[derive(Debug, Clone, Serialize)]
pub struct StatementLine {
    pub line_date: String,
    pub kind: String,
    pub document_number: String,
    pub description: String,
    pub debit: String,
    pub credit: String,
    pub balance: String,
}

pub const SUPPLIER_BASIS: &str = "A supplier bill credits accounts payable once. A payment debits accounts payable for the full amount, including any advance, and does not post the cost again. Allocation only links the payment to bills. Employee expenses credit the employee reimbursement account. Amounts are positive when the company owes the supplier.";

struct Prepared {
    description: String,
    quantity: Decimal,
    unit_price: Decimal,
    discount_kind: String,
    discount_value: Decimal,
    tax_code_id: Uuid,
    account_id: Uuid,
    classification: String,
    recoverable: bool,
    amounts: sales_math::LineAmounts,
    foreign: Option<crate::fx::StoredForeignLine>,
}

async fn sync_recurring_bill(pool: &PgPool, company_id: Uuid, bill_id: Uuid) {
    if let Err(error) = crate::recurring_bills::after_supplier_bill(pool, company_id, bill_id).await
    {
        tracing::warn!(?error, %bill_id, "bill reminder was not updated");
    }
}

async fn sync_recurring_expense(pool: &PgPool, company_id: Uuid, expense_id: Uuid) {
    if let Err(error) =
        crate::recurring_bills::after_direct_expense(pool, company_id, expense_id).await
    {
        tracing::warn!(?error, %expense_id, "expense reminder was not updated");
    }
}

async fn sync_recurring_payment(pool: &PgPool, company_id: Uuid, payment_id: Uuid) {
    if let Err(error) =
        crate::recurring_bills::after_supplier_payment(pool, company_id, payment_id).await
    {
        tracing::warn!(?error, %payment_id, "payment reminder was not updated");
    }
}

pub async fn create_bill(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    session: &[u8],
    mut input: BillInput,
) -> Result<Bill, LedgerError> {
    if let Some(key) = input.idempotency_key.as_deref() {
        ledger::validate_key(key)?;
    }
    apply_bill_company(pool, company_id, session, &mut input).await?;
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    if let Some(existing) = reserved_purchase(
        &mut tx,
        company_id,
        session,
        "create_bill",
        &input.idempotency_key,
        &bill_fingerprint(&input),
        input.vertical_id,
    )
    .await?
    {
        let bill = load_bill(&mut tx, company_id, existing).await?;
        tx.commit().await.map_err(ledger::database)?;
        sync_recurring_bill(pool, company_id, bill.id).await;
        return Ok(bill);
    }
    let id = insert_bill(&mut tx, company_id, actor, &input).await?;
    remember_purchase(
        &mut tx,
        company_id,
        session,
        "create_bill",
        &input.idempotency_key,
        &bill_fingerprint(&input),
        id,
    )
    .await?;
    let bill = load_bill(&mut tx, company_id, id).await?;
    crate::audit::record_document(
        &mut tx,
        "supplier_bill_saved",
        actor,
        company_id,
        ("supplier_bill", id),
        &format!("draft created; total {} BHD", bill.total),
    )
    .await?;
    tx.commit().await.map_err(ledger::database)?;
    sync_recurring_bill(pool, company_id, bill.id).await;
    Ok(bill)
}

pub async fn update_bill(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    session: &[u8],
    bill_id: Uuid,
    version: i64,
    mut input: BillInput,
) -> Result<Bill, LedgerError> {
    apply_bill_company(pool, company_id, session, &mut input).await?;
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    let previous =
        crate::audit::draft_total(&mut tx, "supplier_bills", company_id, bill_id).await?;
    require_supplier(&mut tx, company_id, input.organization_id).await?;
    let supplier_document = supplier_invoice_reference(&input.supplier_document_number)?;
    let prepared = prepare_lines(
        &mut tx,
        company_id,
        input.category_id,
        &input.lines,
        &input.currency,
        &input.bill_date,
        false,
    )
    .await?;
    let dates = bill_dates(&input)?;
    require_expense_category(&mut tx, company_id, input.category_id).await?;
    let updated = sqlx::query(
        "UPDATE supplier_bills
         SET organization_id = $4, contact_id = $5, vertical_id = $6, group_numbering = $7,
             bill_date = $8::date, supply_date = $9::date, due_date = $10::date,
             supplier_document_number = $11, reference = $12, description = $13,
             subtotal = $14::numeric, discount_total = $15::numeric, tax_total = $16::numeric,
             total = $17::numeric, category_id = $18, version = version + 1, updated_at = now()
         WHERE id = $1 AND company_id = $2 AND state = 'draft' AND version = $3",
    )
    .bind(bill_id)
    .bind(company_id)
    .bind(version)
    .bind(input.organization_id)
    .bind(input.contact_id)
    .bind(input.vertical_id)
    .bind(input.group_numbering)
    .bind(&dates.0)
    .bind(dates.1)
    .bind(&dates.2)
    .bind(supplier_document)
    .bind(limited(&input.reference, 40)?)
    .bind(limited(&input.description, 200)?)
    .bind(format_money(prepared.1.subtotal))
    .bind(format_money(prepared.1.discount))
    .bind(format_money(prepared.1.tax))
    .bind(format_money(prepared.1.total))
    .bind(input.category_id)
    .execute(&mut *tx)
    .await
    .map_err(ledger::database)?;
    if updated.rows_affected() == 0 {
        return Err(LedgerError::Conflict(
            "bill_not_draft",
            "Only a draft supplier bill can be changed or posted.",
        ));
    }
    replace_bill_lines(&mut tx, bill_id, &prepared.0).await?;
    persist_purchase_currency(
        &mut tx,
        company_id,
        "supplier_bill",
        bill_id,
        &input.currency,
        &input.bill_date,
        &prepared.0,
    )
    .await?;
    let bill = load_bill(&mut tx, company_id, bill_id).await?;
    crate::audit::record_document(
        &mut tx,
        "supplier_bill_saved",
        actor,
        company_id,
        ("supplier_bill", bill_id),
        &crate::audit::draft_change(bill.version, previous.as_deref(), &bill.total),
    )
    .await?;
    tx.commit().await.map_err(ledger::database)?;
    sync_recurring_bill(pool, company_id, bill.id).await;
    Ok(bill)
}

pub async fn cancel_bill(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    bill_id: Uuid,
    version: i64,
) -> Result<Bill, LedgerError> {
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    let updated = sqlx::query(
        "UPDATE supplier_bills
         SET state = 'cancelled', version = version + 1, updated_at = now()
         WHERE id = $1 AND company_id = $2 AND state = 'draft' AND version = $3",
    )
    .bind(bill_id)
    .bind(company_id)
    .bind(version)
    .execute(&mut *tx)
    .await
    .map_err(ledger::database)?;
    if updated.rows_affected() == 0 {
        return Err(LedgerError::NotFound);
    }
    crate::audit::record_document(
        &mut tx,
        "supplier_bill_cancelled",
        actor,
        company_id,
        ("supplier_bill", bill_id),
        "supplier bill draft cancelled",
    )
    .await?;
    let bill = load_bill(&mut tx, company_id, bill_id).await?;
    tx.commit().await.map_err(ledger::database)?;
    sync_recurring_bill(pool, company_id, bill.id).await;
    Ok(bill)
}

pub async fn cancel_expense(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    expense_id: Uuid,
    version: i64,
) -> Result<Expense, LedgerError> {
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    let updated = sqlx::query(
        "UPDATE direct_expenses
         SET state = 'cancelled', version = version + 1, updated_at = now()
         WHERE id = $1 AND company_id = $2 AND state = 'draft' AND version = $3",
    )
    .bind(expense_id)
    .bind(company_id)
    .bind(version)
    .execute(&mut *tx)
    .await
    .map_err(ledger::database)?;
    if updated.rows_affected() == 0 {
        return Err(LedgerError::NotFound);
    }
    crate::audit::record_document(
        &mut tx,
        "direct_expense_cancelled",
        actor,
        company_id,
        ("direct_expense", expense_id),
        "direct expense draft cancelled",
    )
    .await?;
    let expense = load_expense(&mut tx, company_id, expense_id).await?;
    tx.commit().await.map_err(ledger::database)?;
    Ok(expense)
}

pub async fn post_bill(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    bill_id: Uuid,
    version: i64,
    key: &str,
) -> Result<Bill, LedgerError> {
    ledger::validate_key(key)?;
    {
        let mut conn = pool.acquire().await.map_err(ledger::database)?;
        let existing = load_bill(&mut conn, company_id, bill_id).await?;
        if existing.state == "draft" {
            if existing.supplier_document_number.trim().is_empty() {
                return Err(field_error(
                    "supplier_document_number",
                    "Enter the supplier’s invoice reference.",
                    "supplier_document_number",
                ));
            }
            for (index, line) in existing.lines.iter().enumerate() {
                ensure_purchase_account(
                    &mut conn,
                    company_id,
                    line.account_id,
                    &line.classification,
                    index,
                )
                .await?;
            }
            crate::numbering::ensure_series_if_absent(
                pool,
                company_id,
                actor,
                existing.vertical_id,
                existing.group_numbering,
                &["BIL", "JNL"],
            )
            .await?;
        }
    }
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    crate::fx::arm(&mut tx, "supplier_bill", bill_id).await?;
    sqlx::query_scalar::<_, Uuid>(
        "SELECT bill_id FROM post_supplier_bill_as_session($1, $2, $3, $4, $5)",
    )
    .bind(company_id)
    .bind(bill_id)
    .bind(actor)
    .bind(key)
    .bind(version)
    .fetch_one(&mut *tx)
    .await
    .map_err(|error| bill_post_error(ledger::database(error)))?;
    crate::fx::lock(&mut *tx, "supplier_bill", bill_id).await?;
    tx.commit().await.map_err(ledger::database)?;
    sync_recurring_bill(pool, company_id, bill_id).await;
    let mut conn = pool.acquire().await.map_err(ledger::database)?;
    load_bill(&mut conn, company_id, bill_id).await
}

pub async fn list_bills(
    pool: &PgPool,
    company_id: Uuid,
    filter: &RowFilter,
) -> Result<BillPage, LedgerError> {
    let rows = sqlx::query_as::<_, (Uuid, String, String, Option<String>, String, String, String, Uuid, String, String)>(
        "SELECT b.id, b.bill_date::text, b.due_date::text, b.document_number, b.supplier_document_number,
                b.state,
                CASE WHEN b.state = 'draft' OR b.supplier_name = '' THEN o.name ELSE b.supplier_name END,
                b.organization_id, b.total::text,
                CASE WHEN b.state = 'posted' THEN bill_open_as_of(b.id, 'infinity'::date)::text
                ELSE '0.000' END
         FROM supplier_bills b
         INNER JOIN organizations o ON o.id = b.organization_id
         WHERE b.company_id = $1
           AND ($2::uuid[] IS NULL OR b.vertical_id = ANY($2::uuid[]) OR ($3::boolean AND b.vertical_id IS NULL))
         ORDER BY b.bill_date DESC, b.created_at DESC, b.id DESC
         LIMIT 200",
    )
    .bind(company_id)
    .bind(filter.ids.clone())
    .bind(filter.unassigned)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    let totals = sqlx::query_as::<_, (i64, String, String, String)>(
        "SELECT COUNT(*)::bigint, COALESCE(SUM(total), 0)::text,
                COALESCE(SUM(total) FILTER (WHERE state = 'posted'), 0)::text,
                COALESCE(SUM(bill_open_as_of(id, 'infinity'::date)) FILTER (WHERE state = 'posted'), 0)::text
         FROM supplier_bills
         WHERE company_id = $1
           AND ($2::uuid[] IS NULL OR vertical_id = ANY($2::uuid[]) OR ($3::boolean AND vertical_id IS NULL))",
    )
    .bind(company_id)
    .bind(filter.ids.clone())
    .bind(filter.unassigned)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    let bills = rows
        .into_iter()
        .map(|row| {
            let amount = parse_money(&row.8);
            let open = parse_money(&row.9);
            BillSummary {
                id: row.0,
                bill_date: row.1,
                due_date: row.2,
                document_number: row.3,
                supplier_document_number: row.4,
                state: row.5,
                supplier_name: row.6,
                organization_id: row.7,
                total: format_bhd(amount),
                outstanding: format_bhd(open),
            }
        })
        .collect::<Vec<_>>();
    Ok(BillPage {
        bills,
        total_count: totals.0,
        total_amount: format_bhd(parse_money(&totals.1)),
        posted_amount: format_bhd(parse_money(&totals.2)),
        total_outstanding: format_bhd(parse_money(&totals.3)),
    })
}

/// Ids and summaries for the current bill filters. The result is capped.
/// Callers must show `total_count` when `capped` is true.
pub async fn bill_selection(
    pool: &PgPool,
    company_id: Uuid,
    filter: &RowFilter,
    status: Option<&str>,
    search: Option<&str>,
) -> Result<Value, LedgerError> {
    let pattern = search.and_then(|text| {
        let trimmed = text.trim();
        if trimmed.is_empty() {
            None
        } else {
            Some(format!(
                "%{}%",
                trimmed
                    .replace('\\', "\\\\")
                    .replace('%', "\\%")
                    .replace('_', "\\_")
            ))
        }
    });
    let total: i64 = sqlx::query_scalar(
        "SELECT COUNT(*)::bigint FROM supplier_bills b
         INNER JOIN organizations o ON o.id = b.organization_id
         WHERE b.company_id = $1
           AND ($2::uuid[] IS NULL OR b.vertical_id = ANY($2::uuid[]) OR ($3::boolean AND b.vertical_id IS NULL))
           AND (
                $4::text IS NULL
                OR ($4 = 'draft' AND b.state = 'draft')
                OR ($4 = 'cancelled' AND b.state = 'cancelled')
                OR ($4 = 'paid' AND b.state = 'posted' AND bill_open_as_of(b.id, 'infinity'::date) = 0)
                OR ($4 = 'open' AND b.state = 'posted' AND bill_open_as_of(b.id, 'infinity'::date) > 0)
                OR ($4 = 'overdue' AND b.state = 'posted' AND bill_open_as_of(b.id, 'infinity'::date) > 0 AND b.due_date < CURRENT_DATE)
           )
           AND ($5::text IS NULL OR concat_ws(' ', COALESCE(b.document_number, ''), o.name, b.supplier_document_number) ILIKE $5 ESCAPE '\\')",
    )
    .bind(company_id)
    .bind(filter.ids.clone())
    .bind(filter.unassigned)
    .bind(status)
    .bind(pattern.clone())
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    let rows = sqlx::query_as::<_, (Uuid, Option<String>, String, String, String, String, String)>(
        "SELECT b.id, b.document_number, o.name, b.supplier_document_number, b.bill_date::text,
                b.total::text,
                CASE WHEN b.state = 'posted' THEN bill_open_as_of(b.id, 'infinity'::date)::text ELSE '0.000' END
         FROM supplier_bills b
         INNER JOIN organizations o ON o.id = b.organization_id
         WHERE b.company_id = $1
           AND ($2::uuid[] IS NULL OR b.vertical_id = ANY($2::uuid[]) OR ($3::boolean AND b.vertical_id IS NULL))
           AND (
                $4::text IS NULL
                OR ($4 = 'draft' AND b.state = 'draft')
                OR ($4 = 'cancelled' AND b.state = 'cancelled')
                OR ($4 = 'paid' AND b.state = 'posted' AND bill_open_as_of(b.id, 'infinity'::date) = 0)
                OR ($4 = 'open' AND b.state = 'posted' AND bill_open_as_of(b.id, 'infinity'::date) > 0)
                OR ($4 = 'overdue' AND b.state = 'posted' AND bill_open_as_of(b.id, 'infinity'::date) > 0 AND b.due_date < CURRENT_DATE)
           )
           AND ($5::text IS NULL OR concat_ws(' ', COALESCE(b.document_number, ''), o.name, b.supplier_document_number) ILIKE $5 ESCAPE '\\')
         ORDER BY b.created_at DESC, b.id DESC
         LIMIT 2000",
    )
    .bind(company_id)
    .bind(filter.ids.clone())
    .bind(filter.unassigned)
    .bind(status)
    .bind(pattern)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    let capped = total > rows.len() as i64;
    Ok(json!({
        "total_count": total,
        "capped": capped,
        "bills": rows.into_iter().map(|row| json!({
            "id": row.0,
            "document_number": row.1,
            "supplier_name": row.2,
            "supplier_document_number": row.3,
            "bill_date": row.4,
            "total": row.5,
            "outstanding": row.6
        })).collect::<Vec<_>>()
    }))
}

pub async fn bill(pool: &PgPool, company_id: Uuid, bill_id: Uuid) -> Result<Bill, LedgerError> {
    let mut conn = pool.acquire().await.map_err(ledger::database)?;
    load_bill(&mut conn, company_id, bill_id).await
}

struct ExpenseListOrder {
    by_date: bool,
    newest_first: bool,
    cursor_created_at: Option<String>,
    cursor_id: Option<Uuid>,
    cursor_date: Option<String>,
}

/// Expense lists page by creation time unless `sort` asks for the expense date.
fn expense_list_order(filter: &ExpenseListFilter) -> Result<ExpenseListOrder, LedgerError> {
    let (by_date, newest_first) = match filter.sort.as_deref() {
        None => (false, true),
        Some("expense_date") => (true, true),
        Some("expense_date_asc") => (true, false),
        Some(_) => {
            return Err(LedgerError::Validation(
                "expense_sort",
                "Sort the expense list by expense date.",
            ));
        }
    };
    let (cursor_time, cursor_id) = expense_cursor(filter.cursor.as_deref())?;
    Ok(ExpenseListOrder {
        by_date,
        newest_first,
        cursor_created_at: if by_date { None } else { cursor_time.clone() },
        cursor_id,
        cursor_date: if by_date { cursor_time } else { None },
    })
}

pub async fn list_expenses(
    pool: &PgPool,
    company_id: Uuid,
    filter: ExpenseListFilter,
) -> Result<ExpensePage, LedgerError> {
    let state = expense_state_filter(filter.state.as_deref())?;
    let order = expense_list_order(&filter)?;
    let from = expense_filter_date(filter.from.as_deref())?;
    let to = expense_filter_date(filter.to.as_deref())?;
    if let (Some(from), Some(to)) = (&from, &to)
        && from > to
    {
        return Err(LedgerError::Validation(
            "date_range",
            "The start date cannot be after the end date.",
        ));
    }
    let limit = filter.limit.clamp(1, 10_000);
    let rows = sqlx::query_as::<_, ExpenseSummaryRow>(
        "SELECT e.id, e.expense_date::text AS expense_date, e.document_number, e.state, e.settlement,
                CASE WHEN e.payee_name <> '' THEN e.payee_name ELSE COALESCE(o.name, '') END AS payee_name,
                COALESCE(c.name, '') AS category_name, e.reference, e.total::text AS total,
                CASE WHEN e.state = 'posted' AND e.settlement = 'employee' THEN (
                    e.total - COALESCE((
                        SELECT SUM(amount) FROM supplier_payment_allocations
                        WHERE expense_id = e.id AND release_date IS NULL
                    ), 0)
                )::text ELSE '0.000' END AS outstanding,
                e.created_at::text AS created_at
         FROM direct_expenses e
         LEFT JOIN organizations o ON o.id = e.organization_id
         LEFT JOIN expense_categories c ON c.id = e.category_id
         WHERE e.company_id = $1
           AND ($2::text IS NULL OR e.state = $2)
           AND ($3::text IS NULL OR concat_ws(' ', COALESCE(e.document_number, ''), e.payee_name,
                COALESCE(o.name, ''), COALESCE(c.name, ''), e.reference, e.description) ILIKE $3 ESCAPE '\\')
           AND (
             ($4::timestamptz IS NULL AND $13::date IS NULL)
             OR ($4::timestamptz IS NOT NULL
                 AND (e.created_at, e.id) < ($4::timestamptz, $5::uuid))
             OR ($13::date IS NOT NULL AND $12::boolean
                 AND (e.expense_date, e.id) < ($13::date, $5::uuid))
             OR ($13::date IS NOT NULL AND NOT $12::boolean
                 AND (e.expense_date, e.id) > ($13::date, $5::uuid))
           )
           AND ($6::uuid[] IS NULL OR e.vertical_id = ANY($6::uuid[]) OR ($7::boolean AND e.vertical_id IS NULL))
           AND ($8::boolean = false OR e.category_id IS NULL)
           AND ($9::uuid IS NULL OR e.category_id = $9)
           AND ($11::date IS NULL OR e.expense_date >= $11::date)
           AND ($14::date IS NULL OR e.expense_date <= $14::date)
         ORDER BY
           CASE WHEN NOT $10::boolean THEN e.created_at END DESC,
           CASE WHEN $10::boolean AND $12::boolean THEN e.expense_date END DESC,
           CASE WHEN $10::boolean AND NOT $12::boolean THEN e.expense_date END ASC,
           CASE WHEN NOT $10::boolean OR $12::boolean THEN e.id END DESC,
           CASE WHEN $10::boolean AND NOT $12::boolean THEN e.id END ASC
         LIMIT $15",
    )
    .bind(company_id)
    .bind(state.clone())
    .bind(filter.search.clone())
    .bind(order.cursor_created_at)
    .bind(order.cursor_id)
    .bind(filter.vertical.ids.clone())
    .bind(filter.vertical.unassigned)
    .bind(filter.uncategorised)
    .bind(filter.category_id)
    .bind(order.by_date)
    .bind(from.clone())
    .bind(order.newest_first)
    .bind(order.cursor_date)
    .bind(to.clone())
    .bind(limit)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    let totals = sqlx::query_as::<_, (i64, String, String)>(
        "SELECT COUNT(*)::bigint, COALESCE(SUM(e.total), 0)::text,
                COALESCE(SUM(
                    CASE WHEN e.state = 'posted' AND e.settlement = 'employee' THEN
                        e.total - COALESCE((
                            SELECT SUM(amount) FROM supplier_payment_allocations
                            WHERE expense_id = e.id AND release_date IS NULL
                        ), 0)
                    ELSE 0 END
                ), 0)::text
         FROM direct_expenses e
         LEFT JOIN organizations o ON o.id = e.organization_id
         LEFT JOIN expense_categories c ON c.id = e.category_id
         WHERE e.company_id = $1
           AND ($2::text IS NULL OR e.state = $2)
           AND ($3::text IS NULL OR concat_ws(' ', COALESCE(e.document_number, ''), e.payee_name,
                COALESCE(o.name, ''), COALESCE(c.name, ''), e.reference, e.description) ILIKE $3 ESCAPE '\\')
           AND ($4::uuid[] IS NULL OR e.vertical_id = ANY($4::uuid[]) OR ($5::boolean AND e.vertical_id IS NULL))
           AND ($6::boolean = false OR e.category_id IS NULL)
           AND ($7::uuid IS NULL OR e.category_id = $7)
           AND ($8::date IS NULL OR e.expense_date >= $8::date)
           AND ($9::date IS NULL OR e.expense_date <= $9::date)",
    )
    .bind(company_id)
    .bind(state)
    .bind(filter.search)
    .bind(filter.vertical.ids)
    .bind(filter.vertical.unassigned)
    .bind(filter.uncategorised)
    .bind(filter.category_id)
    .bind(from)
    .bind(to)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    let next_cursor = if rows.len() as i64 == limit {
        rows.last().map(|row| {
            if order.by_date {
                format!("{}|{}", row.expense_date, row.id)
            } else {
                format!("{}|{}", row.created_at, row.id)
            }
        })
    } else {
        None
    };
    let expenses = rows
        .into_iter()
        .map(|row| ExpenseSummary {
            id: row.id,
            expense_date: row.expense_date,
            document_number: row.document_number,
            state: row.state,
            settlement: row.settlement,
            payee_name: row.payee_name,
            category_name: row.category_name,
            reference: row.reference,
            total: format_bhd(parse_money(&row.total)),
            outstanding: format_bhd(parse_money(&row.outstanding)),
        })
        .collect();
    Ok(ExpensePage {
        expenses,
        next_cursor,
        total_count: totals.0,
        total_amount: format_bhd(parse_money(&totals.1)),
        total_outstanding: format_bhd(parse_money(&totals.2)),
    })
}

fn expense_filter_date(value: Option<&str>) -> Result<Option<String>, LedgerError> {
    match value.map(str::trim).filter(|text| !text.is_empty()) {
        None => Ok(None),
        Some(text) => Ok(Some(ledger::parse_date(text)?)),
    }
}

fn expense_state_filter(state: Option<&str>) -> Result<Option<String>, LedgerError> {
    match state.map(str::trim).filter(|value| !value.is_empty()) {
        None => Ok(None),
        Some(value) if matches!(value, "draft" | "posted" | "cancelled") => {
            Ok(Some(value.to_owned()))
        }
        Some(_) => Err(LedgerError::Validation(
            "expense_state",
            "Expense state must be draft, posted, or cancelled.",
        )),
    }
}

fn expense_cursor(cursor: Option<&str>) -> Result<(Option<String>, Option<Uuid>), LedgerError> {
    let Some(cursor) = cursor.map(str::trim).filter(|value| !value.is_empty()) else {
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

pub async fn expense(
    pool: &PgPool,
    company_id: Uuid,
    expense_id: Uuid,
) -> Result<Expense, LedgerError> {
    let mut conn = pool.acquire().await.map_err(ledger::database)?;
    load_expense(&mut conn, company_id, expense_id).await
}

pub async fn create_expense(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    session: &[u8],
    input: ExpenseInput,
) -> Result<Expense, LedgerError> {
    if !matches!(input.settlement.as_str(), "paid" | "employee") {
        return Err(LedgerError::Validation(
            "payment_role",
            "An expense is paid immediately or owed to a person for reimbursement.",
        ));
    }
    if let Some(key) = input.idempotency_key.as_deref() {
        ledger::validate_key(key)?;
    }
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    let expense = create_expense_in(&mut tx, pool, company_id, actor, session, input).await?;
    tx.commit().await.map_err(ledger::database)?;
    sync_recurring_expense(pool, company_id, expense.id).await;
    Ok(expense)
}

/// Creates the draft inside the caller's transaction, so that work the caller
/// does in the same transaction (an import's party role and outcome) is kept
/// or undone together with the expense. The caller commits, then calls
/// [`after_expense_saved`].
pub(crate) async fn create_expense_in(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    session: &[u8],
    input: ExpenseInput,
) -> Result<Expense, LedgerError> {
    if !matches!(input.settlement.as_str(), "paid" | "employee") {
        return Err(LedgerError::Validation(
            "payment_role",
            "An expense is paid immediately or owed to a person for reimbursement.",
        ));
    }
    if let Some(key) = input.idempotency_key.as_deref() {
        ledger::validate_key(key)?;
    }
    if let Some(existing) = reserved_purchase(
        tx,
        company_id,
        session,
        "create_expense",
        &input.idempotency_key,
        &expense_fingerprint(&input),
        input.vertical_id,
    )
    .await?
    {
        return load_expense(tx, company_id, existing).await;
    }
    let prepared = prepare_lines(
        tx,
        company_id,
        input.category_id,
        &input.lines,
        &input.currency,
        &input.expense_date,
        true,
    )
    .await?;
    if input.settlement == "paid" {
        let Some(cash_account_id) = input.cash_account_id else {
            return Err(field_error(
                "cash_account",
                "Choose the bank or cash account the money leaves. Accounts receivable cannot pay a cost.",
                "cash_account_id",
            ));
        };
        require_money_account(pool, company_id, cash_account_id).await?;
    }
    require_expense_category(tx, company_id, input.category_id).await?;
    require_expense_customer(tx, company_id, input.customer_organization_id).await?;
    let expense_date = ledger::parse_date(&input.expense_date)?;
    let id = sqlx::query_scalar::<_, Uuid>(
        "INSERT INTO direct_expenses (
            company_id, organization_id, vertical_id, settlement, expense_date, cash_account_id,
            reference, description, supplier_document_number, subtotal, discount_total, tax_total,
            total, created_by, category_id, customer_organization_id, group_numbering
         ) VALUES (
            $1, $2, $3, $4, $5::date, $6, $7, $8, $9, $10::numeric, $11::numeric, $12::numeric,
            $13::numeric, $14, $15, $16, $17
         ) RETURNING id",
    )
    .bind(company_id)
    .bind(input.organization_id)
    .bind(input.vertical_id)
    .bind(&input.settlement)
    .bind(expense_date)
    .bind(input.cash_account_id)
    .bind(limited(&input.reference, 40)?)
    .bind(limited(&input.description, 200)?)
    .bind(limited(&input.supplier_document_number, 40)?)
    .bind(format_money(prepared.1.subtotal))
    .bind(format_money(prepared.1.discount))
    .bind(format_money(prepared.1.tax))
    .bind(format_money(prepared.1.total))
    .bind(actor)
    .bind(input.category_id)
    .bind(input.customer_organization_id)
    .bind(input.group_numbering)
    .fetch_one(&mut **tx)
    .await
    .map_err(ledger::database)?;
    replace_expense_lines(tx, id, &prepared.0).await?;
    persist_purchase_currency(
        tx,
        company_id,
        "direct_expense",
        id,
        &input.currency,
        &input.expense_date,
        &prepared.0,
    )
    .await?;
    remember_purchase(
        tx,
        company_id,
        session,
        "create_expense",
        &input.idempotency_key,
        &expense_fingerprint(&input),
        id,
    )
    .await?;
    remember_expense_payee(tx, company_id, id).await?;
    let expense = load_expense(tx, company_id, id).await?;
    crate::audit::record_document(
        tx,
        "direct_expense_saved",
        actor,
        company_id,
        ("direct_expense", id),
        &format!("draft created; total {} BHD", expense.total),
    )
    .await?;
    Ok(expense)
}

/// What follows a committed new draft outside its transaction.
pub(crate) async fn after_expense_saved(pool: &PgPool, company_id: Uuid, expense_id: Uuid) {
    sync_recurring_expense(pool, company_id, expense_id).await;
}

pub async fn update_expense(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    expense_id: Uuid,
    version: i64,
    input: ExpenseInput,
) -> Result<Expense, LedgerError> {
    if !matches!(input.settlement.as_str(), "paid" | "employee") {
        return Err(LedgerError::Validation(
            "payment_role",
            "An expense is paid immediately or owed to a person for reimbursement.",
        ));
    }
    if input.settlement == "paid" {
        let Some(cash_account_id) = input.cash_account_id else {
            return Err(field_error(
                "cash_account",
                "Choose the bank or cash account the money leaves. Accounts receivable cannot pay a cost.",
                "cash_account_id",
            ));
        };
        require_money_account(pool, company_id, cash_account_id).await?;
    }
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    let prepared = prepare_lines(
        &mut tx,
        company_id,
        input.category_id,
        &input.lines,
        &input.currency,
        &input.expense_date,
        true,
    )
    .await?;
    require_expense_category(&mut tx, company_id, input.category_id).await?;
    require_expense_customer(&mut tx, company_id, input.customer_organization_id).await?;
    let expense_date = ledger::parse_date(&input.expense_date)?;
    let updated = sqlx::query(
        "UPDATE direct_expenses
         SET organization_id = $4, vertical_id = $5, settlement = $6, expense_date = $7::date,
             cash_account_id = $8, reference = $9, description = $10, supplier_document_number = $11,
             subtotal = $12::numeric, discount_total = $13::numeric, tax_total = $14::numeric,
             total = $15::numeric, category_id = $16, customer_organization_id = $17,
             group_numbering = $18,
             version = version + 1, updated_at = now()
         WHERE id = $1 AND company_id = $2 AND state = 'draft' AND version = $3",
    )
    .bind(expense_id)
    .bind(company_id)
    .bind(version)
    .bind(input.organization_id)
    .bind(input.vertical_id)
    .bind(&input.settlement)
    .bind(expense_date)
    .bind(input.cash_account_id)
    .bind(limited(&input.reference, 40)?)
    .bind(limited(&input.description, 200)?)
    .bind(limited(&input.supplier_document_number, 40)?)
    .bind(format_money(prepared.1.subtotal))
    .bind(format_money(prepared.1.discount))
    .bind(format_money(prepared.1.tax))
    .bind(format_money(prepared.1.total))
    .bind(input.category_id)
    .bind(input.customer_organization_id)
    .bind(input.group_numbering)
    .execute(&mut *tx)
    .await
    .map_err(ledger::database)?;
    if updated.rows_affected() == 0 {
        return Err(LedgerError::Conflict(
            "expense_not_draft",
            "Only a draft expense can be changed. A posted expense is left as it was posted.",
        ));
    }
    replace_expense_lines(&mut tx, expense_id, &prepared.0).await?;
    persist_purchase_currency(
        &mut tx,
        company_id,
        "direct_expense",
        expense_id,
        &input.currency,
        &input.expense_date,
        &prepared.0,
    )
    .await?;
    remember_expense_payee(&mut tx, company_id, expense_id).await?;
    let expense = load_expense(&mut tx, company_id, expense_id).await?;
    crate::audit::record_document(
        &mut tx,
        "direct_expense_saved",
        actor,
        company_id,
        ("direct_expense", expense_id),
        &format!("draft updated; total {} BHD", expense.total),
    )
    .await?;
    tx.commit().await.map_err(ledger::database)?;
    sync_recurring_expense(pool, company_id, expense.id).await;
    Ok(expense)
}

pub async fn post_expense(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    expense_id: Uuid,
    version: i64,
    key: &str,
) -> Result<Expense, LedgerError> {
    ledger::validate_key(key)?;
    let drafting = sqlx::query_as::<_, (Option<Uuid>, bool)>(
        "SELECT vertical_id, group_numbering
         FROM direct_expenses
         WHERE company_id = $1 AND id = $2 AND state = 'draft'",
    )
    .bind(company_id)
    .bind(expense_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?;
    if let Some((vertical_id, mut group_numbering)) = drafting {
        if vertical_id.is_none() && !group_numbering {
            sqlx::query(
                "UPDATE direct_expenses
                 SET group_numbering = true, updated_at = now()
                 WHERE company_id = $1 AND id = $2 AND state = 'draft'
                   AND vertical_id IS NULL AND group_numbering = false",
            )
            .bind(company_id)
            .bind(expense_id)
            .execute(pool)
            .await
            .map_err(ledger::database)?;
            group_numbering = true;
        }
        crate::numbering::ensure_series_if_absent(
            pool,
            company_id,
            actor,
            vertical_id,
            group_numbering,
            &["EXP", "JNL"],
        )
        .await?;
    }
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    let already_posted: Option<bool> = sqlx::query_scalar(
        "SELECT state = 'posted' FROM direct_expenses WHERE company_id = $1 AND id = $2",
    )
    .bind(company_id)
    .bind(expense_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(ledger::database)?;
    if already_posted == Some(false) {
        // A zero-total draft may be saved (an import keeps the row for
        // review) but has nothing to post. The database refuses it as
        // `amounts_changed`, which would send staff to save it again forever.
        let zero_total: bool = sqlx::query_scalar(
            "SELECT total <= 0 FROM direct_expenses WHERE company_id = $1 AND id = $2",
        )
        .bind(company_id)
        .bind(expense_id)
        .fetch_one(&mut *tx)
        .await
        .map_err(ledger::database)?;
        if zero_total {
            return Err(LedgerError::Validation(
                "expense_total_zero",
                "This expense totals 0.000 and has nothing to post. Enter the amount, or delete the draft.",
            ));
        }
    }
    crate::fx::arm(&mut tx, "direct_expense", expense_id).await?;
    sqlx::query_scalar::<_, Uuid>(
        "SELECT expense_id FROM post_direct_expense_as_session($1, $2, $3, $4, $5)",
    )
    .bind(company_id)
    .bind(expense_id)
    .bind(actor)
    .bind(key)
    .bind(version)
    .fetch_one(&mut *tx)
    .await
    .map_err(ledger::database)?;
    if !already_posted.unwrap_or(false) {
        crate::fx::settle_paid_expense(&mut tx, company_id, actor, expense_id, key).await?;
    }
    crate::fx::lock(&mut *tx, "direct_expense", expense_id).await?;
    tx.commit().await.map_err(ledger::database)?;
    sync_recurring_expense(pool, company_id, expense_id).await;
    let mut conn = pool.acquire().await.map_err(ledger::database)?;
    load_expense(&mut conn, company_id, expense_id).await
}

pub async fn post_payment(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    key: &str,
    input: PaymentInput,
) -> Result<Payment, LedgerError> {
    ledger::validate_key(key)?;
    require_money_account(pool, company_id, input.cash_account_id).await?;
    let payment_date = ledger::parse_date(&input.payment_date)?;
    let mut conn = pool.acquire().await.map_err(ledger::database)?;
    let replay_lines: Vec<(Uuid, &str, Option<&str>)> = input
        .allocations
        .iter()
        .map(|allocation| {
            (
                allocation.target_id,
                allocation.amount.as_str(),
                allocation.foreign_amount.as_deref(),
            )
        })
        .collect();
    if let Some(existing) = crate::fx::replay_supplier_payment(
        &mut conn,
        company_id,
        key,
        &payment_date,
        input.cash_account_id,
        &input.amount,
        input.settlement_rate.as_deref(),
        &replay_lines,
    )
    .await?
    {
        sync_recurring_payment(pool, company_id, existing).await;
        return payment(pool, company_id, existing).await;
    }
    let slices: Vec<(Uuid, &'static str, Option<&str>)> = input
        .allocations
        .iter()
        .map(|allocation| {
            (
                allocation.target_id,
                purchase_target_kind(allocation.target_kind.as_deref()),
                allocation.foreign_amount.as_deref(),
            )
        })
        .collect();
    let plan = crate::fx::supplier_plan(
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
            if let Some(slice) = plan
                .slices
                .iter()
                .find(|slice| slice.document_id == allocation.target_id)
            {
                allocation.amount = format_money(slice.carrying);
            }
        }
        (format_money(plan.carrying), allocation_payload(&carrying)?)
    } else {
        let amount = money::parse_amount(&input.amount).map_err(|_| amount_error())?;
        (
            format_money(amount),
            allocation_payload(&input.allocations)?,
        )
    };
    if let Some(vertical_id) = input.vertical_id {
        crate::numbering::ensure_series_if_absent(
            pool,
            company_id,
            actor,
            Some(vertical_id),
            false,
            &["PAY", "JNL"],
        )
        .await?;
    }
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    let payment_id = sqlx::query_scalar::<_, Uuid>(
        "SELECT payment_id FROM post_supplier_payment_in_vertical_as_session($1, $2, $3, $4, $5::date, $6, $7::numeric, $8, $9, $10, $11::jsonb, $12)",
    )
    .bind(company_id)
    .bind(actor)
    .bind(key)
    .bind(input.organization_id)
    .bind(payment_date)
    .bind(input.cash_account_id)
    .bind(&amount)
    .bind(limited(&input.reference, 80)?)
    .bind(limited(&input.description, 200)?)
    .bind(&input.liability_role)
    .bind(payload)
    .bind(input.vertical_id)
    .fetch_one(&mut *tx)
    .await
    .map_err(ledger::database)?;
    if let Some(plan) = &plan {
        crate::fx::finish_payment(
            &mut tx,
            company_id,
            actor,
            payment_id,
            input.cash_account_id,
            plan,
            key,
        )
        .await?;
    }
    tx.commit().await.map_err(ledger::database)?;
    sync_recurring_payment(pool, company_id, payment_id).await;
    payment(pool, company_id, payment_id).await
}

fn purchase_target_kind(kind: Option<&str>) -> &'static str {
    if kind == Some("direct_expense") {
        "direct_expense"
    } else {
        "supplier_bill"
    }
}

pub async fn allocate_payment(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    payment_id: Uuid,
    key: &str,
    allocation_date: &str,
    allocations: Vec<AllocationInput>,
) -> Result<Payment, LedgerError> {
    ledger::validate_key(key)?;
    let allocation_date = ledger::parse_date(allocation_date)?;
    let payload = allocation_payload(&allocations)?;
    sqlx::query_scalar::<_, Uuid>(
        "SELECT allocate_supplier_payment_as_session($1, $2, $3, $4, $5::date, $6::jsonb)",
    )
    .bind(company_id)
    .bind(payment_id)
    .bind(actor)
    .bind(key)
    .bind(allocation_date)
    .bind(payload)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    sync_recurring_payment(pool, company_id, payment_id).await;
    payment(pool, company_id, payment_id).await
}

pub async fn reverse_payment(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    payment_id: Uuid,
    key: &str,
    reversal_date: &str,
    reason: &str,
) -> Result<Payment, LedgerError> {
    ledger::validate_key(key)?;
    let reversal_date = ledger::parse_date(reversal_date)?;
    let reason = required(reason, 200)?;
    sqlx::query_scalar::<_, Uuid>(
        "SELECT payment_id FROM reverse_supplier_payment_as_session($1, $2, $3, $4, $5::date, $6)",
    )
    .bind(company_id)
    .bind(payment_id)
    .bind(actor)
    .bind(key)
    .bind(reversal_date)
    .bind(reason)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    sync_recurring_payment(pool, company_id, payment_id).await;
    payment(pool, company_id, payment_id).await
}

pub async fn payment(
    pool: &PgPool,
    company_id: Uuid,
    payment_id: Uuid,
) -> Result<Payment, LedgerError> {
    let header = sqlx::query_as::<_, (Uuid, Option<Uuid>, Uuid, String, String, String, String, String, String, String, Uuid)>(
        "SELECT id, vertical_id, organization_id, liability_role, payment_date::text, document_number,
                state, amount::text,
                COALESCE(supplier_payment_unapplied(id), 0)::text,
                supplier_name, journal_id
         FROM supplier_payments
         WHERE id = $1 AND company_id = $2",
    )
    .bind(payment_id)
    .bind(company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?
    .ok_or(LedgerError::NotFound)?;
    let allocations = sqlx::query_as::<_, (Option<Uuid>, Option<Uuid>, String, String)>(
        "SELECT bill_id, expense_id, amount::text, allocation_date::text
         FROM supplier_payment_allocations
         WHERE payment_id = $1 AND release_date IS NULL
         ORDER BY created_at, id",
    )
    .bind(payment_id)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    Ok(Payment {
        id: header.0,
        vertical_id: header.1,
        organization_id: header.2,
        liability_role: header.3,
        payment_date: header.4,
        document_number: header.5,
        state: header.6,
        amount: canonical(&header.7)?,
        unallocated_amount: canonical(&header.8)?,
        supplier_name: header.9,
        journal_id: header.10,
        allocations: allocations
            .into_iter()
            .filter_map(|row| {
                let target = row.0.or(row.1)?;
                Some(PaymentAllocation {
                    target_id: target,
                    amount: format_bhd(parse_money(&row.2)),
                    allocation_date: row.3,
                })
            })
            .collect(),
    })
}

#[allow(clippy::too_many_arguments)]
pub async fn post_party_opening(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    key: &str,
    organization_id: Uuid,
    kind: &str,
    document_date: &str,
    due_date: &str,
    amount: &str,
    reference: &str,
    description: &str,
    vertical_id: Option<Uuid>,
) -> Result<Value, LedgerError> {
    ledger::validate_key(key)?;
    let document_date = ledger::parse_date(document_date)?;
    let due_date = ledger::parse_date(due_date)?;
    let amount = money::parse_amount(amount).map_err(|_| amount_error())?;
    let row = sqlx::query_as::<_, (Uuid, Uuid, String)>(
        "SELECT opening_id, journal_id, document_number
         FROM post_party_opening_in_vertical_as_session($1, $2, $3, $4, $5, $6::date, $7::date, $8::numeric, $9, $10, $11)",
    )
    .bind(company_id)
    .bind(actor)
    .bind(key)
    .bind(organization_id)
    .bind(kind)
    .bind(document_date)
    .bind(due_date)
    .bind(format_money(amount))
    .bind(limited(reference, 40)?)
    .bind(limited(description, 200)?)
    .bind(vertical_id)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    Ok(json!({
        "id": row.0,
        "journal_id": row.1,
        "document_number": row.2,
        "kind": kind,
        "amount": format_money(amount)
    }))
}

pub async fn supplier_statement(
    pool: &PgPool,
    company_id: Uuid,
    organization_id: Uuid,
    from: &str,
    to: &str,
    filter: &RowFilter,
) -> Result<SupplierStatement, LedgerError> {
    let from = ledger::parse_date(from)?;
    let to = ledger::parse_date(to)?;
    if from > to {
        return Err(LedgerError::Validation(
            "date_range",
            "The start date cannot be after the end date.",
        ));
    }
    let supplier_name = sqlx::query_scalar::<_, String>(
        "SELECT name FROM organizations WHERE id = $1 AND company_id = $2 AND is_supplier",
    )
    .bind(organization_id)
    .bind(company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?
    .ok_or(LedgerError::NotFound)?;
    let mut lines = Vec::new();
    push_supplier_lines(
        pool,
        company_id,
        organization_id,
        &from,
        &to,
        filter,
        &mut lines,
    )
    .await?;
    lines.sort_by(|left, right| left.0.cmp(&right.0).then(left.1.cmp(&right.1)));
    let opening = supplier_opening(pool, company_id, organization_id, &from, filter).await?;
    let mut balance = opening;
    let mut output = Vec::new();
    for line in lines {
        balance += line.3 - line.4;
        output.push(StatementLine {
            line_date: line.0,
            kind: line.1,
            document_number: line.2,
            description: line.5,
            debit: format_bhd(line.4),
            credit: format_bhd(line.3),
            balance: format_bhd(balance),
        });
    }
    Ok(SupplierStatement {
        organization_id,
        supplier_name,
        from,
        to,
        opening_balance: format_bhd(opening),
        closing_balance: format_bhd(balance),
        lines: output,
        basis: SUPPLIER_BASIS,
        scope: None,
    })
}

pub async fn document_vertical(
    pool: &PgPool,
    company_id: Uuid,
    kind: &str,
    document_id: Uuid,
) -> Result<Option<Uuid>, LedgerError> {
    let sql = match kind {
        "bill" => "SELECT vertical_id FROM supplier_bills WHERE id = $1 AND company_id = $2",
        "expense" => "SELECT vertical_id FROM direct_expenses WHERE id = $1 AND company_id = $2",
        "payment" => "SELECT vertical_id FROM supplier_payments WHERE id = $1 AND company_id = $2",
        _ => {
            return Err(LedgerError::NotFound);
        }
    };
    sqlx::query_scalar(sql)
        .bind(document_id)
        .bind(company_id)
        .fetch_optional(pool)
        .await
        .map_err(ledger::database)?
        .ok_or(LedgerError::NotFound)
}

pub(crate) async fn apply_bill_company(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    input: &mut BillInput,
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

pub(crate) async fn apply_expense_company(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    input: &mut ExpenseInput,
) -> Result<(), LedgerError> {
    let has_code = input
        .vertical_code
        .as_deref()
        .is_some_and(|code| !code.trim().is_empty());
    // An expense can be issued with no activity. It is numbered on the group
    // series. Leaving both the vertical and the group flag empty makes Issue
    // save a draft and then refuse the number.
    if !has_code && input.vertical_id.is_none() && !input.group_numbering {
        input.group_numbering = true;
        return Ok(());
    }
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

async fn reserved_purchase(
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
    sqlx::query_scalar("SELECT reserve_purchase_idempotency_as_session($1, $2, $3, $4, $5, $6)")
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

async fn remember_purchase(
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
        "SELECT store_purchase_idempotency_as_session($1, $2, $3, $4, $5, $6)",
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

fn request_fingerprint(parts: &[String]) -> String {
    let mut hasher = Sha256::new();
    for part in parts {
        hasher.update(part.as_bytes());
        hasher.update([0xff]);
    }
    let digest = hasher.finalize();
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut encoded = String::with_capacity(digest.len() * 2);
    for byte in digest {
        encoded.push(HEX[usize::from(byte >> 4)] as char);
        encoded.push(HEX[usize::from(byte & 0x0f)] as char);
    }
    encoded
}

fn bill_fingerprint(input: &BillInput) -> String {
    let mut parts = vec![
        input.organization_id.to_string(),
        input
            .vertical_id
            .map(|id| id.to_string())
            .unwrap_or_default(),
        input.group_numbering.to_string(),
        input
            .contact_id
            .map(|id| id.to_string())
            .unwrap_or_default(),
        input.bill_date.trim().to_owned(),
        input.supply_date.clone().unwrap_or_default(),
        input.due_date.trim().to_owned(),
        input.supplier_document_number.trim().to_owned(),
        input.reference.trim().to_owned(),
        input.description.trim().to_owned(),
        input.currency.code.trim().to_owned(),
        input.currency.accounting_rate.clone().unwrap_or_default(),
        input.currency.vat_rate.clone().unwrap_or_default(),
        input.currency.rate_date.clone().unwrap_or_default(),
        input.currency.rate_source.clone().unwrap_or_default(),
        input.currency.rate_note.clone().unwrap_or_default(),
        input
            .category_id
            .map(|id| id.to_string())
            .unwrap_or_default(),
    ];
    for line in &input.lines {
        parts.extend([
            line.description.trim().to_owned(),
            line.quantity.trim().to_owned(),
            line.unit_price.trim().to_owned(),
            line.discount_kind.trim().to_owned(),
            line.discount_value.trim().to_owned(),
            line.tax_code_id.to_string(),
            line.account_id.map(|id| id.to_string()).unwrap_or_default(),
            line.classification.trim().to_owned(),
            line.recoverable.to_string(),
        ]);
    }
    request_fingerprint(&parts)
}

fn expense_fingerprint(input: &ExpenseInput) -> String {
    let mut parts = vec![
        input
            .organization_id
            .map(|id| id.to_string())
            .unwrap_or_default(),
        input
            .vertical_id
            .map(|id| id.to_string())
            .unwrap_or_default(),
        input.settlement.trim().to_owned(),
        input.expense_date.trim().to_owned(),
        input
            .cash_account_id
            .map(|id| id.to_string())
            .unwrap_or_default(),
        input.reference.trim().to_owned(),
        input.description.trim().to_owned(),
        input.supplier_document_number.trim().to_owned(),
        input
            .category_id
            .map(|id| id.to_string())
            .unwrap_or_default(),
        input
            .customer_organization_id
            .map(|id| id.to_string())
            .unwrap_or_default(),
        input.currency.code.trim().to_owned(),
        input.currency.accounting_rate.clone().unwrap_or_default(),
        input.currency.vat_rate.clone().unwrap_or_default(),
        input.currency.rate_date.clone().unwrap_or_default(),
        input.currency.settlement_rate.clone().unwrap_or_default(),
        input
            .currency
            .settlement_rate_date
            .clone()
            .unwrap_or_default(),
        input
            .currency
            .settlement_rate_source
            .clone()
            .unwrap_or_default(),
        input
            .currency
            .settlement_rate_note
            .clone()
            .unwrap_or_default(),
    ];
    for line in &input.lines {
        parts.extend([
            line.description.trim().to_owned(),
            line.quantity.trim().to_owned(),
            line.unit_price.trim().to_owned(),
            line.discount_kind.trim().to_owned(),
            line.discount_value.trim().to_owned(),
            line.tax_code_id.to_string(),
            line.account_id.map(|id| id.to_string()).unwrap_or_default(),
            line.classification.trim().to_owned(),
            line.recoverable.to_string(),
        ]);
    }
    request_fingerprint(&parts)
}

#[derive(Debug, Clone, Serialize)]
pub struct RecoveredOperation {
    pub recorded: bool,
    pub document_id: Option<Uuid>,
    pub vertical_id: Option<Uuid>,
    pub state: Option<String>,
    pub document_number: Option<String>,
    pub version: Option<i64>,
}

pub async fn recover_operation(
    pool: &PgPool,
    company_id: Uuid,
    action: &str,
    key: &str,
) -> Result<RecoveredOperation, LedgerError> {
    ledger::validate_key(key)?;
    let purchase = matches!(
        action,
        "create_bill"
            | "create_expense"
            | "post_bill"
            | "post_payment"
            | "allocate_payment"
            | "reverse_payment"
            | "post_expense"
            | "post_party_opening"
            | "allocate_opening"
    );
    let correction = matches!(
        action,
        "post_customer_correction"
            | "allocate_customer_credit"
            | "reverse_customer_correction"
            | "post_customer_refund"
            | "reverse_customer_refund"
            | "apply_customer_receipt"
            | "post_supplier_correction"
            | "allocate_supplier_credit"
            | "reverse_supplier_correction"
            | "post_supplier_refund"
            | "reverse_supplier_refund"
            | "apply_supplier_payment"
    );
    let sales = matches!(
        action,
        "create_quotation"
            | "create_invoice"
            | "issue_quotation"
            | "convert_quotation"
            | "issue_invoice"
            | "post_receipt"
            | "allocate_receipt"
            | "reverse_receipt"
    );
    if !purchase && !correction && !sales {
        return Err(LedgerError::NotFound);
    }
    let document_id = if purchase {
        sqlx::query_scalar::<_, Uuid>(
            "SELECT document_id FROM purchase_idempotency_keys WHERE company_id = $1 AND action = $2 AND idempotency_key = $3",
        )
        .bind(company_id)
        .bind(action)
        .bind(key)
        .fetch_optional(pool)
        .await
    } else if correction {
        sqlx::query_scalar::<_, Uuid>(
            "SELECT document_id FROM correction_idempotency_keys WHERE company_id = $1 AND action = $2 AND idempotency_key = $3",
        )
        .bind(company_id)
        .bind(action)
        .bind(key)
        .fetch_optional(pool)
        .await
    } else {
        sqlx::query_scalar::<_, Uuid>(
            "SELECT document_id FROM sales_idempotency_keys WHERE company_id = $1 AND action = $2 AND idempotency_key = $3",
        )
        .bind(company_id)
        .bind(action)
        .bind(key)
        .fetch_optional(pool)
        .await
    }
    .map_err(ledger::database)?;
    let Some(document_id) = document_id else {
        return Ok(RecoveredOperation {
            recorded: false,
            document_id: None,
            vertical_id: None,
            state: None,
            document_number: None,
            version: None,
        });
    };
    let (sql, kind_vertical) = recovery_lookup(action);
    let row = sqlx::query_as::<_, RecoveryRow>(sql)
        .bind(document_id)
        .bind(company_id)
        .fetch_optional(pool)
        .await
        .map_err(ledger::database)?
        .ok_or(LedgerError::NotFound)?;
    let _ = kind_vertical;
    Ok(RecoveredOperation {
        recorded: true,
        document_id: Some(document_id),
        vertical_id: row.vertical_id,
        state: Some(row.state),
        document_number: row.document_number,
        version: row.version,
    })
}

fn recovery_lookup(action: &str) -> (&'static str, &'static str) {
    match action {
        "create_bill" | "post_bill" => (
            "SELECT vertical_id, state, document_number, version FROM supplier_bills WHERE id = $1 AND company_id = $2",
            "bill",
        ),
        "create_expense" | "post_expense" => (
            "SELECT vertical_id, state, document_number, version FROM direct_expenses WHERE id = $1 AND company_id = $2",
            "expense",
        ),
        "post_payment" | "allocate_payment" | "reverse_payment" | "apply_supplier_payment" => (
            "SELECT vertical_id, state, document_number, NULL::bigint AS version FROM supplier_payments WHERE id = $1 AND company_id = $2",
            "payment",
        ),
        "post_party_opening" | "allocate_opening" => (
            "SELECT vertical_id, state, document_number, NULL::bigint AS version FROM party_openings WHERE id = $1 AND company_id = $2",
            "opening",
        ),
        "post_customer_correction" | "allocate_customer_credit" | "reverse_customer_correction" => {
            (
                "SELECT vertical_id, state, document_number, NULL::bigint AS version FROM customer_corrections WHERE id = $1 AND company_id = $2",
                "customer_correction",
            )
        }
        "post_supplier_correction" | "allocate_supplier_credit" | "reverse_supplier_correction" => {
            (
                "SELECT vertical_id, state, document_number, NULL::bigint AS version FROM supplier_corrections WHERE id = $1 AND company_id = $2",
                "supplier_correction",
            )
        }
        "post_customer_refund" | "reverse_customer_refund" => (
            "SELECT vertical_id, state, document_number, NULL::bigint AS version FROM customer_refunds WHERE id = $1 AND company_id = $2",
            "customer_refund",
        ),
        "post_supplier_refund" | "reverse_supplier_refund" => (
            "SELECT vertical_id, state, document_number, NULL::bigint AS version FROM supplier_refunds WHERE id = $1 AND company_id = $2",
            "supplier_refund",
        ),
        "apply_customer_receipt" | "post_receipt" | "allocate_receipt" | "reverse_receipt" => (
            "SELECT vertical_id, state, document_number, NULL::bigint AS version FROM customer_receipts WHERE id = $1 AND company_id = $2",
            "receipt",
        ),
        "create_invoice" | "issue_invoice" => (
            "SELECT vertical_id, state, document_number, version FROM sales_invoices WHERE id = $1 AND company_id = $2",
            "invoice",
        ),
        "create_quotation" | "issue_quotation" | "convert_quotation" => (
            "SELECT vertical_id, state, document_number, version FROM sales_quotations WHERE id = $1 AND company_id = $2",
            "quotation",
        ),
        _ => (
            "SELECT NULL::uuid, ''::text, NULL::text, NULL::bigint WHERE false",
            "unknown",
        ),
    }
}

#[derive(sqlx::FromRow)]
struct RecoveryRow {
    vertical_id: Option<Uuid>,
    state: String,
    document_number: Option<String>,
    version: Option<i64>,
}

async fn insert_bill(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    actor: Uuid,
    input: &BillInput,
) -> Result<Uuid, LedgerError> {
    require_supplier(&mut *tx, company_id, input.organization_id).await?;
    let supplier_document = supplier_invoice_reference(&input.supplier_document_number)?;
    let prepared = prepare_lines(
        tx,
        company_id,
        input.category_id,
        &input.lines,
        &input.currency,
        &input.bill_date,
        false,
    )
    .await?;
    let dates = bill_dates(input)?;
    require_expense_category(&mut *tx, company_id, input.category_id).await?;
    let id = sqlx::query_scalar::<_, Uuid>(
        "INSERT INTO supplier_bills (
            company_id, organization_id, contact_id, vertical_id, bill_date, supply_date, due_date,
            supplier_document_number, reference, description, subtotal, discount_total, tax_total,
            total, created_by, group_numbering, category_id
         ) VALUES (
            $1, $2, $3, $4, $5::date, $6::date, $7::date, $8, $9, $10,
            $11::numeric, $12::numeric, $13::numeric, $14::numeric, $15, $16, $17
         ) RETURNING id",
    )
    .bind(company_id)
    .bind(input.organization_id)
    .bind(input.contact_id)
    .bind(input.vertical_id)
    .bind(&dates.0)
    .bind(dates.1)
    .bind(&dates.2)
    .bind(&supplier_document)
    .bind(limited(&input.reference, 40)?)
    .bind(limited(&input.description, 200)?)
    .bind(format_money(prepared.1.subtotal))
    .bind(format_money(prepared.1.discount))
    .bind(format_money(prepared.1.tax))
    .bind(format_money(prepared.1.total))
    .bind(actor)
    .bind(input.group_numbering)
    .bind(input.category_id)
    .fetch_one(&mut **tx)
    .await
    .map_err(ledger::database)?;
    replace_bill_lines(tx, id, &prepared.0).await?;
    persist_purchase_currency(
        tx,
        company_id,
        "supplier_bill",
        id,
        &input.currency,
        &input.bill_date,
        &prepared.0,
    )
    .await?;
    Ok(id)
}

async fn persist_purchase_currency(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    kind: &str,
    document_id: Uuid,
    currency: &crate::currencies::CurrencyInput,
    document_date: &str,
    lines: &[Prepared],
) -> Result<(), LedgerError> {
    let locked = crate::fx::lock_input(currency, document_date)?;
    let settlement = crate::fx::settlement_quote(currency)?;
    let stored: Vec<_> = lines
        .iter()
        .filter_map(|line| line.foreign.clone())
        .collect();
    crate::fx::store(
        tx,
        company_id,
        kind,
        document_id,
        &locked,
        &stored,
        settlement.as_ref(),
    )
    .await
}

/// The account for an expense line the user left blank. One rule for every
/// entry path (screen, import, project cost): the expense category's account
/// when the category has one, otherwise the company's only running-cost
/// (operating expense) account. With several running-cost accounts and no
/// category account the user must choose; nothing is guessed.
async fn default_expense_account(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    category_id: Option<Uuid>,
    index: usize,
) -> Result<Uuid, LedgerError> {
    if let Some(category_id) = category_id {
        let mapped = sqlx::query_scalar::<_, Option<Uuid>>(
            "SELECT default_account_id FROM expense_categories
             WHERE id = $1 AND company_id = $2",
        )
        .bind(category_id)
        .bind(company_id)
        .fetch_optional(&mut **tx)
        .await
        .map_err(ledger::database)?
        .flatten();
        if let Some(account) = mapped {
            return Ok(account);
        }
    }
    let running = sqlx::query_scalar::<_, Uuid>(
        "SELECT id FROM accounting_accounts
         WHERE company_id = $1 AND active AND account_type = 'expense'
           AND reporting_category = 'operating_expense'
         ORDER BY code LIMIT 2",
    )
    .bind(company_id)
    .fetch_all(&mut **tx)
    .await
    .map_err(ledger::database)?;
    match running.as_slice() {
        [only] => Ok(*only),
        _ => Err(field_error(
            "purchase_account",
            "Choose the expense account, or give the expense category an account.",
            &format!("lines[{index}].account_id"),
        )),
    }
}

async fn prepare_lines(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    category_id: Option<Uuid>,
    lines: &[PurchaseLineInput],
    currency: &crate::currencies::CurrencyInput,
    document_date: &str,
    allow_zero_total: bool,
) -> Result<(Vec<Prepared>, sales_math::DocumentTotals), LedgerError> {
    if lines.is_empty() || lines.len() > 40 {
        return Err(LedgerError::Validation(
            "no_lines",
            "Add at least one line.",
        ));
    }
    let locked = crate::fx::lock_input(currency, document_date)?;
    let mut prepared = Vec::new();
    let mut amounts = Vec::new();
    for (index, line) in lines.iter().enumerate() {
        let field = |name: &str| format!("lines[{index}].{name}");
        if !matches!(
            line.classification.as_str(),
            "expense" | "inventory" | "asset"
        ) {
            return Err(field_error(
                "purchase_account",
                "Choose expense, inventory, or fixed asset.",
                &field("classification"),
            ));
        }
        let account_id = match line.account_id {
            Some(account) => account,
            None if line.classification == "expense" => {
                default_expense_account(tx, company_id, category_id, index).await?
            }
            None => {
                return Err(field_error(
                    "purchase_account",
                    "Choose the inventory or fixed asset account.",
                    &field("account_id"),
                ));
            }
        };
        ensure_purchase_account(tx, company_id, account_id, &line.classification, index).await?;
        let quantity = sales_math::parse_quantity(&line.quantity).map_err(|_| {
            field_error(
                "quantity_invalid",
                "Quantity must be greater than zero.",
                &field("quantity"),
            )
        })?;
        let foreign_document = locked.code != crate::currencies::ACCOUNTING_CURRENCY;
        let (unit_price, discount_value, foreign_line) = if foreign_document {
            let foreign_price =
                crate::currencies::parse_foreign(&line.unit_price, locked.minor_units)
                    .map_err(crate::fx::invalid)?;
            let discount_value = if line.discount_kind == "percent" {
                sales_math::parse_percent(&line.discount_value).map_err(|_| {
                    field_error(
                        "discount_invalid",
                        "Enter a discount from 0 to 100 percent.",
                        &field("discount_value"),
                    )
                })?
            } else {
                crate::currencies::parse_foreign(&line.discount_value, locked.minor_units)
                    .map_err(crate::fx::invalid)?
            };
            (foreign_price, discount_value, true)
        } else {
            let unit_price = money::parse_amount(&line.unit_price).map_err(|_| {
                field_error(
                    "amount_invalid",
                    "Enter the unit price.",
                    &field("unit_price"),
                )
            })?;
            let discount_value = if line.discount_kind == "percent" {
                sales_math::parse_percent(&line.discount_value).map_err(|_| {
                    field_error(
                        "discount_invalid",
                        "Enter a discount from 0 to 100 percent.",
                        &field("discount_value"),
                    )
                })?
            } else {
                money::parse_amount(&line.discount_value).map_err(|_| {
                    field_error(
                        "discount_invalid",
                        "Enter the discount amount.",
                        &field("discount_value"),
                    )
                })?
            };
            (unit_price, discount_value, false)
        };
        let tax = sqlx::query_as::<_, (String, String, Option<Uuid>)>(
            "SELECT treatment, rate::text, input_account_id
             FROM tax_codes WHERE id = $1 AND company_id = $2 AND active",
        )
        .bind(line.tax_code_id)
        .bind(company_id)
        .fetch_optional(&mut **tx)
        .await
        .map_err(ledger::database)?
        .ok_or_else(|| field_error("tax_code", "Choose a tax code.", &field("tax_code_id")))?;
        let recoverable = recoverable_for_tax(line.recoverable, &tax.0, &tax.1);
        if recoverable && tax.2.is_none() {
            return Err(field_error(
                "input_vat_required",
                "This tax code has no input VAT account.",
                &field("tax_code_id"),
            ));
        }
        let tax_rate = parse_money(&tax.1);
        let (stored_price, stored_discount, priced, foreign) = if foreign_line {
            let converted = crate::currencies::convert_line(
                quantity,
                unit_price,
                &line.discount_kind,
                discount_value,
                tax_rate,
                &locked,
            )
            .map_err(crate::fx::invalid)?;
            let foreign = crate::fx::StoredForeignLine {
                quantity,
                unit_price,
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
        } else {
            let priced = sales_math::price_line(
                quantity,
                unit_price,
                &line.discount_kind,
                discount_value,
                tax_rate,
            )
            .map_err(|_| {
                field_error(
                    "amount_invalid",
                    "Enter a valid price and discount.",
                    &field("unit_price"),
                )
            })?;
            (unit_price, discount_value, priced, None)
        };
        let description = required(&line.description, 200)
            .map_err(|_| field_error("description", "Enter a description.", "description"))?;
        amounts.push(priced.clone());
        prepared.push(Prepared {
            description,
            quantity,
            unit_price: stored_price,
            discount_kind: line.discount_kind.clone(),
            discount_value: stored_discount,
            tax_code_id: line.tax_code_id,
            account_id,
            classification: line.classification.clone(),
            recoverable,
            amounts: priced,
            foreign,
        });
    }
    let totals = if allow_zero_total {
        sales_math::sum_lines_allowing_zero(&amounts)
    } else {
        sales_math::sum_lines(&amounts)
    }
    .map_err(|code| match code {
        "document_total_limit" => LedgerError::Validation(
            "document_total_limit",
            "The document total cannot exceed 99999999999999999.999 BHD.",
        ),
        _ => LedgerError::Validation("no_lines", "Add at least one line with an amount."),
    })?;
    Ok((prepared, totals))
}

async fn replace_bill_lines(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    bill_id: Uuid,
    lines: &[Prepared],
) -> Result<(), LedgerError> {
    sqlx::query("DELETE FROM supplier_bill_lines WHERE bill_id = $1")
        .bind(bill_id)
        .execute(&mut **tx)
        .await
        .map_err(ledger::database)?;
    for (index, line) in lines.iter().enumerate() {
        sqlx::query(
            "INSERT INTO supplier_bill_lines (
                bill_id, line_number, description, quantity, unit_price, discount_kind,
                discount_value, tax_code_id, account_id, classification, recoverable,
                extended_amount, discount_amount, net_amount, tax_amount, line_total
             ) VALUES (
                $1, $2, $3, $4::numeric, $5::numeric, $6, $7::numeric, $8, $9, $10, $11,
                $12::numeric, $13::numeric, $14::numeric, $15::numeric, $16::numeric
             )",
        )
        .bind(bill_id)
        .bind((index + 1) as i32)
        .bind(&line.description)
        .bind(format_money(line.quantity))
        .bind(format_money(line.unit_price))
        .bind(&line.discount_kind)
        .bind(format_money(line.discount_value))
        .bind(line.tax_code_id)
        .bind(line.account_id)
        .bind(&line.classification)
        .bind(line.recoverable)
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

async fn replace_expense_lines(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    expense_id: Uuid,
    lines: &[Prepared],
) -> Result<(), LedgerError> {
    sqlx::query("DELETE FROM direct_expense_lines WHERE expense_id = $1")
        .bind(expense_id)
        .execute(&mut **tx)
        .await
        .map_err(ledger::database)?;
    for (index, line) in lines.iter().enumerate() {
        sqlx::query(
            "INSERT INTO direct_expense_lines (
                expense_id, line_number, description, quantity, unit_price, discount_kind,
                discount_value, tax_code_id, account_id, classification, recoverable,
                extended_amount, discount_amount, net_amount, tax_amount, line_total
             ) VALUES (
                $1, $2, $3, $4::numeric, $5::numeric, $6, $7::numeric, $8, $9, $10, $11,
                $12::numeric, $13::numeric, $14::numeric, $15::numeric, $16::numeric
             )",
        )
        .bind(expense_id)
        .bind((index + 1) as i32)
        .bind(&line.description)
        .bind(format_money(line.quantity))
        .bind(format_money(line.unit_price))
        .bind(&line.discount_kind)
        .bind(format_money(line.discount_value))
        .bind(line.tax_code_id)
        .bind(line.account_id)
        .bind(&line.classification)
        .bind(line.recoverable)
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

#[derive(sqlx::FromRow)]
struct ExpenseSummaryRow {
    id: Uuid,
    expense_date: String,
    document_number: Option<String>,
    state: String,
    settlement: String,
    payee_name: String,
    category_name: String,
    reference: String,
    total: String,
    outstanding: String,
    created_at: String,
}

#[derive(sqlx::FromRow)]
struct ExpenseRow {
    id: Uuid,
    vertical_id: Option<Uuid>,
    organization_id: Option<Uuid>,
    settlement: String,
    state: String,
    version: i64,
    expense_date: String,
    document_number: Option<String>,
    total: String,
    payee_name: String,
    journal_id: Option<Uuid>,
    category_id: Option<Uuid>,
    category_name: String,
    customer_organization_id: Option<Uuid>,
    customer_name: String,
    cash_account_id: Option<Uuid>,
    reference: String,
    description: String,
    supplier_document_number: String,
    subtotal: String,
    discount_total: String,
    tax_total: String,
    job_id: Option<Uuid>,
    activity_id: Option<Uuid>,
}

#[derive(sqlx::FromRow)]
struct BillRow {
    id: Uuid,
    vertical_id: Option<Uuid>,
    organization_id: Uuid,
    state: String,
    version: i64,
    bill_date: String,
    supply_date: Option<String>,
    due_date: String,
    supplier_document_number: String,
    document_number: Option<String>,
    reference: String,
    description: String,
    subtotal: String,
    discount_total: String,
    tax_total: String,
    total: String,
    supplier_name: String,
    journal_id: Option<Uuid>,
    journal_reference: Option<String>,
    group_numbering: bool,
    category_id: Option<Uuid>,
    category_name: String,
    job_id: Option<Uuid>,
    activity_id: Option<Uuid>,
}

async fn load_bill(
    conn: &mut sqlx::PgConnection,
    company_id: Uuid,
    bill_id: Uuid,
) -> Result<Bill, LedgerError> {
    let row = sqlx::query_as::<_, BillRow>(
        "SELECT id, vertical_id, organization_id, state, version, bill_date::text, supply_date::text,
                due_date::text, supplier_document_number, document_number, reference, description,
                subtotal::text, discount_total::text, tax_total::text, total::text,
                CASE WHEN supplier_name = '' THEN (
                    SELECT name FROM organizations WHERE id = supplier_bills.organization_id
                ) ELSE supplier_name END AS supplier_name,
                journal_id,
                (SELECT business_reference FROM journals WHERE journals.id = supplier_bills.journal_id)
                    AS journal_reference,
                group_numbering, category_id,
                COALESCE((SELECT name FROM expense_categories WHERE id = supplier_bills.category_id), '')
                    AS category_name,
                job_id, activity_id
         FROM supplier_bills WHERE id = $1 AND company_id = $2",
    )
    .bind(bill_id)
    .bind(company_id)
    .fetch_optional(&mut *conn)
    .await
    .map_err(ledger::database)?
    .ok_or(LedgerError::NotFound)?;
    let outstanding = sqlx::query_scalar::<_, String>(
        "SELECT CASE WHEN $2 = 'posted' THEN bill_open_as_of($1, 'infinity'::date) ELSE 0 END::text",
    )
    .bind(bill_id)
    .bind(&row.state)
    .fetch_one(&mut *conn)
    .await
    .map_err(ledger::database)?;
    let lines = load_bill_lines(conn, bill_id).await?;
    let mut bill = Bill {
        id: row.id,
        vertical_id: row.vertical_id,
        organization_id: row.organization_id,
        state: row.state,
        version: row.version,
        bill_date: row.bill_date,
        supply_date: row.supply_date,
        due_date: row.due_date,
        supplier_document_number: row.supplier_document_number,
        document_number: row.document_number,
        reference: row.reference,
        description: row.description,
        subtotal: canonical(&row.subtotal)?,
        discount_total: canonical(&row.discount_total)?,
        tax_total: canonical(&row.tax_total)?,
        total: canonical(&row.total)?,
        outstanding: canonical(&outstanding)?,
        supplier_name: row.supplier_name,
        journal_id: row.journal_id,
        journal_reference: row.journal_reference,
        group_numbering: row.group_numbering,
        category_id: row.category_id,
        category_name: row.category_name,
        job_id: row.job_id,
        activity_id: row.activity_id,
        lines,
        currency: crate::currencies::CurrencyView::bhd(&canonical(&row.total)?),
    };
    apply_purchase_currency(
        &mut *conn,
        "supplier_bill",
        bill_id,
        &bill.total,
        &mut bill.currency,
        &mut bill.lines,
    )
    .await?;
    Ok(bill)
}

async fn remember_expense_payee(
    conn: &mut sqlx::PgConnection,
    company_id: Uuid,
    expense_id: Uuid,
) -> Result<(), LedgerError> {
    sqlx::query(
        "UPDATE direct_expenses
         SET payee_name = COALESCE(
             (
                 SELECT btrim(name) FROM organizations
                 WHERE id = direct_expenses.organization_id
                   AND company_id = direct_expenses.company_id
                   AND btrim(name) <> ''
             ),
             ''
         )
         WHERE id = $1 AND company_id = $2",
    )
    .bind(expense_id)
    .bind(company_id)
    .execute(&mut *conn)
    .await
    .map_err(ledger::database)?;
    Ok(())
}

async fn load_expense(
    conn: &mut sqlx::PgConnection,
    company_id: Uuid,
    expense_id: Uuid,
) -> Result<Expense, LedgerError> {
    let row = sqlx::query_as::<_, ExpenseRow>(
        "SELECT expenses.id, expenses.vertical_id, expenses.organization_id, expenses.settlement,
                expenses.state, expenses.version, expenses.expense_date::text,
                expenses.document_number, expenses.total::text, expenses.payee_name, expenses.journal_id,
                expenses.category_id, COALESCE(categories.name, '') AS category_name,
                expenses.customer_organization_id, COALESCE(customers.name, '') AS customer_name,
                expenses.cash_account_id, expenses.reference, expenses.description,
                expenses.supplier_document_number, expenses.subtotal::text, expenses.discount_total::text,
                expenses.tax_total::text, expenses.job_id, expenses.activity_id
         FROM direct_expenses AS expenses
         LEFT JOIN expense_categories AS categories ON categories.id = expenses.category_id
         LEFT JOIN organizations AS customers
           ON customers.id = expenses.customer_organization_id
          AND customers.company_id = expenses.company_id
         WHERE expenses.id = $1 AND expenses.company_id = $2",
    )
    .bind(expense_id)
    .bind(company_id)
    .fetch_optional(&mut *conn)
    .await
    .map_err(ledger::database)?
    .ok_or(LedgerError::NotFound)?;
    let outstanding = if row.settlement == "employee" && row.state == "posted" {
        sqlx::query_scalar::<_, String>(
            "SELECT ($2::numeric - COALESCE((
                SELECT SUM(amount) FROM supplier_payment_allocations
                WHERE expense_id = $1 AND release_date IS NULL
             ), 0))::text",
        )
        .bind(expense_id)
        .bind(&row.total)
        .fetch_one(&mut *conn)
        .await
        .map_err(ledger::database)?
    } else {
        "0".to_owned()
    };
    let lines = load_expense_lines(conn, expense_id).await?;
    let mut expense = Expense {
        id: row.id,
        vertical_id: row.vertical_id,
        organization_id: row.organization_id,
        settlement: row.settlement,
        state: row.state,
        version: row.version,
        expense_date: row.expense_date,
        document_number: row.document_number,
        total: canonical(&row.total)?,
        outstanding: canonical(&outstanding)?,
        payee_name: row.payee_name,
        journal_id: row.journal_id,
        category_id: row.category_id,
        category_name: row.category_name,
        customer_organization_id: row.customer_organization_id,
        customer_name: row.customer_name,
        cash_account_id: row.cash_account_id,
        reference: row.reference,
        description: row.description,
        supplier_document_number: row.supplier_document_number,
        subtotal: canonical(&row.subtotal)?,
        discount_total: canonical(&row.discount_total)?,
        tax_total: canonical(&row.tax_total)?,
        job_id: row.job_id,
        activity_id: row.activity_id,
        lines,
        currency: crate::currencies::CurrencyView::bhd(&canonical(&row.total)?),
    };
    apply_purchase_currency(
        &mut *conn,
        "direct_expense",
        expense_id,
        &expense.total,
        &mut expense.currency,
        &mut expense.lines,
    )
    .await?;
    Ok(expense)
}

async fn apply_purchase_currency(
    conn: &mut sqlx::PgConnection,
    kind: &str,
    document_id: Uuid,
    bhd_total: &str,
    currency: &mut crate::currencies::CurrencyView,
    lines: &mut [PurchaseLine],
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

async fn load_bill_lines(
    conn: &mut sqlx::PgConnection,
    parent_id: Uuid,
) -> Result<Vec<PurchaseLine>, LedgerError> {
    load_line_rows(
        conn,
        parent_id,
        "SELECT line_number, description, quantity::text, unit_price::text, discount_kind,
                discount_value::text, tax_code_id, account_id, classification, recoverable,
                net_amount::text, tax_amount::text, line_total::text
         FROM supplier_bill_lines WHERE bill_id = $1 ORDER BY line_number",
    )
    .await
}

async fn load_expense_lines(
    conn: &mut sqlx::PgConnection,
    parent_id: Uuid,
) -> Result<Vec<PurchaseLine>, LedgerError> {
    load_line_rows(
        conn,
        parent_id,
        "SELECT line_number, description, quantity::text, unit_price::text, discount_kind,
                discount_value::text, tax_code_id, account_id, classification, recoverable,
                net_amount::text, tax_amount::text, line_total::text
         FROM direct_expense_lines WHERE expense_id = $1 ORDER BY line_number",
    )
    .await
}

async fn load_line_rows(
    conn: &mut sqlx::PgConnection,
    parent_id: Uuid,
    sql: &'static str,
) -> Result<Vec<PurchaseLine>, LedgerError> {
    let rows = sqlx::query_as::<
        _,
        (
            i32,
            String,
            String,
            String,
            String,
            String,
            Uuid,
            Uuid,
            String,
            bool,
            String,
            String,
            String,
        ),
    >(sql)
    .bind(parent_id)
    .fetch_all(&mut *conn)
    .await
    .map_err(ledger::database)?;
    Ok(rows
        .into_iter()
        .map(|row| PurchaseLine {
            line_number: row.0,
            description: row.1,
            quantity: row.2,
            unit_price: canonical(&row.3).unwrap_or(row.3),
            discount_kind: row.4,
            discount_value: row.5,
            tax_code_id: row.6,
            account_id: row.7,
            classification: row.8,
            recoverable: row.9,
            net_amount: canonical(&row.10).unwrap_or_else(|_| row.10.clone()),
            tax_amount: canonical(&row.11).unwrap_or_else(|_| row.11.clone()),
            line_total: canonical(&row.12).unwrap_or_else(|_| row.12.clone()),
            foreign_unit_price: None,
            foreign_net: None,
            foreign_tax: None,
        })
        .collect())
}

async fn supplier_opening(
    pool: &PgPool,
    company_id: Uuid,
    organization_id: Uuid,
    from: &str,
    filter: &RowFilter,
) -> Result<Decimal, LedgerError> {
    let bills = scalar_sum(
        pool,
        "SELECT COALESCE(SUM(total), 0)::text FROM supplier_bills
         WHERE company_id = $1 AND organization_id = $2 AND state = 'posted' AND bill_date < $3::date
           AND ($4::uuid[] IS NULL OR vertical_id = ANY($4::uuid[]) OR ($5::boolean AND vertical_id IS NULL))",
        company_id,
        organization_id,
        from,
        filter,
    )
    .await?;
    let payments = scalar_sum(
        pool,
        "SELECT COALESCE(SUM(amount), 0)::text FROM supplier_payments
         WHERE company_id = $1 AND organization_id = $2 AND payment_date < $3::date
           AND (reversal_date IS NULL OR reversal_date >= $3::date)
           AND ($4::uuid[] IS NULL OR vertical_id = ANY($4::uuid[]) OR ($5::boolean AND vertical_id IS NULL))",
        company_id,
        organization_id,
        from,
        filter,
    )
    .await?;
    let openings = scalar_sum(
        pool,
        "SELECT COALESCE(SUM(amount), 0)::text FROM party_openings
         WHERE company_id = $1 AND organization_id = $2 AND kind = 'payable'
           AND document_date < $3::date AND (reversal_date IS NULL OR reversal_date >= $3::date)
           AND ($4::uuid[] IS NULL OR vertical_id = ANY($4::uuid[]) OR ($5::boolean AND vertical_id IS NULL))",
        company_id,
        organization_id,
        from,
        filter,
    )
    .await?;
    let employee = scalar_sum(
        pool,
        "SELECT COALESCE(SUM(total), 0)::text FROM direct_expenses
         WHERE company_id = $1 AND organization_id = $2 AND settlement = 'employee' AND state = 'posted'
           AND expense_date < $3::date
           AND ($4::uuid[] IS NULL OR vertical_id = ANY($4::uuid[]) OR ($5::boolean AND vertical_id IS NULL))",
        company_id,
        organization_id,
        from,
        filter,
    )
    .await?;
    let credits = scalar_sum(
        pool,
        "SELECT COALESCE(SUM(total), 0)::text FROM supplier_corrections
         WHERE company_id = $1 AND organization_id = $2 AND kind = 'credit'
           AND correction_date < $3::date AND (reversal_date IS NULL OR reversal_date >= $3::date)
           AND ($4::uuid[] IS NULL OR vertical_id = ANY($4::uuid[]) OR ($5::boolean AND vertical_id IS NULL))",
        company_id,
        organization_id,
        from,
        filter,
    )
    .await?;
    let charges = scalar_sum(
        pool,
        "SELECT COALESCE(SUM(total), 0)::text FROM supplier_corrections
         WHERE company_id = $1 AND organization_id = $2 AND kind = 'additional_charge'
           AND correction_date < $3::date AND (reversal_date IS NULL OR reversal_date >= $3::date)
           AND ($4::uuid[] IS NULL OR vertical_id = ANY($4::uuid[]) OR ($5::boolean AND vertical_id IS NULL))",
        company_id,
        organization_id,
        from,
        filter,
    )
    .await?;
    let refunds = scalar_sum(
        pool,
        "SELECT COALESCE(SUM(amount), 0)::text FROM supplier_refunds
         WHERE company_id = $1 AND organization_id = $2 AND refund_date < $3::date
           AND (reversal_date IS NULL OR reversal_date >= $3::date)
           AND ($4::uuid[] IS NULL OR vertical_id = ANY($4::uuid[]) OR ($5::boolean AND vertical_id IS NULL))",
        company_id,
        organization_id,
        from,
        filter,
    )
    .await?;
    Ok(bills + openings + employee + charges + refunds - payments - credits)
}

async fn push_supplier_lines(
    pool: &PgPool,
    company_id: Uuid,
    organization_id: Uuid,
    from: &str,
    to: &str,
    filter: &RowFilter,
    lines: &mut Vec<(String, String, String, Decimal, Decimal, String)>,
) -> Result<(), LedgerError> {
    let bills = sqlx::query_as::<_, (String, String, String)>(
        "SELECT bill_date::text, COALESCE(document_number, ''), total::text
         FROM supplier_bills
         WHERE company_id = $1 AND organization_id = $2 AND state = 'posted'
           AND bill_date BETWEEN $3::date AND $4::date
           AND ($5::uuid[] IS NULL OR vertical_id = ANY($5::uuid[]) OR ($6::boolean AND vertical_id IS NULL))",
    )
    .bind(company_id)
    .bind(organization_id)
    .bind(from)
    .bind(to)
    .bind(filter.ids.clone())
    .bind(filter.unassigned)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    for row in bills {
        lines.push((
            row.0,
            "bill".to_owned(),
            row.1,
            parse_money(&row.2),
            Decimal::ZERO,
            "Supplier bill".to_owned(),
        ));
    }
    let payments = sqlx::query_as::<_, (String, String, String)>(
        "SELECT payment_date::text, document_number, amount::text FROM supplier_payments
         WHERE company_id = $1 AND organization_id = $2 AND payment_date BETWEEN $3::date AND $4::date
           AND ($5::uuid[] IS NULL OR vertical_id = ANY($5::uuid[]) OR ($6::boolean AND vertical_id IS NULL))",
    )
    .bind(company_id)
    .bind(organization_id)
    .bind(from)
    .bind(to)
    .bind(filter.ids.clone())
    .bind(filter.unassigned)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    for row in payments {
        lines.push((
            row.0,
            "payment".to_owned(),
            row.1,
            Decimal::ZERO,
            parse_money(&row.2),
            "Supplier payment".to_owned(),
        ));
    }
    let reversals = sqlx::query_as::<_, (String, String, String)>(
        "SELECT reversal_date::text, document_number, amount::text FROM supplier_payments
         WHERE company_id = $1 AND organization_id = $2 AND reversal_date BETWEEN $3::date AND $4::date
           AND ($5::uuid[] IS NULL OR vertical_id = ANY($5::uuid[]) OR ($6::boolean AND vertical_id IS NULL))",
    )
    .bind(company_id)
    .bind(organization_id)
    .bind(from)
    .bind(to)
    .bind(filter.ids.clone())
    .bind(filter.unassigned)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    for row in reversals {
        lines.push((
            row.0,
            "payment_reversal".to_owned(),
            row.1,
            parse_money(&row.2),
            Decimal::ZERO,
            "Supplier payment reversed".to_owned(),
        ));
    }
    let openings = sqlx::query_as::<_, (String, String, String)>(
        "SELECT document_date::text, document_number, amount::text FROM party_openings
         WHERE company_id = $1 AND organization_id = $2 AND kind = 'payable'
           AND document_date BETWEEN $3::date AND $4::date
           AND ($5::uuid[] IS NULL OR vertical_id = ANY($5::uuid[]) OR ($6::boolean AND vertical_id IS NULL))",
    )
    .bind(company_id)
    .bind(organization_id)
    .bind(from)
    .bind(to)
    .bind(filter.ids.clone())
    .bind(filter.unassigned)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    for row in openings {
        lines.push((
            row.0,
            "opening".to_owned(),
            row.1,
            parse_money(&row.2),
            Decimal::ZERO,
            "Opening payable".to_owned(),
        ));
    }
    let opening_reversals = sqlx::query_as::<_, (String, String, String)>(
        "SELECT reversal_date::text, document_number, amount::text FROM party_openings
         WHERE company_id = $1 AND organization_id = $2 AND kind = 'payable'
           AND reversal_date BETWEEN $3::date AND $4::date
           AND ($5::uuid[] IS NULL OR vertical_id = ANY($5::uuid[]) OR ($6::boolean AND vertical_id IS NULL))",
    )
    .bind(company_id)
    .bind(organization_id)
    .bind(from)
    .bind(to)
    .bind(filter.ids.clone())
    .bind(filter.unassigned)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    for row in opening_reversals {
        lines.push((
            row.0,
            "opening_reversal".to_owned(),
            row.1,
            Decimal::ZERO,
            parse_money(&row.2),
            "Opening payable reversed".to_owned(),
        ));
    }
    let expenses = sqlx::query_as::<_, (String, String, String)>(
        "SELECT expense_date::text, COALESCE(document_number, ''), total::text FROM direct_expenses
         WHERE company_id = $1 AND organization_id = $2 AND settlement = 'employee' AND state = 'posted'
           AND expense_date BETWEEN $3::date AND $4::date
           AND ($5::uuid[] IS NULL OR vertical_id = ANY($5::uuid[]) OR ($6::boolean AND vertical_id IS NULL))",
    )
    .bind(company_id)
    .bind(organization_id)
    .bind(from)
    .bind(to)
    .bind(filter.ids.clone())
    .bind(filter.unassigned)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    for row in expenses {
        lines.push((
            row.0,
            "expense".to_owned(),
            row.1,
            parse_money(&row.2),
            Decimal::ZERO,
            "Employee expense".to_owned(),
        ));
    }
    let corrections = sqlx::query_as::<_, (String, String, String, String)>(
        "SELECT correction_date::text, document_number, total::text, kind FROM supplier_corrections
         WHERE company_id = $1 AND organization_id = $2
           AND correction_date BETWEEN $3::date AND $4::date
           AND ($5::uuid[] IS NULL OR vertical_id = ANY($5::uuid[]) OR ($6::boolean AND vertical_id IS NULL))",
    )
    .bind(company_id)
    .bind(organization_id)
    .bind(from)
    .bind(to)
    .bind(filter.ids.clone())
    .bind(filter.unassigned)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    for row in corrections {
        let credit_note = row.3 == "credit";
        lines.push((
            row.0,
            (if credit_note {
                "supplier_credit"
            } else {
                "supplier_charge"
            })
            .to_owned(),
            row.1,
            if credit_note {
                Decimal::ZERO
            } else {
                parse_money(&row.2)
            },
            if credit_note {
                parse_money(&row.2)
            } else {
                Decimal::ZERO
            },
            if credit_note {
                "Supplier credit".to_owned()
            } else {
                "Supplier additional charge".to_owned()
            },
        ));
    }
    let refunds = sqlx::query_as::<_, (String, String, String)>(
        "SELECT refund_date::text, document_number, amount::text FROM supplier_refunds
         WHERE company_id = $1 AND organization_id = $2
           AND refund_date BETWEEN $3::date AND $4::date
           AND ($5::uuid[] IS NULL OR vertical_id = ANY($5::uuid[]) OR ($6::boolean AND vertical_id IS NULL))",
    )
    .bind(company_id)
    .bind(organization_id)
    .bind(from)
    .bind(to)
    .bind(filter.ids.clone())
    .bind(filter.unassigned)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    for row in refunds {
        lines.push((
            row.0,
            "supplier_refund".to_owned(),
            row.1,
            parse_money(&row.2),
            Decimal::ZERO,
            "Supplier refund".to_owned(),
        ));
    }
    Ok(())
}

#[derive(Debug, Clone, Serialize)]
pub struct PayableAging {
    pub as_of: String,
    pub current: String,
    pub days_1_30: String,
    pub days_31_60: String,
    pub days_61_90: String,
    pub days_over_90: String,
    pub outstanding_total: String,
    pub unallocated_payments: String,
    pub rows: Vec<PayableAgingRow>,
    pub scope: Option<ReportScope>,
}

#[derive(Debug, Clone, Serialize)]
pub struct PayableAgingRow {
    pub organization_id: Uuid,
    pub supplier_name: String,
    pub document_id: Uuid,
    pub document_number: String,
    pub document_date: String,
    pub due_date: String,
    pub total: String,
    pub outstanding: String,
    pub bucket: String,
}

pub async fn payable_aging(
    pool: &PgPool,
    company_id: Uuid,
    organization_id: Option<Uuid>,
    as_of: &str,
    filter: &RowFilter,
) -> Result<PayableAging, LedgerError> {
    let as_of = ledger::parse_date(as_of)?;
    let bills = sqlx::query_as::<_, (Uuid, String, Uuid, String, String, String, String, String)>(
        "SELECT b.organization_id, CASE WHEN b.supplier_name = '' THEN o.name ELSE b.supplier_name END,
                b.id, COALESCE(b.document_number, ''), b.bill_date::text, b.due_date::text, b.total::text,
                bill_open_as_of(b.id, $2::date)::text
         FROM supplier_bills b
         INNER JOIN organizations o ON o.id = b.organization_id
         WHERE b.company_id = $1 AND ($3::uuid IS NULL OR b.organization_id = $3)
           AND b.state = 'posted' AND b.bill_date <= $2::date
           AND ($4::uuid[] IS NULL OR b.vertical_id = ANY($4::uuid[]) OR ($5::boolean AND b.vertical_id IS NULL))
         ORDER BY b.due_date, b.id",
    )
    .bind(company_id)
    .bind(&as_of)
    .bind(organization_id)
    .bind(filter.ids.clone())
    .bind(filter.unassigned)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    let mut rows = bills
        .into_iter()
        .filter_map(|row| aging_row(row, &as_of))
        .collect::<Vec<_>>();
    let openings = sqlx::query_as::<_, (Uuid, String, Uuid, String, String, String, String, String)>(
        "SELECT p.organization_id, o.name, p.id, p.document_number, p.document_date::text, p.due_date::text,
                p.amount::text,
                (p.amount - COALESCE((
                    SELECT SUM(a.amount) FROM supplier_payment_allocations a
                    WHERE a.opening_id = p.id AND a.allocation_date <= $2::date
                      AND (a.release_date IS NULL OR a.release_date > $2::date)
                ), 0))::text
         FROM party_openings p
         INNER JOIN organizations o ON o.id = p.organization_id
         WHERE p.company_id = $1 AND ($3::uuid IS NULL OR p.organization_id = $3)
           AND p.kind = 'payable' AND p.document_date <= $2::date
           AND (p.reversal_date IS NULL OR p.reversal_date > $2::date)
           AND ($4::uuid[] IS NULL OR p.vertical_id = ANY($4::uuid[]) OR ($5::boolean AND p.vertical_id IS NULL))
         ORDER BY p.due_date, p.id",
    )
    .bind(company_id)
    .bind(&as_of)
    .bind(organization_id)
    .bind(filter.ids.clone())
    .bind(filter.unassigned)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    rows.extend(
        openings
            .into_iter()
            .filter_map(|row| aging_row(row, &as_of)),
    );
    rows.sort_by(|left, right| {
        left.due_date
            .cmp(&right.due_date)
            .then(left.document_id.cmp(&right.document_id))
    });
    let mut buckets = [Decimal::ZERO; 5];
    for row in &rows {
        let amount = parse_money(&row.outstanding);
        let index = match row.bucket.as_str() {
            "current" => 0,
            "days_1_30" => 1,
            "days_31_60" => 2,
            "days_61_90" => 3,
            _ => 4,
        };
        buckets[index] += amount;
    }
    let total = buckets.iter().copied().sum::<Decimal>();
    let unallocated = sqlx::query_scalar::<_, String>(
        "SELECT COALESCE(SUM(p.amount - COALESCE((
                SELECT SUM(a.amount) FROM supplier_payment_allocations a
                WHERE a.payment_id = p.id AND a.allocation_date <= $2::date
                  AND (a.release_date IS NULL OR a.release_date > $2::date)
            ), 0) - COALESCE((
                SELECT SUM(a.amount) FROM supplier_refund_applications a
                JOIN supplier_refunds f ON f.id = a.refund_id
                WHERE a.payment_id = p.id AND f.refund_date <= $2::date
                  AND (f.reversal_date IS NULL OR f.reversal_date > $2::date)
                  AND (a.release_date IS NULL OR a.release_date > $2::date)
            ), 0)), 0)::text
         FROM supplier_payments p
         WHERE p.company_id = $1 AND ($3::uuid IS NULL OR p.organization_id = $3)
           AND p.liability_role = 'accounts_payable' AND p.payment_date <= $2::date
           AND (p.reversal_date IS NULL OR p.reversal_date > $2::date)
           AND ($4::uuid[] IS NULL OR p.vertical_id = ANY($4::uuid[]) OR ($5::boolean AND p.vertical_id IS NULL))",
    )
    .bind(company_id)
    .bind(&as_of)
    .bind(organization_id)
    .bind(filter.ids.clone())
    .bind(filter.unassigned)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    Ok(PayableAging {
        as_of,
        current: format_bhd(buckets[0]),
        days_1_30: format_bhd(buckets[1]),
        days_31_60: format_bhd(buckets[2]),
        days_61_90: format_bhd(buckets[3]),
        days_over_90: format_bhd(buckets[4]),
        outstanding_total: format_bhd(total),
        unallocated_payments: format_bhd(parse_money(&unallocated)),
        rows,
        scope: None,
    })
}

fn aging_row(
    row: (Uuid, String, Uuid, String, String, String, String, String),
    as_of: &str,
) -> Option<PayableAgingRow> {
    let amount = parse_money(&row.7);
    if amount <= Decimal::ZERO {
        return None;
    }
    Some(PayableAgingRow {
        organization_id: row.0,
        supplier_name: row.1,
        document_id: row.2,
        document_number: row.3,
        document_date: row.4,
        due_date: row.5.clone(),
        total: format_bhd(parse_money(&row.6)),
        outstanding: format_bhd(amount),
        bucket: age_bucket(as_of, &row.5).to_owned(),
    })
}

fn age_bucket(as_of: &str, due: &str) -> &'static str {
    let days = civil_days(as_of) - civil_days(due);
    if days <= 0 {
        "current"
    } else if days <= 30 {
        "days_1_30"
    } else if days <= 60 {
        "days_31_60"
    } else if days <= 90 {
        "days_61_90"
    } else {
        "days_over_90"
    }
}

fn civil_days(value: &str) -> i64 {
    let year: i32 = value
        .get(0..4)
        .and_then(|text| text.parse().ok())
        .unwrap_or(1970);
    let month: u32 = value
        .get(5..7)
        .and_then(|text| text.parse().ok())
        .unwrap_or(1);
    let day: u32 = value
        .get(8..10)
        .and_then(|text| text.parse().ok())
        .unwrap_or(1);
    let mut y = year;
    let mut m = month as i32;
    if m <= 2 {
        y -= 1;
        m += 12;
    }
    let era = y.div_euclid(400);
    let yoe = (y - era * 400) as u32;
    let doy = (153 * (m - 3) + 2) / 5 + day as i32 - 1;
    let doe = yoe as i32 * 365 + yoe as i32 / 4 - yoe as i32 / 100 + doy;
    era as i64 * 146097 + doe as i64 - 719468
}

async fn scalar_sum(
    pool: &PgPool,
    sql: &'static str,
    company_id: Uuid,
    organization_id: Uuid,
    date: &str,
    filter: &RowFilter,
) -> Result<Decimal, LedgerError> {
    let value = sqlx::query_scalar::<_, String>(sql)
        .bind(company_id)
        .bind(organization_id)
        .bind(date)
        .bind(filter.ids.clone())
        .bind(filter.unassigned)
        .fetch_one(pool)
        .await
        .map_err(ledger::database)?;
    Ok(parse_money(&value))
}

fn allocation_payload(allocations: &[AllocationInput]) -> Result<Value, LedgerError> {
    let mut rows = Vec::new();
    for allocation in allocations {
        let amount = money::parse_amount(&allocation.amount).map_err(|_| amount_error())?;
        rows.push(json!({
            "target_id": allocation.target_id,
            "amount": format_money(amount)
        }));
    }
    Ok(Value::Array(rows))
}

fn bill_dates(input: &BillInput) -> Result<(String, Option<String>, String), LedgerError> {
    let bill_date = ledger::parse_date(&input.bill_date)
        .map_err(|_| field_error("accounting_date", "Enter the bill date.", "bill_date"))?;
    let due_date = ledger::parse_date(&input.due_date)
        .map_err(|_| field_error("accounting_date", "Enter the due date.", "due_date"))?;
    if due_date < bill_date {
        return Err(field_error(
            "due_before_invoice",
            "The due date cannot be before the bill date.",
            "due_date",
        ));
    }
    let supply_date = match input.supply_date.as_deref() {
        Some(value) if !value.trim().is_empty() => {
            Some(ledger::parse_date(value).map_err(|_| {
                field_error("accounting_date", "Enter the supply date.", "supply_date")
            })?)
        }
        _ => None,
    };
    Ok((bill_date, supply_date, due_date))
}

async fn require_money_account(
    pool: &PgPool,
    company_id: Uuid,
    account_id: Uuid,
) -> Result<(), LedgerError> {
    if money_account_allowed(pool, company_id, account_id).await? {
        return Ok(());
    }
    Err(field_error(
        "cash_account",
        "Choose the bank or cash account the money leaves. Accounts receivable cannot be used.",
        "cash_account_id",
    ))
}

/// An active asset account of this company that holds money: cash
/// equivalent, a registered bank's ledger, or the mapped default cash or bank,
/// and never a receivable, payable, VAT, or transfer-clearing control.
pub(crate) async fn money_account_allowed(
    pool: &PgPool,
    company_id: Uuid,
    account_id: Uuid,
) -> Result<bool, LedgerError> {
    sqlx::query_scalar::<_, bool>(
        "SELECT EXISTS (
            SELECT 1
            FROM accounting_accounts AS account
            WHERE account.id = $1
              AND account.company_id = $2
              AND account.active
              AND account.account_type = 'asset'
              AND account.reporting_category = 'asset'
              AND (
                account.is_cash_equivalent
                OR EXISTS (
                    SELECT 1 FROM bank_accounts AS bank
                    WHERE bank.company_id = account.company_id
                      AND bank.ledger_account_id = account.id
                      AND bank.active
                )
                OR EXISTS (
                    SELECT 1 FROM control_accounts AS control
                    WHERE control.company_id = account.company_id
                      AND control.account_id = account.id
                      AND control.role IN ('default_cash', 'default_bank')
                )
              )
              AND NOT EXISTS (
                SELECT 1 FROM control_accounts AS blocked
                WHERE blocked.company_id = account.company_id
                  AND blocked.account_id = account.id
                  AND blocked.role IN (
                    'accounts_receivable', 'accounts_payable', 'vat_output',
                    'vat_input', 'transfer_clearing'
                  )
              )
         )",
    )
    .bind(account_id)
    .bind(company_id)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)
}

fn field_error(code: &'static str, message: &'static str, field: &str) -> LedgerError {
    LedgerError::Field {
        conflict: false,
        code,
        message,
        field: field.to_owned(),
    }
}

fn supplier_invoice_reference(value: &str) -> Result<String, LedgerError> {
    let text = value.trim();
    if text.is_empty() {
        return Err(field_error(
            "supplier_document_number",
            "Enter the supplier’s invoice reference.",
            "supplier_document_number",
        ));
    }
    if text.chars().count() > 40 {
        return Err(field_error(
            "supplier_document_number",
            "Shorten the supplier invoice reference.",
            "supplier_document_number",
        ));
    }
    Ok(text.to_owned())
}

async fn require_supplier(
    conn: &mut sqlx::PgConnection,
    company_id: Uuid,
    organization_id: Uuid,
) -> Result<(), LedgerError> {
    let supplier = sqlx::query_scalar::<_, bool>(
        "SELECT active AND is_supplier AND archived_at IS NULL FROM organizations WHERE id = $1 AND company_id = $2",
    )
    .bind(organization_id)
    .bind(company_id)
    .fetch_optional(&mut *conn)
    .await
    .map_err(ledger::database)?;
    if supplier == Some(true) {
        Ok(())
    } else {
        Err(field_error(
            "not_supplier",
            "Choose a supplier.",
            "organization_id",
        ))
    }
}

pub(crate) fn account_matches(
    classification: &str,
    account_type: &str,
    category: &str,
    cash: bool,
    control: bool,
) -> bool {
    if cash || control {
        return false;
    }
    match classification {
        "expense" => {
            account_type == "expense"
                && matches!(
                    category,
                    "cost_of_sales"
                        | "operating_expense"
                        | "other_expense"
                        | "finance_cost"
                        | "income_tax"
                )
        }
        "inventory" => account_type == "asset" && category == "inventory",
        "asset" => account_type == "asset" && category == "asset",
        _ => false,
    }
}

fn account_message(classification: &str) -> &'static str {
    match classification {
        "inventory" => "Choose an inventory account.",
        "asset" => "Choose an asset account.",
        _ => "Choose an expense account.",
    }
}

fn recoverable_for_tax(requested: bool, treatment: &str, rate: &str) -> bool {
    requested && treatment == "standard" && parse_money(rate) > Decimal::ZERO
}

async fn ensure_purchase_account(
    conn: &mut sqlx::PgConnection,
    company_id: Uuid,
    account_id: Uuid,
    classification: &str,
    index: usize,
) -> Result<(), LedgerError> {
    let row = sqlx::query_as::<_, (String, String, bool, bool, bool)>(
        "SELECT a.account_type, a.reporting_category, a.active, a.is_cash_equivalent,
                EXISTS (
                    SELECT 1 FROM control_accounts c
                    WHERE c.company_id = a.company_id
                      AND c.account_id = a.id
                      AND c.role IN (
                        'accounts_receivable', 'accounts_payable', 'opening_balance_equity',
                        'sales_revenue', 'vat_output', 'vat_input', 'default_cash',
                        'default_bank', 'employee_reimbursements'
                      )
                )
         FROM accounting_accounts a
         WHERE a.id = $1 AND a.company_id = $2",
    )
    .bind(account_id)
    .bind(company_id)
    .fetch_optional(&mut *conn)
    .await
    .map_err(ledger::database)?;
    let allowed = match row {
        Some((account_type, category, true, cash, control)) => {
            account_matches(classification, &account_type, &category, cash, control)
        }
        _ => false,
    };
    if allowed {
        Ok(())
    } else {
        Err(field_error(
            "purchase_account",
            account_message(classification),
            &format!("lines[{index}].account_id"),
        ))
    }
}

fn bill_post_error(error: LedgerError) -> LedgerError {
    match error {
        LedgerError::Validation("period_not_open", _) => field_error(
            "period_not_open",
            "That date is in a closed period.",
            "bill_date",
        ),
        LedgerError::Validation("payable_required", _) => field_error(
            "payable_required",
            "Accounts payable is not set up.",
            "payable",
        ),
        other => other,
    }
}

#[derive(Debug, Clone, Serialize)]
pub struct ExpenseCategory {
    pub id: Uuid,
    pub name: String,
    pub active: bool,
    pub default_account_id: Option<Uuid>,
    pub default_account_code: String,
    pub default_account_name: String,
    pub expense_count: i64,
    pub expense_total: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct ExpenseCategoryList {
    pub categories: Vec<ExpenseCategory>,
    pub uncategorised_count: i64,
    pub uncategorised_total: String,
}

pub async fn list_expense_categories(
    pool: &PgPool,
    company_id: Uuid,
) -> Result<ExpenseCategoryList, LedgerError> {
    let rows = sqlx::query_as::<
        _,
        (
            Uuid,
            String,
            bool,
            Option<Uuid>,
            String,
            String,
            i64,
            String,
        ),
    >(
        "SELECT categories.id, categories.name, categories.active, categories.default_account_id,
                COALESCE(accounts.code, ''), COALESCE(accounts.name, ''),
                COALESCE((
                    SELECT COUNT(*) FROM direct_expenses expenses
                    WHERE expenses.company_id = categories.company_id
                      AND expenses.category_id = categories.id
                      AND expenses.state <> 'cancelled'
                ), 0)::bigint,
                COALESCE((
                    SELECT SUM(total) FROM direct_expenses expenses
                    WHERE expenses.company_id = categories.company_id
                      AND expenses.category_id = categories.id
                      AND expenses.state <> 'cancelled'
                ), 0)::text
         FROM expense_categories AS categories
         LEFT JOIN accounting_accounts AS accounts ON accounts.id = categories.default_account_id
         WHERE categories.company_id = $1
         ORDER BY categories.active DESC, lower(categories.name)",
    )
    .bind(company_id)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    let uncategorised = sqlx::query_as::<_, (i64, String)>(
        "SELECT COUNT(*)::bigint, COALESCE(SUM(total), 0)::text
         FROM direct_expenses
         WHERE company_id = $1 AND category_id IS NULL AND state <> 'cancelled'",
    )
    .bind(company_id)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    Ok(ExpenseCategoryList {
        categories: rows
            .into_iter()
            .map(|row| ExpenseCategory {
                id: row.0,
                name: row.1,
                active: row.2,
                default_account_id: row.3,
                default_account_code: row.4,
                default_account_name: row.5,
                expense_count: row.6,
                expense_total: format_bhd(parse_money(&row.7)),
            })
            .collect(),
        uncategorised_count: uncategorised.0,
        uncategorised_total: format_bhd(parse_money(&uncategorised.1)),
    })
}

pub async fn create_expense_category(
    pool: &PgPool,
    company_id: Uuid,
    name: &str,
    default_account_id: Option<Uuid>,
) -> Result<ExpenseCategory, LedgerError> {
    let name = category_name(name)?;
    require_category_account(pool, company_id, default_account_id).await?;
    reject_duplicate_category(pool, company_id, &name, None).await?;
    let id = sqlx::query_scalar::<_, Uuid>(
        "INSERT INTO expense_categories (company_id, name, default_account_id)
         VALUES ($1, $2, $3)
         RETURNING id",
    )
    .bind(company_id)
    .bind(&name)
    .bind(default_account_id)
    .fetch_one(pool)
    .await
    .map_err(category_database)?;
    load_expense_category(pool, company_id, id).await
}

pub async fn update_expense_category(
    pool: &PgPool,
    company_id: Uuid,
    category_id: Uuid,
    name: &str,
    active: bool,
    default_account_id: Option<Option<Uuid>>,
) -> Result<ExpenseCategory, LedgerError> {
    let name = category_name(name)?;
    require_category_account(pool, company_id, default_account_id.flatten()).await?;
    reject_duplicate_category(pool, company_id, &name, Some(category_id)).await?;
    // A rename or archive that does not mention the account keeps it.
    let updated = sqlx::query_scalar::<_, Uuid>(
        "UPDATE expense_categories
         SET name = $3, active = $4,
             default_account_id = CASE WHEN $6 THEN $5 ELSE default_account_id END,
             updated_at = now()
         WHERE id = $2 AND company_id = $1
         RETURNING id",
    )
    .bind(company_id)
    .bind(category_id)
    .bind(&name)
    .bind(active)
    .bind(default_account_id.flatten())
    .bind(default_account_id.is_some())
    .fetch_optional(pool)
    .await
    .map_err(category_database)?
    .ok_or(LedgerError::NotFound)?;
    load_expense_category(pool, company_id, updated).await
}

/// The account a category's expenses post to, if it has one.
pub async fn expense_category_account(
    pool: &PgPool,
    company_id: Uuid,
    category_id: Uuid,
) -> Result<Option<Uuid>, LedgerError> {
    sqlx::query_scalar::<_, Option<Uuid>>(
        "SELECT default_account_id FROM expense_categories WHERE id = $1 AND company_id = $2",
    )
    .bind(category_id)
    .bind(company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?
    .ok_or(LedgerError::NotFound)
}

async fn load_expense_category(
    pool: &PgPool,
    company_id: Uuid,
    category_id: Uuid,
) -> Result<ExpenseCategory, LedgerError> {
    let row = sqlx::query_as::<
        _,
        (
            Uuid,
            String,
            bool,
            Option<Uuid>,
            String,
            String,
            i64,
            String,
        ),
    >(
        "SELECT categories.id, categories.name, categories.active, categories.default_account_id,
                COALESCE(accounts.code, ''), COALESCE(accounts.name, ''),
                COALESCE((
                    SELECT COUNT(*) FROM direct_expenses expenses
                    WHERE expenses.category_id = categories.id
                      AND expenses.state <> 'cancelled'
                ), 0)::bigint,
                COALESCE((
                    SELECT SUM(total) FROM direct_expenses expenses
                    WHERE expenses.category_id = categories.id
                      AND expenses.state <> 'cancelled'
                ), 0)::text
         FROM expense_categories AS categories
         LEFT JOIN accounting_accounts AS accounts ON accounts.id = categories.default_account_id
         WHERE categories.id = $1 AND categories.company_id = $2",
    )
    .bind(category_id)
    .bind(company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?
    .ok_or(LedgerError::NotFound)?;
    Ok(ExpenseCategory {
        id: row.0,
        name: row.1,
        active: row.2,
        default_account_id: row.3,
        default_account_code: row.4,
        default_account_name: row.5,
        expense_count: row.6,
        expense_total: format_bhd(parse_money(&row.7)),
    })
}

fn category_name(value: &str) -> Result<String, LedgerError> {
    let name = value.split_whitespace().collect::<Vec<_>>().join(" ");
    if name.is_empty() || name.chars().count() > 80 {
        return Err(field_error(
            "category_name",
            "Enter a category name of 80 characters or fewer.",
            "name",
        ));
    }
    Ok(name)
}

async fn reject_duplicate_category(
    pool: &PgPool,
    company_id: Uuid,
    name: &str,
    except: Option<Uuid>,
) -> Result<(), LedgerError> {
    let taken = sqlx::query_scalar::<_, bool>(
        "SELECT EXISTS (
            SELECT 1 FROM expense_categories
            WHERE company_id = $1
              AND lower(regexp_replace(btrim(name), '\\s+', ' ', 'g')) = lower($2)
              AND ($3::uuid IS NULL OR id <> $3)
         )",
    )
    .bind(company_id)
    .bind(name)
    .bind(except)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    if taken {
        return Err(field_error(
            "category_name",
            "A category with this name already exists.",
            "name",
        ));
    }
    Ok(())
}

fn category_database(error: sqlx::Error) -> LedgerError {
    if let sqlx::Error::Database(database) = &error {
        if database.code().as_deref() == Some("23505") {
            return field_error(
                "category_name",
                "A category with this name already exists.",
                "name",
            );
        }
    }
    ledger::database(error)
}

async fn require_category_account(
    pool: &PgPool,
    company_id: Uuid,
    account_id: Option<Uuid>,
) -> Result<(), LedgerError> {
    let Some(account_id) = account_id else {
        return Ok(());
    };
    // Expenses in the category post to this account, so it must be an active
    // expense account. Cash, revenue or VAT accounts are refused.
    let found = sqlx::query_scalar::<_, bool>(
        "SELECT active AND account_type = 'expense'
         FROM accounting_accounts WHERE id = $1 AND company_id = $2",
    )
    .bind(account_id)
    .bind(company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?;
    match found {
        Some(true) => Ok(()),
        Some(false) => Err(field_error(
            "default_account",
            "Choose an active expense account for this category.",
            "default_account_id",
        )),
        None => Err(field_error(
            "default_account",
            "Choose an account that belongs to this company.",
            "default_account_id",
        )),
    }
}

async fn require_expense_category(
    conn: &mut sqlx::PgConnection,
    company_id: Uuid,
    category_id: Option<Uuid>,
) -> Result<(), LedgerError> {
    let Some(category_id) = category_id else {
        return Ok(());
    };
    let active = sqlx::query_scalar::<_, bool>(
        "SELECT active FROM expense_categories WHERE id = $1 AND company_id = $2",
    )
    .bind(category_id)
    .bind(company_id)
    .fetch_optional(&mut *conn)
    .await
    .map_err(ledger::database)?;
    match active {
        Some(true) => Ok(()),
        Some(false) => Err(field_error(
            "category",
            "This category is archived. Choose an active category.",
            "category_id",
        )),
        None => Err(field_error(
            "category",
            "Choose a category that belongs to this company.",
            "category_id",
        )),
    }
}

async fn require_expense_customer(
    conn: &mut sqlx::PgConnection,
    company_id: Uuid,
    organization_id: Option<Uuid>,
) -> Result<(), LedgerError> {
    let Some(organization_id) = organization_id else {
        return Ok(());
    };
    let customer = sqlx::query_scalar::<_, bool>(
        "SELECT is_customer FROM organizations WHERE id = $1 AND company_id = $2 AND active AND archived_at IS NULL",
    )
    .bind(organization_id)
    .bind(company_id)
    .fetch_optional(&mut *conn)
    .await
    .map_err(ledger::database)?;
    if customer != Some(true) {
        return Err(field_error(
            "customer",
            "Customer attribution is optional and is not the payee. Choose an active customer in this company.",
            "customer_organization_id",
        ));
    }
    Ok(())
}

fn limited(value: &str, max: usize) -> Result<String, LedgerError> {
    if value.chars().count() > max {
        return Err(LedgerError::Validation(
            "amount_invalid",
            "One of the text fields is too long.",
        ));
    }
    Ok(value.trim().to_owned())
}

fn required(value: &str, max: usize) -> Result<String, LedgerError> {
    let text = value.trim();
    if text.is_empty() || text.chars().count() > max {
        return Err(LedgerError::Validation(
            "description",
            "Enter a description.",
        ));
    }
    Ok(text.to_owned())
}

fn amount_error() -> LedgerError {
    LedgerError::Validation(
        "amount_invalid",
        "Enter a non-negative decimal amount such as 100.000.",
    )
}

fn canonical(value: &str) -> Result<String, LedgerError> {
    Ok(format_bhd(parse_money(value)))
}

fn parse_money(value: &str) -> Decimal {
    money::parse_amount(value.trim()).unwrap_or(Decimal::ZERO)
}

#[cfg(test)]
mod eligibility_tests {
    use super::{account_matches, category_name};

    #[test]
    fn classification_uses_type_and_category() {
        assert!(account_matches(
            "inventory",
            "asset",
            "inventory",
            false,
            false
        ));
        assert!(!account_matches(
            "inventory",
            "liability",
            "liability",
            false,
            false
        ));
        assert!(!account_matches(
            "inventory",
            "liability",
            "liability",
            false,
            true
        ));
        assert!(!account_matches("expense", "asset", "asset", false, false));
        assert!(account_matches(
            "expense",
            "expense",
            "operating_expense",
            false,
            false
        ));
        assert!(account_matches("asset", "asset", "asset", false, false));
        assert!(!account_matches("asset", "asset", "asset", true, false));
        assert!(!account_matches("asset", "asset", "asset", false, true));
        assert!(!account_matches(
            "expense", "income", "revenue", false, false
        ));
        assert!(!account_matches(
            "expense", "equity", "equity", false, false
        ));
        assert!(!account_matches(
            "inventory",
            "asset",
            "inventory",
            true,
            false
        ));
    }

    #[test]
    fn category_names_collapse_whitespace_without_merging_aliases() {
        assert_eq!(
            category_name("  EWA   Warehouse ").unwrap(),
            "EWA Warehouse"
        );
        assert_eq!(category_name("BIC").unwrap(), "BIC");
        assert_eq!(category_name("BIS").unwrap(), "BIS");
        assert_eq!(category_name("EDAMAH").unwrap(), "EDAMAH");
        assert_eq!(category_name("EDAMA").unwrap(), "EDAMA");
        assert!(category_name("   ").is_err());
    }
}
