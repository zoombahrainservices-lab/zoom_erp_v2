use std::collections::HashSet;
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

const PASSWORD: &str = "Test-Audit-Pass-1";

static GATE: Semaphore = Semaphore::const_new(1);

#[tokio::test]
#[ignore = "requires the migrated zoom_accounting_test database"]
async fn audit_history_is_scoped_linked_paginated_and_append_only() {
    let _gate = GATE.acquire().await.unwrap();
    let runtime_config = test_config();
    let migrator = migrator_pool();
    let runtime = lazy_pool(&runtime_config);
    reset(&migrator).await;
    create_user(&migrator, "audit.user.platform", PASSWORD, true)
        .await
        .unwrap();
    for name in [
        "audit.user.owner",
        "audit.user.accountant",
        "audit.user.viewer",
        "audit.user.north",
        "audit.user.outsider",
    ] {
        create_user(&migrator, name, PASSWORD, false).await.unwrap();
    }
    create_company(&migrator, "Test Audit Alpha").await.unwrap();
    create_company(&migrator, "Test Audit Beta").await.unwrap();
    create_vertical(&migrator, "Test Audit Alpha", "AUDN", "Audit north")
        .await
        .unwrap();
    for (user, company, role, verticals) in [
        (
            "audit.user.owner",
            "Test Audit Alpha",
            "company_administrator",
            VerticalGrant::All,
        ),
        (
            "audit.user.accountant",
            "Test Audit Alpha",
            "accountant",
            VerticalGrant::All,
        ),
        (
            "audit.user.viewer",
            "Test Audit Alpha",
            "viewer",
            VerticalGrant::All,
        ),
        (
            "audit.user.north",
            "Test Audit Alpha",
            "accountant",
            VerticalGrant::Selected(vec!["AUDN".to_owned()]),
        ),
        (
            "audit.user.outsider",
            "Test Audit Beta",
            "company_administrator",
            VerticalGrant::All,
        ),
    ] {
        grant_membership(&migrator, user, company, role, &verticals)
            .await
            .unwrap();
    }
    let alpha = company_id(&migrator, "Test Audit Alpha").await;
    let beta = company_id(&migrator, "Test Audit Beta").await;
    let north: Uuid = sqlx::query_scalar(
        "SELECT id FROM business_verticals WHERE company_id = $1 AND code = 'AUDN'",
    )
    .bind(alpha)
    .fetch_one(&migrator)
    .await
    .unwrap();

    let app = app(runtime_config.clone());
    let owner = token(&app, "audit.user.owner").await;
    let accountant = token(&app, "audit.user.accountant").await;
    let viewer = token(&app, "audit.user.viewer").await;
    let north_user = token(&app, "audit.user.north").await;
    let outsider = token(&app, "audit.user.outsider").await;
    let platform = token(&app, "audit.user.platform").await;

    // Activity in another company must never appear in Alpha's history.
    ok(
        &app,
        "POST",
        &format!("/companies/{beta}/organizations"),
        &outsider,
        Some(&organization("Beta Hidden Supplier")),
    )
    .await;

    ok(
        &app,
        "POST",
        &format!("/companies/{alpha}/accounting-settings"),
        &owner,
        None,
    )
    .await;
    ok(
        &app,
        "POST",
        &format!("/companies/{alpha}/fiscal-periods"),
        &owner,
        Some(
            &json!({"name": "2026", "starts_on": "2026-01-01", "ends_on": "2026-12-31"})
                .to_string(),
        ),
    )
    .await;
    let cash = account(&app, &owner, alpha, "1000", "Cash", "asset").await;
    let capital = account(&app, &owner, alpha, "3000", "Capital", "equity").await;
    let receivable = account(&app, &owner, alpha, "1200", "Receivables", "asset").await;
    let revenue = account(&app, &owner, alpha, "4000", "Sales", "revenue").await;
    ok(
        &app,
        "PUT",
        &format!("/companies/{alpha}/control-accounts"),
        &owner,
        Some(&json!({"role": "accounts_receivable", "account_id": receivable}).to_string()),
    )
    .await;

    let journal = ok(
        &app,
        "POST",
        &format!("/companies/{alpha}/journals"),
        &owner,
        Some(
            &json!({
                "accounting_date": "2026-01-15",
                "description": "Owner funding",
                "reference": "AUD-OPEN",
                "lines": [
                    {"account_id": cash, "description": "Cash", "debit": "100.000", "credit": "0.000"},
                    {"account_id": capital, "description": "Capital", "debit": "0.000", "credit": "100.000"}
                ]
            })
            .to_string(),
        ),
    )
    .await;
    let journal_id = journal["id"].as_str().unwrap().to_owned();
    ok(
        &app,
        "POST",
        &format!("/companies/{alpha}/journals/{journal_id}/post"),
        &owner,
        Some(
            &json!({"version": journal["version"], "idempotency_key": "audit-post-0001"})
                .to_string(),
        ),
    )
    .await;
    let reversal = ok(
        &app,
        "POST",
        &format!("/companies/{alpha}/journals/{journal_id}/reverse"),
        &owner,
        Some(
            &json!({
                "idempotency_key": "audit-reverse-0001",
                "accounting_date": "2026-01-20",
                "reason": "Funding entered twice"
            })
            .to_string(),
        ),
    )
    .await;
    let reversal_id = reversal["id"].as_str().unwrap().to_owned();

    let customer = ok(
        &app,
        "POST",
        &format!("/companies/{alpha}/organizations"),
        &owner,
        Some(&organization("Audit Customer")),
    )
    .await;
    let customer_id = customer["id"].as_str().unwrap().to_owned();
    let notax = ok(
        &app,
        "POST",
        &format!("/companies/{alpha}/tax-codes"),
        &owner,
        Some(
            &json!({
                "code": "AUDNT",
                "name": "Out of scope",
                "treatment": "out_of_scope",
                "rate": "0.000",
                "output_account_id": null
            })
            .to_string(),
        ),
    )
    .await;
    let notax_id = notax["id"].as_str().unwrap().to_owned();
    let draft = ok(
        &app,
        "POST",
        &format!("/companies/{alpha}/invoices"),
        &owner,
        Some(&invoice(
            north,
            &customer_id,
            &notax_id,
            &revenue,
            "30.000",
            None,
        )),
    )
    .await;
    let invoice_id = draft["id"].as_str().unwrap().to_owned();
    let updated = ok(
        &app,
        "PUT",
        &format!("/companies/{alpha}/invoices/{invoice_id}"),
        &owner,
        Some(&invoice(
            north,
            &customer_id,
            &notax_id,
            &revenue,
            "45.000",
            draft["version"].as_i64(),
        )),
    )
    .await;
    ok(
        &app,
        "POST",
        &format!("/companies/{alpha}/invoices/{invoice_id}/cancel"),
        &owner,
        Some(&json!({"version": updated["version"]}).to_string()),
    )
    .await;

    let everything = ok(
        &app,
        "GET",
        &format!("/companies/{alpha}/audit-events?limit=100"),
        &owner,
        None,
    )
    .await;
    let events = everything["events"].as_array().unwrap().clone();
    assert!(everything["next_cursor"].is_null());
    assert!(!everything.to_string().contains("Beta Hidden Supplier"));
    for pair in events.windows(2) {
        assert!(pair[0]["occurred_at"].as_str() >= pair[1]["occurred_at"].as_str());
    }
    assert!(
        events
            .iter()
            .all(|event| event["occurred_at"].as_str().unwrap().ends_with('Z'))
    );

    let find = |event_type: &str| -> Vec<&Value> {
        events
            .iter()
            .filter(|event| event["event_type"] == event_type)
            .collect()
    };
    let reversed = find("journal_reversed");
    assert_eq!(reversed.len(), 1);
    assert_eq!(reversed[0]["actor"], "audit.user.owner");
    assert_eq!(reversed[0]["category"], "journals");
    assert_eq!(reversed[0]["reason"], "Funding entered twice");
    assert_eq!(reversed[0]["journal"]["id"], reversal_id.as_str());
    assert_eq!(reversed[0]["original"]["kind"], "journal");
    assert_eq!(reversed[0]["original"]["id"], journal_id.as_str());
    let posted = find("journal_posted");
    let original_post = posted
        .iter()
        .find(|event| event["journal"]["id"] == journal_id.as_str())
        .expect("the original journal's post event");
    assert_eq!(original_post["reversed_by"]["id"], reversal_id.as_str());

    let saved = find("sales_invoice_saved");
    assert_eq!(saved.len(), 2, "{saved:?}");
    for event in &saved {
        assert_eq!(event["document"]["kind"], "sales_invoice");
        assert_eq!(event["document"]["id"], invoice_id.as_str());
        assert_eq!(event["vertical"]["code"], "AUDN");
        assert_eq!(event["category"], "sales");
    }
    assert_eq!(
        saved[0]["detail"],
        "draft version 2 saved; total 30.000 -> 45.000 BHD"
    );
    assert_eq!(saved[1]["detail"], "draft created; total 30.000 BHD");
    let cancelled = find("sales_invoice_cancelled");
    assert_eq!(cancelled.len(), 1);
    assert_eq!(cancelled[0]["document"]["id"], invoice_id.as_str());

    // Platform access is attributed to the platform administrator.
    let (status, _) = call(
        &app,
        "GET",
        &format!("/companies/{alpha}"),
        Some(&platform),
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    let access = ok(
        &app,
        "GET",
        &format!("/companies/{alpha}/audit-events?category=access&actor=audit.user.platform"),
        &accountant,
        None,
    )
    .await;
    let access = access["events"].as_array().unwrap();
    assert!(!access.is_empty());
    assert!(access.iter().all(|event| {
        event["event_type"] == "platform_company_access"
            && event["actor"] == "audit.user.platform"
            && event["target_user"] == "audit.user.platform"
    }));

    // Permission and scope are enforced on the server, for the list and the export.
    for path in ["audit-events", "audit-events.csv"] {
        let uri = format!("/companies/{alpha}/{path}");
        let (status, body) = call(&app, "GET", &uri, Some(&viewer), None).await;
        assert_eq!(status, StatusCode::FORBIDDEN, "{body}");
        let (status, body) = call(&app, "GET", &uri, Some(&north_user), None).await;
        assert_eq!(status, StatusCode::FORBIDDEN, "{body}");
        assert!(body.contains("company_wide_required"), "{body}");
        let (status, _) = call(&app, "GET", &uri, Some(&outsider), None).await;
        assert_eq!(status, StatusCode::NOT_FOUND);
        let (status, _) = call(&app, "GET", &uri, None, None).await;
        assert_eq!(status, StatusCode::UNAUTHORIZED);
    }

    // Keyset pages cover every event exactly once, newest first.
    let total = ok(
        &app,
        "GET",
        &format!("/companies/{alpha}/audit-events?limit=100"),
        &owner,
        None,
    )
    .await["events"]
        .as_array()
        .unwrap()
        .len();
    let mut seen = HashSet::new();
    let mut cursor: Option<String> = None;
    loop {
        let mut uri = format!("/companies/{alpha}/audit-events?limit=3");
        if let Some(value) = &cursor {
            uri.push_str(&format!("&cursor={}", encode(value)));
        }
        let page = ok(&app, "GET", &uri, &owner, None).await;
        for event in page["events"].as_array().unwrap() {
            assert!(seen.insert(event["id"].as_str().unwrap().to_owned()));
        }
        match page["next_cursor"].as_str() {
            Some(next) => cursor = Some(next.to_owned()),
            None => break,
        }
    }
    assert_eq!(seen.len(), total);

    // Filters.
    let journals = ok(
        &app,
        "GET",
        &format!("/companies/{alpha}/audit-events?category=journals"),
        &owner,
        None,
    )
    .await;
    let journals = journals["events"].as_array().unwrap();
    assert!(journals.len() >= 3);
    assert!(journals.iter().all(|event| event["category"] == "journals"));
    let setup = ok(
        &app,
        "GET",
        &format!("/companies/{alpha}/audit-events?category=setup"),
        &owner,
        None,
    )
    .await;
    assert!(
        setup["events"]
            .as_array()
            .unwrap()
            .iter()
            .all(|event| event["category"] == "setup")
    );
    let in_north = ok(
        &app,
        "GET",
        &format!("/companies/{alpha}/audit-events?vertical={north}"),
        &owner,
        None,
    )
    .await;
    let in_north = in_north["events"].as_array().unwrap();
    assert_eq!(in_north.len(), 3);
    assert!(
        in_north
            .iter()
            .all(|event| event["vertical"]["code"] == "AUDN")
    );
    let unassigned = ok(
        &app,
        "GET",
        &format!("/companies/{alpha}/audit-events?vertical=unassigned"),
        &owner,
        None,
    )
    .await;
    assert!(
        unassigned["events"]
            .as_array()
            .unwrap()
            .iter()
            .all(|event| event["vertical"].is_null())
    );
    let searched = ok(
        &app,
        "GET",
        &format!(
            "/companies/{alpha}/audit-events?search={}",
            encode("30.000 -> 45")
        ),
        &owner,
        None,
    )
    .await;
    assert_eq!(searched["events"].as_array().unwrap().len(), 1);
    let wildcard = ok(
        &app,
        "GET",
        &format!("/companies/{alpha}/audit-events?search=%25"),
        &owner,
        None,
    )
    .await;
    assert!(wildcard["events"].as_array().unwrap().is_empty());
    let future = ok(
        &app,
        "GET",
        &format!(
            "/companies/{alpha}/audit-events?from={}",
            encode("2200-01-01T00:00:00+03:00")
        ),
        &owner,
        None,
    )
    .await;
    assert!(future["events"].as_array().unwrap().is_empty());
    let past = ok(
        &app,
        "GET",
        &format!(
            "/companies/{alpha}/audit-events?to={}",
            encode("2000-01-01T00:00:00Z")
        ),
        &owner,
        None,
    )
    .await;
    assert!(past["events"].as_array().unwrap().is_empty());
    for (query, code) in [
        ("from=2026-11-05", "audit_time"),
        ("category=everything", "audit_category"),
        ("cursor=yesterday%7Cnot-a-uuid", "invalid_cursor"),
        ("vertical=north", "invalid_vertical"),
    ] {
        let (status, body) = call(
            &app,
            "GET",
            &format!("/companies/{alpha}/audit-events?{query}"),
            Some(&owner),
            None,
        )
        .await;
        assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY, "{query} {body}");
        assert!(body.contains(code), "{query} {body}");
    }

    // Export is limited by the same filters and is itself recorded.
    let (status, csv) = call(
        &app,
        "GET",
        &format!("/companies/{alpha}/audit-events.csv?category=sales"),
        Some(&owner),
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{csv}");
    let mut lines = csv.lines();
    assert!(
        lines
            .next()
            .unwrap()
            .starts_with("occurred_at_utc,category,event,")
    );
    let rows: Vec<&str> = lines.collect();
    assert!(
        rows.iter()
            .any(|row| row.contains("sales_invoice_cancelled"))
    );
    assert!(rows.iter().all(|row| row.contains(",sales,")));
    let exported = ok(
        &app,
        "GET",
        &format!("/companies/{alpha}/audit-events?category=access&actor=audit.user.owner"),
        &owner,
        None,
    )
    .await;
    let exported = exported["events"].as_array().unwrap();
    assert_eq!(exported.len(), 1);
    assert_eq!(exported[0]["event_type"], "audit_history_exported");
    assert_eq!(
        exported[0]["detail"],
        format!("{} events exported", rows.len())
    );

    // The runtime role can append but never change, remove, or backdate events.
    let event_id = Uuid::parse_str(events[0]["id"].as_str().unwrap()).unwrap();
    for statement in [
        "UPDATE security_audit_events SET detail = 'changed' WHERE id = $1",
        "DELETE FROM security_audit_events WHERE id = $1",
    ] {
        let denied = sqlx::query(statement)
            .bind(event_id)
            .execute(&runtime)
            .await
            .expect_err(statement);
        assert!(
            denied.to_string().contains("permission denied"),
            "{statement}: {denied}"
        );
    }
    let truncate = sqlx::query("TRUNCATE security_audit_events")
        .execute(&runtime)
        .await
        .expect_err("truncate");
    assert!(
        truncate.to_string().contains("permission denied"),
        "{truncate}"
    );
    let stamped: String = sqlx::query_scalar(
        "INSERT INTO security_audit_events (event_type, outcome, actor_user_id, company_id, occurred_at, detail)
         VALUES ('audit_test_backdated', 'success', NULL, $1, '2000-01-01T00:00:00Z', 'backdated')
         RETURNING (occurred_at > now() - interval '1 minute')::text",
    )
    .bind(alpha)
    .fetch_one(&runtime)
    .await
    .unwrap();
    assert_eq!(stamped, "true");

    // Even if UPDATE or DELETE were granted by mistake, the trigger refuses them.
    sqlx::query("GRANT UPDATE, DELETE ON security_audit_events TO zoom_app")
        .execute(&migrator)
        .await
        .unwrap();
    let granted_update =
        sqlx::query("UPDATE security_audit_events SET detail = 'changed' WHERE id = $1")
            .bind(event_id)
            .execute(&runtime)
            .await;
    let granted_delete = sqlx::query("DELETE FROM security_audit_events WHERE id = $1")
        .bind(event_id)
        .execute(&runtime)
        .await;
    sqlx::query("REVOKE UPDATE, DELETE ON security_audit_events FROM zoom_app")
        .execute(&migrator)
        .await
        .unwrap();
    for result in [granted_update, granted_delete] {
        let error = result.expect_err("trigger must refuse");
        assert!(
            error.to_string().contains("audit_events_append_only"),
            "{error}"
        );
    }
    let unchanged: Option<String> =
        sqlx::query_scalar("SELECT detail FROM security_audit_events WHERE id = $1")
            .bind(event_id)
            .fetch_one(&migrator)
            .await
            .unwrap();
    assert_ne!(unchanged.as_deref(), Some("changed"));
}

#[tokio::test]
#[ignore = "requires the migrated zoom_accounting_test database"]
async fn platform_administration_cannot_be_obtained_by_ordinary_users() {
    let _gate = GATE.acquire().await.unwrap();
    let runtime_config = test_config();
    let migrator = migrator_pool();
    let runtime = lazy_pool(&runtime_config);
    reset(&migrator).await;
    create_user(&migrator, "audit.user.platform", PASSWORD, true)
        .await
        .unwrap();
    create_user(&migrator, "audit.user.owner", PASSWORD, false)
        .await
        .unwrap();
    create_company(&migrator, "Test Audit Alpha").await.unwrap();
    grant_membership(
        &migrator,
        "audit.user.owner",
        "Test Audit Alpha",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    let app = app(runtime_config);
    let owner = token(&app, "audit.user.owner").await;
    let platform = token(&app, "audit.user.platform").await;

    // The request body has no way to ask for platform administration.
    for (actor, username) in [
        (&platform, "audit.user.made.by.platform"),
        (&owner, "audit.user.made.by.owner"),
    ] {
        let (status, body) = call(
            &app,
            "POST",
            "/admin/users",
            Some(actor),
            Some(
                &json!({
                    "username": username,
                    "password": "Test-Audit-Created-9",
                    "platform_administrator": true,
                    "is_platform_admin": true
                })
                .to_string(),
            ),
        )
        .await;
        assert!(
            status == StatusCode::OK || status == StatusCode::FORBIDDEN,
            "{status} {body}"
        );
        let platform_flag: Option<bool> =
            sqlx::query_scalar("SELECT is_platform_admin FROM users WHERE username = $1")
                .bind(username)
                .fetch_optional(&migrator)
                .await
                .unwrap();
        assert_ne!(platform_flag, Some(true), "{username}");
    }

    // First-run setup is refused once any user exists.
    let (status, body) = call(
        &app,
        "POST",
        "/setup",
        None,
        Some(
            &json!({"username": "audit.user.setup", "password": "Test-Audit-Setup-9"}).to_string(),
        ),
    )
    .await;
    assert_ne!(status, StatusCode::OK, "{body}");
    let created: i64 =
        sqlx::query_scalar("SELECT count(*) FROM users WHERE username = 'audit.user.setup'")
            .fetch_one(&migrator)
            .await
            .unwrap();
    assert_eq!(created, 0);

    // The runtime role cannot set the flag or grant the platform memberships itself.
    let owner_id: Uuid =
        sqlx::query_scalar("SELECT id FROM users WHERE username = 'audit.user.owner'")
            .fetch_one(&migrator)
            .await
            .unwrap();
    for statement in [
        "UPDATE users SET is_platform_admin = true WHERE id = $1",
        "SELECT ensure_platform_admin_access($1)",
    ] {
        let denied = sqlx::query(statement)
            .bind(owner_id)
            .execute(&runtime)
            .await
            .expect_err(statement);
        assert!(
            denied.to_string().contains("permission denied"),
            "{statement}: {denied}"
        );
    }
    let session: Value =
        serde_json::from_str(&call(&app, "GET", "/session", Some(&owner), None).await.1).unwrap();
    assert_eq!(session["username"], "audit.user.owner");
    assert_eq!(session["platform_administrator"], false);
}

fn organization(name: &str) -> String {
    json!({
        "name": name,
        "is_customer": true,
        "is_supplier": true,
        "billing_address": "Manama",
        "tax_identifier": "",
        "phone": "",
        "email": ""
    })
    .to_string()
}

fn invoice(
    vertical: Uuid,
    customer: &str,
    tax_code: &str,
    revenue: &str,
    price: &str,
    version: Option<i64>,
) -> String {
    let mut body = json!({
        "vertical_id": vertical,
        "organization_id": customer,
        "contact_id": null,
        "document_date": "2026-03-02",
        "secondary_date": "2026-04-01",
        "reference": "AUD-1",
        "description": "Audit invoice",
        "operation_reference": "",
        "lines": [{
            "description": "Service",
            "quantity": "1.0000",
            "unit_price": price,
            "discount_kind": "amount",
            "discount_value": "0.000",
            "tax_code_id": tax_code,
            "revenue_account_id": revenue
        }]
    });
    if let Some(version) = version {
        body["version"] = json!(version);
    }
    body.to_string()
}

async fn account(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    code: &str,
    name: &str,
    category: &str,
) -> String {
    let account_type = match category {
        "revenue" => "income",
        other => other,
    };
    ok(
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
    .await["id"]
        .as_str()
        .unwrap()
        .to_owned()
}

fn encode(value: &str) -> String {
    value
        .bytes()
        .map(|byte| match byte {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'.' | b'_' | b'~' => {
                (byte as char).to_string()
            }
            other => format!("%{other:02X}"),
        })
        .collect()
}

async fn company_id(pool: &PgPool, name: &str) -> Uuid {
    sqlx::query_scalar("SELECT id FROM companies WHERE name = $1")
        .bind(name)
        .fetch_one(pool)
        .await
        .unwrap()
}

async fn ok(app: &axum::Router, method: &str, uri: &str, token: &str, body: Option<&str>) -> Value {
    let (status, body) = call(app, method, uri, Some(token), body).await;
    assert_eq!(status, StatusCode::OK, "{method} {uri} {body}");
    serde_json::from_str(&body).unwrap()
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
        "DELETE FROM sales_invoices WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Audit %')",
        "DELETE FROM journals WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Audit %')",
        "DELETE FROM security_audit_events WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Audit %')",
        "DELETE FROM security_audit_events WHERE actor_user_id IN (SELECT id FROM users WHERE username LIKE 'audit.user.%') OR target_user_id IN (SELECT id FROM users WHERE username LIKE 'audit.user.%')",
        "DELETE FROM membership_verticals WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Audit %')",
        "DELETE FROM company_memberships WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Audit %')",
        "DELETE FROM company_memberships WHERE user_id IN (SELECT id FROM users WHERE username LIKE 'audit.user.%')",
        "DELETE FROM business_verticals WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Audit %')",
        "DELETE FROM companies WHERE name LIKE 'Test Audit %'",
        "DELETE FROM users WHERE username LIKE 'audit.user.%'",
    ] {
        sqlx::query(statement).execute(pool).await.unwrap();
    }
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
    (status, String::from_utf8_lossy(&bytes).into_owned())
}
