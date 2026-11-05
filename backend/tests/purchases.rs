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
