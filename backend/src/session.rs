use std::time::Duration;

use sqlx::PgPool;
use tokio::sync::Semaphore;
use uuid::Uuid;

use crate::config::AuthSettings;
use crate::password::{verify_dummy, verify_password};
use crate::provision::{self, ProvisionError, normalize_username};
use crate::token::{generate_token, hash_token, valid_token_shape};

#[derive(Debug, Clone)]
pub struct Account {
    pub id: Uuid,
    pub username: String,
    pub platform_administrator: bool,
}

#[derive(Debug, Clone)]
pub struct CompanyAccess {
    pub id: Uuid,
    pub name: String,
    pub role: String,
    pub all_verticals: bool,
    pub vertical_count: i64,
    pub business_group_id: Option<Uuid>,
    pub business_group_name: Option<String>,
}

pub struct LoginSuccess {
    pub token: String,
    pub account: Account,
}

#[derive(Debug)]
pub enum SessionError {
    InvalidCredentials,
    Unauthenticated,
    NotFound,
    Unavailable,
}

pub async fn login(
    pool: &PgPool,
    auth: AuthSettings,
    hashes: &Semaphore,
    username: &str,
    password: &str,
) -> Result<LoginSuccess, SessionError> {
    let Some(username) = normalize_username(username) else {
        let _ = verify_with_limit(hashes, password.to_owned(), None).await?;
        return Err(SessionError::InvalidCredentials);
    };
    if password.len() > crate::password::MAX_PASSWORD_BYTES {
        return Err(SessionError::InvalidCredentials);
    }
    ensure_runtime_cannot_change_schema(pool).await?;

    let user = sqlx::query_as::<_, UserSecret>(
        "SELECT id, username, password_hash, is_platform_admin,
                disabled_at IS NOT NULL AS disabled
         FROM users
         WHERE lower(username) = $1",
    )
    .bind(&username)
    .fetch_optional(pool)
    .await
    .map_err(unavailable)?;

    let failures = failure_count(pool, &username, auth.login_window).await?;
    let throttled = failures >= i64::from(auth.login_max_failures);
    let hash = user.as_ref().map(|row| row.password_hash.clone());
    let verified = verify_with_limit(hashes, password.to_owned(), hash).await?;
    let allowed = verified && user.as_ref().is_some_and(|row| !row.disabled) && !throttled;
    if !allowed {
        provision::record(
            pool,
            "login_failure",
            "failure",
            None,
            user.as_ref().map(|row| row.id),
            None,
            Some(&username),
        )
        .await
        .map_err(provision_error)?;
        return Err(SessionError::InvalidCredentials);
    }
    let user = user.expect("verified user is loaded");
    let token = generate_token().map_err(|_| SessionError::Unavailable)?;
    let token_hash = hash_token(&token);
    let mut transaction = pool.begin().await.map_err(unavailable)?;
    sqlx::query(
        "INSERT INTO sessions (user_id, token_hash, absolute_expires_at)
         VALUES ($1, $2, now() + ($3::float8 * interval '1 second'))",
    )
    .bind(user.id)
    .bind(token_hash.as_slice())
    .bind(auth.session_absolute.as_secs_f64())
    .execute(&mut *transaction)
    .await
    .map_err(unavailable)?;
    sqlx::query(
        "INSERT INTO security_audit_events
            (event_type, outcome, actor_user_id, target_user_id, username)
         VALUES ('login_success', 'success', $1, $1, $2)",
    )
    .bind(user.id)
    .bind(&user.username)
    .execute(&mut *transaction)
    .await
    .map_err(unavailable)?;
    if user.is_platform_admin {
        sqlx::query("SELECT ensure_platform_admin_access($1)")
            .bind(user.id)
            .execute(&mut *transaction)
            .await
            .map_err(unavailable)?;
    }
    transaction.commit().await.map_err(unavailable)?;
    Ok(LoginSuccess {
        token,
        account: Account {
            id: user.id,
            username: user.username,
            platform_administrator: user.is_platform_admin,
        },
    })
}

pub async fn authenticate(
    pool: &PgPool,
    auth: AuthSettings,
    token: &str,
) -> Result<Account, SessionError> {
    if !valid_token_shape(token) {
        return Err(SessionError::Unauthenticated);
    }
    ensure_runtime_cannot_change_schema(pool).await?;
    let token_hash = hash_token(token);
    let account = sqlx::query_as::<_, AccountRow>(
        "UPDATE sessions
         SET last_seen_at = now()
         FROM users
         WHERE sessions.user_id = users.id
           AND sessions.token_hash = $1
           AND sessions.revoked_at IS NULL
           AND users.disabled_at IS NULL
           AND sessions.absolute_expires_at > now()
           AND sessions.last_seen_at + ($2::float8 * interval '1 second') > now()
         RETURNING users.id, users.username, users.is_platform_admin",
    )
    .bind(token_hash.as_slice())
    .bind(auth.session_idle.as_secs_f64())
    .fetch_optional(pool)
    .await
    .map_err(unavailable)?;
    account
        .map(|row| Account {
            id: row.id,
            username: row.username,
            platform_administrator: row.is_platform_admin,
        })
        .ok_or(SessionError::Unauthenticated)
}

pub async fn logout(pool: &PgPool, token: &str) -> Result<(), SessionError> {
    if !valid_token_shape(token) {
        return Ok(());
    }
    let token_hash = hash_token(token);
    let user_id = sqlx::query_scalar::<_, Uuid>(
        "UPDATE sessions
         SET revoked_at = COALESCE(revoked_at, now())
         WHERE token_hash = $1
         RETURNING user_id",
    )
    .bind(token_hash.as_slice())
    .fetch_optional(pool)
    .await
    .map_err(unavailable)?;
    if let Some(user_id) = user_id {
        provision::record(
            pool,
            "logout",
            "success",
            Some(user_id),
            Some(user_id),
            None,
            None,
        )
        .await
        .map_err(provision_error)?;
    }
    Ok(())
}

pub async fn companies(pool: &PgPool, user_id: Uuid) -> Result<Vec<CompanyAccess>, SessionError> {
    let rows = sqlx::query_as::<_, CompanyRow>(COMPANY_ACCESS)
        .bind(user_id)
        .bind(None::<Uuid>)
        .fetch_all(pool)
        .await
        .map_err(unavailable)?;
    Ok(rows.into_iter().map(CompanyRow::into_access).collect())
}

pub async fn company(
    pool: &PgPool,
    user_id: Uuid,
    company_id: Uuid,
) -> Result<CompanyAccess, SessionError> {
    let row = sqlx::query_as::<_, CompanyRow>(COMPANY_ACCESS)
        .bind(user_id)
        .bind(company_id)
        .fetch_optional(pool)
        .await
        .map_err(unavailable)?;
    row.map(CompanyRow::into_access)
        .ok_or(SessionError::NotFound)
}

async fn failure_count(
    pool: &PgPool,
    username: &str,
    window: Duration,
) -> Result<i64, SessionError> {
    sqlx::query_scalar(
        "SELECT COUNT(*)::bigint
         FROM security_audit_events
         WHERE event_type = 'login_failure'
           AND username = $1
           AND occurred_at > now() - ($2::float8 * interval '1 second')",
    )
    .bind(username)
    .bind(window.as_secs_f64())
    .fetch_one(pool)
    .await
    .map_err(unavailable)
}

async fn verify_with_limit(
    hashes: &Semaphore,
    password: String,
    encoded: Option<String>,
) -> Result<bool, SessionError> {
    let permit = match tokio::time::timeout(Duration::from_secs(2), hashes.acquire()).await {
        Ok(Ok(permit)) => permit,
        Ok(Err(_)) => return Err(SessionError::Unavailable),
        Err(_) => return Err(SessionError::Unavailable),
    };
    let verified = tokio::task::spawn_blocking(move || match encoded {
        Some(hash) => verify_password(&password, &hash),
        None => {
            verify_dummy(&password);
            false
        }
    })
    .await
    .unwrap_or(false);
    drop(permit);
    Ok(verified)
}

async fn ensure_runtime_cannot_change_schema(pool: &PgPool) -> Result<(), SessionError> {
    static OK: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
    if OK.load(std::sync::atomic::Ordering::Relaxed) {
        return Ok(());
    }
    let can_create = sqlx::query_scalar::<_, bool>(
        "SELECT has_schema_privilege(current_user, 'public', 'CREATE')",
    )
    .fetch_one(pool)
    .await
    .map_err(unavailable)?;
    if can_create {
        tracing::error!("runtime database role has DDL privileges; refusing authentication");
        return Err(SessionError::Unavailable);
    }
    OK.store(true, std::sync::atomic::Ordering::Relaxed);
    Ok(())
}

#[derive(sqlx::FromRow)]
struct UserSecret {
    id: Uuid,
    username: String,
    password_hash: String,
    is_platform_admin: bool,
    disabled: bool,
}

#[derive(sqlx::FromRow)]
struct AccountRow {
    id: Uuid,
    username: String,
    is_platform_admin: bool,
}

#[derive(sqlx::FromRow)]
struct CompanyRow {
    id: Uuid,
    name: String,
    role: String,
    all_verticals: bool,
    vertical_count: i64,
    business_group_id: Option<Uuid>,
    business_group_name: Option<String>,
}

impl CompanyRow {
    fn into_access(self) -> CompanyAccess {
        CompanyAccess {
            id: self.id,
            name: self.name,
            role: self.role,
            all_verticals: self.all_verticals,
            vertical_count: self.vertical_count,
            business_group_id: self.business_group_id,
            business_group_name: self.business_group_name,
        }
    }
}

const COMPANY_ACCESS: &str = "SELECT companies.id, companies.name, company_memberships.role,
        company_memberships.all_verticals,
        (SELECT COUNT(*) FROM membership_verticals grants
         JOIN business_verticals verticals ON verticals.id = grants.vertical_id
         WHERE grants.user_id = company_memberships.user_id
           AND grants.company_id = company_memberships.company_id
           AND verticals.active)::bigint AS vertical_count,
        companies.business_group_id, business_groups.name AS business_group_name
     FROM company_memberships
     JOIN companies ON companies.id = company_memberships.company_id
     LEFT JOIN business_groups ON business_groups.id = companies.business_group_id
     WHERE company_memberships.user_id = $1
       AND ($2::uuid IS NULL OR companies.id = $2)
     ORDER BY lower(companies.name), companies.id";

fn unavailable(_error: sqlx::Error) -> SessionError {
    tracing::warn!("database request failed");
    SessionError::Unavailable
}

fn provision_error(error: ProvisionError) -> SessionError {
    match error {
        ProvisionError::Database => SessionError::Unavailable,
        _ => SessionError::Unavailable,
    }
}
