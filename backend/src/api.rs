use axum::extract::{Path, State};
use axum::http::{HeaderMap, StatusCode};
use axum::routing::{get, post};
use axum::{Json, Router};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::extract::{self, CurrentAccount};
use crate::routes::database_health_response;
use crate::session::{self, Account, CompanyAccess, SessionError};

pub use crate::state::ApiState;

pub fn router(state: ApiState) -> Router {
    let session_routes = Router::new()
        .route("/login", post(login))
        .route("/login/mfa", post(login_mfa))
        .route("/session/mfa", get(mfa_status).post(begin_mfa))
        .route("/session/mfa/confirm", post(confirm_mfa))
        .layer(axum::extract::DefaultBodyLimit::max(4 * 1024));
    let ledger =
        crate::ledger_http::routes().layer(axum::extract::DefaultBodyLimit::max(64 * 1024));
    let sales = crate::sales_http::routes().layer(axum::extract::DefaultBodyLimit::max(256 * 1024));
    let purchases = crate::purchases_http::routes()
        .layer(axum::extract::DefaultBodyLimit::max(6 * 1024 * 1024));
    let attachments = crate::attachments_http::routes();
    let document_marks = crate::document_marks_http::routes();
    let corrections =
        crate::corrections_http::routes().layer(axum::extract::DefaultBodyLimit::max(256 * 1024));
    let banking =
        crate::banking_http::routes().layer(axum::extract::DefaultBodyLimit::max(2 * 1024 * 1024));
    let admin = crate::admin_http::routes().layer(axum::extract::DefaultBodyLimit::max(16 * 1024));
    let jobs = crate::jobs::routes().layer(axum::extract::DefaultBodyLimit::max(32 * 1024));
    let imports = crate::imports_http::routes();
    Router::new()
        .route("/health", get(health))
        .route("/db-health", get(db_health))
        .route("/setup", get(setup_status).post(setup_create))
        .route("/logout", post(logout))
        .route("/session", get(current_session))
        .route("/diagnostics", get(diagnostics))
        .route("/companies", get(list_companies))
        .route("/companies/{id}", get(company_details))
        .merge(session_routes)
        .merge(ledger)
        .merge(sales)
        .merge(purchases)
        .merge(attachments)
        .merge(document_marks)
        .merge(corrections)
        .merge(banking)
        .merge(admin)
        .merge(jobs)
        .merge(crate::project_allocation_import::routes())
        .merge(crate::business_results::routes())
        .merge(crate::rental_results::routes())
        .merge(crate::project_reports::routes())
        .merge(crate::assets::routes())
        .merge(crate::operations::routes())
        .merge(crate::contacts::routes())
        .merge(imports)
        .merge(crate::receivables::routes())
        .merge(crate::transactions_report::routes())
        .merge(crate::record_notes::routes())
        .merge(crate::removal_http::routes())
        .merge(
            crate::commercial_http::routes()
                .layer(axum::extract::DefaultBodyLimit::max(256 * 1024)),
        )
        .with_state(state)
}

async fn health(State(state): State<ApiState>) -> Json<serde_json::Value> {
    if state.demonstration {
        Json(serde_json::json!({
            "status": "ok",
            "environment": "demonstration",
            "features": {
                "logistics_shipment": true,
                "recurring_project": true
            }
        }))
    } else {
        Json(serde_json::json!({
            "status": "ok",
            "features": {
                "logistics_shipment": true,
                "recurring_project": true
            }
        }))
    }
}

async fn db_health(State(state): State<ApiState>) -> (StatusCode, Json<serde_json::Value>) {
    database_health_response(state.probe.probe().await)
}

async fn setup_status(State(state): State<ApiState>) -> Result<Json<serde_json::Value>, ApiError> {
    let needed = crate::provision::setup_needed(&state.pool)
        .await
        .map_err(|_| ApiError::Unavailable)?;
    Ok(Json(serde_json::json!({ "needed": needed })))
}

async fn setup_create(
    State(state): State<ApiState>,
    body: Result<Json<SetupBody>, axum::extract::rejection::JsonRejection>,
) -> Result<StatusCode, ApiError> {
    let Json(body) = body.map_err(|_| ApiError::InvalidRequest)?;
    match crate::provision::create_first_administrator(&state.pool, &body.username, &body.password)
        .await
    {
        Ok(()) => Ok(StatusCode::CREATED),
        Err(crate::provision::ProvisionError::InvalidUsername) => Err(ApiError::InvalidUsername),
        Err(crate::provision::ProvisionError::InvalidPassword) => Err(ApiError::InvalidPassword),
        Err(crate::provision::ProvisionError::AlreadyExists) => Err(ApiError::SetupClosed),
        Err(_) => Err(ApiError::Unavailable),
    }
}

async fn login(
    State(state): State<ApiState>,
    headers: HeaderMap,
    body: Result<Json<LoginBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<LoginResponse>, ApiError> {
    let Json(body) = body.map_err(|_| ApiError::InvalidRequest)?;
    match session::login(
        &state.pool,
        state.auth,
        &state.hashes,
        &body.username,
        &body.password,
        crate::diagnostics::request_is_remote(&headers),
    )
    .await
    {
        Ok(session::LoginOutcome::Session(success)) => Ok(Json(LoginResponse::session(success))),
        Ok(session::LoginOutcome::MfaRequired { challenge }) => {
            Ok(Json(LoginResponse::mfa(challenge)))
        }
        Err(error) => Err(ApiError::from(error)),
    }
}

async fn login_mfa(
    State(state): State<ApiState>,
    body: Result<Json<MfaLoginBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<LoginResponse>, ApiError> {
    let Json(body) = body.map_err(|_| ApiError::InvalidRequest)?;
    match session::complete_mfa(&state.pool, state.auth, &body.challenge, &body.code).await {
        Ok(success) => Ok(Json(LoginResponse::session(success))),
        Err(error) => Err(ApiError::from(error)),
    }
}

async fn mfa_status(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
) -> Result<Json<serde_json::Value>, ApiError> {
    let view = session::mfa_view(&state.pool, account.id)
        .await
        .map_err(ApiError::from)?;
    Ok(Json(serde_json::json!({
        "enrolled": view.enrolled,
        "pending": view.pending,
    })))
}

async fn begin_mfa(
    State(state): State<ApiState>,
    headers: HeaderMap,
    CurrentAccount(account): CurrentAccount,
) -> Result<Json<serde_json::Value>, ApiError> {
    let enrollment = session::begin_mfa(
        &state.pool,
        &account.token_hash,
        &account.username,
        crate::diagnostics::request_is_remote(&headers),
    )
    .await
    .map_err(ApiError::from)?;
    Ok(Json(serde_json::json!({
        "secret": enrollment.secret,
        "otpauth_uri": enrollment.otpauth_uri,
        "algorithm": "SHA256",
        "digits": 6,
        "period": 30,
    })))
}

async fn confirm_mfa(
    State(state): State<ApiState>,
    headers: HeaderMap,
    CurrentAccount(account): CurrentAccount,
    body: Result<Json<MfaCodeBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let Json(body) = body.map_err(|_| ApiError::InvalidRequest)?;
    let confirmed = session::confirm_mfa(
        &state.pool,
        &account.token_hash,
        account.id,
        &account.username,
        &body.code,
        crate::diagnostics::request_is_remote(&headers),
    )
    .await
    .map_err(ApiError::from)?;
    Ok(Json(serde_json::json!({
        "enrolled": true,
        "recovery_codes": confirmed.recovery_codes,
    })))
}

async fn logout(State(state): State<ApiState>, headers: HeaderMap) -> Result<StatusCode, ApiError> {
    let Some(token) = extract::bearer_token(&headers) else {
        return Ok(StatusCode::NO_CONTENT);
    };
    session::logout(&state.pool, &token)
        .await
        .map_err(ApiError::from)?;
    Ok(StatusCode::NO_CONTENT)
}

async fn current_session(CurrentAccount(account): CurrentAccount) -> Json<UserBody> {
    Json(UserBody::from(account))
}

async fn diagnostics(
    State(state): State<ApiState>,
    CurrentAccount(_account): CurrentAccount,
    headers: HeaderMap,
) -> Json<crate::diagnostics::Diagnostics> {
    Json(crate::diagnostics::collect(&state, &headers).await)
}

async fn list_companies(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
) -> Result<Json<CompanyList>, ApiError> {
    let companies = session::companies(&state.pool, account.id)
        .await
        .map_err(ApiError::from)?;
    Ok(Json(CompanyList {
        companies: companies
            .into_iter()
            .filter(|company| !crate::password::permissions_for(&company.role).is_empty())
            .map(|company| CompanyBody::new(company, &state))
            .collect(),
    }))
}

async fn company_details(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(id): Path<Uuid>,
) -> Result<Json<CompanyBody>, ApiError> {
    let company = session::company(&state.pool, account.id, id)
        .await
        .map_err(ApiError::from)?;
    if crate::password::permissions_for(&company.role).is_empty() {
        return Err(ApiError::NotFound);
    }
    Ok(Json(CompanyBody::new(company, &state)))
}

#[derive(Deserialize)]
struct LoginBody {
    username: String,
    password: String,
}

#[derive(Deserialize)]
struct MfaLoginBody {
    challenge: String,
    code: String,
}

#[derive(Deserialize)]
struct MfaCodeBody {
    code: String,
}

#[derive(Serialize)]
struct LoginResponse {
    #[serde(skip_serializing_if = "Option::is_none")]
    token: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    user: Option<UserBody>,
    #[serde(skip_serializing_if = "is_false")]
    mfa_required: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    challenge: Option<String>,
}

fn is_false(value: &bool) -> bool {
    !*value
}

impl LoginResponse {
    fn session(success: session::LoginSuccess) -> Self {
        Self {
            token: Some(success.token),
            user: Some(UserBody::from(success.account)),
            mfa_required: false,
            challenge: None,
        }
    }

    fn mfa(challenge: String) -> Self {
        Self {
            token: None,
            user: None,
            mfa_required: true,
            challenge: Some(challenge),
        }
    }
}

#[derive(Serialize)]
struct UserBody {
    id: Uuid,
    username: String,
    platform_administrator: bool,
}

impl From<Account> for UserBody {
    fn from(account: Account) -> Self {
        Self {
            id: account.id,
            username: account.username,
            platform_administrator: account.platform_administrator,
        }
    }
}

#[derive(Serialize)]
struct CompanyList {
    companies: Vec<CompanyBody>,
}

#[derive(Serialize)]
struct CompanyBody {
    id: Uuid,
    name: String,
    role: String,
    all_verticals: bool,
    vertical_count: i64,
    business_group_id: Option<Uuid>,
    business_group_name: Option<String>,
    features: CompanyFeatures,
}

#[derive(Serialize)]
struct CompanyFeatures {
    invoice_list_pilot: bool,
    logistics_shipment: bool,
    recurring_project: bool,
}

impl CompanyBody {
    fn new(company: CompanyAccess, state: &ApiState) -> Self {
        Self {
            id: company.id,
            name: company.name,
            role: company.role,
            all_verticals: company.all_verticals,
            vertical_count: company.vertical_count,
            business_group_id: company.business_group_id,
            business_group_name: company.business_group_name,
            features: CompanyFeatures {
                invoice_list_pilot: state.invoice_list_pilot,
                logistics_shipment: true,
                recurring_project: true,
            },
        }
    }
}

#[derive(Deserialize)]
struct SetupBody {
    username: String,
    password: String,
}

enum ApiError {
    InvalidRequest,
    InvalidUsername,
    InvalidPassword,
    SetupClosed,
    InvalidCredentials,
    AuthenticationRequired,
    NotFound,
    Unavailable,
    MfaEnrollmentRequired,
    MfaLocalOnly,
    MfaAlreadyEnrolled,
    MfaNotPending,
    InvalidCode,
    Throttled,
    RemoteSessionRequired,
}

impl From<SessionError> for ApiError {
    fn from(error: SessionError) -> Self {
        match error {
            SessionError::InvalidCredentials => Self::InvalidCredentials,
            SessionError::Unauthenticated => Self::AuthenticationRequired,
            SessionError::NotFound => Self::NotFound,
            SessionError::Unavailable => Self::Unavailable,
            SessionError::MfaEnrollmentRequired => Self::MfaEnrollmentRequired,
            SessionError::MfaLocalOnly => Self::MfaLocalOnly,
            SessionError::MfaAlreadyEnrolled => Self::MfaAlreadyEnrolled,
            SessionError::MfaNotPending => Self::MfaNotPending,
            SessionError::InvalidCode => Self::InvalidCode,
            SessionError::Throttled => Self::Throttled,
            SessionError::RemoteSessionRequired => Self::RemoteSessionRequired,
        }
    }
}

impl axum::response::IntoResponse for ApiError {
    fn into_response(self) -> axum::response::Response {
        let (status, error) = match self {
            Self::InvalidRequest => (StatusCode::BAD_REQUEST, "invalid_request"),
            Self::InvalidUsername => (StatusCode::BAD_REQUEST, "invalid_username"),
            Self::InvalidPassword => (StatusCode::BAD_REQUEST, "invalid_password"),
            Self::SetupClosed => (StatusCode::CONFLICT, "already_configured"),
            Self::InvalidCredentials => (StatusCode::UNAUTHORIZED, "invalid_credentials"),
            Self::AuthenticationRequired => (StatusCode::UNAUTHORIZED, "authentication_required"),
            Self::NotFound => (StatusCode::NOT_FOUND, "not_found"),
            Self::Unavailable => (StatusCode::SERVICE_UNAVAILABLE, "database_unavailable"),
            Self::MfaEnrollmentRequired => (StatusCode::FORBIDDEN, "mfa_enrollment_required"),
            Self::MfaLocalOnly => (StatusCode::FORBIDDEN, "mfa_local_only"),
            Self::MfaAlreadyEnrolled => (StatusCode::CONFLICT, "mfa_already_enrolled"),
            Self::MfaNotPending => (StatusCode::CONFLICT, "mfa_not_pending"),
            Self::InvalidCode => (StatusCode::UNAUTHORIZED, "invalid_code"),
            Self::Throttled => (StatusCode::TOO_MANY_REQUESTS, "too_many_attempts"),
            Self::RemoteSessionRequired => (StatusCode::UNAUTHORIZED, "remote_sign_in_required"),
        };
        (status, Json(serde_json::json!({ "error": error }))).into_response()
    }
}

#[cfg(test)]
mod tests {
    use axum::body::Body;
    use axum::http::{Request, StatusCode};
    use http_body_util::BodyExt;
    use tower::ServiceExt;

    use super::*;
    use crate::db::{PgProbe, lazy_pool};

    async fn body_text(body: Body) -> String {
        let bytes = body.collect().await.expect("body").to_bytes();
        String::from_utf8(bytes.to_vec()).expect("utf-8 body")
    }

    #[tokio::test]
    async fn login_reports_a_database_outage_without_secrets() {
        let password = "closed-port-secret";
        let vars = std::collections::HashMap::from([
            ("DATABASE_HOST".to_owned(), "127.0.0.1".to_owned()),
            ("DATABASE_PORT".to_owned(), "1".to_owned()),
            (
                "DATABASE_NAME".to_owned(),
                "zoom_accounting_test".to_owned(),
            ),
            ("DATABASE_USER".to_owned(), "zoom_app".to_owned()),
            ("DATABASE_PASSWORD".to_owned(), password.to_owned()),
            (
                "SESSION_MAC_KEY".to_owned(),
                "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff".to_owned(),
            ),
            ("DATABASE_CONNECT_TIMEOUT_SECS".to_owned(), "1".to_owned()),
            ("DATABASE_QUERY_TIMEOUT_SECS".to_owned(), "1".to_owned()),
        ]);
        let config = crate::config::Config::from_map(&vars).unwrap();
        let pool = lazy_pool(&config);
        let state = crate::isolated_api_state(
            pool.clone(),
            config.auth,
            std::sync::Arc::new(PgProbe::new(
                pool,
                config.query_timeout,
                password.to_owned(),
            )),
        );
        let response = router(state)
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/login")
                    .header("content-type", "application/json")
                    .body(Body::from(
                        r#"{"username":"missing.user","password":"not-the-password"}"#,
                    ))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::SERVICE_UNAVAILABLE);
        let text = body_text(response.into_body()).await;
        assert_eq!(text, r#"{"error":"database_unavailable"}"#);
        assert!(!text.contains(password));
    }
}
