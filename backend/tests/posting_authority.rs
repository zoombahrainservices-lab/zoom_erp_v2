use std::sync::Arc;

use axum::body::Body;
use axum::http::{Request, StatusCode};
use http_body_util::BodyExt;
use serde_json::{Value, json};
use sqlx::PgPool;
use tokio::sync::Mutex;
use tower::ServiceExt;
use uuid::Uuid;
use zoom_accounting_backend::{
    Config, PgProbe, VerticalGrant, api_router, create_company, create_user, disable_user,
    grant_membership, hash_token, isolated_api_state, lazy_pool, revoke_membership,
};

static GATE: Mutex<()> = Mutex::const_new(());

const ADMIN_PASSWORD: &str = "Test-Authority-Admin-1";
const ACCOUNTANT_PASSWORD: &str = "Test-Authority-Acct-1";
const VIEWER_PASSWORD: &str = "Test-Authority-View-1";

#[tokio::test]
#[ignore]
async fn posting_requires_the_login_session_not_a_supplied_user() {
    let _guard = GATE.lock().await;
    let runtime_config = test_config();
    let migrator = migrator_pool();
    reset(&migrator).await;
    create_user(&migrator, "authority.admin", ADMIN_PASSWORD, false)
        .await
        .unwrap();
    create_user(
        &migrator,
        "authority.accountant",
        ACCOUNTANT_PASSWORD,
        false,
    )
    .await
    .unwrap();
    create_user(&migrator, "authority.viewer", VIEWER_PASSWORD, false)
        .await
        .unwrap();
    create_user(&migrator, "authority.disabled", ACCOUNTANT_PASSWORD, false)
        .await
        .unwrap();
    create_user(&migrator, "authority.expired", ACCOUNTANT_PASSWORD, false)
        .await
        .unwrap();
    create_user(&migrator, "authority.revoked", ACCOUNTANT_PASSWORD, false)
        .await
        .unwrap();
    create_user(&migrator, "authority.removed", ACCOUNTANT_PASSWORD, false)
        .await
        .unwrap();
    create_company(&migrator, "Test Authority Company")
        .await
        .unwrap();
    create_company(&migrator, "Test Authority Other")
        .await
        .unwrap();
    for (username, role) in [
        ("authority.admin", "company_administrator"),
        ("authority.accountant", "accountant"),
        ("authority.viewer", "viewer"),
        ("authority.disabled", "accountant"),
        ("authority.expired", "accountant"),
        ("authority.revoked", "accountant"),
        ("authority.removed", "accountant"),
    ] {
        grant_membership(
            &migrator,
            username,
            "Test Authority Company",
            role,
            &VerticalGrant::All,
        )
        .await
        .unwrap();
    }
    let company = company_id(&migrator, "Test Authority Company").await;
    let other = company_id(&migrator, "Test Authority Other").await;
    let app = app(runtime_config.clone());
    let runtime = lazy_pool(&runtime_config);

    let matched: bool = sqlx::query_scalar("SELECT privileged_definitions_match()")
        .fetch_one(&runtime)
        .await
        .unwrap();
    assert!(
        matched,
        "deployed privileged functions do not match the migration"
    );

    let insert_session = sqlx::query(
        "INSERT INTO sessions (user_id, token_hash, absolute_expires_at)
         VALUES ($1, $2, now() + interval '1 hour')",
    )
    .bind(Uuid::nil())
    .bind([1u8; 32].as_slice())
    .execute(&runtime)
    .await;
    assert!(
        database_message(insert_session.unwrap_err()).contains("permission denied"),
        "zoom_app must not mint sessions"
    );
    let update_session = sqlx::query("UPDATE sessions SET last_seen_at = now()")
        .execute(&runtime)
        .await;
    assert!(database_message(update_session.unwrap_err()).contains("permission denied"));
    let read_hash = sqlx::query("SELECT token_hash FROM sessions")
        .fetch_optional(&runtime)
        .await;
    assert!(database_message(read_hash.unwrap_err()).contains("permission denied"));
    let old_poster = sqlx::query("SELECT * FROM post_journal($1, $2, $3, $4, $5)")
        .bind(company)
        .bind(Uuid::nil())
        .bind(Uuid::nil())
        .bind("forged-actor")
        .bind(1_i64)
        .fetch_optional(&runtime)
        .await;
    assert!(
        database_message(old_poster.unwrap_err()).contains("permission denied"),
        "the old poster must not be executable by zoom_app"
    );
    let old_number = sqlx::query("SELECT allocate_document_number($1, $2)")
        .bind(company)
        .bind("invoice")
        .fetch_optional(&runtime)
        .await;
    assert!(database_message(old_number.unwrap_err()).contains("permission denied"));

    let admin = token(&app, "authority.admin", ADMIN_PASSWORD).await;
    let accountant = token(&app, "authority.accountant", ACCOUNTANT_PASSWORD).await;
    let viewer = token(&app, "authority.viewer", VIEWER_PASSWORD).await;
    opened(&app, &admin, company).await;
    let cash = create_account(&app, &admin, company, "1000", "Cash", "asset", "asset").await;
    let capital = create_account(
        &app,
        &admin,
        company,
        "3000",
        "Owner Capital",
        "equity",
        "equity",
    )
    .await;
    let (draft_status, draft_body) = draft(
        &app,
        &accountant,
        company,
        &cash,
        &capital,
        "10.000",
        "10.000",
    )
    .await;
    assert_eq!(draft_status, StatusCode::OK, "{draft_body}");
    let draft: Value = serde_json::from_str(&draft_body).unwrap();
    let posted = post(
        &app,
        &accountant,
        company,
        draft["id"].as_str().unwrap(),
        draft["version"].as_i64().unwrap(),
        "authority-post-1",
    )
    .await;
    assert_eq!(posted.0, StatusCode::OK, "{}", posted.1);

    let random = [9u8; 32];
    let forged = call_poster(&runtime, company, &random).await;
    assert!(database_message(forged.unwrap_err()).contains("authentication_required"));
    let viewer_hash = hash_token(&viewer);
    let viewer_post = call_poster(&runtime, company, &viewer_hash).await;
    assert!(database_message(viewer_post.unwrap_err()).contains("forbidden"));
    let accountant_hash = hash_token(&accountant);
    let missing = call_poster(&runtime, company, &accountant_hash).await;
    assert!(database_message(missing.unwrap_err()).contains("not_found"));
    let wrong_company = call_poster(&runtime, other, &accountant_hash).await;
    assert!(database_message(wrong_company.unwrap_err()).contains("not_found"));

    let disabled = token(&app, "authority.disabled", ACCOUNTANT_PASSWORD).await;
    disable_user(&migrator, "authority.disabled").await.unwrap();
    let disabled_post = call_poster(&runtime, company, &hash_token(&disabled)).await;
    assert!(database_message(disabled_post.unwrap_err()).contains("authentication_required"));

    let expired = token(&app, "authority.expired", ACCOUNTANT_PASSWORD).await;
    sqlx::query(
        "UPDATE sessions SET last_seen_at = now() - interval '2 days'
         WHERE token_hash = $1",
    )
    .bind(hash_token(&expired).as_slice())
    .execute(&migrator)
    .await
    .unwrap();
    let expired_post = call_poster(&runtime, company, &hash_token(&expired)).await;
    assert!(database_message(expired_post.unwrap_err()).contains("authentication_required"));

    let revoked = token(&app, "authority.revoked", ACCOUNTANT_PASSWORD).await;
    let revoked_id: Option<Uuid> = sqlx::query_scalar("SELECT revoke_login_session($1)")
        .bind(hash_token(&revoked).as_slice())
        .fetch_one(&runtime)
        .await
        .unwrap();
    assert!(revoked_id.is_some());
    let revoked_post = call_poster(&runtime, company, &hash_token(&revoked)).await;
    assert!(database_message(revoked_post.unwrap_err()).contains("authentication_required"));

    let removed = token(&app, "authority.removed", ACCOUNTANT_PASSWORD).await;
    revoke_membership(&migrator, "authority.removed", "Test Authority Company")
        .await
        .unwrap();
    let removed_post = call_poster(&runtime, company, &hash_token(&removed)).await;
    assert!(database_message(removed_post.unwrap_err()).contains("not_found"));
}

async fn call_poster(
    pool: &PgPool,
    company: Uuid,
    token_hash: &[u8; 32],
) -> Result<Option<(Uuid, i64, String)>, sqlx::Error> {
    sqlx::query_as(
        "SELECT journal_id, posted_number, journal_state
         FROM post_journal_as_session($1, $2, $3, $4, $5)",
    )
    .bind(company)
    .bind(Uuid::nil())
    .bind(token_hash.as_slice())
    .bind("authority-missing")
    .bind(1_i64)
    .fetch_optional(pool)
    .await
}

fn database_message(error: sqlx::Error) -> String {
    error
        .as_database_error()
        .map(|database| database.message().to_owned())
        .unwrap_or_else(|| error.to_string())
}

fn test_config() -> Config {
    let config = Config::from_env().expect("runtime configuration");
    assert_eq!(config.database.name, "zoom_accounting_test");
    config
}

fn migrator_pool() -> PgPool {
    let config = Config::migrator_from_env().expect("migrator configuration");
    assert_eq!(config.database.name, "zoom_accounting_test");
    lazy_pool(&config)
}

fn app(config: Config) -> axum::Router {
    let pool = lazy_pool(&config);
    api_router(isolated_api_state(
        pool.clone(),
        config.auth,
        Arc::new(PgProbe::new(
            pool,
            config.query_timeout,
            config.database.password().to_owned(),
        )),
    ))
}

async fn reset(pool: &PgPool) {
    sqlx::query(
        "DELETE FROM journals
         WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Authority %')",
    )
    .execute(pool)
    .await
    .unwrap();
    sqlx::query("DELETE FROM companies WHERE name LIKE 'Test Authority %'")
        .execute(pool)
        .await
        .unwrap();
    sqlx::query("DELETE FROM users WHERE username LIKE 'authority.%'")
        .execute(pool)
        .await
        .unwrap();
}

async fn company_id(pool: &PgPool, name: &str) -> Uuid {
    sqlx::query_scalar("SELECT id FROM companies WHERE name = $1")
        .bind(name)
        .fetch_one(pool)
        .await
        .unwrap()
}

async fn token(app: &axum::Router, username: &str, password: &str) -> String {
    let (status, body) = call(
        app,
        "POST",
        "/login",
        None,
        Some(&json!({"username": username, "password": password}).to_string()),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    serde_json::from_str::<Value>(&body).unwrap()["token"]
        .as_str()
        .unwrap()
        .to_owned()
}

async fn opened(app: &axum::Router, token: &str, company: Uuid) {
    let settings = call(
        app,
        "POST",
        &format!("/companies/{company}/accounting-settings"),
        Some(token),
        None,
    )
    .await;
    assert_eq!(settings.0, StatusCode::OK, "{}", settings.1);
    let period = call(
        app,
        "POST",
        &format!("/companies/{company}/fiscal-periods"),
        Some(token),
        Some(
            &json!({"name": "Year", "starts_on": "2026-01-01", "ends_on": "2026-12-31"})
                .to_string(),
        ),
    )
    .await;
    assert_eq!(period.0, StatusCode::OK, "{}", period.1);
}

async fn create_account(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    code: &str,
    name: &str,
    account_type: &str,
    category: &str,
) -> String {
    let (status, body) = call(
        app,
        "POST",
        &format!("/companies/{company}/accounts"),
        Some(token),
        Some(
            &json!({
                "code": code,
                "name": name,
                "account_type": account_type,
                "reporting_category": category
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    serde_json::from_str::<Value>(&body).unwrap()["id"]
        .as_str()
        .unwrap()
        .to_owned()
}

async fn draft(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    debit_account: &str,
    credit_account: &str,
    debit: &str,
    credit: &str,
) -> (StatusCode, String) {
    call(
        app,
        "POST",
        &format!("/companies/{company}/journals"),
        Some(token),
        Some(
            &json!({
                "accounting_date": "2026-11-02",
                "description": "Authority",
                "reference": "AUTH",
                "lines": [
                    {"account_id": debit_account, "description": "Cash", "debit": debit, "credit": "0.000"},
                    {"account_id": credit_account, "description": "Capital", "debit": "0.000", "credit": credit}
                ]
            })
            .to_string(),
        ),
    )
    .await
}

async fn post(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    journal_id: &str,
    version: i64,
    key: &str,
) -> (StatusCode, String) {
    call(
        app,
        "POST",
        &format!("/companies/{company}/journals/{journal_id}/post"),
        Some(token),
        Some(&json!({"version": version, "idempotency_key": key}).to_string()),
    )
    .await
}

async fn call(
    app: &axum::Router,
    method: &str,
    uri: &str,
    token: Option<&str>,
    body: Option<&str>,
) -> (StatusCode, String) {
    let mut builder = Request::builder().method(method).uri(uri);
    if let Some(token) = token {
        builder = builder.header("authorization", format!("Bearer {token}"));
    }
    builder = builder.header("content-type", "application/json");
    let response = app
        .clone()
        .oneshot(
            builder
                .body(Body::from(body.unwrap_or("").to_owned()))
                .unwrap(),
        )
        .await
        .unwrap();
    let status = response.status();
    let bytes = response.into_body().collect().await.unwrap().to_bytes();
    (status, String::from_utf8(bytes.to_vec()).unwrap())
}
