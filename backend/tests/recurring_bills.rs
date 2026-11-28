use std::sync::Arc;

use axum::body::Body;
use axum::http::{Request, StatusCode};
use http_body_util::BodyExt;
use serde_json::{Value, json};
use sqlx::PgPool;
use tower::ServiceExt;
use uuid::Uuid;
use zoom_accounting_backend::{
    Config, PgProbe, VerticalGrant, api_router, create_company, create_user, grant_membership,
    lazy_pool, run_due_obligations,
};

const PASSWORD: &str = "recurring-admin-pass";

#[tokio::test]
#[ignore = "requires the migrated zoom_accounting_test database"]
async fn recurring_bill_reminders_follow_the_bill_and_do_not_post() {
    let migrator = migrator_pool();
    reset(&migrator).await;
    create_company(&migrator, "Test Recurring Bills")
        .await
        .unwrap();
    create_user(&migrator, "recurring.admin", PASSWORD, false)
        .await
        .unwrap();
    create_user(&migrator, "recurring.outsider", PASSWORD, false)
        .await
        .unwrap();
    grant_membership(
        &migrator,
        "recurring.admin",
        "Test Recurring Bills",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    let company = company_id(&migrator, "Test Recurring Bills").await;
    let app = app(test_config());
    let token = sign_in(&app, "recurring.admin", PASSWORD).await;
    let outsider = sign_in(&app, "recurring.outsider", PASSWORD).await;
    let today: String = sqlx::query_scalar(
        "SELECT (now() AT TIME ZONE business_timezone)::date::text FROM reference_settings",
    )
    .fetch_one(&migrator)
    .await
    .unwrap();
    let (year, month, _) = date_parts(&today);
    let month_label = month_name(month);
    let (next_year, next_month) = if month == 12 {
        (year + 1, 1)
    } else {
        (year, month + 1)
    };

    ok(
        &app,
        "POST",
        &format!("/companies/{company}/accounting-settings"),
        &token,
        None,
    )
    .await;
    ok(
        &app,
        "PUT",
        &format!("/companies/{company}/accounting-profile"),
        &token,
        Some(
            &json!({
                "legal_name": "Recurring Test W.L.L.",
                "address": "Manama",
                "tax_identifier": "220000088",
                "phone": "17000088",
                "email": "accounts@recurring.test"
            })
            .to_string(),
        ),
    )
    .await;
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/fiscal-periods"),
        &token,
        Some(
            &json!({"name": "2026-2028", "starts_on": "2026-01-01", "ends_on": "2028-12-31"})
                .to_string(),
        ),
    )
    .await;
    let cash = account(&app, &token, company, "1000", "Cash", "asset", "asset").await;
    let expense = account(
        &app,
        &token,
        company,
        "6000",
        "Operating expense",
        "expense",
        "operating_expense",
    )
    .await;
    let payable = account(
        &app,
        &token,
        company,
        "2000",
        "Accounts payable",
        "liability",
        "liability",
    )
    .await;
    map_control(&app, &token, company, "default_cash", &cash).await;
    map_control(&app, &token, company, "accounts_payable", &payable).await;
    let vertical: Uuid = sqlx::query_scalar(
        "INSERT INTO business_verticals (company_id, code, name)
         VALUES ($1, 'EVN', 'Zoom Events') RETURNING id",
    )
    .bind(company)
    .fetch_one(&migrator)
    .await
    .unwrap();
    sqlx::query(
        "SELECT initialize_reference_series($1, NULL, $2, false, 'JNL', 1, 'Test journal series')",
    )
    .bind(company)
    .bind(vertical)
    .execute(&migrator)
    .await
    .unwrap();
    for (kind, prefix) in [("bill", "BILL"), ("payment", "PAY"), ("expense", "EXP")] {
        ok(
            &app,
            "PUT",
            &format!("/companies/{company}/document-sequences"),
            &token,
            Some(&json!({"document_kind": kind, "prefix": prefix, "next_number": 1}).to_string()),
        )
        .await;
    }
    let plain = ok(
        &app,
        "POST",
        &format!("/companies/{company}/tax-codes"),
        &token,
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
    let tax = plain["id"].as_str().unwrap();
    let ewa = party(&app, &token, company, "EWA").await;
    let lmra = party(&app, &token, company, "LMRA").await;
    let utilities = party(&app, &token, company, "Utilities").await;
    let vertical_text = vertical.to_string();

    account_for(
        &app,
        &token,
        company,
        "ewa",
        "EWA - Office",
        "EWA",
        "OFFICE",
        false,
        Some(1),
        "from_bill",
    )
    .await;
    account_for(
        &app,
        &token,
        company,
        "ewa",
        "EWA - Warehouse",
        "EWA",
        "WAREHOUSE",
        false,
        Some(1),
        "from_bill",
    )
    .await;
    account_for(
        &app,
        &token,
        company,
        "lmra",
        "LMRA - 123456",
        "LMRA",
        "123456",
        false,
        Some(1),
        "from_bill",
    )
    .await;
    account_for(
        &app,
        &token,
        company,
        "other",
        "Custom month end",
        "Utilities",
        "RENT",
        true,
        None,
        "month_end",
    )
    .await;
    account_for(
        &app,
        &token,
        company,
        "other",
        "Missing due",
        "Utilities",
        "MISS",
        false,
        Some(1),
        "from_bill",
    )
    .await;
    account_for(
        &app,
        &token,
        company,
        "other",
        "Paid at entry",
        "Utilities",
        "PAID",
        false,
        Some(1),
        "from_bill",
    )
    .await;

    let before_journals = journals(&migrator, company).await;
    let listed = obligations(&app, &token, company).await;
    let office_check = find_title(&listed, &format!("Check EWA - Office – {month_label}"));
    let warehouse_check = find_title(&listed, &format!("Check EWA - Warehouse – {month_label}"));
    let lmra_check = find_title(&listed, &format!("Check LMRA - 123456 – {month_label}"));
    assert_eq!(
        office_check["check_date"],
        format!("{year:04}-{month:02}-01")
    );
    assert_eq!(lmra_check["check_date"], format!("{year:04}-{month:02}-01"));
    assert_eq!(office_check["status"], "active");
    assert_ne!(office_check["id"], warehouse_check["id"]);

    let early_date = format!("{next_year:04}-{next_month:02}-05");
    let early_due = format!(
        "{next_year:04}-{next_month:02}-{:02}",
        if next_month == 2 { 28 } else { 20 }
    );
    let early_body = bill(
        &lmra,
        &vertical_text,
        &early_date,
        &early_due,
        "LMRA-EARLY",
        "123456",
        tax,
        &expense,
        "25.000",
        Some("early-lmra"),
    );
    let early = ok(
        &app,
        "POST",
        &format!("/companies/{company}/bills"),
        &token,
        Some(&early_body),
    )
    .await;
    let early_again = ok(
        &app,
        "POST",
        &format!("/companies/{company}/bills"),
        &token,
        Some(&early_body),
    )
    .await;
    assert_eq!(early["id"], early_again["id"]);
    let after_early = obligations(&app, &token, company).await;
    let early_pay = find_bill(&after_early, early["id"].as_str().unwrap());
    assert_eq!(early_pay["title"], "Pay LMRA - 123456 – LMRA-EARLY");
    assert_eq!(early_pay["payment_due"], early_due);
    assert_eq!(early_pay["payment_due_state"], "known");
    let early_checks: Vec<&Value> = rows(&after_early)
        .iter()
        .filter(|row| {
            row["reminder_role"] == "check" && row["title"].as_str().unwrap().contains("LMRA")
        })
        .collect();
    assert_eq!(early_checks.len(), 2);
    assert!(early_checks.iter().any(|row| {
        row["billing_period"] == format!("{next_year:04}-{next_month:02}-01")
            && row["status"] == "completed"
    }));
    assert_eq!(
        find_title(&after_early, lmra_check["title"].as_str().unwrap())["status"],
        "active"
    );

    let ambiguous = ok(
        &app,
        "POST",
        &format!("/companies/{company}/bills"),
        &token,
        Some(&bill(
            &ewa,
            &vertical_text,
            &today,
            &today,
            "EWA-AMBIG",
            "METER",
            tax,
            &expense,
            "10.000",
            None,
        )),
    )
    .await;
    let asked = obligations(&app, &token, company).await;
    assert!(find_bill_optional(&asked, ambiguous["id"].as_str().unwrap()).is_none());
    let choice = rows(&asked)
        .iter()
        .find(|row| row["reminder_role"] == "choice")
        .expect("the EWA bill asks once");
    let warehouse_account = account_id(&app, &token, company, "EWA - Warehouse").await;
    ok(
        &app,
        "POST",
        &format!(
            "/companies/{company}/recurring-questions/{}/confirm",
            choice["id"].as_str().unwrap()
        ),
        &token,
        Some(&json!({"recurring_account_id": warehouse_account}).to_string()),
    )
    .await;
    let chosen = obligations(&app, &token, company).await;
    let ambiguous_pay = find_bill(&chosen, ambiguous["id"].as_str().unwrap());
    assert_eq!(ambiguous_pay["title"], "Pay EWA - Warehouse – EWA-AMBIG");
    assert!(
        rows(&chosen)
            .iter()
            .all(|row| row["reminder_role"] != "choice")
    );
    let mapped = ok(
        &app,
        "POST",
        &format!("/companies/{company}/bills"),
        &token,
        Some(&bill(
            &ewa,
            &vertical_text,
            &today,
            &today,
            "EWA-NEXT",
            "WAREHOUSE",
            tax,
            &expense,
            "11.000",
            None,
        )),
    )
    .await;
    let mapped_rows = obligations(&app, &token, company).await;
    assert_eq!(
        find_bill(&mapped_rows, mapped["id"].as_str().unwrap())["title"],
        "Pay EWA - Warehouse – EWA-NEXT"
    );
    assert!(
        rows(&mapped_rows)
            .iter()
            .all(|row| row["reminder_role"] != "choice")
    );

    let office_bill = ok(
        &app,
        "POST",
        &format!("/companies/{company}/bills"),
        &token,
        Some(&bill(
            &ewa,
            &vertical_text,
            &today,
            &today,
            "EWA-100",
            "OFFICE",
            tax,
            &expense,
            "100.000",
            Some("office-bill"),
        )),
    )
    .await;
    let contradictory = ok(
        &app,
        "POST",
        &format!("/companies/{company}/bills"),
        &token,
        Some(&bill(
            &utilities,
            &vertical_text,
            &format!("{year:04}-{month:02}-10"),
            &format!("{year:04}-{month:02}-15"),
            "RENT-ODD",
            "RENT",
            tax,
            &expense,
            "15.000",
            None,
        )),
    )
    .await;
    let leap = ok(
        &app,
        "POST",
        &format!("/companies/{company}/bills"),
        &token,
        Some(&bill(
            &utilities,
            &vertical_text,
            "2028-02-10",
            "2028-02-29",
            "RENT-LEAP",
            "RENT",
            tax,
            &expense,
            "12.000",
            None,
        )),
    )
    .await;
    let common = ok(
        &app,
        "POST",
        &format!("/companies/{company}/bills"),
        &token,
        Some(&bill(
            &utilities,
            &vertical_text,
            "2027-02-10",
            "2027-02-28",
            "RENT-COMMON",
            "RENT",
            tax,
            &expense,
            "12.000",
            None,
        )),
    )
    .await;
    let dates = obligations(&app, &token, company).await;
    let odd = find_bill(&dates, contradictory["id"].as_str().unwrap());
    assert_eq!(odd["payment_due_state"], "needs_review");
    assert!(odd["payment_due"].is_null());
    assert_eq!(find_check(&dates, "2028-02-01")["check_date"], "2028-02-29");
    assert_eq!(find_check(&dates, "2027-02-01")["check_date"], "2027-02-28");
    assert_eq!(
        find_bill(&dates, leap["id"].as_str().unwrap())["payment_due"],
        "2028-02-29"
    );
    assert_eq!(
        find_bill(&dates, common["id"].as_str().unwrap())["payment_due"],
        "2027-02-28"
    );

    let missing = ok(
        &app,
        "POST",
        &format!("/companies/{company}/expenses"),
        &token,
        Some(&expense_body(
            Some(&utilities),
            &vertical_text,
            "employee",
            &today,
            None,
            "MISS",
            tax,
            &expense,
            "8.000",
        )),
    )
    .await;
    let paid = ok(
        &app,
        "POST",
        &format!("/companies/{company}/expenses"),
        &token,
        Some(&expense_body(
            Some(&utilities),
            &vertical_text,
            "paid",
            &today,
            Some(&cash),
            "PAID",
            tax,
            &expense,
            "9.000",
        )),
    )
    .await;
    let money = obligations(&app, &token, company).await;
    let missing_pay = find_expense(&money, missing["id"].as_str().unwrap());
    assert_eq!(missing_pay["payment_due_state"], "needs_review");
    assert!(missing_pay["payment_due"].is_null());
    assert!(find_expense_optional(&money, paid["id"].as_str().unwrap()).is_none());
    assert_eq!(journals(&migrator, company).await, before_journals);
    assert_eq!(payments(&migrator, company).await, 0);

    let posted = ok(
        &app,
        "POST",
        &format!(
            "/companies/{company}/bills/{}/post",
            office_bill["id"].as_str().unwrap()
        ),
        &token,
        Some(
            &json!({"version": office_bill["version"], "idempotency_key": "post-office"})
                .to_string(),
        ),
    )
    .await;
    let opened = ok(
        &app,
        "GET",
        &format!(
            "/companies/{company}/bills/{}",
            office_bill["id"].as_str().unwrap()
        ),
        &token,
        None,
    )
    .await;
    assert_eq!(opened["id"], office_bill["id"]);
    assert_eq!(opened["due_date"], today);
    let denied = call(
        &app,
        "GET",
        &format!(
            "/companies/{company}/bills/{}",
            office_bill["id"].as_str().unwrap()
        ),
        &outsider,
        None,
    )
    .await;
    assert_ne!(denied.0, StatusCode::OK, "{}", denied.1);

    ok(
        &app,
        "POST",
        &format!("/companies/{company}/supplier-payments"),
        &token,
        Some(&payment(
            &ewa,
            &vertical_text,
            &today,
            &cash,
            "40.000",
            "pay-office-40",
            office_bill["id"].as_str().unwrap(),
            "40.000",
        )),
    )
    .await;
    let partial_rows = obligations(&app, &token, company).await;
    let partial = find_bill(&partial_rows, office_bill["id"].as_str().unwrap());
    assert_eq!(partial["outstanding_amount"], "60.000");
    assert_eq!(partial["status"], "active");
    let settling = ok(
        &app,
        "POST",
        &format!("/companies/{company}/supplier-payments"),
        &token,
        Some(&payment(
            &ewa,
            &vertical_text,
            &today,
            &cash,
            "60.000",
            "pay-office-60",
            office_bill["id"].as_str().unwrap(),
            "60.000",
        )),
    )
    .await;
    let settled_rows = obligations(&app, &token, company).await;
    let settled = find_bill(&settled_rows, office_bill["id"].as_str().unwrap());
    assert_eq!(settled["outstanding_amount"], "0.000");
    assert_eq!(settled["status"], "completed");
    ok(
        &app,
        "POST",
        &format!(
            "/companies/{company}/supplier-payments/{}/reverse",
            settling["id"].as_str().unwrap()
        ),
        &token,
        Some(
            &json!({
                "idempotency_key": "reverse-office-60",
                "reversal_date": today,
                "reason": "Payment entered against the wrong bill"
            })
            .to_string(),
        ),
    )
    .await;
    let reopened_rows = obligations(&app, &token, company).await;
    let reopened = find_bill(&reopened_rows, office_bill["id"].as_str().unwrap());
    assert_eq!(reopened["status"], "active");
    assert_eq!(reopened["outstanding_amount"], "60.000");
    let due = reopened["next_due"].as_str().unwrap().to_owned();
    ok(
        &app,
        "POST",
        &format!(
            "/companies/{company}/obligations/{}",
            reopened["id"].as_str().unwrap()
        ),
        &token,
        Some(
            &json!({
                "kind": reopened["kind"],
                "title": reopened["title"],
                "next_due": due,
                "action": "snooze",
                "snooze_until": "2026-12-01",
                "version": reopened["version"]
            })
            .to_string(),
        ),
    )
    .await;
    let snoozed_rows = obligations(&app, &token, company).await;
    let snoozed = find_bill(&snoozed_rows, office_bill["id"].as_str().unwrap());
    assert_eq!(snoozed["next_due"], due);
    assert_eq!(snoozed["status"], "snoozed");
    assert_eq!(snoozed["snooze_until"], "2026-12-01");

    run_due_obligations(&migrator).await.unwrap();
    let tasks = open_tasks(&migrator, company).await;
    let reminders = obligation_count(&migrator, company).await;
    run_due_obligations(&migrator).await.unwrap();
    assert_eq!(open_tasks(&migrator, company).await, tasks);
    assert_eq!(obligation_count(&migrator, company).await, reminders);
    let _ = posted;
    reset(&migrator).await;
}

fn month_name(month: i32) -> &'static str {
    match month {
        1 => "January",
        2 => "February",
        3 => "March",
        4 => "April",
        5 => "May",
        6 => "June",
        7 => "July",
        8 => "August",
        9 => "September",
        10 => "October",
        11 => "November",
        _ => "December",
    }
}

fn date_parts(text: &str) -> (i32, i32, i32) {
    let mut parts = text.split('-');
    (
        parts.next().unwrap().parse().unwrap(),
        parts.next().unwrap().parse().unwrap(),
        parts.next().unwrap().parse().unwrap(),
    )
}

fn rows(list: &Value) -> &[Value] {
    list["obligations"].as_array().unwrap()
}

fn find_title<'a>(list: &'a Value, title: &str) -> &'a Value {
    rows(list)
        .iter()
        .find(|row| row["title"] == title)
        .unwrap_or_else(|| panic!("missing {title} in {list}"))
}

fn find_bill<'a>(list: &'a Value, bill_id: &str) -> &'a Value {
    find_bill_optional(list, bill_id).unwrap_or_else(|| panic!("missing bill {bill_id} in {list}"))
}

fn find_bill_optional<'a>(list: &'a Value, bill_id: &str) -> Option<&'a Value> {
    rows(list)
        .iter()
        .find(|row| row["reminder_role"] == "payment" && row["linked_bill_id"] == bill_id)
}

fn find_expense<'a>(list: &'a Value, expense_id: &str) -> &'a Value {
    find_expense_optional(list, expense_id)
        .unwrap_or_else(|| panic!("missing expense {expense_id} in {list}"))
}

fn find_expense_optional<'a>(list: &'a Value, expense_id: &str) -> Option<&'a Value> {
    rows(list)
        .iter()
        .find(|row| row["reminder_role"] == "payment" && row["linked_expense_id"] == expense_id)
}

fn find_check<'a>(list: &'a Value, period: &str) -> &'a Value {
    rows(list)
        .iter()
        .find(|row| row["reminder_role"] == "check" && row["billing_period"] == period)
        .unwrap_or_else(|| panic!("missing check {period} in {list}"))
}

async fn obligations(app: &axum::Router, token: &str, company: Uuid) -> Value {
    ok(
        app,
        "GET",
        &format!("/companies/{company}/obligations"),
        token,
        None,
    )
    .await
}

async fn account_id(app: &axum::Router, token: &str, company: Uuid, title: &str) -> String {
    let listed = ok(
        app,
        "GET",
        &format!("/companies/{company}/recurring-accounts"),
        token,
        None,
    )
    .await;
    listed["accounts"]
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["title"] == title)
        .unwrap()["id"]
        .as_str()
        .unwrap()
        .to_owned()
}

async fn account_for(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    kind: &str,
    title: &str,
    supplier: &str,
    reference: &str,
    month_end: bool,
    check_day: Option<i32>,
    payment_rule: &str,
) {
    ok(
        app,
        "POST",
        &format!("/companies/{company}/recurring-accounts"),
        token,
        Some(
            &json!({
                "kind": kind,
                "title": title,
                "supplier_name": supplier,
                "account_reference": reference,
                "responsible_username": "recurring.admin",
                "check_month_end": month_end,
                "check_day": check_day,
                "payment_rule": payment_rule,
                "reminders_enabled": true
            })
            .to_string(),
        ),
    )
    .await;
}

fn bill(
    supplier: &str,
    vertical: &str,
    date: &str,
    due: &str,
    number: &str,
    reference: &str,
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
        "due_date": due,
        "supplier_document_number": number,
        "reference": reference,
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

fn expense_body(
    supplier: Option<&str>,
    vertical: &str,
    settlement: &str,
    date: &str,
    cash: Option<&str>,
    reference: &str,
    tax: &str,
    account: &str,
    price: &str,
) -> String {
    json!({
        "organization_id": supplier,
        "vertical_id": vertical,
        "settlement": settlement,
        "expense_date": date,
        "cash_account_id": cash,
        "reference": reference,
        "description": reference,
        "supplier_document_number": reference,
        "lines": [{
            "description": reference,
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

fn payment(
    supplier: &str,
    vertical: &str,
    date: &str,
    cash: &str,
    amount: &str,
    key: &str,
    target: &str,
    allocated: &str,
) -> String {
    json!({
        "organization_id": supplier,
        "vertical_id": vertical,
        "payment_date": date,
        "cash_account_id": cash,
        "amount": amount,
        "reference": key,
        "description": "Supplier payment",
        "liability_role": "accounts_payable",
        "idempotency_key": key,
        "allocations": [{"target_id": target, "amount": allocated}]
    })
    .to_string()
}

async fn journals(pool: &PgPool, company: Uuid) -> i64 {
    sqlx::query_scalar("SELECT COUNT(*) FROM journals WHERE company_id = $1")
        .bind(company)
        .fetch_one(pool)
        .await
        .unwrap()
}

async fn payments(pool: &PgPool, company: Uuid) -> i64 {
    sqlx::query_scalar("SELECT COUNT(*) FROM supplier_payments WHERE company_id = $1")
        .bind(company)
        .fetch_one(pool)
        .await
        .unwrap()
}

async fn open_tasks(pool: &PgPool, company: Uuid) -> i64 {
    sqlx::query_scalar(
        "SELECT COUNT(*) FROM record_activities
         WHERE company_id = $1 AND record_kind = 'company_obligation' AND state = 'open'",
    )
    .bind(company)
    .fetch_one(pool)
    .await
    .unwrap()
}

async fn obligation_count(pool: &PgPool, company: Uuid) -> i64 {
    sqlx::query_scalar("SELECT COUNT(*) FROM company_obligations WHERE company_id = $1")
        .bind(company)
        .fetch_one(pool)
        .await
        .unwrap()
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
    sqlx::query("DELETE FROM supplier_payment_allocations WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Recurring %')")
        .execute(pool).await.unwrap();
    sqlx::query("DELETE FROM supplier_payments WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Recurring %')")
        .execute(pool).await.unwrap();
    sqlx::query("DELETE FROM supplier_bills WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Recurring %')")
        .execute(pool).await.unwrap();
    sqlx::query("DELETE FROM direct_expenses WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Recurring %')")
        .execute(pool).await.unwrap();
    sqlx::query("DELETE FROM journals WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Recurring %')")
        .execute(pool).await.unwrap();
    sqlx::query("DELETE FROM purchase_idempotency_keys WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Recurring %')")
        .execute(pool).await.unwrap();
    sqlx::query("DELETE FROM companies WHERE name LIKE 'Test Recurring %'")
        .execute(pool)
        .await
        .unwrap();
    sqlx::query("DELETE FROM users WHERE username LIKE 'recurring.%'")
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

async fn party(app: &axum::Router, token: &str, company: Uuid, name: &str) -> String {
    let created = ok(
        app,
        "POST",
        &format!("/companies/{company}/organizations"),
        token,
        Some(
            &json!({
                "name": name,
                "is_customer": false,
                "is_supplier": true,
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
