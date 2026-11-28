use std::time::Duration;

use sqlx::PgPool;
use tokio::sync::Semaphore;
use uuid::Uuid;

use crate::config::AuthSettings;
use crate::mfa;
use crate::password::{verify_dummy, verify_password};
use crate::provision::{self, ProvisionError, normalize_username};
use crate::token::{generate_token, hash_token, session_mac, valid_token_shape};

#[derive(Clone)]
pub struct Account {
    pub id: Uuid,
    pub username: String,
    pub platform_administrator: bool,
    pub token_hash: [u8; 32],
}

impl std::fmt::Debug for Account {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter
            .debug_struct("Account")
            .field("id", &self.id)
            .field("username", &self.username)
            .field("platform_administrator", &self.platform_administrator)
            .field("token_hash", &"[redacted]")
            .finish()
    }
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

pub enum LoginOutcome {
    Session(LoginSuccess),
    MfaRequired { challenge: String },
}

#[derive(Debug)]
pub enum SessionError {
    InvalidCredentials,
    Unauthenticated,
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

pub async fn login(
    pool: &PgPool,
    auth: AuthSettings,
    hashes: &Semaphore,
    username: &str,
    password: &str,
    remote: bool,
) -> Result<LoginOutcome, SessionError> {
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
    if let Some(outcome) = mfa_after_password(pool, &user, remote, auth.mfa_required).await? {
        return Ok(outcome);
    }
    issue_session(pool, auth, &user, "local")
        .await
        .map(LoginOutcome::Session)
}

async fn issue_session(
    pool: &PgPool,
    auth: AuthSettings,
    user: &UserSecret,
    assurance: &str,
) -> Result<LoginSuccess, SessionError> {
    let token = generate_token().map_err(|_| SessionError::Unavailable)?;
    let token_hash = hash_token(&token);
    let idle_secs = i32::try_from(auth.session_idle.as_secs()).unwrap_or(i32::MAX);
    let absolute_secs = i32::try_from(auth.session_absolute.as_secs()).unwrap_or(i32::MAX);
    let mac = session_mac(
        &auth.session_mac_key,
        user.id,
        &token_hash,
        idle_secs,
        absolute_secs,
    );
    let mut transaction = pool.begin().await.map_err(unavailable)?;
    sqlx::query("SELECT open_login_session($1, $2, $3, $4, $5)")
        .bind(user.id)
        .bind(token_hash.as_slice())
        .bind(mac.as_slice())
        .bind(idle_secs)
        .bind(absolute_secs)
        .execute(&mut *transaction)
        .await
        .map_err(unavailable)?;
    note_assurance(&mut transaction, &token_hash, assurance).await?;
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
    transaction.commit().await.map_err(unavailable)?;
    Ok(LoginSuccess {
        token,
        account: Account {
            id: user.id,
            username: user.username.clone(),
            platform_administrator: user.is_platform_admin,
            token_hash,
        },
    })
}

async fn note_assurance(
    transaction: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    token_hash: &[u8],
    assurance: &str,
) -> Result<(), SessionError> {
    sqlx::query("SELECT note_session_assurance($1, $2)")
        .bind(token_hash)
        .bind(assurance)
        .execute(&mut **transaction)
        .await
        .map_err(mfa_database)?;
    Ok(())
}

async fn mfa_after_password(
    pool: &PgPool,
    user: &UserSecret,
    remote: bool,
    mfa_required: bool,
) -> Result<Option<LoginOutcome>, SessionError> {
    if !mfa_required {
        return Ok(None);
    }
    let status = mfa_status_row(pool, user.id).await?;
    let confirmed = matches!(status, MfaRow::Confirmed);
    if remote && !confirmed {
        provision::record(
            pool,
            "mfa_enrollment_required",
            "failure",
            None,
            Some(user.id),
            None,
            Some(&user.username),
        )
        .await
        .map_err(provision_error)?;
        return Err(SessionError::MfaEnrollmentRequired);
    }
    if !confirmed {
        return Ok(None);
    }
    if challenge_pressure(pool, user.id).await? {
        return Err(SessionError::Throttled);
    }
    let challenge = create_challenge(pool, user.id).await?;
    Ok(Some(LoginOutcome::MfaRequired { challenge }))
}

pub struct MfaView {
    pub enrolled: bool,
    pub pending: bool,
}

pub async fn mfa_view(pool: &PgPool, user_id: Uuid) -> Result<MfaView, SessionError> {
    Ok(match mfa_status_row(pool, user_id).await? {
        MfaRow::Confirmed => MfaView {
            enrolled: true,
            pending: false,
        },
        MfaRow::Pending => MfaView {
            enrolled: false,
            pending: true,
        },
        MfaRow::None => MfaView {
            enrolled: false,
            pending: false,
        },
    })
}

pub struct Enrollment {
    pub secret: String,
    pub otpauth_uri: String,
}

pub async fn begin_mfa(
    pool: &PgPool,
    token_hash: &[u8],
    username: &str,
    remote: bool,
) -> Result<Enrollment, SessionError> {
    if remote {
        return Err(SessionError::MfaLocalOnly);
    }
    let secret = mfa::random_secret().map_err(|_| SessionError::Unavailable)?;
    let saved = sqlx::query_scalar::<_, bool>("SELECT save_unconfirmed_mfa($1, $2)")
        .bind(token_hash)
        .bind(secret.as_slice())
        .fetch_one(pool)
        .await
        .map_err(mfa_database)?;
    if !saved {
        return Err(SessionError::MfaAlreadyEnrolled);
    }
    let encoded = mfa::base32_encode(&secret);
    Ok(Enrollment {
        otpauth_uri: mfa::otpauth_uri(username, &encoded),
        secret: encoded,
    })
}

pub struct ConfirmedMfa {
    pub recovery_codes: Vec<String>,
}

pub async fn confirm_mfa(
    pool: &PgPool,
    token_hash: &[u8],
    user_id: Uuid,
    username: &str,
    code: &str,
    remote: bool,
) -> Result<ConfirmedMfa, SessionError> {
    if remote {
        return Err(SessionError::MfaLocalOnly);
    }
    if code.len() > 32 {
        return Err(SessionError::InvalidCode);
    }
    let codes = mfa::recovery_codes().map_err(|_| SessionError::Unavailable)?;
    let mut hashes = Vec::with_capacity(codes.len());
    for code in &codes {
        let normalized = mfa::normalize_recovery(code).ok_or(SessionError::Unavailable)?;
        hashes.push(mfa::recovery_hash(&normalized).to_vec());
    }
    let mut transaction = pool.begin().await.map_err(unavailable)?;
    sqlx::query("SELECT confirm_mfa_enrollment($1, $2, $3)")
        .bind(token_hash)
        .bind(code)
        .bind(&hashes)
        .execute(&mut *transaction)
        .await
        .map_err(mfa_database)?;
    sqlx::query(
        "INSERT INTO security_audit_events
            (event_type, outcome, actor_user_id, target_user_id, username)
         VALUES ('mfa_enrolled', 'success', $1, $1, $2)",
    )
    .bind(user_id)
    .bind(username)
    .execute(&mut *transaction)
    .await
    .map_err(unavailable)?;
    transaction.commit().await.map_err(unavailable)?;
    Ok(ConfirmedMfa {
        recovery_codes: codes,
    })
}

pub async fn complete_mfa(
    pool: &PgPool,
    auth: AuthSettings,
    challenge: &str,
    code: &str,
) -> Result<LoginSuccess, SessionError> {
    if !valid_token_shape(challenge) || code.len() > 32 {
        return Err(SessionError::InvalidCode);
    }
    let token_hash = hash_token(challenge);
    let mut transaction = pool.begin().await.map_err(unavailable)?;
    let recorded =
        sqlx::query_as::<_, MfaCodeResult>("SELECT outcome, user_id FROM record_mfa_code($1, $2)")
            .bind(token_hash.as_slice())
            .bind(code)
            .fetch_one(&mut *transaction)
            .await
            .map_err(mfa_database)?;
    let Some(user_id) = recorded.user_id else {
        transaction.commit().await.map_err(unavailable)?;
        return Err(SessionError::InvalidCode);
    };
    let user = sqlx::query_as::<_, UserSecret>(
        "SELECT id, username, password_hash, is_platform_admin,
                disabled_at IS NOT NULL AS disabled
         FROM users
         WHERE id = $1",
    )
    .bind(user_id)
    .fetch_optional(&mut *transaction)
    .await
    .map_err(unavailable)?;
    let Some(user) = user else {
        transaction.commit().await.map_err(unavailable)?;
        return Err(SessionError::InvalidCode);
    };
    if recorded.outcome != "ok" {
        sqlx::query(
            "INSERT INTO security_audit_events
                (event_type, outcome, actor_user_id, target_user_id, username)
             VALUES ('mfa_failure', 'failure', $1, $1, $2)",
        )
        .bind(user.id)
        .bind(&user.username)
        .execute(&mut *transaction)
        .await
        .map_err(unavailable)?;
        transaction.commit().await.map_err(unavailable)?;
        return Err(SessionError::InvalidCode);
    }
    let token = generate_token().map_err(|_| SessionError::Unavailable)?;
    let session_hash = hash_token(&token);
    let idle_secs = i32::try_from(auth.session_idle.as_secs()).unwrap_or(i32::MAX);
    let absolute_secs = i32::try_from(auth.session_absolute.as_secs()).unwrap_or(i32::MAX);
    let mac = session_mac(
        &auth.session_mac_key,
        user.id,
        &session_hash,
        idle_secs,
        absolute_secs,
    );
    sqlx::query("SELECT open_login_session($1, $2, $3, $4, $5)")
        .bind(user.id)
        .bind(session_hash.as_slice())
        .bind(mac.as_slice())
        .bind(idle_secs)
        .bind(absolute_secs)
        .execute(&mut *transaction)
        .await
        .map_err(unavailable)?;
    note_assurance(&mut transaction, &session_hash, "remote").await?;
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
    transaction.commit().await.map_err(unavailable)?;
    Ok(LoginSuccess {
        token,
        account: Account {
            id: user.id,
            username: user.username,
            platform_administrator: user.is_platform_admin,
            token_hash: session_hash,
        },
    })
}

enum MfaRow {
    None,
    Pending,
    Confirmed,
}

async fn mfa_status_row(pool: &PgPool, user_id: Uuid) -> Result<MfaRow, SessionError> {
    let state = sqlx::query_scalar::<_, String>("SELECT mfa_enrollment_state($1)")
        .bind(user_id)
        .fetch_one(pool)
        .await
        .map_err(unavailable)?;
    Ok(match state.as_str() {
        "confirmed" => MfaRow::Confirmed,
        "pending" => MfaRow::Pending,
        _ => MfaRow::None,
    })
}

async fn challenge_pressure(pool: &PgPool, user_id: Uuid) -> Result<bool, SessionError> {
    let count = sqlx::query_scalar::<_, i64>("SELECT mfa_recent_challenge_count($1)")
        .bind(user_id)
        .fetch_one(pool)
        .await
        .map_err(unavailable)?;
    Ok(count >= 8)
}

async fn create_challenge(pool: &PgPool, user_id: Uuid) -> Result<String, SessionError> {
    let challenge = generate_token().map_err(|_| SessionError::Unavailable)?;
    let token_hash = hash_token(&challenge);
    sqlx::query("SELECT open_mfa_challenge($1, $2)")
        .bind(user_id)
        .bind(token_hash.as_slice())
        .execute(pool)
        .await
        .map_err(unavailable)?;
    Ok(challenge)
}

pub async fn authenticate(
    pool: &PgPool,
    auth: AuthSettings,
    token: &str,
    remote: bool,
) -> Result<Account, SessionError> {
    if !valid_token_shape(token) {
        return Err(SessionError::Unauthenticated);
    }
    ensure_runtime_cannot_change_schema(pool).await?;
    let token_hash = hash_token(token);
    if remote && auth.mfa_required {
        let assurance = sqlx::query_scalar::<_, String>("SELECT session_assurance($1)")
            .bind(token_hash.as_slice())
            .fetch_one(pool)
            .await
            .map_err(session_lookup)?;
        if assurance != "remote" {
            return Err(SessionError::RemoteSessionRequired);
        }
    }
    let account = sqlx::query_as::<_, AccountRow>(
        "SELECT id, username, is_platform_admin FROM resolve_login_session($1)",
    )
    .bind(token_hash.as_slice())
    .fetch_optional(pool)
    .await
    .map_err(session_lookup)?;
    account
        .map(|row| Account {
            id: row.id,
            username: row.username,
            platform_administrator: row.is_platform_admin,
            token_hash,
        })
        .ok_or(SessionError::Unauthenticated)
}

pub async fn logout(pool: &PgPool, token: &str) -> Result<(), SessionError> {
    if !valid_token_shape(token) {
        return Ok(());
    }
    let token_hash = hash_token(token);
    let user_id = sqlx::query_scalar::<_, Option<Uuid>>("SELECT revoke_login_session($1)")
        .bind(token_hash.as_slice())
        .fetch_one(pool)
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
struct MfaCodeResult {
    outcome: String,
    user_id: Option<Uuid>,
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

fn mfa_database(error: sqlx::Error) -> SessionError {
    let message = error
        .as_database_error()
        .map(|database| database.message().to_owned())
        .unwrap_or_default();
    if message.contains("mfa_code_rejected") || message.contains("mfa_proof_required") {
        return SessionError::InvalidCode;
    }
    if message.contains("mfa_not_pending") {
        return SessionError::MfaNotPending;
    }
    if message.contains("authentication_required") {
        return SessionError::Unauthenticated;
    }
    unavailable(error)
}

fn session_lookup(error: sqlx::Error) -> SessionError {
    if error
        .as_database_error()
        .is_some_and(|database| database.message().contains("authentication_required"))
    {
        return SessionError::Unauthenticated;
    }
    unavailable(error)
}

pub async fn mac_key_matches(pool: &PgPool, key: &[u8; 32]) -> Result<bool, SessionError> {
    let mac = crate::token::probe_mac(key);
    let matched = sqlx::query_scalar::<_, Option<bool>>("SELECT session_mac_matches($1)")
        .bind(mac.as_slice())
        .fetch_one(pool)
        .await
        .map_err(unavailable)?;
    Ok(matched.unwrap_or(false))
}

fn provision_error(error: ProvisionError) -> SessionError {
    match error {
        ProvisionError::Database => SessionError::Unavailable,
        _ => SessionError::Unavailable,
    }
}
