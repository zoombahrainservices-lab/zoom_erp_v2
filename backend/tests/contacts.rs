//! Ishra is created through the existing customer and invoice APIs, then opened
//! from Contacts with that same id. A second Zoom CR cannot recreate her.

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
    Config, PgProbe, VerticalGrant, api_router, create_company, create_user, create_vertical,
    grant_membership, lazy_pool,
};

const ADMIN_PASSWORD: &str = "Test-Contacts-Admin-1";
const LIMITED_PASSWORD: &str = "Test-Contacts-Limited-1";
const EVENTS_PASSWORD: &str = "Test-Contacts-Events-1";
const ISHRA_PHONE: &str = "97336001111";
const ISHRA_TAX: &str = "220011111";

static GATE: Semaphore = Semaphore::const_new(1);

#[tokio::test]
#[ignore = "requires the migrated zoom_accounting_test database"]
async fn ishra_keeps_one_zoom_cr_and_an_unassigned_events_enquiry() {
    let _permit = GATE.acquire().await.unwrap();
    let runtime = test_config();
    let migrator = migrator_pool();
    report_existing(&migrator).await;
    reset(&migrator).await;
    create_user(&migrator, "contacts.user.admin", ADMIN_PASSWORD, false)
        .await
        .unwrap();
    create_user(&migrator, "contacts.user.limited", LIMITED_PASSWORD, false)
        .await
        .unwrap();
    create_user(&migrator, "contacts.user.events", EVENTS_PASSWORD, false)
        .await
        .unwrap();
    create_company(&migrator, "Test Contacts Zoom")
        .await
        .unwrap();
    let company = company_id(&migrator, "Test Contacts Zoom").await;
    let real_estate = create_vertical(&migrator, "Test Contacts Zoom", "REA", "Zoom Real Estate")
        .await
        .unwrap();
    let advertising = create_vertical(&migrator, "Test Contacts Zoom", "ADV", "Zoom Advertising")
        .await
        .unwrap();
    let events = create_vertical(&migrator, "Test Contacts Zoom", "EVN", "Zoom Events")
        .await
        .unwrap();
    let first_cr: Uuid = sqlx::query_scalar(
        "INSERT INTO company_registrations (company_id, cr_number, legal_name)
         VALUES ($1, '68542-01', 'ZOOM REAL ESTATE & ADVERTISING')
         RETURNING id",
    )
    .bind(company)
    .fetch_one(&migrator)
    .await
    .unwrap();
    let second_cr: Uuid = sqlx::query_scalar(
        "INSERT INTO company_registrations (company_id, cr_number, legal_name)
         VALUES ($1, '68542-05', 'ZOOM SOLUTIONS')
         RETURNING id",
    )
    .bind(company)
    .fetch_one(&migrator)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO vertical_cr_bindings (company_id, vertical_id, registration_id, source)
         VALUES ($1, $2, $3, 'licensed_catalog'), ($1, $4, $5, 'licensed_catalog')",
    )
    .bind(company)
    .bind(real_estate)
    .bind(first_cr)
    .bind(advertising)
    .bind(second_cr)
    .execute(&migrator)
    .await
    .unwrap();
    grant_membership(
        &migrator,
        "contacts.user.admin",
        "Test Contacts Zoom",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    grant_membership(
        &migrator,
        "contacts.user.limited",
        "Test Contacts Zoom",
        "accountant",
        &VerticalGrant::Selected(vec!["ADV".to_owned()]),
    )
    .await
    .unwrap();
    grant_membership(
        &migrator,
        "contacts.user.events",
        "Test Contacts Zoom",
        "accountant",
        &VerticalGrant::Selected(vec!["EVN".to_owned()]),
    )
    .await
    .unwrap();

    let app = app(runtime);
    let admin = token(&app, "contacts.user.admin", ADMIN_PASSWORD).await;
    let limited = token(&app, "contacts.user.limited", LIMITED_PASSWORD).await;
    let events_user = token(&app, "contacts.user.events", EVENTS_PASSWORD).await;

    ok(
        &app,
        "POST",
        &format!("/companies/{company}/accounting-settings"),
        &admin,
        None,
    )
    .await;
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/fiscal-periods"),
        &admin,
        Some(
            &json!({"name": "2026", "starts_on": "2026-01-01", "ends_on": "2026-12-31"})
                .to_string(),
        ),
    )
    .await;
    let revenue = account(&app, &admin, company, "4000", "Sales", "income", "revenue").await;
    let notax = ok(
        &app,
        "POST",
        &format!("/companies/{company}/tax-codes"),
        &admin,
        Some(
            &json!({
                "code": "NOTAX",
                "name": "Out of scope test supply",
                "treatment": "out_of_scope",
                "rate": "0.000",
                "output_account_id": null
            })
            .to_string(),
        ),
    )
    .await;
    let notax_id = notax["id"].as_str().unwrap();
    ok(
        &app,
        "PUT",
        &format!("/companies/{company}/document-sequences"),
        &admin,
        Some(&json!({"document_kind": "invoice", "prefix": "INV", "next_number": 1}).to_string()),
    )
    .await;

    let created = ok(
        &app,
        "POST",
        &format!("/companies/{company}/organizations"),
        &admin,
        Some(&customer("Ishra", ISHRA_PHONE, ISHRA_TAX, "REA", None)),
    )
    .await;
    let ishra = created["id"].as_str().unwrap().to_owned();
    let invoice = ok(
        &app,
        "POST",
        &format!("/companies/{company}/invoices"),
        &admin,
        Some(&invoice_body(
            &ishra,
            &real_estate.to_string(),
            notax_id,
            &revenue,
            "ishra-invoice-1",
        )),
    )
    .await;
    assert_eq!(invoice["organization_id"].as_str().unwrap(), ishra);
    let opened = ok(
        &app,
        "GET",
        &format!(
            "/companies/{company}/invoices/{}",
            invoice["id"].as_str().unwrap()
        ),
        &admin,
        None,
    )
    .await;
    assert_eq!(opened["organization_id"].as_str().unwrap(), ishra);

    let directory = ok(
        &app,
        "GET",
        &format!("/companies/{company}/contacts?q=Ishra"),
        &admin,
        None,
    )
    .await;
    let rows = directory["contacts"].as_array().unwrap();
    assert_eq!(rows.len(), 1, "{directory}");
    assert_eq!(directory["truncated"], false, "{directory}");
    assert_eq!(rows[0]["id"].as_str().unwrap(), ishra);
    assert_eq!(rows[0]["owning_cr_number"], "68542-01");
    let detail = ok(
        &app,
        "GET",
        &format!("/companies/{company}/contacts/{ishra}"),
        &admin,
        None,
    )
    .await;
    assert_eq!(detail["id"].as_str().unwrap(), ishra);
    assert!(
        detail["invoices"]
            .as_array()
            .unwrap()
            .iter()
            .any(|row| row["id"] == invoice["id"])
    );
    eprintln!("PASSED admin directory and the invoice opens the same client id");

    let form = call(
        &app,
        "POST",
        &format!("/companies/{company}/organizations"),
        Some(&admin),
        Some(&customer(
            "Ishra",
            ISHRA_PHONE,
            ISHRA_TAX,
            "ADV",
            Some(&second_cr.to_string()),
        )),
    )
    .await;
    assert_eq!(form.0, StatusCode::CONFLICT, "{}", form.1);
    assert!(form.1.contains("68542-01"), "{}", form.1);
    assert!(form.1.contains(&ishra), "{}", form.1);
    assert_eq!(phone_count(&migrator, company, ISHRA_PHONE).await, 1);
    eprintln!("PASSED administrator form conflict names the owning CR");

    let hidden = call(
        &app,
        "POST",
        &format!("/companies/{company}/organizations"),
        Some(&limited),
        Some(&customer(
            "Ishra",
            ISHRA_PHONE,
            ISHRA_TAX,
            "ADV",
            Some(&second_cr.to_string()),
        )),
    )
    .await;
    assert_eq!(hidden.0, StatusCode::CONFLICT, "{}", hidden.1);
    assert!(!hidden.1.contains("68542-01"), "{}", hidden.1);
    assert!(!hidden.1.contains(&ishra), "{}", hidden.1);
    assert!(!hidden.1.contains("ZOOM REAL ESTATE"), "{}", hidden.1);
    assert_eq!(phone_count(&migrator, company, ISHRA_PHONE).await, 1);
    let limited_directory = ok(
        &app,
        "GET",
        &format!("/companies/{company}/contacts?q=Ishra"),
        &limited,
        None,
    )
    .await;
    assert!(
        limited_directory["contacts"].as_array().unwrap().is_empty(),
        "{limited_directory}"
    );
    eprintln!("PASSED restricted user does not see the other CR or Ishra's id");

    let same_name = ok(
        &app,
        "POST",
        &format!("/companies/{company}/organizations"),
        &admin,
        Some(&customer(
            "Ishra",
            "97336002222",
            "220022222",
            "ADV",
            Some(&second_cr.to_string()),
        )),
    )
    .await;
    assert_ne!(same_name["id"].as_str().unwrap(), ishra);
    eprintln!("PASSED a shared name with a different phone and tax stays a separate client");

    let csv = format!(
        "Name,Phone,VAT,Address,External ID\nIshra,{ISHRA_PHONE},{ISHRA_TAX},Manama,ISHRA-EXT\n"
    );
    let uploaded = upload(
        &app,
        &admin,
        company,
        Some(advertising),
        "ishra-second-cr.csv",
        csv.as_bytes(),
    )
    .await;
    assert_eq!(uploaded.0, StatusCode::OK, "{}", uploaded.1);
    assert!(
        uploaded.1.to_string().contains("owning_cr_conflict"),
        "{}",
        uploaded.1
    );
    let session = uploaded.1["session"]["id"].as_str().unwrap();
    let committed = commit(&app, &admin, company, session).await;
    assert_eq!(
        phone_count(&migrator, company, ISHRA_PHONE).await,
        1,
        "{committed:?}"
    );
    eprintln!("PASSED import under the second CR did not create another Ishra");

    let hidden_import = upload(
        &app,
        &limited,
        company,
        Some(advertising),
        "ishra-hidden.csv",
        csv.as_bytes(),
    )
    .await;
    assert_eq!(hidden_import.0, StatusCode::OK, "{}", hidden_import.1);
    let hidden_text = hidden_import.1.to_string();
    assert!(hidden_text.contains("owning_cr_conflict"), "{hidden_text}");
    assert!(!hidden_text.contains("68542-01"), "{hidden_text}");
    assert!(!hidden_text.contains(&ishra), "{hidden_text}");
    eprintln!("PASSED restricted import hides the existing client");

    let enquiry = ok(
        &app,
        "POST",
        &format!("/companies/{company}/contacts/{ishra}/enquiries"),
        &admin,
        Some(
            &json!({
                "subject": "Events enquiry",
                "handling_registration_id": null,
                "vertical_id": events
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(enquiry["handling_cr_label"], "Unassigned");
    assert_eq!(enquiry["organization_id"].as_str().unwrap(), ishra);
    assert!(
        enquiry["service_issue"]
            .as_str()
            .unwrap_or("")
            .contains("Zoom Events"),
        "{enquiry}"
    );
    let enquiry_id = enquiry["id"].as_str().unwrap();
    let reopened = ok(
        &app,
        "GET",
        &format!("/companies/{company}/enquiries/{enquiry_id}"),
        &admin,
        None,
    )
    .await;
    assert_eq!(reopened["handling_cr_label"], "Unassigned");
    assert_eq!(reopened["organization_id"].as_str().unwrap(), ishra);
    let events_denied = call(
        &app,
        "GET",
        &format!("/companies/{company}/enquiries/{enquiry_id}"),
        Some(&events_user),
        None,
    )
    .await;
    assert_eq!(
        events_denied.0,
        StatusCode::NOT_FOUND,
        "{}",
        events_denied.1
    );
    let limited_denied = call(
        &app,
        "GET",
        &format!("/companies/{company}/enquiries/{enquiry_id}"),
        Some(&limited),
        None,
    )
    .await;
    assert_eq!(
        limited_denied.0,
        StatusCode::NOT_FOUND,
        "{}",
        limited_denied.1
    );
    eprintln!("PASSED unassigned Events enquiry stays linked and is hidden from restricted users");

    let rejected = call(
        &app,
        "POST",
        &format!("/companies/{company}/enquiries/{enquiry_id}/invoice"),
        Some(&admin),
        Some(
            &json!({
                "confirm_registration_id": first_cr,
                "vertical_id": events,
                "document_date": "2026-11-16",
                "due_date": "2026-11-16",
                "description": "Events enquiry",
                "idempotency_key": "enquiry-events-rejected",
                "lines": [{
                    "description": "Events enquiry",
                    "quantity": "1.0000",
                    "unit_price": "10.000",
                    "tax_code_id": notax_id,
                    "revenue_account_id": revenue
                }]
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
    let still: Option<Uuid> =
        sqlx::query_scalar("SELECT owning_registration_id FROM organizations WHERE id = $1")
            .bind(Uuid::parse_str(&ishra).unwrap())
            .fetch_one(&migrator)
            .await
            .unwrap();
    assert_eq!(still, Some(first_cr));
    assert_eq!(invoice_count(&migrator, company).await, 1);

    let draft = ok(
        &app,
        "POST",
        &format!("/companies/{company}/enquiries/{enquiry_id}/invoice"),
        &admin,
        Some(
            &json!({
                "confirm_registration_id": first_cr,
                "document_date": "2026-11-16",
                "due_date": "2026-11-16",
                "description": "Events enquiry",
                "idempotency_key": "enquiry-ishra-draft",
                "lines": [{
                    "description": "Events enquiry",
                    "quantity": "1.0000",
                    "unit_price": "10.000",
                    "tax_code_id": notax_id,
                    "revenue_account_id": revenue
                }]
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(draft["organization_id"].as_str().unwrap(), ishra);
    assert_eq!(
        draft["vertical_id"].as_str().unwrap(),
        real_estate.to_string()
    );
    assert_eq!(
        draft["owning_registration_id"].as_str().unwrap(),
        first_cr.to_string()
    );
    let converted = ok(
        &app,
        "GET",
        &format!("/companies/{company}/enquiries/{enquiry_id}"),
        &admin,
        None,
    )
    .await;
    assert_eq!(converted["state"], "converted");
    eprintln!(
        "PASSED conversion uses Ishra's owning CR and leaves Events unassigned as the handling CR"
    );

    let ownership = ok(
        &app,
        "GET",
        &format!("/companies/{company}/contacts/ownership"),
        &admin,
        None,
    )
    .await;
    eprintln!("TEST_COMPANY_OWNERSHIP {ownership}");
    let events_binding: Option<String> = sqlx::query_scalar(
        "SELECT registrations.cr_number
         FROM vertical_cr_bindings AS bindings
         JOIN company_registrations AS registrations ON registrations.id = bindings.registration_id
         WHERE bindings.company_id = $1 AND bindings.vertical_id = $2 AND bindings.confirmed",
    )
    .bind(company)
    .bind(events)
    .fetch_optional(&migrator)
    .await
    .unwrap();
    assert!(events_binding.is_none(), "{events_binding:?}");
    eprintln!("PASSED Events has no confirmed commercial registration in this company");
}

async fn report_existing(pool: &PgPool) {
    let events = sqlx::query_as::<_, (String, String, String, Option<String>, Option<String>)>(
        "SELECT companies.name, verticals.code, verticals.name, registrations.cr_number, bindings.source
         FROM business_verticals AS verticals
         JOIN companies ON companies.id = verticals.company_id
         LEFT JOIN vertical_cr_bindings AS bindings
           ON bindings.company_id = verticals.company_id
          AND bindings.vertical_id = verticals.id
          AND bindings.confirmed
         LEFT JOIN company_registrations AS registrations
           ON registrations.id = bindings.registration_id
         WHERE upper(verticals.code) IN ('EVN', 'EVENTS')
            OR lower(verticals.name) IN ('events', 'zoom events')
         ORDER BY companies.name, verticals.code",
    )
    .fetch_all(pool)
    .await
    .unwrap();
    eprintln!("EVENTS_TO_CR_MAPPING {events:?}");
    let reviews = sqlx::query_as::<_, (String, i64)>(
        "SELECT kind, COUNT(*)::bigint FROM client_ownership_reviews GROUP BY kind ORDER BY kind",
    )
    .fetch_all(pool)
    .await
    .unwrap();
    eprintln!("EXISTING_OWNERSHIP_REVIEWS {reviews:?}");
    let ishra: i64 =
        sqlx::query_scalar("SELECT COUNT(*)::bigint FROM organizations WHERE name ILIKE '%ishra%'")
            .fetch_one(pool)
            .await
            .unwrap();
    eprintln!("EXISTING_ISHRA_ROWS {ishra}");
}

fn customer(name: &str, phone: &str, tax: &str, vertical: &str, owning: Option<&str>) -> String {
    json!({
        "name": name,
        "is_customer": true,
        "is_supplier": false,
        "billing_address": "Manama",
        "tax_identifier": tax,
        "phone": phone,
        "email": "",
        "duplicate_confirmed": true,
        "vertical_code": vertical,
        "owning_registration_id": owning,
    })
    .to_string()
}

fn invoice_body(
    organization_id: &str,
    vertical_id: &str,
    tax_code_id: &str,
    revenue_account_id: &str,
    key: &str,
) -> String {
    json!({
        "organization_id": organization_id,
        "vertical_id": vertical_id,
        "document_date": "2026-11-16",
        "secondary_date": "2026-11-30",
        "reference": "ISHRA",
        "description": "Existing invoice",
        "operation_reference": "",
        "idempotency_key": key,
        "lines": [{
            "description": "Existing invoice",
            "quantity": "1.0000",
            "unit_price": "25.000",
            "discount_kind": "amount",
            "discount_value": "0.000",
            "tax_code_id": tax_code_id,
            "revenue_account_id": revenue_account_id
        }]
    })
    .to_string()
}

async fn upload(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    vertical: Option<Uuid>,
    name: &str,
    bytes: &[u8],
) -> (StatusCode, Value) {
    let started = ok(
        app,
        "POST",
        &format!("/companies/{company}/imports"),
        token,
        Some(
            &json!({
                "import_type": "customers",
                "vertical_id": vertical,
                "group_context": false,
                "source_system": "contacts-test",
                "historical": false
            })
            .to_string(),
        ),
    )
    .await;
    let session = started["session"]["id"].as_str().unwrap();
    let boundary = "ZoomContactsBoundary7f3a";
    let mut body = format!(
        "--{boundary}\r\nContent-Disposition: form-data; name=\"intent\"\r\n\r\nboth\r\n--{boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"{name}\"\r\nContent-Type: text/csv\r\n\r\n"
    )
    .into_bytes();
    body.extend_from_slice(bytes);
    body.extend_from_slice(format!("\r\n--{boundary}--\r\n").as_bytes());
    let response = app
        .clone()
        .oneshot(
            Request::builder()
                .method("POST")
                .uri(format!("/companies/{company}/imports/{session}/file"))
                .header("authorization", format!("Bearer {token}"))
                .header(
                    "content-type",
                    format!("multipart/form-data; boundary={boundary}"),
                )
                .body(Body::from(body))
                .unwrap(),
        )
        .await
        .unwrap();
    let status = response.status();
    let bytes = response.into_body().collect().await.unwrap().to_bytes();
    let text = String::from_utf8(bytes.to_vec()).unwrap();
    (
        status,
        serde_json::from_str(&text).unwrap_or(json!({"raw": text})),
    )
}

async fn commit(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    session: &str,
) -> (StatusCode, Value) {
    let (status, body) = call(
        app,
        "POST",
        &format!("/companies/{company}/imports/{session}/commit"),
        Some(token),
        Some(&json!({"import_valid_only": true, "reviews_accepted": true}).to_string()),
    )
    .await;
    (
        status,
        serde_json::from_str(&body).unwrap_or(json!({"raw": body})),
    )
}

async fn phone_count(pool: &PgPool, company: Uuid, phone: &str) -> i64 {
    sqlx::query_scalar(
        "SELECT COUNT(*)::bigint FROM organizations
         WHERE company_id = $1 AND party_phone_key(phone) = party_phone_key($2)",
    )
    .bind(company)
    .bind(phone)
    .fetch_one(pool)
    .await
    .unwrap()
}

async fn invoice_count(pool: &PgPool, company: Uuid) -> i64 {
    sqlx::query_scalar("SELECT COUNT(*)::bigint FROM sales_invoices WHERE company_id = $1")
        .bind(company)
        .fetch_one(pool)
        .await
        .unwrap()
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
    created["id"].as_str().unwrap().to_owned()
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
        "DELETE FROM enquiries
         WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Contacts %')",
    )
    .execute(pool)
    .await
    .unwrap();
    sqlx::query(
        "DELETE FROM sales_invoices
         WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Contacts %')",
    )
    .execute(pool)
    .await
    .unwrap();
    sqlx::query("DELETE FROM companies WHERE name LIKE 'Test Contacts %'")
        .execute(pool)
        .await
        .unwrap();
    sqlx::query("DELETE FROM users WHERE username LIKE 'contacts.user.%'")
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

async fn ok(app: &axum::Router, method: &str, uri: &str, token: &str, body: Option<&str>) -> Value {
    let (status, body) = call(app, method, uri, Some(token), body).await;
    assert_eq!(status, StatusCode::OK, "{uri} {body}");
    serde_json::from_str(&body).unwrap()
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
