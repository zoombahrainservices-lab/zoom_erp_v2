//! Property rental result for one property and one covered month.
//!
//! Income is the posted rent on invoices that carry this property and period,
//! or on an explicit income link. Landlord rent and other property costs are
//! explicit shares of a bill, expense, or supplier correction. A payment
//! settles the document and moves cash. It does not add income or cost.
//! Collections and balances follow the as-of date. The rental month does not.

use std::collections::BTreeMap;
use std::str::FromStr;

use axum::extract::rejection::JsonRejection;
use axum::extract::{Path, Query, State};
use axum::routing::{get, post};
use axum::{Json, Router};
use rust_decimal::Decimal;
use rust_decimal::RoundingStrategy::MidpointAwayFromZero;
use serde::Deserialize;
use serde_json::{Value, json};
use sqlx::PgPool;
use uuid::Uuid;

use crate::access::{self, RowFilter, View};
use crate::api_error::{self, ApiError};
use crate::assets_rules::CivilDate;
use crate::extract::CurrentAccount;
use crate::money::{self, parse_amount};
use crate::session::Account;
use crate::state::ApiState;

const BASIS: &str = "This rental result uses the covered rental month, not the accounting-date range. Tenant rent is posted income excluding output VAT, after credits and reversals that were posted on or before the as-of date. Landlord rent and other property costs are the explicit shares of posted bills, expenses, and supplier corrections. Drafts are excluded. Paying a bill or collecting an invoice updates cash and the outstanding balance. It does not create more income or cost. A record with no property and rental period is left out. Amounts are BHD to three decimal places.";

pub fn routes() -> Router<ApiState> {
    Router::new()
        .route("/companies/{company_id}/rental-result", get(rental_result))
        .route(
            "/companies/{company_id}/rental-summary",
            get(rental_summary),
        )
        .route("/companies/{company_id}/rental-shares", post(save_shares))
        .route(
            "/companies/{company_id}/rental-income-links",
            post(link_income),
        )
}

#[derive(Deserialize)]
struct ResultQuery {
    /// One rental group. `group_id` is the same choice.
    #[serde(default)]
    property_id: Option<Uuid>,
    #[serde(default)]
    group_id: Option<Uuid>,
    /// `office` or `warehouse`. Required when no group is chosen.
    #[serde(default)]
    category: Option<String>,
    period: String,
    #[serde(default)]
    as_of: Option<String>,
    #[serde(default)]
    vertical: Option<String>,
}

#[derive(Deserialize)]
struct SummaryQuery {
    source_kind: String,
    source_id: Uuid,
    #[serde(default)]
    as_of: Option<String>,
    #[serde(default)]
    vertical: Option<String>,
}

#[derive(Deserialize)]
struct ShareBody {
    source_kind: String,
    source_id: Uuid,
    #[serde(default)]
    shares: Vec<ShareInput>,
}

#[derive(Deserialize)]
struct ShareInput {
    property_activity_id: Uuid,
    period: String,
    role: String,
    amount: String,
}

#[derive(Deserialize)]
struct IncomeLinkBody {
    invoice_number: String,
    property_activity_id: Uuid,
    period_start: String,
    period_end: String,
}

struct PropertyInfo {
    name: String,
    category_code: String,
    category_name: String,
}

struct RentInvoice {
    id: Uuid,
    number: String,
    party: String,
    unit: String,
    subtotal: Decimal,
    total: Decimal,
    period_start: CivilDate,
    period_end: CivilDate,
    accounting_date: CivilDate,
}

struct ShareRow {
    id: Uuid,
    property_id: Uuid,
    period: String,
    source_kind: String,
    source_id: Uuid,
    role: String,
    amount: Decimal,
}

struct CostDoc {
    vertical_id: Option<Uuid>,
    state: String,
    accounting_date: Option<String>,
    reversal_date: Option<String>,
    total: Decimal,
    party: String,
    number: String,
    settlement: String,
    sign: i32,
}

struct CashMove {
    date: String,
    kind: String,
    id: Uuid,
    number: String,
    party: String,
    description: String,
    amount: Decimal,
    direction: &'static str,
}

pub(crate) async fn calculate(
    pool: &PgPool,
    company_id: Uuid,
    property_id: Uuid,
    period: CivilDate,
    as_of: CivilDate,
    filter: &RowFilter,
) -> Result<Value, ApiError> {
    let mut tx = pool.begin().await?;
    sqlx::query("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")
        .execute(&mut *tx)
        .await?;
    let property = load_property(&mut *tx, company_id, property_id).await?;
    let period = month_start(period);
    let period_text = period.iso();
    let as_of_text = as_of.iso();
    let invoices = load_invoices(
        &mut tx,
        company_id,
        property_id,
        &period_text,
        &as_of_text,
        filter,
    )
    .await?;
    let invoice_ids: Vec<Uuid> = invoices.iter().map(|row| row.id).collect();
    let credits = load_credits(&mut tx, company_id, &invoice_ids).await?;
    let receipts = load_receipts(&mut tx, company_id, &invoice_ids).await?;
    let credit_allocations = load_credit_allocations(&mut tx, &invoice_ids).await?;

    let mut earned = Decimal::ZERO;
    let mut collected = Decimal::ZERO;
    let mut outstanding = Decimal::ZERO;
    let mut tenants = Vec::new();
    let mut cash = Vec::new();
    let mut seen_docs = BTreeMap::new();

    for invoice in &invoices {
        let parts = covered_months(invoice.period_start, invoice.period_end);
        let Some(index) = month_index(invoice.period_start, period) else {
            continue;
        };
        if index >= parts {
            continue;
        }
        let credit_net = signed_credits(&credits, invoice.id, &as_of_text);
        let receipt_total = active_sum(&receipts, invoice.id, &as_of_text);
        let credit_cash = active_sum(&credit_allocations, invoice.id, &as_of_text);
        let base = invoice.subtotal + credit_net;
        let open = invoice.total - receipt_total - credit_cash;
        let earned_share = split_amount(base, parts)[index];
        let collected_share = split_amount(receipt_total, parts)[index];
        let open_share = split_amount(open, parts)[index];
        earned += earned_share;
        collected += collected_share;
        outstanding += open_share;
        if collected_share != Decimal::ZERO {
            for row in receipts.iter().filter(|row| row.invoice_id == invoice.id) {
                if !active_on(&row.on, row.release.as_deref(), &as_of_text) {
                    continue;
                }
                let portion = split_amount(row.amount, parts)[index];
                if portion == Decimal::ZERO {
                    continue;
                }
                cash.push(CashMove {
                    date: row.on.clone(),
                    kind: "customer_receipt".into(),
                    id: row.document_id,
                    number: row.number.clone(),
                    party: invoice.party.clone(),
                    description: "Collected".into(),
                    amount: portion,
                    direction: "received",
                });
            }
        }
        tenants.push(json!({
            "organization_name": invoice.party,
            "unit_label": invoice.unit,
            "invoice_id": invoice.id,
            "invoice_number": invoice.number,
            "earned": shown(earned_share),
            "received": shown(collected_share),
            "outstanding": shown(open_share),
            "accounting_date": invoice.accounting_date.iso(),
            "document_kind": "sales_invoice",
            "document_id": invoice.id,
            "document_number": invoice.number,
            "party_name": invoice.party,
            "description": invoice.unit,
            "amount": shown(earned_share),
        }));
        seen_docs.insert(
            ("sales_invoice".to_owned(), invoice.id),
            json!({
                "document_kind": "sales_invoice",
                "document_id": invoice.id,
                "document_number": invoice.number,
                "accounting_date": invoice.accounting_date.iso(),
                "party_name": invoice.party,
                "description": invoice.unit,
            }),
        );
    }

    let period_shares = load_period_shares(&mut tx, company_id, property_id, &period_text).await?;
    let mut source_ids: BTreeMap<String, Vec<Uuid>> = BTreeMap::new();
    for share in &period_shares {
        source_ids
            .entry(share.source_kind.clone())
            .or_default()
            .push(share.source_id);
    }
    let mut all_shares = Vec::new();
    for (kind, ids) in &source_ids {
        all_shares.extend(load_source_shares(&mut *tx, company_id, kind, ids).await?);
    }
    let mut docs = BTreeMap::new();
    for (kind, ids) in &source_ids {
        for (id, doc) in load_cost_docs(&mut tx, company_id, kind, ids).await? {
            docs.insert((kind.clone(), id), doc);
        }
    }

    let mut landlord = Decimal::ZERO;
    let mut other = Decimal::ZERO;
    let mut landlord_paid = Decimal::ZERO;
    let mut other_paid = Decimal::ZERO;
    let mut expenses = Vec::new();

    let mut by_source: BTreeMap<(String, Uuid), Vec<ShareRow>> = BTreeMap::new();
    for share in all_shares {
        by_source
            .entry((share.source_kind.clone(), share.source_id))
            .or_default()
            .push(share);
    }

    for ((kind, source_id), mut shares) in by_source {
        let Some(doc) = docs.get(&(kind.clone(), source_id)) else {
            continue;
        };
        if !allowed(doc.vertical_id, filter) || !posted_by(doc, &as_of_text) {
            continue;
        }
        shares.sort_by(|left, right| {
            left.period
                .cmp(&right.period)
                .then(left.property_id.cmp(&right.property_id))
                .then(left.role.cmp(&right.role))
                .then(left.id.cmp(&right.id))
        });
        let weights: Vec<Decimal> = shares.iter().map(|share| share.amount).collect();
        let payments = load_payments(&mut tx, company_id, &kind, source_id).await?;
        let mut paid_parts = vec![Decimal::ZERO; shares.len()];
        if payments.is_empty() && kind == "direct_expense" && doc.settlement == "paid" {
            if let Some(date) = doc.accounting_date.as_deref() {
                if date <= as_of_text.as_str() {
                    for (index, portion) in allocate_weighted(doc.total, &weights)
                        .into_iter()
                        .enumerate()
                    {
                        paid_parts[index] += portion;
                        if shares[index].property_id == property_id
                            && shares[index].period == period_text
                            && portion != Decimal::ZERO
                        {
                            cash.push(CashMove {
                                date: date.to_owned(),
                                kind: "direct_expense".into(),
                                id: source_id,
                                number: doc.number.clone(),
                                party: doc.party.clone(),
                                description: "Paid with the expense".into(),
                                amount: portion,
                                direction: "paid",
                            });
                        }
                    }
                }
            }
        } else {
            for payment in payments {
                if !active_on(&payment.on, payment.release.as_deref(), &as_of_text) {
                    continue;
                }
                for (index, portion) in allocate_weighted(payment.amount, &weights)
                    .into_iter()
                    .enumerate()
                {
                    paid_parts[index] += portion;
                    if shares[index].property_id == property_id
                        && shares[index].period == period_text
                        && portion != Decimal::ZERO
                    {
                        cash.push(CashMove {
                            date: payment.on.clone(),
                            kind: "supplier_payment".into(),
                            id: payment.document_id,
                            number: payment.number.clone(),
                            party: doc.party.clone(),
                            description: "Supplier payment".into(),
                            amount: portion,
                            direction: "paid",
                        });
                    }
                }
            }
        }
        for (index, share) in shares.iter().enumerate() {
            if share.property_id != property_id || share.period != period_text {
                continue;
            }
            let cost = share.amount * Decimal::from(doc.sign);
            if share.role == "landlord_rent" {
                landlord += cost;
                landlord_paid += paid_parts[index];
            } else {
                other += cost;
                other_paid += paid_parts[index];
            }
            let label = if share.role == "landlord_rent" {
                "Landlord rent"
            } else {
                "Other property cost"
            };
            expenses.push(json!({
                "accounting_date": doc.accounting_date,
                "document_kind": kind,
                "document_id": source_id,
                "document_number": doc.number,
                "party_name": doc.party,
                "description": label,
                "amount": shown(cost),
                "role": share.role,
            }));
            seen_docs.insert(
                (kind.clone(), source_id),
                json!({
                    "document_kind": kind,
                    "document_id": source_id,
                    "document_number": doc.number,
                    "accounting_date": doc.accounting_date,
                    "party_name": doc.party,
                    "description": label,
                }),
            );
        }
    }

    let margin_before = earned - landlord;
    let margin_after = margin_before - other;
    let net_cash = collected - landlord_paid - other_paid;
    tenants.sort_by(|left, right| {
        left["organization_name"]
            .as_str()
            .unwrap_or("")
            .cmp(right["organization_name"].as_str().unwrap_or(""))
            .then(
                left["invoice_number"]
                    .as_str()
                    .unwrap_or("")
                    .cmp(right["invoice_number"].as_str().unwrap_or("")),
            )
    });
    cash.sort_by(|left, right| {
        left.date
            .cmp(&right.date)
            .then(left.number.cmp(&right.number))
    });
    let cash_rows: Vec<Value> = cash
        .iter()
        .map(|row| {
            json!({
                "accounting_date": row.date,
                "document_kind": row.kind,
                "document_id": row.id,
                "document_number": row.number,
                "party_name": row.party,
                "description": row.description,
                "direction": row.direction,
                "amount": shown(row.amount),
            })
        })
        .collect();
    let outstanding_rows: Vec<Value> = tenants
        .iter()
        .filter(|row| row["outstanding"].as_str() != Some("0.000"))
        .map(|row| {
            json!({
                "accounting_date": row["accounting_date"],
                "document_kind": "sales_invoice",
                "document_id": row["invoice_id"],
                "document_number": row["invoice_number"],
                "party_name": row["organization_name"],
                "description": row["unit_label"],
                "amount": row["outstanding"],
            })
        })
        .collect();
    tx.commit().await?;
    Ok(json!({
        "report_kind": "rental_period",
        "category": {
            "code": property.category_code,
            "label": category_label(&property.category_code),
        },
        "group": {"id": property_id, "name": property.name},
        "property": {
            "id": property_id,
            "name": property.name,
            "category_code": property.category_code,
            "category_name": property.category_name,
            "category_label": category_label(&property.category_code),
        },
        "period": period_text,
        "period_label": period_label(period),
        "as_of": as_of_text,
        "basis": BASIS,
        "summary": {
            "tenant_rent_earned": shown(earned),
            "landlord_rent_cost": shown(landlord),
            "rental_margin_before_other_costs": shown(margin_before),
            "other_property_costs": shown(other),
            "margin_after_other_costs": shown(margin_after),
            "rent_collected": shown(collected),
            "tenant_outstanding": shown(outstanding),
            "landlord_paid": shown(landlord_paid),
            "other_paid": shown(other_paid),
            "net_cash": shown(net_cash),
        },
        "tenants": tenants,
        "income": tenants,
        "expenses": expenses,
        "cash": cash_rows,
        "outstanding": outstanding_rows,
        "documents": seen_docs.into_values().collect::<Vec<_>>(),
    }))
}

async fn rental_result(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<ResultQuery>,
) -> Result<Json<Value>, ApiError> {
    let filter = open_filter(&state, &account, company_id, query.vertical.as_deref()).await?;
    let period = month_start(parse_day(&query.period)?);
    let as_of = match query.as_of.as_deref() {
        Some(value) if !value.trim().is_empty() => parse_day(value)?,
        _ => company_today(&state.pool).await?,
    };
    let chosen = query.group_id.or(query.property_id);
    let category = query.category.as_deref().map(category_code).transpose()?;
    let mut body = if let Some(group_id) = chosen {
        if let Some(code) = category {
            let actual = group_category(&state.pool, company_id, group_id).await?;
            if actual != code {
                return Err(ApiError::validation(
                    "rental_group",
                    "That rental group is not in the selected Office Rental or Warehouse Rental category.",
                ));
            }
        }
        calculate(&state.pool, company_id, group_id, period, as_of, &filter).await?
    } else {
        let code = category.ok_or(ApiError::validation(
            "rental_category",
            "Choose Office Rental or Warehouse Rental, then All or one rental group.",
        ))?;
        calculate_category(&state.pool, company_id, code, period, as_of, &filter).await?
    };
    body["scope"] =
        json!(access_note(&state, &account, company_id, query.vertical.as_deref()).await?);
    Ok(Json(body))
}

async fn calculate_category(
    pool: &PgPool,
    company_id: Uuid,
    category: &str,
    period: CivilDate,
    as_of: CivilDate,
    filter: &RowFilter,
) -> Result<Value, ApiError> {
    let groups = sqlx::query_as::<_, (Uuid, String)>(
        "SELECT property.id, property.name
         FROM business_activities property
         JOIN business_activities category
           ON category.id = property.rental_category_id
          AND category.company_id = property.company_id
         WHERE property.company_id = $1 AND category.code = $2
           AND property.archived_at IS NULL
         ORDER BY lower(property.name)",
    )
    .bind(company_id)
    .bind(category)
    .fetch_all(pool)
    .await?;
    let mut parts = Vec::new();
    for (id, name) in &groups {
        let mut result = calculate(pool, company_id, *id, period, as_of, filter).await?;
        result["name"] = json!(name);
        parts.push(result);
    }
    let category_id = sqlx::query_scalar::<_, Uuid>(
        "SELECT id
         FROM business_activities
         WHERE company_id = $1 AND code = $2
           AND rental_category_id IS NULL AND archived_at IS NULL",
    )
    .bind(company_id)
    .bind(category)
    .fetch_optional(pool)
    .await?;
    if let Some(id) = category_id {
        let mut own = calculate(pool, company_id, id, period, as_of, filter).await?;
        own["name"] = json!(
            own["property"]["name"]
                .as_str()
                .unwrap_or(category_label(category))
        );
        if has_rental_figures(&own) {
            parts.push(own);
        }
    }
    let summary = sum_summaries(&parts);
    let tenants: Vec<Value> = parts
        .iter()
        .flat_map(|part| part["tenants"].as_array().into_iter().flatten().cloned())
        .collect();
    let expenses: Vec<Value> = parts
        .iter()
        .flat_map(|part| part["expenses"].as_array().into_iter().flatten().cloned())
        .collect();
    let cash: Vec<Value> = parts
        .iter()
        .flat_map(|part| part["cash"].as_array().into_iter().flatten().cloned())
        .collect();
    let outstanding: Vec<Value> = parts
        .iter()
        .flat_map(|part| {
            part["outstanding"]
                .as_array()
                .into_iter()
                .flatten()
                .cloned()
        })
        .collect();
    let documents: Vec<Value> = parts
        .iter()
        .flat_map(|part| part["documents"].as_array().into_iter().flatten().cloned())
        .collect();
    let group_rows: Vec<Value> = parts
        .iter()
        .map(|part| {
            json!({
                "id": part["group"]["id"],
                "name": part["name"],
                "summary": part["summary"],
            })
        })
        .collect();
    Ok(json!({
        "report_kind": "rental_period",
        "category": {"code": category, "label": category_label(category)},
        "group": {"id": null, "name": "All"},
        "property": {
            "id": null,
            "name": "All",
            "category_code": category,
            "category_name": category_label(category),
            "category_label": category_label(category),
        },
        "groups": group_rows,
        "period": period.iso(),
        "period_label": period_label(period),
        "as_of": as_of.iso(),
        "basis": BASIS,
        "summary": summary,
        "tenants": tenants,
        "income": tenants,
        "expenses": expenses,
        "cash": cash,
        "outstanding": outstanding,
        "documents": documents,
    }))
}

fn has_rental_figures(part: &Value) -> bool {
    const KEYS: &[&str] = &[
        "tenant_rent_earned",
        "landlord_rent_cost",
        "other_property_costs",
        "rent_collected",
        "tenant_outstanding",
        "landlord_paid",
        "other_paid",
    ];
    KEYS.iter()
        .any(|key| dec(part["summary"][key].as_str().unwrap_or("0")) != Decimal::ZERO)
        || part["tenants"]
            .as_array()
            .is_some_and(|rows| !rows.is_empty())
        || part["expenses"]
            .as_array()
            .is_some_and(|rows| !rows.is_empty())
}

fn sum_summaries(parts: &[Value]) -> Value {
    const KEYS: &[&str] = &[
        "tenant_rent_earned",
        "landlord_rent_cost",
        "rental_margin_before_other_costs",
        "other_property_costs",
        "margin_after_other_costs",
        "rent_collected",
        "tenant_outstanding",
        "landlord_paid",
        "other_paid",
        "net_cash",
    ];
    let mut summary = serde_json::Map::new();
    for key in KEYS {
        let total: Decimal = parts
            .iter()
            .map(|part| dec(part["summary"][key].as_str().unwrap_or("0")))
            .sum();
        summary.insert((*key).to_owned(), json!(shown(total)));
    }
    Value::Object(summary)
}

fn category_code(value: &str) -> Result<&'static str, ApiError> {
    match value.trim().to_ascii_lowercase().as_str() {
        "office" | "office_rent" | "office rental" => Ok("OFFICE_RENT"),
        "warehouse" | "warehouse_rent" | "warehouse rental" => Ok("WAREHOUSE_RENT"),
        _ => Err(ApiError::validation(
            "rental_category",
            "Choose Office Rental or Warehouse Rental.",
        )),
    }
}

fn category_label(code: &str) -> &'static str {
    if code == "WAREHOUSE_RENT" {
        "Warehouse Rental"
    } else {
        "Office Rental"
    }
}

async fn group_category(
    pool: &PgPool,
    company_id: Uuid,
    group_id: Uuid,
) -> Result<String, ApiError> {
    sqlx::query_scalar::<_, String>(
        "SELECT COALESCE(category.code, property.code)
         FROM business_activities property
         LEFT JOIN business_activities category
           ON category.id = property.rental_category_id
          AND category.company_id = property.company_id
         WHERE property.id = $1 AND property.company_id = $2
           AND (
                (
                    property.rental_category_id IS NOT NULL
                    AND category.code IN ('OFFICE_RENT', 'WAREHOUSE_RENT')
                    AND category.rental_category_id IS NULL
                )
                OR (
                    property.rental_category_id IS NULL
                    AND property.code IN ('OFFICE_RENT', 'WAREHOUSE_RENT')
                )
           )",
    )
    .bind(group_id)
    .bind(company_id)
    .fetch_optional(pool)
    .await?
    .ok_or(ApiError::validation(
        "rental_group",
        "Choose Office Rent, Warehouse Rent, or a place under one of them.",
    ))
}

async fn rental_summary(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<SummaryQuery>,
) -> Result<Json<Value>, ApiError> {
    let filter = open_filter(&state, &account, company_id, query.vertical.as_deref()).await?;
    let kind = source_kind(&query.source_kind)?;
    let as_of = match query.as_of.as_deref() {
        Some(value) if !value.trim().is_empty() => parse_day(value)?,
        _ => company_today(&state.pool).await?,
    };
    let source = load_source(&state.pool, company_id, kind, query.source_id).await?;
    if !allowed(source.vertical_id, &filter) {
        return Err(ApiError::NotFound);
    }
    let shares = load_source_shares(&state.pool, company_id, kind, &[query.source_id]).await?;
    let mut rows = Vec::new();
    for share in shares
        .iter()
        .filter(|share| share.source_id == query.source_id)
    {
        let period = parse_day(&share.period)?;
        let result = calculate(
            &state.pool,
            company_id,
            share.property_id,
            period,
            as_of,
            &filter,
        )
        .await?;
        rows.push(json!({
            "id": share.id,
            "property_id": share.property_id,
            "property_name": result["property"]["name"],
            "period": share.period,
            "period_label": period_label(month_start(period)),
            "role": share.role,
            "role_label": role_label(&share.role),
            "amount": shown(share.amount),
            "result": result,
        }));
    }
    Ok(Json(json!({
        "source_kind": kind,
        "source_id": query.source_id,
        "source_state": source.state,
        "source_amount": shown(source.amount),
        "source_number": source.number,
        "as_of": as_of.iso(),
        "basis": BASIS,
        "shares": rows,
    })))
}

async fn save_shares(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<ShareBody>, JsonRejection>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| ApiError::InvalidRequest)?;
    let kind = source_kind(&body.source_kind)?;
    let mut parsed = Vec::new();
    for share in &body.shares {
        let property = load_property(&state.pool, company_id, share.property_activity_id).await?;
        let _ = property;
        let period = month_start(parse_day(&share.period)?);
        let role = match share.role.trim() {
            "landlord_rent" => "landlord_rent",
            "other" => "other",
            _ => {
                return Err(ApiError::validation(
                    "rental_role",
                    "Choose landlord rent or another property cost.",
                ));
            }
        };
        let amount = parse_amount(share.amount.trim()).map_err(|_| {
            ApiError::validation(
                "rental_amount",
                "Enter each share in BHD with up to 3 decimals, such as 500.000.",
            )
        })?;
        if amount <= Decimal::ZERO {
            return Err(ApiError::validation(
                "rental_amount",
                "Enter each share in BHD with up to 3 decimals, such as 500.000.",
            ));
        }
        parsed.push((share.property_activity_id, period.iso(), role, amount));
    }
    let mut tx = state.pool.begin().await?;
    let source = lock_source(&mut tx, company_id, kind, body.source_id).await?;
    scope
        .require_writable(&state.pool, source.vertical_id)
        .await?;
    if !parsed.is_empty() {
        let sum = parsed.iter().map(|share| share.3).sum::<Decimal>();
        if sum != source.amount {
            return Err(ApiError::validation(
                "rental_shares",
                "The shares must add up to the bill or expense amount, in BHD to three decimal places.",
            ));
        }
    }
    let released = sqlx::query_scalar::<_, Uuid>(
        "UPDATE rental_cost_shares
         SET released_at = now(), released_by = $4
         WHERE company_id = $1 AND source_kind = $2 AND source_id = $3 AND released_at IS NULL
         RETURNING id",
    )
    .bind(company_id)
    .bind(kind)
    .bind(body.source_id)
    .bind(account.id)
    .fetch_all(&mut *tx)
    .await?;
    for previous in &released {
        api_error::audit(
            &mut tx,
            "rental_shares_saved",
            account.id,
            company_id,
            ("rental_cost_share", *previous),
            "rental share released; the posted journal was not changed",
        )
        .await?;
    }
    for (property_id, period, role, amount) in &parsed {
        let id = sqlx::query_scalar::<_, Uuid>(
            "INSERT INTO rental_cost_shares (
                company_id, property_activity_id, period_start, source_kind, source_id, role, amount, created_by
             ) VALUES ($1, $2, $3::date, $4, $5, $6, $7::numeric, $8)
             RETURNING id",
        )
        .bind(company_id)
        .bind(property_id)
        .bind(period)
        .bind(kind)
        .bind(body.source_id)
        .bind(*role)
        .bind(shown(*amount))
        .bind(account.id)
        .fetch_one(&mut *tx)
        .await?;
        api_error::audit(
            &mut tx,
            "rental_shares_saved",
            account.id,
            company_id,
            ("rental_cost_share", id),
            "rental share saved; the posted journal was not changed",
        )
        .await?;
    }
    tx.commit().await?;
    let filter = open_filter(&state, &account, company_id, None).await?;
    let as_of = company_today(&state.pool).await?;
    let mut rows = Vec::new();
    for (property_id, period, role, amount) in &parsed {
        let result = calculate(
            &state.pool,
            company_id,
            *property_id,
            parse_day(period)?,
            as_of,
            &filter,
        )
        .await?;
        rows.push(json!({
            "property_id": property_id,
            "property_name": result["property"]["name"],
            "period": period,
            "period_label": result["period_label"],
            "role": role,
            "role_label": role_label(role),
            "amount": shown(*amount),
            "result": result,
        }));
    }
    Ok(Json(json!({
        "source_kind": kind,
        "source_id": body.source_id,
        "source_amount": shown(source.amount),
        "source_state": source.state,
        "as_of": as_of.iso(),
        "shares": rows,
    })))
}

async fn link_income(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<IncomeLinkBody>, JsonRejection>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| ApiError::InvalidRequest)?;
    let number = body.invoice_number.trim();
    if number.is_empty() || number.chars().count() > 40 {
        return Err(ApiError::validation(
            "invoice_number",
            "Type the invoice number. Nothing was matched by amount or date.",
        ));
    }
    load_property(&state.pool, company_id, body.property_activity_id).await?;
    let start = month_start(parse_day(&body.period_start)?);
    let end = parse_day(&body.period_end)?;
    if end < start {
        return Err(ApiError::validation(
            "rental_period",
            "The covered period cannot end before it starts.",
        ));
    }
    let mut tx = state.pool.begin().await?;
    let invoice = sqlx::query_as::<_, (Uuid, Option<String>, String, Option<Uuid>)>(
        "SELECT id, rental_period::text, state, vertical_id
         FROM sales_invoices
         WHERE company_id = $1 AND document_number = $2
         FOR UPDATE",
    )
    .bind(company_id)
    .bind(number)
    .fetch_optional(&mut *tx)
    .await?;
    let Some((invoice_id, rental_period, invoice_state, vertical_id)) = invoice else {
        return Err(ApiError::validation(
            "invoice_number",
            "Type the invoice number. Nothing was matched by amount or date.",
        ));
    };
    if rental_period.is_some() {
        return Err(ApiError::conflict(
            "rental_period_set",
            "This invoice already carries its rental period.",
        ));
    }
    if invoice_state != "issued" {
        return Err(ApiError::validation(
            "invoice_state",
            "Classify an issued invoice. A draft is not in the rental result.",
        ));
    }
    scope.require_writable(&state.pool, vertical_id).await?;
    let released = sqlx::query_scalar::<_, Uuid>(
        "UPDATE rental_income_links
         SET released_at = now(), released_by = $3
         WHERE company_id = $1 AND invoice_id = $2 AND released_at IS NULL
         RETURNING id",
    )
    .bind(company_id)
    .bind(invoice_id)
    .bind(account.id)
    .fetch_optional(&mut *tx)
    .await?;
    if let Some(previous) = released {
        api_error::audit(
            &mut tx,
            "rental_income_linked",
            account.id,
            company_id,
            ("rental_income_link", previous),
            "rental link released; the posted invoice was not changed",
        )
        .await?;
    }
    let id = sqlx::query_scalar::<_, Uuid>(
        "INSERT INTO rental_income_links (
            company_id, invoice_id, property_activity_id, period_start, period_end, created_by
         ) VALUES ($1, $2, $3, $4::date, $5::date, $6)
         RETURNING id",
    )
    .bind(company_id)
    .bind(invoice_id)
    .bind(body.property_activity_id)
    .bind(start.iso())
    .bind(end.iso())
    .bind(account.id)
    .fetch_one(&mut *tx)
    .await?;
    api_error::audit(
        &mut tx,
        "rental_income_linked",
        account.id,
        company_id,
        ("rental_income_link", id),
        "invoice linked to a property and rental period; the posted journal was not changed",
    )
    .await?;
    tx.commit().await?;
    let filter = open_filter(&state, &account, company_id, None).await?;
    let as_of = company_today(&state.pool).await?;
    calculate(
        &state.pool,
        company_id,
        body.property_activity_id,
        start,
        as_of,
        &filter,
    )
    .await
    .map(Json)
}

async fn authorize(
    state: &ApiState,
    account: &Account,
    company_id: Uuid,
    permission: &str,
) -> Result<access::Scope, ApiError> {
    Ok(access::scope(&state.pool, account.id, company_id, permission).await?)
}

async fn open_filter(
    state: &ApiState,
    account: &Account,
    company_id: Uuid,
    vertical: Option<&str>,
) -> Result<RowFilter, ApiError> {
    let scope = authorize(state, account, company_id, "read_ledger").await?;
    let view = View::parse(vertical)?;
    Ok(scope.report_filter(view)?.0)
}

async fn access_note(
    state: &ApiState,
    account: &Account,
    company_id: Uuid,
    vertical: Option<&str>,
) -> Result<access::ReportScope, ApiError> {
    let scope = authorize(state, account, company_id, "read_ledger").await?;
    let view = View::parse(vertical)?;
    Ok(scope.report_filter(view)?.1)
}

fn source_kind(value: &str) -> Result<&'static str, ApiError> {
    match value.trim() {
        "supplier_bill" => Ok("supplier_bill"),
        "direct_expense" => Ok("direct_expense"),
        "supplier_correction" => Ok("supplier_correction"),
        _ => Err(ApiError::validation(
            "source_kind",
            "Choose a supplier bill, a direct expense, or a supplier correction.",
        )),
    }
}

fn role_label(role: &str) -> &'static str {
    if role == "landlord_rent" {
        "Landlord rent"
    } else {
        "Other property cost"
    }
}

fn parse_day(value: &str) -> Result<CivilDate, ApiError> {
    CivilDate::parse(value.trim()).ok_or(ApiError::validation(
        "rental_period",
        "Enter the rental month, such as 2026-12-01.",
    ))
}

fn month_start(date: CivilDate) -> CivilDate {
    CivilDate {
        year: date.year,
        month: date.month,
        day: 1,
    }
}

fn covered_months(start: CivilDate, end: CivilDate) -> usize {
    let start = month_start(start);
    let end = month_start(end);
    let months = (end.year - start.year) * 12 + i32::from(end.month) - i32::from(start.month);
    usize::try_from(months.max(0) + 1).unwrap_or(1)
}

fn month_index(start: CivilDate, period: CivilDate) -> Option<usize> {
    let start = month_start(start);
    let period = month_start(period);
    let months = (period.year - start.year) * 12 + i32::from(period.month) - i32::from(start.month);
    if months < 0 {
        None
    } else {
        usize::try_from(months).ok()
    }
}

fn split_amount(amount: Decimal, parts: usize) -> Vec<Decimal> {
    if parts <= 1 {
        return vec![amount];
    }
    let each =
        (amount / Decimal::from(parts as i64)).round_dp_with_strategy(3, MidpointAwayFromZero);
    let mut rows = vec![each; parts - 1];
    let used: Decimal = rows.iter().copied().sum();
    rows.push(amount - used);
    rows
}

fn allocate_weighted(total: Decimal, weights: &[Decimal]) -> Vec<Decimal> {
    if weights.is_empty() {
        return Vec::new();
    }
    let sum: Decimal = weights.iter().copied().sum();
    let mut used = Decimal::ZERO;
    let mut out = Vec::with_capacity(weights.len());
    for (index, weight) in weights.iter().enumerate() {
        if index + 1 == weights.len() {
            out.push(total - used);
        } else if sum.is_zero() {
            out.push(Decimal::ZERO);
        } else {
            let part = (total * *weight / sum).round_dp_with_strategy(3, MidpointAwayFromZero);
            used += part;
            out.push(part);
        }
    }
    out
}

fn shown(value: Decimal) -> String {
    money::format_bhd(value.round_dp_with_strategy(3, MidpointAwayFromZero))
}

fn dec(value: &str) -> Decimal {
    Decimal::from_str(value.trim()).unwrap_or(Decimal::ZERO)
}

fn period_label(period: CivilDate) -> String {
    const MONTHS: [&str; 12] = [
        "January",
        "February",
        "March",
        "April",
        "May",
        "June",
        "July",
        "August",
        "September",
        "October",
        "November",
        "December",
    ];
    format!(
        "{} {}",
        MONTHS
            .get(usize::from(period.month.saturating_sub(1)))
            .unwrap_or(&"Month"),
        period.year
    )
}

fn allowed(vertical: Option<Uuid>, filter: &RowFilter) -> bool {
    match &filter.ids {
        None => true,
        Some(ids) => match vertical {
            Some(id) => ids.contains(&id),
            None => filter.unassigned,
        },
    }
}

fn posted_by(doc: &CostDoc, as_of: &str) -> bool {
    let Some(date) = doc.accounting_date.as_deref() else {
        return false;
    };
    if date > as_of {
        return false;
    }
    if let Some(reversal) = doc.reversal_date.as_deref() {
        if reversal <= as_of {
            return false;
        }
    }
    matches!(doc.state.as_str(), "posted" | "reversed")
}

struct SourceAmount {
    amount: Decimal,
    vertical_id: Option<Uuid>,
    state: String,
    number: String,
}

async fn company_today(pool: &PgPool) -> Result<CivilDate, ApiError> {
    let text: String = sqlx::query_scalar(
        "SELECT (now() AT TIME ZONE business_timezone)::date::text FROM reference_settings",
    )
    .fetch_one(pool)
    .await?;
    CivilDate::parse(&text).ok_or(ApiError::Unavailable)
}

async fn load_property(
    executor: impl sqlx::Executor<'_, Database = sqlx::Postgres>,
    company_id: Uuid,
    property_id: Uuid,
) -> Result<PropertyInfo, ApiError> {
    let row = sqlx::query_as::<_, (String, String, String)>(
        "SELECT property.name,
                COALESCE(category.code, property.code),
                COALESCE(category.name, property.name)
         FROM business_activities property
         LEFT JOIN business_activities category
           ON category.id = property.rental_category_id
          AND category.company_id = property.company_id
         WHERE property.id = $1 AND property.company_id = $2
           AND property.archived_at IS NULL
           AND (
                (
                    property.rental_category_id IS NOT NULL
                    AND category.code IN ('OFFICE_RENT', 'WAREHOUSE_RENT')
                    AND category.rental_category_id IS NULL
                )
                OR (
                    property.rental_category_id IS NULL
                    AND property.code IN ('OFFICE_RENT', 'WAREHOUSE_RENT')
                )
           )",
    )
    .bind(property_id)
    .bind(company_id)
    .fetch_optional(executor)
    .await?
    .ok_or(ApiError::validation(
        "rental_property",
        "Choose Office Rent, Warehouse Rent, or a place under one of them.",
    ))?;
    Ok(PropertyInfo {
        name: row.0,
        category_code: row.1,
        category_name: row.2,
    })
}

async fn load_invoices(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    property_id: Uuid,
    period: &str,
    as_of: &str,
    filter: &RowFilter,
) -> Result<Vec<RentInvoice>, ApiError> {
    let carried = sqlx::query_as::<_, InvoiceSql>(
        "SELECT i.id, COALESCE(i.document_number, '') AS document_number,
                COALESCE(o.name, '') AS party_name, COALESCE(a.unit_label, '') AS unit_label,
                i.subtotal::text AS subtotal, i.total::text AS total, i.vertical_id,
                i.rental_period::text AS period_start, i.rental_period_end::text AS period_end,
                j.accounting_date::text AS accounting_date
         FROM sales_invoices i
         JOIN journals j ON j.id = i.journal_id AND j.state = 'posted'
         LEFT JOIN organizations o ON o.id = i.organization_id
         LEFT JOIN recurring_agreements a
           ON a.company_id = i.company_id AND a.job_id = i.job_id
         WHERE i.company_id = $1 AND i.state = 'issued' AND i.activity_id = $2
           AND i.rental_period IS NOT NULL
           AND i.rental_period <= $3::date AND i.rental_period_end >= $3::date
           AND j.accounting_date <= $4::date",
    )
    .bind(company_id)
    .bind(property_id)
    .bind(period)
    .bind(as_of)
    .fetch_all(&mut **tx)
    .await?;
    let linked = sqlx::query_as::<_, InvoiceSql>(
        "SELECT i.id, COALESCE(i.document_number, '') AS document_number,
                COALESCE(o.name, '') AS party_name, COALESCE(a.unit_label, '') AS unit_label,
                i.subtotal::text AS subtotal, i.total::text AS total, i.vertical_id,
                l.period_start::text AS period_start, l.period_end::text AS period_end,
                j.accounting_date::text AS accounting_date
         FROM rental_income_links l
         JOIN sales_invoices i ON i.id = l.invoice_id
         JOIN journals j ON j.id = i.journal_id AND j.state = 'posted'
         LEFT JOIN organizations o ON o.id = i.organization_id
         LEFT JOIN recurring_agreements a
           ON a.company_id = i.company_id AND a.job_id = i.job_id
         WHERE l.company_id = $1 AND l.released_at IS NULL AND l.property_activity_id = $2
           AND i.rental_period IS NULL AND i.state = 'issued'
           AND l.period_start <= $3::date AND l.period_end >= $3::date
           AND j.accounting_date <= $4::date",
    )
    .bind(company_id)
    .bind(property_id)
    .bind(period)
    .bind(as_of)
    .fetch_all(&mut **tx)
    .await?;
    let mut rows = Vec::new();
    for row in carried.into_iter().chain(linked) {
        if !allowed(row.vertical_id, filter) {
            continue;
        }
        let Some(start) = CivilDate::parse(&row.period_start) else {
            continue;
        };
        let Some(end) = CivilDate::parse(&row.period_end) else {
            continue;
        };
        let Some(accounting) = CivilDate::parse(&row.accounting_date) else {
            continue;
        };
        rows.push(RentInvoice {
            id: row.id,
            number: row.document_number,
            party: row.party_name,
            unit: row.unit_label,
            subtotal: dec(&row.subtotal),
            total: dec(&row.total),
            period_start: start,
            period_end: end,
            accounting_date: accounting,
        });
    }
    Ok(rows)
}

#[derive(sqlx::FromRow)]
struct InvoiceSql {
    id: Uuid,
    document_number: String,
    party_name: String,
    unit_label: String,
    subtotal: String,
    total: String,
    vertical_id: Option<Uuid>,
    period_start: String,
    period_end: String,
    accounting_date: String,
}

struct MoneyRow {
    invoice_id: Uuid,
    amount: Decimal,
    on: String,
    release: Option<String>,
    document_id: Uuid,
    number: String,
}

fn active_on(on: &str, release: Option<&str>, as_of: &str) -> bool {
    on <= as_of && release.is_none_or(|day| day > as_of)
}

fn active_sum(rows: &[MoneyRow], invoice_id: Uuid, as_of: &str) -> Decimal {
    rows.iter()
        .filter(|row| {
            row.invoice_id == invoice_id && active_on(&row.on, row.release.as_deref(), as_of)
        })
        .map(|row| row.amount)
        .sum()
}

struct CreditRow {
    invoice_id: Uuid,
    kind: String,
    net: Decimal,
    on: String,
    reversal: Option<String>,
}

fn signed_credits(rows: &[CreditRow], invoice_id: Uuid, as_of: &str) -> Decimal {
    rows.iter()
        .filter(|row| {
            row.invoice_id == invoice_id
                && row.on.as_str() <= as_of
                && row.reversal.as_deref().is_none_or(|day| day > as_of)
        })
        .map(|row| {
            if row.kind == "credit" {
                -row.net
            } else {
                row.net
            }
        })
        .sum()
}

async fn load_credits(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    invoices: &[Uuid],
) -> Result<Vec<CreditRow>, ApiError> {
    if invoices.is_empty() {
        return Ok(Vec::new());
    }
    let rows = sqlx::query_as::<_, (Uuid, String, String, String, Option<String>)>(
        "SELECT c.source_invoice_id, c.kind, COALESCE(SUM(l.net_amount), 0)::text,
                j.accounting_date::text, c.reversal_date::text
         FROM customer_corrections c
         JOIN customer_correction_lines l ON l.correction_id = c.id
         JOIN journals j ON j.id = c.journal_id AND j.state = 'posted'
         WHERE c.company_id = $1 AND c.source_invoice_id = ANY($2)
         GROUP BY c.source_invoice_id, c.id, c.kind, j.accounting_date, c.reversal_date",
    )
    .bind(company_id)
    .bind(invoices)
    .fetch_all(&mut **tx)
    .await?;
    Ok(rows
        .into_iter()
        .map(|(invoice_id, kind, net, on, reversal)| CreditRow {
            invoice_id,
            kind,
            net: dec(&net),
            on,
            reversal,
        })
        .collect())
}

async fn load_receipts(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    invoices: &[Uuid],
) -> Result<Vec<MoneyRow>, ApiError> {
    if invoices.is_empty() {
        return Ok(Vec::new());
    }
    let rows = sqlx::query_as::<_, (Uuid, String, String, Option<String>, Uuid, String)>(
        "SELECT a.invoice_id, a.amount::text, a.allocation_date::text, a.release_date::text,
                r.id, r.document_number
         FROM receipt_allocations a
         JOIN customer_receipts r ON r.id = a.receipt_id
         WHERE a.company_id = $1 AND a.invoice_id = ANY($2)",
    )
    .bind(company_id)
    .bind(invoices)
    .fetch_all(&mut **tx)
    .await?;
    Ok(rows
        .into_iter()
        .map(
            |(invoice_id, amount, on, release, document_id, number)| MoneyRow {
                invoice_id,
                amount: dec(&amount),
                on,
                release,
                document_id,
                number,
            },
        )
        .collect())
}

async fn load_credit_allocations(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    invoices: &[Uuid],
) -> Result<Vec<MoneyRow>, ApiError> {
    if invoices.is_empty() {
        return Ok(Vec::new());
    }
    let rows = sqlx::query_as::<_, (Uuid, String, String, Option<String>, Uuid)>(
        "SELECT invoice_id, amount::text, allocation_date::text, release_date::text, correction_id
         FROM customer_credit_allocations
         WHERE invoice_id = ANY($1)",
    )
    .bind(invoices)
    .fetch_all(&mut **tx)
    .await?;
    Ok(rows
        .into_iter()
        .map(|(invoice_id, amount, on, release, document_id)| MoneyRow {
            invoice_id,
            amount: dec(&amount),
            on,
            release,
            document_id,
            number: String::new(),
        })
        .collect())
}

async fn load_period_shares(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    property_id: Uuid,
    period: &str,
) -> Result<Vec<ShareRow>, ApiError> {
    let rows = sqlx::query_as::<_, (Uuid, Uuid, String, String, Uuid, String, String)>(
        "SELECT id, property_activity_id, period_start::text, source_kind, source_id, role, amount::text
         FROM rental_cost_shares
         WHERE company_id = $1 AND property_activity_id = $2 AND period_start = $3::date
           AND released_at IS NULL",
    )
    .bind(company_id)
    .bind(property_id)
    .bind(period)
    .fetch_all(&mut **tx)
    .await?;
    Ok(rows.into_iter().map(share_from).collect())
}

async fn load_source_shares(
    executor: impl sqlx::Executor<'_, Database = sqlx::Postgres>,
    company_id: Uuid,
    kind: &str,
    ids: &[Uuid],
) -> Result<Vec<ShareRow>, ApiError> {
    if ids.is_empty() {
        return Ok(Vec::new());
    }
    let rows = sqlx::query_as::<_, (Uuid, Uuid, String, String, Uuid, String, String)>(
        "SELECT id, property_activity_id, period_start::text, source_kind, source_id, role, amount::text
         FROM rental_cost_shares
         WHERE company_id = $1 AND source_kind = $2 AND source_id = ANY($3) AND released_at IS NULL",
    )
    .bind(company_id)
    .bind(kind)
    .bind(ids)
    .fetch_all(executor)
    .await?;
    Ok(rows.into_iter().map(share_from).collect())
}

fn share_from(row: (Uuid, Uuid, String, String, Uuid, String, String)) -> ShareRow {
    ShareRow {
        id: row.0,
        property_id: row.1,
        period: row.2,
        source_kind: row.3,
        source_id: row.4,
        role: row.5,
        amount: dec(&row.6),
    }
}

async fn load_cost_docs(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    kind: &str,
    ids: &[Uuid],
) -> Result<Vec<(Uuid, CostDoc)>, ApiError> {
    let rows = match kind {
        "supplier_bill" => sqlx::query_as::<
            _,
            (
                Uuid,
                Option<Uuid>,
                String,
                Option<String>,
                Option<String>,
                String,
                String,
                String,
            ),
        >(
            "SELECT b.id, b.vertical_id, b.state, j.accounting_date::text, NULL::text,
                        b.total::text, b.supplier_name, COALESCE(b.document_number, '')
                 FROM supplier_bills b
                 LEFT JOIN journals j ON j.id = b.journal_id
                 WHERE b.company_id = $1 AND b.id = ANY($2)",
        )
        .bind(company_id)
        .bind(ids)
        .fetch_all(&mut **tx)
        .await?
        .into_iter()
        .map(|row| {
            (
                row.0,
                doc_from(row.1, row.2, row.3, row.4, row.5, row.6, row.7, "bill", 1),
            )
        })
        .collect(),
        "direct_expense" => sqlx::query_as::<
            _,
            (
                Uuid,
                Option<Uuid>,
                String,
                Option<String>,
                Option<String>,
                String,
                String,
                String,
                String,
            ),
        >(
            "SELECT x.id, x.vertical_id, x.state, j.accounting_date::text, x.reversal_date::text,
                        x.total::text, x.payee_name, COALESCE(x.document_number, ''), x.settlement
                 FROM direct_expenses x
                 LEFT JOIN journals j ON j.id = x.journal_id
                 WHERE x.company_id = $1 AND x.id = ANY($2)",
        )
        .bind(company_id)
        .bind(ids)
        .fetch_all(&mut **tx)
        .await?
        .into_iter()
        .map(|row| {
            (
                row.0,
                doc_from(row.1, row.2, row.3, row.4, row.5, row.6, row.7, &row.8, 1),
            )
        })
        .collect(),
        _ => sqlx::query_as::<
            _,
            (
                Uuid,
                Option<Uuid>,
                String,
                Option<String>,
                Option<String>,
                String,
                String,
                String,
                String,
            ),
        >(
            "SELECT c.id, c.vertical_id, c.state, j.accounting_date::text, c.reversal_date::text,
                        c.total::text, c.supplier_name, c.document_number, c.kind
                 FROM supplier_corrections c
                 LEFT JOIN journals j ON j.id = c.journal_id
                 WHERE c.company_id = $1 AND c.id = ANY($2)",
        )
        .bind(company_id)
        .bind(ids)
        .fetch_all(&mut **tx)
        .await?
        .into_iter()
        .map(|row| {
            let sign = if row.8 == "credit" { -1 } else { 1 };
            (
                row.0,
                doc_from(
                    row.1,
                    row.2,
                    row.3,
                    row.4,
                    row.5,
                    row.6,
                    row.7,
                    "correction",
                    sign,
                ),
            )
        })
        .collect(),
    };
    Ok(rows)
}

fn doc_from(
    vertical_id: Option<Uuid>,
    state: String,
    accounting_date: Option<String>,
    reversal_date: Option<String>,
    total: String,
    party: String,
    number: String,
    settlement: &str,
    sign: i32,
) -> CostDoc {
    CostDoc {
        vertical_id,
        state,
        accounting_date,
        reversal_date,
        total: dec(&total),
        party,
        number,
        settlement: settlement.to_owned(),
        sign,
    }
}

struct PaymentRow {
    amount: Decimal,
    on: String,
    release: Option<String>,
    document_id: Uuid,
    number: String,
}

async fn load_payments(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    kind: &str,
    source_id: Uuid,
) -> Result<Vec<PaymentRow>, ApiError> {
    if kind == "supplier_correction" {
        return Ok(Vec::new());
    }
    let rows = if kind == "supplier_bill" {
        sqlx::query_as::<_, (String, String, Option<String>, Uuid, String)>(
            "SELECT a.amount::text, a.allocation_date::text, a.release_date::text, p.id, p.document_number
             FROM supplier_payment_allocations a
             JOIN supplier_payments p ON p.id = a.payment_id
             WHERE a.company_id = $1 AND a.bill_id = $2",
        )
        .bind(company_id)
        .bind(source_id)
        .fetch_all(&mut **tx)
        .await?
    } else {
        sqlx::query_as::<_, (String, String, Option<String>, Uuid, String)>(
            "SELECT a.amount::text, a.allocation_date::text, a.release_date::text, p.id, p.document_number
             FROM supplier_payment_allocations a
             JOIN supplier_payments p ON p.id = a.payment_id
             WHERE a.company_id = $1 AND a.expense_id = $2",
        )
        .bind(company_id)
        .bind(source_id)
        .fetch_all(&mut **tx)
        .await?
    };
    Ok(rows
        .into_iter()
        .map(|(amount, on, release, document_id, number)| PaymentRow {
            amount: dec(&amount),
            on,
            release,
            document_id,
            number,
        })
        .collect())
}

async fn load_source(
    pool: &PgPool,
    company_id: Uuid,
    kind: &str,
    source_id: Uuid,
) -> Result<SourceAmount, ApiError> {
    let row = match kind {
        "supplier_bill" => {
            sqlx::query_as::<_, (String, Option<Uuid>, String, String)>(
                "SELECT COALESCE((
                    SELECT SUM(CASE WHEN l.classification = 'asset' THEN 0
                        WHEN l.recoverable THEN l.net_amount ELSE l.line_total END)
                    FROM supplier_bill_lines l WHERE l.bill_id = b.id
                ), 0)::text,
                b.vertical_id, b.state, COALESCE(b.document_number, '')
             FROM supplier_bills b
             WHERE b.company_id = $1 AND b.id = $2",
            )
            .bind(company_id)
            .bind(source_id)
            .fetch_optional(pool)
            .await?
        }
        "direct_expense" => {
            sqlx::query_as::<_, (String, Option<Uuid>, String, String)>(
                "SELECT COALESCE((
                    SELECT SUM(CASE WHEN l.classification = 'asset' THEN 0
                        WHEN l.recoverable THEN l.net_amount ELSE l.line_total END)
                    FROM direct_expense_lines l WHERE l.expense_id = x.id
                ), 0)::text,
                x.vertical_id, x.state, COALESCE(x.document_number, '')
             FROM direct_expenses x
             WHERE x.company_id = $1 AND x.id = $2",
            )
            .bind(company_id)
            .bind(source_id)
            .fetch_optional(pool)
            .await?
        }
        _ => {
            sqlx::query_as::<_, (String, Option<Uuid>, String, String)>(
                "SELECT COALESCE((
                    SELECT SUM(CASE WHEN l.classification = 'asset' THEN 0 ELSE l.cost_amount END)
                    FROM supplier_correction_lines l WHERE l.correction_id = c.id
                ), 0)::text,
                c.vertical_id, c.state, c.document_number
             FROM supplier_corrections c
             WHERE c.company_id = $1 AND c.id = $2",
            )
            .bind(company_id)
            .bind(source_id)
            .fetch_optional(pool)
            .await?
        }
    };
    let Some((amount, vertical_id, state, number)) = row else {
        return Err(ApiError::NotFound);
    };
    Ok(SourceAmount {
        amount: dec(&amount),
        vertical_id,
        state,
        number,
    })
}

async fn lock_source(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    kind: &str,
    source_id: Uuid,
) -> Result<SourceAmount, ApiError> {
    let locked =
        match kind {
            "supplier_bill" => {
                sqlx::query(
                    "SELECT id FROM supplier_bills WHERE company_id = $1 AND id = $2 FOR UPDATE",
                )
                .bind(company_id)
                .bind(source_id)
                .execute(&mut **tx)
                .await?
            }
            "direct_expense" => {
                sqlx::query(
                    "SELECT id FROM direct_expenses WHERE company_id = $1 AND id = $2 FOR UPDATE",
                )
                .bind(company_id)
                .bind(source_id)
                .execute(&mut **tx)
                .await?
            }
            _ => sqlx::query(
                "SELECT id FROM supplier_corrections WHERE company_id = $1 AND id = $2 FOR UPDATE",
            )
            .bind(company_id)
            .bind(source_id)
            .execute(&mut **tx)
            .await?,
        };
    if locked.rows_affected() == 0 {
        return Err(ApiError::NotFound);
    }
    load_source_tx(tx, company_id, kind, source_id).await
}

async fn load_source_tx(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    kind: &str,
    source_id: Uuid,
) -> Result<SourceAmount, ApiError> {
    // The header is already locked. Reuse the same amount query on the transaction.
    let row = match kind {
        "supplier_bill" => {
            source_amount_query(
                "SELECT COALESCE((
                    SELECT SUM(CASE WHEN l.classification = 'asset' THEN 0
                        WHEN l.recoverable THEN l.net_amount ELSE l.line_total END)
                    FROM supplier_bill_lines l WHERE l.bill_id = b.id
                ), 0)::text,
                b.vertical_id, b.state, COALESCE(b.document_number, '')
             FROM supplier_bills b
             WHERE b.company_id = $1 AND b.id = $2",
                &mut **tx,
                company_id,
                source_id,
            )
            .await?
        }
        "direct_expense" => {
            source_amount_query(
                "SELECT COALESCE((
                    SELECT SUM(CASE WHEN l.classification = 'asset' THEN 0
                        WHEN l.recoverable THEN l.net_amount ELSE l.line_total END)
                    FROM direct_expense_lines l WHERE l.expense_id = x.id
                ), 0)::text,
                x.vertical_id, x.state, COALESCE(x.document_number, '')
             FROM direct_expenses x
             WHERE x.company_id = $1 AND x.id = $2",
                &mut **tx,
                company_id,
                source_id,
            )
            .await?
        }
        _ => {
            source_amount_query(
                "SELECT COALESCE((
                    SELECT SUM(CASE WHEN l.classification = 'asset' THEN 0 ELSE l.cost_amount END)
                    FROM supplier_correction_lines l WHERE l.correction_id = c.id
                ), 0)::text,
                c.vertical_id, c.state, c.document_number
             FROM supplier_corrections c
             WHERE c.company_id = $1 AND c.id = $2",
                &mut **tx,
                company_id,
                source_id,
            )
            .await?
        }
    };
    row.ok_or(ApiError::NotFound)
}

async fn source_amount_query<'e, E>(
    sql: &'static str,
    executor: E,
    company_id: Uuid,
    source_id: Uuid,
) -> Result<Option<SourceAmount>, ApiError>
where
    E: sqlx::Executor<'e, Database = sqlx::Postgres>,
{
    let row = sqlx::query_as::<_, (String, Option<Uuid>, String, String)>(sql)
        .bind(company_id)
        .bind(source_id)
        .fetch_optional(executor)
        .await?;
    Ok(
        row.map(|(amount, vertical_id, state, number)| SourceAmount {
            amount: dec(&amount),
            vertical_id,
            state,
            number,
        }),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn splits_an_uneven_bhd_amount_without_losing_a_fil() {
        let parts = split_amount(dec("100.000"), 3);
        assert_eq!(parts, vec![dec("33.333"), dec("33.333"), dec("33.334")]);
        let paid = allocate_weighted(
            dec("500.000"),
            &[dec("166.667"), dec("166.667"), dec("166.666")],
        );
        assert_eq!(paid.iter().copied().sum::<Decimal>(), dec("500.000"));
        assert_eq!(paid[0] + paid[1] + paid[2], dec("500.000"));
    }

    #[test]
    fn a_reversal_on_the_as_of_date_is_no_longer_active() {
        assert!(active_on("2026-12-20", None, "2026-12-31"));
        assert!(active_on("2026-12-20", Some("2027-01-05"), "2026-12-31"));
        assert!(!active_on("2026-12-20", Some("2026-12-31"), "2026-12-31"));
        assert!(!active_on("2027-01-15", None, "2026-12-31"));
    }
}
