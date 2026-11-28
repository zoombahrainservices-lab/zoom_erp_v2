use axum::extract::rejection::JsonRejection;
use axum::extract::{Path, Query, State};
use axum::routing::{get, post};
use axum::{Json, Router};
use serde::Deserialize;
use uuid::Uuid;

use crate::access::{self, View};
use crate::api_error::ApiError;
use crate::commercial::{
    self, AssetSaleBody, CommercialBody, ConvertBody, DeliveryBody, OtherIncomeBody, PhysicalBody,
};
use crate::extract::CurrentAccount;
use crate::state::ApiState;

pub fn routes() -> Router<ApiState> {
    Router::new()
        .route(
            "/companies/{company_id}/proformas",
            get(list_proformas).post(create_proforma),
        )
        .route(
            "/companies/{company_id}/proformas/{id}",
            get(get_proforma).put(update_proforma),
        )
        .route(
            "/companies/{company_id}/proformas/{id}/issue",
            post(issue_proforma),
        )
        .route(
            "/companies/{company_id}/proformas/{id}/convert",
            post(convert_proforma),
        )
        .route(
            "/companies/{company_id}/sales-orders",
            get(list_orders).post(create_order),
        )
        .route(
            "/companies/{company_id}/sales-orders/{id}",
            get(get_order).put(update_order),
        )
        .route(
            "/companies/{company_id}/sales-orders/{id}/confirm",
            post(confirm_order),
        )
        .route(
            "/companies/{company_id}/sales-orders/{id}/invoice",
            post(invoice_order),
        )
        .route(
            "/companies/{company_id}/quotations/{id}/sales-order",
            post(order_from_quotation),
        )
        .route(
            "/companies/{company_id}/delivery-notes",
            get(list_deliveries).post(create_delivery),
        )
        .route(
            "/companies/{company_id}/delivery-notes/{id}",
            get(get_delivery).put(update_delivery),
        )
        .route(
            "/companies/{company_id}/delivery-notes/{id}/issue",
            post(issue_delivery),
        )
        .route(
            "/companies/{company_id}/invoices/{id}/delivery-notes",
            get(invoice_deliveries),
        )
        .route(
            "/companies/{company_id}/asset-sales",
            get(list_asset_sales).post(create_asset_sale),
        )
        .route(
            "/companies/{company_id}/other-income",
            get(list_other_income).post(post_other_income),
        )
        .route(
            "/companies/{company_id}/physical-returns",
            post(save_physical),
        )
}

#[derive(Deserialize)]
struct ListQuery {
    vertical: Option<String>,
}

#[derive(Deserialize)]
struct VersionBody {
    version: i64,
}

async fn visible_filter(
    state: &ApiState,
    account: &crate::session::Account,
    company_id: Uuid,
    permission: &str,
    vertical: Option<&str>,
) -> Result<(Uuid, Option<Vec<Uuid>>, bool), ApiError> {
    let scope = access::scope(&state.pool, account.id, company_id, permission).await?;
    let filter = scope.list_filter(View::parse(vertical)?)?;
    Ok((account.id, filter.ids, filter.unassigned))
}

async fn list_proformas(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<ListQuery>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let (_, ids, unassigned) = visible_filter(
        &state,
        &account,
        company_id,
        "read_ledger",
        query.vertical.as_deref(),
    )
    .await?;
    Ok(Json(
        commercial::list_proformas(&state.pool, company_id, ids, unassigned).await?,
    ))
}

async fn create_proforma(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<CommercialBody>, JsonRejection>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let _ = access::scope(&state.pool, account.id, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| ApiError::InvalidRequest)?;
    Ok(Json(
        commercial::save_proforma(
            &state.pool,
            company_id,
            account.id,
            &account.token_hash,
            None,
            body,
        )
        .await?,
    ))
}

async fn get_proforma(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, id)): Path<(Uuid, Uuid)>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let scope = access::scope(&state.pool, account.id, company_id, "read_ledger").await?;
    let document = commercial::get_proforma(&state.pool, company_id, id).await?;
    scope.require_visible(uuid_field(&document, "vertical_id"))?;
    Ok(Json(document))
}

async fn update_proforma(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, id)): Path<(Uuid, Uuid)>,
    body: Result<Json<CommercialBody>, JsonRejection>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let _ = access::scope(&state.pool, account.id, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| ApiError::InvalidRequest)?;
    Ok(Json(
        commercial::save_proforma(
            &state.pool,
            company_id,
            account.id,
            &account.token_hash,
            Some(id),
            body,
        )
        .await?,
    ))
}

async fn issue_proforma(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, id)): Path<(Uuid, Uuid)>,
    body: Result<Json<VersionBody>, JsonRejection>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let _ = access::scope(&state.pool, account.id, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| ApiError::InvalidRequest)?;
    Ok(Json(
        commercial::issue_proforma(
            &state.pool,
            company_id,
            account.id,
            &account.token_hash,
            id,
            body.version,
        )
        .await?,
    ))
}

async fn convert_proforma(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, id)): Path<(Uuid, Uuid)>,
    body: Result<Json<ConvertBody>, JsonRejection>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let _ = access::scope(&state.pool, account.id, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| ApiError::InvalidRequest)?;
    Ok(Json(
        commercial::convert_proforma(
            &state.pool,
            company_id,
            account.id,
            &account.token_hash,
            id,
            body,
        )
        .await?,
    ))
}

async fn list_orders(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<ListQuery>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let (_, ids, unassigned) = visible_filter(
        &state,
        &account,
        company_id,
        "read_ledger",
        query.vertical.as_deref(),
    )
    .await?;
    Ok(Json(
        commercial::list_orders(&state.pool, company_id, ids, unassigned).await?,
    ))
}

async fn create_order(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<CommercialBody>, JsonRejection>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let _ = access::scope(&state.pool, account.id, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| ApiError::InvalidRequest)?;
    Ok(Json(
        commercial::save_order(
            &state.pool,
            company_id,
            account.id,
            &account.token_hash,
            None,
            body,
        )
        .await?,
    ))
}

async fn get_order(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, id)): Path<(Uuid, Uuid)>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let scope = access::scope(&state.pool, account.id, company_id, "read_ledger").await?;
    let document = commercial::get_order(&state.pool, company_id, id).await?;
    scope.require_visible(uuid_field(&document, "vertical_id"))?;
    Ok(Json(document))
}

async fn update_order(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, id)): Path<(Uuid, Uuid)>,
    body: Result<Json<CommercialBody>, JsonRejection>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let _ = access::scope(&state.pool, account.id, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| ApiError::InvalidRequest)?;
    Ok(Json(
        commercial::save_order(
            &state.pool,
            company_id,
            account.id,
            &account.token_hash,
            Some(id),
            body,
        )
        .await?,
    ))
}

async fn confirm_order(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, id)): Path<(Uuid, Uuid)>,
    body: Result<Json<VersionBody>, JsonRejection>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let _ = access::scope(&state.pool, account.id, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| ApiError::InvalidRequest)?;
    Ok(Json(
        commercial::confirm_order(
            &state.pool,
            company_id,
            account.id,
            &account.token_hash,
            id,
            body.version,
        )
        .await?,
    ))
}

async fn invoice_order(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, id)): Path<(Uuid, Uuid)>,
    body: Result<Json<ConvertBody>, JsonRejection>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let _ = access::scope(&state.pool, account.id, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| ApiError::InvalidRequest)?;
    Ok(Json(
        commercial::invoice_from_order(
            &state.pool,
            company_id,
            account.id,
            &account.token_hash,
            id,
            body,
        )
        .await?,
    ))
}

async fn order_from_quotation(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, id)): Path<(Uuid, Uuid)>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let _ = access::scope(&state.pool, account.id, company_id, "write_journals").await?;
    Ok(Json(
        commercial::order_from_quotation(
            &state.pool,
            company_id,
            account.id,
            &account.token_hash,
            id,
        )
        .await?,
    ))
}

async fn list_deliveries(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<ListQuery>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let (_, ids, unassigned) = visible_filter(
        &state,
        &account,
        company_id,
        "read_ledger",
        query.vertical.as_deref(),
    )
    .await?;
    Ok(Json(
        commercial::list_deliveries(&state.pool, company_id, ids, unassigned).await?,
    ))
}

async fn create_delivery(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<DeliveryBody>, JsonRejection>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let _ = access::scope(&state.pool, account.id, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| ApiError::InvalidRequest)?;
    Ok(Json(
        commercial::save_delivery(
            &state.pool,
            company_id,
            account.id,
            &account.token_hash,
            None,
            body,
        )
        .await?,
    ))
}

async fn get_delivery(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, id)): Path<(Uuid, Uuid)>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let _ = access::scope(&state.pool, account.id, company_id, "read_ledger").await?;
    Ok(Json(
        commercial::get_delivery(&state.pool, company_id, id).await?,
    ))
}

async fn update_delivery(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, id)): Path<(Uuid, Uuid)>,
    body: Result<Json<DeliveryBody>, JsonRejection>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let _ = access::scope(&state.pool, account.id, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| ApiError::InvalidRequest)?;
    Ok(Json(
        commercial::save_delivery(
            &state.pool,
            company_id,
            account.id,
            &account.token_hash,
            Some(id),
            body,
        )
        .await?,
    ))
}

async fn issue_delivery(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, id)): Path<(Uuid, Uuid)>,
    body: Result<Json<VersionBody>, JsonRejection>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let _ = access::scope(&state.pool, account.id, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| ApiError::InvalidRequest)?;
    Ok(Json(
        commercial::issue_delivery(
            &state.pool,
            company_id,
            account.id,
            &account.token_hash,
            id,
            body.version,
        )
        .await?,
    ))
}

async fn invoice_deliveries(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, id)): Path<(Uuid, Uuid)>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let scope = access::scope(&state.pool, account.id, company_id, "read_ledger").await?;
    let vertical = crate::sales::document_vertical(
        &state.pool,
        company_id,
        crate::sales::DocumentKind::Invoice,
        id,
    )
    .await?;
    scope.require_visible(vertical)?;
    Ok(Json(
        commercial::deliveries_for_invoice(&state.pool, company_id, id).await?,
    ))
}

async fn list_asset_sales(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let _ = access::scope(&state.pool, account.id, company_id, "read_ledger").await?;
    Ok(Json(
        commercial::list_asset_sales(&state.pool, company_id).await?,
    ))
}

async fn create_asset_sale(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<AssetSaleBody>, JsonRejection>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let _ = access::scope(&state.pool, account.id, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| ApiError::InvalidRequest)?;
    Ok(Json(
        commercial::save_asset_sale(&state.pool, company_id, account.id, body).await?,
    ))
}

async fn list_other_income(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<ListQuery>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let (_, ids, unassigned) = visible_filter(
        &state,
        &account,
        company_id,
        "read_ledger",
        query.vertical.as_deref(),
    )
    .await?;
    Ok(Json(
        commercial::list_other_income(&state.pool, company_id, ids, unassigned).await?,
    ))
}

async fn post_other_income(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<OtherIncomeBody>, JsonRejection>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let _ = access::scope(&state.pool, account.id, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| ApiError::InvalidRequest)?;
    Ok(Json(
        commercial::post_other_income(
            &state.pool,
            company_id,
            account.id,
            &account.token_hash,
            body,
        )
        .await?,
    ))
}

async fn save_physical(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<PhysicalBody>, JsonRejection>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let _ = access::scope(&state.pool, account.id, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| ApiError::InvalidRequest)?;
    Ok(Json(
        commercial::save_physical_returns(&state.pool, company_id, account.id, body).await?,
    ))
}

fn uuid_field(document: &serde_json::Value, name: &str) -> Option<Uuid> {
    document
        .get(name)
        .and_then(|value| value.as_str())
        .and_then(|value| Uuid::parse_str(value).ok())
}
