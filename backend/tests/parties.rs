use std::sync::Arc;

use axum::body::Body;
use axum::http::{Request, StatusCode};
use http_body_util::BodyExt;
use serde_json::{Value, json};
use sqlx::PgPool;
use tower::ServiceExt;
use uuid::Uuid;
use zoom_accounting_backend::{
    Config, PgProbe, VerticalGrant, api_router, create_company, create_user, create_vertical,
    grant_membership, lazy_pool,
};

const ADMIN_PASSWORD: &str = "Test-Parties-Admin-1";
const VIEWER_PASSWORD: &str = "Test-Parties-View-1";
const LIMITED_PASSWORD: &str = "Test-Parties-Limit-1";

#[tokio::test]
#[ignore = "requires the migrated zoom_accounting_test database"]
async fn party_search_addresses_and_scoped_balances() {
    let runtime_config = test_config();
    let migrator = migrator_pool();
    reset(&migrator).await;
    create_user(&migrator, "parties.user.admin", ADMIN_PASSWORD, false)
        .await
        .unwrap();
    create_user(&migrator, "parties.user.viewer", VIEWER_PASSWORD, false)
        .await
        .unwrap();
    create_user(&migrator, "parties.user.limited", LIMITED_PASSWORD, false)
        .await
        .unwrap();
    create_company(&migrator, "Test Parties Books")
        .await
        .unwrap();
    create_company(&migrator, "Test Parties Other")
        .await
        .unwrap();
    create_vertical(&migrator, "Test Parties Books", "PA", "Parties Alpha")
        .await
        .unwrap();
    create_vertical(&migrator, "Test Parties Books", "PB", "Parties Beta")
        .await
        .unwrap();
    grant_membership(
        &migrator,
        "parties.user.admin",
        "Test Parties Books",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    grant_membership(
        &migrator,
        "parties.user.admin",
        "Test Parties Other",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    grant_membership(
        &migrator,
        "parties.user.viewer",
        "Test Parties Books",
        "viewer",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    grant_membership(
        &migrator,
        "parties.user.limited",
        "Test Parties Books",
        "viewer",
        &VerticalGrant::Selected(vec!["PA".to_owned()]),
    )
    .await
    .unwrap();
    let company = company_id(&migrator, "Test Parties Books").await;
    let other = company_id(&migrator, "Test Parties Other").await;
    let alpha = vertical_id(&migrator, company, "PA").await;
    let beta = vertical_id(&migrator, company, "PB").await;
    let app = app(runtime_config);
    let admin = token(&app, "parties.user.admin", ADMIN_PASSWORD).await;
    let viewer = token(&app, "parties.user.viewer", VIEWER_PASSWORD).await;
    let limited = token(&app, "parties.user.limited", LIMITED_PASSWORD).await;

    let missing_address = call(
        &app,
        "POST",
        &format!("/companies/{company}/organizations"),
        Some(&admin),
        Some(&legacy_party("No Address", "", "", "", "")),
    )
    .await;
    assert_eq!(missing_address.0, StatusCode::UNPROCESSABLE_ENTITY);
    assert!(missing_address.1.contains("billing_city"));

    let bad_email = call(
        &app,
        "POST",
        &format!("/companies/{company}/organizations"),
        Some(&admin),
        Some(&legacy_party("Bad Email", "Manama", "not-an-email", "", "")),
    )
    .await;
    assert_eq!(bad_email.0, StatusCode::UNPROCESSABLE_ENTITY);
    assert!(bad_email.1.contains("\"field\":\"email\""));

    let legacy = ok(
        &app,
        "POST",
        &format!("/companies/{company}/organizations"),
        &admin,
        Some(&legacy_party(
            "Legacy Trader",
            "Building 4, Road 12",
            "",
            "17111111",
            "TAX-LEGACY",
        )),
    )
    .await;
    assert_eq!(legacy["billing_address"], "Building 4, Road 12");
    assert_eq!(legacy["billing"]["city"], "");
    assert_eq!(legacy["shipping_same_as_billing"], false);

    let harbor = ok(
        &app,
        "POST",
        &format!("/companies/{company}/organizations"),
        &admin,
        Some(&structured(
            "Harbor Trading",
            true,
            true,
            "harbor@example.com",
            "17999000",
            "TAX-HARBOR",
            "Manama",
            true,
        )),
    )
    .await;
    let harbor_id = harbor["id"].as_str().unwrap();
    assert_eq!(harbor["billing_address"], "12, Road 4, Manama");
    assert_eq!(harbor["shipping_same_as_billing"], true);
    assert_eq!(harbor["email"], "harbor@example.com");
    let reference = harbor["references"][0].as_str().unwrap().to_owned();

    let supplier = ok(
        &app,
        "POST",
        &format!("/companies/{company}/organizations"),
        &admin,
        Some(&structured(
            "Zinc Supplies",
            false,
            true,
            "zinc@example.com",
            "17222000",
            "TAX-ZINC",
            "Riffa",
            false,
        )),
    )
    .await;
    assert!(supplier["id"].as_str().unwrap().len() > 10);
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/organizations"),
        &admin,
        Some(&structured(
            "Amber Customer",
            true,
            false,
            "amber@example.com",
            "17333000",
            "TAX-AMBER",
            "Muharraq",
            false,
        )),
    )
    .await;

    let by_email = listed(&app, &admin, company, "q=HARBOR@example.com&limit=25").await;
    assert_eq!(by_email["total"], 1);
    assert_eq!(by_email["organizations"].as_array().unwrap().len(), 1);
    assert_eq!(by_email["organizations"][0]["id"], harbor_id);

    let by_phone = listed(&app, &admin, company, "q=222000&limit=25").await;
    assert_eq!(by_phone["organizations"][0]["name"], "Zinc Supplies");

    let by_tax = listed(&app, &admin, company, "q=TAX-AMBER&limit=25").await;
    assert_eq!(by_tax["organizations"][0]["name"], "Amber Customer");

    let by_reference = listed(&app, &admin, company, &format!("q={reference}&limit=25")).await;
    assert_eq!(by_reference["organizations"][0]["id"], harbor_id);

    let both = listed(&app, &admin, company, "role=both&limit=25").await;
    assert_eq!(both["total"], 1);
    assert_eq!(both["organizations"].as_array().unwrap().len(), 1);
    assert_eq!(both["organizations"][0]["name"], "Harbor Trading");

    let customers = listed(&app, &admin, company, "role=customer&limit=25").await;
    let customer_names = names(&customers);
    assert!(customer_names.contains(&"Harbor Trading".to_owned()));
    assert!(customer_names.contains(&"Amber Customer".to_owned()));
    assert!(!customer_names.contains(&"Zinc Supplies".to_owned()));

    let first_page = listed(&app, &admin, company, "limit=1").await;
    assert_eq!(first_page["total"], 4);
    assert_eq!(first_page["organizations"].as_array().unwrap().len(), 1);
    assert_eq!(first_page["organizations"][0]["name"], "Amber Customer");
    let cursor = first_page["next_cursor"].as_str().unwrap();
    let second_page = listed(
        &app,
        &admin,
        company,
        &format!("limit=1&cursor={}", urlencoding_cursor(cursor)),
    )
    .await;
    assert_ne!(
        second_page["organizations"][0]["id"],
        first_page["organizations"][0]["id"]
    );

    let foreign = call(
        &app,
        "GET",
        &format!("/companies/{other}/organizations/{harbor_id}"),
        Some(&admin),
        None,
    )
    .await;
    assert_eq!(foreign.0, StatusCode::NOT_FOUND);

    let denied = call(
        &app,
        "PATCH",
        &format!("/companies/{company}/organizations/{harbor_id}"),
        Some(&viewer),
        Some(&structured(
            "Harbor Trading",
            true,
            true,
            "harbor@example.com",
            "17999000",
            "TAX-HARBOR",
            "Manama",
            true,
        )),
    )
    .await;
    assert_eq!(denied.0, StatusCode::FORBIDDEN);

    let edited = ok(
        &app,
        "PATCH",
        &format!("/companies/{company}/organizations/{harbor_id}"),
        &admin,
        Some(&with_active(structured(
            "Harbor Trading",
            true,
            true,
            "harbor@example.com",
            "17999000",
            "TAX-HARBOR",
            "Isa Town",
            false,
        ))),
    )
    .await;
    assert_eq!(edited["billing"]["city"], "Isa Town");
    assert_eq!(edited["billing_address"], "12, Road 4, Isa Town");
    assert_eq!(edited["shipping_same_as_billing"], false);
    let invoices: i64 =
        sqlx::query_scalar("SELECT COUNT(*)::bigint FROM sales_invoices WHERE company_id = $1")
            .bind(company)
            .fetch_one(&migrator)
            .await
            .unwrap();
    assert_eq!(invoices, 0);

    sqlx::query(
        "INSERT INTO reference_vertical_bindings (company_id, vertical_id, official_code, explicit)
         SELECT company_id, id, CASE code WHEN 'PA' THEN 'EVN' ELSE 'REA' END, true
         FROM business_verticals
         WHERE company_id = $1 AND code IN ('PA', 'PB')
         ON CONFLICT DO NOTHING",
    )
    .bind(company)
    .execute(&migrator)
    .await
    .unwrap();
    sqlx::query(
        "SELECT initialize_reference_series(verticals.company_id, NULL, verticals.id, false, types.code, 1, 'Test series start')
         FROM business_verticals verticals
         JOIN reference_document_types types ON types.legacy_kind IN ('receivable_opening', 'payable_opening')
         WHERE verticals.company_id = $1 AND verticals.code IN ('PA', 'PB')",
    )
    .bind(company)
    .execute(&migrator)
    .await
    .unwrap();
    prepare_books(&app, &admin, company).await;
    let receivable = ok(
        &app,
        "POST",
        &format!("/companies/{company}/party-openings"),
        &admin,
        Some(
            &json!({
                "organization_id": harbor_id,
                "kind": "receivable",
                "document_date": "2026-02-01",
                "due_date": "2026-02-15",
                "amount": "100.000",
                "idempotency_key": "parties-ar-alpha",
                "vertical_id": alpha
            })
            .to_string(),
        ),
    )
    .await;
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/party-openings"),
        &admin,
        Some(
            &json!({
                "organization_id": harbor_id,
                "kind": "receivable",
                "document_date": "2026-02-01",
                "due_date": "2026-02-15",
                "amount": "50.000",
                "idempotency_key": "parties-ar-beta",
                "vertical_id": beta
            })
            .to_string(),
        ),
    )
    .await;
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/party-openings"),
        &admin,
        Some(
            &json!({
                "organization_id": harbor_id,
                "kind": "payable",
                "document_date": "2026-02-01",
                "due_date": "2026-02-15",
                "amount": "30.000",
                "idempotency_key": "parties-ap-alpha",
                "vertical_id": alpha
            })
            .to_string(),
        ),
    )
    .await;

    let before = balances(&app, &admin, company, harbor_id, "2026-01-31", None).await;
    assert_eq!(before["customer_receivable"], "0.000");
    assert_eq!(before["supplier_payable"], "0.000");

    let company_view = balances(&app, &admin, company, harbor_id, "2026-02-01", None).await;
    assert_eq!(company_view["customer_receivable"], "150.000");
    assert_eq!(company_view["supplier_payable"], "30.000");
    assert_eq!(company_view["customer_credits"], "0.000");
    assert_ne!(
        company_view["customer_receivable"],
        company_view["supplier_payable"]
    );

    let scoped = balances(
        &app,
        &limited,
        company,
        harbor_id,
        "2026-02-01",
        Some(&alpha.to_string()),
    )
    .await;
    assert_eq!(scoped["customer_receivable"], "100.000");
    assert_eq!(scoped["supplier_payable"], "30.000");
    let assigned = balances(&app, &limited, company, harbor_id, "2026-02-01", None).await;
    assert_eq!(assigned["customer_receivable"], "100.000");
    let hidden = call(
        &app,
        "GET",
        &format!(
            "/companies/{company}/organization-balances?as_of=2026-02-01&ids={harbor_id}&vertical={beta}"
        ),
        Some(&limited),
        None,
    )
    .await;
    assert_eq!(hidden.0, StatusCode::FORBIDDEN);

    ok(
        &app,
        "POST",
        &format!(
            "/companies/{company}/journals/{}/reverse",
            receivable["journal_id"].as_str().unwrap()
        ),
        &admin,
        Some(
            &json!({
                "idempotency_key": "parties-reverse-ar",
                "accounting_date": "2026-03-01",
                "reason": "Replace the opening"
            })
            .to_string(),
        ),
    )
    .await;
    let still_open = balances(
        &app,
        &limited,
        company,
        harbor_id,
        "2026-02-15",
        Some(&alpha.to_string()),
    )
    .await;
    assert_eq!(still_open["customer_receivable"], "100.000");
    let reversed = balances(
        &app,
        &limited,
        company,
        harbor_id,
        "2026-03-01",
        Some(&alpha.to_string()),
    )
    .await;
    assert_eq!(reversed["customer_receivable"], "0.000");
    assert_eq!(reversed["supplier_payable"], "30.000");
}

#[tokio::test]
#[ignore = "requires the migrated zoom_accounting_test database"]
async fn party_ids_stay_unique_across_retries_roles_and_backfill() {
    let runtime_config = test_config();
    let migrator = migrator_pool();
    sqlx::query("DELETE FROM companies WHERE name LIKE 'Test Party Id %'")
        .execute(&migrator)
        .await
        .unwrap();
    sqlx::query("DELETE FROM users WHERE username LIKE 'partyid.user.%'")
        .execute(&migrator)
        .await
        .unwrap();
    create_user(&migrator, "partyid.user.admin", ADMIN_PASSWORD, false)
        .await
        .unwrap();
    create_company(&migrator, "Test Party Id Books")
        .await
        .unwrap();
    create_company(&migrator, "Test Party Id Other")
        .await
        .unwrap();
    grant_membership(
        &migrator,
        "partyid.user.admin",
        "Test Party Id Books",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    grant_membership(
        &migrator,
        "partyid.user.admin",
        "Test Party Id Other",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    let company = company_id(&migrator, "Test Party Id Books").await;
    let other = company_id(&migrator, "Test Party Id Other").await;
    let actor: Uuid =
        sqlx::query_scalar("SELECT id FROM users WHERE username = 'partyid.user.admin'")
            .fetch_one(&migrator)
            .await
            .unwrap();
    let app = app(runtime_config);
    let admin = token(&app, "partyid.user.admin", ADMIN_PASSWORD).await;

    let older = sqlx::query_scalar::<_, Uuid>(
        "INSERT INTO organizations (company_id, name, is_customer, is_supplier, billing_address, created_at)
         VALUES ($1, 'Older Unnumbered', true, false, 'Road 1', '2026-06-15 08:00:00+00')
         RETURNING id",
    )
    .bind(company)
    .fetch_one(&migrator)
    .await
    .unwrap();
    let newer = sqlx::query_scalar::<_, Uuid>(
        "INSERT INTO organizations (company_id, name, is_customer, is_supplier, billing_address, created_at)
         VALUES ($1, 'Newer Unnumbered', false, true, 'Road 2', '2027-02-01 08:00:00+00')
         RETURNING id",
    )
    .bind(company)
    .fetch_one(&migrator)
    .await
    .unwrap();
    let preview = ok(
        &app,
        "GET",
        &format!("/companies/{company}/party-reference-backfill"),
        &admin,
        None,
    )
    .await;
    assert_eq!(preview["missing"].as_i64(), Some(2));
    assert!(preview["policy"].as_str().unwrap().contains("ZGC-ORG"));
    let first_fill: i32 = sqlx::query_scalar("SELECT backfill_party_references($1, $2)")
        .bind(company)
        .bind(actor)
        .fetch_one(&migrator)
        .await
        .unwrap();
    assert_eq!(first_fill, 2);
    let second_fill: i32 = sqlx::query_scalar("SELECT backfill_party_references($1, $2)")
        .bind(company)
        .bind(actor)
        .fetch_one(&migrator)
        .await
        .unwrap();
    assert_eq!(second_fill, 0);
    let older_id: String = sqlx::query_scalar(
        "SELECT reference_text FROM party_references WHERE organization_id = $1 AND canonical",
    )
    .bind(older)
    .fetch_one(&migrator)
    .await
    .unwrap();
    let newer_id: String = sqlx::query_scalar(
        "SELECT reference_text FROM party_references WHERE organization_id = $1 AND canonical",
    )
    .bind(newer)
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert!(older_id.starts_with("ZGC-ORG-"));
    assert!(newer_id.starts_with("ZGC-ORG-"));
    assert_eq!(older_id.matches('-').count(), 2);
    assert_eq!(newer_id.matches('-').count(), 2);
    let older_number: i64 = older_id.rsplit('-').next().unwrap().parse().unwrap();
    let newer_number: i64 = newer_id.rsplit('-').next().unwrap().parse().unwrap();
    assert_eq!(newer_number, older_number + 1);
    let next_number: i64 = sqlx::query_scalar(
        "SELECT next_number FROM reference_series
         WHERE workspace_id = reference_workspace($1) AND vertical_code = '' AND document_type = 'ORG'",
    )
    .bind(company)
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert!(next_number > newer_number);
    let names_unchanged: String =
        sqlx::query_scalar("SELECT name FROM organizations WHERE id = $1")
            .bind(older)
            .fetch_one(&migrator)
            .await
            .unwrap();
    assert_eq!(names_unchanged, "Older Unnumbered");

    let body = structured_key(
        "Harbor Trading",
        true,
        false,
        "harbor@example.com",
        "17999000",
        "",
        "partyid-create-harbor",
        false,
    );
    let created = ok(
        &app,
        "POST",
        &format!("/companies/{company}/organizations"),
        &admin,
        Some(&body),
    )
    .await;
    let party_id = created["party_id"].as_str().unwrap().to_owned();
    let organization_id = created["id"].as_str().unwrap().to_owned();
    assert!(party_id.starts_with("ZGC-ORG-"));
    assert_ne!(party_id, older_id);
    let replay = ok(
        &app,
        "POST",
        &format!("/companies/{company}/organizations"),
        &admin,
        Some(&body),
    )
    .await;
    assert_eq!(replay["id"], organization_id);
    assert_eq!(replay["party_id"], party_id);
    let conflict = call(
        &app,
        "POST",
        &format!("/companies/{company}/organizations"),
        Some(&admin),
        Some(&structured_key(
            "Harbor Trading Renamed",
            true,
            false,
            "harbor@example.com",
            "17999000",
            "",
            "partyid-create-harbor",
            false,
        )),
    )
    .await;
    assert_eq!(conflict.0, StatusCode::CONFLICT);
    assert!(conflict.1.contains("idempotency_conflict"));

    let concurrent_path = format!("/companies/{company}/organizations");
    let concurrent_body = structured_key(
        "Concurrent Party",
        true,
        true,
        "concurrent@example.com",
        "17000001",
        "",
        "partyid-concurrent",
        false,
    );
    let (left, right) = tokio::join!(
        call(
            &app,
            "POST",
            &concurrent_path,
            Some(&admin),
            Some(&concurrent_body),
        ),
        call(
            &app,
            "POST",
            &concurrent_path,
            Some(&admin),
            Some(&concurrent_body),
        ),
    );
    assert_eq!(left.0, StatusCode::OK, "{}", left.1);
    assert_eq!(right.0, StatusCode::OK, "{}", right.1);
    let left_body: Value = serde_json::from_str(&left.1).unwrap();
    let right_body: Value = serde_json::from_str(&right.1).unwrap();
    assert_eq!(left_body["id"], right_body["id"]);
    assert_eq!(left_body["party_id"], right_body["party_id"]);
    let concurrent_rows: i64 = sqlx::query_scalar(
        "SELECT COUNT(*)::bigint FROM organizations WHERE company_id = $1 AND name = 'Concurrent Party'",
    )
    .bind(company)
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert_eq!(concurrent_rows, 1);

    let warned = call(
        &app,
        "POST",
        &format!("/companies/{company}/organizations"),
        Some(&admin),
        Some(&structured_key(
            "Harbor Branch",
            false,
            true,
            "branch@example.com",
            "17999000",
            "",
            "partyid-branch",
            false,
        )),
    )
    .await;
    assert_eq!(warned.0, StatusCode::CONFLICT);
    assert!(warned.1.contains("party_matches"));
    assert!(warned.1.contains(&party_id));
    let distinct = ok(
        &app,
        "POST",
        &format!("/companies/{company}/organizations"),
        &admin,
        Some(&structured_key(
            "Harbor Branch",
            false,
            true,
            "branch@example.com",
            "17999000",
            "",
            "partyid-branch",
            true,
        )),
    )
    .await;
    assert_ne!(distinct["id"], organization_id);
    assert_ne!(distinct["party_id"], party_id);
    let other_company = ok(
        &app,
        "POST",
        &format!("/companies/{other}/organizations"),
        &admin,
        Some(&structured_key(
            "Harbor Trading",
            true,
            false,
            "harbor@example.com",
            "17999000",
            "",
            "partyid-other-company",
            false,
        )),
    )
    .await;
    assert_ne!(other_company["id"], organization_id);

    let both = with_active(structured(
        "Harbor Trading",
        true,
        true,
        "harbor@example.com",
        "17999000",
        "",
        "Manama",
        true,
    ));
    let updated = ok(
        &app,
        "PATCH",
        &format!("/companies/{company}/organizations/{organization_id}"),
        &admin,
        Some(&both),
    )
    .await;
    let reloaded = ok(
        &app,
        "GET",
        &format!("/companies/{company}/organizations/{organization_id}"),
        &admin,
        None,
    )
    .await;
    assert_eq!(updated["is_supplier"], true);
    assert_eq!(reloaded["party_id"], party_id);
    assert_eq!(reloaded["is_customer"], true);
    let found = listed(
        &app,
        &admin,
        company,
        &format!("q={}", party_id.rsplit('-').next().unwrap()),
    )
    .await;
    let found_ids: Vec<String> = found["organizations"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|row| row["party_id"].as_str().map(str::to_owned))
        .collect();
    assert!(found_ids.contains(&party_id));
    let review = ok(
        &app,
        "GET",
        &format!("/companies/{company}/organization-duplicates"),
        &admin,
        None,
    )
    .await;
    assert!(
        review["duplicates"]
            .as_array()
            .unwrap()
            .iter()
            .any(|row| { row["reasons"].as_str().unwrap_or("").contains("phone") })
    );
}

#[allow(clippy::too_many_arguments)]
fn structured_key(
    name: &str,
    customer: bool,
    supplier: bool,
    email: &str,
    phone: &str,
    tax: &str,
    key: &str,
    confirmed: bool,
) -> String {
    let mut value: Value = serde_json::from_str(&structured(
        name, customer, supplier, email, phone, tax, "Manama", true,
    ))
    .unwrap();
    value["idempotency_key"] = json!(key);
    value["duplicate_confirmed"] = json!(confirmed);
    value.to_string()
}

fn legacy_party(name: &str, address: &str, email: &str, phone: &str, tax: &str) -> String {
    json!({
        "name": name,
        "is_customer": true,
        "is_supplier": false,
        "billing_address": address,
        "tax_identifier": tax,
        "phone": phone,
        "email": email
    })
    .to_string()
}

#[allow(clippy::too_many_arguments)]
fn structured(
    name: &str,
    customer: bool,
    supplier: bool,
    email: &str,
    phone: &str,
    tax: &str,
    city: &str,
    same_shipping: bool,
) -> String {
    json!({
        "name": name,
        "is_customer": customer,
        "is_supplier": supplier,
        "billing_address": "",
        "billing": {
            "building": "12",
            "street": "Road 4",
            "block": "",
            "city": city,
            "country": "",
            "postal_code": ""
        },
        "shipping_same_as_billing": same_shipping,
        "shipping": {
            "building": "",
            "street": "",
            "block": "",
            "city": "",
            "country": "",
            "postal_code": ""
        },
        "tax_identifier": tax,
        "phone": phone,
        "email": email,
        "group_context": true,
        "vertical_code": ""
    })
    .to_string()
}

fn names(page: &Value) -> Vec<String> {
    page["organizations"]
        .as_array()
        .unwrap()
        .iter()
        .map(|row| row["name"].as_str().unwrap().to_owned())
        .collect()
}

fn urlencoding_cursor(cursor: &str) -> String {
    let mut encoded = String::new();
    for byte in cursor.bytes() {
        match byte {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                encoded.push(byte as char);
            }
            _ => encoded.push_str(&format!("%{byte:02X}")),
        }
    }
    encoded
}

fn with_active(body: String) -> String {
    let mut value: Value = serde_json::from_str(&body).unwrap();
    value["active"] = json!(true);
    value.to_string()
}

async fn listed(app: &axum::Router, token: &str, company: Uuid, query: &str) -> Value {
    ok(
        app,
        "GET",
        &format!("/companies/{company}/organizations?{query}"),
        token,
        None,
    )
    .await
}

async fn balances(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    organization: &str,
    as_of: &str,
    vertical: Option<&str>,
) -> Value {
    let mut path =
        format!("/companies/{company}/organization-balances?as_of={as_of}&ids={organization}");
    if let Some(vertical) = vertical {
        path.push_str("&vertical=");
        path.push_str(vertical);
    }
    let page = ok(app, "GET", &path, token, None).await;
    assert_eq!(page["as_of"], as_of);
    if vertical.is_some() {
        assert_eq!(page["scope"]["complete"], false);
    }
    page["balances"][0].clone()
}

async fn prepare_books(app: &axum::Router, token: &str, company: Uuid) {
    ok(
        app,
        "POST",
        &format!("/companies/{company}/accounting-settings"),
        token,
        None,
    )
    .await;
    ok(
        app,
        "POST",
        &format!("/companies/{company}/fiscal-periods"),
        token,
        Some(
            &json!({"name": "Year", "starts_on": "2026-01-01", "ends_on": "2026-12-31"})
                .to_string(),
        ),
    )
    .await;
    let receivable = account(app, token, company, "1100", "Receivable", "asset", "asset").await;
    let payable = account(
        app,
        token,
        company,
        "2000",
        "Payable",
        "liability",
        "liability",
    )
    .await;
    let equity = account(
        app,
        token,
        company,
        "3900",
        "Opening equity",
        "equity",
        "equity",
    )
    .await;
    for (role, id) in [
        ("accounts_receivable", receivable),
        ("accounts_payable", payable),
        ("opening_balance_equity", equity),
    ] {
        ok(
            app,
            "PUT",
            &format!("/companies/{company}/control-accounts"),
            token,
            Some(&json!({"role": role, "account_id": id}).to_string()),
        )
        .await;
    }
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
        "DELETE FROM party_openings
         WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Parties %')",
    )
    .execute(pool)
    .await
    .unwrap();
    sqlx::query(
        "DELETE FROM journals
         WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Parties %')",
    )
    .execute(pool)
    .await
    .unwrap();
    sqlx::query("DELETE FROM companies WHERE name LIKE 'Test Parties %'")
        .execute(pool)
        .await
        .unwrap();
    sqlx::query("DELETE FROM users WHERE username LIKE 'parties.user.%'")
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

async fn vertical_id(pool: &PgPool, company: Uuid, code: &str) -> Uuid {
    sqlx::query_scalar("SELECT id FROM business_verticals WHERE company_id = $1 AND code = $2")
        .bind(company)
        .bind(code)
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
