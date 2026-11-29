//! One financial calculation for every project report.
//!
//! [`load_figures`] reads the same posted lines, shares, joint allocations,
//! asset split, and settlement proportions as Business Results, then groups
//! them by project. The All Projects Summary, the Complete Project Report,
//! and the Internal Project Financial Report all take their income, operating
//! expenses, profit, capital, cash, and outstanding balances from this query.
//! A line is counted once for each project that holds a share. Rounding
//! remainders are not pushed into any project, so a portfolio total is the
//! sum of its project rows. Posted cost is the cost in the journals. Budget
//! stays on its own figure and is not substituted when nothing has been posted.

use rust_decimal::Decimal;
use serde_json::{Value, json};
use sqlx::{AssertSqlSafe, Postgres, Transaction};
use uuid::Uuid;

use crate::api_error::ApiError;
use crate::business_results::{self as results, dec, shown};
use crate::jobs::ATTRIBUTION;

pub(crate) struct FigureScope {
    /// When true, every project uses the same line filter (`line_verticals`).
    /// When false, each project keeps only lines in its own vertical.
    pub uniform_lines: bool,
    pub line_verticals: Option<Vec<Uuid>>,
    pub line_unassigned: bool,
    /// `None` includes every project in the company. Otherwise only these
    /// verticals, plus unassigned projects when `job_unassigned` is set.
    pub job_verticals: Option<Vec<Uuid>>,
    pub job_unassigned: bool,
    pub job_id: Option<Uuid>,
    pub search: Option<String>,
    pub stage: Option<String>,
    pub responsible: Option<Uuid>,
    pub limit: Option<i64>,
    pub offset: i64,
}

pub(crate) struct ProjectRow {
    pub job_id: Uuid,
    pub code: String,
    pub name: String,
    pub stage: String,
    pub start_date: Option<String>,
    pub end_date: Option<String>,
    pub created_on: Option<String>,
    pub customer_name: String,
    pub budget_cost: Option<String>,
    pub income: String,
    pub cost: String,
    pub capital: String,
    pub received: String,
    pub paid: String,
    pub receivables: String,
    pub payables: String,
    pub receivables_at_start: String,
    pub payables_at_start: String,
    pub allocation_flag: bool,
}

pub(crate) struct FigureTotals {
    pub project_count: i64,
    pub income: String,
    pub cost: String,
    pub capital: String,
    pub received: String,
    pub paid: String,
    pub receivables: String,
    pub payables: String,
    pub opening_as_of: String,
}

pub(crate) struct FigurePage {
    pub rows: Vec<ProjectRow>,
    pub totals: FigureTotals,
}

#[derive(sqlx::FromRow)]
struct FigureSql {
    job_id: Option<Uuid>,
    code: Option<String>,
    name: Option<String>,
    stage: Option<String>,
    start_date: Option<String>,
    end_date: Option<String>,
    created_on: Option<String>,
    customer_name: Option<String>,
    budget_cost: Option<String>,
    income: Option<String>,
    cost: Option<String>,
    capital: Option<String>,
    received: Option<String>,
    paid: Option<String>,
    receivables: Option<String>,
    payables: Option<String>,
    receivables_at_start: Option<String>,
    payables_at_start: Option<String>,
    allocation_flag: Option<bool>,
    project_count: i64,
    total_income: String,
    total_cost: String,
    total_capital: String,
    total_received: String,
    total_paid: String,
    total_receivables: String,
    total_payables: String,
    opening_as_of: String,
}

/// Posted income, operating cost, and capital by project, plus each project's
/// share of settlements and open balances. `$2` and `$3` are the inclusive
/// dates. An empty page still returns the totals of every matching project.
pub(crate) async fn load_figures(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    from: &str,
    to: &str,
    scope: &FigureScope,
) -> Result<FigurePage, ApiError> {
    let sql = format!("WITH {ATTRIBUTION}, {FIGURES_TAIL}");
    let raw = sqlx::query_as::<_, FigureSql>(AssertSqlSafe(sql))
        .bind(company_id)
        .bind(from)
        .bind(to)
        .bind(scope.job_id)
        .bind(scope.uniform_lines)
        .bind(scope.line_verticals.clone())
        .bind(scope.line_unassigned)
        .bind(scope.job_verticals.clone())
        .bind(scope.job_unassigned)
        .bind(scope.search.as_deref())
        .bind(scope.stage.as_deref())
        .bind(scope.responsible)
        .bind(scope.limit)
        .bind(scope.offset)
        .fetch_all(&mut **tx)
        .await?;
    let Some(first) = raw.first() else {
        return Ok(FigurePage {
            rows: Vec::new(),
            totals: FigureTotals {
                project_count: 0,
                income: shown("0"),
                cost: shown("0"),
                capital: shown("0"),
                received: shown("0"),
                paid: shown("0"),
                receivables: shown("0"),
                payables: shown("0"),
                opening_as_of: String::new(),
            },
        });
    };
    let totals = FigureTotals {
        project_count: first.project_count,
        income: shown(&first.total_income),
        cost: shown(&first.total_cost),
        capital: shown(&first.total_capital),
        received: shown(&first.total_received),
        paid: shown(&first.total_paid),
        receivables: shown(&first.total_receivables),
        payables: shown(&first.total_payables),
        opening_as_of: first.opening_as_of.clone(),
    };
    let rows = raw
        .into_iter()
        .filter_map(|row| {
            Some(ProjectRow {
                job_id: row.job_id?,
                code: row.code?,
                name: row.name?,
                stage: row.stage?,
                start_date: row.start_date,
                end_date: row.end_date,
                created_on: row.created_on,
                customer_name: row.customer_name.unwrap_or_default(),
                budget_cost: row.budget_cost.clone(),
                income: shown(row.income.as_deref().unwrap_or("0")),
                cost: shown(row.cost.as_deref().unwrap_or("0")),
                capital: shown(row.capital.as_deref().unwrap_or("0")),
                received: shown(row.received.as_deref().unwrap_or("0")),
                paid: shown(row.paid.as_deref().unwrap_or("0")),
                receivables: shown(row.receivables.as_deref().unwrap_or("0")),
                payables: shown(row.payables.as_deref().unwrap_or("0")),
                receivables_at_start: shown(row.receivables_at_start.as_deref().unwrap_or("0")),
                payables_at_start: shown(row.payables_at_start.as_deref().unwrap_or("0")),
                allocation_flag: row.allocation_flag.unwrap_or(false),
            })
        })
        .collect();
    Ok(FigurePage { rows, totals })
}

pub(crate) fn stage_label(stage: &str) -> &'static str {
    crate::jobs::project_stage_label(stage)
}

/// The summary object shared by a project row and the two project reports.
pub(crate) fn financial_summary(
    income: &str,
    cost: &str,
    capital: &str,
    received: &str,
    paid: &str,
    receivables: &str,
    payables: &str,
    receivables_at_start: &str,
    payables_at_start: &str,
    from: Option<&str>,
    to: &str,
    opening_as_of: &str,
) -> Value {
    let income = dec(income);
    let cost = dec(cost);
    let received = dec(received);
    let paid = dec(paid);
    json!({
        "posted_income": format_money(income),
        "operating_expenses": format_money(cost),
        "operating_profit": format_money(income - cost),
        "margin": results::margin_text(income - cost, income),
        "capital_purchases": shown(capital),
        "cash_received": format_money(received),
        "cash_paid": format_money(paid),
        "net_cash": format_money(received - paid),
        "receivables_outstanding": shown(receivables),
        "payables_outstanding": shown(payables),
        "receivables_at_start": shown(receivables_at_start),
        "payables_at_start": shown(payables_at_start),
        "outstanding_as_of": to,
        "start_balances_as_of": from.map(|_| opening_as_of),
    })
}

pub(crate) fn totals_json(totals: &FigureTotals, from: Option<&str>, to: &str) -> Value {
    let mut summary = financial_summary(
        &totals.income,
        &totals.cost,
        &totals.capital,
        &totals.received,
        &totals.paid,
        &totals.receivables,
        &totals.payables,
        "0",
        "0",
        from,
        to,
        &totals.opening_as_of,
    );
    if let Some(object) = summary.as_object_mut() {
        object.insert("project_count".to_owned(), json!(totals.project_count));
    }
    summary
}

pub(crate) fn row_json(
    row: &ProjectRow,
    from: Option<&str>,
    to: &str,
    opening_as_of: &str,
) -> Value {
    let mut body = financial_summary(
        &row.income,
        &row.cost,
        &row.capital,
        &row.received,
        &row.paid,
        &row.receivables,
        &row.payables,
        &row.receivables_at_start,
        &row.payables_at_start,
        from,
        to,
        opening_as_of,
    );
    if let Some(object) = body.as_object_mut() {
        object.insert("id".to_owned(), json!(row.job_id));
        object.insert("code".to_owned(), json!(row.code));
        object.insert("name".to_owned(), json!(row.name));
        object.insert("stage".to_owned(), json!(row.stage));
        object.insert("status".to_owned(), json!(stage_label(&row.stage)));
        object.insert("start_date".to_owned(), json!(row.start_date));
        object.insert("end_date".to_owned(), json!(row.end_date));
        object.insert("created_on".to_owned(), json!(row.created_on));
        object.insert("customer_name".to_owned(), json!(row.customer_name));
        object.insert("budget_cost".to_owned(), json!(row.budget_cost));
        object.insert("allocation_flag".to_owned(), json!(row.allocation_flag));
    }
    body
}

fn format_money(value: Decimal) -> String {
    crate::money::format_bhd(value)
}

const FIGURES_TAIL: &str = r#"
asset_lines AS (
    SELECT 'bill_line'::text AS own_kind, l.id AS own_id
    FROM supplier_bill_lines l
    JOIN supplier_bills b ON b.id = l.bill_id
    WHERE b.company_id = $1 AND l.classification = 'asset'
    UNION ALL
    SELECT 'expense_line', l.id
    FROM direct_expense_lines l
    JOIN direct_expenses x ON x.id = l.expense_id
    WHERE x.company_id = $1 AND l.classification = 'asset'
    UNION ALL
    SELECT 'supplier_correction_line', l.id
    FROM supplier_correction_lines l
    JOIN supplier_corrections c ON c.id = l.correction_id
    WHERE c.company_id = $1 AND l.classification = 'asset'
),
joint_lines AS (
    SELECT j.source_kind AS own_kind, j.source_line_id AS own_id, j.job_id, j.percent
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
share_job AS (
    SELECT own_kind, own_id, job_id, SUM(percent) AS job_percent
    FROM shares
    WHERE job_id IS NOT NULL AND ($4::uuid IS NULL OR job_id = $4)
    GROUP BY own_kind, own_id, job_id
),
joint_job AS (
    SELECT own_kind, own_id, job_id, SUM(percent) AS joint_percent
    FROM joint_lines
    WHERE job_id IS NOT NULL AND ($4::uuid IS NULL OR job_id = $4)
    GROUP BY own_kind, own_id, job_id
),
line_has_joint AS (
    SELECT DISTINCT own_kind, own_id FROM joint_lines
),
targets AS (
    SELECT COALESCE(s.own_kind, j.own_kind) AS own_kind,
           COALESCE(s.own_id, j.own_id) AS own_id,
           COALESCE(s.job_id, j.job_id) AS job_id,
           COALESCE(s.job_percent, 0) AS job_percent,
           j.joint_percent
    FROM share_job s
    FULL OUTER JOIN joint_job j
      ON j.own_kind = s.own_kind AND j.own_id = s.own_id AND j.job_id = s.job_id
),
project_lines AS (
    SELECT b.*,
           t.job_id AS report_job_id,
           t.job_percent,
           (h.own_id IS NOT NULL) AS has_joint,
           COALESCE(t.joint_percent, 0) AS joint_percent,
           CASE
               WHEN h.own_id IS NOT NULL THEN COALESCE(t.joint_percent, 0)
               ELSE t.job_percent
           END AS confirmed_percent,
           (al.own_id IS NOT NULL) AS asset_line,
           (h.own_id IS NOT NULL AND COALESCE(t.joint_percent, 0) IS DISTINCT FROM t.job_percent) AS joint_differs
    FROM base b
    JOIN targets t ON t.own_kind = b.own_kind AND t.own_id = b.own_id
    JOIN jobs jb ON jb.id = t.job_id AND jb.company_id = $1
    LEFT JOIN line_has_joint h ON h.own_kind = b.own_kind AND h.own_id = b.own_id
    LEFT JOIN asset_lines al ON al.own_kind = b.own_kind AND al.own_id = b.own_id
    WHERE ($8::uuid[] IS NULL OR jb.vertical_id = ANY($8) OR ($9::boolean AND jb.vertical_id IS NULL))
      AND (
            ($5::boolean AND (
                $6::uuid[] IS NULL
                OR b.vertical_id = ANY($6)
                OR ($7::boolean AND b.vertical_id IS NULL)
            ))
            OR (
                NOT $5::boolean
                AND jb.vertical_id IS NOT NULL
                AND b.vertical_id = jb.vertical_id
            )
      )
),
project_scaled AS (
    SELECT p.*,
           round(p.revenue * p.confirmed_percent / 100, 3) AS posted_income,
           round((CASE WHEN p.asset_line THEN 0 ELSE p.cost END) * p.confirmed_percent / 100, 3) AS posted_cost,
           round(p.gross * p.confirmed_percent / 100, 3) AS posted_gross,
           round((CASE WHEN p.asset_line THEN p.cost ELSE 0 END) * p.confirmed_percent / 100, 3) AS capital_amount
    FROM project_lines p
    WHERE p.confirmed_percent <> 0
),
uniform_totals AS (
    SELECT document_kind, document_id, SUM(gross) AS line_gross
    FROM base
    WHERE phase = 1 AND document_kind <> 'journal'
      AND ($6::uuid[] IS NULL OR vertical_id = ANY($6) OR ($7::boolean AND vertical_id IS NULL))
    GROUP BY document_kind, document_id
),
vertical_totals AS (
    SELECT vertical_id, document_kind, document_id, SUM(gross) AS line_gross
    FROM base
    WHERE phase = 1 AND document_kind <> 'journal' AND vertical_id IS NOT NULL
    GROUP BY vertical_id, document_kind, document_id
),
job_doc AS (
    SELECT job_id, document_kind, document_id, line_gross, SUM(posted_gross) AS group_gross
    FROM (
        SELECT s.report_job_id AS job_id, s.document_kind, s.document_id, s.posted_gross,
               CASE WHEN $5::boolean THEN u.line_gross ELSE v.line_gross END AS line_gross
        FROM project_scaled s
        JOIN jobs jb ON jb.id = s.report_job_id AND jb.company_id = $1
        LEFT JOIN uniform_totals u
               ON $5::boolean
              AND u.document_kind = s.document_kind
              AND u.document_id = s.document_id
        LEFT JOIN vertical_totals v
               ON NOT $5::boolean
              AND v.vertical_id = jb.vertical_id
              AND v.document_kind = s.document_kind
              AND v.document_id = s.document_id
        WHERE s.phase = 1 AND s.document_kind <> 'journal'
    ) parts
    WHERE line_gross IS NOT NULL AND line_gross <> 0
    GROUP BY job_id, document_kind, document_id, line_gross
    HAVING SUM(posted_gross) <> 0
),
movements AS (
    SELECT d.job_id, 'received'::text AS direction, d.line_gross, d.group_gross,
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
    FROM job_doc d
    JOIN sales_invoices i ON d.document_kind = 'sales_invoice' AND i.id = d.document_id
    JOIN journals j ON j.id = i.journal_id
    UNION ALL
    SELECT d.job_id, 'paid', d.line_gross, d.group_gross,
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
    FROM job_doc d
    JOIN supplier_bills b ON d.document_kind = 'supplier_bill' AND b.id = d.document_id
    JOIN journals j ON j.id = b.journal_id
    UNION ALL
    SELECT d.job_id, 'paid', d.line_gross, d.group_gross,
           CASE WHEN j.accounting_date BETWEEN $2::date AND $3::date THEN x.total ELSE 0 END
    FROM job_doc d
    JOIN direct_expenses x ON d.document_kind = 'direct_expense' AND x.id = d.document_id
    JOIN journals j ON j.id = x.journal_id
    WHERE x.settlement = 'paid'
    UNION ALL
    SELECT d.job_id, 'paid', d.line_gross, d.group_gross,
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
    FROM job_doc d
    JOIN direct_expenses x ON d.document_kind = 'direct_expense' AND x.id = d.document_id
    JOIN journals j ON j.id = x.journal_id
    WHERE x.settlement = 'employee'
),
cash_by_job AS (
    SELECT job_id,
           COALESCE(round(SUM(round(movement * group_gross / NULLIF(line_gross, 0), 3))
               FILTER (WHERE direction = 'received'), 3), 0) AS received,
           COALESCE(round(SUM(round(movement * group_gross / NULLIF(line_gross, 0), 3))
               FILTER (WHERE direction = 'paid'), 3), 0) AS paid
    FROM movements
    GROUP BY job_id
),
opens AS (
    SELECT d.job_id, 'customer'::text AS side,
           CASE WHEN j.accounting_date <= $3::date
               THEN round(invoice_open_as_of(i.id, $3::date) * d.group_gross / NULLIF(d.line_gross, 0), 3)
               ELSE 0 END AS closing_amount,
           CASE WHEN j.accounting_date <= ($2::date - 1)
               THEN round(invoice_open_as_of(i.id, ($2::date - 1)) * d.group_gross / NULLIF(d.line_gross, 0), 3)
               ELSE 0 END AS opening_amount
    FROM job_doc d
    JOIN sales_invoices i ON d.document_kind = 'sales_invoice' AND i.id = d.document_id
    JOIN journals j ON j.id = i.journal_id
    UNION ALL
    SELECT d.job_id, 'supplier',
           CASE WHEN j.accounting_date <= $3::date
               THEN round(bill_open_as_of(b.id, $3::date) * d.group_gross / NULLIF(d.line_gross, 0), 3)
               ELSE 0 END,
           CASE WHEN j.accounting_date <= ($2::date - 1)
               THEN round(bill_open_as_of(b.id, ($2::date - 1)) * d.group_gross / NULLIF(d.line_gross, 0), 3)
               ELSE 0 END
    FROM job_doc d
    JOIN supplier_bills b ON d.document_kind = 'supplier_bill' AND b.id = d.document_id
    JOIN journals j ON j.id = b.journal_id
    UNION ALL
    SELECT d.job_id, 'supplier',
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
    FROM job_doc d
    JOIN direct_expenses x ON d.document_kind = 'direct_expense' AND x.id = d.document_id
    JOIN journals j ON j.id = x.journal_id
    WHERE x.settlement = 'employee'
),
open_by_job AS (
    SELECT job_id,
           COALESCE(round(SUM(closing_amount) FILTER (WHERE side = 'customer'), 3), 0) AS receivables,
           COALESCE(round(SUM(opening_amount) FILTER (WHERE side = 'customer'), 3), 0) AS receivables_at_start,
           COALESCE(round(SUM(closing_amount) FILTER (WHERE side = 'supplier'), 3), 0) AS payables,
           COALESCE(round(SUM(opening_amount) FILTER (WHERE side = 'supplier'), 3), 0) AS payables_at_start
    FROM opens
    GROUP BY job_id
),
amounts AS (
    SELECT report_job_id AS job_id,
           COALESCE(round(SUM(posted_income) FILTER (WHERE accounting_date BETWEEN $2::date AND $3::date), 3), 0) AS income,
           COALESCE(round(SUM(posted_cost) FILTER (WHERE accounting_date BETWEEN $2::date AND $3::date), 3), 0) AS cost,
           COALESCE(round(SUM(capital_amount) FILTER (WHERE accounting_date BETWEEN $2::date AND $3::date), 3), 0) AS capital
    FROM project_scaled
    GROUP BY report_job_id
),
flags AS (
    SELECT report_job_id AS job_id,
           COALESCE(bool_or(joint_differs) FILTER (WHERE accounting_date BETWEEN $2::date AND $3::date), false) AS allocation_flag
    FROM project_lines
    GROUP BY report_job_id
),
eligible AS (
    SELECT jb.id, jb.code, jb.name, jb.stage, jb.start_date, jb.end_date,
           (jb.created_at AT TIME ZONE COALESCE(
               (SELECT business_timezone FROM reference_settings LIMIT 1), 'UTC'))::date::text AS created_on,
           COALESCE(o.name, '') AS customer_name,
           jb.budget_cost
    FROM jobs jb
    LEFT JOIN organizations o ON o.id = jb.organization_id
    WHERE jb.company_id = $1
      AND ($4::uuid IS NULL OR jb.id = $4)
      AND ($8::uuid[] IS NULL OR jb.vertical_id = ANY($8) OR ($9::boolean AND jb.vertical_id IS NULL))
      AND ($10::text IS NULL OR jb.code ILIKE $10 OR jb.name ILIKE $10 OR o.name ILIKE $10)
      AND (
            $11::text IS NULL
            OR ($11 = 'active' AND jb.stage IN ('pending', 'planned', 'in_progress'))
            OR ($11 <> 'active' AND jb.stage = $11)
      )
      AND ($12::uuid IS NULL OR jb.responsible_user_id = $12)
),
measured AS (
    SELECT e.id, e.code, e.name, e.stage, e.start_date, e.end_date, e.created_on, e.customer_name,
           COALESCE(a.income, 0) AS income,
           COALESCE(a.cost, 0) AS cost,
           COALESCE(a.capital, 0) AS capital,
           COALESCE(c.received, 0) AS received,
           COALESCE(c.paid, 0) AS paid,
           COALESCE(o.receivables, 0) AS receivables,
           COALESCE(o.payables, 0) AS payables,
           COALESCE(o.receivables_at_start, 0) AS receivables_at_start,
           COALESCE(o.payables_at_start, 0) AS payables_at_start,
           COALESCE(f.allocation_flag, false) AS allocation_flag,
           e.budget_cost
    FROM eligible e
    LEFT JOIN amounts a ON a.job_id = e.id
    LEFT JOIN cash_by_job c ON c.job_id = e.id
    LEFT JOIN open_by_job o ON o.job_id = e.id
    LEFT JOIN flags f ON f.job_id = e.id
),
totals AS (
    SELECT COUNT(*)::bigint AS project_count,
           COALESCE(SUM(income), 0) AS total_income,
           COALESCE(SUM(cost), 0) AS total_cost,
           COALESCE(SUM(capital), 0) AS total_capital,
           COALESCE(SUM(received), 0) AS total_received,
           COALESCE(SUM(paid), 0) AS total_paid,
           COALESCE(SUM(receivables), 0) AS total_receivables,
           COALESCE(SUM(payables), 0) AS total_payables,
           ($2::date - 1)::text AS opening_as_of
    FROM measured
),
page AS (
    SELECT * FROM measured
    ORDER BY lower(code), id
    LIMIT $13 OFFSET $14
)
SELECT p.id AS job_id, p.code, p.name, p.stage,
       p.start_date::text AS start_date, p.end_date::text AS end_date, p.created_on, p.customer_name,
       CASE WHEN p.budget_cost IS NULL THEN NULL ELSE round(p.budget_cost, 3)::text END AS budget_cost,
       p.income::text AS income, p.cost::text AS cost, p.capital::text AS capital,
       p.received::text AS received, p.paid::text AS paid,
       p.receivables::text AS receivables, p.payables::text AS payables,
       p.receivables_at_start::text AS receivables_at_start,
       p.payables_at_start::text AS payables_at_start,
       p.allocation_flag,
       t.project_count,
       t.total_income::text AS total_income,
       t.total_cost::text AS total_cost,
       t.total_capital::text AS total_capital,
       t.total_received::text AS total_received,
       t.total_paid::text AS total_paid,
       t.total_receivables::text AS total_receivables,
       t.total_payables::text AS total_payables,
       t.opening_as_of
FROM totals t
LEFT JOIN page p ON true
"#;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_shared_summary_uses_profit_over_income_and_a_dash_at_zero() {
        let summary = financial_summary(
            "3000.000",
            "1000.000",
            "0",
            "0",
            "0",
            "0",
            "0",
            "0",
            "0",
            Some("2026-01-01"),
            "2026-03-31",
            "2025-12-31",
        );
        assert_eq!(summary["posted_income"], "3000.000");
        assert_eq!(summary["operating_expenses"], "1000.000");
        assert_eq!(summary["operating_profit"], "2000.000");
        assert_eq!(summary["margin"], "66.67");
        let empty = financial_summary(
            "0",
            "0",
            "0",
            "0",
            "0",
            "0",
            "0",
            "0",
            "0",
            None,
            "2026-03-31",
            "",
        );
        assert_eq!(empty["margin"], "—");
        assert_eq!(empty["operating_profit"], "0.000");
        assert!(empty["start_balances_as_of"].is_null());
    }

    #[test]
    fn every_project_status_has_the_shared_label() {
        assert_eq!(stage_label("pending"), "Pending");
        assert_eq!(stage_label("planned"), "Planned");
        assert_eq!(stage_label("in_progress"), "In progress");
        assert_eq!(stage_label("done"), "Completed");
        assert_eq!(stage_label("cancelled"), "Cancelled");
    }
}
