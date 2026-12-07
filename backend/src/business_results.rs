//! Business results: one posted line, seen by activity, customer, or project.
//!
//! Income and cost use the journal accounting date and the same posted lines
//! as job costing. Output VAT is excluded from income. Non-recoverable tax
//! stays in cost. Asset lines are excluded from cost and reported aside.
//! Drafts, quotations, receipts, and payments are not income or cost.
//! A receipt or payment is cash on its own date. Outstanding amounts are open
//! as of the end date, including documents raised before the start date.
//! An explicit joint allocation states the activity, customer, and project that
//! share one amount. Independent splits are not multiplied. A combined filter
//! over two partial splits, with no joint allocation, is unconfirmed.

use std::str::FromStr;

use axum::extract::rejection::JsonRejection;
use axum::extract::{Path, Query, State};
use axum::routing::{get, post};
use axum::{Json, Router};
use rust_decimal::Decimal;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};
use sqlx::{AssertSqlSafe, PgPool, Postgres, Transaction};
use uuid::Uuid;

use crate::access::{self, Scope, View};
use crate::api_error::{self, ApiError, like_pattern, optional_date};
use crate::extract::CurrentAccount;
use crate::jobs::ATTRIBUTION;
use crate::money::format_bhd;
use crate::session::Account;
use crate::state::ApiState;

pub(crate) const BASIS: &str = "Posted income and posted costs use accounting dates from the start date through the end date, including the whole end day. Revenue excludes output VAT. Cost follows the ledger and includes non-recoverable tax. Asset purchases are excluded from cost. Credit notes and reversals keep their own dates and signs. Drafts and quotations are excluded. Payments are not counted again as income or cost. Cash is this group's share of settlements and is not profit. Outstanding balances are open amounts as of the end date, so an unpaid invoice dated before the start date remains. A joint allocation assigns one share to an activity, a customer, and a project together. Independent splits are not multiplied. When two dimensions are both partial and no joint allocation exists, that combination is unconfirmed and is excluded from the total. Amounts are BHD to three decimal places.";
const CASH_LABEL: &str = "Cash is this group's share of settlements in the period. It is not revenue or cost. This share plus the share outside this group equals the settlement on the same documents.";

const FACTORS_TAIL: &str = r#"
activity_headers AS (
    SELECT 'invoice_line'::text AS own_kind, l.id AS own_id, i.activity_id
    FROM sales_invoice_lines l
    JOIN sales_invoices i ON i.id = l.invoice_id
    WHERE i.company_id = $1 AND i.activity_id IS NOT NULL
    UNION ALL
    SELECT 'customer_correction_line', l.id, i.activity_id
    FROM customer_correction_lines l
    JOIN customer_corrections c ON c.id = l.correction_id
    LEFT JOIN sales_invoices i ON i.id = c.source_invoice_id
    WHERE c.company_id = $1 AND i.activity_id IS NOT NULL
    UNION ALL
    SELECT 'bill_line', l.id, b.activity_id
    FROM supplier_bill_lines l
    JOIN supplier_bills b ON b.id = l.bill_id
    WHERE b.company_id = $1 AND b.activity_id IS NOT NULL
    UNION ALL
    SELECT 'expense_line', l.id, x.activity_id
    FROM direct_expense_lines l
    JOIN direct_expenses x ON x.id = l.expense_id
    WHERE x.company_id = $1 AND x.activity_id IS NOT NULL
    UNION ALL
    SELECT 'supplier_correction_line', l.id, b.activity_id
    FROM supplier_correction_lines l
    JOIN supplier_corrections c ON c.id = l.correction_id
    LEFT JOIN supplier_bills b ON b.id = c.source_bill_id
    WHERE c.company_id = $1 AND b.activity_id IS NOT NULL
),
customer_headers AS (
    SELECT 'invoice_line'::text AS own_kind, l.id AS own_id, i.organization_id
    FROM sales_invoice_lines l
    JOIN sales_invoices i ON i.id = l.invoice_id
    WHERE i.company_id = $1
    UNION ALL
    SELECT 'customer_correction_line', l.id, c.organization_id
    FROM customer_correction_lines l
    JOIN customer_corrections c ON c.id = l.correction_id
    WHERE c.company_id = $1
    UNION ALL
    SELECT 'bill_line', l.id, b.customer_organization_id
    FROM supplier_bill_lines l
    JOIN supplier_bills b ON b.id = l.bill_id
    WHERE b.company_id = $1 AND b.customer_organization_id IS NOT NULL
    UNION ALL
    SELECT 'expense_line', l.id, x.customer_organization_id
    FROM direct_expense_lines l
    JOIN direct_expenses x ON x.id = l.expense_id
    WHERE x.company_id = $1 AND x.customer_organization_id IS NOT NULL
    UNION ALL
    SELECT 'supplier_correction_line', l.id, b.customer_organization_id
    FROM supplier_correction_lines l
    JOIN supplier_corrections c ON c.id = l.correction_id
    LEFT JOIN supplier_bills b ON b.id = c.source_bill_id
    WHERE c.company_id = $1 AND b.customer_organization_id IS NOT NULL
),
activity_resolved AS (
    SELECT k.own_kind, k.own_id, s.activity_id, s.percent
    FROM (SELECT DISTINCT own_kind, own_id, follow_kind, follow_id FROM base) k
    CROSS JOIN LATERAL (
        SELECT a.activity_id, a.percent
        FROM activity_allocations a
        WHERE a.company_id = $1 AND a.released_at IS NULL
          AND a.source_kind = k.own_kind AND a.source_line_id = k.own_id
        UNION ALL
        SELECT a.activity_id, a.percent
        FROM activity_allocations a
        WHERE k.follow_kind IS NOT NULL AND a.company_id = $1 AND a.released_at IS NULL
          AND a.source_kind = k.follow_kind AND a.source_line_id = k.follow_id
          AND NOT EXISTS (
              SELECT 1 FROM activity_allocations own
              WHERE own.released_at IS NULL
                AND own.source_kind = k.own_kind AND own.source_line_id = k.own_id
          )
        UNION ALL
        SELECT h.activity_id, 100::numeric
        FROM activity_headers h
        WHERE h.own_kind = k.own_kind AND h.own_id = k.own_id
          AND NOT EXISTS (
              SELECT 1 FROM activity_allocations own
              WHERE own.released_at IS NULL
                AND own.source_kind = k.own_kind AND own.source_line_id = k.own_id
          )
          AND NOT EXISTS (
              SELECT 1 FROM activity_allocations followed
              WHERE k.follow_kind IS NOT NULL AND followed.released_at IS NULL
                AND followed.source_kind = k.follow_kind AND followed.source_line_id = k.follow_id
          )
    ) s
),
customer_resolved AS (
    SELECT k.own_kind, k.own_id, s.organization_id, s.percent
    FROM (SELECT DISTINCT own_kind, own_id, follow_kind, follow_id FROM base) k
    CROSS JOIN LATERAL (
        SELECT a.organization_id, a.percent
        FROM customer_attributions a
        WHERE a.company_id = $1 AND a.released_at IS NULL
          AND a.source_kind = k.own_kind AND a.source_line_id = k.own_id
        UNION ALL
        SELECT a.organization_id, a.percent
        FROM customer_attributions a
        WHERE k.follow_kind IS NOT NULL AND a.company_id = $1 AND a.released_at IS NULL
          AND a.source_kind = k.follow_kind AND a.source_line_id = k.follow_id
          AND NOT EXISTS (
              SELECT 1 FROM customer_attributions own
              WHERE own.released_at IS NULL
                AND own.source_kind = k.own_kind AND own.source_line_id = k.own_id
          )
        UNION ALL
        SELECT h.organization_id, 100::numeric
        FROM customer_headers h
        WHERE h.own_kind = k.own_kind AND h.own_id = k.own_id
          AND NOT EXISTS (
              SELECT 1 FROM customer_attributions own
              WHERE own.released_at IS NULL
                AND own.source_kind = k.own_kind AND own.source_line_id = k.own_id
          )
          AND NOT EXISTS (
              SELECT 1 FROM customer_attributions followed
              WHERE k.follow_kind IS NOT NULL AND followed.released_at IS NULL
                AND followed.source_kind = k.follow_kind AND followed.source_line_id = k.follow_id
          )
    ) s
),
activity_factor AS (
    SELECT keys.own_kind, keys.own_id,
           COALESCE(SUM(a.percent) FILTER (WHERE $4::uuid IS NULL OR a.activity_id = $4), 0) AS match_percent,
           COALESCE(SUM(a.percent), 0) AS all_percent,
           COUNT(a.percent) AS targets
    FROM (SELECT DISTINCT own_kind, own_id FROM base) keys
    LEFT JOIN activity_resolved a ON a.own_kind = keys.own_kind AND a.own_id = keys.own_id
    GROUP BY keys.own_kind, keys.own_id
),
customer_factor AS (
    SELECT keys.own_kind, keys.own_id,
           COALESCE(SUM(a.percent) FILTER (WHERE $5::uuid IS NULL OR a.organization_id = $5), 0) AS match_percent,
           COALESCE(SUM(a.percent), 0) AS all_percent,
           COUNT(a.percent) AS targets
    FROM (SELECT DISTINCT own_kind, own_id FROM base) keys
    LEFT JOIN customer_resolved a ON a.own_kind = keys.own_kind AND a.own_id = keys.own_id
    GROUP BY keys.own_kind, keys.own_id
),
job_factor AS (
    SELECT keys.own_kind, keys.own_id,
           COALESCE(SUM(a.percent) FILTER (WHERE $6::uuid IS NULL OR a.job_id = $6), 0) AS match_percent,
           COALESCE(SUM(a.percent), 0) AS all_percent,
           COUNT(a.percent) AS targets
    FROM (SELECT DISTINCT own_kind, own_id FROM base) keys
    LEFT JOIN shares a ON a.own_kind = keys.own_kind AND a.own_id = keys.own_id
    GROUP BY keys.own_kind, keys.own_id
),
joint_lines AS (
    SELECT j.source_kind AS own_kind, j.source_line_id AS own_id,
           j.activity_id, j.organization_id AS customer_id, j.job_id, j.percent
    FROM result_allocations j
    WHERE j.company_id = $1 AND j.released_at IS NULL
      AND (
          j.origin = 'explicit'
          OR (
              j.origin = 'derived'
              AND NOT EXISTS (
                  SELECT 1 FROM result_allocations explicit_row
                  WHERE explicit_row.company_id = $1 AND explicit_row.released_at IS NULL
                    AND explicit_row.origin = 'explicit'
                    AND explicit_row.source_kind = j.source_kind
                    AND explicit_row.source_line_id = j.source_line_id
              )
          )
      )
),
joint_factor AS (
    SELECT keys.own_kind, keys.own_id,
           COALESCE(SUM(j.percent) FILTER (WHERE
               (($9 = 'activity' AND j.activity_id IS NULL) OR ($9 <> 'activity' AND ($4::uuid IS NULL OR j.activity_id = $4)))
               AND (($9 = 'customer' AND j.customer_id IS NULL) OR ($9 <> 'customer' AND ($5::uuid IS NULL OR j.customer_id = $5)))
               AND (($9 = 'project' AND j.job_id IS NULL) OR ($9 <> 'project' AND ($6::uuid IS NULL OR j.job_id = $6)))
           ), 0) AS match_percent
    FROM (SELECT DISTINCT own_kind, own_id FROM joint_lines) keys
    JOIN joint_lines j ON j.own_kind = keys.own_kind AND j.own_id = keys.own_id
    GROUP BY keys.own_kind, keys.own_id
),
line_percent AS (
    SELECT b.*,
           CASE
               WHEN $9 = 'activity' THEN GREATEST(100 - af.all_percent, 0)
               WHEN $4::uuid IS NULL THEN 100::numeric
               ELSE af.match_percent
           END AS activity_percent,
           CASE
               WHEN $9 = 'customer' THEN GREATEST(100 - cf.all_percent, 0)
               WHEN $5::uuid IS NULL THEN 100::numeric
               ELSE cf.match_percent
           END AS customer_percent,
           CASE
               WHEN $9 = 'project' THEN GREATEST(100 - jf.all_percent, 0)
               WHEN $6::uuid IS NULL THEN 100::numeric
               ELSE jf.match_percent
           END AS job_percent,
           (joint.own_id IS NOT NULL) AS has_joint,
           COALESCE(joint.match_percent, 0) AS joint_percent,
           (
               CASE WHEN COALESCE(af.targets, 0) > 1 OR (COALESCE(af.targets, 0) = 1 AND af.all_percent < 100) THEN 1 ELSE 0 END
               + CASE WHEN COALESCE(cf.targets, 0) > 1 OR (COALESCE(cf.targets, 0) = 1 AND cf.all_percent < 100) THEN 1 ELSE 0 END
               + CASE WHEN COALESCE(jf.targets, 0) > 1 OR (COALESCE(jf.targets, 0) = 1 AND jf.all_percent < 100) THEN 1 ELSE 0 END
           ) AS split_count,
           (
               CASE WHEN $9 = 'activity' OR $4::uuid IS NOT NULL THEN 1 ELSE 0 END
               + CASE WHEN $9 = 'customer' OR $5::uuid IS NOT NULL THEN 1 ELSE 0 END
               + CASE WHEN $9 = 'project' OR $6::uuid IS NOT NULL THEN 1 ELSE 0 END
           ) AS constraint_count,
           af.all_percent AS activity_covered,
           cf.all_percent AS customer_covered,
           jf.all_percent AS job_covered,
           CASE
               WHEN b.own_kind = 'bill_line' AND EXISTS (
                   SELECT 1 FROM supplier_bill_lines l
                   WHERE l.id = b.own_id AND l.classification = 'asset') THEN true
               WHEN b.own_kind = 'expense_line' AND EXISTS (
                   SELECT 1 FROM direct_expense_lines l
                   WHERE l.id = b.own_id AND l.classification = 'asset') THEN true
               WHEN b.own_kind = 'supplier_correction_line' AND EXISTS (
                   SELECT 1 FROM supplier_correction_lines l
                   WHERE l.id = b.own_id AND l.classification = 'asset') THEN true
               ELSE false
           END AS asset_line
    FROM base b
    JOIN activity_factor af ON af.own_kind = b.own_kind AND af.own_id = b.own_id
    JOIN customer_factor cf ON cf.own_kind = b.own_kind AND cf.own_id = b.own_id
    JOIN job_factor jf ON jf.own_kind = b.own_kind AND jf.own_id = b.own_id
    LEFT JOIN joint_factor joint ON joint.own_kind = b.own_kind AND joint.own_id = b.own_id
    WHERE ($7::uuid[] IS NULL OR b.vertical_id = ANY($7) OR ($8::boolean AND b.vertical_id IS NULL))
      AND ($10::text IS NULL OR b.document_number ILIKE $10 OR b.description ILIKE $10
           OR EXISTS (
               SELECT 1 FROM organizations o
               WHERE o.id = b.organization_id AND o.name ILIKE $10
           ))
),
confirmed AS (
    SELECT p.*,
           CASE
               WHEN p.has_joint THEN p.joint_percent
               WHEN p.constraint_count >= 2 AND p.split_count >= 2 THEN 0::numeric
               ELSE p.activity_percent * p.customer_percent * p.job_percent / 10000
           END AS confirmed_percent,
           (NOT p.has_joint AND p.constraint_count >= 2 AND p.split_count >= 2) AS combination_ambiguous,
           (NOT p.has_joint AND p.split_count >= 2) AS legacy_ambiguous
    FROM line_percent p
),
scaled AS (
    SELECT p.*,
           round(p.revenue * p.confirmed_percent / 100, 3) AS posted_income,
           round((CASE WHEN p.asset_line THEN 0 ELSE p.cost END) * p.confirmed_percent / 100, 3) AS posted_cost,
           round(p.gross * p.confirmed_percent / 100, 3) AS posted_gross,
           round((CASE WHEN p.asset_line THEN p.cost ELSE 0 END) * p.confirmed_percent / 100, 3) AS capital_amount
    FROM confirmed p
    WHERE p.confirmed_percent <> 0
)
"#;

const SHARES: &str = r#"
, doc_totals AS (
    SELECT document_kind, document_id, SUM(gross) AS line_gross
    FROM base
    WHERE phase = 1 AND document_kind <> 'journal'
      AND ($7::uuid[] IS NULL OR vertical_id = ANY($7) OR ($8::boolean AND vertical_id IS NULL))
    GROUP BY document_kind, document_id
),
doc_share AS (
    SELECT s.document_kind, s.document_id, t.line_gross, SUM(s.posted_gross) AS group_gross
    FROM scaled s
    JOIN doc_totals t ON t.document_kind = s.document_kind AND t.document_id = s.document_id
    WHERE s.phase = 1
    GROUP BY s.document_kind, s.document_id, t.line_gross
    HAVING SUM(s.posted_gross) <> 0
)
"#;

pub(crate) fn report_sql(extra: &str, select: &str) -> String {
    format!("WITH {ATTRIBUTION}, {FACTORS_TAIL} {extra} {select}")
}

pub fn routes() -> Router<ApiState> {
    Router::new()
        .route("/companies/{company_id}/business-calendar", get(calendar))
        .route(
            "/companies/{company_id}/business-results/groups",
            get(list_groups).post(create_group),
        )
        .route(
            "/companies/{company_id}/business-results/groups/{group_id}",
            axum::routing::put(update_group),
        )
        .route(
            "/companies/{company_id}/business-results/resolve",
            post(resolve_matches),
        )
        .route(
            "/companies/{company_id}/business-results/activities",
            get(list_activities).post(create_activity),
        )
        .route(
            "/companies/{company_id}/business-results/activities/{activity_id}",
            axum::routing::put(update_activity),
        )
        .route("/companies/{company_id}/business-results", get(report))
        .route(
            "/companies/{company_id}/activity-allocations",
            post(add_activity_allocation),
        )
        .route(
            "/companies/{company_id}/activity-allocations/{allocation_id}/release",
            post(release_activity),
        )
        .route(
            "/companies/{company_id}/customer-attributions",
            post(add_customer_attribution),
        )
        .route(
            "/companies/{company_id}/customer-attributions/{allocation_id}/release",
            post(release_customer),
        )
        .route(
            "/companies/{company_id}/result-allocations",
            get(list_joint).post(save_joint),
        )
        .route(
            "/companies/{company_id}/result-allocations/{allocation_id}/release",
            post(release_joint),
        )
        .route(
            "/companies/{company_id}/business-results/classification-preview",
            get(classification_preview),
        )
        .route(
            "/companies/{company_id}/business-results/classification-apply",
            post(classification_apply),
        )
}

const PAGE_DEFAULT: i64 = 100;
const PAGE_MAX: i64 = 500;

const MOVEMENTS: &str = r#"
, movements AS (
    SELECT 'received'::text AS direction, d.document_kind, d.document_id,
           COALESCE(i.document_number, '') AS document_number, j.accounting_date,
           COALESCE(o.name, '') AS party_name, d.line_gross, d.group_gross,
           (
               CASE WHEN j.accounting_date <= $3::date THEN COALESCE((
                   SELECT SUM(a.amount) FROM receipt_allocations a
                   WHERE a.invoice_id = i.id AND a.allocation_date <= $3::date
                     AND (a.release_date IS NULL OR a.release_date > $3::date)
               ), 0) ELSE 0 END
               - CASE WHEN j.accounting_date <= ($2::date - 1) THEN COALESCE((
                   SELECT SUM(a.amount) FROM receipt_allocations a
                   WHERE a.invoice_id = i.id AND a.allocation_date <= ($2::date - 1)
                     AND (a.release_date IS NULL OR a.release_date > ($2::date - 1))
               ), 0) ELSE 0 END
           ) AS movement
    FROM doc_share d
    JOIN sales_invoices i ON d.document_kind = 'sales_invoice' AND i.id = d.document_id
    JOIN journals j ON j.id = i.journal_id
    LEFT JOIN organizations o ON o.id = i.organization_id
    UNION ALL
    SELECT 'paid', d.document_kind, d.document_id, COALESCE(b.document_number, ''),
           j.accounting_date, COALESCE(o.name, ''), d.line_gross, d.group_gross,
           (
               CASE WHEN j.accounting_date <= $3::date THEN COALESCE((
                   SELECT SUM(a.amount) FROM supplier_payment_allocations a
                   WHERE a.bill_id = b.id AND a.allocation_date <= $3::date
                     AND (a.release_date IS NULL OR a.release_date > $3::date)
               ), 0) ELSE 0 END
               - CASE WHEN j.accounting_date <= ($2::date - 1) THEN COALESCE((
                   SELECT SUM(a.amount) FROM supplier_payment_allocations a
                   WHERE a.bill_id = b.id AND a.allocation_date <= ($2::date - 1)
                     AND (a.release_date IS NULL OR a.release_date > ($2::date - 1))
               ), 0) ELSE 0 END
           )
    FROM doc_share d
    JOIN supplier_bills b ON d.document_kind = 'supplier_bill' AND b.id = d.document_id
    JOIN journals j ON j.id = b.journal_id
    LEFT JOIN organizations o ON o.id = b.organization_id
    UNION ALL
    SELECT 'paid', d.document_kind, d.document_id, COALESCE(x.document_number, ''),
           j.accounting_date, COALESCE(o.name, x.payee_name, ''), d.line_gross, d.group_gross,
           CASE
               WHEN j.accounting_date BETWEEN $2::date AND $3::date THEN x.total
               ELSE 0
           END
    FROM doc_share d
    JOIN direct_expenses x ON d.document_kind = 'direct_expense' AND x.id = d.document_id
    JOIN journals j ON j.id = x.journal_id
    LEFT JOIN organizations o ON o.id = x.organization_id
    WHERE x.settlement = 'paid'
    UNION ALL
    SELECT 'paid', d.document_kind, d.document_id, COALESCE(x.document_number, ''),
           j.accounting_date, COALESCE(o.name, ''), d.line_gross, d.group_gross,
           (
               CASE WHEN j.accounting_date <= $3::date THEN COALESCE((
                   SELECT SUM(a.amount) FROM supplier_payment_allocations a
                   WHERE a.expense_id = x.id AND a.allocation_date <= $3::date
                     AND (a.release_date IS NULL OR a.release_date > $3::date)
               ), 0) ELSE 0 END
               - CASE WHEN j.accounting_date <= ($2::date - 1) THEN COALESCE((
                   SELECT SUM(a.amount) FROM supplier_payment_allocations a
                   WHERE a.expense_id = x.id AND a.allocation_date <= ($2::date - 1)
                     AND (a.release_date IS NULL OR a.release_date > ($2::date - 1))
               ), 0) ELSE 0 END
           )
    FROM doc_share d
    JOIN direct_expenses x ON d.document_kind = 'direct_expense' AND x.id = d.document_id
    JOIN journals j ON j.id = x.journal_id
    LEFT JOIN organizations o ON o.id = x.organization_id
    WHERE x.settlement = 'employee'
)
"#;

const OPENS: &str = r#"
, opens AS (
    SELECT 'customer'::text AS side, d.document_kind, d.document_id,
           COALESCE(i.document_number, '') AS document_number, j.accounting_date,
           COALESCE(o.name, '') AS party_name,
           CASE WHEN j.accounting_date <= $3::date
               THEN round(invoice_open_as_of(i.id, $3::date) * d.group_gross / NULLIF(d.line_gross, 0), 3)
               ELSE 0 END AS closing_amount,
           CASE WHEN j.accounting_date <= ($2::date - 1)
               THEN round(invoice_open_as_of(i.id, ($2::date - 1)) * d.group_gross / NULLIF(d.line_gross, 0), 3)
               ELSE 0 END AS opening_amount
    FROM doc_share d
    JOIN sales_invoices i ON d.document_kind = 'sales_invoice' AND i.id = d.document_id
    JOIN journals j ON j.id = i.journal_id
    LEFT JOIN organizations o ON o.id = i.organization_id
    UNION ALL
    SELECT 'supplier', d.document_kind, d.document_id, COALESCE(b.document_number, ''),
           j.accounting_date, COALESCE(o.name, ''),
           CASE WHEN j.accounting_date <= $3::date
               THEN round(bill_open_as_of(b.id, $3::date) * d.group_gross / NULLIF(d.line_gross, 0), 3)
               ELSE 0 END,
           CASE WHEN j.accounting_date <= ($2::date - 1)
               THEN round(bill_open_as_of(b.id, ($2::date - 1)) * d.group_gross / NULLIF(d.line_gross, 0), 3)
               ELSE 0 END
    FROM doc_share d
    JOIN supplier_bills b ON d.document_kind = 'supplier_bill' AND b.id = d.document_id
    JOIN journals j ON j.id = b.journal_id
    LEFT JOIN organizations o ON o.id = b.organization_id
    UNION ALL
    SELECT 'supplier', d.document_kind, d.document_id, COALESCE(x.document_number, ''),
           j.accounting_date, COALESCE(o.name, ''),
           CASE WHEN j.accounting_date <= $3::date THEN round((
               x.total - COALESCE((
                   SELECT SUM(a.amount) FROM supplier_payment_allocations a
                   WHERE a.expense_id = x.id AND a.allocation_date <= $3::date
                     AND (a.release_date IS NULL OR a.release_date > $3::date)
               ), 0)
           ) * d.group_gross / NULLIF(d.line_gross, 0), 3) ELSE 0 END,
           CASE WHEN j.accounting_date <= ($2::date - 1) THEN round((
               x.total - COALESCE((
                   SELECT SUM(a.amount) FROM supplier_payment_allocations a
                   WHERE a.expense_id = x.id AND a.allocation_date <= ($2::date - 1)
                     AND (a.release_date IS NULL OR a.release_date > ($2::date - 1))
               ), 0)
           ) * d.group_gross / NULLIF(d.line_gross, 0), 3) ELSE 0 END
    FROM doc_share d
    JOIN direct_expenses x ON d.document_kind = 'direct_expense' AND x.id = d.document_id
    JOIN journals j ON j.id = x.journal_id
    LEFT JOIN organizations o ON o.id = x.organization_id
    WHERE x.settlement = 'employee'
)
"#;

#[derive(Clone)]
pub(crate) struct Slice {
    pub(crate) activity: Option<Uuid>,
    pub(crate) customer: Option<Uuid>,
    pub(crate) job: Option<Uuid>,
    pub(crate) mode: String,
    pub(crate) search: Option<String>,
    pub(crate) verticals: Option<Vec<Uuid>>,
    pub(crate) unassigned: bool,
    pub(crate) limit: Option<i64>,
    pub(crate) offset: i64,
}

#[derive(sqlx::FromRow)]
pub(crate) struct Amounts {
    pub(crate) income: String,
    pub(crate) cost: String,
    pub(crate) capital: String,
}

#[derive(sqlx::FromRow, Serialize)]
struct DetailRow {
    accounting_date: String,
    document_kind: String,
    document_id: Uuid,
    document_number: String,
    description: String,
    party_name: String,
    source_kind: String,
    source_line_id: Uuid,
    amount: String,
}

#[derive(sqlx::FromRow, Serialize)]
pub(crate) struct CashRow {
    pub(crate) direction: String,
    pub(crate) document_kind: String,
    pub(crate) document_id: Uuid,
    pub(crate) document_number: String,
    pub(crate) accounting_date: String,
    pub(crate) party_name: String,
    pub(crate) amount: String,
    pub(crate) source_amount: String,
}

#[derive(sqlx::FromRow)]
pub(crate) struct CashSums {
    pub(crate) received: String,
    pub(crate) received_source: String,
    pub(crate) paid: String,
    pub(crate) paid_source: String,
}

#[derive(sqlx::FromRow, Serialize)]
pub(crate) struct OpenRow {
    pub(crate) side: String,
    pub(crate) document_kind: String,
    pub(crate) document_id: Uuid,
    pub(crate) document_number: String,
    pub(crate) accounting_date: String,
    pub(crate) party_name: String,
    pub(crate) amount: String,
}

#[derive(sqlx::FromRow)]
pub(crate) struct OpenSums {
    pub(crate) customer_closing: String,
    pub(crate) customer_opening: String,
    pub(crate) supplier_closing: String,
    pub(crate) supplier_opening: String,
    pub(crate) opening_as_of: String,
}

pub(crate) fn margin_text(profit: Decimal, revenue: Decimal) -> String {
    if revenue.is_zero() {
        "—".to_owned()
    } else {
        let mut percent = (profit / revenue * Decimal::ONE_HUNDRED).round_dp(2);
        percent.rescale(2);
        percent.to_string()
    }
}

pub(crate) fn dec(value: &str) -> Decimal {
    Decimal::from_str(value.trim()).unwrap_or(Decimal::ZERO)
}

pub(crate) fn shown(value: &str) -> String {
    format_bhd(dec(value))
}

fn require_range(from: Option<&str>, to: Option<&str>) -> Result<(String, String), ApiError> {
    let from = optional_date(from)?.ok_or_else(|| {
        ApiError::validation("invalid_date", "Enter a start date and an end date.")
    })?;
    let to = optional_date(to)?.ok_or_else(|| {
        ApiError::validation("invalid_date", "Enter a start date and an end date.")
    })?;
    if from > to {
        return Err(ApiError::validation(
            "date_range",
            "The start date cannot be after the end date.",
        ));
    }
    Ok((from, to))
}

fn badge(kind: &str) -> &'static str {
    match kind {
        "external_company" => "External Company",
        "project" => "Project",
        _ => "Activity",
    }
}

async fn authorize(
    state: &ApiState,
    account: &Account,
    company_id: Uuid,
    permission: &str,
) -> Result<Scope, ApiError> {
    Ok(access::scope(&state.pool, account.id, company_id, permission).await?)
}

async fn calendar(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<Value>, ApiError> {
    authorize(&state, &account, company_id, "read_ledger").await?;
    let (timezone, today) = sqlx::query_as::<_, (String, String)>(
        "SELECT business_timezone, (now() AT TIME ZONE business_timezone)::date::text
         FROM reference_settings",
    )
    .fetch_one(&state.pool)
    .await?;
    Ok(Json(json!({
        "timezone": timezone,
        "today": today,
    })))
}

#[derive(Deserialize)]
struct GroupListQuery {
    search: Option<String>,
}

#[derive(sqlx::FromRow)]
struct StoredGroup {
    id: Uuid,
    kind: String,
    name: String,
    activity_id: Option<Uuid>,
    organization_id: Option<Uuid>,
    job_id: Option<Uuid>,
    archived: bool,
    activity_name: Option<String>,
    linked_vertical_id: Option<Uuid>,
    party_name: Option<String>,
    party_is_customer: Option<bool>,
    job_code: Option<String>,
    job_name: Option<String>,
    review_status: Option<String>,
    review_detail: Option<String>,
    candidate_ids: Vec<Uuid>,
}

async fn list_groups(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<GroupListQuery>,
) -> Result<Json<Value>, ApiError> {
    authorize(&state, &account, company_id, "read_ledger").await?;
    sqlx::query("SELECT link_business_result_matches($1)")
        .bind(company_id)
        .execute(&state.pool)
        .await?;
    let groups = sqlx::query_as::<_, StoredGroup>(
        "SELECT g.id, g.kind, g.name, g.activity_id, g.organization_id, g.job_id,
                g.archived_at IS NOT NULL AS archived,
                a.name AS activity_name, a.linked_vertical_id,
                o.name AS party_name, o.is_customer AS party_is_customer,
                j.code AS job_code, j.name AS job_name,
                r.status AS review_status, r.detail AS review_detail,
                COALESCE(r.candidate_ids, '{}') AS candidate_ids
         FROM reporting_groups g
         LEFT JOIN business_activities a ON a.id = g.activity_id
         LEFT JOIN organizations o ON o.id = g.organization_id
         LEFT JOIN jobs j ON j.id = g.job_id
         LEFT JOIN classification_reviews r ON r.group_id = g.id
         WHERE g.company_id = $1
           AND ($2::text IS NULL OR g.name ILIKE $2 OR a.name ILIKE $2
                OR o.name ILIKE $2 OR j.code ILIKE $2 OR j.name ILIKE $2)
         ORDER BY g.archived_at IS NOT NULL, g.sort_order, lower(g.name)",
    )
    .bind(company_id)
    .bind(like_pattern(query.search.as_deref()))
    .fetch_all(&state.pool)
    .await?;
    let mut rows: Vec<Value> = groups
        .iter()
        .map(|group| {
            json!({
                "id": group.id,
                "kind": group.kind,
                "badge": badge(&group.kind),
                "name": group.name,
                "activity_id": group.activity_id,
                "organization_id": group.organization_id,
                "job_id": group.job_id,
                "archived": group.archived,
                "activity_name": group.activity_name,
                "linked_vertical_id": group.linked_vertical_id,
                "party_name": group.party_name,
                "party_is_customer": group.party_is_customer,
                "job_code": group.job_code,
                "job_name": group.job_name,
                "review_status": group.review_status,
                "review_detail": group.review_detail,
                "candidate_ids": group.candidate_ids,
                "unallocated": false,
            })
        })
        .collect();
    for (id, kind, name) in [
        ("unallocated-activity", "activity", "Unallocated"),
        ("unallocated-customer", "external_company", "Unallocated"),
        ("unallocated-project", "project", "Unallocated"),
    ] {
        let visible = query
            .search
            .as_deref()
            .map(str::trim)
            .filter(|text| !text.is_empty())
            .is_none_or(|text| {
                name.to_lowercase().contains(&text.to_lowercase())
                    || kind.contains(&text.to_lowercase())
            });
        if visible {
            rows.push(json!({
                "id": id,
                "kind": kind,
                "badge": badge(kind),
                "name": name,
                "unallocated": true,
                "archived": false,
            }));
        }
    }
    Ok(Json(json!({
        "groups": rows,
        "note": "Activity, customer, and project groups are different views of the same records. Their totals are not added together. A linked vertical does not grant access and does not classify documents.",
    })))
}

#[derive(Deserialize)]
struct ActivityBody {
    name: String,
    #[serde(default)]
    archived: Option<bool>,
    /// Set when this activity is one property under Office Rent or Warehouse Rent.
    #[serde(default)]
    rental_category_id: Option<Uuid>,
}

async fn list_activities(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<Value>, ApiError> {
    authorize(&state, &account, company_id, "read_ledger").await?;
    let rows = sqlx::query_as::<_, (Uuid, String, String, bool, Option<Uuid>, Option<Uuid>)>(
        "SELECT id, code, name, archived_at IS NOT NULL, linked_vertical_id, rental_category_id
         FROM business_activities
         WHERE company_id = $1
         ORDER BY archived_at IS NOT NULL, lower(name)",
    )
    .bind(company_id)
    .fetch_all(&state.pool)
    .await?;
    Ok(Json(json!({
        "activities": rows.into_iter().map(|(id, code, name, archived, linked_vertical_id, rental_category_id)| json!({
            "id": id,
            "code": code,
            "name": name,
            "archived": archived,
            "linked_vertical_id": linked_vertical_id,
            "rental_category_id": rental_category_id,
        })).collect::<Vec<_>>(),
    })))
}

async fn create_activity(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<ActivityBody>, JsonRejection>,
) -> Result<Json<Value>, ApiError> {
    authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| ApiError::InvalidRequest)?;
    let name = clean_name(&body.name)?;
    let code = unique_code(&state.pool, company_id, &code_from_name(&name)).await?;
    if let Some(category_id) = body.rental_category_id {
        let category_ok = sqlx::query_scalar::<_, bool>(
            "SELECT EXISTS (
                SELECT 1 FROM business_activities
                WHERE id = $1 AND company_id = $2 AND rental_category_id IS NULL
                  AND code IN ('OFFICE_RENT', 'WAREHOUSE_RENT') AND archived_at IS NULL
             )",
        )
        .bind(category_id)
        .bind(company_id)
        .fetch_one(&state.pool)
        .await?;
        if !category_ok {
            return Err(ApiError::validation(
                "rental_category",
                "Choose Office Rent or Warehouse Rent as the broader category.",
            ));
        }
    }
    let mut tx = state.pool.begin().await?;
    let id = sqlx::query_scalar::<_, Uuid>(
        "INSERT INTO business_activities (company_id, code, name, rental_category_id)
         VALUES ($1, $2, $3, $4) RETURNING id",
    )
    .bind(company_id)
    .bind(&code)
    .bind(&name)
    .bind(body.rental_category_id)
    .fetch_one(&mut *tx)
    .await
    .map_err(activity_name_error)?;
    let group_id = sqlx::query_scalar::<_, Uuid>(
        "INSERT INTO reporting_groups (company_id, kind, name, activity_id, sort_order)
         VALUES ($1, 'activity', $2, $3, 200) RETURNING id",
    )
    .bind(company_id)
    .bind(&name)
    .bind(id)
    .fetch_one(&mut *tx)
    .await?;
    api_error::audit(
        &mut tx,
        "business_activity_saved",
        account.id,
        company_id,
        ("business_activity", id),
        "activity added; no financial record was created",
    )
    .await?;
    api_error::audit(
        &mut tx,
        "reporting_group_saved",
        account.id,
        company_id,
        ("reporting_group", group_id),
        "activity group added; no financial record was created",
    )
    .await?;
    tx.commit().await?;
    Ok(Json(json!({
        "id": id,
        "name": name,
        "code": code,
        "group_id": group_id,
        "rental_category_id": body.rental_category_id,
    })))
}

async fn update_activity(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, activity_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<ActivityBody>, JsonRejection>,
) -> Result<Json<Value>, ApiError> {
    authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| ApiError::InvalidRequest)?;
    let name = clean_name(&body.name)?;
    let mut tx = state.pool.begin().await?;
    let previous = sqlx::query_as::<_, (String,)>(
        "SELECT name FROM business_activities WHERE id = $1 AND company_id = $2 FOR UPDATE",
    )
    .bind(activity_id)
    .bind(company_id)
    .fetch_optional(&mut *tx)
    .await?
    .ok_or(ApiError::NotFound)?;
    sqlx::query(
        "UPDATE business_activities
         SET name = $3,
             archived_at = CASE
                 WHEN $4::boolean IS TRUE THEN COALESCE(archived_at, now())
                 WHEN $4::boolean IS FALSE THEN NULL
                 ELSE archived_at
             END,
             updated_at = now()
         WHERE id = $1 AND company_id = $2",
    )
    .bind(activity_id)
    .bind(company_id)
    .bind(&name)
    .bind(body.archived)
    .execute(&mut *tx)
    .await
    .map_err(activity_name_error)?;
    sqlx::query(
        "UPDATE reporting_groups
         SET name = $3, updated_at = now()
         WHERE company_id = $1 AND activity_id = $2 AND name = $4 AND archived_at IS NULL",
    )
    .bind(company_id)
    .bind(activity_id)
    .bind(&name)
    .bind(&previous.0)
    .execute(&mut *tx)
    .await?;
    api_error::audit(
        &mut tx,
        "business_activity_saved",
        account.id,
        company_id,
        ("business_activity", activity_id),
        "activity renamed or archived; posted entries were not changed",
    )
    .await?;
    tx.commit().await?;
    Ok(Json(json!({"id": activity_id, "name": name})))
}

#[derive(Deserialize)]
struct GroupBody {
    kind: String,
    name: String,
    #[serde(default)]
    activity_id: Option<Uuid>,
    #[serde(default)]
    organization_id: Option<Uuid>,
    #[serde(default)]
    job_id: Option<Uuid>,
}

async fn create_group(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<GroupBody>, JsonRejection>,
) -> Result<Json<Value>, ApiError> {
    authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| ApiError::InvalidRequest)?;
    let name = clean_name(&body.name)?;
    let kind = body.kind.trim();
    if !matches!(kind, "activity" | "external_company" | "project") {
        return Err(ApiError::validation(
            "group_kind",
            "Choose an activity, an external company, or a project.",
        ));
    }
    if kind == "activity" {
        require_activity(&state.pool, company_id, body.activity_id).await?;
    }
    if kind == "external_company" {
        if body.organization_id.is_some() {
            require_party(&state.pool, company_id, body.organization_id).await?;
        }
    }
    if kind == "project" && body.job_id.is_some() {
        require_job(&state.pool, company_id, body.job_id).await?;
    }
    let mut tx = state.pool.begin().await?;
    let id = sqlx::query_scalar::<_, Uuid>(
        "INSERT INTO reporting_groups (company_id, kind, name, activity_id, organization_id, job_id, sort_order)
         VALUES ($1, $2, $3, $4, $5, $6, 300) RETURNING id",
    )
    .bind(company_id)
    .bind(kind)
    .bind(&name)
    .bind(if kind == "activity" { body.activity_id } else { None })
    .bind(if kind == "external_company" { body.organization_id } else { None })
    .bind(if kind == "project" { body.job_id } else { None })
    .fetch_one(&mut *tx)
    .await
    .map_err(|_| ApiError::conflict("group_exists", "That group already exists. Nothing was created."))?;
    api_error::audit(
        &mut tx,
        "reporting_group_saved",
        account.id,
        company_id,
        ("reporting_group", id),
        "reporting group added; no financial record was created",
    )
    .await?;
    tx.commit().await?;
    Ok(Json(json!({"id": id, "name": name})))
}

#[derive(Deserialize)]
struct GroupUpdate {
    #[serde(default)]
    name: Option<String>,
    #[serde(default)]
    archived: Option<bool>,
    #[serde(default)]
    organization_id: Option<Uuid>,
    #[serde(default)]
    job_id: Option<Uuid>,
}

async fn update_group(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, group_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<GroupUpdate>, JsonRejection>,
) -> Result<Json<Value>, ApiError> {
    authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| ApiError::InvalidRequest)?;
    let name = match body.name.as_deref() {
        Some(value) => Some(clean_name(value)?),
        None => None,
    };
    if body.organization_id.is_some() {
        require_party(&state.pool, company_id, body.organization_id).await?;
    }
    if body.job_id.is_some() {
        require_job(&state.pool, company_id, body.job_id).await?;
    }
    let mut tx = state.pool.begin().await?;
    let kind = sqlx::query_scalar::<_, String>(
        "SELECT kind FROM reporting_groups WHERE id = $1 AND company_id = $2 FOR UPDATE",
    )
    .bind(group_id)
    .bind(company_id)
    .fetch_optional(&mut *tx)
    .await?
    .ok_or(ApiError::NotFound)?;
    if body.organization_id.is_some() && kind != "external_company" {
        return Err(ApiError::validation(
            "group_kind",
            "Only an external company group links to a party.",
        ));
    }
    if body.job_id.is_some() && kind != "project" {
        return Err(ApiError::validation(
            "group_kind",
            "Only a project group links to a job.",
        ));
    }
    sqlx::query(
        "UPDATE reporting_groups
         SET name = COALESCE($3, name),
             organization_id = COALESCE($4, organization_id),
             job_id = COALESCE($5, job_id),
             archived_at = CASE
                 WHEN $6::boolean IS TRUE THEN COALESCE(archived_at, now())
                 WHEN $6::boolean IS FALSE THEN NULL
                 ELSE archived_at
             END,
             updated_at = now()
         WHERE id = $1 AND company_id = $2",
    )
    .bind(group_id)
    .bind(company_id)
    .bind(name.as_deref())
    .bind(body.organization_id)
    .bind(body.job_id)
    .bind(body.archived)
    .execute(&mut *tx)
    .await?;
    if body.organization_id.is_some() || body.job_id.is_some() {
        sqlx::query("DELETE FROM classification_reviews WHERE group_id = $1")
            .bind(group_id)
            .execute(&mut *tx)
            .await?;
    }
    api_error::audit(
        &mut tx,
        "reporting_group_saved",
        account.id,
        company_id,
        ("reporting_group", group_id),
        "reporting group updated; posted entries were not changed",
    )
    .await?;
    tx.commit().await?;
    Ok(Json(json!({"id": group_id})))
}

async fn resolve_matches(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<Value>, ApiError> {
    authorize(&state, &account, company_id, "write_journals").await?;
    sqlx::query("SELECT link_business_result_matches($1)")
        .bind(company_id)
        .execute(&state.pool)
        .await?;
    Ok(Json(json!({"resolved": true})))
}

#[derive(Deserialize)]
struct ReportQuery {
    vertical: Option<String>,
    group_id: Option<String>,
    activity_id: Option<Uuid>,
    organization_id: Option<Uuid>,
    job_id: Option<Uuid>,
    from: Option<String>,
    to: Option<String>,
    search: Option<String>,
    limit: Option<i64>,
    offset: Option<i64>,
    #[serde(default)]
    export: bool,
}

async fn report(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<ReportQuery>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let view = View::parse(query.vertical.as_deref())?;
    let (filter, scope_label) = scope.report_filter(view)?;
    let (from, to) = require_range(query.from.as_deref(), query.to.as_deref())?;
    let (limit, offset) = page_bounds(query.export, query.limit, query.offset)?;
    let chosen = choose_slice(&state.pool, company_id, &query).await?;
    if chosen.job.is_some() {
        crate::jobs::require_costs(&scope)?;
    }
    if chosen.activity.is_none()
        && chosen.customer.is_none()
        && chosen.job.is_none()
        && chosen.mode.is_empty()
    {
        return Err(ApiError::validation(
            "group_required",
            "Choose a group, an activity, a customer, or a project.",
        ));
    }
    let slice = Slice {
        activity: chosen.activity,
        customer: chosen.customer,
        job: chosen.job,
        mode: chosen.mode.clone(),
        search: like_pattern(query.search.as_deref()),
        verticals: filter.ids.clone(),
        unassigned: filter.unassigned,
        limit,
        offset,
    };
    let mut tx = state.pool.begin().await?;
    sqlx::query("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")
        .execute(&mut *tx)
        .await?;
    let amounts = load_amounts(&mut tx, company_id, &from, &to, &slice).await?;
    let (income, income_total) = load_rows(
        &mut tx,
        company_id,
        &from,
        &to,
        &slice,
        "posted_income",
        "revenue",
    )
    .await?;
    let (expenses, expense_total) = load_rows(
        &mut tx,
        company_id,
        &from,
        &to,
        &slice,
        "posted_cost",
        "cost",
    )
    .await?;
    let (cash_rows, cash_sums, cash_total) =
        load_cash(&mut tx, company_id, &from, &to, &slice).await?;
    let (open_rows, open_sums, open_total) =
        load_open(&mut tx, company_id, &from, &to, &slice).await?;
    let review = load_review(&mut tx, company_id, &from, &to, &slice).await?;
    let unallocated = if slice.mode.is_empty() {
        let dimension = if slice.activity.is_some() {
            "activity"
        } else if slice.customer.is_some() {
            "customer"
        } else {
            "project"
        };
        let mut bare = slice.clone();
        bare.mode = dimension.to_owned();
        match dimension {
            "activity" => bare.activity = None,
            "customer" => bare.customer = None,
            _ => bare.job = None,
        }
        load_amounts(&mut tx, company_id, &from, &to, &bare).await?
    } else {
        Amounts {
            income: "0".into(),
            cost: "0".into(),
            capital: "0".into(),
        }
    };
    tx.commit().await?;
    let income_amount = dec(&amounts.income);
    let cost_amount = dec(&amounts.cost);
    let profit = income_amount - cost_amount;
    let coverage_incomplete = slice.mode.is_empty()
        && (!dec(&unallocated.income).is_zero()
            || !dec(&unallocated.cost).is_zero()
            || review.count > 0);
    let profit_label = if coverage_incomplete {
        "Profit before unallocated overhead"
    } else {
        "Attributed profit"
    };
    let received = dec(&cash_sums.received);
    let received_source = dec(&cash_sums.received_source);
    let paid = dec(&cash_sums.paid);
    let paid_source = dec(&cash_sums.paid_source);
    let mut documents = Vec::new();
    let mut seen = std::collections::BTreeSet::new();
    for row in income.iter().chain(expenses.iter()) {
        if seen.insert((row.document_kind.clone(), row.document_id)) {
            documents.push(json!({
                "document_kind": row.document_kind,
                "document_id": row.document_id,
                "document_number": row.document_number,
                "accounting_date": row.accounting_date,
                "party_name": row.party_name,
                "description": row.description,
            }));
        }
    }
    Ok(Json(json!({
        "from": from,
        "to": to,
        "as_of": to,
        "opening_as_of": open_sums.opening_as_of,
        "basis": BASIS,
        "cash_label": CASH_LABEL,
        "profit_label": profit_label,
        "margin": margin_text(profit, income_amount),
        "group": chosen.group,
        "scope": scope_label,
        "paging": {
            "limit": limit,
            "offset": offset,
            "export": query.export,
            "income_total": income_total,
            "expense_total": expense_total,
            "cash_total": cash_total,
            "outstanding_total": open_total,
        },
        "summary": {
            "posted_income": shown(&amounts.income),
            "posted_costs": shown(&amounts.cost),
            "attributed_profit": format_bhd(profit),
            "margin": margin_text(profit, income_amount),
            "capital_excluded": shown(&amounts.capital),
            "cash_received": format_bhd(received),
            "cash_received_source": format_bhd(received_source),
            "cash_received_outside": format_bhd(received_source - received),
            "cash_paid": format_bhd(paid),
            "cash_paid_source": format_bhd(paid_source),
            "cash_paid_outside": format_bhd(paid_source - paid),
            "customer_outstanding": shown(&open_sums.customer_closing),
            "supplier_outstanding": shown(&open_sums.supplier_closing),
            "opening_customer_outstanding": shown(&open_sums.customer_opening),
            "closing_customer_outstanding": shown(&open_sums.customer_closing),
            "opening_supplier_outstanding": shown(&open_sums.supplier_opening),
            "closing_supplier_outstanding": shown(&open_sums.supplier_closing),
            "customer_movement": format_bhd(dec(&open_sums.customer_closing) - dec(&open_sums.customer_opening)),
            "supplier_movement": format_bhd(dec(&open_sums.supplier_closing) - dec(&open_sums.supplier_opening)),
            "unallocated_income": shown(&unallocated.income),
            "unallocated_cost": shown(&unallocated.cost),
            "combination_review_count": review.count,
            "combination_review_income": shown(&review.income),
            "combination_review_cost": shown(&review.cost),
        },
        "income": trim_rows(income),
        "expenses": trim_rows(expenses),
        "cash": trim_cash(cash_rows),
        "outstanding": trim_open(open_rows),
        "documents": documents,
    })))
}

struct Chosen {
    activity: Option<Uuid>,
    customer: Option<Uuid>,
    job: Option<Uuid>,
    mode: String,
    group: Value,
}

async fn choose_slice(
    pool: &PgPool,
    company_id: Uuid,
    query: &ReportQuery,
) -> Result<Chosen, ApiError> {
    let mut activity = query.activity_id;
    let mut customer = query.organization_id;
    let mut job = query.job_id;
    let mut mode = String::new();
    let mut group = json!(null);
    if let Some(group_id) = query
        .group_id
        .as_deref()
        .map(str::trim)
        .filter(|value| !value.is_empty())
    {
        match group_id {
            "unallocated-activity" => mode = "activity".into(),
            "unallocated-customer" => mode = "customer".into(),
            "unallocated-project" => mode = "project".into(),
            other => {
                let id = Uuid::parse_str(other)
                    .map_err(|_| ApiError::validation("group", "Choose a group from the list."))?;
                let stored = sqlx::query_as::<
                    _,
                    (String, String, Option<Uuid>, Option<Uuid>, Option<Uuid>),
                >(
                    "SELECT kind, name, activity_id, organization_id, job_id
                     FROM reporting_groups WHERE id = $1 AND company_id = $2",
                )
                .bind(id)
                .bind(company_id)
                .fetch_optional(pool)
                .await?
                .ok_or(ApiError::NotFound)?;
                activity = agree(stored.2, activity)?;
                customer = agree(stored.3, customer)?;
                job = agree(stored.4, job)?;
                group = json!({
                    "id": id,
                    "kind": stored.0,
                    "badge": badge(&stored.0),
                    "name": stored.1,
                });
            }
        }
        if !mode.is_empty() {
            group = json!({
                "id": group_id,
                "kind": match mode.as_str() {
                    "customer" => "external_company",
                    "project" => "project",
                    _ => "activity",
                },
                "badge": badge(match mode.as_str() {
                    "customer" => "external_company",
                    "project" => "project",
                    _ => "activity",
                }),
                "name": "Unallocated",
                "unallocated": true,
            });
        }
    }
    if !mode.is_empty()
        && ((mode == "activity" && activity.is_some())
            || (mode == "customer" && customer.is_some())
            || (mode == "project" && job.is_some()))
    {
        return Err(ApiError::validation(
            "group_filter",
            "Unallocated is the remainder of that dimension. Clear the matching filter.",
        ));
    }
    Ok(Chosen {
        activity,
        customer,
        job,
        mode,
        group,
    })
}

fn agree(from_group: Option<Uuid>, requested: Option<Uuid>) -> Result<Option<Uuid>, ApiError> {
    match (from_group, requested) {
        (Some(group_id), Some(requested_id)) if group_id != requested_id => {
            Err(ApiError::validation(
                "group_filter",
                "The group and the filter name different records.",
            ))
        }
        (_, Some(requested_id)) => Ok(Some(requested_id)),
        (group_id, None) => Ok(group_id),
    }
}

pub(crate) async fn load_amounts(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    from: &str,
    to: &str,
    slice: &Slice,
) -> Result<Amounts, ApiError> {
    let sql = report_sql(
        "",
        "SELECT COALESCE(round(SUM(posted_income) FILTER (WHERE accounting_date BETWEEN $2::date AND $3::date), 3), 0)::text AS income,
                COALESCE(round(SUM(posted_cost) FILTER (WHERE accounting_date BETWEEN $2::date AND $3::date), 3), 0)::text AS cost,
                COALESCE(round(SUM(capital_amount) FILTER (WHERE accounting_date BETWEEN $2::date AND $3::date), 3), 0)::text AS capital
         FROM scaled",
    );
    Ok(bind_as::<Amounts>(
        sqlx::query_as(sqlx::AssertSqlSafe(sql)),
        company_id,
        from,
        to,
        slice,
    )
    .fetch_one(&mut **tx)
    .await?)
}

async fn load_rows(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    from: &str,
    to: &str,
    slice: &Slice,
    amount: &str,
    side: &str,
) -> Result<(Vec<DetailRow>, i64), ApiError> {
    let sql = report_sql(
        "",
        &format!(
            "SELECT s.accounting_date::text AS accounting_date, s.document_kind, s.document_id,
                    COALESCE(s.document_number, '') AS document_number, s.description,
                    COALESCE(o.name, '') AS party_name, s.own_kind AS source_kind, s.own_id AS source_line_id,
                    s.{amount}::text AS amount
             FROM scaled s
             LEFT JOIN organizations o ON o.id = s.organization_id
             WHERE s.side = '{side}'
               AND s.accounting_date BETWEEN $2::date AND $3::date
               AND s.{amount} <> 0
             ORDER BY s.accounting_date, s.document_number, s.line_number
             LIMIT $11 OFFSET $12"
        ),
    );
    let count_sql = report_sql(
        "",
        &format!(
            "SELECT COUNT(*) FROM scaled s
             WHERE s.side = '{side}'
               AND s.accounting_date BETWEEN $2::date AND $3::date
               AND s.{amount} <> 0"
        ),
    );
    let rows = bind_as::<DetailRow>(
        sqlx::query_as(sqlx::AssertSqlSafe(sql)),
        company_id,
        from,
        to,
        slice,
    )
    .fetch_all(&mut **tx)
    .await?;
    let total = bind_as::<(i64,)>(
        sqlx::query_as(sqlx::AssertSqlSafe(count_sql)),
        company_id,
        from,
        to,
        slice,
    )
    .fetch_one(&mut **tx)
    .await?
    .0;
    Ok((rows, total))
}

pub(crate) async fn load_cash(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    from: &str,
    to: &str,
    slice: &Slice,
) -> Result<(Vec<CashRow>, CashSums, i64), ApiError> {
    let rows_sql = report_sql(
        &format!("{SHARES} {MOVEMENTS}"),
        &format!(
            "SELECT direction, document_kind, document_id, document_number, accounting_date::text AS accounting_date,
                    party_name, round(movement * group_gross / NULLIF(line_gross, 0), 3)::text AS amount,
                    movement::text AS source_amount
             FROM movements
             WHERE movement <> 0
             ORDER BY accounting_date, document_number
             LIMIT $11 OFFSET $12"
        ),
    );
    let count_sql = report_sql(
        &format!("{SHARES} {MOVEMENTS}"),
        "SELECT COUNT(*) FROM movements WHERE movement <> 0",
    );
    let sums_sql = report_sql(
        &format!("{SHARES} {MOVEMENTS}"),
        "SELECT COALESCE(round(SUM(round(movement * group_gross / NULLIF(line_gross, 0), 3)) FILTER (WHERE direction = 'received'), 3), 0)::text AS received,
                COALESCE(round(SUM(movement) FILTER (WHERE direction = 'received'), 3), 0)::text AS received_source,
                COALESCE(round(SUM(round(movement * group_gross / NULLIF(line_gross, 0), 3)) FILTER (WHERE direction = 'paid'), 3), 0)::text AS paid,
                COALESCE(round(SUM(movement) FILTER (WHERE direction = 'paid'), 3), 0)::text AS paid_source
         FROM movements",
    );
    let rows = bind_as::<CashRow>(
        sqlx::query_as(sqlx::AssertSqlSafe(rows_sql)),
        company_id,
        from,
        to,
        slice,
    )
    .fetch_all(&mut **tx)
    .await?;
    let sums = bind_as::<CashSums>(
        sqlx::query_as(sqlx::AssertSqlSafe(sums_sql)),
        company_id,
        from,
        to,
        slice,
    )
    .fetch_one(&mut **tx)
    .await?;
    let total = bind_as::<(i64,)>(
        sqlx::query_as(sqlx::AssertSqlSafe(count_sql)),
        company_id,
        from,
        to,
        slice,
    )
    .fetch_one(&mut **tx)
    .await?
    .0;
    Ok((rows, sums, total))
}

pub(crate) async fn load_open(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    from: &str,
    to: &str,
    slice: &Slice,
) -> Result<(Vec<OpenRow>, OpenSums, i64), ApiError> {
    let rows_sql = report_sql(
        &format!("{SHARES} {OPENS}"),
        &format!(
            "SELECT side, document_kind, document_id, document_number, accounting_date::text AS accounting_date,
                    party_name, closing_amount::text AS amount
             FROM opens
             WHERE closing_amount <> 0
             ORDER BY accounting_date, document_number
             LIMIT $11 OFFSET $12"
        ),
    );
    let count_sql = report_sql(
        &format!("{SHARES} {OPENS}"),
        "SELECT COUNT(*) FROM opens WHERE closing_amount <> 0",
    );
    let sums_sql = report_sql(
        &format!("{SHARES} {OPENS}"),
        "SELECT COALESCE(round(SUM(closing_amount) FILTER (WHERE side = 'customer'), 3), 0)::text AS customer_closing,
                COALESCE(round(SUM(opening_amount) FILTER (WHERE side = 'customer'), 3), 0)::text AS customer_opening,
                COALESCE(round(SUM(closing_amount) FILTER (WHERE side = 'supplier'), 3), 0)::text AS supplier_closing,
                COALESCE(round(SUM(opening_amount) FILTER (WHERE side = 'supplier'), 3), 0)::text AS supplier_opening,
                ($2::date - 1)::text AS opening_as_of
         FROM opens",
    );
    let rows = bind_as::<OpenRow>(
        sqlx::query_as(sqlx::AssertSqlSafe(rows_sql)),
        company_id,
        from,
        to,
        slice,
    )
    .fetch_all(&mut **tx)
    .await?;
    let sums = bind_as::<OpenSums>(
        sqlx::query_as(sqlx::AssertSqlSafe(sums_sql)),
        company_id,
        from,
        to,
        slice,
    )
    .fetch_one(&mut **tx)
    .await?;
    let total = bind_as::<(i64,)>(
        sqlx::query_as(sqlx::AssertSqlSafe(count_sql)),
        company_id,
        from,
        to,
        slice,
    )
    .fetch_one(&mut **tx)
    .await?
    .0;
    Ok((rows, sums, total))
}

pub(crate) fn bind_as<'a, T>(
    query: sqlx::query::QueryAs<'a, Postgres, T, sqlx::postgres::PgArguments>,
    company_id: Uuid,
    from: &'a str,
    to: &'a str,
    slice: &'a Slice,
) -> sqlx::query::QueryAs<'a, Postgres, T, sqlx::postgres::PgArguments> {
    query
        .bind(company_id)
        .bind(from)
        .bind(to)
        .bind(slice.activity)
        .bind(slice.customer)
        .bind(slice.job)
        .bind(slice.verticals.as_deref())
        .bind(slice.unassigned)
        .bind(&slice.mode)
        .bind(slice.search.as_deref())
        .bind(slice.limit)
        .bind(slice.offset)
}

fn trim_rows(mut rows: Vec<DetailRow>) -> Vec<DetailRow> {
    for row in &mut rows {
        row.amount = shown(&row.amount);
    }
    rows
}

pub(crate) fn trim_cash(mut rows: Vec<CashRow>) -> Vec<CashRow> {
    for row in &mut rows {
        row.amount = shown(&row.amount);
        row.source_amount = shown(&row.source_amount);
    }
    rows
}

pub(crate) fn trim_open(mut rows: Vec<OpenRow>) -> Vec<OpenRow> {
    for row in &mut rows {
        row.amount = shown(&row.amount);
    }
    rows
}

#[derive(sqlx::FromRow)]
pub(crate) struct ReviewTotals {
    pub(crate) count: i64,
    pub(crate) income: String,
    pub(crate) cost: String,
}

fn page_bounds(
    export: bool,
    limit: Option<i64>,
    offset: Option<i64>,
) -> Result<(Option<i64>, i64), ApiError> {
    let offset = offset.unwrap_or(0);
    if offset < 0 {
        return Err(ApiError::validation(
            "invalid_page",
            "The page offset cannot be negative.",
        ));
    }
    if export {
        return Ok((None, 0));
    }
    let limit = limit.unwrap_or(PAGE_DEFAULT);
    if !(1..=PAGE_MAX).contains(&limit) {
        return Err(ApiError::validation(
            "invalid_page",
            "Ask for between 1 and 500 rows, or export the full result.",
        ));
    }
    Ok((Some(limit), offset))
}

pub(crate) async fn load_review(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    from: &str,
    to: &str,
    slice: &Slice,
) -> Result<ReviewTotals, ApiError> {
    let sql = report_sql(
        "",
        "SELECT COUNT(*) FILTER (WHERE accounting_date BETWEEN $2::date AND $3::date)::bigint AS count,
                COALESCE(round(SUM(revenue) FILTER (WHERE accounting_date BETWEEN $2::date AND $3::date), 3), 0)::text AS income,
                COALESCE(round(SUM(CASE WHEN asset_line THEN 0 ELSE cost END) FILTER (WHERE accounting_date BETWEEN $2::date AND $3::date), 3), 0)::text AS cost
         FROM confirmed
         WHERE combination_ambiguous",
    );
    Ok(bind_as::<ReviewTotals>(
        sqlx::query_as(sqlx::AssertSqlSafe(sql)),
        company_id,
        from,
        to,
        slice,
    )
    .fetch_one(&mut **tx)
    .await?)
}

#[derive(sqlx::FromRow)]
struct ProjectReview {
    legacy_lines: i64,
    legacy_revenue: String,
    legacy_cost: String,
    joint_lines: i64,
    joint_project_revenue: String,
    joint_project_cost: String,
    joint_revenue: String,
    joint_cost: String,
}

/// Lines counted for one project whose allocation Business Results does not
/// read as a plain project share: lines also split by activity or customer
/// without a combined allocation, and lines whose combined allocation gives
/// the project a different share. Amounts are the project's share, by
/// accounting date within the optional window.
pub(crate) async fn project_review(
    pool: &PgPool,
    company_id: Uuid,
    job_id: Uuid,
    from: Option<&str>,
    to: Option<&str>,
) -> Result<Value, ApiError> {
    let slice = Slice {
        activity: None,
        customer: None,
        job: Some(job_id),
        mode: String::new(),
        search: None,
        verticals: None,
        unassigned: false,
        limit: None,
        offset: 0,
    };
    let sql = report_sql(
        "",
        "SELECT COUNT(DISTINCT (own_kind, own_id)) FILTER (WHERE legacy_ambiguous)::bigint AS legacy_lines,
                COALESCE(SUM(round(revenue * job_percent / 100, 3)) FILTER (WHERE legacy_ambiguous), 0)::numeric(18,3)::text AS legacy_revenue,
                COALESCE(SUM(round(cost * job_percent / 100, 3)) FILTER (WHERE legacy_ambiguous), 0)::numeric(18,3)::text AS legacy_cost,
                COUNT(DISTINCT (own_kind, own_id)) FILTER (WHERE has_joint AND joint_percent <> job_percent)::bigint AS joint_lines,
                COALESCE(SUM(round(revenue * job_percent / 100, 3)) FILTER (WHERE has_joint AND joint_percent <> job_percent), 0)::numeric(18,3)::text AS joint_project_revenue,
                COALESCE(SUM(round(cost * job_percent / 100, 3)) FILTER (WHERE has_joint AND joint_percent <> job_percent), 0)::numeric(18,3)::text AS joint_project_cost,
                COALESCE(SUM(round(revenue * joint_percent / 100, 3)) FILTER (WHERE has_joint AND joint_percent <> job_percent), 0)::numeric(18,3)::text AS joint_revenue,
                COALESCE(SUM(round(cost * joint_percent / 100, 3)) FILTER (WHERE has_joint AND joint_percent <> job_percent), 0)::numeric(18,3)::text AS joint_cost
         FROM confirmed
         WHERE (job_percent <> 0 OR joint_percent <> 0)
           AND accounting_date BETWEEN $2::date AND $3::date",
    );
    let review = bind_as::<ProjectReview>(
        sqlx::query_as(sqlx::AssertSqlSafe(sql)),
        company_id,
        from.unwrap_or("-infinity"),
        to.unwrap_or("infinity"),
        &slice,
    )
    .fetch_one(pool)
    .await?;
    Ok(json!({
        "legacy": {
            "lines": review.legacy_lines,
            "revenue": review.legacy_revenue,
            "cost": review.legacy_cost,
        },
        "joint_differs": {
            "lines": review.joint_lines,
            "revenue": review.joint_project_revenue,
            "cost": review.joint_project_cost,
            "joint_revenue": review.joint_revenue,
            "joint_cost": review.joint_cost,
        },
    }))
}

fn clean_name(value: &str) -> Result<String, ApiError> {
    let name = value.trim();
    if name.is_empty() || name.chars().count() > 80 {
        return Err(ApiError::validation(
            "name",
            "Enter a name of up to 80 characters.",
        ));
    }
    Ok(name.to_owned())
}

fn code_from_name(name: &str) -> String {
    let mut code = String::new();
    for character in name.chars() {
        if character.is_ascii_alphanumeric() {
            code.push(character.to_ascii_uppercase());
        } else if !code.ends_with('_') {
            code.push('_');
        }
    }
    let code = code.trim_matches('_').chars().take(36).collect::<String>();
    if code.is_empty() {
        "ACTIVITY".into()
    } else {
        code
    }
}

async fn unique_code(pool: &PgPool, company_id: Uuid, base: &str) -> Result<String, ApiError> {
    for suffix in 0..50 {
        let code = if suffix == 0 {
            base.to_owned()
        } else {
            format!("{base}_{suffix}")
        };
        let exists = sqlx::query_scalar::<_, bool>(
            "SELECT EXISTS (SELECT 1 FROM business_activities WHERE company_id = $1 AND lower(code) = lower($2))",
        )
        .bind(company_id)
        .bind(&code)
        .fetch_one(pool)
        .await?;
        if !exists {
            return Ok(code);
        }
    }
    Err(ApiError::conflict(
        "activity_code",
        "Choose a different activity name.",
    ))
}

fn activity_name_error(error: sqlx::Error) -> ApiError {
    if let Some(database) = error.as_database_error() {
        if database.code().as_deref() == Some("23505") {
            return ApiError::conflict(
                "activity_name",
                "An activity with that name already exists.",
            );
        }
    }
    ApiError::from(error)
}

async fn require_activity(
    pool: &PgPool,
    company_id: Uuid,
    activity_id: Option<Uuid>,
) -> Result<(), ApiError> {
    let Some(activity_id) = activity_id else {
        return Err(ApiError::validation("activity", "Choose an activity."));
    };
    let active = sqlx::query_scalar::<_, bool>(
        "SELECT archived_at IS NULL FROM business_activities WHERE id = $1 AND company_id = $2",
    )
    .bind(activity_id)
    .bind(company_id)
    .fetch_optional(pool)
    .await?;
    match active {
        Some(true) => Ok(()),
        Some(false) => Err(ApiError::validation(
            "activity",
            "That activity is archived.",
        )),
        None => Err(ApiError::validation(
            "activity",
            "Choose an activity in this company.",
        )),
    }
}

async fn require_party(
    pool: &PgPool,
    company_id: Uuid,
    organization_id: Option<Uuid>,
) -> Result<(), ApiError> {
    let Some(organization_id) = organization_id else {
        return Ok(());
    };
    let found = sqlx::query_scalar::<_, bool>(
        "SELECT EXISTS (SELECT 1 FROM organizations WHERE id = $1 AND company_id = $2 AND active)",
    )
    .bind(organization_id)
    .bind(company_id)
    .fetch_one(pool)
    .await?;
    if found {
        Ok(())
    } else {
        Err(ApiError::validation(
            "party",
            "Choose a party in this company. A new party was not created.",
        ))
    }
}

async fn require_job(
    pool: &PgPool,
    company_id: Uuid,
    job_id: Option<Uuid>,
) -> Result<(), ApiError> {
    let Some(job_id) = job_id else {
        return Ok(());
    };
    let found = sqlx::query_scalar::<_, bool>(
        "SELECT EXISTS (SELECT 1 FROM jobs WHERE id = $1 AND company_id = $2)",
    )
    .bind(job_id)
    .bind(company_id)
    .fetch_one(pool)
    .await?;
    if found {
        Ok(())
    } else {
        Err(ApiError::validation(
            "project",
            "Choose a job in this company. A job was not created.",
        ))
    }
}

#[derive(Deserialize)]
struct AllocationBody {
    source_kind: String,
    source_line_id: Uuid,
    percent: String,
    #[serde(default)]
    note: String,
    #[serde(default)]
    activity_id: Option<Uuid>,
    #[serde(default)]
    organization_id: Option<Uuid>,
}

async fn add_activity_allocation(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<AllocationBody>, JsonRejection>,
) -> Result<Json<Value>, ApiError> {
    let Json(body) = body.map_err(|_| ApiError::InvalidRequest)?;
    let Some(activity_id) = body.activity_id else {
        return Err(ApiError::validation("activity", "Choose an activity."));
    };
    add_share(&state, &account, company_id, &body, Some(activity_id), None).await
}

async fn add_customer_attribution(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<AllocationBody>, JsonRejection>,
) -> Result<Json<Value>, ApiError> {
    let Json(body) = body.map_err(|_| ApiError::InvalidRequest)?;
    let Some(organization_id) = body.organization_id else {
        return Err(ApiError::validation(
            "customer",
            "Choose the customer this cost or income is for.",
        ));
    };
    add_share(
        &state,
        &account,
        company_id,
        &body,
        None,
        Some(organization_id),
    )
    .await
}

async fn add_share(
    state: &ApiState,
    account: &Account,
    company_id: Uuid,
    body: &AllocationBody,
    activity_id: Option<Uuid>,
    organization_id: Option<Uuid>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(state, account, company_id, "write_journals").await?;
    // The customer is checked only after membership and permission, so a
    // caller outside this company cannot learn which organizations it has.
    if let Some(organization_id) = organization_id {
        let customer = sqlx::query_scalar::<_, bool>(
            "SELECT is_customer FROM organizations WHERE id = $1 AND company_id = $2 AND active",
        )
        .bind(organization_id)
        .bind(company_id)
        .fetch_optional(&state.pool)
        .await?;
        if customer != Some(true) {
            return Err(ApiError::validation(
                "customer",
                "Customer attribution is optional and is not the payee. Choose an active customer in this company.",
            ));
        }
    }
    let share = percent(&body.percent)?;
    let note = {
        let text = body.note.trim();
        if text.chars().count() > 200 {
            return Err(ApiError::validation(
                "note",
                "The note can be up to 200 characters.",
            ));
        }
        text.to_owned()
    };
    if let Some(activity_id) = activity_id {
        require_activity(&state.pool, company_id, Some(activity_id)).await?;
    }
    let (document_id, vertical, eligible) = source_line(
        &state.pool,
        company_id,
        &body.source_kind,
        body.source_line_id,
    )
    .await?;
    scope.require_visible(vertical)?;
    scope.require_writable(&state.pool, vertical).await?;
    if !eligible {
        return Err(ApiError::conflict(
            "source_not_eligible",
            "Only lines of posted documents, or income and expense lines of posted manual journals, can be classified.",
        ));
    }
    let mut tx = state.pool.begin().await?;
    lock_document(&mut tx, &body.source_kind, document_id).await?;
    let table = if activity_id.is_some() {
        "activity_allocations"
    } else {
        "customer_attributions"
    };
    let target_column = if activity_id.is_some() {
        "activity_id"
    } else {
        "organization_id"
    };
    let target = activity_id
        .or(organization_id)
        .ok_or(ApiError::InvalidRequest)?;
    let taken = sqlx::query_scalar::<_, String>(sqlx::AssertSqlSafe(format!(
        "SELECT COALESCE(SUM(percent), 0)::text FROM {table}
         WHERE source_kind = $1 AND source_line_id = $2 AND released_at IS NULL"
    )))
    .bind(&body.source_kind)
    .bind(body.source_line_id)
    .fetch_one(&mut *tx)
    .await?;
    if dec(&taken) + dec(&share) > Decimal::ONE_HUNDRED {
        return Err(ApiError::validation(
            "allocation_over_line",
            "The shares of one line cannot add up to more than 100 percent.",
        ));
    }
    let id =         sqlx::query_scalar::<_, Uuid>(AssertSqlSafe(format!(
        "INSERT INTO {table} (company_id, {target_column}, source_kind, source_line_id, document_id, percent, note, created_by)
         VALUES ($1, $2, $3, $4, $5, $6::numeric, $7, $8)
         RETURNING id"
    )))
    .bind(company_id)
    .bind(target)
    .bind(&body.source_kind)
    .bind(body.source_line_id)
    .bind(document_id)
    .bind(&share)
    .bind(&note)
    .bind(account.id)
    .fetch_optional(&mut *tx)
    .await?;
    let Some(id) = id else {
        return Err(ApiError::conflict(
            "allocation_exists",
            "That line is already shared to this record. Release it before sharing it again.",
        ));
    };
    let kind = if activity_id.is_some() {
        "activity_allocation"
    } else {
        "customer_attribution"
    };
    api_error::audit(
        &mut tx,
        "classification_allocated",
        account.id,
        company_id,
        (kind, id),
        "classification added; the posted entry was not changed",
    )
    .await?;
    tx.commit().await?;
    Ok(Json(json!({"id": id})))
}

async fn release_activity(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, allocation_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<Value>, ApiError> {
    release_share(
        &state,
        &account,
        company_id,
        allocation_id,
        "activity_allocations",
        "activity_allocation",
    )
    .await
}

async fn release_customer(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, allocation_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<Value>, ApiError> {
    release_share(
        &state,
        &account,
        company_id,
        allocation_id,
        "customer_attributions",
        "customer_attribution",
    )
    .await
}

async fn release_share(
    state: &ApiState,
    account: &Account,
    company_id: Uuid,
    allocation_id: Uuid,
    table: &str,
    kind: &'static str,
) -> Result<Json<Value>, ApiError> {
    authorize(state, account, company_id, "write_journals").await?;
    let mut tx = state.pool.begin().await?;
    let updated = sqlx::query_scalar::<_, Uuid>(sqlx::AssertSqlSafe(format!(
        "UPDATE {table} SET released_at = now(), released_by = $3
         WHERE id = $1 AND company_id = $2 AND released_at IS NULL
         RETURNING id"
    )))
    .bind(allocation_id)
    .bind(company_id)
    .bind(account.id)
    .fetch_optional(&mut *tx)
    .await?
    .ok_or(ApiError::NotFound)?;
    api_error::audit(
        &mut tx,
        "classification_released",
        account.id,
        company_id,
        (kind, updated),
        "classification released; the posted entry was not changed",
    )
    .await?;
    tx.commit().await?;
    Ok(Json(json!({"id": updated})))
}

#[derive(Deserialize)]
struct JointQuery {
    source_kind: String,
    source_line_id: Uuid,
}

#[derive(Deserialize)]
struct JointRowBody {
    #[serde(default)]
    activity_id: Option<Uuid>,
    #[serde(default)]
    organization_id: Option<Uuid>,
    #[serde(default)]
    job_id: Option<Uuid>,
    percent: String,
    #[serde(default)]
    note: String,
}

#[derive(Deserialize)]
struct JointBody {
    source_kind: String,
    source_line_id: Uuid,
    idempotency_key: String,
    expected_version: i64,
    #[serde(default)]
    rows: Vec<JointRowBody>,
}

#[derive(Deserialize)]
struct ApplyLine {
    source_kind: String,
    source_line_id: Uuid,
}

#[derive(Deserialize)]
struct ApplyBody {
    confirm: bool,
    lines: Vec<ApplyLine>,
}

async fn list_joint(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<JointQuery>,
) -> Result<Json<Value>, ApiError> {
    authorize(&state, &account, company_id, "read_ledger").await?;
    let rows = sqlx::query_as::<
        _,
        (
            Uuid,
            Option<Uuid>,
            Option<Uuid>,
            Option<Uuid>,
            String,
            String,
        ),
    >(
        "SELECT id, activity_id, organization_id, job_id, percent::text, origin
         FROM result_allocations
         WHERE company_id = $1 AND source_kind = $2 AND source_line_id = $3 AND released_at IS NULL
         ORDER BY created_at, id",
    )
    .bind(company_id)
    .bind(&query.source_kind)
    .bind(query.source_line_id)
    .fetch_all(&state.pool)
    .await?;
    let version = sqlx::query_scalar::<_, i64>(
        "SELECT COALESCE((SELECT version FROM result_allocation_heads WHERE source_kind = $1 AND source_line_id = $2), 0)",
    )
    .bind(&query.source_kind)
    .bind(query.source_line_id)
    .fetch_one(&state.pool)
    .await?;
    let activities = share_rows(
        &state.pool,
        "SELECT activity_id, percent::text FROM activity_allocations WHERE company_id = $1 AND source_kind = $2 AND source_line_id = $3 AND released_at IS NULL",
        company_id,
        &query.source_kind,
        query.source_line_id,
    )
    .await?;
    let customers = share_rows(
        &state.pool,
        "SELECT organization_id, percent::text FROM customer_attributions WHERE company_id = $1 AND source_kind = $2 AND source_line_id = $3 AND released_at IS NULL",
        company_id,
        &query.source_kind,
        query.source_line_id,
    )
    .await?;
    let jobs = share_rows(
        &state.pool,
        "SELECT job_id, percent::text FROM job_allocations WHERE company_id = $1 AND source_kind = $2 AND source_line_id = $3 AND released_at IS NULL",
        company_id,
        &query.source_kind,
        query.source_line_id,
    )
    .await?;
    let allocated: Decimal = rows
        .iter()
        .filter(|row| row.5 == "explicit")
        .map(|row| dec(&row.4))
        .sum();
    Ok(Json(json!({
        "version": version,
        "rows": rows.into_iter().map(|row| json!({
            "id": row.0,
            "activity_id": row.1,
            "organization_id": row.2,
            "job_id": row.3,
            "percent": shown(&row.4),
            "origin": row.5,
        })).collect::<Vec<_>>(),
        "legacy": {
            "activities": activities,
            "customers": customers,
            "jobs": jobs,
            "note": "These independent shares are kept. They are not multiplied into a combined amount.",
        },
        "explicit_percent": format_bhd(allocated),
        "unallocated_percent": format_bhd(Decimal::ONE_HUNDRED - allocated),
    })))
}

async fn share_rows(
    pool: &PgPool,
    sql: &'static str,
    company_id: Uuid,
    kind: &str,
    line_id: Uuid,
) -> Result<Vec<Value>, ApiError> {
    let rows = sqlx::query_as::<_, (Uuid, String)>(sql)
        .bind(company_id)
        .bind(kind)
        .bind(line_id)
        .fetch_all(pool)
        .await?;
    Ok(rows
        .into_iter()
        .map(|(id, percent)| json!({"id": id, "percent": shown(&percent)}))
        .collect())
}

async fn save_joint(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<JointBody>, JsonRejection>,
) -> Result<Json<Value>, ApiError> {
    let Json(body) = body.map_err(|_| ApiError::InvalidRequest)?;
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let key = body.idempotency_key.trim();
    if key.is_empty() || key.chars().count() > 80 {
        return Err(ApiError::validation(
            "idempotency_key",
            "Enter an idempotency key of up to 80 characters.",
        ));
    }
    if body.expected_version < 0 {
        return Err(ApiError::validation(
            "allocation_version",
            "The allocation version is not valid.",
        ));
    }
    let mut prepared = Vec::new();
    let mut total = Decimal::ZERO;
    for row in &body.rows {
        if row.activity_id.is_none() && row.organization_id.is_none() && row.job_id.is_none() {
            return Err(ApiError::validation(
                "allocation_target",
                "Each share names an activity, a customer, a project, or a combination of them.",
            ));
        }
        let share = percent(&row.percent)?;
        let note = row.note.trim();
        if note.chars().count() > 200 {
            return Err(ApiError::validation(
                "note",
                "The note can be up to 200 characters.",
            ));
        }
        total += dec(&share);
        prepared.push((
            row.activity_id,
            row.organization_id,
            row.job_id,
            share,
            note.to_owned(),
        ));
    }
    if total > Decimal::ONE_HUNDRED {
        return Err(ApiError::validation(
            "allocation_over_line",
            "The shares of one line cannot add up to more than 100 percent.",
        ));
    }
    for (activity, customer, job, _, _) in &prepared {
        if activity.is_some() {
            require_activity(&state.pool, company_id, *activity).await?;
        }
        if let Some(customer) = customer {
            let is_customer = sqlx::query_scalar::<_, bool>(
                "SELECT is_customer FROM organizations WHERE id = $1 AND company_id = $2 AND active",
            )
            .bind(customer)
            .bind(company_id)
            .fetch_optional(&state.pool)
            .await?;
            if is_customer != Some(true) {
                return Err(ApiError::validation(
                    "customer",
                    "Customer attribution is optional and is not the payee. Choose an active customer in this company.",
                ));
            }
        }
        require_job(&state.pool, company_id, *job).await?;
    }
    let (document_id, vertical, eligible) = source_line(
        &state.pool,
        company_id,
        &body.source_kind,
        body.source_line_id,
    )
    .await?;
    scope.require_visible(vertical)?;
    scope.require_writable(&state.pool, vertical).await?;
    if !eligible {
        return Err(ApiError::conflict(
            "source_not_eligible",
            "Only lines of posted documents, or income and expense lines of posted manual journals, can be classified.",
        ));
    }
    let mut tx = state.pool.begin().await?;
    if let Some(saved) = sqlx::query_scalar::<_, Value>(
        "SELECT response FROM result_allocation_submissions WHERE company_id = $1 AND idempotency_key = $2",
    )
    .bind(company_id)
    .bind(key)
    .fetch_optional(&mut *tx)
    .await?
    {
        return Ok(Json(saved));
    }
    lock_document(&mut tx, &body.source_kind, document_id).await?;
    sqlx::query(
        "INSERT INTO result_allocation_heads (source_kind, source_line_id, version) VALUES ($1, $2, 0) ON CONFLICT DO NOTHING",
    )
    .bind(&body.source_kind)
    .bind(body.source_line_id)
    .execute(&mut *tx)
    .await?;
    let version = sqlx::query_scalar::<_, i64>(
        "SELECT version FROM result_allocation_heads WHERE source_kind = $1 AND source_line_id = $2 FOR UPDATE",
    )
    .bind(&body.source_kind)
    .bind(body.source_line_id)
    .fetch_one(&mut *tx)
    .await?;
    if version != body.expected_version {
        return Err(ApiError::conflict(
            "allocation_version",
            "This line was classified by someone else. Refresh the shares and try again. The posted entry was not changed.",
        ));
    }
    sqlx::query(
        "UPDATE result_allocations SET released_at = now(), released_by = $4
         WHERE company_id = $1 AND source_kind = $2 AND source_line_id = $3 AND released_at IS NULL",
    )
    .bind(company_id)
    .bind(&body.source_kind)
    .bind(body.source_line_id)
    .bind(account.id)
    .execute(&mut *tx)
    .await?;
    let mut ids = Vec::new();
    for (activity, customer, job, share, note) in &prepared {
        let id = sqlx::query_scalar::<_, Uuid>(
            "INSERT INTO result_allocations
                (company_id, activity_id, organization_id, job_id, source_kind, source_line_id, document_id, percent, origin, note, created_by)
             VALUES ($1, $2, $3, $4, $5, $6, $7, $8::numeric, 'explicit', $9, $10)
             RETURNING id",
        )
        .bind(company_id)
        .bind(activity)
        .bind(customer)
        .bind(job)
        .bind(&body.source_kind)
        .bind(body.source_line_id)
        .bind(document_id)
        .bind(share)
        .bind(note)
        .bind(account.id)
        .fetch_one(&mut *tx)
        .await
        .map_err(allocation_conflict)?;
        ids.push(id);
        api_error::audit(
            &mut tx,
            "classification_allocated",
            account.id,
            company_id,
            ("result_allocation", id),
            "joint classification saved; the posted entry was not changed",
        )
        .await?;
    }
    let next = version + 1;
    sqlx::query(
        "UPDATE result_allocation_heads SET version = $3 WHERE source_kind = $1 AND source_line_id = $2",
    )
    .bind(&body.source_kind)
    .bind(body.source_line_id)
    .bind(next)
    .execute(&mut *tx)
    .await?;
    let response = json!({
        "version": next,
        "ids": ids,
        "unallocated_percent": format_bhd(Decimal::ONE_HUNDRED - total),
        "explicit_percent": format_bhd(total),
    });
    sqlx::query(
        "INSERT INTO result_allocation_submissions (company_id, idempotency_key, source_kind, source_line_id, response)
         VALUES ($1, $2, $3, $4, $5)",
    )
    .bind(company_id)
    .bind(key)
    .bind(&body.source_kind)
    .bind(body.source_line_id)
    .bind(&response)
    .execute(&mut *tx)
    .await?;
    tx.commit().await?;
    Ok(Json(response))
}

fn allocation_conflict(error: sqlx::Error) -> ApiError {
    match &error {
        sqlx::Error::Database(db) if db.code().as_deref() == Some("23505") => ApiError::conflict(
            "allocation_exists",
            "That line already has this activity, customer, and project share. Release it before saving it again.",
        ),
        sqlx::Error::Database(db)
            if db.code().as_deref() == Some("23514")
                && db.message().contains("allocation_over_line") =>
        {
            ApiError::validation(
                "allocation_over_line",
                "The shares of one line cannot add up to more than 100 percent.",
            )
        }
        _ => ApiError::from(error),
    }
}

async fn release_joint(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, allocation_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<Value>, ApiError> {
    release_share(
        &state,
        &account,
        company_id,
        allocation_id,
        "result_allocations",
        "result_allocation",
    )
    .await
}

async fn classification_preview(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<ReportQuery>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let view = View::parse(query.vertical.as_deref())?;
    let (filter, _) = scope.report_filter(view)?;
    let (from, to) = require_range(query.from.as_deref(), query.to.as_deref())?;
    let slice = Slice {
        activity: None,
        customer: None,
        job: None,
        mode: String::new(),
        search: None,
        verticals: filter.ids,
        unassigned: filter.unassigned,
        limit: None,
        offset: 0,
    };
    let sql = report_sql(
        "",
        "SELECT own_kind, own_id, COALESCE(document_number, ''), description,
                accounting_date::text, revenue::text, CASE WHEN asset_line THEN 0 ELSE cost END::text,
                legacy_ambiguous, activity_covered::text, customer_covered::text, job_covered::text
         FROM confirmed
         WHERE accounting_date BETWEEN $2::date AND $3::date
           AND NOT has_joint
           AND (legacy_ambiguous OR activity_covered > 0 OR customer_covered > 0 OR job_covered > 0)
         ORDER BY accounting_date, document_number, line_number",
    );
    let rows = bind_as::<(
        String,
        Uuid,
        String,
        String,
        String,
        String,
        String,
        bool,
        String,
        String,
        String,
    )>(
        sqlx::query_as(sqlx::AssertSqlSafe(sql)),
        company_id,
        &from,
        &to,
        &slice,
    )
    .fetch_all(&state.pool)
    .await?;
    let mut proposals = Vec::new();
    let mut ambiguous = Vec::new();
    for row in rows {
        let item = json!({
            "source_kind": row.0,
            "source_line_id": row.1,
            "document_number": row.2,
            "description": row.3,
            "accounting_date": row.4,
            "revenue": shown(&row.5),
            "cost": shown(&row.6),
            "activity_percent": shown(&row.8),
            "customer_percent": shown(&row.9),
            "project_percent": shown(&row.10),
        });
        if row.7 {
            ambiguous.push(item);
        } else {
            proposals.push(item);
        }
    }
    Ok(Json(json!({
        "from": from,
        "to": to,
        "rule": "A proposal is stored only after confirmation, and only when at most one dimension is partial. A vertical reference is not a classification rule and does not assign documents.",
        "proposals": proposals,
        "ambiguous": ambiguous,
        "ambiguous_note": "These lines keep their separate activity, customer, and project shares. No combined amount is proposed.",
    })))
}

async fn classification_apply(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<ApplyBody>, JsonRejection>,
) -> Result<Json<Value>, ApiError> {
    let Json(body) = body.map_err(|_| ApiError::InvalidRequest)?;
    if !body.confirm {
        return Err(ApiError::validation(
            "confirm",
            "Confirm the preview before applying a classification.",
        ));
    }
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let journals_before: i64 =
        sqlx::query_scalar("SELECT COUNT(*) FROM journals WHERE company_id = $1")
            .bind(company_id)
            .fetch_one(&state.pool)
            .await?;
    let mut applied = Vec::new();
    let mut refused = Vec::new();
    for line in body.lines {
        match derive_line(&state, &scope, &account, company_id, &line).await {
            Ok(ids) => applied.push(json!({"source_line_id": line.source_line_id, "ids": ids})),
            Err(error) => refused.push(json!({
                "source_line_id": line.source_line_id,
                "error": error_code(&error),
            })),
        }
    }
    let journals_after: i64 =
        sqlx::query_scalar("SELECT COUNT(*) FROM journals WHERE company_id = $1")
            .bind(company_id)
            .fetch_one(&state.pool)
            .await?;
    Ok(Json(json!({
        "applied": applied,
        "refused": refused,
        "journals_before": journals_before,
        "journals_after": journals_after,
    })))
}

fn error_code(error: &ApiError) -> String {
    match error {
        ApiError::Validation { code, .. }
        | ApiError::Conflict { code, .. }
        | ApiError::Denied { code, .. } => (*code).to_owned(),
        ApiError::NotFound => "not_found".to_owned(),
        ApiError::InvalidRequest => "invalid_request".to_owned(),
        ApiError::Unavailable => "database_unavailable".to_owned(),
    }
}

async fn derive_line(
    state: &ApiState,
    scope: &Scope,
    account: &Account,
    company_id: Uuid,
    line: &ApplyLine,
) -> Result<Vec<Uuid>, ApiError> {
    let (document_id, vertical, eligible) = source_line(
        &state.pool,
        company_id,
        &line.source_kind,
        line.source_line_id,
    )
    .await?;
    scope.require_visible(vertical)?;
    scope.require_writable(&state.pool, vertical).await?;
    if !eligible {
        return Err(ApiError::conflict(
            "source_not_eligible",
            "Only posted lines can be classified.",
        ));
    }
    let explicit: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM result_allocations WHERE source_kind = $1 AND source_line_id = $2 AND released_at IS NULL AND origin = 'explicit'",
    )
    .bind(&line.source_kind)
    .bind(line.source_line_id)
    .fetch_one(&state.pool)
    .await?;
    if explicit > 0 {
        return Err(ApiError::conflict(
            "joint_exists",
            "This line already has an explicit joint allocation.",
        ));
    }
    let activities = target_shares(
        &state.pool,
        "SELECT activity_id, percent::text FROM activity_allocations WHERE source_kind = $1 AND source_line_id = $2 AND released_at IS NULL",
        &line.source_kind,
        line.source_line_id,
    )
    .await?;
    let customers = target_shares(
        &state.pool,
        "SELECT organization_id, percent::text FROM customer_attributions WHERE source_kind = $1 AND source_line_id = $2 AND released_at IS NULL",
        &line.source_kind,
        line.source_line_id,
    )
    .await?;
    let jobs = target_shares(
        &state.pool,
        "SELECT job_id, percent::text FROM job_allocations WHERE source_kind = $1 AND source_line_id = $2 AND released_at IS NULL",
        &line.source_kind,
        line.source_line_id,
    )
    .await?;
    let activity_header =
        header_activity(&state.pool, &line.source_kind, line.source_line_id).await?;
    let customer_header =
        header_customer(&state.pool, &line.source_kind, line.source_line_id).await?;
    let job_header = header_job(&state.pool, &line.source_kind, line.source_line_id).await?;
    let activity = filled(activities, activity_header);
    let customer = filled(customers, customer_header);
    let job = filled(jobs, job_header);
    if split_dimension(&activity) + split_dimension(&customer) + split_dimension(&job) >= 2 {
        return Err(ApiError::validation(
            "combination_ambiguous",
            "This line has more than one partial classification. Choose an explicit joint allocation. No combined amount was saved.",
        ));
    }
    let rows = joint_product(&activity, &customer, &job);
    if rows.is_empty() {
        return Err(ApiError::validation(
            "nothing_to_classify",
            "This line has no activity, customer attribution, or project to store.",
        ));
    }
    let mut tx = state.pool.begin().await?;
    lock_document(&mut tx, &line.source_kind, document_id).await?;
    sqlx::query(
        "UPDATE result_allocations SET released_at = now(), released_by = $4
         WHERE company_id = $1 AND source_kind = $2 AND source_line_id = $3 AND origin = 'derived' AND released_at IS NULL",
    )
    .bind(company_id)
    .bind(&line.source_kind)
    .bind(line.source_line_id)
    .bind(account.id)
    .execute(&mut *tx)
    .await?;
    let mut ids = Vec::new();
    for (activity_id, organization_id, job_id, share) in rows {
        let id = sqlx::query_scalar::<_, Uuid>(
            "INSERT INTO result_allocations
                (company_id, activity_id, organization_id, job_id, source_kind, source_line_id, document_id, percent, origin, created_by)
             VALUES ($1, $2, $3, $4, $5, $6, $7, $8, 'derived', $9)
             RETURNING id",
        )
        .bind(company_id)
        .bind(activity_id)
        .bind(organization_id)
        .bind(job_id)
        .bind(&line.source_kind)
        .bind(line.source_line_id)
        .bind(document_id)
        .bind(share.to_string())
        .fetch_one(&mut *tx)
        .await?;
        ids.push(id);
        api_error::audit(
            &mut tx,
            "classification_allocated",
            account.id,
            company_id,
            ("result_allocation", id),
            "confirmed unambiguous classification; the posted entry was not changed",
        )
        .await?;
    }
    tx.commit().await?;
    Ok(ids)
}

async fn target_shares(
    pool: &PgPool,
    sql: &'static str,
    kind: &str,
    line_id: Uuid,
) -> Result<Vec<(Uuid, Decimal)>, ApiError> {
    let rows = sqlx::query_as::<_, (Uuid, String)>(sql)
        .bind(kind)
        .bind(line_id)
        .fetch_all(pool)
        .await?;
    Ok(rows
        .into_iter()
        .map(|(id, percent)| (id, dec(&percent)))
        .collect())
}

async fn header_activity(
    pool: &PgPool,
    kind: &str,
    line_id: Uuid,
) -> Result<Option<Uuid>, ApiError> {
    let sql = match kind {
        "invoice_line" => {
            "SELECT i.activity_id FROM sales_invoice_lines l JOIN sales_invoices i ON i.id = l.invoice_id WHERE l.id = $1"
        }
        "bill_line" => {
            "SELECT b.activity_id FROM supplier_bill_lines l JOIN supplier_bills b ON b.id = l.bill_id WHERE l.id = $1"
        }
        "expense_line" => {
            "SELECT x.activity_id FROM direct_expense_lines l JOIN direct_expenses x ON x.id = l.expense_id WHERE l.id = $1"
        }
        "customer_correction_line" => {
            "SELECT i.activity_id FROM customer_correction_lines l JOIN customer_corrections c ON c.id = l.correction_id LEFT JOIN sales_invoices i ON i.id = c.source_invoice_id WHERE l.id = $1"
        }
        "supplier_correction_line" => {
            "SELECT b.activity_id FROM supplier_correction_lines l JOIN supplier_corrections c ON c.id = l.correction_id LEFT JOIN supplier_bills b ON b.id = c.source_bill_id WHERE l.id = $1"
        }
        _ => return Ok(None),
    };
    Ok(sqlx::query_scalar(sql)
        .bind(line_id)
        .fetch_one(pool)
        .await?)
}

async fn header_customer(
    pool: &PgPool,
    kind: &str,
    line_id: Uuid,
) -> Result<Option<Uuid>, ApiError> {
    let sql = match kind {
        "invoice_line" => {
            "SELECT i.organization_id FROM sales_invoice_lines l JOIN sales_invoices i ON i.id = l.invoice_id WHERE l.id = $1"
        }
        "customer_correction_line" => {
            "SELECT c.organization_id FROM customer_correction_lines l JOIN customer_corrections c ON c.id = l.correction_id WHERE l.id = $1"
        }
        "bill_line" => {
            "SELECT b.customer_organization_id FROM supplier_bill_lines l JOIN supplier_bills b ON b.id = l.bill_id WHERE l.id = $1"
        }
        "expense_line" => {
            "SELECT x.customer_organization_id FROM direct_expense_lines l JOIN direct_expenses x ON x.id = l.expense_id WHERE l.id = $1"
        }
        "supplier_correction_line" => {
            "SELECT b.customer_organization_id FROM supplier_correction_lines l JOIN supplier_corrections c ON c.id = l.correction_id LEFT JOIN supplier_bills b ON b.id = c.source_bill_id WHERE l.id = $1"
        }
        _ => return Ok(None),
    };
    Ok(sqlx::query_scalar(sql)
        .bind(line_id)
        .fetch_one(pool)
        .await?)
}

async fn header_job(pool: &PgPool, kind: &str, line_id: Uuid) -> Result<Option<Uuid>, ApiError> {
    let sql = match kind {
        "invoice_line" => {
            "SELECT i.job_id FROM sales_invoice_lines l JOIN sales_invoices i ON i.id = l.invoice_id WHERE l.id = $1"
        }
        "bill_line" => {
            "SELECT b.job_id FROM supplier_bill_lines l JOIN supplier_bills b ON b.id = l.bill_id WHERE l.id = $1"
        }
        "expense_line" => {
            "SELECT x.job_id FROM direct_expense_lines l JOIN direct_expenses x ON x.id = l.expense_id WHERE l.id = $1"
        }
        "customer_correction_line" => {
            "SELECT i.job_id FROM customer_correction_lines l JOIN customer_corrections c ON c.id = l.correction_id LEFT JOIN sales_invoices i ON i.id = c.source_invoice_id WHERE l.id = $1"
        }
        "supplier_correction_line" => {
            "SELECT b.job_id FROM supplier_correction_lines l JOIN supplier_corrections c ON c.id = l.correction_id LEFT JOIN supplier_bills b ON b.id = c.source_bill_id WHERE l.id = $1"
        }
        _ => return Ok(None),
    };
    Ok(sqlx::query_scalar(sql)
        .bind(line_id)
        .fetch_one(pool)
        .await?)
}

fn filled(shares: Vec<(Uuid, Decimal)>, header: Option<Uuid>) -> Vec<(Option<Uuid>, Decimal)> {
    if !shares.is_empty() {
        return shares
            .into_iter()
            .map(|(id, percent)| (Some(id), percent))
            .collect();
    }
    header
        .map(|id| vec![(Some(id), Decimal::ONE_HUNDRED)])
        .unwrap_or_default()
}

fn split_dimension(shares: &[(Option<Uuid>, Decimal)]) -> i32 {
    if shares.len() > 1 {
        return 1;
    }
    if shares.len() == 1 && shares[0].1 < Decimal::ONE_HUNDRED {
        return 1;
    }
    0
}

fn joint_product(
    activity: &[(Option<Uuid>, Decimal)],
    customer: &[(Option<Uuid>, Decimal)],
    job: &[(Option<Uuid>, Decimal)],
) -> Vec<(Option<Uuid>, Option<Uuid>, Option<Uuid>, Decimal)> {
    let activity = if activity.is_empty() {
        vec![(None, Decimal::ONE_HUNDRED)]
    } else {
        activity.to_vec()
    };
    let customer = if customer.is_empty() {
        vec![(None, Decimal::ONE_HUNDRED)]
    } else {
        customer.to_vec()
    };
    let job = if job.is_empty() {
        vec![(None, Decimal::ONE_HUNDRED)]
    } else {
        job.to_vec()
    };
    let mut rows = Vec::new();
    for (activity_id, activity_percent) in &activity {
        for (customer_id, customer_percent) in &customer {
            for (job_id, job_percent) in &job {
                if activity_id.is_none() && customer_id.is_none() && job_id.is_none() {
                    continue;
                }
                let share =
                    (*activity_percent * *customer_percent * *job_percent) / Decimal::from(10_000);
                if share > Decimal::ZERO {
                    rows.push((*activity_id, *customer_id, *job_id, share));
                }
            }
        }
    }
    rows
}

fn percent(value: &str) -> Result<String, ApiError> {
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

async fn source_line(
    pool: &PgPool,
    company_id: Uuid,
    kind: &str,
    line_id: Uuid,
) -> Result<(Uuid, Option<Uuid>, bool), ApiError> {
    let sql = match kind {
        "invoice_line" => {
            "SELECT i.id, i.vertical_id, i.state = 'issued' FROM sales_invoice_lines l JOIN sales_invoices i ON i.id = l.invoice_id WHERE l.id = $1 AND i.company_id = $2"
        }
        "bill_line" => {
            "SELECT b.id, b.vertical_id, b.state = 'posted' FROM supplier_bill_lines l JOIN supplier_bills b ON b.id = l.bill_id WHERE l.id = $1 AND b.company_id = $2"
        }
        "expense_line" => {
            "SELECT x.id, x.vertical_id, x.state = 'posted' FROM direct_expense_lines l JOIN direct_expenses x ON x.id = l.expense_id WHERE l.id = $1 AND x.company_id = $2"
        }
        "customer_correction_line" => {
            "SELECT c.id, c.vertical_id, c.state = 'posted' FROM customer_correction_lines l JOIN customer_corrections c ON c.id = l.correction_id WHERE l.id = $1 AND c.company_id = $2"
        }
        "supplier_correction_line" => {
            "SELECT c.id, c.vertical_id, c.state = 'posted' FROM supplier_correction_lines l JOIN supplier_corrections c ON c.id = l.correction_id WHERE l.id = $1 AND c.company_id = $2"
        }
        "journal_line" => {
            "SELECT j.id, j.vertical_id, j.state = 'posted' AND j.source_kind IS NULL AND a.account_type IN ('income', 'expense') FROM journal_lines l JOIN journals j ON j.id = l.journal_id JOIN accounting_accounts a ON a.id = l.account_id WHERE l.id = $1 AND j.company_id = $2"
        }
        _ => {
            return Err(ApiError::validation(
                "source_kind",
                "Choose a document line that can be classified.",
            ));
        }
    };
    sqlx::query_as::<_, (Uuid, Option<Uuid>, bool)>(sql)
        .bind(line_id)
        .bind(company_id)
        .fetch_optional(pool)
        .await?
        .ok_or(ApiError::NotFound)
}

async fn lock_document(
    tx: &mut Transaction<'_, Postgres>,
    kind: &str,
    document_id: Uuid,
) -> Result<(), ApiError> {
    let table = match kind {
        "invoice_line" => "sales_invoices",
        "bill_line" => "supplier_bills",
        "expense_line" => "direct_expenses",
        "customer_correction_line" => "customer_corrections",
        "supplier_correction_line" => "supplier_corrections",
        "journal_line" => "journals",
        _ => return Err(ApiError::InvalidRequest),
    };
    sqlx::query(sqlx::AssertSqlSafe(format!(
        "SELECT 1 FROM {table} WHERE id = $1 FOR UPDATE"
    )))
    .bind(document_id)
    .fetch_optional(&mut **tx)
    .await?;
    Ok(())
}

pub(crate) struct ClassificationNote {
    pub severity: &'static str,
    pub code: &'static str,
    pub message: String,
    pub remedy: String,
    pub field: &'static str,
}

pub(crate) struct ImportTargets {
    pub activity_id: Option<Uuid>,
    pub customer_organization_id: Option<Uuid>,
    pub job_id: Option<Uuid>,
}

pub(crate) struct ClassificationFailure {
    pub code: &'static str,
    pub message: String,
}

pub(crate) async fn review_import(
    pool: &PgPool,
    company_id: Uuid,
    import_type: &str,
    party_name: &str,
    fields: &Map<String, Value>,
    lines: &[Value],
) -> Result<Vec<ClassificationNote>, sqlx::Error> {
    let mut notes = Vec::new();
    let activity = chosen_label(text_of(fields, "activity"), line_labels(lines, "activity"));
    let project = chosen_label(text_of(fields, "project"), line_labels(lines, "project"));
    let customer = chosen_label(
        text_of(fields, "customer_attribution"),
        line_labels(lines, "customer_attribution"),
    );
    if activity.1 {
        notes.push(note("review", "activity_lines", "Lines name more than one activity. They stay on one bill and each line keeps its activity. The total is counted once.", "Business Results shows each amount after the bill is posted. This import does not post a journal.", "activity"));
    } else if let Some(label) = activity.0.as_deref() {
        notes.extend(lookup_note(pool, company_id, "activity", label).await?);
    }
    if project.1 {
        notes.push(note(
            "review",
            "project_lines",
            "Lines name more than one project. A job was not created and the lines were not split.",
            "Allocate the lines to jobs after posting.",
            "project",
        ));
    } else if let Some(label) = project.0.as_deref() {
        notes.extend(lookup_note(pool, company_id, "project", label).await?);
    }
    if import_type == "customer_invoices" {
        if let Some(label) = customer.0.as_deref() {
            if !party_name.trim().is_empty() && !same_label(label, party_name) {
                notes.push(note(
                    "error",
                    "customer_attribution",
                    "An invoice's customer attribution is the invoice customer.",
                    "Leave customer attribution empty, or use the same customer.",
                    "customer_attribution",
                ));
            }
        }
    } else if customer.1 {
        notes.push(note(
            "review",
            "customer_lines",
            "Lines name more than one customer. They were not attributed automatically.",
            "Attribute the lines after posting. The supplier remains the payee.",
            "customer_attribution",
        ));
    } else if let Some(label) = customer.0.as_deref() {
        notes.extend(lookup_note(pool, company_id, "customer", label).await?);
    }
    Ok(notes)
}

pub(crate) async fn import_targets(
    pool: &PgPool,
    company_id: Uuid,
    import_type: &str,
    party_name: &str,
    fields: &Map<String, Value>,
    lines: &[Value],
) -> Result<ImportTargets, ClassificationFailure> {
    let activity = chosen_label(text_of(fields, "activity"), line_labels(lines, "activity"));
    let project = chosen_label(text_of(fields, "project"), line_labels(lines, "project"));
    let customer = chosen_label(
        text_of(fields, "customer_attribution"),
        line_labels(lines, "customer_attribution"),
    );
    let activity_id = match (activity.1, activity.0.as_deref()) {
        (true, _) | (_, None) => None,
        (_, Some(label)) => Some(find_activity(pool, company_id, label).await?),
    };
    let job_id = match (project.1, project.0.as_deref()) {
        (true, _) | (_, None) => None,
        (_, Some(label)) => Some(find_job(pool, company_id, label).await?),
    };
    let customer_organization_id = if import_type == "customer_invoices" {
        None
    } else {
        match (customer.1, customer.0.as_deref()) {
            (true, _) | (_, None) => None,
            (_, Some(label)) => {
                if !party_name.trim().is_empty()
                    && same_label(label, party_name)
                    && import_type != "supplier_bills"
                    && import_type != "expenses"
                {
                    None
                } else {
                    Some(find_customer(pool, company_id, label).await?)
                }
            }
        }
    };
    let _ = party_name;
    Ok(ImportTargets {
        activity_id,
        customer_organization_id,
        job_id,
    })
}

pub(crate) async fn apply_import_targets(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    kind: &str,
    document_id: Uuid,
    targets: &ImportTargets,
) -> Result<(), ClassificationFailure> {
    if targets.activity_id.is_none()
        && targets.job_id.is_none()
        && targets.customer_organization_id.is_none()
    {
        return Ok(());
    }
    let mut tx = pool
        .begin()
        .await
        .map_err(|_| failure("database", "The classification could not be saved."))?;
    let updated = match kind {
        "sales_invoice" => sqlx::query(
            "UPDATE sales_invoices
             SET activity_id = COALESCE($3, activity_id), job_id = COALESCE($4, job_id)
             WHERE id = $1 AND company_id = $2 AND state = 'draft'",
        )
        .bind(document_id)
        .bind(company_id)
        .bind(targets.activity_id)
        .bind(targets.job_id)
        .execute(&mut *tx)
        .await
        .map_err(|_| {
            failure(
                "classification",
                "The invoice classification could not be saved.",
            )
        })?
        .rows_affected(),
        "supplier_bill" => sqlx::query(
            "UPDATE supplier_bills
             SET activity_id = COALESCE($3, activity_id),
                 job_id = COALESCE($4, job_id),
                 customer_organization_id = COALESCE($5, customer_organization_id)
             WHERE id = $1 AND company_id = $2 AND state = 'draft'",
        )
        .bind(document_id)
        .bind(company_id)
        .bind(targets.activity_id)
        .bind(targets.job_id)
        .bind(targets.customer_organization_id)
        .execute(&mut *tx)
        .await
        .map_err(|_| {
            failure(
                "classification",
                "The bill classification could not be saved.",
            )
        })?
        .rows_affected(),
        "direct_expense" => sqlx::query(
            "UPDATE direct_expenses
             SET activity_id = COALESCE($3, activity_id),
                 job_id = COALESCE($4, job_id),
                 customer_organization_id = COALESCE($5, customer_organization_id)
             WHERE id = $1 AND company_id = $2 AND state = 'draft'",
        )
        .bind(document_id)
        .bind(company_id)
        .bind(targets.activity_id)
        .bind(targets.job_id)
        .bind(targets.customer_organization_id)
        .execute(&mut *tx)
        .await
        .map_err(|_| {
            failure(
                "classification",
                "The expense classification could not be saved.",
            )
        })?
        .rows_affected(),
        _ => 0,
    };
    if updated == 0
        && (targets.activity_id.is_some()
            || targets.job_id.is_some()
            || targets.customer_organization_id.is_some())
    {
        return Err(failure(
            "classification_locked",
            "A posted document keeps its classification. Allocate its lines instead.",
        ));
    }
    if updated > 0 {
        api_error::audit(
            &mut tx,
            "business_classification_set",
            actor,
            company_id,
            (kind, document_id),
            "import classification saved on the draft; no journal was posted",
        )
        .await
        .map_err(|_| {
            failure(
                "classification",
                "The classification could not be recorded.",
            )
        })?;
    }
    tx.commit()
        .await
        .map_err(|_| failure("database", "The classification could not be saved."))?;
    Ok(())
}

async fn lookup_note(
    pool: &PgPool,
    company_id: Uuid,
    kind: &str,
    label: &str,
) -> Result<Vec<ClassificationNote>, sqlx::Error> {
    let count = match kind {
        "activity" => count_activity(pool, company_id, label).await?,
        "project" => count_job(pool, company_id, label).await?,
        _ => count_customer(pool, company_id, label).await?,
    };
    let note = match (kind, count) {
        ("activity", 0) => Some(note(
            "error",
            "activity",
            &format!("No activity is named {label}. A party name does not choose an activity."),
            "Add the activity or correct the cell.",
            "activity",
        )),
        ("activity", n) if n > 1 => Some(note(
            "error",
            "activity",
            "More than one activity matches. Choose the activity.",
            "Use the activity code.",
            "activity",
        )),
        ("project", 0) => Some(note(
            "error",
            "project",
            &format!("No job is named {label}. A job was not created."),
            "Create the job first, or clear the project.",
            "project",
        )),
        ("project", n) if n > 1 => Some(note(
            "error",
            "project",
            "More than one job matches. Choose the job.",
            "Use the job code.",
            "project",
        )),
        ("customer", 0) => Some(note(
            "error",
            "customer_attribution",
            &format!("No active customer is named {label}. A party was not created."),
            "Choose the customer. The supplier stays the payee.",
            "customer_attribution",
        )),
        ("customer", n) if n > 1 => Some(note(
            "error",
            "customer_attribution",
            "More than one customer matches. Choose the customer.",
            "Nothing was merged.",
            "customer_attribution",
        )),
        _ => None,
    };
    Ok(note.into_iter().collect())
}

fn note(
    severity: &'static str,
    code: &'static str,
    message: &str,
    remedy: &str,
    field: &'static str,
) -> ClassificationNote {
    ClassificationNote {
        severity,
        code,
        message: message.to_owned(),
        remedy: remedy.to_owned(),
        field,
    }
}

fn failure(code: &'static str, message: &str) -> ClassificationFailure {
    ClassificationFailure {
        code,
        message: message.to_owned(),
    }
}

fn text_of(fields: &Map<String, Value>, key: &str) -> String {
    fields
        .get(key)
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim()
        .to_owned()
}

fn line_labels(lines: &[Value], key: &str) -> Vec<String> {
    lines
        .iter()
        .filter_map(|line| line.as_object())
        .map(|line| text_of(line, key))
        .filter(|value| !value.is_empty())
        .collect()
}

fn chosen_label(header: String, lines: Vec<String>) -> (Option<String>, bool) {
    let mut distinct = lines;
    distinct.sort();
    distinct.dedup_by(|left, right| same_label(left, right));
    if !header.trim().is_empty() {
        let conflict = distinct.iter().any(|line| !same_label(line, &header));
        return (Some(header), conflict);
    }
    match distinct.len() {
        0 => (None, false),
        1 => (distinct.pop(), false),
        _ => (None, true),
    }
}

fn same_label(left: &str, right: &str) -> bool {
    left.trim().eq_ignore_ascii_case(right.trim())
}

async fn count_activity(pool: &PgPool, company_id: Uuid, label: &str) -> Result<i64, sqlx::Error> {
    sqlx::query_scalar(
        "SELECT COUNT(*) FROM business_activities
         WHERE company_id = $1 AND archived_at IS NULL
           AND (lower(name) = lower($2) OR lower(code) = lower($2))",
    )
    .bind(company_id)
    .bind(label.trim())
    .fetch_one(pool)
    .await
}

async fn count_job(pool: &PgPool, company_id: Uuid, label: &str) -> Result<i64, sqlx::Error> {
    sqlx::query_scalar("SELECT COUNT(*) FROM business_job_matches($1, $2)")
        .bind(company_id)
        .bind(label.trim())
        .fetch_one(pool)
        .await
}

async fn count_customer(pool: &PgPool, company_id: Uuid, label: &str) -> Result<i64, sqlx::Error> {
    sqlx::query_scalar(
        "SELECT COUNT(*) FROM business_party_matches($1, $2) AS matches
         JOIN organizations ON organizations.id = matches.id
         WHERE organizations.is_customer AND organizations.active",
    )
    .bind(company_id)
    .bind(label.trim())
    .fetch_one(pool)
    .await
}

async fn find_activity(
    pool: &PgPool,
    company_id: Uuid,
    label: &str,
) -> Result<Uuid, ClassificationFailure> {
    let rows = sqlx::query_scalar::<_, Uuid>(
        "SELECT id FROM business_activities
         WHERE company_id = $1 AND archived_at IS NULL
           AND (lower(name) = lower($2) OR lower(code) = lower($2))",
    )
    .bind(company_id)
    .bind(label.trim())
    .fetch_all(pool)
    .await
    .map_err(|_| failure("activity", "The activity could not be read."))?;
    one(
        rows,
        "activity",
        "No activity has that name. A party name does not choose an activity.",
        "More than one activity matches.",
    )
}

async fn find_job(
    pool: &PgPool,
    company_id: Uuid,
    label: &str,
) -> Result<Uuid, ClassificationFailure> {
    let rows = sqlx::query_scalar::<_, Uuid>("SELECT id FROM business_job_matches($1, $2)")
        .bind(company_id)
        .bind(label.trim())
        .fetch_all(pool)
        .await
        .map_err(|_| failure("project", "The job could not be read."))?;
    one(
        rows,
        "project",
        "No job has that code or name. A job was not created.",
        "More than one job matches.",
    )
}

async fn find_customer(
    pool: &PgPool,
    company_id: Uuid,
    label: &str,
) -> Result<Uuid, ClassificationFailure> {
    let rows = sqlx::query_scalar::<_, Uuid>(
        "SELECT matches.id FROM business_party_matches($1, $2) AS matches
         JOIN organizations ON organizations.id = matches.id
         WHERE organizations.is_customer AND organizations.active",
    )
    .bind(company_id)
    .bind(label.trim())
    .fetch_all(pool)
    .await
    .map_err(|_| failure("customer_attribution", "The customer could not be read."))?;
    one(
        rows,
        "customer_attribution",
        "No active customer has that exact name. A party was not created.",
        "More than one customer matches. Nothing was merged.",
    )
}

fn one(
    rows: Vec<Uuid>,
    code: &'static str,
    missing: &str,
    ambiguous: &str,
) -> Result<Uuid, ClassificationFailure> {
    match rows.as_slice() {
        [id] => Ok(*id),
        [] => Err(failure(code, missing)),
        _ => Err(failure(code, ambiguous)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn margin_is_blank_when_revenue_is_zero() {
        assert_eq!(margin_text(Decimal::ZERO, Decimal::ZERO), "—");
        assert_eq!(margin_text(Decimal::from(50), Decimal::from(100)), "50.00");
    }
}
