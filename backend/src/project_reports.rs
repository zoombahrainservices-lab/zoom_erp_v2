//! Project reports: the internal financial report and the client statement.
//!
//! The internal report reads the Business Results lines for one project, so
//! income, operating cost, capital, cash, and outstanding balances follow the
//! same rules and accounting dates as that report. A preview, a detail page,
//! and a download differ only in how many rows they return.
//!
//! The client statement is a separate response holding only what the client
//! may see: this project's share of that client's invoices, credit notes, and
//! additional charges, and the receipts and refunds recorded against them
//! through their settlement links. A receipt that was never allocated to one
//! of those documents is not this project's. Nothing here writes.

use std::collections::BTreeMap;

use axum::extract::{Path, Query, State};
use axum::routing::get;
use axum::{Json, Router};
use rust_decimal::{Decimal, RoundingStrategy};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};
use sqlx::{AssertSqlSafe, Postgres, Transaction};
use uuid::Uuid;

use crate::access::{self, AccessError, ReportScope, RowFilter, Scope, View};
use crate::api_error::{ApiError, like_pattern, optional_date};
use crate::business_results::{self as results, Slice, dec, shown};
use crate::extract::CurrentAccount;
use crate::jobs::ATTRIBUTION;
use crate::money::format_bhd;
use crate::project_finance::{self, FigureScope};
use crate::session::Account;
use crate::state::ApiState;

const PREVIEW_ROWS: i64 = 25;
const PAGE_MAX: i64 = 500;
const SECTIONS: [&str; 5] = ["income", "expenses", "capital", "cash", "outstanding"];
const PROJECT_NOTE: &str = "Every amount is this project's share of a posted line. When a line is split, each share is rounded to three decimals and the rounding remainder stays at company level, outside every project.";

pub fn routes() -> Router<ApiState> {
    Router::new()
        .route(
            "/companies/{company_id}/jobs/reports/summary",
            get(portfolio),
        )
        .route(
            "/companies/{company_id}/jobs/{job_id}/reports/internal",
            get(internal_report),
        )
        .route(
            "/companies/{company_id}/jobs/{job_id}/reports/complete",
            get(complete_report),
        )
        .route(
            "/companies/{company_id}/jobs/{job_id}/reports/clients",
            get(project_clients),
        )
        .route(
            "/companies/{company_id}/jobs/{job_id}/reports/client-statement",
            get(client_statement),
        )
}

struct Project {
    code: String,
    name: String,
    vertical_id: Option<Uuid>,
    organization_id: Option<Uuid>,
}

async fn open_project(
    state: &ApiState,
    account: &Account,
    company_id: Uuid,
    job_id: Uuid,
) -> Result<(Scope, Project), ApiError> {
    let scope = access::scope(&state.pool, account.id, company_id, "read_ledger").await?;
    let (code, name, vertical_id, organization_id) =
        sqlx::query_as::<_, (String, String, Option<Uuid>, Option<Uuid>)>(
            "SELECT code, name, vertical_id, organization_id FROM jobs
             WHERE id = $1 AND company_id = $2",
        )
        .bind(job_id)
        .bind(company_id)
        .fetch_optional(&state.pool)
        .await?
        .ok_or(ApiError::NotFound)?;
    scope.require_visible(vertical_id)?;
    Ok((
        scope,
        Project {
            code,
            name,
            vertical_id,
            organization_id,
        },
    ))
}

/// Members with every vertical see the whole project. Others see the
/// project's own vertical unless they name another one they hold.
fn project_filter(
    scope: &Scope,
    vertical: Option<&str>,
    project: &Project,
) -> Result<(RowFilter, ReportScope), ApiError> {
    let view = match vertical.map(str::trim).filter(|text| !text.is_empty()) {
        Some(text) => View::parse(Some(text))?,
        None if scope.all_verticals => View::Company,
        None => match project.vertical_id {
            Some(id) => View::Vertical(id),
            None => return Err(AccessError::VerticalRequired.into()),
        },
    };
    Ok((scope.list_filter(view)?, scope.list_scope(view)))
}

/// A blank start date means the whole project up to the end date. A blank
/// end date means today in the business time zone.
struct Period {
    from: Option<String>,
    to: String,
}

impl Period {
    fn start(&self) -> &str {
        self.from.as_deref().unwrap_or("-infinity")
    }

    fn basis(&self) -> &'static str {
        if self.from.is_some() {
            "custom"
        } else {
            "full"
        }
    }

    fn label(&self) -> String {
        match &self.from {
            Some(from) => format!("{from} to {}", self.to),
            None => format!("Full project to {}", self.to),
        }
    }

    fn json(&self) -> Value {
        json!({
            "basis": self.basis(),
            "from": self.from,
            "to": self.to,
            "label": self.label(),
        })
    }
}

async fn period(
    state: &ApiState,
    from: Option<&str>,
    to: Option<&str>,
) -> Result<Period, ApiError> {
    let from = optional_date(from)?;
    let to =
        match optional_date(to)? {
            Some(date) => date,
            None => sqlx::query_scalar::<_, String>(
                "SELECT (now() AT TIME ZONE business_timezone)::date::text FROM reference_settings",
            )
            .fetch_one(&state.pool)
            .await?,
        };
    if from.as_deref().is_some_and(|start| start > to.as_str()) {
        return Err(ApiError::validation(
            "date_range",
            "The start date cannot be after the end date.",
        ));
    }
    Ok(Period { from, to })
}

async fn issuer_name(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
) -> Result<String, ApiError> {
    Ok(sqlx::query_scalar::<_, String>(
        "SELECT COALESCE(NULLIF(btrim(s.legal_name), ''), c.name)
         FROM companies c LEFT JOIN accounting_settings s ON s.company_id = c.id
         WHERE c.id = $1",
    )
    .bind(company_id)
    .fetch_one(&mut **tx)
    .await?)
}

async fn read_only(state: &ApiState) -> Result<Transaction<'static, Postgres>, ApiError> {
    let mut tx = state.pool.begin().await?;
    sqlx::query("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY")
        .execute(&mut *tx)
        .await?;
    Ok(tx)
}

// ---------------------------------------------------------------------------
// Internal Project Financial Report
// ---------------------------------------------------------------------------

#[derive(Deserialize)]
struct InternalQuery {
    from: Option<String>,
    to: Option<String>,
    vertical: Option<String>,
    section: Option<String>,
    limit: Option<i64>,
    offset: Option<i64>,
    #[serde(default)]
    export: bool,
}

/// The posted lines of the project in the period, with the party and the
/// expense category staff recognise. A line without a category shows its
/// ledger account. `$2` and `$3` are the dates.
const DETAIL: &str = r#"
, detail AS (
    SELECT s.side, s.accounting_date, s.document_kind, s.document_id,
           COALESCE(s.document_number, '') AS document_number, s.line_number, s.phase,
           CASE WHEN s.phase < 0 THEN 'Reversal: ' || s.description ELSE s.description END AS description,
           COALESCE(NULLIF(o.name, ''), NULLIF(x.payee_name, ''), '') AS party_name,
           CASE WHEN s.side = 'revenue' THEN ''
                ELSE COALESCE(ec.name, 'Uncategorised · ' || acct.name, 'Uncategorised')
           END AS category,
           s.posted_income, s.posted_cost, s.capital_amount
    FROM scaled s
    LEFT JOIN organizations o ON o.id = s.organization_id
    LEFT JOIN direct_expenses x ON s.document_kind = 'direct_expense' AND x.id = s.document_id
    LEFT JOIN supplier_bills b ON s.document_kind = 'supplier_bill' AND b.id = s.document_id
    LEFT JOIN supplier_corrections sc
           ON s.document_kind IN ('supplier_credit', 'supplier_charge') AND sc.id = s.document_id
    LEFT JOIN supplier_bills sb ON sb.id = sc.source_bill_id
    LEFT JOIN expense_categories ec ON ec.id = COALESCE(x.category_id, b.category_id, sb.category_id)
    LEFT JOIN accounting_accounts acct ON acct.id = CASE s.own_kind
        WHEN 'bill_line' THEN (SELECT l.account_id FROM supplier_bill_lines l WHERE l.id = s.own_id)
        WHEN 'expense_line' THEN (SELECT l.account_id FROM direct_expense_lines l WHERE l.id = s.own_id)
        WHEN 'supplier_correction_line' THEN (
            SELECT bl.account_id FROM supplier_correction_lines l
            JOIN supplier_bill_lines bl ON bl.id = l.source_line_id
            WHERE l.id = s.own_id)
        WHEN 'journal_line' THEN (SELECT l.account_id FROM journal_lines l WHERE l.id = s.own_id)
    END
    WHERE s.accounting_date BETWEEN $2::date AND $3::date
)
"#;

#[derive(sqlx::FromRow, Serialize)]
struct DetailRow {
    accounting_date: String,
    document_kind: String,
    document_number: String,
    description: String,
    party_name: String,
    category: String,
    amount: String,
    #[serde(skip)]
    total_rows: i64,
}

#[derive(sqlx::FromRow, Serialize)]
struct CategoryRow {
    category: String,
    amount: String,
    lines: i64,
}

fn detail_filter(section: &str) -> (&'static str, &'static str) {
    match section {
        "income" => ("posted_income", "side = 'revenue' AND posted_income <> 0"),
        "expenses" => ("posted_cost", "side = 'cost' AND posted_cost <> 0"),
        _ => ("capital_amount", "capital_amount <> 0"),
    }
}

async fn load_detail(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    from: &str,
    to: &str,
    slice: &Slice,
    section: &str,
) -> Result<(Vec<DetailRow>, i64), ApiError> {
    let (amount, filter) = detail_filter(section);
    let sql = results::report_sql(
        DETAIL,
        &format!(
            "SELECT accounting_date::text AS accounting_date, document_kind, document_number,
                    description, party_name, category, {amount}::text AS amount,
                    COUNT(*) OVER () AS total_rows
             FROM detail
             WHERE {filter}
             ORDER BY accounting_date, document_number, line_number, phase DESC, description
             LIMIT $11 OFFSET $12"
        ),
    );
    let mut rows = results::bind_as::<DetailRow>(
        sqlx::query_as(AssertSqlSafe(sql)),
        company_id,
        from,
        to,
        slice,
    )
    .fetch_all(&mut **tx)
    .await?;
    let total = match rows.first() {
        Some(row) => row.total_rows,
        None if slice.offset == 0 => 0,
        None => {
            let count = results::report_sql(
                DETAIL,
                &format!("SELECT COUNT(*) FROM detail WHERE {filter}"),
            );
            results::bind_as::<(i64,)>(
                sqlx::query_as(AssertSqlSafe(count)),
                company_id,
                from,
                to,
                slice,
            )
            .fetch_one(&mut **tx)
            .await?
            .0
        }
    };
    for row in &mut rows {
        row.amount = shown(&row.amount);
    }
    Ok((rows, total))
}

async fn load_categories(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    from: &str,
    to: &str,
    slice: &Slice,
) -> Result<Vec<CategoryRow>, ApiError> {
    let sql = results::report_sql(
        DETAIL,
        "SELECT category, round(SUM(posted_cost), 3)::text AS amount, COUNT(*) AS lines
         FROM detail
         WHERE side = 'cost' AND posted_cost <> 0
         GROUP BY category
         ORDER BY lower(category)",
    );
    let mut rows = results::bind_as::<CategoryRow>(
        sqlx::query_as(AssertSqlSafe(sql)),
        company_id,
        from,
        to,
        slice,
    )
    .fetch_all(&mut **tx)
    .await?;
    for row in &mut rows {
        row.amount = shown(&row.amount);
    }
    Ok(rows)
}

async fn load_section(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    from: &str,
    to: &str,
    slice: &Slice,
    section: &str,
) -> Result<Value, ApiError> {
    let (rows, total) = match section {
        "cash" => {
            let (rows, _, total) = results::load_cash(tx, company_id, from, to, slice).await?;
            (
                serde_json::to_value(results::trim_cash(rows)).unwrap_or_default(),
                total,
            )
        }
        "outstanding" => {
            let (rows, _, total) = results::load_open(tx, company_id, from, to, slice).await?;
            (
                serde_json::to_value(results::trim_open(rows)).unwrap_or_default(),
                total,
            )
        }
        _ => {
            let (rows, total) = load_detail(tx, company_id, from, to, slice, section).await?;
            (serde_json::to_value(rows).unwrap_or_default(), total)
        }
    };
    Ok(json!({"rows": rows, "total_rows": total}))
}

async fn internal_report(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, job_id)): Path<(Uuid, Uuid)>,
    Query(query): Query<InternalQuery>,
) -> Result<Json<Value>, ApiError> {
    let (scope, project) = open_project(&state, &account, company_id, job_id).await?;
    crate::jobs::require_costs(&scope)?;
    let (filter, scope_label) = project_filter(&scope, query.vertical.as_deref(), &project)?;
    let period = period(&state, query.from.as_deref(), query.to.as_deref()).await?;
    let section = match query.section.as_deref().map(str::trim) {
        None | Some("") => None,
        Some(name) if SECTIONS.contains(&name) => Some(name.to_owned()),
        Some(_) => {
            return Err(ApiError::validation(
                "report_section",
                "Choose income, expenses, capital, cash, or outstanding.",
            ));
        }
    };
    let (limit, offset) = if query.export {
        (None, 0)
    } else {
        let offset = query.offset.unwrap_or(0);
        let limit = query.limit.unwrap_or(PREVIEW_ROWS);
        if offset < 0 || !(1..=PAGE_MAX).contains(&limit) {
            return Err(ApiError::validation(
                "invalid_page",
                "Ask for between 1 and 500 rows, or download the full report.",
            ));
        }
        (Some(limit), offset)
    };
    let slice = Slice {
        activity: None,
        customer: None,
        job: Some(job_id),
        mode: String::new(),
        search: None,
        verticals: filter.ids.clone(),
        unassigned: filter.unassigned,
        limit,
        offset,
    };
    if let Some(section) = section {
        let from = period.start().to_owned();
        let to = period.to.clone();
        let mut tx = read_only(&state).await?;
        let page = load_section(&mut tx, company_id, &from, &to, &slice, &section).await?;
        tx.commit().await?;
        return Ok(Json(json!({
            "section": section,
            "period": period.json(),
            "rows": page["rows"],
            "total_rows": page["total_rows"],
            "limit": limit,
            "offset": offset,
        })));
    }
    assemble_financial(
        &state,
        company_id,
        job_id,
        &project,
        &filter,
        &scope_label,
        &period,
        &slice,
        limit,
        offset,
        query.export,
    )
    .await
}

async fn assemble_financial(
    state: &ApiState,
    company_id: Uuid,
    job_id: Uuid,
    project: &Project,
    filter: &RowFilter,
    scope_label: &ReportScope,
    period: &Period,
    slice: &Slice,
    limit: Option<i64>,
    offset: i64,
    export: bool,
) -> Result<Json<Value>, ApiError> {
    let from = period.start().to_owned();
    let to = period.to.clone();
    let mut tx = read_only(state).await?;
    let company_name = issuer_name(&mut tx, company_id).await?;
    let figures = project_finance::load_figures(
        &mut tx,
        company_id,
        &from,
        &to,
        &FigureScope {
            uniform_lines: true,
            line_verticals: filter.ids.clone(),
            line_unassigned: filter.unassigned,
            job_verticals: None,
            job_unassigned: true,
            job_id: Some(job_id),
            search: None,
            stage: None,
            responsible: None,
            limit: Some(1),
            offset: 0,
        },
    )
    .await?;
    let figure = figures.rows.into_iter().next().ok_or(ApiError::NotFound)?;
    let summary = project_finance::financial_summary(
        &figure.income,
        &figure.cost,
        &figure.capital,
        &figure.received,
        &figure.paid,
        &figure.receivables,
        &figure.payables,
        &figure.receivables_at_start,
        &figure.payables_at_start,
        period.from.as_deref(),
        &period.to,
        &figures.totals.opening_as_of,
    );
    let allocation_flag = figure.allocation_flag;
    let categories = load_categories(&mut tx, company_id, &from, &to, &slice).await?;
    let mut sections = Map::new();
    for name in ["income", "expenses", "capital"] {
        let page = load_section(&mut tx, company_id, &from, &to, &slice, name).await?;
        sections.insert(name.to_owned(), page);
    }
    let (cash_rows, _, cash_total) =
        results::load_cash(&mut tx, company_id, &from, &to, &slice).await?;
    let (open_rows, _, open_total) =
        results::load_open(&mut tx, company_id, &from, &to, &slice).await?;
    tx.commit().await?;
    let review = results::project_review(
        &state.pool,
        company_id,
        job_id,
        period.from.as_deref(),
        Some(&period.to),
    )
    .await?;
    let allocation_flag = allocation_flag || review_pending(&review);
    sections.insert(
        "cash".to_owned(),
        json!({"rows": results::trim_cash(cash_rows), "total_rows": cash_total}),
    );
    sections.insert(
        "outstanding".to_owned(),
        json!({"rows": results::trim_open(open_rows), "total_rows": open_total}),
    );
    Ok(Json(json!({
        "report": "internal_project_financial",
        "title": "Internal Project Financial Report",
        "company": {"id": company_id, "name": company_name},
        "project": {"id": job_id, "code": project.code, "name": project.name},
        "period": period.json(),
        "scope": scope_label,
        "basis": results::BASIS,
        "project_note": PROJECT_NOTE,
        "currency": "BHD",
        "summary": summary,
        "allocation_flag": allocation_flag,
        "review": review,
        "expense_categories": categories,
        "sections": sections,
        "paging": {"limit": limit, "offset": offset, "export": export},
    })))
}

fn review_pending(review: &Value) -> bool {
    review["legacy"]["lines"].as_i64().unwrap_or(0) > 0
        || review["joint_differs"]["lines"].as_i64().unwrap_or(0) > 0
}

fn report_stage(value: Option<&str>) -> Result<Option<String>, ApiError> {
    match value.map(str::trim) {
        None | Some("") | Some("all") => Ok(None),
        Some("active") | Some("completed") => Ok(Some(value.unwrap().trim().to_owned())),
        Some(stage) if crate::jobs::project_stage(stage) => Ok(Some(stage.to_owned())),
        Some(_) => Err(ApiError::validation(
            "job_stage",
            "Choose a stage from the list.",
        )),
    }
}

fn report_page(
    export: bool,
    limit: Option<i64>,
    offset: Option<i64>,
) -> Result<(Option<i64>, i64), ApiError> {
    let offset = offset.unwrap_or(0);
    if offset < 0 || (!export && !(1..=PAGE_MAX).contains(&limit.unwrap_or(PREVIEW_ROWS))) {
        return Err(ApiError::validation(
            "invalid_page",
            "Ask for between 1 and 500 rows, or download the full report.",
        ));
    }
    if export {
        Ok((None, 0))
    } else {
        Ok((Some(limit.unwrap_or(PREVIEW_ROWS)), offset))
    }
}

fn portfolio_scope(scope: &Scope) -> (FigureScope, ReportScope) {
    if scope.all_verticals {
        (
            FigureScope {
                uniform_lines: true,
                line_verticals: None,
                line_unassigned: true,
                job_verticals: None,
                job_unassigned: true,
                job_id: None,
                search: None,
                stage: None,
                responsible: None,
                limit: None,
                offset: 0,
            },
            scope.list_scope(View::Company),
        )
    } else {
        (
            FigureScope {
                uniform_lines: false,
                line_verticals: None,
                line_unassigned: false,
                job_verticals: Some(scope.verticals.clone()),
                job_unassigned: false,
                job_id: None,
                search: None,
                stage: None,
                responsible: None,
                limit: None,
                offset: 0,
            },
            ReportScope {
                kind: "assigned_verticals",
                vertical_id: None,
                complete: false,
                note: "Each project includes only the lines in that project's vertical. Projects outside your verticals are omitted.",
            },
        )
    }
}

#[derive(Deserialize)]
struct PortfolioQuery {
    from: Option<String>,
    to: Option<String>,
    search: Option<String>,
    stage: Option<String>,
    responsible: Option<String>,
    limit: Option<i64>,
    offset: Option<i64>,
    #[serde(default)]
    export: bool,
}

async fn portfolio(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<PortfolioQuery>,
) -> Result<Json<Value>, ApiError> {
    let scope = access::scope(&state.pool, account.id, company_id, "read_ledger").await?;
    crate::jobs::require_costs(&scope)?;
    let period = period(&state, query.from.as_deref(), query.to.as_deref()).await?;
    let stage = report_stage(query.stage.as_deref())?;
    let stage = match stage.as_deref() {
        Some("completed") => Some("done".to_owned()),
        other => other.map(str::to_owned),
    };
    let responsible = match query.responsible.as_deref().map(str::trim) {
        None | Some("") => None,
        Some("me") => Some(account.id),
        Some(text) => Some(Uuid::parse_str(text).map_err(|_| ApiError::InvalidRequest)?),
    };
    let (limit, offset) = report_page(query.export, query.limit, query.offset)?;
    let (mut figures, scope_label) = portfolio_scope(&scope);
    figures.search = like_pattern(query.search.as_deref());
    figures.stage = stage;
    figures.responsible = responsible;
    figures.limit = limit;
    figures.offset = offset;
    let mut tx = read_only(&state).await?;
    let company_name = issuer_name(&mut tx, company_id).await?;
    let page =
        project_finance::load_figures(&mut tx, company_id, period.start(), &period.to, &figures)
            .await?;
    tx.commit().await?;
    let projects: Vec<Value> = page
        .rows
        .iter()
        .map(|row| {
            project_finance::row_json(
                row,
                period.from.as_deref(),
                &period.to,
                &page.totals.opening_as_of,
            )
        })
        .collect();
    Ok(Json(json!({
        "report": "all_projects_summary",
        "title": "All Projects Summary",
        "company": {"id": company_id, "name": company_name},
        "period": period.json(),
        "scope": scope_label,
        "basis": results::BASIS,
        "project_note": PROJECT_NOTE,
        "currency": "BHD",
        "projects": projects,
        "totals": project_finance::totals_json(&page.totals, period.from.as_deref(), &period.to),
        "paging": {
            "limit": limit,
            "offset": offset,
            "total_rows": page.totals.project_count,
            "export": query.export,
        },
    })))
}

#[derive(Deserialize)]
struct CompleteQuery {
    from: Option<String>,
    to: Option<String>,
    vertical: Option<String>,
    section: Option<String>,
    limit: Option<i64>,
    offset: Option<i64>,
    #[serde(default)]
    export: bool,
}

async fn complete_report(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, job_id)): Path<(Uuid, Uuid)>,
    Query(query): Query<CompleteQuery>,
) -> Result<Json<Value>, ApiError> {
    let (scope, project) = open_project(&state, &account, company_id, job_id).await?;
    crate::jobs::require_costs(&scope)?;
    let (filter, scope_label) = project_filter(&scope, query.vertical.as_deref(), &project)?;
    let period = period(&state, query.from.as_deref(), query.to.as_deref()).await?;
    let (limit, offset) = report_page(query.export, query.limit, query.offset)?;
    if query.section.as_deref() == Some("documents") {
        let mut tx = read_only(&state).await?;
        let (rows, total) = load_documents(
            &mut tx,
            company_id,
            job_id,
            &filter,
            period.start(),
            &period.to,
            limit,
            offset,
        )
        .await?;
        tx.commit().await?;
        return Ok(Json(json!({
            "section": "documents",
            "rows": rows,
            "total_rows": total,
            "limit": limit,
            "offset": offset,
        })));
    }
    let slice = Slice {
        activity: None,
        customer: None,
        job: Some(job_id),
        mode: String::new(),
        search: None,
        verticals: filter.ids.clone(),
        unassigned: filter.unassigned,
        limit,
        offset,
    };
    let Json(mut body) = assemble_financial(
        &state,
        company_id,
        job_id,
        &project,
        &filter,
        &scope_label,
        &period,
        &slice,
        limit,
        offset,
        query.export,
    )
    .await?;
    let mut tx = read_only(&state).await?;
    let clients = clients_of(&mut tx, company_id, job_id, &filter).await?;
    let (documents, document_total) = load_documents(
        &mut tx,
        company_id,
        job_id,
        &filter,
        period.start(),
        &period.to,
        limit,
        0,
    )
    .await?;
    let history = load_status(&mut tx, company_id, job_id).await?;
    let profile = sqlx::query_as::<_, (String, Option<String>, Option<String>, String)>(
        "SELECT stage, start_date::text, end_date::text,
                (created_at AT TIME ZONE COALESCE(
                    (SELECT business_timezone FROM reference_settings LIMIT 1), 'UTC'))::date::text
         FROM jobs WHERE id = $1 AND company_id = $2",
    )
    .bind(job_id)
    .bind(company_id)
    .fetch_one(&mut *tx)
    .await?;
    tx.commit().await?;
    body["report"] = json!("complete_project");
    body["title"] = json!("Complete Project Report");
    body["profile"] = json!({
        "stage": profile.0,
        "status": project_finance::stage_label(&profile.0),
        "start_date": profile.1,
        "end_date": profile.2,
        "created_on": profile.3,
        "customer_name": clients.iter().map(|(_, name)| name.clone()).collect::<Vec<_>>().join(", "),
    });
    body["clients"] = json!(
        clients
            .iter()
            .map(|(id, name)| json!({"organization_id": id, "name": name}))
            .collect::<Vec<_>>()
    );
    body["documents"] = json!({"rows": documents, "total_rows": document_total});
    body["status_history"] = json!(history);
    body["milestones"] = json!([]);
    body["milestones_note"] = json!(
        "No separate milestone register is kept. Status changes recorded on the project are listed below when they exist."
    );
    Ok(Json(body))
}

#[derive(sqlx::FromRow, Serialize)]
struct LinkedDocument {
    document_kind: String,
    document_number: String,
    document_date: String,
    state: String,
    party_name: String,
    currency_code: String,
    foreign_total: Option<String>,
    #[serde(skip)]
    total_rows: i64,
}

#[derive(sqlx::FromRow, Serialize)]
struct StatusEvent {
    happened_on: String,
    event_type: String,
    detail: String,
}

async fn load_documents(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    job_id: Uuid,
    filter: &RowFilter,
    from: &str,
    to: &str,
    limit: Option<i64>,
    offset: i64,
) -> Result<(Vec<LinkedDocument>, i64), ApiError> {
    let sql = format!(
        "WITH {ATTRIBUTION},
         project_docs AS (
             SELECT DISTINCT a.document_kind, a.document_id
             FROM attributed a
             WHERE a.job_id = $2
               AND a.accounting_date <= $6::date
               AND ($3::uuid[] IS NULL OR a.vertical_id = ANY($3) OR ($4::boolean AND a.vertical_id IS NULL))
         ),
         lines AS (
             SELECT a.document_kind, a.document_id,
                    COALESCE(MAX(a.document_number), '') AS document_number,
                    MIN(a.accounting_date) FILTER (WHERE a.phase > 0) AS document_date,
                    bool_or(a.phase < 0) AS reversed,
                    MAX(a.organization_id::text)::uuid AS organization_id
             FROM attributed a
             WHERE a.job_id = $2
               AND a.accounting_date BETWEEN $5::date AND $6::date
               AND ($3::uuid[] IS NULL OR a.vertical_id = ANY($3) OR ($4::boolean AND a.vertical_id IS NULL))
             GROUP BY a.document_kind, a.document_id
         ),
         indexed AS (
             SELECT document_kind, document_id, document_number, document_date, reversed, organization_id
             FROM lines
             UNION
             SELECT 'customer_receipt', r.id, r.document_number, COALESCE(r.reversal_date, r.receipt_date),
                    r.state = 'reversed', r.organization_id
             FROM receipt_allocations a
             JOIN customer_receipts r ON r.id = a.receipt_id
             WHERE r.company_id = $1
               AND (
                    a.invoice_id IN (SELECT document_id FROM project_docs WHERE document_kind = 'sales_invoice')
                    OR a.correction_id IN (
                        SELECT document_id FROM project_docs
                        WHERE document_kind IN ('customer_credit', 'customer_charge')
                    )
               )
               AND (
                    a.allocation_date BETWEEN $5::date AND $6::date
                    OR (r.reversal_date IS NOT NULL AND r.reversal_date BETWEEN $5::date AND $6::date)
               )
               AND ($3::uuid[] IS NULL OR r.vertical_id = ANY($3) OR ($4::boolean AND r.vertical_id IS NULL))
             UNION
             SELECT 'supplier_payment', p.id, p.document_number, COALESCE(p.reversal_date, p.payment_date),
                    p.state = 'reversed', p.organization_id
             FROM supplier_payment_allocations a
             JOIN supplier_payments p ON p.id = a.payment_id
             WHERE p.company_id = $1
               AND (
                    a.bill_id IN (SELECT document_id FROM project_docs WHERE document_kind = 'supplier_bill')
                    OR a.expense_id IN (SELECT document_id FROM project_docs WHERE document_kind = 'direct_expense')
               )
               AND (
                    a.allocation_date BETWEEN $5::date AND $6::date
                    OR (p.reversal_date IS NOT NULL AND p.reversal_date BETWEEN $5::date AND $6::date)
               )
               AND ($3::uuid[] IS NULL OR p.vertical_id = ANY($3) OR ($4::boolean AND p.vertical_id IS NULL))
             UNION
             SELECT 'sales_quotation', q.id, COALESCE(q.document_number, ''), q.quotation_date, false, q.organization_id
             FROM sales_quotations q
             WHERE q.company_id = $1 AND q.job_id = $2
               AND q.quotation_date BETWEEN $5::date AND $6::date
               AND ($3::uuid[] IS NULL OR q.vertical_id = ANY($3) OR ($4::boolean AND q.vertical_id IS NULL))
         ),
         chosen AS (
             SELECT DISTINCT ON (document_kind, document_id)
                    document_kind, document_id, document_number,
                    COALESCE(document_date::text, '') AS document_date,
                    CASE WHEN reversed THEN 'reversed' ELSE 'posted' END AS state,
                    organization_id
             FROM indexed
             ORDER BY document_kind, document_id, document_date
         )
         SELECT c.document_kind, c.document_number, c.document_date, c.state,
                COALESCE(o.name, '') AS party_name,
                COALESCE(dc.currency_code, 'BHD') AS currency_code,
                dc.foreign_total::text AS foreign_total,
                COUNT(*) OVER () AS total_rows
         FROM chosen c
         LEFT JOIN organizations o ON o.id = c.organization_id
         LEFT JOIN document_currencies dc
                ON dc.document_id = c.document_id
               AND dc.document_kind = CASE c.document_kind
                    WHEN 'customer_credit' THEN 'customer_correction'
                    WHEN 'customer_charge' THEN 'customer_correction'
                    WHEN 'supplier_credit' THEN 'supplier_correction'
                    WHEN 'supplier_charge' THEN 'supplier_correction'
                    ELSE c.document_kind
               END
         ORDER BY c.document_date, c.document_number, c.document_kind
         LIMIT $7 OFFSET $8"
    );
    let mut rows = sqlx::query_as::<_, LinkedDocument>(AssertSqlSafe(sql))
        .bind(company_id)
        .bind(job_id)
        .bind(filter.ids.clone())
        .bind(filter.unassigned)
        .bind(from)
        .bind(to)
        .bind(limit)
        .bind(offset)
        .fetch_all(&mut **tx)
        .await?;
    let total = rows.first().map(|row| row.total_rows).unwrap_or(0);
    for row in &mut rows {
        if row.currency_code == "BHD" {
            row.foreign_total = None;
        }
    }
    Ok((rows, total))
}

async fn load_status(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    job_id: Uuid,
) -> Result<Vec<StatusEvent>, ApiError> {
    Ok(sqlx::query_as(
        "SELECT (e.occurred_at AT TIME ZONE COALESCE(
                    (SELECT business_timezone FROM reference_settings LIMIT 1), 'UTC'))::date::text AS happened_on,
                e.event_type, COALESCE(e.detail, '') AS detail
         FROM security_audit_events e
         WHERE e.company_id = $1 AND e.document_kind = 'job' AND e.document_id = $2
           AND e.event_type IN ('job_created', 'job_updated')
         ORDER BY e.occurred_at, e.id",
    )
    .bind(company_id)
    .bind(job_id)
    .fetch_all(&mut **tx)
    .await?)
}

// ---------------------------------------------------------------------------
// Client Project Statement
// ---------------------------------------------------------------------------

/// This project's part of one client document, on one accounting date. A
/// reversed credit note or charge has a second part with the opposite sign.
#[derive(sqlx::FromRow)]
struct DocPart {
    document_kind: String,
    document_id: Uuid,
    organization_id: Option<Uuid>,
    phase: i32,
    accounting_date: String,
    document_number: String,
    project_amount: String,
    line_gross: String,
}

const STATEMENT_PARTS: &str = r#"
, project_docs AS (
    SELECT DISTINCT a.document_kind, a.document_id
    FROM attributed a
    WHERE a.job_id = $2 AND a.side = 'revenue'
      AND a.document_kind IN ('sales_invoice', 'customer_credit', 'customer_charge')
      AND ($3::uuid IS NULL OR a.organization_id = $3)
      AND ($4::uuid[] IS NULL OR a.vertical_id = ANY($4) OR ($5::boolean AND a.vertical_id IS NULL))
),
doc_gross AS (
    SELECT b.document_kind, b.document_id, SUM(b.gross) AS line_gross
    FROM base b
    JOIN project_docs d ON d.document_kind = b.document_kind AND d.document_id = b.document_id
    WHERE b.phase = 1
    GROUP BY b.document_kind, b.document_id
)
SELECT a.document_kind, a.document_id, a.organization_id, a.phase,
       a.accounting_date::text AS accounting_date, COALESCE(a.document_number, '') AS document_number,
       SUM(a.job_gross)::text AS project_amount, g.line_gross::text AS line_gross
FROM attributed a
JOIN doc_gross g ON g.document_kind = a.document_kind AND g.document_id = a.document_id
WHERE a.job_id = $2
GROUP BY a.document_kind, a.document_id, a.organization_id, a.phase, a.accounting_date,
         a.document_number, g.line_gross
ORDER BY a.accounting_date, a.document_number, a.phase DESC
"#;

#[derive(sqlx::FromRow)]
struct DocHeader {
    id: Uuid,
    description: String,
    total: String,
    source_number: String,
    currency_code: Option<String>,
    foreign_total: Option<String>,
}

#[derive(sqlx::FromRow)]
struct SettlementRow {
    target_id: Uuid,
    document_number: String,
    amount: String,
    applied_on: String,
    released_on: Option<String>,
    reversed_on: Option<String>,
    foreign_amount: Option<String>,
}

struct StatementDoc {
    kind: String,
    organization_id: Option<Uuid>,
    number: String,
    description: String,
    source_number: String,
    total: Decimal,
    line_gross: Decimal,
    project_gross: Decimal,
    currency: Option<(String, Decimal, u32)>,
    parts: Vec<(i32, String, Decimal)>,
}

impl StatementDoc {
    /// This project's share of the document. A credit note's line gross and
    /// project amount are both negative, so the ratio is positive.
    fn ratio(&self) -> Decimal {
        if self.line_gross.is_zero() {
            Decimal::ZERO
        } else {
            self.project_gross / self.line_gross
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum SettlementKind {
    Receipt,
    Refund,
}

struct Settlement {
    kind: SettlementKind,
    row: SettlementRow,
}

#[derive(Serialize, Clone)]
struct ReviewIssue {
    organization_id: Option<Uuid>,
    document_number: String,
    reason: &'static str,
}

struct StatementSource {
    docs: BTreeMap<Uuid, StatementDoc>,
    settlements: Vec<Settlement>,
    issues: Vec<ReviewIssue>,
}

async fn load_source(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    job_id: Uuid,
    client: Option<Uuid>,
    filter: &RowFilter,
) -> Result<StatementSource, ApiError> {
    let parts = sqlx::query_as::<_, DocPart>(AssertSqlSafe(format!(
        "WITH {ATTRIBUTION} {STATEMENT_PARTS}"
    )))
    .bind(company_id)
    .bind(job_id)
    .bind(client)
    .bind(filter.ids.clone())
    .bind(filter.unassigned)
    .fetch_all(&mut **tx)
    .await?;
    let mut docs: BTreeMap<Uuid, StatementDoc> = BTreeMap::new();
    for part in parts {
        let amount = dec(&part.project_amount);
        let doc = docs
            .entry(part.document_id)
            .or_insert_with(|| StatementDoc {
                kind: part.document_kind.clone(),
                organization_id: part.organization_id,
                number: part.document_number.clone(),
                description: String::new(),
                source_number: String::new(),
                total: Decimal::ZERO,
                line_gross: dec(&part.line_gross),
                project_gross: Decimal::ZERO,
                currency: None,
                parts: Vec::new(),
            });
        if part.phase > 0 {
            doc.project_gross += amount;
        }
        doc.parts.push((part.phase, part.accounting_date, amount));
    }
    let ids: Vec<Uuid> = docs.keys().copied().collect();
    let headers = sqlx::query_as::<_, DocHeader>(
        "SELECT i.id, i.description, i.total::text AS total, ''::text AS source_number,
                dc.currency_code, dc.foreign_total::text AS foreign_total
         FROM sales_invoices i
         LEFT JOIN document_currencies dc ON dc.document_kind = 'sales_invoice' AND dc.document_id = i.id
         WHERE i.company_id = $1 AND i.id = ANY($2)
         UNION ALL
         SELECT c.id, ''::text, c.total::text, COALESCE(si.document_number, ''),
                dc.currency_code, dc.foreign_total::text
         FROM customer_corrections c
         LEFT JOIN sales_invoices si ON si.id = c.source_invoice_id
         LEFT JOIN document_currencies dc
                ON dc.document_kind = 'customer_correction' AND dc.document_id = c.id
         WHERE c.company_id = $1 AND c.id = ANY($2)",
    )
    .bind(company_id)
    .bind(&ids)
    .fetch_all(&mut **tx)
    .await?;
    for header in headers {
        let Some(doc) = docs.get_mut(&header.id) else {
            continue;
        };
        doc.description = header.description.trim().to_owned();
        doc.source_number = header.source_number;
        let total = dec(&header.total);
        doc.total = if doc.kind == "customer_credit" {
            -total
        } else {
            total
        };
        if let (Some(code), Some(foreign)) = (header.currency_code, header.foreign_total)
            && code != "BHD"
        {
            let minor = crate::currencies::find(&code)
                .and_then(|entry| entry.minor_units)
                .unwrap_or(2);
            let foreign = dec(&foreign);
            let foreign = if doc.kind == "customer_credit" {
                -foreign
            } else {
                foreign
            };
            doc.currency = Some((code, foreign, u32::from(minor)));
        }
    }
    let mut settlements = Vec::new();
    for (kind, sql) in [
        (
            SettlementKind::Receipt,
            "SELECT COALESCE(a.invoice_id, a.correction_id) AS target_id, r.document_number,
                    a.amount::text AS amount, a.allocation_date::text AS applied_on,
                    a.release_date::text AS released_on, r.reversal_date::text AS reversed_on,
                    s.foreign_amount::text AS foreign_amount
             FROM receipt_allocations a
             JOIN customer_receipts r ON r.id = a.receipt_id
             LEFT JOIN settlement_slices s
                    ON s.allocation_kind = 'customer_receipt' AND s.allocation_id = a.id
             WHERE a.company_id = $1 AND (a.invoice_id = ANY($2) OR a.correction_id = ANY($2))
             ORDER BY a.allocation_date, a.created_at, a.id",
        ),
        (
            SettlementKind::Refund,
            "SELECT a.correction_id AS target_id, f.document_number, a.amount::text AS amount,
                    f.refund_date::text AS applied_on,
                    LEAST(a.release_date, f.reversal_date)::text AS released_on,
                    f.reversal_date::text AS reversed_on, NULL::text AS foreign_amount
             FROM customer_refund_applications a
             JOIN customer_refunds f ON f.id = a.refund_id
             WHERE a.company_id = $1 AND a.correction_id = ANY($2)
             ORDER BY f.refund_date, a.created_at, a.id",
        ),
    ] {
        let rows = sqlx::query_as::<_, SettlementRow>(sql)
            .bind(company_id)
            .bind(&ids)
            .fetch_all(&mut **tx)
            .await?;
        settlements.extend(rows.into_iter().map(|row| Settlement { kind, row }));
    }
    let mut issues = Vec::new();
    for doc in docs.values() {
        if doc.line_gross.is_zero() {
            issues.push(ReviewIssue {
                organization_id: doc.organization_id,
                document_number: doc.number.clone(),
                reason: "The document's lines total zero, so this project's share cannot be worked out.",
            });
        } else if doc.line_gross != doc.total {
            issues.push(ReviewIssue {
                organization_id: doc.organization_id,
                document_number: doc.number.clone(),
                reason: "The document total differs from the sum of its lines, so payments cannot be split by project reliably.",
            });
        }
    }
    let slice = Slice {
        activity: None,
        customer: None,
        job: Some(job_id),
        mode: String::new(),
        search: None,
        verticals: filter.ids.clone(),
        unassigned: filter.unassigned,
        limit: None,
        offset: 0,
    };
    let contested = results::report_sql(
        "",
        "SELECT DISTINCT COALESCE(document_number, '') AS document_number, organization_id
         FROM confirmed
         WHERE side = 'revenue' AND has_joint AND joint_percent <> job_percent
           AND document_kind IN ('sales_invoice', 'customer_credit', 'customer_charge')
           AND ($13::uuid IS NULL OR organization_id = $13)",
    );
    let contested = results::bind_as::<(String, Option<Uuid>)>(
        sqlx::query_as(AssertSqlSafe(contested)),
        company_id,
        "-infinity",
        "infinity",
        &slice,
    )
    .bind(client)
    .fetch_all(&mut **tx)
    .await?;
    for (document_number, organization_id) in contested {
        issues.push(ReviewIssue {
            organization_id,
            document_number,
            reason: "A combined allocation gives this project a different share of the document from its project split.",
        });
    }
    Ok(StatementSource {
        docs,
        settlements,
        issues,
    })
}

#[derive(Debug, Clone, PartialEq)]
struct Event {
    date: String,
    rank: u8,
    reference: String,
    description: String,
    /// Positive is a charge to the client, negative a credit or payment.
    amount: Decimal,
    original: Option<(String, Decimal, u32)>,
}

fn round3(value: Decimal) -> Decimal {
    value.round_dp_with_strategy(3, RoundingStrategy::MidpointAwayFromZero)
}

/// Shares of successive settlement movements on one document. Each share is
/// the change in the rounded running total, so a fully settled document
/// leaves no rounding remainder on the project.
fn settlement_shares(movements: &[Decimal], ratio: Decimal) -> Vec<Decimal> {
    let mut running = Decimal::ZERO;
    let mut counted = Decimal::ZERO;
    movements
        .iter()
        .map(|movement| {
            running += *movement;
            let next = round3(running * ratio);
            let share = next - counted;
            counted = next;
            share
        })
        .collect()
}

fn original_share(
    currency: &Option<(String, Decimal, u32)>,
    fraction: Decimal,
) -> Option<(String, Decimal, u32)> {
    currency.as_ref().map(|(code, foreign, minor)| {
        let amount = (foreign * fraction)
            .round_dp_with_strategy(*minor, RoundingStrategy::MidpointAwayFromZero);
        (code.clone(), amount, *minor)
    })
}

fn document_events(doc: &StatementDoc, project_code: &str) -> Vec<Event> {
    let share_note = if doc.ratio() != Decimal::ONE && !doc.ratio().is_zero() {
        format!(" ({project_code} share)")
    } else {
        String::new()
    };
    doc.parts
        .iter()
        .map(|(phase, date, amount)| {
            let reversed = *phase < 0;
            let (rank, description) = match (doc.kind.as_str(), reversed) {
                ("sales_invoice", _) => (
                    1,
                    if doc.description.is_empty() {
                        format!("Invoice{share_note}")
                    } else {
                        format!("Invoice: {}{share_note}", doc.description)
                    },
                ),
                ("customer_charge", false) => (
                    1,
                    format!("Additional charge on {}{share_note}", doc.source_number),
                ),
                ("customer_charge", true) => (
                    5,
                    format!("Additional charge cancelled on {}", doc.source_number),
                ),
                ("customer_credit", false) => (
                    2,
                    format!("Credit note against {}{share_note}", doc.source_number),
                ),
                _ => (
                    5,
                    format!("Credit note cancelled against {}", doc.source_number),
                ),
            };
            let fraction = if doc.line_gross.is_zero() {
                Decimal::ZERO
            } else {
                *amount / doc.line_gross
            };
            Event {
                date: date.clone(),
                rank,
                reference: doc.number.clone(),
                description,
                amount: *amount,
                original: original_share(&doc.currency, fraction),
            }
        })
        .collect()
}

fn settlement_events(source: &StatementSource) -> Vec<Event> {
    let mut by_target: BTreeMap<Uuid, Vec<&Settlement>> = BTreeMap::new();
    for item in &source.settlements {
        by_target.entry(item.row.target_id).or_default().push(item);
    }
    let mut events = Vec::new();
    for (target, items) in by_target {
        let Some(doc) = source.docs.get(&target) else {
            continue;
        };
        let ratio = doc.ratio();
        // (date, order, movement, item, released)
        let mut movements: Vec<(String, u8, Decimal, &Settlement, bool)> = Vec::new();
        for item in items {
            let amount = dec(&item.row.amount);
            movements.push((item.row.applied_on.clone(), 0, amount, item, false));
            if let Some(released) = &item.row.released_on {
                movements.push((released.clone(), 1, -amount, item, true));
            }
        }
        movements.sort_by(|left, right| (&left.0, left.1).cmp(&(&right.0, right.1)));
        let raw: Vec<Decimal> = movements.iter().map(|movement| movement.2).collect();
        let shares = settlement_shares(&raw, ratio);
        for ((date, _, movement, item, released), share) in movements.into_iter().zip(shares) {
            if share.is_zero() {
                continue;
            }
            let receipt = item.kind == SettlementKind::Receipt;
            let reversed = released && item.row.reversed_on.as_deref() == Some(date.as_str());
            let description = match (receipt, released, reversed) {
                (true, false, _) => format!("Payment received, applied to {}", doc.number),
                (true, true, true) => format!("Payment reversed, removed from {}", doc.number),
                (true, true, false) => format!("Payment allocation withdrawn from {}", doc.number),
                (false, false, _) => format!("Refund paid against credit note {}", doc.number),
                (false, true, _) => format!("Refund cancelled against credit note {}", doc.number),
            };
            let fraction = if movement.is_zero() {
                Decimal::ZERO
            } else {
                share / movement
            };
            let original = match (&doc.currency, &item.row.foreign_amount) {
                (Some((code, _, minor)), Some(foreign)) => {
                    let foreign = dec(foreign) * fraction;
                    let foreign = if receipt { foreign } else { -foreign };
                    let signed = if released { foreign } else { -foreign };
                    Some((
                        code.clone(),
                        signed
                            .round_dp_with_strategy(*minor, RoundingStrategy::MidpointAwayFromZero),
                        *minor,
                    ))
                }
                _ => None,
            };
            // A receipt lowers what the client owes; a refund of a credit raises it.
            let amount = if receipt { -share } else { share };
            events.push(Event {
                date,
                rank: if released {
                    5
                } else if receipt {
                    3
                } else {
                    4
                },
                reference: item.row.document_number.clone(),
                description,
                amount,
                original,
            });
        }
    }
    events
}

#[derive(Serialize, Debug)]
struct StatementLine {
    date: String,
    reference: String,
    description: String,
    charge: String,
    credit: String,
    balance: String,
    original_currency: Option<String>,
    original_amount: Option<String>,
}

#[derive(Serialize)]
struct StatementIssuer {
    legal_name: String,
}

#[derive(Serialize)]
struct StatementClient {
    name: String,
}

#[derive(Serialize)]
struct StatementProject {
    code: String,
    name: String,
}

#[derive(Serialize)]
struct StatementPeriod {
    basis: &'static str,
    from: Option<String>,
    to: String,
    label: String,
}

/// Everything a client statement shows, and nothing else. It never carries
/// suppliers, costs, profit, notes, other clients, or company balances.
#[derive(Serialize)]
struct ClientStatement {
    document: &'static str,
    title: &'static str,
    issuer: StatementIssuer,
    client: StatementClient,
    project: StatementProject,
    period: StatementPeriod,
    currency: &'static str,
    opening_balance: String,
    lines: Vec<StatementLine>,
    total_charges: String,
    total_credits: String,
    closing_balance: String,
    closing_status: &'static str,
    closing_label: &'static str,
    closing_amount: String,
    other_currencies: Vec<String>,
    footnotes: Vec<&'static str>,
}

struct Built {
    opening: Decimal,
    lines: Vec<StatementLine>,
    charges: Decimal,
    credits: Decimal,
    closing: Decimal,
    currencies: Vec<String>,
}

fn build_statement(mut events: Vec<Event>, from: Option<&str>, to: &str) -> Built {
    events.retain(|event| event.date.as_str() <= to);
    events.sort_by(|left, right| {
        (&left.date, left.rank, &left.reference).cmp(&(&right.date, right.rank, &right.reference))
    });
    let mut opening = Decimal::ZERO;
    let mut balance = Decimal::ZERO;
    let mut lines = Vec::new();
    let mut charges = Decimal::ZERO;
    let mut credits = Decimal::ZERO;
    let mut currencies = Vec::new();
    for event in events {
        if from.is_some_and(|start| event.date.as_str() < start) {
            opening += event.amount;
            balance = opening;
            continue;
        }
        balance += event.amount;
        if event.amount.is_sign_negative() {
            credits -= event.amount;
        } else {
            charges += event.amount;
        }
        if let Some((code, _, _)) = &event.original
            && !currencies.contains(code)
        {
            currencies.push(code.clone());
        }
        lines.push(StatementLine {
            date: event.date,
            reference: event.reference,
            description: event.description,
            charge: if event.amount.is_sign_negative() {
                String::new()
            } else {
                format_bhd(event.amount)
            },
            credit: if event.amount.is_sign_negative() {
                format_bhd(-event.amount)
            } else {
                String::new()
            },
            balance: format_bhd(balance),
            original_currency: event.original.as_ref().map(|(code, _, _)| code.clone()),
            original_amount: event.original.as_ref().map(|(_, amount, minor)| {
                let mut amount = amount.abs();
                amount.rescale(*minor);
                amount.to_string()
            }),
        });
    }
    Built {
        opening,
        lines,
        charges,
        credits,
        closing: balance,
        currencies,
    }
}

#[derive(Deserialize)]
struct ClientsQuery {
    vertical: Option<String>,
}

async fn clients_of(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    job_id: Uuid,
    filter: &RowFilter,
) -> Result<Vec<(Uuid, String)>, ApiError> {
    Ok(sqlx::query_as::<_, (Uuid, String)>(AssertSqlSafe(format!(
        "WITH {ATTRIBUTION}
         SELECT o.id, o.name FROM organizations o
         WHERE o.company_id = $1
           AND (
               o.id = (SELECT j.organization_id FROM jobs j WHERE j.id = $2 AND j.company_id = $1)
               OR o.id IN (
                   SELECT a.organization_id FROM attributed a
                   WHERE a.job_id = $2 AND a.side = 'revenue'
                     AND a.document_kind IN ('sales_invoice', 'customer_credit', 'customer_charge')
                     AND ($3::uuid[] IS NULL OR a.vertical_id = ANY($3)
                          OR ($4::boolean AND a.vertical_id IS NULL))
               )
           )
         ORDER BY lower(o.name), o.id"
    )))
    .bind(company_id)
    .bind(job_id)
    .bind(filter.ids.clone())
    .bind(filter.unassigned)
    .fetch_all(&mut **tx)
    .await?)
}

/// The clients a statement can be issued to for this project, with any
/// document that needs an accountant's review first. Staff only.
async fn project_clients(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, job_id)): Path<(Uuid, Uuid)>,
    Query(query): Query<ClientsQuery>,
) -> Result<Json<Value>, ApiError> {
    let (scope, project) = open_project(&state, &account, company_id, job_id).await?;
    let (filter, _) = project_filter(&scope, query.vertical.as_deref(), &project)?;
    let mut tx = read_only(&state).await?;
    let clients = clients_of(&mut tx, company_id, job_id, &filter).await?;
    let source = load_source(&mut tx, company_id, job_id, None, &filter).await?;
    tx.commit().await?;
    let rows: Vec<Value> = clients
        .iter()
        .map(|(id, name)| {
            let review: Vec<&ReviewIssue> = source
                .issues
                .iter()
                .filter(|issue| issue.organization_id == Some(*id))
                .collect();
            json!({
                "organization_id": id,
                "name": name,
                "project_customer": project.organization_id == Some(*id),
                "review": review,
            })
        })
        .collect();
    Ok(Json(json!({
        "clients": rows,
        "default_organization_id": if clients.len() == 1 { Some(clients[0].0) } else { None },
    })))
}

#[derive(Deserialize)]
struct StatementQuery {
    organization_id: Option<Uuid>,
    from: Option<String>,
    to: Option<String>,
    vertical: Option<String>,
}

async fn client_statement(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, job_id)): Path<(Uuid, Uuid)>,
    Query(query): Query<StatementQuery>,
) -> Result<Json<ClientStatement>, ApiError> {
    let (scope, project) = open_project(&state, &account, company_id, job_id).await?;
    let (filter, _) = project_filter(&scope, query.vertical.as_deref(), &project)?;
    let period = period(&state, query.from.as_deref(), query.to.as_deref()).await?;
    let mut tx = read_only(&state).await?;
    let clients = clients_of(&mut tx, company_id, job_id, &filter).await?;
    let client = match query.organization_id {
        Some(id) => clients
            .iter()
            .find(|(client_id, _)| *client_id == id)
            .cloned()
            .ok_or(ApiError::NotFound)?,
        None if clients.len() == 1 => clients[0].clone(),
        None if clients.is_empty() => {
            return Err(ApiError::validation(
                "client_missing",
                "This project has no client yet. Add the customer to the project or link an invoice first.",
            ));
        }
        None => {
            return Err(ApiError::validation(
                "client_required",
                "This project has more than one client. Choose the client for the statement.",
            ));
        }
    };
    let source = load_source(&mut tx, company_id, job_id, Some(client.0), &filter).await?;
    let issuer = issuer_name(&mut tx, company_id).await?;
    tx.commit().await?;
    if !source.issues.is_empty() {
        return Err(ApiError::conflict(
            "statement_needs_review",
            "This project's share of one or more of this client's documents cannot be established reliably. An accountant must review the project allocation before a statement is issued.",
        ));
    }
    let mut events = Vec::new();
    for doc in source.docs.values() {
        events.extend(document_events(doc, &project.code));
    }
    events.extend(settlement_events(&source));
    let built = build_statement(events, period.from.as_deref(), &period.to);
    let (closing_status, closing_label) =
        if built.closing.is_sign_negative() && !built.closing.is_zero() {
            ("credit_balance", "Credit balance in your favour")
        } else if built.closing.is_zero() {
            ("settled", "Nothing due")
        } else {
            ("amount_due", "Closing amount due")
        };
    let mut footnotes = vec![
        "Amounts are in Bahraini dinars (BHD) as posted, including VAT where it applies.",
        "This statement covers this project only. Other projects are not included.",
    ];
    if !built.currencies.is_empty() {
        footnotes.push("Where a document was issued in another currency, its original amount is shown for reference. The BHD amounts are the posted values and make up the balance.");
    }
    Ok(Json(ClientStatement {
        document: "client_project_statement",
        title: "Client Project Statement",
        issuer: StatementIssuer { legal_name: issuer },
        client: StatementClient { name: client.1 },
        project: StatementProject {
            code: project.code,
            name: project.name,
        },
        period: StatementPeriod {
            basis: period.basis(),
            label: period.label(),
            from: period.from,
            to: period.to,
        },
        currency: "BHD",
        opening_balance: format_bhd(built.opening),
        total_charges: format_bhd(built.charges),
        total_credits: format_bhd(built.credits),
        closing_balance: format_bhd(built.closing),
        closing_status,
        closing_label,
        closing_amount: format_bhd(built.closing.abs()),
        other_currencies: built.currencies,
        lines: built.lines,
        footnotes,
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::str::FromStr;

    fn d(value: &str) -> Decimal {
        Decimal::from_str(value).unwrap()
    }

    fn event(date: &str, rank: u8, reference: &str, amount: &str) -> Event {
        Event {
            date: date.to_owned(),
            rank,
            reference: reference.to_owned(),
            description: reference.to_owned(),
            amount: d(amount),
            original: None,
        }
    }

    #[test]
    fn settled_split_documents_leave_no_rounding_on_the_project() {
        // One third of a 100.000 invoice paid in three receipts of 33.333,
        // 33.333 and 33.334 adds back to the project's 33.333.
        let ratio = d("33.333") / d("100.000");
        let shares = settlement_shares(&[d("33.333"), d("33.333"), d("33.334")], ratio);
        assert_eq!(shares.iter().copied().sum::<Decimal>(), d("33.333"));
        // A receipt reversed later takes back exactly what it gave.
        let shares = settlement_shares(&[d("40.000"), d("-40.000")], d("0.5"));
        assert_eq!(shares, vec![d("20.000"), d("-20.000")]);
    }

    #[test]
    fn a_custom_period_carries_earlier_history_into_the_opening_balance() {
        let built = build_statement(
            vec![
                event("2026-02-10", 1, "INV-1", "1000.000"),
                event("2026-03-15", 3, "RCT-1", "-400.000"),
                event("2026-04-02", 3, "RCT-2", "-100.000"),
            ],
            Some("2026-03-01"),
            "2026-03-31",
        );
        assert_eq!(built.opening, d("1000.000"));
        assert_eq!(built.lines.len(), 1);
        assert_eq!(built.lines[0].credit, "400.000");
        assert_eq!(built.lines[0].balance, "600.000");
        assert_eq!(built.closing, d("600.000"));
        assert_eq!(built.credits, d("400.000"));
    }

    #[test]
    fn the_full_project_starts_at_zero_and_shows_an_overpayment() {
        let built = build_statement(
            vec![
                event("2026-01-05", 1, "INV-1", "300.000"),
                event("2026-01-20", 3, "RCT-1", "-300.000"),
                event("2026-01-25", 2, "CCN-1", "-50.000"),
            ],
            None,
            "2026-12-31",
        );
        assert_eq!(built.opening, Decimal::ZERO);
        assert_eq!(built.lines.len(), 3);
        assert_eq!(built.closing, d("-50.000"));
        assert_eq!(built.lines[2].balance, "-50.000");
    }
}
