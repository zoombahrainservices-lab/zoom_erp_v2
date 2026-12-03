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
async fn job_profit_follows_posted_lines_and_shares_reconcile() {
    let _gate = GATE.acquire().await.unwrap();
    let migrator = migrator_pool();
    reset(&migrator).await;
    create_user(&migrator, "jobs.admin", "jobs-admin-pass", false)
        .await
        .unwrap();
    create_user(&migrator, "jobs.viewer", "jobs-viewer-pass", false)
        .await
        .unwrap();
    create_company(&migrator, "Test Jobs Trading")
        .await
        .unwrap();
    grant_membership(
        &migrator,
        "jobs.admin",
        "Test Jobs Trading",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    grant_membership(
        &migrator,
        "jobs.viewer",
        "Test Jobs Trading",
        "viewer",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    let app = app(test_config());
    let admin = sign_in(&app, "jobs.admin", "jobs-admin-pass").await;
    let viewer = sign_in(&app, "jobs.viewer", "jobs-viewer-pass").await;
    let company = company_id(&migrator, "Test Jobs Trading").await;
    let books = setup_books(&app, &admin, &migrator, company).await;
    let other_vertical: Uuid = sqlx::query_scalar(
        "INSERT INTO business_verticals (company_id, code, name)
         VALUES ($1, 'RLE', 'Zoom Real Estate') RETURNING id",
    )
    .bind(company)
    .fetch_one(&migrator)
    .await
    .unwrap();

    let refused = call(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        Some(&viewer),
        Some(&json!({"code": "NOPE-1", "name": "Viewer job"}).to_string()),
    )
    .await;
    assert_eq!(refused.0, StatusCode::FORBIDDEN, "{}", refused.1);

    let first = ok(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        &admin,
        Some(
            &json!({
                "code": "EVT-001",
                "name": "Gulf expo stand",
                "vertical_id": numbered_vertical(),
                "organization_id": books.customer,
                "stage": "in_progress",
                "budget_revenue": "500.000"
            })
            .to_string(),
        ),
    )
    .await;
    let first_id = first["job"]["id"].as_str().unwrap().to_owned();
    let second = ok(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        &admin,
        Some(&json!({"code": "CO-002", "name": "Company launch"}).to_string()),
    )
    .await;
    let second_id = second["job"]["id"].as_str().unwrap().to_owned();
    let elsewhere = ok(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        &admin,
        Some(
            &json!({"code": "RLE-003", "name": "Tower fit-out", "vertical_id": other_vertical})
                .to_string(),
        ),
    )
    .await;
    let elsewhere_id = elsewhere["job"]["id"].as_str().unwrap().to_owned();
    let duplicate = call(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        Some(&admin),
        Some(&json!({"code": "evt-001", "name": "Same code"}).to_string()),
    )
    .await;
    assert_eq!(duplicate.0, StatusCode::CONFLICT, "{}", duplicate.1);

    // One invoice with a standard-rated and a zero-rated line.
    let invoice = issue_lines(
        &app,
        &admin,
        company,
        &books,
        "2026-02-01",
        "two-line-invoice",
        &[("100.000", &books.standard), ("50.000", &books.zero)],
    )
    .await;
    let invoice_id = invoice["id"].as_str().unwrap().to_owned();
    assert_eq!(invoice["total"], "160.000");
    let source = ok(
        &app,
        "GET",
        &format!("/companies/{company}/job-sources/sales_invoice/{invoice_id}"),
        &admin,
        None,
    )
    .await;
    assert_eq!(source["document"]["eligible"], true);
    let lines = source["lines"].as_array().unwrap();
    let line_one = lines[0]["source_line_id"].as_str().unwrap().to_owned();
    let line_two = lines[1]["source_line_id"].as_str().unwrap().to_owned();
    assert_eq!(lines[0]["gross"], "110.000");
    assert_eq!(lines[1]["gross"], "50.000");

    allocate(
        &app,
        &admin,
        company,
        &first_id,
        "invoice_line",
        &line_one,
        "60",
    )
    .await;
    allocate(
        &app,
        &admin,
        company,
        &second_id,
        "invoice_line",
        &line_one,
        "40",
    )
    .await;
    let line_two_share = allocate(
        &app,
        &admin,
        company,
        &first_id,
        "invoice_line",
        &line_two,
        "40",
    )
    .await;
    let over = call(
        &app,
        "POST",
        &format!("/companies/{company}/jobs/{first_id}/allocations"),
        Some(&admin),
        Some(&allocation_body("invoice_line", &line_one, "1")),
    )
    .await;
    assert_eq!(over.0, StatusCode::UNPROCESSABLE_ENTITY, "{}", over.1);
    assert!(over.1.contains("allocation_over_line"), "{}", over.1);
    let repeated = call(
        &app,
        "POST",
        &format!("/companies/{company}/jobs/{first_id}/allocations"),
        Some(&admin),
        Some(&allocation_body("invoice_line", &line_two, "10")),
    )
    .await;
    assert_eq!(repeated.0, StatusCode::CONFLICT, "{}", repeated.1);
    assert!(repeated.1.contains("allocation_exists"), "{}", repeated.1);
    let mismatch = call(
        &app,
        "POST",
        &format!("/companies/{company}/jobs/{elsewhere_id}/allocations"),
        Some(&admin),
        Some(&allocation_body("invoice_line", &line_two, "10")),
    )
    .await;
    assert_eq!(
        mismatch.0,
        StatusCode::UNPROCESSABLE_ENTITY,
        "{}",
        mismatch.1
    );
    assert!(mismatch.1.contains("job_vertical"), "{}", mismatch.1);
    let viewer_write = call(
        &app,
        "POST",
        &format!("/companies/{company}/jobs/{second_id}/allocations"),
        Some(&viewer),
        Some(&allocation_body("invoice_line", &line_two, "10")),
    )
    .await;
    assert_eq!(viewer_write.0, StatusCode::FORBIDDEN, "{}", viewer_write.1);

    // Changing a share keeps the old row as history; releasing removes it.
    let changed = ok(
        &app,
        "POST",
        &format!("/companies/{company}/job-allocations/{line_two_share}/replace"),
        &admin,
        Some(&json!({"percent": "50"}).to_string()),
    )
    .await;
    assert_ne!(changed["allocation_id"].as_str().unwrap(), line_two_share);
    let temporary = allocate(
        &app,
        &admin,
        company,
        &second_id,
        "invoice_line",
        &line_two,
        "10",
    )
    .await;
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/job-allocations/{temporary}/release"),
        &admin,
        Some("{}"),
    )
    .await;
    let released_again = call(
        &app,
        "POST",
        &format!("/companies/{company}/job-allocations/{temporary}/release"),
        Some(&admin),
        Some("{}"),
    )
    .await;
    assert_eq!(
        released_again.0,
        StatusCode::NOT_FOUND,
        "{}",
        released_again.1
    );
    let history: i64 =
        sqlx::query_scalar("SELECT COUNT(*) FROM job_allocations WHERE source_line_id = $1::uuid")
            .bind(&line_two)
            .fetch_one(&migrator)
            .await
            .unwrap();
    assert_eq!(history, 3);

    // A credit on line one follows that line's shares with a negative sign.
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/customer-corrections"),
        &admin,
        Some(
            &json!({
                "idempotency_key": "jobs-credit-line-one",
                "source_id": invoice_id,
                "kind": "credit",
                "correction_date": "2026-02-10",
                "reference": "jobs-credit",
                "description": "Returned stand panels",
                "lines": [{"line_number": 1, "basis": "quantity", "quantity": "1", "net_amount": null}]
            })
            .to_string(),
        ),
    )
    .await;
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/receipts"),
        &admin,
        Some(
            &json!({
                "idempotency_key": "jobs-receipt-twenty",
                "organization_id": books.customer,
                "vertical_id": numbered_vertical(),
                "receipt_date": "2026-02-15",
                "cash_account_id": books.cash,
                "amount": "20.000",
                "reference": "jobs-receipt",
                "description": "Part payment",
                "allocations": [{"invoice_id": invoice_id, "amount": "20.000"}]
            })
            .to_string(),
        ),
    )
    .await;

    // A draft bill takes the job on its header; after posting the header is fixed.
    let bill = ok(
        &app,
        "POST",
        &format!("/companies/{company}/bills"),
        &admin,
        Some(&bill_body(
            &books.supplier,
            "2026-02-03",
            &books.standard,
            &books.expense,
            false,
            "100.000",
        )),
    )
    .await;
    let bill_id = bill["id"].as_str().unwrap().to_owned();
    ok(
        &app,
        "PUT",
        &format!("/companies/{company}/job-links/supplier_bill/{bill_id}"),
        &admin,
        Some(&json!({"job_id": first_id}).to_string()),
    )
    .await;
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/bills/{bill_id}/post"),
        &admin,
        Some(&json!({"version": bill["version"], "idempotency_key": "jobs-post-bill"}).to_string()),
    )
    .await;
    let locked = call(
        &app,
        "PUT",
        &format!("/companies/{company}/job-links/supplier_bill/{bill_id}"),
        Some(&admin),
        Some(&json!({"job_id": second_id}).to_string()),
    )
    .await;
    assert_eq!(locked.0, StatusCode::CONFLICT, "{}", locked.1);
    assert!(locked.1.contains("job_locked"), "{}", locked.1);
    let direct = sqlx::query("UPDATE supplier_bills SET job_id = NULL WHERE id = $1::uuid")
        .bind(&bill_id)
        .execute(&runtime_pool())
        .await;
    assert!(
        direct.is_err(),
        "the database refuses to move a posted bill's job"
    );

    // A posted manual journal on an income account can be allocated; the
    // invoice's own journal cannot.
    let journal = ok(
        &app,
        "POST",
        &format!("/companies/{company}/journals"),
        &admin,
        Some(
            &json!({
                "accounting_date": "2026-02-20",
                "description": "Sponsorship income",
                "reference": "JOB-MAN",
                "lines": [
                    {"account_id": books.cash, "description": "Cash", "debit": "30.000", "credit": "0.000"},
                    {"account_id": books.revenue, "description": "Sponsor", "debit": "0.000", "credit": "30.000"}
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
        &format!("/companies/{company}/journals/{journal_id}/post"),
        &admin,
        Some(
            &json!({"version": journal["version"], "idempotency_key": "jobs-manual-post"})
                .to_string(),
        ),
    )
    .await;
    let journal_source = ok(
        &app,
        "GET",
        &format!("/companies/{company}/job-sources/journal/{journal_id}"),
        &admin,
        None,
    )
    .await;
    let journal_lines = journal_source["lines"].as_array().unwrap();
    assert_eq!(journal_lines.len(), 1, "only the income line is offered");
    assert_eq!(journal_lines[0]["amount"], "30.000");
    let journal_line = journal_lines[0]["source_line_id"]
        .as_str()
        .unwrap()
        .to_owned();
    allocate(
        &app,
        &admin,
        company,
        &second_id,
        "journal_line",
        &journal_line,
        "100",
    )
    .await;
    let generated: Uuid = sqlx::query_scalar(
        "SELECT l.id FROM journal_lines l JOIN sales_invoices i ON i.journal_id = l.journal_id
         WHERE i.id = $1::uuid ORDER BY l.line_number LIMIT 1",
    )
    .bind(&invoice_id)
    .fetch_one(&migrator)
    .await
    .unwrap();
    let generated = call(
        &app,
        "POST",
        &format!("/companies/{company}/jobs/{second_id}/allocations"),
        Some(&admin),
        Some(&allocation_body(
            "journal_line",
            &generated.to_string(),
            "100",
        )),
    )
    .await;
    assert_eq!(generated.0, StatusCode::CONFLICT, "{}", generated.1);
    assert!(
        generated.1.contains("source_not_eligible"),
        "{}",
        generated.1
    );

    // Revenue: line one 60% (60) + line two 50% (25) - credit on line one 60% (60).
    let first_detail = job(&app, &admin, company, &first_id, "2026-03-31").await;
    assert_eq!(first_detail["profit"]["revenue"], "25.000");
    assert_eq!(
        first_detail["profit"]["cost"], "110.000",
        "tax is a cost when not recoverable"
    );
    assert_eq!(first_detail["profit"]["margin"], "-85.000");
    let second_detail = job(&app, &admin, company, &second_id, "2026-03-31").await;
    assert_eq!(second_detail["profit"]["revenue"], "30.000");
    assert_eq!(second_detail["profit"]["cost"], "0.000");

    // The posting date decides the period: before the credit, line one is whole.
    let early = ok(
        &app,
        "GET",
        &format!("/companies/{company}/jobs/{first_id}?from=2026-02-01&to=2026-02-05"),
        &admin,
        None,
    )
    .await;
    assert_eq!(early["profit"]["revenue"], "85.000");

    // Jobs plus unallocated equal the ledger's net revenue.
    let list = ok(
        &app,
        "GET",
        &format!("/companies/{company}/jobs"),
        &admin,
        None,
    )
    .await;
    assert_eq!(list["unallocated"]["revenue"], "25.000");
    assert_eq!(list["unallocated"]["cost"], "0.000");
    let ledger_revenue = net_credit(&app, &admin, company, "2026-12-31", "4000").await;
    assert_eq!(ledger_revenue, "80.000");
    let jobs = list["jobs"].as_array().unwrap();
    assert_eq!(jobs.len(), 3);
    assert_eq!(list["totals"]["revenue"], "55.000");
    let margin_sum: rust_decimal::Decimal = jobs
        .iter()
        .map(|job| {
            job["margin"]
                .as_str()
                .unwrap()
                .parse::<rust_decimal::Decimal>()
                .unwrap()
        })
        .sum();
    assert_eq!(
        list["totals"]["margin"]
            .as_str()
            .unwrap()
            .parse::<rust_decimal::Decimal>()
            .unwrap(),
        margin_sum
    );

    // Cash: invoice 160, credit 110 applied, receipt 20, so 30 stays open.
    // Line gross shares: first 66 + 25 = 91, second 44, unallocated 25.
    let split = ok(
        &app,
        "GET",
        &format!("/companies/{company}/job-sources/sales_invoice/{invoice_id}?as_of=2026-03-31"),
        &admin,
        None,
    )
    .await;
    let shares = split["cash"]["shares"].as_array().unwrap();
    let share = |code: Option<&str>| {
        shares
            .iter()
            .find(|row| row["job_code"].as_str() == code)
            .unwrap_or_else(|| panic!("{code:?} missing from {split}"))
            .clone()
    };
    assert_eq!(share(Some("EVT-001"))["total"], "91.000");
    assert_eq!(share(Some("EVT-001"))["open"], "17.063");
    assert_eq!(share(Some("CO-002"))["total"], "44.000");
    assert_eq!(share(Some("CO-002"))["open"], "8.250");
    assert_eq!(share(None)["total"], "25.000");
    assert_eq!(share(None)["open"], "4.687");
    assert_eq!(first_detail["cash"]["basis"], "Attributed (proportional)");
    assert_eq!(first_detail["cash"]["sales"]["total"], "25.000");
    assert_eq!(first_detail["cash"]["sales"]["open"], "17.063");
    assert_eq!(first_detail["cash"]["purchases"]["total"], "110.000");
    assert_eq!(first_detail["cash"]["purchases"]["open"], "110.000");
    let before_receipt = job(&app, &admin, company, &first_id, "2026-02-12").await;
    assert_eq!(before_receipt["cash"]["sales"]["open"], "28.438");
    let before_credit = job(&app, &admin, company, &first_id, "2026-02-05").await;
    assert_eq!(before_credit["cash"]["sales"]["total"], "91.000");
    assert_eq!(before_credit["cash"]["sales"]["open"], "91.000");

    let documents = ok(
        &app,
        "GET",
        &format!("/companies/{company}/jobs/{first_id}/documents?as_of=2026-03-31"),
        &admin,
        None,
    )
    .await;
    let kinds: Vec<&str> = documents["documents"]
        .as_array()
        .unwrap()
        .iter()
        .map(|row| row["document_kind"].as_str().unwrap())
        .collect();
    assert!(
        kinds.contains(&"sales_invoice")
            && kinds.contains(&"customer_credit")
            && kinds.contains(&"supplier_bill"),
        "{documents}"
    );

    // A legacy operation reference is only a suggestion until confirmed, and
    // confirming twice at the same time adds one share per line.
    let legacy = ok(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        &admin,
        Some(
            &json!({"code": "legacy-op-7", "name": "Legacy operation", "vertical_id": numbered_vertical()})
                .to_string(),
        ),
    )
    .await;
    let legacy_id = legacy["job"]["id"].as_str().unwrap().to_owned();
    let legacy_invoice = issue_lines(
        &app,
        &admin,
        company,
        &books,
        "2026-02-25",
        "LEGACY-OP-7",
        &[("10.000", &books.standard)],
    )
    .await;
    let before = job(&app, &admin, company, &legacy_id, "2026-03-31").await;
    assert_eq!(before["profit"]["revenue"], "0.000");
    let offered = ok(
        &app,
        "GET",
        &format!("/companies/{company}/jobs/{legacy_id}/suggestions"),
        &admin,
        None,
    )
    .await;
    assert_eq!(
        offered["suggestions"].as_array().unwrap().len(),
        1,
        "{offered}"
    );
    let confirm =
        json!({"document_kind": "sales_invoice", "document_id": legacy_invoice["id"]}).to_string();
    let uri = format!("/companies/{company}/jobs/{legacy_id}/suggestions/confirm");
    let (one, two) = tokio::join!(
        call(&app, "POST", &uri, Some(&admin), Some(&confirm)),
        call(&app, "POST", &uri, Some(&admin), Some(&confirm)),
    );
    assert_eq!(one.0, StatusCode::OK, "{}", one.1);
    assert_eq!(two.0, StatusCode::OK, "{}", two.1);
    let active: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM job_allocations WHERE document_id = $1::uuid AND released_at IS NULL",
    )
    .bind(legacy_invoice["id"].as_str().unwrap())
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert_eq!(active, 1);
    let after = job(&app, &admin, company, &legacy_id, "2026-03-31").await;
    assert_eq!(after["profit"]["revenue"], "10.000");
    let offered = ok(
        &app,
        "GET",
        &format!("/companies/{company}/jobs/{legacy_id}/suggestions"),
        &admin,
        None,
    )
    .await;
    assert!(offered["suggestions"].as_array().unwrap().is_empty());

    // Every change is in the audit history of the job.
    let events: Vec<String> = sqlx::query_scalar(
        "SELECT event_type FROM security_audit_events
         WHERE company_id = $1 AND document_kind = 'job' ORDER BY occurred_at",
    )
    .bind(company)
    .fetch_all(&migrator)
    .await
    .unwrap();
    for expected in [
        "job_created",
        "job_allocation_added",
        "job_allocation_changed",
        "job_allocation_released",
        "job_link_changed",
        "job_suggestion_confirmed",
    ] {
        assert!(
            events.iter().any(|event| event == expected),
            "{expected} missing from {events:?}"
        );
    }
    let people = ok(
        &app,
        "GET",
        &format!("/companies/{company}/people"),
        &viewer,
        None,
    )
    .await;
    assert!(
        people["people"]
            .as_array()
            .unwrap()
            .iter()
            .any(|row| row["username"] == "jobs.admin")
    );
}

#[tokio::test]
#[ignore = "requires the migrated zoom_accounting_test database"]
async fn business_results_keep_each_view_of_the_same_records() {
    let _gate = GATE.acquire().await.unwrap();
    let migrator = migrator_pool();
    reset(&migrator).await;
    create_user(&migrator, "jobs.results", "results-pass", false)
        .await
        .unwrap();
    create_user(
        &migrator,
        "jobs.results.viewer",
        "results-viewer-pass",
        false,
    )
    .await
    .unwrap();
    create_user(
        &migrator,
        "jobs.results.narrow",
        "results-narrow-pass",
        false,
    )
    .await
    .unwrap();
    create_company(&migrator, "Test Jobs Results")
        .await
        .unwrap();
    create_company(&migrator, "Test Jobs Other").await.unwrap();
    grant_membership(
        &migrator,
        "jobs.results",
        "Test Jobs Results",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    grant_membership(
        &migrator,
        "jobs.results",
        "Test Jobs Other",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    grant_membership(
        &migrator,
        "jobs.results.viewer",
        "Test Jobs Results",
        "viewer",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    let app = app(test_config());
    let admin = sign_in(&app, "jobs.results", "results-pass").await;
    let viewer = sign_in(&app, "jobs.results.viewer", "results-viewer-pass").await;
    let company = company_id(&migrator, "Test Jobs Results").await;
    let other = company_id(&migrator, "Test Jobs Other").await;
    let books = setup_books(&app, &admin, &migrator, company).await;
    ok(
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
    let nex = ok(
        &app,
        "POST",
        &format!("/companies/{company}/organizations"),
        &admin,
        Some(&party("NEX", true, false)),
    )
    .await["id"]
        .as_str()
        .unwrap()
        .to_owned();
    let printer = ok(
        &app,
        "POST",
        &format!("/companies/{company}/organizations"),
        &admin,
        Some(&party("Printer", false, true)),
    )
    .await["id"]
        .as_str()
        .unwrap()
        .to_owned();
    for tax in ["300000001", "300000002"] {
        let mut twin: Value = serde_json::from_str(&party("TWIN CO", true, false)).unwrap();
        twin["tax_identifier"] = json!(tax);
        ok(
            &app,
            "POST",
            &format!("/companies/{company}/organizations"),
            &admin,
            Some(&twin.to_string()),
        )
        .await;
    }
    let tcp = ok(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        &admin,
        Some(&json!({"code": "TCP", "name": "TCP"}).to_string()),
    )
    .await["job"]["id"]
        .as_str()
        .unwrap()
        .to_owned();
    let elsewhere: Uuid = sqlx::query_scalar(
        "INSERT INTO business_verticals (company_id, code, name)
         VALUES ($1, 'OTH', 'Other vertical') RETURNING id",
    )
    .bind(company)
    .fetch_one(&migrator)
    .await
    .unwrap();
    grant_membership(
        &migrator,
        "jobs.results.narrow",
        "Test Jobs Results",
        "viewer",
        &VerticalGrant::Selected(vec!["OTH".to_owned()]),
    )
    .await
    .unwrap();
    let narrow = sign_in(&app, "jobs.results.narrow", "results-narrow-pass").await;
    let groups = ok(
        &app,
        "GET",
        &format!("/companies/{company}/business-results/groups"),
        &admin,
        None,
    )
    .await;
    let office = group_id(&groups, "Office Rent");
    let warehouse = group_id(&groups, "Warehouse Rent");
    let advertising = group_id(&groups, "Advertising");
    let events = group_id(&groups, "Events");
    let nex_group = group_id(&groups, "NEX");
    let bic = group_id(&groups, "BIC");
    let tcp_group = group_id(&groups, "TCP");
    let office_activity = groups["groups"]
        .as_array()
        .unwrap()
        .iter()
        .find(|group| group["name"] == "Office Rent")
        .unwrap()["activity_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let warehouse_activity = groups["groups"]
        .as_array()
        .unwrap()
        .iter()
        .find(|group| group["name"] == "Warehouse Rent")
        .unwrap()["activity_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let advertising_activity = groups["groups"]
        .as_array()
        .unwrap()
        .iter()
        .find(|group| group["name"] == "Advertising")
        .unwrap()["activity_id"]
        .as_str()
        .unwrap()
        .to_owned();
    assert_eq!(
        groups["groups"]
            .as_array()
            .unwrap()
            .iter()
            .find(|group| group["name"] == "NEX")
            .unwrap()["organization_id"]
            .as_str(),
        Some(nex.as_str())
    );
    assert_eq!(
        groups["groups"]
            .as_array()
            .unwrap()
            .iter()
            .find(|group| group["name"] == "BIC")
            .unwrap()["review_status"]
            .as_str(),
        Some("missing")
    );
    assert!(
        groups["groups"]
            .as_array()
            .unwrap()
            .iter()
            .find(|group| group["name"] == "Events")
            .unwrap()["linked_vertical_id"]
            .is_string()
    );
    assert!(
        groups["groups"]
            .as_array()
            .unwrap()
            .iter()
            .find(|group| group["name"] == "Zoom IT")
            .unwrap()["linked_vertical_id"]
            .is_null()
    );
    assert_eq!(
        groups["groups"]
            .as_array()
            .unwrap()
            .iter()
            .find(|group| group["name"] == "TCP")
            .unwrap()["job_id"]
            .as_str(),
        Some(tcp.as_str())
    );
    let nex_count: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM organizations WHERE company_id = $1 AND name = 'NEX'",
    )
    .bind(company)
    .fetch_one(&migrator)
    .await
    .unwrap();
    let tcp_count: i64 =
        sqlx::query_scalar("SELECT COUNT(*) FROM jobs WHERE company_id = $1 AND code = 'TCP'")
            .bind(company)
            .fetch_one(&migrator)
            .await
            .unwrap();
    assert_eq!((nex_count, tcp_count), (1, 1));

    let old = draft_invoice(
        &app,
        &admin,
        company,
        &books,
        "2025-12-15",
        "results-old",
        "15.000",
        &books.zero,
    )
    .await;
    classify(
        &app,
        &admin,
        company,
        "sales_invoice",
        old["id"].as_str().unwrap(),
        Some(&office_activity),
        None,
        None,
    )
    .await;
    issue_draft(
        &app,
        &admin,
        company,
        "invoices",
        old["id"].as_str().unwrap(),
        &old["version"],
        "results-old-issue",
    )
    .await;
    let credited = draft_invoice(
        &app,
        &admin,
        company,
        &books,
        "2026-01-10",
        "results-credited",
        "100.000",
        &books.zero,
    )
    .await;
    classify(
        &app,
        &admin,
        company,
        "sales_invoice",
        credited["id"].as_str().unwrap(),
        Some(&office_activity),
        None,
        None,
    )
    .await;
    issue_draft(
        &app,
        &admin,
        company,
        "invoices",
        credited["id"].as_str().unwrap(),
        &credited["version"],
        "results-credited-issue",
    )
    .await;
    let taxed = draft_invoice(
        &app,
        &admin,
        company,
        &books,
        "2026-01-10",
        "results-taxed",
        "10.000",
        &books.standard,
    )
    .await;
    classify(
        &app,
        &admin,
        company,
        "sales_invoice",
        taxed["id"].as_str().unwrap(),
        Some(&office_activity),
        None,
        None,
    )
    .await;
    issue_draft(
        &app,
        &admin,
        company,
        "invoices",
        taxed["id"].as_str().unwrap(),
        &taxed["version"],
        "results-taxed-issue",
    )
    .await;
    let partial = draft_invoice(
        &app,
        &admin,
        company,
        &books,
        "2026-01-12",
        "results-partial",
        "50.000",
        &books.zero,
    )
    .await;
    classify(
        &app,
        &admin,
        company,
        "sales_invoice",
        partial["id"].as_str().unwrap(),
        Some(&office_activity),
        None,
        None,
    )
    .await;
    issue_draft(
        &app,
        &admin,
        company,
        "invoices",
        partial["id"].as_str().unwrap(),
        &partial["version"],
        "results-partial-issue",
    )
    .await;
    let stored = draft_invoice(
        &app,
        &admin,
        company,
        &books,
        "2026-01-11",
        "results-warehouse",
        "40.000",
        &books.zero,
    )
    .await;
    classify(
        &app,
        &admin,
        company,
        "sales_invoice",
        stored["id"].as_str().unwrap(),
        Some(&warehouse_activity),
        None,
        None,
    )
    .await;
    issue_draft(
        &app,
        &admin,
        company,
        "invoices",
        stored["id"].as_str().unwrap(),
        &stored["version"],
        "results-warehouse-issue",
    )
    .await;
    let project = draft_invoice(
        &app,
        &admin,
        company,
        &books,
        "2026-01-16",
        "results-tcp",
        "25.000",
        &books.zero,
    )
    .await;
    classify(
        &app,
        &admin,
        company,
        "sales_invoice",
        project["id"].as_str().unwrap(),
        None,
        None,
        Some(&tcp),
    )
    .await;
    issue_draft(
        &app,
        &admin,
        company,
        "invoices",
        project["id"].as_str().unwrap(),
        &project["version"],
        "results-tcp-issue",
    )
    .await;
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/customer-corrections"),
        &admin,
        Some(
            &json!({
                "idempotency_key": "results-credit",
                "source_id": credited["id"],
                "kind": "credit",
                "correction_date": "2026-01-18",
                "reference": "results-credit",
                "description": "Full credit",
                "lines": [{"line_number": 1, "basis": "quantity", "quantity": "1", "net_amount": null}]
            })
            .to_string(),
        ),
    )
    .await;
    let quotation = draft_invoice(
        &app,
        &admin,
        company,
        &books,
        "2026-01-10",
        "results-quote",
        "999.000",
        &books.zero,
    )
    .await;
    let quoted = ok(
        &app,
        "POST",
        &format!("/companies/{company}/quotations"),
        &admin,
        Some(&invoice_body(
            &books,
            "2026-01-10",
            "results-quote",
            "999.000",
            &books.zero,
        )),
    )
    .await;
    let _ = quotation;
    classify(
        &app,
        &admin,
        company,
        "sales_quotation",
        quoted["id"].as_str().unwrap(),
        Some(&office_activity),
        None,
        None,
    )
    .await;

    let printing = purchase(
        &app,
        &admin,
        company,
        &books,
        &printer,
        "2026-01-15",
        "80.000",
        "expense",
        "results-nex-bill",
    )
    .await;
    classify(
        &app,
        &admin,
        company,
        "supplier_bill",
        printing["id"].as_str().unwrap(),
        Some(&advertising_activity),
        Some(&nex),
        None,
    )
    .await;
    issue_draft(
        &app,
        &admin,
        company,
        "bills",
        printing["id"].as_str().unwrap(),
        &printing["version"],
        "results-nex-post",
    )
    .await;
    let shared = purchase(
        &app,
        &admin,
        company,
        &books,
        &books.supplier,
        "2026-01-17",
        "100.000",
        "expense",
        "results-shared",
    )
    .await;
    issue_draft(
        &app,
        &admin,
        company,
        "bills",
        shared["id"].as_str().unwrap(),
        &shared["version"],
        "results-shared-post",
    )
    .await;
    let bare = purchase(
        &app,
        &admin,
        company,
        &books,
        &books.supplier,
        "2026-01-18",
        "30.000",
        "expense",
        "results-bare",
    )
    .await;
    issue_draft(
        &app,
        &admin,
        company,
        "bills",
        bare["id"].as_str().unwrap(),
        &bare["version"],
        "results-bare-post",
    )
    .await;
    let asset = purchase(
        &app,
        &admin,
        company,
        &books,
        &books.supplier,
        "2026-01-19",
        "500.000",
        "asset",
        "results-asset",
    )
    .await;
    classify(
        &app,
        &admin,
        company,
        "supplier_bill",
        asset["id"].as_str().unwrap(),
        Some(&office_activity),
        None,
        None,
    )
    .await;
    issue_draft(
        &app,
        &admin,
        company,
        "bills",
        asset["id"].as_str().unwrap(),
        &asset["version"],
        "results-asset-post",
    )
    .await;
    let expense = ok(
        &app,
        "POST",
        &format!("/companies/{company}/expenses"),
        &admin,
        Some(
            &json!({
                "vertical_id": numbered_vertical(),
                "settlement": "paid",
                "expense_date": "2026-01-21",
                "cash_account_id": books.cash,
                "description": "office paid",
                "idempotency_key": "results-paid-expense",
                "lines": [{
                    "description": "office paid",
                    "quantity": "1",
                    "unit_price": "12.000",
                    "discount_kind": "amount",
                    "discount_value": "0.000",
                    "tax_code_id": books.zero,
                    "account_id": books.expense,
                    "classification": "expense",
                    "recoverable": true
                }]
            })
            .to_string(),
        ),
    )
    .await;
    classify(
        &app,
        &admin,
        company,
        "direct_expense",
        expense["id"].as_str().unwrap(),
        Some(&office_activity),
        None,
        None,
    )
    .await;
    issue_draft(
        &app,
        &admin,
        company,
        "expenses",
        expense["id"].as_str().unwrap(),
        &expense["version"],
        "results-expense-post",
    )
    .await;
    let journal = ok(
        &app,
        "POST",
        &format!("/companies/{company}/journals"),
        &admin,
        Some(
            &json!({
                "accounting_date": "2026-01-20",
                "description": "Unallocated overhead",
                "reference": "RESULTS-OH",
                "lines": [
                    {"account_id": books.expense, "description": "Overhead", "debit": "7.000", "credit": "0.000"},
                    {"account_id": books.cash, "description": "Cash", "debit": "0.000", "credit": "7.000"}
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
            journal["id"].as_str().unwrap()
        ),
        &admin,
        Some(
            &json!({"version": journal["version"], "idempotency_key": "results-overhead"})
                .to_string(),
        ),
    )
    .await;
    let receipt = ok(
        &app,
        "POST",
        &format!("/companies/{company}/receipts"),
        &admin,
        Some(
            &json!({
                "idempotency_key": "results-receipt-20",
                "organization_id": books.customer,
                "vertical_id": numbered_vertical(),
                "receipt_date": "2026-01-20",
                "cash_account_id": books.cash,
                "amount": "20.000",
                "reference": "results-20",
                "description": "Part payment",
                "allocations": [{"invoice_id": partial["id"], "amount": "20.000"}]
            })
            .to_string(),
        ),
    )
    .await;
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/receipts"),
        &admin,
        Some(
            &json!({
                "idempotency_key": "results-receipt-5",
                "organization_id": books.customer,
                "vertical_id": numbered_vertical(),
                "receipt_date": "2026-02-02",
                "cash_account_id": books.cash,
                "amount": "5.000",
                "reference": "results-5",
                "description": "Later payment",
                "allocations": [{"invoice_id": partial["id"], "amount": "5.000"}]
            })
            .to_string(),
        ),
    )
    .await;

    let shared_line: Uuid =
        sqlx::query_scalar("SELECT id FROM supplier_bill_lines WHERE bill_id = $1")
            .bind(Uuid::parse_str(shared["id"].as_str().unwrap()).unwrap())
            .fetch_one(&migrator)
            .await
            .unwrap();
    let before_debits: String = sqlx::query_scalar(
        "SELECT COALESCE(SUM(l.debit), 0)::text FROM journal_lines l
         JOIN journals j ON j.id = l.journal_id WHERE j.company_id = $1",
    )
    .bind(company)
    .fetch_one(&migrator)
    .await
    .unwrap();
    let journals_before: i64 =
        sqlx::query_scalar("SELECT COUNT(*) FROM journals WHERE company_id = $1")
            .bind(company)
            .fetch_one(&migrator)
            .await
            .unwrap();
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/activity-allocations"),
        &admin,
        Some(
            &json!({
                "source_kind": "bill_line",
                "source_line_id": shared_line,
                "percent": "60",
                "activity_id": office_activity,
                "note": "office share"
            })
            .to_string(),
        ),
    )
    .await;
    let too_much = call(
        &app,
        "POST",
        &format!("/companies/{company}/activity-allocations"),
        Some(&admin),
        Some(
            &json!({
                "source_kind": "bill_line",
                "source_line_id": shared_line,
                "percent": "50",
                "activity_id": warehouse_activity,
                "note": "too much"
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(
        too_much.0,
        StatusCode::UNPROCESSABLE_ENTITY,
        "{}",
        too_much.1
    );
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/activity-allocations"),
        &admin,
        Some(
            &json!({
                "source_kind": "bill_line",
                "source_line_id": shared_line,
                "percent": "40",
                "activity_id": warehouse_activity,
                "note": "warehouse share"
            })
            .to_string(),
        ),
    )
    .await;
    let after_debits: String = sqlx::query_scalar(
        "SELECT COALESCE(SUM(l.debit), 0)::text FROM journal_lines l
         JOIN journals j ON j.id = l.journal_id WHERE j.company_id = $1",
    )
    .bind(company)
    .fetch_one(&migrator)
    .await
    .unwrap();
    let journals_after: i64 =
        sqlx::query_scalar("SELECT COUNT(*) FROM journals WHERE company_id = $1")
            .bind(company)
            .fetch_one(&migrator)
            .await
            .unwrap();
    assert_eq!(before_debits, after_debits);
    assert_eq!(journals_before, journals_after);
    let locked = call(
        &app,
        "PUT",
        &format!(
            "/companies/{company}/job-links/supplier_bill/{}",
            asset["id"].as_str().unwrap()
        ),
        Some(&admin),
        Some(&json!({"classification": {"activity_id": warehouse_activity}}).to_string()),
    )
    .await;
    assert_eq!(locked.0, StatusCode::CONFLICT, "{}", locked.1);

    let month = results(&app, &admin, company, &office, "2026-01-01", "2026-01-31").await;
    assert_eq!(month["summary"]["posted_income"], "60.000", "{month}");
    assert_eq!(month["summary"]["posted_costs"], "72.000", "{month}");
    assert_eq!(month["summary"]["attributed_profit"], "-12.000", "{month}");
    assert_eq!(month["summary"]["margin"], "-20.00", "{month}");
    assert_eq!(month["summary"]["capital_excluded"], "500.000", "{month}");
    assert_eq!(month["summary"]["cash_received"], "20.000", "{month}");
    assert_eq!(month["summary"]["cash_paid"], "12.000", "{month}");
    assert_eq!(
        month["summary"]["cash_received_outside"], "0.000",
        "{month}"
    );
    assert_eq!(
        month["summary"]["opening_customer_outstanding"], "15.000",
        "{month}"
    );
    assert_eq!(
        month["summary"]["closing_customer_outstanding"], "56.000",
        "{month}"
    );
    assert_eq!(month["summary"]["customer_movement"], "41.000", "{month}");
    assert_eq!(
        month["summary"]["closing_supplier_outstanding"], "560.000",
        "{month}"
    );
    assert_eq!(month["profit_label"], "Profit before unallocated overhead");
    assert!(
        month["outstanding"]
            .as_array()
            .unwrap()
            .iter()
            .any(|row| row["accounting_date"] == "2025-12-15")
    );
    let warehouse_month = results(
        &app,
        &admin,
        company,
        &warehouse,
        "2026-01-01",
        "2026-01-31",
    )
    .await;
    assert_eq!(
        warehouse_month["summary"]["posted_income"], "40.000",
        "{warehouse_month}"
    );
    assert_eq!(
        warehouse_month["summary"]["posted_costs"], "40.000",
        "{warehouse_month}"
    );
    assert_eq!(warehouse_month["summary"]["customer_outstanding"], "40.000");
    assert_eq!(warehouse_month["summary"]["supplier_outstanding"], "40.000");
    assert_ne!(
        month["summary"]["posted_income"],
        warehouse_month["summary"]["posted_income"]
    );
    let events_month = results(&app, &admin, company, &events, "2026-01-01", "2026-01-31").await;
    assert_eq!(
        events_month["summary"]["posted_income"], "0.000",
        "{events_month}"
    );
    let nex_month = results(
        &app,
        &admin,
        company,
        &nex_group,
        "2026-01-01",
        "2026-01-31",
    )
    .await;
    assert_eq!(nex_month["summary"]["posted_income"], "0.000");
    assert_eq!(
        nex_month["summary"]["posted_costs"], "80.000",
        "{nex_month}"
    );
    assert_eq!(nex_month["summary"]["margin"], "—");
    assert_eq!(nex_month["summary"]["supplier_outstanding"], "80.000");
    assert!(
        nex_month["outstanding"]
            .as_array()
            .unwrap()
            .iter()
            .any(|row| row["party_name"] == "Printer")
    );
    let advertising_month = results(
        &app,
        &admin,
        company,
        &advertising,
        "2026-01-01",
        "2026-01-31",
    )
    .await;
    assert_eq!(advertising_month["summary"]["posted_costs"], "80.000");
    let combined = results_query(
        &app,
        &admin,
        company,
        &format!(
            "group_id={nex_group}&activity_id={advertising_activity}&from=2026-01-01&to=2026-01-31"
        ),
    )
    .await;
    assert_eq!(combined["summary"]["posted_costs"], "80.000", "{combined}");
    let crossed = results_query(
        &app,
        &admin,
        company,
        &format!(
            "group_id={nex_group}&activity_id={office_activity}&from=2026-01-01&to=2026-01-31"
        ),
    )
    .await;
    assert_eq!(crossed["summary"]["posted_costs"], "0.000", "{crossed}");
    let project_filter = results_query(
        &app,
        &admin,
        company,
        &format!("group_id={office}&job_id={tcp}&from=2026-01-01&to=2026-01-31"),
    )
    .await;
    assert_eq!(
        project_filter["summary"]["posted_income"], "0.000",
        "{project_filter}"
    );
    let tcp_month = results(
        &app,
        &admin,
        company,
        &tcp_group,
        "2026-01-01",
        "2026-01-31",
    )
    .await;
    assert_eq!(
        tcp_month["summary"]["posted_income"], "25.000",
        "{tcp_month}"
    );
    assert_eq!(tcp_month["summary"]["margin"], "100.00");
    let one_day = results(&app, &admin, company, &office, "2026-01-10", "2026-01-10").await;
    assert_eq!(one_day["summary"]["posted_income"], "110.000", "{one_day}");
    assert_eq!(
        one_day["summary"]["closing_customer_outstanding"], "126.000",
        "{one_day}"
    );
    let three_days = results(&app, &admin, company, &office, "2026-01-10", "2026-01-12").await;
    assert_eq!(
        three_days["summary"]["posted_income"], "160.000",
        "{three_days}"
    );
    let unallocated = results(
        &app,
        &admin,
        company,
        "unallocated-activity",
        "2026-01-01",
        "2026-01-31",
    )
    .await;
    assert_eq!(
        unallocated["summary"]["posted_income"], "25.000",
        "{unallocated}"
    );
    assert_eq!(
        unallocated["summary"]["posted_costs"], "37.000",
        "{unallocated}"
    );
    assert_eq!(unallocated["profit_label"], "Attributed profit");
    let missing = call(
        &app,
        "GET",
        &format!(
            "/companies/{company}/business-results?group_id={office}&from=2026-02-02&to=2026-02-01"
        ),
        Some(&admin),
        None,
    )
    .await;
    assert_eq!(missing.0, StatusCode::UNPROCESSABLE_ENTITY, "{}", missing.1);

    ok(
        &app,
        "POST",
        &format!(
            "/companies/{company}/receipts/{}/reverse",
            receipt["id"].as_str().unwrap()
        ),
        &admin,
        Some(
            &json!({
                "idempotency_key": "results-reverse-20",
                "reversal_date": "2026-02-05",
                "reason": "Returned receipt"
            })
            .to_string(),
        ),
    )
    .await;
    let january_again = results(&app, &admin, company, &office, "2026-01-01", "2026-01-31").await;
    assert_eq!(
        january_again["summary"]["cash_received"], "20.000",
        "{january_again}"
    );
    assert_eq!(
        january_again["summary"]["closing_customer_outstanding"],
        "56.000"
    );
    let february = results(&app, &admin, company, &office, "2026-02-01", "2026-02-28").await;
    assert_eq!(february["summary"]["posted_income"], "0.000", "{february}");
    assert_eq!(
        february["summary"]["cash_received"], "-15.000",
        "{february}"
    );
    assert_eq!(
        february["summary"]["opening_customer_outstanding"],
        "56.000"
    );

    let refused = call(
        &app,
        "POST",
        &format!("/companies/{company}/business-results/activities"),
        Some(&viewer),
        Some(&json!({"name": "Viewer activity"}).to_string()),
    )
    .await;
    assert_eq!(refused.0, StatusCode::FORBIDDEN, "{}", refused.1);
    let hidden = call(
        &app,
        "GET",
        &format!(
            "/companies/{company}/business-results?group_id={office}&from=2026-01-01&to=2026-01-31"
        ),
        Some(&narrow),
        None,
    )
    .await;
    assert_eq!(hidden.0, StatusCode::FORBIDDEN, "{}", hidden.1);
    let other_vertical = call(
        &app,
        "GET",
        &format!(
            "/companies/{company}/business-results?group_id={office}&from=2026-01-01&to=2026-01-31&vertical={}",
            numbered_vertical()
        ),
        Some(&narrow),
        None,
    )
    .await;
    assert_eq!(
        other_vertical.0,
        StatusCode::FORBIDDEN,
        "{}",
        other_vertical.1
    );
    let own_vertical = results_query(
        &app,
        &narrow,
        company,
        &format!("group_id={office}&from=2026-01-01&to=2026-01-31&vertical={elsewhere}"),
    )
    .await;
    assert_eq!(
        own_vertical["summary"]["posted_income"], "0.000",
        "{own_vertical}"
    );
    let foreign = call(
        &app,
        "GET",
        &format!(
            "/companies/{other}/business-results?group_id={office}&from=2026-01-01&to=2026-01-31"
        ),
        Some(&admin),
        None,
    )
    .await;
    assert_eq!(foreign.0, StatusCode::NOT_FOUND, "{}", foreign.1);

    ok(
        &app,
        "PUT",
        &format!("/companies/{company}/business-results/activities/{office_activity}"),
        &admin,
        Some(&json!({"name": "Office Premises"}).to_string()),
    )
    .await;
    let renamed = results(&app, &admin, company, &office, "2026-01-01", "2026-01-31").await;
    assert_eq!(renamed["summary"]["posted_income"], "60.000");
    assert_eq!(renamed["group"]["name"], "Office Premises");
    ok(
        &app,
        "PUT",
        &format!("/companies/{company}/business-results/activities/{office_activity}"),
        &admin,
        Some(&json!({"name": "Office Premises", "archived": true}).to_string()),
    )
    .await;
    let archived = results(&app, &admin, company, &office, "2026-01-01", "2026-01-31").await;
    assert_eq!(archived["summary"]["posted_income"], "60.000");
    let journals_now: i64 =
        sqlx::query_scalar("SELECT COUNT(*) FROM journals WHERE company_id = $1")
            .bind(company)
            .fetch_one(&migrator)
            .await
            .unwrap();
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/business-results/activities"),
        &admin,
        Some(&json!({"name": "Training"}).to_string()),
    )
    .await;
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/business-results/groups"),
        &admin,
        Some(&json!({"kind": "external_company", "name": "TWIN CO"}).to_string()),
    )
    .await;
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/business-results/resolve"),
        &admin,
        Some("{}"),
    )
    .await;
    let reviewed = ok(
        &app,
        "GET",
        &format!("/companies/{company}/business-results/groups"),
        &admin,
        None,
    )
    .await;
    let twin = reviewed["groups"]
        .as_array()
        .unwrap()
        .iter()
        .find(|group| group["name"] == "TWIN CO")
        .unwrap();
    assert_eq!(twin["review_status"], "ambiguous");
    assert!(twin["organization_id"].is_null());
    let twins: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM organizations WHERE company_id = $1 AND name = 'TWIN CO'",
    )
    .bind(company)
    .fetch_one(&migrator)
    .await
    .unwrap();
    let journals_added: i64 =
        sqlx::query_scalar("SELECT COUNT(*) FROM journals WHERE company_id = $1")
            .bind(company)
            .fetch_one(&migrator)
            .await
            .unwrap();
    assert_eq!(twins, 2);
    assert_eq!(journals_now, journals_added);
    let _ = (bic, warehouse);
}

#[tokio::test]
#[ignore = "requires the migrated zoom_accounting_test database"]
async fn joint_allocations_keep_combined_amounts_and_page_the_full_result() {
    let _gate = GATE.acquire().await.unwrap();
    let migrator = migrator_pool();
    reset(&migrator).await;
    create_user(&migrator, "jobs.joint", "joint-pass-12", false)
        .await
        .unwrap();
    create_company(&migrator, "Test Jobs Joint").await.unwrap();
    grant_membership(
        &migrator,
        "jobs.joint",
        "Test Jobs Joint",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    let app = app(test_config());
    let admin = sign_in(&app, "jobs.joint", "joint-pass-12").await;
    let company = company_id(&migrator, "Test Jobs Joint").await;
    let books = setup_books(&app, &admin, &migrator, company).await;
    let groups = ok(
        &app,
        "GET",
        &format!("/companies/{company}/business-results/groups"),
        &admin,
        None,
    )
    .await;
    let advertising = group_id(&groups, "Advertising");
    let warehouse = group_id(&groups, "Warehouse Rent");
    let advertising_activity = groups["groups"]
        .as_array()
        .unwrap()
        .iter()
        .find(|group| group["name"] == "Advertising")
        .unwrap()["activity_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let warehouse_activity = groups["groups"]
        .as_array()
        .unwrap()
        .iter()
        .find(|group| group["name"] == "Warehouse Rent")
        .unwrap()["activity_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let nex = ok(
        &app,
        "POST",
        &format!("/companies/{company}/organizations"),
        &admin,
        Some(&party("NEX", true, false)),
    )
    .await["id"]
        .as_str()
        .unwrap()
        .to_owned();
    let bic_party = ok(
        &app,
        "POST",
        &format!("/companies/{company}/organizations"),
        &admin,
        Some(&party("BIC", true, false)),
    )
    .await["id"]
        .as_str()
        .unwrap()
        .to_owned();
    let printer = ok(
        &app,
        "POST",
        &format!("/companies/{company}/organizations"),
        &admin,
        Some(&party("Printer", false, true)),
    )
    .await["id"]
        .as_str()
        .unwrap()
        .to_owned();
    let bill = purchase(
        &app,
        &admin,
        company,
        &books,
        &printer,
        "2026-03-01",
        "100.000",
        "expense",
        "joint-100",
    )
    .await;
    issue_draft(
        &app,
        &admin,
        company,
        "bills",
        bill["id"].as_str().unwrap(),
        &bill["version"],
        "joint-100-post",
    )
    .await;
    let line: Uuid = sqlx::query_scalar("SELECT id FROM supplier_bill_lines WHERE bill_id = $1")
        .bind(Uuid::parse_str(bill["id"].as_str().unwrap()).unwrap())
        .fetch_one(&migrator)
        .await
        .unwrap();
    let journals_before: i64 =
        sqlx::query_scalar("SELECT COUNT(*) FROM journals WHERE company_id = $1")
            .bind(company)
            .fetch_one(&migrator)
            .await
            .unwrap();
    let body = json!({
        "source_kind": "bill_line",
        "source_line_id": line,
        "idempotency_key": "joint-50-50",
        "expected_version": 0,
        "rows": [
            {"activity_id": advertising_activity, "organization_id": nex, "percent": "50"},
            {"activity_id": warehouse_activity, "organization_id": bic_party, "percent": "50"}
        ]
    })
    .to_string();
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/result-allocations"),
        &admin,
        Some(&body),
    )
    .await;
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/result-allocations"),
        &admin,
        Some(&body),
    )
    .await;
    let active: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM result_allocations WHERE source_line_id = $1 AND released_at IS NULL",
    )
    .bind(line)
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert_eq!(active, 2);
    let stale = call(
        &app,
        "POST",
        &format!("/companies/{company}/result-allocations"),
        Some(&admin),
        Some(
            &json!({
                "source_kind": "bill_line",
                "source_line_id": line,
                "idempotency_key": "joint-stale",
                "expected_version": 0,
                "rows": [{"activity_id": advertising_activity, "organization_id": nex, "percent": "100"}]
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(stale.0, StatusCode::CONFLICT, "{}", stale.1);
    let range = "from=2026-03-01&to=2026-03-01";
    let with_nex = results_query(
        &app,
        &admin,
        company,
        &format!("group_id={advertising}&organization_id={nex}&{range}"),
    )
    .await;
    assert_eq!(with_nex["summary"]["posted_costs"], "50.000", "{with_nex}");
    let with_bic = results_query(
        &app,
        &admin,
        company,
        &format!("group_id={advertising}&organization_id={bic_party}&{range}"),
    )
    .await;
    assert_eq!(with_bic["summary"]["posted_costs"], "0.000", "{with_bic}");
    let advertising_only = results(
        &app,
        &admin,
        company,
        &advertising,
        "2026-03-01",
        "2026-03-01",
    )
    .await;
    assert_eq!(advertising_only["summary"]["posted_costs"], "50.000");
    let warehouse_bic = results_query(
        &app,
        &admin,
        company,
        &format!("group_id={warehouse}&organization_id={bic_party}&{range}"),
    )
    .await;
    assert_eq!(warehouse_bic["summary"]["posted_costs"], "50.000");

    let ambiguous = purchase(
        &app,
        &admin,
        company,
        &books,
        &printer,
        "2026-03-02",
        "100.000",
        "expense",
        "joint-ambiguous",
    )
    .await;
    issue_draft(
        &app,
        &admin,
        company,
        "bills",
        ambiguous["id"].as_str().unwrap(),
        &ambiguous["version"],
        "joint-ambiguous-post",
    )
    .await;
    let ambiguous_line: Uuid =
        sqlx::query_scalar("SELECT id FROM supplier_bill_lines WHERE bill_id = $1")
            .bind(Uuid::parse_str(ambiguous["id"].as_str().unwrap()).unwrap())
            .fetch_one(&migrator)
            .await
            .unwrap();
    for (activity, customer, percent) in [
        (&advertising_activity, &nex, "50"),
        (&warehouse_activity, &bic_party, "50"),
    ] {
        ok(
            &app,
            "POST",
            &format!("/companies/{company}/activity-allocations"),
            &admin,
            Some(
                &json!({
                    "source_kind": "bill_line",
                    "source_line_id": ambiguous_line,
                    "activity_id": activity,
                    "percent": percent
                })
                .to_string(),
            ),
        )
        .await;
        ok(
            &app,
            "POST",
            &format!("/companies/{company}/customer-attributions"),
            &admin,
            Some(
                &json!({
                    "source_kind": "bill_line",
                    "source_line_id": ambiguous_line,
                    "organization_id": customer,
                    "percent": percent
                })
                .to_string(),
            ),
        )
        .await;
    }
    let crossed = results_query(
        &app,
        &admin,
        company,
        &format!("group_id={advertising}&organization_id={nex}&from=2026-03-01&to=2026-03-02"),
    )
    .await;
    assert_eq!(crossed["summary"]["posted_costs"], "50.000", "{crossed}");
    assert!(
        crossed["summary"]["combination_review_count"]
            .as_i64()
            .unwrap()
            >= 1
    );
    let preview = ok(
        &app,
        "GET",
        &format!(
            "/companies/{company}/business-results/classification-preview?from=2026-03-01&to=2026-03-02"
        ),
        &admin,
        None,
    )
    .await;
    assert!(
        preview["ambiguous"]
            .as_array()
            .unwrap()
            .iter()
            .any(|row| row["source_line_id"] == ambiguous_line.to_string())
    );
    let applied = ok(
        &app,
        "POST",
        &format!("/companies/{company}/business-results/classification-apply"),
        &admin,
        Some(
            &json!({
                "confirm": true,
                "lines": [{"source_kind": "bill_line", "source_line_id": ambiguous_line}]
            })
            .to_string(),
        ),
    )
    .await;
    assert!(applied["refused"].as_array().unwrap().len() == 1);
    let journals_after: i64 =
        sqlx::query_scalar("SELECT COUNT(*) FROM journals WHERE company_id = $1")
            .bind(company)
            .fetch_one(&migrator)
            .await
            .unwrap();
    assert_eq!(journals_after, journals_before + 1);

    let other = purchase(
        &app,
        &admin,
        company,
        &books,
        &printer,
        "2026-03-03",
        "80.000",
        "expense",
        "joint-race",
    )
    .await;
    issue_draft(
        &app,
        &admin,
        company,
        "bills",
        other["id"].as_str().unwrap(),
        &other["version"],
        "joint-race-post",
    )
    .await;
    let race_line: Uuid =
        sqlx::query_scalar("SELECT id FROM supplier_bill_lines WHERE bill_id = $1")
            .bind(Uuid::parse_str(other["id"].as_str().unwrap()).unwrap())
            .fetch_one(&migrator)
            .await
            .unwrap();
    let race_path = format!("/companies/{company}/result-allocations");
    let left_body = json!({
        "source_kind": "bill_line",
        "source_line_id": race_line,
        "idempotency_key": "race-left",
        "expected_version": 0,
        "rows": [{"activity_id": advertising_activity, "organization_id": nex, "percent": "40"}]
    })
    .to_string();
    let right_body = json!({
        "source_kind": "bill_line",
        "source_line_id": race_line,
        "idempotency_key": "race-right",
        "expected_version": 0,
        "rows": [{"activity_id": warehouse_activity, "organization_id": bic_party, "percent": "40"}]
    })
    .to_string();
    let left = call(&app, "POST", &race_path, Some(&admin), Some(&left_body));
    let right = call(&app, "POST", &race_path, Some(&admin), Some(&right_body));
    let (left, right) = tokio::join!(left, right);
    let statuses = [left.0, right.0];
    assert!(
        statuses.contains(&StatusCode::OK) && statuses.contains(&StatusCode::CONFLICT),
        "{left:?} {right:?}"
    );
    let race_sum: bool = sqlx::query_scalar(
        "SELECT COALESCE(SUM(percent), 0) = 40 FROM result_allocations WHERE source_line_id = $1 AND released_at IS NULL",
    )
    .bind(race_line)
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert!(race_sum);

    let many = draft_invoice(
        &app,
        &admin,
        company,
        &books,
        "2026-03-04",
        "joint-page",
        "1.000",
        &books.zero,
    )
    .await;
    let office_activity = groups["groups"]
        .as_array()
        .unwrap()
        .iter()
        .find(|group| group["name"] == "Office Rent")
        .unwrap()["activity_id"]
        .as_str()
        .unwrap();
    classify(
        &app,
        &admin,
        company,
        "sales_invoice",
        many["id"].as_str().unwrap(),
        Some(office_activity),
        None,
        None,
    )
    .await;
    issue_draft(
        &app,
        &admin,
        company,
        "invoices",
        many["id"].as_str().unwrap(),
        &many["version"],
        "joint-page-issue",
    )
    .await;
    let invoice_line: Uuid =
        sqlx::query_scalar("SELECT id FROM sales_invoice_lines WHERE invoice_id = $1")
            .bind(Uuid::parse_str(many["id"].as_str().unwrap()).unwrap())
            .fetch_one(&migrator)
            .await
            .unwrap();
    sqlx::query(
        "INSERT INTO sales_invoice_lines (
            invoice_id, line_number, description, quantity, unit_price, discount_kind, discount_value,
            tax_code_id, revenue_account_id, extended_amount, discount_amount, net_amount, tax_amount, line_total, unit
         )
         SELECT invoice_id, line_number + g.n, description, quantity, unit_price, discount_kind, discount_value,
                tax_code_id, revenue_account_id, extended_amount, discount_amount, net_amount, tax_amount, line_total, unit
         FROM sales_invoice_lines
         CROSS JOIN generate_series(1, 2001) AS g(n)
         WHERE id = $1",
    )
    .bind(invoice_line)
    .execute(&migrator)
    .await
    .unwrap();
    let office = group_id(&groups, "Office Rent");
    let page = results_query(
        &app,
        &admin,
        company,
        &format!("group_id={office}&from=2026-03-04&to=2026-03-04&limit=100&offset=0"),
    )
    .await;
    let exported = results_query(
        &app,
        &admin,
        company,
        &format!("group_id={office}&from=2026-03-04&to=2026-03-04&export=true"),
    )
    .await;
    assert!(page["paging"]["income_total"].as_i64().unwrap() > 2000);
    assert_eq!(page["income"].as_array().unwrap().len(), 100);
    assert_eq!(
        exported["summary"]["posted_income"],
        page["summary"]["posted_income"]
    );
    assert!(exported["paging"]["income_total"].as_i64().unwrap() > 2000);
    assert_eq!(
        exported["income"].as_array().unwrap().len() as i64,
        exported["paging"]["income_total"].as_i64().unwrap()
    );
}

#[tokio::test]
#[ignore = "requires the migrated zoom_accounting_test database"]
async fn invoice_project_summary_matches_the_job_and_the_ledger() {
    let _gate = GATE.acquire().await.unwrap();
    let migrator = migrator_pool();
    reset(&migrator).await;
    let name = "Test Jobs Project Summary";
    create_user(&migrator, "jobs.ps.admin", "jobs-ps-admin-pass", false)
        .await
        .unwrap();
    create_user(&migrator, "jobs.ps.viewer", "jobs-ps-viewer-pass", false)
        .await
        .unwrap();
    create_company(&migrator, name).await.unwrap();
    for (user, role) in [
        ("jobs.ps.admin", "company_administrator"),
        ("jobs.ps.viewer", "viewer"),
    ] {
        grant_membership(&migrator, user, name, role, &VerticalGrant::All)
            .await
            .unwrap();
    }
    let app = app(test_config());
    let admin = sign_in(&app, "jobs.ps.admin", "jobs-ps-admin-pass").await;
    let viewer = sign_in(&app, "jobs.ps.viewer", "jobs-ps-viewer-pass").await;
    let company = company_id(&migrator, name).await;
    let books = setup_books(&app, &admin, &migrator, company).await;
    let as_of = "2026-03-31";

    let mit = ok(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        &admin,
        Some(
            &json!({
                "code": "MIT-001",
                "name": "MIT Event",
                "vertical_id": numbered_vertical(),
                "organization_id": books.customer,
                "stage": "in_progress"
            })
            .to_string(),
        ),
    )
    .await;
    let mit_id = mit["job"]["id"].as_str().unwrap().to_owned();

    // Invoice one names the project on its draft; invoice two is issued
    // without one and linked afterwards from its Project Summary.
    let first = draft_invoice(
        &app,
        &admin,
        company,
        &books,
        "2026-03-01",
        "mit-inv-1",
        "1500.000",
        &books.zero,
    )
    .await;
    let first_id = first["id"].as_str().unwrap().to_owned();
    classify(
        &app,
        &admin,
        company,
        "sales_invoice",
        &first_id,
        None,
        None,
        Some(&mit_id),
    )
    .await;
    issue_draft(
        &app,
        &admin,
        company,
        "invoices",
        &first_id,
        &first["version"],
        "mit-inv-1",
    )
    .await;
    let second = issue_lines(
        &app,
        &admin,
        company,
        &books,
        "2026-03-02",
        "mit-inv-2",
        &[("1500.000", &books.zero)],
    )
    .await;
    let second_id = second["id"].as_str().unwrap().to_owned();
    let unlinked = summary(&app, &admin, company, &second_id, as_of).await;
    assert_eq!(unlinked["projects"].as_array().unwrap().len(), 0);
    assert_eq!(unlinked["link_eligible"], true);
    let journal_before = invoice_journal(&migrator, &second_id).await;
    let linked = link_whole(&app, &admin, company, &mit_id, "sales_invoice", &second_id).await;
    assert_eq!(linked.0, StatusCode::OK, "{}", linked.1);
    assert!(linked.1.contains("\"via\":\"allocation\""), "{}", linked.1);
    assert_eq!(
        invoice_journal(&migrator, &second_id).await,
        journal_before,
        "linking an issued invoice leaves its journal and lines unchanged"
    );
    let audits: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM security_audit_events
         WHERE company_id = $1 AND event_type = 'job_allocation_added'
           AND ((document_kind = 'sales_invoice' AND document_id = $2::uuid)
             OR (document_kind = 'job' AND document_id = $3::uuid))",
    )
    .bind(company)
    .bind(&second_id)
    .bind(&mit_id)
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert_eq!(
        audits, 2,
        "the link is audited on the invoice and the project"
    );
    let again = link_whole(&app, &admin, company, &mit_id, "sales_invoice", &second_id).await;
    assert!(again.1.contains("\"changed\":false"), "{}", again.1);

    // Costs: photography (paid), advertising (unpaid), souvenirs (paid
    // expense, linked after posting) and a draft bill that is not counted.
    let mut bill_ids = Vec::new();
    for (price, number) in [("300.000", "MIT-PHOTO"), ("500.000", "MIT-ADS")] {
        let bill = purchase(
            &app,
            &admin,
            company,
            &books,
            &books.supplier,
            "2026-03-03",
            price,
            "expense",
            number,
        )
        .await;
        let id = bill["id"].as_str().unwrap().to_owned();
        classify(
            &app,
            &admin,
            company,
            "supplier_bill",
            &id,
            None,
            Some(&books.customer),
            Some(&mit_id),
        )
        .await;
        issue_draft(
            &app,
            &admin,
            company,
            "bills",
            &id,
            &bill["version"],
            &format!("{number}-post"),
        )
        .await;
        bill_ids.push(id);
    }
    let draft_bill = purchase(
        &app,
        &admin,
        company,
        &books,
        &books.supplier,
        "2026-03-04",
        "999.000",
        "expense",
        "MIT-DRAFT",
    )
    .await;
    classify(
        &app,
        &admin,
        company,
        "supplier_bill",
        draft_bill["id"].as_str().unwrap(),
        None,
        None,
        Some(&mit_id),
    )
    .await;
    let expense = ok(
        &app,
        "POST",
        &format!("/companies/{company}/expenses"),
        &admin,
        Some(
            &json!({
                "vertical_id": numbered_vertical(),
                "settlement": "paid",
                "expense_date": "2026-03-05",
                "cash_account_id": books.cash,
                "description": "MIT souvenirs",
                "idempotency_key": "mit-souvenirs",
                "lines": [{
                    "description": "Souvenirs",
                    "quantity": "1",
                    "unit_price": "200.000",
                    "discount_kind": "amount",
                    "discount_value": "0.000",
                    "tax_code_id": books.zero,
                    "account_id": books.expense,
                    "classification": "expense",
                    "recoverable": true
                }]
            })
            .to_string(),
        ),
    )
    .await;
    let expense_id = expense["id"].as_str().unwrap().to_owned();
    issue_draft(
        &app,
        &admin,
        company,
        "expenses",
        &expense_id,
        &expense["version"],
        "mit-expense-post",
    )
    .await;
    let before_expense = job(&app, &admin, company, &mit_id, as_of).await;
    assert_eq!(before_expense["profit"]["cost"], "800.000");
    let linked = link_whole(
        &app,
        &admin,
        company,
        &mit_id,
        "direct_expense",
        &expense_id,
    )
    .await;
    assert_eq!(linked.0, StatusCode::OK, "{}", linked.1);
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/supplier-payments"),
        &admin,
        Some(
            &json!({
                "organization_id": books.supplier,
                "vertical_id": numbered_vertical(),
                "payment_date": "2026-03-06",
                "cash_account_id": books.cash,
                "amount": "300.000",
                "reference": "MIT-PHOTO-PAY",
                "description": "Photography",
                "liability_role": "accounts_payable",
                "idempotency_key": "mit-photo-pay",
                "allocations": [{"target_id": bill_ids[0], "amount": "300.000"}]
            })
            .to_string(),
        ),
    )
    .await;

    // Both invoices and the job page show the same whole-project figures.
    let figures = |value: &Value| {
        (
            value["profit"]["revenue"].clone(),
            value["profit"]["cost"].clone(),
            value["profit"]["margin"].clone(),
            value["profit"]["margin_percent"].clone(),
        )
    };
    let expected = (
        json!("3000.000"),
        json!("1000.000"),
        json!("2000.000"),
        json!("66.67"),
    );
    let detail = job(&app, &admin, company, &mit_id, as_of).await;
    assert_eq!(figures(&detail), expected, "{detail}");
    for invoice in [&first_id, &second_id] {
        let page = summary(&app, &admin, company, invoice, as_of).await;
        assert_eq!(page["costs_visible"], true);
        let projects = page["projects"].as_array().unwrap();
        assert_eq!(projects.len(), 1, "{page}");
        assert_eq!(projects[0]["job"]["id"], mit_id.as_str());
        assert_eq!(projects[0]["link"], "allocated");
        assert_eq!(figures(&projects[0]), expected, "{page}");
        assert_eq!(projects[0]["cash"], detail["cash"]);
    }
    assert_eq!(detail["cash"]["sales"]["total"], "3000.000");
    assert_eq!(detail["cash"]["sales"]["open"], "3000.000");
    assert_eq!(detail["cash"]["purchases"]["total"], "1000.000");
    assert_eq!(detail["cash"]["purchases"]["settled"], "500.000");
    assert_eq!(detail["cash"]["purchases"]["open"], "500.000");

    // Receive 1,500 on the first invoice; profit does not move.
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/receipts"),
        &admin,
        Some(
            &json!({
                "idempotency_key": "mit-receipt",
                "organization_id": books.customer,
                "vertical_id": numbered_vertical(),
                "receipt_date": "2026-03-10",
                "cash_account_id": books.cash,
                "amount": "1500.000",
                "reference": "MIT-RCT",
                "description": "MIT first instalment",
                "allocations": [{"invoice_id": first_id, "amount": "1500.000"}]
            })
            .to_string(),
        ),
    )
    .await;
    let paid = summary(&app, &admin, company, &second_id, as_of).await;
    let project = &paid["projects"][0];
    assert_eq!(figures(project), expected);
    assert_eq!(project["cash"]["sales"]["settled"], "1500.000");
    assert_eq!(project["cash"]["sales"]["open"], "1500.000");
    assert_eq!(project["cash"]["purchases"]["settled"], "500.000");
    assert_eq!(project["cash"]["purchases"]["open"], "500.000");
    assert_eq!(
        job(&app, &admin, company, &mit_id, as_of).await["cash"],
        project["cash"]
    );

    // The ledger agrees: income and expense on the project's own journals,
    // and the receivable and payable left on them after settlement.
    let invoices = [first_id.as_str(), second_id.as_str()];
    let costs = [bill_ids[0].as_str(), bill_ids[1].as_str()];
    let mut journals = Vec::new();
    for (table, ids) in [
        ("sales_invoices", &invoices[..]),
        ("supplier_bills", &costs[..]),
        ("direct_expenses", &[expense_id.as_str()][..]),
    ] {
        for id in ids {
            journals.push(document_journal(&migrator, table, id).await);
        }
    }
    let settlement_journals: Vec<Uuid> = sqlx::query_scalar(
        "SELECT journal_id FROM customer_receipts WHERE company_id = $1 AND reference = 'MIT-RCT'
         UNION ALL
         SELECT journal_id FROM supplier_payments WHERE company_id = $1 AND reference = 'MIT-PHOTO-PAY'",
    )
    .bind(company)
    .fetch_all(&migrator)
    .await
    .unwrap();
    assert_eq!(settlement_journals.len(), 2);
    let mut settled = journals.clone();
    settled.extend(settlement_journals);
    assert_eq!(
        ledger_net(&migrator, company, "4000", &journals).await,
        "3000.000"
    );
    assert_eq!(
        ledger_net(&migrator, company, "5000", &journals).await,
        "-1000.000"
    );
    assert_eq!(
        ledger_net(&migrator, company, "1100", &settled).await,
        "-1500.000"
    );
    assert_eq!(
        ledger_net(&migrator, company, "2000", &settled).await,
        "500.000"
    );

    // A second project: a credit note removes its revenue and the credit's
    // reversal brings it back. MIT is untouched.
    let follow = ok(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        &admin,
        Some(
            &json!({
                "code": "MIT-002",
                "name": "MIT follow-up",
                "vertical_id": numbered_vertical(),
                "organization_id": books.customer,
                "stage": "in_progress"
            })
            .to_string(),
        ),
    )
    .await;
    let follow_id = follow["job"]["id"].as_str().unwrap().to_owned();
    let extra = draft_invoice(
        &app,
        &admin,
        company,
        &books,
        "2026-03-12",
        "mit-follow",
        "400.000",
        &books.zero,
    )
    .await;
    let extra_id = extra["id"].as_str().unwrap().to_owned();
    classify(
        &app,
        &admin,
        company,
        "sales_invoice",
        &extra_id,
        None,
        None,
        Some(&follow_id),
    )
    .await;
    issue_draft(
        &app,
        &admin,
        company,
        "invoices",
        &extra_id,
        &extra["version"],
        "mit-follow",
    )
    .await;
    let credit = ok(
        &app,
        "POST",
        &format!("/companies/{company}/customer-corrections"),
        &admin,
        Some(
            &json!({
                "idempotency_key": "mit-follow-credit",
                "source_id": extra_id,
                "kind": "credit",
                "correction_date": "2026-03-13",
                "reference": "mit-follow-credit",
                "description": "Full credit",
                "lines": [{"line_number": 1, "basis": "quantity", "quantity": "1", "net_amount": null}]
            })
            .to_string(),
        ),
    )
    .await;
    let credited = summary(&app, &admin, company, &extra_id, as_of).await;
    assert_eq!(credited["projects"][0]["job"]["id"], follow_id.as_str());
    assert_eq!(credited["projects"][0]["profit"]["revenue"], "0.000");
    assert_eq!(
        credited["projects"][0]["profit"]["margin_percent"],
        Value::Null
    );
    ok(
        &app,
        "POST",
        &format!(
            "/companies/{company}/customer-corrections/{}/reverse",
            credit["id"].as_str().unwrap()
        ),
        &admin,
        Some(
            &json!({
                "idempotency_key": "mit-follow-credit-reverse",
                "reversal_date": "2026-03-14",
                "reason": "Credit raised in error"
            })
            .to_string(),
        ),
    )
    .await;
    let reversed = summary(&app, &admin, company, &extra_id, as_of).await;
    assert_eq!(reversed["projects"][0]["profit"]["revenue"], "400.000");
    assert_eq!(
        figures(&job(&app, &admin, company, &mit_id, as_of).await),
        expected
    );

    // A shared venue bill split 60/40 is counted once across the projects,
    // and a whole-document link is refused while its lines are shared.
    let split_job = ok(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        &admin,
        Some(
            &json!({
                "code": "MIT-003",
                "name": "MIT gala",
                "vertical_id": numbered_vertical(),
                "organization_id": books.customer,
                "stage": "in_progress"
            })
            .to_string(),
        ),
    )
    .await;
    let split_id = split_job["job"]["id"].as_str().unwrap().to_owned();
    let venue = purchase(
        &app,
        &admin,
        company,
        &books,
        &books.supplier,
        "2026-03-15",
        "100.000",
        "expense",
        "MIT-VENUE",
    )
    .await;
    let venue_id = venue["id"].as_str().unwrap().to_owned();
    issue_draft(
        &app,
        &admin,
        company,
        "bills",
        &venue_id,
        &venue["version"],
        "mit-venue",
    )
    .await;
    let venue_line: Uuid =
        sqlx::query_scalar("SELECT id FROM supplier_bill_lines WHERE bill_id = $1::uuid")
            .bind(&venue_id)
            .fetch_one(&migrator)
            .await
            .unwrap();
    allocate(
        &app,
        &admin,
        company,
        &follow_id,
        "bill_line",
        &venue_line.to_string(),
        "60",
    )
    .await;
    allocate(
        &app,
        &admin,
        company,
        &split_id,
        "bill_line",
        &venue_line.to_string(),
        "40",
    )
    .await;
    let follow_cost = job(&app, &admin, company, &follow_id, as_of).await["profit"]["cost"].clone();
    let split_cost = job(&app, &admin, company, &split_id, as_of).await["profit"]["cost"].clone();
    assert_eq!(
        (follow_cost, split_cost),
        (json!("60.000"), json!("40.000"))
    );
    let venue_journal = document_journal(&migrator, "supplier_bills", &venue_id).await;
    assert_eq!(
        ledger_net(&migrator, company, "5000", &[venue_journal]).await,
        "-100.000"
    );
    let shared = link_whole(&app, &admin, company, &mit_id, "supplier_bill", &venue_id).await;
    assert_eq!(shared.0, StatusCode::CONFLICT, "{}", shared.1);
    assert!(shared.1.contains("document_has_job"), "{}", shared.1);

    // Ownership: another client, another vertical, and another Zoom CR.
    let other = ok(
        &app,
        "POST",
        &format!("/companies/{company}/organizations"),
        &admin,
        Some(&party("Other MIT Client", true, false)),
    )
    .await;
    let other_id = other["id"].as_str().unwrap().to_owned();
    let mut body: Value = serde_json::from_str(&invoice_body(
        &books,
        "2026-03-20",
        "mit-other",
        "10.000",
        &books.zero,
    ))
    .unwrap();
    body["organization_id"] = json!(other_id);
    let foreign = ok(
        &app,
        "POST",
        &format!("/companies/{company}/invoices"),
        &admin,
        Some(&body.to_string()),
    )
    .await;
    let refused = link_whole(
        &app,
        &admin,
        company,
        &mit_id,
        "sales_invoice",
        foreign["id"].as_str().unwrap(),
    )
    .await;
    assert_eq!(refused.0, StatusCode::UNPROCESSABLE_ENTITY, "{}", refused.1);
    assert!(refused.1.contains("project_client"), "{}", refused.1);
    let real_estate: Uuid = sqlx::query_scalar(
        "INSERT INTO business_verticals (company_id, code, name)
         VALUES ($1, 'RLE', 'Zoom Real Estate') RETURNING id",
    )
    .bind(company)
    .fetch_one(&migrator)
    .await
    .unwrap();
    let mut body: Value = serde_json::from_str(&invoice_body(
        &books,
        "2026-03-20",
        "mit-rle",
        "10.000",
        &books.zero,
    ))
    .unwrap();
    body["vertical_id"] = json!(real_estate);
    let elsewhere = ok(
        &app,
        "POST",
        &format!("/companies/{company}/invoices"),
        &admin,
        Some(&body.to_string()),
    )
    .await;
    let refused = link_whole(
        &app,
        &admin,
        company,
        &mit_id,
        "sales_invoice",
        elsewhere["id"].as_str().unwrap(),
    )
    .await;
    assert_eq!(refused.0, StatusCode::UNPROCESSABLE_ENTITY, "{}", refused.1);
    assert!(refused.1.contains("job_vertical"), "{}", refused.1);
    let mut registrations = Vec::new();
    for number in ["CR-1001", "CR-2002"] {
        let id: Uuid = sqlx::query_scalar(
            "INSERT INTO company_registrations (company_id, cr_number, legal_name)
             VALUES ($1, $2, $2) RETURNING id",
        )
        .bind(company)
        .bind(number)
        .fetch_one(&migrator)
        .await
        .unwrap();
        registrations.push(id);
    }
    sqlx::query(
        "INSERT INTO vertical_cr_bindings (company_id, vertical_id, registration_id, source)
         VALUES ($1, $2::uuid, $3, 'test')",
    )
    .bind(company)
    .bind(numbered_vertical())
    .bind(registrations[0])
    .execute(&migrator)
    .await
    .unwrap();
    sqlx::query("UPDATE organizations SET owning_registration_id = $2 WHERE id = $1::uuid")
        .bind(&other_id)
        .bind(registrations[1])
        .execute(&migrator)
        .await
        .unwrap();
    let conflict = call(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        Some(&admin),
        Some(
            &json!({
                "code": "MIT-CR",
                "name": "Wrong CR",
                "vertical_id": numbered_vertical(),
                "organization_id": other_id
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(conflict.0, StatusCode::CONFLICT, "{}", conflict.1);
    assert!(conflict.1.contains("project_cr_conflict"), "{}", conflict.1);
    let other_job = ok(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        &admin,
        Some(
            &json!({"code": "OTH-001", "name": "Other client project", "organization_id": other_id})
                .to_string(),
        ),
    )
    .await;
    let refused = link_whole(
        &app,
        &admin,
        company,
        other_job["job"]["id"].as_str().unwrap(),
        "sales_invoice",
        foreign["id"].as_str().unwrap(),
    )
    .await;
    assert_eq!(refused.0, StatusCode::CONFLICT, "{}", refused.1);
    assert!(refused.1.contains("project_cr_conflict"), "{}", refused.1);
    let detail = job(&app, &admin, company, &mit_id, as_of).await;
    assert_eq!(detail["job"]["cr_number"], "CR-1001");

    // A viewer sees the project but not its costs or profit.
    let hidden = summary(&app, &viewer, company, &first_id, as_of).await;
    assert_eq!(hidden["costs_visible"], false);
    assert_eq!(hidden["can_write"], false);
    assert_eq!(hidden["projects"][0]["job"]["name"], "MIT Event");
    assert_eq!(hidden["projects"][0]["profit"], Value::Null);
    assert_eq!(hidden["projects"][0]["cash"], Value::Null);
    let hidden_job = job(&app, &viewer, company, &mit_id, as_of).await;
    assert_eq!(hidden_job["costs_visible"], false);
    assert_eq!(hidden_job["profit"], Value::Null);
    let list = ok(
        &app,
        "GET",
        &format!("/companies/{company}/jobs"),
        &viewer,
        None,
    )
    .await;
    assert_eq!(list["costs_visible"], false);
    assert!(
        list["jobs"].as_array().unwrap().iter().all(|row| {
            row["revenue"].is_null()
                && row["cost"].is_null()
                && row["margin"].is_null()
                && row["budget_cost"].is_null()
                && row["budget_revenue"].is_null()
        }),
        "{list}"
    );
    for path in ["lines", "documents"] {
        let denied = call(
            &app,
            "GET",
            &format!("/companies/{company}/jobs/{mit_id}/{path}"),
            Some(&viewer),
            None,
        )
        .await;
        assert_eq!(denied.0, StatusCode::FORBIDDEN, "{path} {}", denied.1);
    }
    let denied = call(
        &app,
        "GET",
        &format!(
            "/companies/{company}/business-results?job_id={mit_id}&from=2026-01-01&to={as_of}"
        ),
        Some(&viewer),
        None,
    )
    .await;
    assert_eq!(denied.0, StatusCode::FORBIDDEN, "{}", denied.1);

    // The customer PDF carries no project or cost data.
    let pdf = call(
        &app,
        "GET",
        &format!("/companies/{company}/invoices/{first_id}/pdf"),
        Some(&admin),
        None,
    )
    .await;
    assert_eq!(pdf.0, StatusCode::OK);
    assert!(pdf.1.contains("1500.000"), "the PDF text is readable");
    for hidden in ["MIT Event", "MIT-001", "Profit", "Project"] {
        assert!(!pdf.1.contains(hidden), "the invoice PDF shows {hidden}");
    }
}

async fn summary(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    invoice: &str,
    as_of: &str,
) -> Value {
    ok(
        app,
        "GET",
        &format!("/companies/{company}/invoices/{invoice}/project-summary?as_of={as_of}"),
        token,
        None,
    )
    .await
}

async fn link_whole(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    job: &str,
    kind: &str,
    document: &str,
) -> (StatusCode, String) {
    call(
        app,
        "POST",
        &format!("/companies/{company}/jobs/{job}/documents/link"),
        Some(token),
        Some(&json!({"document_kind": kind, "document_id": document}).to_string()),
    )
    .await
}

async fn document_journal(pool: &PgPool, table: &str, id: &str) -> Uuid {
    sqlx::query_scalar(sqlx::AssertSqlSafe(format!(
        "SELECT journal_id FROM {table} WHERE id = $1::uuid"
    )))
    .bind(id)
    .fetch_one(pool)
    .await
    .unwrap()
}

/// The invoice's journal id with its lines, to show a link does not touch it.
async fn invoice_journal(pool: &PgPool, invoice: &str) -> Vec<String> {
    sqlx::query_scalar(
        "SELECT l.journal_id::text || ':' || l.account_id::text || ':' || l.debit::text || ':' || l.credit::text
         FROM sales_invoices i JOIN journal_lines l ON l.journal_id = i.journal_id
         WHERE i.id = $1::uuid ORDER BY l.line_number",
    )
    .bind(invoice)
    .fetch_all(pool)
    .await
    .unwrap()
}

/// Credit less debit on one account over the given journals.
async fn ledger_net(pool: &PgPool, company: Uuid, code: &str, journals: &[Uuid]) -> String {
    sqlx::query_scalar(
        "SELECT round(COALESCE(SUM(l.credit - l.debit), 0), 3)::text
         FROM journal_lines l JOIN accounting_accounts a ON a.id = l.account_id
         WHERE a.company_id = $1 AND a.code = $2 AND l.journal_id = ANY($3)",
    )
    .bind(company)
    .bind(code)
    .bind(journals)
    .fetch_one(pool)
    .await
    .unwrap()
}

struct Books {
    cash: String,
    capital: String,
    revenue: String,
    expense: String,
    standard: String,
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
    let expense = account(
        app,
        admin,
        company,
        "5000",
        "Event costs",
        "expense",
        "cost_of_sales",
    )
    .await;
    let capital = account(app, admin, company, "1600", "Equipment", "asset", "asset").await;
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
        ("bill", "BILL"),
        ("expense", "EXP"),
        ("payment", "PAY"),
        ("supplier_credit", "SCN"),
        ("supplier_charge", "SCH"),
        ("supplier_refund", "SRF"),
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
    let customer = ok(
        app,
        "POST",
        &format!("/companies/{company}/organizations"),
        admin,
        Some(&party("Jobs Customer", true, false)),
    )
    .await;
    let supplier = ok(
        app,
        "POST",
        &format!("/companies/{company}/organizations"),
        admin,
        Some(&party("Jobs Supplier", false, true)),
    )
    .await;
    Books {
        cash,
        capital,
        revenue,
        expense,
        standard: standard["id"].as_str().unwrap().to_owned(),
        zero: zero["id"].as_str().unwrap().to_owned(),
        customer: customer["id"].as_str().unwrap().to_owned(),
        supplier: supplier["id"].as_str().unwrap().to_owned(),
    }
}

async fn issue_lines(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    books: &Books,
    date: &str,
    key: &str,
    lines: &[(&str, &String)],
) -> Value {
    let lines: Vec<Value> = lines
        .iter()
        .map(|(price, tax)| {
            json!({
                "description": format!("{key} {price}"),
                "quantity": "1",
                "unit_price": price,
                "discount_kind": "amount",
                "discount_value": "0.000",
                "tax_code_id": tax,
                "revenue_account_id": books.revenue
            })
        })
        .collect();
    let created = ok(
        app,
        "POST",
        &format!("/companies/{company}/invoices"),
        token,
        Some(
            &json!({
                "organization_id": books.customer,
                "vertical_id": numbered_vertical(),
                "document_date": date,
                "secondary_date": date,
                "reference": key,
                "description": key,
                "operation_reference": key,
                "lines": lines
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

fn group_id(page: &Value, name: &str) -> String {
    page["groups"]
        .as_array()
        .unwrap()
        .iter()
        .find(|group| group["name"] == name)
        .unwrap_or_else(|| panic!("missing group {name}"))["id"]
        .as_str()
        .unwrap()
        .to_owned()
}

fn invoice_body(books: &Books, date: &str, key: &str, price: &str, tax: &str) -> String {
    json!({
        "organization_id": books.customer,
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
            "revenue_account_id": books.revenue
        }]
    })
    .to_string()
}

async fn draft_invoice(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    books: &Books,
    date: &str,
    key: &str,
    price: &str,
    tax: &str,
) -> Value {
    ok(
        app,
        "POST",
        &format!("/companies/{company}/invoices"),
        token,
        Some(&invoice_body(books, date, key, price, tax)),
    )
    .await
}

async fn purchase(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    books: &Books,
    supplier: &str,
    date: &str,
    price: &str,
    classification: &str,
    number: &str,
) -> Value {
    ok(
        app,
        "POST",
        &format!("/companies/{company}/bills"),
        token,
        Some(
            &json!({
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
                    "tax_code_id": books.zero,
                    "account_id": if classification == "asset" { &books.capital } else { &books.expense },
                    "classification": classification,
                    "recoverable": false
                }]
            })
            .to_string(),
        ),
    )
    .await
}

async fn classify(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    kind: &str,
    document_id: &str,
    activity: Option<&str>,
    customer: Option<&str>,
    job: Option<&str>,
) {
    let mut body = serde_json::Map::new();
    if let Some(job) = job {
        body.insert("job_id".to_owned(), json!(job));
    }
    if activity.is_some() || customer.is_some() {
        body.insert(
            "classification".to_owned(),
            json!({
                "activity_id": activity,
                "customer_organization_id": customer,
            }),
        );
    }
    ok(
        app,
        "PUT",
        &format!("/companies/{company}/job-links/{kind}/{document_id}"),
        token,
        Some(&Value::Object(body).to_string()),
    )
    .await;
}

async fn issue_draft(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    collection: &str,
    document_id: &str,
    version: &Value,
    key: &str,
) {
    let action = if collection == "invoices" {
        "issue"
    } else {
        "post"
    };
    ok(
        app,
        "POST",
        &format!("/companies/{company}/{collection}/{document_id}/{action}"),
        token,
        Some(&json!({"version": version, "idempotency_key": key}).to_string()),
    )
    .await;
}

async fn results(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    group_id: &str,
    from: &str,
    to: &str,
) -> Value {
    results_query(
        app,
        token,
        company,
        &format!("group_id={group_id}&from={from}&to={to}"),
    )
    .await
}

async fn results_query(app: &axum::Router, token: &str, company: Uuid, query: &str) -> Value {
    ok(
        app,
        "GET",
        &format!("/companies/{company}/business-results?{query}"),
        token,
        None,
    )
    .await
}

fn allocation_body(kind: &str, line: &str, percent: &str) -> String {
    json!({"source_kind": kind, "source_line_id": line, "percent": percent}).to_string()
}

async fn allocate(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    job: &str,
    kind: &str,
    line: &str,
    percent: &str,
) -> String {
    ok(
        app,
        "POST",
        &format!("/companies/{company}/jobs/{job}/allocations"),
        token,
        Some(&allocation_body(kind, line, percent)),
    )
    .await["allocation_id"]
        .as_str()
        .unwrap()
        .to_owned()
}

async fn job(app: &axum::Router, token: &str, company: Uuid, job: &str, as_of: &str) -> Value {
    ok(
        app,
        "GET",
        &format!("/companies/{company}/jobs/{job}?as_of={as_of}"),
        token,
        None,
    )
    .await
}

async fn net_credit(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    to: &str,
    code: &str,
) -> String {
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
        .find(|account| account["code"] == code)
        .unwrap_or_else(|| panic!("{code} missing from {report}"))
        .clone();
    let millimes =
        |value: &Value| -> i64 { value.as_str().unwrap().replace('.', "").parse().unwrap() };
    let net = millimes(&account["credit"]) - millimes(&account["debit"]);
    format!("{}.{:03}", net / 1000, (net % 1000).abs())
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
        "supplier_document_number": format!("JOBS-{price}"),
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

/// A party with a tax number of its own, since a shared tax number makes the
/// server reuse the earlier party.
fn party(name: &str, customer: bool, supplier: bool) -> String {
    let number = name.bytes().fold(7u64, |hash, byte| {
        (hash * 131 + u64::from(byte)) % 100_000_000
    });
    json!({
        "name": name,
        "is_customer": customer,
        "is_supplier": supplier,
        "billing_address": "Manama",
        "tax_identifier": format!("2{number:08}"),
        "phone": "",
        "email": "",
        "duplicate_confirmed": true
    })
    .to_string()
}

#[tokio::test]
#[ignore = "requires the migrated zoom_accounting_test database"]
async fn project_customer_and_ops_numbers() {
    let _gate = GATE.acquire().await.unwrap();
    let migrator = migrator_pool();
    reset(&migrator).await;
    create_user(&migrator, "jobs.admin", "jobs-admin-pass", false)
        .await
        .unwrap();
    create_user(&migrator, "jobs.rea", "jobs-rea-pass", false)
        .await
        .unwrap();
    create_company(&migrator, "Test Jobs Numbers")
        .await
        .unwrap();
    grant_membership(
        &migrator,
        "jobs.admin",
        "Test Jobs Numbers",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    let app = app(test_config());
    let admin = sign_in(&app, "jobs.admin", "jobs-admin-pass").await;
    let company = company_id(&migrator, "Test Jobs Numbers").await;
    let books = setup_books(&app, &admin, &migrator, company).await;
    let realty: Uuid = sqlx::query_scalar(
        "INSERT INTO business_verticals (company_id, code, name)
         VALUES ($1, 'REA', 'Zoom Real Estate') RETURNING id",
    )
    .bind(company)
    .fetch_one(&migrator)
    .await
    .unwrap();
    grant_membership(
        &migrator,
        "jobs.rea",
        "Test Jobs Numbers",
        "accountant",
        &VerticalGrant::Selected(vec!["REA".to_owned()]),
    )
    .await
    .unwrap();
    let limited = sign_in(&app, "jobs.rea", "jobs-rea-pass").await;
    let year: i32 = sqlx::query_scalar("SELECT EXTRACT(YEAR FROM CURRENT_DATE)::int")
        .fetch_one(&migrator)
        .await
        .unwrap();
    let blocked = format!("ZGC-EVN-OPS-{year}-000001");

    let legacy = ok(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        &admin,
        Some(
            &json!({
                "code": "t123",
                "name": "Test",
                "vertical_id": numbered_vertical(),
                "organization_id": books.customer,
                "stage": "in_progress"
            })
            .to_string(),
        ),
    )
    .await;
    let legacy_id = legacy["job"]["id"].as_str().unwrap();
    assert_eq!(legacy["job"]["code"], "t123");
    let unassigned = ok(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        &admin,
        Some(
            &json!({
                "code": "MIT-001",
                "name": "Older project",
                "vertical_id": numbered_vertical(),
                "stage": "in_progress"
            })
            .to_string(),
        ),
    )
    .await;
    let unassigned_id = unassigned["job"]["id"].as_str().unwrap();
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        &admin,
        Some(
            &json!({
                "code": blocked,
                "name": "Already numbered",
                "vertical_id": numbered_vertical(),
                "stage": "in_progress"
            })
            .to_string(),
        ),
    )
    .await;
    let created = ok(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        &admin,
        Some(
            &json!({
                "name": "From the invoice",
                "vertical_id": numbered_vertical(),
                "organization_id": books.customer,
                "idempotency_key": "invoice-project-1",
                "stage": "in_progress"
            })
            .to_string(),
        ),
    )
    .await;
    let created_id = created["job"]["id"].as_str().unwrap().to_owned();
    let created_code = created["job"]["code"].as_str().unwrap().to_owned();
    assert_eq!(created_code, format!("ZGC-EVN-OPS-{year}-000002"));
    assert_eq!(created["job"]["organization_id"], books.customer);
    let replay = ok(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        &admin,
        Some(
            &json!({
                "name": "From the invoice",
                "vertical_id": numbered_vertical(),
                "organization_id": books.customer,
                "idempotency_key": "invoice-project-1",
                "stage": "in_progress"
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(replay["job"]["id"], created_id);
    assert_eq!(replay["job"]["code"], created_code);
    let conflict = call(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        Some(&admin),
        Some(
            &json!({
                "name": "Different project",
                "vertical_id": numbered_vertical(),
                "organization_id": books.customer,
                "idempotency_key": "invoice-project-1",
                "stage": "in_progress"
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(conflict.0, StatusCode::CONFLICT, "{}", conflict.1);
    assert!(
        conflict.1.contains("idempotency_conflict"),
        "{}",
        conflict.1
    );

    let operations = ok(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        &admin,
        Some(
            &json!({
                "name": "From operations",
                "vertical_id": numbered_vertical(),
                "organization_id": books.customer,
                "stage": "planned"
            })
            .to_string(),
        ),
    )
    .await;
    let operations_code = operations["job"]["code"].as_str().unwrap();
    assert_eq!(operations_code, format!("ZGC-EVN-OPS-{year}-000003"));
    assert_ne!(operations_code, created_code);
    let group = ok(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        &admin,
        Some(
            &json!({
                "name": "Group project",
                "group_numbering": true,
                "stage": "planned"
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(
        group["job"]["code"].as_str().unwrap(),
        format!("ZGC-OPS-{year}-000001")
    );

    let still_legacy = ok(
        &app,
        "GET",
        &format!("/companies/{company}/jobs/{legacy_id}"),
        &admin,
        None,
    )
    .await;
    assert_eq!(still_legacy["job"]["code"], "t123");
    let found = ok(
        &app,
        "GET",
        &format!("/companies/{company}/jobs?search=MIT-001"),
        &admin,
        None,
    )
    .await;
    assert!(
        found["jobs"]
            .as_array()
            .unwrap()
            .iter()
            .any(|row| row["code"] == "MIT-001")
    );
    let own = ok(
        &app,
        "GET",
        &format!(
            "/companies/{company}/jobs?organization_id={}&vertical_code=EVN",
            books.customer
        ),
        &admin,
        None,
    )
    .await;
    let own_ids: Vec<_> = own["jobs"]
        .as_array()
        .unwrap()
        .iter()
        .map(|row| row["id"].as_str().unwrap())
        .collect();
    assert!(own_ids.contains(&legacy_id));
    assert!(own_ids.contains(&created_id.as_str()));
    assert!(!own_ids.contains(&unassigned_id));

    let other = ok(
        &app,
        "POST",
        &format!("/companies/{company}/organizations"),
        &admin,
        Some(&party("Other Project Customer", true, false)),
    )
    .await;
    let other_id = other["id"].as_str().unwrap();
    let mut mismatch: Value = serde_json::from_str(&invoice_body(
        &books,
        "2026-04-01",
        "mismatch",
        "10.000",
        &books.zero,
    ))
    .unwrap();
    mismatch["organization_id"] = json!(other_id);
    mismatch["link_job"] = json!(true);
    mismatch["job_id"] = json!(legacy_id);
    mismatch["idempotency_key"] = json!("numbers-mismatch");
    let refused = call(
        &app,
        "POST",
        &format!("/companies/{company}/invoices"),
        Some(&admin),
        Some(&mismatch.to_string()),
    )
    .await;
    assert_eq!(refused.0, StatusCode::UNPROCESSABLE_ENTITY, "{}", refused.1);
    assert!(refused.1.contains("project_client"), "{}", refused.1);

    let mut matched: Value = serde_json::from_str(&invoice_body(
        &books,
        "2026-04-02",
        "matched",
        "10.000",
        &books.zero,
    ))
    .unwrap();
    matched["link_job"] = json!(true);
    matched["job_id"] = json!(created_id);
    matched["idempotency_key"] = json!("numbers-matched");
    let invoice = ok(
        &app,
        "POST",
        &format!("/companies/{company}/invoices"),
        &admin,
        Some(&matched.to_string()),
    )
    .await;
    let invoice_id = invoice["id"].as_str().unwrap();
    let summary = ok(
        &app,
        "GET",
        &format!("/companies/{company}/invoices/{invoice_id}/project-summary"),
        &admin,
        None,
    )
    .await;
    assert_eq!(summary["projects"][0]["job"]["id"], created_id);
    assert_eq!(summary["projects"][0]["job"]["code"], created_code);
    assert_eq!(summary["projects"][0]["link"], "draft_header");

    let mut open_project: Value = serde_json::from_str(&invoice_body(
        &books,
        "2026-04-03",
        "no-customer-project",
        "10.000",
        &books.zero,
    ))
    .unwrap();
    open_project["link_job"] = json!(true);
    open_project["job_id"] = json!(unassigned_id);
    open_project["idempotency_key"] = json!("numbers-open-project");
    let open_invoice = ok(
        &app,
        "POST",
        &format!("/companies/{company}/invoices"),
        &admin,
        Some(&open_project.to_string()),
    )
    .await;
    let linked = ok(
        &app,
        "GET",
        &format!(
            "/companies/{company}/job-links/sales_invoice/{}",
            open_invoice["id"].as_str().unwrap()
        ),
        &admin,
        None,
    )
    .await;
    assert_eq!(linked["link"]["job_id"], unassigned_id);
    let unchanged = ok(
        &app,
        "GET",
        &format!("/companies/{company}/jobs/{unassigned_id}"),
        &admin,
        None,
    )
    .await;
    assert!(unchanged["job"]["organization_id"].is_null());

    let hidden = ok(
        &app,
        "GET",
        &format!("/companies/{company}/jobs"),
        &limited,
        None,
    )
    .await;
    let hidden_codes: Vec<_> = hidden["jobs"]
        .as_array()
        .unwrap()
        .iter()
        .map(|row| row["code"].as_str().unwrap().to_owned())
        .collect();
    assert!(!hidden_codes.iter().any(|code| code == "t123"));
    assert!(!hidden_codes.iter().any(|code| code == &created_code));
    let mut foreign: Value = serde_json::from_str(&invoice_body(
        &books,
        "2026-04-04",
        "foreign-vertical",
        "10.000",
        &books.zero,
    ))
    .unwrap();
    foreign["vertical_id"] = json!(realty);
    foreign["link_job"] = json!(true);
    foreign["job_id"] = json!(legacy_id);
    foreign["idempotency_key"] = json!("numbers-foreign-vertical");
    let denied = call(
        &app,
        "POST",
        &format!("/companies/{company}/invoices"),
        Some(&limited),
        Some(&foreign.to_string()),
    )
    .await;
    assert_eq!(denied.0, StatusCode::NOT_FOUND, "{}", denied.1);
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        &admin,
        Some(
            &json!({
                "name": "Realty series",
                "vertical_id": realty,
                "stage": "planned"
            })
            .to_string(),
        ),
    )
    .await;
    let allowed = ok(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        &limited,
        Some(
            &json!({
                "name": "Realty project",
                "vertical_id": realty,
                "stage": "planned"
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(
        allowed["job"]["code"].as_str().unwrap(),
        format!("ZGC-REA-OPS-{year}-000002")
    );
}

#[tokio::test]
#[ignore = "requires the migrated zoom_accounting_test database"]
async fn project_costs_keep_a_blank_activity_and_a_saved_override() {
    let _gate = GATE.acquire().await.unwrap();
    let migrator = migrator_pool();
    let company = Uuid::parse_str("263d069f-ae65-4186-83b4-c64db9be9239").unwrap();
    let mit = Uuid::parse_str("db8b441a-09b8-4e39-ae0d-2e047a9bcdcc").unwrap();
    let gala = Uuid::parse_str("5114d7ff-ea30-454b-945f-598e70039333").unwrap();
    let customer = "2510f99b-d015-442d-b063-3ff7568d7716";
    let venue = "2a9102a7-4abc-4a26-a1ae-7bda0f06c1fa";
    let lens = "464809ee-99b1-4079-9aec-70733a50defe";
    let media = "7c80122d-98ab-4708-8eab-47f996d9ede2";
    let vertical = "8274f398-321f-4337-8e15-6853c1ddb838";
    let expense_account = "78d11cc1-d398-454b-8c0d-c3ee21d23301";
    let cash = "e5d883e8-0a7c-4ec8-9b7c-a35617b4165c";
    let zero = "226c5de8-f018-4e30-8999-58e5448d20b9";
    let events = "badfc590-45a1-4d51-9347-f31dad02d3fa";
    let advertising = "a7e9a94c-baa8-4ad2-aada-972613bfb6c9";
    let labour = "1e5631ff-3bfc-4ce0-b170-8a45c0749274";
    let transport = "27191d46-fbc2-4994-9959-5242e3267a7e";
    sqlx::query(
        "DELETE FROM membership_verticals
         WHERE user_id = (SELECT id FROM users WHERE username = 'jobs.cost.check')",
    )
    .execute(&migrator)
    .await
    .unwrap();
    sqlx::query(
        "DELETE FROM company_memberships
         WHERE user_id = (SELECT id FROM users WHERE username = 'jobs.cost.check')",
    )
    .execute(&migrator)
    .await
    .unwrap();
    sqlx::query("DELETE FROM users WHERE username = 'jobs.cost.check'")
        .execute(&migrator)
        .await
        .unwrap();
    create_user(&migrator, "jobs.cost.check", "jobs-cost-check-pass", false)
        .await
        .unwrap();
    grant_membership(
        &migrator,
        "jobs.cost.check",
        "Zoom Project Summary Test",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    let app = app(test_config());
    let admin = sign_in(&app, "jobs.cost.check", "jobs-cost-check-pass").await;

    let line = |description: &str, price: &str| {
        json!({
            "description": description,
            "quantity": "1",
            "unit_price": price,
            "discount_kind": "amount",
            "discount_value": "0.000",
            "tax_code_id": zero,
            "account_id": expense_account,
            "classification": "expense",
            "recoverable": false
        })
    };
    let existing_venue: Option<Uuid> = sqlx::query_scalar(
        "SELECT id FROM direct_expenses
         WHERE company_id = $1 AND supplier_document_number = 'VENUE-HIRE-CHECK'",
    )
    .bind(company)
    .fetch_optional(&migrator)
    .await
    .unwrap();
    let venue_id = if let Some(id) = existing_venue {
        id.to_string()
    } else {
        let venue_hire = ok(
            &app,
            "POST",
            &format!("/companies/{company}/expenses"),
            &admin,
            Some(
                &json!({
                    "organization_id": venue,
                    "customer_organization_id": customer,
                    "vertical_id": vertical,
                    "settlement": "paid",
                    "expense_date": "2026-11-21",
                    "cash_account_id": cash,
                    "description": "Venue hire",
                    "supplier_document_number": "VENUE-HIRE-CHECK",
                    "category_id": null,
                    "lines": [line("Venue hire", "150.000")]
                })
                .to_string(),
            ),
        )
        .await;
        let venue_id = venue_hire["id"].as_str().unwrap().to_owned();
        assert!(venue_hire["category_id"].is_null(), "{venue_hire}");
        ok(
            &app,
            "PUT",
            &format!("/companies/{company}/job-links/direct_expense/{venue_id}"),
            &admin,
            Some(
                &json!({
                    "job_id": mit,
                    "classification": {
                        "activity_id": null,
                        "customer_organization_id": customer
                    }
                })
                .to_string(),
            ),
        )
        .await;
        issue_draft(
            &app,
            &admin,
            company,
            "expenses",
            &venue_id,
            &venue_hire["version"],
            "venue-hire-check-post",
        )
        .await;
        venue_id
    };

    let photography = ok(
        &app,
        "POST",
        &format!("/companies/{company}/bills"),
        &admin,
        Some(
            &json!({
                "organization_id": lens,
                "vertical_id": vertical,
                "bill_date": "2026-11-21",
                "supply_date": "2026-11-21",
                "due_date": "2026-11-21",
                "supplier_document_number": "PHOTO-CHECK",
                "description": "Photography",
                "category_id": advertising,
                "lines": [line("Photography", "80.000")]
            })
            .to_string(),
        ),
    )
    .await;
    let photo_id = photography["id"].as_str().unwrap();
    assert_eq!(
        photography["category_id"].as_str(),
        Some(advertising),
        "{photography}"
    );
    ok(
        &app,
        "PUT",
        &format!("/companies/{company}/job-links/supplier_bill/{photo_id}"),
        &admin,
        Some(
            &json!({
                "job_id": mit,
                "classification": {
                    "activity_id": null,
                    "customer_organization_id": customer
                }
            })
            .to_string(),
        ),
    )
    .await;
    issue_draft(
        &app,
        &admin,
        company,
        "bills",
        photo_id,
        &photography["version"],
        "photo-check-post",
    )
    .await;

    let documents = ok(
        &app,
        "GET",
        &format!("/companies/{company}/jobs/{mit}/documents?as_of=2026-11-21"),
        &admin,
        None,
    )
    .await;
    let mut seen = std::collections::HashMap::new();
    for document in documents["documents"].as_array().unwrap() {
        let id = document["document_id"].as_str().unwrap();
        if id == venue_id.as_str() || id == photo_id {
            assert_eq!(
                seen.insert(id.to_owned(), document.clone()),
                None,
                "cost listed twice: {document}"
            );
            assert_eq!(document["via"], "header", "{document}");
            assert_eq!(document["state"], "posted", "{document}");
        }
    }
    assert_eq!(
        seen[venue_id.as_str()]["cost"].as_str(),
        Some("150.000"),
        "{documents}"
    );
    assert_eq!(
        seen[photo_id]["cost"].as_str(),
        Some("80.000"),
        "{documents}"
    );
    let allocations: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM job_allocations
         WHERE company_id = $1 AND document_id = ANY($2) AND released_at IS NULL",
    )
    .bind(company)
    .bind(vec![
        Uuid::parse_str(venue_id.as_str()).unwrap(),
        Uuid::parse_str(photo_id).unwrap(),
    ])
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert_eq!(
        allocations, 0,
        "a header link must not also allocate the lines"
    );
    let blank: (Option<Uuid>, Option<Uuid>) =
        sqlx::query_as("SELECT activity_id, category_id FROM direct_expenses WHERE id = $1")
            .bind(Uuid::parse_str(venue_id.as_str()).unwrap())
            .fetch_one(&migrator)
            .await
            .unwrap();
    assert_eq!(blank, (None, None));

    let current = ok(
        &app,
        "GET",
        &format!("/companies/{company}/jobs/{gala}"),
        &admin,
        None,
    )
    .await;
    let saved = ok(
        &app,
        "PUT",
        &format!("/companies/{company}/jobs/{gala}"),
        &admin,
        Some(
            &json!({
                "version": current["job"]["version"],
                "code": current["job"]["code"],
                "name": current["job"]["name"],
                "vertical_id": current["job"]["vertical_id"],
                "organization_id": current["job"]["organization_id"],
                "stage": current["job"]["stage"],
                "notes": current["job"]["notes"],
                "default_activity_id": events,
                "default_expense_category_id": labour
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(
        saved["job"]["default_activity_id"].as_str(),
        Some(events),
        "{saved}"
    );
    assert_eq!(
        saved["job"]["default_expense_category_id"].as_str(),
        Some(labour),
        "{saved}"
    );
    let override_draft = ok(
        &app,
        "POST",
        &format!("/companies/{company}/expenses"),
        &admin,
        Some(
            &json!({
                "organization_id": venue,
                "customer_organization_id": customer,
                "vertical_id": vertical,
                "settlement": "paid",
                "expense_date": "2026-11-21",
                "cash_account_id": cash,
                "description": "Gala override",
                "supplier_document_number": "GALA-OVERRIDE-CHECK",
                "category_id": transport,
                "lines": [line("Gala override", "40.000")]
            })
            .to_string(),
        ),
    )
    .await;
    let override_id = override_draft["id"].as_str().unwrap();
    ok(
        &app,
        "PUT",
        &format!("/companies/{company}/job-links/direct_expense/{override_id}"),
        &admin,
        Some(
            &json!({
                "job_id": gala,
                "classification": {
                    "activity_id": events,
                    "customer_organization_id": customer
                }
            })
            .to_string(),
        ),
    )
    .await;
    let reopened = ok(
        &app,
        "GET",
        &format!("/companies/{company}/expenses/{override_id}"),
        &admin,
        None,
    )
    .await;
    let link = ok(
        &app,
        "GET",
        &format!("/companies/{company}/job-links/direct_expense/{override_id}"),
        &admin,
        None,
    )
    .await;
    let gala_id = gala.to_string();
    assert_eq!(
        reopened["category_id"].as_str(),
        Some(transport),
        "{reopened}"
    );
    assert_eq!(link["link"]["activity_id"].as_str(), Some(events), "{link}");
    assert_eq!(
        link["link"]["job_id"].as_str(),
        Some(gala_id.as_str()),
        "{link}"
    );
    assert_ne!(reopened["category_id"].as_str(), Some(labour));

    let ordinary = ok(
        &app,
        "POST",
        &format!("/companies/{company}/expenses"),
        &admin,
        Some(
            &json!({
                "organization_id": media,
                "vertical_id": vertical,
                "settlement": "paid",
                "expense_date": "2026-11-21",
                "cash_account_id": cash,
                "description": "Ordinary expense",
                "supplier_document_number": "ORDINARY-CHECK",
                "lines": [line("Ordinary expense", "25.000")]
            })
            .to_string(),
        ),
    )
    .await;
    let ordinary_id = ordinary["id"].as_str().unwrap();
    issue_draft(
        &app,
        &admin,
        company,
        "expenses",
        ordinary_id,
        &ordinary["version"],
        "ordinary-check-post",
    )
    .await;
    let ordinary_job: Option<Uuid> =
        sqlx::query_scalar("SELECT job_id FROM direct_expenses WHERE id = $1")
            .bind(Uuid::parse_str(ordinary_id).unwrap())
            .fetch_one(&migrator)
            .await
            .unwrap();
    assert_eq!(ordinary_job, None);
    let mit_again = ok(
        &app,
        "GET",
        &format!("/companies/{company}/jobs/{mit}/documents?as_of=2026-11-21"),
        &admin,
        None,
    )
    .await;
    assert!(
        !mit_again["documents"]
            .as_array()
            .unwrap()
            .iter()
            .any(|document| document["document_id"] == ordinary_id),
        "{mit_again}"
    );
}

#[tokio::test]
#[ignore = "requires the migrated zoom_accounting_test database"]
async fn project_dates_do_not_complete_the_project_and_late_bills_still_count() {
    let _gate = GATE.acquire().await.unwrap();
    let migrator = migrator_pool();
    reset(&migrator).await;
    create_user(&migrator, "jobs.admin", "jobs-admin-pass", false)
        .await
        .unwrap();
    create_company(&migrator, "Test Jobs Dates").await.unwrap();
    grant_membership(
        &migrator,
        "jobs.admin",
        "Test Jobs Dates",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    let app = app(test_config());
    let admin = sign_in(&app, "jobs.admin", "jobs-admin-pass").await;
    let company = company_id(&migrator, "Test Jobs Dates").await;
    let books = setup_books(&app, &admin, &migrator, company).await;

    let backwards = call(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        Some(&admin),
        Some(
            &json!({
                "name": "Backwards dates",
                "vertical_id": numbered_vertical(),
                "organization_id": books.customer,
                "stage": "in_progress",
                "start_date": "2026-04-01",
                "end_date": "2026-03-01"
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(
        backwards.0,
        StatusCode::UNPROCESSABLE_ENTITY,
        "{}",
        backwards.1
    );
    assert!(backwards.1.contains("job_dates"), "{}", backwards.1);

    let ongoing = ok(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        &admin,
        Some(
            &json!({
                "name": "Ongoing project",
                "vertical_id": numbered_vertical(),
                "organization_id": books.customer,
                "stage": "in_progress"
            })
            .to_string(),
        ),
    )
    .await;
    let ongoing_id = ongoing["job"]["id"].as_str().unwrap();
    let ongoing_code = ongoing["job"]["code"].as_str().unwrap();
    assert!(ongoing["job"]["start_date"].is_null(), "{ongoing}");
    assert!(ongoing["job"]["end_date"].is_null(), "{ongoing}");
    assert_eq!(ongoing["job"]["stage"], "in_progress");
    assert!(
        ongoing_code.contains("OPS-"),
        "the project number is assigned on save: {ongoing_code}"
    );

    let fixed = ok(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        &admin,
        Some(
            &json!({
                "name": "Fixed term project",
                "vertical_id": numbered_vertical(),
                "organization_id": books.customer,
                "stage": "in_progress",
                "start_date": "2026-01-01",
                "end_date": "2026-01-15"
            })
            .to_string(),
        ),
    )
    .await;
    let fixed_id = fixed["job"]["id"].as_str().unwrap().to_owned();
    assert_eq!(fixed["job"]["stage"], "in_progress", "{fixed}");
    assert_eq!(fixed["job"]["end_date"], "2026-01-15");
    let stored_end: Option<String> =
        sqlx::query_scalar("SELECT end_date::text FROM jobs WHERE id = $1")
            .bind(Uuid::parse_str(&fixed_id).unwrap())
            .fetch_one(&migrator)
            .await
            .unwrap();
    assert_eq!(stored_end.as_deref(), Some("2026-01-15"));
    let stored_blank: Option<String> =
        sqlx::query_scalar("SELECT start_date::text FROM jobs WHERE id = $1")
            .bind(Uuid::parse_str(ongoing_id).unwrap())
            .fetch_one(&migrator)
            .await
            .unwrap();
    assert_eq!(stored_blank, None);

    let active = ok(
        &app,
        "GET",
        &format!("/companies/{company}/jobs?stage=active&search=Jobs%20Customer"),
        &admin,
        None,
    )
    .await;
    let active_ids = job_ids(&active);
    assert!(active_ids.contains(&ongoing_id.to_owned()), "{active}");
    assert!(active_ids.contains(&fixed_id), "{active}");

    let completed = ok(
        &app,
        "PUT",
        &format!("/companies/{company}/jobs/{fixed_id}"),
        &admin,
        Some(
            &json!({
                "code": fixed["job"]["code"],
                "name": "Fixed term project",
                "vertical_id": numbered_vertical(),
                "organization_id": books.customer,
                "stage": "done",
                "start_date": "2026-01-01",
                "end_date": "2026-01-15",
                "version": fixed["job"]["version"]
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(completed["job"]["stage"], "done", "{completed}");
    assert_eq!(completed["job"]["end_date"], "2026-01-15");

    let still_active = ok(
        &app,
        "GET",
        &format!("/companies/{company}/jobs?stage=active"),
        &admin,
        None,
    )
    .await;
    let still_active_ids = job_ids(&still_active);
    assert!(
        still_active_ids.contains(&ongoing_id.to_owned()),
        "{still_active}"
    );
    assert!(!still_active_ids.contains(&fixed_id), "{still_active}");
    let found = ok(
        &app,
        "GET",
        &format!("/companies/{company}/jobs?stage=completed&search=Fixed%20term"),
        &admin,
        None,
    )
    .await;
    assert_eq!(job_ids(&found), vec![fixed_id.clone()], "{found}");
    let reopened = ok(
        &app,
        "GET",
        &format!("/companies/{company}/jobs/{fixed_id}/documents"),
        &admin,
        None,
    )
    .await;
    assert!(reopened["documents"].is_array(), "{reopened}");

    let bill = purchase(
        &app,
        &admin,
        company,
        &books,
        &books.supplier,
        "2026-02-01",
        "40.000",
        "expense",
        "LATE-BILL-1",
    )
    .await;
    let bill_id = bill["id"].as_str().unwrap();
    issue_draft(
        &app,
        &admin,
        company,
        "bills",
        bill_id,
        &bill["version"],
        "late-bill-post",
    )
    .await;
    let linked = link_whole(&app, &admin, company, &fixed_id, "supplier_bill", bill_id).await;
    assert_eq!(linked.0, StatusCode::OK, "{}", linked.1);
    assert!(linked.1.contains("allocation"), "{}", linked.1);

    let after = ok(
        &app,
        "GET",
        &format!("/companies/{company}/jobs/{fixed_id}"),
        &admin,
        None,
    )
    .await;
    assert_eq!(after["job"]["stage"], "done", "{after}");
    assert_eq!(after["profit"]["cost"], "40.000", "{after}");
    let period = ok(
        &app,
        "GET",
        &format!("/companies/{company}/jobs/{fixed_id}?from=2026-02-01&to=2026-02-28"),
        &admin,
        None,
    )
    .await;
    assert_eq!(period["profit"]["cost"], "40.000", "{period}");
    let before = ok(
        &app,
        "GET",
        &format!("/companies/{company}/jobs/{fixed_id}?from=2026-01-01&to=2026-01-31"),
        &admin,
        None,
    )
    .await;
    assert_eq!(before["profit"]["cost"], "0.000", "{before}");
    let lines = ok(
        &app,
        "GET",
        &format!("/companies/{company}/jobs/{fixed_id}/lines"),
        &admin,
        None,
    )
    .await;
    let line = lines["lines"]
        .as_array()
        .unwrap()
        .iter()
        .find(|line| line["document_id"] == bill_id)
        .unwrap_or_else(|| panic!("late bill missing from the project: {lines}"));
    assert_eq!(line["accounting_date"], "2026-02-01");
    assert_eq!(line["cost"], "40.000");
    let documents = ok(
        &app,
        "GET",
        &format!("/companies/{company}/jobs/{fixed_id}/documents"),
        &admin,
        None,
    )
    .await;
    assert!(
        documents["documents"]
            .as_array()
            .unwrap()
            .iter()
            .any(|document| document["document_id"] == bill_id),
        "{documents}"
    );

    let from_invoice = ok(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        &admin,
        Some(
            &json!({
                "name": "From the invoice",
                "vertical_id": numbered_vertical(),
                "organization_id": books.customer,
                "stage": "in_progress",
                "idempotency_key": "invoice-blank-dates"
            })
            .to_string(),
        ),
    )
    .await;
    let invoice_code = from_invoice["job"]["code"].as_str().unwrap();
    assert!(
        from_invoice["job"]["start_date"].is_null(),
        "{from_invoice}"
    );
    assert!(from_invoice["job"]["end_date"].is_null(), "{from_invoice}");
    assert_eq!(from_invoice["job"]["stage"], "in_progress");
    assert!(invoice_code.contains("OPS-"), "{invoice_code}");
    assert_ne!(invoice_code, ongoing_code);
}

#[tokio::test]
#[ignore = "requires the migrated zoom_accounting_test database"]
async fn project_windows_agree_across_every_view() {
    let _gate = GATE.acquire().await.unwrap();
    let migrator = migrator_pool();
    reset(&migrator).await;
    create_user(&migrator, "jobs.admin", "jobs-admin-pass", false)
        .await
        .unwrap();
    create_company(&migrator, "Test Jobs Windows")
        .await
        .unwrap();
    grant_membership(
        &migrator,
        "jobs.admin",
        "Test Jobs Windows",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    let app = app(test_config());
    let admin = sign_in(&app, "jobs.admin", "jobs-admin-pass").await;
    let company = company_id(&migrator, "Test Jobs Windows").await;
    let books = setup_books(&app, &admin, &migrator, company).await;
    ok(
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
    let get = |uri: String| {
        let app = app.clone();
        let admin = admin.clone();
        async move { ok(&app, "GET", &uri, &admin, None).await }
    };
    let new_job = |code: &'static str| {
        let app = app.clone();
        let admin = admin.clone();
        async move {
            ok(
                &app,
                "POST",
                &format!("/companies/{company}/jobs"),
                &admin,
                Some(&json!({"code": code, "name": code}).to_string()),
            )
            .await["job"]["id"]
                .as_str()
                .unwrap()
                .to_owned()
        }
    };
    let gala = new_job("WIN-GALA").await;

    // Revenue 3,000.000 in December 2025 and cost 1,000.000 in January 2026.
    let invoice = issue_lines(
        &app,
        &admin,
        company,
        &books,
        "2025-12-15",
        "win-revenue",
        &[("3000.000", &books.zero)],
    )
    .await;
    let invoice_id = invoice["id"].as_str().unwrap().to_owned();
    let linked = link_whole(&app, &admin, company, &gala, "sales_invoice", &invoice_id).await;
    assert_eq!(linked.0, StatusCode::OK, "{}", linked.1);
    let bill = purchase(
        &app,
        &admin,
        company,
        &books,
        &books.supplier,
        "2026-01-10",
        "1000.000",
        "expense",
        "WIN-BILL",
    )
    .await;
    let bill_id = bill["id"].as_str().unwrap().to_owned();
    issue_draft(
        &app,
        &admin,
        company,
        "bills",
        &bill_id,
        &bill["version"],
        "win-bill",
    )
    .await;
    let linked = link_whole(&app, &admin, company, &gala, "supplier_bill", &bill_id).await;
    assert_eq!(linked.0, StatusCode::OK, "{}", linked.1);
    // Collecting the invoice in January moves cash, not profit.
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/invoices/{invoice_id}/record-payment"),
        &admin,
        Some(
            &json!({
                "idempotency_key": "win-receipt",
                "receipt_date": "2026-01-20",
                "cash_account_id": books.cash,
                "amount": "3000.000",
                "allocations": [{"invoice_id": invoice_id, "amount": "3000.000"}]
            })
            .to_string(),
        ),
    )
    .await;

    let windows = [
        (
            "period December",
            "basis=period&from=2025-12-01&to=2025-12-31",
            "3000.000",
            "0.000",
            "3000.000",
        ),
        (
            "period January",
            "basis=period&from=2026-01-01&to=2026-01-31",
            "0.000",
            "1000.000",
            "-1000.000",
        ),
        (
            "as of December",
            "basis=as_of&as_of=2025-12-31",
            "3000.000",
            "0.000",
            "3000.000",
        ),
        (
            "lifetime",
            "basis=lifetime",
            "3000.000",
            "1000.000",
            "2000.000",
        ),
        (
            "inferred period",
            "from=2025-12-01&to=2026-01-31",
            "3000.000",
            "1000.000",
            "2000.000",
        ),
    ];
    for (label, query, revenue, cost, margin) in windows {
        let detail = get(format!("/companies/{company}/jobs/{gala}?{query}")).await;
        assert_eq!(detail["profit"]["revenue"], revenue, "{label}: {detail}");
        assert_eq!(detail["profit"]["cost"], cost, "{label}: {detail}");
        assert_eq!(detail["profit"]["margin"], margin, "{label}: {detail}");
        let lines = get(format!("/companies/{company}/jobs/{gala}/lines?{query}")).await;
        let sum = |side: &str, field: &str| {
            lines["lines"]
                .as_array()
                .unwrap()
                .iter()
                .filter(|line| line["side"] == side)
                .map(|line| millimes(&line[field]))
                .sum::<i64>()
        };
        assert_eq!(
            sum("revenue", "revenue"),
            millimes(&json!(revenue)),
            "{label}: {lines}"
        );
        assert_eq!(
            sum("cost", "cost"),
            millimes(&json!(cost)),
            "{label}: {lines}"
        );
        assert_eq!(lines["window"], detail["window"], "{label}");
        let documents = get(format!(
            "/companies/{company}/jobs/{gala}/documents?{query}"
        ))
        .await;
        let posted: i64 = documents["documents"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|row| !row["revenue"].is_null())
            .map(|row| millimes(&row["revenue"]) - millimes(&row["cost"]))
            .sum();
        assert_eq!(posted, millimes(&json!(margin)), "{label}: {documents}");
        let list = get(format!("/companies/{company}/jobs?{query}")).await;
        let listed = list["jobs"]
            .as_array()
            .unwrap()
            .iter()
            .find(|row| row["id"] == gala.as_str())
            .unwrap();
        assert_eq!(listed["margin"], margin, "{label}: {list}");
        let panel = get(format!(
            "/companies/{company}/invoices/{invoice_id}/project-summary?{query}"
        ))
        .await;
        assert_eq!(
            panel["projects"][0]["profit"]["margin"], margin,
            "{label}: {panel}"
        );
        assert_eq!(panel["window"], detail["window"], "{label}");
    }
    let lifetime = get(format!("/companies/{company}/jobs/{gala}")).await;
    assert_eq!(lifetime["window"]["basis"], "lifetime");
    assert_eq!(lifetime["profit"]["margin"], "2000.000");
    assert_eq!(lifetime["review"]["legacy"]["lines"], 0);
    let january = get(format!(
        "/companies/{company}/jobs/{gala}?basis=period&from=2026-01-01&to=2026-01-31"
    ))
    .await;
    assert_eq!(january["cash"]["as_of"], "2026-01-31");
    assert_eq!(january["cash"]["sales"]["settled"], "3000.000", "{january}");
    let december = get(format!(
        "/companies/{company}/jobs/{gala}?basis=period&from=2025-12-01&to=2025-12-31"
    ))
    .await;
    assert_eq!(december["cash"]["sales"]["settled"], "0.000", "{december}");
    for (query, message) in [
        ("basis=period&from=2026-01-01", "start date and an end date"),
        (
            "basis=lifetime&as_of=2026-01-31",
            "Lifetime figures have no dates",
        ),
        (
            "basis=as_of&from=2026-01-01&to=2026-01-31",
            "As of takes one date",
        ),
        (
            "basis=period&from=2026-01-31&to=2026-01-01",
            "start date cannot be after",
        ),
        ("basis=weekly", "Choose Lifetime, As of, or Period"),
    ] {
        let refused = call(
            &app,
            "GET",
            &format!("/companies/{company}/jobs/{gala}?{query}"),
            Some(&admin),
            None,
        )
        .await;
        assert_eq!(
            refused.0,
            StatusCode::UNPROCESSABLE_ENTITY,
            "{query}: {}",
            refused.1
        );
        assert!(refused.1.contains(message), "{query}: {}", refused.1);
    }

    // Business Results for the same project and dates.
    for (from, to, income, costs) in [
        ("2025-12-01", "2025-12-31", "3000.000", "0.000"),
        ("2026-01-01", "2026-01-31", "0.000", "1000.000"),
        ("2025-12-01", "2026-01-31", "3000.000", "1000.000"),
    ] {
        let report = results_query(
            &app,
            &admin,
            company,
            &format!("job_id={gala}&from={from}&to={to}&export=true"),
        )
        .await;
        assert_eq!(
            report["summary"]["posted_income"], income,
            "{from}: {report}"
        );
        assert_eq!(report["summary"]["posted_costs"], costs, "{from}: {report}");
        let rows = |name: &str| -> i64 {
            report[name]
                .as_array()
                .unwrap()
                .iter()
                .map(|row| millimes(&row["amount"]))
                .sum()
        };
        assert_eq!(rows("income"), millimes(&json!(income)), "{from}: {report}");
        assert_eq!(
            rows("expenses"),
            millimes(&json!(costs)),
            "{from}: {report}"
        );
    }

    // One line split three ways at 33.333 percent leaves one fils unallocated.
    let split_jobs = [
        new_job("WIN-A").await,
        new_job("WIN-B").await,
        new_job("WIN-C").await,
    ];
    let split = issue_lines(
        &app,
        &admin,
        company,
        &books,
        "2026-02-05",
        "win-split",
        &[("10.000", &books.zero)],
    )
    .await;
    let split_id = split["id"].as_str().unwrap();
    let source = get(format!(
        "/companies/{company}/job-sources/sales_invoice/{split_id}"
    ))
    .await;
    let split_line = source["lines"][0]["source_line_id"]
        .as_str()
        .unwrap()
        .to_owned();
    for job in &split_jobs {
        allocate(
            &app,
            &admin,
            company,
            job,
            "invoice_line",
            &split_line,
            "33.333",
        )
        .await;
    }
    let february = "basis=period&from=2026-02-01&to=2026-02-28";
    let list = get(format!("/companies/{company}/jobs?{february}")).await;
    let shares: i64 = list["jobs"]
        .as_array()
        .unwrap()
        .iter()
        .map(|row| millimes(&row["revenue"]))
        .sum();
    assert_eq!(shares, 9_999, "{list}");
    assert_eq!(list["unallocated"]["revenue"], "0.001", "{list}");
    for job in &split_jobs {
        let detail = get(format!("/companies/{company}/jobs/{job}?{february}")).await;
        assert_eq!(detail["profit"]["revenue"], "3.333", "{detail}");
        let report = results_query(
            &app,
            &admin,
            company,
            &format!("job_id={job}&from=2026-02-01&to=2026-02-28"),
        )
        .await;
        assert_eq!(report["summary"]["posted_income"], "3.333", "{report}");
        println!(
            "FIGURE split residual: jobs list unallocated {} | business results unallocated {}",
            list["unallocated"]["revenue"], report["summary"]["unallocated_income"]
        );
    }

    // Policy figures on one project: a capital purchase, a cost with VAT
    // that cannot be reclaimed, and that cost reversed later.
    let policy = new_job("WIN-POLICY").await;
    let capital = purchase(
        &app,
        &admin,
        company,
        &books,
        &books.supplier,
        "2026-03-05",
        "500.000",
        "asset",
        "WIN-CAPITAL",
    )
    .await;
    let capital_id = capital["id"].as_str().unwrap().to_owned();
    issue_draft(
        &app,
        &admin,
        company,
        "bills",
        &capital_id,
        &capital["version"],
        "win-capital",
    )
    .await;
    let linked = link_whole(&app, &admin, company, &policy, "supplier_bill", &capital_id).await;
    assert_eq!(linked.0, StatusCode::OK, "{}", linked.1);
    let blocked = ok(
        &app,
        "POST",
        &format!("/companies/{company}/bills"),
        &admin,
        Some(&bill_body(
            &books.supplier,
            "2026-03-10",
            &books.standard,
            &books.expense,
            false,
            "100.000",
        )),
    )
    .await;
    let blocked_id = blocked["id"].as_str().unwrap().to_owned();
    issue_draft(
        &app,
        &admin,
        company,
        "bills",
        &blocked_id,
        &blocked["version"],
        "win-blocked",
    )
    .await;
    let linked = link_whole(&app, &admin, company, &policy, "supplier_bill", &blocked_id).await;
    assert_eq!(linked.0, StatusCode::OK, "{}", linked.1);
    let expense = ok(
        &app,
        "POST",
        &format!("/companies/{company}/expenses"),
        &admin,
        Some(
            &json!({
                "organization_id": books.supplier,
                "vertical_id": numbered_vertical(),
                "settlement": "paid",
                "expense_date": "2026-03-12",
                "cash_account_id": books.cash,
                "description": "Venue deposit",
                "lines": [{
                    "description": "Venue deposit",
                    "quantity": "1",
                    "unit_price": "40.000",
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
    let expense_id = expense["id"].as_str().unwrap().to_owned();
    issue_draft(
        &app,
        &admin,
        company,
        "expenses",
        &expense_id,
        &expense["version"],
        "win-expense",
    )
    .await;
    let linked = link_whole(
        &app,
        &admin,
        company,
        &policy,
        "direct_expense",
        &expense_id,
    )
    .await;
    assert_eq!(linked.0, StatusCode::OK, "{}", linked.1);
    let reversed = ok(
        &app,
        "POST",
        &format!("/companies/{company}/record-actions"),
        &admin,
        Some(
            &json!({
                "kind": "direct_expense",
                "ids": [expense_id],
                "action": "reverse",
                "reason": "Deposit returned",
                "accounting_date": "2026-03-20",
                "idempotency_key": "win-expense-reverse"
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(reversed["results"][0]["status"], "done", "{reversed}");
    for (from, to, job_cost, report_cost, capital) in [
        ("2026-03-01", "2026-03-15", "650.000", "150.000", "500.000"),
        ("2026-03-16", "2026-03-31", "-40.000", "-40.000", "0.000"),
        ("2026-03-01", "2026-03-31", "610.000", "110.000", "500.000"),
    ] {
        let detail = get(format!(
            "/companies/{company}/jobs/{policy}?basis=period&from={from}&to={to}"
        ))
        .await;
        let report = results_query(
            &app,
            &admin,
            company,
            &format!("job_id={policy}&from={from}&to={to}&export=true"),
        )
        .await;
        println!(
            "FIGURE policy {from}..{to}: job cost {} | business results cost {} capital {}",
            detail["profit"]["cost"],
            report["summary"]["posted_costs"],
            report["summary"]["capital_excluded"]
        );
        assert_eq!(detail["profit"]["cost"], job_cost, "{from}: {detail}");
        assert_eq!(
            report["summary"]["posted_costs"], report_cost,
            "{from}: {report}"
        );
        assert_eq!(
            report["summary"]["capital_excluded"], capital,
            "{from}: {report}"
        );
    }
}

#[tokio::test]
#[ignore = "requires the migrated zoom_accounting_test database"]
async fn project_reports_match_business_results_and_keep_clients_apart() {
    let _gate = GATE.acquire().await.unwrap();
    let migrator = migrator_pool();
    reset(&migrator).await;
    for (user, password) in [
        ("jobs.admin", "jobs-admin-pass"),
        ("jobs.viewer", "jobs-viewer-pass"),
        ("jobs.limited", "jobs-limited-pass"),
        ("jobs.outsider", "jobs-outsider-pass"),
    ] {
        create_user(&migrator, user, password, false).await.unwrap();
    }
    create_company(&migrator, "Test Jobs Reports")
        .await
        .unwrap();
    create_company(&migrator, "Test Jobs Reports Elsewhere")
        .await
        .unwrap();
    for (user, company, role) in [
        ("jobs.admin", "Test Jobs Reports", "company_administrator"),
        ("jobs.viewer", "Test Jobs Reports", "viewer"),
        (
            "jobs.outsider",
            "Test Jobs Reports Elsewhere",
            "company_administrator",
        ),
    ] {
        grant_membership(&migrator, user, company, role, &VerticalGrant::All)
            .await
            .unwrap();
    }
    let app = app(test_config());
    let admin = sign_in(&app, "jobs.admin", "jobs-admin-pass").await;
    let company = company_id(&migrator, "Test Jobs Reports").await;
    let books = setup_books(&app, &admin, &migrator, company).await;
    sqlx::query(
        "INSERT INTO business_verticals (company_id, code, name) VALUES ($1, 'OTH', 'Other line')",
    )
    .bind(company)
    .execute(&migrator)
    .await
    .unwrap();
    grant_membership(
        &migrator,
        "jobs.limited",
        "Test Jobs Reports",
        "accountant",
        &VerticalGrant::Selected(vec!["OTH".to_owned()]),
    )
    .await
    .unwrap();
    let viewer = sign_in(&app, "jobs.viewer", "jobs-viewer-pass").await;
    let limited = sign_in(&app, "jobs.limited", "jobs-limited-pass").await;
    let outsider = sign_in(&app, "jobs.outsider", "jobs-outsider-pass").await;
    let new_party = |name: &'static str| {
        let app = app.clone();
        let admin = admin.clone();
        async move {
            ok(
                &app,
                "POST",
                &format!("/companies/{company}/organizations"),
                &admin,
                Some(&party(name, true, false)),
            )
            .await["id"]
                .as_str()
                .unwrap()
                .to_owned()
        }
    };
    let second = new_party("Second Client").await;
    let third = new_party("Third Party").await;
    let new_job = |code: &'static str, customer: Option<String>| {
        let app = app.clone();
        let admin = admin.clone();
        async move {
            ok(
                &app,
                "POST",
                &format!("/companies/{company}/jobs"),
                &admin,
                Some(
                    &json!({
                        "code": code,
                        "name": format!("{code} project"),
                        "vertical_id": numbered_vertical(),
                        "organization_id": customer,
                        "notes": "INTERNAL-NOTE-DO-NOT-PRINT",
                    })
                    .to_string(),
                ),
            )
            .await["job"]["id"]
                .as_str()
                .unwrap()
                .to_owned()
        }
    };
    let mit = new_job("MIT", None).await;
    let other = new_job("OTR", Some(books.customer.clone())).await;
    let cap = new_job("CAP", None).await;
    let paged = new_job("PGE", None).await;
    let empty = new_job("EMP", Some(books.customer.clone())).await;

    let invoice = |customer: String,
                   date: &'static str,
                   key: &'static str,
                   prices: Vec<&'static str>| {
        let app = app.clone();
        let admin = admin.clone();
        let revenue = books.revenue.clone();
        let zero = books.zero.clone();
        async move {
            let lines: Vec<Value> = prices
                .iter()
                .map(|price| {
                    json!({
                        "description": format!("{key} {price}"),
                        "quantity": "1",
                        "unit_price": price,
                        "discount_kind": "amount",
                        "discount_value": "0.000",
                        "tax_code_id": zero,
                        "revenue_account_id": revenue
                    })
                })
                .collect();
            let created = ok(
                &app,
                "POST",
                &format!("/companies/{company}/invoices"),
                &admin,
                Some(
                    &json!({
                        "organization_id": customer,
                        "vertical_id": numbered_vertical(),
                        "document_date": date,
                        "secondary_date": date,
                        "reference": key,
                        "description": format!("{key} services"),
                        "operation_reference": key,
                        "lines": lines
                    })
                    .to_string(),
                ),
            )
            .await;
            ok(
                &app,
                "POST",
                &format!(
                    "/companies/{company}/invoices/{}/issue",
                    created["id"].as_str().unwrap()
                ),
                &admin,
                Some(&json!({"version": created["version"], "idempotency_key": key}).to_string()),
            )
            .await
        }
    };
    let id_of = |value: &Value| {
        value["id"]
            .as_str()
            .or_else(|| value["invoice"]["id"].as_str())
            .unwrap()
            .to_owned()
    };
    let number_of = |pool: PgPool, table: &'static str, id: String| async move {
        sqlx::query_scalar::<_, String>(sqlx::AssertSqlSafe(format!(
            "SELECT document_number FROM {table} WHERE id = $1::uuid"
        )))
        .bind(id)
        .fetch_one(&pool)
        .await
        .unwrap()
    };

    // MIT: two clients, one invoice split with OTR.
    let inv_b = id_of(&invoice(second.clone(), "2026-02-20", "rep-inv-b", vec!["1000.000"]).await);
    let inv_a = id_of(
        &invoice(
            books.customer.clone(),
            "2026-03-05",
            "rep-inv-a",
            vec!["1400.000"],
        )
        .await,
    );
    let inv_c = id_of(
        &invoice(
            books.customer.clone(),
            "2026-03-08",
            "rep-inv-c",
            vec!["600.000", "400.000"],
        )
        .await,
    );
    for (document, job) in [(&inv_b, &mit), (&inv_a, &mit)] {
        let linked = link_whole(&app, &admin, company, job, "sales_invoice", document).await;
        assert_eq!(linked.0, StatusCode::OK, "{}", linked.1);
    }
    let split_lines: Vec<String> = sqlx::query_scalar(
        "SELECT id::text FROM sales_invoice_lines WHERE invoice_id = $1::uuid ORDER BY line_number",
    )
    .bind(&inv_c)
    .fetch_all(&migrator)
    .await
    .unwrap();
    allocate(
        &app,
        &admin,
        company,
        &mit,
        "invoice_line",
        &split_lines[0],
        "100",
    )
    .await;
    allocate(
        &app,
        &admin,
        company,
        &other,
        "invoice_line",
        &split_lines[1],
        "100",
    )
    .await;

    let create_bill = |body: String| {
        let app = app.clone();
        let admin = admin.clone();
        async move {
            ok(
                &app,
                "POST",
                &format!("/companies/{company}/bills"),
                &admin,
                Some(&body),
            )
            .await
        }
    };
    let post_bill = |bill: Value, key: &'static str, job: String| {
        let app = app.clone();
        let admin = admin.clone();
        async move {
            let id = bill["id"].as_str().unwrap().to_owned();
            issue_draft(&app, &admin, company, "bills", &id, &bill["version"], key).await;
            let linked = link_whole(&app, &admin, company, &job, "supplier_bill", &id).await;
            assert_eq!(linked.0, StatusCode::OK, "{}", linked.1);
            id
        }
    };
    let post_expense =
        |date: &'static str, price: &'static str, tax: String, key: &'static str, job: String| {
            let app = app.clone();
            let admin = admin.clone();
            let cash = books.cash.clone();
            let expense_account = books.expense.clone();
            let supplier = books.supplier.clone();
            async move {
                let expense = ok(
                    &app,
                    "POST",
                    &format!("/companies/{company}/expenses"),
                    &admin,
                    Some(
                        &json!({
                            "organization_id": supplier,
                            "vertical_id": numbered_vertical(),
                            "settlement": "paid",
                            "expense_date": date,
                            "cash_account_id": cash,
                            "description": key,
                            "idempotency_key": key,
                            "lines": [{
                                "description": key,
                                "quantity": "1",
                                "unit_price": price,
                                "discount_kind": "amount",
                                "discount_value": "0.000",
                                "tax_code_id": tax,
                                "account_id": expense_account,
                                "classification": "expense",
                                "recoverable": false
                            }]
                        })
                        .to_string(),
                    ),
                )
                .await;
                let id = expense["id"].as_str().unwrap().to_owned();
                issue_draft(
                    &app,
                    &admin,
                    company,
                    "expenses",
                    &id,
                    &expense["version"],
                    &format!("{key}-post"),
                )
                .await;
                let linked = link_whole(&app, &admin, company, &job, "direct_expense", &id).await;
                assert_eq!(linked.0, StatusCode::OK, "{}", linked.1);
                id
            }
        };
    // MIT costs: 700 plain, 200 + 20 VAT not recoverable, 80 + 8 VAT recoverable.
    let bill_700 = purchase(
        &app,
        &admin,
        company,
        &books,
        &books.supplier,
        "2026-03-03",
        "700.000",
        "expense",
        "REP-700",
    )
    .await;
    post_bill(bill_700, "rep-bill-700", mit.clone()).await;
    post_expense(
        "2026-03-04",
        "200.000",
        books.standard.clone(),
        "rep-expense-vat",
        mit.clone(),
    )
    .await;
    post_bill(
        create_bill(bill_body(
            &books.supplier,
            "2026-03-06",
            &books.standard,
            &books.expense,
            true,
            "80.000",
        ))
        .await,
        "rep-bill-80",
        mit.clone(),
    )
    .await;
    // CAP: 100 and 10 operating, 500 asset, a 40 deposit reversed later in March.
    post_expense(
        "2026-03-02",
        "100.000",
        books.zero.clone(),
        "rep-cap-100",
        cap.clone(),
    )
    .await;
    let bill_10 = purchase(
        &app,
        &admin,
        company,
        &books,
        &books.supplier,
        "2026-03-03",
        "10.000",
        "expense",
        "REP-CAP-10",
    )
    .await;
    post_bill(bill_10, "rep-cap-10", cap.clone()).await;
    let asset = purchase(
        &app,
        &admin,
        company,
        &books,
        &books.supplier,
        "2026-03-06",
        "500.000",
        "asset",
        "REP-CAP-500",
    )
    .await;
    post_bill(asset, "rep-cap-500", cap.clone()).await;
    let deposit = post_expense(
        "2026-03-12",
        "40.000",
        books.zero.clone(),
        "rep-cap-deposit",
        cap.clone(),
    )
    .await;
    let reversed = ok(
        &app,
        "POST",
        &format!("/companies/{company}/record-actions"),
        &admin,
        Some(
            &json!({
                "kind": "direct_expense",
                "ids": [deposit],
                "action": "reverse",
                "reason": "Deposit returned",
                "accounting_date": "2026-03-20",
                "idempotency_key": "rep-cap-deposit-reverse"
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(reversed["results"][0]["status"], "done", "{reversed}");
    // PGE: one bill with 30 lines, more than one preview page.
    let many: Vec<Value> = (1..=30)
        .map(|line| {
            json!({
                "description": format!("Page line {line:02}"),
                "quantity": "1",
                "unit_price": "1.000",
                "discount_kind": "amount",
                "discount_value": "0.000",
                "tax_code_id": books.zero,
                "account_id": books.expense,
                "classification": "expense",
                "recoverable": false
            })
        })
        .collect();
    post_bill(
        create_bill(
            json!({
                "organization_id": books.supplier,
                "vertical_id": numbered_vertical(),
                "bill_date": "2026-03-09",
                "supply_date": "2026-03-09",
                "due_date": "2026-03-09",
                "supplier_document_number": "REP-PAGE",
                "description": "Thirty lines",
                "lines": many
            })
            .to_string(),
        )
        .await,
        "rep-page",
        paged.clone(),
    )
    .await;

    // Settlements: a part payment across periods, a reversed receipt, and one
    // receipt covering two invoices and two projects; then a credit note.
    let receipt = |customer: String,
                   date: &'static str,
                   key: &'static str,
                   amount: &'static str,
                   allocations: Value| {
        let app = app.clone();
        let admin = admin.clone();
        let cash = books.cash.clone();
        async move {
            ok(
                &app,
                "POST",
                &format!("/companies/{company}/receipts"),
                &admin,
                Some(
                    &json!({
                        "idempotency_key": key,
                        "organization_id": customer,
                        "vertical_id": numbered_vertical(),
                        "receipt_date": date,
                        "cash_account_id": cash,
                        "amount": amount,
                        "reference": key,
                        "description": "INTERNAL-RECEIPT-MEMO",
                        "allocations": allocations
                    })
                    .to_string(),
                ),
            )
            .await
        }
    };
    let rb = receipt(
        second.clone(),
        "2026-03-15",
        "rep-rb-400",
        "400.000",
        json!([{"invoice_id": inv_b, "amount": "400.000"}]),
    )
    .await;
    let r1 = receipt(
        books.customer.clone(),
        "2026-03-10",
        "rep-r1-200",
        "200.000",
        json!([{"invoice_id": inv_c, "amount": "200.000"}]),
    )
    .await;
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/receipts/{}/reverse", r1["id"].as_str().unwrap()),
        &admin,
        Some(&json!({"idempotency_key": "rep-r1-reverse", "reversal_date": "2026-03-25", "reason": "Cheque returned"}).to_string()),
    )
    .await;
    receipt(
        books.customer.clone(),
        "2026-03-28",
        "rep-r2-1300",
        "1300.000",
        json!([{"invoice_id": inv_a, "amount": "1000.000"}, {"invoice_id": inv_c, "amount": "300.000"}]),
    )
    .await;
    let credit = ok(
        &app,
        "POST",
        &format!("/companies/{company}/customer-corrections"),
        &admin,
        Some(
            &json!({
                "idempotency_key": "rep-credit-line-two",
                "source_id": inv_c,
                "kind": "credit",
                "correction_date": "2026-03-30",
                "reference": "rep-credit",
                "description": "Returned items",
                "lines": [{"line_number": 2, "basis": "quantity", "quantity": "1", "net_amount": null}]
            })
            .to_string(),
        ),
    )
    .await;
    let inv_a_no = number_of(migrator.clone(), "sales_invoices", inv_a.clone()).await;
    let inv_b_no = number_of(migrator.clone(), "sales_invoices", inv_b.clone()).await;
    let inv_c_no = number_of(migrator.clone(), "sales_invoices", inv_c.clone()).await;
    let rb_no = number_of(
        migrator.clone(),
        "customer_receipts",
        rb["id"].as_str().unwrap().to_owned(),
    )
    .await;
    let credit_no = number_of(migrator.clone(), "customer_corrections", id_of(&credit)).await;

    let base = |job: &str| format!("/companies/{company}/jobs/{job}/reports");
    let sum = |rows: &Value, key: &str| -> i64 {
        rows.as_array()
            .unwrap()
            .iter()
            .map(|row| millimes(&row[key]))
            .sum()
    };

    // 1. MIT: preview, the full export, and Business Results agree.
    let range = "from=2026-01-01&to=2026-03-31";
    let preview = ok(
        &app,
        "GET",
        &format!("{}/internal?{range}", base(&mit)),
        &admin,
        None,
    )
    .await;
    let export = ok(
        &app,
        "GET",
        &format!("{}/internal?{range}&export=true", base(&mit)),
        &admin,
        None,
    )
    .await;
    let results = results_query(
        &app,
        &admin,
        company,
        &format!("job_id={mit}&{range}&export=true"),
    )
    .await;
    println!("MIT summary {}", preview["summary"]);
    assert_eq!(preview["summary"]["posted_income"], "3000.000", "{preview}");
    assert_eq!(
        preview["summary"]["operating_expenses"], "1000.000",
        "{preview}"
    );
    assert_eq!(
        preview["summary"]["operating_profit"], "2000.000",
        "{preview}"
    );
    assert_eq!(preview["summary"]["margin"], "66.67", "{preview}");
    assert_eq!(
        preview["summary"]["capital_purchases"], "0.000",
        "{preview}"
    );
    assert_eq!(preview["summary"], export["summary"]);
    assert_eq!(
        results["summary"]["posted_income"],
        preview["summary"]["posted_income"]
    );
    assert_eq!(
        results["summary"]["posted_costs"],
        preview["summary"]["operating_expenses"]
    );
    assert_eq!(
        results["summary"]["cash_received"],
        preview["summary"]["cash_received"]
    );
    assert_eq!(
        results["summary"]["cash_paid"],
        preview["summary"]["cash_paid"]
    );
    assert_eq!(
        results["summary"]["customer_outstanding"],
        preview["summary"]["receivables_outstanding"]
    );
    assert_eq!(
        results["summary"]["supplier_outstanding"],
        preview["summary"]["payables_outstanding"]
    );
    assert_eq!(
        sum(&export["sections"]["income"]["rows"], "amount"),
        3_000_000
    );
    assert_eq!(
        sum(&export["sections"]["expenses"]["rows"], "amount"),
        1_000_000
    );
    assert_eq!(sum(&export["expense_categories"], "amount"), 1_000_000);
    let split_sum = |section: &str, field: &str, value: &str| -> i64 {
        export["sections"][section]["rows"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|row| row[field] == value)
            .map(|row| millimes(&row["amount"]))
            .sum()
    };
    assert_eq!(
        split_sum("cash", "direction", "received"),
        millimes(&export["summary"]["cash_received"])
    );
    assert_eq!(
        split_sum("cash", "direction", "paid"),
        millimes(&export["summary"]["cash_paid"])
    );
    assert_eq!(
        split_sum("outstanding", "side", "customer"),
        millimes(&export["summary"]["receivables_outstanding"])
    );
    assert_eq!(
        split_sum("outstanding", "side", "supplier"),
        millimes(&export["summary"]["payables_outstanding"])
    );
    assert_eq!(
        export["sections"]["income"]["rows"]
            .as_array()
            .unwrap()
            .len() as i64,
        export["sections"]["income"]["total_rows"].as_i64().unwrap()
    );
    let vat_expense = export["sections"]["expenses"]["rows"]
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["description"] == "rep-expense-vat")
        .unwrap()
        .clone();
    assert_eq!(
        vat_expense["amount"], "220.000",
        "non-recoverable VAT stays in cost"
    );
    assert_eq!(vat_expense["party_name"], "Jobs Supplier");
    let full = ok(
        &app,
        "GET",
        &format!("{}/internal?to=2026-03-31", base(&mit)),
        &admin,
        None,
    )
    .await;
    assert_eq!(full["period"]["basis"], "full");
    assert_eq!(full["summary"]["posted_income"], "3000.000");

    // 2. March capital case with the deposit and its reversal on their dates.
    let march = ok(
        &app,
        "GET",
        &format!(
            "{}/internal?from=2026-03-01&to=2026-03-31&export=true",
            base(&cap)
        ),
        &admin,
        None,
    )
    .await;
    assert_eq!(march["summary"]["operating_expenses"], "110.000", "{march}");
    assert_eq!(march["summary"]["capital_purchases"], "500.000", "{march}");
    let cap_rows = march["sections"]["expenses"]["rows"].as_array().unwrap();
    assert!(
        cap_rows
            .iter()
            .any(|row| row["accounting_date"] == "2026-03-12" && row["amount"] == "40.000"),
        "{march}"
    );
    assert!(
        cap_rows
            .iter()
            .any(|row| row["accounting_date"] == "2026-03-20"
                && row["amount"] == "-40.000"
                && row["description"]
                    .as_str()
                    .unwrap()
                    .starts_with("Reversal: ")),
        "{march}"
    );
    let capital_rows = march["sections"]["capital"]["rows"].as_array().unwrap();
    assert_eq!(capital_rows.len(), 1);
    assert_eq!(capital_rows[0]["amount"], "500.000");
    assert_eq!(capital_rows[0]["accounting_date"], "2026-03-06");
    for (from, to, cost) in [
        ("2026-03-01", "2026-03-15", "150.000"),
        ("2026-03-16", "2026-03-31", "-40.000"),
    ] {
        let half = ok(
            &app,
            "GET",
            &format!("{}/internal?from={from}&to={to}", base(&cap)),
            &admin,
            None,
        )
        .await;
        assert_eq!(half["summary"]["operating_expenses"], cost, "{from}");
    }

    // 3. Partial payment across periods on the second client's statement.
    let statement = |job: String, client: Option<String>, query: &'static str| {
        let app = app.clone();
        let admin = admin.clone();
        async move {
            let client = client
                .map(|id| format!("organization_id={id}&"))
                .unwrap_or_default();
            call(
                &app,
                "GET",
                &format!(
                    "/companies/{company}/jobs/{job}/reports/client-statement?{client}{query}"
                ),
                Some(&admin),
                None,
            )
            .await
        }
    };
    let (status, body) = statement(
        mit.clone(),
        Some(second.clone()),
        "from=2026-03-01&to=2026-03-31",
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let march_second: Value = serde_json::from_str(&body).unwrap();
    assert_eq!(
        march_second["opening_balance"], "1000.000",
        "{march_second}"
    );
    assert_eq!(
        march_second["lines"].as_array().unwrap().len(),
        1,
        "{march_second}"
    );
    assert_eq!(march_second["lines"][0]["credit"], "400.000");
    assert_eq!(march_second["lines"][0]["reference"], rb_no.as_str());
    assert_eq!(march_second["closing_balance"], "600.000");
    assert_eq!(march_second["closing_status"], "amount_due");

    // 4. Isolation: two clients on MIT, two projects for the first client.
    let clients = ok(
        &app,
        "GET",
        &format!("{}/clients", base(&mit)),
        &admin,
        None,
    )
    .await;
    let names: Vec<&str> = clients["clients"]
        .as_array()
        .unwrap()
        .iter()
        .map(|row| row["name"].as_str().unwrap())
        .collect();
    assert_eq!(names, vec!["Jobs Customer", "Second Client"], "{clients}");
    assert!(clients["default_organization_id"].is_null());
    let (status, body) = statement(mit.clone(), None, "to=2026-03-31").await;
    assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY, "{body}");
    assert!(body.contains("client_required"), "{body}");
    let (status, _) = statement(mit.clone(), Some(third.clone()), "to=2026-03-31").await;
    assert_eq!(status, StatusCode::NOT_FOUND);
    let (status, body) =
        statement(mit.clone(), Some(books.customer.clone()), "to=2026-03-31").await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let mit_first: Value = serde_json::from_str(&body).unwrap();
    println!("MIT first client statement {mit_first}");
    let keys: Vec<&str> = mit_first
        .as_object()
        .unwrap()
        .keys()
        .map(String::as_str)
        .collect();
    assert_eq!(
        keys,
        vec![
            "client",
            "closing_amount",
            "closing_balance",
            "closing_label",
            "closing_status",
            "currency",
            "document",
            "footnotes",
            "issuer",
            "lines",
            "opening_balance",
            "other_currencies",
            "period",
            "project",
            "title",
            "total_charges",
            "total_credits",
        ]
    );
    for hidden in [
        "Jobs Supplier",
        "Second Client",
        "INTERNAL-NOTE",
        "INTERNAL-RECEIPT-MEMO",
        "cost",
        "profit",
        "margin",
        "supplier",
        inv_b_no.as_str(),
        credit_no.as_str(),
    ] {
        assert!(!body.contains(hidden), "{hidden} leaked into {body}");
    }
    let lines = mit_first["lines"].as_array().unwrap();
    let movements: Vec<(String, String, String)> = lines
        .iter()
        .map(|line| {
            (
                line["reference"].as_str().unwrap().to_owned(),
                line["charge"].as_str().unwrap().to_owned(),
                line["credit"].as_str().unwrap().to_owned(),
            )
        })
        .collect();
    assert_eq!(
        movements[0],
        (inv_a_no.clone(), "1400.000".to_owned(), String::new())
    );
    assert_eq!(
        movements[1],
        (inv_c_no.clone(), "600.000".to_owned(), String::new())
    );
    assert!(
        lines[1]["description"]
            .as_str()
            .unwrap()
            .contains("MIT share")
    );
    assert_eq!(lines.len(), 6, "{mit_first}");
    assert_eq!(movements[2].2, "120.000");
    assert_eq!(movements[3].1, "120.000");
    assert!(
        lines[3]["description"]
            .as_str()
            .unwrap()
            .starts_with("Payment reversed")
    );
    assert_eq!(mit_first["total_charges"], "2120.000");
    assert_eq!(mit_first["total_credits"], "1300.000");
    assert_eq!(mit_first["closing_balance"], "820.000");
    assert_eq!(lines.last().unwrap()["balance"], "820.000");
    assert_eq!(mit_first["issuer"]["legal_name"], "Test Jobs Reports");
    let other_clients = ok(
        &app,
        "GET",
        &format!("{}/clients", base(&other)),
        &admin,
        None,
    )
    .await;
    assert_eq!(
        other_clients["default_organization_id"],
        books.customer.as_str()
    );
    let (status, body) = statement(other.clone(), None, "to=2026-03-31").await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let other_first: Value = serde_json::from_str(&body).unwrap();
    println!("OTR statement {other_first}");
    assert!(!body.contains(inv_a_no.as_str()), "{body}");
    assert!(body.contains(credit_no.as_str()), "{body}");
    assert_eq!(other_first["closing_balance"], "-120.000", "{other_first}");
    assert_eq!(other_first["closing_status"], "credit_balance");
    assert_eq!(other_first["closing_amount"], "120.000");

    // Refusals on every route, including a direct URL.
    for route in [
        format!("{}/internal?{range}", base(&mit)),
        format!("{}/clients", base(&mit)),
        format!(
            "{}/client-statement?organization_id={second}&{range}",
            base(&mit)
        ),
    ] {
        let (status, _) = call(&app, "GET", &route, Some(&limited), None).await;
        assert_eq!(status, StatusCode::NOT_FOUND, "limited {route}");
        let (status, _) = call(&app, "GET", &route, Some(&outsider), None).await;
        assert_eq!(status, StatusCode::NOT_FOUND, "outsider {route}");
        let (status, _) = call(&app, "GET", &route, None, None).await;
        assert_eq!(status, StatusCode::UNAUTHORIZED, "anonymous {route}");
    }
    let (status, body) = call(
        &app,
        "GET",
        &format!("{}/internal?{range}", base(&mit)),
        Some(&viewer),
        None,
    )
    .await;
    assert_eq!(status, StatusCode::FORBIDDEN, "{body}");
    assert!(body.contains("project_costs_hidden"), "{body}");
    let (status, _) = call(
        &app,
        "GET",
        &format!("{}/internal?{range}&export=true", base(&mit)),
        Some(&viewer),
        None,
    )
    .await;
    assert_eq!(status, StatusCode::FORBIDDEN);
    let (status, body) = call(
        &app,
        "GET",
        &format!(
            "{}/client-statement?organization_id={second}&{range}",
            base(&mit)
        ),
        Some(&viewer),
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");

    // 5. More than one page of detail; the export and every page add up.
    let page_one = ok(
        &app,
        "GET",
        &format!("{}/internal?{range}", base(&paged)),
        &admin,
        None,
    )
    .await;
    assert_eq!(
        page_one["sections"]["expenses"]["rows"]
            .as_array()
            .unwrap()
            .len(),
        25
    );
    assert_eq!(page_one["sections"]["expenses"]["total_rows"], 30);
    let page_two = ok(
        &app,
        "GET",
        &format!(
            "{}/internal?{range}&section=expenses&offset=25&limit=25",
            base(&paged)
        ),
        &admin,
        None,
    )
    .await;
    assert_eq!(page_two["rows"].as_array().unwrap().len(), 5);
    let page_export = ok(
        &app,
        "GET",
        &format!("{}/internal?{range}&export=true", base(&paged)),
        &admin,
        None,
    )
    .await;
    assert_eq!(
        page_export["sections"]["expenses"]["rows"]
            .as_array()
            .unwrap()
            .len(),
        30
    );
    assert_eq!(
        sum(&page_one["sections"]["expenses"]["rows"], "amount") + sum(&page_two["rows"], "amount"),
        millimes(&page_one["summary"]["operating_expenses"])
    );
    assert_eq!(
        sum(&page_export["sections"]["expenses"]["rows"], "amount"),
        30_000
    );
    // An empty project still answers, with a dash for the margin.
    let nothing = ok(
        &app,
        "GET",
        &format!("{}/internal?{range}", base(&empty)),
        &admin,
        None,
    )
    .await;
    assert_eq!(nothing["summary"]["posted_income"], "0.000");
    assert_eq!(nothing["summary"]["margin"], "—");
    let (status, body) = statement(empty.clone(), None, "to=2026-03-31").await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let nothing: Value = serde_json::from_str(&body).unwrap();
    assert!(nothing["lines"].as_array().unwrap().is_empty());
    assert_eq!(nothing["closing_status"], "settled");

    // A 1.000 line shared 33.333% / 33.333% rounds to 0.333 on each project.
    // The 0.334 remainder stays outside both projects and outside the portfolio total.
    let round_a = new_job("R1", None).await;
    let round_b = new_job("R2", None).await;
    let round_inv = id_of(
        &invoice(
            books.customer.clone(),
            "2026-03-18",
            "rep-round",
            vec!["1.000"],
        )
        .await,
    );
    let round_line: String =
        sqlx::query_scalar("SELECT id::text FROM sales_invoice_lines WHERE invoice_id = $1::uuid")
            .bind(&round_inv)
            .fetch_one(&migrator)
            .await
            .unwrap();
    allocate(
        &app,
        &admin,
        company,
        &round_a,
        "invoice_line",
        &round_line,
        "33.333",
    )
    .await;
    allocate(
        &app,
        &admin,
        company,
        &round_b,
        "invoice_line",
        &round_line,
        "33.333",
    )
    .await;

    let portfolio_of = |query: String| {
        let app = app.clone();
        let admin = admin.clone();
        async move {
            ok(
                &app,
                "GET",
                &format!("/companies/{company}/jobs/reports/summary?{query}"),
                &admin,
                None,
            )
            .await
        }
    };
    let portfolio = portfolio_of(format!("{range}&export=true")).await;
    let project_row = |body: &Value, code: &str| {
        body["projects"]
            .as_array()
            .unwrap()
            .iter()
            .find(|row| row["code"] == code)
            .unwrap_or_else(|| panic!("{code} missing from {body}"))
            .clone()
    };
    let mit_row = project_row(&portfolio, "MIT");
    println!("PORTFOLIO MIT {}", mit_row);
    assert_eq!(mit_row["posted_income"], "3000.000", "{mit_row}");
    assert_eq!(mit_row["operating_expenses"], "1000.000", "{mit_row}");
    assert_eq!(mit_row["operating_profit"], "2000.000", "{mit_row}");
    assert_eq!(mit_row["margin"], "66.67", "{mit_row}");
    assert_eq!(
        mit_row["posted_income"],
        preview["summary"]["posted_income"]
    );
    assert_eq!(
        mit_row["operating_expenses"],
        preview["summary"]["operating_expenses"]
    );
    assert_eq!(
        mit_row["capital_purchases"],
        preview["summary"]["capital_purchases"]
    );
    assert_eq!(
        mit_row["cash_received"],
        preview["summary"]["cash_received"]
    );
    assert_eq!(mit_row["cash_paid"], preview["summary"]["cash_paid"]);
    assert_eq!(
        mit_row["receivables_outstanding"],
        preview["summary"]["receivables_outstanding"]
    );
    assert_eq!(
        mit_row["payables_outstanding"],
        preview["summary"]["payables_outstanding"]
    );
    let otr = ok(
        &app,
        "GET",
        &format!("{}/internal?{range}", base(&other)),
        &admin,
        None,
    )
    .await;
    let otr_row = project_row(&portfolio, "OTR");
    assert_eq!(otr_row["posted_income"], otr["summary"]["posted_income"]);
    assert_ne!(otr_row["posted_income"], "1000.000");
    assert_eq!(
        otr_row["operating_expenses"],
        otr["summary"]["operating_expenses"]
    );
    let empty_row = project_row(&portfolio, "EMP");
    assert_eq!(empty_row["posted_income"], "0.000");
    assert_eq!(empty_row["margin"], "—");
    let round_one = project_row(&portfolio, "R1");
    let round_two = project_row(&portfolio, "R2");
    assert_eq!(round_one["posted_income"], "0.333", "{round_one}");
    assert_eq!(round_two["posted_income"], "0.333", "{round_two}");
    assert_eq!(
        millimes(&round_one["posted_income"]) + millimes(&round_two["posted_income"]),
        666
    );
    let listed = sum(&portfolio["projects"], "posted_income");
    assert_eq!(listed, millimes(&portfolio["totals"]["posted_income"]));
    assert_eq!(
        millimes(&portfolio["totals"]["operating_profit"]),
        millimes(&portfolio["totals"]["posted_income"])
            - millimes(&portfolio["totals"]["operating_expenses"])
    );
    let page = portfolio_of(format!("{range}&limit=2")).await;
    assert_eq!(page["projects"].as_array().unwrap().len(), 2, "{page}");
    assert!(
        page["totals"]["project_count"].as_i64().unwrap() > 2,
        "{page}"
    );
    assert_eq!(
        page["totals"]["posted_income"],
        portfolio["totals"]["posted_income"]
    );
    let cap_row = project_row(
        &portfolio_of("from=2026-03-01&to=2026-03-31&export=true".to_owned()).await,
        "CAP",
    );
    assert_eq!(cap_row["operating_expenses"], "110.000", "{cap_row}");
    assert_eq!(cap_row["capital_purchases"], "500.000", "{cap_row}");
    assert_eq!(
        cap_row["operating_expenses"],
        march["summary"]["operating_expenses"]
    );
    for (from, to, cost, capital) in [
        ("2026-03-01", "2026-03-15", "150.000", "500.000"),
        ("2026-03-16", "2026-03-31", "-40.000", "0.000"),
    ] {
        let slice = portfolio_of(format!("from={from}&to={to}&export=true")).await;
        let row = project_row(&slice, "CAP");
        assert_eq!(row["operating_expenses"], cost, "{from} {row}");
        assert_eq!(row["capital_purchases"], capital, "{from} {row}");
    }

    let complete = ok(
        &app,
        "GET",
        &format!("{}/complete?{range}&export=true", base(&mit)),
        &admin,
        None,
    )
    .await;
    println!("COMPLETE MIT {}", complete["summary"]);
    assert_eq!(complete["summary"], preview["summary"]);
    assert_eq!(complete["summary"]["posted_income"], "3000.000");
    assert_eq!(complete["summary"]["operating_expenses"], "1000.000");
    assert_eq!(complete["summary"]["operating_profit"], "2000.000");
    let complete_names: Vec<&str> = complete["clients"]
        .as_array()
        .unwrap()
        .iter()
        .map(|row| row["name"].as_str().unwrap())
        .collect();
    assert_eq!(
        complete_names,
        vec!["Jobs Customer", "Second Client"],
        "{complete}"
    );
    assert!(
        complete["status_history"]
            .as_array()
            .unwrap()
            .iter()
            .any(|row| row["event_type"] == "job_created"),
        "{complete}"
    );
    assert!(complete["documents"]["total_rows"].as_i64().unwrap() > 0);
    let early = ok(
        &app,
        "GET",
        &format!(
            "{}/complete?from=2026-03-01&to=2026-03-15&export=true",
            base(&cap)
        ),
        &admin,
        None,
    )
    .await;
    assert_eq!(early["summary"]["operating_expenses"], "150.000", "{early}");
    assert_eq!(early["summary"]["capital_purchases"], "500.000");
    assert!(
        !early["sections"]["expenses"]["rows"]
            .as_array()
            .unwrap()
            .iter()
            .any(|row| row["amount"] == "-40.000"),
        "{early}"
    );
    let late = ok(
        &app,
        "GET",
        &format!(
            "{}/complete?from=2026-03-16&to=2026-03-31&export=true",
            base(&cap)
        ),
        &admin,
        None,
    )
    .await;
    assert_eq!(late["summary"]["operating_expenses"], "-40.000", "{late}");
    assert_eq!(late["summary"]["capital_purchases"], "0.000");
    assert!(
        late["sections"]["expenses"]["rows"]
            .as_array()
            .unwrap()
            .iter()
            .any(|row| row["amount"] == "-40.000"
                && row["description"]
                    .as_str()
                    .unwrap()
                    .starts_with("Reversal: ")),
        "{late}"
    );
    let (status, body) = call(
        &app,
        "GET",
        &format!("/companies/{company}/jobs/reports/summary?{range}"),
        Some(&viewer),
        None,
    )
    .await;
    assert_eq!(status, StatusCode::FORBIDDEN, "{body}");
    let (status, _) = call(
        &app,
        "GET",
        &format!("{}/complete?{range}", base(&mit)),
        Some(&limited),
        None,
    )
    .await;
    assert_eq!(status, StatusCode::NOT_FOUND);
    let (status, body) = call(
        &app,
        "GET",
        &format!("/companies/{company}/jobs/reports/summary?{range}"),
        Some(&limited),
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let limited_portfolio: Value = serde_json::from_str(&body).unwrap();
    assert_eq!(limited_portfolio["totals"]["project_count"], 0, "{body}");
    assert!(limited_portfolio["projects"].as_array().unwrap().is_empty());
    let (status, _) = call(
        &app,
        "GET",
        &format!("/companies/{company}/jobs/reports/summary?{range}"),
        Some(&outsider),
        None,
    )
    .await;
    assert_eq!(status, StatusCode::NOT_FOUND);

    // The reports wrote nothing.
    let journals: i64 = sqlx::query_scalar("SELECT COUNT(*) FROM journals WHERE company_id = $1")
        .bind(company)
        .fetch_one(&migrator)
        .await
        .unwrap();
    let again = ok(
        &app,
        "GET",
        &format!("{}/internal?{range}&export=true", base(&mit)),
        &admin,
        None,
    )
    .await;
    assert_eq!(again["summary"], export["summary"]);
    let after: i64 = sqlx::query_scalar("SELECT COUNT(*) FROM journals WHERE company_id = $1")
        .bind(company)
        .fetch_one(&migrator)
        .await
        .unwrap();
    assert_eq!(journals, after);
}

fn millimes(value: &Value) -> i64 {
    value.as_str().unwrap().replace('.', "").parse().unwrap()
}

fn job_ids(body: &Value) -> Vec<String> {
    body["jobs"]
        .as_array()
        .unwrap()
        .iter()
        .map(|job| job["id"].as_str().unwrap().to_owned())
        .collect()
}

#[tokio::test]
#[ignore = "requires the migrated zoom_accounting_test database"]
async fn posted_cost_stays_separate_from_budget_and_a_repeat_shipment_starts_empty() {
    let _gate = GATE.acquire().await.unwrap();
    let migrator = migrator_pool();
    assert_eq!(
        sqlx::query_scalar::<_, String>("SELECT current_database()")
            .fetch_one(&migrator)
            .await
            .unwrap(),
        "zoom_accounting_test"
    );
    reset(&migrator).await;
    create_user(&migrator, "jobs.ship", "jobs-ship-pass", false)
        .await
        .unwrap();
    create_user(&migrator, "jobs.ship.viewer", "jobs-ship-viewer", false)
        .await
        .unwrap();
    create_company(&migrator, "Test Jobs Shipments")
        .await
        .unwrap();
    grant_membership(
        &migrator,
        "jobs.ship",
        "Test Jobs Shipments",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    grant_membership(
        &migrator,
        "jobs.ship.viewer",
        "Test Jobs Shipments",
        "viewer",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    let app = app(test_config());
    let admin = sign_in(&app, "jobs.ship", "jobs-ship-pass").await;
    let company = company_id(&migrator, "Test Jobs Shipments").await;
    let books = setup_books(&app, &admin, &migrator, company).await;
    let features = ok(&app, "GET", "/companies", &admin, None).await;
    assert_eq!(
        features["companies"][0]["features"]["logistics_shipment"],
        true
    );
    assert_eq!(
        features["companies"][0]["features"]["recurring_project"],
        true
    );

    let budget_only = ok(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        &admin,
        Some(
            &json!({
                "name": "Budget only",
                "vertical_id": numbered_vertical(),
                "budget_cost": "1000.000",
                "stage": "planned",
                "idempotency_key": "budget-only-1000"
            })
            .to_string(),
        ),
    )
    .await;
    let budget_id = budget_only["job"]["id"].as_str().unwrap();
    assert_eq!(budget_only["job"]["budget_cost"], "1000.000");
    let budget_job = ok(
        &app,
        "GET",
        &format!("/companies/{company}/jobs/{budget_id}"),
        &admin,
        None,
    )
    .await;
    assert_eq!(budget_job["profit"]["cost"], "0.000", "{budget_job}");
    assert_eq!(budget_job["profit"]["revenue"], "0.000");
    assert_eq!(budget_job["job"]["budget_cost"], "1000.000");
    let summary = ok(
        &app,
        "GET",
        &format!("/companies/{company}/jobs/reports/summary"),
        &admin,
        None,
    )
    .await;
    let budget_row = summary["projects"]
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["id"] == budget_id)
        .unwrap();
    assert_eq!(budget_row["operating_expenses"], "0.000", "{budget_row}");
    assert_eq!(budget_row["posted_income"], "0.000");
    assert_eq!(budget_row["budget_cost"], "1000.000");
    let list = ok(
        &app,
        "GET",
        &format!("/companies/{company}/jobs"),
        &admin,
        None,
    )
    .await;
    let listed = list["jobs"]
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["id"] == budget_id)
        .unwrap();
    assert_eq!(listed["cost"], "0.000");
    assert_eq!(listed["budget_cost"], "1000.000");

    let viewer = sign_in(&app, "jobs.ship.viewer", "jobs-ship-viewer").await;
    let hidden = ok(
        &app,
        "GET",
        &format!("/companies/{company}/jobs/{budget_id}"),
        &viewer,
        None,
    )
    .await;
    assert_eq!(hidden["costs_visible"], false);
    assert!(hidden["profit"].is_null());
    assert!(hidden["job"]["budget_cost"].is_null());
    assert!(hidden["job"]["budget_revenue"].is_null());
    let hidden_list = ok(
        &app,
        "GET",
        &format!("/companies/{company}/jobs"),
        &viewer,
        None,
    )
    .await;
    assert_eq!(hidden_list["costs_visible"], false);
    assert!(hidden_list["jobs"][0]["cost"].is_null());
    assert!(hidden_list["jobs"][0]["budget_cost"].is_null());
    let denied = call(
        &app,
        "GET",
        &format!("/companies/{company}/jobs/reports/summary"),
        Some(&viewer),
        None,
    )
    .await;
    assert_eq!(denied.0, StatusCode::FORBIDDEN, "{}", denied.1);

    let first = ok(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        &admin,
        Some(
            &json!({
                "name": "Harbour run",
                "kind": "logistics_shipment",
                "vertical_id": numbered_vertical(),
                "organization_id": books.customer,
                "origin": "Muharraq",
                "destination": "Riyadh",
                "tracking_reference": "TRK-KEEP",
                "budget_cost": "1000.000",
                "stage": "in_progress",
                "idempotency_key": "harbour-run-1"
            })
            .to_string(),
        ),
    )
    .await;
    let first_id = first["job"]["id"].as_str().unwrap().to_owned();
    let first_code = first["job"]["code"].as_str().unwrap().to_owned();
    assert!(first_code.contains("-OPS-"), "{first_code}");
    let repeated = ok(
        &app,
        "POST",
        &format!("/companies/{company}/jobs/{first_id}/repeat-shipment"),
        &admin,
        Some(&json!({"idempotency_key": "harbour-repeat-1"}).to_string()),
    )
    .await;
    let second_id = repeated["job"]["id"].as_str().unwrap().to_owned();
    let second_code = repeated["job"]["code"].as_str().unwrap().to_owned();
    assert_ne!(second_id, first_id);
    assert_ne!(second_code, first_code);
    assert!(second_code.contains("-OPS-"), "{second_code}");
    assert_eq!(repeated["job"]["organization_id"], books.customer);
    assert_eq!(repeated["job"]["origin"], "Muharraq");
    assert_eq!(repeated["job"]["destination"], "Riyadh");
    assert!(repeated["job"]["tracking_reference"].is_null());
    assert_eq!(repeated["job"]["kind"], "logistics_shipment");
    assert!(repeated["job"]["budget_cost"].is_null());
    let replay = ok(
        &app,
        "POST",
        &format!("/companies/{company}/jobs/{first_id}/repeat-shipment"),
        &admin,
        Some(&json!({"idempotency_key": "harbour-repeat-1"}).to_string()),
    )
    .await;
    assert_eq!(replay["job"]["id"], second_id);
    let third = ok(
        &app,
        "POST",
        &format!("/companies/{company}/jobs/{first_id}/repeat-shipment"),
        &admin,
        Some(&json!({"idempotency_key": "harbour-repeat-2"}).to_string()),
    )
    .await;
    assert_ne!(third["job"]["id"].as_str().unwrap(), second_id.as_str());
    assert_ne!(third["job"]["code"].as_str().unwrap(), second_code.as_str());

    let invoice_body = |job_id: &str, reference: &str| {
        json!({
            "organization_id": books.customer,
            "vertical_id": numbered_vertical(),
            "document_date": "2026-03-01",
            "secondary_date": "2026-03-01",
            "reference": reference,
            "description": reference,
            "operation_reference": reference,
            "link_job": true,
            "job_id": job_id,
            "lines": [{
                "description": reference,
                "quantity": "1",
                "unit_price": "10.000",
                "discount_kind": "amount",
                "discount_value": "0.000",
                "tax_code_id": books.zero,
                "revenue_account_id": books.revenue
            }]
        })
        .to_string()
    };
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/invoices"),
        &admin,
        Some(&invoice_body(&first_id, "ship-a-1")),
    )
    .await;
    let second_invoice = call(
        &app,
        "POST",
        &format!("/companies/{company}/invoices"),
        Some(&admin),
        Some(&invoice_body(&first_id, "ship-a-2")),
    )
    .await;
    assert_eq!(
        second_invoice.0,
        StatusCode::CONFLICT,
        "{}",
        second_invoice.1
    );
    assert!(
        second_invoice.1.contains("one customer invoice"),
        "{}",
        second_invoice.1
    );
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/invoices"),
        &admin,
        Some(&invoice_body(&second_id, "ship-b-1")),
    )
    .await;
    let copy_again = call(
        &app,
        "POST",
        &format!("/companies/{company}/invoices"),
        Some(&admin),
        Some(&invoice_body(&second_id, "ship-b-2")),
    )
    .await;
    assert_eq!(copy_again.0, StatusCode::CONFLICT, "{}", copy_again.1);
    for (price, number) in [("40.000", "COURIER-A"), ("25.000", "COURIER-B")] {
        let bill = purchase(
            &app,
            &admin,
            company,
            &books,
            &books.supplier,
            "2026-03-03",
            price,
            "expense",
            number,
        )
        .await;
        let id = bill["id"].as_str().unwrap();
        classify(
            &app,
            &admin,
            company,
            "supplier_bill",
            id,
            None,
            None,
            Some(&first_id),
        )
        .await;
        issue_draft(
            &app,
            &admin,
            company,
            "bills",
            id,
            &bill["version"],
            &format!("{number}-post"),
        )
        .await;
    }
    let costed = ok(
        &app,
        "GET",
        &format!("/companies/{company}/jobs/{first_id}"),
        &admin,
        None,
    )
    .await;
    assert_eq!(costed["profit"]["cost"], "65.000", "{costed}");
    assert_eq!(costed["job"]["budget_cost"], "1000.000");
    let copy_figures = ok(
        &app,
        "GET",
        &format!("/companies/{company}/jobs/{second_id}"),
        &admin,
        None,
    )
    .await;
    assert_eq!(copy_figures["profit"]["cost"], "0.000", "{copy_figures}");
    let copy_id = Uuid::parse_str(&second_id).unwrap();
    let copy_invoices: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM sales_invoices
         WHERE job_id = $1 AND state <> 'cancelled'",
    )
    .bind(copy_id)
    .fetch_one(&migrator)
    .await
    .unwrap();
    let copy_bills: i64 = sqlx::query_scalar(
        "SELECT (SELECT COUNT(*) FROM supplier_bills WHERE job_id = $1)
              + (SELECT COUNT(*) FROM job_allocations
                 WHERE job_id = $1 AND released_at IS NULL AND source_kind = 'bill_line')",
    )
    .bind(copy_id)
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert_eq!(
        copy_invoices, 1,
        "the repeated shipment has its own invoice"
    );
    assert_eq!(copy_bills, 0, "courier bills were not copied");

    let ordinary = ok(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        &admin,
        Some(
            &json!({
                "name": "Ordinary two invoices",
                "kind": "standard",
                "vertical_id": numbered_vertical(),
                "organization_id": books.customer,
                "stage": "planned",
                "idempotency_key": "ordinary-two-inv"
            })
            .to_string(),
        ),
    )
    .await;
    let ordinary_id = ordinary["job"]["id"].as_str().unwrap();
    assert_eq!(ordinary["job"]["kind"], "standard");
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/invoices"),
        &admin,
        Some(&invoice_body(ordinary_id, "ord-1")),
    )
    .await;
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/invoices"),
        &admin,
        Some(&invoice_body(ordinary_id, "ord-2")),
    )
    .await;
}

fn test_config() -> Config {
    let mut config = Config::from_env().expect("runtime configuration");
    config.database.name = "zoom_accounting_test".to_owned();
    assert_eq!(config.database.name, "zoom_accounting_test");
    assert_ne!(config.database.name, "zoom_accounting");
    config
}

fn migrator_pool() -> PgPool {
    let mut config = Config::migrator_from_env().expect("migrator configuration");
    config.database.name = "zoom_accounting_test".to_owned();
    assert_eq!(config.database.name, "zoom_accounting_test");
    assert_ne!(config.database.name, "zoom_accounting");
    lazy_pool(&config)
}

fn runtime_pool() -> PgPool {
    lazy_pool(&test_config())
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
    let companies = "(SELECT id FROM companies WHERE name LIKE 'Test Jobs %')";
    for table in [
        "result_allocation_submissions",
        "result_allocations",
        "activity_allocations",
        "customer_attributions",
        "classification_reviews",
        "reporting_groups",
        "job_allocations",
        "job_suggestion_dismissals",
        "record_notes",
        "record_activities",
        "customer_refund_applications",
        "customer_refunds",
        "customer_credit_allocations",
        "customer_corrections",
        "supplier_refund_applications",
        "supplier_refunds",
        "supplier_credit_allocations",
        "supplier_corrections",
        "receipt_allocations",
        "customer_receipts",
        "sales_invoices",
        "sales_quotations",
        "supplier_payment_allocations",
        "supplier_payments",
        "supplier_bills",
        "direct_expenses",
        "jobs",
        "journals",
        "business_activities",
    ] {
        sqlx::query(sqlx::AssertSqlSafe(format!(
            "DELETE FROM {table} WHERE company_id IN {companies}"
        )))
        .execute(pool)
        .await
        .unwrap();
    }
    sqlx::query("DELETE FROM companies WHERE name LIKE 'Test Jobs %'")
        .execute(pool)
        .await
        .unwrap();
    sqlx::query("DELETE FROM users WHERE username LIKE 'jobs.%'")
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
