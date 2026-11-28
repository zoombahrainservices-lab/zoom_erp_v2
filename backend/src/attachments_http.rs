use std::sync::Arc;

use axum::body::Body;
use axum::extract::{DefaultBodyLimit, Multipart, Path, State};
use axum::http::{HeaderMap, HeaderValue, header};
use axum::response::IntoResponse;
use axum::routing::{get, post};
use axum::{Json, Router};
use serde::Deserialize;
use serde_json::json;
use tokio::io::AsyncWriteExt;
use tokio_util::io::ReaderStream;
use uuid::Uuid;

use crate::access::{self, AccessError, Scope};
use crate::attachments::{self, AttachmentStore, PaymentRequest};
use crate::extract::CurrentAccount;
use crate::ledger::LedgerError;
use crate::state::ApiState;

pub fn routes() -> Router<ApiState> {
    Router::new()
        .route(
            "/companies/{company_id}/documents/{source_kind}/{source_id}/attachments",
            get(list_attachments).post(upload_attachment),
        )
        .route(
            "/companies/{company_id}/attachments/{attachment_id}/content",
            get(download_attachment),
        )
        .route(
            "/companies/{company_id}/attachments/{attachment_id}/link",
            post(link_attachment),
        )
        .route(
            "/companies/{company_id}/attachments/{attachment_id}/review",
            post(review_attachment),
        )
        .route(
            "/companies/{company_id}/attachments/{attachment_id}/archive",
            post(archive_attachment),
        )
        .route(
            "/companies/{company_id}/attachments/{attachment_id}/replacement",
            post(replace_attachment),
        )
        .route(
            "/companies/{company_id}/attachments/{attachment_id}/import-stored",
            post(import_attachment),
        )
        .route(
            "/companies/{company_id}/attachments/{attachment_id}/record-payment",
            post(record_payment),
        )
        .layer(DefaultBodyLimit::max(21 * 1024 * 1024))
}

async fn list_attachments(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, source_kind, source_id)): Path<(Uuid, String, Uuid)>,
) -> Result<Json<serde_json::Value>, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let kind = attachments::source_kind(&source_kind)?;
    require_parent(&state, &scope, account.id, kind, source_id, false).await?;
    let attachments =
        attachments::list_for_document(&state.pool, company_id, kind, source_id).await?;
    Ok(Json(json!({ "attachments": attachments })))
}

async fn upload_attachment(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, source_kind, source_id)): Path<(Uuid, String, Uuid)>,
    multipart: Multipart,
) -> Result<Json<attachments::UploadResult>, HttpError> {
    let _permit = state
        .uploads
        .clone()
        .try_acquire_owned()
        .map_err(|_| HttpError::Busy)?;
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let kind = attachments::source_kind(&source_kind)?;
    require_parent(&state, &scope, account.id, kind, source_id, true).await?;
    let upload = receive_upload(&state.files, multipart, state.max_attachment_bytes).await?;
    let result = attachments::finish_staged(
        &state.pool,
        state.files.as_ref(),
        state.max_attachment_bytes as u64,
        company_id,
        account.id,
        kind,
        source_id,
        upload.id,
        &upload.file_name,
        &upload.declared_type,
        &upload.category,
        upload.description.as_deref(),
        None,
    )
    .await?;
    Ok(Json(result))
}

async fn download_attachment(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, attachment_id)): Path<(Uuid, Uuid)>,
    headers: HeaderMap,
) -> Result<axum::response::Response, HttpError> {
    let _permit = state
        .previews
        .clone()
        .try_acquire_owned()
        .map_err(|_| HttpError::Busy)?;
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let (kind, source_id, _) = attachments::anchor(&state.pool, company_id, attachment_id).await?;
    require_parent(&state, &scope, account.id, &kind, source_id, false).await?;
    if kind == "asset_document" {
        crate::document_access::require(
            &state.pool,
            &scope,
            account.id,
            source_id,
            crate::document_access::DocumentAction::Download,
        )
        .await?;
    }
    let download =
        attachments::download(&state.pool, state.files.as_ref(), company_id, attachment_id).await?;
    let inline = headers
        .get("x-zoom-disposition")
        .and_then(|value| value.to_str().ok())
        == Some("inline");
    let disposition = content_disposition(inline, &download.file_name);
    let mut response_headers = HeaderMap::new();
    response_headers.insert(
        header::CONTENT_TYPE,
        HeaderValue::from_str(&download.content_type)
            .unwrap_or_else(|_| HeaderValue::from_static("application/octet-stream")),
    );
    response_headers.insert(
        header::CONTENT_DISPOSITION,
        HeaderValue::from_str(&disposition)
            .unwrap_or_else(|_| HeaderValue::from_static("attachment; filename=\"attachment\"")),
    );
    response_headers.insert(
        header::CACHE_CONTROL,
        HeaderValue::from_static("private, no-store"),
    );
    response_headers.insert(
        header::X_CONTENT_TYPE_OPTIONS,
        HeaderValue::from_static("nosniff"),
    );
    response_headers.insert(
        header::CONTENT_LENGTH,
        HeaderValue::from_str(&download.byte_size.to_string())
            .unwrap_or_else(|_| HeaderValue::from_static("0")),
    );
    let body = if let Some(bytes) = download.bytes {
        Body::from(bytes)
    } else {
        let file = download.file.ok_or(HttpError::NotFound)?;
        let file = tokio::fs::File::from_std(file);
        Body::from_stream(ReaderStream::new(file))
    };
    Ok((response_headers, body).into_response())
}

async fn link_attachment(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, attachment_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<LinkBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<attachments::Attachment>, HttpError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    let (kind, source_id, _) = attachments::anchor(&state.pool, company_id, attachment_id).await?;
    require_parent(&state, &scope, account.id, &kind, source_id, true).await?;
    Ok(Json(
        attachments::link_receipt(
            &state.pool,
            company_id,
            account.id,
            attachment_id,
            body.receipt_id,
        )
        .await?,
    ))
}

async fn review_attachment(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, attachment_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<ReviewBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<attachments::Attachment>, HttpError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    let (kind, source_id, _) = attachments::anchor(&state.pool, company_id, attachment_id).await?;
    require_parent(&state, &scope, account.id, &kind, source_id, true).await?;
    Ok(Json(
        attachments::review(
            &state.pool,
            company_id,
            account.id,
            attachment_id,
            &body.decision,
            body.note.as_deref(),
        )
        .await?,
    ))
}

async fn archive_attachment(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, attachment_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<attachments::Attachment>, HttpError> {
    let scope = authorize(&state, &account, company_id, "manage_accounting").await?;
    let (kind, source_id, _) = attachments::anchor(&state.pool, company_id, attachment_id).await?;
    require_parent(&state, &scope, account.id, &kind, source_id, true).await?;
    Ok(Json(
        attachments::archive(&state.pool, company_id, account.id, attachment_id).await?,
    ))
}

async fn replace_attachment(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, attachment_id)): Path<(Uuid, Uuid)>,
    multipart: Multipart,
) -> Result<Json<attachments::UploadResult>, HttpError> {
    let _permit = state
        .uploads
        .clone()
        .try_acquire_owned()
        .map_err(|_| HttpError::Busy)?;
    let scope = authorize(&state, &account, company_id, "manage_accounting").await?;
    let (kind, source_id, _) = attachments::anchor(&state.pool, company_id, attachment_id).await?;
    require_parent(&state, &scope, account.id, &kind, source_id, true).await?;
    let upload = receive_upload(&state.files, multipart, state.max_attachment_bytes).await?;
    let result = attachments::finish_staged(
        &state.pool,
        state.files.as_ref(),
        state.max_attachment_bytes as u64,
        company_id,
        account.id,
        &kind,
        source_id,
        upload.id,
        &upload.file_name,
        &upload.declared_type,
        &upload.category,
        upload.description.as_deref(),
        Some(attachment_id),
    )
    .await?;
    Ok(Json(result))
}

async fn import_attachment(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, attachment_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<attachments::Attachment>, HttpError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let (kind, source_id, _) = attachments::anchor(&state.pool, company_id, attachment_id).await?;
    require_parent(&state, &scope, account.id, &kind, source_id, true).await?;
    Ok(Json(
        attachments::import_stored(
            &state.pool,
            state.files.as_ref(),
            company_id,
            account.id,
            attachment_id,
        )
        .await?,
    ))
}

async fn record_payment(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, attachment_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<PaymentBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<attachments::RecordedPayment>, HttpError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    let (kind, source_id, _) = attachments::anchor(&state.pool, company_id, attachment_id).await?;
    require_parent(&state, &scope, account.id, &kind, source_id, true).await?;
    let allocations = body
        .allocations
        .into_iter()
        .map(|allocation| (allocation.invoice_id, allocation.amount))
        .collect();
    Ok(Json(
        attachments::record_payment(
            &state.pool,
            company_id,
            account.id,
            &account.token_hash,
            attachment_id,
            PaymentRequest {
                idempotency_key: &body.idempotency_key,
                receipt_date: &body.receipt_date,
                cash_account_id: body.cash_account_id,
                amount: &body.amount,
                reference: body.reference.as_deref().unwrap_or(""),
                description: body.description.as_deref().unwrap_or(""),
                organization_id: body.organization_id,
                allocations,
            },
        )
        .await?,
    ))
}

struct ReceivedUpload {
    id: Uuid,
    file_name: String,
    declared_type: String,
    category: String,
    description: Option<String>,
}

async fn receive_upload(
    files: &Arc<dyn AttachmentStore>,
    mut multipart: Multipart,
    max_bytes: usize,
) -> Result<ReceivedUpload, HttpError> {
    let id = Uuid::new_v4();
    let path = files.staging_file(id).map_err(|_| HttpError::Unavailable)?;
    let mut file_name = None;
    let mut declared_type = None;
    let mut category = None;
    let mut description = None;
    let mut saw_file = false;
    let outcome = async {
        let mut stored = tokio::fs::OpenOptions::new()
            .write(true)
            .truncate(true)
            .open(&path)
            .await
            .map_err(|_| HttpError::Unavailable)?;
        while let Some(mut field) = multipart
            .next_field()
            .await
            .map_err(|_| HttpError::InvalidRequest)?
        {
            match field.name() {
                Some("file") => {
                    if saw_file {
                        return Err(HttpError::InvalidRequest);
                    }
                    saw_file = true;
                    file_name = field.file_name().map(ToOwned::to_owned);
                    declared_type = field.content_type().map(ToOwned::to_owned);
                    let mut total = 0usize;
                    while let Some(chunk) = field
                        .chunk()
                        .await
                        .map_err(|_| HttpError::InvalidRequest)?
                    {
                        total = total.saturating_add(chunk.len());
                        if total > max_bytes {
                            return Err(HttpError::Validation {
                                code: "attachment_size",
                                message: "An attachment must be between 1 byte and 20 MB. A program is not stored.",
                            });
                        }
                        stored
                            .write_all(&chunk)
                            .await
                            .map_err(|_| HttpError::Unavailable)?;
                    }
                    stored.flush().await.map_err(|_| HttpError::Unavailable)?;
                    stored.sync_all().await.map_err(|_| HttpError::Unavailable)?;
                }
                Some("category") => {
                    category = Some(text_field(field).await?);
                }
                Some("description") => {
                    description = Some(text_field(field).await?);
                }
                Some("content_type") if declared_type.is_none() => {
                    declared_type = Some(text_field(field).await?);
                }
                _ => return Err(HttpError::InvalidRequest),
            }
        }
        if !saw_file {
            return Err(HttpError::Validation {
                code: "attachment_file",
                message: "Choose a file to attach.",
            });
        }
        Ok(())
    }
    .await;
    if let Err(error) = outcome {
        files.remove_staging(id);
        return Err(error);
    }
    let file_name = file_name.ok_or(HttpError::Validation {
        code: "attachment_name",
        message: "Use a file name such as proof.pdf, without a folder or an alternate data stream.",
    })?;
    let declared_type = declared_type.ok_or(HttpError::Validation {
        code: "attachment_type",
        message: "The file name and the file type do not agree. A program is not stored.",
    })?;
    Ok(ReceivedUpload {
        id,
        file_name,
        declared_type,
        category: category.unwrap_or_else(|| "supporting".to_owned()),
        description: description.filter(|value| !value.trim().is_empty()),
    })
}

async fn text_field(field: axum::extract::multipart::Field<'_>) -> Result<String, HttpError> {
    let text = field.text().await.map_err(|_| HttpError::InvalidRequest)?;
    if text.len() > 300 {
        return Err(HttpError::Validation {
            code: "attachment_note",
            message: "Keep the description or review note to 200 characters.",
        });
    }
    Ok(text)
}

async fn require_parent(
    state: &ApiState,
    scope: &Scope,
    user_id: Uuid,
    kind: &str,
    source_id: Uuid,
    write: bool,
) -> Result<(), HttpError> {
    if kind == "asset_document" {
        let action = if write {
            crate::document_access::DocumentAction::Review
        } else {
            crate::document_access::DocumentAction::View
        };
        crate::document_access::require(&state.pool, scope, user_id, source_id, action).await?;
        if write {
            let material = crate::document_access::load(&state.pool, scope.company_id, source_id)
                .await?
                .ok_or(crate::access::AccessError::NotFound)?;
            let vertical = match crate::document_access::placement(&material) {
                crate::document_access::Placement::CompanyWide => None,
                crate::document_access::Placement::Vertical(id) => id,
            };
            scope.require_writable(&state.pool, vertical).await?;
        }
        return Ok(());
    }
    let vertical =
        attachments::document_vertical(&state.pool, scope.company_id, kind, source_id).await?;
    scope.require_visible(vertical)?;
    if write {
        scope.require_writable(&state.pool, vertical).await?;
    }
    Ok(())
}

async fn authorize(
    state: &ApiState,
    account: &crate::session::Account,
    company_id: Uuid,
    permission: &str,
) -> Result<Scope, HttpError> {
    Ok(access::scope(&state.pool, account.id, company_id, permission).await?)
}

fn content_disposition(inline: bool, file_name: &str) -> String {
    let kind = if inline { "inline" } else { "attachment" };
    let mut safe = String::new();
    for character in file_name.chars() {
        if character.is_ascii_alphanumeric() || matches!(character, '.' | '-' | '_' | ' ') {
            safe.push(character);
        }
    }
    if safe.is_empty() {
        safe = "attachment".to_owned();
    }
    format!("{kind}; filename=\"{safe}\"")
}

#[derive(Deserialize)]
struct LinkBody {
    receipt_id: Uuid,
}

#[derive(Deserialize)]
struct ReviewBody {
    decision: String,
    note: Option<String>,
}

#[derive(Deserialize)]
struct PaymentBody {
    idempotency_key: String,
    receipt_date: String,
    cash_account_id: Uuid,
    amount: String,
    reference: Option<String>,
    description: Option<String>,
    organization_id: Option<Uuid>,
    #[serde(default)]
    allocations: Vec<PaymentAllocation>,
}

#[derive(Deserialize)]
struct PaymentAllocation {
    invoice_id: Uuid,
    amount: String,
}

enum HttpError {
    InvalidRequest,
    NotFound,
    Unavailable,
    Busy,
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

impl axum::response::IntoResponse for HttpError {
    fn into_response(self) -> axum::response::Response {
        let (status, body) = match self {
            Self::InvalidRequest => (
                axum::http::StatusCode::BAD_REQUEST,
                json!({"error": "invalid_request"}),
            ),
            Self::NotFound => (
                axum::http::StatusCode::NOT_FOUND,
                json!({"error": "not_found"}),
            ),
            Self::Unavailable => (
                axum::http::StatusCode::SERVICE_UNAVAILABLE,
                json!({"error": "database_unavailable"}),
            ),
            Self::Busy => (
                axum::http::StatusCode::TOO_MANY_REQUESTS,
                json!({
                    "error": "upload_busy",
                    "message": "Too many attachment uploads or previews are in progress. Try again."
                }),
            ),
            Self::Validation { code, message } => (
                axum::http::StatusCode::UNPROCESSABLE_ENTITY,
                json!({"error": code, "message": message}),
            ),
            Self::Field {
                conflict,
                code,
                message,
                field,
            } => (
                if conflict {
                    axum::http::StatusCode::CONFLICT
                } else {
                    axum::http::StatusCode::UNPROCESSABLE_ENTITY
                },
                json!({"error": code, "message": message, "field": field}),
            ),
            Self::Conflict { code, message } => (
                axum::http::StatusCode::CONFLICT,
                json!({"error": code, "message": message}),
            ),
            Self::Denied { code, message } => (
                axum::http::StatusCode::FORBIDDEN,
                json!({"error": code, "message": message}),
            ),
        };
        (status, Json(body)).into_response()
    }
}
