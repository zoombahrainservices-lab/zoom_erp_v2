use std::sync::Arc;

use tokio::sync::Semaphore;

use axum::body::Body;
use axum::http::{Request, StatusCode};
use http_body_util::BodyExt;
use serde_json::{Value, json};
use sqlx::PgPool;
use tower::ServiceExt;
use uuid::Uuid;
use zoom_accounting_backend::{
    CivilDate, Config, PgProbe, VerticalGrant, api_router, create_company, create_user,
    grant_membership, lazy_pool, migrate, run_recurring_billing_on,
};

const PASSWORD: &str = "rent-admin-pass";

/// Both tests reset every `Test Rent %` company, so they cannot overlap.
static GATE: Semaphore = Semaphore::const_new(1);

#[tokio::test]
#[ignore = "requires the migrated zoom_accounting_test database"]
async fn recurring_rent_keeps_one_project_and_one_invoice_per_period() {
    let _gate = GATE.acquire().await.unwrap();
    let migrator = migrator_pool();
    assert_eq!(
        current_database(&migrator).await,
        "zoom_accounting_test",
        "refusing to run against a database that is not the disposable test database"
    );
    migrate(&migrator).await.unwrap();
    reset(&migrator).await;
    create_company(&migrator, "Test Rent Primary")
        .await
        .unwrap();
    create_user(&migrator, "rent.admin", PASSWORD, false)
        .await
        .unwrap();
    grant_membership(
        &migrator,
        "rent.admin",
        "Test Rent Primary",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    let app_pool = lazy_pool(&test_config());
    let app = app(test_config());
    let token = sign_in(&app, "rent.admin", PASSWORD).await;
    let company = company_id(&migrator, "Test Rent Primary").await;
    let admin_id: Uuid = sqlx::query_scalar("SELECT id FROM users WHERE username = 'rent.admin'")
        .fetch_one(&migrator)
        .await
        .unwrap();
    let books = setup(&app, &token, &migrator, company).await;

    let preview = ok(
        &app,
        "POST",
        &format!("/companies/{company}/recurring-project-preview"),
        &token,
        Some(
            &json!({
                "frequency": "monthly",
                "first_billing_date": "2026-01-31",
                "due_days": 0
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(preview["first_invoice_date"], "2026-01-31");
    assert_eq!(preview["first_payment_due_date"], "2026-01-31");
    assert!(
        preview["next_invoice_date"].as_str().unwrap() >= "2026-01-31",
        "{preview}"
    );

    let journals_before = journals(&migrator, company).await;
    let created = ok(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        &token,
        Some(&rent_body(
            &books,
            &admin_id,
            "Office rent",
            "Office 12",
            "2026-01-31",
            Some("2026-02-28"),
            "rent-agreement-1",
        )),
    )
    .await;
    let project_id = created["job"]["id"].as_str().unwrap().to_owned();
    let project_code = created["job"]["code"].as_str().unwrap().to_owned();
    assert!(project_code.contains("OPS-"), "{project_code}");
    assert_eq!(created["job"]["kind"], "recurring");

    let first_run = run_recurring_billing_on(&app_pool, day("2026-02-28"))
        .await
        .unwrap();
    assert_eq!(first_run, 2, "two billing periods");
    let second_run = run_recurring_billing_on(&app_pool, day("2026-02-28"))
        .await
        .unwrap();
    assert_eq!(second_run, 0, "a repeated run must not create drafts");
    assert_eq!(journals(&migrator, company).await, journals_before);
    let history = job_history(&app, &token, company, &project_id).await;
    assert_eq!(history.len(), 2, "{history:?}");
    assert_eq!(history[0]["period"], "2026-01-31");
    assert_eq!(history[1]["period"], "2026-02-28");
    assert_eq!(history[0]["billed"], "500.000");
    assert_eq!(history[0]["state"], "draft");
    assert!(history[0]["invoice_number"].is_null());
    let draft = ok(
        &app,
        "GET",
        &format!(
            "/companies/{company}/invoices/{}",
            history[0]["invoice_id"].as_str().unwrap()
        ),
        &token,
        None,
    )
    .await;
    assert_eq!(draft["state"], "draft");
    assert!(draft["journal_id"].is_null(), "{draft}");
    let line = draft["lines"][0]["description"].as_str().unwrap();
    assert!(line.contains("Office 12"), "{line}");
    assert!(line.contains("January 2026"), "{line}");

    let first = issue(
        &app,
        &token,
        company,
        history[0]["invoice_id"].as_str().unwrap(),
        "issue-rent-1",
    )
    .await;
    let second = issue(
        &app,
        &token,
        company,
        history[1]["invoice_id"].as_str().unwrap(),
        "issue-rent-2",
    )
    .await;
    let first_number = first["document_number"].as_str().unwrap().to_owned();
    let second_number = second["document_number"].as_str().unwrap().to_owned();
    assert_ne!(first_number, second_number);
    assert!(!first_number.is_empty() && !second_number.is_empty());
    assert_eq!(first["total"], "500.000");

    ok(
        &app,
        "POST",
        &format!("/companies/{company}/receipts"),
        &token,
        Some(&receipt(
            &books,
            "2026-02-28",
            "200.000",
            "rent-receipt-200",
            first["id"].as_str().unwrap(),
            "200.000",
        )),
    )
    .await;
    run_recurring_billing_on(&app_pool, day("2026-02-28"))
        .await
        .unwrap();
    let partial = reminder_for(
        &app,
        &token,
        company,
        first["id"].as_str().unwrap(),
        "payment",
    )
    .await;
    assert_eq!(partial["outstanding_amount"], "300.000", "{partial}");
    assert_eq!(partial["status"], "active");
    let partial_title = partial["title"].as_str().unwrap();
    assert!(partial_title.contains("BHD 300.000"), "{partial_title}");
    assert_eq!(partial["linked_invoice_id"], first["id"]);

    ok(
        &app,
        "POST",
        &format!("/companies/{company}/receipts"),
        &token,
        Some(&receipt(
            &books,
            "2026-02-28",
            "300.000",
            "rent-receipt-300",
            first["id"].as_str().unwrap(),
            "300.000",
        )),
    )
    .await;
    run_recurring_billing_on(&app_pool, day("2026-02-28"))
        .await
        .unwrap();
    let settled = reminder_for(
        &app,
        &token,
        company,
        first["id"].as_str().unwrap(),
        "payment",
    )
    .await;
    assert_eq!(settled["status"], "completed", "{settled}");
    assert_eq!(settled["outstanding_amount"], "0.000");
    let still_open = reminder_for(
        &app,
        &token,
        company,
        second["id"].as_str().unwrap(),
        "payment",
    )
    .await;
    assert_eq!(still_open["status"], "active", "{still_open}");
    assert_eq!(still_open["outstanding_amount"], "500.000");

    let after_end = run_recurring_billing_on(&app_pool, day("2026-05-31"))
        .await
        .unwrap();
    assert_eq!(after_end, 0, "contract end stops March and later");
    assert_eq!(
        job_history(&app, &token, company, &project_id).await.len(),
        2
    );
    let followed = reminder_for(
        &app,
        &token,
        company,
        second["id"].as_str().unwrap(),
        "payment",
    )
    .await;
    assert_eq!(followed["status"], "active");
    assert_eq!(followed["outstanding_amount"], "500.000");

    let month_end = ok(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        &token,
        Some(&rent_body(
            &books,
            &admin_id,
            "Month end rent",
            "Warehouse A",
            "2026-01-31",
            Some("2026-03-31"),
            "rent-month-end",
        )),
    )
    .await;
    let month_id = month_end["job"]["id"].as_str().unwrap();
    let other_pool = app_pool.clone();
    let (left, right) = tokio::join!(
        run_recurring_billing_on(&app_pool, day("2026-03-31")),
        run_recurring_billing_on(&other_pool, day("2026-03-31")),
    );
    left.unwrap();
    right.unwrap();
    let periods = job_history(&app, &token, company, month_id).await;
    let dates: Vec<_> = periods
        .iter()
        .map(|row| row["period"].as_str().unwrap().to_owned())
        .collect();
    assert_eq!(
        dates,
        vec!["2026-01-31", "2026-02-28", "2026-03-31"],
        "31st clamps to February and returns to the 31st, once"
    );
    let again = run_recurring_billing_on(&app_pool, day("2026-03-31"))
        .await
        .unwrap();
    assert_eq!(again, 0);
    assert_eq!(job_history(&app, &token, company, month_id).await.len(), 3);

    let today: String = sqlx::query_scalar(
        "SELECT (now() AT TIME ZONE business_timezone)::date::text FROM reference_settings",
    )
    .fetch_one(&migrator)
    .await
    .unwrap();
    let ended = ok(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        &token,
        Some(&rent_body(
            &books,
            &admin_id,
            "Ending rent",
            "Unit 4",
            &today,
            None,
            "rent-ending",
        )),
    )
    .await;
    let ending_id = ended["job"]["id"].as_str().unwrap();
    run_recurring_billing_on(&app_pool, day(&today))
        .await
        .unwrap();
    assert_eq!(job_history(&app, &token, company, ending_id).await.len(), 1);
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/jobs/{ending_id}/end-agreement"),
        &token,
        Some("{}"),
    )
    .await;
    let later = CivilDate::parse(&today).unwrap().add_days(40);
    run_recurring_billing_on(&app_pool, later).await.unwrap();
    assert_eq!(
        job_history(&app, &token, company, ending_id).await.len(),
        1,
        "ending the agreement stops the next period"
    );

    let shipment = ok(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        &token,
        Some(
            &json!({
                "name": "Shipment 18",
                "kind": "logistics_shipment",
                "vertical_id": books.vertical,
                "organization_id": books.customer,
                "stage": "in_progress",
                "idempotency_key": "shipment-18"
            })
            .to_string(),
        ),
    )
    .await;
    let shipment_id = shipment["job"]["id"].as_str().unwrap();
    let ordinary = ok(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        &token,
        Some(
            &json!({
                "name": "Ordinary project",
                "kind": "standard",
                "vertical_id": books.vertical,
                "organization_id": books.customer,
                "stage": "in_progress",
                "idempotency_key": "ordinary-project"
            })
            .to_string(),
        ),
    )
    .await;
    let ordinary_id = ordinary["job"]["id"].as_str().unwrap();
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/invoices"),
        &token,
        Some(&invoice(&books, shipment_id, "ship-1")),
    )
    .await;
    let (status, body) = call(
        &app,
        "POST",
        &format!("/companies/{company}/invoices"),
        &token,
        Some(&invoice(&books, shipment_id, "ship-2")),
    )
    .await;
    assert_eq!(status, StatusCode::CONFLICT, "{body}");
    assert!(body.contains("one customer invoice"), "{body}");
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/invoices"),
        &token,
        Some(&invoice(&books, ordinary_id, "ord-1")),
    )
    .await;
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/invoices"),
        &token,
        Some(&invoice(&books, ordinary_id, "ord-2")),
    )
    .await;

    println!(
        "project {project_code} ({project_id}) invoices {first_number} and {second_number}; partial outstanding 300.000"
    );
}

#[tokio::test]
#[ignore = "requires the migrated zoom_accounting_test database"]
async fn erp_billing_start_skips_manually_invoiced_months() {
    let _gate = GATE.acquire().await.unwrap();
    let migrator = migrator_pool();
    assert_eq!(current_database(&migrator).await, "zoom_accounting_test");
    migrate(&migrator).await.unwrap();
    reset(&migrator).await;
    create_company(&migrator, "Test Rent Billing")
        .await
        .unwrap();
    create_user(&migrator, "rent.billing", PASSWORD, false)
        .await
        .unwrap();
    grant_membership(
        &migrator,
        "rent.billing",
        "Test Rent Billing",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    let app_pool = lazy_pool(&test_config());
    let app = app(test_config());
    let token = sign_in(&app, "rent.billing", PASSWORD).await;
    let company = company_id(&migrator, "Test Rent Billing").await;
    let admin_id: Uuid = sqlx::query_scalar("SELECT id FROM users WHERE username = 'rent.billing'")
        .fetch_one(&migrator)
        .await
        .unwrap();
    let books = setup(&app, &token, &migrator, company).await;
    let as_of = day("2026-11-28");

    let preview = ok(
        &app,
        "POST",
        &format!("/companies/{company}/recurring-project-preview"),
        &token,
        Some(
            &json!({
                "frequency": "monthly",
                "agreement_start": "2026-01-15",
                "first_billing_date": "2026-11-15",
                "due_days": 0
            })
            .to_string(),
        ),
    )
    .await;
    let business_today: String = sqlx::query_scalar(
        "SELECT (now() AT TIME ZONE business_timezone)::date::text FROM reference_settings",
    )
    .fetch_one(&migrator)
    .await
    .unwrap();
    if business_today == "2026-11-28" {
        assert_eq!(preview["past_draft_count"], 1, "{preview}");
        assert_eq!(preview["past_periods"][0]["label"], "November 2026");
        assert_eq!(preview["next_invoice_date"], "2026-12-15");
        assert_eq!(preview["payment_due_date"], "2026-12-15");
    }
    let future = ok(
        &app,
        "POST",
        &format!("/companies/{company}/recurring-project-preview"),
        &token,
        Some(
            &json!({
                "frequency": "monthly",
                "agreement_start": "2026-01-15",
                "first_billing_date": "2026-12-15",
                "due_days": 0
            })
            .to_string(),
        ),
    )
    .await;
    if business_today.as_str() < "2026-12-15" {
        assert_eq!(future["past_draft_count"], 0, "{future}");
        assert!(
            future["note"]
                .as_str()
                .unwrap_or("")
                .contains("No draft is created"),
            "{future}"
        );
    }

    let created = ok(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        &token,
        Some(&schedule_body(
            &books,
            &admin_id,
            "Manual through October",
            "Office 7",
            "monthly",
            "2026-01-15",
            "2026-11-15",
            Some("2026-12-15"),
            "rent-november-only",
            "500.000",
        )),
    )
    .await;
    let project_id = created["job"]["id"].as_str().unwrap();
    let project_code = created["job"]["code"].as_str().unwrap();
    assert_eq!(run_recurring_billing_on(&app_pool, as_of).await.unwrap(), 1);
    assert_eq!(run_recurring_billing_on(&app_pool, as_of).await.unwrap(), 0);
    let history = job_history(&app, &token, company, project_id).await;
    assert_eq!(history.len(), 1, "{history:?}");
    assert_eq!(history[0]["period"], "2026-11-15");
    assert_eq!(history[0]["period_label"], "November 2026");
    assert_eq!(history[0]["billed"], "500.000");
    assert!(
        history
            .iter()
            .all(|row| !row["period"].as_str().unwrap().starts_with("2026-10")),
        "{history:?}"
    );

    let issued = issue(
        &app,
        &token,
        company,
        history[0]["invoice_id"].as_str().unwrap(),
        "issue-november",
    )
    .await;
    let invoice_id = issued["id"].as_str().unwrap();
    let collection = reminder_for(&app, &token, company, invoice_id, "payment").await;
    assert_eq!(
        collection["reminder_offsets"],
        json!([-3, 0, 3]),
        "{collection}"
    );
    assert_eq!(collection["outstanding_amount"], "500.000");
    let renewal = obligations(&app, &token, company)
        .await
        .into_iter()
        .find(|row| row["reminder_role"] == "renewal")
        .expect("renewal reminder");
    assert_ne!(renewal["id"], collection["id"]);
    assert_eq!(renewal["next_due"], "2026-11-15");
    assert_eq!(
        obligations(&app, &token, company)
            .await
            .iter()
            .filter(
                |row| row["linked_invoice_id"] == invoice_id && row["reminder_role"] == "payment"
            )
            .count(),
        1
    );

    ok(
        &app,
        "POST",
        &format!("/companies/{company}/receipts"),
        &token,
        Some(&receipt(
            &books,
            "2026-11-15",
            "200.000",
            "november-partial-200",
            invoice_id,
            "200.000",
        )),
    )
    .await;
    run_recurring_billing_on(&app_pool, as_of).await.unwrap();
    let partial = reminder_for(&app, &token, company, invoice_id, "payment").await;
    assert_eq!(partial["id"], collection["id"]);
    assert_eq!(partial["status"], "active");
    assert_eq!(partial["outstanding_amount"], "300.000");
    assert!(partial["title"].as_str().unwrap().contains("BHD 300.000"));

    ok(
        &app,
        "POST",
        &format!("/companies/{company}/receipts"),
        &token,
        Some(&receipt(
            &books,
            "2026-11-15",
            "300.000",
            "november-settle-300",
            invoice_id,
            "300.000",
        )),
    )
    .await;
    run_recurring_billing_on(&app_pool, as_of).await.unwrap();
    let settled = reminder_for(&app, &token, company, invoice_id, "payment").await;
    assert_eq!(settled["status"], "completed");
    assert_eq!(settled["outstanding_amount"], "0.000");

    let quarterly = ok(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        &token,
        Some(&schedule_body(
            &books,
            &admin_id,
            "Quarterly rent",
            "Unit Q",
            "quarterly",
            "2026-01-15",
            "2026-01-15",
            None,
            "rent-quarterly",
            "750.000",
        )),
    )
    .await;
    let quarterly_id = quarterly["job"]["id"].as_str().unwrap();
    let quarterly_code = quarterly["job"]["code"].as_str().unwrap();
    assert_ne!(quarterly_code, project_code);
    assert_eq!(
        run_recurring_billing_on(&app_pool, day("2026-01-15"))
            .await
            .unwrap(),
        1
    );
    assert_eq!(
        run_recurring_billing_on(&app_pool, day("2026-01-15"))
            .await
            .unwrap(),
        0
    );
    assert_eq!(
        job_history(&app, &token, company, quarterly_id).await.len(),
        1
    );
    assert_eq!(
        run_recurring_billing_on(&app_pool, day("2026-04-20"))
            .await
            .unwrap(),
        1
    );
    let quarters = job_history(&app, &token, company, quarterly_id).await;
    assert_eq!(
        quarters
            .iter()
            .map(|row| row["period"].as_str().unwrap())
            .collect::<Vec<_>>(),
        vec!["2026-01-15", "2026-04-15"]
    );
    let quarter_invoice = issue(
        &app,
        &token,
        company,
        quarters[0]["invoice_id"].as_str().unwrap(),
        "issue-quarter",
    )
    .await;
    let quarter_id = quarter_invoice["id"].as_str().unwrap();
    let quarter_review = reminder_for(&app, &token, company, quarter_id, "review").await;
    assert_eq!(quarter_review["status"], "completed");
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/receipts"),
        &token,
        Some(&receipt(
            &books,
            "2026-01-15",
            "250.000",
            "quarter-partial-250",
            quarter_id,
            "250.000",
        )),
    )
    .await;
    run_recurring_billing_on(&app_pool, day("2026-04-20"))
        .await
        .unwrap();
    let quarter_balance = reminder_for(&app, &token, company, quarter_id, "payment").await;
    assert_eq!(quarter_balance["outstanding_amount"], "500.000");
    assert_eq!(quarter_balance["status"], "active");
    assert_eq!(quarter_balance["reminder_offsets"], json!([-3, 0, 3]));

    let yearly = ok(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        &token,
        Some(&schedule_body(
            &books,
            &admin_id,
            "Yearly rent",
            "Unit Y",
            "yearly",
            "2026-03-01",
            "2026-03-01",
            Some("2027-03-01"),
            "rent-yearly",
            "1200.000",
        )),
    )
    .await;
    let yearly_id = yearly["job"]["id"].as_str().unwrap();
    let yearly_code = yearly["job"]["code"].as_str().unwrap();
    assert_ne!(yearly_code, quarterly_code);
    assert_eq!(
        run_recurring_billing_on(&app_pool, day("2026-03-01"))
            .await
            .unwrap(),
        1
    );
    assert_eq!(
        run_recurring_billing_on(&app_pool, day("2026-03-01"))
            .await
            .unwrap(),
        0
    );
    assert_eq!(job_history(&app, &token, company, yearly_id).await.len(), 1);
    assert_eq!(
        job_history(&app, &token, company, yearly_id).await[0]["period"],
        "2026-03-01"
    );
    run_recurring_billing_on(&app_pool, day("2027-03-01"))
        .await
        .unwrap();
    let years = job_history(&app, &token, company, yearly_id).await;
    assert_eq!(
        years
            .iter()
            .map(|row| row["period"].as_str().unwrap())
            .collect::<Vec<_>>(),
        vec!["2026-03-01", "2027-03-01"]
    );
    let year_renewal = obligations(&app, &token, company)
        .await
        .into_iter()
        .find(|row| {
            row["reminder_role"] == "renewal"
                && row["title"].as_str().unwrap_or("").contains("Unit Y")
        })
        .expect("yearly renewal");
    assert_eq!(year_renewal["next_due"], "2027-01-30");

    println!(
        "november project {project_code} draft {} ; quarterly {quarterly_code} ; yearly {yearly_code}",
        history[0]["invoice_id"].as_str().unwrap()
    );
}

fn schedule_body(
    books: &Books,
    admin_id: &Uuid,
    name: &str,
    unit: &str,
    frequency: &str,
    agreement_start: &str,
    billing_start: &str,
    contract_end: Option<&str>,
    key: &str,
    rent: &str,
) -> String {
    json!({
        "name": name,
        "kind": "recurring",
        "vertical_id": books.vertical,
        "organization_id": books.customer,
        "responsible_user_id": admin_id,
        "stage": "in_progress",
        "idempotency_key": key,
        "recurring": {
            "unit_label": unit,
            "rent_amount": rent,
            "currency_code": "BHD",
            "tax_code_id": books.tax,
            "revenue_account_id": books.revenue,
            "frequency": frequency,
            "agreement_start": agreement_start,
            "first_billing_date": billing_start,
            "due_days": 0,
            "contract_end": contract_end,
        }
    })
    .to_string()
}

async fn obligations(app: &axum::Router, token: &str, company: Uuid) -> Vec<Value> {
    ok(
        app,
        "GET",
        &format!("/companies/{company}/obligations"),
        token,
        None,
    )
    .await["obligations"]
        .as_array()
        .unwrap()
        .clone()
}

struct Books {
    vertical: String,
    customer: String,
    revenue: String,
    tax: String,
    cash: String,
}

fn rent_body(
    books: &Books,
    admin_id: &Uuid,
    name: &str,
    unit: &str,
    first: &str,
    contract_end: Option<&str>,
    key: &str,
) -> String {
    json!({
        "name": name,
        "kind": "recurring",
        "vertical_id": books.vertical,
        "organization_id": books.customer,
        "responsible_user_id": admin_id,
        "stage": "in_progress",
        "idempotency_key": key,
        "recurring": {
            "unit_label": unit,
            "rent_amount": "500.000",
            "currency_code": "BHD",
            "tax_code_id": books.tax,
            "revenue_account_id": books.revenue,
            "frequency": "monthly",
            "first_billing_date": first,
            "due_days": 0,
            "contract_end": contract_end,
        }
    })
    .to_string()
}

fn invoice(books: &Books, job_id: &str, reference: &str) -> String {
    json!({
        "organization_id": books.customer,
        "vertical_id": books.vertical,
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
            "tax_code_id": books.tax,
            "revenue_account_id": books.revenue
        }]
    })
    .to_string()
}

fn receipt(
    books: &Books,
    date: &str,
    amount: &str,
    key: &str,
    invoice_id: &str,
    allocated: &str,
) -> String {
    json!({
        "idempotency_key": key,
        "organization_id": books.customer,
        "vertical_id": books.vertical,
        "receipt_date": date,
        "cash_account_id": books.cash,
        "amount": amount,
        "reference": key,
        "description": key,
        "allocations": [{"invoice_id": invoice_id, "amount": allocated}]
    })
    .to_string()
}

fn day(text: &str) -> CivilDate {
    CivilDate::parse(text).unwrap()
}

async fn job_history(app: &axum::Router, token: &str, company: Uuid, job_id: &str) -> Vec<Value> {
    let body = ok(
        app,
        "GET",
        &format!("/companies/{company}/jobs/{job_id}"),
        token,
        None,
    )
    .await;
    body["recurring"]["history"].as_array().unwrap().clone()
}

async fn issue(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    invoice_id: &str,
    key: &str,
) -> Value {
    let draft = ok(
        app,
        "GET",
        &format!("/companies/{company}/invoices/{invoice_id}"),
        token,
        None,
    )
    .await;
    ok(
        app,
        "POST",
        &format!("/companies/{company}/invoices/{invoice_id}/issue"),
        token,
        Some(
            &json!({
                "version": draft["version"],
                "idempotency_key": key
            })
            .to_string(),
        ),
    )
    .await
}

async fn reminder_for(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    invoice_id: &str,
    role: &str,
) -> Value {
    let body = ok(
        app,
        "GET",
        &format!("/companies/{company}/obligations"),
        token,
        None,
    )
    .await;
    body["obligations"]
        .as_array()
        .unwrap()
        .iter()
        .find(|row| {
            row["linked_invoice_id"].as_str() == Some(invoice_id)
                && row["reminder_role"].as_str() == Some(role)
        })
        .unwrap_or_else(|| panic!("missing {role} reminder for {invoice_id}: {body}"))
        .clone()
}

async fn setup(app: &axum::Router, token: &str, migrator: &PgPool, company: Uuid) -> Books {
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
        "POST",
        &format!("/companies/{company}/fiscal-periods"),
        token,
        Some(
            &json!({"name": "2026", "starts_on": "2026-01-01", "ends_on": "2026-12-31"})
                .to_string(),
        ),
    )
    .await;
    let cash = account(app, token, company, "1200", "Cash", "asset", "asset").await;
    let receivable = account(app, token, company, "1100", "Receivable", "asset", "asset").await;
    let output = account(
        app,
        token,
        company,
        "2100",
        "Output VAT",
        "liability",
        "liability",
    )
    .await;
    let equity = account(
        app,
        token,
        company,
        "3900",
        "Opening equity",
        "equity",
        "equity",
    )
    .await;
    let revenue = account(
        app,
        token,
        company,
        "4000",
        "Rent income",
        "income",
        "revenue",
    )
    .await;
    for (role, id) in [
        ("accounts_receivable", &receivable),
        ("opening_balance_equity", &equity),
        ("vat_output", &output),
        ("default_cash", &cash),
    ] {
        ok(
            app,
            "PUT",
            &format!("/companies/{company}/control-accounts"),
            token,
            Some(&json!({"role": role, "account_id": id}).to_string()),
        )
        .await;
    }
    let vertical: Uuid = sqlx::query_scalar(
        "INSERT INTO business_verticals (company_id, code, name)
         VALUES ($1, 'REA', 'Zoom Real Estate') RETURNING id",
    )
    .bind(company)
    .fetch_one(migrator)
    .await
    .unwrap();
    let tax = ok(
        app,
        "POST",
        &format!("/companies/{company}/tax-codes"),
        token,
        Some(
            &json!({
                "code": "ZERO",
                "name": "Out of scope",
                "treatment": "out_of_scope",
                "rate": "0.000"
            })
            .to_string(),
        ),
    )
    .await;
    let customer = ok(
        app,
        "POST",
        &format!("/companies/{company}/organizations"),
        token,
        Some(
            &json!({
                "name": "Harbour Office Tenant",
                "is_customer": true,
                "is_supplier": false,
                "billing_address": "Manama",
                "tax_identifier": "220000512",
                "phone": "",
                "email": "",
                "duplicate_confirmed": true
            })
            .to_string(),
        ),
    )
    .await;
    Books {
        vertical: vertical.to_string(),
        customer: customer["id"].as_str().unwrap().to_owned(),
        revenue,
        tax: tax["id"].as_str().unwrap().to_owned(),
        cash,
    }
}

async fn journals(pool: &PgPool, company: Uuid) -> i64 {
    sqlx::query_scalar("SELECT COUNT(*) FROM journals WHERE company_id = $1")
        .bind(company)
        .fetch_one(pool)
        .await
        .unwrap()
}

async fn current_database(pool: &PgPool) -> String {
    sqlx::query_scalar("SELECT current_database()")
        .fetch_one(pool)
        .await
        .unwrap()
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
    let companies = "(SELECT id FROM companies WHERE name LIKE 'Test Rent %')";
    for table in [
        "company_obligations",
        "recurring_billing_periods",
        "receipt_allocations",
        "customer_receipts",
        "sales_invoices",
        "recurring_agreements",
        "job_allocations",
        "jobs",
        "journals",
    ] {
        sqlx::query(sqlx::AssertSqlSafe(format!(
            "DELETE FROM {table} WHERE company_id IN {companies}"
        )))
        .execute(pool)
        .await
        .unwrap();
    }
    sqlx::query("DELETE FROM companies WHERE name LIKE 'Test Rent %'")
        .execute(pool)
        .await
        .unwrap();
    sqlx::query("DELETE FROM users WHERE username LIKE 'rent.%'")
        .execute(pool)
        .await
        .unwrap();
}

async fn sign_in(app: &axum::Router, username: &str, password: &str) -> String {
    let (status, body) = call(
        app,
        "POST",
        "/login",
        "",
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
    let (status, body) = call(app, method, uri, token, body).await;
    assert_eq!(status, StatusCode::OK, "{uri} {body}");
    serde_json::from_str(&body).unwrap()
}

async fn call(
    app: &axum::Router,
    method: &str,
    uri: &str,
    token: &str,
    body: Option<&str>,
) -> (StatusCode, String) {
    let mut request = Request::builder()
        .method(method)
        .uri(uri)
        .header("content-type", "application/json");
    if !token.is_empty() {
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
