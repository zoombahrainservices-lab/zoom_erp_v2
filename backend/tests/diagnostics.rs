use std::sync::Arc;

use axum::body::Body;
use axum::http::{Request, StatusCode};
use http_body_util::BodyExt;
use serde_json::{Value, json};
use sqlx::PgPool;
use tower::ServiceExt;
use zoom_accounting_backend::{BUILD_ID, Config, PgProbe, api_router, create_user, lazy_pool};

const PASSWORD: &str = "Test-Diagnostics-Pass-1";

#[tokio::test]
#[ignore = "requires the migrated zoom_accounting_test database"]
async fn diagnostics_report_the_build_and_schema_without_secrets() {
    let config = Config::from_env().expect("runtime configuration");
    assert_eq!(config.database.name, "zoom_accounting_test");
    let migrator_config = Config::migrator_from_env().expect("migrator configuration");
    assert_eq!(migrator_config.database.name, "zoom_accounting_test");
    let migrator = lazy_pool(&migrator_config);
    reset(&migrator).await;
    create_user(&migrator, "diag.user.reader", PASSWORD, false)
        .await
        .unwrap();

    let pool = lazy_pool(&config);
    let app = api_router(zoom_accounting_backend::isolated_api_state(
        pool.clone(),
        config.auth,
        Arc::new(PgProbe::new(
            pool,
            config.query_timeout,
            config.database.password().to_owned(),
        )),
    ));

    let (status, _) = call(&app, None, &[]).await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);

    let (status, body) = send(
        &app,
        Request::builder()
            .method("POST")
            .uri("/login")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({"username": "diag.user.reader", "password": PASSWORD}).to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let token = serde_json::from_str::<Value>(&body).unwrap()["token"]
        .as_str()
        .unwrap()
        .to_owned();

    let (status, body) = call(&app, Some(&token), &[]).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let report: Value = serde_json::from_str(&body).unwrap();
    assert_eq!(report["api"]["build"], BUILD_ID);
    assert!(report["api"]["built_at"].as_str().unwrap().ends_with('Z'));
    assert_eq!(report["environment"], "business");
    assert_eq!(report["database"]["status"], "ok");
    let schema = &report["database"]["schema"];
    assert_eq!(schema["status"], "current", "{schema}");
    assert_eq!(schema["applied_version"], schema["expected_version"]);
    assert_eq!(schema["applied_count"], schema["expected_count"]);
    assert!(schema["expected_version"].as_i64().unwrap() >= 26);
    assert_eq!(report["access"]["via_cloudflare"], false);
    assert_eq!(report["access"]["forwarded"], false);
    for secret in [
        PASSWORD,
        config.database.password(),
        migrator_config.database.password(),
        token.as_str(),
    ] {
        assert!(!body.contains(secret), "diagnostics exposed a secret");
    }
    assert!(!body.contains("postgres://"));

    let (_, body) = call(
        &app,
        Some(&token),
        &[
            ("cf-ray", "8d0000000000-LHR"),
            ("x-forwarded-for", "203.0.113.7"),
        ],
    )
    .await;
    let report: Value = serde_json::from_str(&body).unwrap();
    assert_eq!(report["access"]["via_cloudflare"], true);
    assert_eq!(report["access"]["forwarded"], true);
    assert!(!body.contains("203.0.113.7"));

    reset(&migrator).await;
}

async fn reset(pool: &PgPool) {
    for statement in [
        "DELETE FROM security_audit_events WHERE actor_user_id IN (SELECT id FROM users WHERE username LIKE 'diag.user.%') OR target_user_id IN (SELECT id FROM users WHERE username LIKE 'diag.user.%')",
        "DELETE FROM users WHERE username LIKE 'diag.user.%'",
    ] {
        sqlx::query(statement).execute(pool).await.unwrap();
    }
}

async fn call(
    app: &axum::Router,
    token: Option<&str>,
    headers: &[(&str, &str)],
) -> (StatusCode, String) {
    let mut builder = Request::builder().method("GET").uri("/diagnostics");
    if let Some(token) = token {
        builder = builder.header("authorization", format!("Bearer {token}"));
    }
    for (name, value) in headers {
        builder = builder.header(*name, *value);
    }
    send(app, builder.body(Body::empty()).unwrap()).await
}

async fn send(app: &axum::Router, request: Request<Body>) -> (StatusCode, String) {
    let response = app.clone().oneshot(request).await.unwrap();
    let status = response.status();
    let bytes = response.into_body().collect().await.unwrap().to_bytes();
    (status, String::from_utf8_lossy(&bytes).into_owned())
}
