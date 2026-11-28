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
async fn receivables_as_of_reconcile_rows_buckets_customers_and_ledger() {
    let _gate = GATE.acquire().await.unwrap();
    let migrator = migrator_pool();
    reset(&migrator).await;
    create_user(&migrator, "receivables.admin", "receivables-admin", false)
        .await
        .unwrap();
    create_company(&migrator, "Test Receivables Trading")
        .await
        .unwrap();
    grant_membership(
        &migrator,
        "receivables.admin",
        "Test Receivables Trading",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    let app = app(test_config());
    let admin = sign_in(&app, "receivables.admin", "receivables-admin").await;
    let company = company_id(&migrator, "Test Receivables Trading").await;
    let books = setup_books(&app, &admin, &migrator, company).await;
    let alpha = books.customers[0].clone();
    let beta = books.customers[1].clone();

    let a1 = issue(
        &app,
        &admin,
        company,
        &books,
        &alpha,
        "2026-01-10",
        "2026-01-31",
        "100.000",
        &books.standard,
        "receivable-a1",
    )
    .await;
    let a2 = issue(
        &app,
        &admin,
        company,
        &books,
        &alpha,
        "2026-02-01",
        "2026-03-15",
        "50.000",
        &books.zero,
        "receivable-a2",
    )
    .await;
    let b1 = issue(
        &app,
        &admin,
        company,
        &books,
        &beta,
        "2026-01-05",
        "2026-01-05",
        "200.000",
        &books.zero,
        "receivable-b1",
    )
    .await;
    assert_eq!(a1["total"], "110.000");
    let paid_a1 = ok(
        &app,
        "POST",
        &format!("/companies/{company}/receipts"),
        &admin,
        Some(&receipt(
            &alpha,
            "2026-02-20",
            &books.cash,
            "60.000",
            "receivable-receipt-a",
            Some(a1["id"].as_str().unwrap()),
        )),
    )
    .await;
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/receipts"),
        &admin,
        Some(&receipt(
            &beta,
            "2026-02-25",
            &books.cash,
            "30.000",
            "receivable-receipt-b",
            None,
        )),
    )
    .await;
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/customer-corrections"),
        &admin,
        Some(&correction(
            b1["id"].as_str().unwrap(),
            "additional_charge",
            "2026-02-10",
            "receivable-charge-b",
            Some("20.000"),
        )),
    )
    .await;
    ok(
        &app,
        "POST",
        &format!(
            "/companies/{company}/receipts/{}/reverse",
            paid_a1["id"].as_str().unwrap()
        ),
        &admin,
        Some(
            &json!({
                "idempotency_key": "receivable-reverse-a",
                "reversal_date": "2026-03-01",
                "reason": "Cheque returned"
            })
            .to_string(),
        ),
    )
    .await;
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/customer-corrections"),
        &admin,
        Some(&correction(
            a2["id"].as_str().unwrap(),
            "credit",
            "2026-03-20",
            "receivable-credit-a2",
            None,
        )),
    )
    .await;

    // Before the charge: A1 not yet due, B1 15 days late.
    let january = register(&app, &admin, company, "as_of=2026-01-20").await;
    assert_eq!(january["total_rows"], 2);
    let a1_row = row(&january, "receivable-a1");
    assert_eq!(a1_row["due_status"], "not_due");
    assert_eq!(a1_row["payment_status"], "not_paid");
    assert_eq!(row(&january, "receivable-b1")["bucket"], "days_1_30");
    assert_eq!(january["totals"]["outstanding"], "310.000");
    assert_eq!(january["totals"]["overdue"], "200.000");

    // After the receipt and charge, before the reversal and credit.
    let february = register(&app, &admin, company, "as_of=2026-02-25").await;
    assert_eq!(february["total_rows"], 4);
    let a1_row = row(&february, "receivable-a1");
    assert_eq!(a1_row["outstanding"], "50.000");
    assert_eq!(a1_row["paid"], "60.000");
    assert_eq!(a1_row["payment_status"], "partly_paid");
    assert_eq!(a1_row["due_status"], "overdue");
    assert_eq!(a1_row["days_overdue"], 25);
    assert_eq!(a1_row["bucket"], "days_1_30");
    assert_eq!(row(&february, "receivable-a2")["due_status"], "not_due");
    assert_eq!(row(&february, "receivable-b1")["bucket"], "days_31_60");
    let charge = february["rows"]
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["kind"] == "customer_charge")
        .unwrap()
        .clone();
    assert_eq!(charge["due_status"], "no_due_date");
    assert_eq!(charge["bucket"], "no_due_date");
    assert_eq!(charge["outstanding"], "20.000");
    let totals = &february["totals"];
    assert_eq!(totals["outstanding"], "320.000");
    assert_eq!(totals["overdue"], "250.000");
    assert_eq!(totals["not_due"], "50.000");
    assert_eq!(totals["no_due_date"], "20.000");
    assert_eq!(totals["no_due_date_count"], 1);
    let buckets = &totals["buckets"];
    let bucket_sum: i64 = [
        "current",
        "days_1_30",
        "days_31_60",
        "days_61_90",
        "days_over_90",
        "no_due_date",
    ]
    .iter()
    .map(|name| millimes(&buckets[*name]))
    .sum();
    assert_eq!(bucket_sum, millimes(&totals["outstanding"]));
    let reconciliation = &february["reconciliation"];
    assert_eq!(reconciliation["open_items"], "320.000");
    assert_eq!(reconciliation["unapplied_receipts"], "30.000");
    assert_eq!(reconciliation["customer_balance"], "290.000");
    assert_eq!(reconciliation["customer_subledger"], "290.000");
    assert_eq!(reconciliation["control_balance"], "290.000");
    assert_eq!(reconciliation["matches_subledger"], true);

    // The reversal (1 March) reopens A1; the credit (20 March) settles A2.
    let march = register(&app, &admin, company, "as_of=2026-03-31").await;
    assert_eq!(row(&march, "receivable-a1")["outstanding"], "110.000");
    assert_eq!(row(&march, "receivable-a1")["bucket"], "days_31_60");
    assert_eq!(row(&march, "receivable-a2")["payment_status"], "paid");
    assert_eq!(row(&march, "receivable-a2")["due_status"], Value::Null);
    assert_eq!(row(&march, "receivable-b1")["bucket"], "days_61_90");
    assert_eq!(march["totals"]["outstanding"], "330.000");
    assert_eq!(march["reconciliation"]["customer_balance"], "300.000");
    assert_eq!(march["reconciliation"]["customer_subledger"], "300.000");
    assert_eq!(march["reconciliation"]["control_balance"], "300.000");
    assert_eq!(march["reconciliation"]["matches_subledger"], true);

    // Filters, search, and the full export use the same rows and totals.
    let overdue = register(&app, &admin, company, "as_of=2026-02-25&status=overdue").await;
    assert_eq!(overdue["total_rows"], 2);
    assert_eq!(overdue["totals"]["outstanding"], "250.000");
    assert_eq!(overdue["reconciliation"], Value::Null);
    let paid = register(&app, &admin, company, "as_of=2026-03-31&status=paid").await;
    assert_eq!(paid["total_rows"], 1);
    let no_due = register(&app, &admin, company, "as_of=2026-02-25&bucket=no_due_date").await;
    assert_eq!(no_due["total_rows"], 1);
    let searched = register(&app, &admin, company, "as_of=2026-02-25&search=beta").await;
    assert_eq!(searched["total_rows"], 2);
    let paged = register(&app, &admin, company, "as_of=2026-02-25&limit=1&offset=1").await;
    assert_eq!(paged["rows"].as_array().unwrap().len(), 1);
    assert_eq!(paged["totals"], february["totals"]);
    let export = register(&app, &admin, company, "as_of=2026-02-25&all=true").await;
    assert_eq!(export["rows"].as_array().unwrap().len(), 4);
    assert_eq!(export["totals"], february["totals"]);
    let exported: i64 = export["rows"]
        .as_array()
        .unwrap()
        .iter()
        .map(|row| millimes(&row["outstanding"]))
        .sum();
    assert_eq!(exported, millimes(&february["totals"]["outstanding"]));

    // Customer summaries add up to the same balance.
    let summary = ok(
        &app,
        "GET",
        &format!("/companies/{company}/receivables/customers?as_of=2026-02-25"),
        &admin,
        None,
    )
    .await;
    let customers = summary["customers"].as_array().unwrap();
    let beta_row = customers
        .iter()
        .find(|row| row["customer"] == "Beta Events")
        .unwrap();
    assert_eq!(beta_row["outstanding"], "220.000");
    assert_eq!(beta_row["unapplied_receipts"], "30.000");
    assert_eq!(beta_row["balance"], "190.000");
    let alpha_row = customers
        .iter()
        .find(|row| row["customer"] == "Alpha Trading")
        .unwrap();
    assert_eq!(alpha_row["overdue"], "50.000");
    assert_eq!(summary["totals"]["balance"], "290.000");
    assert_eq!(summary["reconciliation"]["customer_subledger"], "290.000");
    let late = ok(
        &app,
        "GET",
        &format!("/companies/{company}/receivables/customers?as_of=2026-01-20&status=overdue"),
        &admin,
        None,
    )
    .await;
    assert_eq!(late["customers"].as_array().unwrap().len(), 1);
}

fn row(report: &Value, reference: &str) -> Value {
    report["rows"]
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["reference"] == reference)
        .unwrap_or_else(|| panic!("{reference} missing from {report}"))
        .clone()
}

fn millimes(value: &Value) -> i64 {
    value.as_str().unwrap().replace('.', "").parse().unwrap()
}

async fn register(app: &axum::Router, token: &str, company: Uuid, query: &str) -> Value {
    ok(
        app,
        "GET",
        &format!("/companies/{company}/receivables/register?{query}"),
        token,
        None,
    )
    .await
}

struct Books {
    cash: String,
    revenue: String,
    standard: String,
    zero: String,
    customers: Vec<String>,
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
    let equity = account(
        app,
        admin,
        company,
        "3900",
        "Opening equity",
        "equity",
        "equity",
    )
    .await;
    let revenue = account(app, admin, company, "4000", "Sales", "income", "revenue").await;
    for (role, id) in [
        ("accounts_receivable", &receivable),
        ("accounts_payable", &payable),
        ("opening_balance_equity", &equity),
        ("vat_output", &output),
        ("vat_input", &input),
        ("default_cash", &cash),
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
    let events: Uuid = sqlx::query_scalar(
        "INSERT INTO business_verticals (company_id, code, name)
         VALUES ($1, 'EVN', 'Zoom Events') RETURNING id",
    )
    .bind(company)
    .fetch_one(migrator)
    .await
    .unwrap();
    *TEST_VERTICAL.lock().unwrap() = events.to_string();
    for (kind, prefix) in [
        ("invoice", "INV"),
        ("receipt", "RCT"),
        ("customer_credit", "CCN"),
        ("customer_charge", "CCH"),
        ("customer_refund", "CRF"),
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
    let standard = ok(
        app,
        "POST",
        &format!("/companies/{company}/tax-codes"),
        admin,
        Some(
            &json!({
                "code": "STD", "name": "Standard 10 percent", "treatment": "standard",
                "rate": "10.000", "output_account_id": output, "input_account_id": input
            })
            .to_string(),
        ),
    )
    .await;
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
    let mut customers = Vec::new();
    for name in ["Alpha Trading", "Beta Events"] {
        customers.push(
            ok(
                app,
                "POST",
                &format!("/companies/{company}/organizations"),
                admin,
                Some(&party(name)),
            )
            .await["id"]
                .as_str()
                .unwrap()
                .to_owned(),
        );
    }
    Books {
        cash,
        revenue,
        standard: standard["id"].as_str().unwrap().to_owned(),
        zero: zero["id"].as_str().unwrap().to_owned(),
        customers,
    }
}

#[allow(clippy::too_many_arguments)]
async fn issue(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    books: &Books,
    customer: &str,
    date: &str,
    due: &str,
    price: &str,
    tax: &str,
    key: &str,
) -> Value {
    let created = ok(
        app,
        "POST",
        &format!("/companies/{company}/invoices"),
        token,
        Some(
            &json!({
                "organization_id": customer,
                "vertical_id": numbered_vertical(),
                "document_date": date,
                "secondary_date": due,
                "reference": key,
                "description": key,
                "operation_reference": "",
                "lines": [{
                    "description": key,
                    "quantity": "1",
                    "unit_price": price,
                    "discount_kind": "amount",
                    "discount_value": "0.000",
                    "tax_code_id": tax,
                    "revenue_account_id": books.revenue
                }]
            })
            .to_string(),
        ),
    )
    .await;
    ok(
        app,
        "POST",
        &format!(
            "/companies/{company}/invoices/{}/issue",
            created["id"].as_str().unwrap()
        ),
        token,
        Some(&json!({"version": created["version"], "idempotency_key": key}).to_string()),
    )
    .await
}

fn receipt(
    customer: &str,
    date: &str,
    cash: &str,
    amount: &str,
    key: &str,
    invoice: Option<&str>,
) -> String {
    let allocations = match invoice {
        Some(invoice) => json!([{"invoice_id": invoice, "amount": amount}]),
        None => json!([]),
    };
    json!({
        "idempotency_key": key,
        "organization_id": customer,
        "vertical_id": numbered_vertical(),
        "receipt_date": date,
        "cash_account_id": cash,
        "amount": amount,
        "reference": key,
        "description": key,
        "allocations": allocations
    })
    .to_string()
}

fn correction(source: &str, kind: &str, date: &str, key: &str, amount: Option<&str>) -> String {
    let basis = if amount.is_some() {
        "amount"
    } else {
        "quantity"
    };
    json!({
        "idempotency_key": key,
        "source_id": source,
        "kind": kind,
        "correction_date": date,
        "reference": key,
        "description": key,
        "lines": [{
            "line_number": 1,
            "basis": basis,
            "quantity": if amount.is_some() { Value::Null } else { json!("1") },
            "net_amount": amount
        }]
    })
    .to_string()
}

fn party(name: &str) -> String {
    json!({
        "name": name,
        "is_customer": true,
        "is_supplier": false,
        "billing_address": "Manama",
        "tax_identifier": "200000001",
        "phone": "",
        "email": "",
        "duplicate_confirmed": true
    })
    .to_string()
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
    let companies = "(SELECT id FROM companies WHERE name LIKE 'Test Receivables %')";
    for table in [
        "customer_refund_applications",
        "customer_refunds",
        "customer_credit_allocations",
        "receipt_allocations",
        "customer_corrections",
        "customer_receipts",
        "sales_invoices",
        "journals",
    ] {
        sqlx::query(sqlx::AssertSqlSafe(format!(
            "DELETE FROM {table} WHERE company_id IN {companies}"
        )))
        .execute(pool)
        .await
        .unwrap();
    }
    sqlx::query("DELETE FROM companies WHERE name LIKE 'Test Receivables %'")
        .execute(pool)
        .await
        .unwrap();
    sqlx::query("DELETE FROM users WHERE username LIKE 'receivables.%'")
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
    let (status, body) = call(
        app,
        method,
        uri,
        Some(token).filter(|token| !token.is_empty()),
        body,
    )
    .await;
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
