//! Customer receivables as of a date: every issued invoice, receivable party
//! opening, and additional charge with what was settled by that date, plus
//! each customer's unapplied receipts and credit notes.
//!
//! The open amounts come from `invoice_open_as_of` and the same allocation
//! and release dates the statements and aging use, so a payment, credit, or
//! release after the as-of date does not change an earlier report. Rows,
//! totals, buckets, customer summaries, and full exports are all computed by
//! `load` below from one query, and the open items less unapplied receipts
//! and credits equal the customer subledger of the receivables
//! reconciliation.

use std::str::FromStr;

use axum::extract::{Path, Query, State};
use axum::routing::get;
use axum::{Json, Router};
use rust_decimal::Decimal;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sqlx::PgPool;
use uuid::Uuid;

use crate::access::{self, RowFilter, View};
use crate::api_error::{ApiError, optional_date};
use crate::extract::CurrentAccount;
use crate::money::format_bhd;
use crate::state::ApiState;

pub fn routes() -> Router<ApiState> {
    Router::new()
        .route(
            "/companies/{company_id}/receivables/register",
            get(register),
        )
        .route(
            "/companies/{company_id}/receivables/customers",
            get(customers),
        )
}

const ITEMS: &str = r#"
SELECT 'sales_invoice'::text AS kind, i.id, COALESCE(i.document_number, '') AS number,
       i.organization_id, CASE WHEN i.customer_name = '' THEN o.name ELSE i.customer_name END AS customer,
       i.invoice_date::text AS document_date, i.due_date::text AS due_date,
       ($2::date - i.due_date) AS days_past_due,
       i.total::text AS total, invoice_open_as_of(i.id, $2::date)::text AS open,
       COALESCE(i.reference, '') AS reference, u.username AS responsible, jb.code AS job_code
FROM sales_invoices i
JOIN organizations o ON o.id = i.organization_id
LEFT JOIN users u ON u.id = i.responsible_user_id
LEFT JOIN jobs jb ON jb.id = i.job_id
WHERE i.company_id = $1 AND i.state = 'issued' AND i.invoice_date <= $2::date
  AND ($3::uuid IS NULL OR i.organization_id = $3)
  AND ($4::uuid[] IS NULL OR i.vertical_id = ANY($4::uuid[]) OR ($5::boolean AND i.vertical_id IS NULL))
UNION ALL
SELECT 'party_opening', p.id, p.document_number, p.organization_id, o.name,
       p.document_date::text, p.due_date::text, ($2::date - p.due_date),
       p.amount::text,
       (p.amount - COALESCE((
           SELECT SUM(a.amount) FROM receipt_allocations a
           WHERE a.opening_id = p.id AND a.allocation_date <= $2::date
             AND (a.release_date IS NULL OR a.release_date > $2::date)
       ), 0))::text,
       COALESCE(p.reference, ''), NULL, NULL
FROM party_openings p
JOIN organizations o ON o.id = p.organization_id
WHERE p.company_id = $1 AND p.kind = 'receivable' AND p.document_date <= $2::date
  AND (p.reversal_date IS NULL OR p.reversal_date > $2::date)
  AND ($3::uuid IS NULL OR p.organization_id = $3)
  AND ($4::uuid[] IS NULL OR p.vertical_id = ANY($4::uuid[]) OR ($5::boolean AND p.vertical_id IS NULL))
UNION ALL
SELECT 'customer_charge', c.id, c.document_number, c.organization_id, o.name,
       c.correction_date::text, NULL::text, NULL::int,
       c.total::text,
       (c.total - COALESCE((
           SELECT SUM(a.amount) FROM receipt_allocations a
           WHERE a.correction_id = c.id AND a.allocation_date <= $2::date
             AND (a.release_date IS NULL OR a.release_date > $2::date)
       ), 0))::text,
       COALESCE(c.reference, ''), NULL, NULL
FROM customer_corrections c
JOIN organizations o ON o.id = c.organization_id
WHERE c.company_id = $1 AND c.kind = 'additional_charge' AND c.correction_date <= $2::date
  AND (c.reversal_date IS NULL OR c.reversal_date > $2::date)
  AND ($3::uuid IS NULL OR c.organization_id = $3)
  AND ($4::uuid[] IS NULL OR c.vertical_id = ANY($4::uuid[]) OR ($5::boolean AND c.vertical_id IS NULL))
"#;

/// Receipts and credit notes not yet applied, per customer, as of `$2`.
const UNAPPLIED: &str = r#"
SELECT r.organization_id, o.name, 'receipt'::text AS kind,
       COALESCE(SUM(r.amount - COALESCE((
           SELECT SUM(a.amount) FROM receipt_allocations a
           WHERE a.receipt_id = r.id AND a.allocation_date <= $2::date
             AND (a.release_date IS NULL OR a.release_date > $2::date)
       ), 0) - COALESCE((
           SELECT SUM(a.amount) FROM customer_refund_applications a
           JOIN customer_refunds f ON f.id = a.refund_id
           WHERE a.receipt_id = r.id AND f.refund_date <= $2::date
             AND (f.reversal_date IS NULL OR f.reversal_date > $2::date)
             AND (a.release_date IS NULL OR a.release_date > $2::date)
       ), 0)), 0)::text AS amount
FROM customer_receipts r
JOIN organizations o ON o.id = r.organization_id
WHERE r.company_id = $1 AND r.receipt_date <= $2::date
  AND (r.reversal_date IS NULL OR r.reversal_date > $2::date)
  AND ($3::uuid IS NULL OR r.organization_id = $3)
  AND ($4::uuid[] IS NULL OR r.vertical_id = ANY($4::uuid[]) OR ($5::boolean AND r.vertical_id IS NULL))
GROUP BY r.organization_id, o.name
UNION ALL
SELECT c.organization_id, o.name, 'credit',
       COALESCE(SUM(c.total - COALESCE((
           SELECT SUM(a.amount) FROM customer_credit_allocations a
           WHERE a.correction_id = c.id AND a.allocation_date <= $2::date
             AND (a.release_date IS NULL OR a.release_date > $2::date)
       ), 0) - COALESCE((
           SELECT SUM(a.amount) FROM customer_refund_applications a
           JOIN customer_refunds f ON f.id = a.refund_id
           WHERE a.correction_id = c.id AND f.refund_date <= $2::date
             AND (f.reversal_date IS NULL OR f.reversal_date > $2::date)
             AND (a.release_date IS NULL OR a.release_date > $2::date)
       ), 0)), 0)::text
FROM customer_corrections c
JOIN organizations o ON o.id = c.organization_id
WHERE c.company_id = $1 AND c.kind = 'credit' AND c.correction_date <= $2::date
  AND (c.reversal_date IS NULL OR c.reversal_date > $2::date)
  AND ($3::uuid IS NULL OR c.organization_id = $3)
  AND ($4::uuid[] IS NULL OR c.vertical_id = ANY($4::uuid[]) OR ($5::boolean AND c.vertical_id IS NULL))
GROUP BY c.organization_id, o.name
"#;

#[derive(sqlx::FromRow)]
struct ItemRow {
    kind: String,
    id: Uuid,
    number: String,
    organization_id: Uuid,
    customer: String,
    document_date: String,
    due_date: Option<String>,
    days_past_due: Option<i32>,
    total: String,
    open: String,
    reference: String,
    responsible: Option<String>,
    job_code: Option<String>,
}

#[derive(Serialize, Clone)]
struct Item {
    kind: String,
    id: Uuid,
    document_number: String,
    organization_id: Uuid,
    customer: String,
    document_date: String,
    due_date: Option<String>,
    total: String,
    paid: String,
    outstanding: String,
    payment_status: &'static str,
    due_status: Option<&'static str>,
    days_overdue: i32,
    bucket: Option<&'static str>,
    reference: String,
    responsible: Option<String>,
    job_code: Option<String>,
    #[serde(skip)]
    open: Decimal,
    #[serde(skip)]
    amount: Decimal,
}

fn money(text: &str) -> Decimal {
    Decimal::from_str(text).unwrap_or(Decimal::ZERO)
}

impl Item {
    fn from_row(row: ItemRow) -> Self {
        let total = money(&row.total);
        let open = money(&row.open);
        let payment_status = if open <= Decimal::ZERO {
            "paid"
        } else if open < total {
            "partly_paid"
        } else {
            "not_paid"
        };
        let days = row.days_past_due.unwrap_or(0);
        let (due_status, bucket) = due_bucket(open > Decimal::ZERO, row.due_date.is_some(), days);
        Self {
            kind: row.kind,
            id: row.id,
            document_number: row.number,
            organization_id: row.organization_id,
            customer: row.customer,
            document_date: row.document_date,
            due_date: row.due_date,
            total: format_bhd(total),
            paid: format_bhd(total - open.max(Decimal::ZERO)),
            outstanding: format_bhd(open.max(Decimal::ZERO)),
            payment_status,
            due_status,
            days_overdue: if due_status == Some("overdue") {
                days
            } else {
                0
            },
            bucket,
            reference: row.reference,
            responsible: row.responsible,
            job_code: row.job_code,
            open: open.max(Decimal::ZERO),
            amount: total,
        }
    }
}

#[derive(Deserialize)]
struct RegisterQuery {
    vertical: Option<String>,
    as_of: Option<String>,
    status: Option<String>,
    bucket: Option<String>,
    search: Option<String>,
    organization_id: Option<Uuid>,
    sort: Option<String>,
    offset: Option<usize>,
    limit: Option<usize>,
    #[serde(default)]
    all: bool,
}

const STATUSES: [&str; 8] = [
    "all",
    "open",
    "overdue",
    "not_due",
    "no_due_date",
    "paid",
    "partly_paid",
    "not_paid",
];
const BUCKETS: [&str; 6] = [
    "current",
    "days_1_30",
    "days_31_60",
    "days_61_90",
    "days_over_90",
    "no_due_date",
];

struct Loaded {
    as_of: String,
    items: Vec<Item>,
    unapplied: Vec<(Uuid, String, String, Decimal)>,
    view: View,
}

fn needle(value: Option<&str>) -> Option<String> {
    value
        .map(str::trim)
        .filter(|text| !text.is_empty())
        .map(|text| text.chars().take(80).collect::<String>().to_lowercase())
}

async fn load(
    pool: &PgPool,
    company_id: Uuid,
    filter: RowFilter,
    view: View,
    as_of: Option<&str>,
    organization_id: Option<Uuid>,
) -> Result<Loaded, ApiError> {
    let as_of = match optional_date(as_of)? {
        Some(date) => date,
        None => {
            sqlx::query_scalar::<_, String>("SELECT CURRENT_DATE::text")
                .fetch_one(pool)
                .await?
        }
    };
    let rows = sqlx::query_as::<_, ItemRow>(ITEMS)
        .bind(company_id)
        .bind(&as_of)
        .bind(organization_id)
        .bind(filter.ids.as_deref())
        .bind(filter.unassigned)
        .fetch_all(pool)
        .await?;
    let unapplied = sqlx::query_as::<_, (Uuid, String, String, String)>(UNAPPLIED)
        .bind(company_id)
        .bind(&as_of)
        .bind(organization_id)
        .bind(filter.ids.as_deref())
        .bind(filter.unassigned)
        .fetch_all(pool)
        .await?
        .into_iter()
        .map(|(id, name, kind, amount)| (id, name, kind, money(&amount)))
        .filter(|row| row.3 != Decimal::ZERO)
        .collect();
    Ok(Loaded {
        as_of,
        items: rows.into_iter().map(Item::from_row).collect(),
        unapplied,
        view,
    })
}

fn matches(item: &Item, status: &str, bucket: Option<&str>, search: Option<&str>) -> bool {
    let status_ok = match status {
        "all" => true,
        "open" => item.open > Decimal::ZERO,
        "overdue" | "not_due" | "no_due_date" => item.due_status == Some(status),
        _ => item.payment_status == status,
    };
    let bucket_ok = bucket.is_none() || item.bucket == bucket;
    let search_ok = search.is_none_or(|needle| {
        [
            item.document_number.as_str(),
            item.customer.as_str(),
            item.reference.as_str(),
            item.job_code.as_deref().unwrap_or(""),
            item.responsible.as_deref().unwrap_or(""),
        ]
        .iter()
        .any(|field| field.to_lowercase().contains(needle))
    });
    status_ok && bucket_ok && search_ok
}

#[derive(Default)]
struct Totals {
    count: usize,
    total: Decimal,
    outstanding: Decimal,
    overdue: Decimal,
    not_due: Decimal,
    no_due_date: Decimal,
    overdue_count: usize,
    no_due_date_count: usize,
    buckets: [Decimal; 6],
}

impl Totals {
    fn add(&mut self, item: &Item) {
        self.count += 1;
        self.total += item.amount;
        self.outstanding += item.open;
        match item.due_status {
            Some("overdue") => {
                self.overdue += item.open;
                self.overdue_count += 1;
            }
            Some("not_due") => self.not_due += item.open,
            Some("no_due_date") => {
                self.no_due_date += item.open;
                self.no_due_date_count += 1;
            }
            _ => {}
        }
        if let Some(bucket) = item.bucket
            && let Some(index) = BUCKETS.iter().position(|name| *name == bucket)
        {
            self.buckets[index] += item.open;
        }
    }

    fn json(&self) -> Value {
        json!({
            "count": self.count,
            "total": format_bhd(self.total),
            "paid": format_bhd(self.total - self.outstanding),
            "outstanding": format_bhd(self.outstanding),
            "overdue": format_bhd(self.overdue),
            "overdue_count": self.overdue_count,
            "not_due": format_bhd(self.not_due),
            "no_due_date": format_bhd(self.no_due_date),
            "no_due_date_count": self.no_due_date_count,
            "buckets": {
                "current": format_bhd(self.buckets[0]),
                "days_1_30": format_bhd(self.buckets[1]),
                "days_31_60": format_bhd(self.buckets[2]),
                "days_61_90": format_bhd(self.buckets[3]),
                "days_over_90": format_bhd(self.buckets[4]),
                "no_due_date": format_bhd(self.buckets[5]),
            },
        })
    }
}

fn status_of(value: Option<&str>) -> Result<&str, ApiError> {
    match value.map(str::trim) {
        None | Some("") => Ok("all"),
        Some(status) => STATUSES
            .iter()
            .find(|name| **name == status)
            .copied()
            .ok_or(ApiError::validation(
                "receivable_status",
                "Choose a payment status from the list.",
            )),
    }
}

/// The payment state and age group of one open item. Days count from the
/// due date to the as-of date, so an item due on the as-of date is current.
fn due_bucket(
    open: bool,
    has_due_date: bool,
    days_past_due: i32,
) -> (Option<&'static str>, Option<&'static str>) {
    if !open {
        (None, None)
    } else if !has_due_date {
        (Some("no_due_date"), Some("no_due_date"))
    } else if days_past_due > 0 {
        let bucket = if days_past_due <= 30 {
            "days_1_30"
        } else if days_past_due <= 60 {
            "days_31_60"
        } else if days_past_due <= 90 {
            "days_61_90"
        } else {
            "days_over_90"
        };
        (Some("overdue"), Some(bucket))
    } else {
        (Some("not_due"), Some("current"))
    }
}

fn bucket_of(value: Option<&str>) -> Result<Option<&str>, ApiError> {
    match value.map(str::trim) {
        None | Some("") | Some("all") => Ok(None),
        Some(bucket) => BUCKETS
            .iter()
            .find(|name| **name == bucket)
            .copied()
            .map(Some)
            .ok_or(ApiError::validation(
                "receivable_bucket",
                "Choose an age group from the list.",
            )),
    }
}

/// The open items less unapplied receipts and credits, set beside the
/// customer subledger and the receivables control account of the ledger.
/// Only available where the ledger report itself is.
async fn reconciliation(
    pool: &PgPool,
    company_id: Uuid,
    scope: &access::Scope,
    loaded: &Loaded,
) -> Result<Value, ApiError> {
    let Ok((filter, _)) = scope.report_filter(loaded.view) else {
        return Ok(Value::Null);
    };
    let open_items: Decimal = loaded.items.iter().map(|item| item.open).sum();
    let receipts: Decimal = loaded
        .unapplied
        .iter()
        .filter(|row| row.2 == "receipt")
        .map(|row| row.3)
        .sum();
    let credits: Decimal = loaded
        .unapplied
        .iter()
        .filter(|row| row.2 == "credit")
        .map(|row| row.3)
        .sum();
    let balance = open_items - receipts - credits;
    let ledger = match crate::sales::reconciliation(pool, company_id, &loaded.as_of, &filter).await
    {
        Ok(ledger) => ledger,
        Err(crate::ledger::LedgerError::Validation(..)) => return Ok(Value::Null),
        Err(error) => return Err(error.into()),
    };
    let subledger = money(&ledger.customer_subledger_total);
    Ok(json!({
        "open_items": format_bhd(open_items),
        "unapplied_receipts": format_bhd(receipts),
        "unapplied_credits": format_bhd(credits),
        "customer_balance": format_bhd(balance),
        "customer_subledger": ledger.customer_subledger_total,
        "control_balance": ledger.control_balance,
        "unassigned_balance": ledger.unassigned_balance,
        "matches_subledger": balance == subledger,
    }))
}

async fn register(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<RegisterQuery>,
) -> Result<Json<Value>, ApiError> {
    let scope = access::scope(&state.pool, account.id, company_id, "read_ledger").await?;
    let view = View::parse(query.vertical.as_deref())?;
    let filter = scope.list_filter(view)?;
    let status = status_of(query.status.as_deref())?;
    let bucket = bucket_of(query.bucket.as_deref())?;
    let search = needle(query.search.as_deref());
    let loaded = load(
        &state.pool,
        company_id,
        filter,
        view,
        query.as_of.as_deref(),
        query.organization_id,
    )
    .await?;
    let mut rows: Vec<&Item> = loaded
        .items
        .iter()
        .filter(|item| matches(item, status, bucket, search.as_deref()))
        .collect();
    match query.sort.as_deref().unwrap_or("due_date") {
        "document_date" => rows.sort_by(|a, b| {
            (&b.document_date, &b.document_number).cmp(&(&a.document_date, &a.document_number))
        }),
        "number" => rows.sort_by(|a, b| a.document_number.cmp(&b.document_number)),
        "customer" => rows.sort_by(|a, b| {
            (a.customer.to_lowercase(), &a.due_date).cmp(&(b.customer.to_lowercase(), &b.due_date))
        }),
        "outstanding" => rows.sort_by(|a, b| {
            b.open
                .cmp(&a.open)
                .then(a.document_number.cmp(&b.document_number))
        }),
        "days_overdue" => rows.sort_by(|a, b| {
            b.days_overdue
                .cmp(&a.days_overdue)
                .then(a.document_number.cmp(&b.document_number))
        }),
        "due_date" => rows.sort_by(|a, b| {
            (a.due_date.is_none(), &a.due_date, &a.document_number).cmp(&(
                b.due_date.is_none(),
                &b.due_date,
                &b.document_number,
            ))
        }),
        _ => {
            return Err(ApiError::validation(
                "receivable_sort",
                "Choose a sort order from the list.",
            ));
        }
    }
    let mut totals = Totals::default();
    for item in &rows {
        totals.add(item);
    }
    let (offset, limit) = if query.all {
        if rows.len() > 10_000 {
            return Err(ApiError::validation(
                "export_too_large",
                "Narrow the report before exporting more than 10000 lines.",
            ));
        }
        (0, rows.len())
    } else {
        (
            query.offset.unwrap_or(0),
            query.limit.unwrap_or(50).clamp(1, 200),
        )
    };
    let page: Vec<Item> = rows
        .iter()
        .skip(offset)
        .take(limit)
        .map(|item| (*item).clone())
        .collect();
    let unfiltered = status == "all" && bucket.is_none() && search.is_none();
    let reconciliation = if unfiltered {
        reconciliation(&state.pool, company_id, &scope, &loaded).await?
    } else {
        Value::Null
    };
    let scope_note = scope.list_scope(loaded.view);
    Ok(Json(json!({
        "as_of": loaded.as_of,
        "rows": page,
        "offset": offset,
        "total_rows": rows.len(),
        "totals": totals.json(),
        "reconciliation": reconciliation,
        "scope": scope_note,
        "note": "Amounts are as of the chosen date: later payments, credits, and releases are not counted. Additional charges have no due date and are shown under No due date, not as overdue.",
    })))
}

#[derive(Deserialize)]
struct CustomerQuery {
    vertical: Option<String>,
    as_of: Option<String>,
    status: Option<String>,
    search: Option<String>,
    sort: Option<String>,
}

#[derive(Default)]
struct CustomerSummary {
    name: String,
    totals: Totals,
    oldest_due: Option<String>,
    unapplied_receipts: Decimal,
    unapplied_credits: Decimal,
}

async fn customers(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<CustomerQuery>,
) -> Result<Json<Value>, ApiError> {
    let scope = access::scope(&state.pool, account.id, company_id, "read_ledger").await?;
    let view = View::parse(query.vertical.as_deref())?;
    let filter = scope.list_filter(view)?;
    let loaded = load(
        &state.pool,
        company_id,
        filter,
        view,
        query.as_of.as_deref(),
        None,
    )
    .await?;
    let mut by_customer: std::collections::BTreeMap<Uuid, CustomerSummary> = Default::default();
    for item in loaded.items.iter().filter(|item| item.open > Decimal::ZERO) {
        let entry = by_customer.entry(item.organization_id).or_default();
        entry.name = item.customer.clone();
        entry.totals.add(item);
        if item.due_status == Some("overdue") || item.due_status == Some("not_due") {
            let due = item.due_date.clone();
            if entry.oldest_due.is_none() || due < entry.oldest_due {
                entry.oldest_due = due;
            }
        }
    }
    for (id, name, kind, amount) in &loaded.unapplied {
        let entry = by_customer.entry(*id).or_default();
        if entry.name.is_empty() {
            entry.name = name.clone();
        }
        if kind == "receipt" {
            entry.unapplied_receipts += *amount;
        } else {
            entry.unapplied_credits += *amount;
        }
    }
    let search = needle(query.search.as_deref());
    let status = match query.status.as_deref().map(str::trim) {
        None | Some("") | Some("all") => "all",
        Some("open") => "open",
        Some("overdue") => "overdue",
        Some("credit") => "credit",
        Some(_) => {
            return Err(ApiError::validation(
                "receivable_status",
                "Choose a payment status from the list.",
            ));
        }
    };
    let mut rows: Vec<(Uuid, CustomerSummary)> = by_customer
        .into_iter()
        .filter(|(_, row)| {
            search
                .as_deref()
                .is_none_or(|needle| row.name.to_lowercase().contains(needle))
        })
        .filter(|(_, row)| {
            let balance = row.totals.outstanding - row.unapplied_receipts - row.unapplied_credits;
            match status {
                "open" => row.totals.outstanding > Decimal::ZERO,
                "overdue" => row.totals.overdue > Decimal::ZERO,
                "credit" => balance < Decimal::ZERO,
                _ => true,
            }
        })
        .collect();
    match query.sort.as_deref().unwrap_or("outstanding") {
        "outstanding" => rows.sort_by(|a, b| {
            b.1.totals
                .outstanding
                .cmp(&a.1.totals.outstanding)
                .then(a.1.name.cmp(&b.1.name))
        }),
        "overdue" => rows.sort_by(|a, b| {
            b.1.totals
                .overdue
                .cmp(&a.1.totals.overdue)
                .then(a.1.name.cmp(&b.1.name))
        }),
        "name" => rows.sort_by_key(|row| row.1.name.to_lowercase()),
        _ => {
            return Err(ApiError::validation(
                "receivable_sort",
                "Choose a sort order from the list.",
            ));
        }
    }
    let mut grand = Totals::default();
    let mut receipts = Decimal::ZERO;
    let mut credits = Decimal::ZERO;
    let customers: Vec<Value> = rows
        .iter()
        .map(|(id, row)| {
            for item in loaded
                .items
                .iter()
                .filter(|item| item.organization_id == *id && item.open > Decimal::ZERO)
            {
                grand.add(item);
            }
            receipts += row.unapplied_receipts;
            credits += row.unapplied_credits;
            let mut value = row.totals.json();
            value["organization_id"] = json!(id);
            value["customer"] = json!(row.name);
            value["oldest_due_date"] = json!(row.oldest_due);
            value["unapplied_receipts"] = json!(format_bhd(row.unapplied_receipts));
            value["unapplied_credits"] = json!(format_bhd(row.unapplied_credits));
            value["balance"] = json!(format_bhd(
                row.totals.outstanding - row.unapplied_receipts - row.unapplied_credits
            ));
            value
        })
        .collect();
    let mut totals = grand.json();
    totals["unapplied_receipts"] = json!(format_bhd(receipts));
    totals["unapplied_credits"] = json!(format_bhd(credits));
    totals["balance"] = json!(format_bhd(grand.outstanding - receipts - credits));
    let reconciliation = if status == "all" && search.is_none() {
        reconciliation(&state.pool, company_id, &scope, &loaded).await?
    } else {
        Value::Null
    };
    Ok(Json(json!({
        "as_of": loaded.as_of,
        "customers": customers,
        "totals": totals,
        "reconciliation": reconciliation,
        "scope": scope.list_scope(loaded.view),
    })))
}

#[cfg(test)]
mod tests {
    use super::due_bucket;

    #[test]
    fn age_groups_break_at_thirty_sixty_and_ninety_days() {
        let overdue = |days| due_bucket(true, true, days);
        assert_eq!(overdue(-5), (Some("not_due"), Some("current")));
        assert_eq!(overdue(0), (Some("not_due"), Some("current")));
        assert_eq!(overdue(1), (Some("overdue"), Some("days_1_30")));
        assert_eq!(overdue(30), (Some("overdue"), Some("days_1_30")));
        assert_eq!(overdue(31), (Some("overdue"), Some("days_31_60")));
        assert_eq!(overdue(60), (Some("overdue"), Some("days_31_60")));
        assert_eq!(overdue(61), (Some("overdue"), Some("days_61_90")));
        assert_eq!(overdue(90), (Some("overdue"), Some("days_61_90")));
        assert_eq!(overdue(91), (Some("overdue"), Some("days_over_90")));
    }

    #[test]
    fn missing_due_dates_and_settled_items_stay_out_of_the_age_groups() {
        assert_eq!(
            due_bucket(true, false, 0),
            (Some("no_due_date"), Some("no_due_date"))
        );
        assert_eq!(due_bucket(false, true, 45), (None, None));
        assert_eq!(due_bucket(false, false, 0), (None, None));
    }
}
