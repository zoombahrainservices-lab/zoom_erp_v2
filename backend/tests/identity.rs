use std::sync::Arc;
use std::time::Duration;

use axum::body::Body;
use axum::http::{Request, StatusCode};
use http_body_util::BodyExt;
use serde_json::Value;
use sqlx::PgPool;
use tokio::sync::Mutex;
use tower::ServiceExt;
use zoom_accounting_backend::{
    Config, PgProbe, VerticalGrant, api_router, create_company, create_user, grant_membership,
    lazy_pool, revoke_membership,
};

static GATE: Mutex<()> = Mutex::const_new(());

const PASSWORD_A: &str = "Test-User-A-pass-1";
const PASSWORD_B: &str = "Test-User-B-pass-1";
const PASSWORD_ADMIN: &str = "Test-Platform-pass-1";
const PASSWORD_THROTTLE: &str = "Test-Throttle-pass-1";

#[tokio::test]
#[ignore]
async fn identity_sessions_and_company_authorization() {
    let _guard = GATE.lock().await;
    let runtime_config = runtime_config();
    let migrator = migrator_pool();
    reset(&migrator).await;

    create_user(&migrator, "test.user.a", PASSWORD_A, false)
        .await
        .expect("user a");
    create_user(&migrator, "test.user.b", PASSWORD_B, false)
        .await
        .expect("user b");
    create_user(&migrator, "test.platform.admin", PASSWORD_ADMIN, true)
        .await
        .expect("platform admin");
    create_user(&migrator, "test.throttle", PASSWORD_THROTTLE, false)
        .await
        .expect("throttle user");
    create_company(&migrator, "Test Company A")
        .await
        .expect("company a");
    create_company(&migrator, "Test Company B")
        .await
        .expect("company b");
    grant_membership(
        &migrator,
        "test.user.a",
        "Test Company A",
        "accountant",
        &VerticalGrant::All,
    )
    .await
    .expect("grant a");
    grant_membership(
        &migrator,
        "test.user.b",
        "Test Company B",
        "viewer",
        &VerticalGrant::All,
    )
    .await
    .expect("grant b");

    let company_a = company_id(&migrator, "Test Company A").await;
    let company_b = company_id(&migrator, "Test Company B").await;
    let app = app(runtime_config);

    let unknown = login(&app, "test.missing", "not-a-real-password").await;
    let wrong = login(&app, "test.user.a", "not-a-real-password").await;
    assert_eq!(unknown.0, StatusCode::UNAUTHORIZED);
    assert_eq!(wrong.0, StatusCode::UNAUTHORIZED);
    assert_eq!(unknown.1, wrong.1);
    assert_eq!(unknown.1, r#"{"error":"invalid_credentials"}"#);

    let malformed = request(
        &app,
        Request::builder()
            .method("POST")
            .uri("/login")
            .header("content-type", "application/json")
            .body(Body::from("{"))
            .unwrap(),
    )
    .await;
    assert_eq!(malformed.0, StatusCode::BAD_REQUEST);
    assert_eq!(malformed.1, r#"{"error":"invalid_request"}"#);

    let (status, body) = login(&app, "test.user.a", PASSWORD_A).await;
    assert_eq!(status, StatusCode::OK);
    let logged_in: Value = serde_json::from_str(&body).unwrap();
    let token = logged_in["token"].as_str().expect("token").to_owned();
    assert!(token.len() > 20);
    assert_eq!(logged_in["user"]["username"], "test.user.a");
    assert_eq!(logged_in["user"]["platform_administrator"], false);
    assert!(!body.contains(PASSWORD_A));

    let session = authorized(&app, "GET", "/session", &token, None).await;
    assert_eq!(session.0, StatusCode::OK);

    let listed = authorized(&app, "GET", "/companies", &token, None).await;
    assert_eq!(listed.0, StatusCode::OK);
    let companies: Value = serde_json::from_str(&listed.1).unwrap();
    assert_eq!(companies["companies"].as_array().unwrap().len(), 1);
    assert_eq!(companies["companies"][0]["name"], "Test Company A");
    assert_eq!(companies["companies"][0]["role"], "accountant");
    assert!(!listed.1.contains("Test Company B"));

    let own = authorized(
        &app,
        "GET",
        &format!("/companies/{company_a}"),
        &token,
        None,
    )
    .await;
    assert_eq!(own.0, StatusCode::OK);
    assert!(own.1.contains("Test Company A"));

    let other = authorized(
        &app,
        "GET",
        &format!("/companies/{company_b}"),
        &token,
        None,
    )
    .await;
    assert_eq!(other.0, StatusCode::NOT_FOUND);
    assert_eq!(other.1, r#"{"error":"not_found"}"#);
    assert!(!other.1.contains("Test Company B"));

    let elevation = authorized(
        &app,
        "POST",
        &format!("/companies/{company_a}/memberships"),
        &token,
        Some(r#"{"role":"company_administrator"}"#),
    )
    .await;
    assert!(matches!(
        elevation.0,
        StatusCode::NOT_FOUND | StatusCode::METHOD_NOT_ALLOWED
    ));

    revoke_membership(&migrator, "test.user.a", "Test Company A")
        .await
        .expect("revoke");
    let after_revoke = authorized(
        &app,
        "GET",
        &format!("/companies/{company_a}"),
        &token,
        None,
    )
    .await;
    assert_eq!(after_revoke.0, StatusCode::NOT_FOUND);
    let listed_after = authorized(&app, "GET", "/companies", &token, None).await;
    assert_eq!(listed_after.1, r#"{"companies":[]}"#);
    grant_membership(
        &migrator,
        "test.user.a",
        "Test Company A",
        "accountant",
        &VerticalGrant::All,
    )
    .await
    .expect("restore membership");

    let logout = authorized(&app, "POST", "/logout", &token, None).await;
    assert_eq!(logout.0, StatusCode::NO_CONTENT);
    let revoked = authorized(&app, "GET", "/session", &token, None).await;
    assert_eq!(revoked.0, StatusCode::UNAUTHORIZED);
    assert_eq!(revoked.1, r#"{"error":"authentication_required"}"#);

    let (status, body) = login(&app, "test.user.a", PASSWORD_A).await;
    assert_eq!(status, StatusCode::OK);
    let token = serde_json::from_str::<Value>(&body).unwrap()["token"]
        .as_str()
        .unwrap()
        .to_owned();
    sqlx::query(
        "UPDATE sessions
         SET absolute_expires_at = now() - interval '1 minute', last_seen_at = now()
         WHERE user_id = (SELECT id FROM users WHERE username = 'test.user.a')
           AND revoked_at IS NULL",
    )
    .execute(&migrator)
    .await
    .unwrap();
    let expired = authorized(&app, "GET", "/session", &token, None).await;
    assert_eq!(expired.0, StatusCode::UNAUTHORIZED);

    let (status, body) = login(&app, "test.user.a", PASSWORD_A).await;
    assert_eq!(status, StatusCode::OK);
    let token = serde_json::from_str::<Value>(&body).unwrap()["token"]
        .as_str()
        .unwrap()
        .to_owned();
    sqlx::query(
        "UPDATE sessions
         SET last_seen_at = now() - interval '2 hours'
         WHERE user_id = (SELECT id FROM users WHERE username = 'test.user.a')
           AND revoked_at IS NULL",
    )
    .execute(&migrator)
    .await
    .unwrap();
    let idle = authorized(&app, "GET", "/session", &token, None).await;
    assert_eq!(idle.0, StatusCode::UNAUTHORIZED);

    let (status, body) = login(&app, "test.user.a", PASSWORD_A).await;
    assert_eq!(status, StatusCode::OK);
    let token = serde_json::from_str::<Value>(&body).unwrap()["token"]
        .as_str()
        .unwrap()
        .to_owned();
    sqlx::query("UPDATE users SET disabled_at = now() WHERE username = 'test.user.a'")
        .execute(&migrator)
        .await
        .unwrap();
    let disabled_session = authorized(&app, "GET", "/session", &token, None).await;
    assert_eq!(disabled_session.0, StatusCode::UNAUTHORIZED);
    let disabled_login = login(&app, "test.user.a", PASSWORD_A).await;
    assert_eq!(disabled_login.0, StatusCode::UNAUTHORIZED);
    assert_eq!(disabled_login.1, r#"{"error":"invalid_credentials"}"#);

    let (admin_status, admin_body) = login(&app, "test.platform.admin", PASSWORD_ADMIN).await;
    assert_eq!(admin_status, StatusCode::OK);
    let admin: Value = serde_json::from_str(&admin_body).unwrap();
    assert_eq!(admin["user"]["platform_administrator"], true);
    let admin_token = admin["token"].as_str().unwrap();
    let admin_companies = authorized(&app, "GET", "/companies", admin_token, None).await;
    assert_eq!(admin_companies.0, StatusCode::OK);
    let admin_list: Value = serde_json::from_str(&admin_companies.1).unwrap();
    // Other test files leave their own companies in zoom_accounting_test.
    let rows: Vec<&Value> = admin_list["companies"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|company| {
            company["name"]
                .as_str()
                .is_some_and(|name| name.starts_with("Test Company "))
        })
        .collect();
    assert_eq!(rows.len(), 2);
    assert!(rows.iter().all(|company| {
        company["role"] == "company_administrator" && company["all_verticals"] == true
    }));
    let names: Vec<&str> = rows
        .iter()
        .map(|company| company["name"].as_str().unwrap())
        .collect();
    assert_eq!(names, ["Test Company A", "Test Company B"]);
    let admin_company = authorized(
        &app,
        "GET",
        &format!("/companies/{company_a}"),
        admin_token,
        None,
    )
    .await;
    assert_eq!(admin_company.0, StatusCode::OK);

    for _ in 0..3 {
        let failed = login(&app, "test.throttle", "not-a-real-password").await;
        assert_eq!(failed.0, StatusCode::UNAUTHORIZED);
    }
    let throttled = login(&app, "test.throttle", PASSWORD_THROTTLE).await;
    assert_eq!(throttled.0, StatusCode::UNAUTHORIZED);
    assert_eq!(throttled.1, r#"{"error":"invalid_credentials"}"#);
    sqlx::query(
        "UPDATE security_audit_events
         SET occurred_at = now() - interval '1 hour'
         WHERE username = 'test.throttle' AND event_type = 'login_failure'",
    )
    .execute(&migrator)
    .await
    .unwrap();
    let allowed = login(&app, "test.throttle", PASSWORD_THROTTLE).await;
    assert_eq!(allowed.0, StatusCode::OK);

    let failures: i64 = sqlx::query_scalar(
        "SELECT COUNT(*)::bigint FROM security_audit_events
         WHERE username = 'test.user.a' AND event_type = 'login_failure'",
    )
    .fetch_one(&migrator)
    .await
    .unwrap();
    let successes: i64 = sqlx::query_scalar(
        "SELECT COUNT(*)::bigint FROM security_audit_events
         WHERE username = 'test.user.a' AND event_type = 'login_success'",
    )
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert!(failures >= 2);
    assert!(successes >= 1);
}

#[tokio::test]
#[ignore]
async fn runtime_role_cannot_change_schema_or_memberships() {
    let _guard = GATE.lock().await;
    let runtime_config = runtime_config();
    let migrator = migrator_pool();
    let runtime = lazy_pool(&runtime_config);
    reset(&migrator).await;
    create_user(&migrator, "test.user.a", PASSWORD_A, false)
        .await
        .unwrap();
    create_company(&migrator, "Test Company A").await.unwrap();
    grant_membership(
        &migrator,
        "test.user.a",
        "Test Company A",
        "viewer",
        &VerticalGrant::All,
    )
    .await
    .unwrap();

    let can_create: bool =
        sqlx::query_scalar("SELECT has_schema_privilege(current_user, 'public', 'CREATE')")
            .fetch_one(&runtime)
            .await
            .unwrap();
    assert!(!can_create);

    let owner: String =
        sqlx::query_scalar("SELECT tableowner FROM pg_tables WHERE tablename = 'users'")
            .fetch_one(&migrator)
            .await
            .unwrap();
    assert_eq!(owner, "zoom_migrator");

    let denied = sqlx::query(
        "UPDATE company_memberships SET role = 'company_administrator'
         WHERE user_id = (SELECT id FROM users WHERE username = 'test.user.a')",
    )
    .execute(&runtime)
    .await
    .expect_err("runtime update must fail");
    let shown = denied
        .to_string()
        .replace(runtime_config.database.password(), "[redacted]");
    assert!(
        shown.to_lowercase().contains("permission denied"),
        "{shown}"
    );

    let role: String = sqlx::query_scalar(
        "SELECT role FROM company_memberships
         WHERE user_id = (SELECT id FROM users WHERE username = 'test.user.a')",
    )
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert_eq!(role, "viewer");
}

fn runtime_config() -> Config {
    let config = Config::from_env().expect("runtime configuration");
    assert_eq!(
        config.database.name, "zoom_accounting_test",
        "identity tests refuse every database except zoom_accounting_test"
    );
    config
}

fn migrator_pool() -> PgPool {
    let config = Config::migrator_from_env().expect("migrator configuration");
    assert_eq!(config.database.name, "zoom_accounting_test");
    lazy_pool(&config)
}

fn app(config: Config) -> axum::Router {
    let mut auth = config.auth;
    auth.login_max_failures = 3;
    auth.login_window = Duration::from_secs(900);
    auth.session_idle = Duration::from_secs(60);
    auth.session_absolute = Duration::from_secs(3600);
    let pool = lazy_pool(&config);
    api_router(zoom_accounting_backend::isolated_api_state(
        pool.clone(),
        auth,
        Arc::new(PgProbe::new(
            pool,
            config.query_timeout,
            config.database.password().to_owned(),
        )),
    ))
}

async fn reset(pool: &PgPool) {
    sqlx::query(
        "DELETE FROM security_audit_events
         WHERE username LIKE 'test.%'
            OR target_user_id IN (SELECT id FROM users WHERE username LIKE 'test.%')
            OR company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Company %')",
    )
    .execute(pool)
    .await
    .unwrap();
    sqlx::query("DELETE FROM users WHERE username LIKE 'test.%'")
        .execute(pool)
        .await
        .unwrap();
    sqlx::query("DELETE FROM companies WHERE name LIKE 'Test Company %'")
        .execute(pool)
        .await
        .unwrap();
}

async fn company_id(pool: &PgPool, name: &str) -> uuid::Uuid {
    sqlx::query_scalar("SELECT id FROM companies WHERE name = $1")
        .bind(name)
        .fetch_one(pool)
        .await
        .unwrap()
}

async fn login(app: &axum::Router, username: &str, password: &str) -> (StatusCode, String) {
    let body = serde_json::json!({ "username": username, "password": password }).to_string();
    request(
        app,
        Request::builder()
            .method("POST")
            .uri("/login")
            .header("content-type", "application/json")
            .body(Body::from(body))
            .unwrap(),
    )
    .await
}

async fn authorized(
    app: &axum::Router,
    method: &str,
    uri: &str,
    token: &str,
    body: Option<&str>,
) -> (StatusCode, String) {
    request(
        app,
        Request::builder()
            .method(method)
            .uri(uri)
            .header("authorization", format!("Bearer {token}"))
            .header("content-type", "application/json")
            .body(Body::from(body.unwrap_or("").to_owned()))
            .unwrap(),
    )
    .await
}

async fn request(app: &axum::Router, request: Request<Body>) -> (StatusCode, String) {
    let response = app.clone().oneshot(request).await.unwrap();
    let status = response.status();
    let bytes = response.into_body().collect().await.unwrap().to_bytes();
    (status, String::from_utf8(bytes.to_vec()).unwrap())
}
