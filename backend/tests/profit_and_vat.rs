//! Profit and loss, Bahrain VAT and expense classification, end to end.
//!
//! Acceptance example 1 (accrual): invoice 1,000 with 600 received, bill 300
//! with 200 paid. Revenue 1,000, expenses 300, profit 700, receivable 400,
//! payable 100.
//!
//! Acceptance example 2 (VAT 10%): sales 10,000 plus 1,000 output VAT, direct
//! costs 3,000 and running costs 2,000, both with recoverable 10% VAT. Gross
//! profit 7,000 (70%), net profit 5,000 (50%), input VAT 500, net VAT 500.
//! VAT never enters profit.

use std::sync::Mutex;

use axum::body::Body;
use axum::http::{Request, StatusCode};
use http_body_util::BodyExt;
use serde_json::{Value, json};
use sqlx::PgPool;
use std::sync::Arc;
use tokio::sync::Semaphore;
use tower::ServiceExt;
use uuid::Uuid;
use zoom_accounting_backend::{
    Config, PgProbe, VerticalGrant, api_router, create_company, create_user, grant_membership,
    lazy_pool,
};

const ADMIN_PASSWORD: &str = "Test-Profit-Admin-1";
const ACCOUNTANT_PASSWORD: &str = "Test-Profit-Accountant-1";
const DAY: &str = "2026-03-10";

static GATE: Semaphore = Semaphore::const_new(1);
static TEST_VERTICAL: Mutex<String> = Mutex::new(String::new());

fn numbered_vertical() -> String {
    TEST_VERTICAL.lock().unwrap().clone()
}

struct Books {
    app: axum::Router,
    admin: String,
    company: Uuid,
    cash: String,
    cost: String,
    running: String,
    revenue: String,
    standard: String,
    plain: String,
    customer: String,
    supplier: String,
}

async fn books(name: &str) -> Books {
    let migrator = migrator_pool();
    reset(&migrator).await;
    create_user(&migrator, "profit.user.admin", ADMIN_PASSWORD, false)
        .await
        .unwrap();
    create_user(
        &migrator,
        "profit.user.accountant",
        ACCOUNTANT_PASSWORD,
        false,
    )
    .await
    .unwrap();
    create_company(&migrator, name).await.unwrap();
    for (user, role) in [
        ("profit.user.admin", "company_administrator"),
        ("profit.user.accountant", "accountant"),
    ] {
        grant_membership(&migrator, user, name, role, &VerticalGrant::All)
            .await
            .unwrap();
    }
    let app = app(test_config());
    let admin = token(&app, "profit.user.admin", ADMIN_PASSWORD).await;
    let company = company_id(&migrator, name).await;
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
                "legal_name": "Profit Test W.L.L.",
                "address": "Manama",
                "tax_identifier": "220000077",
                "phone": "17000077",
                "email": "accounts@profit.test"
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
    let input_vat = account(&app, &admin, company, "1300", "Input VAT", "asset", "asset").await;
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
        "Running costs",
        "expense",
        "operating_expense",
    )
    .await;
    map_control(&app, &admin, company, "default_cash", &cash).await;
    map_control(&app, &admin, company, "accounts_receivable", &receivable).await;
    map_control(&app, &admin, company, "accounts_payable", &payable).await;
    map_control(&app, &admin, company, "vat_input", &input_vat).await;
    map_control(&app, &admin, company, "vat_output", &output_vat).await;
    map_control(&app, &admin, company, "opening_balance_equity", &equity).await;
    let vertical: Uuid = sqlx::query_scalar(
        "INSERT INTO business_verticals (company_id, code, name)
         VALUES ($1, 'EVN', 'Zoom Events')
         RETURNING id",
    )
    .bind(company)
    .fetch_one(&migrator)
    .await
    .unwrap();
    *TEST_VERTICAL.lock().unwrap() = vertical.to_string();
    sqlx::query(
        "SELECT initialize_reference_series($1, NULL, $2, false, 'JNL', 1, 'Test journal series')",
    )
    .bind(company)
    .bind(vertical)
    .execute(&migrator)
    .await
    .unwrap();
    for (kind, prefix) in [
        ("invoice", "INV"),
        ("receipt", "RCT"),
        ("bill", "BILL"),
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
                "code": "VAT10",
                "name": "VAT 10%",
                "treatment": "standard",
                "rate": "10.000",
                "output_account_id": output_vat,
                "input_account_id": input_vat
            })
            .to_string(),
        ),
    )
    .await["id"]
        .as_str()
        .unwrap()
        .to_owned();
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
    .await["id"]
        .as_str()
        .unwrap()
        .to_owned();
    let customer = party(&app, &admin, company, "Gulf Customer", false).await;
    let supplier = party(&app, &admin, company, "Harbour Supplier", true).await;
    Books {
        app,
        admin,
        company,
        cash,
        cost,
        running,
        revenue,
        standard,
        plain,
        customer,
        supplier,
    }
}

#[tokio::test]
#[ignore]
async fn acceptance_example_one_accrual_profit_receivable_and_payable() {
    let _permit = GATE.acquire().await.unwrap();
    let b = books("Test Profit One").await;
    let (app, admin, company) = (&b.app, b.admin.as_str(), b.company);

    let invoice = issue_invoice(&b, "1000.000", &b.plain, "invoice-one").await;
    assert_eq!(invoice["total"], "1000.000", "{invoice}");
    ok(
        app,
        "POST",
        &format!("/companies/{company}/receipts"),
        admin,
        Some(
            &json!({
                "idempotency_key": "receipt-one",
                "organization_id": b.customer,
                "receipt_date": DAY,
                "cash_account_id": b.cash,
                "amount": "600.000",
                "reference": "Part payment",
                "description": "Part payment",
                "vertical_id": numbered_vertical(),
                "allocations": [{"invoice_id": invoice["id"], "amount": "600.000"}]
            })
            .to_string(),
        ),
    )
    .await;

    let bill = post_bill(
        &b,
        "SUPBILL-1",
        "300.000",
        &b.plain,
        Some(&b.running),
        false,
    )
    .await;
    assert_eq!(bill["total"], "300.000", "{bill}");
    ok(
        app,
        "POST",
        &format!("/companies/{company}/supplier-payments"),
        admin,
        Some(
            &json!({
                "organization_id": b.supplier,
                "vertical_id": numbered_vertical(),
                "payment_date": DAY,
                "cash_account_id": b.cash,
                "amount": "200.000",
                "reference": "payment-one",
                "description": "Supplier payment",
                "liability_role": "accounts_payable",
                "idempotency_key": "payment-one",
                "allocations": [{"target_id": bill["id"], "amount": "200.000"}]
            })
            .to_string(),
        ),
    )
    .await;

    let report = profit(&b).await;
    // Accrual: the issued invoice and posted bill count in full, and the
    // statement says receipts and supplier payments are not income or expense.
    let basis = report["basis"].as_str().unwrap();
    assert!(basis.starts_with("Posted journals"), "{report}");
    assert!(
        basis.contains("Receipts, supplier payments, recoverable VAT"),
        "{report}"
    );
    assert_eq!(report["revenue"], "1000.000", "{report}");
    assert_eq!(report["total_income"], "1000.000", "{report}");
    assert_eq!(report["total_expenses"], "300.000", "{report}");
    assert_eq!(report["operating_expenses"], "300.000", "{report}");
    assert_eq!(report["net_profit"], "700.000", "{report}");
    assert_eq!(report["net_margin"], "70.00", "{report}");
    // No direct cost was booked, so a 100% gross margin would mislead.
    assert!(report["gross_margin"].is_null(), "{report}");
    assert!(
        report["notices"]
            .as_array()
            .unwrap()
            .iter()
            .any(|notice| notice.as_str().unwrap().contains("No direct costs")),
        "{report}"
    );
    // Cash received or paid does not change accrual profit.
    expect_balance(app, admin, company, "1200", "400.000", "0.000").await;
    expect_balance(app, admin, company, "2000", "0.000", "100.000").await;
    expect_balance(app, admin, company, "1000", "400.000", "0.000").await;
}

#[tokio::test]
#[ignore]
async fn acceptance_example_two_bahrain_vat_stays_out_of_profit() {
    let _permit = GATE.acquire().await.unwrap();
    let b = books("Test Profit Two").await;
    let (app, admin, company) = (&b.app, b.admin.as_str(), b.company);

    let invoice = issue_invoice(&b, "10000.000", &b.standard, "invoice-two").await;
    assert_eq!(invoice["total"], "11000.000", "{invoice}");
    let bill = post_bill(
        &b,
        "SUPBILL-2",
        "3000.000",
        &b.standard,
        Some(&b.cost),
        true,
    )
    .await;
    assert_eq!(bill["total"], "3300.000", "{bill}");
    let draft = ok(
        app,
        "POST",
        &format!("/companies/{company}/expenses"),
        admin,
        Some(
            &json!({
                "organization_id": null,
                "vertical_id": numbered_vertical(),
                "settlement": "paid",
                "expense_date": DAY,
                "cash_account_id": b.cash,
                "description": "Office rent",
                "supplier_document_number": "",
                "lines": [expense_line("Office rent", "2000.000", &b.standard, Some(&b.running), true)]
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(draft["total"], "2200.000", "{draft}");
    post_expense(&b, &draft, "expense-two").await;

    let report = profit(&b).await;
    assert_eq!(report["revenue"], "10000.000", "{report}");
    assert_eq!(report["cost_of_sales"], "3000.000", "{report}");
    assert_eq!(report["gross_profit"], "7000.000", "{report}");
    assert_eq!(report["gross_margin"], "70.00", "{report}");
    assert_eq!(report["operating_expenses"], "2000.000", "{report}");
    assert_eq!(report["operating_profit"], "5000.000", "{report}");
    assert_eq!(report["net_profit"], "5000.000", "{report}");
    assert_eq!(report["net_margin"], "50.00", "{report}");
    assert_eq!(report["total_income"], "10000.000", "{report}");
    assert_eq!(report["total_expenses"], "5000.000", "{report}");
    assert_eq!(report["vat_summary"]["output_vat"], "1000.000", "{report}");
    assert_eq!(
        report["vat_summary"]["recoverable_input_vat"], "500.000",
        "{report}"
    );
    assert_eq!(report["vat_summary"]["net_movement"], "500.000", "{report}");
    assert!(report["notices"].as_array().unwrap().is_empty(), "{report}");
    // Every section's breakdown adds up to its total, VAT excluded, and the
    // comparative column carries the previous period's totals.
    let sum = |section: &str| {
        report["breakdown"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|line| line["section"] == section)
            .map(|line| {
                line["amount"]
                    .as_str()
                    .unwrap()
                    .parse::<rust_decimal::Decimal>()
                    .unwrap()
            })
            .sum::<rust_decimal::Decimal>()
            .to_string()
    };
    assert_eq!(sum("revenue"), "10000.000", "{report}");
    assert_eq!(sum("cost_of_sales"), "3000.000", "{report}");
    assert_eq!(sum("operating_expense"), "2000.000", "{report}");
    assert_eq!(report["comparative"]["net_profit"], "0.000", "{report}");
    assert_eq!(report["comparative"]["revenue"], "0.000", "{report}");
    // For reference beside the statement: what was billed and spent including
    // VAT. The invoice is 11,000; the bill and the expense 3,300 and 2,200.
    let gross = &report["gross_totals"];
    assert_eq!(gross["sales_incl_vat"], "11000.000", "{report}");
    assert_eq!(gross["credit_notes_incl_vat"], "0.000", "{report}");
    assert_eq!(gross["net_sales_incl_vat"], "11000.000", "{report}");
    assert_eq!(gross["purchases_incl_vat"], "5500.000", "{report}");
    assert_eq!(gross["vat_settled"], "0.000", "{report}");
    expect_balance(app, admin, company, "2100", "0.000", "1000.000").await;
    expect_balance(app, admin, company, "1300", "500.000", "0.000").await;

    // Paying VAT to the tax authority is a manual journal on the VAT
    // account: it settles VAT and is not an expense.
    let output_vat = trial_account_id(app, admin, company, "2100").await;
    let journal = ok(
        app,
        "POST",
        &format!("/companies/{company}/journals"),
        admin,
        Some(
            &json!({
                "vertical_id": null,
                "accounting_date": DAY,
                "description": "VAT paid to NBR",
                "reference": null,
                "lines": [
                    {"account_id": output_vat, "description": "VAT paid to NBR", "debit": "500.000", "credit": "0.000"},
                    {"account_id": b.cash, "description": "VAT paid to NBR", "debit": "0.000", "credit": "500.000"}
                ]
            })
            .to_string(),
        ),
    )
    .await;
    ok(
        app,
        "POST",
        &format!(
            "/companies/{company}/journals/{}/post",
            journal["id"].as_str().unwrap()
        ),
        admin,
        Some(
            &json!({"version": journal["version"], "idempotency_key": "vat-paid-two"}).to_string(),
        ),
    )
    .await;
    let report = profit(&b).await;
    assert_eq!(report["net_profit"], "5000.000", "{report}");
    assert_eq!(report["vat_summary"]["output_vat"], "1000.000", "{report}");
    assert_eq!(report["gross_totals"]["vat_settled"], "500.000", "{report}");
    assert_eq!(
        report["gross_totals"]["net_sales_incl_vat"], "11000.000",
        "{report}"
    );
}

#[tokio::test]
#[ignore]
async fn expense_category_decides_the_expense_account() {
    let _permit = GATE.acquire().await.unwrap();
    let b = books("Test Profit Categories").await;
    let (app, admin, company) = (&b.app, b.admin.as_str(), b.company);
    let accountant = token(app, "profit.user.accountant", ACCOUNTANT_PASSWORD).await;
    let categories = format!("/companies/{company}/expense-categories");

    // Mapping a category to a profit and loss line is an accounting setting.
    let (status, body) = call(
        app,
        "POST",
        &categories,
        Some(&accountant),
        Some(&json!({"name": "Haulage test", "default_account_id": b.cost}).to_string()),
    )
    .await;
    assert_eq!(status, StatusCode::FORBIDDEN, "{body}");
    let freight = ok(
        app,
        "POST",
        &categories,
        admin,
        Some(&json!({"name": "Haulage test", "default_account_id": b.cost}).to_string()),
    )
    .await;
    assert_eq!(freight["default_account_code"], "5000", "{freight}");
    let freight_id = freight["id"].as_str().unwrap();
    let freight_uri = format!("{categories}/{freight_id}");

    // A rename without the account keeps the mapping, for any bookkeeper.
    let renamed = ok(
        app,
        "PUT",
        &freight_uri,
        &accountant,
        Some(&json!({"name": "Haulage test renamed", "active": true}).to_string()),
    )
    .await;
    assert_eq!(renamed["default_account_id"], b.cost.as_str(), "{renamed}");
    let (status, body) = call(
        app,
        "PUT",
        &freight_uri,
        Some(&accountant),
        Some(
            &json!({"name": "Haulage test renamed", "active": true, "default_account_id": null})
                .to_string(),
        ),
    )
    .await;
    assert_eq!(status, StatusCode::FORBIDDEN, "{body}");

    // A blank expense line follows the category's account.
    let mapped = paid_expense(&b, Some(freight_id), "Container haulage", "120.000").await;
    post_expense(&b, &mapped, "expense-mapped").await;
    // With no category, the company's only running-cost account is used.
    let unmapped = paid_expense(&b, None, "Stationery", "30.000").await;
    post_expense(&b, &unmapped, "expense-unmapped").await;
    // A supplier bill with a blank expense line follows the same rule.
    post_bill(&b, "SUPBILL-3", "45.000", &b.plain, None, false).await;
    let report = profit(&b).await;
    assert_eq!(report["cost_of_sales"], "120.000", "{report}");
    assert_eq!(report["operating_expenses"], "75.000", "{report}");
    // The statement shows what makes up each total: the expense category, or
    // the account name for postings without one; amounts net of VAT.
    let breakdown: Vec<(String, String, String)> = report["breakdown"]
        .as_array()
        .unwrap()
        .iter()
        .map(|line| {
            (
                line["section"].as_str().unwrap().to_owned(),
                line["label"].as_str().unwrap().to_owned(),
                line["amount"].as_str().unwrap().to_owned(),
            )
        })
        .collect();
    assert!(
        breakdown.contains(&(
            "cost_of_sales".into(),
            "Haulage test renamed".into(),
            "120.000".into()
        )),
        "{report}"
    );
    assert!(
        breakdown.contains(&(
            "operating_expense".into(),
            "Running costs".into(),
            "75.000".into()
        )),
        "{report}"
    );

    // Two running-cost accounts: nothing is guessed.
    account(
        app,
        admin,
        company,
        "6100",
        "Rent",
        "expense",
        "operating_expense",
    )
    .await;
    let (status, body) = call(
        app,
        "POST",
        &format!("/companies/{company}/expenses"),
        Some(admin),
        Some(&paid_expense_body(&b, None, "Unclear", "10.000")),
    )
    .await;
    assert!(status.is_client_error(), "{status} {body}");
    assert!(body.contains("purchase_account"), "{body}");
    assert!(body.contains("lines[0].account_id"), "{body}");
    let report = profit(&b).await;
    assert_eq!(report["total_expenses"], "195.000", "{report}");
}

#[tokio::test]
#[ignore]
async fn missing_input_vat_account_is_added_once() {
    let _permit = GATE.acquire().await.unwrap();
    let b = books("Test Profit Tax Codes").await;
    let (app, admin, company) = (&b.app, b.admin.as_str(), b.company);
    let output = trial_account_id(app, admin, company, "2100").await;
    let input = trial_account_id(app, admin, company, "1300").await;
    let created = ok(
        app,
        "POST",
        &format!("/companies/{company}/tax-codes"),
        admin,
        Some(
            &json!({
                "code": "VAT10B",
                "name": "VAT 10% sales only",
                "treatment": "standard",
                "rate": "10.000",
                "output_account_id": output
            })
            .to_string(),
        ),
    )
    .await;
    assert!(created["input_account_id"].is_null(), "{created}");
    let uri = format!(
        "/companies/{company}/tax-codes/{}",
        created["id"].as_str().unwrap()
    );
    let repaired = ok(
        app,
        "PATCH",
        &uri,
        admin,
        Some(&json!({"name": "VAT 10%", "active": true, "input_account_id": input}).to_string()),
    )
    .await;
    assert_eq!(repaired["input_account_id"], input.as_str(), "{repaired}");
    // A rename keeps it.
    let renamed = ok(
        app,
        "PATCH",
        &uri,
        admin,
        Some(&json!({"name": "VAT 10% standard", "active": true}).to_string()),
    )
    .await;
    assert_eq!(renamed["input_account_id"], input.as_str(), "{renamed}");
    // Once set it is never replaced: posted lines rely on it.
    let (status, body) = call(
        app,
        "PATCH",
        &uri,
        Some(admin),
        Some(&json!({"name": "VAT 10%", "active": true, "input_account_id": b.cash}).to_string()),
    )
    .await;
    assert!(status.is_client_error(), "{status} {body}");
    assert!(body.contains("input_vat_account_set"), "{body}");
    // Only a standard-rated code carries input VAT.
    let (status, body) = call(
        app,
        "PATCH",
        &format!("/companies/{company}/tax-codes/{}", b.plain),
        Some(admin),
        Some(
            &json!({"name": "Out of scope", "active": true, "input_account_id": input}).to_string(),
        ),
    )
    .await;
    assert!(status.is_client_error(), "{status} {body}");
    assert!(body.contains("tax_treatment"), "{body}");
}

async fn issue_invoice(b: &Books, price: &str, tax: &str, key: &str) -> Value {
    let draft = ok(
        &b.app,
        "POST",
        &format!("/companies/{}/invoices", b.company),
        &b.admin,
        Some(
            &json!({
                "organization_id": b.customer,
                "contact_id": null,
                "document_date": DAY,
                "secondary_date": DAY,
                "reference": key,
                "description": key,
                "operation_reference": "",
                "vertical_id": numbered_vertical(),
                "lines": [{
                    "description": "Services",
                    "quantity": "1",
                    "unit_price": price,
                    "discount_kind": "amount",
                    "discount_value": "0.000",
                    "tax_code_id": tax,
                    "revenue_account_id": b.revenue
                }]
            })
            .to_string(),
        ),
    )
    .await;
    ok(
        &b.app,
        "POST",
        &format!(
            "/companies/{}/invoices/{}/issue",
            b.company,
            draft["id"].as_str().unwrap()
        ),
        &b.admin,
        Some(&json!({"version": draft["version"], "idempotency_key": key}).to_string()),
    )
    .await
}

async fn post_bill(
    b: &Books,
    number: &str,
    price: &str,
    tax: &str,
    account: Option<&str>,
    recoverable: bool,
) -> Value {
    let draft = ok(
        &b.app,
        "POST",
        &format!("/companies/{}/bills", b.company),
        &b.admin,
        Some(
            &json!({
                "organization_id": b.supplier,
                "vertical_id": numbered_vertical(),
                "bill_date": DAY,
                "supply_date": DAY,
                "due_date": DAY,
                "supplier_document_number": number,
                "description": number,
                "lines": [expense_line(number, price, tax, account, recoverable)]
            })
            .to_string(),
        ),
    )
    .await;
    ok(
        &b.app,
        "POST",
        &format!(
            "/companies/{}/bills/{}/post",
            b.company,
            draft["id"].as_str().unwrap()
        ),
        &b.admin,
        Some(&json!({"version": draft["version"], "idempotency_key": number}).to_string()),
    )
    .await
}

fn expense_line(
    description: &str,
    price: &str,
    tax: &str,
    account: Option<&str>,
    recoverable: bool,
) -> Value {
    json!({
        "description": description,
        "quantity": "1",
        "unit_price": price,
        "discount_kind": "amount",
        "discount_value": "0.000",
        "tax_code_id": tax,
        "account_id": account,
        "classification": "expense",
        "recoverable": recoverable
    })
}

fn paid_expense_body(b: &Books, category: Option<&str>, description: &str, price: &str) -> String {
    json!({
        "organization_id": null,
        "vertical_id": numbered_vertical(),
        "settlement": "paid",
        "expense_date": DAY,
        "cash_account_id": b.cash,
        "description": description,
        "supplier_document_number": "",
        "category_id": category,
        "lines": [expense_line(description, price, &b.plain, None, false)]
    })
    .to_string()
}

async fn paid_expense(b: &Books, category: Option<&str>, description: &str, price: &str) -> Value {
    ok(
        &b.app,
        "POST",
        &format!("/companies/{}/expenses", b.company),
        &b.admin,
        Some(&paid_expense_body(b, category, description, price)),
    )
    .await
}

async fn post_expense(b: &Books, draft: &Value, key: &str) -> Value {
    ok(
        &b.app,
        "POST",
        &format!(
            "/companies/{}/expenses/{}/post",
            b.company,
            draft["id"].as_str().unwrap()
        ),
        &b.admin,
        Some(&json!({"version": draft["version"], "idempotency_key": key}).to_string()),
    )
    .await
}

async fn profit(b: &Books) -> Value {
    ok(
        &b.app,
        "GET",
        &format!(
            "/companies/{}/reports/profit-and-loss?from=2026-01-01&to=2026-12-31",
            b.company
        ),
        &b.admin,
        None,
    )
    .await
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

async fn trial_account_id(app: &axum::Router, token: &str, company: Uuid, code: &str) -> String {
    let accounts = ok(
        app,
        "GET",
        &format!("/companies/{company}/accounts"),
        token,
        None,
    )
    .await;
    let list = accounts
        .get("accounts")
        .and_then(Value::as_array)
        .or_else(|| accounts.as_array())
        .unwrap_or_else(|| panic!("unexpected accounts {accounts}"));
    list.iter()
        .find(|account| account["code"] == code)
        .unwrap_or_else(|| panic!("{code} missing from {accounts}"))["id"]
        .as_str()
        .unwrap()
        .to_owned()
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
    code: &str,
    debit: &str,
    credit: &str,
) {
    let report = ok(
        app,
        "GET",
        &format!("/companies/{company}/reports/trial-balance?to=2026-12-31"),
        token,
        None,
    )
    .await;
    let account = report["accounts"]
        .as_array()
        .unwrap()
        .iter()
        .find(|account| account["code"] == code)
        .unwrap_or_else(|| panic!("{code} missing from {report}"));
    assert_eq!(account["debit"], debit, "{code} {report}");
    assert_eq!(account["credit"], credit, "{code} {report}");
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
    for statement in [
        "DELETE FROM receipt_allocations
         WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Profit %')",
        "DELETE FROM customer_receipts
         WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Profit %')",
        "DELETE FROM sales_invoices
         WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Profit %')",
        "DELETE FROM supplier_payment_allocations
         WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Profit %')",
        "DELETE FROM supplier_payments
         WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Profit %')",
        "DELETE FROM supplier_bills
         WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Profit %')",
        "DELETE FROM direct_expenses
         WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Profit %')",
        "DELETE FROM purchase_idempotency_keys
         WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Profit %')",
        "DELETE FROM journals
         WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Profit %')",
    ] {
        sqlx::query(statement).execute(pool).await.unwrap();
    }
    sqlx::query("DELETE FROM companies WHERE name LIKE 'Test Profit %'")
        .execute(pool)
        .await
        .unwrap();
    sqlx::query("DELETE FROM users WHERE username LIKE 'profit.user.%'")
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
