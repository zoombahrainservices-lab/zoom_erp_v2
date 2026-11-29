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

const ADMIN_PASSWORD: &str = "Test-Sales-Admin-1";
const ACCOUNTANT_PASSWORD: &str = "Test-Sales-Accountant-1";
const VIEWER_PASSWORD: &str = "Test-Sales-Viewer-1";

static GATE: Semaphore = Semaphore::const_new(1);
static TEST_VERTICAL: Mutex<String> = Mutex::new(String::new());

fn numbered_vertical() -> String {
    TEST_VERTICAL.lock().unwrap().clone()
}

#[tokio::test]
#[ignore]
async fn sales_receipts_statements_and_aging_post_once() {
    let _permit = GATE.acquire().await.unwrap();
    let runtime = test_config();
    let migrator = migrator_pool();
    reset(&migrator).await;
    create_user(&migrator, "sales.user.admin", ADMIN_PASSWORD, false)
        .await
        .unwrap();
    create_user(
        &migrator,
        "sales.user.accountant",
        ACCOUNTANT_PASSWORD,
        false,
    )
    .await
    .unwrap();
    create_user(&migrator, "sales.user.viewer", VIEWER_PASSWORD, false)
        .await
        .unwrap();
    create_company(&migrator, "Test Sales Primary")
        .await
        .unwrap();
    create_company(&migrator, "Test Sales Other").await.unwrap();
    grant_membership(
        &migrator,
        "sales.user.admin",
        "Test Sales Primary",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    grant_membership(
        &migrator,
        "sales.user.accountant",
        "Test Sales Primary",
        "accountant",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    grant_membership(
        &migrator,
        "sales.user.viewer",
        "Test Sales Primary",
        "viewer",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    grant_membership(
        &migrator,
        "sales.user.admin",
        "Test Sales Other",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();

    let app = app(runtime);
    let admin = token(&app, "sales.user.admin", ADMIN_PASSWORD).await;
    let accountant = token(&app, "sales.user.accountant", ACCOUNTANT_PASSWORD).await;
    let viewer = token(&app, "sales.user.viewer", VIEWER_PASSWORD).await;
    let company = company_id(&migrator, "Test Sales Primary").await;
    let other = company_id(&migrator, "Test Sales Other").await;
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
                "legal_name": "Sales Test W.L.L.",
                "address": "Manama",
                "tax_identifier": "220000001",
                "phone": "17000000",
                "email": "accounts@sales.test"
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
    let closed = ok(
        &app,
        "POST",
        &format!("/companies/{company}/fiscal-periods"),
        &admin,
        Some(
            &json!({"name": "2025", "starts_on": "2025-01-01", "ends_on": "2025-12-31"})
                .to_string(),
        ),
    )
    .await;
    ok(
        &app,
        "POST",
        &format!(
            "/companies/{company}/fiscal-periods/{}/close",
            closed["id"].as_str().unwrap()
        ),
        &admin,
        None,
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
    let vat = account(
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
        "Opening balance equity",
        "equity",
        "equity",
    )
    .await;
    let revenue = account(&app, &admin, company, "4000", "Sales", "income", "revenue").await;
    map_control(&app, &admin, company, "accounts_receivable", &receivable).await;
    map_control(&app, &admin, company, "default_cash", &cash).await;
    map_control(&app, &admin, company, "opening_balance_equity", &equity).await;
    map_control(&app, &admin, company, "vat_output", &vat).await;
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
    for (kind, prefix) in [("quotation", "Q"), ("invoice", "INV"), ("receipt", "RCT")] {
        ok(
            &app,
            "PUT",
            &format!("/companies/{company}/document-sequences"),
            &admin,
            Some(&json!({"document_kind": kind, "prefix": prefix, "next_number": 1}).to_string()),
        )
        .await;
    }
    let customer = ok(
        &app,
        "POST",
        &format!("/companies/{company}/organizations"),
        &admin,
        Some(&party("North Customer")),
    )
    .await;
    let customer_id = customer["id"].as_str().unwrap().to_owned();
    let contact = ok(
        &app,
        "POST",
        &format!("/companies/{company}/organizations/{customer_id}/contacts"),
        &admin,
        Some(&json!({"name": "Noor Ali", "email": "noor@sales.test"}).to_string()),
    )
    .await;
    let contact_id = contact["id"].as_str().unwrap();
    let second = ok(
        &app,
        "POST",
        &format!("/companies/{company}/organizations"),
        &admin,
        Some(&party("South Customer")),
    )
    .await;
    let second_id = second["id"].as_str().unwrap().to_owned();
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
    let notax_id = notax["id"].as_str().unwrap().to_owned();
    let standard = ok(
        &app,
        "POST",
        &format!("/companies/{company}/tax-codes"),
        &admin,
        Some(
            &json!({
                "code": "STD10",
                "name": "Standard rated 10 percent",
                "treatment": "standard",
                "rate": "10.000",
                "output_account_id": vat
            })
            .to_string(),
        ),
    )
    .await;
    let standard_id = standard["id"].as_str().unwrap().to_owned();
    let denied = call(
        &app,
        "POST",
        &format!("/companies/{company}/tax-codes"),
        Some(&accountant),
        Some(
            &json!({
                "code": "NOPE",
                "name": "Blocked",
                "treatment": "out_of_scope",
                "rate": "0.000"
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(denied.0, StatusCode::FORBIDDEN, "{}", denied.1);

    assert_eq!(posted_journals(&migrator, company).await, 0);
    assert_eq!(sequence_number(&migrator, company, "quotation").await, 1);
    let quotation = ok(
        &app,
        "POST",
        &format!("/companies/{company}/quotations"),
        &accountant,
        Some(&document(
            &customer_id,
            Some(contact_id),
            "2026-01-10",
            Some("2026-02-10"),
            "QREF",
            "January proposal",
            "JOB-9",
            vec![line(
                "Advisory services",
                "1.0000",
                "100.000",
                "amount",
                "0.000",
                &notax_id,
                None,
            )],
        )),
    )
    .await;
    let quotation_id = quotation["id"].as_str().unwrap().to_owned();
    assert_eq!(quotation["state"], "draft");
    assert_eq!(quotation["total"], "100.000");
    assert_eq!(quotation["tax_total"], "0.000");
    assert!(quotation["document_number"].is_null());
    assert_eq!(quotation["details_frozen"], false);
    assert_eq!(sequence_number(&migrator, company, "quotation").await, 1);
    assert_eq!(posted_journals(&migrator, company).await, 0);

    let issued_quote = ok(
        &app,
        "POST",
        &format!("/companies/{company}/quotations/{quotation_id}/issue"),
        &accountant,
        Some(&json!({"version": 1, "idempotency_key": "quote-issue-001"}).to_string()),
    )
    .await;
    assert_eq!(issued_quote["document_number"], "ZGC-EVN-QTN-2026-000001");
    assert_eq!(issued_quote["state"], "issued");
    assert_eq!(issued_quote["customer_name"], "North Customer");
    assert_eq!(issued_quote["contact_name"], "Noor Ali");
    assert_eq!(issued_quote["company_legal_name"], "Sales Test W.L.L.");
    assert_eq!(issued_quote["details_frozen"], true);
    assert_eq!(posted_journals(&migrator, company).await, 0);
    let repeated_quote = ok(
        &app,
        "POST",
        &format!("/companies/{company}/quotations/{quotation_id}/issue"),
        &accountant,
        Some(&json!({"version": 1, "idempotency_key": "quote-issue-001"}).to_string()),
    )
    .await;
    assert_eq!(repeated_quote["document_number"], "ZGC-EVN-QTN-2026-000001");
    assert_eq!(sequence_number(&migrator, company, "quotation").await, 2);
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/quotations/{quotation_id}/accept"),
        &accountant,
        None,
    )
    .await;
    assert_eq!(posted_journals(&migrator, company).await, 0);
    let quote_pdf = call(
        &app,
        "GET",
        &format!("/companies/{company}/quotations/{quotation_id}/pdf"),
        Some(&viewer),
        None,
    )
    .await;
    assert_eq!(quote_pdf.0, StatusCode::OK, "{}", quote_pdf.1);
    assert!(quote_pdf.1.contains("%PDF-1.4"));
    assert!(quote_pdf.1.contains("ZGC-EVN-QTN-2026-000001"));
    assert!(quote_pdf.1.contains("100.000"));
    assert!(quote_pdf.1.contains("Sales Test W.L.L."));

    assert_eq!(sequence_number(&migrator, company, "invoice").await, 1);
    let converted = ok(
        &app,
        "POST",
        &format!("/companies/{company}/quotations/{quotation_id}/convert"),
        &accountant,
        Some(
            &json!({
                "idempotency_key": "quote-convert-001",
                "invoice_date": "2026-01-15",
                "due_date": "2026-02-15",
                "revenue_account_id": revenue
            })
            .to_string(),
        ),
    )
    .await;
    let invoice_id = converted["id"].as_str().unwrap().to_owned();
    assert_eq!(converted["state"], "draft");
    assert_eq!(
        converted["source_quotation_number"],
        "ZGC-EVN-QTN-2026-000001"
    );
    assert_eq!(converted["total"], "100.000");
    assert_eq!(converted["tax_total"], "0.000");
    assert_eq!(converted["lines"][0]["description"], "Advisory services");
    assert_eq!(converted["lines"][0]["revenue_account_id"], revenue);
    assert_eq!(converted["operation_reference"], "JOB-9");
    assert!(converted["document_number"].is_null());
    assert_eq!(converted["journal_id"], Value::Null);
    assert_eq!(sequence_number(&migrator, company, "invoice").await, 1);
    assert_eq!(posted_journals(&migrator, company).await, 0);
    let converted_again = ok(
        &app,
        "POST",
        &format!("/companies/{company}/quotations/{quotation_id}/convert"),
        &accountant,
        Some(
            &json!({
                "idempotency_key": "quote-convert-001",
                "invoice_date": "2026-01-15",
                "due_date": "2026-02-15",
                "revenue_account_id": revenue
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(converted_again["id"], invoice_id);
    let duplicate = call(
        &app,
        "POST",
        &format!("/companies/{company}/quotations/{quotation_id}/convert"),
        Some(&accountant),
        Some(
            &json!({
                "idempotency_key": "quote-convert-002",
                "invoice_date": "2026-01-15",
                "due_date": "2026-02-15",
                "revenue_account_id": revenue
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(duplicate.0, StatusCode::CONFLICT, "{}", duplicate.1);
    assert!(duplicate.1.contains("quotation_already_converted"));
    assert_eq!(invoice_count(&migrator, company).await, 1);

    let issued = ok(
        &app,
        "POST",
        &format!("/companies/{company}/invoices/{invoice_id}/issue"),
        &accountant,
        Some(&json!({"version": 1, "idempotency_key": "invoice-issue-001"}).to_string()),
    )
    .await;
    assert_eq!(issued["document_number"], "ZGC-EVN-INV-2026-000001");
    assert_eq!(issued["journal_reference"], "ZGC-EVN-JNL-2026-000001");
    assert_eq!(issued["state"], "issued");
    assert_eq!(issued["settlement"], "unpaid");
    assert_eq!(issued["total"], "100.000");
    assert_eq!(issued["outstanding"], "100.000");
    assert_eq!(issued["customer_name"], "North Customer");
    assert_eq!(issued["company_legal_name"], "Sales Test W.L.L.");
    assert_eq!(issued["details_frozen"], true);
    assert!(issued["journal_id"].as_str().is_some());
    assert_eq!(posted_journals(&migrator, company).await, 1);
    assert_eq!(sequence_number(&migrator, company, "invoice").await, 2);
    let issued_again = ok(
        &app,
        "POST",
        &format!("/companies/{company}/invoices/{invoice_id}/issue"),
        &accountant,
        Some(&json!({"version": 1, "idempotency_key": "invoice-issue-001"}).to_string()),
    )
    .await;
    assert_eq!(issued_again["document_number"], "ZGC-EVN-INV-2026-000001");
    assert_eq!(
        issued_again["journal_reference"],
        issued["journal_reference"]
    );
    assert_eq!(issued_again["journal_id"], issued["journal_id"]);
    assert_eq!(posted_journals(&migrator, company).await, 1);
    expect_balance(
        &app,
        &viewer,
        company,
        "2026-01-15",
        "1200",
        "100.000",
        "0.000",
    )
    .await;
    expect_balance(
        &app,
        &viewer,
        company,
        "2026-01-15",
        "4000",
        "0.000",
        "100.000",
    )
    .await;
    let blocked_edit = call(
        &app,
        "PUT",
        &format!("/companies/{company}/invoices/{invoice_id}"),
        Some(&accountant),
        Some(
            &json!({
                "version": issued["version"],
                "organization_id": customer_id,
                "contact_id": contact_id,
                "document_date": "2026-01-15",
                "secondary_date": "2026-02-15",
                "reference": "QREF",
                "description": "Changed",
                "operation_reference": "JOB-9",
                "lines": [line("Advisory services", "1.0000", "100.000", "amount", "0.000", &notax_id, Some(&revenue))]
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(blocked_edit.0, StatusCode::CONFLICT, "{}", blocked_edit.1);
    assert!(blocked_edit.1.contains("credit_note_required"));
    let blocked_reverse = call(
        &app,
        "POST",
        &format!(
            "/companies/{company}/journals/{}/reverse",
            issued["journal_id"].as_str().unwrap()
        ),
        Some(&accountant),
        Some(
            &json!({
                "idempotency_key": "invoice-reverse-no",
                "accounting_date": "2026-01-16",
                "reason": "Credit note is required"
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(
        blocked_reverse.0,
        StatusCode::CONFLICT,
        "{}",
        blocked_reverse.1
    );
    assert!(blocked_reverse.1.contains("credit_note_required"));
    assert_eq!(posted_journals(&migrator, company).await, 1);

    ok(
        &app,
        "PATCH",
        &format!("/companies/{company}/organizations/{customer_id}"),
        &admin,
        Some(
            &json!({
                "name": "Renamed Customer",
                "is_customer": true,
                "is_supplier": false,
                "billing_address": "New address",
                "tax_identifier": "999",
                "phone": "",
                "email": "",
                "active": true
            })
            .to_string(),
        ),
    )
    .await;
    let frozen = ok(
        &app,
        "GET",
        &format!("/companies/{company}/invoices/{invoice_id}"),
        &viewer,
        None,
    )
    .await;
    assert_eq!(frozen["customer_name"], "North Customer");
    assert_eq!(frozen["company_legal_name"], "Sales Test W.L.L.");
    let invoice_pdf = call(
        &app,
        "GET",
        &format!("/companies/{company}/invoices/{invoice_id}/pdf"),
        Some(&viewer),
        None,
    )
    .await;
    assert_eq!(invoice_pdf.0, StatusCode::OK);
    assert!(invoice_pdf.1.contains("ZGC-EVN-INV-2026-000001"));
    assert!(invoice_pdf.1.contains("100.000"));
    assert!(invoice_pdf.1.contains("North Customer"));
    assert!(invoice_pdf.1.contains("Sales Test W.L.L."));

    let first_receipt = ok(
        &app,
        "POST",
        &format!("/companies/{company}/receipts"),
        &accountant,
        Some(&receipt(
            &customer_id,
            "2026-01-20",
            &cash,
            "40.000",
            "RCPT-40",
            "receipt-post-040",
            vec![(&invoice_id, "40.000")],
        )),
    )
    .await;
    let first_receipt_id = first_receipt["id"].as_str().unwrap().to_owned();
    assert_eq!(first_receipt["document_number"], "ZGC-EVN-RCT-2026-000001");
    assert_eq!(first_receipt["amount"], "40.000");
    assert_eq!(first_receipt["allocated_total"], "40.000");
    assert_eq!(first_receipt["unallocated_amount"], "0.000");
    assert_eq!(first_receipt["state"], "posted");
    let after_forty = ok(
        &app,
        "GET",
        &format!("/companies/{company}/invoices/{invoice_id}"),
        &viewer,
        None,
    )
    .await;
    assert_eq!(after_forty["outstanding"], "60.000");
    assert_eq!(after_forty["settlement"], "part_paid");
    assert_eq!(after_forty["total"], "100.000");
    expect_balance(
        &app,
        &viewer,
        company,
        "2026-01-20",
        "1000",
        "40.000",
        "0.000",
    )
    .await;
    expect_balance(
        &app,
        &viewer,
        company,
        "2026-01-20",
        "1200",
        "60.000",
        "0.000",
    )
    .await;
    expect_balance(
        &app,
        &viewer,
        company,
        "2026-01-20",
        "4000",
        "0.000",
        "100.000",
    )
    .await;
    let receipt_again = ok(
        &app,
        "POST",
        &format!("/companies/{company}/receipts"),
        &accountant,
        Some(&receipt(
            &customer_id,
            "2026-01-20",
            &cash,
            "40.000",
            "RCPT-40",
            "receipt-post-040",
            vec![(&invoice_id, "40.000")],
        )),
    )
    .await;
    assert_eq!(receipt_again["id"], first_receipt_id);
    assert_eq!(posted_journals(&migrator, company).await, 2);
    let receipt_pdf = call(
        &app,
        "GET",
        &format!("/companies/{company}/receipts/{first_receipt_id}/pdf"),
        Some(&viewer),
        None,
    )
    .await;
    assert!(receipt_pdf.1.contains("ZGC-EVN-RCT-2026-000001"));
    assert!(receipt_pdf.1.contains("40.000"));
    assert!(receipt_pdf.1.contains("on account"));

    let second_receipt = ok(
        &app,
        "POST",
        &format!("/companies/{company}/receipts"),
        &accountant,
        Some(&receipt(
            &customer_id,
            "2026-01-25",
            &cash,
            "60.000",
            "RCPT-60",
            "receipt-post-060",
            vec![(&invoice_id, "60.000")],
        )),
    )
    .await;
    assert_eq!(second_receipt["document_number"], "ZGC-EVN-RCT-2026-000002");
    let paid = ok(
        &app,
        "GET",
        &format!("/companies/{company}/invoices/{invoice_id}"),
        &viewer,
        None,
    )
    .await;
    assert_eq!(paid["outstanding"], "0.000");
    assert_eq!(paid["settlement"], "paid");
    assert_eq!(paid["overdue"], false);
    expect_balance(
        &app,
        &viewer,
        company,
        "2026-01-25",
        "1000",
        "100.000",
        "0.000",
    )
    .await;
    expect_absent(&app, &viewer, company, "2026-01-25", "1200").await;
    expect_balance(
        &app,
        &viewer,
        company,
        "2026-01-25",
        "4000",
        "0.000",
        "100.000",
    )
    .await;

    let reversed = ok(
        &app,
        "POST",
        &format!("/companies/{company}/receipts/{first_receipt_id}/reverse"),
        &accountant,
        Some(
            &json!({
                "idempotency_key": "receipt-reverse-040",
                "reversal_date": "2026-01-28",
                "reason": "Bank returned the first receipt"
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(reversed["state"], "reversed");
    assert_eq!(reversed["reversal_date"], "2026-01-28");
    assert_eq!(reversed["amount"], "40.000");
    let reopened = ok(
        &app,
        "GET",
        &format!("/companies/{company}/invoices/{invoice_id}"),
        &viewer,
        None,
    )
    .await;
    assert_eq!(reopened["outstanding"], "40.000");
    assert_eq!(reopened["settlement"], "part_paid");
    assert_eq!(reopened["overdue"], "2026-02-15" < today.as_str());
    expect_balance(
        &app,
        &viewer,
        company,
        "2026-01-28",
        "1000",
        "60.000",
        "0.000",
    )
    .await;
    expect_balance(
        &app,
        &viewer,
        company,
        "2026-01-28",
        "1200",
        "40.000",
        "0.000",
    )
    .await;
    expect_balance(
        &app,
        &viewer,
        company,
        "2026-01-28",
        "4000",
        "0.000",
        "100.000",
    )
    .await;
    let reverse_again = ok(
        &app,
        "POST",
        &format!("/companies/{company}/receipts/{first_receipt_id}/reverse"),
        &accountant,
        Some(
            &json!({
                "idempotency_key": "receipt-reverse-040",
                "reversal_date": "2026-01-28",
                "reason": "Bank returned the first receipt"
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(
        reverse_again["reversal_journal_id"],
        reversed["reversal_journal_id"]
    );
    let reverse_other = call(
        &app,
        "POST",
        &format!("/companies/{company}/receipts/{first_receipt_id}/reverse"),
        Some(&accountant),
        Some(
            &json!({
                "idempotency_key": "receipt-reverse-041",
                "reversal_date": "2026-01-28",
                "reason": "Bank returned the first receipt"
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(reverse_other.0, StatusCode::CONFLICT, "{}", reverse_other.1);
    assert!(reverse_other.1.contains("receipt_reversed"));
    assert_eq!(posted_journals(&migrator, company).await, 4);

    let before_receipt = statement(
        &app,
        &viewer,
        company,
        &customer_id,
        "2026-01-01",
        "2026-01-19",
    )
    .await;
    assert_eq!(before_receipt["opening_balance"], "0.000");
    assert_eq!(before_receipt["closing_balance"], "100.000");
    assert_eq!(before_receipt["line_count"], 1);
    assert_eq!(before_receipt["outstanding_total"], "100.000");
    assert!(
        before_receipt["opening_subledger_note"]
            .as_str()
            .unwrap()
            .contains("not assigned")
    );
    let after_reverse = statement(
        &app,
        &viewer,
        company,
        &customer_id,
        "2026-01-01",
        "2026-01-31",
    )
    .await;
    assert_eq!(after_reverse["closing_balance"], "40.000");
    assert_eq!(after_reverse["outstanding_total"], "40.000");
    assert_eq!(after_reverse["line_count"], 4);
    let aged_early = aging(&app, &viewer, company, "2026-01-20").await;
    assert_eq!(aged_early["current"], "60.000");
    assert_eq!(aged_early["outstanding_total"], "60.000");
    let aged_paid = aging(&app, &viewer, company, "2026-01-25").await;
    assert_eq!(aged_paid["outstanding_total"], "0.000");
    assert_eq!(aged_paid["invoice_count"], 0);
    let aged_late = aging(&app, &viewer, company, "2026-02-16").await;
    assert_eq!(aged_late["days_1_30"], "40.000");
    assert_eq!(aged_late["outstanding_total"], "40.000");
    let reconciled = ok(
        &app,
        "GET",
        &format!("/companies/{company}/reports/receivables-reconciliation?as_of=2026-01-28"),
        &viewer,
        None,
    )
    .await;
    assert_eq!(reconciled["control_balance"], "40.000");
    assert_eq!(reconciled["customer_subledger_total"], "40.000");
    assert_eq!(reconciled["unassigned_balance"], "0.000");
    let exported = call(
        &app,
        "GET",
        &format!("/companies/{company}/invoices.csv"),
        Some(&viewer),
        None,
    )
    .await;
    assert_eq!(exported.0, StatusCode::OK, "{}", exported.1);
    assert!(exported.1.contains("ZGC-EVN-INV-2026-000001"));
    assert!(
        exported
            .1
            .contains("count,1,amount,100.000,outstanding,40.000")
    );

    let rejected_opening = call(
        &app,
        "POST",
        &format!("/companies/{company}/opening-balances"),
        Some(&admin),
        Some(
            &json!({
                "account_id": receivable,
                "accounting_date": "2026-01-01",
                "debit": "25.000",
                "credit": "0.000",
                "idempotency_key": "opening-ar-025"
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(
        rejected_opening.0,
        StatusCode::UNPROCESSABLE_ENTITY,
        "{}",
        rejected_opening.1
    );
    assert!(
        rejected_opening
            .1
            .contains("control_account_requires_document")
    );
    // Books from before migration 0024 can still hold an account-level receivable opening.
    let admin_id: Uuid = sqlx::query_scalar("SELECT id FROM users WHERE username = $1")
        .bind("sales.user.admin")
        .fetch_one(&migrator)
        .await
        .unwrap();
    sqlx::query(
        "SELECT * FROM post_opening_balance_in_vertical($1, $2, $3::uuid, '2026-01-01', 25.000, 0, 'legacy-opening-ar-025', NULL)",
    )
    .bind(company)
    .bind(admin_id)
    .bind(&receivable)
    .execute(&migrator)
    .await
    .unwrap();
    let legacy = ok(
        &app,
        "GET",
        &format!("/companies/{company}/reports/receivables-control?as_of=2026-01-28"),
        &viewer,
        None,
    )
    .await;
    assert_eq!(legacy["difference"], "25.000", "{legacy}");
    assert_eq!(legacy["unexplained_difference"], "0.000");
    assert_eq!(
        legacy["differences"][0]["category"],
        "account_opening_without_party"
    );
    let with_opening = ok(
        &app,
        "GET",
        &format!("/companies/{company}/reports/receivables-reconciliation?as_of=2026-01-28"),
        &viewer,
        None,
    )
    .await;
    assert_eq!(with_opening["control_balance"], "65.000");
    assert_eq!(with_opening["customer_subledger_total"], "40.000");
    assert_eq!(with_opening["unassigned_balance"], "25.000");
    let statement_without_opening = statement(
        &app,
        &viewer,
        company,
        &customer_id,
        "2026-01-01",
        "2026-01-31",
    )
    .await;
    assert_eq!(statement_without_opening["closing_balance"], "40.000");

    let journals_before_edges = posted_journals(&migrator, company).await;
    let closed_draft = ok(
        &app,
        "POST",
        &format!("/companies/{company}/invoices"),
        &accountant,
        Some(&document(
            &customer_id,
            None,
            "2025-06-01",
            Some("2025-06-15"),
            "OLD",
            "Closed period",
            "",
            vec![line(
                "Old supply",
                "1.0000",
                "5.000",
                "amount",
                "0.000",
                &notax_id,
                Some(&revenue),
            )],
        )),
    )
    .await;
    let closed_issue = call(
        &app,
        "POST",
        &format!(
            "/companies/{company}/invoices/{}/issue",
            closed_draft["id"].as_str().unwrap()
        ),
        Some(&accountant),
        Some(&json!({"version": 1, "idempotency_key": "invoice-closed-001"}).to_string()),
    )
    .await;
    assert_eq!(
        closed_issue.0,
        StatusCode::UNPROCESSABLE_ENTITY,
        "{}",
        closed_issue.1
    );
    assert!(closed_issue.1.contains("period_not_open"));
    assert_eq!(sequence_number(&migrator, company, "invoice").await, 2);
    assert_eq!(
        posted_journals(&migrator, company).await,
        journals_before_edges
    );

    let viewer_write = call(
        &app,
        "POST",
        &format!("/companies/{company}/invoices"),
        Some(&viewer),
        Some(&document(
            &customer_id,
            None,
            "2026-03-01",
            Some("2026-03-15"),
            "VIEW",
            "Viewer",
            "",
            vec![line(
                "Blocked",
                "1.0000",
                "5.000",
                "amount",
                "0.000",
                &notax_id,
                Some(&revenue),
            )],
        )),
    )
    .await;
    assert_eq!(viewer_write.0, StatusCode::FORBIDDEN, "{}", viewer_write.1);

    let other_vertical: Uuid = sqlx::query_scalar(
        "INSERT INTO business_verticals (company_id, code, name)
         VALUES ($1, 'EVN', 'Zoom Events')
         RETURNING id",
    )
    .bind(other)
    .fetch_one(&migrator)
    .await
    .unwrap();
    let foreign = call(
        &app,
        "POST",
        &format!("/companies/{other}/invoices"),
        Some(&admin),
        Some(&document_for(
            &customer_id,
            None,
            "2026-03-01",
            Some("2026-03-15"),
            "X",
            "Wrong company",
            "",
            &other_vertical.to_string(),
            vec![line(
                "Blocked",
                "1.0000",
                "5.000",
                "amount",
                "0.000",
                &notax_id,
                Some(&revenue),
            )],
        )),
    )
    .await;
    assert_eq!(foreign.0, StatusCode::UNPROCESSABLE_ENTITY, "{}", foreign.1);
    assert!(foreign.1.contains("not_customer"));
    assert_eq!(invoice_count(&migrator, other).await, 0);

    let bad_discount = call(
        &app,
        "POST",
        &format!("/companies/{company}/invoices"),
        Some(&accountant),
        Some(&document(
            &customer_id,
            None,
            "2026-03-01",
            Some("2026-03-15"),
            "DISC",
            "Too much discount",
            "",
            vec![line(
                "Discount",
                "1.0000",
                "1.000",
                "amount",
                "2.000",
                &notax_id,
                Some(&revenue),
            )],
        )),
    )
    .await;
    assert_eq!(
        bad_discount.0,
        StatusCode::UNPROCESSABLE_ENTITY,
        "{}",
        bad_discount.1
    );
    assert!(bad_discount.1.contains("discount_invalid"));
    let missing_tax = call(
        &app,
        "POST",
        &format!("/companies/{company}/invoices"),
        Some(&accountant),
        Some(&document(
            &customer_id,
            None,
            "2026-03-01",
            Some("2026-03-15"),
            "TAX",
            "Missing tax",
            "",
            vec![line(
                "No tax code",
                "1.0000",
                "1.000",
                "amount",
                "0.000",
                "00000000-0000-0000-0000-000000000099",
                Some(&revenue),
            )],
        )),
    )
    .await;
    assert_eq!(
        missing_tax.0,
        StatusCode::UNPROCESSABLE_ENTITY,
        "{}",
        missing_tax.1
    );
    assert!(missing_tax.1.contains("tax_code"));

    let rounded = issue_direct(
        &app,
        &accountant,
        company,
        &customer_id,
        "2026-03-02",
        "2026-04-02",
        "ROUND",
        "Rounding fixture",
        "round-invoice-001",
        vec![
            line(
                "Tiny quantity",
                "1.5000",
                "0.001",
                "amount",
                "0.000",
                &notax_id,
                Some(&revenue),
            ),
            line(
                "Discounted standard",
                "1.0000",
                "10.005",
                "percent",
                "10.0000",
                &standard_id,
                Some(&revenue),
            ),
        ],
    )
    .await;
    assert_eq!(rounded["subtotal"], "10.007");
    assert_eq!(rounded["discount_total"], "1.001");
    assert_eq!(rounded["tax_total"], "0.900");
    assert_eq!(rounded["total"], "9.906");
    assert_eq!(rounded["lines"][0]["line_total"], "0.002");
    assert_eq!(rounded["lines"][1]["discount_amount"], "1.001");
    assert_eq!(rounded["lines"][1]["net_amount"], "9.004");
    assert_eq!(rounded["lines"][1]["tax_amount"], "0.900");
    let rounded_journal = ok(
        &app,
        "GET",
        &format!(
            "/companies/{company}/journals/{}",
            rounded["journal_id"].as_str().unwrap()
        ),
        &viewer,
        None,
    )
    .await;
    assert_eq!(line_amount(&rounded_journal, &receivable, true), "9.906");
    assert_eq!(line_amount(&rounded_journal, &revenue, false), "9.006");
    assert_eq!(line_amount(&rounded_journal, &vat, false), "0.900");

    let left = issue_direct(
        &app,
        &accountant,
        company,
        &customer_id,
        "2026-03-03",
        "2026-04-03",
        "A",
        "First of two",
        "multi-invoice-a",
        vec![line(
            "Part A",
            "1.0000",
            "30.000",
            "amount",
            "0.000",
            &notax_id,
            Some(&revenue),
        )],
    )
    .await;
    let right = issue_direct(
        &app,
        &accountant,
        company,
        &customer_id,
        "2026-03-03",
        "2026-04-03",
        "B",
        "Second of two",
        "multi-invoice-b",
        vec![line(
            "Part B",
            "1.0000",
            "20.000",
            "amount",
            "0.000",
            &notax_id,
            Some(&revenue),
        )],
    )
    .await;
    let combined = ok(
        &app,
        "POST",
        &format!("/companies/{company}/receipts"),
        &accountant,
        Some(&receipt(
            &customer_id,
            "2026-03-04",
            &cash,
            "50.000",
            "BOTH",
            "receipt-both-050",
            vec![
                (left["id"].as_str().unwrap(), "30.000"),
                (right["id"].as_str().unwrap(), "20.000"),
            ],
        )),
    )
    .await;
    assert_eq!(combined["allocated_total"], "50.000");
    assert_eq!(combined["unallocated_amount"], "0.000");
    let left_paid = ok(
        &app,
        "GET",
        &format!(
            "/companies/{company}/invoices/{}",
            left["id"].as_str().unwrap()
        ),
        &viewer,
        None,
    )
    .await;
    assert_eq!(left_paid["settlement"], "paid");

    let parked_invoice = issue_direct(
        &app,
        &accountant,
        company,
        &customer_id,
        "2026-03-05",
        "2026-04-05",
        "PARK",
        "Later allocation",
        "park-invoice-001",
        vec![line(
            "Parked",
            "1.0000",
            "15.000",
            "amount",
            "0.000",
            &notax_id,
            Some(&revenue),
        )],
    )
    .await;
    let parked = ok(
        &app,
        "POST",
        &format!("/companies/{company}/receipts"),
        &accountant,
        Some(&receipt(
            &customer_id,
            "2026-03-06",
            &cash,
            "15.000",
            "ONACCT",
            "receipt-park-015",
            vec![],
        )),
    )
    .await;
    assert_eq!(parked["unallocated_amount"], "15.000");
    assert_eq!(parked["allocations"].as_array().unwrap().len(), 0);
    let still_open = ok(
        &app,
        "GET",
        &format!(
            "/companies/{company}/invoices/{}",
            parked_invoice["id"].as_str().unwrap()
        ),
        &viewer,
        None,
    )
    .await;
    assert_eq!(still_open["outstanding"], "15.000");
    let journals_before_allocation = posted_journals(&migrator, company).await;
    let allocated = ok(
        &app,
        "POST",
        &format!(
            "/companies/{company}/receipts/{}/allocations",
            parked["id"].as_str().unwrap()
        ),
        &accountant,
        Some(
            &json!({
                "idempotency_key": "allocate-park-015",
                "allocation_date": "2026-03-07",
                "allocations": [{"invoice_id": parked_invoice["id"], "amount": "15.000"}]
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(allocated["unallocated_amount"], "0.000");
    assert_eq!(allocated["journal_id"], parked["journal_id"]);
    assert_eq!(
        posted_journals(&migrator, company).await,
        journals_before_allocation
    );
    let parked_paid = ok(
        &app,
        "GET",
        &format!(
            "/companies/{company}/invoices/{}",
            parked_invoice["id"].as_str().unwrap()
        ),
        &viewer,
        None,
    )
    .await;
    assert_eq!(parked_paid["settlement"], "paid");

    let south_invoice = issue_direct(
        &app,
        &accountant,
        company,
        &second_id,
        "2026-03-08",
        "2026-04-08",
        "SOUTH",
        "Other customer",
        "south-invoice-001",
        vec![line(
            "South supply",
            "1.0000",
            "8.000",
            "amount",
            "0.000",
            &notax_id,
            Some(&revenue),
        )],
    )
    .await;
    let wrong_party = call(
        &app,
        "POST",
        &format!("/companies/{company}/receipts"),
        Some(&accountant),
        Some(&receipt(
            &customer_id,
            "2026-03-08",
            &cash,
            "8.000",
            "WRONG",
            "receipt-wrong-party",
            vec![(south_invoice["id"].as_str().unwrap(), "8.000")],
        )),
    )
    .await;
    assert_eq!(
        wrong_party.0,
        StatusCode::UNPROCESSABLE_ENTITY,
        "{}",
        wrong_party.1
    );
    assert!(wrong_party.1.contains("allocation_customer"));
    assert_eq!(receipt_count(&migrator, company, "WRONG").await, 0);

    let over_invoice = issue_direct(
        &app,
        &accountant,
        company,
        &customer_id,
        "2026-03-09",
        "2026-04-09",
        "OVER",
        "Over allocation",
        "over-invoice-001",
        vec![line(
            "Over",
            "1.0000",
            "10.000",
            "amount",
            "0.000",
            &notax_id,
            Some(&revenue),
        )],
    )
    .await;
    let before_failed = posted_journals(&migrator, company).await;
    let too_much = call(
        &app,
        "POST",
        &format!("/companies/{company}/receipts"),
        Some(&accountant),
        Some(&receipt(
            &customer_id,
            "2026-03-09",
            &cash,
            "12.000",
            "TOO",
            "receipt-too-much",
            vec![(over_invoice["id"].as_str().unwrap(), "12.000")],
        )),
    )
    .await;
    assert_eq!(too_much.0, StatusCode::CONFLICT, "{}", too_much.1);
    assert!(too_much.1.contains("allocation_exceeds_invoice"));
    assert_eq!(posted_journals(&migrator, company).await, before_failed);
    assert_eq!(receipt_count(&migrator, company, "TOO").await, 0);
    let untouched = ok(
        &app,
        "GET",
        &format!(
            "/companies/{company}/invoices/{}",
            over_invoice["id"].as_str().unwrap()
        ),
        &viewer,
        None,
    )
    .await;
    assert_eq!(untouched["outstanding"], "10.000");

    let race_invoice = issue_direct(
        &app,
        &accountant,
        company,
        &customer_id,
        "2026-03-10",
        "2026-04-10",
        "RACE",
        "Concurrent allocation",
        "race-invoice-001",
        vec![line(
            "Race",
            "1.0000",
            "50.000",
            "amount",
            "0.000",
            &notax_id,
            Some(&revenue),
        )],
    )
    .await;
    let before_race = posted_journals(&migrator, company).await;
    let receipt_uri = format!("/companies/{company}/receipts");
    let left_body = receipt(
        &customer_id,
        "2026-03-10",
        &cash,
        "40.000",
        "RACE-A",
        "receipt-race-a",
        vec![(race_invoice["id"].as_str().unwrap(), "40.000")],
    );
    let right_body = receipt(
        &customer_id,
        "2026-03-10",
        &cash,
        "40.000",
        "RACE-B",
        "receipt-race-b",
        vec![(race_invoice["id"].as_str().unwrap(), "40.000")],
    );
    let (first, second_try) = tokio::join!(
        call(
            &app,
            "POST",
            &receipt_uri,
            Some(&accountant),
            Some(&left_body)
        ),
        call(
            &app,
            "POST",
            &receipt_uri,
            Some(&accountant),
            Some(&right_body)
        )
    );
    let successes = [first.0, second_try.0]
        .into_iter()
        .filter(|status| *status == StatusCode::OK)
        .count();
    assert_eq!(successes, 1, "{}\n{}", first.1, second_try.1);
    assert_eq!(posted_journals(&migrator, company).await, before_race + 1);
    let raced = ok(
        &app,
        "GET",
        &format!(
            "/companies/{company}/invoices/{}",
            race_invoice["id"].as_str().unwrap()
        ),
        &viewer,
        None,
    )
    .await;
    assert_eq!(raced["outstanding"], "10.000");
}

fn line(
    description: &str,
    quantity: &str,
    price: &str,
    discount_kind: &str,
    discount_value: &str,
    tax_code_id: &str,
    revenue_account_id: Option<&str>,
) -> Value {
    json!({
        "description": description,
        "quantity": quantity,
        "unit_price": price,
        "discount_kind": discount_kind,
        "discount_value": discount_value,
        "tax_code_id": tax_code_id,
        "revenue_account_id": revenue_account_id
    })
}

#[allow(clippy::too_many_arguments)]
fn document(
    organization_id: &str,
    contact_id: Option<&str>,
    date: &str,
    secondary: Option<&str>,
    reference: &str,
    description: &str,
    operation: &str,
    lines: Vec<Value>,
) -> String {
    document_for(
        organization_id,
        contact_id,
        date,
        secondary,
        reference,
        description,
        operation,
        &numbered_vertical(),
        lines,
    )
}

#[allow(clippy::too_many_arguments)]
fn document_for(
    organization_id: &str,
    contact_id: Option<&str>,
    date: &str,
    secondary: Option<&str>,
    reference: &str,
    description: &str,
    operation: &str,
    vertical_id: &str,
    lines: Vec<Value>,
) -> String {
    json!({
        "organization_id": organization_id,
        "contact_id": contact_id,
        "document_date": date,
        "secondary_date": secondary,
        "reference": reference,
        "description": description,
        "operation_reference": operation,
        "vertical_id": vertical_id,
        "lines": lines
    })
    .to_string()
}

fn receipt(
    organization_id: &str,
    date: &str,
    cash_account_id: &str,
    amount: &str,
    reference: &str,
    key: &str,
    allocations: Vec<(&str, &str)>,
) -> String {
    json!({
        "idempotency_key": key,
        "organization_id": organization_id,
        "receipt_date": date,
        "cash_account_id": cash_account_id,
        "amount": amount,
        "reference": reference,
        "description": reference,
        "vertical_id": numbered_vertical(),
        "allocations": allocations.into_iter().map(|(invoice_id, amount)| json!({
            "invoice_id": invoice_id,
            "amount": amount
        })).collect::<Vec<_>>()
    })
    .to_string()
}

#[allow(clippy::too_many_arguments)]
async fn issue_direct(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    customer_id: &str,
    date: &str,
    due: &str,
    reference: &str,
    description: &str,
    key: &str,
    lines: Vec<Value>,
) -> Value {
    let draft = ok(
        app,
        "POST",
        &format!("/companies/{company}/invoices"),
        token,
        Some(&document(
            customer_id,
            None,
            date,
            Some(due),
            reference,
            description,
            "",
            lines,
        )),
    )
    .await;
    ok(
        app,
        "POST",
        &format!(
            "/companies/{company}/invoices/{}/issue",
            draft["id"].as_str().unwrap()
        ),
        token,
        Some(&json!({"version": draft["version"], "idempotency_key": key}).to_string()),
    )
    .await
}

async fn statement(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    customer_id: &str,
    from: &str,
    to: &str,
) -> Value {
    ok(
        app,
        "GET",
        &format!("/companies/{company}/customers/{customer_id}/statement?from={from}&to={to}"),
        token,
        None,
    )
    .await
}

async fn aging(app: &axum::Router, token: &str, company: Uuid, as_of: &str) -> Value {
    ok(
        app,
        "GET",
        &format!("/companies/{company}/reports/receivables-aging?as_of={as_of}"),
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

async fn posted_count(pool: &PgPool, company: Uuid) -> i64 {
    sqlx::query_scalar(
        "SELECT COUNT(*)::bigint FROM journals WHERE company_id = $1 AND state = 'posted'",
    )
    .bind(company)
    .fetch_one(pool)
    .await
    .unwrap()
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

fn line_amount(journal: &Value, account_id: &str, debit: bool) -> String {
    let field = if debit { "debit" } else { "credit" };
    journal["lines"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|line| line["account_id"] == account_id)
        .map(|line| line[field].as_str().unwrap())
        .find(|amount| *amount != "0.000")
        .unwrap_or("0.000")
        .to_owned()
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

async fn posted_journals(pool: &PgPool, company: Uuid) -> i64 {
    sqlx::query_scalar(
        "SELECT COUNT(*)::bigint FROM journals WHERE company_id = $1 AND state = 'posted'",
    )
    .bind(company)
    .fetch_one(pool)
    .await
    .unwrap()
}

async fn sequence_number(pool: &PgPool, company: Uuid, kind: &str) -> i64 {
    sqlx::query_scalar(
        "SELECT series.next_number
         FROM reference_series series
         JOIN reference_document_types types ON types.code = series.document_type
         JOIN companies ON COALESCE(companies.business_group_id, companies.id) = series.workspace_id
         WHERE companies.id = $1 AND types.legacy_kind = $2 AND series.vertical_code = 'EVN'",
    )
    .bind(company)
    .bind(kind)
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

async fn receipt_count(pool: &PgPool, company: Uuid, reference: &str) -> i64 {
    sqlx::query_scalar(
        "SELECT COUNT(*)::bigint FROM customer_receipts WHERE company_id = $1 AND reference = $2",
    )
    .bind(company)
    .bind(reference)
    .fetch_one(pool)
    .await
    .unwrap()
}

async fn ok(app: &axum::Router, method: &str, uri: &str, token: &str, body: Option<&str>) -> Value {
    let (status, body) = call(app, method, uri, Some(token), body).await;
    assert_eq!(status, StatusCode::OK, "{uri} {body}");
    serde_json::from_str(&body).unwrap()
}

#[tokio::test]
#[ignore]
async fn foreign_invoice_settles_in_bhd_at_two_rates() {
    let _permit = GATE.acquire().await.unwrap();
    let runtime = test_config();
    let migrator = migrator_pool();
    assert_disposable_database(&migrator).await;
    reset(&migrator).await;
    create_user(&migrator, "sales.user.admin", ADMIN_PASSWORD, false)
        .await
        .unwrap();
    create_company(&migrator, "Test Sales Currency")
        .await
        .unwrap();
    grant_membership(
        &migrator,
        "sales.user.admin",
        "Test Sales Currency",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    let app = app(runtime);
    let admin = token(&app, "sales.user.admin", ADMIN_PASSWORD).await;
    let company = company_id(&migrator, "Test Sales Currency").await;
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
    let vat = account(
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
        "Opening balance equity",
        "equity",
        "equity",
    )
    .await;
    let revenue = account(&app, &admin, company, "4000", "Sales", "income", "revenue").await;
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
    map_control(&app, &admin, company, "accounts_receivable", &receivable).await;
    map_control(&app, &admin, company, "default_cash", &cash).await;
    map_control(&app, &admin, company, "opening_balance_equity", &equity).await;
    map_control(&app, &admin, company, "vat_output", &vat).await;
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
    for (kind, prefix) in [("invoice", "INV"), ("receipt", "RCT")] {
        ok(
            &app,
            "PUT",
            &format!("/companies/{company}/document-sequences"),
            &admin,
            Some(&json!({"document_kind": kind, "prefix": prefix, "next_number": 1}).to_string()),
        )
        .await;
    }
    let customer = ok(
        &app,
        "POST",
        &format!("/companies/{company}/organizations"),
        &admin,
        Some(&party("Currency Customer")),
    )
    .await;
    let customer_id = customer["id"].as_str().unwrap();
    let notax = ok(
        &app,
        "POST",
        &format!("/companies/{company}/tax-codes"),
        &admin,
        Some(&json!({"code": "NOTAX", "name": "No tax", "treatment": "out_of_scope", "rate": "0.000"}).to_string()),
    )
    .await;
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
                "output_account_id": vat
            })
            .to_string(),
        ),
    )
    .await;
    let before_debits: String = sqlx::query_scalar(
        "SELECT COALESCE(SUM(debit), 0)::text FROM journal_lines l
         JOIN journals j ON j.id = l.journal_id
         WHERE j.company_id = $1 AND j.state = 'posted'",
    )
    .bind(company)
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert!(
        before_debits == "0" || before_debits == "0.000",
        "{before_debits}"
    );
    let draft = ok(
        &app,
        "POST",
        &format!("/companies/{company}/invoices"),
        &admin,
        Some(
            &json!({
                "organization_id": customer_id,
                "vertical_id": events,
                "document_date": "2026-03-01",
                "secondary_date": "2026-03-31",
                "description": "USD advisory",
                "currency_code": "USD",
                "accounting_rate": "0.376000",
                "vat_rate": "0.376000",
                "rate_date": "2026-03-01",
                "rate_source": "Documented test quote",
                "rate_note": "Test quote for 1 USD on the tax-point date",
                "lines": [{
                    "description": "Advisory",
                    "quantity": "1.0000",
                    "unit_price": "100.00",
                    "discount_kind": "percent",
                    "discount_value": "0",
                    "tax_code_id": standard["id"],
                    "revenue_account_id": revenue
                }]
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(draft["currency"]["code"], "USD");
    assert_eq!(draft["currency"]["foreign_total"], "110.00");
    assert_eq!(draft["total"], "41.360");
    let invoice_id = draft["id"].as_str().unwrap();
    let issued = ok(
        &app,
        "POST",
        &format!("/companies/{company}/invoices/{invoice_id}/issue"),
        &admin,
        Some(
            &json!({"version": draft["version"], "idempotency_key": "usd-issue-2026"}).to_string(),
        ),
    )
    .await;
    assert_eq!(issued["currency"]["rates_locked"], true);
    assert_eq!(issued["total"], "41.360");
    let first = ok(
        &app,
        "POST",
        &format!("/companies/{company}/invoices/{invoice_id}/record-payment"),
        &admin,
        Some(
            &json!({
                "idempotency_key": "usd-pay-one-26",
                "receipt_date": "2026-03-05",
                "cash_account_id": cash,
                "amount": "15.200",
                "settlement_rate": "0.380000",
                "settlement_rate_date": "2026-03-05",
                "settlement_rate_source": "Documented settlement quote",
                "settlement_rate_note": "First partial payment rate",
                "allocations": [{"invoice_id": invoice_id, "amount": "15.200", "foreign_amount": "40.00"}]
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(first["bhd_paid"], "15.200");
    let second = ok(
        &app,
        "POST",
        &format!("/companies/{company}/invoices/{invoice_id}/record-payment"),
        &admin,
        Some(
            &json!({
                "idempotency_key": "usd-pay-two-26",
                "receipt_date": "2026-03-20",
                "cash_account_id": cash,
                "amount": "25.900",
                "settlement_rate": "0.370000",
                "settlement_rate_date": "2026-03-20",
                "settlement_rate_source": "Documented settlement quote",
                "settlement_rate_note": "Final payment rate",
                "allocations": [{"invoice_id": invoice_id, "amount": "25.900", "foreign_amount": "70.00"}]
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(second["bhd_paid"], "25.900");
    let open = ok(
        &app,
        "GET",
        &format!("/companies/{company}/invoices/{invoice_id}"),
        &admin,
        None,
    )
    .await;
    assert_eq!(open["outstanding"], "0.000");
    assert_eq!(open["currency"]["foreign_outstanding"], "0.00");
    let repeated = ok(
        &app,
        "POST",
        &format!("/companies/{company}/invoices/{invoice_id}/record-payment"),
        &admin,
        Some(
            &json!({
                "idempotency_key": "usd-pay-one-26",
                "receipt_date": "2026-03-05",
                "cash_account_id": cash,
                "amount": "15.200",
                "settlement_rate": "0.380000",
                "settlement_rate_date": "2026-03-05",
                "settlement_rate_source": "Documented settlement quote",
                "settlement_rate_note": "First partial payment rate",
                "allocations": [{"invoice_id": invoice_id, "amount": "15.200", "foreign_amount": "40.00"}]
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(repeated["id"], first["id"]);
    assert_eq!(repeated["bhd_paid"], "15.200");
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/exchange-rates"),
        &admin,
        Some(
            &json!({
                "currency_code": "USD",
                "rate_date": "2026-03-01",
                "source_name": "Later quote",
                "bhd_per_unit": "0.400000",
                "source_note": "Stored after the invoice was issued",
                "coverage_note": "This quote must not change the posted invoice"
            })
            .to_string(),
        ),
    )
    .await;
    let locked = ok(
        &app,
        "GET",
        &format!("/companies/{company}/invoices/{invoice_id}"),
        &admin,
        None,
    )
    .await;
    assert_eq!(locked["total"], "41.360");
    assert_eq!(locked["tax_total"], "3.760");
    assert_eq!(locked["currency"]["accounting_rate"], "0.376000");
    assert_eq!(locked["currency"]["rate_origin"], "manual");
    let suggestion = ok(
        &app,
        "GET",
        &format!("/companies/{company}/exchange-rates?code=USD&date=2026-03-01"),
        &admin,
        None,
    )
    .await;
    assert_eq!(suggestion["origin"], "saved_quote");
    assert_eq!(suggestion["rate"], "0.400000");
    assert!(suggestion["automatic_source"].is_null());
    assert!(
        suggestion["distinction"]
            .as_str()
            .unwrap()
            .contains("manual entry")
    );
    let missing = ok(
        &app,
        "GET",
        &format!("/companies/{company}/exchange-rates?code=USD&date=2026-01-15"),
        &admin,
        None,
    )
    .await;
    assert_eq!(missing["origin"], "unavailable");
    assert!(missing["rate"].is_null());
    assert!(missing["automatic_source"].is_null());
    let pdf = call(
        &app,
        "GET",
        &format!("/companies/{company}/invoices/{invoice_id}/pdf"),
        Some(&admin),
        None,
    )
    .await;
    assert_eq!(pdf.0, StatusCode::OK);
    assert!(pdf.1.contains("1 USD = 0.376000 BHD"), "{}", pdf.1);
    assert!(pdf.1.contains("110.00"));
    assert!(pdf.1.contains("41.360"));
    expect_balance(
        &app,
        &admin,
        company,
        "2026-03-31",
        "1000",
        "41.100",
        "0.000",
    )
    .await;
    expect_balance(
        &app,
        &admin,
        company,
        "2026-03-31",
        "2100",
        "0.000",
        "3.760",
    )
    .await;
    expect_balance(
        &app,
        &admin,
        company,
        "2026-03-31",
        "4000",
        "0.000",
        "37.600",
    )
    .await;
    expect_balance(
        &app,
        &admin,
        company,
        "2026-03-31",
        "4900",
        "0.000",
        "0.160",
    )
    .await;
    expect_balance(
        &app,
        &admin,
        company,
        "2026-03-31",
        "6900",
        "0.420",
        "0.000",
    )
    .await;
    expect_absent(&app, &admin, company, "2026-03-31", "1200").await;
    let first_id = Uuid::parse_str(first["id"].as_str().unwrap()).unwrap();
    let first_links: (Uuid, Option<Uuid>) =
        sqlx::query_as("SELECT journal_id, fx_journal_id FROM customer_receipts WHERE id = $1")
            .bind(first_id)
            .fetch_one(&migrator)
            .await
            .unwrap();
    let fx_journal = first_links.1.expect("first receipt exchange journal");
    let cash_view = ok(
        &app,
        "GET",
        &format!("/companies/{company}/journals/{}", first_links.0),
        &admin,
        None,
    )
    .await;
    assert_eq!(cash_view["settlement_document_kind"], "customer_receipt");
    assert_eq!(cash_view["settlement_document_id"], first["id"]);
    let fx_view = ok(
        &app,
        "GET",
        &format!("/companies/{company}/journals/{fx_journal}"),
        &admin,
        None,
    )
    .await;
    assert_eq!(fx_view["settlement_document_kind"], "customer_receipt");
    assert_eq!(fx_view["settlement_document_id"], first["id"]);
    let journals_before_blocked = posted_count(&migrator, company).await;
    let blocked_cash = call(
        &app,
        "POST",
        &format!("/companies/{company}/journals/{}/reverse", first_links.0),
        Some(&admin),
        Some(
            &json!({
                "idempotency_key": "usd-block-cash-26",
                "accounting_date": "2026-03-21",
                "reason": "Generic reverse of the receipt cash journal"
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
        &format!("/companies/{company}/journals/{fx_journal}/reverse"),
        Some(&admin),
        Some(
            &json!({
                "idempotency_key": "usd-block-fx-26",
                "accounting_date": "2026-03-21",
                "reason": "Generic reverse of the receipt exchange journal"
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
        posted_count(&migrator, company).await,
        journals_before_blocked
    );
    expect_balance(
        &app,
        &admin,
        company,
        "2026-03-31",
        "1000",
        "41.100",
        "0.000",
    )
    .await;
    expect_balance(
        &app,
        &admin,
        company,
        "2026-03-31",
        "4900",
        "0.000",
        "0.160",
    )
    .await;
    expect_balance(
        &app,
        &admin,
        company,
        "2026-03-31",
        "6900",
        "0.420",
        "0.000",
    )
    .await;
    expect_absent(&app, &admin, company, "2026-03-31", "1200").await;
    let report = trial(&app, &admin, company, "2026-03-31").await;
    assert_eq!(report["debit_total"], report["credit_total"]);
    assert_eq!(report["debit_total"], "41.520");
    let book = ok(
        &app,
        "GET",
        &format!("/companies/{company}/reports/day-book?from=2026-03-01&to=2026-03-31"),
        &admin,
        None,
    )
    .await;
    assert_eq!(book["debit_total"], book["credit_total"]);
    assert_eq!(book["debit_total"], "83.300");
    let journals_before_reverse = posted_count(&migrator, company).await;
    let reversed = ok(
        &app,
        "POST",
        &format!(
            "/companies/{company}/receipts/{}/reverse",
            first["id"].as_str().unwrap()
        ),
        &admin,
        Some(
            &json!({
                "idempotency_key": "usd-reverse-one-26",
                "reversal_date": "2026-03-21",
                "reason": "Reverse only the first foreign receipt"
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
            "/companies/{company}/receipts/{}/reverse",
            first["id"].as_str().unwrap()
        ),
        &admin,
        Some(
            &json!({
                "idempotency_key": "usd-reverse-one-26",
                "reversal_date": "2026-03-21",
                "reason": "Reverse only the first foreign receipt"
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(reversed_again["id"], reversed["id"]);
    assert_eq!(
        posted_count(&migrator, company).await,
        journals_before_reverse + 2
    );
    let reopened = ok(
        &app,
        "GET",
        &format!("/companies/{company}/invoices/{invoice_id}"),
        &admin,
        None,
    )
    .await;
    assert_eq!(reopened["outstanding"], "15.040");
    assert_eq!(reopened["currency"]["foreign_outstanding"], "40.00");
    let second_id = Uuid::parse_str(second["id"].as_str().unwrap()).unwrap();
    let second_fx: (String, Option<Uuid>) =
        sqlx::query_as("SELECT state, fx_journal_id FROM customer_receipts WHERE id = $1")
            .bind(second_id)
            .fetch_one(&migrator)
            .await
            .unwrap();
    assert_eq!(second_fx.0, "posted");
    let second_fx_reversals: i64 = sqlx::query_scalar(
        "SELECT COUNT(*)::bigint FROM journals WHERE reversal_of_journal_id = $1 AND state = 'posted'",
    )
    .bind(second_fx.1)
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert_eq!(second_fx_reversals, 0);
    let one_sided_after_owned: i64 =
        sqlx::query_scalar("SELECT COUNT(*)::bigint FROM settlement_one_sided_reversals($1)")
            .bind(company)
            .fetch_one(&migrator)
            .await
            .unwrap();
    assert_eq!(one_sided_after_owned, 0);
    let first_net: (String, String) = sqlx::query_as(
        "SELECT COALESCE(SUM(l.debit), 0)::text, COALESCE(SUM(l.credit), 0)::text
         FROM journal_lines l
         JOIN journals j ON j.id = l.journal_id
         WHERE j.state = 'posted' AND (
            j.id = (SELECT journal_id FROM customer_receipts WHERE id = $1)
            OR j.id = (SELECT reversal_journal_id FROM customer_receipts WHERE id = $1)
            OR j.id = (SELECT fx_journal_id FROM customer_receipts WHERE id = $1)
            OR j.reversal_of_journal_id = (SELECT fx_journal_id FROM customer_receipts WHERE id = $1)
         )",
    )
    .bind(Uuid::parse_str(first["id"].as_str().unwrap()).unwrap())
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert_eq!(first_net.0, first_net.1);
    expect_balance(
        &app,
        &admin,
        company,
        "2026-03-31",
        "1000",
        "25.900",
        "0.000",
    )
    .await;
    expect_balance(
        &app,
        &admin,
        company,
        "2026-03-31",
        "1200",
        "15.040",
        "0.000",
    )
    .await;
    expect_balance(
        &app,
        &admin,
        company,
        "2026-03-31",
        "2100",
        "0.000",
        "3.760",
    )
    .await;
    expect_balance(
        &app,
        &admin,
        company,
        "2026-03-31",
        "4000",
        "0.000",
        "37.600",
    )
    .await;
    expect_balance(
        &app,
        &admin,
        company,
        "2026-03-31",
        "6900",
        "0.420",
        "0.000",
    )
    .await;
    expect_absent(&app, &admin, company, "2026-03-31", "4900").await;
    let after = trial(&app, &admin, company, "2026-03-31").await;
    assert_eq!(after["debit_total"], after["credit_total"]);
    assert_eq!(after["debit_total"], "41.360");
    let yen = ok(
        &app,
        "POST",
        &format!("/companies/{company}/invoices"),
        &admin,
        Some(
            &json!({
                "organization_id": customer_id,
                "vertical_id": events,
                "document_date": "2026-03-02",
                "secondary_date": "2026-03-31",
                "description": "Yen supply",
                "currency_code": "JPY",
                "accounting_rate": "0.002500",
                "rate_date": "2026-03-02",
                "rate_source": "Documented yen quote",
                "rate_note": "Zero-decimal currency kept as a whole number",
                "lines": [{
                    "description": "Yen work",
                    "quantity": "1.0000",
                    "unit_price": "1500",
                    "discount_kind": "percent",
                    "discount_value": "0",
                    "tax_code_id": notax["id"],
                    "revenue_account_id": revenue
                }]
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(yen["currency"]["foreign_total"], "1500");
    assert_eq!(yen["total"], "3.750");
    let manual = ok(
        &app,
        "POST",
        &format!("/companies/{company}/journals"),
        &admin,
        Some(
            &json!({
                "accounting_date": "2026-03-25",
                "description": "Manual accrual with no document",
                "lines": [
                    {"account_id": cash, "description": "Cash", "debit": "1.000", "credit": "0.000"},
                    {"account_id": equity, "description": "Equity", "debit": "0.000", "credit": "1.000"}
                ]
            })
            .to_string(),
        ),
    )
    .await;
    let manual_posted = ok(
        &app,
        "POST",
        &format!(
            "/companies/{company}/journals/{}/post",
            manual["id"].as_str().unwrap()
        ),
        &admin,
        Some(
            &json!({
                "version": manual["version"],
                "idempotency_key": "acc01-manual-post"
            })
            .to_string(),
        ),
    )
    .await;
    assert!(manual_posted["settlement_document_kind"].is_null());
    let manual_reversed = ok(
        &app,
        "POST",
        &format!(
            "/companies/{company}/journals/{}/reverse",
            manual_posted["id"].as_str().unwrap()
        ),
        &admin,
        Some(
            &json!({
                "idempotency_key": "acc01-manual-rev",
                "accounting_date": "2026-03-25",
                "reason": "Manual journal remains reversible"
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(
        manual_reversed["reversal_of_journal_id"],
        manual_posted["id"]
    );
    let actor: Uuid =
        sqlx::query_scalar("SELECT id FROM users WHERE username = 'sales.user.admin'")
            .fetch_one(&migrator)
            .await
            .unwrap();
    let mut privileged = migrator.begin().await.unwrap();
    sqlx::query("SELECT set_config('zoom.allow_settlement_reversal', '1', true)")
        .execute(&mut *privileged)
        .await
        .unwrap();
    sqlx::query_scalar::<_, Uuid>(
        "SELECT journal_id FROM reverse_journal($1, $2, $3, 'acc01hist01', '2026-03-22', 'Historical one-sided exchange reversal')",
    )
    .bind(company)
    .bind(second_fx.1.expect("second receipt exchange journal"))
    .bind(actor)
    .fetch_one(&mut *privileged)
    .await
    .unwrap();
    privileged.commit().await.unwrap();
    let listed: (String, bool, bool) = sqlx::query_as(
        "SELECT document_state, cash_reversed, fx_reversed
         FROM settlement_one_sided_reversals($1)
         WHERE document_id = $2",
    )
    .bind(company)
    .bind(second_id)
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert_eq!(listed.0, "posted");
    assert!(!listed.1);
    assert!(listed.2);
    let second_cash_reversals: i64 = sqlx::query_scalar(
        "SELECT COUNT(*)::bigint FROM journals
         WHERE reversal_of_journal_id = (SELECT journal_id FROM customer_receipts WHERE id = $1)
           AND state = 'posted'",
    )
    .bind(second_id)
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert_eq!(second_cash_reversals, 0);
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
        "DELETE FROM receipt_allocations
         WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Sales %')",
    )
    .execute(pool)
    .await
    .unwrap();
    sqlx::query(
        "DELETE FROM customer_receipts
         WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Sales %')",
    )
    .execute(pool)
    .await
    .unwrap();
    sqlx::query(
        "UPDATE sales_quotations SET converted_invoice_id = NULL
         WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Sales %')",
    )
    .execute(pool)
    .await
    .unwrap();
    sqlx::query(
        "DELETE FROM sales_invoices
         WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Sales %')",
    )
    .execute(pool)
    .await
    .unwrap();
    sqlx::query(
        "DELETE FROM sales_quotations
         WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Sales %')",
    )
    .execute(pool)
    .await
    .unwrap();
    sqlx::query(
        "DELETE FROM journals
         WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Sales %')",
    )
    .execute(pool)
    .await
    .unwrap();
    sqlx::query("DELETE FROM companies WHERE name LIKE 'Test Sales %'")
        .execute(pool)
        .await
        .unwrap();
    sqlx::query("DELETE FROM users WHERE username LIKE 'sales.user.%'")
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
