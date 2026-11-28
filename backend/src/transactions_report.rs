//! Transaction register: one row per business event.
//!
//! Each row comes from exactly one posted journal: the journal a document
//! generated, the reversal journal that undid it, or a manual journal.
//! Bank-book lines, statement lines, and reconciliation matches are never
//! read, so nothing is counted twice. Money in and out are the movements on
//! cash and bank accounts inside that journal (the same accounts the cash
//! flow statement uses), so an unpaid invoice never shows money received.
//! A bank transfer gives one "transfer" row per bank account it moved and
//! never counts as money in, money out, income, expense, or job effect.
//! Screen totals and the full export both come from `load`.

use std::str::FromStr;

use axum::extract::{Path, Query, State};
use axum::routing::get;
use axum::{Json, Router};
use rust_decimal::Decimal;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sqlx::AssertSqlSafe;
use uuid::Uuid;

use crate::access::{self, View};
use crate::api_error::{ApiError, optional_date};
use crate::extract::CurrentAccount;
use crate::jobs::ATTRIBUTION;
use crate::money::format_bhd;
use crate::state::ApiState;

pub fn routes() -> Router<ApiState> {
    Router::new().route(
        "/companies/{company_id}/reports/transactions",
        get(register),
    )
}

const DOCUMENT_KINDS: &str = "'sales_invoice', 'customer_receipt', 'customer_credit', \
    'customer_charge', 'customer_refund', 'supplier_bill', 'direct_expense', \
    'supplier_payment', 'supplier_credit', 'supplier_charge', 'supplier_refund', \
    'bank_transfer', 'bank_charge', 'bank_interest'";

const KINDS: [&str; 15] = [
    "sales_invoice",
    "customer_receipt",
    "customer_credit",
    "customer_charge",
    "customer_refund",
    "supplier_bill",
    "direct_expense",
    "supplier_payment",
    "supplier_credit",
    "supplier_charge",
    "supplier_refund",
    "bank_transfer",
    "bank_charge",
    "bank_interest",
    "journal",
];

/// `$1` company, `$2`/`$3` date range, `$4`/`$5` vertical filter.
fn events_sql() -> String {
    format!(
        r#"WITH {ATTRIBUTION},
money AS (
    SELECT a.id, a.code || ' ' || a.name AS label
    FROM accounting_accounts a
    WHERE a.company_id = $1 AND (
        a.is_cash_equivalent
        OR EXISTS (
            SELECT 1 FROM control_accounts c
            WHERE c.company_id = a.company_id AND c.account_id = a.id
              AND c.role IN ('default_cash', 'default_bank', 'transfer_clearing')
        )
        OR EXISTS (
            SELECT 1 FROM bank_accounts b
            WHERE b.company_id = a.company_id AND b.ledger_account_id = a.id
        )
    )
),
events AS (
    SELECT j.id AS journal_id, j.accounting_date, j.vertical_id, j.source_kind AS kind,
           j.source_id AS document_id, false AS reversal, j.id AS original_id,
           j.business_reference, j.posted_number, j.description
    FROM journals j
    WHERE j.company_id = $1 AND j.state = 'posted' AND j.source_kind IN ({DOCUMENT_KINDS})
    UNION ALL
    SELECT r.id, r.accounting_date, r.vertical_id, o.source_kind, o.source_id, true, o.id,
           o.business_reference, r.posted_number, r.description
    FROM journals r
    JOIN journals o ON o.id = r.reversal_of_journal_id AND o.company_id = r.company_id
    WHERE r.company_id = $1 AND r.state = 'posted' AND r.source_kind IS NULL
      AND o.source_kind IN ({DOCUMENT_KINDS})
    UNION ALL
    SELECT j.id, j.accounting_date, j.vertical_id, 'journal', j.id,
           j.reversal_of_journal_id IS NOT NULL, COALESCE(j.reversal_of_journal_id, j.id),
           j.business_reference, j.posted_number, j.description
    FROM journals j
    LEFT JOIN journals o ON o.id = j.reversal_of_journal_id
    WHERE j.company_id = $1 AND j.state = 'posted' AND j.source_kind IS NULL
      AND (j.reversal_of_journal_id IS NULL OR o.source_kind IS NULL)
),
scoped AS (
    SELECT e.* FROM events e
    WHERE e.accounting_date BETWEEN $2::date AND $3::date
      AND ($4::uuid[] IS NULL OR e.vertical_id = ANY($4::uuid[]) OR ($5::boolean AND e.vertical_id IS NULL))
),
event_rows AS (
    SELECT s.*, cash.net, cash.accounts, cash.account_ids, NULL::uuid AS leg_line
    FROM scoped s
    LEFT JOIN LATERAL (
        SELECT SUM(l.debit - l.credit) AS net,
               string_agg(DISTINCT m.label, ', ') AS accounts,
               array_agg(DISTINCT m.id) AS account_ids
        FROM journal_lines l
        JOIN money m ON m.id = l.account_id
        WHERE l.journal_id = s.journal_id
    ) cash ON true
    WHERE s.kind <> 'bank_transfer'
    UNION ALL
    SELECT s.*, l.debit - l.credit, a.code || ' ' || a.name, ARRAY[a.id], l.id
    FROM scoped s
    JOIN bank_transfers t ON t.id = s.document_id
    JOIN journal_lines l ON l.journal_id = s.journal_id
     AND l.account_id IN (t.source_ledger_account_id, t.destination_ledger_account_id)
    JOIN accounting_accounts a ON a.id = l.account_id
    WHERE s.kind = 'bank_transfer'
)
SELECT r.kind, r.reversal, r.journal_id, r.document_id, r.accounting_date::text AS accounting_date,
       COALESCE(d.number, NULLIF(r.business_reference, ''), r.posted_number::text, '') AS number,
       r.posted_number::text AS journal_number,
       d.organization_id, o.name AS party, COALESCE(r.description, '') AS description,
       d.reference,
       CASE WHEN r.leg_line IS NULL
            THEN (SELECT COALESCE(SUM(l.debit), 0) FROM journal_lines l WHERE l.journal_id = r.journal_id)
            ELSE abs(r.net) END::text AS amount,
       COALESCE(r.net, 0)::text AS net, r.accounts, r.account_ids,
       jb.ids AS job_ids, jb.codes AS job_codes,
       (NOT r.reversal AND EXISTS (
            SELECT 1 FROM journals rv
            WHERE rv.reversal_of_journal_id = r.journal_id AND rv.state = 'posted'
              AND rv.accounting_date <= $3::date
       )) AS reversed
FROM event_rows r
LEFT JOIN LATERAL (
    SELECT x.organization_id, x.document_number::text AS number, x.reference::text AS reference
    FROM sales_invoices x WHERE r.kind = 'sales_invoice' AND x.id = r.document_id
    UNION ALL
    SELECT x.organization_id, x.document_number::text, x.reference::text
    FROM customer_receipts x WHERE r.kind = 'customer_receipt' AND x.id = r.document_id
    UNION ALL
    SELECT x.organization_id, x.document_number::text, x.reference::text
    FROM customer_corrections x
    WHERE r.kind IN ('customer_credit', 'customer_charge') AND x.id = r.document_id
    UNION ALL
    SELECT x.organization_id, x.document_number::text, x.reference::text
    FROM customer_refunds x WHERE r.kind = 'customer_refund' AND x.id = r.document_id
    UNION ALL
    SELECT x.organization_id, x.document_number::text, x.reference::text
    FROM supplier_bills x WHERE r.kind = 'supplier_bill' AND x.id = r.document_id
    UNION ALL
    SELECT x.organization_id, x.document_number::text, x.reference::text
    FROM direct_expenses x WHERE r.kind = 'direct_expense' AND x.id = r.document_id
    UNION ALL
    SELECT x.organization_id, x.document_number::text, x.reference::text
    FROM supplier_payments x WHERE r.kind = 'supplier_payment' AND x.id = r.document_id
    UNION ALL
    SELECT x.organization_id, x.document_number::text, x.reference::text
    FROM supplier_corrections x
    WHERE r.kind IN ('supplier_credit', 'supplier_charge') AND x.id = r.document_id
    UNION ALL
    SELECT x.organization_id, x.document_number::text, x.reference::text
    FROM supplier_refunds x WHERE r.kind = 'supplier_refund' AND x.id = r.document_id
    UNION ALL
    SELECT NULL::uuid, x.business_reference::text, x.reference::text
    FROM bank_transfers x WHERE r.kind = 'bank_transfer' AND x.id = r.document_id
    LIMIT 1
) d ON true
LEFT JOIN organizations o ON o.id = d.organization_id
LEFT JOIN LATERAL (
    SELECT array_agg(DISTINCT t.job_id) AS ids, string_agg(DISTINCT jj.code, ', ') AS codes
    FROM attributed t
    JOIN jobs jj ON jj.id = t.job_id
    WHERE r.kind <> 'bank_transfer' AND t.document_kind = r.kind AND t.document_id = r.document_id
) jb ON true
ORDER BY r.accounting_date, r.posted_number, r.leg_line NULLS FIRST"#
    )
}

#[derive(sqlx::FromRow)]
struct EventRow {
    kind: String,
    reversal: bool,
    journal_id: Uuid,
    document_id: Uuid,
    accounting_date: String,
    number: String,
    journal_number: Option<String>,
    organization_id: Option<Uuid>,
    party: Option<String>,
    description: String,
    reference: Option<String>,
    amount: String,
    net: String,
    accounts: Option<String>,
    account_ids: Option<Vec<Uuid>>,
    job_ids: Option<Vec<Uuid>>,
    job_codes: Option<String>,
    reversed: bool,
}

#[derive(Clone, Serialize)]
struct Row {
    kind: String,
    status: &'static str,
    journal_id: Uuid,
    document_id: Uuid,
    date: String,
    number: String,
    journal_number: Option<String>,
    organization_id: Option<Uuid>,
    party: Option<String>,
    description: String,
    reference: Option<String>,
    amount: String,
    money_in: String,
    money_out: String,
    transfer_in: String,
    transfer_out: String,
    accounts: Option<String>,
    jobs: Option<String>,
    #[serde(skip)]
    values: Values,
    #[serde(skip)]
    account_ids: Vec<Uuid>,
    #[serde(skip)]
    job_ids: Vec<Uuid>,
}

#[derive(Clone, Copy, Default)]
struct Values {
    amount: Decimal,
    money_in: Decimal,
    money_out: Decimal,
    transfer_in: Decimal,
    transfer_out: Decimal,
}

fn money(text: &str) -> Decimal {
    Decimal::from_str(text).unwrap_or(Decimal::ZERO)
}

impl Row {
    fn from_event(event: EventRow) -> Self {
        let net = money(&event.net);
        let sign = if event.reversal {
            Decimal::NEGATIVE_ONE
        } else {
            Decimal::ONE
        };
        let incoming = if net > Decimal::ZERO {
            net
        } else {
            Decimal::ZERO
        };
        let outgoing = if net < Decimal::ZERO {
            -net
        } else {
            Decimal::ZERO
        };
        let transfer = event.kind == "bank_transfer";
        let values = Values {
            amount: sign * money(&event.amount),
            money_in: if transfer { Decimal::ZERO } else { incoming },
            money_out: if transfer { Decimal::ZERO } else { outgoing },
            transfer_in: if transfer { incoming } else { Decimal::ZERO },
            transfer_out: if transfer { outgoing } else { Decimal::ZERO },
        };
        Self {
            kind: event.kind,
            status: if event.reversal {
                "reversal"
            } else if event.reversed {
                "reversed"
            } else {
                "posted"
            },
            journal_id: event.journal_id,
            document_id: event.document_id,
            date: event.accounting_date,
            number: event.number,
            journal_number: event.journal_number,
            organization_id: event.organization_id,
            party: event.party,
            description: event.description,
            reference: event.reference.filter(|text| !text.is_empty()),
            amount: format_bhd(values.amount),
            money_in: format_bhd(values.money_in),
            money_out: format_bhd(values.money_out),
            transfer_in: format_bhd(values.transfer_in),
            transfer_out: format_bhd(values.transfer_out),
            accounts: event.accounts,
            jobs: event.job_codes,
            values,
            account_ids: event.account_ids.unwrap_or_default(),
            job_ids: event.job_ids.unwrap_or_default(),
        }
    }
}

#[derive(Deserialize)]
struct RegisterQuery {
    vertical: Option<String>,
    from: Option<String>,
    to: Option<String>,
    types: Option<String>,
    organization_id: Option<Uuid>,
    job_id: Option<Uuid>,
    account_id: Option<Uuid>,
    status: Option<String>,
    search: Option<String>,
    order: Option<String>,
    offset: Option<usize>,
    limit: Option<usize>,
    #[serde(default)]
    all: bool,
}

struct Filters {
    types: Option<Vec<String>>,
    organization_id: Option<Uuid>,
    job_id: Option<Uuid>,
    account_id: Option<Uuid>,
    status: Option<String>,
    search: Option<String>,
}

impl Filters {
    fn parse(query: &RegisterQuery) -> Result<Self, ApiError> {
        let types = match query.types.as_deref().map(str::trim) {
            None | Some("") => None,
            Some(list) => {
                let kinds: Vec<String> =
                    list.split(',').map(|kind| kind.trim().to_owned()).collect();
                if kinds.iter().any(|kind| !KINDS.contains(&kind.as_str())) {
                    return Err(ApiError::validation(
                        "invalid_type",
                        "Choose a known transaction type.",
                    ));
                }
                Some(kinds)
            }
        };
        let status = match query.status.as_deref().map(str::trim) {
            None | Some("") | Some("all") => None,
            Some(value @ ("posted" | "reversed" | "reversal")) => Some(value.to_owned()),
            Some(_) => {
                return Err(ApiError::validation(
                    "invalid_status",
                    "Choose a known status.",
                ));
            }
        };
        let search = query
            .search
            .as_deref()
            .map(str::trim)
            .filter(|text| !text.is_empty())
            .map(|text| text.chars().take(80).collect::<String>().to_lowercase());
        Ok(Self {
            types,
            organization_id: query.organization_id,
            job_id: query.job_id,
            account_id: query.account_id,
            status,
            search,
        })
    }

    fn keeps(&self, row: &Row) -> bool {
        self.types
            .as_ref()
            .is_none_or(|kinds| kinds.contains(&row.kind))
            && self
                .organization_id
                .is_none_or(|id| row.organization_id == Some(id))
            && self.job_id.is_none_or(|id| row.job_ids.contains(&id))
            && self
                .account_id
                .is_none_or(|id| row.account_ids.contains(&id))
            && self
                .status
                .as_deref()
                .is_none_or(|status| row.status == status)
            && self.search.as_deref().is_none_or(|needle| {
                [
                    Some(row.number.as_str()),
                    row.party.as_deref(),
                    Some(row.description.as_str()),
                    row.reference.as_deref(),
                    row.jobs.as_deref(),
                ]
                .into_iter()
                .flatten()
                .any(|text| text.to_lowercase().contains(needle))
            })
    }
}

#[derive(Default)]
struct TypeTotal {
    count: usize,
    values: Values,
}

fn add(into: &mut Values, from: &Values) {
    into.amount += from.amount;
    into.money_in += from.money_in;
    into.money_out += from.money_out;
    into.transfer_in += from.transfer_in;
    into.transfer_out += from.transfer_out;
}

fn totals(rows: &[Row]) -> Value {
    let mut all = Values::default();
    let mut by_type: Vec<(&str, TypeTotal)> = Vec::new();
    for row in rows {
        add(&mut all, &row.values);
        let index = match by_type.iter().position(|(kind, _)| *kind == row.kind) {
            Some(index) => index,
            None => {
                by_type.push((row.kind.as_str(), TypeTotal::default()));
                by_type.len() - 1
            }
        };
        let entry = &mut by_type[index].1;
        entry.count += 1;
        add(&mut entry.values, &row.values);
    }
    by_type.sort_by_key(|(kind, _)| KINDS.iter().position(|known| known == kind));
    json!({
        "count": rows.len(),
        "money_in": format_bhd(all.money_in),
        "money_out": format_bhd(all.money_out),
        "net_money": format_bhd(all.money_in - all.money_out),
        "transfers_in": format_bhd(all.transfer_in),
        "transfers_out": format_bhd(all.transfer_out),
        "by_type": by_type.into_iter().map(|(kind, total)| json!({
            "kind": kind,
            "count": total.count,
            "amount": format_bhd(total.values.amount),
            "money_in": format_bhd(total.values.money_in),
            "money_out": format_bhd(total.values.money_out),
            "transfers_in": format_bhd(total.values.transfer_in),
            "transfers_out": format_bhd(total.values.transfer_out),
        })).collect::<Vec<_>>(),
    })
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
    let filters = Filters::parse(&query)?;
    let from = optional_date(query.from.as_deref())?.ok_or_else(|| {
        ApiError::validation("invalid_date", "Enter a start date and an end date.")
    })?;
    let to = optional_date(query.to.as_deref())?.ok_or_else(|| {
        ApiError::validation("invalid_date", "Enter a start date and an end date.")
    })?;
    if from > to {
        return Err(ApiError::validation(
            "invalid_range",
            "The start date cannot be after the end date.",
        ));
    }
    let events = sqlx::query_as::<_, EventRow>(AssertSqlSafe(events_sql()))
        .bind(company_id)
        .bind(&from)
        .bind(&to)
        .bind(filter.ids.as_deref())
        .bind(filter.unassigned)
        .fetch_all(&state.pool)
        .await?;
    let mut rows: Vec<Row> = events
        .into_iter()
        .map(Row::from_event)
        .filter(|row| filters.keeps(row))
        .collect();
    if query.order.as_deref() == Some("desc") {
        rows.reverse();
    }
    let summary = totals(&rows);
    let total_rows = rows.len();
    let offset = query.offset.unwrap_or(0).min(total_rows);
    let limit = if query.all {
        query.limit.unwrap_or(10_000).min(10_000)
    } else {
        query.limit.unwrap_or(100).clamp(1, 200)
    };
    let page: Vec<Row> = rows.into_iter().skip(offset).take(limit).collect();
    Ok(Json(json!({
        "from": from,
        "to": to,
        "rows": page,
        "offset": offset,
        "total_rows": total_rows,
        "truncated": offset + limit < total_rows,
        "totals": summary,
        "scope": scope.list_scope(view),
        "note": "Accounting dates from the start date through the end date, including the whole end day. Each row is one posted business event. Money in and out are movements on cash and bank accounts; transfers between them are shown separately.",
    })))
}
