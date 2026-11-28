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
async fn corrections_keep_originals_and_do_not_change_revenue_twice() {
    let _gate = GATE.acquire().await.unwrap();
    let config = test_config();
    let migrator = migrator_pool();
    reset(&migrator).await;
    create_user(&migrator, "corrections.admin", "corrections-admin", false)
        .await
        .unwrap();
    create_user(&migrator, "corrections.other", "corrections-other", false)
        .await
        .unwrap();
    create_company(&migrator, "Test Corrections Trading")
        .await
        .unwrap();
    grant_membership(
        &migrator,
        "corrections.admin",
        "Test Corrections Trading",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    let app = app(config);
    let admin = sign_in(&app, "corrections.admin", "corrections-admin").await;
    let company = company_id(&migrator, "Test Corrections Trading").await;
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
    let receivable = account(
        &app,
        &admin,
        company,
        "1100",
        "Receivable",
        "asset",
        "asset",
    )
    .await;
    let cash = account(&app, &admin, company, "1200", "Cash", "asset", "asset").await;
    let input = account(&app, &admin, company, "1300", "Input VAT", "asset", "asset").await;
    let payable = account(
        &app,
        &admin,
        company,
        "2000",
        "Payable",
        "liability",
        "liability",
    )
    .await;
    let output = account(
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
    let expense = account(
        &app,
        &admin,
        company,
        "5000",
        "Purchases",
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
    ] {
        ok(
            &app,
            "PUT",
            &format!("/companies/{company}/control-accounts"),
            &admin,
            Some(&json!({"role": role, "account_id": id}).to_string()),
        )
        .await;
    }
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
    for (kind, prefix) in [
        ("invoice", "INV"),
        ("receipt", "RCT"),
        ("customer_credit", "CCN"),
        ("customer_charge", "CCH"),
        ("customer_refund", "CRF"),
        ("bill", "BILL"),
        ("payment", "PAY"),
        ("supplier_credit", "SCN"),
        ("supplier_charge", "SCH"),
        ("supplier_refund", "SRF"),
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
                "code": "STD",
                "name": "Standard 10 percent",
                "treatment": "standard",
                "rate": "10.000",
                "output_account_id": output,
                "input_account_id": input
            })
            .to_string(),
        ),
    )
    .await;
    let standard_id = standard["id"].as_str().unwrap();
    let zero = ok(
        &app,
        "POST",
        &format!("/companies/{company}/tax-codes"),
        &admin,
        Some(
            &json!({
                "code": "ZERO",
                "name": "Out of scope",
                "treatment": "out_of_scope",
                "rate": "0.000",
                "output_account_id": null,
                "input_account_id": null
            })
            .to_string(),
        ),
    )
    .await;
    let zero_id = zero["id"].as_str().unwrap();
    let customer = ok(
        &app,
        "POST",
        &format!("/companies/{company}/organizations"),
        &admin,
        Some(&party("Corrections Customer", true, false)),
    )
    .await;
    let customer_id = customer["id"].as_str().unwrap();
    let supplier = ok(
        &app,
        "POST",
        &format!("/companies/{company}/organizations"),
        &admin,
        Some(&party("Corrections Supplier", false, true)),
    )
    .await;
    let supplier_id = supplier["id"].as_str().unwrap();

    let unpaid = issue(
        &app,
        &admin,
        company,
        customer_id,
        "2026-01-15",
        standard_id,
        &revenue,
        "100.000",
        "unpaid-invoice",
    )
    .await;
    expect_balance(
        &app,
        &admin,
        company,
        "2026-01-15",
        "1100",
        "110.000",
        "0.000",
    )
    .await;
    expect_balance(
        &app,
        &admin,
        company,
        "2026-01-15",
        "4000",
        "0.000",
        "100.000",
    )
    .await;
    expect_balance(
        &app,
        &admin,
        company,
        "2026-01-15",
        "2100",
        "0.000",
        "10.000",
    )
    .await;

    let credit = correction(
        &app,
        &admin,
        company,
        true,
        unpaid["id"].as_str().unwrap(),
        "credit",
        "2026-01-20",
        "credit-unpaid-full",
        "1",
        None,
    )
    .await;
    assert_eq!(credit["document_number"], "ZGC-EVN-CRN-2026-000001");
    assert_eq!(credit["total"], "110.000");
    assert_eq!(credit["unapplied"], "0.000");
    assert_ne!(credit["journal_id"], unpaid["journal_id"]);
    let replay = correction(
        &app,
        &admin,
        company,
        true,
        unpaid["id"].as_str().unwrap(),
        "credit",
        "2026-01-20",
        "credit-unpaid-full",
        "1",
        None,
    )
    .await;
    assert_eq!(replay["id"], credit["id"]);
    let credited_invoice = ok(
        &app,
        "GET",
        &format!(
            "/companies/{company}/invoices/{}",
            unpaid["id"].as_str().unwrap()
        ),
        &admin,
        None,
    )
    .await;
    assert_eq!(credited_invoice["outstanding"], "0.000");
    assert_eq!(credited_invoice["applied_credits"], "110.000");
    assert_eq!(credited_invoice["allocated_receipts"], "0.000");
    assert_eq!(credited_invoice["settlement"], "credited");
    assert_eq!(credited_invoice["overdue"], false);
    expect_balance(
        &app,
        &admin,
        company,
        "2026-01-15",
        "1100",
        "110.000",
        "0.000",
    )
    .await;
    expect_absent(&app, &admin, company, "2026-01-20", "1100").await;
    expect_absent(&app, &admin, company, "2026-01-20", "4000").await;
    expect_absent(&app, &admin, company, "2026-01-20", "2100").await;
    let before = statement(
        &app,
        &admin,
        company,
        true,
        customer_id,
        "2026-01-01",
        "2026-01-15",
    )
    .await;
    assert_eq!(before["closing_balance"], "110.000");
    let after = statement(
        &app,
        &admin,
        company,
        true,
        customer_id,
        "2026-01-01",
        "2026-01-20",
    )
    .await;
    assert_eq!(after["closing_balance"], "0.000");
    let pdf = call(
        &app,
        "GET",
        &format!(
            "/companies/{company}/customer-corrections/{}/pdf",
            credit["id"].as_str().unwrap()
        ),
        Some(&admin),
        None,
    )
    .await;
    assert_eq!(pdf.0, StatusCode::OK);
    assert!(pdf.1.starts_with("%PDF"));

    let excess = call(
        &app,
        "POST",
        &format!("/companies/{company}/customer-corrections"),
        Some(&admin),
        Some(&correction_body(
            unpaid["id"].as_str().unwrap(),
            "credit",
            "2026-01-21",
            "credit-unpaid-excess",
            "1",
            None,
        )),
    )
    .await;
    assert_eq!(excess.0, StatusCode::CONFLICT, "{}", excess.1);

    let partial_source = issue(
        &app,
        &admin,
        company,
        customer_id,
        "2026-02-01",
        zero_id,
        &revenue,
        "100.000",
        "partial-invoice",
    )
    .await;
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/receipts"),
        &admin,
        Some(&receipt(
            customer_id,
            "2026-02-02",
            &cash,
            "40.000",
            "partial-receipt",
            partial_source["id"].as_str().unwrap(),
        )),
    )
    .await;
    let partial = correction(
        &app,
        &admin,
        company,
        true,
        partial_source["id"].as_str().unwrap(),
        "credit",
        "2026-02-10",
        "credit-partial-settled",
        "1",
        None,
    )
    .await;
    assert_eq!(partial["total"], "100.000");
    assert_eq!(partial["unapplied"], "40.000");
    expect_balance(
        &app,
        &admin,
        company,
        "2026-02-10",
        "1200",
        "40.000",
        "0.000",
    )
    .await;
    let refund = refund_customer(
        &app,
        &admin,
        company,
        customer_id,
        "2026-02-11",
        &cash,
        "refund-unused-credit",
        partial["id"].as_str().unwrap(),
        None,
        "40.000",
    )
    .await;
    assert_eq!(refund["document_number"], "ZGC-EVN-CRF-2026-000001");
    expect_absent(&app, &admin, company, "2026-02-11", "1200").await;
    expect_absent(&app, &admin, company, "2026-02-11", "4000").await;
    expect_absent(&app, &admin, company, "2026-02-11", "1100").await;
    let too_much = call(
        &app,
        "POST",
        &format!("/companies/{company}/customer-refunds"),
        Some(&admin),
        Some(&refund_body(
            customer_id,
            "2026-02-12",
            &cash,
            "refund-too-much",
            partial["id"].as_str().unwrap(),
            None,
            "0.001",
        )),
    )
    .await;
    assert_eq!(too_much.0, StatusCode::CONFLICT, "{}", too_much.1);

    let advance_source = issue(
        &app,
        &admin,
        company,
        customer_id,
        "2026-03-01",
        zero_id,
        &revenue,
        "50.000",
        "advance-invoice",
    )
    .await;
    let advance = ok(
        &app,
        "POST",
        &format!("/companies/{company}/receipts"),
        &admin,
        Some(&receipt(
            customer_id,
            "2026-03-02",
            &cash,
            "80.000",
            "unused-advance",
            advance_source["id"].as_str().unwrap(),
        )),
    )
    .await;
    let advance_refund = refund_customer(
        &app,
        &admin,
        company,
        customer_id,
        "2026-03-03",
        &cash,
        "refund-unused-advance",
        "",
        Some(advance["id"].as_str().unwrap()),
        "30.000",
    )
    .await;
    assert_eq!(advance_refund["amount"], "30.000");
    expect_balance(
        &app,
        &admin,
        company,
        "2026-03-03",
        "1200",
        "50.000",
        "0.000",
    )
    .await;
    expect_balance(
        &app,
        &admin,
        company,
        "2026-03-03",
        "4000",
        "0.000",
        "50.000",
    )
    .await;

    let charge = correction(
        &app,
        &admin,
        company,
        true,
        unpaid["id"].as_str().unwrap(),
        "additional_charge",
        "2026-03-04",
        "customer-extra-charge",
        "1",
        None,
    )
    .await;
    assert_eq!(charge["document_number"], "ZGC-EVN-DBN-2026-000001");
    assert_eq!(charge["total"], "110.000");
    expect_balance(
        &app,
        &admin,
        company,
        "2026-03-04",
        "4000",
        "0.000",
        "150.000",
    )
    .await;
    expect_balance(
        &app,
        &admin,
        company,
        "2026-03-04",
        "2100",
        "0.000",
        "10.000",
    )
    .await;

    let closed = call(
        &app,
        "POST",
        &format!("/companies/{company}/customer-corrections"),
        Some(&admin),
        Some(&correction_body(
            unpaid["id"].as_str().unwrap(),
            "additional_charge",
            "2025-12-31",
            "closed-period-charge",
            "1",
            None,
        )),
    )
    .await;
    assert_eq!(closed.0, StatusCode::UNPROCESSABLE_ENTITY, "{}", closed.1);

    let other = sign_in(&app, "corrections.other", "corrections-other").await;
    let hidden = call(
        &app,
        "GET",
        &format!(
            "/companies/{company}/customer-corrections/{}",
            credit["id"].as_str().unwrap()
        ),
        Some(&other),
        None,
    )
    .await;
    assert_eq!(hidden.0, StatusCode::NOT_FOUND, "{}", hidden.1);

    let bill = ok(
        &app,
        "POST",
        &format!("/companies/{company}/bills"),
        &admin,
        Some(&bill_body(
            supplier_id,
            "2026-04-01",
            standard_id,
            &expense,
            true,
            "100.000",
        )),
    )
    .await;
    let posted_bill = ok(
        &app,
        "POST",
        &format!(
            "/companies/{company}/bills/{}/post",
            bill["id"].as_str().unwrap()
        ),
        &admin,
        Some(
            &json!({"version": bill["version"], "idempotency_key": "post-supplier-bill-one"})
                .to_string(),
        ),
    )
    .await;
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/supplier-payments"),
        &admin,
        Some(&payment(
            supplier_id,
            "2026-04-02",
            &cash,
            "110.000",
            "pay-supplier-bill",
            posted_bill["id"].as_str().unwrap(),
        )),
    )
    .await;
    let supplier_credit = correction(
        &app,
        &admin,
        company,
        false,
        posted_bill["id"].as_str().unwrap(),
        "credit",
        "2026-04-10",
        "supplier-credit-settled",
        "1",
        None,
    )
    .await;
    assert_eq!(
        supplier_credit["document_number"],
        "ZGC-EVN-SCN-2026-000001"
    );
    assert_eq!(supplier_credit["unapplied"], "110.000");
    expect_balance(
        &app,
        &admin,
        company,
        "2026-04-01",
        "5000",
        "100.000",
        "0.000",
    )
    .await;
    expect_absent(&app, &admin, company, "2026-04-10", "5000").await;
    expect_absent(&app, &admin, company, "2026-04-10", "1300").await;
    refund_supplier(
        &app,
        &admin,
        company,
        supplier_id,
        "2026-04-11",
        &cash,
        "supplier-cash-refund",
        supplier_credit["id"].as_str().unwrap(),
        "110.000",
    )
    .await;
    expect_absent(&app, &admin, company, "2026-04-11", "5000").await;
    expect_absent(&app, &admin, company, "2026-04-11", "2000").await;
    expect_balance(
        &app,
        &admin,
        company,
        "2026-04-11",
        "1200",
        "50.000",
        "0.000",
    )
    .await;

    let plain = ok(
        &app,
        "POST",
        &format!("/companies/{company}/bills"),
        &admin,
        Some(&bill_body(
            supplier_id,
            "2026-05-01",
            zero_id,
            &expense,
            false,
            "80.000",
        )),
    )
    .await;
    let posted_plain = ok(
        &app,
        "POST",
        &format!(
            "/companies/{company}/bills/{}/post",
            plain["id"].as_str().unwrap()
        ),
        &admin,
        Some(
            &json!({"version": plain["version"], "idempotency_key": "post-supplier-bill-plain"})
                .to_string(),
        ),
    )
    .await;
    let plain_credit = correction(
        &app,
        &admin,
        company,
        false,
        posted_plain["id"].as_str().unwrap(),
        "credit",
        "2026-05-02",
        "supplier-credit-unpaid",
        "1",
        None,
    )
    .await;
    assert_eq!(plain_credit["total"], "80.000");
    assert_eq!(plain_credit["unapplied"], "0.000");
    expect_absent(&app, &admin, company, "2026-05-02", "5000").await;
    expect_absent(&app, &admin, company, "2026-05-02", "1300").await;
    let supplier_statement = statement(
        &app,
        &admin,
        company,
        false,
        supplier_id,
        "2026-04-01",
        "2026-04-11",
    )
    .await;
    assert_eq!(supplier_statement["closing_balance"], "0.000");

    let mixed = issue(
        &app,
        &admin,
        company,
        customer_id,
        "2026-06-01",
        zero_id,
        &revenue,
        "110.000",
        "mixed-110",
    )
    .await;
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/receipts"),
        &admin,
        Some(&receipt(
            customer_id,
            "2026-06-02",
            &cash,
            "40.000",
            "mixed-receipt-40",
            mixed["id"].as_str().unwrap(),
        )),
    )
    .await;
    let mixed_credit = correction(
        &app,
        &admin,
        company,
        true,
        mixed["id"].as_str().unwrap(),
        "credit",
        "2026-06-03",
        "mixed-credit-22",
        "0",
        Some("22.000"),
    )
    .await;
    assert_eq!(mixed_credit["total"], "22.000");
    let mixed_invoice = ok(
        &app,
        "GET",
        &format!(
            "/companies/{company}/invoices/{}",
            mixed["id"].as_str().unwrap()
        ),
        &admin,
        None,
    )
    .await;
    assert_eq!(mixed_invoice["total"], "110.000");
    assert_eq!(mixed_invoice["allocated_receipts"], "40.000");
    assert_eq!(mixed_invoice["applied_credits"], "22.000");
    assert_eq!(mixed_invoice["outstanding"], "48.000");
    assert_eq!(mixed_invoice["settlement"], "part_settled");
    let activity = ok(
        &app,
        "GET",
        &format!(
            "/companies/{company}/reports/receivables-activity?view=outstanding&as_of=2026-11-05&organization_id={customer_id}"
        ),
        &admin,
        None,
    )
    .await;
    let rows = activity["rows"].as_array().unwrap();
    let mixed_row = rows
        .iter()
        .find(|row| row["id"] == mixed["id"])
        .expect("outstanding activity includes the invoice");
    assert_eq!(mixed_row["outstanding"], "48.000");
    assert_eq!(mixed_row["settlement"], "part_settled");
    assert_eq!(mixed_row["document_type"], "invoice");
    let summary = &activity["summary"];
    assert!(summary["open_invoice_amount"].is_string());
    assert!(summary.get("control_balance").is_none());

    // Subledger and control-account reconciliation, as of several dates.
    let receivables = control(&app, &admin, company, "receivables", "2026-11-05").await;
    assert_eq!(receivables["control_balance"], "158.000", "{receivables}");
    assert_eq!(receivables["subledger_balance"], "158.000");
    assert_eq!(receivables["difference"], "0.000");
    assert_eq!(receivables["unexplained_difference"], "0.000");
    assert_eq!(receivables["open_documents"], "158.000");
    assert_eq!(receivables["available_credits"], "0.000");
    assert_eq!(receivables["unapplied_payments"], "0.000");
    assert_eq!(receivables["breakdown_difference"], "0.000");
    assert_eq!(receivables["differences"].as_array().unwrap().len(), 0);
    assert_eq!(receivables["scope"]["complete"], true);
    let parties = receivables["parties"].as_array().unwrap();
    assert_eq!(parties.len(), 1);
    assert_eq!(parties[0]["name"], "Corrections Customer");
    assert_eq!(parties[0]["net_balance"], "158.000");
    assert_eq!(parties[0]["ledger_balance"], "158.000");
    let before_credit = control(&app, &admin, company, "receivables", "2026-01-15").await;
    assert_eq!(before_credit["control_balance"], "110.000");
    assert_eq!(before_credit["open_documents"], "110.000");
    assert_eq!(before_credit["difference"], "0.000");
    let after_credit = control(&app, &admin, company, "receivables", "2026-01-20").await;
    assert_eq!(after_credit["control_balance"], "0.000");
    assert_eq!(after_credit["subledger_balance"], "0.000");
    let unused_credit = control(&app, &admin, company, "receivables", "2026-02-10").await;
    assert_eq!(unused_credit["available_credits"], "40.000");
    assert_eq!(unused_credit["control_balance"], "-40.000");
    assert_eq!(unused_credit["difference"], "0.000");

    let payables = control(&app, &admin, company, "payables", "2026-11-05").await;
    assert_eq!(payables["control_balance"], "0.000", "{payables}");
    assert_eq!(payables["subledger_balance"], "0.000");
    assert_eq!(payables["unexplained_difference"], "0.000");
    let supplier_advance = control(&app, &admin, company, "payables", "2026-04-10").await;
    assert_eq!(supplier_advance["control_balance"], "-110.000");
    assert_eq!(supplier_advance["subledger_balance"], "-110.000");
    assert_eq!(supplier_advance["available_credits"], "110.000");
    assert_eq!(supplier_advance["open_documents"], "0.000");
    assert_eq!(supplier_advance["difference"], "0.000");

    // A credited bill is not still owed in the bill list, the bill, or the totals Home reads.
    let bills = ok(
        &app,
        "GET",
        &format!("/companies/{company}/bills"),
        &admin,
        None,
    )
    .await;
    let credited_bill = bills["bills"]
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["id"] == posted_plain["id"])
        .expect("bill list includes the credited bill");
    assert_eq!(credited_bill["outstanding"], "0.000");
    assert_eq!(bills["total_outstanding"], "0.000");
    assert_eq!(bills["posted_amount"], "190.000");
    assert_eq!(bills["total_count"], 2);
    let credited_detail = ok(
        &app,
        "GET",
        &format!(
            "/companies/{company}/bills/{}",
            posted_plain["id"].as_str().unwrap()
        ),
        &admin,
        None,
    )
    .await;
    assert_eq!(credited_detail["outstanding"], "0.000");

    // A manual journal on the control account is itemized, not hidden or balanced away.
    let manual = ok(
        &app,
        "POST",
        &format!("/companies/{company}/journals"),
        &admin,
        Some(
            &json!({
                "accounting_date": "2026-07-01",
                "description": "Manual receivable adjustment",
                "reference": "MAN-AR",
                "lines": [
                    {"account_id": receivable, "description": "No customer", "debit": "5.000", "credit": "0.000"},
                    {"account_id": revenue, "description": "Sales", "debit": "0.000", "credit": "5.000"}
                ]
            })
            .to_string(),
        ),
    )
    .await;
    let refused = call(
        &app,
        "POST",
        &format!(
            "/companies/{company}/journals/{}/post",
            manual["id"].as_str().unwrap()
        ),
        Some(&admin),
        Some(
            &json!({"version": manual["version"], "idempotency_key": "manual-receivable-post"})
                .to_string(),
        ),
    )
    .await;
    assert_eq!(refused.0, StatusCode::UNPROCESSABLE_ENTITY, "{}", refused.1);
    assert!(refused.1.contains("control_account_requires_document"));
    let unchanged = control(&app, &admin, company, "receivables", "2026-07-01").await;
    assert_eq!(unchanged["difference"], "0.000");
    // Books from before migration 0024 can hold such a journal; post one as the owner.
    let admin_id: Uuid = sqlx::query_scalar("SELECT id FROM users WHERE username = $1")
        .bind("corrections.admin")
        .fetch_one(&migrator)
        .await
        .unwrap();
    sqlx::query("SELECT * FROM post_journal($1, $2::uuid, $3, 'legacy-manual-receivable', $4)")
        .bind(company)
        .bind(manual["id"].as_str().unwrap())
        .bind(admin_id)
        .bind(manual["version"].as_i64().unwrap())
        .execute(&migrator)
        .await
        .unwrap();
    let posted_manual = ok(
        &app,
        "GET",
        &format!(
            "/companies/{company}/journals/{}",
            manual["id"].as_str().unwrap()
        ),
        &admin,
        None,
    )
    .await;
    let with_manual = control(&app, &admin, company, "receivables", "2026-07-01").await;
    assert_eq!(with_manual["control_balance"], "163.000");
    assert_eq!(with_manual["subledger_balance"], "158.000");
    assert_eq!(with_manual["difference"], "5.000");
    assert_eq!(with_manual["explained_difference"], "5.000");
    assert_eq!(with_manual["unexplained_difference"], "0.000");
    let items = with_manual["differences"].as_array().unwrap();
    assert_eq!(items.len(), 1);
    assert_eq!(items[0]["category"], "manual_journal");
    assert_eq!(items[0]["amount"], "5.000");
    assert_eq!(items[0]["journal_id"], posted_manual["id"]);
    assert_eq!(items[0]["journal_number"], posted_manual["posted_number"]);
    let day_before = control(&app, &admin, company, "receivables", "2026-06-30").await;
    assert_eq!(day_before["difference"], "0.000");
    assert_eq!(day_before["differences"].as_array().unwrap().len(), 0);
    ok(
        &app,
        "POST",
        &format!(
            "/companies/{company}/journals/{}/reverse",
            manual["id"].as_str().unwrap()
        ),
        &admin,
        Some(
            &json!({
                "idempotency_key": "manual-receivable-reverse",
                "accounting_date": "2026-07-02",
                "reason": "Use a customer document"
            })
            .to_string(),
        ),
    )
    .await;
    let reversed = control(&app, &admin, company, "receivables", "2026-07-02").await;
    assert_eq!(reversed["difference"], "0.000");
    let categories = reversed["differences"]
        .as_array()
        .unwrap()
        .iter()
        .map(|item| item["category"].as_str().unwrap().to_owned())
        .collect::<Vec<_>>();
    assert_eq!(categories, ["manual_journal", "manual_reversal"]);
    let still_there = control(&app, &admin, company, "receivables", "2026-07-01").await;
    assert_eq!(still_there["difference"], "5.000");

    // Outsiders get nothing. A vertical member cannot present one vertical as the company.
    for ledger in ["receivables", "payables"] {
        let outsider = call(
            &app,
            "GET",
            &format!("/companies/{company}/reports/{ledger}-control?as_of=2026-11-05"),
            Some(&other),
            None,
        )
        .await;
        assert_eq!(outsider.0, StatusCode::NOT_FOUND, "{}", outsider.1);
    }
    create_user(&migrator, "corrections.events", "corrections-events", false)
        .await
        .unwrap();
    grant_membership(
        &migrator,
        "corrections.events",
        "Test Corrections Trading",
        "viewer",
        &VerticalGrant::Selected(vec!["EVN".to_owned()]),
    )
    .await
    .unwrap();
    let events_viewer = sign_in(&app, "corrections.events", "corrections-events").await;
    let whole = call(
        &app,
        "GET",
        &format!("/companies/{company}/reports/payables-control?as_of=2026-11-05"),
        Some(&events_viewer),
        None,
    )
    .await;
    assert_eq!(whole.0, StatusCode::FORBIDDEN, "{}", whole.1);
    assert!(whole.1.contains("company_wide_required"));
    let aging_whole = call(
        &app,
        "GET",
        &format!("/companies/{company}/reports/payables-aging?as_of=2026-11-05"),
        Some(&events_viewer),
        None,
    )
    .await;
    assert_eq!(aging_whole.0, StatusCode::FORBIDDEN, "{}", aging_whole.1);
    let vertical_only = ok(
        &app,
        "GET",
        &format!(
            "/companies/{company}/reports/receivables-control?as_of=2026-11-05&vertical={}",
            numbered_vertical()
        ),
        &events_viewer,
        None,
    )
    .await;
    assert_eq!(vertical_only["scope"]["complete"], false);
    assert_eq!(vertical_only["scope"]["kind"], "vertical");
}

async fn control(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    ledger: &str,
    as_of: &str,
) -> Value {
    ok(
        app,
        "GET",
        &format!("/companies/{company}/reports/{ledger}-control?as_of={as_of}"),
        token,
        None,
    )
    .await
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
        "DELETE FROM customer_refund_applications WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Corrections %')",
        "DELETE FROM customer_refunds WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Corrections %')",
        "DELETE FROM customer_credit_allocations WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Corrections %')",
        "DELETE FROM customer_corrections WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Corrections %')",
        "DELETE FROM supplier_refund_applications WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Corrections %')",
        "DELETE FROM supplier_refunds WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Corrections %')",
        "DELETE FROM supplier_credit_allocations WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Corrections %')",
        "DELETE FROM supplier_corrections WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Corrections %')",
        "DELETE FROM receipt_allocations WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Corrections %')",
        "DELETE FROM customer_receipts WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Corrections %')",
        "DELETE FROM sales_invoices WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Corrections %')",
        "DELETE FROM supplier_payment_allocations WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Corrections %')",
        "DELETE FROM supplier_payments WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Corrections %')",
        "DELETE FROM supplier_bills WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Corrections %')",
        "DELETE FROM journals WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Corrections %')",
        "DELETE FROM companies WHERE name LIKE 'Test Corrections %'",
        "DELETE FROM users WHERE username LIKE 'corrections.%'",
    ] {
        sqlx::query(statement).execute(pool).await.unwrap();
    }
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

#[allow(clippy::too_many_arguments)]
async fn issue(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    customer: &str,
    date: &str,
    tax: &str,
    revenue: &str,
    price: &str,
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
                "secondary_date": date,
                "reference": key,
                "description": key,
                "operation_reference": key,
                "lines": [{
                    "description": key,
                    "quantity": "1",
                    "unit_price": price,
                    "discount_kind": "amount",
                    "discount_value": "0.000",
                    "tax_code_id": tax,
                    "revenue_account_id": revenue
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

#[allow(clippy::too_many_arguments)]
async fn correction(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    customer: bool,
    source: &str,
    kind: &str,
    date: &str,
    key: &str,
    quantity: &str,
    amount: Option<&str>,
) -> Value {
    let path = if customer {
        "customer-corrections"
    } else {
        "supplier-corrections"
    };
    ok(
        app,
        "POST",
        &format!("/companies/{company}/{path}"),
        token,
        Some(&correction_body(source, kind, date, key, quantity, amount)),
    )
    .await
}

fn correction_body(
    source: &str,
    kind: &str,
    date: &str,
    key: &str,
    quantity: &str,
    amount: Option<&str>,
) -> String {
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
            "quantity": if amount.is_some() { Value::Null } else { json!(quantity) },
            "net_amount": amount
        }]
    })
    .to_string()
}

fn receipt(
    customer: &str,
    date: &str,
    cash: &str,
    amount: &str,
    key: &str,
    invoice: &str,
) -> String {
    json!({
        "idempotency_key": key,
        "organization_id": customer,
        "vertical_id": numbered_vertical(),
        "receipt_date": date,
        "cash_account_id": cash,
        "amount": amount,
        "reference": key,
        "description": key,
        "allocations": [{"invoice_id": invoice, "amount": if amount == "80.000" { "50.000" } else { amount }}]
    })
    .to_string()
}

#[allow(clippy::too_many_arguments)]
async fn refund_customer(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    customer: &str,
    date: &str,
    cash: &str,
    key: &str,
    correction_id: &str,
    advance_id: Option<&str>,
    amount: &str,
) -> Value {
    ok(
        app,
        "POST",
        &format!("/companies/{company}/customer-refunds"),
        token,
        Some(&refund_body(
            customer,
            date,
            cash,
            key,
            correction_id,
            advance_id,
            amount,
        )),
    )
    .await
}

fn refund_body(
    party: &str,
    date: &str,
    cash: &str,
    key: &str,
    correction_id: &str,
    advance_id: Option<&str>,
    amount: &str,
) -> String {
    json!({
        "idempotency_key": key,
        "organization_id": party,
        "refund_date": date,
        "cash_account_id": cash,
        "reference": key,
        "description": key,
        "applications": [{
            "correction_id": if correction_id.is_empty() { Value::Null } else { json!(correction_id) },
            "advance_id": advance_id,
            "amount": amount
        }]
    })
    .to_string()
}

#[allow(clippy::too_many_arguments)]
async fn refund_supplier(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    supplier: &str,
    date: &str,
    cash: &str,
    key: &str,
    correction_id: &str,
    amount: &str,
) {
    ok(
        app,
        "POST",
        &format!("/companies/{company}/supplier-refunds"),
        token,
        Some(&refund_body(
            supplier,
            date,
            cash,
            key,
            correction_id,
            None,
            amount,
        )),
    )
    .await;
}

fn bill_body(
    supplier: &str,
    date: &str,
    tax: &str,
    account: &str,
    recoverable: bool,
    price: &str,
) -> String {
    json!({
        "organization_id": supplier,
        "vertical_id": numbered_vertical(),
        "bill_date": date,
        "supply_date": date,
        "due_date": date,
        "supplier_document_number": price,
        "description": price,
        "lines": [{
            "description": price,
            "quantity": "1",
            "unit_price": price,
            "discount_kind": "amount",
            "discount_value": "0.000",
            "tax_code_id": tax,
            "account_id": account,
            "classification": "expense",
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
    bill_id: &str,
) -> String {
    json!({
        "organization_id": supplier,
        "vertical_id": numbered_vertical(),
        "payment_date": date,
        "cash_account_id": cash,
        "amount": amount,
        "reference": key,
        "description": key,
        "liability_role": "accounts_payable",
        "idempotency_key": key,
        "allocations": [{"target_id": bill_id, "amount": amount}]
    })
    .to_string()
}

async fn statement(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    customer: bool,
    party: &str,
    from: &str,
    to: &str,
) -> Value {
    let path = if customer { "customers" } else { "suppliers" };
    ok(
        app,
        "GET",
        &format!("/companies/{company}/{path}/{party}/statement?from={from}&to={to}"),
        token,
        None,
    )
    .await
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
    let report = ok(
        app,
        "GET",
        &format!("/companies/{company}/reports/trial-balance?to={as_of}"),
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
    assert_eq!(account["debit"], debit, "{report}");
    assert_eq!(account["credit"], credit, "{report}");
}

async fn expect_absent(app: &axum::Router, token: &str, company: Uuid, as_of: &str, code: &str) {
    let report = ok(
        app,
        "GET",
        &format!("/companies/{company}/reports/trial-balance?to={as_of}"),
        token,
        None,
    )
    .await;
    assert!(
        report["accounts"]
            .as_array()
            .unwrap()
            .iter()
            .all(|account| account["code"] != code),
        "{code} still present in {report}"
    );
}

fn party(name: &str, customer: bool, supplier: bool) -> String {
    json!({
        "name": name,
        "is_customer": customer,
        "is_supplier": supplier,
        "billing_address": "Manama",
        "tax_identifier": "200000001",
        "phone": "",
        "email": "",
        "duplicate_confirmed": true
    })
    .to_string()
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
