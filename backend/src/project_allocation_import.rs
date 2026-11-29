//! Import project allocations from a spreadsheet, a PDF, or rows that were
//! already extracted. Preview and find only read. Confirm writes shares
//! through the existing allocation service in `jobs`.

use std::collections::HashMap;
use std::str::FromStr;

use axum::Json;
use axum::Router;
use axum::extract::{DefaultBodyLimit, FromRequest, Multipart, Path, Query, Request, State};
use axum::http::{StatusCode, header};
use axum::response::IntoResponse;
use axum::routing::{get, post};
use rust_decimal::Decimal;
use serde::Deserialize;
use serde_json::{Value, json};
use sqlx::{PgPool, Postgres, Transaction};
use uuid::Uuid;

use crate::access::{self, RowFilter, Scope, View};
use crate::api_error::{ApiError, audit};
use crate::extract::CurrentAccount;
use crate::import_parse::{self, CellKind, ParseOptions, ParsedFile, Sheet};
use crate::jobs::{self, DocumentOwner, LockedJob};
use crate::session::Account;
use crate::state::ApiState;

const READY: &str = "ready_to_link";
const REVIEW: &str = "needs_review";
const LINKED: &str = "already_linked";
const NONE: &str = "no_match";

pub fn routes() -> Router<ApiState> {
    Router::new()
        .route(
            "/companies/{company_id}/jobs/{job_id}/allocation-import/preview",
            post(preview),
        )
        .route(
            "/companies/{company_id}/jobs/{job_id}/allocation-import/confirm",
            post(confirm),
        )
        .route(
            "/companies/{company_id}/jobs/{job_id}/allocation-import/existing",
            get(existing),
        )
        .layer(DefaultBodyLimit::max(21 * 1024 * 1024))
}

fn default_true() -> bool {
    true
}

#[derive(Deserialize)]
struct LocatorIn {
    #[serde(default)]
    sheet: Option<String>,
    #[serde(default)]
    row: Option<i64>,
    #[serde(default)]
    page: Option<i64>,
}

#[derive(Deserialize)]
struct PreviewBody {
    #[serde(default = "default_true")]
    exclude_drafts: bool,
    #[serde(default)]
    amount_role: Option<String>,
    #[serde(default)]
    rows: Vec<PreviewRow>,
}

#[derive(Deserialize)]
struct PreviewRow {
    #[serde(default)]
    client_row_id: String,
    #[serde(default)]
    locator: Option<LocatorIn>,
    #[serde(default)]
    document_kind: Option<String>,
    #[serde(default)]
    source_reference: String,
    #[serde(default)]
    source_number: String,
    #[serde(default)]
    source_date: String,
    #[serde(default)]
    source_currency: String,
    #[serde(default, alias = "document_total")]
    source_amount: String,
    #[serde(default, alias = "project_allocation_amount")]
    project_allocation: String,
    #[serde(default)]
    source_payee: String,
    #[serde(default)]
    source_customer: String,
    #[serde(default)]
    amount_role: Option<String>,
}

#[derive(Deserialize)]
struct ConfirmBody {
    #[serde(default = "default_true")]
    exclude_drafts: bool,
    links: Vec<ConfirmLink>,
}

#[derive(Deserialize)]
struct ConfirmLink {
    client_row_id: String,
    idempotency_key: String,
    document_kind: String,
    document_id: Uuid,
    mode: String,
    #[serde(default)]
    replace_existing: bool,
    #[serde(default)]
    lines: Vec<ConfirmLine>,
}

#[derive(Deserialize)]
struct ConfirmLine {
    source_kind: String,
    source_line_id: Uuid,
    percent: String,
}

#[derive(Deserialize)]
struct ExistingQuery {
    kind: String,
    #[serde(default)]
    q: String,
}

struct Locator {
    sheet: String,
    row: i64,
    page: Option<i64>,
}

struct InputRow {
    client_row_id: String,
    locator: Locator,
    document_kind: Option<String>,
    source_reference: String,
    source_number: String,
    source_date: Option<String>,
    date_text: String,
    date_problem: Option<&'static str>,
    source_currency: Option<String>,
    currency_problem: Option<&'static str>,
    document_total: Option<Decimal>,
    project_allocation: Option<Decimal>,
    amount_text: Option<String>,
    amount_problem: Option<&'static str>,
    amount_role: Option<String>,
    single_amount: bool,
    source_payee: String,
    source_customer: String,
}

struct LineAlloc {
    job_id: Uuid,
    job_code: String,
    percent: Decimal,
}

struct DocLine {
    source_kind: String,
    source_line_id: Uuid,
    line_number: i32,
    description: Option<String>,
    base_amount: Decimal,
    gross: Decimal,
    recoverable_vat: bool,
    allocations: Vec<LineAlloc>,
}

#[allow(dead_code)]
struct CatalogDoc {
    kind: String,
    id: Uuid,
    document_number: String,
    references: Vec<String>,
    date: String,
    state: String,
    vertical_id: Option<Uuid>,
    header_job: Option<Uuid>,
    header_job_code: Option<String>,
    customer_organization_id: Option<Uuid>,
    customer_name: String,
    payee_organization_id: Option<Uuid>,
    payee_name: String,
    document_total: Decimal,
    currency: String,
    match_total: Decimal,
    counts_in_profit: bool,
    lines: Vec<DocLine>,
}

#[allow(dead_code)]
struct OpenJob {
    id: Uuid,
    organization_id: Option<Uuid>,
    vertical_id: Option<Uuid>,
    code: String,
}

async fn preview(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, job_id)): Path<(Uuid, Uuid)>,
    request: Request,
) -> Result<Json<Value>, ApiError> {
    let scope = read_scope(&state, &account, company_id).await?;
    let content_type = request
        .headers()
        .get(header::CONTENT_TYPE)
        .and_then(|value| value.to_str().ok())
        .unwrap_or("")
        .to_owned();
    let (exclude_drafts, _default_role, rows) = if content_type.starts_with("multipart/") {
        read_multipart(request, &state).await?
    } else {
        let bytes = axum::body::to_bytes(request.into_body(), 21 * 1024 * 1024)
            .await
            .map_err(|_| ApiError::InvalidRequest)?;
        let body: PreviewBody =
            serde_json::from_slice(&bytes).map_err(|_| ApiError::InvalidRequest)?;
        let role = canonical_role(body.amount_role.as_deref().unwrap_or(""));
        let rows = body
            .rows
            .into_iter()
            .enumerate()
            .map(|(index, row)| input_from_json(row, index, role.as_deref()))
            .collect();
        (body.exclude_drafts, role, rows)
    };
    let job = open_job(&state.pool, &scope, company_id, job_id).await?;
    let filter = scope.list_filter(View::Company)?;
    let catalog = load_catalog(&state.pool, company_id, job.organization_id, &filter).await?;
    let links = rows
        .iter()
        .filter(|row| !row_ignored(row))
        .map(|row| match_row(row, &job, exclude_drafts, &catalog))
        .collect::<Vec<_>>();
    Ok(Json(json!({
        "job_id": job_id,
        "customer_organization_id": job.organization_id,
        "exclude_drafts": exclude_drafts,
        "writes": false,
        "links": links,
    })))
}

async fn existing(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, job_id)): Path<(Uuid, Uuid)>,
    Query(query): Query<ExistingQuery>,
) -> Result<Json<Value>, ApiError> {
    let scope = read_scope(&state, &account, company_id).await?;
    let kind = canonical_kind(&query.kind).ok_or(ApiError::InvalidRequest)?;
    if !matches!(
        kind.as_str(),
        "sales_invoice" | "supplier_bill" | "direct_expense"
    ) {
        return Err(ApiError::InvalidRequest);
    }
    let job = open_job(&state.pool, &scope, company_id, job_id).await?;
    let filter = scope.list_filter(View::Company)?;
    let catalog = load_catalog(&state.pool, company_id, job.organization_id, &filter).await?;
    let needle = query.q.trim().to_ascii_lowercase();
    let documents = catalog
        .iter()
        .filter(|doc| doc.kind == kind && posted_like(doc))
        .filter(|doc| find_customer_ok(doc, job.organization_id))
        .filter(|doc| needle.is_empty() || text_hit(doc, &needle))
        .map(|doc| candidate(doc, None))
        .collect::<Vec<_>>();
    Ok(Json(json!({
        "job_id": job_id,
        "documents": documents,
    })))
}

struct ConfirmError {
    response: axum::response::Response,
}

impl From<ApiError> for ConfirmError {
    fn from(error: ApiError) -> Self {
        Self {
            response: error.into_response(),
        }
    }
}

impl From<sqlx::Error> for ConfirmError {
    fn from(error: sqlx::Error) -> Self {
        ApiError::from(error).into()
    }
}

impl From<access::AccessError> for ConfirmError {
    fn from(error: access::AccessError) -> Self {
        ApiError::from(error).into()
    }
}

impl IntoResponse for ConfirmError {
    fn into_response(self) -> axum::response::Response {
        self.response
    }
}

async fn confirm(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, job_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<ConfirmBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<Value>, ConfirmError> {
    let scope = read_scope(&state, &account, company_id).await?;
    if !crate::password::allows(&scope.role, "write_journals") {
        return Err(ApiError::Denied {
            code: "forbidden",
            message: "Your role does not allow this action.",
        }
        .into());
    }
    let Json(body) = body.map_err(|_| ApiError::InvalidRequest)?;
    let filter = scope.list_filter(View::Company)?;
    let mut results = Vec::new();
    for link in &body.links {
        let mut tx = state.pool.begin().await?;
        match apply_link(
            &state,
            &mut tx,
            &scope,
            &filter,
            &account,
            company_id,
            job_id,
            body.exclude_drafts,
            link,
        )
        .await
        {
            Ok(result) => {
                tx.commit().await?;
                results.push(result);
            }
            Err(error) => {
                return Err(error);
            }
        }
    }
    Ok(Json(json!({ "results": results })))
}

async fn apply_link(
    state: &ApiState,
    tx: &mut Transaction<'_, Postgres>,
    scope: &Scope,
    filter: &RowFilter,
    account: &Account,
    company_id: Uuid,
    job_id: Uuid,
    exclude_drafts: bool,
    link: &ConfirmLink,
) -> Result<Value, ConfirmError> {
    let document = match link.document_kind.as_str() {
        "sales_invoice" => jobs::WHOLE_INVOICE,
        "supplier_bill" => jobs::WHOLE_BILL,
        "direct_expense" => jobs::WHOLE_EXPENSE,
        _ => return Err(ApiError::InvalidRequest.into()),
    };
    if !matches!(link.mode.as_str(), "lines" | "whole_document") {
        return Err(ApiError::InvalidRequest.into());
    }
    jobs::lock_source(tx, link.document_id).await?;
    let job = jobs::lock_job(tx, company_id, job_id).await?;
    scope.require_visible(job.vertical_id)?;
    jobs::require_open_job(&job)?;
    let (document_state, vertical, header_job, number) =
        lock_document(tx, company_id, &link.document_kind, link.document_id).await?;
    if !vertical_allowed(filter, vertical) {
        return Err(ApiError::NotFound.into());
    }
    scope.require_writable(&state.pool, vertical).await?;
    let owner = jobs::document_owner(tx, company_id, &link.document_kind, link.document_id).await?;
    jobs::check_project_owner(tx, company_id, &job, &owner, link.mode == "whole_document").await?;
    if exclude_drafts && document_state == "draft" {
        return Err(draft_rejected());
    }
    let posted = if link.document_kind == "sales_invoice" {
        "issued"
    } else {
        "posted"
    };
    if document_state != posted {
        return Err(draft_rejected());
    }
    if link.mode == "whole_document" {
        apply_whole(
            state, tx, scope, company_id, job_id, &job, account, link, document, header_job,
            &number,
        )
        .await
    } else {
        apply_lines(
            state, tx, scope, company_id, job_id, &job, account, link, header_job, &owner,
        )
        .await
    }
}

fn draft_rejected() -> ConfirmError {
    ApiError::conflict(
        "source_not_eligible",
        "Only a draft, an issued invoice, or a posted bill or expense can be linked to a project.",
    )
    .into()
}

async fn apply_whole(
    state: &ApiState,
    tx: &mut Transaction<'_, Postgres>,
    scope: &Scope,
    company_id: Uuid,
    job_id: Uuid,
    job: &LockedJob,
    account: &Account,
    link: &ConfirmLink,
    document: &jobs::WholeDocument,
    header_job: Option<Uuid>,
    number: &str,
) -> Result<Value, ConfirmError> {
    let lines = document_lines(tx, &link.document_kind, link.document_id).await?;
    if lines.is_empty() {
        return Err(ApiError::conflict(
            "source_not_eligible",
            "Only lines of posted documents, or income and expense lines of posted manual journals, can be allocated.",
        )
        .into());
    }
    let mut any_row = false;
    let mut all_this_hundred = true;
    for (line_id, source_kind) in &lines {
        let checked =
            jobs::checked_source(state, tx, scope, company_id, job, source_kind, *line_id).await?;
        if checked.document_id != link.document_id {
            return Err(ApiError::NotFound.into());
        }
        let active = active_on_line(tx, source_kind, *line_id).await?;
        if active.is_empty() {
            all_this_hundred = false;
        }
        for (alloc_job, percent) in &active {
            any_row = true;
            if *alloc_job != job_id || !same_percent(percent, "100") {
                return Err(document_has_job());
            }
        }
        let _taken = jobs::allocated_elsewhere(tx, source_kind, *line_id, None).await?;
    }
    if header_job == Some(job_id) && !any_row {
        return Ok(result(link, LINKED, false, false, Vec::new()));
    }
    if header_job.is_some() && header_job != Some(job_id) {
        return Err(document_has_job());
    }
    if any_row && all_this_hundred {
        let ids = ids_for_job(tx, company_id, job_id, link.document_id).await?;
        return Ok(result(link, LINKED, false, false, ids));
    }
    let inserted = jobs::allocate_whole_document(
        tx,
        company_id,
        job_id,
        document,
        link.document_id,
        "manual",
        account.id,
    )
    .await?;
    if inserted == 0 {
        let ids = ids_for_job(tx, company_id, job_id, link.document_id).await?;
        return Ok(result(link, LINKED, false, false, ids));
    }
    audit(
        tx,
        "job_allocation_added",
        account.id,
        company_id,
        ("job", job_id),
        &format!("{number}: all lines 100%"),
    )
    .await?;
    let ids = ids_for_job(tx, company_id, job_id, link.document_id).await?;
    Ok(result(link, READY, true, true, ids))
}

async fn apply_lines(
    state: &ApiState,
    tx: &mut Transaction<'_, Postgres>,
    scope: &Scope,
    company_id: Uuid,
    job_id: Uuid,
    job: &LockedJob,
    account: &Account,
    link: &ConfirmLink,
    header_job: Option<Uuid>,
    owner: &DocumentOwner,
) -> Result<Value, ConfirmError> {
    if link.lines.is_empty() {
        return Err(ApiError::InvalidRequest.into());
    }
    let mut ids = Vec::new();
    let mut changed = false;
    for line in &link.lines {
        let share = jobs::percent(&line.percent)?;
        let checked = jobs::checked_source(
            state,
            tx,
            scope,
            company_id,
            job,
            &line.source_kind,
            line.source_line_id,
        )
        .await?;
        if checked.document_id != link.document_id {
            return Err(ApiError::NotFound.into());
        }
        jobs::check_project_owner(tx, company_id, job, owner, false).await?;
        let existing = active_for_job(tx, &line.source_kind, line.source_line_id, job_id).await?;
        let active = active_on_line(tx, &line.source_kind, line.source_line_id).await?;
        if let Some((allocation_id, current)) = existing {
            if same_percent(&current, &share) {
                ids.push(allocation_id);
                continue;
            }
            if !link.replace_existing {
                return Err(ApiError::conflict(
                    "allocation_exists",
                    "This line is already allocated to that job. Change the existing share instead.",
                )
                .into());
            }
            let taken = jobs::allocated_elsewhere(
                tx,
                &line.source_kind,
                line.source_line_id,
                Some(allocation_id),
            )
            .await?;
            if over_hundred(taken, &share) {
                return Err(
                    over_line_error(tx, link, &line.source_kind, line.source_line_id).await?,
                );
            }
            jobs::release_manual_allocation(tx, allocation_id, account.id).await?;
            let id = jobs::insert_manual_allocation(
                tx,
                company_id,
                job_id,
                &line.source_kind,
                line.source_line_id,
                checked.document_id,
                &share,
                "",
                account.id,
            )
            .await?;
            audit(
                tx,
                "job_allocation_changed",
                account.id,
                company_id,
                ("job", job_id),
                &format!(
                    "{} line {}: {current}% -> {share}%",
                    checked.document_number, checked.line_number
                ),
            )
            .await?;
            ids.push(id);
            changed = true;
            continue;
        }
        if active.is_empty() && header_job.is_some() && !same_percent(&share, "100") {
            return Err(document_has_job());
        }
        if active.is_empty() && header_job.is_some() && header_job != Some(job_id) {
            return Err(document_has_job());
        }
        if active.is_empty() && header_job == Some(job_id) && same_percent(&share, "100") {
            continue;
        }
        let taken =
            jobs::allocated_elsewhere(tx, &line.source_kind, line.source_line_id, None).await?;
        if over_hundred(taken, &share) {
            return Err(over_line_error(tx, link, &line.source_kind, line.source_line_id).await?);
        }
        let id = match jobs::insert_manual_allocation(
            tx,
            company_id,
            job_id,
            &line.source_kind,
            line.source_line_id,
            checked.document_id,
            &share,
            "",
            account.id,
        )
        .await
        {
            Ok(id) => id,
            Err(ApiError::Conflict {
                code: "allocation_exists",
                ..
            }) => {
                if let Some((allocation_id, current)) =
                    active_for_job(tx, &line.source_kind, line.source_line_id, job_id).await?
                    && same_percent(&current, &share)
                {
                    ids.push(allocation_id);
                    continue;
                }
                return Err(ApiError::conflict(
                    "allocation_exists",
                    "This line is already allocated to that job. Change the existing share instead.",
                )
                .into());
            }
            Err(error) => return Err(error.into()),
        };
        audit(
            tx,
            "job_allocation_added",
            account.id,
            company_id,
            ("job", job_id),
            &format!(
                "{} line {}: {share}%",
                checked.document_number, checked.line_number
            ),
        )
        .await?;
        ids.push(id);
        changed = true;
    }
    let status = if changed { READY } else { LINKED };
    Ok(result(link, status, changed, changed, ids))
}

fn document_has_job() -> ConfirmError {
    ApiError::conflict(
        "document_has_job",
        "Lines of this document are already shared with another project. Use Split lines to change the shares.",
    )
    .into()
}

fn over_hundred(taken: Decimal, share: &str) -> bool {
    taken + Decimal::from_str(share).unwrap_or(Decimal::ZERO) > Decimal::ONE_HUNDRED
}

async fn over_line_error(
    tx: &mut Transaction<'_, Postgres>,
    link: &ConfirmLink,
    source_kind: &str,
    line_id: Uuid,
) -> Result<ConfirmError, ApiError> {
    let (remaining, allocations) = refreshed_line(tx, source_kind, line_id).await?;
    let body = json!({
        "error": "allocation_over_line",
        "message": "The shares of one line cannot add up to more than 100 percent.",
        "client_row_id": link.client_row_id,
        "document_id": link.document_id,
        "remaining_percent": remaining,
        "current_allocations": allocations,
    });
    Ok(ConfirmError {
        response: (StatusCode::UNPROCESSABLE_ENTITY, Json(body)).into_response(),
    })
}

fn result(
    link: &ConfirmLink,
    status: &str,
    applied: bool,
    changed: bool,
    allocation_ids: Vec<Uuid>,
) -> Value {
    json!({
        "client_row_id": link.client_row_id,
        "idempotency_key": link.idempotency_key,
        "status": status,
        "applied": applied,
        "changed": changed,
        "allocation_ids": allocation_ids,
    })
}

async fn read_scope(
    state: &ApiState,
    account: &Account,
    company_id: Uuid,
) -> Result<Scope, ApiError> {
    let scope = access::scope(&state.pool, account.id, company_id, "read_ledger").await?;
    jobs::require_costs(&scope)?;
    Ok(scope)
}

async fn open_job(
    pool: &PgPool,
    scope: &Scope,
    company_id: Uuid,
    job_id: Uuid,
) -> Result<OpenJob, ApiError> {
    let row = sqlx::query_as::<_, (Uuid, Option<Uuid>, Option<Uuid>, String)>(
        "SELECT id, organization_id, vertical_id, code FROM jobs WHERE id = $1 AND company_id = $2",
    )
    .bind(job_id)
    .bind(company_id)
    .fetch_optional(pool)
    .await?
    .ok_or(ApiError::NotFound)?;
    scope.require_visible(row.2)?;
    Ok(OpenJob {
        id: row.0,
        organization_id: row.1,
        vertical_id: row.2,
        code: row.3,
    })
}

fn vertical_allowed(filter: &RowFilter, vertical: Option<Uuid>) -> bool {
    match vertical {
        Some(id) => filter
            .ids
            .as_ref()
            .map(|ids| ids.contains(&id))
            .unwrap_or(true),
        None => filter.unassigned,
    }
}

async fn lock_document(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    kind: &str,
    document_id: Uuid,
) -> Result<(String, Option<Uuid>, Option<Uuid>, String), ApiError> {
    let sql = match kind {
        "sales_invoice" => {
            "SELECT state, vertical_id, job_id, COALESCE(document_number, '')
             FROM sales_invoices WHERE id = $1 AND company_id = $2 FOR UPDATE"
        }
        "supplier_bill" => {
            "SELECT state, vertical_id, job_id, COALESCE(document_number, '')
             FROM supplier_bills WHERE id = $1 AND company_id = $2 FOR UPDATE"
        }
        "direct_expense" => {
            "SELECT state, vertical_id, job_id, COALESCE(document_number, '')
             FROM direct_expenses WHERE id = $1 AND company_id = $2 FOR UPDATE"
        }
        _ => return Err(ApiError::InvalidRequest),
    };
    sqlx::query_as::<_, (String, Option<Uuid>, Option<Uuid>, String)>(sql)
        .bind(document_id)
        .bind(company_id)
        .fetch_optional(&mut **tx)
        .await?
        .ok_or(ApiError::NotFound)
}

async fn document_lines(
    tx: &mut Transaction<'_, Postgres>,
    kind: &str,
    document_id: Uuid,
) -> Result<Vec<(Uuid, String)>, ApiError> {
    let sql = match kind {
        "sales_invoice" => {
            "SELECT id, 'invoice_line'::text FROM sales_invoice_lines
             WHERE invoice_id = $1 ORDER BY line_number"
        }
        "supplier_bill" => {
            "SELECT id, 'bill_line'::text FROM supplier_bill_lines
             WHERE bill_id = $1 ORDER BY line_number"
        }
        "direct_expense" => {
            "SELECT id, 'expense_line'::text FROM direct_expense_lines
             WHERE expense_id = $1 ORDER BY line_number"
        }
        _ => return Err(ApiError::InvalidRequest),
    };
    Ok(sqlx::query_as::<_, (Uuid, String)>(sql)
        .bind(document_id)
        .fetch_all(&mut **tx)
        .await?)
}

async fn active_on_line(
    tx: &mut Transaction<'_, Postgres>,
    source_kind: &str,
    line_id: Uuid,
) -> Result<Vec<(Uuid, String)>, ApiError> {
    Ok(sqlx::query_as::<_, (Uuid, String)>(
        "SELECT job_id, percent::text FROM job_allocations
         WHERE source_kind = $1 AND source_line_id = $2 AND released_at IS NULL",
    )
    .bind(source_kind)
    .bind(line_id)
    .fetch_all(&mut **tx)
    .await?)
}

async fn active_for_job(
    tx: &mut Transaction<'_, Postgres>,
    source_kind: &str,
    line_id: Uuid,
    job_id: Uuid,
) -> Result<Option<(Uuid, String)>, ApiError> {
    Ok(sqlx::query_as::<_, (Uuid, String)>(
        "SELECT id, percent::text FROM job_allocations
         WHERE source_kind = $1 AND source_line_id = $2 AND job_id = $3 AND released_at IS NULL",
    )
    .bind(source_kind)
    .bind(line_id)
    .bind(job_id)
    .fetch_optional(&mut **tx)
    .await?)
}

async fn ids_for_job(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    job_id: Uuid,
    document_id: Uuid,
) -> Result<Vec<Uuid>, ApiError> {
    Ok(sqlx::query_scalar(
        "SELECT id FROM job_allocations
         WHERE company_id = $1 AND job_id = $2 AND document_id = $3 AND released_at IS NULL
         ORDER BY id",
    )
    .bind(company_id)
    .bind(job_id)
    .bind(document_id)
    .fetch_all(&mut **tx)
    .await?)
}

async fn refreshed_line(
    tx: &mut Transaction<'_, Postgres>,
    source_kind: &str,
    line_id: Uuid,
) -> Result<(String, Value), ApiError> {
    let rows = sqlx::query_as::<_, (Uuid, String, String)>(
        "SELECT a.job_id, jb.code, a.percent::text
         FROM job_allocations a JOIN jobs jb ON jb.id = a.job_id
         WHERE a.source_kind = $1 AND a.source_line_id = $2 AND a.released_at IS NULL
         ORDER BY lower(jb.code)",
    )
    .bind(source_kind)
    .bind(line_id)
    .fetch_all(&mut **tx)
    .await?;
    let base = line_base(tx, source_kind, line_id).await?;
    let mut taken = Decimal::ZERO;
    let allocations = rows
        .iter()
        .map(|(job_id, code, percent)| {
            let share = Decimal::from_str(percent).unwrap_or(Decimal::ZERO);
            taken += share;
            json!({
                "job_id": job_id,
                "job_code": code,
                "percent": percent_text(share),
                "amount": money(base * share / Decimal::ONE_HUNDRED),
            })
        })
        .collect::<Vec<_>>();
    let remaining = Decimal::ONE_HUNDRED - taken;
    Ok((percent_text(remaining), json!(allocations)))
}

async fn line_base(
    tx: &mut Transaction<'_, Postgres>,
    source_kind: &str,
    line_id: Uuid,
) -> Result<Decimal, ApiError> {
    let sql = match source_kind {
        "invoice_line" => "SELECT net_amount::text FROM sales_invoice_lines WHERE id = $1",
        "bill_line" => {
            "SELECT (CASE WHEN recoverable THEN net_amount ELSE line_total END)::text
             FROM supplier_bill_lines WHERE id = $1"
        }
        "expense_line" => {
            "SELECT (CASE WHEN recoverable THEN net_amount ELSE line_total END)::text
             FROM direct_expense_lines WHERE id = $1"
        }
        _ => return Ok(Decimal::ZERO),
    };
    let text = sqlx::query_scalar::<_, String>(sql)
        .bind(line_id)
        .fetch_optional(&mut **tx)
        .await?
        .unwrap_or_else(|| "0".to_owned());
    Ok(Decimal::from_str(&text).unwrap_or(Decimal::ZERO))
}

async fn load_catalog(
    pool: &PgPool,
    company_id: Uuid,
    client: Option<Uuid>,
    filter: &RowFilter,
) -> Result<Vec<CatalogDoc>, ApiError> {
    let currency = company_currency(pool, company_id).await?;
    let all = filter.ids.is_none();
    let ids = filter.ids.clone().unwrap_or_default();
    let unassigned = filter.unassigned;
    let mut docs = Vec::new();
    docs.extend(load_invoices(pool, company_id, client, &currency, all, &ids, unassigned).await?);
    docs.extend(load_bills(pool, company_id, client, &currency, all, &ids, unassigned).await?);
    docs.extend(load_expenses(pool, company_id, client, &currency, all, &ids, unassigned).await?);
    attach_lines(pool, &mut docs).await?;
    attach_allocations(pool, company_id, &mut docs).await?;
    Ok(docs)
}

async fn company_currency(pool: &PgPool, company_id: Uuid) -> Result<String, ApiError> {
    let code = sqlx::query_scalar::<_, String>(
        "SELECT currency_code FROM accounting_settings WHERE company_id = $1",
    )
    .bind(company_id)
    .fetch_optional(pool)
    .await?;
    Ok(code.unwrap_or_else(|| "BHD".to_owned()))
}

async fn load_invoices(
    pool: &PgPool,
    company_id: Uuid,
    client: Option<Uuid>,
    currency: &str,
    all: bool,
    ids: &[Uuid],
    unassigned: bool,
) -> Result<Vec<CatalogDoc>, ApiError> {
    let rows = sqlx::query_as::<_, InvoiceRow>(
        "SELECT i.id, COALESCE(i.document_number, '') AS document_number,
                COALESCE(i.reference, '') AS reference,
                COALESCE(i.operation_reference, '') AS operation_reference,
                i.invoice_date::text AS invoice_date, i.state, i.vertical_id, i.job_id, jb.code,
                i.organization_id, COALESCE(cust.name, '') AS customer_name, i.total::text AS total,
                COALESCE(c.currency_code, $3) AS currency_code,
                CASE WHEN COALESCE(c.currency_code, $3) = 'BHD' THEN i.total::text
                     ELSE COALESCE(c.foreign_total::text, i.total::text) END AS match_total
         FROM sales_invoices i
         LEFT JOIN organizations cust ON cust.id = i.organization_id
         LEFT JOIN jobs jb ON jb.id = i.job_id
         LEFT JOIN document_currencies c
           ON c.document_kind = 'sales_invoice' AND c.document_id = i.id
         WHERE i.company_id = $1
           AND i.state IN ('issued', 'draft')
           AND ($2::uuid IS NOT NULL AND i.organization_id = $2)
           AND ($4::bool OR i.vertical_id = ANY($5) OR ($6::bool AND i.vertical_id IS NULL))",
    )
    .bind(company_id)
    .bind(client)
    .bind(currency)
    .bind(all)
    .bind(ids)
    .bind(unassigned)
    .fetch_all(pool)
    .await?;
    Ok(rows.into_iter().map(InvoiceRow::into_doc).collect())
}

async fn load_bills(
    pool: &PgPool,
    company_id: Uuid,
    client: Option<Uuid>,
    currency: &str,
    all: bool,
    ids: &[Uuid],
    unassigned: bool,
) -> Result<Vec<CatalogDoc>, ApiError> {
    let rows = sqlx::query_as::<_, CostRow>(
        "SELECT b.id, COALESCE(b.document_number, '') AS document_number,
                COALESCE(b.supplier_document_number, '') AS supplier_document_number,
                COALESCE(b.reference, '') AS reference, b.bill_date::text AS document_date,
                b.state, b.vertical_id, b.job_id, jb.code, b.customer_organization_id,
                COALESCE(cust.name, '') AS customer_name, b.organization_id,
                COALESCE(payee.name, '') AS payee_name, b.total::text AS total,
                COALESCE(c.currency_code, $3) AS currency_code,
                CASE WHEN COALESCE(c.currency_code, $3) = 'BHD' THEN b.total::text
                     ELSE COALESCE(c.foreign_total::text, b.total::text) END AS match_total
         FROM supplier_bills b
         LEFT JOIN organizations cust ON cust.id = b.customer_organization_id
         LEFT JOIN organizations payee ON payee.id = b.organization_id
         LEFT JOIN jobs jb ON jb.id = b.job_id
         LEFT JOIN document_currencies c
           ON c.document_kind = 'supplier_bill' AND c.document_id = b.id
         WHERE b.company_id = $1
           AND b.state IN ('posted', 'draft')
           AND (
                ($2::uuid IS NOT NULL AND b.customer_organization_id = $2)
                OR b.customer_organization_id IS NULL
           )
           AND ($4::bool OR b.vertical_id = ANY($5) OR ($6::bool AND b.vertical_id IS NULL))",
    )
    .bind(company_id)
    .bind(client)
    .bind(currency)
    .bind(all)
    .bind(ids)
    .bind(unassigned)
    .fetch_all(pool)
    .await?;
    Ok(rows
        .into_iter()
        .map(|row| row.into_doc("supplier_bill"))
        .collect())
}

async fn load_expenses(
    pool: &PgPool,
    company_id: Uuid,
    client: Option<Uuid>,
    currency: &str,
    all: bool,
    ids: &[Uuid],
    unassigned: bool,
) -> Result<Vec<CatalogDoc>, ApiError> {
    let rows = sqlx::query_as::<_, CostRow>(
        "SELECT x.id, COALESCE(x.document_number, '') AS document_number,
                COALESCE(x.supplier_document_number, '') AS supplier_document_number,
                COALESCE(x.reference, '') AS reference, x.expense_date::text AS document_date,
                x.state, x.vertical_id, x.job_id, jb.code, x.customer_organization_id,
                COALESCE(cust.name, '') AS customer_name, x.organization_id,
                COALESCE(payee.name, '') AS payee_name, x.total::text AS total,
                COALESCE(c.currency_code, $3) AS currency_code,
                CASE WHEN COALESCE(c.currency_code, $3) = 'BHD' THEN x.total::text
                     ELSE COALESCE(c.foreign_total::text, x.total::text) END AS match_total
         FROM direct_expenses x
         LEFT JOIN organizations cust ON cust.id = x.customer_organization_id
         LEFT JOIN organizations payee ON payee.id = x.organization_id
         LEFT JOIN jobs jb ON jb.id = x.job_id
         LEFT JOIN document_currencies c
           ON c.document_kind = 'direct_expense' AND c.document_id = x.id
         WHERE x.company_id = $1
           AND x.state IN ('posted', 'draft')
           AND (
                ($2::uuid IS NOT NULL AND x.customer_organization_id = $2)
                OR x.customer_organization_id IS NULL
           )
           AND ($4::bool OR x.vertical_id = ANY($5) OR ($6::bool AND x.vertical_id IS NULL))",
    )
    .bind(company_id)
    .bind(client)
    .bind(currency)
    .bind(all)
    .bind(ids)
    .bind(unassigned)
    .fetch_all(pool)
    .await?;
    Ok(rows
        .into_iter()
        .map(|row| row.into_doc("direct_expense"))
        .collect())
}

#[derive(sqlx::FromRow)]
struct InvoiceRow {
    id: Uuid,
    document_number: String,
    reference: String,
    operation_reference: String,
    invoice_date: String,
    state: String,
    vertical_id: Option<Uuid>,
    job_id: Option<Uuid>,
    code: Option<String>,
    organization_id: Option<Uuid>,
    customer_name: String,
    total: String,
    currency_code: String,
    match_total: String,
}

impl InvoiceRow {
    fn into_doc(self) -> CatalogDoc {
        CatalogDoc {
            kind: "sales_invoice".to_owned(),
            id: self.id,
            references: refs(&[&self.reference, &self.operation_reference]),
            document_number: self.document_number,
            date: self.invoice_date,
            state: self.state.clone(),
            vertical_id: self.vertical_id,
            header_job: self.job_id,
            header_job_code: self.code,
            customer_organization_id: self.organization_id,
            customer_name: self.customer_name,
            payee_organization_id: None,
            payee_name: String::new(),
            document_total: parse_money(&self.total),
            currency: self.currency_code,
            match_total: parse_money(&self.match_total),
            counts_in_profit: self.state == "issued",
            lines: Vec::new(),
        }
    }
}

#[derive(sqlx::FromRow)]
struct CostRow {
    id: Uuid,
    document_number: String,
    supplier_document_number: String,
    reference: String,
    document_date: String,
    state: String,
    vertical_id: Option<Uuid>,
    job_id: Option<Uuid>,
    code: Option<String>,
    customer_organization_id: Option<Uuid>,
    customer_name: String,
    organization_id: Option<Uuid>,
    payee_name: String,
    total: String,
    currency_code: String,
    match_total: String,
}

impl CostRow {
    fn into_doc(self, kind: &str) -> CatalogDoc {
        let posted = self.state == "posted";
        CatalogDoc {
            kind: kind.to_owned(),
            id: self.id,
            references: refs(&[&self.supplier_document_number, &self.reference]),
            document_number: self.document_number,
            date: self.document_date,
            state: self.state,
            vertical_id: self.vertical_id,
            header_job: self.job_id,
            header_job_code: self.code,
            customer_organization_id: self.customer_organization_id,
            customer_name: self.customer_name,
            payee_organization_id: self.organization_id,
            payee_name: self.payee_name,
            document_total: parse_money(&self.total),
            currency: self.currency_code,
            match_total: parse_money(&self.match_total),
            counts_in_profit: posted,
            lines: Vec::new(),
        }
    }
}

fn refs(values: &[&str]) -> Vec<String> {
    let mut out = Vec::new();
    for value in values {
        let trimmed = value.trim();
        if trimmed.is_empty() {
            continue;
        }
        if out
            .iter()
            .any(|existing: &String| same_text(existing, trimmed))
        {
            continue;
        }
        out.push(trimmed.to_owned());
    }
    out
}

async fn attach_lines(pool: &PgPool, docs: &mut [CatalogDoc]) -> Result<(), ApiError> {
    let mut by_kind: HashMap<&str, Vec<Uuid>> = HashMap::new();
    for doc in docs.iter() {
        by_kind.entry(doc.kind.as_str()).or_default().push(doc.id);
    }
    let mut lines: HashMap<(String, Uuid), Vec<DocLine>> = HashMap::new();
    if let Some(ids) = by_kind.get("sales_invoice") {
        push_lines(
            &mut lines,
            "sales_invoice",
            "invoice_line",
            sqlx::query_as::<_, LineRow>(
                "SELECT invoice_id AS document_id, id, line_number::int AS line_number, description,
                        net_amount::text AS base_amount, line_total::text AS gross,
                        false AS recoverable
                 FROM sales_invoice_lines WHERE invoice_id = ANY($1)
                 ORDER BY invoice_id, line_number",
            )
            .bind(ids)
            .fetch_all(pool)
            .await?,
        );
    }
    if let Some(ids) = by_kind.get("supplier_bill") {
        push_lines(
            &mut lines,
            "supplier_bill",
            "bill_line",
            sqlx::query_as::<_, LineRow>(
                "SELECT bill_id AS document_id, id, line_number::int AS line_number, description,
                        (CASE WHEN recoverable THEN net_amount ELSE line_total END)::text AS base_amount,
                        line_total::text AS gross, recoverable
                 FROM supplier_bill_lines WHERE bill_id = ANY($1)
                 ORDER BY bill_id, line_number",
            )
            .bind(ids)
            .fetch_all(pool)
            .await?,
        );
    }
    if let Some(ids) = by_kind.get("direct_expense") {
        push_lines(
            &mut lines,
            "direct_expense",
            "expense_line",
            sqlx::query_as::<_, LineRow>(
                "SELECT expense_id AS document_id, id, line_number::int AS line_number, description,
                        (CASE WHEN recoverable THEN net_amount ELSE line_total END)::text AS base_amount,
                        line_total::text AS gross, recoverable
                 FROM direct_expense_lines WHERE expense_id = ANY($1)
                 ORDER BY expense_id, line_number",
            )
            .bind(ids)
            .fetch_all(pool)
            .await?,
        );
    }
    for doc in docs.iter_mut() {
        if let Some(found) = lines.remove(&(doc.kind.clone(), doc.id)) {
            doc.lines = found;
        }
    }
    Ok(())
}

#[derive(sqlx::FromRow)]
struct LineRow {
    document_id: Uuid,
    id: Uuid,
    line_number: i32,
    description: Option<String>,
    base_amount: String,
    gross: String,
    recoverable: bool,
}

fn push_lines(
    lines: &mut HashMap<(String, Uuid), Vec<DocLine>>,
    kind: &str,
    source_kind: &str,
    rows: Vec<LineRow>,
) {
    for row in rows {
        lines
            .entry((kind.to_owned(), row.document_id))
            .or_default()
            .push(DocLine {
                source_kind: source_kind.to_owned(),
                source_line_id: row.id,
                line_number: row.line_number,
                description: row.description,
                base_amount: parse_money(&row.base_amount),
                gross: parse_money(&row.gross),
                recoverable_vat: row.recoverable,
                allocations: Vec::new(),
            });
    }
}

async fn attach_allocations(
    pool: &PgPool,
    company_id: Uuid,
    docs: &mut [CatalogDoc],
) -> Result<(), ApiError> {
    let ids: Vec<Uuid> = docs.iter().map(|doc| doc.id).collect();
    if ids.is_empty() {
        return Ok(());
    }
    let rows = sqlx::query_as::<_, AllocRow>(
        "SELECT a.document_id, a.source_kind, a.source_line_id, a.job_id, jb.code,
                a.percent::text AS percent
         FROM job_allocations a JOIN jobs jb ON jb.id = a.job_id
         WHERE a.company_id = $1 AND a.released_at IS NULL AND a.document_id = ANY($2)",
    )
    .bind(company_id)
    .bind(&ids)
    .fetch_all(pool)
    .await?;
    for row in rows {
        let Some(doc) = docs.iter_mut().find(|doc| doc.id == row.document_id) else {
            continue;
        };
        let Some(line) = doc.lines.iter_mut().find(|line| {
            line.source_line_id == row.source_line_id && line.source_kind == row.source_kind
        }) else {
            continue;
        };
        line.allocations.push(LineAlloc {
            job_id: row.job_id,
            job_code: row.code,
            percent: parse_money(&row.percent),
        });
    }
    Ok(())
}

#[derive(sqlx::FromRow)]
struct AllocRow {
    document_id: Uuid,
    source_kind: String,
    source_line_id: Uuid,
    job_id: Uuid,
    code: String,
    percent: String,
}

fn match_row(row: &InputRow, job: &OpenJob, exclude_drafts: bool, catalog: &[CatalogDoc]) -> Value {
    if let Some(reason) = row
        .date_problem
        .or(row.currency_problem)
        .or(row.amount_problem)
    {
        return link_value(row, REVIEW, Some(reason), None, Vec::new());
    }
    if row.single_amount && row.amount_role.is_none() {
        return link_value(row, REVIEW, Some("amount_role_required"), None, Vec::new());
    }
    if row.amount_role.as_deref() == Some("invalid") {
        return link_value(row, REVIEW, Some("amount_role_required"), None, Vec::new());
    }
    let Some(client) = job.organization_id else {
        return link_value(row, REVIEW, Some("project_has_no_client"), None, Vec::new());
    };
    let has_identifier =
        !row.source_reference.trim().is_empty() || !row.source_number.trim().is_empty();
    if has_identifier {
        return match_identifier(row, job, client, exclude_drafts, catalog);
    }
    match_without_identifier(row, job, client, exclude_drafts, catalog)
}

fn match_identifier(
    row: &InputRow,
    job: &OpenJob,
    client: Uuid,
    exclude_drafts: bool,
    catalog: &[CatalogDoc],
) -> Value {
    let mut hits: Vec<&CatalogDoc> = catalog
        .iter()
        .filter(|doc| kind_ok(doc, row) && payee_ok(doc, row) && identifier_ok(doc, row))
        .collect();
    if !row.source_reference.trim().is_empty() {
        let by_reference: Vec<&CatalogDoc> = hits
            .iter()
            .copied()
            .filter(|doc| token_hit(doc, &row.source_reference))
            .collect();
        if !by_reference.is_empty() {
            hits = by_reference;
        } else if row.source_number.trim().is_empty() {
            return link_value(row, NONE, None, None, Vec::new());
        } else {
            hits.retain(|doc| token_hit(doc, &row.source_number));
        }
    }
    if hits.is_empty() {
        return link_value(row, NONE, None, None, Vec::new());
    }
    let attributed: Vec<&CatalogDoc> = hits
        .iter()
        .copied()
        .filter(|doc| doc.customer_organization_id == Some(client))
        .collect();
    if !attributed.is_empty() {
        return classify_hits(row, job, exclude_drafts, &attributed);
    }
    // A blank customer is not an automatic match. Keep it when this job
    // already holds the document, so an identical share can report already linked.
    let linked: Vec<&CatalogDoc> = hits
        .iter()
        .copied()
        .filter(|doc| {
            doc.customer_organization_id.is_none()
                && doc.kind != "sales_invoice"
                && linked_to_this_job(doc, job.id)
        })
        .collect();
    if !linked.is_empty() {
        return classify_hits(row, job, exclude_drafts, &linked);
    }
    if hits
        .iter()
        .any(|doc| doc.customer_organization_id.is_none() && doc.kind != "sales_invoice")
    {
        return link_value(
            row,
            REVIEW,
            Some("no_customer_attribution"),
            None,
            Vec::new(),
        );
    }
    link_value(row, NONE, None, None, Vec::new())
}

fn classify_hits(
    row: &InputRow,
    job: &OpenJob,
    exclude_drafts: bool,
    hits: &[&CatalogDoc],
) -> Value {
    let (full, conflicts): (Vec<&CatalogDoc>, Vec<&CatalogDoc>) =
        hits.iter().copied().partition(|doc| fields_agree(doc, row));
    if full.len() == 1 && conflicts.is_empty() {
        return decide(row, job, exclude_drafts, full[0]);
    }
    if full.len() == 1 {
        let other_reference = conflicts.iter().any(|doc| {
            !row.source_reference.trim().is_empty() && token_hit(doc, &row.source_reference)
        });
        if other_reference && !token_hit(full[0], &row.source_reference) {
            return conflict_value(row, conflicts[0], &conflicts);
        }
        return decide(row, job, exclude_drafts, full[0]);
    }
    if full.is_empty() && !conflicts.is_empty() {
        return conflict_value(row, conflicts[0], &conflicts);
    }
    if full.len() > 1 {
        return link_value(
            row,
            REVIEW,
            Some("date_amount_only"),
            None,
            alternatives(&full),
        );
    }
    link_value(row, NONE, None, None, Vec::new())
}

fn match_without_identifier(
    row: &InputRow,
    job: &OpenJob,
    client: Uuid,
    exclude_drafts: bool,
    catalog: &[CatalogDoc],
) -> Value {
    if row.document_total.is_none() {
        return link_value(row, REVIEW, Some("select_document"), None, Vec::new());
    }
    let hits: Vec<&CatalogDoc> = catalog
        .iter()
        .filter(|doc| {
            in_auto(doc, client, exclude_drafts)
                && kind_ok(doc, row)
                && payee_ok(doc, row)
                && fields_agree(doc, row)
        })
        .collect();
    if hits.is_empty() {
        let bare = catalog.iter().any(|doc| {
            doc.customer_organization_id.is_none()
                && doc.kind != "sales_invoice"
                && kind_ok(doc, row)
                && payee_ok(doc, row)
                && fields_agree(doc, row)
        });
        if bare {
            return link_value(
                row,
                REVIEW,
                Some("no_customer_attribution"),
                None,
                Vec::new(),
            );
        }
        return link_value(row, NONE, None, None, Vec::new());
    }
    let shown = if hits.len() == 1 { Some(hits[0]) } else { None };
    let _ = job;
    link_value(
        row,
        REVIEW,
        Some("date_amount_only"),
        shown,
        alternatives(&hits),
    )
}

fn decide(row: &InputRow, job: &OpenJob, exclude_drafts: bool, doc: &CatalogDoc) -> Value {
    if doc.state == "draft" && exclude_drafts {
        return link_value(row, REVIEW, Some("draft_excluded"), Some(doc), Vec::new());
    }
    if !in_auto(doc, job.organization_id.unwrap_or_default(), exclude_drafts)
        && doc.state != "draft"
        && !linked_to_this_job(doc, job.id)
    {
        return link_value(
            row,
            REVIEW,
            Some("no_customer_attribution"),
            None,
            Vec::new(),
        );
    }
    match proposal(row) {
        Proposal::None => {
            let reason = if row.amount_role.as_deref() == Some("document_total") {
                "share_not_specified"
            } else {
                "amount_role_required"
            };
            link_value(row, REVIEW, Some(reason), Some(doc), Vec::new())
        }
        Proposal::Whole => decide_whole(row, job, doc),
        Proposal::Share(share) => decide_share(row, job, doc, share),
    }
}

fn decide_whole(row: &InputRow, job: &OpenJob, doc: &CatalogDoc) -> Value {
    if header_only(doc, job.id) || lines_exactly(doc, job.id, Decimal::ONE_HUNDRED) {
        return link_value(row, LINKED, None, Some(doc), Vec::new());
    }
    let differs = doc.lines.iter().any(|line| {
        line.allocations
            .iter()
            .any(|alloc| alloc.job_id == job.id && alloc.percent != Decimal::ONE_HUNDRED)
    });
    let other = doc
        .lines
        .iter()
        .any(|line| line.allocations.iter().any(|alloc| alloc.job_id != job.id))
        || (doc.header_job.is_some() && doc.header_job != Some(job.id) && no_line_allocations(doc));
    if differs {
        return link_value(
            row,
            REVIEW,
            Some("allocation_differs"),
            Some(doc),
            Vec::new(),
        );
    }
    if other {
        return link_value(
            row,
            REVIEW,
            Some("shared_with_other_project"),
            Some(doc),
            Vec::new(),
        );
    }
    link_value(row, READY, None, Some(doc), Vec::new())
}

fn decide_share(row: &InputRow, job: &OpenJob, doc: &CatalogDoc, share: Decimal) -> Value {
    let exact: Vec<(usize, Decimal)> = doc
        .lines
        .iter()
        .enumerate()
        .filter_map(|(index, line)| {
            exact_percent(share, line.base_amount).map(|percent| (index, percent))
        })
        .collect();
    if exact.is_empty() {
        return link_value(
            row,
            REVIEW,
            Some("percent_not_exact"),
            Some(doc),
            Vec::new(),
        );
    }
    if exact.len() > 1 {
        return link_value(
            row,
            REVIEW,
            Some("line_split_required"),
            Some(doc),
            Vec::new(),
        );
    }
    let (index, percent) = exact[0];
    let line = &doc.lines[index];
    if let Some(existing) = line.allocations.iter().find(|alloc| alloc.job_id == job.id) {
        if existing.percent == percent {
            return link_value(row, LINKED, None, Some(doc), Vec::new());
        }
        return link_value(
            row,
            REVIEW,
            Some("allocation_differs"),
            Some(doc),
            Vec::new(),
        );
    }
    if line.allocations.is_empty()
        && doc.header_job == Some(job.id)
        && percent != Decimal::ONE_HUNDRED
    {
        return link_value(
            row,
            REVIEW,
            Some("header_linked_partial"),
            Some(doc),
            Vec::new(),
        );
    }
    if line.allocations.iter().any(|alloc| alloc.job_id != job.id)
        || (doc.header_job.is_some()
            && doc.header_job != Some(job.id)
            && line.allocations.is_empty())
    {
        return link_value(
            row,
            REVIEW,
            Some("shared_with_other_project"),
            Some(doc),
            Vec::new(),
        );
    }
    link_value(row, READY, None, Some(doc), Vec::new())
}

fn linked_to_this_job(doc: &CatalogDoc, job_id: Uuid) -> bool {
    doc.header_job == Some(job_id)
        || doc
            .lines
            .iter()
            .any(|line| line.allocations.iter().any(|alloc| alloc.job_id == job_id))
}

fn header_only(doc: &CatalogDoc, job_id: Uuid) -> bool {
    doc.header_job == Some(job_id) && no_line_allocations(doc)
}

fn no_line_allocations(doc: &CatalogDoc) -> bool {
    doc.lines.iter().all(|line| line.allocations.is_empty())
}

fn lines_exactly(doc: &CatalogDoc, job_id: Uuid, percent: Decimal) -> bool {
    !doc.lines.is_empty()
        && doc.lines.iter().all(|line| {
            line.allocations.len() == 1
                && line.allocations[0].job_id == job_id
                && line.allocations[0].percent == percent
        })
}

fn conflict_value(row: &InputRow, doc: &CatalogDoc, docs: &[&CatalogDoc]) -> Value {
    link_value(
        row,
        REVIEW,
        Some("reference_conflict"),
        Some(doc),
        alternatives(docs),
    )
}

fn link_value(
    row: &InputRow,
    status: &str,
    reason: Option<&str>,
    doc: Option<&CatalogDoc>,
    alternatives: Vec<Value>,
) -> Value {
    json!({
        "client_row_id": row.client_row_id,
        "status": status,
        "label": status_label(status),
        "reason": reason,
        "source": source_json(row),
        "candidate": doc.map(|doc| candidate(doc, Some(row))),
        "alternatives": alternatives,
    })
}

fn status_label(status: &str) -> &'static str {
    match status {
        READY => "Ready to link",
        REVIEW => "Needs review",
        LINKED => "Already linked",
        NONE => "No match",
        _ => "Needs review",
    }
}

fn source_json(row: &InputRow) -> Value {
    let reference = if !row.source_reference.trim().is_empty() {
        row.source_reference.trim().to_owned()
    } else {
        row.source_number.trim().to_owned()
    };
    json!({
        "reference": reference,
        "date": if row.date_text.is_empty() { Value::Null } else { json!(row.date_text) },
        "currency": row.source_currency.as_ref().map(|value| json!(value)).unwrap_or(Value::Null),
        "amount": row.amount_text.as_ref().map(|value| json!(value)).unwrap_or(Value::Null),
        "amount_role": row.amount_role,
        "project_allocation": row.project_allocation.map(money),
        "payee": row.source_payee,
        "customer": row.source_customer,
        "locator": {
            "sheet": row.locator.sheet,
            "row": row.locator.row,
            "page": row.locator.page,
        },
    })
}

fn alternatives(docs: &[&CatalogDoc]) -> Vec<Value> {
    docs.iter()
        .map(|doc| {
            json!({
                "document_kind": doc.kind,
                "document_id": doc.id,
                "document_number": doc.document_number,
                "date": doc.date,
                "payee": doc.payee_name,
                "amount": money(doc.match_total),
            })
        })
        .collect()
}

fn candidate(doc: &CatalogDoc, row: Option<&InputRow>) -> Value {
    let proposed = row.map(proposal).unwrap_or(Proposal::None);
    let original = doc.references.first().cloned().unwrap_or_default();
    json!({
        "document_kind": doc.kind,
        "document_id": doc.id,
        "document_number": doc.document_number,
        "original_reference": original,
        "date": doc.date,
        "currency": doc.currency,
        "payee_organization_id": doc.payee_organization_id,
        "payee_name": doc.payee_name,
        "customer_organization_id": doc.customer_organization_id,
        "customer_name": doc.customer_name,
        "document_total": money(doc.document_total),
        "state": doc.state,
        "counts_in_profit": doc.counts_in_profit,
        "lines": doc.lines.iter().enumerate().map(|(index, line)| line_json(doc, line, index, &proposed)).collect::<Vec<_>>(),
    })
}

fn line_json(doc: &CatalogDoc, line: &DocLine, index: usize, proposed: &Proposal) -> Value {
    let (proposed_percent, proposed_amount) = proposed_line(doc, line, index, proposed);
    let (remaining_percent, current) = line_remaining(doc, line);
    json!({
        "source_kind": line.source_kind,
        "source_line_id": line.source_line_id,
        "line_number": line.line_number,
        "description": line.description,
        "base_amount": money(line.base_amount),
        "gross": money(line.gross),
        "recoverable_vat": line.recoverable_vat,
        "current_allocations": current,
        "remaining_percent": remaining_percent,
        "remaining_amount": money(line.base_amount * parse_money(&remaining_percent) / Decimal::ONE_HUNDRED),
        "proposed_percent": proposed_percent,
        "proposed_amount": proposed_amount,
    })
}

fn line_remaining(doc: &CatalogDoc, line: &DocLine) -> (String, Vec<Value>) {
    if line.allocations.is_empty() {
        if let Some(job_id) = doc.header_job {
            return (
                "0".to_owned(),
                vec![json!({
                    "job_id": job_id,
                    "job_code": doc.header_job_code,
                    "percent": "100",
                    "amount": money(line.base_amount),
                })],
            );
        }
        return ("100".to_owned(), Vec::new());
    }
    let mut taken = Decimal::ZERO;
    let current = line
        .allocations
        .iter()
        .map(|alloc| {
            taken += alloc.percent;
            json!({
                "job_id": alloc.job_id,
                "job_code": alloc.job_code,
                "percent": percent_text(alloc.percent),
                "amount": money(line.base_amount * alloc.percent / Decimal::ONE_HUNDRED),
            })
        })
        .collect();
    (percent_text(Decimal::ONE_HUNDRED - taken), current)
}

fn proposed_line(
    doc: &CatalogDoc,
    line: &DocLine,
    index: usize,
    proposed: &Proposal,
) -> (Option<String>, Option<String>) {
    match proposed {
        Proposal::Whole => (Some("100".to_owned()), Some(money(line.base_amount))),
        Proposal::Share(share) => {
            let exact: Vec<usize> = doc
                .lines
                .iter()
                .enumerate()
                .filter_map(|(at, candidate)| {
                    exact_percent(*share, candidate.base_amount).map(|_| at)
                })
                .collect();
            if exact.len() == 1 && exact[0] == index {
                let percent = exact_percent(*share, line.base_amount).unwrap_or(Decimal::ZERO);
                let amount = (line.base_amount * percent / Decimal::ONE_HUNDRED).round_dp(3);
                (Some(percent_text(percent)), Some(money(amount)))
            } else {
                (None, None)
            }
        }
        Proposal::None => (None, None),
    }
}

enum Proposal {
    None,
    Whole,
    Share(Decimal),
}

fn proposal(row: &InputRow) -> Proposal {
    match row.amount_role.as_deref() {
        Some("whole_document") => Proposal::Whole,
        Some("project_allocation") => row
            .project_allocation
            .map(Proposal::Share)
            .unwrap_or(Proposal::None),
        Some("document_total") => Proposal::None,
        _ => match (row.document_total, row.project_allocation) {
            (Some(total), Some(share)) if share.round_dp(3) == total.round_dp(3) => Proposal::Whole,
            (_, Some(share)) => Proposal::Share(share),
            _ => Proposal::None,
        },
    }
}

fn exact_percent(share: Decimal, base: Decimal) -> Option<Decimal> {
    if base <= Decimal::ZERO || share <= Decimal::ZERO || share > base {
        return None;
    }
    let ticks = (share * Decimal::from(1_000_000)) / base;
    if ticks.fract() != Decimal::ZERO {
        return None;
    }
    let percent = (ticks / Decimal::from(10_000)).normalize();
    if percent.scale() > 4 || percent <= Decimal::ZERO || percent > Decimal::ONE_HUNDRED {
        return None;
    }
    let back = (base * percent / Decimal::ONE_HUNDRED).round_dp(3);
    if back != share.round_dp(3) {
        return None;
    }
    Some(percent)
}

fn in_auto(doc: &CatalogDoc, client: Uuid, exclude_drafts: bool) -> bool {
    if doc.customer_organization_id != Some(client) {
        return false;
    }
    let posted = matches!(
        (doc.kind.as_str(), doc.state.as_str()),
        ("sales_invoice", "issued") | ("supplier_bill" | "direct_expense", "posted")
    );
    if posted {
        return true;
    }
    !exclude_drafts && doc.state == "draft"
}

fn posted_like(doc: &CatalogDoc) -> bool {
    matches!(
        (doc.kind.as_str(), doc.state.as_str()),
        ("sales_invoice", "issued") | ("supplier_bill" | "direct_expense", "posted")
    )
}

fn find_customer_ok(doc: &CatalogDoc, client: Option<Uuid>) -> bool {
    if doc.kind == "sales_invoice" {
        return client.is_some() && doc.customer_organization_id == client;
    }
    doc.customer_organization_id == client || doc.customer_organization_id.is_none()
}

fn text_hit(doc: &CatalogDoc, needle: &str) -> bool {
    doc.document_number.to_ascii_lowercase().contains(needle)
        || doc
            .references
            .iter()
            .any(|value| value.to_ascii_lowercase().contains(needle))
        || doc.customer_name.to_lowercase().contains(needle)
        || doc.payee_name.to_lowercase().contains(needle)
}

fn kind_ok(doc: &CatalogDoc, row: &InputRow) -> bool {
    row.document_kind
        .as_ref()
        .map(|kind| kind == &doc.kind)
        .unwrap_or(true)
}

fn payee_ok(doc: &CatalogDoc, row: &InputRow) -> bool {
    row.source_payee.trim().is_empty() || same_text(&doc.payee_name, &row.source_payee)
}

fn identifier_ok(doc: &CatalogDoc, row: &InputRow) -> bool {
    (!row.source_reference.trim().is_empty() && token_hit(doc, &row.source_reference))
        || (!row.source_number.trim().is_empty() && token_hit(doc, &row.source_number))
}

fn token_hit(doc: &CatalogDoc, token: &str) -> bool {
    same_text(&doc.document_number, token)
        || doc.references.iter().any(|value| same_text(value, token))
}

fn fields_agree(doc: &CatalogDoc, row: &InputRow) -> bool {
    if !kind_ok(doc, row) || !payee_ok(doc, row) {
        return false;
    }
    let Some(date) = row.source_date.as_deref() else {
        return false;
    };
    if doc.date != date {
        return false;
    }
    let currency = row.source_currency.as_deref().unwrap_or("BHD");
    if !doc.currency.eq_ignore_ascii_case(currency) {
        return false;
    }
    if let Some(total) = row.document_total {
        if doc.match_total.round_dp(3) != total.round_dp(3) {
            return false;
        }
    } else if row.amount_role.as_deref() != Some("project_allocation") {
        return false;
    }
    if !row.source_customer.trim().is_empty()
        && !same_text(&doc.customer_name, &row.source_customer)
    {
        return false;
    }
    true
}

fn same_text(left: &str, right: &str) -> bool {
    let left = left.trim();
    let right = right.trim();
    !left.is_empty() && left.eq_ignore_ascii_case(right)
}

fn same_percent(left: &str, right: &str) -> bool {
    Decimal::from_str(left.trim()).ok() == Decimal::from_str(right.trim()).ok()
}

fn money(value: Decimal) -> String {
    value.round_dp(3).to_string()
}

fn percent_text(value: Decimal) -> String {
    value.normalize().to_string()
}

fn parse_money(value: &str) -> Decimal {
    Decimal::from_str(value.trim()).unwrap_or(Decimal::ZERO)
}

fn row_ignored(row: &InputRow) -> bool {
    row.source_reference.trim().is_empty()
        && row.source_number.trim().is_empty()
        && row.date_text.trim().is_empty()
        && row.document_total.is_none()
        && row.project_allocation.is_none()
        && row.amount_text.is_none()
        && row.date_problem.is_none()
        && row.amount_problem.is_none()
        && row.source_payee.trim().is_empty()
        && row.source_customer.trim().is_empty()
}

fn canonical_kind(value: &str) -> Option<String> {
    match value.trim().to_ascii_lowercase().as_str() {
        "" => None,
        "sales_invoice" | "invoice" | "customer_invoice" => Some("sales_invoice".to_owned()),
        "supplier_bill" | "bill" => Some("supplier_bill".to_owned()),
        "direct_expense" | "expense" => Some("direct_expense".to_owned()),
        other => Some(other.to_owned()),
    }
}

fn canonical_role(value: &str) -> Option<String> {
    match value.trim().to_ascii_lowercase().as_str() {
        "" | "unspecified" | "null" => None,
        "whole_document" | "allocate_whole_document" => Some("whole_document".to_owned()),
        "document_total" => Some("document_total".to_owned()),
        "project_allocation" => Some("project_allocation".to_owned()),
        _ => Some("invalid".to_owned()),
    }
}

fn input_from_json(row: PreviewRow, index: usize, default_role: Option<&str>) -> InputRow {
    let locator = row.locator.as_ref();
    let single = row.project_allocation.trim().is_empty() && !row.source_amount.trim().is_empty();
    build_row(
        if row.client_row_id.trim().is_empty() {
            format!("{}", index + 1)
        } else {
            row.client_row_id
        },
        Locator {
            sheet: locator
                .and_then(|item| item.sheet.clone())
                .unwrap_or_else(|| "rows".to_owned()),
            row: locator
                .and_then(|item| item.row)
                .unwrap_or((index + 1) as i64),
            page: locator.and_then(|item| item.page),
        },
        row.document_kind.as_deref().and_then(canonical_kind),
        row.source_reference,
        row.source_number,
        row.source_date,
        row.source_currency,
        row.source_amount,
        row.project_allocation,
        row.source_payee,
        row.source_customer,
        row.amount_role
            .as_deref()
            .and_then(canonical_role)
            .or_else(|| default_role.map(str::to_owned)),
        single,
    )
}

async fn read_multipart(
    request: Request,
    state: &ApiState,
) -> Result<(bool, Option<String>, Vec<InputRow>), ApiError> {
    let mut multipart = Multipart::from_request(request, state)
        .await
        .map_err(|_| ApiError::InvalidRequest)?;
    let mut exclude_drafts = true;
    let mut amount_role = None;
    let mut file_name = String::new();
    let mut file_bytes = None;
    while let Some(field) = multipart
        .next_field()
        .await
        .map_err(|_| ApiError::InvalidRequest)?
    {
        match field.name() {
            Some("exclude_drafts") => {
                let text = field.text().await.map_err(|_| ApiError::InvalidRequest)?;
                exclude_drafts = !matches!(text.trim(), "false" | "0");
            }
            Some("amount_role") => {
                let text = field.text().await.map_err(|_| ApiError::InvalidRequest)?;
                amount_role = canonical_role(&text);
            }
            Some("file") => {
                file_name = field.file_name().unwrap_or("upload").to_owned();
                file_bytes = Some(field.bytes().await.map_err(|_| ApiError::InvalidRequest)?);
            }
            _ => {}
        }
    }
    let bytes = file_bytes.ok_or(ApiError::InvalidRequest)?;
    let parsed = import_parse::parse_upload(&file_name, &bytes, &ParseOptions::default())
        .map_err(|_| ApiError::InvalidRequest)?;
    Ok((
        exclude_drafts,
        amount_role.clone(),
        rows_from_parsed(&parsed, amount_role.as_deref()),
    ))
}

fn rows_from_parsed(parsed: &ParsedFile, default_role: Option<&str>) -> Vec<InputRow> {
    let mut rows = Vec::new();
    for sheet in &parsed.sheets {
        if table_header(sheet).is_some() {
            rows.extend(table_rows(sheet, default_role));
        } else {
            rows.extend(labeled_rows(sheet, default_role));
        }
    }
    rows
}

fn table_header(sheet: &Sheet) -> Option<usize> {
    sheet.rows.iter().position(|row| {
        row.cells
            .iter()
            .filter(|cell| header_key(&cell.value).is_some())
            .count()
            >= 2
    })
}

fn table_rows(sheet: &Sheet, default_role: Option<&str>) -> Vec<InputRow> {
    let Some(header_at) = table_header(sheet) else {
        return Vec::new();
    };
    let headers: Vec<Option<&str>> = sheet.rows[header_at]
        .cells
        .iter()
        .map(|cell| header_key(&cell.value))
        .collect();
    let page = page_of(&sheet.name);
    let mut out = Vec::new();
    for row in sheet.rows.iter().skip(header_at + 1) {
        if row.hidden {
            continue;
        }
        let mut values: HashMap<&str, String> = HashMap::new();
        for (index, cell) in row.cells.iter().enumerate() {
            let Some(key) = headers.get(index).copied().flatten() else {
                continue;
            };
            if !cell.value.trim().is_empty() {
                values.insert(key, cell.value.trim().to_owned());
            }
        }
        if values.is_empty() || repeated_header(&values) || subtotal_row(&values) {
            continue;
        }
        out.push(row_from_map(
            values,
            format!("{}:{}", sheet.name, row.number),
            Locator {
                sheet: sheet.name.clone(),
                row: row.number as i64,
                page,
            },
            default_role,
        ));
    }
    out
}

fn labeled_rows(sheet: &Sheet, default_role: Option<&str>) -> Vec<InputRow> {
    let page = page_of(&sheet.name);
    let mut current: HashMap<&str, String> = HashMap::new();
    let mut start = 1i64;
    let mut out = Vec::new();
    for row in &sheet.rows {
        let text = row
            .cells
            .iter()
            .map(|cell| cell.value.trim())
            .filter(|value| !value.is_empty())
            .collect::<Vec<_>>()
            .join(" ");
        if text.is_empty() {
            push_labeled(
                &mut out,
                &mut current,
                &sheet.name,
                start,
                page,
                default_role,
            );
            continue;
        }
        let Some((key, value)) = split_label(&text) else {
            continue;
        };
        if current.contains_key(key) {
            push_labeled(
                &mut out,
                &mut current,
                &sheet.name,
                start,
                page,
                default_role,
            );
            start = row.number as i64;
        }
        if current.is_empty() {
            start = row.number as i64;
        }
        current.insert(key, value);
    }
    push_labeled(
        &mut out,
        &mut current,
        &sheet.name,
        start,
        page,
        default_role,
    );
    out
}

fn push_labeled(
    out: &mut Vec<InputRow>,
    current: &mut HashMap<&str, String>,
    sheet: &str,
    start: i64,
    page: Option<i64>,
    default_role: Option<&str>,
) {
    if current.is_empty() || subtotal_row(current) {
        current.clear();
        return;
    }
    out.push(row_from_map(
        std::mem::take(current),
        format!("{sheet}:{start}"),
        Locator {
            sheet: sheet.to_owned(),
            row: start,
            page,
        },
        default_role,
    ));
}

fn split_label(text: &str) -> Option<(&'static str, String)> {
    let (left, right) = text.split_once([' ', ':', '\t'])?;
    let key = header_key(left)?;
    let value = right.trim().trim_start_matches(':').trim().to_owned();
    if value.is_empty() {
        return None;
    }
    Some((key, clean_party(key, &value)))
}

fn clean_party(key: &str, value: &str) -> String {
    if matches!(key, "payee" | "customer") && value.to_ascii_lowercase().contains(" is not ") {
        return String::new();
    }
    value.to_owned()
}

fn page_of(name: &str) -> Option<i64> {
    name.strip_prefix("Page ")
        .and_then(|rest| rest.trim().parse().ok())
}

fn header_key(value: &str) -> Option<&'static str> {
    match value
        .trim()
        .to_ascii_lowercase()
        .replace([' ', '-'], "_")
        .as_str()
    {
        "document_type" | "document_kind" | "kind" => Some("kind"),
        "original_reference" | "source_reference" | "reference" => Some("reference"),
        "internal_number" | "document_number" | "source_number" | "zoom_number" => Some("number"),
        "document_date" | "source_date" | "date" | "invoice_date" | "bill_date"
        | "expense_date" => Some("date"),
        "currency" | "source_currency" => Some("currency"),
        "payee" | "source_payee" | "supplier" | "supplier_name" => Some("payee"),
        "customer" | "source_customer" | "client" => Some("customer"),
        "document_total" | "total" => Some("document_total"),
        "project_allocation_amount" | "project_allocation" | "allocation_amount" => {
            Some("project_allocation")
        }
        "amount" => Some("amount"),
        "amount_meaning" | "amount_role" => Some("amount_role"),
        "client_row_id" => Some("client_row_id"),
        _ => None,
    }
}

fn repeated_header(values: &HashMap<&str, String>) -> bool {
    values.values().all(|value| header_key(value).is_some())
}

fn subtotal_row(values: &HashMap<&str, String>) -> bool {
    let no_identity = !values.contains_key("reference") && !values.contains_key("number");
    let label = values.values().any(|value| {
        matches!(
            value.trim().to_ascii_lowercase().as_str(),
            "total" | "subtotal" | "grand total"
        )
    });
    no_identity && label
}

fn row_from_map(
    values: HashMap<&str, String>,
    fallback_id: String,
    locator: Locator,
    default_role: Option<&str>,
) -> InputRow {
    let client_row_id = values
        .get("client_row_id")
        .cloned()
        .filter(|value| !value.trim().is_empty())
        .unwrap_or(fallback_id);
    let role = values
        .get("amount_role")
        .map(|value| canonical_role(value))
        .unwrap_or_else(|| default_role.map(str::to_owned));
    let has_total = values.contains_key("document_total");
    let has_share = values.contains_key("project_allocation");
    let has_amount = values.contains_key("amount");
    let single = has_amount && !has_total && !has_share;
    let (total_text, share_text) = if has_total || has_share {
        (
            values.get("document_total").cloned().unwrap_or_default(),
            values
                .get("project_allocation")
                .cloned()
                .unwrap_or_default(),
        )
    } else if single {
        let amount = values.get("amount").cloned().unwrap_or_default();
        match role.as_deref() {
            Some("project_allocation") => (String::new(), amount),
            Some("whole_document") | Some("document_total") => (amount, String::new()),
            _ => (amount, String::new()),
        }
    } else {
        (String::new(), String::new())
    };
    let single_flag = single && role.is_none();
    build_row(
        client_row_id,
        locator,
        values.get("kind").and_then(|value| canonical_kind(value)),
        values.get("reference").cloned().unwrap_or_default(),
        values.get("number").cloned().unwrap_or_default(),
        values.get("date").cloned().unwrap_or_default(),
        values.get("currency").cloned().unwrap_or_default(),
        total_text,
        share_text,
        clean_party(
            "payee",
            values.get("payee").map(String::as_str).unwrap_or(""),
        ),
        clean_party(
            "customer",
            values.get("customer").map(String::as_str).unwrap_or(""),
        ),
        role,
        single_flag,
    )
}

fn build_row(
    client_row_id: String,
    locator: Locator,
    document_kind: Option<String>,
    source_reference: String,
    source_number: String,
    source_date: String,
    source_currency: String,
    source_amount: String,
    project_allocation: String,
    source_payee: String,
    source_customer: String,
    amount_role: Option<String>,
    single_amount: bool,
) -> InputRow {
    let (source_date, date_text, date_problem) = read_row_date(&source_date);
    let (source_currency, currency_problem) = read_row_currency(&source_currency);
    let (mut document_total, total_problem) = read_row_amount(&source_amount);
    let (share, share_problem) = read_row_amount(&project_allocation);
    let amount_problem = total_problem.or(share_problem);
    let amount_text = document_total.or(share).map(money).or_else(|| {
        let text = source_amount.trim();
        if text.is_empty() {
            None
        } else {
            Some(text.to_owned())
        }
    });
    let mut amount_role = amount_role;
    let mut project_allocation = share;
    if amount_role.is_none() && !single_amount {
        if let (Some(total), Some(share)) = (document_total, project_allocation) {
            amount_role = Some(
                if share.round_dp(3) == total.round_dp(3) {
                    "whole_document"
                } else {
                    "project_allocation"
                }
                .to_owned(),
            );
        }
    }
    if amount_role.as_deref() == Some("project_allocation") && project_allocation.is_none() {
        project_allocation = document_total;
        if single_amount {
            document_total = None;
        }
    }
    if amount_role.as_deref() == Some("whole_document") {
        project_allocation = document_total.or(project_allocation);
    }
    if amount_role.as_deref() == Some("document_total") {
        project_allocation = None;
    }
    InputRow {
        client_row_id,
        locator,
        document_kind,
        source_reference: source_reference.trim().to_owned(),
        source_number: source_number.trim().to_owned(),
        source_date,
        date_text,
        date_problem,
        source_currency,
        currency_problem,
        document_total,
        project_allocation,
        amount_text,
        amount_problem,
        amount_role,
        single_amount,
        source_payee: source_payee.trim().to_owned(),
        source_customer: source_customer.trim().to_owned(),
    }
}

fn read_row_date(value: &str) -> (Option<String>, String, Option<&'static str>) {
    let trimmed = value.trim();
    if trimmed.is_empty() {
        return (None, String::new(), None);
    }
    match import_parse::read_date(trimmed, None, CellKind::Text) {
        Ok(read) => (Some(read.iso.clone()), read.iso, None),
        Err(error) if error.code == "ambiguous_date" => {
            (None, trimmed.to_owned(), Some("ambiguous_date"))
        }
        Err(_) => (None, trimmed.to_owned(), Some("ambiguous_date")),
    }
}

fn read_row_currency(value: &str) -> (Option<String>, Option<&'static str>) {
    let trimmed = value.trim();
    if trimmed.is_empty() {
        return (None, None);
    }
    let letters: String = trimmed
        .chars()
        .filter(|character| character.is_ascii_alphabetic())
        .flat_map(|character| character.to_uppercase())
        .collect();
    if letters.len() == 3
        && letters
            .chars()
            .all(|character| character.is_ascii_uppercase())
    {
        (Some(letters), None)
    } else {
        (None, Some("ambiguous_currency"))
    }
}

fn read_row_amount(value: &str) -> (Option<Decimal>, Option<&'static str>) {
    let trimmed = value.trim();
    if trimmed.is_empty() {
        return (None, None);
    }
    match import_parse::read_amount(trimmed, '.', ',') {
        Ok(read) => match Decimal::from_str(&read.canonical) {
            Ok(amount) if amount > Decimal::ZERO => (Some(amount), None),
            _ => (None, Some("unreadable_amount")),
        },
        Err(_) => (None, Some("unreadable_amount")),
    }
}
