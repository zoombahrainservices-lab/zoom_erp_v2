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

static GATE: Semaphore = Semaphore::const_new(1);
static TEST_VERTICAL: Mutex<String> = Mutex::new(String::new());

fn numbered_vertical() -> String {
    TEST_VERTICAL.lock().unwrap().clone()
}

#[tokio::test]
#[ignore = "requires the migrated zoom_accounting_test database"]
async fn transaction_register_counts_each_event_once_and_money_only_from_cash() {
    let _gate = GATE.acquire().await.unwrap();
    let migrator = migrator_pool();
    reset(&migrator).await;
    create_user(&migrator, "transactions.admin", "transactions-admin", false)
        .await
        .unwrap();
    create_company(&migrator, "Test Transactions Trading")
        .await
        .unwrap();
    grant_membership(
        &migrator,
        "transactions.admin",
        "Test Transactions Trading",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    let app = app(test_config());
    let admin = sign_in(&app, "transactions.admin", "transactions-admin").await;
    let company = company_id(&migrator, "Test Transactions Trading").await;
    let books = setup_books(&app, &admin, &migrator, company).await;

    let capital = ok(
        &app,
        "POST",
        &format!("/companies/{company}/journals"),
        &admin,
        Some(
            &json!({
                "accounting_date": "2026-04-01",
                "description": "Owner capital",
                "reference": "TX-CAPITAL",
                "lines": [
                    {"account_id": books.bank_a, "description": "Bank", "debit": "500.000", "credit": "0.000"},
                    {"account_id": books.equity, "description": "Capital", "debit": "0.000", "credit": "500.000"}
                ]
            })
            .to_string(),
        ),
    )
    .await;
    ok(
        &app,
        "POST",
        &format!(
            "/companies/{company}/journals/{}/post",
            capital["id"].as_str().unwrap()
        ),
        &admin,
        Some(
            &json!({"version": capital["version"], "idempotency_key": "tx-capital-post"})
                .to_string(),
        ),
    )
    .await;

    let job = ok(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        &admin,
        Some(
            &json!({"code": "TX-JOB", "name": "Register job", "vertical_id": numbered_vertical()})
                .to_string(),
        ),
    )
    .await;
    let job_id = job["job"]["id"].as_str().unwrap().to_owned();
    let draft = ok(
        &app,
        "POST",
        &format!("/companies/{company}/invoices"),
        &admin,
        Some(
            &json!({
                "organization_id": books.customer,
                "vertical_id": numbered_vertical(),
                "document_date": "2026-04-02",
                "secondary_date": "2026-04-30",
                "reference": "tx-invoice",
                "description": "tx-invoice",
                "operation_reference": "",
                "lines": [{
                    "description": "Stand",
                    "quantity": "1",
                    "unit_price": "100.000",
                    "discount_kind": "amount",
                    "discount_value": "0.000",
                    "tax_code_id": books.zero,
                    "revenue_account_id": books.revenue
                }]
            })
            .to_string(),
        ),
    )
    .await;
    let invoice_id = draft["id"].as_str().unwrap().to_owned();
    ok(
        &app,
        "PUT",
        &format!("/companies/{company}/job-links/sales_invoice/{invoice_id}"),
        &admin,
        Some(&json!({"job_id": job_id}).to_string()),
    )
    .await;
    let draft = ok(
        &app,
        "GET",
        &format!("/companies/{company}/invoices/{invoice_id}"),
        &admin,
        None,
    )
    .await;
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/invoices/{invoice_id}/issue"),
        &admin,
        Some(&json!({"version": draft["version"], "idempotency_key": "tx-invoice"}).to_string()),
    )
    .await;

    let bill = ok(
        &app,
        "POST",
        &format!("/companies/{company}/bills"),
        &admin,
        Some(
            &json!({
                "organization_id": books.supplier,
                "vertical_id": numbered_vertical(),
                "bill_date": "2026-04-03",
                "supply_date": "2026-04-03",
                "due_date": "2026-04-30",
                "supplier_document_number": "TX-BILL",
                "description": "tx-bill",
                "lines": [{
                    "description": "Hire",
                    "quantity": "1",
                    "unit_price": "50.000",
                    "discount_kind": "amount",
                    "discount_value": "0.000",
                    "tax_code_id": books.zero,
                    "account_id": books.expense,
                    "classification": "expense",
                    "recoverable": false
                }]
            })
            .to_string(),
        ),
    )
    .await;
    ok(
        &app,
        "POST",
        &format!(
            "/companies/{company}/bills/{}/post",
            bill["id"].as_str().unwrap()
        ),
        &admin,
        Some(&json!({"version": bill["version"], "idempotency_key": "tx-bill-post"}).to_string()),
    )
    .await;

    let receipt = ok(
        &app,
        "POST",
        &format!("/companies/{company}/receipts"),
        &admin,
        Some(
            &json!({
                "idempotency_key": "tx-receipt",
                "organization_id": books.customer,
                "vertical_id": numbered_vertical(),
                "receipt_date": "2026-04-05",
                "cash_account_id": books.bank_a,
                "amount": "40.000",
                "reference": "tx-receipt",
                "description": "tx-receipt",
                "allocations": [{"invoice_id": invoice_id, "amount": "40.000"}]
            })
            .to_string(),
        ),
    )
    .await;
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/supplier-payments"),
        &admin,
        Some(
            &json!({
                "idempotency_key": "tx-payment",
                "organization_id": books.supplier,
                "payment_date": "2026-04-06",
                "cash_account_id": books.bank_a,
                "amount": "20.000",
                "reference": "tx-payment",
                "description": "tx-payment",
                "liability_role": "accounts_payable",
                "vertical_id": numbered_vertical(),
                "allocations": []
            })
            .to_string(),
        ),
    )
    .await;
    let transfer = ok(
        &app,
        "POST",
        &format!("/companies/{company}/bank-transfers"),
        &admin,
        Some(
            &json!({
                "idempotency_key": "tx-transfer",
                "mode": "same_day",
                "source_bank_account_id": books.bank_a_id,
                "destination_bank_account_id": books.bank_b_id,
                "source_ledger_account_id": books.bank_a,
                "destination_ledger_account_id": books.bank_b,
                "amount": "100.000",
                "accounting_date": "2026-04-07",
                "reference": "tx-transfer",
                "notes": "test"
            })
            .to_string(),
        ),
    )
    .await;
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/bank-charges"),
        &admin,
        Some(&json!({"idempotency_key": "tx-charge", "bank_account_id": books.bank_a_id, "amount": "1.500", "accounting_date": "2026-04-08", "notes": "Fee"}).to_string()),
    )
    .await;
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/bank-interest"),
        &admin,
        Some(&json!({"idempotency_key": "tx-interest", "bank_account_id": books.bank_b_id, "amount": "0.250", "accounting_date": "2026-04-09", "notes": "Interest"}).to_string()),
    )
    .await;
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/receipts/{}/reverse", receipt["id"].as_str().unwrap()),
        &admin,
        Some(&json!({"idempotency_key": "tx-receipt-reverse", "reversal_date": "2026-04-10", "reason": "Cheque returned"}).to_string()),
    )
    .await;
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/bank-transfers/{}/reverse", transfer["id"].as_str().unwrap()),
        &admin,
        Some(&json!({"idempotency_key": "tx-transfer-reverse", "reversal_date": "2026-04-11", "reason": "Wrong account"}).to_string()),
    )
    .await;

    let april = report(&app, &admin, company, "from=2026-04-01&to=2026-04-30").await;
    let rows = april["rows"].as_array().unwrap();
    assert_eq!(april["total_rows"], 12, "{april}");
    let count = |kind: &str| rows.iter().filter(|row| row["kind"] == kind).count();
    assert_eq!(count("journal"), 1);
    assert_eq!(count("sales_invoice"), 1);
    assert_eq!(count("supplier_bill"), 1);
    assert_eq!(count("customer_receipt"), 2);
    assert_eq!(count("supplier_payment"), 1);
    assert_eq!(count("bank_transfer"), 4);
    assert_eq!(count("bank_charge"), 1);
    assert_eq!(count("bank_interest"), 1);

    // An unpaid sale and a bill are values, not money.
    let invoice = rows
        .iter()
        .find(|row| row["kind"] == "sales_invoice")
        .unwrap();
    assert_eq!(invoice["amount"], "100.000");
    assert_eq!(invoice["money_in"], "0.000");
    assert_eq!(invoice["party"], "Register Customer");
    assert_eq!(invoice["jobs"], "TX-JOB");
    let bill_row = rows
        .iter()
        .find(|row| row["kind"] == "supplier_bill")
        .unwrap();
    assert_eq!(bill_row["money_out"], "0.000");
    let receipts: Vec<&Value> = rows
        .iter()
        .filter(|row| row["kind"] == "customer_receipt")
        .collect();
    assert_eq!(receipts[0]["status"], "reversed");
    assert_eq!(receipts[0]["money_in"], "40.000");
    assert_eq!(receipts[1]["status"], "reversal");
    assert_eq!(receipts[1]["money_out"], "40.000");
    assert_eq!(receipts[1]["amount"], "-40.000");
    assert_eq!(receipts[0]["number"], receipts[1]["number"]);
    for leg in rows.iter().filter(|row| row["kind"] == "bank_transfer") {
        assert_eq!(leg["money_in"], "0.000");
        assert_eq!(leg["money_out"], "0.000");
        assert_eq!(leg["jobs"], Value::Null);
    }

    let totals = &april["totals"];
    assert_eq!(totals["count"], 12);
    assert_eq!(totals["money_in"], "540.250");
    assert_eq!(totals["money_out"], "61.500");
    assert_eq!(totals["net_money"], "478.750");
    assert_eq!(totals["transfers_in"], "200.000");
    assert_eq!(totals["transfers_out"], "200.000");
    let ledger_cash = trial_net(&app, &admin, company, "2026-04-30", "1210").await
        + trial_net(&app, &admin, company, "2026-04-30", "1220").await;
    assert_eq!(ledger_cash, millimes(&totals["net_money"]));

    // The cutoff decides whether the reversal exists yet.
    let early = report(&app, &admin, company, "from=2026-04-01&to=2026-04-09").await;
    assert_eq!(early["total_rows"], 9);
    assert_eq!(early["totals"]["money_out"], "21.500");
    assert!(
        early["rows"]
            .as_array()
            .unwrap()
            .iter()
            .all(|row| row["status"] == "posted")
    );

    // Filters.
    let transfers = report(
        &app,
        &admin,
        company,
        "from=2026-04-01&to=2026-04-09&types=bank_transfer",
    )
    .await;
    assert_eq!(transfers["total_rows"], 2);
    let bank_a = report(
        &app,
        &admin,
        company,
        &format!("from=2026-04-01&to=2026-04-30&account_id={}", books.bank_a),
    )
    .await;
    assert_eq!(bank_a["total_rows"], 7);
    let reversals = report(
        &app,
        &admin,
        company,
        "from=2026-04-01&to=2026-04-30&status=reversal",
    )
    .await;
    assert_eq!(reversals["total_rows"], 3);
    let customer = report(
        &app,
        &admin,
        company,
        &format!(
            "from=2026-04-01&to=2026-04-30&organization_id={}",
            books.customer
        ),
    )
    .await;
    assert_eq!(customer["total_rows"], 3);
    let job_rows = report(
        &app,
        &admin,
        company,
        &format!("from=2026-04-01&to=2026-04-30&job_id={job_id}"),
    )
    .await;
    assert_eq!(job_rows["total_rows"], 1);
    let searched = report(
        &app,
        &admin,
        company,
        "from=2026-04-01&to=2026-04-30&search=register%20supplier",
    )
    .await;
    assert_eq!(searched["total_rows"], 2);
    let refused = call(
        &app,
        "GET",
        &format!("/companies/{company}/reports/transactions?types=nope"),
        Some(&admin),
        None,
    )
    .await;
    assert_eq!(refused.0, StatusCode::UNPROCESSABLE_ENTITY);

    // Paging keeps the totals; the export returns every row with the same totals.
    let paged = report(
        &app,
        &admin,
        company,
        "from=2026-04-01&to=2026-04-30&limit=2&offset=4",
    )
    .await;
    assert_eq!(paged["rows"].as_array().unwrap().len(), 2);
    assert_eq!(paged["totals"], april["totals"]);
    assert_eq!(paged["truncated"], true);
    let export = report(
        &app,
        &admin,
        company,
        "from=2026-04-01&to=2026-04-30&all=true",
    )
    .await;
    let exported = export["rows"].as_array().unwrap();
    assert_eq!(exported.len(), 12);
    assert_eq!(export["truncated"], false);
    assert_eq!(export["totals"], april["totals"]);
    let summed: i64 = exported.iter().map(|row| millimes(&row["money_in"])).sum();
    assert_eq!(summed, millimes(&totals["money_in"]));

    // Document lists search number, party, and references on the server.
    let found = report_list(&app, &admin, company, "invoices?search=register%20cust").await;
    assert_eq!(found["total_count"], 1);
    assert_eq!(found["invoices"].as_array().unwrap().len(), 1);
    let by_reference = report_list(&app, &admin, company, "invoices?search=TX-INV").await;
    assert_eq!(by_reference["total_count"], 1);
    let none = report_list(&app, &admin, company, "invoices?search=nothing%25here").await;
    assert_eq!(none["total_count"], 0);
    assert_eq!(none["total_amount"], "0.000");
    let receipts = report_list(&app, &admin, company, "receipts?search=tx-receipt").await;
    assert_eq!(receipts["total_count"], 1);
    let quotations = report_list(&app, &admin, company, "quotations?search=tx").await;
    assert_eq!(quotations["total_count"], 0);
}

async fn report_list(app: &axum::Router, token: &str, company: Uuid, path: &str) -> Value {
    ok(
        app,
        "GET",
        &format!("/companies/{company}/{path}"),
        token,
        None,
    )
    .await
}

fn millimes(value: &Value) -> i64 {
    let text = value.as_str().unwrap();
    let negative = text.starts_with('-');
    let digits: i64 = text
        .trim_start_matches('-')
        .replace('.', "")
        .parse()
        .unwrap();
    if negative { -digits } else { digits }
}

async fn report(app: &axum::Router, token: &str, company: Uuid, query: &str) -> Value {
    ok(
        app,
        "GET",
        &format!("/companies/{company}/reports/transactions?{query}"),
        token,
        None,
    )
    .await
}

async fn trial_net(app: &axum::Router, token: &str, company: Uuid, to: &str, code: &str) -> i64 {
    let report = ok(
        app,
        "GET",
        &format!("/companies/{company}/reports/trial-balance?to={to}"),
        token,
        None,
    )
    .await;
    let account = report["accounts"]
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["code"] == code)
        .unwrap()
        .clone();
    millimes(&account["debit"]) - millimes(&account["credit"])
}

struct Books {
    bank_a: String,
    bank_b: String,
    bank_a_id: String,
    bank_b_id: String,
    equity: String,
    revenue: String,
    expense: String,
    zero: String,
    customer: String,
    supplier: String,
}

async fn setup_books(app: &axum::Router, admin: &str, migrator: &PgPool, company: Uuid) -> Books {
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
        "POST",
        &format!("/companies/{company}/fiscal-periods"),
        admin,
        Some(
            &json!({"name": "2026", "starts_on": "2026-01-01", "ends_on": "2026-12-31"})
                .to_string(),
        ),
    )
    .await;
    let receivable = account(app, admin, company, "1100", "Receivable", "asset", "asset").await;
    let cash = account(app, admin, company, "1200", "Cash", "asset", "asset").await;
    let bank_a = account(app, admin, company, "1210", "Bank A", "asset", "asset").await;
    let bank_b = account(app, admin, company, "1220", "Bank B", "asset", "asset").await;
    let input = account(app, admin, company, "1300", "Input VAT", "asset", "asset").await;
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
    let output = account(
        app,
        admin,
        company,
        "2100",
        "Output VAT",
        "liability",
        "liability",
    )
    .await;
    let equity = account(app, admin, company, "3900", "Capital", "equity", "equity").await;
    let revenue = account(app, admin, company, "4000", "Sales", "income", "revenue").await;
    let interest = account(app, admin, company, "4900", "Interest", "income", "revenue").await;
    let expense = account(
        app,
        admin,
        company,
        "5000",
        "Hire",
        "expense",
        "cost_of_sales",
    )
    .await;
    let charges = account(
        app,
        admin,
        company,
        "5900",
        "Bank charges",
        "expense",
        "cost_of_sales",
    )
    .await;
    for (role, id) in [
        ("accounts_receivable", &receivable),
        ("accounts_payable", &payable),
        ("opening_balance_equity", &equity),
        ("vat_output", &output),
        ("vat_input", &input),
        ("default_cash", &cash),
        ("bank_charges", &charges),
        ("bank_interest", &interest),
    ] {
        ok(
            app,
            "PUT",
            &format!("/companies/{company}/control-accounts"),
            admin,
            Some(&json!({"role": role, "account_id": id}).to_string()),
        )
        .await;
    }
    let mut banks = Vec::new();
    for (name, ledger, number) in [
        ("Operating", &bank_a, "11112222"),
        ("Reserve", &bank_b, "33334444"),
    ] {
        banks.push(
            ok(
                app,
                "POST",
                &format!("/companies/{company}/bank-accounts"),
                admin,
                Some(
                    &json!({
                        "display_name": name,
                        "bank_name": "Test Bank",
                        "account_holder": "Test Transactions Trading",
                        "account_number": number,
                        "ledger_account_id": ledger
                    })
                    .to_string(),
                ),
            )
            .await["id"]
                .as_str()
                .unwrap()
                .to_owned(),
        );
    }
    let events: Uuid = sqlx::query_scalar(
        "INSERT INTO business_verticals (company_id, code, name)
         VALUES ($1, 'EVN', 'Zoom Events') RETURNING id",
    )
    .bind(company)
    .fetch_one(migrator)
    .await
    .unwrap();
    *TEST_VERTICAL.lock().unwrap() = events.to_string();
    for (code, group) in [("JNL", true), ("TRF", true)] {
        sqlx::query(
            "SELECT initialize_reference_series($1, NULL, $2, $3, $4, 1, 'Register test series')",
        )
        .bind(company)
        .bind(None::<Uuid>)
        .bind(group)
        .bind(code)
        .execute(migrator)
        .await
        .unwrap();
    }
    for (kind, prefix) in [
        ("invoice", "INV"),
        ("receipt", "RCT"),
        ("bill", "BILL"),
        ("payment", "PAY"),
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
    let zero = ok(
        app,
        "POST",
        &format!("/companies/{company}/tax-codes"),
        admin,
        Some(
            &json!({
                "code": "ZERO", "name": "Out of scope", "treatment": "out_of_scope",
                "rate": "0.000", "output_account_id": null, "input_account_id": null
            })
            .to_string(),
        ),
    )
    .await;
    let customer = party(app, admin, company, "Register Customer", true, false).await;
    let supplier = party(app, admin, company, "Register Supplier", false, true).await;
    Books {
        bank_a,
        bank_b,
        bank_a_id: banks[0].clone(),
        bank_b_id: banks[1].clone(),
        equity,
        revenue,
        expense,
        zero: zero["id"].as_str().unwrap().to_owned(),
        customer,
        supplier,
    }
}

async fn party(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    name: &str,
    customer: bool,
    supplier: bool,
) -> String {
    ok(
        app,
        "POST",
        &format!("/companies/{company}/organizations"),
        token,
        Some(
            &json!({
                "name": name,
                "is_customer": customer,
                "is_supplier": supplier,
                "billing_address": "Manama",
                "tax_identifier": "200000001",
                "phone": "",
                "email": "",
                "duplicate_confirmed": true
            })
            .to_string(),
        ),
    )
    .await["id"]
        .as_str()
        .unwrap()
        .to_owned()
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
    let companies = "(SELECT id FROM companies WHERE name LIKE 'Test Transactions %')";
    for table in [
        "job_allocations",
        "receipt_allocations",
        "customer_receipts",
        "sales_invoices",
        "supplier_payment_allocations",
        "supplier_payments",
        "supplier_bills",
        "jobs",
        "bank_adjustments",
        "bank_transfers",
        "journals",
        "bank_accounts",
    ] {
        sqlx::query(sqlx::AssertSqlSafe(format!(
            "DELETE FROM {table} WHERE company_id IN {companies}"
        )))
        .execute(pool)
        .await
        .unwrap();
    }
    sqlx::query("DELETE FROM companies WHERE name LIKE 'Test Transactions %'")
        .execute(pool)
        .await
        .unwrap();
    sqlx::query("DELETE FROM users WHERE username LIKE 'transactions.%'")
        .execute(pool)
        .await
        .unwrap();
}

async fn sign_in(app: &axum::Router, username: &str, password: &str) -> String {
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

async fn company_id(pool: &PgPool, name: &str) -> Uuid {
    sqlx::query_scalar("SELECT id FROM companies WHERE name = $1")
        .bind(name)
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
    (status, String::from_utf8_lossy(&bytes).into_owned())
}
