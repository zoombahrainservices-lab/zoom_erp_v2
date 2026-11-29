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

const ADMIN_PASSWORD: &str = "Test-Purchases-Admin-1";

static GATE: Semaphore = Semaphore::const_new(1);
static TEST_VERTICAL: Mutex<String> = Mutex::new(String::new());

fn numbered_vertical() -> String {
    TEST_VERTICAL.lock().unwrap().clone()
}

#[tokio::test]
#[ignore]
async fn supplier_bills_payments_and_statements_post_once() {
    let _permit = GATE.acquire().await.unwrap();
    let runtime = test_config();
    let migrator = migrator_pool();
    reset(&migrator).await;
    create_user(&migrator, "purchase.user.admin", ADMIN_PASSWORD, false)
        .await
        .unwrap();
    create_company(&migrator, "Test Purchases Primary")
        .await
        .unwrap();
    grant_membership(
        &migrator,
        "purchase.user.admin",
        "Test Purchases Primary",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();

    let app = app(runtime);
    let admin = token(&app, "purchase.user.admin", ADMIN_PASSWORD).await;
    let company = company_id(&migrator, "Test Purchases Primary").await;
    let today: String = sqlx::query_scalar("SELECT CURRENT_DATE::text")
        .fetch_one(&migrator)
        .await
        .unwrap();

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
        "PUT",
        &format!("/companies/{company}/accounting-profile"),
        &admin,
        Some(
            &json!({
                "legal_name": "Purchase Test W.L.L.",
                "address": "Manama",
                "tax_identifier": "220000099",
                "phone": "17000099",
                "email": "accounts@purchase.test"
            })
            .to_string(),
        ),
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
    let cash = account(&app, &admin, company, "1000", "Cash", "asset", "asset").await;
    let input_vat = account(&app, &admin, company, "1300", "Input VAT", "asset", "asset").await;
    let output_vat = account(
        &app,
        &admin,
        company,
        "2100",
        "Output VAT",
        "liability",
        "liability",
    )
    .await;
    let payable = account(
        &app,
        &admin,
        company,
        "2000",
        "Accounts payable",
        "liability",
        "liability",
    )
    .await;
    let employee = account(
        &app,
        &admin,
        company,
        "2050",
        "Employee reimbursements",
        "liability",
        "liability",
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
    let cost = account(
        &app,
        &admin,
        company,
        "5000",
        "Cost of sales",
        "expense",
        "cost_of_sales",
    )
    .await;
    let running = account(
        &app,
        &admin,
        company,
        "6000",
        "Operating expense",
        "expense",
        "operating_expense",
    )
    .await;
    let stock = account(
        &app,
        &admin,
        company,
        "1400",
        "Inventory",
        "asset",
        "inventory",
    )
    .await;
    map_control(&app, &admin, company, "default_cash", &cash).await;
    map_control(&app, &admin, company, "vat_input", &input_vat).await;
    map_control(&app, &admin, company, "vat_output", &output_vat).await;
    map_control(&app, &admin, company, "accounts_payable", &payable).await;
    map_control(&app, &admin, company, "employee_reimbursements", &employee).await;
    map_control(&app, &admin, company, "opening_balance_equity", &equity).await;
    let events: Uuid = sqlx::query_scalar(
        "INSERT INTO business_verticals (company_id, code, name)
         VALUES ($1, 'EVN', 'Zoom Events')
         RETURNING id",
    )
    .bind(company)
    .fetch_one(&migrator)
    .await
    .unwrap();
    *TEST_VERTICAL.lock().unwrap() = events.to_string();
    sqlx::query(
        "SELECT initialize_reference_series($1, NULL, $2, false, 'JNL', 1, 'Test journal series')",
    )
    .bind(company)
    .bind(events)
    .execute(&migrator)
    .await
    .unwrap();
    for (kind, prefix) in [
        ("bill", "BILL"),
        ("payment", "PAY"),
        ("expense", "EXP"),
        ("payable_opening", "POB"),
    ] {
        ok(
            &app,
            "PUT",
            &format!("/companies/{company}/document-sequences"),
            &admin,
            Some(&json!({"document_kind": kind, "prefix": prefix, "next_number": 1}).to_string()),
        )
        .await;
    }
    let standard = ok(
        &app,
        "POST",
        &format!("/companies/{company}/tax-codes"),
        &admin,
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
    let plain = ok(
        &app,
        "POST",
        &format!("/companies/{company}/tax-codes"),
        &admin,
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
    let supplier = party(&app, &admin, company, "Harbour Supplies", true).await;
    let rejected_account = call(
        &app,
        "POST",
        &format!("/companies/{company}/bills"),
        Some(&admin),
        Some(&bill(
            &supplier,
            &today,
            "VAT-ACCOUNT",
            plain["id"].as_str().unwrap(),
            &output_vat,
            "inventory",
            false,
            "10.000",
        )),
    )
    .await;
    assert_eq!(
        rejected_account.0,
        StatusCode::UNPROCESSABLE_ENTITY,
        "{}",
        rejected_account.1
    );
    assert!(
        rejected_account.1.contains("purchase_account"),
        "{}",
        rejected_account.1
    );
    assert!(
        rejected_account.1.contains("lines[0].account_id"),
        "{}",
        rejected_account.1
    );
    let missing_reference = call(
        &app,
        "POST",
        &format!("/companies/{company}/bills"),
        Some(&admin),
        Some(&bill(
            &supplier,
            &today,
            "",
            plain["id"].as_str().unwrap(),
            &cost,
            "expense",
            false,
            "10.000",
        )),
    )
    .await;
    assert_eq!(
        missing_reference.0,
        StatusCode::UNPROCESSABLE_ENTITY,
        "{}",
        missing_reference.1
    );
    assert!(
        missing_reference.1.contains("supplier_document_number"),
        "{}",
        missing_reference.1
    );
    let cleared = ok(
        &app,
        "POST",
        &format!("/companies/{company}/bills"),
        &admin,
        Some(&bill(
            &supplier,
            &today,
            "CLEAR-RECOVERY",
            plain["id"].as_str().unwrap(),
            &stock,
            "inventory",
            true,
            "10.000",
        )),
    )
    .await;
    assert_eq!(cleared["lines"][0]["recoverable"], false);
    ok(
        &app,
        "POST",
        &format!(
            "/companies/{company}/bills/{}/cancel",
            cleared["id"].as_str().unwrap()
        ),
        &admin,
        Some(&json!({"version": cleared["version"]}).to_string()),
    )
    .await;
    let other = party(&app, &admin, company, "Other Supplier", true).await;
    let staff = party(&app, &admin, company, "Nora Employee", true).await;
    let standard_id = standard["id"].as_str().unwrap();
    let plain_id = plain["id"].as_str().unwrap();

    let draft = ok(
        &app,
        "POST",
        &format!("/companies/{company}/bills"),
        &admin,
        Some(&bill(
            &supplier,
            &today,
            "SUP-1",
            standard_id,
            &cost,
            "expense",
            true,
            "100.000",
        )),
    )
    .await;
    let bill_id = draft["id"].as_str().unwrap();
    assert_eq!(draft["state"], "draft");
    assert_eq!(draft["total"], "110.000");
    let posted = ok(
        &app,
        "POST",
        &format!("/companies/{company}/bills/{bill_id}/post"),
        &admin,
        Some(&json!({"version": draft["version"], "idempotency_key": "bill-post-1"}).to_string()),
    )
    .await;
    let retried = ok(
        &app,
        "POST",
        &format!("/companies/{company}/bills/{bill_id}/post"),
        &admin,
        Some(&json!({"version": draft["version"], "idempotency_key": "bill-post-1"}).to_string()),
    )
    .await;
    assert_eq!(posted["journal_id"], retried["journal_id"]);
    assert!(draft["document_number"].is_null(), "{draft}");
    assert_eq!(posted["state"], "posted");
    assert_eq!(posted["document_number"], "ZGC-EVN-BIL-2026-000001");
    assert_eq!(posted["journal_reference"], "ZGC-EVN-JNL-2026-000001");
    assert_eq!(retried["document_number"], posted["document_number"]);
    assert_eq!(retried["journal_reference"], posted["journal_reference"]);
    assert_eq!(posted_journals(&migrator, company).await, 1);
    expect_balance(&app, &admin, company, &today, "5000", "100.000", "0.000").await;
    expect_balance(&app, &admin, company, &today, "1300", "10.000", "0.000").await;
    expect_balance(&app, &admin, company, &today, "2000", "0.000", "110.000").await;

    let duplicate = ok(
        &app,
        "POST",
        &format!("/companies/{company}/bills"),
        &admin,
        Some(&bill(
            &supplier,
            &today,
            "SUP-1",
            standard_id,
            &cost,
            "expense",
            true,
            "100.000",
        )),
    )
    .await;
    let rejected = call(
        &app,
        "POST",
        &format!(
            "/companies/{company}/bills/{}/post",
            duplicate["id"].as_str().unwrap()
        ),
        Some(&admin),
        Some(
            &json!({"version": duplicate["version"], "idempotency_key": "bill-post-2"}).to_string(),
        ),
    )
    .await;
    assert_eq!(rejected.0, StatusCode::CONFLICT, "{}", rejected.1);
    assert!(rejected.1.contains("duplicate_supplier_document"));
    assert_eq!(posted_journals(&migrator, company).await, 1);

    let first_payment = ok(
        &app,
        "POST",
        &format!("/companies/{company}/supplier-payments"),
        &admin,
        Some(&payment(
            &supplier,
            &today,
            &cash,
            "40.000",
            "pay-bill-40",
            bill_id,
            "40.000",
        )),
    )
    .await;
    expect_balance(&app, &admin, company, &today, "5000", "100.000", "0.000").await;
    expect_balance(&app, &admin, company, &today, "2000", "0.000", "70.000").await;
    expect_balance(&app, &admin, company, &today, "1000", "0.000", "40.000").await;
    let advance = ok(
        &app,
        "POST",
        &format!("/companies/{company}/supplier-payments"),
        &admin,
        Some(&payment(
            &supplier,
            &today,
            &cash,
            "20.000",
            "pay-advance",
            "",
            "",
        )),
    )
    .await;
    assert_eq!(advance["unallocated_amount"], "20.000");
    ok(
        &app,
        "POST",
        &format!(
            "/companies/{company}/supplier-payments/{}/allocations",
            advance["id"].as_str().unwrap()
        ),
        &admin,
        Some(
            &json!({
                "idempotency_key": "allocate-20",
                "allocation_date": today,
                "allocations": [{"target_id": bill_id, "amount": "20.000"}]
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(posted_journals(&migrator, company).await, 3);
    expect_balance(&app, &admin, company, &today, "2000", "0.000", "50.000").await;

    ok(
        &app,
        "POST",
        &format!(
            "/companies/{company}/supplier-payments/{}/reverse",
            first_payment["id"].as_str().unwrap()
        ),
        &admin,
        Some(
            &json!({
                "idempotency_key": "reverse-pay-40",
                "reversal_date": today,
                "reason": "Payment entered against the wrong bill"
            })
            .to_string(),
        ),
    )
    .await;
    expect_balance(&app, &admin, company, &today, "5000", "100.000", "0.000").await;
    expect_balance(&app, &admin, company, &today, "2000", "0.000", "90.000").await;
    expect_balance(&app, &admin, company, &today, "1000", "0.000", "20.000").await;

    let too_much = call(
        &app,
        "POST",
        &format!("/companies/{company}/supplier-payments"),
        Some(&admin),
        Some(&payment(
            &supplier,
            &today,
            &cash,
            "100.000",
            "pay-too-much",
            bill_id,
            "100.000",
        )),
    )
    .await;
    assert_eq!(too_much.0, StatusCode::CONFLICT, "{}", too_much.1);
    assert_eq!(posted_journals(&migrator, company).await, 4);

    let other_bill = ok(
        &app,
        "POST",
        &format!("/companies/{company}/bills"),
        &admin,
        Some(&bill(
            &other, &today, "OTH-1", plain_id, &cost, "expense", false, "10.000",
        )),
    )
    .await;
    let other_id = other_bill["id"].as_str().unwrap();
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/bills/{other_id}/post"),
        &admin,
        Some(
            &json!({"version": other_bill["version"], "idempotency_key": "bill-other-1"})
                .to_string(),
        ),
    )
    .await;
    let crossed = call(
        &app,
        "POST",
        &format!("/companies/{company}/supplier-payments"),
        Some(&admin),
        Some(&payment(
            &supplier,
            &today,
            &cash,
            "10.000",
            "pay-crossed",
            other_id,
            "10.000",
        )),
    )
    .await;
    assert_eq!(crossed.0, StatusCode::UNPROCESSABLE_ENTITY, "{}", crossed.1);
    assert_eq!(posted_journals(&migrator, company).await, 5);

    let blocked = ok(
        &app,
        "POST",
        &format!("/companies/{company}/bills"),
        &admin,
        Some(&bill(
            &supplier,
            &today,
            "SUP-2",
            standard_id,
            &cost,
            "expense",
            false,
            "100.000",
        )),
    )
    .await;
    ok(
        &app,
        "POST",
        &format!(
            "/companies/{company}/bills/{}/post",
            blocked["id"].as_str().unwrap()
        ),
        &admin,
        Some(
            &json!({"version": blocked["version"], "idempotency_key": "bill-blocked"}).to_string(),
        ),
    )
    .await;
    let stock_bill = ok(
        &app,
        "POST",
        &format!("/companies/{company}/bills"),
        &admin,
        Some(&bill(
            &supplier,
            &today,
            "SUP-3",
            plain_id,
            &stock,
            "inventory",
            false,
            "25.000",
        )),
    )
    .await;
    ok(
        &app,
        "POST",
        &format!(
            "/companies/{company}/bills/{}/post",
            stock_bill["id"].as_str().unwrap()
        ),
        &admin,
        Some(
            &json!({"version": stock_bill["version"], "idempotency_key": "bill-stock"}).to_string(),
        ),
    )
    .await;
    let paid = ok(
        &app,
        "POST",
        &format!("/companies/{company}/expenses"),
        &admin,
        Some(&expense(
            None,
            "paid",
            &today,
            Some(&cash),
            plain_id,
            &running,
            "50.000",
        )),
    )
    .await;
    ok(
        &app,
        "POST",
        &format!(
            "/companies/{company}/expenses/{}/post",
            paid["id"].as_str().unwrap()
        ),
        &admin,
        Some(&json!({"version": paid["version"], "idempotency_key": "expense-paid"}).to_string()),
    )
    .await;
    let owed = ok(
        &app,
        "POST",
        &format!("/companies/{company}/expenses"),
        &admin,
        Some(&expense(
            Some(&staff),
            "employee",
            &today,
            None,
            plain_id,
            &running,
            "30.000",
        )),
    )
    .await;
    ok(
        &app,
        "POST",
        &format!(
            "/companies/{company}/expenses/{}/post",
            owed["id"].as_str().unwrap()
        ),
        &admin,
        Some(&json!({"version": owed["version"], "idempotency_key": "expense-staff"}).to_string()),
    )
    .await;
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/party-openings"),
        &admin,
        Some(
            &json!({
                "organization_id": supplier,
                "kind": "payable",
                "vertical_id": numbered_vertical(),
                "document_date": today,
                "due_date": today,
                "amount": "15.000",
                "reference": "OPEN-1",
                "description": "Opening payable",
                "idempotency_key": "opening-pay-15"
            })
            .to_string(),
        ),
    )
    .await;
    let doubled = call(
        &app,
        "POST",
        &format!("/companies/{company}/opening-balances"),
        Some(&admin),
        Some(
            &json!({
                "account_id": payable,
                "accounting_date": today,
                "debit": "0.000",
                "credit": "15.000",
                "idempotency_key": "opening-ap-again"
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(doubled.0, StatusCode::CONFLICT, "{}", doubled.1);
    assert!(doubled.1.contains("opening_double_count"));

    expect_balance(&app, &admin, company, &today, "5000", "220.000", "0.000").await;
    expect_balance(&app, &admin, company, &today, "6000", "80.000", "0.000").await;
    expect_balance(&app, &admin, company, &today, "1300", "10.000", "0.000").await;
    expect_balance(&app, &admin, company, &today, "1400", "25.000", "0.000").await;
    expect_balance(&app, &admin, company, &today, "1000", "0.000", "70.000").await;
    expect_balance(&app, &admin, company, &today, "2000", "0.000", "250.000").await;
    expect_balance(&app, &admin, company, &today, "2050", "0.000", "30.000").await;
    expect_balance(&app, &admin, company, &today, "3900", "15.000", "0.000").await;
    let trial = trial(&app, &admin, company, &today).await;
    assert_eq!(trial["debit_total"], trial["credit_total"]);

    let profit = ok(
        &app,
        "GET",
        &format!("/companies/{company}/reports/profit-and-loss?from=2026-01-01&to={today}"),
        &admin,
        None,
    )
    .await;
    assert_eq!(profit["revenue"], "0.000");
    assert_eq!(profit["cost_of_sales"], "220.000");
    assert_eq!(profit["gross_profit"], "-220.000");
    assert!(profit["gross_margin"].is_null());
    assert_eq!(profit["operating_expenses"], "80.000");
    assert_eq!(profit["net_profit"], "-300.000");
    assert!(
        profit["basis"]
            .as_str()
            .unwrap()
            .contains("not an IFRS-certified")
    );

    let sheet = ok(
        &app,
        "GET",
        &format!("/companies/{company}/reports/balance-sheet?to={today}"),
        &admin,
        None,
    )
    .await;
    assert_eq!(sheet["balances"], true);
    assert_eq!(sheet["current_earnings"], "-300.000");
    assert_eq!(sheet["asset_total"], "-35.000");
    assert_eq!(sheet["liability_total"], "280.000");
    assert_eq!(sheet["equity_total"], "-315.000");

    let cash_flow = ok(
        &app,
        "GET",
        &format!("/companies/{company}/reports/cash-flow?from=2026-01-01&to={today}"),
        &admin,
        None,
    )
    .await;
    assert_eq!(cash_flow["reconciled"], true);
    assert_eq!(cash_flow["opening_cash"], "0.000");
    assert_eq!(cash_flow["operating"], "-70.000");
    assert_eq!(cash_flow["closing_cash"], "-70.000");

    let equity_change = ok(
        &app,
        "GET",
        &format!("/companies/{company}/reports/changes-in-equity?from=2026-01-01&to={today}"),
        &admin,
        None,
    )
    .await;
    assert_eq!(equity_change["reconciled"], true);
    assert_eq!(equity_change["closing"], "-315.000");

    let statement = ok(
        &app,
        "GET",
        &format!("/companies/{company}/suppliers/{supplier}/statement?from=2026-01-01&to={today}"),
        &admin,
        None,
    )
    .await;
    assert_eq!(statement["opening_balance"], "0.000");
    assert_eq!(statement["closing_balance"], "240.000");
    let aging = ok(
        &app,
        "GET",
        &format!(
            "/companies/{company}/reports/payables-aging?as_of={today}&organization_id={supplier}"
        ),
        &admin,
        None,
    )
    .await;
    assert_eq!(aging["outstanding_total"], "240.000");
    assert_eq!(aging["current"], "240.000");
    assert_eq!(aging["unallocated_payments"], "0.000");
    assert_eq!(posted_journals(&migrator, company).await, 10);
}

#[tokio::test]
#[ignore]
async fn foreign_supplier_bill_credit_and_yen() {
    let _permit = GATE.acquire().await.unwrap();
    let runtime = test_config();
    let migrator = migrator_pool();
    assert_disposable_database(&migrator).await;
    reset(&migrator).await;
    create_user(&migrator, "purchase.user.admin", ADMIN_PASSWORD, false)
        .await
        .unwrap();
    create_company(&migrator, "Test Purchases Currency")
        .await
        .unwrap();
    grant_membership(
        &migrator,
        "purchase.user.admin",
        "Test Purchases Currency",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    let app = app(runtime);
    let admin = token(&app, "purchase.user.admin", ADMIN_PASSWORD).await;
    let company = company_id(&migrator, "Test Purchases Currency").await;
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
    let input_vat = account(&app, &admin, company, "1300", "Input VAT", "asset", "asset").await;
    let output_vat = account(
        &app,
        &admin,
        company,
        "2100",
        "Output VAT",
        "liability",
        "liability",
    )
    .await;
    let payable = account(
        &app,
        &admin,
        company,
        "2000",
        "Accounts payable",
        "liability",
        "liability",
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
    let cost = account(
        &app,
        &admin,
        company,
        "5000",
        "Cost of sales",
        "expense",
        "cost_of_sales",
    )
    .await;
    let cash = account(&app, &admin, company, "1000", "Cash", "asset", "asset").await;
    sqlx::query("UPDATE accounting_accounts SET is_cash_equivalent = true WHERE id = $1")
        .bind(Uuid::parse_str(&cash).unwrap())
        .execute(&migrator)
        .await
        .unwrap();
    let gain = account(
        &app,
        &admin,
        company,
        "4900",
        "Exchange gain",
        "income",
        "revenue",
    )
    .await;
    let loss = account(
        &app,
        &admin,
        company,
        "6900",
        "Exchange loss",
        "expense",
        "other_expense",
    )
    .await;
    let running = account(
        &app,
        &admin,
        company,
        "5100",
        "Operating expense",
        "expense",
        "operating_expense",
    )
    .await;
    map_control(&app, &admin, company, "vat_input", &input_vat).await;
    map_control(&app, &admin, company, "accounts_payable", &payable).await;
    map_control(&app, &admin, company, "opening_balance_equity", &equity).await;
    ok(
        &app,
        "PUT",
        &format!("/companies/{company}/fx-accounts"),
        &admin,
        Some(&json!({"gain_account_id": gain, "loss_account_id": loss}).to_string()),
    )
    .await;
    let events: Uuid = sqlx::query_scalar(
        "INSERT INTO business_verticals (company_id, code, name) VALUES ($1, 'EVN', 'Zoom Events') RETURNING id",
    )
    .bind(company)
    .fetch_one(&migrator)
    .await
    .unwrap();
    *TEST_VERTICAL.lock().unwrap() = events.to_string();
    sqlx::query(
        "SELECT initialize_reference_series($1, NULL, $2, false, 'JNL', 1, 'Test journal series')",
    )
    .bind(company)
    .bind(events)
    .execute(&migrator)
    .await
    .unwrap();
    for (code, note) in [
        ("PAY", "Test payment series"),
        ("EXP", "Test expense series"),
        ("SCN", "Test supplier credit series"),
    ] {
        sqlx::query("SELECT initialize_reference_series($1, NULL, $2, false, $3, 1, $4)")
            .bind(company)
            .bind(events)
            .bind(code)
            .bind(note)
            .execute(&migrator)
            .await
            .unwrap();
    }
    for (kind, prefix) in [
        ("bill", "BILL"),
        ("supplier_credit", "SCN"),
        ("payment", "PAY"),
        ("expense", "EXP"),
    ] {
        ok(
            &app,
            "PUT",
            &format!("/companies/{company}/document-sequences"),
            &admin,
            Some(&json!({"document_kind": kind, "prefix": prefix, "next_number": 1}).to_string()),
        )
        .await;
    }
    let standard = ok(
        &app,
        "POST",
        &format!("/companies/{company}/tax-codes"),
        &admin,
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
    let plain = ok(
        &app,
        "POST",
        &format!("/companies/{company}/tax-codes"),
        &admin,
        Some(
            &json!({
                "code": "OUT",
                "name": "Out of scope",
                "treatment": "out_of_scope",
                "rate": "0.000"
            })
            .to_string(),
        ),
    )
    .await;
    let supplier = party(&app, &admin, company, "Harbour Supplies", true).await;
    let draft = ok(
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
                "due_date": "2026-04-30",
                "supplier_document_number": "USD-BILL-1",
                "description": "USD supplier bill",
                "currency_code": "USD",
                "accounting_rate": "0.376000",
                "vat_rate": "0.376000",
                "rate_date": "2026-04-01",
                "rate_source": "Documented supplier quote",
                "rate_note": "Test quote for 1 USD on the tax-point date",
                "lines": [{
                    "description": "Goods",
                    "quantity": "1",
                    "unit_price": "100.00",
                    "discount_kind": "percent",
                    "discount_value": "0",
                    "tax_code_id": standard["id"],
                    "account_id": cost,
                    "classification": "expense",
                    "recoverable": true
                }]
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(draft["currency"]["code"], "USD");
    assert_eq!(draft["currency"]["foreign_total"], "110.00");
    assert_eq!(draft["total"], "41.360");
    let bill_id = draft["id"].as_str().unwrap();
    let posted = ok(
        &app,
        "POST",
        &format!("/companies/{company}/bills/{bill_id}/post"),
        &admin,
        Some(&json!({"version": draft["version"], "idempotency_key": "usd-bill-post"}).to_string()),
    )
    .await;
    assert_eq!(posted["currency"]["rates_locked"], true);
    assert_eq!(posted["total"], "41.360");
    let paid = ok(
        &app,
        "POST",
        &format!("/companies/{company}/supplier-payments"),
        &admin,
        Some(
            &json!({
                "organization_id": supplier,
                "vertical_id": events,
                "payment_date": "2026-04-03",
                "cash_account_id": cash,
                "amount": "41.800",
                "reference": "USD-PAY",
                "description": "Foreign supplier payment",
                "liability_role": "accounts_payable",
                "idempotency_key": "usd-supplier-pay",
                "settlement_rate": "0.380000",
                "settlement_rate_date": "2026-04-03",
                "settlement_rate_source": "Documented settlement quote",
                "settlement_rate_note": "Cash paid above the bill rate",
                "allocations": [{
                    "target_id": bill_id,
                    "target_kind": "supplier_bill",
                    "amount": "41.800",
                    "foreign_amount": "110.00"
                }]
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(paid["state"], "posted");
    let settled = ok(
        &app,
        "GET",
        &format!("/companies/{company}/bills/{bill_id}"),
        &admin,
        None,
    )
    .await;
    assert_eq!(settled["outstanding"], "0.000");
    assert_eq!(settled["currency"]["foreign_outstanding"], "0.00");
    expect_balance(
        &app,
        &admin,
        company,
        "2026-04-30",
        "1000",
        "0.000",
        "41.800",
    )
    .await;
    expect_balance(
        &app,
        &admin,
        company,
        "2026-04-30",
        "6900",
        "0.440",
        "0.000",
    )
    .await;
    expect_absent(&app, &admin, company, "2026-04-30", "4900").await;
    let paid_id = Uuid::parse_str(paid["id"].as_str().unwrap()).unwrap();
    let paid_links: (Uuid, Option<Uuid>) =
        sqlx::query_as("SELECT journal_id, fx_journal_id FROM supplier_payments WHERE id = $1")
            .bind(paid_id)
            .fetch_one(&migrator)
            .await
            .unwrap();
    let paid_fx = paid_links.1.expect("supplier payment exchange journal");
    let journals_before_blocked = posted_journals(&migrator, company).await;
    let blocked_cash = call(
        &app,
        "POST",
        &format!("/companies/{company}/journals/{}/reverse", paid_links.0),
        Some(&admin),
        Some(
            &json!({
                "idempotency_key": "usd-block-pay-cash",
                "accounting_date": "2026-04-04",
                "reason": "Generic reverse of the payment cash journal"
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(blocked_cash.0, StatusCode::CONFLICT, "{}", blocked_cash.1);
    assert!(
        blocked_cash.1.contains("settlement_journal_owned"),
        "{}",
        blocked_cash.1
    );
    let blocked_fx = call(
        &app,
        "POST",
        &format!("/companies/{company}/journals/{paid_fx}/reverse"),
        Some(&admin),
        Some(
            &json!({
                "idempotency_key": "usd-block-pay-fx",
                "accounting_date": "2026-04-04",
                "reason": "Generic reverse of the payment exchange journal"
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(blocked_fx.0, StatusCode::CONFLICT, "{}", blocked_fx.1);
    assert!(
        blocked_fx.1.contains("settlement_journal_owned"),
        "{}",
        blocked_fx.1
    );
    assert_eq!(
        posted_journals(&migrator, company).await,
        journals_before_blocked
    );
    expect_balance(
        &app,
        &admin,
        company,
        "2026-04-30",
        "1000",
        "0.000",
        "41.800",
    )
    .await;
    expect_balance(
        &app,
        &admin,
        company,
        "2026-04-30",
        "6900",
        "0.440",
        "0.000",
    )
    .await;
    let journals_before_reverse = posted_journals(&migrator, company).await;
    let reversed = ok(
        &app,
        "POST",
        &format!(
            "/companies/{company}/supplier-payments/{}/reverse",
            paid["id"].as_str().unwrap()
        ),
        &admin,
        Some(
            &json!({
                "idempotency_key": "usd-supplier-reverse",
                "reversal_date": "2026-04-04",
                "reason": "Reverse the foreign supplier payment"
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(reversed["state"], "reversed");
    let reversed_again = ok(
        &app,
        "POST",
        &format!(
            "/companies/{company}/supplier-payments/{}/reverse",
            paid["id"].as_str().unwrap()
        ),
        &admin,
        Some(
            &json!({
                "idempotency_key": "usd-supplier-reverse",
                "reversal_date": "2026-04-04",
                "reason": "Reverse the foreign supplier payment"
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(reversed_again["id"], reversed["id"]);
    assert_eq!(
        posted_journals(&migrator, company).await,
        journals_before_reverse + 2
    );
    let restored = ok(
        &app,
        "GET",
        &format!("/companies/{company}/bills/{bill_id}"),
        &admin,
        None,
    )
    .await;
    assert_eq!(restored["outstanding"], "41.360");
    assert_eq!(restored["currency"]["foreign_outstanding"], "110.00");
    expect_absent(&app, &admin, company, "2026-04-30", "1000").await;
    expect_absent(&app, &admin, company, "2026-04-30", "6900").await;
    let credit = ok(
        &app,
        "POST",
        &format!("/companies/{company}/supplier-corrections"),
        &admin,
        Some(
            &json!({
                "idempotency_key": "usd-bill-credit",
                "source_id": bill_id,
                "kind": "credit",
                "correction_date": "2026-04-10",
                "reference": "USD-CREDIT",
                "description": "Full credit of the foreign bill",
                "lines": [{"line_number": 1, "basis": "quantity", "quantity": "1"}]
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(credit["total"], "41.360");
    let credit_id = credit["id"].as_str().unwrap();
    let stamped: (String, String) = sqlx::query_as(
        "SELECT currency_code, foreign_total::text FROM document_currencies
         WHERE company_id = $1 AND document_kind = 'supplier_correction' AND document_id = $2",
    )
    .bind(company)
    .bind(Uuid::parse_str(credit_id).unwrap())
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert_eq!(stamped.0, "USD");
    assert_eq!(stamped.1, "110.0000");
    let open = ok(
        &app,
        "GET",
        &format!("/companies/{company}/bills/{bill_id}"),
        &admin,
        None,
    )
    .await;
    assert_eq!(open["outstanding"], "0.000");
    assert_eq!(open["currency"]["foreign_outstanding"], "0.00");
    let yen = ok(
        &app,
        "POST",
        &format!("/companies/{company}/bills"),
        &admin,
        Some(
            &json!({
                "organization_id": supplier,
                "vertical_id": events,
                "bill_date": "2026-04-02",
                "supply_date": "2026-04-02",
                "due_date": "2026-04-30",
                "supplier_document_number": "JPY-BILL-1",
                "description": "Yen supplier bill",
                "currency_code": "JPY",
                "accounting_rate": "0.002500",
                "rate_date": "2026-04-02",
                "rate_source": "Documented yen quote",
                "rate_note": "Zero-decimal currency kept as a whole number",
                "lines": [{
                    "description": "Yen goods",
                    "quantity": "1",
                    "unit_price": "1500",
                    "discount_kind": "percent",
                    "discount_value": "0",
                    "tax_code_id": plain["id"],
                    "account_id": cost,
                    "classification": "expense",
                    "recoverable": false
                }]
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(yen["currency"]["foreign_total"], "1500");
    assert_eq!(yen["total"], "3.750");
    let posted_yen = ok(
        &app,
        "POST",
        &format!(
            "/companies/{company}/bills/{}/post",
            yen["id"].as_str().unwrap()
        ),
        &admin,
        Some(&json!({"version": yen["version"], "idempotency_key": "jpy-bill-post"}).to_string()),
    )
    .await;
    assert_eq!(posted_yen["total"], "3.750");
    expect_balance(
        &app,
        &admin,
        company,
        "2026-04-30",
        "2000",
        "0.000",
        "3.750",
    )
    .await;
    expect_balance(
        &app,
        &admin,
        company,
        "2026-04-30",
        "5000",
        "3.750",
        "0.000",
    )
    .await;
    let report = trial(&app, &admin, company, "2026-04-30").await;
    assert_eq!(report["debit_total"], report["credit_total"]);
    let balanced: bool = sqlx::query_scalar(
        "SELECT COALESCE(SUM(debit), 0) = COALESCE(SUM(credit), 0)
         FROM journal_lines l JOIN journals j ON j.id = l.journal_id
         WHERE j.company_id = $1 AND j.state = 'posted'",
    )
    .bind(company)
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert!(balanced);
    let missing_rate = ok(
        &app,
        "POST",
        &format!("/companies/{company}/expenses"),
        &admin,
        Some(
            &json!({
                "organization_id": supplier,
                "vertical_id": events,
                "settlement": "paid",
                "expense_date": "2026-04-06",
                "cash_account_id": cash,
                "description": "USD expense without a cash rate",
                "currency_code": "USD",
                "accounting_rate": "0.376000",
                "rate_date": "2026-04-06",
                "rate_source": "Documented expense quote",
                "rate_note": "Accounting rate only",
                "lines": [{
                    "description": "Overseas fee",
                    "quantity": "1",
                    "unit_price": "100.00",
                    "discount_kind": "percent",
                    "discount_value": "0",
                    "tax_code_id": plain["id"],
                    "account_id": running,
                    "classification": "expense",
                    "recoverable": false
                }]
            })
            .to_string(),
        ),
    )
    .await;
    let rejected = call(
        &app,
        "POST",
        &format!(
            "/companies/{company}/expenses/{}/post",
            missing_rate["id"].as_str().unwrap()
        ),
        Some(&admin),
        Some(
            &json!({"version": missing_rate["version"], "idempotency_key": "usd-expense-missing"})
                .to_string(),
        ),
    )
    .await;
    assert_eq!(rejected.0, StatusCode::UNPROCESSABLE_ENTITY);
    assert!(rejected.1.contains("settlement_rate_required"));
    let expense = ok(
        &app,
        "POST",
        &format!("/companies/{company}/expenses"),
        &admin,
        Some(
            &json!({
                "organization_id": supplier,
                "vertical_id": events,
                "settlement": "paid",
                "expense_date": "2026-04-06",
                "cash_account_id": cash,
                "description": "USD expense paid at another rate",
                "currency_code": "USD",
                "accounting_rate": "0.376000",
                "rate_date": "2026-04-06",
                "rate_source": "Documented expense quote",
                "rate_note": "Accounting rate for the expense",
                "settlement_rate": "0.380000",
                "settlement_rate_date": "2026-04-06",
                "settlement_rate_source": "Bank debit advice",
                "settlement_rate_note": "Actual dinars paid from the bank",
                "lines": [{
                    "description": "Overseas fee",
                    "quantity": "1",
                    "unit_price": "100.00",
                    "discount_kind": "percent",
                    "discount_value": "0",
                    "tax_code_id": plain["id"],
                    "account_id": running,
                    "classification": "expense",
                    "recoverable": false
                }]
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(expense["currency"]["foreign_total"], "100.00");
    assert_eq!(expense["total"], "37.600");
    assert_eq!(expense["currency"]["rate_origin"], "manual");
    let posted_expense = ok(
        &app,
        "POST",
        &format!(
            "/companies/{company}/expenses/{}/post",
            expense["id"].as_str().unwrap()
        ),
        &admin,
        Some(
            &json!({"version": expense["version"], "idempotency_key": "usd-expense-paid"})
                .to_string(),
        ),
    )
    .await;
    assert_eq!(posted_expense["total"], "37.600");
    ok(
        &app,
        "POST",
        &format!(
            "/companies/{company}/expenses/{}/post",
            expense["id"].as_str().unwrap()
        ),
        &admin,
        Some(
            &json!({"version": expense["version"], "idempotency_key": "usd-expense-paid"})
                .to_string(),
        ),
    )
    .await;
    let paid_cash: String =
        sqlx::query_scalar("SELECT bhd_paid::text FROM direct_expenses WHERE id = $1")
            .bind(Uuid::parse_str(expense["id"].as_str().unwrap()).unwrap())
            .fetch_one(&migrator)
            .await
            .unwrap();
    assert_eq!(paid_cash, "38.000");
    let fx_journals: i64 = sqlx::query_scalar(
        "SELECT COUNT(*)::bigint FROM journals
         WHERE company_id = $1 AND state = 'posted' AND description = 'Exchange difference on paid expense'",
    )
    .bind(company)
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert_eq!(fx_journals, 1);
    expect_balance(
        &app,
        &admin,
        company,
        "2026-04-30",
        "5100",
        "37.600",
        "0.000",
    )
    .await;
    expect_balance(
        &app,
        &admin,
        company,
        "2026-04-30",
        "1000",
        "0.000",
        "38.000",
    )
    .await;
    expect_balance(
        &app,
        &admin,
        company,
        "2026-04-30",
        "6900",
        "0.400",
        "0.000",
    )
    .await;
    expect_balance(
        &app,
        &admin,
        company,
        "2026-04-30",
        "5000",
        "3.750",
        "0.000",
    )
    .await;
    expect_balance(
        &app,
        &admin,
        company,
        "2026-04-30",
        "2000",
        "0.000",
        "3.750",
    )
    .await;
    let expense_id = Uuid::parse_str(expense["id"].as_str().unwrap()).unwrap();
    let expense_links: (Uuid, Option<Uuid>) =
        sqlx::query_as("SELECT journal_id, fx_journal_id FROM direct_expenses WHERE id = $1")
            .bind(expense_id)
            .fetch_one(&migrator)
            .await
            .unwrap();
    let expense_fx = expense_links.1.expect("expense exchange journal");
    let journals_before_expense_block = posted_journals(&migrator, company).await;
    for (journal, key, reason) in [
        (
            expense_links.0,
            "usd-block-exp-cash",
            "Generic reverse of the expense cash journal",
        ),
        (
            expense_fx,
            "usd-block-exp-fx",
            "Generic reverse of the expense exchange journal",
        ),
    ] {
        let blocked = call(
            &app,
            "POST",
            &format!("/companies/{company}/journals/{journal}/reverse"),
            Some(&admin),
            Some(
                &json!({
                    "idempotency_key": key,
                    "accounting_date": "2026-04-07",
                    "reason": reason
                })
                .to_string(),
            ),
        )
        .await;
        assert_eq!(blocked.0, StatusCode::CONFLICT, "{}", blocked.1);
        assert!(
            blocked.1.contains("settlement_journal_owned"),
            "{}",
            blocked.1
        );
    }
    assert_eq!(
        posted_journals(&migrator, company).await,
        journals_before_expense_block
    );
    let final_report = trial(&app, &admin, company, "2026-04-30").await;
    assert_eq!(final_report["debit_total"], final_report["credit_total"]);
    assert_eq!(final_report["debit_total"], "41.750");
    let journals_before_expense_reverse = posted_journals(&migrator, company).await;
    let expense_reversed = ok(
        &app,
        "POST",
        &format!("/companies/{company}/record-actions"),
        &admin,
        Some(
            &json!({
                "kind": "direct_expense",
                "ids": [expense_id],
                "action": "reverse",
                "reason": "Reverse the paid foreign expense",
                "accounting_date": "2026-04-07",
                "idempotency_key": "usd-expense-reverse"
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(expense_reversed["results"][0]["status"], "done");
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/record-actions"),
        &admin,
        Some(
            &json!({
                "kind": "direct_expense",
                "ids": [expense_id],
                "action": "reverse",
                "reason": "Reverse the paid foreign expense",
                "accounting_date": "2026-04-07",
                "idempotency_key": "usd-expense-reverse"
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(
        posted_journals(&migrator, company).await,
        journals_before_expense_reverse + 2
    );
    let expense_sides: (i64, i64, String) = sqlx::query_as(
        "SELECT
            (SELECT COUNT(*)::bigint FROM journals WHERE reversal_of_journal_id = e.journal_id AND state = 'posted'),
            (SELECT COUNT(*)::bigint FROM journals WHERE reversal_of_journal_id = e.fx_journal_id AND state = 'posted'),
            e.state
         FROM direct_expenses e WHERE e.id = $1",
    )
    .bind(expense_id)
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert_eq!(expense_sides.0, 1);
    assert_eq!(expense_sides.1, 1);
    assert_eq!(expense_sides.2, "reversed");

    let part = ok(
        &app,
        "POST",
        &format!("/companies/{company}/bills"),
        &admin,
        Some(
            &json!({
                "organization_id": supplier,
                "vertical_id": events,
                "bill_date": "2026-04-08",
                "supply_date": "2026-04-08",
                "due_date": "2026-04-30",
                "supplier_document_number": "USD-BILL-PART",
                "description": "Partial USD supplier bill",
                "currency_code": "USD",
                "accounting_rate": "0.376000",
                "vat_rate": "0.376000",
                "rate_date": "2026-04-08",
                "rate_source": "Documented supplier quote",
                "rate_note": "Partial settlement at two rates",
                "lines": [{
                    "description": "Goods",
                    "quantity": "1",
                    "unit_price": "100.00",
                    "discount_kind": "percent",
                    "discount_value": "0",
                    "tax_code_id": standard["id"],
                    "account_id": cost,
                    "classification": "expense",
                    "recoverable": true
                }]
            })
            .to_string(),
        ),
    )
    .await;
    let part_id = part["id"].as_str().unwrap();
    let posted_part = ok(
        &app,
        "POST",
        &format!("/companies/{company}/bills/{part_id}/post"),
        &admin,
        Some(&json!({"version": part["version"], "idempotency_key": "usd-part-bill"}).to_string()),
    )
    .await;
    assert_eq!(posted_part["total"], "41.360");
    let first_part = ok(
        &app,
        "POST",
        &format!("/companies/{company}/supplier-payments"),
        &admin,
        Some(
            &json!({
                "organization_id": supplier,
                "vertical_id": events,
                "payment_date": "2026-04-09",
                "cash_account_id": cash,
                "amount": "15.200",
                "reference": "USD-PART-1",
                "description": "First partial supplier payment",
                "liability_role": "accounts_payable",
                "idempotency_key": "usd-part-pay-1",
                "settlement_rate": "0.380000",
                "settlement_rate_date": "2026-04-09",
                "settlement_rate_source": "Documented settlement quote",
                "settlement_rate_note": "First partial payment rate",
                "allocations": [{
                    "target_id": part_id,
                    "target_kind": "supplier_bill",
                    "amount": "15.200",
                    "foreign_amount": "40.00"
                }]
            })
            .to_string(),
        ),
    )
    .await;
    let second_part = ok(
        &app,
        "POST",
        &format!("/companies/{company}/supplier-payments"),
        &admin,
        Some(
            &json!({
                "organization_id": supplier,
                "vertical_id": events,
                "payment_date": "2026-04-10",
                "cash_account_id": cash,
                "amount": "25.900",
                "reference": "USD-PART-2",
                "description": "Second partial supplier payment",
                "liability_role": "accounts_payable",
                "idempotency_key": "usd-part-pay-2",
                "settlement_rate": "0.370000",
                "settlement_rate_date": "2026-04-10",
                "settlement_rate_source": "Documented settlement quote",
                "settlement_rate_note": "Second partial payment rate",
                "allocations": [{
                    "target_id": part_id,
                    "target_kind": "supplier_bill",
                    "amount": "25.900",
                    "foreign_amount": "70.00"
                }]
            })
            .to_string(),
        ),
    )
    .await;
    let first_part_id = Uuid::parse_str(first_part["id"].as_str().unwrap()).unwrap();
    let second_part_id = Uuid::parse_str(second_part["id"].as_str().unwrap()).unwrap();
    let first_part_links: (Uuid, Option<Uuid>) =
        sqlx::query_as("SELECT journal_id, fx_journal_id FROM supplier_payments WHERE id = $1")
            .bind(first_part_id)
            .fetch_one(&migrator)
            .await
            .unwrap();
    let journals_before_part_block = posted_journals(&migrator, company).await;
    let blocked_part = call(
        &app,
        "POST",
        &format!(
            "/companies/{company}/journals/{}/reverse",
            first_part_links.0
        ),
        Some(&admin),
        Some(
            &json!({
                "idempotency_key": "usd-block-part-cash",
                "accounting_date": "2026-04-11",
                "reason": "Generic reverse of a partial payment"
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(blocked_part.0, StatusCode::CONFLICT, "{}", blocked_part.1);
    assert_eq!(
        posted_journals(&migrator, company).await,
        journals_before_part_block
    );
    let journals_before_part_reverse = posted_journals(&migrator, company).await;
    let reversed_part = ok(
        &app,
        "POST",
        &format!("/companies/{company}/supplier-payments/{first_part_id}/reverse"),
        &admin,
        Some(
            &json!({
                "idempotency_key": "usd-part-reverse-1",
                "reversal_date": "2026-04-11",
                "reason": "Reverse only the first partial payment"
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(reversed_part["state"], "reversed");
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/supplier-payments/{first_part_id}/reverse"),
        &admin,
        Some(
            &json!({
                "idempotency_key": "usd-part-reverse-1",
                "reversal_date": "2026-04-11",
                "reason": "Reverse only the first partial payment"
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(
        posted_journals(&migrator, company).await,
        journals_before_part_reverse + 2
    );
    let reopened_part = ok(
        &app,
        "GET",
        &format!("/companies/{company}/bills/{part_id}"),
        &admin,
        None,
    )
    .await;
    assert_eq!(reopened_part["outstanding"], "15.040");
    assert_eq!(reopened_part["currency"]["foreign_outstanding"], "40.00");
    let second_part_fx: Option<Uuid> = sqlx::query_scalar(
        "SELECT fx_journal_id FROM supplier_payments WHERE id = $1 AND state = 'posted'",
    )
    .bind(second_part_id)
    .fetch_one(&migrator)
    .await
    .unwrap();
    let second_part_fx_reversals: i64 = sqlx::query_scalar(
        "SELECT COUNT(*)::bigint FROM journals WHERE reversal_of_journal_id = $1 AND state = 'posted'",
    )
    .bind(second_part_fx)
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert_eq!(second_part_fx_reversals, 0);
    let part_bill_journal = Uuid::parse_str(posted_part["journal_id"].as_str().unwrap()).unwrap();
    let nets: Vec<(String, String)> = sqlx::query_as(
        "SELECT a.code,
                COALESCE(SUM(l.credit - l.debit), 0)::text
         FROM journal_lines l
         JOIN journals j ON j.id = l.journal_id AND j.state = 'posted'
         JOIN accounting_accounts a ON a.id = l.account_id
         WHERE a.code IN ('1000', '2000', '4900', '6900')
           AND (
                j.id = ANY($1::uuid[])
                OR j.reversal_of_journal_id = ANY($1::uuid[])
           )
         GROUP BY a.code
         ORDER BY a.code",
    )
    .bind(vec![
        part_bill_journal,
        first_part_links.0,
        first_part_links.1.unwrap(),
        second_part["journal_id"]
            .as_str()
            .and_then(|value| Uuid::parse_str(value).ok())
            .unwrap(),
        second_part_fx.unwrap(),
    ])
    .fetch_all(&migrator)
    .await
    .unwrap();
    let net = |code: &str| -> String {
        let raw = nets
            .iter()
            .find(|row| row.0 == code)
            .map(|row| row.1.as_str())
            .unwrap_or("0");
        let (whole, frac) = raw.split_once('.').unwrap_or((raw, ""));
        format!("{whole}.{:0<3}", &frac[..frac.len().min(3)])
    };
    assert_eq!(net("1000"), "25.900", "{nets:?}");
    assert_eq!(net("2000"), "15.040", "{nets:?}");
    assert_eq!(net("4900"), "0.420", "{nets:?}");
    assert_eq!(net("6900"), "0.000", "{nets:?}");
}

async fn assert_disposable_database(pool: &PgPool) {
    let identity: (i32, String, String) = sqlx::query_as(
        "SELECT inet_server_port(), current_database(), current_setting('cluster_name')",
    )
    .fetch_one(pool)
    .await
    .unwrap();
    assert_eq!(identity.0, 5433, "refusing database port {}", identity.0);
    assert_eq!(identity.1, "zoom_accounting_test");
    assert_eq!(identity.2, "zoom-erp-remediation");
}

#[allow(clippy::too_many_arguments)]
fn bill(
    supplier: &str,
    date: &str,
    number: &str,
    tax: &str,
    account: &str,
    classification: &str,
    recoverable: bool,
    price: &str,
) -> String {
    json!({
        "organization_id": supplier,
        "vertical_id": numbered_vertical(),
        "bill_date": date,
        "supply_date": date,
        "due_date": date,
        "supplier_document_number": number,
        "description": number,
        "lines": [{
            "description": number,
            "quantity": "1",
            "unit_price": price,
            "discount_kind": "amount",
            "discount_value": "0.000",
            "tax_code_id": tax,
            "account_id": account,
            "classification": classification,
            "recoverable": recoverable
        }]
    })
    .to_string()
}

fn payment(
    supplier: &str,
    date: &str,
    cash: &str,
    amount: &str,
    key: &str,
    target: &str,
    allocated: &str,
) -> String {
    let allocations = if target.is_empty() {
        Vec::<Value>::new()
    } else {
        vec![json!({"target_id": target, "amount": allocated})]
    };
    json!({
        "organization_id": supplier,
        "vertical_id": numbered_vertical(),
        "payment_date": date,
        "cash_account_id": cash,
        "amount": amount,
        "reference": key,
        "description": "Supplier payment",
        "liability_role": "accounts_payable",
        "idempotency_key": key,
        "allocations": allocations
    })
    .to_string()
}

fn expense(
    supplier: Option<&str>,
    settlement: &str,
    date: &str,
    cash: Option<&str>,
    tax: &str,
    account: &str,
    price: &str,
) -> String {
    json!({
        "organization_id": supplier,
        "vertical_id": numbered_vertical(),
        "settlement": settlement,
        "expense_date": date,
        "cash_account_id": cash,
        "description": settlement,
        "supplier_document_number": "",
        "lines": [{
            "description": settlement,
            "quantity": "1",
            "unit_price": price,
            "discount_kind": "amount",
            "discount_value": "0.000",
            "tax_code_id": tax,
            "account_id": account,
            "classification": "expense",
            "recoverable": false
        }]
    })
    .to_string()
}

async fn party(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    name: &str,
    supplier: bool,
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
                "phone": "",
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

async fn expect_absent(app: &axum::Router, token: &str, company: Uuid, as_of: &str, code: &str) {
    let report = trial(app, token, company, as_of).await;
    assert!(
        report["accounts"]
            .as_array()
            .unwrap()
            .iter()
            .all(|account| account["code"] != code),
        "{code} still present in {report}"
    );
}

async fn expect_balance(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    as_of: &str,
    code: &str,
    debit: &str,
    credit: &str,
) {
    let report = trial(app, token, company, as_of).await;
    let account = report["accounts"]
        .as_array()
        .unwrap()
        .iter()
        .find(|account| account["code"] == code)
        .unwrap_or_else(|| panic!("{code} missing from {report}"));
    assert_eq!(account["debit"], debit, "{report}");
    assert_eq!(account["credit"], credit, "{report}");
}

async fn trial(app: &axum::Router, token: &str, company: Uuid, as_of: &str) -> Value {
    ok(
        app,
        "GET",
        &format!("/companies/{company}/reports/trial-balance?to={as_of}"),
        token,
        None,
    )
    .await
}

async fn posted_journals(pool: &PgPool, company: Uuid) -> i64 {
    sqlx::query_scalar(
        "SELECT COUNT(*)::bigint FROM journals WHERE company_id = $1 AND state = 'posted'",
    )
    .bind(company)
    .fetch_one(pool)
    .await
    .unwrap()
}

async fn ok(app: &axum::Router, method: &str, uri: &str, token: &str, body: Option<&str>) -> Value {
    let (status, body) = call(app, method, uri, Some(token), body).await;
    assert_eq!(status, StatusCode::OK, "{uri} {body}");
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
    sqlx::query(
        "DELETE FROM supplier_credit_allocations
         WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Purchases %')",
    )
    .execute(pool)
    .await
    .unwrap();
    sqlx::query(
        "DELETE FROM supplier_corrections
         WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Purchases %')",
    )
    .execute(pool)
    .await
    .unwrap();
    sqlx::query(
        "DELETE FROM supplier_payment_allocations
         WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Purchases %')",
    )
    .execute(pool)
    .await
    .unwrap();
    sqlx::query(
        "DELETE FROM supplier_payments
         WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Purchases %')",
    )
    .execute(pool)
    .await
    .unwrap();
    sqlx::query(
        "DELETE FROM supplier_bills
         WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Purchases %')",
    )
    .execute(pool)
    .await
    .unwrap();
    sqlx::query(
        "DELETE FROM direct_expenses
         WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Purchases %')",
    )
    .execute(pool)
    .await
    .unwrap();
    sqlx::query(
        "DELETE FROM party_openings
         WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Purchases %')",
    )
    .execute(pool)
    .await
    .unwrap();
    sqlx::query(
        "DELETE FROM document_attachments
         WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Purchases %')",
    )
    .execute(pool)
    .await
    .unwrap();
    sqlx::query(
        "DELETE FROM purchase_idempotency_keys
         WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Purchases %')",
    )
    .execute(pool)
    .await
    .unwrap();
    sqlx::query(
        "DELETE FROM journals
         WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Purchases %')",
    )
    .execute(pool)
    .await
    .unwrap();
    sqlx::query("DELETE FROM companies WHERE name LIKE 'Test Purchases %'")
        .execute(pool)
        .await
        .unwrap();
    sqlx::query("DELETE FROM users WHERE username LIKE 'purchase.user.%'")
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
