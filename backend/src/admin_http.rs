use axum::extract::{Path, State};
use axum::http::StatusCode;
use axum::routing::{get, post, put};
use axum::{Json, Router};
use serde::{Deserialize, Serialize};
use sqlx::PgPool;
use uuid::Uuid;

use crate::access::{self, AccessError, Vertical};
use crate::extract::CurrentAccount;
use crate::password::{PasswordError, hash_password, permissions_for};
use crate::provision::{normalize_company_name, normalize_username, normalize_vertical_code};
use crate::sales as sales_reports;
use crate::state::ApiState;

const OVERVIEW_NOTE: &str = "Each company is shown separately in its own currency. Figures are not added together, are not consolidated statements, and no intercompany eliminations are applied.";
const FIGURES_WITHHELD: &str = "Needs access to all verticals of this company.";

pub fn routes() -> Router<ApiState> {
    Router::new()
        .route("/companies/{company_id}/verticals", get(company_verticals))
        .route("/group-overview", get(group_overview))
        .route("/admin/context", get(admin_context))
        .route("/admin/users", post(create_user))
        .route("/admin/groups", post(create_group))
        .route("/admin/groups/{group_id}/companies", post(link_company))
        .route(
            "/admin/groups/{group_id}/administrators",
            put(set_group_administrator),
        )
        .route("/admin/companies", post(create_company))
        .route(
            "/admin/companies/{company_id}/verticals",
            get(admin_verticals).post(create_vertical),
        )
        .route(
            "/admin/companies/{company_id}/verticals/{vertical_id}",
            put(update_vertical),
        )
        .route(
            "/admin/companies/{company_id}/members",
            get(list_members).put(set_membership),
        )
        .route(
            "/admin/companies/{company_id}/members/{user_id}",
            axum::routing::delete(revoke_membership),
        )
}

#[derive(Serialize)]
struct VerticalsBody {
    role: String,
    all_verticals: bool,
    unassigned_visible: bool,
    verticals: Vec<Vertical>,
    unassigned_policy: &'static str,
    allocation_policy: &'static str,
    master_data_policy: &'static str,
}

async fn company_verticals(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<VerticalsBody>, AdminError> {
    let scope = access::scope(&state.pool, account.id, company_id, "view_company").await?;
    let verticals = access::visible_verticals(&state.pool, &scope).await?;
    Ok(Json(VerticalsBody {
        role: scope.role,
        all_verticals: scope.all_verticals,
        unassigned_visible: scope.all_verticals,
        verticals,
        unassigned_policy: access::UNASSIGNED_POLICY,
        allocation_policy: access::ALLOCATION_POLICY,
        master_data_policy: access::MASTER_DATA_POLICY,
    }))
}

#[derive(Serialize)]
struct OverviewBody {
    note: &'static str,
    as_of: String,
    companies: Vec<OverviewCompany>,
}

#[derive(Serialize)]
struct OverviewCompany {
    id: Uuid,
    name: String,
    business_group_id: Option<Uuid>,
    business_group_name: Option<String>,
    role: String,
    all_verticals: bool,
    currency_code: Option<String>,
    receivables_outstanding: Option<String>,
    unallocated_receipts: Option<String>,
    withheld_reason: Option<&'static str>,
}

/// Lists the member's companies side by side. Figures appear only where the
/// member can read the complete books of that company.
async fn group_overview(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
) -> Result<Json<OverviewBody>, AdminError> {
    let as_of = sqlx::query_scalar::<_, String>("SELECT current_date::text")
        .fetch_one(&state.pool)
        .await
        .map_err(database)?;
    let companies = crate::session::companies(&state.pool, account.id)
        .await
        .map_err(|_| AdminError::Unavailable)?;
    let mut rows = Vec::with_capacity(companies.len());
    for company in companies {
        if permissions_for(&company.role).is_empty() {
            continue;
        }
        let currency_code = sqlx::query_scalar::<_, String>(
            "SELECT currency_code FROM accounting_settings WHERE company_id = $1",
        )
        .bind(company.id)
        .fetch_optional(&state.pool)
        .await
        .map_err(database)?;
        let complete =
            company.all_verticals && crate::password::allows(&company.role, "read_ledger");
        let (receivables_outstanding, unallocated_receipts, withheld_reason) =
            if complete && currency_code.is_some() {
                let aging = sales_reports::aging_report(
                    &state.pool,
                    company.id,
                    None,
                    &as_of,
                    None,
                    1,
                    &access::RowFilter::everything(),
                )
                .await
                .map_err(|_| AdminError::Unavailable)?;
                (
                    Some(aging.outstanding_total),
                    Some(aging.unallocated_receipts),
                    None,
                )
            } else if complete {
                (None, None, Some("Accounting settings are not set up yet."))
            } else {
                (None, None, Some(FIGURES_WITHHELD))
            };
        rows.push(OverviewCompany {
            id: company.id,
            name: company.name,
            business_group_id: company.business_group_id,
            business_group_name: company.business_group_name,
            role: company.role,
            all_verticals: company.all_verticals,
            currency_code,
            receivables_outstanding,
            unallocated_receipts,
            withheld_reason,
        });
    }
    Ok(Json(OverviewBody {
        note: OVERVIEW_NOTE,
        as_of,
        companies: rows,
    }))
}

#[derive(Serialize)]
struct ContextBody {
    platform_administrator: bool,
    groups: Vec<GroupBody>,
    companies: Vec<AdminCompanyBody>,
}

#[derive(Serialize, sqlx::FromRow)]
struct GroupBody {
    id: Uuid,
    name: String,
}

#[derive(Serialize, sqlx::FromRow)]
struct AdminCompanyBody {
    id: Uuid,
    name: String,
    business_group_id: Option<Uuid>,
    business_group_name: Option<String>,
    authority: String,
}

/// What the signed-in user may administer. Administration rights never
/// include reading a company's accounting records.
async fn admin_context(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
) -> Result<Json<ContextBody>, AdminError> {
    let groups = sqlx::query_as::<_, GroupBody>(
        "SELECT id, name FROM business_groups
         WHERE $2 OR id IN (SELECT group_id FROM business_group_administrators WHERE user_id = $1)
         ORDER BY lower(name), id",
    )
    .bind(account.id)
    .bind(account.platform_administrator)
    .fetch_all(&state.pool)
    .await
    .map_err(database)?;
    let companies = sqlx::query_as::<_, AdminCompanyBody>(
        "SELECT * FROM (
            SELECT companies.id, companies.name, companies.business_group_id,
                   business_groups.name AS business_group_name,
                   company_admin_authority_as_session($1, companies.id) AS authority
            FROM companies
            LEFT JOIN business_groups ON business_groups.id = companies.business_group_id
         ) visible
         WHERE authority IS NOT NULL
         ORDER BY lower(name), id",
    )
    .bind(account.token_hash.as_slice())
    .fetch_all(&state.pool)
    .await
    .map_err(database)?;
    Ok(Json(ContextBody {
        platform_administrator: account.platform_administrator,
        groups,
        companies,
    }))
}

#[derive(Deserialize)]
struct NewUserBody {
    username: String,
    password: String,
}

#[derive(Serialize)]
struct CreatedBody {
    id: Uuid,
}

async fn create_user(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    body: Result<Json<NewUserBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<CreatedBody>, AdminError> {
    let Json(body) = body.map_err(|_| AdminError::InvalidRequest)?;
    let username = normalize_username(&body.username).ok_or(AdminError::Validation(
        "username_invalid",
        "Usernames must be 1-64 characters: letters, digits, dots, underscores, or hyphens.",
    ))?;
    let _permit = state
        .hashes
        .acquire()
        .await
        .map_err(|_| AdminError::Unavailable)?;
    let password = body.password;
    let hash = tokio::task::spawn_blocking(move || hash_password(&password))
        .await
        .map_err(|_| AdminError::Unavailable)?
        .map_err(|error| match error {
            PasswordError::TooShort | PasswordError::TooLong => {
                AdminError::Validation("password_invalid", "Passwords must be 12-128 characters.")
            }
            PasswordError::Random | PasswordError::Hash => AdminError::Unavailable,
        })?;
    let id = sqlx::query_scalar::<_, Uuid>("SELECT admin_create_user_as_session($1, $2, $3)")
        .bind(account.token_hash.as_slice())
        .bind(&username)
        .bind(hash)
        .fetch_one(&state.pool)
        .await
        .map_err(database)?;
    Ok(Json(CreatedBody { id }))
}

#[derive(Deserialize)]
struct NameBody {
    name: String,
}

async fn create_group(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    body: Result<Json<NameBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<CreatedBody>, AdminError> {
    let Json(body) = body.map_err(|_| AdminError::InvalidRequest)?;
    let name = valid_name(&body.name)?;
    let id = sqlx::query_scalar::<_, Uuid>("SELECT admin_create_group_as_session($1, $2)")
        .bind(account.token_hash.as_slice())
        .bind(name)
        .fetch_one(&state.pool)
        .await
        .map_err(database)?;
    Ok(Json(CreatedBody { id }))
}

#[derive(Deserialize)]
struct LinkBody {
    company_id: Uuid,
}

async fn link_company(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(group_id): Path<Uuid>,
    body: Result<Json<LinkBody>, axum::extract::rejection::JsonRejection>,
) -> Result<StatusCode, AdminError> {
    let Json(body) = body.map_err(|_| AdminError::InvalidRequest)?;
    sqlx::query("SELECT admin_link_company_as_session($1, $2, $3)")
        .bind(account.token_hash.as_slice())
        .bind(body.company_id)
        .bind(group_id)
        .execute(&state.pool)
        .await
        .map_err(database)?;
    Ok(StatusCode::NO_CONTENT)
}

#[derive(Deserialize)]
struct GroupAdministratorBody {
    username: String,
    grant: bool,
}

async fn set_group_administrator(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(group_id): Path<Uuid>,
    body: Result<Json<GroupAdministratorBody>, axum::extract::rejection::JsonRejection>,
) -> Result<StatusCode, AdminError> {
    let Json(body) = body.map_err(|_| AdminError::InvalidRequest)?;
    let target = user_id(&state.pool, &body.username).await?;
    sqlx::query("SELECT admin_set_group_administrator_as_session($1, $2, $3, $4)")
        .bind(account.token_hash.as_slice())
        .bind(group_id)
        .bind(target)
        .bind(body.grant)
        .execute(&state.pool)
        .await
        .map_err(database)?;
    Ok(StatusCode::NO_CONTENT)
}

#[derive(Deserialize)]
struct NewCompanyBody {
    name: String,
    business_group_id: Option<Uuid>,
}

async fn create_company(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    body: Result<Json<NewCompanyBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<CreatedBody>, AdminError> {
    let Json(body) = body.map_err(|_| AdminError::InvalidRequest)?;
    let name = valid_name(&body.name)?;
    let id = sqlx::query_scalar::<_, Uuid>("SELECT admin_create_company_as_session($1, $2, $3)")
        .bind(account.token_hash.as_slice())
        .bind(name)
        .bind(body.business_group_id)
        .fetch_one(&state.pool)
        .await
        .map_err(database)?;
    Ok(Json(CreatedBody { id }))
}

#[derive(Serialize)]
struct AdminVerticalsBody {
    verticals: Vec<Vertical>,
}

async fn admin_verticals(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<AdminVerticalsBody>, AdminError> {
    let authority =
        require_authority(&state.pool, account.token_hash.as_slice(), company_id).await?;
    let verticals = sqlx::query_as::<_, Vertical>(
        "SELECT id, code, name, active FROM business_verticals
         WHERE company_id = $1
           AND ($2 <> 'company_selected' OR id IN (
                SELECT vertical_id FROM membership_verticals
                WHERE user_id = $3 AND company_id = $1
           ))
         ORDER BY lower(code), id",
    )
    .bind(company_id)
    .bind(authority)
    .bind(account.id)
    .fetch_all(&state.pool)
    .await
    .map_err(database)?;
    Ok(Json(AdminVerticalsBody { verticals }))
}

#[derive(Deserialize)]
struct NewVerticalBody {
    code: String,
    name: String,
}

async fn create_vertical(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<NewVerticalBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<CreatedBody>, AdminError> {
    let Json(body) = body.map_err(|_| AdminError::InvalidRequest)?;
    let code = normalize_vertical_code(&body.code).ok_or(AdminError::Validation(
        "vertical_code_invalid",
        "Vertical codes are 1-12 letters, digits, or hyphens.",
    ))?;
    let name = valid_name(&body.name)?;
    let id = sqlx::query_scalar::<_, Uuid>(
        "SELECT admin_save_vertical_as_session($1, $2, NULL, $3, $4, true)",
    )
    .bind(account.token_hash.as_slice())
    .bind(company_id)
    .bind(code)
    .bind(name)
    .fetch_one(&state.pool)
    .await
    .map_err(database)?;
    Ok(Json(CreatedBody { id }))
}

#[derive(Deserialize)]
struct VerticalUpdateBody {
    name: String,
    active: bool,
}

async fn update_vertical(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, vertical_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<VerticalUpdateBody>, axum::extract::rejection::JsonRejection>,
) -> Result<StatusCode, AdminError> {
    let Json(body) = body.map_err(|_| AdminError::InvalidRequest)?;
    let name = valid_name(&body.name)?;
    sqlx::query("SELECT admin_save_vertical_as_session($1, $2, $3, NULL, $4, $5)")
        .bind(account.token_hash.as_slice())
        .bind(company_id)
        .bind(vertical_id)
        .bind(name)
        .bind(body.active)
        .execute(&state.pool)
        .await
        .map_err(database)?;
    Ok(StatusCode::NO_CONTENT)
}

#[derive(Serialize)]
struct MembersBody {
    authority: String,
    members: Vec<MemberBody>,
}

#[derive(Serialize)]
struct MemberBody {
    user_id: Uuid,
    username: String,
    disabled: bool,
    role: String,
    all_verticals: bool,
    verticals: Vec<String>,
    permissions: Vec<&'static str>,
    complete_books: bool,
}

/// The effective access of every member: role, permissions, and the
/// verticals their records and reports are limited to.
async fn list_members(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<MembersBody>, AdminError> {
    let authority =
        require_authority(&state.pool, account.token_hash.as_slice(), company_id).await?;
    let rows = sqlx::query_as::<_, (Uuid, String, bool, String, bool, Vec<String>)>(
        "SELECT users.id, users.username, users.disabled_at IS NOT NULL,
                memberships.role, memberships.all_verticals,
                ARRAY(
                    SELECT verticals.code FROM membership_verticals grants
                    JOIN business_verticals verticals ON verticals.id = grants.vertical_id
                    WHERE grants.user_id = memberships.user_id
                      AND grants.company_id = memberships.company_id
                    ORDER BY lower(verticals.code)
                )
         FROM company_memberships memberships
         JOIN users ON users.id = memberships.user_id
         WHERE memberships.company_id = $1
         ORDER BY lower(users.username), users.id",
    )
    .bind(company_id)
    .fetch_all(&state.pool)
    .await
    .map_err(database)?;
    Ok(Json(MembersBody {
        authority,
        members: rows
            .into_iter()
            .map(|(user_id, username, disabled, role, all, verticals)| {
                let permissions = if disabled {
                    Vec::new()
                } else {
                    permissions_for(&role).to_vec()
                };
                MemberBody {
                    user_id,
                    username,
                    disabled,
                    complete_books: all && !disabled && permissions.contains(&"read_ledger"),
                    role,
                    all_verticals: all,
                    verticals,
                    permissions,
                }
            })
            .collect(),
    }))
}

#[derive(Deserialize)]
struct MembershipBody {
    username: String,
    role: String,
    all_verticals: bool,
    #[serde(default)]
    vertical_ids: Vec<Uuid>,
}

async fn set_membership(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<MembershipBody>, axum::extract::rejection::JsonRejection>,
) -> Result<StatusCode, AdminError> {
    let Json(body) = body.map_err(|_| AdminError::InvalidRequest)?;
    let target = user_id(&state.pool, &body.username).await?;
    sqlx::query("SELECT admin_set_membership_as_session($1, $2, $3, $4, $5, $6)")
        .bind(account.token_hash.as_slice())
        .bind(target)
        .bind(company_id)
        .bind(body.role.trim())
        .bind(body.all_verticals)
        .bind(&body.vertical_ids)
        .execute(&state.pool)
        .await
        .map_err(database)?;
    Ok(StatusCode::NO_CONTENT)
}

async fn revoke_membership(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, target)): Path<(Uuid, Uuid)>,
) -> Result<StatusCode, AdminError> {
    sqlx::query("SELECT admin_revoke_membership_as_session($1, $2, $3)")
        .bind(account.token_hash.as_slice())
        .bind(target)
        .bind(company_id)
        .execute(&state.pool)
        .await
        .map_err(database)?;
    Ok(StatusCode::NO_CONTENT)
}

async fn require_authority(
    pool: &PgPool,
    token_hash: &[u8],
    company_id: Uuid,
) -> Result<String, AdminError> {
    sqlx::query_scalar::<_, Option<String>>("SELECT company_admin_authority_as_session($1, $2)")
        .bind(token_hash)
        .bind(company_id)
        .fetch_one(pool)
        .await
        .map_err(database)?
        .ok_or(AdminError::Forbidden(
            "admin_forbidden",
            "You cannot administer this company.",
        ))
}

async fn user_id(pool: &PgPool, username: &str) -> Result<Uuid, AdminError> {
    let username = normalize_username(username).ok_or(AdminError::NotFound)?;
    sqlx::query_scalar::<_, Uuid>(
        "SELECT id FROM users WHERE lower(username) = $1 AND disabled_at IS NULL",
    )
    .bind(username)
    .fetch_optional(pool)
    .await
    .map_err(database)?
    .ok_or(AdminError::NotFound)
}

fn valid_name(input: &str) -> Result<String, AdminError> {
    normalize_company_name(input).ok_or(AdminError::Validation(
        "name_invalid",
        "Names must be 1-120 characters.",
    ))
}

enum AdminError {
    InvalidRequest,
    NotFound,
    Unavailable,
    Validation(&'static str, &'static str),
    Conflict(&'static str, &'static str),
    Forbidden(&'static str, &'static str),
}

impl From<AccessError> for AdminError {
    fn from(error: AccessError) -> Self {
        match error {
            AccessError::NotFound => Self::NotFound,
            AccessError::Unavailable => Self::Unavailable,
            AccessError::InvalidView => Self::Validation(error.code(), error.message()),
            _ => Self::Forbidden(error.code(), error.message()),
        }
    }
}

fn database(error: sqlx::Error) -> AdminError {
    if let Some(database) = error.as_database_error() {
        let mapped = match database.message() {
            "admin_forbidden" => Some(AdminError::Forbidden(
                "admin_forbidden",
                "You cannot make this change.",
            )),
            "self_change" => Some(AdminError::Forbidden(
                "self_change",
                "You cannot change your own access. Ask another administrator.",
            )),
            "outside_scope" => Some(AdminError::Forbidden(
                "outside_scope",
                "You can only grant verticals you hold yourself, and only to members within your verticals.",
            )),
            "role_invalid" => Some(AdminError::Validation(
                "role_invalid",
                "Role must be company_administrator, accountant, or viewer.",
            )),
            "vertical_grant_shape" => Some(AdminError::Validation(
                "vertical_grant_shape",
                "Choose all verticals or specific verticals, not both.",
            )),
            "vertical_unavailable" => Some(AdminError::Validation(
                "vertical_unavailable",
                "Choose active verticals of this company.",
            )),
            "vertical_code_immutable" | "vertical_company_immutable" => Some(AdminError::Conflict(
                "vertical_code_immutable",
                "A vertical's company and code cannot change.",
            )),
            "company_already_linked" => Some(AdminError::Conflict(
                "company_already_linked",
                "That company already belongs to a business group and was not moved.",
            )),
            "not_found" => Some(AdminError::NotFound),
            _ => None,
        };
        if let Some(mapped) = mapped {
            return mapped;
        }
        match database.code().as_deref() {
            Some("23505") => {
                return AdminError::Conflict(
                    "already_exists",
                    "That name or code is already used.",
                );
            }
            Some("23514") => {
                return AdminError::Validation("invalid_input", "Check the values and try again.");
            }
            _ => {}
        }
    }
    tracing::warn!("database request failed");
    AdminError::Unavailable
}

impl axum::response::IntoResponse for AdminError {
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
            Self::Validation(code, message) => (
                StatusCode::UNPROCESSABLE_ENTITY,
                serde_json::json!({"error": code, "message": message}),
            ),
            Self::Conflict(code, message) => (
                StatusCode::CONFLICT,
                serde_json::json!({"error": code, "message": message}),
            ),
            Self::Forbidden(code, message) => (
                StatusCode::FORBIDDEN,
                serde_json::json!({"error": code, "message": message}),
            ),
        };
        (status, Json(body)).into_response()
    }
}
