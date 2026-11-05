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

const ADMIN_PASSWORD: &str = "Test-Setup-Admin-1";
const VIEWER_PASSWORD: &str = "Test-Setup-View-1";

#[tokio::test]
#[ignore]
async fn opening_balances_parties_and_sequences_stay_company_scoped() {
    let runtime_config = test_config();
    let migrator = migrator_pool();
    reset(&migrator).await;
    create_user(&migrator, "setup.user.admin", ADMIN_PASSWORD, false)
        .await
        .unwrap();
    create_user(&migrator, "setup.user.viewer", VIEWER_PASSWORD, false)
        .await
        .unwrap();
    create_company(&migrator, "Test Setup Books").await.unwrap();
    create_company(&migrator, "Test Setup Other").await.unwrap();
    grant_membership(
        &migrator,
        "setup.user.admin",
        "Test Setup Books",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    grant_membership(
        &migrator,
        "setup.user.viewer",
        "Test Setup Books",
        "viewer",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    let company = company_id(&migrator, "Test Setup Books").await;
    let other = company_id(&migrator, "Test Setup Other").await;
    let app = app(runtime_config.clone());
    let runtime = lazy_pool(&runtime_config);
    let admin = token(&app, "setup.user.admin", ADMIN_PASSWORD).await;
    let viewer = token(&app, "setup.user.viewer", VIEWER_PASSWORD).await;

    let settings = call(
        &app,
        "POST",
        &format!("/companies/{company}/accounting-settings"),
        Some(&admin),
        None,
    )
    .await;
    assert_eq!(settings.0, StatusCode::OK, "{}", settings.1);
    let period = call(
        &app,
        "POST",
        &format!("/companies/{company}/fiscal-periods"),
        Some(&admin),
        Some(
            &json!({"name": "Year", "starts_on": "2026-01-01", "ends_on": "2026-12-31"})
                .to_string(),
        ),
    )
    .await;
    assert_eq!(period.0, StatusCode::OK, "{}", period.1);
    let cash = create_account(&app, &admin, company, "1000", "Cash", "asset", "asset").await;
    let equity = create_account(
        &app,
        &admin,
        company,
        "3900",
        "Opening balance equity",
        "equity",
        "equity",
    )
    .await;
    let sales = create_account(&app, &admin, company, "4000", "Sales", "income", "revenue").await;

    let wrong_type = call(
        &app,
        "PUT",
        &format!("/companies/{company}/control-accounts"),
        Some(&admin),
        Some(&json!({"role": "opening_balance_equity", "account_id": sales}).to_string()),
    )
    .await;
    assert_eq!(
        wrong_type.0,
        StatusCode::UNPROCESSABLE_ENTITY,
        "{}",
        wrong_type.1
    );
    assert!(wrong_type.1.contains("control_account_type"));
    let mapped = call(
        &app,
        "PUT",
        &format!("/companies/{company}/control-accounts"),
        Some(&admin),
        Some(&json!({"role": "opening_balance_equity", "account_id": equity}).to_string()),
    )
    .await;
    assert_eq!(mapped.0, StatusCode::OK, "{}", mapped.1);

    let profile = call(
        &app,
        "PUT",
        &format!("/companies/{company}/accounting-profile"),
        Some(&admin),
        Some(
            &json!({
                "legal_name": "Setup Books W.L.L.",
                "address": "Manama",
                "tax_identifier": "220000000",
                "phone": "",
                "email": "accounts@example.test"
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(profile.0, StatusCode::OK, "{}", profile.1);
    assert!(profile.1.contains("Setup Books W.L.L."));

    let events: Uuid = sqlx::query_scalar(
        "INSERT INTO business_verticals (company_id, code, name)
         VALUES ($1, 'EVN', 'Zoom Events')
         RETURNING id",
    )
    .bind(company)
    .fetch_one(&migrator)
    .await
    .unwrap();
    let sequence = call(
        &app,
        "PUT",
        &format!("/companies/{company}/document-sequences"),
        Some(&admin),
        Some(&json!({"document_kind": "invoice", "prefix": "INV", "next_number": 10}).to_string()),
    )
    .await;
    assert_eq!(sequence.0, StatusCode::OK, "{}", sequence.1);
    let backward = call(
        &app,
        "PUT",
        &format!("/companies/{company}/document-sequences"),
        Some(&admin),
        Some(&json!({"document_kind": "invoice", "prefix": "INV", "next_number": 9}).to_string()),
    )
    .await;
    assert_eq!(backward.0, StatusCode::CONFLICT);
    // Since migration 0019 the application role allocates numbers only inside a posting
    // function that checks the login session, so the counter is read as its owner here.
    let direct = sqlx::query_scalar::<_, String>("SELECT allocate_document_number($1, 'invoice')")
        .bind(company)
        .fetch_one(&runtime)
        .await;
    assert!(
        direct
            .unwrap_err()
            .to_string()
            .contains("permission denied")
    );
    let first_number: String = sqlx::query_scalar(
        "SELECT posted.reference
         FROM (
            SELECT set_config('zoom.posting_vertical', $2::text, true) AS vertical_ready,
                   set_config('zoom.document_date', '2026-01-10', true) AS date_ready,
                   set_config('zoom.group_numbering', '', true) AS group_ready
         ) AS context
         CROSS JOIN LATERAL (
            SELECT allocate_document_number($1, 'invoice') AS reference
            WHERE context.vertical_ready IS NOT NULL
              AND context.date_ready IS NOT NULL
              AND context.group_ready IS NOT NULL
         ) AS posted",
    )
    .bind(company)
    .bind(events)
    .fetch_one(&migrator)
    .await
    .unwrap();
    let second_number: String = sqlx::query_scalar(
        "SELECT posted.reference
         FROM (
            SELECT set_config('zoom.posting_vertical', $2::text, true) AS vertical_ready,
                   set_config('zoom.document_date', '2027-01-10', true) AS date_ready,
                   set_config('zoom.group_numbering', '', true) AS group_ready
         ) AS context
         CROSS JOIN LATERAL (
            SELECT allocate_document_number($1, 'invoice') AS reference
            WHERE context.vertical_ready IS NOT NULL
              AND context.date_ready IS NOT NULL
              AND context.group_ready IS NOT NULL
         ) AS posted",
    )
    .bind(company)
    .bind(events)
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert_eq!(first_number, "ZGC-EVN-INV-2026-000010");
    assert_eq!(second_number, "ZGC-EVN-INV-2027-000011");

    let denied = call(
        &app,
        "POST",
        &format!("/companies/{company}/opening-balances"),
        Some(&viewer),
        Some(&opening(&cash, "100.000", "0.000", "setup-open-1")),
    )
    .await;
    assert_eq!(denied.0, StatusCode::FORBIDDEN);
    let opened = call(
        &app,
        "POST",
        &format!("/companies/{company}/opening-balances"),
        Some(&admin),
        Some(&opening(&cash, "100.000", "0.000", "setup-open-1")),
    )
    .await;
    assert_eq!(opened.0, StatusCode::OK, "{}", opened.1);
    let opened_body: Value = serde_json::from_str(&opened.1).unwrap();
    let retry = call(
        &app,
        "POST",
        &format!("/companies/{company}/opening-balances"),
        Some(&admin),
        Some(&opening(&cash, "100.000", "0.000", "setup-open-1")),
    )
    .await;
    assert_eq!(retry.0, StatusCode::OK, "{}", retry.1);
    let retry_body: Value = serde_json::from_str(&retry.1).unwrap();
    assert_eq!(opened_body["id"], retry_body["id"]);
    let changed = call(
        &app,
        "POST",
        &format!("/companies/{company}/opening-balances"),
        Some(&admin),
        Some(&opening(&cash, "50.000", "0.000", "setup-open-1")),
    )
    .await;
    assert_eq!(changed.0, StatusCode::CONFLICT, "{}", changed.1);
    assert!(changed.1.contains("idempotency_conflict"));
    let duplicate = call(
        &app,
        "POST",
        &format!("/companies/{company}/opening-balances"),
        Some(&admin),
        Some(&opening(&cash, "100.000", "0.000", "setup-open-2")),
    )
    .await;
    assert_eq!(duplicate.0, StatusCode::CONFLICT, "{}", duplicate.1);
    assert!(duplicate.1.contains("opening_already_posted"));

    let trial = call(
        &app,
        "GET",
        &format!("/companies/{company}/reports/trial-balance?to=2026-01-15"),
        Some(&viewer),
        None,
    )
    .await;
    assert_eq!(trial.0, StatusCode::OK, "{}", trial.1);
    assert!(trial.1.contains("\"debit_total\":\"100.000\""));
    assert!(trial.1.contains("\"credit_total\":\"100.000\""));
    let hidden = call(
        &app,
        "GET",
        &format!("/companies/{other}/reports/trial-balance?to=2026-01-15"),
        Some(&admin),
        None,
    )
    .await;
    assert_eq!(hidden.0, StatusCode::NOT_FOUND);

    let reversed = call(
        &app,
        "POST",
        &format!(
            "/companies/{company}/journals/{}/reverse",
            opened_body["id"].as_str().unwrap()
        ),
        Some(&admin),
        Some(
            &json!({
                "idempotency_key": "setup-reverse-1",
                "accounting_date": "2026-01-16",
                "reason": "Replace the opening"
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(reversed.0, StatusCode::OK, "{}", reversed.1);
    let replaced = call(
        &app,
        "POST",
        &format!("/companies/{company}/opening-balances"),
        Some(&admin),
        Some(&opening(&cash, "80.000", "0.000", "setup-open-3")),
    )
    .await;
    assert_eq!(replaced.0, StatusCode::OK, "{}", replaced.1);

    let missing_role = call(
        &app,
        "POST",
        &format!("/companies/{company}/organizations"),
        Some(&admin),
        Some(&party("No Role", false, false)),
    )
    .await;
    assert_eq!(missing_role.0, StatusCode::UNPROCESSABLE_ENTITY);
    let created = call(
        &app,
        "POST",
        &format!("/companies/{company}/organizations"),
        Some(&admin),
        Some(&party("Harbor Trading", true, true)),
    )
    .await;
    assert_eq!(created.0, StatusCode::OK, "{}", created.1);
    let organization: Value = serde_json::from_str(&created.1).unwrap();
    let contact = call(
        &app,
        "POST",
        &format!(
            "/companies/{company}/organizations/{}/contacts",
            organization["id"].as_str().unwrap()
        ),
        Some(&admin),
        Some(&json!({"name": "Noor Ali", "email": "noor@example.test"}).to_string()),
    )
    .await;
    assert_eq!(contact.0, StatusCode::OK, "{}", contact.1);
    let foreign = call(
        &app,
        "GET",
        &format!("/companies/{other}/organizations"),
        Some(&admin),
        None,
    )
    .await;
    assert_eq!(foreign.0, StatusCode::NOT_FOUND);
    let listed = call(
        &app,
        "GET",
        &format!("/companies/{company}/organizations"),
        Some(&viewer),
        None,
    )
    .await;
    assert_eq!(listed.0, StatusCode::OK, "{}", listed.1);
    assert!(listed.1.contains("Harbor Trading"));
    assert!(!listed.1.contains("No Role"));
}

fn opening(account: &str, debit: &str, credit: &str, key: &str) -> String {
    json!({
        "account_id": account,
        "accounting_date": "2026-01-15",
        "debit": debit,
        "credit": credit,
        "idempotency_key": key
    })
    .to_string()
}

fn party(name: &str, customer: bool, supplier: bool) -> String {
    json!({
        "name": name,
        "is_customer": customer,
        "is_supplier": supplier,
        "billing_address": "Manama",
        "tax_identifier": "",
        "phone": "",
        "email": ""
    })
    .to_string()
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
    sqlx::query(
        "DELETE FROM journals
         WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Setup %')",
    )
    .execute(pool)
    .await
    .unwrap();
    sqlx::query("DELETE FROM companies WHERE name LIKE 'Test Setup %'")
        .execute(pool)
        .await
        .unwrap();
    sqlx::query("DELETE FROM users WHERE username LIKE 'setup.user.%'")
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
    let response = app
        .clone()
        .oneshot(
            builder
                .header("content-type", "application/json")
                .body(Body::from(body.unwrap_or("").to_owned()))
                .unwrap(),
        )
        .await
        .unwrap();
    let status = response.status();
    let bytes = response.into_body().collect().await.unwrap().to_bytes();
    (status, String::from_utf8(bytes.to_vec()).unwrap())
}
