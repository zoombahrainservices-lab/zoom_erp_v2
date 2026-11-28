use std::sync::Arc;

use axum::body::Body;
use axum::http::{Request, StatusCode};
use http_body_util::BodyExt;
use serde_json::{Value, json};
use sqlx::PgPool;
use tokio::sync::Semaphore;
use tower::ServiceExt;
use uuid::Uuid;
use zoom_accounting_backend::{
    Config, PgProbe, VerticalGrant, api_router, create_company, create_user, grant_membership,
    lazy_pool, revoke_membership,
};

const PASSWORD: &str = "Test-Create-Recovery-1";

static GATE: Semaphore = Semaphore::const_new(1);

#[tokio::test]
#[ignore]
async fn lost_sales_create_and_receipt_responses_do_not_duplicate() {
    let _permit = GATE.acquire().await.unwrap();
    let runtime = test_config();
    let migrator = migrator_pool();
    reset(&migrator).await;
    for user in [
        "create.admin",
        "create.other",
        "create.limited",
        "create.member",
    ] {
        create_user(&migrator, user, PASSWORD, false).await.unwrap();
    }
    create_company(&migrator, "Test Create Recovery")
        .await
        .unwrap();
    create_company(&migrator, "Test Create Other")
        .await
        .unwrap();
    for user in ["create.admin", "create.member"] {
        grant_membership(
            &migrator,
            user,
            "Test Create Recovery",
            "company_administrator",
            &VerticalGrant::All,
        )
        .await
        .unwrap();
    }
    grant_membership(
        &migrator,
        "create.other",
        "Test Create Other",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();

    let app = app(runtime);
    let admin = token(&app, "create.admin").await;
    let company = company_id(&migrator, "Test Create Recovery").await;
    let other = company_id(&migrator, "Test Create Other").await;
    let today: String = sqlx::query_scalar("SELECT CURRENT_DATE::text")
        .fetch_one(&migrator)
        .await
        .unwrap();
    prepare(&app, &admin, company).await;
    let vertical: Uuid = sqlx::query_scalar(
        "INSERT INTO business_verticals (company_id, code, name)
         VALUES ($1, 'EVN', 'Zoom Events') RETURNING id",
    )
    .bind(company)
    .fetch_one(&migrator)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO business_verticals (company_id, code, name) VALUES ($1, 'OTH', 'Other')",
    )
    .bind(company)
    .execute(&migrator)
    .await
    .unwrap();
    grant_membership(
        &migrator,
        "create.limited",
        "Test Create Recovery",
        "company_administrator",
        &VerticalGrant::Selected(vec!["OTH".to_owned()]),
    )
    .await
    .unwrap();
    let vertical_id = vertical.to_string();
    let cash = account(&app, &admin, company, "1000", "Cash", "asset", "asset").await;
    let receivable = account(
        &app,
        &admin,
        company,
        "1200",
        "Accounts receivable",
        "asset",
        "asset",
    )
    .await;
    let equity = account(
        &app,
        &admin,
        company,
        "3900",
        "Opening equity",
        "equity",
        "equity",
    )
    .await;
    let revenue = account(&app, &admin, company, "4000", "Sales", "income", "revenue").await;
    map_control(&app, &admin, company, "accounts_receivable", &receivable).await;
    map_control(&app, &admin, company, "default_cash", &cash).await;
    map_control(&app, &admin, company, "opening_balance_equity", &equity).await;
    for (kind, prefix) in [("invoice", "INV"), ("receipt", "RCT")] {
        ok(
            &app,
            "PUT",
            &format!("/companies/{company}/document-sequences"),
            &admin,
            &json!({"document_kind": kind, "prefix": prefix, "next_number": 1}).to_string(),
        )
        .await;
    }
    sqlx::query(
        "SELECT initialize_reference_series($1, NULL, $2, false, 'JNL', 1, 'Create recovery')",
    )
    .bind(company)
    .bind(vertical)
    .execute(&migrator)
    .await
    .unwrap();
    let customer = ok(
        &app,
        "POST",
        &format!("/companies/{company}/organizations"),
        &admin,
        &json!({
            "name": "North Customer",
            "is_customer": true,
            "is_supplier": false,
            "billing_address": "Manama",
            "tax_identifier": "200000001",
            "phone": "",
            "email": ""
        })
        .to_string(),
    )
    .await;
    let customer_id = customer["id"].as_str().unwrap();
    let tax = ok(
        &app,
        "POST",
        &format!("/companies/{company}/tax-codes"),
        &admin,
        &json!({
            "code": "NOTAX",
            "name": "Out of scope",
            "treatment": "out_of_scope",
            "rate": "0.000",
            "output_account_id": null
        })
        .to_string(),
    )
    .await;
    let tax_id = tax["id"].as_str().unwrap();

    let create_key = "createinvoicerecovery1";
    let draft = invoice_body(
        customer_id,
        &vertical_id,
        &today,
        "100.000",
        tax_id,
        &revenue,
        create_key,
    );
    discard(
        &app,
        "POST",
        &format!("/companies/{company}/invoices"),
        &admin,
        &draft,
    )
    .await;
    let replayed = ok(
        &app,
        "POST",
        &format!("/companies/{company}/invoices"),
        &admin,
        &draft,
    )
    .await;
    let invoice_id = replayed["id"].as_str().unwrap().to_owned();
    assert_eq!(scalar_count(&migrator, "sales_invoices", company).await, 1);
    assert_eq!(posted_journals(&migrator, company).await, 0);
    assert_eq!(replayed["total"].as_str(), Some("100.000"));
    let recovered = ok(
        &app,
        "GET",
        &format!("/companies/{company}/operations/create_invoice/{create_key}"),
        &admin,
        "",
    )
    .await;
    assert_eq!(recovered["recorded"], true);
    assert_eq!(recovered["document_id"].as_str(), Some(invoice_id.as_str()));
    assert_eq!(
        recovered["vertical_id"].as_str(),
        Some(vertical_id.as_str())
    );
    assert_eq!(recovered["state"].as_str(), Some("draft"));

    let changed = invoice_body(
        customer_id,
        &vertical_id,
        &today,
        "101.000",
        tax_id,
        &revenue,
        create_key,
    );
    let conflict = call(
        &app,
        "POST",
        &format!("/companies/{company}/invoices"),
        Some(&admin),
        Some(&changed),
    )
    .await;
    assert_eq!(conflict.0, StatusCode::CONFLICT, "{}", conflict.1);
    assert!(conflict.1.contains("idempotency_conflict"));
    assert_eq!(scalar_count(&migrator, "sales_invoices", company).await, 1);

    let concurrent_body = invoice_body(
        customer_id,
        &vertical_id,
        &today,
        "20.000",
        tax_id,
        &revenue,
        "concurrentinvoicerecov",
    );
    let uri = format!("/companies/{company}/invoices");
    let (first, second) = tokio::join!(
        ok(&app, "POST", &uri, &admin, &concurrent_body),
        ok(&app, "POST", &uri, &admin, &concurrent_body),
    );
    assert_eq!(first["id"], second["id"]);
    assert_eq!(scalar_count(&migrator, "sales_invoices", company).await, 2);

    let version = replayed["version"].as_i64().unwrap();
    let issue_key = "issueinvoicerecovery01";
    let issue_body = json!({"version": version, "idempotency_key": issue_key}).to_string();
    discard(
        &app,
        "POST",
        &format!("/companies/{company}/invoices/{invoice_id}/issue"),
        &admin,
        &issue_body,
    )
    .await;
    let issued = ok(
        &app,
        "POST",
        &format!("/companies/{company}/invoices/{invoice_id}/issue"),
        &admin,
        &issue_body,
    )
    .await;
    assert_eq!(issued["state"].as_str(), Some("issued"));
    assert_eq!(issued["total"].as_str(), Some("100.000"));
    assert_eq!(posted_journals(&migrator, company).await, 1);
    assert_eq!(
        ledger_totals(&migrator, company).await,
        ("100.000".to_owned(), "100.000".to_owned())
    );

    let receipt_key = "postreceiptrecovery001";
    let receipt_body = json!({
        "idempotency_key": receipt_key,
        "organization_id": customer_id,
        "receipt_date": today,
        "cash_account_id": cash,
        "amount": "40.000",
        "reference": "RCPT-LOST",
        "description": "Lost response receipt",
        "vertical_id": vertical_id,
        "allocations": [{"invoice_id": invoice_id, "amount": "40.000"}]
    })
    .to_string();
    discard(
        &app,
        "POST",
        &format!("/companies/{company}/receipts"),
        &admin,
        &receipt_body,
    )
    .await;
    let receipt = ok(
        &app,
        "POST",
        &format!("/companies/{company}/receipts"),
        &admin,
        &receipt_body,
    )
    .await;
    assert_eq!(
        scalar_count(&migrator, "customer_receipts", company).await,
        1
    );
    assert_eq!(
        scalar_count(&migrator, "receipt_allocations", company).await,
        1
    );
    assert_eq!(posted_journals(&migrator, company).await, 2);
    assert_eq!(
        ledger_totals(&migrator, company).await,
        ("140.000".to_owned(), "140.000".to_owned())
    );
    let recovered_receipt = ok(
        &app,
        "GET",
        &format!("/companies/{company}/operations/post_receipt/{receipt_key}"),
        &admin,
        "",
    )
    .await;
    assert_eq!(recovered_receipt["document_id"], receipt["id"]);
    let outstanding: String = sqlx::query_scalar(
        "SELECT (sales_invoices.total - COALESCE(SUM(receipt_allocations.amount), 0))::text
         FROM sales_invoices
         LEFT JOIN receipt_allocations ON receipt_allocations.invoice_id = sales_invoices.id
         WHERE sales_invoices.id = $1
         GROUP BY sales_invoices.total",
    )
    .bind(Uuid::parse_str(&invoice_id).unwrap())
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert_eq!(outstanding, "60.000");

    let hidden = call(
        &app,
        "GET",
        &format!("/companies/{other}/operations/create_invoice/{create_key}"),
        Some(&admin),
        None,
    )
    .await;
    assert_ne!(hidden.0, StatusCode::OK, "{}", hidden.1);
    let other_user = token(&app, "create.other").await;
    let absent = ok(
        &app,
        "GET",
        &format!("/companies/{other}/operations/create_invoice/{create_key}"),
        &other_user,
        "",
    )
    .await;
    assert_eq!(absent["recorded"], false);
    let stranger = token(&app, "create.other").await;
    let denied = call(
        &app,
        "GET",
        &format!("/companies/{company}/operations/create_invoice/{create_key}"),
        Some(&stranger),
        None,
    )
    .await;
    assert_ne!(denied.0, StatusCode::OK);
    let limited = token(&app, "create.limited").await;
    let wrong_vertical = call(
        &app,
        "GET",
        &format!("/companies/{company}/operations/create_invoice/{create_key}"),
        Some(&limited),
        None,
    )
    .await;
    assert_ne!(wrong_vertical.0, StatusCode::OK, "{}", wrong_vertical.1);

    let member = token(&app, "create.member").await;
    ok(
        &app,
        "GET",
        &format!("/companies/{company}/operations/create_invoice/{create_key}"),
        &member,
        "",
    )
    .await;
    sqlx::query(
        "UPDATE sessions SET absolute_expires_at = now() - interval '1 minute'
         WHERE user_id = (SELECT id FROM users WHERE username = 'create.member')",
    )
    .execute(&migrator)
    .await
    .unwrap();
    let expired = call(
        &app,
        "GET",
        &format!("/companies/{company}/operations/create_invoice/{create_key}"),
        Some(&member),
        None,
    )
    .await;
    assert_eq!(expired.0, StatusCode::UNAUTHORIZED, "{}", expired.1);

    sqlx::query(
        "UPDATE sessions SET revoked_at = now()
         WHERE user_id = (SELECT id FROM users WHERE username = 'create.admin')
           AND revoked_at IS NULL AND absolute_expires_at > now()",
    )
    .execute(&migrator)
    .await
    .unwrap();
    let revoked = call(
        &app,
        "GET",
        &format!("/companies/{company}/invoices/{invoice_id}"),
        Some(&admin),
        None,
    )
    .await;
    assert_eq!(revoked.0, StatusCode::UNAUTHORIZED, "{}", revoked.1);

    let again = token(&app, "create.admin").await;
    revoke_membership(&migrator, "create.admin", "Test Create Recovery")
        .await
        .unwrap();
    let removed = call(
        &app,
        "GET",
        &format!("/companies/{company}/invoices/{invoice_id}"),
        Some(&again),
        None,
    )
    .await;
    assert_ne!(removed.0, StatusCode::OK, "{}", removed.1);

    grant_membership(
        &migrator,
        "create.admin",
        "Test Create Recovery",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    let restored = token(&app, "create.admin").await;
    sqlx::query("UPDATE users SET disabled_at = now() WHERE username = 'create.admin'")
        .execute(&migrator)
        .await
        .unwrap();
    let disabled = call(
        &app,
        "GET",
        &format!("/companies/{company}/invoices/{invoice_id}"),
        Some(&restored),
        None,
    )
    .await;
    assert_eq!(disabled.0, StatusCode::UNAUTHORIZED, "{}", disabled.1);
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
    for statement in [
        "DELETE FROM receipt_allocations WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Create %')",
        "DELETE FROM customer_receipts WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Create %')",
        "DELETE FROM sales_invoices WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Create %')",
        "DELETE FROM journals WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Create %')",
        "DELETE FROM companies WHERE name LIKE 'Test Create %'",
        "DELETE FROM users WHERE username LIKE 'create.%'",
    ] {
        sqlx::query(statement).execute(pool).await.unwrap();
    }
}

async fn company_id(pool: &PgPool, name: &str) -> Uuid {
    sqlx::query_scalar("SELECT id FROM companies WHERE name = $1")
        .bind(name)
        .fetch_one(pool)
        .await
        .unwrap()
}

async fn prepare(app: &axum::Router, token: &str, company: Uuid) {
    ok(
        app,
        "POST",
        &format!("/companies/{company}/accounting-settings"),
        token,
        "",
    )
    .await;
    ok(
        app,
        "PUT",
        &format!("/companies/{company}/accounting-profile"),
        token,
        &json!({
            "legal_name": "Create Recovery W.L.L.",
            "address": "Manama",
            "tax_identifier": "220000099",
            "phone": "17000099",
            "email": "accounts@create.test"
        })
        .to_string(),
    )
    .await;
    ok(
        app,
        "POST",
        &format!("/companies/{company}/fiscal-periods"),
        token,
        &json!({"name": "2026", "starts_on": "2026-01-01", "ends_on": "2026-12-31"}).to_string(),
    )
    .await;
}

fn invoice_body(
    customer: &str,
    vertical: &str,
    date: &str,
    price: &str,
    tax: &str,
    revenue: &str,
    key: &str,
) -> String {
    json!({
        "organization_id": customer,
        "document_date": date,
        "secondary_date": date,
        "reference": "LOST",
        "description": "Lost response draft",
        "operation_reference": "",
        "vertical_id": vertical,
        "idempotency_key": key,
        "lines": [{
            "description": "Service",
            "quantity": "1",
            "unit_price": price,
            "discount_kind": "amount",
            "discount_value": "0.000",
            "tax_code_id": tax,
            "revenue_account_id": revenue
        }]
    })
    .to_string()
}

async fn account(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    code: &str,
    name: &str,
    account_type: &str,
    category: &str,
) -> String {
    let created = ok(
        app,
        "POST",
        &format!("/companies/{company}/accounts"),
        token,
        &json!({
            "code": code,
            "name": name,
            "account_type": account_type,
            "reporting_category": category
        })
        .to_string(),
    )
    .await;
    created["id"].as_str().unwrap().to_owned()
}

async fn map_control(app: &axum::Router, token: &str, company: Uuid, role: &str, account_id: &str) {
    ok(
        app,
        "PUT",
        &format!("/companies/{company}/control-accounts"),
        token,
        &json!({"role": role, "account_id": account_id}).to_string(),
    )
    .await;
}

async fn scalar_count(pool: &PgPool, table: &str, company: Uuid) -> i64 {
    let sql = match table {
        "sales_invoices" => "SELECT count(*)::bigint FROM sales_invoices WHERE company_id = $1",
        "customer_receipts" => {
            "SELECT count(*)::bigint FROM customer_receipts WHERE company_id = $1"
        }
        "receipt_allocations" => {
            "SELECT count(*)::bigint FROM receipt_allocations WHERE company_id = $1"
        }
        _ => panic!("unexpected table"),
    };
    sqlx::query_scalar(sql)
        .bind(company)
        .fetch_one(pool)
        .await
        .unwrap()
}

async fn posted_journals(pool: &PgPool, company: Uuid) -> i64 {
    sqlx::query_scalar(
        "SELECT count(*)::bigint FROM journals WHERE company_id = $1 AND state = 'posted'",
    )
    .bind(company)
    .fetch_one(pool)
    .await
    .unwrap()
}

async fn ledger_totals(pool: &PgPool, company: Uuid) -> (String, String) {
    sqlx::query_as(
        "SELECT COALESCE(SUM(journal_lines.debit), 0)::text,
                COALESCE(SUM(journal_lines.credit), 0)::text
         FROM journal_lines
         INNER JOIN journals ON journals.id = journal_lines.journal_id
         WHERE journals.company_id = $1 AND journals.state = 'posted'",
    )
    .bind(company)
    .fetch_one(pool)
    .await
    .unwrap()
}

async fn token(app: &axum::Router, username: &str) -> String {
    let (status, body) = call(
        app,
        "POST",
        "/login",
        None,
        Some(&json!({"username": username, "password": PASSWORD}).to_string()),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    serde_json::from_str::<Value>(&body).unwrap()["token"]
        .as_str()
        .unwrap()
        .to_owned()
}

async fn ok(app: &axum::Router, method: &str, uri: &str, token: &str, body: &str) -> Value {
    let (status, response) = call(app, method, uri, Some(token), Some(body)).await;
    assert_eq!(status, StatusCode::OK, "{uri} {response}");
    serde_json::from_str(&response).unwrap()
}

async fn discard(app: &axum::Router, method: &str, uri: &str, token: &str, body: &str) {
    let (status, response) = call(app, method, uri, Some(token), Some(body)).await;
    assert_eq!(status, StatusCode::OK, "{uri} {response}");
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
