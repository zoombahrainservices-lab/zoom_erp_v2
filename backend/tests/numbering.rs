use std::sync::Arc;

use axum::body::Body;
use axum::http::{Request, StatusCode};
use http_body_util::BodyExt;
use serde_json::{Value, json};
use sqlx::{PgPool, Postgres, Transaction};
use tower::ServiceExt;
use uuid::Uuid;
use zoom_accounting_backend::{
    Config, PgProbe, VerticalGrant, api_router, create_company, create_group, create_user,
    grant_membership, lazy_pool, link_company,
};

const PASSWORD: &str = "Test-Number-Admin-1";

#[tokio::test]
#[ignore = "requires the migrated zoom_accounting_test database"]
async fn central_references_are_continuous_and_workspace_scoped() {
    let config = test_config();
    let migrator = migrator_pool();
    reset(&migrator).await;
    create_user(&migrator, "number.user.admin", PASSWORD, false)
        .await
        .unwrap();
    create_user(&migrator, "number.user.viewer", "Test-Number-View-1", false)
        .await
        .unwrap();
    create_group(&migrator, "Test Number Group").await.unwrap();
    create_company(&migrator, "Test Number Alpha")
        .await
        .unwrap();
    create_company(&migrator, "Test Number Beta").await.unwrap();
    link_company(&migrator, "Test Number Alpha", "Test Number Group")
        .await
        .unwrap();
    link_company(&migrator, "Test Number Beta", "Test Number Group")
        .await
        .unwrap();
    grant_membership(
        &migrator,
        "number.user.admin",
        "Test Number Alpha",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    grant_membership(
        &migrator,
        "number.user.viewer",
        "Test Number Alpha",
        "viewer",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    let alpha = company_id(&migrator, "Test Number Alpha").await;
    let beta = company_id(&migrator, "Test Number Beta").await;
    let events = vertical(&migrator, alpha, "EVN", "Zoom Events").await;
    let realty = vertical(&migrator, alpha, "REA", "Zoom Real Estate").await;
    let beta_events = vertical(&migrator, beta, "EVN", "Zoom Events").await;
    for (company, vertical_id, kind) in [
        (alpha, events, "INV"),
        (alpha, realty, "INV"),
        (alpha, events, "QTN"),
        (alpha, events, "BIL"),
        (alpha, events, "ORG"),
        (alpha, realty, "ORG"),
        (beta, beta_events, "INV"),
    ] {
        sqlx::query(
            "SELECT initialize_reference_series($1, NULL, $2, false, $3, 1, 'Test series start')",
        )
        .bind(company)
        .bind(vertical_id)
        .bind(kind)
        .execute(&migrator)
        .await
        .unwrap();
    }
    sqlx::query(
        "SELECT initialize_reference_series($1, NULL, NULL, true, 'INV', 1, 'Group series start')",
    )
    .bind(alpha)
    .execute(&migrator)
    .await
    .unwrap();
    sqlx::query(
        "SELECT initialize_reference_series($1, NULL, NULL, true, 'ORG', 1, 'Group party series')",
    )
    .bind(alpha)
    .execute(&migrator)
    .await
    .unwrap();

    let first = allocate(
        &migrator,
        alpha,
        Some(events),
        false,
        "2026-11-04",
        "invoice",
    )
    .await;
    let second = allocate(
        &migrator,
        alpha,
        Some(events),
        false,
        "2027-01-02",
        "invoice",
    )
    .await;
    assert_eq!(first, "ZGC-EVN-INV-2026-000001");
    assert_eq!(second, "ZGC-EVN-INV-2027-000002");
    let realty_invoice = allocate(
        &migrator,
        alpha,
        Some(realty),
        false,
        "2026-11-04",
        "invoice",
    )
    .await;
    assert_eq!(realty_invoice, "ZGC-REA-INV-2026-000001");
    let quotation = allocate(
        &migrator,
        alpha,
        Some(events),
        false,
        "2026-11-04",
        "quotation",
    )
    .await;
    assert_eq!(quotation, "ZGC-EVN-QTN-2026-000001");
    let group = allocate(&migrator, alpha, None, true, "2026-11-04", "invoice").await;
    assert_eq!(group, "ZGC-INV-2026-000001");
    assert!(!group.contains("ZGC-ZGC"));
    let shared = allocate(
        &migrator,
        beta,
        Some(beta_events),
        false,
        "2026-11-04",
        "invoice",
    )
    .await;
    assert_eq!(shared, "ZGC-EVN-INV-2026-000003");

    let missing = allocate_error(&migrator, alpha, None, false, "2026-11-04", "invoice").await;
    assert!(missing.contains("numbering_context_required"), "{missing}");
    let both = allocate_error(
        &migrator,
        alpha,
        Some(events),
        true,
        "2026-11-04",
        "invoice",
    )
    .await;
    assert!(both.contains("numbering_context_conflict"), "{both}");

    sqlx::query(
        "UPDATE reference_series
         SET next_number = 999999
         WHERE vertical_code = 'EVN' AND document_type = 'BIL'",
    )
    .execute(&migrator)
    .await
    .unwrap();
    let padded = allocate(&migrator, alpha, Some(events), false, "2026-11-04", "bill").await;
    let expanded = allocate(&migrator, alpha, Some(events), false, "2026-11-04", "bill").await;
    assert_eq!(padded, "ZGC-EVN-BIL-2026-999999");
    assert_eq!(expanded, "ZGC-EVN-BIL-2026-1000000");

    let decreased = sqlx::query(
        "SELECT initialize_reference_series($1, NULL, $2, false, 'INV', 1, 'Try to decrease')",
    )
    .bind(alpha)
    .bind(events)
    .execute(&migrator)
    .await;
    assert!(
        decreased
            .unwrap_err()
            .to_string()
            .contains("document_number_used")
    );

    let mut rolled = migrator.begin().await.unwrap();
    let abandoned = allocate_tx(
        &mut rolled,
        alpha,
        Some(events),
        false,
        "2026-11-04",
        "invoice",
    )
    .await;
    rolled.rollback().await.unwrap();
    let reused = allocate(
        &migrator,
        alpha,
        Some(events),
        false,
        "2025-12-31",
        "invoice",
    )
    .await;
    assert_eq!(abandoned, "ZGC-EVN-INV-2026-000004");
    assert_eq!(reused, "ZGC-EVN-INV-2025-000004");

    let source = Uuid::new_v4();
    let once = allocate_source(
        &migrator,
        alpha,
        Some(events),
        "2026-06-01",
        "invoice",
        source,
    )
    .await;
    let again = allocate_source(
        &migrator,
        alpha,
        Some(events),
        "2027-06-01",
        "invoice",
        source,
    )
    .await;
    assert_eq!(once, again);

    let party = sqlx::query_scalar::<_, Uuid>(
        "INSERT INTO organizations (company_id, name, is_customer, is_supplier)
         VALUES ($1, 'Dual Role Party', true, true)
         RETURNING id",
    )
    .bind(alpha)
    .fetch_one(&migrator)
    .await
    .unwrap();
    let party_events: String =
        sqlx::query_scalar("SELECT allocate_party_reference($1, $2, $3, false)")
            .bind(alpha)
            .bind(party)
            .bind(events)
            .fetch_one(&migrator)
            .await
            .unwrap();
    let party_realty: String =
        sqlx::query_scalar("SELECT allocate_party_reference($1, $2, $3, false)")
            .bind(alpha)
            .bind(party)
            .bind(realty)
            .fetch_one(&migrator)
            .await
            .unwrap();
    let party_again: String =
        sqlx::query_scalar("SELECT allocate_party_reference($1, $2, $3, false)")
            .bind(alpha)
            .bind(party)
            .bind(events)
            .fetch_one(&migrator)
            .await
            .unwrap();
    assert_eq!(party_events, party_again);
    assert_eq!(party_events, party_realty);
    assert!(party_events.starts_with("ZGC-ORG-"));
    assert_eq!(party_events.matches('-').count(), 2);
    let other_party = sqlx::query_scalar::<_, Uuid>(
        "INSERT INTO organizations (company_id, name, is_customer, is_supplier)
         VALUES ($1, 'Second Workspace Party', true, false)
         RETURNING id",
    )
    .bind(beta)
    .fetch_one(&migrator)
    .await
    .unwrap();
    let shared_party: String =
        sqlx::query_scalar("SELECT allocate_party_reference($1, $2, $3, false)")
            .bind(beta)
            .bind(other_party)
            .bind(beta_events)
            .fetch_one(&migrator)
            .await
            .unwrap();
    assert_ne!(shared_party, party_events);
    assert!(shared_party.starts_with("ZGC-ORG-"));
    let first_number: i64 = party_events.rsplit('-').next().unwrap().parse().unwrap();
    let shared_number: i64 = shared_party.rsplit('-').next().unwrap().parse().unwrap();
    assert_eq!(shared_number, first_number + 1);
    let identities: i64 = sqlx::query_scalar(
        "SELECT COUNT(*)::bigint FROM organizations WHERE company_id = $1 AND name = 'Dual Role Party'",
    )
    .bind(alpha)
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert_eq!(identities, 1);

    let quotation_id: Uuid = sqlx::query_scalar(
        "INSERT INTO sales_quotations (
            company_id, organization_id, vertical_id, quotation_date, subtotal, discount_total,
            tax_total, total, document_number, state
         ) VALUES ($1, $2, $3, '2024-05-01', 0, 0, 0, 0, 'Q-9', 'issued')
         RETURNING id",
    )
    .bind(alpha)
    .bind(party)
    .bind(events)
    .fetch_one(&migrator)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO document_sequences (company_id, document_kind, prefix, next_number)
         VALUES ($1, 'quotation', 'Q', 15)
         ON CONFLICT (company_id, document_kind) DO UPDATE SET next_number = 15",
    )
    .bind(alpha)
    .execute(&migrator)
    .await
    .unwrap();
    sqlx::query(
        "SELECT reference_seed_from_legacy($1, 'quotation', 15, 'Verified quotation counter.')",
    )
    .bind(alpha)
    .execute(&migrator)
    .await
    .unwrap();
    let stored: String =
        sqlx::query_scalar("SELECT document_number FROM sales_quotations WHERE id = $1")
            .bind(quotation_id)
            .fetch_one(&migrator)
            .await
            .unwrap();
    assert_eq!(stored, "Q-9");
    let high_water: i64 = sqlx::query_scalar(
        "SELECT next_number FROM reference_high_water
         WHERE vertical_code = 'EVN' AND document_type = 'QTN'",
    )
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert_eq!(high_water, 15);

    let app = app(config);
    let admin = token(&app, "number.user.admin", PASSWORD).await;
    let viewer = token(&app, "number.user.viewer", "Test-Number-View-1").await;
    let registry = call(
        &app,
        "GET",
        &format!("/companies/{alpha}/reference-registry"),
        Some(&admin),
        None,
    )
    .await;
    assert_eq!(registry.0, StatusCode::OK, "{}", registry.1);
    assert!(registry.1.contains("\"code\":\"EVN\""));
    assert!(registry.1.contains("Zoom Group of Companies"));
    let denied = call(
        &app,
        "POST",
        &format!("/companies/{alpha}/reference-series"),
        Some(&viewer),
        Some(
            &json!({
                "vertical_id": events,
                "document_type": "INV",
                "next_number": 1,
                "reason": "Viewer must not change a series"
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(denied.0, StatusCode::FORBIDDEN, "{}", denied.1);
}

async fn vertical(pool: &PgPool, company: Uuid, code: &str, name: &str) -> Uuid {
    sqlx::query_scalar(
        "INSERT INTO business_verticals (company_id, code, name) VALUES ($1, $2, $3) RETURNING id",
    )
    .bind(company)
    .bind(code)
    .bind(name)
    .fetch_one(pool)
    .await
    .unwrap()
}

async fn allocate(
    pool: &PgPool,
    company: Uuid,
    vertical: Option<Uuid>,
    group: bool,
    date: &str,
    kind: &str,
) -> String {
    let mut tx = pool.begin().await.unwrap();
    let number = allocate_tx(&mut tx, company, vertical, group, date, kind).await;
    tx.commit().await.unwrap();
    number
}

async fn allocate_tx(
    tx: &mut Transaction<'_, Postgres>,
    company: Uuid,
    vertical: Option<Uuid>,
    group: bool,
    date: &str,
    kind: &str,
) -> String {
    sqlx::query_scalar(
        "SELECT posted.reference
         FROM (SELECT reference_context($2, $3::date, $4, NULL)) AS context
         CROSS JOIN LATERAL (
            SELECT allocate_document_number($1, $5) AS reference
         ) AS posted",
    )
    .bind(company)
    .bind(vertical)
    .bind(date)
    .bind(group)
    .bind(kind)
    .fetch_one(&mut **tx)
    .await
    .unwrap()
}

async fn allocate_source(
    pool: &PgPool,
    company: Uuid,
    vertical: Option<Uuid>,
    date: &str,
    kind: &str,
    source: Uuid,
) -> String {
    sqlx::query_scalar(
        "SELECT posted.reference
         FROM (
            SELECT set_config('zoom.posting_vertical', $2::text, true) AS vertical_ready,
                   set_config('zoom.document_date', $3, true) AS date_ready,
                   set_config('zoom.group_numbering', '', true) AS group_ready,
                   set_config('zoom.reference_source', $4::text, true) AS source_ready
         ) AS context
         CROSS JOIN LATERAL (
            SELECT allocate_document_number($1, $5) AS reference
            WHERE context.date_ready IS NOT NULL
              AND context.source_ready IS NOT NULL
         ) AS posted",
    )
    .bind(company)
    .bind(vertical)
    .bind(date)
    .bind(source)
    .bind(kind)
    .fetch_one(pool)
    .await
    .unwrap()
}

async fn allocate_error(
    pool: &PgPool,
    company: Uuid,
    vertical: Option<Uuid>,
    group: bool,
    date: &str,
    kind: &str,
) -> String {
    let error = sqlx::query_scalar::<_, String>(
        "SELECT posted.reference
         FROM (
            SELECT set_config('zoom.posting_vertical', COALESCE($2::text, ''), true) AS vertical_ready,
                   set_config('zoom.document_date', $3, true) AS date_ready,
                   set_config('zoom.group_numbering', CASE WHEN $4 THEN 'explicit' ELSE '' END, true) AS group_ready
         ) AS context
         CROSS JOIN LATERAL (
            SELECT allocate_document_number($1, $5) AS reference
            WHERE context.date_ready IS NOT NULL
         ) AS posted",
    )
    .bind(company)
    .bind(vertical)
    .bind(date)
    .bind(group)
    .bind(kind)
    .fetch_one(pool)
    .await
    .unwrap_err();
    error.to_string()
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
        "DELETE FROM reference_allocations
         WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Number %')",
    )
    .execute(pool)
    .await
    .unwrap();
    sqlx::query("DELETE FROM companies WHERE name LIKE 'Test Number %'")
        .execute(pool)
        .await
        .unwrap();
    sqlx::query("DELETE FROM business_groups WHERE name = 'Test Number Group'")
        .execute(pool)
        .await
        .unwrap();
    sqlx::query("DELETE FROM users WHERE username LIKE 'number.user.%'")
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

async fn call(
    app: &axum::Router,
    method: &str,
    uri: &str,
    token: Option<&str>,
    body: Option<&str>,
) -> (StatusCode, String) {
    let mut request = Request::builder().method(method).uri(uri);
    if let Some(token) = token {
        request = request.header("authorization", format!("Bearer {token}"));
    }
    let request = request
        .header("content-type", "application/json")
        .body(Body::from(body.unwrap_or("").to_owned()))
        .unwrap();
    let response = app.clone().oneshot(request).await.unwrap();
    let status = response.status();
    let bytes = response.into_body().collect().await.unwrap().to_bytes();
    (status, String::from_utf8(bytes.to_vec()).unwrap())
}
