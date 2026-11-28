use std::sync::Arc;

use axum::body::Body;
use axum::http::{Request, StatusCode};
use http_body_util::BodyExt;
use serde_json::{Value, json};
use sqlx::PgPool;
use tower::ServiceExt;
use uuid::Uuid;
use zoom_accounting_backend::{
    Config, PgProbe, VerticalGrant, api_router, create_company, create_user, grant_membership,
    lazy_pool,
};

#[tokio::test]
#[ignore = "requires the migrated zoom_accounting_test database"]
async fn expense_reminders_repeat_and_do_not_post() {
    let migrator = migrator_pool();
    reset(&migrator).await;
    create_company(&migrator, "Test Reminders Trading")
        .await
        .unwrap();
    create_user(&migrator, "reminders.admin", "reminders.admin-pass", false)
        .await
        .unwrap();
    grant_membership(
        &migrator,
        "reminders.admin",
        "Test Reminders Trading",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    let company = company_id(&migrator, "Test Reminders Trading").await;
    let app = app(test_config());
    let token = sign_in(&app, "reminders.admin", "reminders.admin-pass").await;

    let rejected = call(
        &app,
        "POST",
        &format!("/companies/{company}/obligations"),
        &token,
        Some(
            &json!({
                "kind": "rent",
                "title": "Rent",
                "next_due": "2026-01-31",
                "recurrence": "monthly"
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(
        rejected.0,
        StatusCode::UNPROCESSABLE_ENTITY,
        "{}",
        rejected.1
    );

    let created = ok(
        &app,
        "POST",
        &format!("/companies/{company}/obligations"),
        &token,
        Some(
            &json!({
                "kind": "expense",
                "title": "Office rent",
                "next_due": "2026-01-31",
                "recurrence": "monthly",
                "month_end": true,
                "source_note": "Expense category: Rent"
            })
            .to_string(),
        ),
    )
    .await;
    let id = created["id"].as_str().unwrap();
    let listed = ok(
        &app,
        "GET",
        &format!("/companies/{company}/obligations"),
        &token,
        None,
    )
    .await;
    let row = &listed["obligations"][0];
    assert_eq!(row["kind"], "expense");
    assert_eq!(row["recurrence"], "monthly");
    assert_eq!(row["month_end"], true);
    assert_eq!(row["next_due"], "2026-01-31");
    assert_eq!(row["version"], 1);
    assert_eq!(row["source_note"], "Expense category: Rent");

    let stale = call(
        &app,
        "POST",
        &format!("/companies/{company}/obligations/{id}"),
        &token,
        Some(
            &json!({
                "kind": "expense",
                "title": "Office rent",
                "next_due": "2026-01-31",
                "action": "complete",
                "version": 0
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(stale.0, StatusCode::CONFLICT, "{}", stale.1);

    let done = ok(
        &app,
        "POST",
        &format!("/companies/{company}/obligations/{id}"),
        &token,
        Some(
            &json!({
                "kind": "expense",
                "title": "Office rent",
                "next_due": "2026-01-31",
                "action": "complete",
                "interval_months": 1,
                "version": 1
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(done["posted"], false);
    let rolled = ok(
        &app,
        "GET",
        &format!("/companies/{company}/obligations"),
        &token,
        None,
    )
    .await;
    assert_eq!(rolled["obligations"][0]["next_due"], "2026-02-28");
    assert_eq!(rolled["obligations"][0]["status"], "active");

    let yearly = ok(
        &app,
        "POST",
        &format!("/companies/{company}/obligations"),
        &token,
        Some(
            &json!({
                "kind": "insurance",
                "title": "Vehicle insurance",
                "next_due": "2026-03-15",
                "recurrence": "yearly"
            })
            .to_string(),
        ),
    )
    .await;
    let yearly_id = yearly["id"].as_str().unwrap();
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/obligations/{yearly_id}"),
        &token,
        Some(
            &json!({
                "kind": "insurance",
                "title": "Vehicle insurance",
                "next_due": "2026-03-15",
                "action": "complete",
                "version": 1
            })
            .to_string(),
        ),
    )
    .await;
    let after_year = ok(
        &app,
        "GET",
        &format!("/companies/{company}/obligations"),
        &token,
        None,
    )
    .await;
    let insurance = after_year["obligations"]
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["kind"] == "insurance")
        .unwrap();
    assert_eq!(insurance["next_due"], "2027-03-15");

    let once = ok(
        &app,
        "POST",
        &format!("/companies/{company}/obligations"),
        &token,
        Some(
            &json!({
                "kind": "cpr",
                "title": "CPR renewal",
                "next_due": "2026-04-01",
                "recurrence": "none"
            })
            .to_string(),
        ),
    )
    .await;
    let once_id = once["id"].as_str().unwrap();
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/obligations/{once_id}"),
        &token,
        Some(
            &json!({
                "kind": "cpr",
                "title": "CPR renewal",
                "next_due": "2026-04-01",
                "action": "complete",
                "version": 1
            })
            .to_string(),
        ),
    )
    .await;
    let finished = ok(
        &app,
        "GET",
        &format!("/companies/{company}/obligations"),
        &token,
        None,
    )
    .await;
    let cpr = finished["obligations"]
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["kind"] == "cpr")
        .unwrap();
    assert_eq!(cpr["status"], "completed");
    assert_eq!(cpr["next_due"], "2026-04-01");

    let bills: i64 =
        sqlx::query_scalar("SELECT COUNT(*) FROM supplier_bills WHERE company_id = $1")
            .bind(company)
            .fetch_one(&migrator)
            .await
            .unwrap();
    let expenses: i64 =
        sqlx::query_scalar("SELECT COUNT(*) FROM direct_expenses WHERE company_id = $1")
            .bind(company)
            .fetch_one(&migrator)
            .await
            .unwrap();
    assert_eq!(bills, 0);
    assert_eq!(expenses, 0);
    reset(&migrator).await;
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
    api_router(zoom_accounting_backend::isolated_api_state(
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
    sqlx::query("DELETE FROM companies WHERE name LIKE 'Test Reminders %'")
        .execute(pool)
        .await
        .unwrap();
    sqlx::query("DELETE FROM users WHERE username LIKE 'reminders.%'")
        .execute(pool)
        .await
        .unwrap();
}

async fn sign_in(app: &axum::Router, username: &str, password: &str) -> String {
    let (status, body) = call(
        app,
        "POST",
        "/login",
        "",
        Some(&json!({"username": username, "password": password}).to_string()),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    serde_json::from_str::<Value>(&body).unwrap()["token"]
        .as_str()
        .unwrap()
        .to_owned()
}

async fn company_id(pool: &PgPool, name: &str) -> Uuid {
    sqlx::query_scalar("SELECT id FROM companies WHERE name = $1")
        .bind(name)
        .fetch_one(pool)
        .await
        .unwrap()
}

async fn ok(app: &axum::Router, method: &str, uri: &str, token: &str, body: Option<&str>) -> Value {
    let (status, body) = call(app, method, uri, token, body).await;
    assert_eq!(status, StatusCode::OK, "{uri} {body}");
    serde_json::from_str(&body).unwrap()
}

async fn call(
    app: &axum::Router,
    method: &str,
    uri: &str,
    token: &str,
    body: Option<&str>,
) -> (StatusCode, String) {
    let mut request = Request::builder()
        .method(method)
        .uri(uri)
        .header("content-type", "application/json");
    if !token.is_empty() {
        request = request.header("authorization", format!("Bearer {token}"));
    }
    let response = app
        .clone()
        .oneshot(
            request
                .body(Body::from(body.unwrap_or("").to_owned()))
                .unwrap(),
        )
        .await
        .unwrap();
    let status = response.status();
    let bytes = response.into_body().collect().await.unwrap().to_bytes();
    (status, String::from_utf8_lossy(&bytes).into_owned())
}
