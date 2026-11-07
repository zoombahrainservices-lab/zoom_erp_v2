use axum::extract::FromRequestParts;
use axum::http::request::Parts;
use axum::http::{HeaderMap, StatusCode, header};

use crate::session::{self, Account, SessionError};
use crate::state::ApiState;

pub struct CurrentAccount(pub Account);

impl FromRequestParts<ApiState> for CurrentAccount {
    type Rejection = (StatusCode, axum::Json<serde_json::Value>);

    async fn from_request_parts(
        parts: &mut Parts,
        state: &ApiState,
    ) -> Result<Self, Self::Rejection> {
        let Some(token) = bearer_token(&parts.headers) else {
            return Err(rejection(
                StatusCode::UNAUTHORIZED,
                "authentication_required",
            ));
        };
        let remote = crate::diagnostics::request_is_remote(&parts.headers);
        match session::authenticate(&state.pool, state.auth, &token, remote).await {
            Ok(account) => Ok(CurrentAccount(account)),
            Err(SessionError::Unavailable) => Err(rejection(
                StatusCode::SERVICE_UNAVAILABLE,
                "database_unavailable",
            )),
            Err(SessionError::RemoteSessionRequired) => Err(rejection(
                StatusCode::UNAUTHORIZED,
                "remote_sign_in_required",
            )),
            Err(
                SessionError::InvalidCredentials
                | SessionError::Unauthenticated
                | SessionError::NotFound
                | SessionError::MfaEnrollmentRequired
                | SessionError::MfaLocalOnly
                | SessionError::MfaAlreadyEnrolled
                | SessionError::MfaNotPending
                | SessionError::InvalidCode
                | SessionError::Throttled,
            ) => Err(rejection(
                StatusCode::UNAUTHORIZED,
                "authentication_required",
            )),
        }
    }
}

pub fn bearer_token(headers: &HeaderMap) -> Option<String> {
    let value = headers.get(header::AUTHORIZATION)?.to_str().ok()?;
    let token = value.strip_prefix("Bearer ")?.trim();
    if token.is_empty() || token.len() > 128 {
        None
    } else {
        Some(token.to_owned())
    }
}

fn rejection(status: StatusCode, error: &str) -> (StatusCode, axum::Json<serde_json::Value>) {
    (status, axum::Json(serde_json::json!({ "error": error })))
}
