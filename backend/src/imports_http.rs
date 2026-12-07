use axum::Json;
use axum::Router;
use axum::body::Body;
use axum::extract::{DefaultBodyLimit, Multipart, Path, Query, State};
use axum::http::{HeaderMap, HeaderValue, StatusCode, header};
use axum::response::IntoResponse;
use axum::routing::{get, post};
use serde::Deserialize;
use serde_json::{Value, json};
use uuid::Uuid;

use crate::access::{self, Scope};
use crate::extract::CurrentAccount;
use crate::import_parse::{self, ApprovedDefault, ColumnMap, DateOrder, MapOptions, Replacement};
use crate::imports::{self, ImportError};
use crate::state::ApiState;

pub fn routes() -> Router<ApiState> {
    let files = Router::new()
        .route(
            "/companies/{company_id}/imports/{session_id}/file",
            post(upload_file),
        )
        .route(
            "/companies/{company_id}/imports/{session_id}/original",
            get(download_original),
        )
        .layer(DefaultBodyLimit::max(21 * 1024 * 1024));
    Router::new()
        .route(
            "/companies/{company_id}/imports/capabilities",
            get(capabilities),
        )
        .route(
            "/companies/{company_id}/imports",
            get(list_sessions).post(create_session),
        )
        .route(
            "/companies/{company_id}/imports/reset-invoices",
            post(reset_invoices),
        )
        .route(
            "/companies/{company_id}/imports/{session_id}",
            get(open_session),
        )
        .route(
            "/companies/{company_id}/imports/{session_id}/selection",
            post(save_selection),
        )
        .route(
            "/companies/{company_id}/imports/{session_id}/sheets/{sheet_id}",
            get(sheet_preview),
        )
        .route(
            "/companies/{company_id}/imports/{session_id}/suggestions",
            get(suggestions),
        )
        .route(
            "/companies/{company_id}/imports/{session_id}/mapping",
            post(save_mapping),
        )
        .route(
            "/companies/{company_id}/imports/{session_id}/analyze",
            post(analyze_session),
        )
        .route(
            "/companies/{company_id}/imports/{session_id}/profiles",
            get(list_profiles),
        )
        .route(
            "/companies/{company_id}/imports/{session_id}/profiles/{profile_id}",
            post(apply_profile),
        )
        .route(
            "/companies/{company_id}/imports/{session_id}/documents/{document_id}",
            post(update_document),
        )
        .route(
            "/companies/{company_id}/imports/{session_id}/expense-categories",
            post(save_expense_categories),
        )
        .route(
            "/companies/{company_id}/imports/{session_id}/validate",
            post(validate_session),
        )
        .route(
            "/companies/{company_id}/imports/{session_id}/progress",
            get(import_progress),
        )
        .route(
            "/companies/{company_id}/imports/{session_id}/commit",
            post(commit_session),
        )
        .route(
            "/companies/{company_id}/imports/{session_id}/post",
            post(post_session),
        )
        .route(
            "/companies/{company_id}/imports/{session_id}/cancel",
            post(cancel_session),
        )
        .route(
            "/companies/{company_id}/imports/{session_id}/undo",
            post(undo_session),
        )
        .route(
            "/companies/{company_id}/imports/{session_id}/errors.csv",
            get(error_report),
        )
        .route(
            "/companies/{company_id}/imports/{session_id}/ocr",
            post(read_pages),
        )
        .merge(files)
}

#[derive(Deserialize)]
struct CreateBody {
    import_type: String,
    vertical_id: Option<Uuid>,
    #[serde(default)]
    group_context: bool,
    #[serde(default)]
    source_system: String,
    #[serde(default)]
    historical: bool,
    cutoff_date: Option<String>,
}

#[derive(Deserialize)]
struct SelectionBody {
    sheets: Vec<SelectionSheet>,
}

#[derive(Deserialize)]
struct SelectionSheet {
    id: Uuid,
    included: bool,
    header_row: i32,
    data_start: i32,
    data_end: i32,
    #[serde(default)]
    include_hidden: bool,
}

#[derive(Deserialize)]
struct MappingBody {
    columns: Vec<ColumnMap>,
    #[serde(default)]
    replacements: Vec<Replacement>,
    #[serde(default)]
    defaults: Vec<ApprovedDefault>,
    date_order: Option<DateOrder>,
    decimal_separator: String,
    thousands_separator: String,
    #[serde(default)]
    excel_dates: bool,
    #[serde(default)]
    include_totals: bool,
    profile_name: Option<String>,
    #[serde(default)]
    create_missing_parties: bool,
    #[serde(default)]
    on_account: bool,
}

#[derive(Deserialize)]
struct DocumentBody {
    action: String,
    #[serde(default)]
    fields: serde_json::Map<String, Value>,
    #[serde(default)]
    clears: Vec<String>,
    #[serde(default)]
    flags: serde_json::Map<String, Value>,
    target_id: Option<Uuid>,
    #[serde(default)]
    replace_target: bool,
}

#[derive(Deserialize)]
struct CommitBody {
    #[serde(default)]
    import_valid_only: bool,
    #[serde(default)]
    reviews_accepted: bool,
}

#[derive(Deserialize)]
struct OcrBody {
    pages: Vec<usize>,
}

async fn capabilities(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<Value>, ImportError> {
    authorize(&state, &account, company_id, "read_ledger").await?;
    Ok(Json(json!({
        "types": import_parse::IMPORT_TYPES,
        "capabilities": import_parse::capabilities(),
        "google_sheets": crate::operations::google_sheets_status(),
        "bank_statements": "Bank statements stay in Banking → Statement import. They are not mixed into sales or bill sessions.",
        "note": "Upload attachment stores a file on an existing record. Import records extracts and reviews data before any customer, invoice, bill, receipt, payment, or opening is saved. Previewing a file does not post a journal."
    })))
}

#[derive(Deserialize)]
struct SessionListQuery {
    #[serde(rename = "type")]
    import_type: Option<String>,
}

async fn list_sessions(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<SessionListQuery>,
) -> Result<Json<Value>, ImportError> {
    authorize(&state, &account, company_id, "import_records").await?;
    Ok(Json(
        imports::list_sessions(&state.pool, company_id, query.import_type.as_deref()).await?,
    ))
}

async fn create_session(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Json(body): Json<CreateBody>,
) -> Result<Json<Value>, ImportError> {
    let scope = authorize(&state, &account, company_id, "import_records").await?;
    Ok(Json(
        imports::create_session(
            &state.pool,
            &scope,
            account.id,
            &body.import_type,
            body.vertical_id,
            body.group_context,
            &body.source_system,
            body.historical,
            body.cutoff_date.as_deref(),
        )
        .await?,
    ))
}

async fn open_session(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, session_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<Value>, ImportError> {
    authorize(&state, &account, company_id, "import_records").await?;
    Ok(Json(
        imports::session_body(&state.pool, company_id, session_id).await?,
    ))
}

async fn upload_file(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, session_id)): Path<(Uuid, Uuid)>,
    mut multipart: Multipart,
) -> Result<Json<Value>, ImportError> {
    let _permit = state.uploads.clone().try_acquire_owned().map_err(|_| {
        ImportError::new(
            429,
            "busy",
            "Another upload is using the file reader. Try again in a moment.",
        )
    })?;
    let scope = authorize(&state, &account, company_id, "import_records").await?;
    let mut name = String::new();
    let mut bytes = Vec::new();
    let mut intent = String::from("both");
    while let Some(mut field) = multipart
        .next_field()
        .await
        .map_err(|_| ImportError::new(400, "invalid_request", "The upload could not be read."))?
    {
        match field.name() {
            Some("intent") => {
                intent = field.text().await.map_err(|_| {
                    ImportError::new(400, "invalid_request", "The upload could not be read.")
                })?;
            }
            Some("file") => {
                name = field.file_name().unwrap_or("upload").to_owned();
                while let Some(chunk) = field.chunk().await.map_err(|_| {
                    ImportError::new(400, "invalid_request", "The upload could not be read.")
                })? {
                    if bytes.len().saturating_add(chunk.len()) > import_parse::MAX_UPLOAD_BYTES {
                        return Err(ImportError::new(
                            422,
                            "file_too_large",
                            "The file is larger than 20 MB.",
                        ));
                    }
                    bytes.extend_from_slice(&chunk);
                }
            }
            _ => continue,
        }
    }
    if !matches!(intent.as_str(), "store" | "extract" | "both") {
        intent = "both".to_owned();
    }
    if bytes.is_empty() {
        return Err(ImportError::new(
            422,
            "empty_file",
            "The file is empty. Choose the exported file again.",
        ));
    }
    Ok(Json(
        imports::store_file(
            &state.pool,
            state.files.as_ref(),
            &scope,
            account.id,
            session_id,
            &name,
            &bytes,
            &intent,
        )
        .await?,
    ))
}

#[derive(Deserialize)]
struct AnalyzeBody {
    date_order: Option<DateOrder>,
    #[serde(default)]
    account_code: String,
    #[serde(default)]
    tax_codes: Vec<TaxCodeChoice>,
    #[serde(default)]
    remember: bool,
}

#[derive(Deserialize)]
struct TaxCodeChoice {
    percent: String,
    code: String,
}

async fn analyze_session(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, session_id)): Path<(Uuid, Uuid)>,
    Json(body): Json<AnalyzeBody>,
) -> Result<Json<Value>, ImportError> {
    let scope = authorize(&state, &account, company_id, "import_records").await?;
    let choices = crate::import_analyze::AnalysisChoices {
        date_order: body.date_order,
        account_code: body.account_code,
        tax_codes: body
            .tax_codes
            .into_iter()
            .map(|choice| (choice.percent, choice.code))
            .collect(),
        remember: body.remember,
    };
    Ok(Json(
        imports::apply_automatic_analysis(&state.pool, &scope, account.id, session_id, &choices)
            .await?,
    ))
}

async fn save_selection(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, session_id)): Path<(Uuid, Uuid)>,
    Json(body): Json<SelectionBody>,
) -> Result<Json<Value>, ImportError> {
    authorize(&state, &account, company_id, "import_records").await?;
    let sheets = body
        .sheets
        .into_iter()
        .map(|sheet| {
            (
                sheet.id,
                sheet.included,
                sheet.header_row,
                sheet.data_start,
                sheet.data_end,
                sheet.include_hidden,
            )
        })
        .collect::<Vec<_>>();
    Ok(Json(
        imports::save_selection(&state.pool, company_id, session_id, &sheets).await?,
    ))
}

async fn sheet_preview(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, session_id, sheet_id)): Path<(Uuid, Uuid, Uuid)>,
) -> Result<Json<Value>, ImportError> {
    authorize(&state, &account, company_id, "import_records").await?;
    Ok(Json(
        imports::sheet_preview(&state.pool, company_id, session_id, sheet_id).await?,
    ))
}

async fn suggestions(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, session_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<Value>, ImportError> {
    authorize(&state, &account, company_id, "import_records").await?;
    Ok(Json(
        imports::suggestions(&state.pool, company_id, session_id).await?,
    ))
}

async fn save_mapping(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, session_id)): Path<(Uuid, Uuid)>,
    Json(body): Json<MappingBody>,
) -> Result<Json<Value>, ImportError> {
    authorize(&state, &account, company_id, "import_records").await?;
    let options = MapOptions {
        columns: body.columns,
        replacements: body.replacements,
        defaults: body.defaults,
        date_order: body.date_order,
        decimal_separator: body.decimal_separator,
        thousands_separator: body.thousands_separator,
        excel_dates: body.excel_dates,
        include_totals: body.include_totals,
        dollar_currency: None,
        dollar_confirmed: false,
    };
    Ok(Json(
        imports::save_mapping(
            &state.pool,
            company_id,
            account.id,
            session_id,
            options,
            body.profile_name.as_deref(),
            body.create_missing_parties,
            body.on_account,
        )
        .await?,
    ))
}

async fn list_profiles(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, session_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<Value>, ImportError> {
    let _scope = authorize(&state, &account, company_id, "import_records").await?;
    let session = imports::session_body(&state.pool, company_id, session_id).await?;
    let import_type = session["session"]["import_type"].as_str().unwrap_or("");
    Ok(Json(
        imports::saved_profiles(&state.pool, company_id, import_type).await?,
    ))
}

async fn apply_profile(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, session_id, profile_id)): Path<(Uuid, Uuid, Uuid)>,
) -> Result<Json<Value>, ImportError> {
    authorize(&state, &account, company_id, "import_records").await?;
    Ok(Json(
        imports::apply_profile(&state.pool, company_id, session_id, profile_id).await?,
    ))
}

async fn update_document(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, session_id, document_id)): Path<(Uuid, Uuid, Uuid)>,
    Json(body): Json<DocumentBody>,
) -> Result<Json<Value>, ImportError> {
    authorize(&state, &account, company_id, "import_records").await?;
    Ok(Json(
        imports::update_document(
            &state.pool,
            company_id,
            session_id,
            document_id,
            &body.action,
            body.fields,
            body.clears,
            body.flags,
            body.target_id,
            body.replace_target,
        )
        .await?,
    ))
}

#[derive(Deserialize)]
struct ExpenseCategoryDecisions {
    decisions: Vec<ExpenseCategoryDecision>,
}

#[derive(Deserialize)]
struct ExpenseCategoryDecision {
    label: String,
    choice: String,
    #[serde(default)]
    category_id: Option<Uuid>,
    #[serde(default)]
    name: Option<String>,
}

async fn save_expense_categories(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, session_id)): Path<(Uuid, Uuid)>,
    Json(body): Json<ExpenseCategoryDecisions>,
) -> Result<Json<Value>, ImportError> {
    let scope = authorize(&state, &account, company_id, "import_records").await?;
    let decisions = body
        .decisions
        .into_iter()
        .map(|decision| crate::expense_import::CategoryDecision {
            label: decision.label,
            choice: decision.choice,
            category_id: decision.category_id,
            name: decision.name,
        })
        .collect();
    Ok(Json(
        imports::save_expense_categories(&state.pool, &scope, account.id, session_id, decisions)
            .await?,
    ))
}

async fn validate_session(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, session_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<Value>, ImportError> {
    let scope = authorize(&state, &account, company_id, "import_records").await?;
    Ok(Json(
        imports::validate_session(&state.pool, &scope, account.id, session_id).await?,
    ))
}

async fn import_progress(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, session_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<Value>, ImportError> {
    authorize(&state, &account, company_id, "import_records").await?;
    Ok(Json(
        imports::progress(&state.pool, company_id, session_id).await?,
    ))
}

async fn commit_session(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, session_id)): Path<(Uuid, Uuid)>,
    Json(body): Json<CommitBody>,
) -> Result<Json<Value>, ImportError> {
    let scope = authorize(&state, &account, company_id, "import_records").await?;
    Ok(Json(
        imports::commit_session(
            &state.pool,
            state.files.as_ref(),
            &scope,
            account.id,
            &account.token_hash,
            session_id,
            body.import_valid_only,
            body.reviews_accepted,
        )
        .await?,
    ))
}

async fn post_session(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, session_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<Value>, ImportError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    authorize(&state, &account, company_id, "import_records").await?;
    Ok(Json(
        imports::post_approved(
            &state.pool,
            &scope,
            &account.token_hash,
            account.id,
            session_id,
        )
        .await?,
    ))
}

async fn cancel_session(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, session_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<Value>, ImportError> {
    authorize(&state, &account, company_id, "import_records").await?;
    Ok(Json(
        imports::request_cancel(&state.pool, company_id, session_id).await?,
    ))
}

async fn reset_invoices(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<Value>, ImportError> {
    let scope = authorize(&state, &account, company_id, "import_records").await?;
    Ok(Json(
        imports::reset_imported_invoices(&state.pool, &scope, account.id).await?,
    ))
}

async fn undo_session(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, session_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<Value>, ImportError> {
    let scope = authorize(&state, &account, company_id, "import_records").await?;
    Ok(Json(
        imports::undo_session(&state.pool, &scope, account.id, session_id).await?,
    ))
}

async fn error_report(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, session_id)): Path<(Uuid, Uuid)>,
) -> Result<axum::response::Response, ImportError> {
    authorize(&state, &account, company_id, "import_records").await?;
    let csv = imports::error_csv(&state.pool, company_id, session_id).await?;
    let mut headers = HeaderMap::new();
    headers.insert(
        header::CONTENT_TYPE,
        HeaderValue::from_static("text/csv; charset=utf-8"),
    );
    headers.insert(
        header::CONTENT_DISPOSITION,
        HeaderValue::from_static("attachment; filename=\"import-errors.csv\""),
    );
    headers.insert(
        header::CACHE_CONTROL,
        HeaderValue::from_static("private, no-store"),
    );
    headers.insert(
        header::X_CONTENT_TYPE_OPTIONS,
        HeaderValue::from_static("nosniff"),
    );
    Ok((headers, Body::from(csv)).into_response())
}

async fn download_original(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, session_id)): Path<(Uuid, Uuid)>,
) -> Result<axum::response::Response, ImportError> {
    let scope = authorize(&state, &account, company_id, "import_records").await?;
    imports::guard_mixed_original(&state.pool, account.id, company_id, session_id).await?;
    crate::document_access::authorize_import_original(&state.pool, &scope, account.id, session_id)
        .await
        .map_err(|error| {
            let status = match error {
                crate::access::AccessError::NotFound => 404,
                crate::access::AccessError::Unavailable => 503,
                _ => 403,
            };
            ImportError::new(status, error.code(), error.message())
        })?;
    let (name, bytes) =
        imports::original_file(&state.pool, state.files.as_ref(), company_id, session_id).await?;
    let safe = name
        .chars()
        .filter(|character| {
            character.is_ascii_alphanumeric() || matches!(character, '.' | '-' | '_')
        })
        .take(80)
        .collect::<String>();
    let disposition = format!(
        "attachment; filename=\"{}\"",
        if safe.is_empty() {
            "import.bin".to_owned()
        } else {
            safe
        }
    );
    let mut headers = HeaderMap::new();
    headers.insert(
        header::CONTENT_TYPE,
        HeaderValue::from_static("application/octet-stream"),
    );
    headers.insert(
        header::CONTENT_DISPOSITION,
        HeaderValue::from_str(&disposition)
            .unwrap_or_else(|_| HeaderValue::from_static("attachment")),
    );
    headers.insert(
        header::CACHE_CONTROL,
        HeaderValue::from_static("private, no-store"),
    );
    headers.insert(
        header::X_CONTENT_TYPE_OPTIONS,
        HeaderValue::from_static("nosniff"),
    );
    Ok((headers, Body::from(bytes)).into_response())
}

async fn read_pages(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, session_id)): Path<(Uuid, Uuid)>,
    Json(body): Json<OcrBody>,
) -> Result<Json<Value>, ImportError> {
    authorize(&state, &account, company_id, "import_records").await?;
    imports::guard_mixed_original(&state.pool, account.id, company_id, session_id).await?;
    let (name, bytes) =
        imports::original_file(&state.pool, state.files.as_ref(), company_id, session_id).await?;
    let format = import_parse::extension_of(&name);
    if matches!(format.as_str(), "jpg" | "jpeg" | "png") {
        let text = import_parse::ocr_image(&bytes, &format)
            .map_err(|message| ImportError::new(422, "ocr_unavailable", message))?;
        return Ok(Json(
            json!({ "lines": text.lines.iter().map(|line| &line.text).collect::<Vec<_>>(), "notes": text.notes }),
        ));
    }
    if format != "pdf" {
        return Err(ImportError::new(
            422,
            "ocr_unavailable",
            "OCR applies to a scanned PDF or an image. This file is read as text or a table.",
        ));
    }
    if body.pages.is_empty() || body.pages.len() > 10 {
        return Err(ImportError::new(
            422,
            "pages",
            "Choose up to 10 pages to read.",
        ));
    }
    let mut pages = Vec::new();
    for page in body.pages {
        let text = import_parse::ocr_pdf_page(&bytes, page)
            .map_err(|message| ImportError::new(422, "ocr_unavailable", message))?;
        pages.push(json!({ "page": page, "lines": text.lines.iter().map(|line| &line.text).collect::<Vec<_>>(), "notes": text.notes }));
    }
    Ok(Json(json!({
        "pages": pages,
        "message": "The reading is staged for review. No invoice, bill, receipt, or payment was created."
    })))
}

async fn authorize(
    state: &ApiState,
    account: &crate::session::Account,
    company_id: Uuid,
    permission: &str,
) -> Result<Scope, ImportError> {
    access::scope(&state.pool, account.id, company_id, permission)
        .await
        .map_err(|error| {
            ImportError::new(
                if matches!(error, crate::access::AccessError::NotFound) {
                    404
                } else {
                    403
                },
                error.code(),
                error.message(),
            )
        })
}

impl IntoResponse for ImportError {
    fn into_response(self) -> axum::response::Response {
        let status = StatusCode::from_u16(self.status).unwrap_or(StatusCode::UNPROCESSABLE_ENTITY);
        (
            status,
            Json(json!({ "error": self.code, "message": self.message })),
        )
            .into_response()
    }
}
