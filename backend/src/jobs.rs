//! Jobs for management job costing.
//!
//! A job collects shares of posted document lines and eligible manual journal
//! lines. Figures are derived from the posted records on every request, dated
//! by the journal accounting date, so they reconcile to the ledger:
//!
//! - revenue: invoice lines +net; customer credit lines -net; additional
//!   charge lines +net; manual journal lines on income accounts credit - debit.
//! - cost: bill and direct expense lines +cost (net, plus tax when the tax is
//!   not recoverable); supplier credit lines -cost; supplier charge lines
//!   +cost; manual journal lines on expense accounts debit - credit.
//! - a reversed correction or expense adds the opposite amounts on its
//!   reversal date.
//!
//! Only posted journals without a source document count as manual journals,
//! so a document's own journal is never counted a second time. A line's share
//! comes from its active allocations; without any, a correction line follows
//! the line it corrects, and otherwise the document's header job takes the
//! whole line. Whatever is not attributed stays unallocated, so shares and the
//! unallocated remainder add up to the posted amounts exactly.
//!
//! Start and end dates are optional plans. A blank end date leaves the
//! project active with no finish, and a date that has passed does not change
//! the stage. Staff mark a project complete. A completed project can still
//! take a late bill; that cost stays on the bill's accounting date.
//!
//! Posted cost is taken from the journals. A budget is a separate plan and is
//! not shown as cost when no bill or expense has been posted.

use std::str::FromStr;

use axum::extract::rejection::JsonRejection;
use axum::extract::{Path, Query, State};
use axum::routing::{get, post};
use axum::{Json, Router};
use rust_decimal::Decimal;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
// Statements here are composed only from the constant fragments below and
// fixed table names; every value is bound.
use sqlx::{AssertSqlSafe, PgPool, Postgres, Transaction};
use uuid::Uuid;

use crate::access::{self, Scope, View};
use crate::api_error::{ApiError, audit, like_pattern, optional_date};
use crate::extract::CurrentAccount;
use crate::ledger::LedgerError;
use crate::session::Account;
use crate::state::ApiState;

pub fn routes() -> Router<ApiState> {
    Router::new()
        .route(
            "/companies/{company_id}/jobs",
            get(list_jobs).post(create_job),
        )
        .route(
            "/companies/{company_id}/jobs/{job_id}",
            get(get_job).put(update_job),
        )
        .route(
            "/companies/{company_id}/jobs/{job_id}/lines",
            get(job_lines),
        )
        .route(
            "/companies/{company_id}/jobs/{job_id}/documents",
            get(job_documents),
        )
        .route(
            "/companies/{company_id}/jobs/{job_id}/suggestions",
            get(list_suggestions),
        )
        .route(
            "/companies/{company_id}/jobs/{job_id}/suggestions/confirm",
            post(confirm_suggestion),
        )
        .route(
            "/companies/{company_id}/jobs/{job_id}/suggestions/dismiss",
            post(dismiss_suggestion),
        )
        .route(
            "/companies/{company_id}/jobs/{job_id}/allocations",
            post(add_allocation),
        )
        .route(
            "/companies/{company_id}/jobs/{job_id}/documents/link",
            post(link_document),
        )
        .route(
            "/companies/{company_id}/invoices/{invoice_id}/project-summary",
            get(invoice_project_summary),
        )
        .route(
            "/companies/{company_id}/job-allocations/{allocation_id}/release",
            post(release_allocation),
        )
        .route(
            "/companies/{company_id}/job-allocations/{allocation_id}/replace",
            post(replace_allocation),
        )
        .route(
            "/companies/{company_id}/job-sources/{document_kind}/{document_id}",
            get(job_source),
        )
        .route(
            "/companies/{company_id}/job-links/{document_kind}/{document_id}",
            get(get_link).put(save_link),
        )
        .route("/companies/{company_id}/people", get(people))
        .route(
            "/companies/{company_id}/recurring-project-preview",
            post(preview_recurring),
        )
        .route(
            "/companies/{company_id}/jobs/{job_id}/end-agreement",
            post(end_agreement),
        )
        .route(
            "/companies/{company_id}/jobs/{job_id}/repeat-shipment",
            post(repeat_shipment),
        )
}

/// Every posted line that can carry a job share, with its signed amounts, and
/// the shares that apply to it. `$1` is the company.
pub(crate) const ATTRIBUTION: &str = r#"
base AS (
    SELECT 'revenue'::text AS side, 'sales_invoice'::text AS document_kind, i.id AS document_id,
           i.document_number::text AS document_number, i.organization_id, i.vertical_id,
           j.accounting_date, 1 AS phase,
           'invoice_line'::text AS own_kind, l.id AS own_id,
           NULL::text AS follow_kind, NULL::uuid AS follow_id, i.job_id AS header_job,
           l.line_number::int AS line_number, l.description::text AS description,
           l.net_amount::numeric AS revenue, 0::numeric AS cost, l.line_total::numeric AS gross
    FROM sales_invoices i
    JOIN journals j ON j.id = i.journal_id AND j.state = 'posted'
    JOIN sales_invoice_lines l ON l.invoice_id = i.id
    WHERE i.company_id = $1 AND i.state = 'issued'
    UNION ALL
    SELECT 'revenue', CASE c.kind WHEN 'credit' THEN 'customer_credit' ELSE 'customer_charge' END,
           c.id, c.document_number, c.organization_id, c.vertical_id,
           j.accounting_date, e.phase,
           'customer_correction_line', l.id, 'invoice_line', l.source_line_id, i.job_id,
           l.line_number, l.description,
           e.phase * CASE c.kind WHEN 'credit' THEN -1 ELSE 1 END * l.net_amount,
           0,
           e.phase * CASE c.kind WHEN 'credit' THEN -1 ELSE 1 END * l.line_total
    FROM customer_corrections c
    LEFT JOIN sales_invoices i ON i.id = c.source_invoice_id
    JOIN customer_correction_lines l ON l.correction_id = c.id
    CROSS JOIN LATERAL (VALUES (1, c.journal_id), (-1, c.reversal_journal_id)) AS e (phase, journal_id)
    JOIN journals j ON j.id = e.journal_id AND j.state = 'posted'
    WHERE c.company_id = $1
    UNION ALL
    SELECT 'cost', 'supplier_bill', b.id, b.document_number, b.organization_id, b.vertical_id,
           j.accounting_date, 1,
           'bill_line', l.id, NULL, NULL, b.job_id,
           l.line_number, l.description,
           0, CASE WHEN l.recoverable THEN l.net_amount ELSE l.line_total END, l.line_total
    FROM supplier_bills b
    JOIN journals j ON j.id = b.journal_id AND j.state = 'posted'
    JOIN supplier_bill_lines l ON l.bill_id = b.id
    WHERE b.company_id = $1 AND b.state = 'posted'
    UNION ALL
    SELECT 'cost', 'direct_expense', x.id, x.document_number, x.organization_id, x.vertical_id,
           j.accounting_date, e.phase,
           'expense_line', l.id, NULL, NULL, x.job_id,
           l.line_number, l.description,
           0, e.phase * CASE WHEN l.recoverable THEN l.net_amount ELSE l.line_total END,
           e.phase * l.line_total
    FROM direct_expenses x
    JOIN direct_expense_lines l ON l.expense_id = x.id
    CROSS JOIN LATERAL (VALUES (1, x.journal_id), (-1, x.reversal_journal_id)) AS e (phase, journal_id)
    JOIN journals j ON j.id = e.journal_id AND j.state = 'posted'
    WHERE x.company_id = $1 AND x.state IN ('posted', 'reversed')
    UNION ALL
    SELECT 'cost', CASE c.kind WHEN 'credit' THEN 'supplier_credit' ELSE 'supplier_charge' END,
           c.id, c.document_number, c.organization_id, c.vertical_id,
           j.accounting_date, e.phase,
           'supplier_correction_line', l.id, 'bill_line', l.source_line_id, b.job_id,
           l.line_number, l.description,
           0,
           e.phase * CASE c.kind WHEN 'credit' THEN -1 ELSE 1 END * l.cost_amount,
           e.phase * CASE c.kind WHEN 'credit' THEN -1 ELSE 1 END * l.line_total
    FROM supplier_corrections c
    LEFT JOIN supplier_bills b ON b.id = c.source_bill_id
    JOIN supplier_correction_lines l ON l.correction_id = c.id
    CROSS JOIN LATERAL (VALUES (1, c.journal_id), (-1, c.reversal_journal_id)) AS e (phase, journal_id)
    JOIN journals j ON j.id = e.journal_id AND j.state = 'posted'
    WHERE c.company_id = $1
    UNION ALL
    SELECT CASE a.account_type WHEN 'income' THEN 'revenue' ELSE 'cost' END, 'journal', j.id,
           COALESCE(NULLIF(j.business_reference, ''), j.posted_number::text, ''), NULL::uuid, j.vertical_id,
           j.accounting_date, CASE WHEN j.reversal_of_journal_id IS NULL THEN 1 ELSE -1 END,
           'journal_line', COALESCE(ol.id, l.id), NULL, NULL, NULL::uuid,
           l.line_number, COALESCE(NULLIF(l.description, ''), j.description),
           CASE WHEN a.account_type = 'income' THEN l.credit - l.debit ELSE 0 END,
           CASE WHEN a.account_type = 'expense' THEN l.debit - l.credit ELSE 0 END,
           0
    FROM journals j
    JOIN journal_lines l ON l.journal_id = j.id
    JOIN accounting_accounts a ON a.id = l.account_id AND a.account_type IN ('income', 'expense')
    LEFT JOIN journals o ON o.id = j.reversal_of_journal_id
    LEFT JOIN journal_lines ol ON ol.journal_id = o.id AND ol.line_number = l.line_number
    WHERE j.company_id = $1 AND j.state = 'posted' AND j.source_kind IS NULL
      AND (j.reversal_of_journal_id IS NULL OR o.source_kind IS NULL)
),
line_keys AS (
    SELECT DISTINCT own_kind, own_id, follow_kind, follow_id, header_job FROM base
),
shares AS (
    SELECT k.own_kind, k.own_id, s.job_id, s.percent, s.via, s.allocation_id
    FROM line_keys k
    CROSS JOIN LATERAL (
        SELECT a.job_id, a.percent, 'allocation'::text AS via, a.id AS allocation_id
        FROM job_allocations a
        WHERE a.company_id = $1 AND a.released_at IS NULL
          AND a.source_kind = k.own_kind AND a.source_line_id = k.own_id
        UNION ALL
        SELECT a.job_id, a.percent, 'original', NULL::uuid
        FROM job_allocations a
        WHERE k.follow_kind IS NOT NULL AND a.company_id = $1 AND a.released_at IS NULL
          AND a.source_kind = k.follow_kind AND a.source_line_id = k.follow_id
          AND NOT EXISTS (
              SELECT 1 FROM job_allocations own
              WHERE own.released_at IS NULL
                AND own.source_kind = k.own_kind AND own.source_line_id = k.own_id
          )
        UNION ALL
        SELECT k.header_job, 100::numeric, 'header', NULL::uuid
        WHERE k.header_job IS NOT NULL
          AND NOT EXISTS (
              SELECT 1 FROM job_allocations own
              WHERE own.released_at IS NULL
                AND own.source_kind = k.own_kind AND own.source_line_id = k.own_id
          )
          AND NOT EXISTS (
              SELECT 1 FROM job_allocations f
              WHERE k.follow_kind IS NOT NULL AND f.released_at IS NULL
                AND f.source_kind = k.follow_kind AND f.source_line_id = k.follow_id
          )
    ) s
),
attributed AS (
    SELECT b.*, s.job_id, s.percent, s.via, s.allocation_id,
           round(b.revenue * s.percent / 100, 3) AS job_revenue,
           round(b.cost * s.percent / 100, 3) AS job_cost,
           round(b.gross * s.percent / 100, 3) AS job_gross
    FROM base b
    JOIN shares s ON s.own_kind = b.own_kind AND s.own_id = b.own_id
)
"#;

/// Receivable and payable documents split by the jobs' share of their line
/// gross amounts. `$2` limits to one job and `$4` to one document, either may
/// be null; `$3` is the as-of date. The open amounts use the same settlement
/// history as the receivables and payables ledgers.
const CASH: &str = r#"
, doc_gross AS (
    SELECT document_kind, document_id, SUM(gross) AS line_gross
    FROM base
    WHERE phase = 1 AND document_kind <> 'journal'
      AND ($4::uuid IS NULL OR document_id = $4::uuid)
    GROUP BY document_kind, document_id
),
job_gross AS (
    SELECT job_id, document_kind, document_id, SUM(job_gross) AS gross
    FROM attributed
    WHERE phase = 1 AND document_kind <> 'journal'
      AND ($2::uuid IS NULL OR job_id = $2::uuid)
      AND ($4::uuid IS NULL OR document_id = $4::uuid)
    GROUP BY job_id, document_kind, document_id
),
doc_cash AS (
    SELECT d.document_kind, d.document_id, d.line_gross, x.total, x.open
    FROM doc_gross d
    CROSS JOIN LATERAL (
        SELECT i.total, invoice_open_as_of(i.id, $3::date) AS open
        FROM sales_invoices i JOIN journals j ON j.id = i.journal_id
        WHERE d.document_kind = 'sales_invoice' AND i.id = d.document_id
          AND j.accounting_date <= $3::date
        UNION ALL
        SELECT c.total, c.total - COALESCE((
                   SELECT SUM(r.amount) FROM receipt_allocations r
                   WHERE r.correction_id = c.id AND r.allocation_date <= $3::date
                     AND (r.release_date IS NULL OR r.release_date > $3::date)
               ), 0)
        FROM customer_corrections c JOIN journals j ON j.id = c.journal_id
        WHERE d.document_kind = 'customer_charge' AND c.id = d.document_id
          AND j.accounting_date <= $3::date
          AND (c.reversal_date IS NULL OR c.reversal_date > $3::date)
        UNION ALL
        SELECT -c.total, -(c.total
                   - COALESCE((
                       SELECT SUM(a.amount) FROM customer_credit_allocations a
                       WHERE a.correction_id = c.id AND a.allocation_date <= $3::date
                         AND (a.release_date IS NULL OR a.release_date > $3::date)
                   ), 0)
                   - COALESCE((
                       SELECT SUM(a.amount) FROM customer_refund_applications a
                       JOIN customer_refunds f ON f.id = a.refund_id
                       WHERE a.correction_id = c.id AND f.refund_date <= $3::date
                         AND (f.reversal_date IS NULL OR f.reversal_date > $3::date)
                         AND (a.release_date IS NULL OR a.release_date > $3::date)
                   ), 0))
        FROM customer_corrections c JOIN journals j ON j.id = c.journal_id
        WHERE d.document_kind = 'customer_credit' AND c.id = d.document_id
          AND j.accounting_date <= $3::date
          AND (c.reversal_date IS NULL OR c.reversal_date > $3::date)
        UNION ALL
        SELECT b.total, bill_open_as_of(b.id, $3::date)
        FROM supplier_bills b JOIN journals j ON j.id = b.journal_id
        WHERE d.document_kind = 'supplier_bill' AND b.id = d.document_id
          AND j.accounting_date <= $3::date
        UNION ALL
        SELECT x.total, CASE x.settlement WHEN 'paid' THEN 0 ELSE x.total - COALESCE((
                   SELECT SUM(p.amount) FROM supplier_payment_allocations p
                   WHERE p.expense_id = x.id AND p.allocation_date <= $3::date
                     AND (p.release_date IS NULL OR p.release_date > $3::date)
               ), 0) END
        FROM direct_expenses x JOIN journals j ON j.id = x.journal_id
        WHERE d.document_kind = 'direct_expense' AND x.id = d.document_id
          AND j.accounting_date <= $3::date
        UNION ALL
        SELECT c.total, c.total - COALESCE((
                   SELECT SUM(p.amount) FROM supplier_payment_allocations p
                   WHERE p.correction_id = c.id AND p.allocation_date <= $3::date
                     AND (p.release_date IS NULL OR p.release_date > $3::date)
               ), 0)
        FROM supplier_corrections c JOIN journals j ON j.id = c.journal_id
        WHERE d.document_kind = 'supplier_charge' AND c.id = d.document_id
          AND j.accounting_date <= $3::date
          AND (c.reversal_date IS NULL OR c.reversal_date > $3::date)
        UNION ALL
        SELECT -c.total, -(c.total
                   - COALESCE((
                       SELECT SUM(a.amount) FROM supplier_credit_allocations a
                       WHERE a.correction_id = c.id AND a.allocation_date <= $3::date
                         AND (a.release_date IS NULL OR a.release_date > $3::date)
                   ), 0)
                   - COALESCE((
                       SELECT SUM(a.amount) FROM supplier_refund_applications a
                       JOIN supplier_refunds f ON f.id = a.refund_id
                       WHERE a.correction_id = c.id AND f.refund_date <= $3::date
                         AND (f.reversal_date IS NULL OR f.reversal_date > $3::date)
                         AND (a.release_date IS NULL OR a.release_date > $3::date)
                   ), 0))
        FROM supplier_corrections c JOIN journals j ON j.id = c.journal_id
        WHERE d.document_kind = 'supplier_credit' AND c.id = d.document_id
          AND j.accounting_date <= $3::date
          AND (c.reversal_date IS NULL OR c.reversal_date > $3::date)
    ) x
),
cash AS (
    SELECT g.job_id, g.document_kind, g.document_id, c.total, c.open,
           CASE WHEN c.line_gross = 0 THEN 0
                ELSE round(c.total * g.gross / c.line_gross, 3) END AS job_total,
           CASE WHEN c.line_gross = 0 THEN 0
                ELSE round(c.open * g.gross / c.line_gross, 3) END AS job_open
    FROM job_gross g
    JOIN doc_cash c ON c.document_kind = g.document_kind AND c.document_id = g.document_id
)
"#;

const JOB_COLUMNS: &str = r#"
jb.id, jb.code, jb.name, jb.stage, jb.kind, jb.vertical_id, v.code AS vertical_code,
jb.organization_id, o.name AS customer_name,
jb.responsible_user_id, u.username AS responsible,
jb.start_date::text AS start_date, jb.end_date::text AS end_date,
CASE WHEN jb.budget_revenue IS NULL THEN NULL ELSE round(jb.budget_revenue, 3)::text END AS budget_revenue,
CASE WHEN jb.budget_cost IS NULL THEN NULL ELSE round(jb.budget_cost, 3)::text END AS budget_cost,
jb.origin, jb.destination, jb.tracking_reference,
jb.notes, jb.version,
jb.default_activity_id, jb.default_expense_category_id,
COALESCE(vcr.cr_number, ocr.cr_number)::text AS cr_number,
to_char(jb.created_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"') AS created_at,
to_char(jb.updated_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"') AS updated_at
"#;

const JOB_JOINS: &str = r#"
LEFT JOIN business_verticals v ON v.company_id = jb.company_id AND v.id = jb.vertical_id
LEFT JOIN organizations o ON o.id = jb.organization_id
LEFT JOIN users u ON u.id = jb.responsible_user_id
LEFT JOIN vertical_cr_bindings vb
       ON vb.company_id = jb.company_id AND vb.vertical_id = jb.vertical_id AND vb.confirmed
LEFT JOIN company_registrations vcr ON vcr.id = vb.registration_id
LEFT JOIN company_registrations ocr ON ocr.id = o.owning_registration_id
"#;

/// Project lifecycle codes and the labels staff see. The list, the summary,
/// create, and edit all use this set. `done` is stored as completed work.
pub(crate) const PROJECT_STAGES: &[(&str, &str)] = &[
    ("pending", "Pending"),
    ("planned", "Planned"),
    ("in_progress", "In progress"),
    ("done", "Completed"),
    ("cancelled", "Cancelled"),
];

pub(crate) fn project_stage(stage: &str) -> bool {
    PROJECT_STAGES.iter().any(|(code, _)| *code == stage)
}

pub(crate) fn project_stage_label(stage: &str) -> &'static str {
    PROJECT_STAGES
        .iter()
        .find(|(code, _)| *code == stage)
        .map(|(_, label)| *label)
        .unwrap_or("Recorded")
}

#[derive(Serialize, sqlx::FromRow)]
struct Job {
    id: Uuid,
    code: String,
    name: String,
    stage: String,
    kind: String,
    vertical_id: Option<Uuid>,
    vertical_code: Option<String>,
    organization_id: Option<Uuid>,
    customer_name: Option<String>,
    responsible_user_id: Option<Uuid>,
    responsible: Option<String>,
    start_date: Option<String>,
    end_date: Option<String>,
    budget_revenue: Option<String>,
    budget_cost: Option<String>,
    origin: Option<String>,
    destination: Option<String>,
    tracking_reference: Option<String>,
    notes: String,
    version: i64,
    default_activity_id: Option<Uuid>,
    default_expense_category_id: Option<Uuid>,
    cr_number: Option<String>,
    created_at: String,
    updated_at: String,
}

#[derive(Serialize, sqlx::FromRow)]
struct ListedJob {
    #[sqlx(flatten)]
    #[serde(flatten)]
    job: Job,
    revenue: Option<String>,
    cost: Option<String>,
    margin: Option<String>,
}

#[derive(Deserialize)]
struct ListQuery {
    vertical: Option<String>,
    search: Option<String>,
    stage: Option<String>,
    responsible: Option<String>,
    organization_id: Option<Uuid>,
    /// Official vertical code, or `ZGC` for the group. Limits the invoice picker
    /// to that company, commercial registration, and vertical.
    vertical_code: Option<String>,
    from: Option<String>,
    to: Option<String>,
    as_of: Option<String>,
    basis: Option<String>,
}

async fn list_jobs(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<ListQuery>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let filter = scope.list_filter(View::parse(query.vertical.as_deref())?)?;
    let window = FigureWindow::parse(
        &state.pool,
        query.basis.as_deref(),
        query.from.as_deref(),
        query.to.as_deref(),
        query.as_of.as_deref(),
    )
    .await?;
    let from = window.from.clone();
    let to = window.to.clone();
    let stage = match query.stage.as_deref().map(str::trim) {
        None | Some("") | Some("all") => None,
        // Active projects are the ones staff have not finished or cancelled.
        Some("active") => Some("active".to_owned()),
        Some("completed") => Some("done".to_owned()),
        Some(stage) if project_stage(stage) => Some(stage.to_owned()),
        Some(_) => {
            return Err(ApiError::validation(
                "job_stage",
                "Choose a stage from the list.",
            ));
        }
    };
    let responsible = match query.responsible.as_deref().map(str::trim) {
        None | Some("") => None,
        Some("me") => Some(account.id),
        Some(text) => Some(Uuid::parse_str(text).map_err(|_| ApiError::InvalidRequest)?),
    };
    let vertical_code = match query.vertical_code.as_deref().map(str::trim) {
        None | Some("") => None,
        Some(code) => {
            let code = code.to_ascii_uppercase();
            if (2..=4).contains(&code.len())
                && code.chars().all(|item| item.is_ascii_alphanumeric())
            {
                Some(code)
            } else {
                return Err(ApiError::validation(
                    "vertical_code",
                    "Choose a company vertical.",
                ));
            }
        }
    };
    let sql = format!(
        "WITH {ATTRIBUTION},
         figures AS (
             SELECT job_id, SUM(job_revenue) AS revenue, SUM(job_cost) AS cost
             FROM attributed
             WHERE ($2::date IS NULL OR accounting_date >= $2::date)
               AND ($3::date IS NULL OR accounting_date <= $3::date)
             GROUP BY job_id
         )
         SELECT {JOB_COLUMNS},
                round(COALESCE(f.revenue, 0), 3)::text AS revenue,
                round(COALESCE(f.cost, 0), 3)::text AS cost,
                round(COALESCE(f.revenue, 0) - COALESCE(f.cost, 0), 3)::text AS margin
         FROM jobs jb
         {JOB_JOINS}
         LEFT JOIN figures f ON f.job_id = jb.id
         WHERE jb.company_id = $1
           AND ($4::uuid[] IS NULL OR jb.vertical_id = ANY($4::uuid[]) OR ($5::boolean AND jb.vertical_id IS NULL))
           AND ($6::text IS NULL OR jb.code ILIKE $6 OR jb.name ILIKE $6 OR o.name ILIKE $6)
           AND (
                $7::text IS NULL
                OR ($7 = 'active' AND jb.stage IN ('pending', 'planned', 'in_progress'))
                OR ($7 <> 'active' AND jb.stage = $7)
           )
           AND ($8::uuid IS NULL OR jb.responsible_user_id = $8)
           AND ($9::uuid IS NULL OR jb.organization_id = $9)
           AND ($10::text IS NULL OR (
                (upper($10) = 'ZGC' AND jb.vertical_id IS NULL)
                OR (upper($10) <> 'ZGC' AND upper(COALESCE(v.code, '')) = upper($10))
                OR (upper($10) <> 'ZGC' AND jb.vertical_id IS NULL AND (
                    jb.organization_id IS NULL
                    OR o.owning_registration_id IS NULL
                    OR o.owning_registration_id = (
                        SELECT vb.registration_id
                        FROM business_verticals bv
                        JOIN vertical_cr_bindings vb
                          ON vb.company_id = bv.company_id
                         AND vb.vertical_id = bv.id
                         AND vb.confirmed
                        WHERE bv.company_id = jb.company_id
                          AND upper(bv.code) = upper($10)
                        LIMIT 1
                    )
                ))
           ))
         ORDER BY lower(jb.code), jb.id
         LIMIT 500"
    );
    let mut jobs = sqlx::query_as::<_, ListedJob>(AssertSqlSafe(sql))
        .bind(company_id)
        .bind(from.as_deref())
        .bind(to.as_deref())
        .bind(filter.ids.as_deref())
        .bind(filter.unassigned)
        .bind(like_pattern(query.search.as_deref()))
        .bind(stage)
        .bind(responsible)
        .bind(query.organization_id)
        .bind(vertical_code)
        .fetch_all(&state.pool)
        .await?;
    if !costs_visible(&scope) {
        for job in &mut jobs {
            job.revenue = None;
            job.cost = None;
            job.margin = None;
            job.job.budget_revenue = None;
            job.job.budget_cost = None;
        }
        return Ok(Json(json!({
            "window": window.json(),
            "jobs": jobs,
            "total": jobs.len(),
            "costs_visible": false,
            "totals": null,
            "unallocated": null,
            "basis": "Revenue and posted cost by journal accounting date, ex VAT. Budget is separate from posted cost.",
        })));
    }
    // Unallocated totals describe the whole company, so only members who can
    // see every vertical receive them.
    let unallocated = if scope.all_verticals {
        let sql = format!(
            "WITH {ATTRIBUTION}
             SELECT round(COALESCE((SELECT SUM(revenue) FROM base WHERE side = 'revenue' AND ($2::date IS NULL OR accounting_date >= $2::date) AND ($3::date IS NULL OR accounting_date <= $3::date)), 0)
                        - COALESCE((SELECT SUM(job_revenue) FROM attributed WHERE side = 'revenue' AND ($2::date IS NULL OR accounting_date >= $2::date) AND ($3::date IS NULL OR accounting_date <= $3::date)), 0), 3)::text,
                    round(COALESCE((SELECT SUM(cost) FROM base WHERE side = 'cost' AND ($2::date IS NULL OR accounting_date >= $2::date) AND ($3::date IS NULL OR accounting_date <= $3::date)), 0)
                        - COALESCE((SELECT SUM(job_cost) FROM attributed WHERE side = 'cost' AND ($2::date IS NULL OR accounting_date >= $2::date) AND ($3::date IS NULL OR accounting_date <= $3::date)), 0), 3)::text"
        );
        let (revenue, cost) = sqlx::query_as::<_, (String, String)>(AssertSqlSafe(sql))
            .bind(company_id)
            .bind(from.as_deref())
            .bind(to.as_deref())
            .fetch_one(&state.pool)
            .await?;
        json!({"revenue": revenue, "cost": cost})
    } else {
        Value::Null
    };
    let sum = |pick: fn(&ListedJob) -> Option<&str>| -> String {
        let mut total = jobs
            .iter()
            .map(|job| Decimal::from_str(pick(job).unwrap_or("0")).unwrap_or(Decimal::ZERO))
            .sum::<Decimal>();
        total.rescale(3);
        total.to_string()
    };
    let totals = json!({
        "revenue": sum(|job| job.revenue.as_deref()),
        "cost": sum(|job| job.cost.as_deref()),
        "margin": sum(|job| job.margin.as_deref()),
    });
    Ok(Json(json!({
        "window": window.json(),
        "jobs": jobs,
        "total": jobs.len(),
        "costs_visible": true,
        "totals": totals,
        "unallocated": unallocated,
        "basis": "Revenue and posted cost by journal accounting date, ex VAT. Budget is separate from posted cost.",
    })))
}

#[derive(Deserialize)]
struct JobBody {
    #[serde(default)]
    code: String,
    name: String,
    #[serde(default)]
    vertical_id: Option<Uuid>,
    #[serde(default)]
    organization_id: Option<Uuid>,
    #[serde(default)]
    responsible_user_id: Option<Uuid>,
    #[serde(default)]
    stage: Option<String>,
    #[serde(default)]
    start_date: Option<String>,
    #[serde(default)]
    end_date: Option<String>,
    #[serde(default)]
    budget_revenue: Option<String>,
    #[serde(default)]
    budget_cost: Option<String>,
    #[serde(default)]
    origin: Option<String>,
    #[serde(default)]
    destination: Option<String>,
    #[serde(default)]
    tracking_reference: Option<String>,
    #[serde(default)]
    notes: String,
    #[serde(default)]
    version: Option<i64>,
    #[serde(default)]
    default_activity_id: Option<Uuid>,
    #[serde(default)]
    default_expense_category_id: Option<Uuid>,
    /// Number the new project from the OPS series instead of `code`.
    #[serde(default)]
    group_numbering: bool,
    #[serde(default)]
    idempotency_key: Option<String>,
    #[serde(default)]
    kind: Option<String>,
    #[serde(default)]
    recurring: Option<crate::recurring_projects::AgreementInput>,
}

struct CleanJob {
    code: String,
    name: String,
    vertical_id: Option<Uuid>,
    organization_id: Option<Uuid>,
    responsible_user_id: Option<Uuid>,
    stage: String,
    start_date: Option<String>,
    end_date: Option<String>,
    budget_revenue: Option<String>,
    budget_cost: Option<String>,
    origin: Option<String>,
    destination: Option<String>,
    tracking_reference: Option<String>,
    notes: String,
    default_activity_id: Option<Uuid>,
    default_expense_category_id: Option<Uuid>,
}

async fn clean_job(
    pool: &PgPool,
    company_id: Uuid,
    body: JobBody,
    assign_number: bool,
) -> Result<CleanJob, ApiError> {
    let code = body.code.trim().to_owned();
    if !assign_number && (code.is_empty() || code.chars().count() > 40) {
        return Err(ApiError::validation(
            "job_code",
            "Enter a job code of up to 40 characters, such as OP-2026-014.",
        ));
    }
    let code = if assign_number { String::new() } else { code };
    let name = body.name.trim().to_owned();
    if name.is_empty() || name.chars().count() > 120 {
        return Err(ApiError::validation(
            "job_name",
            "Enter a job name of up to 120 characters.",
        ));
    }
    let stage = body.stage.unwrap_or_else(|| "planned".to_owned());
    if !project_stage(&stage) {
        return Err(ApiError::validation(
            "job_stage",
            "Choose a stage from the list.",
        ));
    }
    let start_date = optional_date(body.start_date.as_deref())?;
    let end_date = optional_date(body.end_date.as_deref())?;
    if let (Some(start), Some(end)) = (&start_date, &end_date)
        && end < start
    {
        return Err(ApiError::validation(
            "job_dates",
            "The end date cannot be before the start date.",
        ));
    }
    let budget_revenue = budget(body.budget_revenue.as_deref())?;
    let budget_cost = budget(body.budget_cost.as_deref())?;
    let origin = route_text(body.origin.as_deref(), "origin")?;
    let destination = route_text(body.destination.as_deref(), "destination")?;
    let tracking_reference = route_text(body.tracking_reference.as_deref(), "tracking_reference")?;
    let notes = body.notes.trim().to_owned();
    if notes.chars().count() > 2000 {
        return Err(ApiError::validation(
            "job_notes",
            "Notes can be up to 2000 characters.",
        ));
    }
    if let Some(organization) = body.organization_id {
        let customer = sqlx::query_scalar::<_, bool>(
            "SELECT EXISTS (SELECT 1 FROM organizations
                            WHERE id = $1 AND company_id = $2 AND is_customer)",
        )
        .bind(organization)
        .bind(company_id)
        .fetch_one(pool)
        .await?;
        if !customer {
            return Err(ApiError::validation(
                "job_customer",
                "Choose a customer of this company.",
            ));
        }
    }
    if let Some(person) = body.responsible_user_id {
        require_member(pool, company_id, person).await?;
    }
    if let Some(activity_id) = body.default_activity_id {
        let active = sqlx::query_scalar::<_, bool>(
            "SELECT archived_at IS NULL FROM business_activities WHERE id = $1 AND company_id = $2",
        )
        .bind(activity_id)
        .bind(company_id)
        .fetch_optional(pool)
        .await?;
        if active != Some(true) {
            return Err(ApiError::validation(
                "default_activity",
                "Choose an active activity for this project, or leave it blank.",
            ));
        }
    }
    if let Some(category_id) = body.default_expense_category_id {
        let active = sqlx::query_scalar::<_, bool>(
            "SELECT active FROM expense_categories WHERE id = $1 AND company_id = $2",
        )
        .bind(category_id)
        .bind(company_id)
        .fetch_optional(pool)
        .await?;
        if active != Some(true) {
            return Err(ApiError::validation(
                "default_expense_category",
                "Choose an active expense category for this project, or leave it blank.",
            ));
        }
    }
    Ok(CleanJob {
        code,
        name,
        vertical_id: body.vertical_id,
        organization_id: body.organization_id,
        responsible_user_id: body.responsible_user_id,
        stage,
        start_date,
        end_date,
        budget_revenue,
        budget_cost,
        origin,
        destination,
        tracking_reference,
        notes,
        default_activity_id: body.default_activity_id,
        default_expense_category_id: body.default_expense_category_id,
    })
}

fn route_text(value: Option<&str>, field: &'static str) -> Result<Option<String>, ApiError> {
    let Some(text) = value.map(str::trim).filter(|text| !text.is_empty()) else {
        return Ok(None);
    };
    if text.chars().count() > 120 {
        return Err(ApiError::validation(
            field,
            "Use 120 characters or fewer.",
        ));
    }
    Ok(Some(text.to_owned()))
}

fn budget(value: Option<&str>) -> Result<Option<String>, ApiError> {
    let Some(text) = value.map(str::trim).filter(|text| !text.is_empty()) else {
        return Ok(None);
    };
    match Decimal::from_str(text) {
        Ok(amount)
            if amount >= Decimal::ZERO
                && amount.scale() <= 3
                && amount < Decimal::from(100_000_000_000_000_i64) =>
        {
            Ok(Some(amount.to_string()))
        }
        _ => Err(ApiError::validation(
            "job_budget",
            "Enter a budget in BHD with up to 3 decimals, or leave it empty.",
        )),
    }
}

async fn require_member(pool: &PgPool, company_id: Uuid, user_id: Uuid) -> Result<(), ApiError> {
    let member = sqlx::query_scalar::<_, bool>(
        "SELECT EXISTS (
            SELECT 1 FROM company_memberships m JOIN users u ON u.id = m.user_id
            WHERE m.company_id = $1 AND m.user_id = $2 AND u.disabled_at IS NULL
         )",
    )
    .bind(company_id)
    .bind(user_id)
    .fetch_one(pool)
    .await?;
    if member {
        Ok(())
    } else {
        Err(ApiError::validation(
            "responsible_user",
            "Choose an active member of this company.",
        ))
    }
}

fn ledger_error(error: LedgerError) -> ApiError {
    match error {
        LedgerError::NotFound => ApiError::NotFound,
        LedgerError::Unavailable => ApiError::Unavailable,
        LedgerError::Validation(code, message) => ApiError::validation(code, message),
        LedgerError::Conflict(code, message) => ApiError::conflict(code, message),
        LedgerError::Field {
            conflict,
            code,
            message,
            ..
        } => {
            if conflict {
                ApiError::conflict(code, message)
            } else {
                ApiError::validation(code, message)
            }
        }
    }
}

fn project_link_error(error: ApiError) -> LedgerError {
    match error {
        ApiError::NotFound => LedgerError::NotFound,
        ApiError::Unavailable | ApiError::InvalidRequest => LedgerError::Unavailable,
        ApiError::Conflict { code, message } => LedgerError::Conflict(code, message),
        ApiError::Validation { code, message }
            if code == "project_client"
                || code == "job_vertical"
                || code == "project_cr_conflict" =>
        {
            LedgerError::Field {
                conflict: code == "project_cr_conflict",
                code,
                message,
                field: "job_id".to_owned(),
            }
        }
        ApiError::Validation { code, message } | ApiError::Denied { code, message } => {
            LedgerError::Validation(code, message)
        }
    }
}

async fn guard_project_invoice(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    job_id: Uuid,
    job: &LockedJob,
    invoice_id: Uuid,
) -> Result<(), ApiError> {
    if job.kind == "logistics_shipment" {
        let others = sqlx::query_scalar::<_, i64>(
            "SELECT COUNT(*) FROM sales_invoices
             WHERE company_id = $1 AND job_id = $2 AND id <> $3 AND state <> 'cancelled'",
        )
        .bind(company_id)
        .bind(job_id)
        .bind(invoice_id)
        .fetch_one(&mut **tx)
        .await?;
        if others > 0 {
            return Err(ApiError::conflict(
                "one_customer_invoice",
                "A logistics shipment has one customer invoice. This project already has one.",
            ));
        }
    }
    if job.kind == "recurring" {
        let clash = sqlx::query_scalar::<_, bool>(
            "SELECT EXISTS (
                SELECT 1 FROM sales_invoices other
                WHERE other.company_id = $1 AND other.job_id = $2 AND other.id <> $3
                  AND other.state <> 'cancelled'
                  AND other.invoice_date = (
                      SELECT invoice_date FROM sales_invoices
                      WHERE id = $3 AND company_id = $1
                  )
             )",
        )
        .bind(company_id)
        .bind(job_id)
        .bind(invoice_id)
        .fetch_one(&mut **tx)
        .await?;
        if clash {
            return Err(ApiError::conflict(
                "one_invoice_per_period",
                "This recurring project already has an invoice for that billing date.",
            ));
        }
    }
    Ok(())
}

/// Checks a draft invoice's customer and project by id. A project with no
/// customer may be saved with the invoice customer; that does not change the
/// project. Issued invoices keep the allocation workflow.
pub(crate) async fn assign_invoice_job(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    actor: Uuid,
    invoice_id: Uuid,
    link_job: bool,
    requested: Option<Uuid>,
) -> Result<(), LedgerError> {
    let (state, current_job, organization_id, vertical_id) =
        sqlx::query_as::<_, (String, Option<Uuid>, Uuid, Option<Uuid>)>(
            "SELECT state, job_id, organization_id, vertical_id
         FROM sales_invoices WHERE id = $1 AND company_id = $2 FOR UPDATE",
        )
        .bind(invoice_id)
        .bind(company_id)
        .fetch_optional(&mut **tx)
        .await
        .map_err(crate::ledger::database)?
        .ok_or(LedgerError::NotFound)?;
    if state != "draft" {
        return Err(LedgerError::Conflict(
            "job_locked",
            "The job, salesperson, and service date are fixed once the document is posted. Allocate its lines to a job instead.",
        ));
    }
    let job_id = if link_job { requested } else { current_job };
    if let Some(job_id) = job_id {
        let job = lock_job(tx, company_id, job_id)
            .await
            .map_err(project_link_error)?;
        visible_to_actor(tx, company_id, actor, job.vertical_id).await?;
        if Some(job_id) != current_job {
            require_open_job(&job).map_err(project_link_error)?;
        }
        check_project_owner(
            tx,
            company_id,
            &job,
            &DocumentOwner {
                sales: true,
                organization_id: Some(organization_id),
                vertical_id,
            },
            true,
        )
        .await
        .map_err(project_link_error)?;
        guard_project_invoice(tx, company_id, job_id, &job, invoice_id)
            .await
            .map_err(project_link_error)?;
    }
    if !link_job || job_id == current_job {
        return Ok(());
    }
    sqlx::query(
        "UPDATE sales_invoices SET job_id = $3
         WHERE id = $1 AND company_id = $2 AND state = 'draft'",
    )
    .bind(invoice_id)
    .bind(company_id)
    .bind(job_id)
    .execute(&mut **tx)
    .await
    .map_err(crate::ledger::database)?;
    let job_label = match job_id {
        Some(id) => {
            let job = lock_job(tx, company_id, id)
                .await
                .map_err(project_link_error)?;
            format!("{} {}", job.code, job.name)
        }
        None => "none".to_owned(),
    };
    audit(
        tx,
        "job_link_changed",
        actor,
        company_id,
        ("sales_invoice", invoice_id),
        &format!("Job: {job_label}"),
    )
    .await
    .map_err(project_link_error)?;
    for id in [current_job, job_id].into_iter().flatten() {
        audit(
            tx,
            "job_link_changed",
            actor,
            company_id,
            ("job", id),
            &format!(
                "sales invoice draft {}",
                if Some(id) == job_id {
                    "linked"
                } else {
                    "unlinked"
                }
            ),
        )
        .await
        .map_err(project_link_error)?;
    }
    Ok(())
}

async fn visible_to_actor(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    actor: Uuid,
    vertical_id: Option<Uuid>,
) -> Result<(), LedgerError> {
    let row = sqlx::query_as::<_, (bool, Vec<Uuid>)>(
        "SELECT memberships.all_verticals,
                ARRAY(
                    SELECT grants.vertical_id FROM membership_verticals grants
                    WHERE grants.user_id = memberships.user_id
                      AND grants.company_id = memberships.company_id
                )
         FROM company_memberships memberships
         WHERE memberships.user_id = $1 AND memberships.company_id = $2",
    )
    .bind(actor)
    .bind(company_id)
    .fetch_optional(&mut **tx)
    .await
    .map_err(crate::ledger::database)?
    .ok_or(LedgerError::NotFound)?;
    let visible = match vertical_id {
        _ if row.0 => true,
        Some(id) => row.1.contains(&id),
        None => false,
    };
    if visible {
        Ok(())
    } else {
        Err(LedgerError::NotFound)
    }
}

/// Allocates the next OPS reference. A code already stored on a project is
/// skipped and left unchanged. The series row lock makes simultaneous saves
/// take different numbers, and a rolled-back save does not consume one.
async fn allocate_project_code(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    vertical_id: Option<Uuid>,
    group_numbering: bool,
) -> Result<String, ApiError> {
    for _ in 0..32 {
        let code = sqlx::query_scalar::<_, String>("SELECT allocate_project_number($1, $2, $3)")
            .bind(company_id)
            .bind(vertical_id)
            .bind(group_numbering)
            .fetch_one(&mut **tx)
            .await?;
        if code.chars().count() > 40 {
            return Err(ApiError::validation(
                "job_code",
                "The project number from the OPS series is longer than 40 characters.",
            ));
        }
        let taken = sqlx::query_scalar::<_, bool>(
            "SELECT EXISTS (
                 SELECT 1 FROM jobs WHERE company_id = $1 AND lower(code) = lower($2)
             )",
        )
        .bind(company_id)
        .bind(&code)
        .fetch_one(&mut **tx)
        .await?;
        if !taken {
            return Ok(code);
        }
    }
    Err(ApiError::conflict(
        "job_code_taken",
        "The next project numbers are already used by existing projects. Those projects were left unchanged.",
    ))
}

fn project_fingerprint(job: &CleanJob, group_numbering: bool) -> String {
    format!(
        "{}\n{}\n{}\n{}\n{}\n{}\n{}\n{}\n{}\n{}\n{}\n{}\n{}\n{}\n{}\n{}",
        if job.code.is_empty() {
            ""
        } else {
            job.code.as_str()
        },
        job.name,
        job.vertical_id.map(|id| id.to_string()).unwrap_or_default(),
        job.organization_id
            .map(|id| id.to_string())
            .unwrap_or_default(),
        job.responsible_user_id
            .map(|id| id.to_string())
            .unwrap_or_default(),
        job.stage,
        job.start_date.as_deref().unwrap_or(""),
        job.end_date.as_deref().unwrap_or(""),
        job.budget_revenue.as_deref().unwrap_or(""),
        job.budget_cost.as_deref().unwrap_or(""),
        job.origin.as_deref().unwrap_or(""),
        job.destination.as_deref().unwrap_or(""),
        job.tracking_reference.as_deref().unwrap_or(""),
        format!("{}:{}", group_numbering, job.notes),
        job.default_activity_id
            .map(|id| id.to_string())
            .unwrap_or_default(),
        job.default_expense_category_id
            .map(|id| id.to_string())
            .unwrap_or_default(),
    )
}

async fn create_job(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<JobBody>, JsonRejection>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(mut body) = body.map_err(|_| ApiError::InvalidRequest)?;
    let kind = crate::recurring_projects::normalize_kind(body.kind.as_deref())?;
    let recurring_input = body.recurring.take();
    let assign_number = body.code.trim().is_empty();
    let group_numbering = body.group_numbering && assign_number;
    let idempotency_key = body.idempotency_key.clone();
    if let Some(key) = idempotency_key.as_deref() {
        crate::ledger::validate_key(key).map_err(ledger_error)?;
    }
    if assign_number && group_numbering && body.vertical_id.is_some() {
        return Err(ApiError::validation(
            "numbering_context_conflict",
            "A reference belongs to one vertical or to the group, not both.",
        ));
    }
    if assign_number && !group_numbering && body.vertical_id.is_none() {
        return Err(ApiError::validation(
            "numbering_context_required",
            "Choose a business vertical with a registered code, or an explicit group reference. A missing vertical is not numbered as the group.",
        ));
    }
    let mut job = clean_job(&state.pool, company_id, body, assign_number).await?;
    let agreement = if kind == "recurring" {
        let input = recurring_input.ok_or(ApiError::validation(
            "recurring_project",
            "Enter the rent, billing dates, tax code, and income account.",
        ))?;
        let prepared = crate::recurring_projects::prepare(
            &state.pool,
            company_id,
            job.organization_id,
            job.responsible_user_id,
            input,
        )
        .await?;
        if job.start_date.is_none() {
            job.start_date = Some(prepared.agreement_start.clone());
        }
        if job.end_date.is_none() {
            job.end_date = prepared.contract_end.clone();
        }
        Some(prepared)
    } else if recurring_input.is_some() {
        return Err(ApiError::validation(
            "recurring_project",
            "Rent billing is only saved on a recurring project.",
        ));
    } else {
        None
    };
    let numbering_vertical = if group_numbering {
        None
    } else {
        job.vertical_id
    };
    scope
        .require_writable(&state.pool, numbering_vertical)
        .await?;
    if assign_number {
        crate::numbering::ensure_series_if_absent(
            &state.pool,
            company_id,
            &account.token_hash,
            numbering_vertical,
            group_numbering,
            &["OPS"],
        )
        .await
        .map_err(ledger_error)?;
    }
    let mut fingerprint = project_fingerprint(&job, group_numbering);
    fingerprint.push('\n');
    fingerprint.push_str(kind);
    if let Some(agreement) = &agreement {
        fingerprint.push('\n');
        fingerprint.push_str(&crate::recurring_projects::agreement_fingerprint(agreement));
    }
    let mut tx = state.pool.begin().await?;
    if let Some(key) = idempotency_key.as_deref() {
        sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))")
            .bind(format!("{company_id}:{key}"))
            .execute(&mut *tx)
            .await?;
        let existing = sqlx::query_as::<_, (Uuid, String)>(
            "SELECT job_id, request_fingerprint FROM job_create_keys
             WHERE company_id = $1 AND idempotency_key = $2",
        )
        .bind(company_id)
        .bind(key)
        .fetch_optional(&mut *tx)
        .await?;
        if let Some((job_id, stored)) = existing {
            if stored != fingerprint {
                return Err(ApiError::conflict(
                    "idempotency_conflict",
                    "This idempotency key was already used for a different project.",
                ));
            }
            let saved = load_job(&state.pool, company_id, job_id).await?;
            tx.commit().await?;
            return Ok(Json(json!({"job": saved})));
        }
    }
    check_job_ownership(&mut tx, company_id, job.vertical_id, job.organization_id).await?;
    if assign_number {
        job.code =
            allocate_project_code(&mut tx, company_id, numbering_vertical, group_numbering).await?;
    }
    let id = sqlx::query_scalar::<_, Uuid>(
        "INSERT INTO jobs (company_id, vertical_id, code, name, organization_id, responsible_user_id,
                           stage, start_date, end_date, budget_revenue, budget_cost, notes, created_by,
                           default_activity_id, default_expense_category_id, kind,
                           origin, destination, tracking_reference)
         VALUES ($1, $2, $3, $4, $5, $6, $7, $8::date, $9::date, $10::numeric, $11::numeric, $12, $13, $14, $15, $16, $17, $18, $19)
         RETURNING id",
    )
    .bind(company_id)
    .bind(job.vertical_id)
    .bind(&job.code)
    .bind(&job.name)
    .bind(job.organization_id)
    .bind(job.responsible_user_id)
    .bind(&job.stage)
    .bind(job.start_date.as_deref())
    .bind(job.end_date.as_deref())
    .bind(job.budget_revenue.as_deref())
    .bind(job.budget_cost.as_deref())
    .bind(&job.notes)
    .bind(account.id)
    .bind(job.default_activity_id)
    .bind(job.default_expense_category_id)
    .bind(kind)
    .bind(job.origin.as_deref())
    .bind(job.destination.as_deref())
    .bind(job.tracking_reference.as_deref())
    .fetch_one(&mut *tx)
    .await?;
    if let Some(agreement) = &agreement {
        crate::recurring_projects::save_agreement(&mut tx, company_id, id, agreement).await?;
    }
    if let Some(key) = idempotency_key.as_deref() {
        sqlx::query(
            "INSERT INTO job_create_keys (company_id, idempotency_key, request_fingerprint, job_id)
             VALUES ($1, $2, $3, $4)",
        )
        .bind(company_id)
        .bind(key)
        .bind(&fingerprint)
        .bind(id)
        .execute(&mut *tx)
        .await?;
    }
    audit(
        &mut tx,
        "job_created",
        account.id,
        company_id,
        ("job", id),
        &format!("{} {}", job.code, job.name),
    )
    .await?;
    tx.commit().await?;
    Ok(Json(
        json!({"job": load_job(&state.pool, company_id, id).await?}),
    ))
}

async fn update_job(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, job_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<JobBody>, JsonRejection>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| ApiError::InvalidRequest)?;
    let requested_kind = body.kind.clone();
    let version = body.version.ok_or(ApiError::InvalidRequest)?;
    let job = clean_job(&state.pool, company_id, body, false).await?;
    let mut tx = state.pool.begin().await?;
    let current = lock_job(&mut tx, company_id, job_id).await?;
    if let Some(requested) = requested_kind.as_deref() {
        let requested = crate::recurring_projects::normalize_kind(Some(requested))?;
        if requested != current.kind {
            return Err(ApiError::conflict(
                "job_kind_locked",
                "The project type cannot be changed.",
            ));
        }
    }
    scope.require_visible(current.vertical_id)?;
    scope
        .require_writable(&state.pool, current.vertical_id)
        .await?;
    if current.version != version {
        return Err(ApiError::conflict(
            "stale_job",
            "Someone else changed this job. Refresh to see the latest version.",
        ));
    }
    check_job_ownership(&mut tx, company_id, job.vertical_id, job.organization_id).await?;
    if job.organization_id != current.organization_id {
        let other_client = sqlx::query_scalar::<_, bool>(
            "SELECT EXISTS (
                 SELECT 1 FROM sales_invoices i
                 WHERE i.company_id = $1 AND i.organization_id IS DISTINCT FROM $3
                   AND (i.job_id = $2 OR EXISTS (
                       SELECT 1 FROM job_allocations a JOIN sales_invoice_lines l ON l.id = a.source_line_id
                       WHERE a.job_id = $2 AND a.released_at IS NULL
                         AND a.source_kind = 'invoice_line' AND l.invoice_id = i.id)))",
        )
        .bind(company_id)
        .bind(job_id)
        .bind(job.organization_id)
        .fetch_one(&mut *tx)
        .await?;
        if job.organization_id.is_some() && other_client {
            return Err(ApiError::validation(
                "project_client",
                "Invoices of another customer are linked to this project, so its client cannot be set to this customer.",
            ));
        }
    }
    if job.vertical_id != current.vertical_id {
        scope.require_writable(&state.pool, job.vertical_id).await?;
        let linked = sqlx::query_scalar::<_, bool>(
            "SELECT EXISTS (SELECT 1 FROM job_allocations WHERE job_id = $1 AND released_at IS NULL)
                 OR EXISTS (SELECT 1 FROM sales_quotations WHERE job_id = $1)
                 OR EXISTS (SELECT 1 FROM sales_invoices WHERE job_id = $1)
                 OR EXISTS (SELECT 1 FROM supplier_bills WHERE job_id = $1)
                 OR EXISTS (SELECT 1 FROM direct_expenses WHERE job_id = $1)",
        )
        .bind(job_id)
        .fetch_one(&mut *tx)
        .await?;
        if linked {
            return Err(ApiError::conflict(
                "job_vertical_locked",
                "The vertical cannot change while documents are linked to this job.",
            ));
        }
    }
    sqlx::query(
        "UPDATE jobs SET vertical_id = $3, code = $4, name = $5, organization_id = $6,
                responsible_user_id = $7, stage = $8, start_date = $9::date, end_date = $10::date,
                budget_revenue = $11::numeric, budget_cost = $12::numeric, notes = $13,
                default_activity_id = $14, default_expense_category_id = $15,
                origin = $16, destination = $17, tracking_reference = $18,
                version = version + 1, updated_at = now()
         WHERE id = $1 AND company_id = $2",
    )
    .bind(job_id)
    .bind(company_id)
    .bind(job.vertical_id)
    .bind(&job.code)
    .bind(&job.name)
    .bind(job.organization_id)
    .bind(job.responsible_user_id)
    .bind(&job.stage)
    .bind(job.start_date.as_deref())
    .bind(job.end_date.as_deref())
    .bind(job.budget_revenue.as_deref())
    .bind(job.budget_cost.as_deref())
    .bind(&job.notes)
    .bind(job.default_activity_id)
    .bind(job.default_expense_category_id)
    .bind(job.origin.as_deref())
    .bind(job.destination.as_deref())
    .bind(job.tracking_reference.as_deref())
    .execute(&mut *tx)
    .await?;
    if current.kind == "recurring" {
        if let Some(end) = job.end_date.as_deref() {
            let first = sqlx::query_scalar::<_, String>(
                "SELECT first_billing_date::text FROM recurring_agreements
                 WHERE company_id = $1 AND job_id = $2",
            )
            .bind(company_id)
            .bind(job_id)
            .fetch_optional(&mut *tx)
            .await?;
            if first.as_deref().is_some_and(|first| end < first) {
                return Err(ApiError::validation(
                    "contract_end",
                    "The contract end cannot be before the first billing date.",
                ));
            }
        }
        crate::recurring_projects::sync_contract_end(
            &mut tx,
            company_id,
            job_id,
            job.end_date.as_deref(),
        )
        .await?;
    }
    let detail = if current.stage == job.stage {
        format!("{} {}", job.code, job.name)
    } else {
        format!(
            "{} {}; stage {} -> {}",
            job.code, job.name, current.stage, job.stage
        )
    };
    audit(
        &mut tx,
        "job_updated",
        account.id,
        company_id,
        ("job", job_id),
        &detail,
    )
    .await?;
    tx.commit().await?;
    Ok(Json(
        json!({"job": load_job(&state.pool, company_id, job_id).await?}),
    ))
}

pub(crate) struct LockedJob {
    pub(crate) vertical_id: Option<Uuid>,
    pub(crate) organization_id: Option<Uuid>,
    pub(crate) stage: String,
    pub(crate) kind: String,
    version: i64,
    pub(crate) code: String,
    pub(crate) name: String,
}

pub(crate) async fn lock_job(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    job_id: Uuid,
) -> Result<LockedJob, ApiError> {
    let row = sqlx::query_as::<
        _,
        (
            Option<Uuid>,
            Option<Uuid>,
            String,
            String,
            i64,
            String,
            String,
        ),
    >(
        "SELECT vertical_id, organization_id, stage, kind, version, code, name FROM jobs
         WHERE id = $1 AND company_id = $2 FOR UPDATE",
    )
    .bind(job_id)
    .bind(company_id)
    .fetch_optional(&mut **tx)
    .await?
    .ok_or(ApiError::NotFound)?;
    Ok(LockedJob {
        vertical_id: row.0,
        organization_id: row.1,
        stage: row.2,
        kind: row.3,
        version: row.4,
        code: row.5,
        name: row.6,
    })
}

/// The Zoom commercial registration a vertical is confirmed under.
async fn vertical_cr(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    vertical_id: Option<Uuid>,
) -> Result<Option<Uuid>, ApiError> {
    let Some(vertical_id) = vertical_id else {
        return Ok(None);
    };
    Ok(sqlx::query_scalar::<_, Uuid>(
        "SELECT registration_id FROM vertical_cr_bindings
         WHERE company_id = $1 AND vertical_id = $2 AND confirmed",
    )
    .bind(company_id)
    .bind(vertical_id)
    .fetch_optional(&mut **tx)
    .await?)
}

/// The Zoom commercial registration that owns a client.
async fn client_cr(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    organization_id: Option<Uuid>,
) -> Result<Option<Uuid>, ApiError> {
    let Some(organization_id) = organization_id else {
        return Ok(None);
    };
    Ok(sqlx::query_scalar::<_, Option<Uuid>>(
        "SELECT owning_registration_id FROM organizations WHERE id = $1 AND company_id = $2",
    )
    .bind(organization_id)
    .bind(company_id)
    .fetch_optional(&mut **tx)
    .await?
    .flatten())
}

fn cr_conflict() -> ApiError {
    ApiError::conflict(
        "project_cr_conflict",
        "The project, its client, and the document are not under the same Zoom commercial registration.",
    )
}

/// A job's own vertical and client must name the same Zoom CR.
async fn check_job_ownership(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    vertical_id: Option<Uuid>,
    organization_id: Option<Uuid>,
) -> Result<(), ApiError> {
    let by_vertical = vertical_cr(tx, company_id, vertical_id).await?;
    let by_client = client_cr(tx, company_id, organization_id).await?;
    match (by_vertical, by_client) {
        (Some(a), Some(b)) if a != b => Err(cr_conflict()),
        _ => Ok(()),
    }
}

/// Who and what a document line or document belongs to, for the project
/// ownership rules. `sales` is true for customer documents, whose customer is
/// the client; cost documents carry an optional customer attribution.
pub(crate) struct DocumentOwner {
    pub(crate) sales: bool,
    pub(crate) organization_id: Option<Uuid>,
    pub(crate) vertical_id: Option<Uuid>,
}

pub(crate) async fn document_owner(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    kind: &str,
    document_id: Uuid,
) -> Result<DocumentOwner, ApiError> {
    let (sales, sql) = match kind {
        "sales_invoice" | "invoice_line" => (
            true,
            "SELECT organization_id, vertical_id FROM sales_invoices WHERE id = $1 AND company_id = $2",
        ),
        "customer_correction_line" | "customer_credit" | "customer_charge" => (
            true,
            "SELECT organization_id, vertical_id FROM customer_corrections WHERE id = $1 AND company_id = $2",
        ),
        "supplier_bill" | "bill_line" => (
            false,
            "SELECT customer_organization_id, vertical_id FROM supplier_bills WHERE id = $1 AND company_id = $2",
        ),
        "direct_expense" | "expense_line" => (
            false,
            "SELECT customer_organization_id, vertical_id FROM direct_expenses WHERE id = $1 AND company_id = $2",
        ),
        "supplier_correction_line" | "supplier_credit" | "supplier_charge" => (
            false,
            "SELECT NULL::uuid, vertical_id FROM supplier_corrections WHERE id = $1 AND company_id = $2",
        ),
        "journal_line" | "journal" => (
            false,
            "SELECT NULL::uuid, vertical_id FROM journals WHERE id = $1 AND company_id = $2",
        ),
        "sales_quotation" => (
            true,
            "SELECT organization_id, vertical_id FROM sales_quotations WHERE id = $1 AND company_id = $2",
        ),
        _ => return Err(ApiError::InvalidRequest),
    };
    let (organization_id, vertical_id) = sqlx::query_as::<_, (Option<Uuid>, Option<Uuid>)>(sql)
        .bind(document_id)
        .bind(company_id)
        .fetch_optional(&mut **tx)
        .await?
        .ok_or(ApiError::NotFound)?;
    Ok(DocumentOwner {
        sales,
        organization_id,
        vertical_id,
    })
}

/// The ownership rules between a project and a document attributed to it:
/// the same company (every lookup is company scoped), the job's client, and
/// one Zoom commercial registration. A document filed under another vertical
/// is accepted when both sides resolve to that same registration. A project
/// vertical with no registration of its own uses its client's registration,
/// which is how a logistics project takes an invoice issued by the client's
/// legal entity. Different registrations stay apart. `whole_document` is
/// false for a share of some lines of a cost document, which may serve
/// several clients, so its customer attribution is not compared.
pub(crate) async fn check_project_owner(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    job: &LockedJob,
    document: &DocumentOwner,
    whole_document: bool,
) -> Result<(), ApiError> {
    if let Some(required) = job.vertical_id
        && document.vertical_id != Some(required)
    {
        let job_registration = match vertical_cr(tx, company_id, job.vertical_id).await? {
            Some(id) => Some(id),
            None => client_cr(tx, company_id, job.organization_id).await?,
        };
        let document_registration = match vertical_cr(tx, company_id, document.vertical_id).await? {
            Some(id) => Some(id),
            None => client_cr(tx, company_id, document.organization_id).await?,
        };
        if job_registration.is_none() || job_registration != document_registration {
            return Err(vertical_mismatch());
        }
    }
    if let Some(client) = job.organization_id {
        let compare = document.sales || whole_document;
        if compare && document.organization_id.is_some() && document.organization_id != Some(client)
        {
            return Err(ApiError::validation(
                "project_client",
                if document.sales {
                    "The invoice customer is not the project's client. Choose a project for this client."
                } else {
                    "The customer attribution of this document is not the project's client."
                },
            ));
        }
    }
    let job_cr = match vertical_cr(tx, company_id, job.vertical_id).await? {
        Some(id) => Some(id),
        None => client_cr(tx, company_id, job.organization_id).await?,
    };
    let Some(job_cr) = job_cr else {
        return Ok(());
    };
    if let Some(document_cr) = vertical_cr(tx, company_id, document.vertical_id).await?
        && document_cr != job_cr
    {
        return Err(cr_conflict());
    }
    if document.sales
        && let Some(owner) = client_cr(tx, company_id, document.organization_id).await?
        && owner != job_cr
    {
        return Err(cr_conflict());
    }
    Ok(())
}

async fn load_job(pool: &PgPool, company_id: Uuid, job_id: Uuid) -> Result<Job, ApiError> {
    let sql = format!(
        "SELECT {JOB_COLUMNS} FROM jobs jb {JOB_JOINS} WHERE jb.id = $1 AND jb.company_id = $2"
    );
    sqlx::query_as::<_, Job>(AssertSqlSafe(sql))
        .bind(job_id)
        .bind(company_id)
        .fetch_optional(pool)
        .await?
        .ok_or(ApiError::NotFound)
}

async fn visible_job(
    state: &ApiState,
    scope: &Scope,
    company_id: Uuid,
    job_id: Uuid,
) -> Result<Job, ApiError> {
    let job = load_job(&state.pool, company_id, job_id).await?;
    scope.require_visible(job.vertical_id)?;
    Ok(job)
}

#[derive(Deserialize)]
struct FigureQuery {
    from: Option<String>,
    to: Option<String>,
    as_of: Option<String>,
    basis: Option<String>,
}

async fn today(pool: &PgPool) -> Result<String, ApiError> {
    Ok(sqlx::query_scalar::<_, String>("SELECT CURRENT_DATE::text")
        .fetch_one(pool)
        .await?)
}

/// The dates one set of project figures covers. Posted revenue and cost count
/// when their accounting date is within `from..=to`; cash and open amounts are
/// as of `as_of`. Lifetime has no bounds, As of ends on its date, and Period
/// runs from its start to its end and shows cash at the end.
pub(crate) struct FigureWindow {
    basis: &'static str,
    from: Option<String>,
    to: Option<String>,
    as_of: String,
}

impl FigureWindow {
    async fn parse(
        pool: &PgPool,
        basis: Option<&str>,
        from: Option<&str>,
        to: Option<&str>,
        as_of: Option<&str>,
    ) -> Result<Self, ApiError> {
        let from = optional_date(from)?;
        let to = optional_date(to)?;
        let as_of = optional_date(as_of)?;
        let basis = match basis.map(str::trim) {
            Some("lifetime") => "lifetime",
            Some("as_of") => "as_of",
            Some("period") => "period",
            None | Some("") if from.is_some() || to.is_some() => "period",
            None | Some("") if as_of.is_some() => "as_of",
            None | Some("") => "lifetime",
            Some(_) => {
                return Err(ApiError::validation(
                    "figure_basis",
                    "Choose Lifetime, As of, or Period.",
                ));
            }
        };
        match basis {
            "lifetime" => {
                if from.is_some() || to.is_some() || as_of.is_some() {
                    return Err(ApiError::validation(
                        "figure_basis",
                        "Lifetime figures have no dates. Choose As of or Period to pick dates.",
                    ));
                }
                Ok(Self {
                    basis,
                    from: None,
                    to: None,
                    as_of: today(pool).await?,
                })
            }
            "as_of" => {
                if from.is_some() || to.is_some() {
                    return Err(ApiError::validation(
                        "figure_basis",
                        "As of takes one date. Choose Period for a start and an end date.",
                    ));
                }
                let as_of = match as_of {
                    Some(date) => date,
                    None => today(pool).await?,
                };
                Ok(Self {
                    basis,
                    from: None,
                    to: Some(as_of.clone()),
                    as_of,
                })
            }
            _ => {
                let (Some(from), Some(to)) = (from, to) else {
                    return Err(ApiError::validation(
                        "invalid_date",
                        "Enter a start date and an end date.",
                    ));
                };
                if from > to {
                    return Err(ApiError::validation(
                        "date_range",
                        "The start date cannot be after the end date.",
                    ));
                }
                if as_of.as_ref().is_some_and(|date| *date != to) {
                    return Err(ApiError::validation(
                        "figure_basis",
                        "A period shows cash at its end date.",
                    ));
                }
                Ok(Self {
                    basis,
                    from: Some(from),
                    as_of: to.clone(),
                    to: Some(to),
                })
            }
        }
    }

    async fn from_query(pool: &PgPool, query: &FigureQuery) -> Result<Self, ApiError> {
        Self::parse(
            pool,
            query.basis.as_deref(),
            query.from.as_deref(),
            query.to.as_deref(),
            query.as_of.as_deref(),
        )
        .await
    }

    fn json(&self) -> Value {
        let label = match self.basis {
            "lifetime" => format!("Lifetime, cash as of {}", self.as_of),
            "as_of" => format!("As of {}", self.as_of),
            _ => format!(
                "Period {} to {}",
                self.from.as_deref().unwrap_or(""),
                self.to.as_deref().unwrap_or("")
            ),
        };
        json!({
            "basis": self.basis,
            "from": self.from,
            "to": self.to,
            "as_of": self.as_of,
            "label": label,
        })
    }
}

async fn preview_recurring(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<crate::recurring_projects::PreviewInput>, JsonRejection>,
) -> Result<Json<Value>, ApiError> {
    let _scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let Json(body) = body.map_err(|_| ApiError::InvalidRequest)?;
    let today = crate::recurring_projects::company_today(&state.pool).await?;
    Ok(Json(crate::recurring_projects::preview(&body, today)?))
}

async fn end_agreement(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, job_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let job = visible_job(&state, &scope, company_id, job_id).await?;
    scope.require_writable(&state.pool, job.vertical_id).await?;
    let recurring =
        crate::recurring_projects::end_agreement(&state.pool, company_id, job_id).await?;
    Ok(Json(json!({
        "job": load_job(&state.pool, company_id, job_id).await?,
        "recurring": recurring,
    })))
}

#[derive(Deserialize, Default)]
struct RepeatBody {
    #[serde(default)]
    idempotency_key: Option<String>,
}

/// A new logistics shipment with the same customer and route. The new project
/// receives its own OPS number. Tracking references, invoices, supplier bills,
/// and payments are not copied.
async fn repeat_shipment(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, job_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<RepeatBody>, JsonRejection>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| ApiError::InvalidRequest)?;
    let source = visible_job(&state, &scope, company_id, job_id).await?;
    if source.kind == "recurring" {
        return Err(ApiError::validation(
            "repeat_shipment",
            "A recurring agreement is not repeated as a shipment.",
        ));
    }
    scope
        .require_writable(&state.pool, source.vertical_id)
        .await?;
    if let Some(key) = body.idempotency_key.as_deref() {
        crate::ledger::validate_key(key).map_err(ledger_error)?;
    }
    let group_numbering = source.vertical_id.is_none();
    crate::numbering::ensure_series_if_absent(
        &state.pool,
        company_id,
        &account.token_hash,
        source.vertical_id,
        group_numbering,
        &["OPS"],
    )
    .await
    .map_err(ledger_error)?;
    let fingerprint = format!(
        "repeat\n{}\n{}\n{}\n{}\n{}",
        source.id,
        source.name,
        source.origin.as_deref().unwrap_or(""),
        source.destination.as_deref().unwrap_or(""),
        source
            .organization_id
            .map(|id| id.to_string())
            .unwrap_or_default()
    );
    let mut tx = state.pool.begin().await?;
    if let Some(key) = body.idempotency_key.as_deref() {
        sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))")
            .bind(format!("{company_id}:{key}"))
            .execute(&mut *tx)
            .await?;
        let existing = sqlx::query_as::<_, (Uuid, String)>(
            "SELECT job_id, request_fingerprint FROM job_create_keys
             WHERE company_id = $1 AND idempotency_key = $2",
        )
        .bind(company_id)
        .bind(key)
        .fetch_optional(&mut *tx)
        .await?;
        if let Some((existing_id, stored)) = existing {
            if stored != fingerprint {
                return Err(ApiError::conflict(
                    "idempotency_conflict",
                    "This idempotency key was already used for a different project.",
                ));
            }
            let saved = load_job(&state.pool, company_id, existing_id).await?;
            tx.commit().await?;
            return Ok(Json(json!({"job": saved})));
        }
    }
    let code = allocate_project_code(
        &mut tx,
        company_id,
        source.vertical_id,
        group_numbering,
    )
    .await?;
    let id = sqlx::query_scalar::<_, Uuid>(
        "INSERT INTO jobs (
            company_id, vertical_id, code, name, organization_id, stage, notes, created_by,
            kind, origin, destination
         )
         VALUES ($1, $2, $3, $4, $5, 'planned', '', $6, 'logistics_shipment', $7, $8)
         RETURNING id",
    )
    .bind(company_id)
    .bind(source.vertical_id)
    .bind(&code)
    .bind(&source.name)
    .bind(source.organization_id)
    .bind(account.id)
    .bind(source.origin.as_deref())
    .bind(source.destination.as_deref())
    .fetch_one(&mut *tx)
    .await?;
    if let Some(key) = body.idempotency_key.as_deref() {
        sqlx::query(
            "INSERT INTO job_create_keys (company_id, idempotency_key, request_fingerprint, job_id)
             VALUES ($1, $2, $3, $4)",
        )
        .bind(company_id)
        .bind(key)
        .bind(&fingerprint)
        .bind(id)
        .execute(&mut *tx)
        .await?;
    }
    tx.commit().await?;
    Ok(Json(json!({
        "job": load_job(&state.pool, company_id, id).await?,
    })))
}

async fn get_job(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, job_id)): Path<(Uuid, Uuid)>,
    Query(query): Query<FigureQuery>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let mut job = visible_job(&state, &scope, company_id, job_id).await?;
    let recurring = if job.kind == "recurring" {
        crate::recurring_projects::billing_history(&state.pool, company_id, job_id).await?
    } else {
        Value::Null
    };
    if !costs_visible(&scope) {
        job.budget_revenue = None;
        job.budget_cost = None;
        return Ok(Json(json!({
            "job": job,
            "costs_visible": false,
            "profit": null,
            "cash": null,
            "recurring": recurring,
        })));
    }
    let window = FigureWindow::from_query(&state.pool, &query).await?;
    let mut body = job_figures(&state.pool, company_id, job_id, &window).await?;
    body["review"] = crate::business_results::project_review(
        &state.pool,
        company_id,
        job_id,
        window.from.as_deref(),
        window.to.as_deref(),
    )
    .await?;
    body["job"] = json!(job);
    body["costs_visible"] = json!(true);
    body["recurring"] = recurring;
    Ok(Json(body))
}

/// Profit and cash of one job, as both the job page and the invoice project
/// summary show them. Revenue and cost are ex VAT by accounting date within
/// the window; cash is the job's proportional share of its documents as of
/// the window's cash date.
pub(crate) async fn job_figures(
    pool: &PgPool,
    company_id: Uuid,
    job_id: Uuid,
    window: &FigureWindow,
) -> Result<Value, ApiError> {
    let from = window.from.as_deref();
    let to = window.to.as_deref();
    let as_of = window.as_of.as_str();
    let sql = format!(
        "WITH {ATTRIBUTION},
         rolled AS (
             SELECT COALESCE(SUM(job_revenue) FILTER (WHERE ($3::date IS NULL OR accounting_date >= $3::date) AND ($4::date IS NULL OR accounting_date <= $4::date)), 0) AS revenue,
                    COALESCE(SUM(job_cost) FILTER (WHERE ($3::date IS NULL OR accounting_date >= $3::date) AND ($4::date IS NULL OR accounting_date <= $4::date)), 0) AS posted_cost,
                    COUNT(*) FILTER (WHERE side = 'cost') AS cost_documents,
                    COUNT(DISTINCT document_id) FILTER (WHERE ($3::date IS NULL OR accounting_date >= $3::date) AND ($4::date IS NULL OR accounting_date <= $4::date)) AS documents
             FROM attributed
             WHERE job_id = $2
         ),
         chosen AS (
             SELECT revenue,
                    posted_cost AS cost,
                    documents
             FROM rolled
         )
         SELECT round(revenue, 3)::text,
                round(cost, 3)::text,
                round(revenue - cost, 3)::text,
                CASE WHEN revenue = 0 THEN NULL
                     ELSE round((revenue - cost) * 100 / revenue, 2)::text
                END,
                documents
         FROM chosen"
    );
    let (revenue, cost, margin, margin_percent, documents) =
        sqlx::query_as::<_, (String, String, String, Option<String>, i64)>(AssertSqlSafe(sql))
            .bind(company_id)
            .bind(job_id)
            .bind(from)
            .bind(to)
            .fetch_one(pool)
            .await?;
    let sql = format!(
        "WITH {ATTRIBUTION} {CASH}
         SELECT CASE WHEN document_kind IN ('sales_invoice', 'customer_credit', 'customer_charge')
                     THEN 'sales' ELSE 'purchases' END AS side,
                round(COALESCE(SUM(job_total), 0), 3)::text,
                round(COALESCE(SUM(job_total - job_open), 0), 3)::text,
                round(COALESCE(SUM(job_open), 0), 3)::text
         FROM cash
         GROUP BY 1"
    );
    let rows = sqlx::query_as::<_, (String, String, String, String)>(AssertSqlSafe(sql))
        .bind(company_id)
        .bind(job_id)
        .bind(as_of)
        .bind(None::<Uuid>)
        .fetch_all(pool)
        .await?;
    let side = |name: &str| {
        rows.iter()
            .find(|row| row.0 == name)
            .map(|row| json!({"total": row.1, "settled": row.2, "open": row.3}))
            .unwrap_or_else(|| json!({"total": "0.000", "settled": "0.000", "open": "0.000"}))
    };
    Ok(json!({
        "window": window.json(),
        "profit": {
            "from": from,
            "to": to,
            "revenue": revenue,
            "cost": cost,
            "margin": margin,
            "margin_percent": margin_percent,
            "documents": documents,
        },
        "cash": {
            "as_of": as_of,
            "basis": "Attributed (proportional)",
            "sales": side("sales"),
            "purchases": side("purchases"),
        },
    }))
}

#[derive(Serialize, sqlx::FromRow)]
struct AttributedLine {
    side: String,
    document_kind: String,
    document_id: Uuid,
    document_number: Option<String>,
    accounting_date: String,
    phase: i32,
    source_kind: String,
    source_line_id: Uuid,
    line_number: i32,
    description: Option<String>,
    via: String,
    allocation_id: Option<Uuid>,
    percent: String,
    revenue: String,
    cost: String,
    gross: String,
}

async fn job_lines(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, job_id)): Path<(Uuid, Uuid)>,
    Query(query): Query<FigureQuery>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    visible_job(&state, &scope, company_id, job_id).await?;
    require_costs(&scope)?;
    let window = FigureWindow::from_query(&state.pool, &query).await?;
    let sql = format!(
        "WITH {ATTRIBUTION}
         SELECT side, document_kind, document_id, document_number, accounting_date::text,
                phase, own_kind AS source_kind, own_id AS source_line_id, line_number, description,
                via, allocation_id, percent::text, job_revenue::text AS revenue,
                job_cost::text AS cost, job_gross::text AS gross
         FROM attributed
         WHERE job_id = $2
           AND ($3::date IS NULL OR accounting_date >= $3::date)
           AND ($4::date IS NULL OR accounting_date <= $4::date)
         ORDER BY accounting_date, document_number, line_number, phase DESC
         LIMIT 2000"
    );
    let lines = sqlx::query_as::<_, AttributedLine>(AssertSqlSafe(sql))
        .bind(company_id)
        .bind(job_id)
        .bind(window.from.as_deref())
        .bind(window.to.as_deref())
        .fetch_all(&state.pool)
        .await?;
    Ok(Json(json!({"window": window.json(), "lines": lines})))
}

#[derive(Serialize, sqlx::FromRow)]
struct JobDocument {
    document_kind: String,
    document_id: Uuid,
    document_number: Option<String>,
    document_date: Option<String>,
    state: String,
    party: Option<String>,
    via: String,
    revenue: Option<String>,
    cost: Option<String>,
    total: Option<String>,
    open: Option<String>,
}

async fn job_documents(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, job_id)): Path<(Uuid, Uuid)>,
    Query(query): Query<FigureQuery>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    visible_job(&state, &scope, company_id, job_id).await?;
    require_costs(&scope)?;
    let window = FigureWindow::from_query(&state.pool, &query).await?;
    let sql = format!(
        "WITH {ATTRIBUTION} {CASH},
         posted AS (
             SELECT a.document_kind, a.document_id, MAX(a.document_number) AS document_number,
                    MIN(a.accounting_date) FILTER (WHERE a.phase = 1) AS document_date,
                    MAX(a.organization_id::text)::uuid AS organization_id,
                    string_agg(DISTINCT a.via, ',' ORDER BY a.via) AS via,
                    SUM(a.job_revenue) AS revenue, SUM(a.job_cost) AS cost,
                    bool_or(a.phase = -1) AS reversed
             FROM attributed a
             WHERE a.job_id = $2
               AND ($5::date IS NULL OR a.accounting_date >= $5::date)
               AND ($6::date IS NULL OR a.accounting_date <= $6::date)
             GROUP BY a.document_kind, a.document_id
         )
         SELECT p.document_kind, p.document_id, p.document_number, p.document_date::text,
                CASE WHEN p.reversed THEN 'reversed' ELSE 'posted' END AS state,
                o.name AS party, p.via,
                round(p.revenue, 3)::text AS revenue, round(p.cost, 3)::text AS cost,
                c.job_total::text AS total, c.job_open::text AS open
         FROM posted p
         LEFT JOIN organizations o ON o.id = p.organization_id
         LEFT JOIN cash c ON c.job_id = $2 AND c.document_kind = p.document_kind AND c.document_id = p.document_id
         UNION ALL
         SELECT 'sales_quotation', q.id, q.document_number, q.quotation_date::text, q.state, o.name,
                'header', NULL, NULL, q.total::text, NULL
         FROM sales_quotations q LEFT JOIN organizations o ON o.id = q.organization_id
         WHERE q.company_id = $1 AND q.job_id = $2
         UNION ALL
         SELECT 'sales_invoice', i.id, i.document_number, i.invoice_date::text, i.state, o.name,
                'header', NULL, NULL, i.total::text, NULL
         FROM sales_invoices i LEFT JOIN organizations o ON o.id = i.organization_id
         WHERE i.company_id = $1 AND i.job_id = $2 AND i.state <> 'issued'
         UNION ALL
         SELECT 'supplier_bill', b.id, b.document_number, b.bill_date::text, b.state, o.name,
                'header', NULL, NULL, b.total::text, NULL
         FROM supplier_bills b LEFT JOIN organizations o ON o.id = b.organization_id
         WHERE b.company_id = $1 AND b.job_id = $2 AND b.state <> 'posted'
         UNION ALL
         SELECT 'direct_expense', x.id, x.document_number, x.expense_date::text, x.state, o.name,
                'header', NULL, NULL, x.total::text, NULL
         FROM direct_expenses x LEFT JOIN organizations o ON o.id = x.organization_id
         WHERE x.company_id = $1 AND x.job_id = $2 AND x.state NOT IN ('posted', 'reversed')
         ORDER BY 4, 3"
    );
    let documents = sqlx::query_as::<_, JobDocument>(AssertSqlSafe(sql))
        .bind(company_id)
        .bind(job_id)
        .bind(&window.as_of)
        .bind(None::<Uuid>)
        .bind(window.from.as_deref())
        .bind(window.to.as_deref())
        .fetch_all(&state.pool)
        .await?;
    Ok(Json(json!({
        "window": window.json(),
        "as_of": window.as_of,
        "basis": "Attributed (proportional)",
        "documents": documents,
    })))
}

#[derive(Serialize, sqlx::FromRow)]
struct Suggestion {
    document_kind: String,
    document_id: Uuid,
    document_number: Option<String>,
    document_date: String,
    state: String,
    total: String,
    operation_reference: String,
    party: Option<String>,
    reason: String,
}

const SUGGESTIONS: &str = r#"
SELECT 'sales_invoice'::text AS document_kind, i.id AS document_id, i.document_number,
       i.invoice_date::text AS document_date, i.state, i.total::text AS total,
       COALESCE(i.operation_reference, '') AS operation_reference, o.name AS party,
       CASE WHEN q.id IS NOT NULL THEN 'quotation' ELSE 'operation_reference' END AS reason
FROM sales_invoices i
LEFT JOIN organizations o ON o.id = i.organization_id
LEFT JOIN sales_quotations q ON q.id = i.source_quotation_id AND q.job_id = $2
WHERE i.company_id = $1 AND i.state IN ('draft', 'issued') AND i.job_id IS NULL
  AND ($5::uuid IS NULL OR i.vertical_id = $5)
  AND (q.id IS NOT NULL OR lower(btrim(COALESCE(i.operation_reference, ''))) IN (lower($3), lower($4)))
  AND NOT EXISTS (
      SELECT 1 FROM sales_invoice_lines l
      JOIN job_allocations a ON a.source_kind = 'invoice_line' AND a.source_line_id = l.id
                            AND a.released_at IS NULL
      WHERE l.invoice_id = i.id
  )
  AND NOT EXISTS (
      SELECT 1 FROM job_suggestion_dismissals d
      WHERE d.job_id = $2 AND d.document_kind = 'sales_invoice' AND d.document_id = i.id
  )
  AND ($6::uuid[] IS NULL OR i.vertical_id = ANY($6::uuid[]) OR ($7::boolean AND i.vertical_id IS NULL))
  AND ($8::uuid IS NULL OR i.id = $8)
UNION ALL
SELECT 'sales_quotation', q.id, q.document_number, q.quotation_date::text, q.state, q.total::text,
       COALESCE(q.operation_reference, ''), o.name, 'operation_reference'
FROM sales_quotations q
LEFT JOIN organizations o ON o.id = q.organization_id
WHERE q.company_id = $1 AND q.state <> 'cancelled' AND q.job_id IS NULL
  AND ($5::uuid IS NULL OR q.vertical_id = $5)
  AND lower(btrim(COALESCE(q.operation_reference, ''))) IN (lower($3), lower($4))
  AND NOT EXISTS (
      SELECT 1 FROM job_suggestion_dismissals d
      WHERE d.job_id = $2 AND d.document_kind = 'sales_quotation' AND d.document_id = q.id
  )
  AND ($6::uuid[] IS NULL OR q.vertical_id = ANY($6::uuid[]) OR ($7::boolean AND q.vertical_id IS NULL))
  AND ($8::uuid IS NULL OR q.id = $8)
ORDER BY 4, 3
LIMIT 200
"#;

#[allow(clippy::too_many_arguments)]
async fn suggestions(
    pool: &PgPool,
    scope: &Scope,
    company_id: Uuid,
    job_id: Uuid,
    code: &str,
    name: &str,
    vertical: Option<Uuid>,
    only: Option<Uuid>,
) -> Result<Vec<Suggestion>, ApiError> {
    let filter = scope.list_filter(View::Company)?;
    Ok(sqlx::query_as::<_, Suggestion>(SUGGESTIONS)
        .bind(company_id)
        .bind(job_id)
        .bind(code.trim())
        .bind(name.trim())
        .bind(vertical)
        .bind(filter.ids.as_deref())
        .bind(filter.unassigned)
        .bind(only)
        .fetch_all(pool)
        .await?)
}

async fn list_suggestions(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, job_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let job = visible_job(&state, &scope, company_id, job_id).await?;
    let rows = suggestions(
        &state.pool,
        &scope,
        company_id,
        job_id,
        &job.code,
        &job.name,
        job.vertical_id,
        None,
    )
    .await?;
    Ok(Json(json!({
        "suggestions": rows,
        "note": "Suggested from the legacy operation reference. Nothing counts toward the job until you confirm it.",
    })))
}

#[derive(Deserialize)]
struct SuggestionBody {
    document_kind: String,
    document_id: Uuid,
}

/// Serializes every writer of one document's job attribution: allocations,
/// releases, replacements, header links, and confirmed suggestions all take
/// this lock before reading the document.
pub(crate) async fn lock_source(
    tx: &mut Transaction<'_, Postgres>,
    document_id: Uuid,
) -> Result<(), ApiError> {
    sqlx::query(
        "SELECT pg_advisory_xact_lock(hashtextextended('zoom-job-source:' || $1::text, 0))",
    )
    .bind(document_id)
    .execute(&mut **tx)
    .await?;
    Ok(())
}

async fn confirm_suggestion(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, job_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<SuggestionBody>, JsonRejection>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| ApiError::InvalidRequest)?;
    let kind = match body.document_kind.as_str() {
        "sales_invoice" | "sales_quotation" => body.document_kind.clone(),
        _ => return Err(ApiError::InvalidRequest),
    };
    let mut tx = state.pool.begin().await?;
    lock_source(&mut tx, body.document_id).await?;
    let job = lock_job(&mut tx, company_id, job_id).await?;
    scope.require_visible(job.vertical_id)?;
    require_open_job(&job)?;
    let (document_state, vertical, current_job, number) = if kind == "sales_invoice" {
        sqlx::query_as::<_, (String, Option<Uuid>, Option<Uuid>, Option<String>)>(
            "SELECT state, vertical_id, job_id, document_number FROM sales_invoices
             WHERE id = $1 AND company_id = $2 FOR UPDATE",
        )
    } else {
        sqlx::query_as::<_, (String, Option<Uuid>, Option<Uuid>, Option<String>)>(
            "SELECT state, vertical_id, job_id, document_number FROM sales_quotations
             WHERE id = $1 AND company_id = $2 FOR UPDATE",
        )
    }
    .bind(body.document_id)
    .bind(company_id)
    .fetch_optional(&mut *tx)
    .await?
    .ok_or(ApiError::NotFound)?;
    scope.require_visible(vertical)?;
    scope.require_writable(&state.pool, vertical).await?;
    if current_job == Some(job_id) {
        tx.commit().await?;
        return Ok(Json(json!({"confirmed": true, "changed": false})));
    }
    if current_job.is_some() {
        return Err(ApiError::conflict(
            "document_has_job",
            "This document already belongs to another job.",
        ));
    }
    let owner = document_owner(&mut tx, company_id, &kind, body.document_id).await?;
    check_project_owner(&mut tx, company_id, &job, &owner, true).await?;
    let label = number.unwrap_or_else(|| "draft".to_owned());
    if kind == "sales_invoice" && document_state == "issued" {
        let (other, mine, lines) = sqlx::query_as::<_, (i64, i64, i64)>(
            "SELECT COUNT(*) FILTER (WHERE a.job_id IS NOT NULL AND a.job_id <> $2),
                    COUNT(*) FILTER (WHERE a.job_id = $2),
                    (SELECT COUNT(*) FROM sales_invoice_lines WHERE invoice_id = $1)
             FROM sales_invoice_lines l
             LEFT JOIN job_allocations a ON a.source_kind = 'invoice_line'
                                        AND a.source_line_id = l.id AND a.released_at IS NULL
             WHERE l.invoice_id = $1",
        )
        .bind(body.document_id)
        .bind(job_id)
        .fetch_one(&mut *tx)
        .await?;
        if other > 0 {
            return Err(ApiError::conflict(
                "document_has_job",
                "Lines of this invoice are already allocated to another job.",
            ));
        }
        if mine == lines {
            tx.commit().await?;
            return Ok(Json(json!({"confirmed": true, "changed": false})));
        }
        still_suggested(
            &state.pool,
            &scope,
            company_id,
            job_id,
            &job,
            body.document_id,
        )
        .await?;
        allocate_whole_document(
            &mut tx,
            company_id,
            job_id,
            WHOLE_INVOICE,
            body.document_id,
            "suggestion",
            account.id,
        )
        .await?;
    } else {
        if kind == "sales_invoice" && document_state != "draft" {
            return Err(ApiError::conflict(
                "document_not_eligible",
                "Only draft or issued invoices can join a job.",
            ));
        }
        if kind == "sales_quotation" && document_state == "cancelled" {
            return Err(ApiError::conflict(
                "document_not_eligible",
                "A cancelled quotation cannot join a job.",
            ));
        }
        still_suggested(
            &state.pool,
            &scope,
            company_id,
            job_id,
            &job,
            body.document_id,
        )
        .await?;
        let sql = if kind == "sales_invoice" {
            "UPDATE sales_invoices SET job_id = $3 WHERE id = $1 AND company_id = $2"
        } else {
            "UPDATE sales_quotations SET job_id = $3 WHERE id = $1 AND company_id = $2"
        };
        sqlx::query(sql)
            .bind(body.document_id)
            .bind(company_id)
            .bind(job_id)
            .execute(&mut *tx)
            .await?;
    }
    audit(
        &mut tx,
        "job_suggestion_confirmed",
        account.id,
        company_id,
        ("job", job_id),
        &format!(
            "{} {label} confirmed for {}",
            kind.replace('_', " "),
            job.code
        ),
    )
    .await?;
    audit(
        &mut tx,
        "job_suggestion_confirmed",
        account.id,
        company_id,
        (kind.as_str(), body.document_id),
        &format!("Linked to job {} {}", job.code, job.name),
    )
    .await?;
    tx.commit().await?;
    Ok(Json(json!({"confirmed": true, "changed": true})))
}

async fn still_suggested(
    pool: &PgPool,
    scope: &Scope,
    company_id: Uuid,
    job_id: Uuid,
    job: &LockedJob,
    document_id: Uuid,
) -> Result<(), ApiError> {
    let rows = suggestions(
        pool,
        scope,
        company_id,
        job_id,
        &job.code,
        &job.name,
        job.vertical_id,
        Some(document_id),
    )
    .await?;
    if rows.is_empty() {
        Err(ApiError::conflict(
            "suggestion_gone",
            "This document no longer matches the job. Refresh the suggestions.",
        ))
    } else {
        Ok(())
    }
}

async fn dismiss_suggestion(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, job_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<SuggestionBody>, JsonRejection>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| ApiError::InvalidRequest)?;
    if !matches!(
        body.document_kind.as_str(),
        "sales_invoice" | "sales_quotation"
    ) {
        return Err(ApiError::InvalidRequest);
    }
    let mut tx = state.pool.begin().await?;
    lock_source(&mut tx, body.document_id).await?;
    let job = lock_job(&mut tx, company_id, job_id).await?;
    scope.require_visible(job.vertical_id)?;
    scope.require_writable(&state.pool, job.vertical_id).await?;
    let inserted = sqlx::query(
        "INSERT INTO job_suggestion_dismissals (company_id, job_id, document_kind, document_id, dismissed_by)
         SELECT $1, $2, $3, $4, $5
         WHERE EXISTS (SELECT 1 FROM sales_invoices WHERE id = $4 AND company_id = $1 AND $3 = 'sales_invoice')
            OR EXISTS (SELECT 1 FROM sales_quotations WHERE id = $4 AND company_id = $1 AND $3 = 'sales_quotation')
         ON CONFLICT DO NOTHING",
    )
    .bind(company_id)
    .bind(job_id)
    .bind(&body.document_kind)
    .bind(body.document_id)
    .bind(account.id)
    .execute(&mut *tx)
    .await?
    .rows_affected();
    if inserted > 0 {
        audit(
            &mut tx,
            "job_suggestion_dismissed",
            account.id,
            company_id,
            ("job", job_id),
            &format!(
                "{} suggestion dismissed",
                body.document_kind.replace('_', " ")
            ),
        )
        .await?;
    }
    tx.commit().await?;
    Ok(Json(json!({"dismissed": true})))
}

/// The tables of a document that can be linked to a project as a whole.
pub(crate) struct WholeDocument {
    kind: &'static str,
    table: &'static str,
    line_table: &'static str,
    line_parent: &'static str,
    line_kind: &'static str,
    posted_state: &'static str,
    label: &'static str,
}

pub(crate) const WHOLE_INVOICE: &WholeDocument = &WholeDocument {
    kind: "sales_invoice",
    table: "sales_invoices",
    line_table: "sales_invoice_lines",
    line_parent: "invoice_id",
    line_kind: "invoice_line",
    posted_state: "issued",
    label: "invoice",
};

pub(crate) const WHOLE_BILL: &WholeDocument = &WholeDocument {
    kind: "supplier_bill",
    table: "supplier_bills",
    line_table: "supplier_bill_lines",
    line_parent: "bill_id",
    line_kind: "bill_line",
    posted_state: "posted",
    label: "bill",
};

pub(crate) const WHOLE_EXPENSE: &WholeDocument = &WholeDocument {
    kind: "direct_expense",
    table: "direct_expenses",
    line_table: "direct_expense_lines",
    line_parent: "expense_id",
    line_kind: "expense_line",
    posted_state: "posted",
    label: "expense",
};

/// Shares every line of a posted document with one job at 100 percent. A
/// line that already has an active share for the job keeps it.
pub(crate) async fn allocate_whole_document(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    job_id: Uuid,
    document: &WholeDocument,
    document_id: Uuid,
    origin: &str,
    actor: Uuid,
) -> Result<u64, ApiError> {
    let sql = format!(
        "INSERT INTO job_allocations (company_id, job_id, source_kind, source_line_id, document_id,
                                      percent, origin, created_by)
         SELECT $1, $2, '{kind}', l.id, l.{parent}, 100, $4, $5
         FROM {lines} l
         WHERE l.{parent} = $3
         ON CONFLICT (source_kind, source_line_id, job_id) WHERE released_at IS NULL DO NOTHING",
        kind = document.line_kind,
        parent = document.line_parent,
        lines = document.line_table,
    );
    Ok(sqlx::query(AssertSqlSafe(sql))
        .bind(company_id)
        .bind(job_id)
        .bind(document_id)
        .bind(origin)
        .bind(actor)
        .execute(&mut **tx)
        .await?
        .rows_affected())
}

#[derive(Deserialize)]
struct LinkDocumentBody {
    document_kind: String,
    document_id: Uuid,
}

/// Links a whole document to a project. A draft takes the project on its
/// header. An issued invoice or a posted bill or expense keeps its document
/// and journal unchanged; each of its lines is shared with the project at
/// 100 percent through the audited allocations.
async fn link_document(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, job_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<LinkDocumentBody>, JsonRejection>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| ApiError::InvalidRequest)?;
    let document = match body.document_kind.as_str() {
        "sales_invoice" => WHOLE_INVOICE,
        "supplier_bill" => WHOLE_BILL,
        "direct_expense" => WHOLE_EXPENSE,
        _ => return Err(ApiError::InvalidRequest),
    };
    let mut tx = state.pool.begin().await?;
    lock_source(&mut tx, body.document_id).await?;
    let job = lock_job(&mut tx, company_id, job_id).await?;
    scope.require_visible(job.vertical_id)?;
    require_open_job(&job)?;
    let (document_state, vertical, current_job, number) = sqlx::query_as::<
        _,
        (String, Option<Uuid>, Option<Uuid>, Option<String>),
    >(AssertSqlSafe(format!(
        "SELECT state, vertical_id, job_id, document_number FROM {}
                 WHERE id = $1 AND company_id = $2 FOR UPDATE",
        document.table
    )))
    .bind(body.document_id)
    .bind(company_id)
    .fetch_optional(&mut *tx)
    .await?
    .ok_or(ApiError::NotFound)?;
    scope.require_visible(vertical)?;
    scope.require_writable(&state.pool, vertical).await?;
    let owner = document_owner(&mut tx, company_id, document.kind, body.document_id).await?;
    check_project_owner(&mut tx, company_id, &job, &owner, true).await?;
    let label = number.unwrap_or_else(|| "draft".to_owned());
    let via = if document_state == "draft" {
        if current_job == Some(job_id) {
            tx.commit().await?;
            return Ok(Json(
                json!({"linked": true, "changed": false, "via": "header"}),
            ));
        }
        if current_job.is_some() {
            return Err(ApiError::conflict(
                "document_has_job",
                "This draft already names another project. Change the project on the draft itself.",
            ));
        }
        sqlx::query(AssertSqlSafe(format!(
            "UPDATE {} SET job_id = $3 WHERE id = $1 AND company_id = $2",
            document.table
        )))
        .bind(body.document_id)
        .bind(company_id)
        .bind(job_id)
        .execute(&mut *tx)
        .await?;
        "header"
    } else if document_state == document.posted_state {
        let (other, mine, lines, shared) =
            sqlx::query_as::<_, (i64, i64, i64, i64)>(AssertSqlSafe(format!(
                "SELECT COUNT(*) FILTER (WHERE a.job_id IS NOT NULL AND a.job_id <> $2),
                        COUNT(DISTINCT l.id) FILTER (WHERE a.job_id = $2),
                        COUNT(DISTINCT l.id),
                        COUNT(a.id)
                 FROM {lines} l
                 LEFT JOIN job_allocations a ON a.source_kind = '{kind}'
                                            AND a.source_line_id = l.id AND a.released_at IS NULL
                 WHERE l.{parent} = $1",
                lines = document.line_table,
                kind = document.line_kind,
                parent = document.line_parent,
            )))
            .bind(body.document_id)
            .bind(job_id)
            .fetch_one(&mut *tx)
            .await?;
        if other > 0 {
            return Err(ApiError::conflict(
                "document_has_job",
                "Lines of this document are already shared with another project. Use Split lines to change the shares.",
            ));
        }
        if mine == lines || (current_job == Some(job_id) && shared == 0) {
            tx.commit().await?;
            return Ok(Json(
                json!({"linked": true, "changed": false, "via": "allocation"}),
            ));
        }
        if current_job.is_some() && current_job != Some(job_id) {
            return Err(ApiError::conflict(
                "document_has_job",
                "This document was posted under another project. Use Split lines to share it.",
            ));
        }
        allocate_whole_document(
            &mut tx,
            company_id,
            job_id,
            document,
            body.document_id,
            "manual",
            account.id,
        )
        .await?;
        "allocation"
    } else {
        return Err(ApiError::conflict(
            "source_not_eligible",
            "Only a draft, an issued invoice, or a posted bill or expense can be linked to a project.",
        ));
    };
    audit(
        &mut tx,
        if via == "header" {
            "job_link_changed"
        } else {
            "job_allocation_added"
        },
        account.id,
        company_id,
        ("job", job_id),
        &format!(
            "{} {label}: {}",
            document.label,
            if via == "header" {
                "draft linked"
            } else {
                "all lines 100%"
            }
        ),
    )
    .await?;
    audit(
        &mut tx,
        if via == "header" {
            "job_link_changed"
        } else {
            "job_allocation_added"
        },
        account.id,
        company_id,
        (document.kind, body.document_id),
        &format!(
            "Linked to project {} {}; the posted entry was not changed",
            job.code, job.name
        ),
    )
    .await?;
    tx.commit().await?;
    Ok(Json(json!({"linked": true, "changed": true, "via": via})))
}

/// The projects an invoice counts toward, with each project's whole figures.
/// The figures come from `job_figures`, the same calculation as the job page,
/// so the invoice and Operations > Jobs show the same numbers.
async fn invoice_project_summary(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, invoice_id)): Path<(Uuid, Uuid)>,
    Query(query): Query<FigureQuery>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let (document_state, vertical, header_job, organization_id, number) = sqlx::query_as::<
        _,
        (
            String,
            Option<Uuid>,
            Option<Uuid>,
            Option<Uuid>,
            Option<String>,
        ),
    >(
        "SELECT state, vertical_id, job_id, organization_id, document_number
             FROM sales_invoices WHERE id = $1 AND company_id = $2",
    )
    .bind(invoice_id)
    .bind(company_id)
    .fetch_optional(&state.pool)
    .await?
    .ok_or(ApiError::NotFound)?;
    scope.require_visible(vertical)?;
    let window = FigureWindow::from_query(&state.pool, &query).await?;
    let sql = format!(
        "WITH {ATTRIBUTION}
         SELECT job_id FROM attributed
         WHERE document_kind = 'sales_invoice' AND document_id = $2
         GROUP BY job_id ORDER BY job_id"
    );
    let counted = sqlx::query_scalar::<_, Uuid>(AssertSqlSafe(sql))
        .bind(company_id)
        .bind(invoice_id)
        .fetch_all(&state.pool)
        .await?;
    let mut ids = counted.clone();
    if let Some(header) = header_job
        && !ids.contains(&header)
    {
        ids.insert(0, header);
    }
    let visible = costs_visible(&scope);
    let mut projects = Vec::new();
    for id in ids {
        let job = load_job(&state.pool, company_id, id).await?;
        if !scope.can_see(job.vertical_id) {
            continue;
        }
        let link = if counted.contains(&id) {
            "allocated"
        } else {
            "draft_header"
        };
        let figures = if visible {
            job_figures(&state.pool, company_id, id, &window).await?
        } else {
            Value::Null
        };
        projects.push(json!({
            "job": job,
            "link": link,
            "profit": figures.get("profit").cloned().unwrap_or(Value::Null),
            "cash": figures.get("cash").cloned().unwrap_or(Value::Null),
        }));
    }
    let cr_number = sqlx::query_scalar::<_, Option<String>>(
        "SELECT COALESCE(
                    (SELECT r.cr_number FROM vertical_cr_bindings b
                     JOIN company_registrations r ON r.id = b.registration_id
                     WHERE b.company_id = $1 AND b.vertical_id = $2 AND b.confirmed),
                    (SELECT r.cr_number FROM organizations o
                     JOIN company_registrations r ON r.id = o.owning_registration_id
                     WHERE o.id = $3 AND o.company_id = $1))",
    )
    .bind(company_id)
    .bind(vertical)
    .bind(organization_id)
    .fetch_one(&state.pool)
    .await?;
    let can_write = crate::password::allows(&scope.role, "write_journals");
    let link_eligible = can_write && document_state == "issued" && counted.is_empty();
    Ok(Json(json!({
        "invoice": {
            "id": invoice_id,
            "number": number,
            "state": document_state,
            "vertical_id": vertical,
            "organization_id": organization_id,
            "cr_number": cr_number,
        },
        "window": window.json(),
        "as_of": window.as_of,
        "costs_visible": visible,
        "can_write": can_write,
        "link_eligible": link_eligible,
        "basis": "Whole project totals, not only this invoice. Revenue and cost by journal accounting date within the window, ex VAT; cash attributed in proportion to each document's project share.",
        "projects": projects,
    })))
}

/// A cancelled project cannot take new links. A completed project stays
/// completed and can still receive a late bill or expense through the same
/// allocation. The end date never decides this.
pub(crate) fn require_open_job(job: &LockedJob) -> Result<(), ApiError> {
    if job.stage == "cancelled" {
        Err(ApiError::conflict(
            "job_cancelled",
            "This job is cancelled. Reopen it before linking documents.",
        ))
    } else {
        Ok(())
    }
}

fn vertical_mismatch() -> ApiError {
    ApiError::validation(
        "job_vertical",
        "The document belongs to a different vertical from the job.",
    )
}

/// The posted line a share can be attached to, with the document it belongs
/// to. `eligible` is false when the document is not in a state that can carry
/// a share.
pub(crate) struct SourceLine {
    pub(crate) document_id: Uuid,
    pub(crate) document_number: String,
    pub(crate) line_number: i32,
    pub(crate) vertical_id: Option<Uuid>,
    pub(crate) eligible: bool,
}

pub(crate) async fn source_line(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    kind: &str,
    line_id: Uuid,
) -> Result<SourceLine, ApiError> {
    let sql = match kind {
        "invoice_line" => {
            "SELECT d.id, COALESCE(d.document_number, ''), l.line_number::int, d.vertical_id, d.state = 'issued'
             FROM sales_invoice_lines l JOIN sales_invoices d ON d.id = l.invoice_id
             WHERE l.id = $1 AND d.company_id = $2"
        }
        "bill_line" => {
            "SELECT d.id, COALESCE(d.document_number, ''), l.line_number::int, d.vertical_id, d.state = 'posted'
             FROM supplier_bill_lines l JOIN supplier_bills d ON d.id = l.bill_id
             WHERE l.id = $1 AND d.company_id = $2"
        }
        "expense_line" => {
            "SELECT d.id, COALESCE(d.document_number, ''), l.line_number::int, d.vertical_id, d.state = 'posted'
             FROM direct_expense_lines l JOIN direct_expenses d ON d.id = l.expense_id
             WHERE l.id = $1 AND d.company_id = $2"
        }
        "customer_correction_line" => {
            "SELECT d.id, COALESCE(d.document_number, ''), l.line_number::int, d.vertical_id, d.state = 'posted'
             FROM customer_correction_lines l JOIN customer_corrections d ON d.id = l.correction_id
             WHERE l.id = $1 AND d.company_id = $2"
        }
        "supplier_correction_line" => {
            "SELECT d.id, COALESCE(d.document_number, ''), l.line_number::int, d.vertical_id, d.state = 'posted'
             FROM supplier_correction_lines l JOIN supplier_corrections d ON d.id = l.correction_id
             WHERE l.id = $1 AND d.company_id = $2"
        }
        "journal_line" => {
            "SELECT d.id, COALESCE(NULLIF(d.business_reference, ''), d.posted_number::text, ''),
                    l.line_number::int, d.vertical_id,
                    d.state = 'posted' AND d.source_kind IS NULL AND d.reversal_of_journal_id IS NULL
                    AND a.account_type IN ('income', 'expense')
             FROM journal_lines l
             JOIN journals d ON d.id = l.journal_id
             JOIN accounting_accounts a ON a.id = l.account_id
             WHERE l.id = $1 AND d.company_id = $2"
        }
        _ => return Err(ApiError::InvalidRequest),
    };
    let row = sqlx::query_as::<_, (Uuid, String, i32, Option<Uuid>, bool)>(sql)
        .bind(line_id)
        .bind(company_id)
        .fetch_optional(&mut **tx)
        .await?
        .ok_or(ApiError::NotFound)?;
    Ok(SourceLine {
        document_id: row.0,
        document_number: row.1,
        line_number: row.2,
        vertical_id: row.3,
        eligible: row.4,
    })
}

pub(crate) fn percent(value: &str) -> Result<String, ApiError> {
    match Decimal::from_str(value.trim()) {
        Ok(share)
            if share > Decimal::ZERO && share <= Decimal::ONE_HUNDRED && share.scale() <= 4 =>
        {
            Ok(share.normalize().to_string())
        }
        _ => Err(ApiError::validation(
            "allocation_percent",
            "Enter a share above 0 and up to 100 percent, with up to 4 decimals.",
        )),
    }
}

#[derive(Deserialize)]
struct AllocationBody {
    source_kind: String,
    source_line_id: Uuid,
    percent: String,
    #[serde(default)]
    note: String,
}

/// Shared checks for writing a share: the document line is in this company,
/// visible and writable for the member, posted, and in the job's vertical.
pub(crate) async fn checked_source(
    state: &ApiState,
    tx: &mut Transaction<'_, Postgres>,
    scope: &Scope,
    company_id: Uuid,
    job: &LockedJob,
    kind: &str,
    line_id: Uuid,
) -> Result<SourceLine, ApiError> {
    let line = source_line(tx, company_id, kind, line_id).await?;
    scope.require_visible(line.vertical_id)?;
    scope
        .require_writable(&state.pool, line.vertical_id)
        .await?;
    if !line.eligible {
        return Err(ApiError::conflict(
            "source_not_eligible",
            "Only lines of posted documents, or income and expense lines of posted manual journals, can be allocated.",
        ));
    }
    let owner = document_owner(tx, company_id, kind, line.document_id).await?;
    check_project_owner(tx, company_id, job, &owner, false).await?;
    Ok(line)
}

pub(crate) async fn allocated_elsewhere(
    tx: &mut Transaction<'_, Postgres>,
    kind: &str,
    line_id: Uuid,
    except: Option<Uuid>,
) -> Result<Decimal, ApiError> {
    let total = sqlx::query_scalar::<_, String>(
        "SELECT COALESCE(SUM(percent), 0)::text FROM job_allocations
         WHERE source_kind = $1 AND source_line_id = $2 AND released_at IS NULL
           AND ($3::uuid IS NULL OR id <> $3)",
    )
    .bind(kind)
    .bind(line_id)
    .bind(except)
    .fetch_one(&mut **tx)
    .await?;
    Ok(Decimal::from_str(&total).unwrap_or(Decimal::ZERO))
}

fn over_line() -> ApiError {
    ApiError::validation(
        "allocation_over_line",
        "The shares of one line cannot add up to more than 100 percent.",
    )
}

/// The only insert of a manual line share. Callers keep the surrounding
/// locks, checks, and audit; this statement does not store a money amount.
pub(crate) async fn insert_manual_allocation(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    job_id: Uuid,
    source_kind: &str,
    source_line_id: Uuid,
    document_id: Uuid,
    share: &str,
    note: &str,
    created_by: Uuid,
) -> Result<Uuid, ApiError> {
    Ok(sqlx::query_scalar::<_, Uuid>(
        "INSERT INTO job_allocations (company_id, job_id, source_kind, source_line_id, document_id,
                                      percent, origin, note, created_by)
         VALUES ($1, $2, $3, $4, $5, $6::numeric, 'manual', $7, $8)
         RETURNING id",
    )
    .bind(company_id)
    .bind(job_id)
    .bind(source_kind)
    .bind(source_line_id)
    .bind(document_id)
    .bind(share)
    .bind(note)
    .bind(created_by)
    .fetch_one(&mut **tx)
    .await?)
}

/// Releases one active share inside the caller's transaction.
pub(crate) async fn release_manual_allocation(
    tx: &mut Transaction<'_, Postgres>,
    allocation_id: Uuid,
    released_by: Uuid,
) -> Result<(), ApiError> {
    sqlx::query("UPDATE job_allocations SET released_at = now(), released_by = $2 WHERE id = $1")
        .bind(allocation_id)
        .bind(released_by)
        .execute(&mut **tx)
        .await?;
    Ok(())
}

async fn add_allocation(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, job_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<AllocationBody>, JsonRejection>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| ApiError::InvalidRequest)?;
    let share = percent(&body.percent)?;
    let note = clean_note(&body.note)?;
    let mut tx = state.pool.begin().await?;
    let document_id = source_line(&mut tx, company_id, &body.source_kind, body.source_line_id)
        .await?
        .document_id;
    lock_source(&mut tx, document_id).await?;
    let job = lock_job(&mut tx, company_id, job_id).await?;
    scope.require_visible(job.vertical_id)?;
    require_open_job(&job)?;
    let line = checked_source(
        &state,
        &mut tx,
        &scope,
        company_id,
        &job,
        &body.source_kind,
        body.source_line_id,
    )
    .await?;
    let taken = allocated_elsewhere(&mut tx, &body.source_kind, body.source_line_id, None).await?;
    if taken + Decimal::from_str(&share).unwrap_or(Decimal::ZERO) > Decimal::ONE_HUNDRED {
        return Err(over_line());
    }
    let id = insert_manual_allocation(
        &mut tx,
        company_id,
        job_id,
        &body.source_kind,
        body.source_line_id,
        line.document_id,
        &share,
        &note,
        account.id,
    )
    .await?;
    audit(
        &mut tx,
        "job_allocation_added",
        account.id,
        company_id,
        ("job", job_id),
        &format!(
            "{} line {}: {share}%",
            line.document_number, line.line_number
        ),
    )
    .await?;
    tx.commit().await?;
    Ok(Json(json!({"allocation_id": id})))
}

fn clean_note(note: &str) -> Result<String, ApiError> {
    let note = note.trim().to_owned();
    if note.chars().count() > 200 {
        return Err(ApiError::validation(
            "allocation_note",
            "The note can be up to 200 characters.",
        ));
    }
    Ok(note)
}

struct ActiveAllocation {
    job_id: Uuid,
    source_kind: String,
    source_line_id: Uuid,
    document_id: Uuid,
    percent: String,
}

async fn active_allocation(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    allocation_id: Uuid,
    lock: bool,
) -> Result<ActiveAllocation, ApiError> {
    let sql = if lock {
        "SELECT job_id, source_kind, source_line_id, document_id, percent::text FROM job_allocations
         WHERE id = $1 AND company_id = $2 AND released_at IS NULL FOR UPDATE"
    } else {
        "SELECT job_id, source_kind, source_line_id, document_id, percent::text FROM job_allocations
         WHERE id = $1 AND company_id = $2 AND released_at IS NULL"
    };
    let row = sqlx::query_as::<_, (Uuid, String, Uuid, Uuid, String)>(sql)
        .bind(allocation_id)
        .bind(company_id)
        .fetch_optional(&mut **tx)
        .await?
        .ok_or(ApiError::NotFound)?;
    Ok(ActiveAllocation {
        job_id: row.0,
        source_kind: row.1,
        source_line_id: row.2,
        document_id: row.3,
        percent: row.4,
    })
}

async fn release_allocation(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, allocation_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let mut tx = state.pool.begin().await?;
    let found = active_allocation(&mut tx, company_id, allocation_id, false).await?;
    lock_source(&mut tx, found.document_id).await?;
    let allocation = active_allocation(&mut tx, company_id, allocation_id, true).await?;
    let job = lock_job(&mut tx, company_id, allocation.job_id).await?;
    scope.require_visible(job.vertical_id)?;
    let line = source_line(
        &mut tx,
        company_id,
        &allocation.source_kind,
        allocation.source_line_id,
    )
    .await?;
    scope.require_visible(line.vertical_id)?;
    scope
        .require_writable(&state.pool, line.vertical_id)
        .await?;
    release_manual_allocation(&mut tx, allocation_id, account.id).await?;
    audit(
        &mut tx,
        "job_allocation_released",
        account.id,
        company_id,
        ("job", allocation.job_id),
        &format!(
            "{} line {}: {}% released",
            line.document_number, line.line_number, allocation.percent
        ),
    )
    .await?;
    tx.commit().await?;
    Ok(Json(json!({"released": true})))
}

#[derive(Deserialize)]
struct ReplaceBody {
    percent: String,
    #[serde(default)]
    note: String,
}

/// Changing a share releases the old row and adds a new one in the same
/// transaction, so the history keeps both.
async fn replace_allocation(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, allocation_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<ReplaceBody>, JsonRejection>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| ApiError::InvalidRequest)?;
    let share = percent(&body.percent)?;
    let note = clean_note(&body.note)?;
    let mut tx = state.pool.begin().await?;
    let found = active_allocation(&mut tx, company_id, allocation_id, false).await?;
    lock_source(&mut tx, found.document_id).await?;
    let allocation = active_allocation(&mut tx, company_id, allocation_id, true).await?;
    let job = lock_job(&mut tx, company_id, allocation.job_id).await?;
    scope.require_visible(job.vertical_id)?;
    require_open_job(&job)?;
    let line = checked_source(
        &state,
        &mut tx,
        &scope,
        company_id,
        &job,
        &allocation.source_kind,
        allocation.source_line_id,
    )
    .await?;
    let taken = allocated_elsewhere(
        &mut tx,
        &allocation.source_kind,
        allocation.source_line_id,
        Some(allocation_id),
    )
    .await?;
    if taken + Decimal::from_str(&share).unwrap_or(Decimal::ZERO) > Decimal::ONE_HUNDRED {
        return Err(over_line());
    }
    release_manual_allocation(&mut tx, allocation_id, account.id).await?;
    let id = insert_manual_allocation(
        &mut tx,
        company_id,
        allocation.job_id,
        &allocation.source_kind,
        allocation.source_line_id,
        allocation.document_id,
        &share,
        &note,
        account.id,
    )
    .await?;
    audit(
        &mut tx,
        "job_allocation_changed",
        account.id,
        company_id,
        ("job", allocation.job_id),
        &format!(
            "{} line {}: {}% -> {share}%",
            line.document_number, line.line_number, allocation.percent
        ),
    )
    .await?;
    tx.commit().await?;
    Ok(Json(json!({"allocation_id": id})))
}

#[derive(Serialize, sqlx::FromRow)]
struct SourceDocumentLine {
    source_kind: String,
    source_line_id: Uuid,
    line_number: i32,
    description: Option<String>,
    amount: String,
    gross: String,
}

#[derive(Serialize, sqlx::FromRow)]
struct LineAllocation {
    id: Uuid,
    source_line_id: Uuid,
    job_id: Uuid,
    job_code: String,
    job_name: String,
    percent: String,
    origin: String,
    note: String,
}

#[derive(Serialize, sqlx::FromRow)]
struct CashShare {
    job_id: Option<Uuid>,
    job_code: Option<String>,
    total: String,
    open: String,
}

/// The lines of one document with their current shares, for the allocation
/// dialog, and the document's receivable or payable amount split between its
/// jobs. The unallocated row is the remainder, so the split adds up exactly.
async fn job_source(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, kind, document_id)): Path<(Uuid, String, Uuid)>,
    Query(query): Query<FigureQuery>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let (header, lines) = match kind.as_str() {
        "sales_invoice" => (
            "SELECT COALESCE(document_number, ''), invoice_date::text, state, vertical_id, job_id,
                    state = 'issued'
             FROM sales_invoices WHERE id = $1 AND company_id = $2",
            "SELECT 'invoice_line'::text, id, line_number::int, description, net_amount::text, line_total::text
             FROM sales_invoice_lines WHERE invoice_id = $1 ORDER BY line_number",
        ),
        "supplier_bill" => (
            "SELECT COALESCE(document_number, ''), bill_date::text, state, vertical_id, job_id,
                    state = 'posted'
             FROM supplier_bills WHERE id = $1 AND company_id = $2",
            "SELECT 'bill_line'::text, id, line_number::int, description,
                    (CASE WHEN recoverable THEN net_amount ELSE line_total END)::text, line_total::text
             FROM supplier_bill_lines WHERE bill_id = $1 ORDER BY line_number",
        ),
        "direct_expense" => (
            "SELECT COALESCE(document_number, ''), expense_date::text, state, vertical_id, job_id,
                    state = 'posted'
             FROM direct_expenses WHERE id = $1 AND company_id = $2",
            "SELECT 'expense_line'::text, id, line_number::int, description,
                    (CASE WHEN recoverable THEN net_amount ELSE line_total END)::text, line_total::text
             FROM direct_expense_lines WHERE expense_id = $1 ORDER BY line_number",
        ),
        "customer_credit" | "customer_charge" => (
            "SELECT COALESCE(document_number, ''), correction_date::text, state, vertical_id, NULL::uuid,
                    state = 'posted'
             FROM customer_corrections WHERE id = $1 AND company_id = $2",
            "SELECT 'customer_correction_line'::text, id, line_number::int, description,
                    net_amount::text, line_total::text
             FROM customer_correction_lines WHERE correction_id = $1 ORDER BY line_number",
        ),
        "supplier_credit" | "supplier_charge" => (
            "SELECT COALESCE(document_number, ''), correction_date::text, state, vertical_id, NULL::uuid,
                    state = 'posted'
             FROM supplier_corrections WHERE id = $1 AND company_id = $2",
            "SELECT 'supplier_correction_line'::text, id, line_number::int, description,
                    cost_amount::text, line_total::text
             FROM supplier_correction_lines WHERE correction_id = $1 ORDER BY line_number",
        ),
        "journal" => (
            "SELECT COALESCE(NULLIF(business_reference, ''), posted_number::text, ''), accounting_date::text,
                    state, vertical_id, NULL::uuid,
                    state = 'posted' AND source_kind IS NULL AND reversal_of_journal_id IS NULL
             FROM journals WHERE id = $1 AND company_id = $2",
            "SELECT 'journal_line'::text, l.id, l.line_number::int, l.description,
                    (CASE a.account_type WHEN 'income' THEN l.credit - l.debit ELSE l.debit - l.credit END)::text,
                    '0.000'
             FROM journal_lines l JOIN accounting_accounts a ON a.id = l.account_id
             WHERE l.journal_id = $1 AND a.account_type IN ('income', 'expense')
             ORDER BY l.line_number",
        ),
        _ => return Err(ApiError::InvalidRequest),
    };
    let (number, date, document_state, vertical, header_job, eligible) =
        sqlx::query_as::<_, (String, String, String, Option<Uuid>, Option<Uuid>, bool)>(header)
            .bind(document_id)
            .bind(company_id)
            .fetch_optional(&state.pool)
            .await?
            .ok_or(ApiError::NotFound)?;
    scope.require_visible(vertical)?;
    let lines = format!(
        "SELECT * FROM ({lines}) AS x (source_kind, source_line_id, line_number, description, amount, gross)"
    );
    let lines = sqlx::query_as::<_, SourceDocumentLine>(AssertSqlSafe(lines))
        .bind(document_id)
        .fetch_all(&state.pool)
        .await?;
    let allocations = sqlx::query_as::<_, LineAllocation>(
        "SELECT a.id, a.source_line_id, a.job_id, jb.code AS job_code, jb.name AS job_name,
                a.percent::text, a.origin, a.note
         FROM job_allocations a JOIN jobs jb ON jb.id = a.job_id
         WHERE a.company_id = $1 AND a.document_id = $2 AND a.released_at IS NULL
         ORDER BY lower(jb.code)",
    )
    .bind(company_id)
    .bind(document_id)
    .fetch_all(&state.pool)
    .await?;
    let as_of = match optional_date(query.as_of.as_deref())? {
        Some(date) => date,
        None => today(&state.pool).await?,
    };
    let sql = format!(
        "WITH {ATTRIBUTION} {CASH}
         SELECT c.job_id, jb.code AS job_code, c.job_total::text AS total, c.job_open::text AS open
         FROM cash c JOIN jobs jb ON jb.id = c.job_id
         UNION ALL
         SELECT NULL, NULL,
                (d.total - COALESCE((SELECT SUM(job_total) FROM cash), 0))::text,
                (d.open - COALESCE((SELECT SUM(job_open) FROM cash), 0))::text
         FROM doc_cash d
         ORDER BY 2 NULLS LAST"
    );
    let cash = if costs_visible(&scope) {
        sqlx::query_as::<_, CashShare>(AssertSqlSafe(sql))
            .bind(company_id)
            .bind(None::<Uuid>)
            .bind(&as_of)
            .bind(document_id)
            .fetch_all(&state.pool)
            .await?
    } else {
        Vec::new()
    };
    let header_job = match header_job {
        Some(id) => Some(load_job(&state.pool, company_id, id).await?),
        None => None,
    };
    Ok(Json(json!({
        "document": {
            "kind": kind,
            "id": document_id,
            "number": number,
            "date": date,
            "state": document_state,
            "vertical_id": vertical,
            "eligible": eligible,
            "header_job": header_job,
        },
        "lines": lines,
        "allocations": allocations,
        "cash": {"as_of": as_of, "basis": "Attributed (proportional)", "shares": cash},
    })))
}

#[derive(Serialize, sqlx::FromRow)]
struct Link {
    state: String,
    vertical_id: Option<Uuid>,
    job_id: Option<Uuid>,
    job_code: Option<String>,
    job_name: Option<String>,
    responsible_user_id: Option<Uuid>,
    responsible: Option<String>,
    service_date: Option<String>,
    activity_id: Option<Uuid>,
    activity_name: Option<String>,
    customer_organization_id: Option<Uuid>,
    customer_name: Option<String>,
}

fn link_sql(kind: &str) -> Result<&'static str, ApiError> {
    Ok(match kind {
        "sales_invoice" => {
            "SELECT d.state, d.vertical_id, d.job_id, jb.code AS job_code, jb.name AS job_name,
                    d.responsible_user_id, u.username AS responsible, d.service_date::text AS service_date,
                    d.activity_id, act.name AS activity_name,
                    d.organization_id AS customer_organization_id, cust.name AS customer_name
             FROM sales_invoices d
             LEFT JOIN jobs jb ON jb.id = d.job_id
             LEFT JOIN users u ON u.id = d.responsible_user_id
             LEFT JOIN business_activities act ON act.id = d.activity_id
             LEFT JOIN organizations cust ON cust.id = d.organization_id
             WHERE d.id = $1 AND d.company_id = $2"
        }
        "sales_quotation" => {
            "SELECT d.state, d.vertical_id, d.job_id, jb.code AS job_code, jb.name AS job_name,
                    NULL::uuid AS responsible_user_id, NULL::text AS responsible, NULL::text AS service_date,
                    d.activity_id, act.name AS activity_name,
                    NULL::uuid AS customer_organization_id, NULL::text AS customer_name
             FROM sales_quotations d
             LEFT JOIN jobs jb ON jb.id = d.job_id
             LEFT JOIN business_activities act ON act.id = d.activity_id
             WHERE d.id = $1 AND d.company_id = $2"
        }
        "supplier_bill" => {
            "SELECT d.state, d.vertical_id, d.job_id, jb.code AS job_code, jb.name AS job_name,
                    NULL::uuid AS responsible_user_id, NULL::text AS responsible, NULL::text AS service_date,
                    d.activity_id, act.name AS activity_name,
                    d.customer_organization_id, cust.name AS customer_name
             FROM supplier_bills d
             LEFT JOIN jobs jb ON jb.id = d.job_id
             LEFT JOIN business_activities act ON act.id = d.activity_id
             LEFT JOIN organizations cust ON cust.id = d.customer_organization_id
             WHERE d.id = $1 AND d.company_id = $2"
        }
        "direct_expense" => {
            "SELECT d.state, d.vertical_id, d.job_id, jb.code AS job_code, jb.name AS job_name,
                    NULL::uuid AS responsible_user_id, NULL::text AS responsible, NULL::text AS service_date,
                    d.activity_id, act.name AS activity_name,
                    d.customer_organization_id, cust.name AS customer_name
             FROM direct_expenses d
             LEFT JOIN jobs jb ON jb.id = d.job_id
             LEFT JOIN business_activities act ON act.id = d.activity_id
             LEFT JOIN organizations cust ON cust.id = d.customer_organization_id
             WHERE d.id = $1 AND d.company_id = $2"
        }
        _ => return Err(ApiError::InvalidRequest),
    })
}

fn link_editable(kind: &str, state: &str) -> bool {
    match kind {
        "sales_quotation" => state != "cancelled" && state != "converted",
        _ => state == "draft",
    }
}

async fn get_link(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, kind, document_id)): Path<(Uuid, String, Uuid)>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let link = sqlx::query_as::<_, Link>(link_sql(&kind)?)
        .bind(document_id)
        .bind(company_id)
        .fetch_optional(&state.pool)
        .await?
        .ok_or(ApiError::NotFound)?;
    scope.require_visible(link.vertical_id)?;
    let editable = link_editable(&kind, &link.state);
    Ok(Json(json!({"link": link, "editable": editable})))
}

#[derive(Deserialize)]
struct ClassificationInput {
    #[serde(default)]
    activity_id: Option<Uuid>,
    #[serde(default)]
    customer_organization_id: Option<Uuid>,
}

#[derive(Deserialize)]
struct LinkBody {
    #[serde(default)]
    job_id: Option<Uuid>,
    #[serde(default)]
    responsible_user_id: Option<Uuid>,
    #[serde(default)]
    service_date: Option<String>,
    /// Absent when the caller is only setting the job. An absent object does
    /// not clear the activity or the customer attribution.
    #[serde(default)]
    classification: Option<ClassificationInput>,
}

/// Sets the header job of a draft document, and for invoices the salesperson
/// and service date. Posted documents keep theirs; their lines are allocated.
async fn save_link(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, kind, document_id)): Path<(Uuid, String, Uuid)>,
    body: Result<Json<LinkBody>, JsonRejection>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| ApiError::InvalidRequest)?;
    let select = link_sql(&kind)?;
    let service_date = optional_date(body.service_date.as_deref())?;
    if kind != "sales_invoice" && (body.responsible_user_id.is_some() || service_date.is_some()) {
        return Err(ApiError::InvalidRequest);
    }
    if let Some(person) = body.responsible_user_id {
        require_member(&state.pool, company_id, person).await?;
    }
    let mut tx = state.pool.begin().await?;
    lock_source(&mut tx, document_id).await?;
    let table = match kind.as_str() {
        "sales_invoice" => "sales_invoices",
        "sales_quotation" => "sales_quotations",
        "supplier_bill" => "supplier_bills",
        _ => "direct_expenses",
    };
    sqlx::query(AssertSqlSafe(format!(
        "SELECT 1 FROM {table} WHERE id = $1 AND company_id = $2 FOR UPDATE"
    )))
    .bind(document_id)
    .bind(company_id)
    .fetch_optional(&mut *tx)
    .await?
    .ok_or(ApiError::NotFound)?;
    let current = sqlx::query_as::<_, Link>(select)
        .bind(document_id)
        .bind(company_id)
        .fetch_one(&mut *tx)
        .await?;
    scope.require_visible(current.vertical_id)?;
    scope
        .require_writable(&state.pool, current.vertical_id)
        .await?;
    if !link_editable(&kind, &current.state) {
        return Err(ApiError::conflict(
            "job_locked",
            "The job, activity, customer attribution, salesperson, and service date are fixed once the document is posted. Allocate its lines instead.",
        ));
    }
    let mut job_label = "none".to_owned();
    if let Some(job_id) = body.job_id {
        let job = lock_job(&mut tx, company_id, job_id).await?;
        scope.require_visible(job.vertical_id)?;
        if body.job_id != current.job_id {
            require_open_job(&job)?;
        }
        let customer = match (&body.classification, kind.as_str()) {
            (Some(classification), "supplier_bill" | "direct_expense") => {
                classification.customer_organization_id
            }
            _ => current.customer_organization_id,
        };
        let owner = DocumentOwner {
            sales: matches!(kind.as_str(), "sales_invoice" | "sales_quotation"),
            organization_id: if kind == "sales_quotation" {
                document_owner(&mut tx, company_id, &kind, document_id)
                    .await?
                    .organization_id
            } else {
                customer
            },
            vertical_id: current.vertical_id,
        };
        if body.job_id != current.job_id || customer != current.customer_organization_id {
            check_project_owner(&mut tx, company_id, &job, &owner, true).await?;
        }
        job_label = format!("{} {}", job.code, job.name);
    }
    let changed = body.job_id != current.job_id
        || (kind == "sales_invoice"
            && (body.responsible_user_id != current.responsible_user_id
                || service_date != current.service_date));
    if changed {
        if kind == "sales_invoice" {
            sqlx::query(
                "UPDATE sales_invoices SET job_id = $3, responsible_user_id = $4, service_date = $5::date
                 WHERE id = $1 AND company_id = $2",
            )
            .bind(document_id)
            .bind(company_id)
            .bind(body.job_id)
            .bind(body.responsible_user_id)
            .bind(service_date.as_deref())
            .execute(&mut *tx)
            .await?;
        } else {
            sqlx::query(AssertSqlSafe(format!(
                "UPDATE {table} SET job_id = $3 WHERE id = $1 AND company_id = $2"
            )))
            .bind(document_id)
            .bind(company_id)
            .bind(body.job_id)
            .execute(&mut *tx)
            .await?;
        }
        let document_kind: &str = &kind;
        audit(
            &mut tx,
            "job_link_changed",
            account.id,
            company_id,
            (document_kind, document_id),
            &format!("Job: {job_label}"),
        )
        .await?;
        for job_id in [current.job_id, body.job_id].into_iter().flatten() {
            audit(
                &mut tx,
                "job_link_changed",
                account.id,
                company_id,
                ("job", job_id),
                &format!(
                    "{} draft {}",
                    kind.replace('_', " "),
                    if Some(job_id) == body.job_id {
                        "linked"
                    } else {
                        "unlinked"
                    }
                ),
            )
            .await?;
        }
    }
    if let Some(classification) = &body.classification {
        save_classification(
            &mut tx,
            &account,
            company_id,
            &kind,
            document_id,
            &current,
            classification,
        )
        .await?;
    }
    let link = sqlx::query_as::<_, Link>(select)
        .bind(document_id)
        .bind(company_id)
        .fetch_one(&mut *tx)
        .await?;
    tx.commit().await?;
    Ok(Json(json!({"link": link, "editable": true})))
}

async fn save_classification(
    tx: &mut Transaction<'_, Postgres>,
    account: &Account,
    company_id: Uuid,
    kind: &str,
    document_id: Uuid,
    current: &Link,
    classification: &ClassificationInput,
) -> Result<(), ApiError> {
    if kind == "sales_quotation" && classification.customer_organization_id.is_some() {
        return Err(ApiError::validation(
            "customer_attribution",
            "A quotation has no customer attribution separate from its customer.",
        ));
    }
    if kind == "sales_invoice" {
        if let Some(customer) = classification.customer_organization_id {
            if current.customer_organization_id != Some(customer) {
                return Err(ApiError::validation(
                    "customer_attribution",
                    "An invoice's customer attribution is the invoice customer.",
                ));
            }
        }
    }
    if let Some(activity_id) = classification.activity_id {
        if current.activity_id != Some(activity_id) {
            let active = sqlx::query_scalar::<_, bool>(
                "SELECT archived_at IS NULL FROM business_activities WHERE id = $1 AND company_id = $2",
            )
            .bind(activity_id)
            .bind(company_id)
            .fetch_optional(&mut **tx)
            .await?;
            match active {
                Some(true) => {}
                Some(false) => {
                    return Err(ApiError::validation(
                        "activity",
                        "That activity is archived.",
                    ));
                }
                None => {
                    return Err(ApiError::validation(
                        "activity",
                        "Choose an activity in this company.",
                    ));
                }
            }
        }
    }
    if matches!(kind, "supplier_bill" | "direct_expense") {
        if let Some(customer) = classification.customer_organization_id {
            if current.customer_organization_id != Some(customer) {
                let customer_ok = sqlx::query_scalar::<_, bool>(
                    "SELECT is_customer FROM organizations WHERE id = $1 AND company_id = $2 AND active",
                )
                .bind(customer)
                .bind(company_id)
                .fetch_optional(&mut **tx)
                .await?;
                if customer_ok != Some(true) {
                    return Err(ApiError::validation(
                        "customer",
                        "Customer attribution is optional and is not the payee. Choose an active customer in this company.",
                    ));
                }
            }
        }
    }
    let activity_changed = classification.activity_id != current.activity_id;
    let customer_changed = matches!(kind, "supplier_bill" | "direct_expense")
        && classification.customer_organization_id != current.customer_organization_id;
    if !activity_changed && !customer_changed {
        return Ok(());
    }
    let table = match kind {
        "sales_invoice" => "sales_invoices",
        "sales_quotation" => "sales_quotations",
        "supplier_bill" => "supplier_bills",
        _ => "direct_expenses",
    };
    if matches!(kind, "supplier_bill" | "direct_expense") {
        sqlx::query(AssertSqlSafe(format!(
            "UPDATE {table}
             SET activity_id = $3, customer_organization_id = $4
             WHERE id = $1 AND company_id = $2"
        )))
        .bind(document_id)
        .bind(company_id)
        .bind(classification.activity_id)
        .bind(classification.customer_organization_id)
        .execute(&mut **tx)
        .await?;
    } else {
        sqlx::query(AssertSqlSafe(format!(
            "UPDATE {table} SET activity_id = $3 WHERE id = $1 AND company_id = $2"
        )))
        .bind(document_id)
        .bind(company_id)
        .bind(classification.activity_id)
        .execute(&mut **tx)
        .await?;
    }
    audit(
        tx,
        "classification_set",
        account.id,
        company_id,
        (kind, document_id),
        "activity and customer attribution updated on the draft; the posted entry was not changed",
    )
    .await?;
    Ok(())
}

#[derive(Serialize, sqlx::FromRow)]
struct Person {
    id: Uuid,
    username: String,
    role: String,
}

async fn people(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<Value>, ApiError> {
    authorize(&state, &account, company_id, "view_company").await?;
    let people = sqlx::query_as::<_, Person>(
        "SELECT u.id, u.username, m.role
         FROM company_memberships m JOIN users u ON u.id = m.user_id
         WHERE m.company_id = $1 AND u.disabled_at IS NULL
         ORDER BY lower(u.username)",
    )
    .bind(company_id)
    .fetch_all(&state.pool)
    .await?;
    Ok(Json(json!({"people": people})))
}

async fn authorize(
    state: &ApiState,
    account: &Account,
    company_id: Uuid,
    permission: &str,
) -> Result<Scope, ApiError> {
    Ok(access::scope(&state.pool, account.id, company_id, permission).await?)
}

/// Project revenue, cost, profit, and the cash split by project are internal
/// figures. Members without this permission still see which project a
/// document belongs to.
pub(crate) fn costs_visible(scope: &Scope) -> bool {
    crate::password::allows(&scope.role, "view_project_costs")
}

pub(crate) fn require_costs(scope: &Scope) -> Result<(), ApiError> {
    if costs_visible(scope) {
        Ok(())
    } else {
        Err(ApiError::Denied {
            code: "project_costs_hidden",
            message: "Your role does not include project costs and profit.",
        })
    }
}
