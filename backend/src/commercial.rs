//! Proformas, sales orders, and delivery notes.
//!
//! Issuing or confirming these documents allocates a number and does not
//! insert a journal. Other income posts one cash journal through the existing
//! journal service. Asset-sale drafts only link an asset.

use rust_decimal::Decimal;
use serde::Deserialize;
use serde_json::{Value, json};
use sqlx::{PgPool, Postgres, Transaction};
use std::str::FromStr;
use uuid::Uuid;

use crate::ledger::{self, JournalDraft, JournalLineInput, LedgerError};
use crate::money::format_bhd;
use crate::sales_math::{self, DocumentTotals, LineAmounts};

#[derive(Debug, Deserialize)]
pub struct CommercialLine {
    pub description: String,
    pub quantity: String,
    pub unit_price: String,
    #[serde(default)]
    pub unit: String,
    #[serde(default)]
    pub discount_kind: String,
    #[serde(default)]
    pub discount_value: String,
    pub tax_code_id: Uuid,
    #[serde(default)]
    pub revenue_account_id: Option<Uuid>,
}

#[derive(Debug, Deserialize)]
pub struct CommercialBody {
    pub organization_id: Uuid,
    #[serde(default)]
    pub contact_id: Option<Uuid>,
    pub document_date: String,
    #[serde(default)]
    #[allow(dead_code)]
    pub secondary_date: Option<String>,
    #[serde(default)]
    pub reference: String,
    #[serde(default)]
    pub description: String,
    #[serde(default)]
    pub lines: Vec<CommercialLine>,
    #[serde(default)]
    pub vertical_id: Option<Uuid>,
    #[serde(default)]
    pub vertical_code: Option<String>,
    #[serde(default)]
    pub group_numbering: bool,
    #[serde(default)]
    pub revenue_account_id: Option<Uuid>,
    #[serde(default)]
    pub version: i64,
}

#[derive(Debug, Deserialize)]
pub struct DeliveryLineInput {
    #[serde(default)]
    pub order_line_id: Option<Uuid>,
    #[serde(default)]
    pub description: String,
    pub quantity: String,
}

#[derive(Debug, Deserialize)]
pub struct DeliveryBody {
    #[serde(default)]
    pub sales_order_id: Option<Uuid>,
    #[serde(default)]
    pub organization_id: Option<Uuid>,
    #[serde(default)]
    pub invoice_id: Option<Uuid>,
    pub document_date: String,
    #[serde(default)]
    pub reference: String,
    #[serde(default)]
    pub description: String,
    pub lines: Vec<DeliveryLineInput>,
    #[serde(default)]
    pub vertical_id: Option<Uuid>,
    #[serde(default)]
    pub vertical_code: Option<String>,
    #[serde(default)]
    pub group_numbering: bool,
    #[serde(default)]
    pub version: i64,
}

#[derive(Debug, Deserialize)]
pub struct ConvertBody {
    pub idempotency_key: String,
    #[serde(default)]
    pub invoice_date: String,
    #[serde(default)]
    pub due_date: String,
    #[serde(default)]
    pub revenue_account_id: Option<Uuid>,
}

#[derive(Debug, Deserialize)]
pub struct AssetSaleBody {
    pub asset_id: Uuid,
    #[serde(default)]
    pub organization_id: Option<Uuid>,
    pub sale_date: String,
    pub proposed_amount: String,
    #[serde(default)]
    pub notes: String,
}

#[derive(Debug, Deserialize)]
pub struct OtherIncomeBody {
    pub income_account_id: Uuid,
    pub cash_account_id: Uuid,
    #[serde(default)]
    pub organization_id: Option<Uuid>,
    #[serde(default)]
    pub invoice_id: Option<Uuid>,
    #[serde(default)]
    pub settles_invoice: bool,
    pub receipt_date: String,
    pub amount: String,
    pub description: String,
    pub idempotency_key: String,
    #[serde(default)]
    pub vertical_id: Option<Uuid>,
    #[serde(default)]
    pub vertical_code: Option<String>,
    #[serde(default)]
    pub group_numbering: bool,
}

#[derive(Debug, Deserialize)]
pub struct PhysicalBody {
    pub invoice_id: Uuid,
    pub correction_id: Uuid,
    pub lines: Vec<PhysicalLine>,
}

#[derive(Debug, Deserialize)]
pub struct PhysicalLine {
    pub line_number: i32,
    pub quantity: String,
}

struct Priced {
    description: String,
    quantity: Decimal,
    unit: String,
    unit_price: Decimal,
    discount_kind: String,
    discount_value: Decimal,
    tax_code_id: Uuid,
    revenue_account_id: Option<Uuid>,
    amounts: LineAmounts,
}

struct Header {
    id: Uuid,
    organization_id: Uuid,
    contact_id: Option<Uuid>,
    vertical_id: Option<Uuid>,
    group_numbering: bool,
    state: String,
    version: i64,
    document_date: String,
    reference: String,
    description: String,
    document_number: Option<String>,
    customer_name: String,
    total: String,
}

pub async fn disposal_status(pool: &PgPool) -> Result<Value, LedgerError> {
    let found: bool = sqlx::query_scalar(
        "SELECT EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'post_asset_disposal')",
    )
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    let mut blocked = vec![
        "Book value is not calculated from cost and depreciation.",
        "Depreciation journals are not calculated or posted.",
        "Retiring or disposing of an asset does not post to the ledger. Capitalization remains the purchase bill line.",
        "There is no disposal journal that removes cost and accumulated depreciation, records proceeds, and records a gain or loss.",
        "Disposal proceeds cannot be reconciled to the asset register because no disposal balance is calculated.",
    ];
    if found {
        blocked.push(
            "A post_asset_disposal function is present, but this screen still has no reconciliation of the proceeds to that balance. Posting stays off.",
        );
    } else {
        blocked.push("The database has no post_asset_disposal function.");
    }
    Ok(json!({
        "posting_available": false,
        "journal_id": null,
        "blocked": blocked
    }))
}

pub async fn list_proformas(
    pool: &PgPool,
    company_id: Uuid,
    ids: Option<Vec<Uuid>>,
    unassigned: bool,
) -> Result<Value, LedgerError> {
    let rows = sqlx::query_as::<_, (Uuid, String, Option<String>, String, String, String)>(
        "SELECT id, proforma_date::text, document_number, state, customer_name, total::text
         FROM sales_proformas
         WHERE company_id = $1
           AND ($2::uuid[] IS NULL OR vertical_id = ANY($2::uuid[]) OR ($3::boolean AND vertical_id IS NULL))
         ORDER BY proforma_date DESC, created_at DESC, id DESC
         LIMIT 200",
    )
    .bind(company_id)
    .bind(ids)
    .bind(unassigned)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    Ok(json!({
        "rows": rows.into_iter().map(|row| json!({
            "id": row.0, "document_date": row.1, "document_number": row.2,
            "state": row.3, "customer_name": row.4, "total": row.5,
            "posts_journal": false, "journal_id": null
        })).collect::<Vec<_>>(),
        "posts_journal": false
    }))
}

pub async fn get_proforma(pool: &PgPool, company_id: Uuid, id: Uuid) -> Result<Value, LedgerError> {
    load_priced(
        pool,
        company_id,
        "sales_proformas",
        "sales_proforma_lines",
        "proforma_id",
        "proforma_date",
        id,
    )
    .await
}

pub async fn save_proforma(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    session: &[u8],
    id: Option<Uuid>,
    body: CommercialBody,
) -> Result<Value, LedgerError> {
    save_priced(
        pool,
        company_id,
        actor,
        session,
        id,
        body,
        "sales_proformas",
        "sales_proforma_lines",
        "proforma_id",
        "proforma_date",
        "sales_proforma",
        "proforma_saved",
    )
    .await
}

pub async fn issue_proforma(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    session: &[u8],
    id: Uuid,
    version: i64,
) -> Result<Value, LedgerError> {
    issue_priced(
        pool,
        company_id,
        actor,
        session,
        id,
        version,
        "sales_proformas",
        "proforma_date",
        "proforma",
        "PFI",
        "sales_proforma",
        "proforma_issued",
    )
    .await?;
    get_proforma(pool, company_id, id).await
}

pub async fn convert_proforma(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    session: &[u8],
    id: Uuid,
    body: ConvertBody,
) -> Result<Value, LedgerError> {
    let linked: Option<Option<Uuid>> = sqlx::query_scalar(
        "SELECT converted_invoice_id FROM sales_proformas WHERE id = $1 AND company_id = $2",
    )
    .bind(id)
    .bind(company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?;
    let Some(linked) = linked else {
        return Err(LedgerError::NotFound);
    };
    if let Some(invoice_id) = linked {
        return Ok(json!({"invoice_id": invoice_id, "posts_journal": false, "already": true}));
    }
    let invoice_id = draft_from_priced(
        pool,
        company_id,
        actor,
        session,
        id,
        &body,
        "sales_proformas",
        "sales_proforma_lines",
        "proforma_id",
        "proforma_date",
        "issued",
    )
    .await?;
    sqlx::query(
        "UPDATE sales_proformas
         SET converted_invoice_id = $3, state = 'converted', version = version + 1, updated_at = now()
         WHERE id = $1 AND company_id = $2 AND converted_invoice_id IS NULL",
    )
    .bind(id)
    .bind(company_id)
    .bind(invoice_id)
    .execute(pool)
    .await
    .map_err(ledger::database)?;
    sqlx::query(
        "UPDATE sales_invoices SET source_proforma_id = $1
         WHERE id = $2 AND company_id = $3 AND state = 'draft' AND source_proforma_id IS NULL",
    )
    .bind(id)
    .bind(invoice_id)
    .bind(company_id)
    .execute(pool)
    .await
    .map_err(ledger::database)?;
    Ok(json!({"invoice_id": invoice_id, "posts_journal": false}))
}

pub async fn list_orders(
    pool: &PgPool,
    company_id: Uuid,
    ids: Option<Vec<Uuid>>,
    unassigned: bool,
) -> Result<Value, LedgerError> {
    let rows = sqlx::query_as::<_, (Uuid, String, Option<String>, String, String, String, Option<Uuid>)>(
        "SELECT id, order_date::text, document_number, state, customer_name, total::text, quotation_id
         FROM sales_orders
         WHERE company_id = $1
           AND ($2::uuid[] IS NULL OR vertical_id = ANY($2::uuid[]) OR ($3::boolean AND vertical_id IS NULL))
         ORDER BY order_date DESC, created_at DESC, id DESC
         LIMIT 200",
    )
    .bind(company_id)
    .bind(ids)
    .bind(unassigned)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    Ok(json!({
        "rows": rows.into_iter().map(|row| json!({
            "id": row.0, "document_date": row.1, "document_number": row.2, "state": row.3,
            "customer_name": row.4, "total": row.5, "quotation_id": row.6,
            "posts_journal": false, "journal_id": null
        })).collect::<Vec<_>>(),
        "posts_journal": false
    }))
}

pub async fn get_order(pool: &PgPool, company_id: Uuid, id: Uuid) -> Result<Value, LedgerError> {
    let mut document = load_priced(
        pool,
        company_id,
        "sales_orders",
        "sales_order_lines",
        "order_id",
        "order_date",
        id,
    )
    .await?;
    let lines = sqlx::query_as::<_, (Uuid, i32, String, String)>(
        "SELECT l.id, l.line_number,
                COALESCE((SELECT SUM(d.quantity) FROM sales_delivery_lines d
                          JOIN sales_delivery_notes n ON n.id = d.delivery_note_id
                          WHERE d.order_line_id = l.id AND n.state = 'issued'), 0)::text,
                COALESCE((SELECT SUM(il.quantity) FROM sales_invoice_lines il
                          JOIN sales_invoices i ON i.id = il.invoice_id
                          WHERE il.order_line_id = l.id AND i.state = 'issued'), 0)::text
         FROM sales_order_lines l WHERE l.order_id = $1 ORDER BY l.line_number",
    )
    .bind(id)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    if let Some(items) = document.get_mut("lines").and_then(Value::as_array_mut) {
        for (item, quantities) in items.iter_mut().zip(lines.iter()) {
            item["line_id"] = json!(quantities.0);
            item["delivered"] = json!(quantities.2);
            item["invoiced"] = json!(quantities.3);
            item["ordered"] = item.get("quantity").cloned().unwrap_or(json!("0"));
        }
    }
    let notes = sqlx::query_as::<_, (Uuid, Option<String>, String)>(
        "SELECT id, document_number, state FROM sales_delivery_notes
         WHERE company_id = $1 AND sales_order_id = $2 ORDER BY created_at",
    )
    .bind(company_id)
    .bind(id)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    let invoices = sqlx::query_as::<_, (Uuid, Option<String>, String)>(
        "SELECT id, document_number, state FROM sales_invoices
         WHERE company_id = $1 AND sales_order_id = $2 ORDER BY created_at",
    )
    .bind(company_id)
    .bind(id)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    document["delivery_notes"] = json!(
        notes
            .into_iter()
            .map(|row| json!({
                "id": row.0, "document_number": row.1, "state": row.2
            }))
            .collect::<Vec<_>>()
    );
    document["invoices"] = json!(
        invoices
            .into_iter()
            .map(|row| json!({
                "id": row.0, "document_number": row.1, "state": row.2
            }))
            .collect::<Vec<_>>()
    );
    Ok(document)
}

pub async fn save_order(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    session: &[u8],
    id: Option<Uuid>,
    body: CommercialBody,
) -> Result<Value, LedgerError> {
    save_priced(
        pool,
        company_id,
        actor,
        session,
        id,
        body,
        "sales_orders",
        "sales_order_lines",
        "order_id",
        "order_date",
        "sales_order",
        "sales_order_saved",
    )
    .await
}

pub async fn confirm_order(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    session: &[u8],
    id: Uuid,
    version: i64,
) -> Result<Value, LedgerError> {
    issue_priced(
        pool,
        company_id,
        actor,
        session,
        id,
        version,
        "sales_orders",
        "order_date",
        "sales_order",
        "SOR",
        "sales_order",
        "sales_order_confirmed",
    )
    .await?;
    get_order(pool, company_id, id).await
}

pub async fn order_from_quotation(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    session: &[u8],
    quotation_id: Uuid,
) -> Result<Value, LedgerError> {
    let existing: Option<Uuid> = sqlx::query_scalar(
        "SELECT id FROM sales_orders
         WHERE company_id = $1 AND quotation_id = $2 AND state <> 'cancelled'",
    )
    .bind(company_id)
    .bind(quotation_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?;
    if let Some(id) = existing {
        return get_order(pool, company_id, id).await;
    }
    let quote = sqlx::query_as::<_, (String, Option<Uuid>, Uuid, Option<Uuid>, Option<Uuid>, bool, String, String, String)>(
        "SELECT state, converted_invoice_id, organization_id, contact_id, vertical_id, group_numbering,
                quotation_date::text, reference, description
         FROM sales_quotations WHERE id = $1 AND company_id = $2",
    )
    .bind(quotation_id)
    .bind(company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?
    .ok_or(LedgerError::NotFound)?;
    if quote.0 != "accepted" {
        return Err(LedgerError::Validation(
            "quotation_not_accepted",
            "Accept the quotation before converting it to a sales order.",
        ));
    }
    if quote.1.is_some() {
        return Err(LedgerError::Validation(
            "quotation_converted",
            "This quotation already became an invoice. Create the sales order from the customer instead.",
        ));
    }
    let stored = sqlx::query_as::<_, (String, String, String, String, String, String, Uuid, Option<Uuid>, String)>(
        "SELECT description, quantity::text, unit, unit_price::text, discount_kind, discount_value::text,
                tax_code_id, NULL::uuid, ''::text
         FROM sales_quotation_lines WHERE quotation_id = $1 ORDER BY line_number",
    )
    .bind(quotation_id)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    if stored.is_empty() {
        return Err(LedgerError::Validation(
            "no_lines",
            "The quotation has no lines to copy.",
        ));
    }
    let body = CommercialBody {
        organization_id: quote.2,
        contact_id: quote.3,
        document_date: quote.6,
        secondary_date: None,
        reference: quote.7,
        description: quote.8,
        lines: stored
            .into_iter()
            .map(|line| CommercialLine {
                description: line.0,
                quantity: line.1,
                unit: line.2,
                unit_price: line.3,
                discount_kind: line.4,
                discount_value: line.5,
                tax_code_id: line.6,
                revenue_account_id: line.7,
            })
            .collect(),
        vertical_id: quote.4,
        vertical_code: None,
        group_numbering: quote.5,
        revenue_account_id: None,
        version: 0,
    };
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    let customer =
        customer_name(&mut tx, company_id, body.organization_id, body.contact_id).await?;
    let priced = price_lines(&mut tx, company_id, &body).await?;
    let id = Uuid::new_v4();
    insert_priced(
        &mut tx,
        "sales_orders",
        "sales_order_lines",
        "order_id",
        "order_date",
        company_id,
        actor,
        id,
        &body,
        &customer,
        &priced.0,
        &priced.1,
        Some(quotation_id),
    )
    .await?;
    crate::audit::record_document(
        &mut tx,
        "sales_order_saved",
        actor,
        company_id,
        ("sales_order", id),
        "sales order from quotation",
    )
    .await?;
    tx.commit().await.map_err(ledger::database)?;
    confirm_order(pool, company_id, actor, session, id, 1).await
}

pub async fn invoice_from_order(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    session: &[u8],
    id: Uuid,
    body: ConvertBody,
) -> Result<Value, LedgerError> {
    let state: Option<String> =
        sqlx::query_scalar("SELECT state FROM sales_orders WHERE id = $1 AND company_id = $2")
            .bind(id)
            .bind(company_id)
            .fetch_optional(pool)
            .await
            .map_err(ledger::database)?
            .ok_or(LedgerError::NotFound)?;
    if state.as_deref() != Some("confirmed") {
        return Err(LedgerError::Validation(
            "order_not_confirmed",
            "Confirm the sales order before creating an invoice.",
        ));
    }
    let invoice_id = draft_from_priced(
        pool,
        company_id,
        actor,
        session,
        id,
        &body,
        "sales_orders",
        "sales_order_lines",
        "order_id",
        "order_date",
        "confirmed",
    )
    .await?;
    sqlx::query(
        "UPDATE sales_invoices SET sales_order_id = $1
         WHERE id = $2 AND company_id = $3 AND state = 'draft' AND sales_order_id IS NULL",
    )
    .bind(id)
    .bind(invoice_id)
    .bind(company_id)
    .execute(pool)
    .await
    .map_err(ledger::database)?;
    stamp_order_lines(pool, invoice_id, id).await?;
    Ok(json!({"invoice_id": invoice_id, "posts_journal": false}))
}

pub async fn list_deliveries(
    pool: &PgPool,
    company_id: Uuid,
    ids: Option<Vec<Uuid>>,
    unassigned: bool,
) -> Result<Value, LedgerError> {
    let rows = sqlx::query_as::<_, (Uuid, String, Option<String>, String, String, Option<Uuid>, Option<Uuid>)>(
        "SELECT id, delivery_date::text, document_number, state, customer_name, sales_order_id, invoice_id
         FROM sales_delivery_notes
         WHERE company_id = $1
           AND ($2::uuid[] IS NULL OR vertical_id = ANY($2::uuid[]) OR ($3::boolean AND vertical_id IS NULL))
         ORDER BY delivery_date DESC, created_at DESC, id DESC
         LIMIT 200",
    )
    .bind(company_id)
    .bind(ids)
    .bind(unassigned)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    Ok(json!({
        "rows": rows.into_iter().map(|row| json!({
            "id": row.0, "document_date": row.1, "document_number": row.2, "state": row.3,
            "customer_name": row.4, "sales_order_id": row.5, "invoice_id": row.6,
            "posts_journal": false, "journal_id": null
        })).collect::<Vec<_>>(),
        "posts_journal": false,
        "inventory_note": inventory_note()
    }))
}

pub async fn get_delivery(pool: &PgPool, company_id: Uuid, id: Uuid) -> Result<Value, LedgerError> {
    let header = sqlx::query_as::<_, (Uuid, Uuid, Option<Uuid>, Option<Uuid>, Option<Uuid>, bool, String, i64, String, String, String, Option<String>, String)>(
        "SELECT id, organization_id, contact_id, sales_order_id, invoice_id, group_numbering, state, version,
                delivery_date::text, reference, description, document_number, customer_name
         FROM sales_delivery_notes WHERE id = $1 AND company_id = $2",
    )
    .bind(id)
    .bind(company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?
    .ok_or(LedgerError::NotFound)?;
    let lines = sqlx::query_as::<_, (i32, String, String, Option<Uuid>)>(
        "SELECT line_number, description, quantity::text, order_line_id
         FROM sales_delivery_lines WHERE delivery_note_id = $1 ORDER BY line_number",
    )
    .bind(id)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    Ok(json!({
        "id": header.0,
        "organization_id": header.1,
        "sales_order_id": header.3,
        "invoice_id": header.4,
        "group_numbering": header.5,
        "state": header.6,
        "version": header.7,
        "document_date": header.8,
        "reference": header.9,
        "description": header.10,
        "document_number": header.11,
        "customer_name": header.12,
        "lines": lines.into_iter().map(|line| json!({
            "line_number": line.0, "description": line.1, "quantity": line.2, "order_line_id": line.3
        })).collect::<Vec<_>>(),
        "posts_journal": false,
        "journal_id": null,
        "inventory_note": inventory_note()
    }))
}

pub async fn save_delivery(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    session: &[u8],
    id: Option<Uuid>,
    body: DeliveryBody,
) -> Result<Value, LedgerError> {
    let date = ledger::parse_date(&body.document_date)?;
    let reference = bounded(&body.reference, 40, "reference")?;
    let description = bounded(&body.description, 200, "description")?;
    let (organization_id, vertical_id, group_numbering) =
        if let Some(order_id) = body.sales_order_id {
            let order = sqlx::query_as::<_, (Uuid, Option<Uuid>, bool, String)>(
                "SELECT organization_id, vertical_id, group_numbering, state
             FROM sales_orders WHERE id = $1 AND company_id = $2",
            )
            .bind(order_id)
            .bind(company_id)
            .fetch_optional(pool)
            .await
            .map_err(ledger::database)?
            .ok_or(LedgerError::NotFound)?;
            if order.3 != "confirmed" && order.3 != "draft" {
                return Err(LedgerError::Validation(
                    "order_closed",
                    "Choose a draft or confirmed sales order.",
                ));
            }
            (order.0, order.1, order.2)
        } else {
            let (vertical_id, group_numbering) = crate::numbering::apply_company(
                pool,
                company_id,
                session,
                body.group_numbering,
                body.vertical_id,
                body.vertical_code.as_deref(),
            )
            .await?;
            let organization_id = body.organization_id.ok_or(LedgerError::Validation(
                "customer_required",
                "Choose the customer.",
            ))?;
            (organization_id, vertical_id, group_numbering)
        };
    let prepared = prepare_delivery_lines(&body.lines, body.sales_order_id.is_some())?;
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    let customer = customer_name(&mut tx, company_id, organization_id, None).await?;
    if let Some(order_id) = body.sales_order_id {
        check_delivery_quantities(&mut tx, order_id, id, &prepared).await?;
    }
    let document_id = match id {
        Some(existing) => {
            let updated = sqlx::query(
                "UPDATE sales_delivery_notes
                 SET organization_id = $3, sales_order_id = $4, invoice_id = $5, vertical_id = $6,
                     group_numbering = $7, delivery_date = $8::date, reference = $9, description = $10,
                     customer_name = $11, version = version + 1, updated_at = now()
                 WHERE id = $1 AND company_id = $2 AND state = 'draft' AND version = $12",
            )
            .bind(existing)
            .bind(company_id)
            .bind(organization_id)
            .bind(body.sales_order_id)
            .bind(body.invoice_id)
            .bind(vertical_id)
            .bind(group_numbering)
            .bind(&date)
            .bind(&reference)
            .bind(&description)
            .bind(&customer)
            .bind(body.version)
            .execute(&mut *tx)
            .await
            .map_err(ledger::database)?;
            if updated.rows_affected() == 0 {
                return Err(LedgerError::Conflict(
                    "stale_version",
                    "This delivery note changed or is no longer a draft. Reload it.",
                ));
            }
            sqlx::query("DELETE FROM sales_delivery_lines WHERE delivery_note_id = $1")
                .bind(existing)
                .execute(&mut *tx)
                .await
                .map_err(ledger::database)?;
            existing
        }
        None => {
            let new_id = Uuid::new_v4();
            sqlx::query(
                "INSERT INTO sales_delivery_notes (
                    id, company_id, organization_id, sales_order_id, invoice_id, vertical_id,
                    group_numbering, delivery_date, reference, description, customer_name, created_by
                 ) VALUES ($1,$2,$3,$4,$5,$6,$7,$8::date,$9,$10,$11,$12)",
            )
            .bind(new_id)
            .bind(company_id)
            .bind(organization_id)
            .bind(body.sales_order_id)
            .bind(body.invoice_id)
            .bind(vertical_id)
            .bind(group_numbering)
            .bind(&date)
            .bind(&reference)
            .bind(&description)
            .bind(&customer)
            .bind(actor)
            .execute(&mut *tx)
            .await
            .map_err(ledger::database)?;
            new_id
        }
    };
    insert_delivery_lines(&mut tx, document_id, &prepared).await?;
    crate::audit::record_document(
        &mut tx,
        "delivery_note_saved",
        actor,
        company_id,
        ("delivery_note", document_id),
        "delivery note saved",
    )
    .await?;
    tx.commit().await.map_err(ledger::database)?;
    get_delivery(pool, company_id, document_id).await
}

pub async fn issue_delivery(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    session: &[u8],
    id: Uuid,
    version: i64,
) -> Result<Value, LedgerError> {
    let row = sqlx::query_as::<_, (Option<Uuid>, Option<Uuid>, bool, String)>(
        "SELECT vertical_id, sales_order_id, group_numbering, delivery_date::text
         FROM sales_delivery_notes WHERE id = $1 AND company_id = $2",
    )
    .bind(id)
    .bind(company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?
    .ok_or(LedgerError::NotFound)?;
    crate::numbering::ensure_series_if_absent(pool, company_id, session, row.0, row.2, &["DLN"])
        .await?;
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    if let Some(order_id) = row.1 {
        let lines = sqlx::query_as::<_, (Option<Uuid>, String)>(
            "SELECT order_line_id, quantity::text FROM sales_delivery_lines WHERE delivery_note_id = $1",
        )
        .bind(id)
        .fetch_all(&mut *tx)
        .await
        .map_err(ledger::database)?;
        let mut prepared = Vec::with_capacity(lines.len());
        for line in lines {
            prepared.push(PreparedDelivery {
                order_line_id: line.0,
                description: String::new(),
                quantity: stored_decimal(&line.1)?,
            });
        }
        check_delivery_quantities(&mut tx, order_id, Some(id), &prepared).await?;
    }
    let number = allocate(
        &mut tx,
        company_id,
        "delivery_note",
        row.0,
        &row.3,
        row.2,
        id,
    )
    .await?;
    let updated = sqlx::query(
        "UPDATE sales_delivery_notes
         SET state = 'issued', document_number = $4, version = version + 1, updated_at = now()
         WHERE id = $1 AND company_id = $2 AND state = 'draft' AND version = $3",
    )
    .bind(id)
    .bind(company_id)
    .bind(version)
    .bind(&number)
    .execute(&mut *tx)
    .await
    .map_err(ledger::database)?;
    if updated.rows_affected() == 0 {
        return Err(LedgerError::Conflict(
            "stale_version",
            "This delivery note changed or is no longer a draft. Reload it.",
        ));
    }
    crate::audit::record_document(
        &mut tx,
        "delivery_note_issued",
        actor,
        company_id,
        ("delivery_note", id),
        "delivery note issued",
    )
    .await?;
    tx.commit().await.map_err(ledger::database)?;
    get_delivery(pool, company_id, id).await
}

pub async fn deliveries_for_invoice(
    pool: &PgPool,
    company_id: Uuid,
    invoice_id: Uuid,
) -> Result<Value, LedgerError> {
    let order_id: Option<Option<Uuid>> = sqlx::query_scalar(
        "SELECT sales_order_id FROM sales_invoices WHERE id = $1 AND company_id = $2",
    )
    .bind(invoice_id)
    .bind(company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?;
    let Some(order_id) = order_id else {
        return Err(LedgerError::NotFound);
    };
    let ids = sqlx::query_scalar::<_, Uuid>(
        "SELECT id FROM sales_delivery_notes
         WHERE company_id = $1 AND state <> 'cancelled'
           AND (invoice_id = $2 OR ($3::uuid IS NOT NULL AND sales_order_id = $3))
         ORDER BY delivery_date, id",
    )
    .bind(company_id)
    .bind(invoice_id)
    .bind(order_id)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    let mut notes = Vec::new();
    for id in ids {
        notes.push(get_delivery(pool, company_id, id).await?);
    }
    Ok(json!({
        "notes": notes,
        "posts_journal": false,
        "inventory_note": inventory_note()
    }))
}

pub async fn list_asset_sales(pool: &PgPool, company_id: Uuid) -> Result<Value, LedgerError> {
    let mut status = disposal_status(pool).await?;
    let rows = sqlx::query_as::<_, (Uuid, Uuid, String, String, String, Option<Uuid>, String)>(
        "SELECT s.id, s.asset_id, a.name, a.reference, s.sale_date::text, s.organization_id, s.proposed_amount::text
         FROM asset_sale_drafts s
         JOIN assets a ON a.id = s.asset_id AND a.company_id = s.company_id
         WHERE s.company_id = $1
         ORDER BY s.sale_date DESC, s.created_at DESC
         LIMIT 200",
    )
    .bind(company_id)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    status["rows"] = json!(
        rows.into_iter()
            .map(|row| json!({
                "id": row.0, "asset_id": row.1, "asset_name": row.2, "asset_reference": row.3,
                "document_date": row.4, "organization_id": row.5, "proposed_amount": row.6,
                "journal_id": null, "posting_available": false
            }))
            .collect::<Vec<_>>()
    );
    Ok(status)
}

pub async fn save_asset_sale(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    body: AssetSaleBody,
) -> Result<Value, LedgerError> {
    let date = ledger::parse_date(&body.sale_date)?;
    let notes = bounded(&body.notes, 200, "notes")?;
    let amount = money_amount(&body.proposed_amount, true)?;
    let asset_ok: bool = sqlx::query_scalar(
        "SELECT EXISTS (SELECT 1 FROM assets WHERE id = $1 AND company_id = $2)",
    )
    .bind(body.asset_id)
    .bind(company_id)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    if !asset_ok {
        return Err(LedgerError::Validation(
            "asset_required",
            "Choose an asset or vehicle in this company.",
        ));
    }
    if let Some(organization_id) = body.organization_id {
        let mut tx = pool.begin().await.map_err(ledger::database)?;
        customer_name(&mut tx, company_id, organization_id, None).await?;
        tx.commit().await.map_err(ledger::database)?;
    }
    let id = Uuid::new_v4();
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    sqlx::query(
        "INSERT INTO asset_sale_drafts
            (id, company_id, asset_id, organization_id, sale_date, proposed_amount, notes, created_by)
         VALUES ($1,$2,$3,$4,$5::date,$6::numeric,$7,$8)",
    )
    .bind(id)
    .bind(company_id)
    .bind(body.asset_id)
    .bind(body.organization_id)
    .bind(&date)
    .bind(amount.to_string())
    .bind(&notes)
    .bind(actor)
    .execute(&mut *tx)
    .await
    .map_err(ledger::database)?;
    crate::audit::record_document(
        &mut tx,
        "asset_sale_recorded",
        actor,
        company_id,
        ("asset_sale", id),
        "asset sale linked; no journal posted",
    )
    .await?;
    tx.commit().await.map_err(ledger::database)?;
    let mut status = disposal_status(pool).await?;
    status["id"] = json!(id);
    status["saved"] = json!(true);
    Ok(status)
}

pub async fn list_other_income(
    pool: &PgPool,
    company_id: Uuid,
    ids: Option<Vec<Uuid>>,
    unassigned: bool,
) -> Result<Value, LedgerError> {
    let rows = sqlx::query_as::<_, (Uuid, String, Option<String>, String, String, Option<Uuid>)>(
        "SELECT id, receipt_date::text, document_number, description, amount::text, journal_id
         FROM other_income_receipts
         WHERE company_id = $1 AND journal_id IS NOT NULL
           AND ($2::uuid[] IS NULL OR vertical_id = ANY($2::uuid[]) OR ($3::boolean AND vertical_id IS NULL))
         ORDER BY receipt_date DESC, created_at DESC
         LIMIT 200",
    )
    .bind(company_id)
    .bind(ids)
    .bind(unassigned)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    Ok(json!({
        "rows": rows.into_iter().map(|row| json!({
            "id": row.0, "document_date": row.1, "document_number": row.2,
            "description": row.3, "amount": row.4, "journal_id": row.5, "state": "posted"
        })).collect::<Vec<_>>()
    }))
}

pub async fn post_other_income(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    session: &[u8],
    body: OtherIncomeBody,
) -> Result<Value, LedgerError> {
    if body.settles_invoice || body.invoice_id.is_some() {
        return Err(LedgerError::Validation(
            "use_payments_received",
            "This money settles a customer invoice. Record it in Payments Received so the invoice is counted once.",
        ));
    }
    ledger::validate_key(&body.idempotency_key)?;
    let existing = sqlx::query_as::<_, (Uuid, Option<String>, Option<Uuid>)>(
        "SELECT id, document_number, journal_id FROM other_income_receipts
         WHERE company_id = $1 AND idempotency_key = $2 AND journal_id IS NOT NULL",
    )
    .bind(company_id)
    .bind(&body.idempotency_key)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?;
    if let Some(row) = existing {
        return Ok(
            json!({"id": row.0, "document_number": row.1, "journal_id": row.2, "already": true}),
        );
    }
    let date = ledger::parse_date(&body.receipt_date)?;
    let description = required_text(&body.description, 200, "description")?;
    let amount = money_amount(&body.amount, false)?;
    let (vertical_id, group_numbering) = crate::numbering::apply_company(
        pool,
        company_id,
        session,
        body.group_numbering,
        body.vertical_id,
        body.vertical_code.as_deref(),
    )
    .await?;
    ensure_income_account(pool, company_id, body.income_account_id).await?;
    ensure_cash_account(pool, company_id, body.cash_account_id).await?;
    if body.income_account_id == body.cash_account_id {
        return Err(LedgerError::Validation(
            "accounts_distinct",
            "Choose a cash or bank account and a different other-income account.",
        ));
    }
    crate::numbering::ensure_series_if_absent(
        pool,
        company_id,
        session,
        vertical_id,
        group_numbering,
        &["OIN"],
    )
    .await?;
    let formatted = format_bhd(amount);
    let draft = ledger::create_journal(
        pool,
        company_id,
        actor,
        &JournalDraft {
            vertical_id,
            group_numbering,
            accounting_date: Some(date.clone()),
            description: description.clone(),
            reference: None,
            lines: vec![
                JournalLineInput {
                    account_id: body.cash_account_id,
                    description: description.clone(),
                    debit: formatted.clone(),
                    credit: "0.000".to_owned(),
                },
                JournalLineInput {
                    account_id: body.income_account_id,
                    description: description.clone(),
                    debit: "0.000".to_owned(),
                    credit: formatted,
                },
            ],
        },
    )
    .await?;
    let receipt_id = Uuid::new_v4();
    let marked = sqlx::query(
        "UPDATE journals SET source_kind = 'other_income', source_id = $1
         WHERE id = $2 AND company_id = $3 AND state = 'draft'",
    )
    .bind(receipt_id)
    .bind(draft.id)
    .bind(company_id)
    .execute(pool)
    .await
    .map_err(ledger::database)?;
    if marked.rows_affected() != 1 {
        let _ = ledger::cancel_journal(pool, company_id, actor, draft.id, draft.version).await;
        return Err(LedgerError::Validation(
            "journal_not_ready",
            "The other-income journal could not be prepared. Nothing was posted.",
        ));
    }
    if let Err(error) = ledger::post_journal(
        pool,
        company_id,
        session,
        draft.id,
        draft.version,
        &body.idempotency_key,
    )
    .await
    {
        let _ = ledger::cancel_journal(pool, company_id, actor, draft.id, draft.version).await;
        return Err(error);
    }
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    let number = allocate(
        &mut tx,
        company_id,
        "other_income",
        vertical_id,
        &date,
        group_numbering,
        receipt_id,
    )
    .await?;
    sqlx::query(
        "INSERT INTO other_income_receipts (
            id, company_id, income_account_id, cash_account_id, organization_id, vertical_id,
            group_numbering, receipt_date, amount, description, document_number, journal_id,
            idempotency_key, created_by
         ) VALUES ($1,$2,$3,$4,$5,$6,$7,$8::date,$9::numeric,$10,$11,$12,$13,$14)",
    )
    .bind(receipt_id)
    .bind(company_id)
    .bind(body.income_account_id)
    .bind(body.cash_account_id)
    .bind(body.organization_id)
    .bind(vertical_id)
    .bind(group_numbering)
    .bind(&date)
    .bind(amount.to_string())
    .bind(&description)
    .bind(&number)
    .bind(draft.id)
    .bind(&body.idempotency_key)
    .bind(actor)
    .execute(&mut *tx)
    .await
    .map_err(ledger::database)?;
    crate::audit::record_document(
        &mut tx,
        "other_income_posted",
        actor,
        company_id,
        ("other_income", receipt_id),
        "other income posted once",
    )
    .await?;
    tx.commit().await.map_err(ledger::database)?;
    Ok(json!({
        "id": receipt_id,
        "document_number": number,
        "journal_id": draft.id,
        "amount": format_bhd(amount)
    }))
}

pub async fn save_physical_returns(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    body: PhysicalBody,
) -> Result<Value, LedgerError> {
    let linked: Option<bool> = sqlx::query_scalar(
        "SELECT source_id = $3 FROM customer_corrections WHERE id = $1 AND company_id = $2",
    )
    .bind(body.correction_id)
    .bind(company_id)
    .bind(body.invoice_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?;
    if linked != Some(true) {
        return Err(LedgerError::Validation(
            "correction_source",
            "The credit note does not belong to this invoice.",
        ));
    }
    let mut prepared = Vec::new();
    for line in &body.lines {
        let quantity = Decimal::from_str(line.quantity.trim()).map_err(|_| {
            LedgerError::Validation(
                "quantity_invalid",
                "Enter the physical return quantity as a number.",
            )
        })?;
        if quantity <= Decimal::ZERO || quantity.scale() > 4 {
            return Err(LedgerError::Validation(
                "quantity_invalid",
                "A physical return quantity must be greater than zero.",
            ));
        }
        let invoiced: Option<String> = sqlx::query_scalar(
            "SELECT quantity::text FROM sales_invoice_lines WHERE invoice_id = $1 AND line_number = $2",
        )
        .bind(body.invoice_id)
        .bind(line.line_number)
        .fetch_optional(pool)
        .await
        .map_err(ledger::database)?;
        let Some(invoiced) = invoiced else {
            return Err(LedgerError::Validation(
                "line_missing",
                "That invoice line was not found.",
            ));
        };
        if quantity > stored_decimal(&invoiced)? {
            return Err(LedgerError::Validation(
                "quantity_invalid",
                "The physical return cannot exceed the quantity on the invoice line.",
            ));
        }
        prepared.push((line.line_number, quantity));
    }
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    sqlx::query(
        "DELETE FROM customer_physical_returns WHERE correction_id = $1 AND company_id = $2",
    )
    .bind(body.correction_id)
    .bind(company_id)
    .execute(&mut *tx)
    .await
    .map_err(ledger::database)?;
    for (line_number, quantity) in &prepared {
        sqlx::query(
            "INSERT INTO customer_physical_returns
                (company_id, invoice_id, correction_id, line_number, quantity)
             VALUES ($1,$2,$3,$4,$5::numeric)",
        )
        .bind(company_id)
        .bind(body.invoice_id)
        .bind(body.correction_id)
        .bind(line_number)
        .bind(quantity.to_string())
        .execute(&mut *tx)
        .await
        .map_err(ledger::database)?;
    }
    crate::audit::record_document(
        &mut tx,
        "physical_return_saved",
        actor,
        company_id,
        ("physical_return", body.correction_id),
        "physical return quantities stored separately from the credit",
    )
    .await?;
    tx.commit().await.map_err(ledger::database)?;
    Ok(json!({
        "saved": prepared.len(),
        "posts_journal": false,
        "note": "Physical return quantities are stored separately. They do not change the credit or post a journal."
    }))
}

fn inventory_note() -> &'static str {
    "No stock-quantity service is available. An inventory account on a supplier bill does not create a quantity. This delivery note records what was handed to the customer. It does not reduce stock or post cost of sales."
}

struct PreparedDelivery {
    order_line_id: Option<Uuid>,
    description: String,
    quantity: Decimal,
}

fn prepare_delivery_lines(
    lines: &[DeliveryLineInput],
    from_order: bool,
) -> Result<Vec<PreparedDelivery>, LedgerError> {
    if lines.is_empty() || lines.len() > 40 {
        return Err(LedgerError::Validation(
            "no_lines",
            "Enter at least one delivered quantity.",
        ));
    }
    let mut prepared = Vec::new();
    for line in lines {
        let quantity = Decimal::from_str(line.quantity.trim()).map_err(|_| {
            LedgerError::Validation(
                "quantity_invalid",
                "Enter the delivered quantity as a number.",
            )
        })?;
        if quantity <= Decimal::ZERO || quantity.scale() > 4 {
            return Err(LedgerError::Validation(
                "quantity_invalid",
                "Delivered quantity must be greater than zero.",
            ));
        }
        if from_order && line.order_line_id.is_none() {
            return Err(LedgerError::Validation(
                "order_line_required",
                "Choose the sales-order line for each delivered quantity.",
            ));
        }
        let description = if from_order {
            line.description.trim().to_owned()
        } else {
            required_text(&line.description, 200, "description")?
        };
        prepared.push(PreparedDelivery {
            order_line_id: line.order_line_id,
            description,
            quantity,
        });
    }
    Ok(prepared)
}

async fn check_delivery_quantities(
    tx: &mut Transaction<'_, Postgres>,
    order_id: Uuid,
    except_note: Option<Uuid>,
    lines: &[PreparedDelivery],
) -> Result<(), LedgerError> {
    for line in lines {
        let Some(order_line_id) = line.order_line_id else {
            continue;
        };
        let ordered: Option<String> = sqlx::query_scalar(
            "SELECT quantity::text FROM sales_order_lines WHERE id = $1 AND order_id = $2 FOR UPDATE",
        )
        .bind(order_line_id)
        .bind(order_id)
        .fetch_optional(&mut **tx)
        .await
        .map_err(ledger::database)?;
        let Some(ordered) = ordered else {
            return Err(LedgerError::Validation(
                "order_line_required",
                "That line is not on the selected sales order.",
            ));
        };
        let already: String = sqlx::query_scalar(
            "SELECT COALESCE(SUM(d.quantity), 0)::text FROM sales_delivery_lines d
             JOIN sales_delivery_notes n ON n.id = d.delivery_note_id
             WHERE d.order_line_id = $1 AND n.state = 'issued' AND n.id IS DISTINCT FROM $2",
        )
        .bind(order_line_id)
        .bind(except_note)
        .fetch_one(&mut **tx)
        .await
        .map_err(ledger::database)?;
        if stored_decimal(&already)? + line.quantity > stored_decimal(&ordered)? {
            return Err(LedgerError::Validation(
                "quantity_invalid",
                "The delivered quantity is more than the quantity still open on the sales order.",
            ));
        }
    }
    Ok(())
}

async fn insert_delivery_lines(
    tx: &mut Transaction<'_, Postgres>,
    note_id: Uuid,
    lines: &[PreparedDelivery],
) -> Result<(), LedgerError> {
    for (index, line) in lines.iter().enumerate() {
        let description = if line.description.is_empty() {
            if let Some(order_line_id) = line.order_line_id {
                sqlx::query_scalar::<_, String>(
                    "SELECT description FROM sales_order_lines WHERE id = $1",
                )
                .bind(order_line_id)
                .fetch_one(&mut **tx)
                .await
                .map_err(ledger::database)?
            } else {
                return Err(LedgerError::Validation(
                    "description_required",
                    "Enter a description for the delivered line.",
                ));
            }
        } else {
            line.description.clone()
        };
        sqlx::query(
            "INSERT INTO sales_delivery_lines
                (delivery_note_id, order_line_id, line_number, description, quantity)
             VALUES ($1,$2,$3,$4,$5::numeric)",
        )
        .bind(note_id)
        .bind(line.order_line_id)
        .bind((index + 1) as i32)
        .bind(description)
        .bind(line.quantity.to_string())
        .execute(&mut **tx)
        .await
        .map_err(ledger::database)?;
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
async fn draft_from_priced(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    session: &[u8],
    source_id: Uuid,
    body: &ConvertBody,
    header_table: &str,
    line_table: &str,
    line_parent: &str,
    date_column: &str,
    required_state: &str,
) -> Result<Uuid, LedgerError> {
    ledger::validate_key(&body.idempotency_key)?;
    let header = load_header(pool, company_id, header_table, date_column, source_id).await?;
    if header.state != required_state {
        return Err(LedgerError::Validation(
            "document_not_ready",
            "Issue or confirm the document before creating a draft invoice.",
        ));
    }
    let lines = load_line_inputs(pool, line_table, line_parent, source_id).await?;
    let mut inputs = Vec::new();
    for mut line in lines {
        if line.revenue_account_id.is_none() {
            line.revenue_account_id = body.revenue_account_id;
        }
        if line.revenue_account_id.is_none() {
            return Err(LedgerError::Validation(
                "revenue_account_required",
                "Choose a revenue account before creating the draft invoice.",
            ));
        }
        inputs.push(crate::sales::LineInput {
            description: line.description,
            quantity: line.quantity,
            unit: line.unit,
            unit_price: line.unit_price,
            discount_kind: line.discount_kind,
            discount_value: line.discount_value,
            tax_code_id: line.tax_code_id,
            revenue_account_id: line.revenue_account_id,
        });
    }
    let invoice_date = if body.invoice_date.trim().is_empty() {
        header.document_date
    } else {
        ledger::parse_date(&body.invoice_date)?
    };
    let due_date = if body.due_date.trim().is_empty() {
        sqlx::query_scalar::<_, String>("SELECT ($1::date + 30)::text")
            .bind(&invoice_date)
            .fetch_one(pool)
            .await
            .map_err(ledger::database)?
    } else {
        ledger::parse_date(&body.due_date)?
    };
    let invoice = crate::sales::create_invoice(
        pool,
        company_id,
        actor,
        session,
        crate::sales::DocumentInput {
            vertical_id: header.vertical_id,
            group_numbering: header.group_numbering,
            vertical_code: None,
            organization_id: header.organization_id,
            contact_id: header.contact_id,
            document_date: invoice_date,
            secondary_date: Some(due_date),
            reference: header.reference,
            description: header.description,
            operation_reference: String::new(),
            lines: inputs,
            idempotency_key: Some(body.idempotency_key.clone()),
            bank_account_id: None,
            currency: crate::currencies::CurrencyInput::default(),
            link_job: false,
            job_id: None,
        },
    )
    .await?;
    Ok(invoice.id)
}

async fn stamp_order_lines(
    pool: &PgPool,
    invoice_id: Uuid,
    order_id: Uuid,
) -> Result<(), LedgerError> {
    let invoice_lines = sqlx::query_as::<_, (Uuid, i32)>(
        "SELECT id, line_number FROM sales_invoice_lines WHERE invoice_id = $1 ORDER BY line_number",
    )
    .bind(invoice_id)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    let order_lines = sqlx::query_as::<_, (Uuid, i32)>(
        "SELECT id, line_number FROM sales_order_lines WHERE order_id = $1 ORDER BY line_number",
    )
    .bind(order_id)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    if invoice_lines.len() != order_lines.len() {
        return Ok(());
    }
    for (invoice_line, order_line) in invoice_lines.iter().zip(order_lines.iter()) {
        sqlx::query(
            "UPDATE sales_invoice_lines SET order_line_id = $2 WHERE id = $1 AND invoice_id = $3",
        )
        .bind(invoice_line.0)
        .bind(order_line.0)
        .bind(invoice_id)
        .execute(pool)
        .await
        .map_err(ledger::database)?;
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
async fn save_priced(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    session: &[u8],
    id: Option<Uuid>,
    mut body: CommercialBody,
    header_table: &str,
    line_table: &str,
    line_parent: &str,
    date_column: &str,
    audit_kind: &'static str,
    audit_event: &'static str,
) -> Result<Value, LedgerError> {
    let header_table = ident(header_table)?;
    let line_table = ident(line_table)?;
    let line_parent = ident(line_parent)?;
    let date_column = ident(date_column)?;
    if let Some(revenue) = body.revenue_account_id {
        for line in &mut body.lines {
            if line.revenue_account_id.is_none() {
                line.revenue_account_id = Some(revenue);
            }
        }
    }
    let (vertical_id, group_numbering) = crate::numbering::apply_company(
        pool,
        company_id,
        session,
        body.group_numbering,
        body.vertical_id,
        body.vertical_code.as_deref(),
    )
    .await?;
    body.vertical_id = vertical_id;
    body.group_numbering = group_numbering;
    ledger::parse_date(&body.document_date)?;
    body.reference = bounded(&body.reference, 40, "reference")?;
    body.description = bounded(&body.description, 200, "description")?;
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    let customer =
        customer_name(&mut tx, company_id, body.organization_id, body.contact_id).await?;
    let priced = price_lines(&mut tx, company_id, &body).await?;
    let document_id = match id {
        Some(existing) => {
            let updated = update_priced_header(
                &mut tx,
                header_table,
                date_column,
                company_id,
                existing,
                &body,
                &customer,
                &priced.1,
            )
            .await?;
            if !updated {
                return Err(LedgerError::Conflict(
                    "stale_version",
                    "This document changed or is no longer a draft. Reload it.",
                ));
            }
            let sql = format!("DELETE FROM {line_table} WHERE {line_parent} = $1");
            sqlx::query(sqlx::AssertSqlSafe(sql))
                .bind(existing)
                .execute(&mut *tx)
                .await
                .map_err(ledger::database)?;
            existing
        }
        None => Uuid::new_v4(),
    };
    if id.is_none() {
        insert_priced(
            &mut tx,
            header_table,
            line_table,
            line_parent,
            date_column,
            company_id,
            actor,
            document_id,
            &body,
            &customer,
            &priced.0,
            &priced.1,
            None,
        )
        .await?;
    } else {
        insert_priced_lines(&mut tx, line_table, line_parent, document_id, &priced.0).await?;
    }
    crate::audit::record_document(
        &mut tx,
        audit_event,
        actor,
        company_id,
        (audit_kind, document_id),
        "commercial document saved",
    )
    .await?;
    tx.commit().await.map_err(ledger::database)?;
    load_priced(
        pool,
        company_id,
        header_table,
        line_table,
        line_parent,
        date_column,
        document_id,
    )
    .await
}

#[allow(clippy::too_many_arguments)]
async fn issue_priced(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    session: &[u8],
    id: Uuid,
    version: i64,
    header_table: &str,
    date_column: &str,
    kind: &str,
    series: &str,
    audit_kind: &'static str,
    audit_event: &'static str,
) -> Result<(), LedgerError> {
    let header_table = ident(header_table)?;
    let date_column = ident(date_column)?;
    let header = load_header(pool, company_id, header_table, date_column, id).await?;
    if header.state != "draft" {
        return Err(LedgerError::Validation(
            "document_locked",
            "Only a draft can be issued or confirmed.",
        ));
    }
    if header.version != version {
        return Err(LedgerError::Conflict(
            "stale_version",
            "This document changed. Reload it before issuing.",
        ));
    }
    crate::numbering::ensure_series_if_absent(
        pool,
        company_id,
        session,
        header.vertical_id,
        header.group_numbering,
        &[series],
    )
    .await?;
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    let number = allocate(
        &mut tx,
        company_id,
        kind,
        header.vertical_id,
        &header.document_date,
        header.group_numbering,
        id,
    )
    .await?;
    let state = if kind == "sales_order" {
        "confirmed"
    } else {
        "issued"
    };
    let sql = format!(
        "UPDATE {header_table}
         SET state = $4, document_number = $5, version = version + 1, updated_at = now()
         WHERE id = $1 AND company_id = $2 AND state = 'draft' AND version = $3"
    );
    let updated = sqlx::query(sqlx::AssertSqlSafe(sql))
        .bind(id)
        .bind(company_id)
        .bind(version)
        .bind(state)
        .bind(&number)
        .execute(&mut *tx)
        .await
        .map_err(ledger::database)?;
    if updated.rows_affected() == 0 {
        return Err(LedgerError::Conflict(
            "stale_version",
            "This document changed. Reload it before issuing.",
        ));
    }
    crate::audit::record_document(
        &mut tx,
        audit_event,
        actor,
        company_id,
        (audit_kind, id),
        "commercial document numbered",
    )
    .await?;
    tx.commit().await.map_err(ledger::database)?;
    Ok(())
}

#[allow(clippy::too_many_arguments)]
async fn load_priced(
    pool: &PgPool,
    company_id: Uuid,
    header_table: &str,
    line_table: &str,
    line_parent: &str,
    date_column: &str,
    id: Uuid,
) -> Result<Value, LedgerError> {
    let line_table = ident(line_table)?;
    let line_parent = ident(line_parent)?;
    let header = load_header(pool, company_id, header_table, date_column, id).await?;
    let sql = format!(
        "SELECT line_number, description, quantity::text, unit_price::text, unit, tax_code_id,
                revenue_account_id, line_total::text
         FROM {line_table} WHERE {line_parent} = $1 ORDER BY line_number"
    );
    let lines = sqlx::query_as::<
        _,
        (
            i32,
            String,
            String,
            String,
            String,
            Uuid,
            Option<Uuid>,
            String,
        ),
    >(sqlx::AssertSqlSafe(sql))
    .bind(id)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    let quotation_id = if header_table == "sales_orders" {
        let value: Option<Option<Uuid>> =
            sqlx::query_scalar("SELECT quotation_id FROM sales_orders WHERE id = $1")
                .bind(id)
                .fetch_optional(pool)
                .await
                .map_err(ledger::database)?;
        value.flatten()
    } else {
        None
    };
    Ok(json!({
        "id": header.id,
        "organization_id": header.organization_id,
        "contact_id": header.contact_id,
        "vertical_id": header.vertical_id,
        "group_numbering": header.group_numbering,
        "state": header.state,
        "version": header.version,
        "document_date": header.document_date,
        "reference": header.reference,
        "description": header.description,
        "document_number": header.document_number,
        "customer_name": header.customer_name,
        "total": header.total,
        "quotation_id": quotation_id,
        "posts_journal": false,
        "journal_id": null,
        "lines": lines.into_iter().map(|line| json!({
            "line_number": line.0,
            "description": line.1,
            "quantity": line.2,
            "unit_price": line.3,
            "unit": line.4,
            "tax_code_id": line.5,
            "revenue_account_id": line.6,
            "line_total": line.7,
            "ordered": line.2
        })).collect::<Vec<_>>()
    }))
}

async fn load_header(
    pool: &PgPool,
    company_id: Uuid,
    table: &str,
    date_column: &str,
    id: Uuid,
) -> Result<Header, LedgerError> {
    let table = ident(table)?;
    let date_column = ident(date_column)?;
    let sql = format!(
        "SELECT id, organization_id, contact_id, vertical_id, group_numbering, state, version,
                {date_column}::text, reference, description, document_number, customer_name, total::text
         FROM {table} WHERE id = $1 AND company_id = $2"
    );
    sqlx::query_as::<
        _,
        (
            Uuid,
            Uuid,
            Option<Uuid>,
            Option<Uuid>,
            bool,
            String,
            i64,
            String,
            String,
            String,
            Option<String>,
            String,
            String,
        ),
    >(sqlx::AssertSqlSafe(sql))
    .bind(id)
    .bind(company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?
    .map(|row| Header {
        id: row.0,
        organization_id: row.1,
        contact_id: row.2,
        vertical_id: row.3,
        group_numbering: row.4,
        state: row.5,
        version: row.6,
        document_date: row.7,
        reference: row.8,
        description: row.9,
        document_number: row.10,
        customer_name: row.11,
        total: row.12,
    })
    .ok_or(LedgerError::NotFound)
}

struct StoredLine {
    description: String,
    quantity: String,
    unit: String,
    unit_price: String,
    discount_kind: String,
    discount_value: String,
    tax_code_id: Uuid,
    revenue_account_id: Option<Uuid>,
}

async fn load_line_inputs(
    pool: &PgPool,
    table: &str,
    parent: &str,
    id: Uuid,
) -> Result<Vec<StoredLine>, LedgerError> {
    let table = ident(table)?;
    let parent = ident(parent)?;
    let sql = format!(
        "SELECT description, quantity::text, unit, unit_price::text, discount_kind, discount_value::text,
                tax_code_id, revenue_account_id
         FROM {table} WHERE {parent} = $1 ORDER BY line_number"
    );
    let rows = sqlx::query_as::<
        _,
        (
            String,
            String,
            String,
            String,
            String,
            String,
            Uuid,
            Option<Uuid>,
        ),
    >(sqlx::AssertSqlSafe(sql))
    .bind(id)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    Ok(rows
        .into_iter()
        .map(|row| StoredLine {
            description: row.0,
            quantity: row.1,
            unit: row.2,
            unit_price: row.3,
            discount_kind: row.4,
            discount_value: row.5,
            tax_code_id: row.6,
            revenue_account_id: row.7,
        })
        .collect())
}

async fn price_lines(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    body: &CommercialBody,
) -> Result<(Vec<Priced>, DocumentTotals), LedgerError> {
    if body.lines.is_empty() {
        return Err(LedgerError::Validation(
            "no_lines",
            "Add at least one line.",
        ));
    }
    let mut priced = Vec::new();
    for line in &body.lines {
        let description = required_text(&line.description, 200, "description")?;
        let quantity = Decimal::from_str(line.quantity.trim()).map_err(|_| {
            LedgerError::Validation("quantity_invalid", "Enter the quantity as a number.")
        })?;
        let unit_price = Decimal::from_str(line.unit_price.trim()).map_err(|_| {
            LedgerError::Validation("amount_invalid", "Enter the price as a number.")
        })?;
        let discount_kind = if line.discount_kind.trim().is_empty() {
            "amount".to_owned()
        } else {
            line.discount_kind.trim().to_owned()
        };
        let discount_value = if line.discount_value.trim().is_empty() {
            Decimal::ZERO
        } else {
            Decimal::from_str(line.discount_value.trim()).map_err(|_| {
                LedgerError::Validation("discount_invalid", "Enter the discount as a number.")
            })?
        };
        let unit = bounded(&line.unit, 24, "unit")?;
        if let Some(account_id) = line.revenue_account_id {
            ensure_revenue(&mut *tx, company_id, account_id).await?;
        }
        let rate: String = sqlx::query_scalar(
            "SELECT rate::text FROM tax_codes WHERE id = $1 AND company_id = $2 AND active",
        )
        .bind(line.tax_code_id)
        .bind(company_id)
        .fetch_optional(&mut **tx)
        .await
        .map_err(ledger::database)?
        .ok_or(LedgerError::Validation(
            "tax_code_required",
            "Choose an active tax code.",
        ))?;
        let tax_rate = Decimal::from_str(&rate).map_err(|_| {
            LedgerError::Validation("tax_code_required", "Choose an active tax code.")
        })?;
        let amounts = sales_math::price_line(
            quantity,
            unit_price,
            &discount_kind,
            discount_value,
            tax_rate,
        )
        .map_err(price_error)?;
        priced.push(Priced {
            description,
            quantity,
            unit,
            unit_price,
            discount_kind,
            discount_value,
            tax_code_id: line.tax_code_id,
            revenue_account_id: line.revenue_account_id,
            amounts,
        });
    }
    let totals = sales_math::sum_lines(
        &priced
            .iter()
            .map(|line| line.amounts.clone())
            .collect::<Vec<_>>(),
    )
    .map_err(price_error)?;
    Ok((priced, totals))
}

#[allow(clippy::too_many_arguments)]
async fn insert_priced(
    tx: &mut Transaction<'_, Postgres>,
    header_table: &str,
    line_table: &str,
    line_parent: &str,
    date_column: &str,
    company_id: Uuid,
    actor: Uuid,
    id: Uuid,
    body: &CommercialBody,
    customer: &str,
    lines: &[Priced],
    totals: &DocumentTotals,
    quotation_id: Option<Uuid>,
) -> Result<(), LedgerError> {
    let header_table = ident(header_table)?;
    let line_table = ident(line_table)?;
    let line_parent = ident(line_parent)?;
    let date_column = ident(date_column)?;
    if header_table == "sales_orders" {
        sqlx::query(
            "INSERT INTO sales_orders (
                id, company_id, organization_id, contact_id, vertical_id, group_numbering,
                order_date, reference, description, subtotal, discount_total, tax_total, total,
                customer_name, created_by, quotation_id
             ) VALUES ($1,$2,$3,$4,$5,$6,$7::date,$8,$9,$10::numeric,$11::numeric,$12::numeric,$13::numeric,$14,$15,$16)",
        )
        .bind(id)
        .bind(company_id)
        .bind(body.organization_id)
        .bind(body.contact_id)
        .bind(body.vertical_id)
        .bind(body.group_numbering)
        .bind(&body.document_date)
        .bind(&body.reference)
        .bind(&body.description)
        .bind(totals.subtotal.to_string())
        .bind(totals.discount.to_string())
        .bind(totals.tax.to_string())
        .bind(totals.total.to_string())
        .bind(customer)
        .bind(actor)
        .bind(quotation_id)
        .execute(&mut **tx)
        .await
        .map_err(ledger::database)?;
    } else {
        let sql = format!(
            "INSERT INTO {header_table} (
                id, company_id, organization_id, contact_id, vertical_id, group_numbering,
                {date_column}, reference, description, subtotal, discount_total, tax_total, total,
                customer_name, created_by
             ) VALUES ($1,$2,$3,$4,$5,$6,$7::date,$8,$9,$10::numeric,$11::numeric,$12::numeric,$13::numeric,$14,$15)"
        );
        sqlx::query(sqlx::AssertSqlSafe(sql))
            .bind(id)
            .bind(company_id)
            .bind(body.organization_id)
            .bind(body.contact_id)
            .bind(body.vertical_id)
            .bind(body.group_numbering)
            .bind(&body.document_date)
            .bind(&body.reference)
            .bind(&body.description)
            .bind(totals.subtotal.to_string())
            .bind(totals.discount.to_string())
            .bind(totals.tax.to_string())
            .bind(totals.total.to_string())
            .bind(customer)
            .bind(actor)
            .execute(&mut **tx)
            .await
            .map_err(ledger::database)?;
    }
    insert_priced_lines(tx, line_table, line_parent, id, lines).await
}

async fn insert_priced_lines(
    tx: &mut Transaction<'_, Postgres>,
    table: &str,
    parent: &str,
    id: Uuid,
    lines: &[Priced],
) -> Result<(), LedgerError> {
    let table = ident(table)?;
    let parent = ident(parent)?;
    for (index, line) in lines.iter().enumerate() {
        let sql = format!(
            "INSERT INTO {table} (
                {parent}, line_number, description, quantity, unit, unit_price, discount_kind,
                discount_value, tax_code_id, revenue_account_id, extended_amount, discount_amount,
                net_amount, tax_amount, line_total
             ) VALUES ($1,$2,$3,$4::numeric,$5,$6::numeric,$7,$8::numeric,$9,$10,$11::numeric,$12::numeric,$13::numeric,$14::numeric,$15::numeric)"
        );
        sqlx::query(sqlx::AssertSqlSafe(sql))
            .bind(id)
            .bind((index + 1) as i32)
            .bind(&line.description)
            .bind(line.quantity.to_string())
            .bind(&line.unit)
            .bind(line.unit_price.to_string())
            .bind(&line.discount_kind)
            .bind(line.discount_value.to_string())
            .bind(line.tax_code_id)
            .bind(line.revenue_account_id)
            .bind(line.amounts.extended.to_string())
            .bind(line.amounts.discount.to_string())
            .bind(line.amounts.net.to_string())
            .bind(line.amounts.tax.to_string())
            .bind(line.amounts.total.to_string())
            .execute(&mut **tx)
            .await
            .map_err(ledger::database)?;
    }
    Ok(())
}

async fn update_priced_header(
    tx: &mut Transaction<'_, Postgres>,
    table: &str,
    date_column: &str,
    company_id: Uuid,
    id: Uuid,
    body: &CommercialBody,
    customer: &str,
    totals: &DocumentTotals,
) -> Result<bool, LedgerError> {
    let table = ident(table)?;
    let date_column = ident(date_column)?;
    let sql = format!(
        "UPDATE {table}
         SET organization_id = $3, contact_id = $4, vertical_id = $5, group_numbering = $6,
             {date_column} = $7::date, reference = $8, description = $9, subtotal = $10::numeric,
             discount_total = $11::numeric, tax_total = $12::numeric, total = $13::numeric, customer_name = $14,
             version = version + 1, updated_at = now()
         WHERE id = $1 AND company_id = $2 AND state = 'draft' AND version = $15"
    );
    let updated = sqlx::query(sqlx::AssertSqlSafe(sql))
        .bind(id)
        .bind(company_id)
        .bind(body.organization_id)
        .bind(body.contact_id)
        .bind(body.vertical_id)
        .bind(body.group_numbering)
        .bind(&body.document_date)
        .bind(&body.reference)
        .bind(&body.description)
        .bind(totals.subtotal.to_string())
        .bind(totals.discount.to_string())
        .bind(totals.tax.to_string())
        .bind(totals.total.to_string())
        .bind(customer)
        .bind(body.version)
        .execute(&mut **tx)
        .await
        .map_err(ledger::database)?;
    Ok(updated.rows_affected() == 1)
}

async fn customer_name(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    organization_id: Uuid,
    contact_id: Option<Uuid>,
) -> Result<String, LedgerError> {
    let name: Option<String> = sqlx::query_scalar(
        "SELECT name FROM organizations
         WHERE id = $1 AND company_id = $2 AND is_customer AND active",
    )
    .bind(organization_id)
    .bind(company_id)
    .fetch_optional(&mut **tx)
    .await
    .map_err(ledger::database)?;
    let Some(name) = name else {
        return Err(LedgerError::Validation(
            "customer_required",
            "Choose an active customer in this company.",
        ));
    };
    if let Some(contact_id) = contact_id {
        let found: Option<Uuid> = sqlx::query_scalar(
            "SELECT id FROM organization_contacts WHERE id = $1 AND organization_id = $2",
        )
        .bind(contact_id)
        .bind(organization_id)
        .fetch_optional(&mut **tx)
        .await
        .map_err(ledger::database)?;
        if found.is_none() {
            return Err(LedgerError::Validation(
                "contact_mismatch",
                "Choose a contact for this customer.",
            ));
        }
    }
    Ok(name)
}

async fn ensure_revenue(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    account_id: Uuid,
) -> Result<(), LedgerError> {
    let kind: Option<String> = sqlx::query_scalar(
        "SELECT account_type FROM accounting_accounts
         WHERE id = $1 AND company_id = $2 AND active",
    )
    .bind(account_id)
    .bind(company_id)
    .fetch_optional(&mut **tx)
    .await
    .map_err(ledger::database)?;
    if kind.as_deref() != Some("income") {
        return Err(LedgerError::Validation(
            "revenue_account_required",
            "Choose an active income account.",
        ));
    }
    Ok(())
}

async fn ensure_income_account(
    pool: &PgPool,
    company_id: Uuid,
    account_id: Uuid,
) -> Result<(), LedgerError> {
    let row: Option<(String, String)> = sqlx::query_as(
        "SELECT account_type, reporting_category FROM accounting_accounts
         WHERE id = $1 AND company_id = $2 AND active",
    )
    .bind(account_id)
    .bind(company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?;
    if row.as_ref().map(|row| (row.0.as_str(), row.1.as_str())) != Some(("income", "other_income"))
    {
        return Err(LedgerError::Validation(
            "income_account_required",
            "Choose an active account in Other income. Sales revenue stays on the invoice.",
        ));
    }
    Ok(())
}

async fn ensure_cash_account(
    pool: &PgPool,
    company_id: Uuid,
    account_id: Uuid,
) -> Result<(), LedgerError> {
    let row: Option<(String, bool, bool)> = sqlx::query_as(
        "SELECT a.account_type, a.is_cash_equivalent,
                EXISTS (
                    SELECT 1 FROM control_accounts c
                    WHERE c.account_id = a.id AND c.company_id = a.company_id
                )
         FROM accounting_accounts a
         WHERE a.id = $1 AND a.company_id = $2 AND a.active",
    )
    .bind(account_id)
    .bind(company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?;
    match row {
        Some((kind, true, false)) if kind == "asset" => Ok(()),
        _ => Err(LedgerError::Validation(
            "cash_account_required",
            "Choose an active cash or bank account that is not a control account.",
        )),
    }
}

async fn allocate(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    kind: &str,
    vertical_id: Option<Uuid>,
    date: &str,
    group: bool,
    source: Uuid,
) -> Result<String, LedgerError> {
    sqlx::query_scalar("SELECT allocate_commercial_number($1, $2, $3, $4::date, $5, $6)")
        .bind(company_id)
        .bind(kind)
        .bind(vertical_id)
        .bind(date)
        .bind(group)
        .bind(source)
        .fetch_one(&mut **tx)
        .await
        .map_err(ledger::database)
}

fn stored_decimal(value: &str) -> Result<Decimal, LedgerError> {
    Decimal::from_str(value).map_err(|_| {
        LedgerError::Validation("amount_invalid", "A stored amount could not be read.")
    })
}

/// Table and column names used in commercial SQL. Only these identifiers are interpolated.
fn ident(name: &str) -> Result<&'static str, LedgerError> {
    match name {
        "sales_proformas" => Ok("sales_proformas"),
        "sales_proforma_lines" => Ok("sales_proforma_lines"),
        "sales_orders" => Ok("sales_orders"),
        "sales_order_lines" => Ok("sales_order_lines"),
        "proforma_id" => Ok("proforma_id"),
        "order_id" => Ok("order_id"),
        "proforma_date" => Ok("proforma_date"),
        "order_date" => Ok("order_date"),
        _ => Err(LedgerError::Validation(
            "document_invalid",
            "This document type is not available.",
        )),
    }
}

fn money_amount(value: &str, allow_zero: bool) -> Result<Decimal, LedgerError> {
    let amount = Decimal::from_str(value.trim()).map_err(|_| {
        LedgerError::Validation("amount_invalid", "Enter the amount in dinars and fils.")
    })?;
    if amount.scale() > 3 || amount.is_sign_negative() || (!allow_zero && amount <= Decimal::ZERO) {
        return Err(LedgerError::Validation(
            "amount_invalid",
            "Enter an amount in dinars and fils.",
        ));
    }
    Ok(amount)
}

fn bounded(value: &str, max: usize, code: &'static str) -> Result<String, LedgerError> {
    let trimmed = value.trim();
    if trimmed.chars().count() > max {
        return Err(LedgerError::Validation(code, "That text is too long."));
    }
    Ok(trimmed.to_owned())
}

fn required_text(value: &str, max: usize, code: &'static str) -> Result<String, LedgerError> {
    let trimmed = bounded(value, max, code)?;
    if trimmed.is_empty() {
        return Err(LedgerError::Validation(code, "Enter the required text."));
    }
    Ok(trimmed)
}

fn price_error(code: &'static str) -> LedgerError {
    let message = match code {
        "quantity_invalid" => "Enter a quantity greater than zero.",
        "discount_invalid" | "discount_kind" => "Enter a valid discount.",
        "no_lines" => "Add at least one line.",
        "too_many_lines" => "A document can contain at most 40 lines.",
        _ => "The line amount could not be calculated.",
    };
    LedgerError::Validation(code, message)
}
