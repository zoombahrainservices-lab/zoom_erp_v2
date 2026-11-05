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
    Config, PgProbe, VerticalGrant, api_router, create_company, create_user, grant_membership,
    lazy_pool, revoke_membership,
};

const PASSWORD: &str = "Test-Recovery-Admin-1";

static GATE: Semaphore = Semaphore::const_new(1);

#[tokio::test]
#[ignore]
async fn lost_purchase_and_correction_responses_recover_without_duplicates() {
    let _permit = GATE.acquire().await.unwrap();
    let runtime = test_config();
    let migrator = migrator_pool();
    reset(&migrator).await;
    create_user(&migrator, "recovery.user.admin", PASSWORD, false)
        .await
        .unwrap();
    create_user(&migrator, "recovery.user.other", PASSWORD, false)
        .await
        .unwrap();
    create_user(&migrator, "recovery.user.limited", PASSWORD, false)
        .await
        .unwrap();
    create_user(&migrator, "recovery.user.member", PASSWORD, false)
        .await
        .unwrap();
    create_user(&migrator, "recovery.user.session", PASSWORD, false)
        .await
        .unwrap();
    create_company(&migrator, "Test Recovery Primary")
        .await
        .unwrap();
    create_company(&migrator, "Test Recovery Other")
        .await
        .unwrap();
    for user in [
        "recovery.user.admin",
        "recovery.user.member",
        "recovery.user.session",
    ] {
        grant_membership(
            &migrator,
            user,
            "Test Recovery Primary",
            "company_administrator",
            &VerticalGrant::All,
        )
        .await
        .unwrap();
    }
    grant_membership(
        &migrator,
        "recovery.user.other",
        "Test Recovery Other",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();

    let app = app(runtime);
    let admin = token(&app, "recovery.user.admin", PASSWORD).await;
    let company = company_id(&migrator, "Test Recovery Primary").await;
    let today: String = sqlx::query_scalar("SELECT CURRENT_DATE::text")
        .fetch_one(&migrator)
        .await
        .unwrap();
    prepare_company(&app, &admin, company).await;
    let vertical: Uuid = sqlx::query_scalar(
        "INSERT INTO business_verticals (company_id, code, name)
         VALUES ($1, 'EVN', 'Zoom Events')
         RETURNING id",
    )
    .bind(company)
    .fetch_one(&migrator)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO business_verticals (company_id, code, name)
         VALUES ($1, 'OTH', 'Other vertical')",
    )
    .bind(company)
    .execute(&migrator)
    .await
    .unwrap();
    grant_membership(
        &migrator,
        "recovery.user.limited",
        "Test Recovery Primary",
        "company_administrator",
        &VerticalGrant::Selected(vec!["OTH".to_owned()]),
    )
    .await
    .unwrap();
    for kind in ["JNL", "BIL", "EXP", "PAY", "SCN", "SRF", "POP"] {
        sqlx::query(
            "SELECT initialize_reference_series($1, NULL, $2, false, $3, 1, 'Test recovery series')",
        )
        .bind(company)
        .bind(vertical)
        .bind(kind)
        .execute(&migrator)
        .await
        .unwrap();
    }

    let cash = account(&app, &admin, company, "1000", "Cash", "asset", "asset").await;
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
        "Operating expense",
        "expense",
        "operating_expense",
    )
    .await;
    map_control(&app, &admin, company, "default_cash", &cash).await;
    map_control(&app, &admin, company, "accounts_payable", &payable).await;
    map_control(&app, &admin, company, "employee_reimbursements", &employee).await;
    map_control(&app, &admin, company, "opening_balance_equity", &equity).await;
    let tax = ok(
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
    let tax_id = tax["id"].as_str().unwrap();
    let supplier = party(&app, &admin, company, "Harbour Supplies", true).await;
    let vertical_id = vertical.to_string();

    let create_key = "createbillrecovery01";
    let create_body = bill(
        &supplier,
        &vertical_id,
        &today,
        "SUP-100",
        tax_id,
        &cost,
        "100.000",
        Some(create_key),
    );
    discard(
        &app,
        "POST",
        &format!("/companies/{company}/bills"),
        &admin,
        &create_body,
    )
    .await;
    assert_eq!(count(&migrator, "supplier_bills", company).await, 1);
    let recovered = recover(&app, &admin, company, "create_bill", create_key).await;
    assert_eq!(recovered["recorded"], true);
    let bill_id = recovered["document_id"].as_str().unwrap().to_owned();
    let version = recovered["version"].as_i64().unwrap();
    let replay = ok(
        &app,
        "POST",
        &format!("/companies/{company}/bills"),
        &admin,
        Some(&create_body),
    )
    .await;
    assert_eq!(replay["id"].as_str(), Some(bill_id.as_str()));
    assert_eq!(count(&migrator, "supplier_bills", company).await, 1);

    let conflict_body = bill(
        &supplier,
        &vertical_id,
        &today,
        "SUP-100",
        tax_id,
        &cost,
        "101.000",
        Some(create_key),
    );
    let conflict = call(
        &app,
        "POST",
        &format!("/companies/{company}/bills"),
        Some(&admin),
        Some(&conflict_body),
    )
    .await;
    assert_eq!(conflict.0, StatusCode::CONFLICT, "{}", conflict.1);
    assert_eq!(count(&migrator, "supplier_bills", company).await, 1);

    let post_key = "postbillrecovery0001";
    let balances = ledger_totals(&migrator, company).await;
    discard(
        &app,
        "POST",
        &format!("/companies/{company}/bills/{bill_id}/post"),
        &admin,
        &json!({"version": version, "idempotency_key": post_key}).to_string(),
    )
    .await;
    let posted = recover(&app, &admin, company, "post_bill", post_key).await;
    assert_eq!(posted["recorded"], true);
    assert_eq!(posted["document_id"].as_str(), Some(bill_id.as_str()));
    assert_eq!(posted["state"], "posted");
    let reference = posted["document_number"].as_str().unwrap().to_owned();
    assert!(!reference.is_empty());
    assert_eq!(count(&migrator, "journals", company).await, balances.0 + 1);
    let after_post = ledger_totals(&migrator, company).await;
    let replayed = ok(
        &app,
        "POST",
        &format!("/companies/{company}/bills/{bill_id}/post"),
        &admin,
        Some(&json!({"version": version, "idempotency_key": post_key}).to_string()),
    )
    .await;
    assert_eq!(
        replayed["document_number"].as_str(),
        Some(reference.as_str())
    );
    assert_eq!(count(&migrator, "journals", company).await, after_post.0);
    assert_eq!(ledger_totals(&migrator, company).await, after_post);
    let audits: i64 = sqlx::query_scalar(
        "SELECT count(*)::bigint FROM security_audit_events
         WHERE company_id = $1 AND event_type = 'supplier_bill_posted'",
    )
    .bind(company)
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert_eq!(audits, 1);

    let concurrent_body = bill(
        &supplier,
        &vertical_id,
        &today,
        "SUP-CONCURRENT",
        tax_id,
        &cost,
        "20.000",
        Some("concurrentbillkey01"),
    );
    let concurrent_uri = format!("/companies/{company}/bills");
    let (first, second) = tokio::join!(
        ok(
            &app,
            "POST",
            &concurrent_uri,
            &admin,
            Some(&concurrent_body)
        ),
        ok(
            &app,
            "POST",
            &concurrent_uri,
            &admin,
            Some(&concurrent_body)
        ),
    );
    assert_eq!(first["id"], second["id"]);
    let concurrent: i64 = sqlx::query_scalar(
        "SELECT count(*)::bigint FROM supplier_bills
         WHERE company_id = $1 AND supplier_document_number = 'SUP-CONCURRENT'",
    )
    .bind(company)
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert_eq!(concurrent, 1);

    let expense_key = "createexpensekey0001";
    let expense_body = expense(
        None,
        &vertical_id,
        "paid",
        &today,
        Some(&cash),
        tax_id,
        &cost,
        "15.000",
        Some(expense_key),
    );
    discard(
        &app,
        "POST",
        &format!("/companies/{company}/expenses"),
        &admin,
        &expense_body,
    )
    .await;
    let expense_row = recover(&app, &admin, company, "create_expense", expense_key).await;
    let expense_id = expense_row["document_id"].as_str().unwrap().to_owned();
    let expense_version = expense_row["version"].as_i64().unwrap();
    assert_eq!(count(&migrator, "direct_expenses", company).await, 1);
    let expense_post_key = "postexpensekey00001";
    discard(
        &app,
        "POST",
        &format!("/companies/{company}/expenses/{expense_id}/post"),
        &admin,
        &json!({"version": expense_version, "idempotency_key": expense_post_key}).to_string(),
    )
    .await;
    let expense_posted = ok(
        &app,
        "POST",
        &format!("/companies/{company}/expenses/{expense_id}/post"),
        &admin,
        Some(&json!({"version": expense_version, "idempotency_key": expense_post_key}).to_string()),
    )
    .await;
    assert_eq!(expense_posted["id"].as_str(), Some(expense_id.as_str()));
    assert_eq!(count(&migrator, "direct_expenses", company).await, 1);
    let expense_journals: i64 = sqlx::query_scalar(
        "SELECT count(*)::bigint FROM journals
         WHERE company_id = $1 AND id IN (SELECT journal_id FROM direct_expenses WHERE company_id = $1)",
    )
    .bind(company)
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert_eq!(expense_journals, 1);

    let employee_body = expense(
        Some(&supplier),
        &vertical_id,
        "employee",
        &today,
        None,
        tax_id,
        &cost,
        "8.000",
        Some("employeeexpensekey01"),
    );
    let employee_draft = ok(
        &app,
        "POST",
        &format!("/companies/{company}/expenses"),
        &admin,
        Some(&employee_body),
    )
    .await;
    ok(
        &app,
        "POST",
        &format!(
            "/companies/{company}/expenses/{}/post",
            employee_draft["id"].as_str().unwrap()
        ),
        &admin,
        Some(&json!({"version": employee_draft["version"], "idempotency_key": "employeeexpensepost1"}).to_string()),
    )
    .await;
    assert_eq!(count(&migrator, "direct_expenses", company).await, 2);

    let payment_key = "supplierpaymentkey01";
    let payment_body = json!({
        "organization_id": supplier,
        "vertical_id": vertical_id,
        "payment_date": today,
        "cash_account_id": cash,
        "amount": "100.000",
        "reference": "PAY-100",
        "description": "Supplier payment",
        "liability_role": "accounts_payable",
        "idempotency_key": payment_key,
        "allocations": [{"target_id": bill_id, "amount": "100.000"}]
    })
    .to_string();
    discard(
        &app,
        "POST",
        &format!("/companies/{company}/supplier-payments"),
        &admin,
        &payment_body,
    )
    .await;
    let payment = recover(&app, &admin, company, "post_payment", payment_key).await;
    assert_eq!(payment["recorded"], true);
    let payment_number = payment["document_number"].as_str().unwrap().to_owned();
    let payment_replay = ok(
        &app,
        "POST",
        &format!("/companies/{company}/supplier-payments"),
        &admin,
        Some(&payment_body),
    )
    .await;
    assert_eq!(
        payment_replay["document_number"].as_str(),
        Some(payment_number.as_str())
    );
    assert_eq!(count(&migrator, "supplier_payments", company).await, 1);
    assert_eq!(
        count(&migrator, "supplier_payment_allocations", company).await,
        1
    );

    let credit_key = "suppliercreditkey001";
    let credit_body = json!({
        "idempotency_key": credit_key,
        "source_id": bill_id,
        "kind": "credit",
        "correction_date": today,
        "reference": "CR-25",
        "description": "Partial supplier credit",
        "lines": [{
            "line_number": 1,
            "basis": "amount",
            "quantity": null,
            "net_amount": "25.000"
        }]
    })
    .to_string();
    discard(
        &app,
        "POST",
        &format!("/companies/{company}/supplier-corrections"),
        &admin,
        &credit_body,
    )
    .await;
    let credit = recover(
        &app,
        &admin,
        company,
        "post_supplier_correction",
        credit_key,
    )
    .await;
    assert_eq!(credit["recorded"], true);
    let credit_id = credit["document_id"].as_str().unwrap().to_owned();
    let credit_number = credit["document_number"].as_str().unwrap().to_owned();
    let credit_replay = ok(
        &app,
        "POST",
        &format!("/companies/{company}/supplier-corrections"),
        &admin,
        Some(&credit_body),
    )
    .await;
    assert_eq!(
        credit_replay["document_number"].as_str(),
        Some(credit_number.as_str())
    );
    assert_eq!(count(&migrator, "supplier_corrections", company).await, 1);
    assert_eq!(
        count(&migrator, "supplier_credit_allocations", company).await,
        0
    );
    let credit_journals: i64 = sqlx::query_scalar(
        "SELECT count(*)::bigint FROM journals
         WHERE company_id = $1 AND id IN (SELECT journal_id FROM supplier_corrections WHERE company_id = $1)",
    )
    .bind(company)
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert_eq!(credit_journals, 1);

    let refund_key = "supplierrefundkey001";
    let refund_body = json!({
        "idempotency_key": refund_key,
        "organization_id": supplier,
        "refund_date": today,
        "cash_account_id": cash,
        "reference": "RF-25",
        "description": "Refund of the supplier credit",
        "applications": [{
            "correction_id": credit_id,
            "advance_id": null,
            "amount": "25.000"
        }]
    })
    .to_string();
    discard(
        &app,
        "POST",
        &format!("/companies/{company}/supplier-refunds"),
        &admin,
        &refund_body,
    )
    .await;
    let refund = recover(&app, &admin, company, "post_supplier_refund", refund_key).await;
    assert_eq!(refund["recorded"], true);
    let refund_number = refund["document_number"].as_str().unwrap().to_owned();
    let refund_replay = ok(
        &app,
        "POST",
        &format!("/companies/{company}/supplier-refunds"),
        &admin,
        Some(&refund_body),
    )
    .await;
    assert_eq!(
        refund_replay["document_number"].as_str(),
        Some(refund_number.as_str())
    );
    assert_eq!(count(&migrator, "supplier_refunds", company).await, 1);
    assert_eq!(
        count(&migrator, "supplier_refund_applications", company).await,
        1
    );

    let opening_key = "partyopeningkey0001";
    let opening_body = json!({
        "organization_id": supplier,
        "vertical_id": vertical_id,
        "kind": "payable",
        "document_date": today,
        "due_date": today,
        "amount": "10.000",
        "reference": "OPEN-10",
        "description": "Opening balance",
        "idempotency_key": opening_key
    })
    .to_string();
    discard(
        &app,
        "POST",
        &format!("/companies/{company}/party-openings"),
        &admin,
        &opening_body,
    )
    .await;
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/party-openings"),
        &admin,
        Some(&opening_body),
    )
    .await;
    assert_eq!(count(&migrator, "party_openings", company).await, 1);
    let opening = recover(&app, &admin, company, "post_party_opening", opening_key).await;
    assert_eq!(opening["recorded"], true);
    assert!(!opening["document_number"].as_str().unwrap().is_empty());

    let settled = ledger_totals(&migrator, company).await;
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/bills/{bill_id}/post"),
        &admin,
        Some(&json!({"version": version, "idempotency_key": post_key}).to_string()),
    )
    .await;
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/supplier-payments"),
        &admin,
        Some(&payment_body),
    )
    .await;
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/supplier-corrections"),
        &admin,
        Some(&credit_body),
    )
    .await;
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/supplier-refunds"),
        &admin,
        Some(&refund_body),
    )
    .await;
    assert_eq!(ledger_totals(&migrator, company).await, settled);
    assert_eq!(count(&migrator, "supplier_bills", company).await, 2);
    assert_eq!(count(&migrator, "supplier_payments", company).await, 1);
    assert_eq!(count(&migrator, "supplier_corrections", company).await, 1);
    assert_eq!(count(&migrator, "supplier_refunds", company).await, 1);

    let other = token(&app, "recovery.user.other", PASSWORD).await;
    let other_company = company_id(&migrator, "Test Recovery Other").await;
    let crossed = call(
        &app,
        "GET",
        &format!("/companies/{company}/operations/post_bill/{post_key}"),
        Some(&other),
        None,
    )
    .await;
    assert_ne!(crossed.0, StatusCode::OK);
    let absent = call(
        &app,
        "GET",
        &format!("/companies/{other_company}/operations/post_bill/{post_key}"),
        Some(&other),
        None,
    )
    .await;
    assert_eq!(absent.0, StatusCode::OK, "{}", absent.1);
    assert_eq!(
        serde_json::from_str::<Value>(&absent.1).unwrap()["recorded"],
        false
    );

    let limited = token(&app, "recovery.user.limited", PASSWORD).await;
    let hidden = call(
        &app,
        "GET",
        &format!("/companies/{company}/operations/post_bill/{post_key}"),
        Some(&limited),
        None,
    )
    .await;
    assert_eq!(hidden.0, StatusCode::NOT_FOUND, "{}", hidden.1);

    let member = token(&app, "recovery.user.member", PASSWORD).await;
    let visible = recover(&app, &member, company, "post_bill", post_key).await;
    assert_eq!(
        visible["document_number"].as_str(),
        Some(reference.as_str())
    );
    revoke_membership(&migrator, "recovery.user.member", "Test Recovery Primary")
        .await
        .unwrap();
    let revoked = call(
        &app,
        "GET",
        &format!("/companies/{company}/operations/post_bill/{post_key}"),
        Some(&member),
        None,
    )
    .await;
    assert_ne!(revoked.0, StatusCode::OK);

    let session_user = token(&app, "recovery.user.session", PASSWORD).await;
    recover(&app, &session_user, company, "create_bill", create_key).await;
    sqlx::query(
        "UPDATE sessions SET revoked_at = now()
         WHERE user_id = (SELECT id FROM users WHERE username = 'recovery.user.session')",
    )
    .execute(&migrator)
    .await
    .unwrap();
    let expired = call(
        &app,
        "GET",
        &format!("/companies/{company}/operations/create_bill/{create_key}"),
        Some(&session_user),
        None,
    )
    .await;
    assert_eq!(expired.0, StatusCode::UNAUTHORIZED, "{}", expired.1);
}

async fn prepare_company(app: &axum::Router, token: &str, company: Uuid) {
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
        "PUT",
        &format!("/companies/{company}/accounting-profile"),
        token,
        Some(
            &json!({
                "legal_name": "Recovery Test W.L.L.",
                "address": "Manama",
                "tax_identifier": "220000098",
                "phone": "17000098",
                "email": "accounts@recovery.test"
            })
            .to_string(),
        ),
    )
    .await;
    ok(
        app,
        "POST",
        &format!("/companies/{company}/fiscal-periods"),
        token,
        Some(
            &json!({"name": "2026", "starts_on": "2026-01-01", "ends_on": "2026-12-31"})
                .to_string(),
        ),
    )
    .await;
}

#[allow(clippy::too_many_arguments)]
fn bill(
    supplier: &str,
    vertical: &str,
    date: &str,
    number: &str,
    tax: &str,
    account: &str,
    price: &str,
    key: Option<&str>,
) -> String {
    json!({
        "organization_id": supplier,
        "vertical_id": vertical,
        "bill_date": date,
        "supply_date": date,
        "due_date": date,
        "supplier_document_number": number,
        "description": number,
        "idempotency_key": key,
        "lines": [{
            "description": number,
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

#[allow(clippy::too_many_arguments)]
fn expense(
    supplier: Option<&str>,
    vertical: &str,
    settlement: &str,
    date: &str,
    cash: Option<&str>,
    tax: &str,
    account: &str,
    price: &str,
    key: Option<&str>,
) -> String {
    json!({
        "organization_id": supplier,
        "vertical_id": vertical,
        "settlement": settlement,
        "expense_date": date,
        "cash_account_id": cash,
        "description": settlement,
        "supplier_document_number": format!("{settlement}-{price}"),
        "idempotency_key": key,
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

async fn recover(app: &axum::Router, token: &str, company: Uuid, action: &str, key: &str) -> Value {
    ok(
        app,
        "GET",
        &format!("/companies/{company}/operations/{action}/{key}"),
        token,
        None,
    )
    .await
}

async fn discard(app: &axum::Router, method: &str, uri: &str, token: &str, body: &str) {
    let (status, response) = call(app, method, uri, Some(token), Some(body)).await;
    assert_eq!(status, StatusCode::OK, "{uri} {response}");
    drop(response);
}

async fn count(pool: &PgPool, table: &str, company: Uuid) -> i64 {
    let sql = match table {
        "supplier_bills" => "SELECT count(*)::bigint FROM supplier_bills WHERE company_id = $1",
        "direct_expenses" => "SELECT count(*)::bigint FROM direct_expenses WHERE company_id = $1",
        "supplier_payments" => {
            "SELECT count(*)::bigint FROM supplier_payments WHERE company_id = $1"
        }
        "supplier_payment_allocations" => {
            "SELECT count(*)::bigint FROM supplier_payment_allocations WHERE company_id = $1"
        }
        "supplier_corrections" => {
            "SELECT count(*)::bigint FROM supplier_corrections WHERE company_id = $1"
        }
        "supplier_credit_allocations" => {
            "SELECT count(*)::bigint FROM supplier_credit_allocations WHERE company_id = $1"
        }
        "supplier_refunds" => "SELECT count(*)::bigint FROM supplier_refunds WHERE company_id = $1",
        "supplier_refund_applications" => {
            "SELECT count(*)::bigint FROM supplier_refund_applications WHERE company_id = $1"
        }
        "party_openings" => "SELECT count(*)::bigint FROM party_openings WHERE company_id = $1",
        "journals" => "SELECT count(*)::bigint FROM journals WHERE company_id = $1",
        _ => panic!("unexpected table"),
    };
    sqlx::query_scalar(sql)
        .bind(company)
        .fetch_one(pool)
        .await
        .unwrap()
}

async fn ledger_totals(pool: &PgPool, company: Uuid) -> (i64, String, String) {
    let journals: i64 = sqlx::query_scalar(
        "SELECT count(*)::bigint FROM journals WHERE company_id = $1 AND state = 'posted'",
    )
    .bind(company)
    .fetch_one(pool)
    .await
    .unwrap();
    let (debit, credit): (String, String) = sqlx::query_as(
        "SELECT COALESCE(SUM(journal_lines.debit), 0)::text,
                COALESCE(SUM(journal_lines.credit), 0)::text
         FROM journal_lines
         INNER JOIN journals ON journals.id = journal_lines.journal_id
         WHERE journals.company_id = $1 AND journals.state = 'posted'",
    )
    .bind(company)
    .fetch_one(pool)
    .await
    .unwrap();
    (journals, debit, credit)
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
        "DELETE FROM supplier_refund_applications WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Recovery %')",
        "DELETE FROM supplier_refunds WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Recovery %')",
        "DELETE FROM supplier_credit_allocations WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Recovery %')",
        "DELETE FROM supplier_corrections WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Recovery %')",
        "DELETE FROM supplier_payment_allocations WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Recovery %')",
        "DELETE FROM supplier_payments WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Recovery %')",
        "DELETE FROM direct_expenses WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Recovery %')",
        "DELETE FROM party_openings WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Recovery %')",
        "DELETE FROM supplier_bills WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Recovery %')",
        "DELETE FROM correction_idempotency_keys WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Recovery %')",
        "DELETE FROM purchase_idempotency_keys WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Recovery %')",
        "DELETE FROM journals WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Recovery %')",
        "DELETE FROM companies WHERE name LIKE 'Test Recovery %'",
        "DELETE FROM users WHERE username LIKE 'recovery.user.%'",
    ] {
        sqlx::query(statement).execute(pool).await.unwrap();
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
