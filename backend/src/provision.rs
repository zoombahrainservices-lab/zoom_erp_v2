use sqlx::PgPool;
use uuid::Uuid;

use crate::password::{PasswordError, hash_password};

#[derive(Debug)]
pub enum ProvisionError {
    InvalidUsername,
    InvalidPassword,
    InvalidCompany,
    InvalidRole,
    NotFound,
    AlreadyExists,
    Database,
}

pub fn normalize_username(input: &str) -> Option<String> {
    let value = input.trim().to_lowercase();
    if (1..=64).contains(&value.chars().count())
        && value.chars().all(|character| {
            character.is_ascii_alphanumeric() || matches!(character, '.' | '_' | '-')
        })
    {
        Some(value)
    } else {
        None
    }
}

pub fn normalize_company_name(input: &str) -> Option<String> {
    let value = input.trim();
    if (1..=120).contains(&value.chars().count()) {
        Some(value.to_owned())
    } else {
        None
    }
}

pub fn normalize_role(input: &str) -> Option<&'static str> {
    match input.trim() {
        "company_administrator" => Some("company_administrator"),
        "accountant" => Some("accountant"),
        "viewer" => Some("viewer"),
        _ => None,
    }
}

pub async fn migrate(pool: &PgPool) -> Result<(), sqlx::migrate::MigrateError> {
    // The migration files are embedded when this crate is compiled.
    sqlx::migrate!("./migrations").run(pool).await
}

pub async fn create_user(
    pool: &PgPool,
    username: &str,
    password: &str,
    platform_admin: bool,
) -> Result<Uuid, ProvisionError> {
    let username = normalize_username(username).ok_or(ProvisionError::InvalidUsername)?;
    let password = password.to_owned();
    let password_hash = tokio::task::spawn_blocking(move || hash_password(&password))
        .await
        .map_err(|_| ProvisionError::Database)?
        .map_err(password_error)?;
    let result = sqlx::query_scalar(
        "INSERT INTO users (username, password_hash, is_platform_admin)
         VALUES ($1, $2, $3)
         RETURNING id",
    )
    .bind(&username)
    .bind(password_hash)
    .bind(platform_admin)
    .fetch_one(pool)
    .await;
    let id = map_unique(result)?;
    record(
        pool,
        "user_created",
        "success",
        None,
        Some(id),
        None,
        Some(&username),
    )
    .await?;
    Ok(id)
}

pub async fn create_company(pool: &PgPool, name: &str) -> Result<Uuid, ProvisionError> {
    let name = normalize_company_name(name).ok_or(ProvisionError::InvalidCompany)?;
    let result = sqlx::query_scalar("INSERT INTO companies (name) VALUES ($1) RETURNING id")
        .bind(&name)
        .fetch_one(pool)
        .await;
    let id = map_unique(result)?;
    record(
        pool,
        "company_created",
        "success",
        None,
        None,
        Some(id),
        None,
    )
    .await?;
    Ok(id)
}

pub async fn grant_membership(
    pool: &PgPool,
    username: &str,
    company: &str,
    role: &str,
) -> Result<(), ProvisionError> {
    let username = normalize_username(username).ok_or(ProvisionError::InvalidUsername)?;
    let role = normalize_role(role).ok_or(ProvisionError::InvalidRole)?;
    let company = normalize_company_name(company).ok_or(ProvisionError::InvalidCompany)?;
    let row = sqlx::query_as::<_, (Uuid, Uuid)>(
        "INSERT INTO company_memberships (user_id, company_id, role)
         SELECT users.id, companies.id, $3
         FROM users
         JOIN companies ON lower(companies.name) = lower($2)
         WHERE lower(users.username) = $1
         ON CONFLICT (user_id, company_id) DO UPDATE SET role = EXCLUDED.role
         RETURNING user_id, company_id",
    )
    .bind(&username)
    .bind(&company)
    .bind(role)
    .fetch_optional(pool)
    .await
    .map_err(database_error)?;
    let Some((user_id, company_id)) = row else {
        return Err(ProvisionError::NotFound);
    };
    record(
        pool,
        "membership_granted",
        "success",
        None,
        Some(user_id),
        Some(company_id),
        Some(&username),
    )
    .await
}

pub async fn revoke_membership(
    pool: &PgPool,
    username: &str,
    company: &str,
) -> Result<(), ProvisionError> {
    let username = normalize_username(username).ok_or(ProvisionError::InvalidUsername)?;
    let company = normalize_company_name(company).ok_or(ProvisionError::InvalidCompany)?;
    let row = sqlx::query_as::<_, (Uuid, Uuid)>(
        "DELETE FROM company_memberships
         USING users, companies
         WHERE company_memberships.user_id = users.id
           AND company_memberships.company_id = companies.id
           AND lower(users.username) = $1
           AND lower(companies.name) = lower($2)
         RETURNING company_memberships.user_id, company_memberships.company_id",
    )
    .bind(&username)
    .bind(&company)
    .fetch_optional(pool)
    .await
    .map_err(database_error)?;
    let Some((user_id, company_id)) = row else {
        return Err(ProvisionError::NotFound);
    };
    record(
        pool,
        "membership_revoked",
        "success",
        None,
        Some(user_id),
        Some(company_id),
        Some(&username),
    )
    .await
}

pub async fn disable_user(pool: &PgPool, username: &str) -> Result<(), ProvisionError> {
    let username = normalize_username(username).ok_or(ProvisionError::InvalidUsername)?;
    let id = sqlx::query_scalar(
        "UPDATE users
         SET disabled_at = COALESCE(disabled_at, now())
         WHERE lower(username) = $1
         RETURNING id",
    )
    .bind(&username)
    .fetch_optional(pool)
    .await
    .map_err(database_error)?;
    let Some(id) = id else {
        return Err(ProvisionError::NotFound);
    };
    record(
        pool,
        "user_disabled",
        "success",
        None,
        Some(id),
        None,
        Some(&username),
    )
    .await
}

pub async fn record(
    pool: &PgPool,
    event_type: &str,
    outcome: &str,
    actor_user_id: Option<Uuid>,
    target_user_id: Option<Uuid>,
    company_id: Option<Uuid>,
    username: Option<&str>,
) -> Result<(), ProvisionError> {
    sqlx::query(
        "INSERT INTO security_audit_events
            (event_type, outcome, actor_user_id, target_user_id, company_id, username)
         VALUES ($1, $2, $3, $4, $5, $6)",
    )
    .bind(event_type)
    .bind(outcome)
    .bind(actor_user_id)
    .bind(target_user_id)
    .bind(company_id)
    .bind(username)
    .execute(pool)
    .await
    .map_err(database_error)?;
    Ok(())
}

fn password_error(error: PasswordError) -> ProvisionError {
    match error {
        PasswordError::TooShort | PasswordError::TooLong => ProvisionError::InvalidPassword,
        PasswordError::Random | PasswordError::Hash => ProvisionError::Database,
    }
}

fn map_unique(result: Result<Uuid, sqlx::Error>) -> Result<Uuid, ProvisionError> {
    match result {
        Ok(id) => Ok(id),
        Err(error) if is_unique(&error) => Err(ProvisionError::AlreadyExists),
        Err(error) => Err(database_error(error)),
    }
}

fn is_unique(error: &sqlx::Error) -> bool {
    error
        .as_database_error()
        .and_then(|database| database.code())
        .is_some_and(|code| code == "23505")
}

fn database_error(_error: sqlx::Error) -> ProvisionError {
    tracing::warn!("database request failed");
    ProvisionError::Database
}
