use std::sync::Arc;

use axum::body::Body;
use axum::http::{Request, StatusCode};
use http_body_util::BodyExt;
use serde_json::{Value, json};
use sqlx::PgPool;
use tower::ServiceExt;
use uuid::Uuid;
use zoom_accounting_backend::{
    CivilDate, Config, PgProbe, VerticalGrant, api_router, create_company, create_user,
    grant_membership, lazy_pool, run_due_reminders_on,
};

const PASSWORD: &str = "expiry-admin-pass";

#[tokio::test]
#[ignore = "requires the migrated zoom_accounting_test database"]
async fn document_expiry_reminders_follow_the_document_and_do_not_post() {
    let migrator = migrator_pool();
    reset(&migrator).await;
    create_company(&migrator, "Test Document Expiry")
        .await
        .unwrap();
    create_user(&migrator, "expiry.admin", PASSWORD, false)
        .await
        .unwrap();
    create_user(&migrator, "expiry.viewer", PASSWORD, false)
        .await
        .unwrap();
    grant_membership(
        &migrator,
        "expiry.admin",
        "Test Document Expiry",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    grant_membership(
        &migrator,
        "expiry.viewer",
        "Test Document Expiry",
        "viewer",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    let company = company_id(&migrator, "Test Document Expiry").await;
    let admin_id = user_id(&migrator, "expiry.admin").await;
    let today_text: String = sqlx::query_scalar(
        "SELECT (now() AT TIME ZONE business_timezone)::date::text FROM reference_settings",
    )
    .fetch_one(&migrator)
    .await
    .unwrap();
    let today = CivilDate::parse(&today_text).unwrap();
    let asset = insert_asset(&migrator, company).await;
    let staff = insert_staff(&migrator, company).await;
    let insurance = insert_document(
        &migrator,
        company,
        admin_id,
        "vehicle_insurance",
        Some(asset),
        None,
        false,
        false,
        "POL-100",
        "confirmed",
        Some(today.add_days(14).iso()),
        Some(today.add_days(-30).iso()),
        None,
    )
    .await;
    let cpr = insert_document(
        &migrator,
        company,
        admin_id,
        "cpr",
        None,
        Some(staff),
        true,
        false,
        "998877665",
        "confirmed",
        Some(today.add_days(7).iso()),
        Some(today.add_days(-400).iso()),
        None,
    )
    .await;
    let cr = insert_document(
        &migrator,
        company,
        admin_id,
        "cr_branch",
        None,
        None,
        false,
        true,
        "CR-55",
        "confirmed",
        Some(today.iso()),
        Some(today.add_days(-20).iso()),
        None,
    )
    .await;
    insert_document(
        &migrator,
        company,
        admin_id,
        "activity_licence",
        None,
        None,
        false,
        true,
        "LIC-1",
        "confirmed",
        None,
        None,
        None,
    )
    .await;
    insert_document(
        &migrator,
        company,
        admin_id,
        "vehicle_insurance",
        Some(asset),
        None,
        false,
        false,
        "POL-DRAFT",
        "needs_review",
        Some(today.add_days(3).iso()),
        Some(today.add_days(1).iso()),
        Some(insurance),
    )
    .await;
    insert_document(
        &migrator,
        company,
        admin_id,
        "vehicle_insurance",
        Some(asset),
        None,
        false,
        false,
        "POL-NEXT",
        "confirmed",
        Some(today.add_days(400).iso()),
        Some(today.add_days(20).iso()),
        Some(insurance),
    )
    .await;

    let before = journals(&migrator, company).await;
    run_due_reminders_on(&migrator, today).await.unwrap();
    let first_notices = notices(&migrator, company).await;
    let first_tasks = tasks(&migrator, company).await;
    run_due_reminders_on(&migrator, today).await.unwrap();
    assert_eq!(notices(&migrator, company).await, first_notices);
    assert_eq!(tasks(&migrator, company).await, first_tasks);
    assert_eq!(journals(&migrator, company).await, before);
    assert_eq!(
        sqlx::query_scalar::<_, i64>(
            "SELECT COUNT(*) FROM company_obligations WHERE company_id = $1"
        )
        .bind(company)
        .fetch_one(&migrator)
        .await
        .unwrap(),
        0
    );
    for document in [insurance, cpr, cr] {
        let count: i64 = sqlx::query_scalar(
            "SELECT COUNT(DISTINCT offset_days) FROM asset_notifications WHERE company_id = $1 AND document_id = $2",
        )
        .bind(company)
        .bind(document)
        .fetch_one(&migrator)
        .await
        .unwrap();
        assert_eq!(count, 1, "one current notice, not every missed warning");
    }

    let app = app(test_config());
    let token = sign_in(&app, "expiry.admin", PASSWORD).await;
    let viewer = sign_in(&app, "expiry.viewer", PASSWORD).await;
    let (status, body) = call(
        &app,
        "GET",
        &format!("/companies/{company}/obligations"),
        &token,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert!(body.contains("14 days remaining"));
    assert!(body.contains("7 days remaining"));
    assert!(body.contains("Expires today"));
    assert!(body.contains("Expiry needs review"));
    assert!(!body.contains("998877665"));
    let rows = serde_json::from_str::<Value>(&body).unwrap();
    let expiries = rows["obligations"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|row| row["reminder_role"] == "expiry")
        .collect::<Vec<_>>();
    assert!(
        expiries
            .iter()
            .any(|row| row["document_id"] == insurance.to_string())
    );
    assert!(
        expiries
            .iter()
            .any(|row| row["document_id"] == cpr.to_string())
    );
    assert!(
        expiries
            .iter()
            .any(|row| row["document_id"] == cr.to_string())
    );
    assert!(expiries.iter().any(|row| row["area"] == "fleet"));
    assert!(expiries.iter().any(|row| row["area"] == "staff"));
    assert!(expiries.iter().any(|row| row["area"] == "company"));

    let (view_status, view_body) = call(
        &app,
        "GET",
        &format!("/companies/{company}/obligations"),
        &viewer,
        None,
    )
    .await;
    assert_eq!(view_status, StatusCode::OK, "{view_body}");
    assert!(!view_body.contains("998877665"));
    assert!(!view_body.contains(&cpr.to_string()));
    assert!(view_body.contains(&insurance.to_string()));
    assert!(!view_body.contains(&cr.to_string()));

    let (opened, opened_body) = call(
        &app,
        "GET",
        &format!("/companies/{company}/asset-documents/{insurance}"),
        &token,
        None,
    )
    .await;
    assert_eq!(opened, StatusCode::OK, "{opened_body}");
    assert!(opened_body.contains("renewal_gap"));
    assert!(opened_body.contains(&insurance.to_string()));
    let (hidden, _) = call(
        &app,
        "GET",
        &format!("/companies/{company}/asset-documents/{cpr}"),
        &viewer,
        None,
    )
    .await;
    assert_ne!(hidden, StatusCode::OK);
    reset(&migrator).await;
}

async fn insert_asset(pool: &PgPool, company: Uuid) -> Uuid {
    sqlx::query_scalar(
        "INSERT INTO assets (company_id, category_id, reference, name)
         SELECT $1, id, 'VAN-1', 'Warehouse van'
         FROM asset_categories WHERE company_id = $1 AND code = 'vehicles'
         RETURNING id",
    )
    .bind(company)
    .fetch_one(pool)
    .await
    .unwrap()
}

async fn insert_staff(pool: &PgPool, company: Uuid) -> Uuid {
    sqlx::query_scalar(
        "INSERT INTO staff_members (company_id, staff_number, name)
         VALUES ($1, 'S-1', 'Hassan Yusuf')
         RETURNING id",
    )
    .bind(company)
    .fetch_one(pool)
    .await
    .unwrap()
}

async fn insert_document(
    pool: &PgPool,
    company: Uuid,
    reviewer: Uuid,
    code: &str,
    asset: Option<Uuid>,
    staff: Option<Uuid>,
    personal: bool,
    company_scope: bool,
    reference: &str,
    review: &str,
    expiry: Option<String>,
    valid_from: Option<String>,
    predecessor: Option<Uuid>,
) -> Uuid {
    let state = if expiry.is_some() { "dated" } else { "unknown" };
    sqlx::query_scalar(
        "INSERT INTO asset_documents (
            company_id, asset_id, staff_id, document_type_id, reference_number,
            personal, company_scope, expiry_state, expiry_date, valid_from,
            review_state, reviewed_by, reviewed_at, predecessor_id
         )
         SELECT $1, $2, $3, id, $4, $5, $6, $7, $8::date, $9::date, $10,
                CASE WHEN $10 = 'confirmed' THEN $11 ELSE NULL END,
                CASE WHEN $10 = 'confirmed' THEN now() ELSE NULL END,
                $12
         FROM asset_document_types
         WHERE company_id = $1 AND code = $13
         RETURNING asset_documents.id",
    )
    .bind(company)
    .bind(asset)
    .bind(staff)
    .bind(reference)
    .bind(personal)
    .bind(company_scope)
    .bind(state)
    .bind(expiry)
    .bind(valid_from)
    .bind(review)
    .bind(reviewer)
    .bind(predecessor)
    .bind(code)
    .fetch_one(pool)
    .await
    .unwrap()
}

async fn notices(pool: &PgPool, company: Uuid) -> i64 {
    sqlx::query_scalar("SELECT COUNT(*) FROM asset_notifications WHERE company_id = $1")
        .bind(company)
        .fetch_one(pool)
        .await
        .unwrap()
}

async fn tasks(pool: &PgPool, company: Uuid) -> i64 {
    sqlx::query_scalar(
        "SELECT COUNT(*) FROM record_activities
         WHERE company_id = $1 AND record_kind = 'asset_document' AND state = 'open'",
    )
    .bind(company)
    .fetch_one(pool)
    .await
    .unwrap()
}

async fn journals(pool: &PgPool, company: Uuid) -> i64 {
    sqlx::query_scalar("SELECT COUNT(*) FROM journals WHERE company_id = $1")
        .bind(company)
        .fetch_one(pool)
        .await
        .unwrap()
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
    sqlx::query("DELETE FROM companies WHERE name LIKE 'Test Document Expiry%'")
        .execute(pool)
        .await
        .unwrap();
    sqlx::query("DELETE FROM users WHERE username LIKE 'expiry.%'")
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

async fn user_id(pool: &PgPool, username: &str) -> Uuid {
    sqlx::query_scalar("SELECT id FROM users WHERE username = $1")
        .bind(username)
        .fetch_one(pool)
        .await
        .unwrap()
}

async fn call(
    app: &axum::Router,
    method: &str,
    path: &str,
    token: &str,
    body: Option<&str>,
) -> (StatusCode, String) {
    let mut request = Request::builder()
        .method(method)
        .uri(path)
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
    (status, String::from_utf8(bytes.to_vec()).unwrap())
}
