use sqlx::PgPool;
use uuid::Uuid;

use crate::password::{PasswordError, hash_password};

#[derive(Debug)]
pub enum ProvisionError {
    InvalidUsername,
    InvalidPassword,
    InvalidCompany,
    InvalidRole,
    InvalidVertical,
    NotFound,
    AlreadyExists,
    AlreadyLinked,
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

// The migration files are embedded when this crate is compiled.
pub(crate) static MIGRATOR: sqlx::migrate::Migrator = sqlx::migrate!("./migrations");

pub async fn migrate(pool: &PgPool) -> Result<(), sqlx::migrate::MigrateError> {
    MIGRATOR.run(pool).await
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

/// Which business verticals a membership reaches. Every grant states this
/// explicitly; there is no default that reaches every vertical.
#[derive(Debug, Clone)]
pub enum VerticalGrant {
    All,
    Selected(Vec<String>),
}

pub async fn grant_membership(
    pool: &PgPool,
    username: &str,
    company: &str,
    role: &str,
    verticals: &VerticalGrant,
) -> Result<(), ProvisionError> {
    let username = normalize_username(username).ok_or(ProvisionError::InvalidUsername)?;
    let role = normalize_role(role).ok_or(ProvisionError::InvalidRole)?;
    let company = normalize_company_name(company).ok_or(ProvisionError::InvalidCompany)?;
    let mut tx = pool.begin().await.map_err(database_error)?;
    let Some((user_id, company_id)) = sqlx::query_as::<_, (Uuid, Uuid)>(
        "SELECT users.id, companies.id
         FROM users
         JOIN companies ON lower(companies.name) = lower($2)
         WHERE lower(users.username) = $1",
    )
    .bind(&username)
    .bind(&company)
    .fetch_optional(&mut *tx)
    .await
    .map_err(database_error)?
    else {
        return Err(ProvisionError::NotFound);
    };
    let (all, selected) = match verticals {
        VerticalGrant::All => (true, Vec::new()),
        VerticalGrant::Selected(codes) => {
            let mut ids = Vec::with_capacity(codes.len());
            for code in codes {
                let id = sqlx::query_scalar::<_, Uuid>(
                    "SELECT id FROM business_verticals
                     WHERE company_id = $1 AND lower(code) = lower($2) AND active",
                )
                .bind(company_id)
                .bind(code.trim())
                .fetch_optional(&mut *tx)
                .await
                .map_err(database_error)?
                .ok_or(ProvisionError::InvalidVertical)?;
                ids.push(id);
            }
            (false, ids)
        }
    };
    sqlx::query(
        "INSERT INTO company_memberships (user_id, company_id, role, all_verticals)
         VALUES ($1, $2, $3, $4)
         ON CONFLICT (user_id, company_id) DO UPDATE
         SET role = EXCLUDED.role, all_verticals = EXCLUDED.all_verticals, updated_at = now()",
    )
    .bind(user_id)
    .bind(company_id)
    .bind(role)
    .bind(all)
    .execute(&mut *tx)
    .await
    .map_err(database_error)?;
    sqlx::query(
        "DELETE FROM membership_verticals
         WHERE user_id = $1 AND company_id = $2 AND NOT (vertical_id = ANY($3))",
    )
    .bind(user_id)
    .bind(company_id)
    .bind(&selected)
    .execute(&mut *tx)
    .await
    .map_err(database_error)?;
    sqlx::query(
        "INSERT INTO membership_verticals (user_id, company_id, vertical_id)
         SELECT $1, $2, chosen FROM unnest($3::uuid[]) AS chosen
         ON CONFLICT DO NOTHING",
    )
    .bind(user_id)
    .bind(company_id)
    .bind(&selected)
    .execute(&mut *tx)
    .await
    .map_err(database_error)?;
    let detail = if all {
        format!("role {role}; verticals all")
    } else {
        format!("role {role}; verticals {} selected", selected.len())
    };
    sqlx::query(
        "INSERT INTO security_audit_events
            (event_type, outcome, target_user_id, company_id, username, detail)
         VALUES ('membership_granted', 'success', $1, $2, $3, $4)",
    )
    .bind(user_id)
    .bind(company_id)
    .bind(&username)
    .bind(detail)
    .execute(&mut *tx)
    .await
    .map_err(database_error)?;
    tx.commit().await.map_err(database_error)
}

pub fn normalize_vertical_code(input: &str) -> Option<String> {
    let value = input.trim();
    if (1..=12).contains(&value.len())
        && value
            .chars()
            .all(|character| character.is_ascii_alphanumeric() || character == '-')
    {
        Some(value.to_owned())
    } else {
        None
    }
}

pub async fn create_group(pool: &PgPool, name: &str) -> Result<Uuid, ProvisionError> {
    let name = normalize_company_name(name).ok_or(ProvisionError::InvalidCompany)?;
    let result = sqlx::query_scalar("INSERT INTO business_groups (name) VALUES ($1) RETURNING id")
        .bind(&name)
        .fetch_one(pool)
        .await;
    let id = map_unique(result)?;
    record(
        pool,
        "business_group_created",
        "success",
        None,
        None,
        None,
        None,
    )
    .await?;
    Ok(id)
}

/// Links an unlinked company to a business group. A company that already
/// belongs to a group is never moved.
pub async fn link_company(pool: &PgPool, company: &str, group: &str) -> Result<(), ProvisionError> {
    let company = normalize_company_name(company).ok_or(ProvisionError::InvalidCompany)?;
    let group = normalize_company_name(group).ok_or(ProvisionError::InvalidCompany)?;
    let row = sqlx::query_as::<_, (Uuid, Option<Uuid>, Option<Uuid>)>(
        "SELECT companies.id, companies.business_group_id,
                (SELECT id FROM business_groups WHERE lower(name) = lower($2))
         FROM companies WHERE lower(companies.name) = lower($1)",
    )
    .bind(&company)
    .bind(&group)
    .fetch_optional(pool)
    .await
    .map_err(database_error)?;
    let Some((company_id, current, Some(group_id))) = row else {
        return Err(ProvisionError::NotFound);
    };
    if current.is_some() {
        return Err(ProvisionError::AlreadyLinked);
    }
    let updated = sqlx::query(
        "UPDATE companies SET business_group_id = $2
         WHERE id = $1 AND business_group_id IS NULL",
    )
    .bind(company_id)
    .bind(group_id)
    .execute(pool)
    .await
    .map_err(database_error)?;
    if updated.rows_affected() == 0 {
        return Err(ProvisionError::AlreadyLinked);
    }
    record(
        pool,
        "company_linked",
        "success",
        None,
        None,
        Some(company_id),
        None,
    )
    .await
}

pub async fn create_vertical(
    pool: &PgPool,
    company: &str,
    code: &str,
    name: &str,
) -> Result<Uuid, ProvisionError> {
    let company = normalize_company_name(company).ok_or(ProvisionError::InvalidCompany)?;
    let code = normalize_vertical_code(code).ok_or(ProvisionError::InvalidVertical)?;
    let name = normalize_company_name(name).ok_or(ProvisionError::InvalidVertical)?;
    let result = sqlx::query_as::<_, (Uuid, Uuid)>(
        "INSERT INTO business_verticals (company_id, code, name)
         SELECT id, $2, $3 FROM companies WHERE lower(name) = lower($1)
         RETURNING id, company_id",
    )
    .bind(&company)
    .bind(&code)
    .bind(&name)
    .fetch_optional(pool)
    .await;
    let Some((id, company_id)) = map_unique(result)? else {
        return Err(ProvisionError::NotFound);
    };
    record(
        pool,
        "vertical_created",
        "success",
        None,
        None,
        Some(company_id),
        None,
    )
    .await?;
    Ok(id)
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

pub async fn setup_needed(pool: &PgPool) -> Result<bool, ProvisionError> {
    let count: i64 = sqlx::query_scalar("SELECT count(*)::bigint FROM users")
        .fetch_one(pool)
        .await
        .map_err(database_error)?;
    Ok(count == 0)
}

/// Creates the first administrator and the Zoom company with its official businesses.
/// A second call is refused once any user exists. The books themselves stay empty.
pub async fn create_first_administrator(
    pool: &PgPool,
    username: &str,
    password: &str,
) -> Result<(), ProvisionError> {
    let username = normalize_username(username).ok_or(ProvisionError::InvalidUsername)?;
    let password = password.to_owned();
    let password_hash = tokio::task::spawn_blocking(move || hash_password(&password))
        .await
        .map_err(|_| ProvisionError::Database)?
        .map_err(password_error)?;
    let mut tx = pool.begin().await.map_err(database_error)?;
    sqlx::query("SELECT public.create_first_administrator($1, $2)")
        .bind(&username)
        .bind(&password_hash)
        .execute(&mut *tx)
        .await
        .map_err(setup_error)?;
    tx.commit().await.map_err(database_error)?;
    Ok(())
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

fn map_unique<T>(result: Result<T, sqlx::Error>) -> Result<T, ProvisionError> {
    match result {
        Ok(value) => Ok(value),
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

fn setup_error(error: sqlx::Error) -> ProvisionError {
    let database = error.as_database_error();
    let code = database
        .and_then(|db| db.code())
        .map(|code| code.to_string());
    let message = database
        .map(|db| db.message().to_string())
        .unwrap_or_default();
    match code.as_deref() {
        Some("23505") => ProvisionError::AlreadyExists,
        Some("23514") if message.contains("invalid_username") => ProvisionError::InvalidUsername,
        Some("23514") if message.contains("invalid_password") => ProvisionError::InvalidPassword,
        _ => {
            tracing::warn!(
                sqlstate = code.as_deref().unwrap_or(""),
                "first administrator setup failed"
            );
            ProvisionError::Database
        }
    }
}
