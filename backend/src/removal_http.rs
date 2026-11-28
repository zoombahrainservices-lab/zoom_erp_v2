use axum::extract::{Path, State};
use axum::routing::post;
use axum::{Json, Router};
use serde::Deserialize;
use serde_json::{Value, json};
use uuid::Uuid;

use crate::access;
use crate::api_error::ApiError;
use crate::extract::CurrentAccount;
use crate::removal;
use crate::state::ApiState;

pub fn routes() -> Router<ApiState> {
    Router::new()
        .route(
            "/companies/{company_id}/record-actions/preview",
            post(preview),
        )
        .route("/companies/{company_id}/record-actions", post(apply))
}

#[derive(Deserialize)]
struct PreviewBody {
    kind: String,
    ids: Vec<Uuid>,
}

#[derive(Deserialize)]
struct ApplyBody {
    kind: String,
    ids: Vec<Uuid>,
    action: String,
    #[serde(default)]
    reason: String,
    #[serde(default)]
    accounting_date: String,
    idempotency_key: String,
}

async fn preview(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Json(body): Json<PreviewBody>,
) -> Result<Json<Value>, ApiError> {
    let scope = access::scope(&state.pool, account.id, company_id, "write_journals").await?;
    let plans = removal::preview(&state.pool, &scope, &body.kind, &body.ids).await?;
    Ok(Json(removal::summary(&plans)))
}

async fn apply(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Json(body): Json<ApplyBody>,
) -> Result<Json<Value>, ApiError> {
    let scope = access::scope(&state.pool, account.id, company_id, "write_journals").await?;
    let results = removal::apply(
        &state.pool,
        &scope,
        account.id,
        &account.token_hash,
        &body.kind,
        &body.ids,
        &body.action,
        &body.reason,
        &body.accounting_date,
        &body.idempotency_key,
    )
    .await?;
    Ok(Json(json!({ "results": results })))
}
