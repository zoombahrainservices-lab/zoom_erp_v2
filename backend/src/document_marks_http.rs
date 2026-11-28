use std::sync::Arc;

use axum::body::Body;
use axum::extract::{DefaultBodyLimit, Multipart, Path, Query, State};
use axum::http::{HeaderMap, HeaderValue, StatusCode, header};
use axum::response::IntoResponse;
use axum::routing::{get, post};
use axum::{Json, Router};
use serde::Deserialize;
use serde_json::json;
use tokio::io::AsyncWriteExt;
use tokio_util::io::ReaderStream;
use uuid::Uuid;

use crate::access::{self, AccessError};
use crate::attachments::AttachmentStore;
use crate::document_marks::{self, DocumentAppearance, DocumentMark, DocumentMarkUse};
use crate::extract::CurrentAccount;
use crate::ledger::LedgerError;
use crate::state::ApiState;

pub fn routes() -> Router<ApiState> {
    Router::new()
        .route(
            "/companies/{company_id}/document-marks",
            get(list_marks).post(create_mark),
        )
        .route(
            "/companies/{company_id}/document-marks/{mark_id}/rename",
            post(rename_mark),
        )
        .route(
            "/companies/{company_id}/document-marks/{mark_id}/archive",
            post(archive_mark),
        )
        .route(
            "/companies/{company_id}/document-marks/{mark_id}/replacement",
            post(replace_mark),
        )
        .route(
            "/companies/{company_id}/document-mark-versions/{version_id}/content",
            get(mark_content),
        )
        .route(
            "/companies/{company_id}/document-appearance",
            get(get_appearance).put(save_appearance),
        )
        .route(
            "/companies/{company_id}/document-mark-uses/{source_kind}/{source_id}",
            get(get_use).put(save_use),
        )
        .layer(DefaultBodyLimit::max(3 * 1024 * 1024))
}

#[derive(Deserialize)]
struct ListQuery {
    #[serde(default)]
    include_archived: bool,
}

async fn list_marks(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<ListQuery>,
) -> Result<Json<serde_json::Value>, HttpError> {
    authorize(&state, &account, company_id, "read_ledger").await?;
    let marks = document_marks::list_marks(&state.pool, company_id, query.include_archived).await?;
    Ok(Json(json!({ "marks": marks })))
}

async fn create_mark(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    multipart: Multipart,
) -> Result<Json<serde_json::Value>, HttpError> {
    let _permit = state
        .uploads
        .clone()
        .try_acquire_owned()
        .map_err(|_| HttpError::Busy)?;
    authorize(&state, &account, company_id, "manage_accounting").await?;
    let upload = receive_mark(&state.files, multipart, true).await?;
    let mark = document_marks::create_mark(
        &state.pool,
        state.files.as_ref(),
        company_id,
        account.id,
        &upload.kind.unwrap_or_default(),
        &upload.name.unwrap_or_default(),
        upload.version_id,
        &upload.file_name,
        &upload.declared_type,
    )
    .await?;
    Ok(Json(json!({ "mark": mark })))
}

async fn replace_mark(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, mark_id)): Path<(Uuid, Uuid)>,
    multipart: Multipart,
) -> Result<Json<serde_json::Value>, HttpError> {
    let _permit = state
        .uploads
        .clone()
        .try_acquire_owned()
        .map_err(|_| HttpError::Busy)?;
    authorize(&state, &account, company_id, "manage_accounting").await?;
    let upload = receive_mark(&state.files, multipart, false).await?;
    let mark = document_marks::replace_mark(
        &state.pool,
        state.files.as_ref(),
        company_id,
        account.id,
        mark_id,
        upload.version_id,
        &upload.file_name,
        &upload.declared_type,
    )
    .await?;
    Ok(Json(json!({ "mark": mark })))
}

async fn rename_mark(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, mark_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<NameBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<DocumentMark>, HttpError> {
    authorize(&state, &account, company_id, "manage_accounting").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    Ok(Json(
        document_marks::rename_mark(&state.pool, company_id, mark_id, &body.name).await?,
    ))
}

async fn archive_mark(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, mark_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<DocumentMark>, HttpError> {
    authorize(&state, &account, company_id, "manage_accounting").await?;
    Ok(Json(
        document_marks::archive_mark(&state.pool, company_id, mark_id).await?,
    ))
}

async fn mark_content(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, version_id)): Path<(Uuid, Uuid)>,
) -> Result<axum::response::Response, HttpError> {
    let _permit = state
        .previews
        .clone()
        .try_acquire_owned()
        .map_err(|_| HttpError::Busy)?;
    authorize(&state, &account, company_id, "read_ledger").await?;
    let download =
        document_marks::open_version(&state.pool, state.files.as_ref(), company_id, version_id)
            .await?;
    let mut headers = HeaderMap::new();
    headers.insert(
        header::CONTENT_TYPE,
        HeaderValue::from_str(&download.content_type)
            .unwrap_or_else(|_| HeaderValue::from_static("application/octet-stream")),
    );
    headers.insert(
        header::CONTENT_DISPOSITION,
        HeaderValue::from_static("inline; filename=\"mark\""),
    );
    headers.insert(
        header::CACHE_CONTROL,
        HeaderValue::from_static("private, no-store"),
    );
    headers.insert(
        header::X_CONTENT_TYPE_OPTIONS,
        HeaderValue::from_static("nosniff"),
    );
    headers.insert(
        header::CONTENT_LENGTH,
        HeaderValue::from_str(&download.byte_size.to_string())
            .unwrap_or_else(|_| HeaderValue::from_static("0")),
    );
    let file = tokio::fs::File::from_std(download.file);
    Ok((headers, Body::from_stream(ReaderStream::new(file))).into_response())
}

async fn get_appearance(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<DocumentAppearance>, HttpError> {
    authorize(&state, &account, company_id, "read_ledger").await?;
    Ok(Json(
        document_marks::appearance(&state.pool, company_id).await?,
    ))
}

async fn save_appearance(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<AppearanceBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<DocumentAppearance>, HttpError> {
    authorize(&state, &account, company_id, "manage_accounting").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    Ok(Json(
        document_marks::save_appearance(
            &state.pool,
            company_id,
            &body.logo_key,
            body.default_stamp_mark_id,
            body.default_signature_mark_id,
        )
        .await?,
    ))
}

async fn get_use(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, source_kind, source_id)): Path<(Uuid, String, Uuid)>,
) -> Result<Json<DocumentMarkUse>, HttpError> {
    authorize(&state, &account, company_id, "read_ledger").await?;
    Ok(Json(
        document_marks::mark_use(&state.pool, company_id, &source_kind, source_id).await?,
    ))
}

async fn save_use(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, source_kind, source_id)): Path<(Uuid, String, Uuid)>,
    body: Result<Json<UseBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<DocumentMarkUse>, HttpError> {
    authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    Ok(Json(
        document_marks::save_mark_use(
            &state.pool,
            company_id,
            &source_kind,
            source_id,
            body.stamp_version_id,
            body.signature_version_id,
        )
        .await?,
    ))
}

#[derive(Deserialize)]
struct NameBody {
    name: String,
}

#[derive(Deserialize)]
struct AppearanceBody {
    logo_key: String,
    #[serde(default)]
    default_stamp_mark_id: Option<Uuid>,
    #[serde(default)]
    default_signature_mark_id: Option<Uuid>,
}

#[derive(Deserialize)]
struct UseBody {
    #[serde(default)]
    stamp_version_id: Option<Uuid>,
    #[serde(default)]
    signature_version_id: Option<Uuid>,
}

struct ReceivedMark {
    version_id: Uuid,
    file_name: String,
    declared_type: String,
    kind: Option<String>,
    name: Option<String>,
}

async fn receive_mark(
    files: &Arc<dyn AttachmentStore>,
    mut multipart: Multipart,
    require_name: bool,
) -> Result<ReceivedMark, HttpError> {
    let version_id = Uuid::new_v4();
    let path = files
        .staging_file(version_id)
        .map_err(|_| HttpError::Unavailable)?;
    let mut file_name = None;
    let mut declared_type = None;
    let mut kind = None;
    let mut name = None;
    let mut saw_file = false;
    let outcome = async {
        let mut stored = tokio::fs::OpenOptions::new()
            .write(true)
            .truncate(true)
            .open(&path)
            .await
            .map_err(|_| HttpError::Unavailable)?;
        while let Some(mut field) = multipart.next_field().await.map_err(|_| HttpError::InvalidRequest)? {
            match field.name() {
                Some("file") => {
                    if saw_file {
                        return Err(HttpError::InvalidRequest);
                    }
                    saw_file = true;
                    file_name = field.file_name().map(ToOwned::to_owned);
                    declared_type = field.content_type().map(ToOwned::to_owned);
                    let mut total = 0usize;
                    while let Some(chunk) = field.chunk().await.map_err(|_| HttpError::InvalidRequest)? {
                        total = total.saturating_add(chunk.len());
                        if total > document_marks::MAX_MARK_BYTES {
                            return Err(HttpError::Validation {
                                code: "mark_size",
                                message: "A stamp or signature must be a PNG or JPEG no larger than 2 MB.",
                            });
                        }
                        stored.write_all(&chunk).await.map_err(|_| HttpError::Unavailable)?;
                    }
                    stored.flush().await.map_err(|_| HttpError::Unavailable)?;
                }
                Some("kind") => kind = Some(text_field(field).await?),
                Some("name") => name = Some(text_field(field).await?),
                Some("content_type") if declared_type.is_none() => {
                    declared_type = Some(text_field(field).await?);
                }
                _ => return Err(HttpError::InvalidRequest),
            }
        }
        if !saw_file {
            return Err(HttpError::Validation {
                code: "mark_file",
                message: "Choose a PNG or JPEG image.",
            });
        }
        Ok(())
    }
    .await;
    if let Err(error) = outcome {
        files.remove_staging(version_id);
        return Err(error);
    }
    if require_name && name.as_deref().unwrap_or("").trim().is_empty() {
        files.remove_staging(version_id);
        return Err(HttpError::Validation {
            code: "mark_name",
            message: "Enter a name of up to 80 characters, such as Company Stamp or Manager Signature.",
        });
    }
    if require_name && kind.as_deref().unwrap_or("").trim().is_empty() {
        files.remove_staging(version_id);
        return Err(HttpError::Validation {
            code: "mark_kind",
            message: "Choose a stamp or a signature.",
        });
    }
    Ok(ReceivedMark {
        version_id,
        file_name: file_name.unwrap_or_else(|| "mark.png".to_owned()),
        declared_type: declared_type.unwrap_or_else(|| "image/png".to_owned()),
        kind,
        name,
    })
}

async fn text_field(field: axum::extract::multipart::Field<'_>) -> Result<String, HttpError> {
    let text = field.text().await.map_err(|_| HttpError::InvalidRequest)?;
    if text.len() > 200 {
        return Err(HttpError::Validation {
            code: "mark_name",
            message: "Enter a name of up to 80 characters, such as Company Stamp or Manager Signature.",
        });
    }
    Ok(text)
}

async fn authorize(
    state: &ApiState,
    account: &crate::session::Account,
    company_id: Uuid,
    permission: &str,
) -> Result<(), HttpError> {
    access::scope(&state.pool, account.id, company_id, permission).await?;
    Ok(())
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
            LedgerError::Field { code, message, .. } => Self::Validation { code, message },
        }
    }
}

impl From<AccessError> for HttpError {
    fn from(error: AccessError) -> Self {
        match error {
            AccessError::NotFound => Self::NotFound,
            AccessError::Unavailable => Self::Unavailable,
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
            Self::InvalidRequest => (StatusCode::BAD_REQUEST, json!({"error": "invalid_request"})),
            Self::NotFound => (StatusCode::NOT_FOUND, json!({"error": "not_found"})),
            Self::Unavailable => (
                StatusCode::SERVICE_UNAVAILABLE,
                json!({"error": "database_unavailable"}),
            ),
            Self::Busy => (
                StatusCode::SERVICE_UNAVAILABLE,
                json!({"error": "upload_busy", "message": "Another upload is in progress. Try again."}),
            ),
            Self::Validation { code, message } => (
                StatusCode::UNPROCESSABLE_ENTITY,
                json!({"error": code, "message": message}),
            ),
            Self::Conflict { code, message } => (
                StatusCode::CONFLICT,
                json!({"error": code, "message": message}),
            ),
            Self::Denied { code, message } => (
                StatusCode::FORBIDDEN,
                json!({"error": code, "message": message}),
            ),
        };
        (status, Json(body)).into_response()
    }
}
