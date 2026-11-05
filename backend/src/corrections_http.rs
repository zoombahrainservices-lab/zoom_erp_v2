use axum::extract::{Path, Query, State};
use axum::http::{HeaderValue, StatusCode, header};
use axum::response::IntoResponse;
use axum::routing::{get, post};
use axum::{Json, Router};
use serde::Deserialize;
use uuid::Uuid;

use crate::access::{self, AccessError, Scope, View};
use crate::corrections::{self, LineInput, RefundInput};
use crate::extract::CurrentAccount;
use crate::ledger::LedgerError;
use crate::state::ApiState;

pub fn routes() -> Router<ApiState> {
    Router::new()
        .route(
            "/companies/{company_id}/customer-corrections",
            get(list_customer).post(post_customer),
        )
        .route(
            "/companies/{company_id}/customer-corrections/{correction_id}",
            get(get_customer),
        )
        .route(
            "/companies/{company_id}/customer-corrections/{correction_id}/allocate",
            post(allocate_customer),
        )
        .route(
            "/companies/{company_id}/customer-corrections/{correction_id}/reverse",
            post(reverse_customer),
        )
        .route(
            "/companies/{company_id}/customer-corrections/{correction_id}/pdf",
            get(customer_pdf),
        )
        .route(
            "/companies/{company_id}/customer-refunds",
            post(post_customer_refund),
        )
        .route(
            "/companies/{company_id}/customer-refunds/{refund_id}/reverse",
            post(reverse_customer_refund),
        )
        .route(
            "/companies/{company_id}/customer-refunds/{refund_id}/pdf",
            get(customer_refund_pdf),
        )
        .route(
            "/companies/{company_id}/customer-charges/{correction_id}/apply-receipt",
            post(apply_customer_receipt),
        )
        .route(
            "/companies/{company_id}/supplier-corrections",
            get(list_supplier).post(post_supplier),
        )
        .route(
            "/companies/{company_id}/supplier-corrections/{correction_id}",
            get(get_supplier),
        )
        .route(
            "/companies/{company_id}/supplier-corrections/{correction_id}/allocate",
            post(allocate_supplier),
        )
        .route(
            "/companies/{company_id}/supplier-corrections/{correction_id}/reverse",
            post(reverse_supplier),
        )
        .route(
            "/companies/{company_id}/supplier-corrections/{correction_id}/pdf",
            get(supplier_pdf),
        )
        .route(
            "/companies/{company_id}/supplier-refunds",
            post(post_supplier_refund),
        )
        .route(
            "/companies/{company_id}/supplier-refunds/{refund_id}/reverse",
            post(reverse_supplier_refund),
        )
        .route(
            "/companies/{company_id}/supplier-refunds/{refund_id}/pdf",
            get(supplier_refund_pdf),
        )
        .route(
            "/companies/{company_id}/supplier-charges/{correction_id}/apply-payment",
            post(apply_supplier_payment),
        )
}

async fn list_customer(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<ViewQuery>,
) -> Result<Json<serde_json::Value>, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let (filter, _) = scope.report_filter(View::parse(query.vertical.as_deref())?)?;
    let corrections = corrections::list_customer(&state.pool, company_id, &filter).await?;
    Ok(Json(serde_json::json!({ "corrections": corrections })))
}

async fn post_customer(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<CorrectionBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<corrections::Correction>, HttpError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    ensure_writable(&state, &scope, "invoice", body.source_id).await?;
    Ok(Json(
        corrections::post_customer(
            &state.pool,
            company_id,
            &account.token_hash,
            &body.idempotency_key,
            body.source_id,
            &body.kind,
            &body.correction_date,
            body.reference.as_deref().unwrap_or(""),
            body.description.as_deref().unwrap_or(""),
            &body.lines(),
        )
        .await?,
    ))
}

async fn get_customer(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, correction_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<corrections::Correction>, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    ensure_visible(&state, &scope, "customer_correction", correction_id).await?;
    Ok(Json(
        corrections::customer(&state.pool, company_id, correction_id).await?,
    ))
}

async fn allocate_customer(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, correction_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<AllocateBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<corrections::Correction>, HttpError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    ensure_writable(&state, &scope, "customer_correction", correction_id).await?;
    ensure_writable(&state, &scope, "invoice", body.target_id).await?;
    Ok(Json(
        corrections::allocate_customer(
            &state.pool,
            company_id,
            &account.token_hash,
            correction_id,
            &body.idempotency_key,
            &body.allocation_date,
            body.target_id,
            &body.amount,
        )
        .await?,
    ))
}

async fn reverse_customer(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, correction_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<ReverseBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<corrections::Correction>, HttpError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    ensure_writable(&state, &scope, "customer_correction", correction_id).await?;
    Ok(Json(
        corrections::reverse_customer(
            &state.pool,
            company_id,
            &account.token_hash,
            correction_id,
            &body.idempotency_key,
            &body.reversal_date,
            &body.reason,
        )
        .await?,
    ))
}

async fn customer_pdf(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, correction_id)): Path<(Uuid, Uuid)>,
) -> Result<axum::response::Response, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    ensure_visible(&state, &scope, "customer_correction", correction_id).await?;
    let document = corrections::customer(&state.pool, company_id, correction_id).await?;
    Ok(pdf_response(
        corrections::pdf(&document),
        &format!("{}.pdf", document.document_number),
    ))
}

async fn post_customer_refund(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<RefundBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<corrections::Refund>, HttpError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    for application in &body.applications {
        if let Some(id) = application.correction_id {
            ensure_writable(&state, &scope, "customer_correction", id).await?;
        }
        if let Some(id) = application.advance_id {
            ensure_writable(&state, &scope, "receipt", id).await?;
        }
    }
    Ok(Json(
        corrections::refund_customer(
            &state.pool,
            company_id,
            &account.token_hash,
            &body.idempotency_key,
            body.organization_id,
            &body.refund_date,
            body.cash_account_id,
            body.reference.as_deref().unwrap_or(""),
            body.description.as_deref().unwrap_or(""),
            &body.applications(),
        )
        .await?,
    ))
}

async fn reverse_customer_refund(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, refund_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<ReverseBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<corrections::Refund>, HttpError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    ensure_writable(&state, &scope, "customer_refund", refund_id).await?;
    Ok(Json(
        corrections::reverse_customer_refund(
            &state.pool,
            company_id,
            &account.token_hash,
            refund_id,
            &body.idempotency_key,
            &body.reversal_date,
            &body.reason,
        )
        .await?,
    ))
}

async fn customer_refund_pdf(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, refund_id)): Path<(Uuid, Uuid)>,
) -> Result<axum::response::Response, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    ensure_visible(&state, &scope, "customer_refund", refund_id).await?;
    let loaded = corrections::customer_refund(&state.pool, company_id, refund_id).await?;
    Ok(pdf_response(
        corrections::refund_pdf(&loaded),
        &format!("{}.pdf", loaded.document_number),
    ))
}

async fn apply_customer_receipt(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, correction_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<ApplyBody>, axum::extract::rejection::JsonRejection>,
) -> Result<StatusCode, HttpError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    ensure_writable(&state, &scope, "customer_correction", correction_id).await?;
    ensure_writable(&state, &scope, "receipt", body.advance_id).await?;
    corrections::apply_customer_receipt(
        &state.pool,
        company_id,
        &account.token_hash,
        body.advance_id,
        &body.idempotency_key,
        &body.allocation_date,
        correction_id,
        &body.amount,
    )
    .await?;
    Ok(StatusCode::NO_CONTENT)
}

async fn list_supplier(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<ViewQuery>,
) -> Result<Json<serde_json::Value>, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let (filter, _) = scope.report_filter(View::parse(query.vertical.as_deref())?)?;
    let corrections = corrections::list_supplier(&state.pool, company_id, &filter).await?;
    Ok(Json(serde_json::json!({ "corrections": corrections })))
}

async fn post_supplier(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<CorrectionBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<corrections::Correction>, HttpError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    ensure_writable(&state, &scope, "bill", body.source_id).await?;
    Ok(Json(
        corrections::post_supplier(
            &state.pool,
            company_id,
            &account.token_hash,
            &body.idempotency_key,
            body.source_id,
            &body.kind,
            &body.correction_date,
            body.reference.as_deref().unwrap_or(""),
            body.description.as_deref().unwrap_or(""),
            &body.lines(),
        )
        .await?,
    ))
}

async fn get_supplier(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, correction_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<corrections::Correction>, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    ensure_visible(&state, &scope, "supplier_correction", correction_id).await?;
    Ok(Json(
        corrections::supplier(&state.pool, company_id, correction_id).await?,
    ))
}

async fn allocate_supplier(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, correction_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<AllocateBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<corrections::Correction>, HttpError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    ensure_writable(&state, &scope, "supplier_correction", correction_id).await?;
    ensure_writable(&state, &scope, "bill", body.target_id).await?;
    Ok(Json(
        corrections::allocate_supplier(
            &state.pool,
            company_id,
            &account.token_hash,
            correction_id,
            &body.idempotency_key,
            &body.allocation_date,
            body.target_id,
            &body.amount,
        )
        .await?,
    ))
}

async fn reverse_supplier(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, correction_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<ReverseBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<corrections::Correction>, HttpError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    ensure_writable(&state, &scope, "supplier_correction", correction_id).await?;
    Ok(Json(
        corrections::reverse_supplier(
            &state.pool,
            company_id,
            &account.token_hash,
            correction_id,
            &body.idempotency_key,
            &body.reversal_date,
            &body.reason,
        )
        .await?,
    ))
}

async fn supplier_pdf(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, correction_id)): Path<(Uuid, Uuid)>,
) -> Result<axum::response::Response, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    ensure_visible(&state, &scope, "supplier_correction", correction_id).await?;
    let document = corrections::supplier(&state.pool, company_id, correction_id).await?;
    Ok(pdf_response(
        corrections::pdf(&document),
        &format!("{}.pdf", document.document_number),
    ))
}

async fn post_supplier_refund(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<RefundBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<corrections::Refund>, HttpError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    for application in &body.applications {
        if let Some(id) = application.correction_id {
            ensure_writable(&state, &scope, "supplier_correction", id).await?;
        }
        if let Some(id) = application.advance_id {
            ensure_writable(&state, &scope, "payment", id).await?;
        }
    }
    Ok(Json(
        corrections::refund_supplier(
            &state.pool,
            company_id,
            &account.token_hash,
            &body.idempotency_key,
            body.organization_id,
            &body.refund_date,
            body.cash_account_id,
            body.reference.as_deref().unwrap_or(""),
            body.description.as_deref().unwrap_or(""),
            &body.applications(),
        )
        .await?,
    ))
}

async fn reverse_supplier_refund(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, refund_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<ReverseBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<corrections::Refund>, HttpError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    ensure_writable(&state, &scope, "supplier_refund", refund_id).await?;
    Ok(Json(
        corrections::reverse_supplier_refund(
            &state.pool,
            company_id,
            &account.token_hash,
            refund_id,
            &body.idempotency_key,
            &body.reversal_date,
            &body.reason,
        )
        .await?,
    ))
}

async fn supplier_refund_pdf(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, refund_id)): Path<(Uuid, Uuid)>,
) -> Result<axum::response::Response, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    ensure_visible(&state, &scope, "supplier_refund", refund_id).await?;
    let loaded = corrections::supplier_refund(&state.pool, company_id, refund_id).await?;
    Ok(pdf_response(
        corrections::refund_pdf(&loaded),
        &format!("{}.pdf", loaded.document_number),
    ))
}

async fn apply_supplier_payment(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, correction_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<ApplyBody>, axum::extract::rejection::JsonRejection>,
) -> Result<StatusCode, HttpError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    ensure_writable(&state, &scope, "supplier_correction", correction_id).await?;
    ensure_writable(&state, &scope, "payment", body.advance_id).await?;
    corrections::apply_supplier_payment(
        &state.pool,
        company_id,
        &account.token_hash,
        body.advance_id,
        &body.idempotency_key,
        &body.allocation_date,
        correction_id,
        &body.amount,
    )
    .await?;
    Ok(StatusCode::NO_CONTENT)
}

async fn authorize(
    state: &ApiState,
    account: &crate::session::Account,
    company_id: Uuid,
    permission: &str,
) -> Result<Scope, HttpError> {
    Ok(access::scope(&state.pool, account.id, company_id, permission).await?)
}

async fn ensure_visible(
    state: &ApiState,
    scope: &Scope,
    kind: &str,
    document_id: Uuid,
) -> Result<(), HttpError> {
    let vertical =
        corrections::source_vertical(&state.pool, scope.company_id, kind, document_id).await?;
    scope.require_visible(vertical)?;
    Ok(())
}

async fn ensure_writable(
    state: &ApiState,
    scope: &Scope,
    kind: &str,
    document_id: Uuid,
) -> Result<(), HttpError> {
    let vertical =
        corrections::source_vertical(&state.pool, scope.company_id, kind, document_id).await?;
    scope.require_visible(vertical)?;
    scope.require_writable(&state.pool, vertical).await?;
    Ok(())
}

fn pdf_response(bytes: Vec<u8>, filename: &str) -> axum::response::Response {
    let disposition = format!("attachment; filename=\"{filename}\"");
    (
        [
            (
                header::CONTENT_TYPE,
                HeaderValue::from_static("application/pdf"),
            ),
            (
                header::CONTENT_DISPOSITION,
                HeaderValue::from_str(&disposition)
                    .unwrap_or(HeaderValue::from_static("attachment")),
            ),
        ],
        bytes,
    )
        .into_response()
}

#[derive(Deserialize)]
struct ViewQuery {
    vertical: Option<String>,
}

#[derive(Deserialize)]
struct CorrectionBody {
    idempotency_key: String,
    source_id: Uuid,
    kind: String,
    correction_date: String,
    reference: Option<String>,
    description: Option<String>,
    lines: Vec<LineBody>,
}

impl CorrectionBody {
    fn lines(&self) -> Vec<LineInput> {
        self.lines
            .iter()
            .map(|line| LineInput {
                line_number: line.line_number,
                basis: line.basis.clone(),
                quantity: line.quantity.clone().unwrap_or_default(),
                net_amount: line.net_amount.clone().unwrap_or_default(),
            })
            .collect()
    }
}

#[derive(Deserialize)]
struct LineBody {
    line_number: i32,
    basis: String,
    quantity: Option<String>,
    net_amount: Option<String>,
}

#[derive(Deserialize)]
struct AllocateBody {
    idempotency_key: String,
    allocation_date: String,
    target_id: Uuid,
    amount: String,
}

#[derive(Deserialize)]
struct ReverseBody {
    idempotency_key: String,
    reversal_date: String,
    reason: String,
}

#[derive(Deserialize)]
struct RefundBody {
    idempotency_key: String,
    organization_id: Uuid,
    refund_date: String,
    cash_account_id: Uuid,
    reference: Option<String>,
    description: Option<String>,
    applications: Vec<ApplicationBody>,
}

impl RefundBody {
    fn applications(&self) -> Vec<RefundInput> {
        self.applications
            .iter()
            .map(|row| RefundInput {
                correction_id: row.correction_id,
                advance_id: row.advance_id,
                amount: row.amount.clone(),
            })
            .collect()
    }
}

#[derive(Deserialize)]
struct ApplicationBody {
    correction_id: Option<Uuid>,
    advance_id: Option<Uuid>,
    amount: String,
}

#[derive(Deserialize)]
struct ApplyBody {
    idempotency_key: String,
    allocation_date: String,
    advance_id: Uuid,
    amount: String,
}

enum HttpError {
    InvalidRequest,
    NotFound,
    Unavailable,
    Validation {
        code: &'static str,
        message: &'static str,
    },
    Conflict {
        code: &'static str,
        message: &'static str,
    },
    Field {
        conflict: bool,
        code: &'static str,
        message: &'static str,
        field: String,
    },
    Denied {
        code: &'static str,
        message: &'static str,
    },
}

impl From<LedgerError> for HttpError {
    fn from(error: LedgerError) -> Self {
        match error {
            LedgerError::NotFound => Self::NotFound,
            LedgerError::Unavailable => Self::Unavailable,
            LedgerError::Validation(code, message) => Self::Validation { code, message },
            LedgerError::Conflict(code, message) => Self::Conflict { code, message },
            LedgerError::Field {
                conflict,
                code,
                message,
                field,
            } => Self::Field {
                conflict,
                code,
                message,
                field,
            },
        }
    }
}

impl From<AccessError> for HttpError {
    fn from(error: AccessError) -> Self {
        match error {
            AccessError::NotFound => Self::NotFound,
            AccessError::Unavailable => Self::Unavailable,
            AccessError::InvalidView => Self::Validation {
                code: error.code(),
                message: error.message(),
            },
            _ => Self::Denied {
                code: error.code(),
                message: error.message(),
            },
        }
    }
}

impl IntoResponse for HttpError {
    fn into_response(self) -> axum::response::Response {
        let (status, body) = match self {
            Self::InvalidRequest => (
                StatusCode::BAD_REQUEST,
                serde_json::json!({"error": "invalid_request"}),
            ),
            Self::NotFound => (
                StatusCode::NOT_FOUND,
                serde_json::json!({"error": "not_found"}),
            ),
            Self::Unavailable => (
                StatusCode::SERVICE_UNAVAILABLE,
                serde_json::json!({"error": "database_unavailable"}),
            ),
            Self::Validation { code, message } => (
                StatusCode::UNPROCESSABLE_ENTITY,
                serde_json::json!({"error": code, "message": message}),
            ),
            Self::Field {
                conflict,
                code,
                message,
                field,
            } => (
                if conflict {
                    StatusCode::CONFLICT
                } else {
                    StatusCode::UNPROCESSABLE_ENTITY
                },
                serde_json::json!({"error": code, "message": message, "field": field}),
            ),
            Self::Conflict { code, message } => (
                StatusCode::CONFLICT,
                serde_json::json!({"error": code, "message": message}),
            ),
            Self::Denied { code, message } => (
                StatusCode::FORBIDDEN,
                serde_json::json!({"error": code, "message": message}),
            ),
        };
        (status, Json(body)).into_response()
    }
}
