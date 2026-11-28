use std::sync::{Arc, Mutex};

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
    lazy_pool,
};

const ADMIN_PASSWORD: &str = "Test-Removal-Admin-1";
const VIEWER_PASSWORD: &str = "Test-Removal-Viewer-1";
const LIMITED_PASSWORD: &str = "Test-Removal-Limited-1";

static GATE: Semaphore = Semaphore::const_new(1);
static TEST_VERTICAL: Mutex<String> = Mutex::new(String::new());

fn vertical() -> String {
    TEST_VERTICAL.lock().unwrap().clone()
}

#[tokio::test]
#[ignore]
async fn record_removal_keeps_history_and_balances() {
    let _permit = GATE.acquire().await.unwrap();
    let runtime = test_config();
    let migrator = migrator_pool();
    reset(&migrator).await;
    create_user(&migrator, "removal.admin", ADMIN_PASSWORD, false)
        .await
        .unwrap();
    create_user(&migrator, "removal.viewer", VIEWER_PASSWORD, false)
        .await
        .unwrap();
    create_user(&migrator, "removal.limited", LIMITED_PASSWORD, false)
        .await
        .unwrap();
    create_company(&migrator, "Test Removal Primary")
        .await
        .unwrap();
    grant_membership(
        &migrator,
        "removal.admin",
        "Test Removal Primary",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    grant_membership(
        &migrator,
        "removal.viewer",
        "Test Removal Primary",
        "viewer",
        &VerticalGrant::All,
    )
    .await
    .unwrap();

    let app = app(runtime);
    let admin = token(&app, "removal.admin", ADMIN_PASSWORD).await;
    let viewer = token(&app, "removal.viewer", VIEWER_PASSWORD).await;
    let company = company_id(&migrator, "Test Removal Primary").await;
    prepare(&app, &migrator, &admin, company).await;
    let events = vertical();
    let other: Uuid = sqlx::query_scalar(
        "INSERT INTO business_verticals (company_id, code, name)
         VALUES ($1, 'OTH', 'Other vertical') RETURNING id",
    )
    .bind(company)
    .fetch_one(&migrator)
    .await
    .unwrap();
    grant_membership(
        &migrator,
        "removal.limited",
        "Test Removal Primary",
        "accountant",
        &VerticalGrant::Selected(vec!["EVN".to_owned()]),
    )
    .await
    .unwrap();

    let unused = party(&app, &admin, company, "Unused Party", false, "").await;
    let removed = act(
        &app,
        &admin,
        company,
        "organization",
        &[&unused],
        "delete",
        "",
        "",
        "remove-unused-party",
    )
    .await;
    assert_eq!(removed["results"][0]["status"], "done", "{removed}");
    let gone = call(
        &app,
        "GET",
        &format!("/companies/{company}/organizations/{unused}"),
        Some(&admin),
        None,
    )
    .await;
    assert_eq!(gone.0, StatusCode::NOT_FOUND);

    let customer = party(
        &app,
        &admin,
        company,
        "Historical Customer",
        false,
        "17001111",
    )
    .await;
    let invoice = draft_invoice(&app, &admin, company, &customer, "History").await;
    let issued = ok(
        &app,
        "POST",
        &format!("/companies/{company}/invoices/{invoice}/issue"),
        &admin,
        Some(&json!({"version": 1, "idempotency_key": "issue-history"}).to_string()),
    )
    .await;
    assert_eq!(issued["state"], "issued");
    let archived = act(
        &app,
        &admin,
        company,
        "organization",
        &[&customer],
        "archive",
        "",
        "",
        "archive-used-party",
    )
    .await;
    assert_eq!(archived["results"][0]["status"], "done", "{archived}");
    let still = ok(
        &app,
        "GET",
        &format!("/companies/{company}/invoices/{invoice}"),
        &admin,
        None,
    )
    .await;
    assert_eq!(still["customer_name"], "Historical Customer");
    assert_eq!(still["state"], "issued");
    let restored = act(
        &app,
        &admin,
        company,
        "organization",
        &[&customer],
        "restore",
        "",
        "",
        "restore-used-party",
    )
    .await;
    assert_eq!(restored["results"][0]["status"], "done", "{restored}");

    let draft = draft_invoice(&app, &admin, company, &customer, "Draft only").await;
    let cancelled = act(
        &app,
        &admin,
        company,
        "sales_invoice",
        &[&draft],
        "cancel",
        "",
        "",
        "cancel-draft-invoice",
    )
    .await;
    assert_eq!(cancelled["results"][0]["status"], "done", "{cancelled}");

    let supplier = party(&app, &admin, company, "Draft Supplier", true, "").await;
    let bill = ok(
        &app,
        "POST",
        &format!("/companies/{company}/bills"),
        &admin,
        Some(&bill(&supplier, "2026-04-02", "DRAFT-BILL")),
    )
    .await;
    let bill_id = bill["id"].as_str().unwrap().to_owned();
    let bill_cancelled = act(
        &app,
        &admin,
        company,
        "supplier_bill",
        &[&bill_id],
        "cancel",
        "",
        "",
        "cancel-draft-bill",
    )
    .await;
    assert_eq!(
        bill_cancelled["results"][0]["status"], "done",
        "{bill_cancelled}"
    );

    let expense = ok(
        &app,
        "POST",
        &format!("/companies/{company}/expenses"),
        &admin,
        Some(&expense_body(&supplier, &events, "Draft expense", false)),
    )
    .await;
    let expense_id = expense["id"].as_str().unwrap().to_owned();
    let expense_cancelled = act(
        &app,
        &admin,
        company,
        "direct_expense",
        &[&expense_id],
        "cancel",
        "",
        "",
        "cancel-draft-expense",
    )
    .await;
    assert_eq!(
        expense_cancelled["results"][0]["status"], "done",
        "{expense_cancelled}"
    );

    let spare = party(&app, &admin, company, "Spare Party", false, "").await;
    let mixed = act(
        &app,
        &admin,
        company,
        "organization",
        &[&spare, &customer],
        "delete",
        "",
        "",
        "mixed-delete",
    )
    .await;
    let statuses: Vec<_> = mixed["results"]
        .as_array()
        .unwrap()
        .iter()
        .map(|row| row["status"].as_str().unwrap())
        .collect();
    assert!(statuses.contains(&"done"), "{mixed}");
    assert!(statuses.contains(&"blocked"), "{mixed}");

    let denied = call(
        &app,
        "POST",
        &format!("/companies/{company}/record-actions"),
        Some(&viewer),
        Some(
            &json!({
                "kind": "organization",
                "ids": [spare],
                "action": "delete",
                "reason": "",
                "accounting_date": "",
                "idempotency_key": "viewer-denied"
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(denied.0, StatusCode::FORBIDDEN, "{}", denied.1);

    let hidden_invoice = draft_invoice(&app, &admin, company, &customer, "Other vertical").await;
    sqlx::query("UPDATE sales_invoices SET vertical_id = $2 WHERE id = $1")
        .bind(Uuid::parse_str(&hidden_invoice).unwrap())
        .bind(other)
        .execute(&migrator)
        .await
        .unwrap();
    let limited = token(&app, "removal.limited", LIMITED_PASSWORD).await;
    let hidden = ok(
        &app,
        "POST",
        &format!("/companies/{company}/record-actions/preview"),
        &limited,
        Some(&json!({"kind": "sales_invoice", "ids": [hidden_invoice]}).to_string()),
    )
    .await;
    assert_eq!(hidden["items"][0]["action"], "hidden", "{hidden}");

    let race_id = draft_invoice(&app, &admin, company, &customer, "Race").await;
    let race_row = ok(
        &app,
        "GET",
        &format!("/companies/{company}/invoices/{race_id}"),
        &admin,
        None,
    )
    .await;
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/invoices/{race_id}/issue"),
        &admin,
        Some(&json!({"version": race_row["version"], "idempotency_key": "issue-race"}).to_string()),
    )
    .await;
    let raced = act(
        &app,
        &admin,
        company,
        "sales_invoice",
        &[&race_id],
        "cancel",
        "",
        "",
        "race-cancel",
    )
    .await;
    assert_eq!(raced["results"][0]["status"], "blocked", "{raced}");
    let replay = act(
        &app,
        &admin,
        company,
        "sales_invoice",
        &[&race_id],
        "cancel",
        "",
        "",
        "race-cancel",
    )
    .await;
    assert_eq!(replay, raced);

    let credited = act(
        &app,
        &admin,
        company,
        "sales_invoice",
        &[&invoice],
        "credit",
        "Customer returned the supply",
        "2026-04-08",
        "credit-history",
    )
    .await;
    assert_eq!(credited["results"][0]["status"], "done", "{credited}");
    let credited_again = act(
        &app,
        &admin,
        company,
        "sales_invoice",
        &[&invoice],
        "credit",
        "Customer returned the supply",
        "2026-04-08",
        "credit-history",
    )
    .await;
    assert_eq!(credited_again, credited);
    let after_credit = ok(
        &app,
        "GET",
        &format!("/companies/{company}/invoices/{invoice}"),
        &admin,
        None,
    )
    .await;
    assert_eq!(after_credit["outstanding"], "0.000");
    assert_balanced(&migrator, company).await;

    let fx_bill = ok(
        &app,
        "POST",
        &format!("/companies/{company}/bills"),
        &admin,
        Some(
            &json!({
                "organization_id": supplier,
                "vertical_id": events,
                "bill_date": "2026-04-01",
                "supply_date": "2026-04-01",
                "due_date": "2026-04-01",
                "supplier_document_number": "USD-1",
                "description": "Foreign bill",
                "currency_code": "USD",
                "accounting_rate": "0.376000",
                "vat_rate": "0.376000",
                "rate_date": "2026-04-01",
                "rate_source": "Documented supplier quote",
                "rate_note": "Test quote",
                "lines": [{
                    "description": "Goods",
                    "quantity": "1",
                    "unit_price": "100.00",
                    "discount_kind": "percent",
                    "discount_value": "0",
                    "tax_code_id": tax_id(),
                    "account_id": cost_id(),
                    "classification": "expense",
                    "recoverable": true
                }]
            })
            .to_string(),
        ),
    )
    .await;
    let fx_bill_id = fx_bill["id"].as_str().unwrap();
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/bills/{fx_bill_id}/post"),
        &admin,
        Some(
            &json!({"version": fx_bill["version"], "idempotency_key": "post-fx-bill"}).to_string(),
        ),
    )
    .await;
    let payment = ok(
        &app,
        "POST",
        &format!("/companies/{company}/supplier-payments"),
        &admin,
        Some(
            &json!({
                "organization_id": supplier,
                "vertical_id": events,
                "payment_date": "2026-04-03",
                "cash_account_id": cash_id(),
                "amount": "41.800",
                "reference": "USD-PAY",
                "description": "Foreign supplier payment",
                "liability_role": "accounts_payable",
                "idempotency_key": "usd-pay-01",
                "settlement_rate": "0.380000",
                "settlement_rate_date": "2026-04-03",
                "settlement_rate_source": "Documented settlement quote",
                "settlement_rate_note": "Cash paid above the bill rate",
                "allocations": [{
                    "target_id": fx_bill_id,
                    "target_kind": "supplier_bill",
                    "amount": "41.800",
                    "foreign_amount": "110.00"
                }]
            })
            .to_string(),
        ),
    )
    .await;
    let payment_id = payment["id"].as_str().unwrap().to_owned();
    let reversed = act(
        &app,
        &admin,
        company,
        "supplier_payment",
        &[&payment_id],
        "reverse",
        "Payment sent in error",
        "2026-04-09",
        "reverse-fx-payment",
    )
    .await;
    assert_eq!(reversed["results"][0]["status"], "done", "{reversed}");
    let bill_after = ok(
        &app,
        "GET",
        &format!("/companies/{company}/bills/{fx_bill_id}"),
        &admin,
        None,
    )
    .await;
    assert_ne!(bill_after["outstanding"], "0.000");
    assert_balanced(&migrator, company).await;

    let paid_expense = ok(
        &app,
        "POST",
        &format!("/companies/{company}/expenses"),
        &admin,
        Some(&expense_body(
            &supplier,
            &events,
            "Paid foreign expense",
            true,
        )),
    )
    .await;
    let paid_id = paid_expense["id"].as_str().unwrap().to_owned();
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/expenses/{paid_id}/post"),
        &admin,
        Some(
            &json!({"version": paid_expense["version"], "idempotency_key": "post-fx-expense"})
                .to_string(),
        ),
    )
    .await;
    let expense_reversed = act(
        &app,
        &admin,
        company,
        "direct_expense",
        &[&paid_id],
        "reverse",
        "Expense recorded twice",
        "2026-04-10",
        "reverse-fx-expense",
    )
    .await;
    assert_eq!(
        expense_reversed["results"][0]["status"], "done",
        "{expense_reversed}"
    );
    assert_balanced(&migrator, company).await;

    shared_file(&migrator, company, &customer, &supplier).await;
    let links: Vec<Uuid> = sqlx::query_scalar(
        "SELECT id FROM asset_document_links WHERE company_id = $1 ORDER BY created_at",
    )
    .bind(company)
    .fetch_all(&migrator)
    .await
    .unwrap();
    let unlinked = act(
        &app,
        &admin,
        company,
        "document_link",
        &[&links[0].to_string()],
        "unlink",
        "",
        "",
        "unlink-one",
    )
    .await;
    assert_eq!(unlinked["results"][0]["status"], "done", "{unlinked}");
    let remaining: i64 =
        sqlx::query_scalar("SELECT COUNT(*) FROM asset_documents WHERE company_id = $1")
            .bind(company)
            .fetch_one(&migrator)
            .await
            .unwrap();
    let links_left: i64 =
        sqlx::query_scalar("SELECT COUNT(*) FROM asset_document_links WHERE company_id = $1")
            .bind(company)
            .fetch_one(&migrator)
            .await
            .unwrap();
    assert_eq!(remaining, 1);
    assert_eq!(links_left, 1);

    let archived_contact = party(&app, &admin, company, "Owned Contact", false, "17990001").await;
    let first_cr: Uuid = sqlx::query_scalar(
        "INSERT INTO company_registrations (company_id, cr_number, legal_name)
         VALUES ($1, '100-1', 'First CR') RETURNING id",
    )
    .bind(company)
    .fetch_one(&migrator)
    .await
    .unwrap();
    let second_cr: Uuid = sqlx::query_scalar(
        "INSERT INTO company_registrations (company_id, cr_number, legal_name)
         VALUES ($1, '100-2', 'Second CR') RETURNING id",
    )
    .bind(company)
    .fetch_one(&migrator)
    .await
    .unwrap();
    sqlx::query("UPDATE organizations SET owning_registration_id = $2 WHERE id = $1")
        .bind(Uuid::parse_str(&archived_contact).unwrap())
        .bind(first_cr)
        .execute(&migrator)
        .await
        .unwrap();
    act(
        &app,
        &admin,
        company,
        "organization",
        &[&archived_contact],
        "archive",
        "",
        "",
        "archive-owned",
    )
    .await;
    let bypass = call(
        &app,
        "POST",
        &format!("/companies/{company}/organizations"),
        Some(&admin),
        Some(
            &json!({
                "name": "Owned Contact Copy",
                "is_customer": true,
                "is_supplier": false,
                "billing_address": "Manama",
                "tax_identifier": "",
                "phone": "17990001",
                "email": "",
                "owning_registration_id": second_cr
            })
            .to_string(),
        ),
    )
    .await;
    assert_ne!(bypass.0, StatusCode::OK, "{}", bypass.1);
    assert!(
        bypass.1.contains("owning_cr_conflict") || bypass.1.contains("party"),
        "{}",
        bypass.1
    );
}

static TAX: Mutex<String> = Mutex::new(String::new());
static COST: Mutex<String> = Mutex::new(String::new());
static CASH: Mutex<String> = Mutex::new(String::new());
static RUNNING: Mutex<String> = Mutex::new(String::new());
static REVENUE: Mutex<String> = Mutex::new(String::new());

fn tax_id() -> String {
    TAX.lock().unwrap().clone()
}
fn cost_id() -> String {
    COST.lock().unwrap().clone()
}
fn cash_id() -> String {
    CASH.lock().unwrap().clone()
}

async fn prepare(app: &axum::Router, migrator: &PgPool, admin: &str, company: Uuid) {
    ok(
        app,
        "POST",
        &format!("/companies/{company}/accounting-settings"),
        admin,
        None,
    )
    .await;
    ok(
        app,
        "PUT",
        &format!("/companies/{company}/accounting-profile"),
        admin,
        Some(
            &json!({
                "legal_name": "Removal Test W.L.L.",
                "address": "Manama",
                "tax_identifier": "220000111",
                "phone": "17000011",
                "email": "accounts@removal.test"
            })
            .to_string(),
        ),
    )
    .await;
    ok(
        app,
        "POST",
        &format!("/companies/{company}/fiscal-periods"),
        admin,
        Some(
            &json!({"name": "2026", "starts_on": "2026-01-01", "ends_on": "2026-12-31"})
                .to_string(),
        ),
    )
    .await;
    let cash = account(app, admin, company, "1000", "Cash", "asset", "asset").await;
    let receivable = account(app, admin, company, "1200", "Receivable", "asset", "asset").await;
    let input_vat = account(app, admin, company, "1300", "Input VAT", "asset", "asset").await;
    let output_vat = account(
        app,
        admin,
        company,
        "2100",
        "Output VAT",
        "liability",
        "liability",
    )
    .await;
    let payable = account(
        app,
        admin,
        company,
        "2000",
        "Payable",
        "liability",
        "liability",
    )
    .await;
    let equity = account(app, admin, company, "3900", "Equity", "equity", "equity").await;
    let revenue = account(app, admin, company, "4000", "Sales", "income", "revenue").await;
    let cost = account(
        app,
        admin,
        company,
        "5000",
        "Cost",
        "expense",
        "cost_of_sales",
    )
    .await;
    let running = account(
        app,
        admin,
        company,
        "6000",
        "Running",
        "expense",
        "operating_expense",
    )
    .await;
    let gain = account(
        app,
        admin,
        company,
        "4900",
        "Exchange gain",
        "income",
        "revenue",
    )
    .await;
    let loss = account(
        app,
        admin,
        company,
        "6900",
        "Exchange loss",
        "expense",
        "other_expense",
    )
    .await;
    sqlx::query("UPDATE accounting_accounts SET is_cash_equivalent = true WHERE id = $1")
        .bind(Uuid::parse_str(&cash).unwrap())
        .execute(migrator)
        .await
        .unwrap();
    ok(
        app,
        "PUT",
        &format!("/companies/{company}/fx-accounts"),
        admin,
        Some(&json!({"gain_account_id": gain, "loss_account_id": loss}).to_string()),
    )
    .await;
    map_control(app, admin, company, "default_cash", &cash).await;
    map_control(app, admin, company, "accounts_receivable", &receivable).await;
    map_control(app, admin, company, "vat_input", &input_vat).await;
    map_control(app, admin, company, "vat_output", &output_vat).await;
    map_control(app, admin, company, "accounts_payable", &payable).await;
    map_control(app, admin, company, "opening_balance_equity", &equity).await;
    let events: Uuid = sqlx::query_scalar(
        "INSERT INTO business_verticals (company_id, code, name) VALUES ($1, 'EVN', 'Zoom Events') RETURNING id",
    )
    .bind(company)
    .fetch_one(migrator)
    .await
    .unwrap();
    *TEST_VERTICAL.lock().unwrap() = events.to_string();
    sqlx::query(
        "SELECT initialize_reference_series($1, NULL, $2, false, 'JNL', 1, 'Test journal series')",
    )
    .bind(company)
    .bind(events)
    .execute(migrator)
    .await
    .unwrap();
    for (kind, prefix) in [
        ("quotation", "Q"),
        ("invoice", "INV"),
        ("receipt", "RCT"),
        ("bill", "BILL"),
        ("payment", "PAY"),
        ("expense", "EXP"),
        ("customer_credit", "CCN"),
        ("supplier_credit", "SCN"),
    ] {
        ok(
            app,
            "PUT",
            &format!("/companies/{company}/document-sequences"),
            admin,
            Some(&json!({"document_kind": kind, "prefix": prefix, "next_number": 1}).to_string()),
        )
        .await;
    }
    let plain = ok(
        app,
        "POST",
        &format!("/companies/{company}/tax-codes"),
        admin,
        Some(
            &json!({
                "code": "OUT",
                "name": "Out of scope",
                "treatment": "out_of_scope",
                "rate": "0.000",
                "output_account_id": null
            })
            .to_string(),
        ),
    )
    .await;
    let standard = ok(
        app,
        "POST",
        &format!("/companies/{company}/tax-codes"),
        admin,
        Some(
            &json!({
                "code": "STD10",
                "name": "Standard 10",
                "treatment": "standard",
                "rate": "10.000",
                "output_account_id": output_vat,
                "input_account_id": input_vat
            })
            .to_string(),
        ),
    )
    .await;
    *TAX.lock().unwrap() = standard["id"].as_str().unwrap().to_owned();
    *COST.lock().unwrap() = cost;
    *CASH.lock().unwrap() = cash;
    *RUNNING.lock().unwrap() = running;
    *REVENUE.lock().unwrap() = revenue;
    let _ = plain;
}

async fn draft_invoice(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    customer: &str,
    description: &str,
) -> String {
    let created = ok(
        app,
        "POST",
        &format!("/companies/{company}/invoices"),
        token,
        Some(
            &json!({
                "organization_id": customer,
                "document_date": "2026-04-04",
                "secondary_date": "2026-04-18",
                "reference": description,
                "description": description,
                "operation_reference": "",
                "vertical_id": vertical(),
                "lines": [{
                    "description": description,
                    "quantity": "1.0000",
                    "unit_price": "25.000",
                    "discount_kind": "amount",
                    "discount_value": "0.000",
                    "tax_code_id": tax_id(),
                    "revenue_account_id": REVENUE.lock().unwrap().clone()
                }]
            })
            .to_string(),
        ),
    )
    .await;
    created["id"].as_str().unwrap().to_owned()
}

fn bill(supplier: &str, date: &str, number: &str) -> String {
    json!({
        "organization_id": supplier,
        "vertical_id": vertical(),
        "bill_date": date,
        "supply_date": date,
        "due_date": date,
        "supplier_document_number": number,
        "description": number,
        "lines": [{
            "description": number,
            "quantity": "1",
            "unit_price": "10.000",
            "discount_kind": "amount",
            "discount_value": "0.000",
            "tax_code_id": tax_id(),
            "account_id": cost_id(),
            "classification": "expense",
            "recoverable": true
        }]
    })
    .to_string()
}

fn expense_body(supplier: &str, events: &str, description: &str, foreign: bool) -> String {
    let mut body = json!({
        "organization_id": supplier,
        "vertical_id": events,
        "settlement": "paid",
        "expense_date": "2026-04-06",
        "cash_account_id": cash_id(),
        "description": description,
        "lines": [{
            "description": description,
            "quantity": "1",
            "unit_price": "10.000",
            "discount_kind": "percent",
            "discount_value": "0",
            "tax_code_id": tax_id(),
            "account_id": RUNNING.lock().unwrap().clone(),
            "classification": "expense",
            "recoverable": false
        }]
    });
    if foreign {
        body["currency_code"] = json!("USD");
        body["accounting_rate"] = json!("0.376000");
        body["rate_date"] = json!("2026-04-06");
        body["rate_source"] = json!("Documented expense quote");
        body["rate_note"] = json!("Accounting rate");
        body["settlement_rate"] = json!("0.380000");
        body["settlement_rate_date"] = json!("2026-04-06");
        body["settlement_rate_source"] = json!("Bank debit advice");
        body["settlement_rate_note"] = json!("Actual dinars paid");
        body["lines"][0]["unit_price"] = json!("100.00");
    }
    body.to_string()
}

async fn shared_file(pool: &PgPool, company: Uuid, first: &str, second: &str) {
    let kind: Uuid = sqlx::query_scalar(
        "INSERT INTO asset_document_types (company_id, code, name, applies_to)
         VALUES ($1, 'NOTE', 'Note', 'asset') RETURNING id",
    )
    .bind(company)
    .fetch_one(pool)
    .await
    .unwrap();
    let document: Uuid = sqlx::query_scalar(
        "INSERT INTO asset_documents (company_id, document_type_id, title, reference_number, company_scope)
         VALUES ($1, $2, 'Shared file', 'FILE-1', true) RETURNING id",
    )
    .bind(company)
    .bind(kind)
    .fetch_one(pool)
    .await
    .unwrap();
    for party in [first, second] {
        sqlx::query(
            "INSERT INTO asset_document_links (company_id, document_id, record_kind, record_id)
             VALUES ($1, $2, 'organization', $3)",
        )
        .bind(company)
        .bind(document)
        .bind(Uuid::parse_str(party).unwrap())
        .execute(pool)
        .await
        .unwrap();
    }
}

async fn act(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    kind: &str,
    ids: &[&str],
    action: &str,
    reason: &str,
    date: &str,
    key: &str,
) -> Value {
    ok(
        app,
        "POST",
        &format!("/companies/{company}/record-actions"),
        token,
        Some(
            &json!({
                "kind": kind,
                "ids": ids,
                "action": action,
                "reason": reason,
                "accounting_date": date,
                "idempotency_key": key
            })
            .to_string(),
        ),
    )
    .await
}

async fn party(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    name: &str,
    supplier: bool,
    phone: &str,
) -> String {
    let created = ok(
        app,
        "POST",
        &format!("/companies/{company}/organizations"),
        token,
        Some(
            &json!({
                "name": name,
                "is_customer": !supplier,
                "is_supplier": supplier,
                "billing_address": "Manama",
                "tax_identifier": "",
                "phone": phone,
                "email": ""
            })
            .to_string(),
        ),
    )
    .await;
    created["id"].as_str().unwrap().to_owned()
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

async fn map_control(app: &axum::Router, token: &str, company: Uuid, role: &str, account_id: &str) {
    ok(
        app,
        "PUT",
        &format!("/companies/{company}/control-accounts"),
        token,
        Some(&json!({"role": role, "account_id": account_id}).to_string()),
    )
    .await;
}

async fn assert_balanced(pool: &PgPool, company: Uuid) {
    let balanced: bool = sqlx::query_scalar(
        "SELECT COALESCE(SUM(debit), 0) = COALESCE(SUM(credit), 0)
         FROM journal_lines l JOIN journals j ON j.id = l.journal_id
         WHERE j.company_id = $1 AND j.state = 'posted'",
    )
    .bind(company)
    .fetch_one(pool)
    .await
    .unwrap();
    assert!(balanced);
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
    let mut tx = pool.begin().await.unwrap();
    for statement in [
        "DELETE FROM receipt_allocations WHERE company_id IN (SELECT id FROM companies WHERE name = 'Test Removal Primary')",
        "DELETE FROM customer_receipts WHERE company_id IN (SELECT id FROM companies WHERE name = 'Test Removal Primary')",
        "DELETE FROM supplier_payment_allocations WHERE company_id IN (SELECT id FROM companies WHERE name = 'Test Removal Primary')",
        "DELETE FROM supplier_payments WHERE company_id IN (SELECT id FROM companies WHERE name = 'Test Removal Primary')",
        "DELETE FROM customer_credit_allocations WHERE company_id IN (SELECT id FROM companies WHERE name = 'Test Removal Primary')",
        "DELETE FROM customer_corrections WHERE company_id IN (SELECT id FROM companies WHERE name = 'Test Removal Primary')",
        "DELETE FROM supplier_credit_allocations WHERE company_id IN (SELECT id FROM companies WHERE name = 'Test Removal Primary')",
        "DELETE FROM supplier_corrections WHERE company_id IN (SELECT id FROM companies WHERE name = 'Test Removal Primary')",
        "DELETE FROM direct_expenses WHERE company_id IN (SELECT id FROM companies WHERE name = 'Test Removal Primary')",
        "DELETE FROM supplier_bills WHERE company_id IN (SELECT id FROM companies WHERE name = 'Test Removal Primary')",
        "DELETE FROM sales_invoices WHERE company_id IN (SELECT id FROM companies WHERE name = 'Test Removal Primary')",
        "DELETE FROM journals WHERE company_id IN (SELECT id FROM companies WHERE name = 'Test Removal Primary')",
        "DELETE FROM companies WHERE name = 'Test Removal Primary'",
    ] {
        sqlx::query(statement).execute(&mut *tx).await.unwrap();
    }
    tx.commit().await.unwrap();
    for username in ["removal.admin", "removal.viewer", "removal.limited"] {
        sqlx::query("DELETE FROM users WHERE username = $1")
            .bind(username)
            .execute(pool)
            .await
            .unwrap();
    }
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
    let mut request = Request::builder()
        .method(method)
        .uri(uri)
        .header("content-type", "application/json");
    if let Some(token) = token {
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
