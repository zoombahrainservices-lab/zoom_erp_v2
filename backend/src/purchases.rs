use rust_decimal::Decimal;
use serde::Serialize;
use serde_json::{Value, json};
use sqlx::PgPool;
use uuid::Uuid;

use crate::access::RowFilter;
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
    pub account_id: Uuid,
    pub classification: String,
    pub recoverable: bool,
}

#[derive(Debug, Clone)]
pub struct BillInput {
    pub vertical_id: Option<Uuid>,
    pub organization_id: Uuid,
    pub contact_id: Option<Uuid>,
    pub bill_date: String,
    pub supply_date: Option<String>,
    pub due_date: String,
    pub supplier_document_number: String,
    pub reference: String,
    pub description: String,
    pub lines: Vec<PurchaseLineInput>,
}

#[derive(Debug, Clone)]
pub struct ExpenseInput {
    pub vertical_id: Option<Uuid>,
    pub organization_id: Option<Uuid>,
    pub settlement: String,
    pub expense_date: String,
    pub cash_account_id: Option<Uuid>,
    pub reference: String,
    pub description: String,
    pub supplier_document_number: String,
    pub lines: Vec<PurchaseLineInput>,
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
}

#[derive(Debug, Clone, Serialize)]
pub struct Bill {
    pub id: Uuid,
    pub vertical_id: Option<Uuid>,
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
    pub lines: Vec<PurchaseLine>,
}

#[derive(Debug, Clone, Serialize)]
pub struct BillPage {
    pub bills: Vec<BillSummary>,
    pub total_count: i64,
    pub total_amount: String,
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
    pub lines: Vec<PurchaseLine>,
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
}

#[derive(Debug, Clone)]
pub struct AllocationInput {
    pub target_id: Uuid,
    pub amount: String,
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
}

pub async fn create_bill(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    input: BillInput,
) -> Result<Bill, LedgerError> {
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    let id = insert_bill(&mut tx, company_id, actor, &input).await?;
    let bill = load_bill(&mut tx, company_id, id).await?;
    tx.commit().await.map_err(ledger::database)?;
    Ok(bill)
}

pub async fn update_bill(
    pool: &PgPool,
    company_id: Uuid,
    bill_id: Uuid,
    version: i64,
    input: BillInput,
) -> Result<Bill, LedgerError> {
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    let prepared = prepare_lines(&mut tx, company_id, &input.lines).await?;
    let dates = bill_dates(&input)?;
    let updated = sqlx::query(
        "UPDATE supplier_bills
         SET organization_id = $4, contact_id = $5, vertical_id = $6, bill_date = $7::date,
             supply_date = $8::date, due_date = $9::date, supplier_document_number = $10,
             reference = $11, description = $12, subtotal = $13::numeric,
             discount_total = $14::numeric, tax_total = $15::numeric, total = $16::numeric,
             version = version + 1, updated_at = now()
         WHERE id = $1 AND company_id = $2 AND state = 'draft' AND version = $3",
    )
    .bind(bill_id)
    .bind(company_id)
    .bind(version)
    .bind(input.organization_id)
    .bind(input.contact_id)
    .bind(input.vertical_id)
    .bind(&dates.0)
    .bind(dates.1)
    .bind(&dates.2)
    .bind(limited(&input.supplier_document_number, 40)?)
    .bind(limited(&input.reference, 40)?)
    .bind(limited(&input.description, 200)?)
    .bind(format_money(prepared.1.subtotal))
    .bind(format_money(prepared.1.discount))
    .bind(format_money(prepared.1.tax))
    .bind(format_money(prepared.1.total))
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
    let bill = load_bill(&mut tx, company_id, bill_id).await?;
    tx.commit().await.map_err(ledger::database)?;
    Ok(bill)
}

pub async fn cancel_bill(
    pool: &PgPool,
    company_id: Uuid,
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
    let bill = load_bill(&mut tx, company_id, bill_id).await?;
    tx.commit().await.map_err(ledger::database)?;
    Ok(bill)
}

pub async fn post_bill(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    bill_id: Uuid,
    version: i64,
    key: &str,
) -> Result<Bill, LedgerError> {
    ledger::validate_key(key)?;
    sqlx::query_scalar::<_, Uuid>("SELECT bill_id FROM post_supplier_bill($1, $2, $3, $4, $5)")
        .bind(company_id)
        .bind(bill_id)
        .bind(actor)
        .bind(key)
        .bind(version)
        .fetch_one(pool)
        .await
        .map_err(ledger::database)?;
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
                CASE WHEN b.state = 'posted' THEN
                    (b.total - COALESCE((
                        SELECT SUM(amount) FROM supplier_payment_allocations
                        WHERE bill_id = b.id AND release_date IS NULL
                    ), 0))::text
                ELSE '0.000' END
         FROM supplier_bills b
         INNER JOIN organizations o ON o.id = b.organization_id
         WHERE b.company_id = $1
           AND ($2::uuid[] IS NULL OR b.vertical_id = ANY($2::uuid[]) OR ($3::boolean AND b.vertical_id IS NULL))
         ORDER BY b.created_at DESC, b.id DESC
         LIMIT 200",
    )
    .bind(company_id)
    .bind(filter.ids.clone())
    .bind(filter.unassigned)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    let mut total = Decimal::ZERO;
    let mut outstanding = Decimal::ZERO;
    let bills = rows
        .into_iter()
        .map(|row| {
            let amount = parse_money(&row.8);
            let open = parse_money(&row.9);
            total += amount;
            outstanding += open;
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
    let total_count = bills.len() as i64;
    Ok(BillPage {
        bills,
        total_count,
        total_amount: format_bhd(total),
        total_outstanding: format_bhd(outstanding),
    })
}

pub async fn bill(pool: &PgPool, company_id: Uuid, bill_id: Uuid) -> Result<Bill, LedgerError> {
    let mut conn = pool.acquire().await.map_err(ledger::database)?;
    load_bill(&mut conn, company_id, bill_id).await
}

pub async fn create_expense(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    input: ExpenseInput,
) -> Result<Expense, LedgerError> {
    if !matches!(input.settlement.as_str(), "paid" | "employee") {
        return Err(LedgerError::Validation(
            "payment_role",
            "An expense is paid immediately or owed to a person for reimbursement.",
        ));
    }
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    let prepared = prepare_lines(&mut tx, company_id, &input.lines).await?;
    let expense_date = ledger::parse_date(&input.expense_date)?;
    let id = sqlx::query_scalar::<_, Uuid>(
        "INSERT INTO direct_expenses (
            company_id, organization_id, vertical_id, settlement, expense_date, cash_account_id,
            reference, description, supplier_document_number, subtotal, discount_total, tax_total,
            total, created_by
         ) VALUES (
            $1, $2, $3, $4, $5::date, $6, $7, $8, $9, $10::numeric, $11::numeric, $12::numeric,
            $13::numeric, $14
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
    .fetch_one(&mut *tx)
    .await
    .map_err(ledger::database)?;
    replace_expense_lines(&mut tx, id, &prepared.0).await?;
    let expense = load_expense(&mut tx, company_id, id).await?;
    tx.commit().await.map_err(ledger::database)?;
    Ok(expense)
}

pub async fn post_expense(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    expense_id: Uuid,
    version: i64,
    key: &str,
) -> Result<Expense, LedgerError> {
    ledger::validate_key(key)?;
    sqlx::query_scalar::<_, Uuid>("SELECT expense_id FROM post_direct_expense($1, $2, $3, $4, $5)")
        .bind(company_id)
        .bind(expense_id)
        .bind(actor)
        .bind(key)
        .bind(version)
        .fetch_one(pool)
        .await
        .map_err(ledger::database)?;
    let mut conn = pool.acquire().await.map_err(ledger::database)?;
    load_expense(&mut conn, company_id, expense_id).await
}

pub async fn post_payment(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    key: &str,
    input: PaymentInput,
) -> Result<Payment, LedgerError> {
    ledger::validate_key(key)?;
    let payment_date = ledger::parse_date(&input.payment_date)?;
    let amount = money::parse_amount(&input.amount).map_err(|_| amount_error())?;
    let payload = allocation_payload(&input.allocations)?;
    let payment_id = sqlx::query_scalar::<_, Uuid>(
        "SELECT payment_id FROM post_supplier_payment_in_vertical($1, $2, $3, $4, $5::date, $6, $7::numeric, $8, $9, $10, $11::jsonb, $12)",
    )
    .bind(company_id)
    .bind(actor)
    .bind(key)
    .bind(input.organization_id)
    .bind(payment_date)
    .bind(input.cash_account_id)
    .bind(format_money(amount))
    .bind(limited(&input.reference, 80)?)
    .bind(limited(&input.description, 200)?)
    .bind(&input.liability_role)
    .bind(payload)
    .bind(input.vertical_id)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    payment(pool, company_id, payment_id).await
}

pub async fn allocate_payment(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    payment_id: Uuid,
    key: &str,
    allocation_date: &str,
    allocations: Vec<AllocationInput>,
) -> Result<Payment, LedgerError> {
    ledger::validate_key(key)?;
    let allocation_date = ledger::parse_date(allocation_date)?;
    let payload = allocation_payload(&allocations)?;
    sqlx::query_scalar::<_, Uuid>(
        "SELECT allocate_supplier_payment($1, $2, $3, $4, $5::date, $6::jsonb)",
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
    payment(pool, company_id, payment_id).await
}

pub async fn reverse_payment(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    payment_id: Uuid,
    key: &str,
    reversal_date: &str,
    reason: &str,
) -> Result<Payment, LedgerError> {
    ledger::validate_key(key)?;
    let reversal_date = ledger::parse_date(reversal_date)?;
    let reason = required(reason, 200)?;
    sqlx::query_scalar::<_, Uuid>(
        "SELECT payment_id FROM reverse_supplier_payment($1, $2, $3, $4, $5::date, $6)",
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
                (amount - COALESCE((
                    SELECT SUM(amount) FROM supplier_payment_allocations
                    WHERE payment_id = supplier_payments.id AND release_date IS NULL
                ), 0))::text,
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
    actor: Uuid,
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
         FROM post_party_opening_in_vertical($1, $2, $3, $4, $5, $6::date, $7::date, $8::numeric, $9, $10, $11)",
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

#[allow(clippy::too_many_arguments)]
pub async fn save_attachment(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    source_kind: &str,
    source_id: Uuid,
    file_name: &str,
    content_type: &str,
    content: &[u8],
) -> Result<Uuid, LedgerError> {
    if !matches!(
        source_kind,
        "supplier_bill" | "direct_expense" | "supplier_payment"
    ) {
        return Err(LedgerError::Validation(
            "attachment_kind",
            "Attach the file to a supplier bill, expense, or payment.",
        ));
    }
    if !matches!(
        content_type,
        "application/pdf" | "image/jpeg" | "image/png" | "image/webp"
    ) {
        return Err(LedgerError::Validation(
            "attachment_type",
            "Attachments must be PDF, JPEG, PNG, or WebP.",
        ));
    }
    if content.is_empty() || content.len() > 4_000_000 {
        return Err(LedgerError::Validation(
            "attachment_size",
            "An attachment must be between 1 byte and 4 MB.",
        ));
    }
    let _vertical = document_vertical(
        pool,
        company_id,
        match source_kind {
            "supplier_bill" => "bill",
            "direct_expense" => "expense",
            _ => "payment",
        },
        source_id,
    )
    .await?;
    sqlx::query_scalar(
        "INSERT INTO document_attachments (
            company_id, source_kind, source_id, file_name, content_type, byte_size, content, created_by
         ) VALUES ($1, $2, $3, $4, $5, $6, $7, $8)
         RETURNING id",
    )
    .bind(company_id)
    .bind(source_kind)
    .bind(source_id)
    .bind(required(file_name, 160)?)
    .bind(content_type)
    .bind(content.len() as i32)
    .bind(content)
    .bind(actor)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)
}

async fn insert_bill(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    actor: Uuid,
    input: &BillInput,
) -> Result<Uuid, LedgerError> {
    let prepared = prepare_lines(tx, company_id, &input.lines).await?;
    let dates = bill_dates(input)?;
    let id = sqlx::query_scalar::<_, Uuid>(
        "INSERT INTO supplier_bills (
            company_id, organization_id, contact_id, vertical_id, bill_date, supply_date, due_date,
            supplier_document_number, reference, description, subtotal, discount_total, tax_total,
            total, created_by
         ) VALUES (
            $1, $2, $3, $4, $5::date, $6::date, $7::date, $8, $9, $10,
            $11::numeric, $12::numeric, $13::numeric, $14::numeric, $15
         ) RETURNING id",
    )
    .bind(company_id)
    .bind(input.organization_id)
    .bind(input.contact_id)
    .bind(input.vertical_id)
    .bind(&dates.0)
    .bind(dates.1)
    .bind(&dates.2)
    .bind(limited(&input.supplier_document_number, 40)?)
    .bind(limited(&input.reference, 40)?)
    .bind(limited(&input.description, 200)?)
    .bind(format_money(prepared.1.subtotal))
    .bind(format_money(prepared.1.discount))
    .bind(format_money(prepared.1.tax))
    .bind(format_money(prepared.1.total))
    .bind(actor)
    .fetch_one(&mut **tx)
    .await
    .map_err(ledger::database)?;
    replace_bill_lines(tx, id, &prepared.0).await?;
    Ok(id)
}

async fn prepare_lines(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    lines: &[PurchaseLineInput],
) -> Result<(Vec<Prepared>, sales_math::DocumentTotals), LedgerError> {
    if lines.is_empty() || lines.len() > 40 {
        return Err(LedgerError::Validation(
            "no_lines",
            "Add at least one line.",
        ));
    }
    let mut prepared = Vec::new();
    let mut amounts = Vec::new();
    for line in lines {
        if !matches!(
            line.classification.as_str(),
            "expense" | "inventory" | "asset"
        ) {
            return Err(LedgerError::Validation(
                "purchase_account",
                "Classify each line as expense, inventory, or asset.",
            ));
        }
        let quantity = sales_math::parse_quantity(&line.quantity).map_err(|_| {
            LedgerError::Validation(
                "quantity_invalid",
                "Quantity must be greater than zero and use at most four decimal places.",
            )
        })?;
        let unit_price = money::parse_amount(&line.unit_price).map_err(|_| amount_error())?;
        let discount_value = if line.discount_kind == "percent" {
            sales_math::parse_percent(&line.discount_value).map_err(|_| {
                LedgerError::Validation(
                    "discount_invalid",
                    "The discount must be a percentage from 0 to 100 or an amount that does not exceed the line.",
                )
            })?
        } else {
            money::parse_amount(&line.discount_value).map_err(|_| {
                LedgerError::Validation(
                    "discount_invalid",
                    "The discount must be a percentage from 0 to 100 or an amount that does not exceed the line.",
                )
            })?
        };
        let tax_rate = sqlx::query_scalar::<_, String>(
            "SELECT rate::text FROM tax_codes WHERE id = $1 AND company_id = $2 AND active",
        )
        .bind(line.tax_code_id)
        .bind(company_id)
        .fetch_optional(&mut **tx)
        .await
        .map_err(ledger::database)?
        .ok_or(LedgerError::Validation(
            "tax_code",
            "Choose an active tax code. A missing code is not zero-rated.",
        ))?;
        let priced = sales_math::price_line(
            quantity,
            unit_price,
            &line.discount_kind,
            discount_value,
            parse_money(&tax_rate),
        )
        .map_err(|_| amount_error())?;
        amounts.push(priced.clone());
        prepared.push(Prepared {
            description: required(&line.description, 200)?,
            quantity,
            unit_price,
            discount_kind: line.discount_kind.clone(),
            discount_value,
            tax_code_id: line.tax_code_id,
            account_id: line.account_id,
            classification: line.classification.clone(),
            recoverable: line.recoverable,
            amounts: priced,
        });
    }
    let totals = sales_math::sum_lines(&amounts).map_err(|_| {
        LedgerError::Validation("no_lines", "Add at least one line with an amount.")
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
                journal_id
         FROM supplier_bills WHERE id = $1 AND company_id = $2",
    )
    .bind(bill_id)
    .bind(company_id)
    .fetch_optional(&mut *conn)
    .await
    .map_err(ledger::database)?
    .ok_or(LedgerError::NotFound)?;
    let outstanding = sqlx::query_scalar::<_, String>(
        "SELECT CASE WHEN $2 = 'posted' THEN (
            $3::numeric - COALESCE((
                SELECT SUM(amount) FROM supplier_payment_allocations
                WHERE bill_id = $1 AND release_date IS NULL
            ), 0)
         ) ELSE 0 END::text",
    )
    .bind(bill_id)
    .bind(&row.state)
    .bind(&row.total)
    .fetch_one(&mut *conn)
    .await
    .map_err(ledger::database)?;
    let lines = load_bill_lines(conn, bill_id).await?;
    Ok(Bill {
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
        lines,
    })
}

async fn load_expense(
    conn: &mut sqlx::PgConnection,
    company_id: Uuid,
    expense_id: Uuid,
) -> Result<Expense, LedgerError> {
    let row = sqlx::query_as::<
        _,
        (
            Uuid,
            Option<Uuid>,
            Option<Uuid>,
            String,
            String,
            i64,
            String,
            Option<String>,
            String,
            String,
            Option<Uuid>,
        ),
    >(
        "SELECT id, vertical_id, organization_id, settlement, state, version, expense_date::text,
                document_number, total::text, payee_name, journal_id
         FROM direct_expenses WHERE id = $1 AND company_id = $2",
    )
    .bind(expense_id)
    .bind(company_id)
    .fetch_optional(&mut *conn)
    .await
    .map_err(ledger::database)?
    .ok_or(LedgerError::NotFound)?;
    let outstanding = if row.3 == "employee" && row.4 == "posted" {
        sqlx::query_scalar::<_, String>(
            "SELECT ($2::numeric - COALESCE((
                SELECT SUM(amount) FROM supplier_payment_allocations
                WHERE expense_id = $1 AND release_date IS NULL
             ), 0))::text",
        )
        .bind(expense_id)
        .bind(&row.8)
        .fetch_one(&mut *conn)
        .await
        .map_err(ledger::database)?
    } else {
        "0".to_owned()
    };
    let lines = load_expense_lines(conn, expense_id).await?;
    Ok(Expense {
        id: row.0,
        vertical_id: row.1,
        organization_id: row.2,
        settlement: row.3,
        state: row.4,
        version: row.5,
        expense_date: row.6,
        document_number: row.7,
        total: canonical(&row.8)?,
        outstanding: canonical(&outstanding)?,
        payee_name: row.9,
        journal_id: row.10,
        lines,
    })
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
    Ok(bills + openings + employee - payments)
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
                (b.total - COALESCE((
                    SELECT SUM(a.amount) FROM supplier_payment_allocations a
                    WHERE a.bill_id = b.id AND a.allocation_date <= $2::date
                      AND (a.release_date IS NULL OR a.release_date > $2::date)
                ), 0))::text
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
    let bill_date = ledger::parse_date(&input.bill_date)?;
    let due_date = ledger::parse_date(&input.due_date)?;
    if due_date < bill_date {
        return Err(LedgerError::Validation(
            "due_before_invoice",
            "The due date cannot be before the bill date.",
        ));
    }
    let supply_date = match input.supply_date.as_deref() {
        Some(value) if !value.trim().is_empty() => Some(ledger::parse_date(value)?),
        _ => None,
    };
    Ok((bill_date, supply_date, due_date))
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
