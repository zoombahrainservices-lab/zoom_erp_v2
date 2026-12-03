use std::sync::Arc;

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

const PASSWORD: &str = "rental-admin-pass";

#[tokio::test]
#[ignore = "requires the migrated zoom_accounting_test database"]
async fn property_rent_uses_explicit_period_and_does_not_follow_the_payment() {
    let migrator = migrator_pool();
    assert_eq!(current_database(&migrator).await, "zoom_accounting_test");
    migrate(&migrator).await.unwrap();
    reset(&migrator).await;
    create_company(&migrator, "Test Rental Profit")
        .await
        .unwrap();
    create_user(&migrator, "rental.admin", PASSWORD, false)
        .await
        .unwrap();
    create_user(&migrator, "rental.viewer", PASSWORD, false)
        .await
        .unwrap();
    create_user(&migrator, "rental.limited", PASSWORD, false)
        .await
        .unwrap();
    grant_membership(
        &migrator,
        "rental.admin",
        "Test Rental Profit",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    let app = app(test_config());
    let pool = lazy_pool(&test_config());
    let token = sign_in(&app, "rental.admin").await;
    let company = company_id(&migrator, "Test Rental Profit").await;
    let admin_id: Uuid = sqlx::query_scalar("SELECT id FROM users WHERE username = 'rental.admin'")
        .fetch_one(&migrator)
        .await
        .unwrap();
    let books = setup(&app, &token, &migrator, company).await;
    let other_vertical: Uuid = sqlx::query_scalar(
        "INSERT INTO business_verticals (company_id, code, name)
         VALUES ($1, 'OTH', 'Other vertical') RETURNING id",
    )
    .bind(company)
    .fetch_one(&migrator)
    .await
    .unwrap();
    grant_membership(
        &migrator,
        "rental.viewer",
        "Test Rental Profit",
        "viewer",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    grant_membership(
        &migrator,
        "rental.limited",
        "Test Rental Profit",
        "accountant",
        &VerticalGrant::Selected(vec!["OTH".into()]),
    )
    .await
    .unwrap();

    let activities = ok(
        &app,
        "GET",
        &format!("/companies/{company}/business-results/activities"),
        &token,
        None,
    )
    .await;
    let office = activities["activities"]
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["code"] == "OFFICE_RENT")
        .unwrap()["id"]
        .as_str()
        .unwrap()
        .to_owned();
    let warehouse = activities["activities"]
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["code"] == "WAREHOUSE_RENT")
        .unwrap()["id"]
        .as_str()
        .unwrap()
        .to_owned();
    let journals_before_group = journals(&migrator, company).await;
    let property = ok(
        &app,
        "POST",
        &format!("/companies/{company}/business-results/activities"),
        &token,
        Some(&json!({"name": "Edama Offices", "rental_category_id": office}).to_string()),
    )
    .await;
    let property_id = property["id"].as_str().unwrap();
    assert_eq!(
        property["rental_category_id"].as_str(),
        Some(office.as_str())
    );
    assert_eq!(
        journals(&migrator, company).await,
        journals_before_group,
        "adding a rental group must not post a journal"
    );
    let other_property = ok(
        &app,
        "POST",
        &format!("/companies/{company}/business-results/activities"),
        &token,
        Some(&json!({"name": "Hidd Warehouse", "rental_category_id": warehouse}).to_string()),
    )
    .await;
    let other_property_id = other_property["id"].as_str().unwrap();
    let listed = ok(
        &app,
        "GET",
        &format!("/companies/{company}/business-results/activities"),
        &token,
        None,
    )
    .await;
    let saved = listed["activities"]
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["id"].as_str() == Some(property_id))
        .expect("created office rental group missing from the activity list");
    assert_eq!(saved["name"], "Edama Offices");
    assert_eq!(saved["rental_category_id"].as_str(), Some(office.as_str()));
    let group_list = ok(
        &app,
        "GET",
        &format!("/companies/{company}/business-results/groups"),
        &token,
        None,
    )
    .await;
    assert!(
        group_list["groups"].as_array().unwrap().iter().any(|row| {
            row["activity_id"].as_str() == Some(property_id) && row["name"] == "Edama Offices"
        }),
        "created rental group missing from reporting groups: {group_list}"
    );
    ok(
        &app,
        "PUT",
        &format!("/companies/{company}/business-results/activities/{property_id}"),
        &token,
        Some(&json!({"name": "Edama Tower"}).to_string()),
    )
    .await;
    let renamed_groups = ok(
        &app,
        "GET",
        &format!("/companies/{company}/business-results/groups"),
        &token,
        None,
    )
    .await;
    assert!(
        renamed_groups["groups"]
            .as_array()
            .unwrap()
            .iter()
            .any(|row| {
                row["activity_id"].as_str() == Some(property_id) && row["name"] == "Edama Tower"
            }),
        "renaming the activity did not update the group the screen lists: {renamed_groups}"
    );
    ok(
        &app,
        "PUT",
        &format!("/companies/{company}/business-results/activities/{property_id}"),
        &token,
        Some(&json!({"name": "Edama Offices"}).to_string()),
    )
    .await;

    let mut invoice_ids = Vec::new();
    for index in 1..=10 {
        let customer = party(
            &app,
            &token,
            company,
            &format!("Tenant {index}"),
            true,
            &format!("2200005{index:02}"),
        )
        .await;
        let created = ok(
            &app,
            "POST",
            &format!("/companies/{company}/jobs"),
            &token,
            Some(&rent_body(
                &books,
                &admin_id,
                property_id,
                &customer,
                &format!("Unit {index}"),
                "100.000",
                &format!("tenant-{index}"),
            )),
        )
        .await;
        let job_id = created["job"]["id"].as_str().unwrap();
        invoice_ids.push((customer, job_id.to_owned()));
    }
    let created_drafts = run_recurring_billing_on(&pool, day("2026-12-01"))
        .await
        .unwrap();
    assert!(created_drafts >= 10, "{created_drafts}");
    let mut issued = Vec::new();
    for (index, (customer, job_id)) in invoice_ids.iter().enumerate() {
        let history = job_history(&app, &token, company, job_id).await;
        assert_eq!(history[0]["period"], "2026-12-01");
        let invoice_id = history[0]["invoice_id"].as_str().unwrap().to_owned();
        let invoice = issue(
            &app,
            &token,
            company,
            &invoice_id,
            &format!("issue-tenant-{}", index + 1),
        )
        .await;
        let stamped: (Uuid, String, String) = sqlx::query_as(
            "SELECT activity_id, rental_period::text, rental_period_end::text
             FROM sales_invoices WHERE id = $1",
        )
        .bind(Uuid::parse_str(&invoice_id).unwrap())
        .fetch_one(&migrator)
        .await
        .unwrap();
        assert_eq!(stamped.0.to_string(), property_id);
        assert_eq!(stamped.1, "2026-12-01");
        assert_eq!(stamped.2, "2026-12-31");
        issued.push((
            customer.clone(),
            invoice_id,
            invoice["document_number"].as_str().unwrap().to_owned(),
        ));
    }

    let unrelated_customer = party(&app, &token, company, "Other Tenant", true, "220000599").await;
    let unrelated = ok(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        &token,
        Some(&rent_body(
            &books,
            &admin_id,
            other_property_id,
            &unrelated_customer,
            "Warehouse bay",
            "999.000",
            "other-property",
        )),
    )
    .await;
    run_recurring_billing_on(&pool, day("2026-12-01"))
        .await
        .unwrap();
    let other_history = job_history(
        &app,
        &token,
        company,
        unrelated["job"]["id"].as_str().unwrap(),
    )
    .await;
    issue(
        &app,
        &token,
        company,
        other_history[0]["invoice_id"].as_str().unwrap(),
        "issue-other-property",
    )
    .await;

    let supplier = party(&app, &token, company, "Edama", false, "220000700").await;
    let journals_before = journals(&migrator, company).await;
    let draft = ok(
        &app,
        "POST",
        &format!("/companies/{company}/bills"),
        &token,
        Some(&bill(
            &books,
            &supplier,
            "2026-12-05",
            "EDAMA-DEC",
            "500.000",
        )),
    )
    .await;
    let bill_id = draft["id"].as_str().unwrap();
    let posted = ok(
        &app,
        "POST",
        &format!("/companies/{company}/bills/{bill_id}/post"),
        &token,
        Some(
            &json!({"version": draft["version"], "idempotency_key": "edama-dec-post"}).to_string(),
        ),
    )
    .await;
    let uneven = call(
        &app,
        "POST",
        &format!("/companies/{company}/rental-shares"),
        &token,
        Some(
            &json!({
                "source_kind": "supplier_bill",
                "source_id": bill_id,
                "shares": [{
                    "property_activity_id": property_id,
                    "period": "2026-12-01",
                    "role": "landlord_rent",
                    "amount": "499.999"
                }]
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(uneven.0, StatusCode::UNPROCESSABLE_ENTITY, "{}", uneven.1);
    assert!(uneven.1.contains("rental_shares"), "{}", uneven.1);
    assert_eq!(journals(&migrator, company).await, journals_before + 1);
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/rental-shares"),
        &token,
        Some(
            &json!({
                "source_kind": "supplier_bill",
                "source_id": bill_id,
                "shares": [{
                    "property_activity_id": property_id,
                    "period": "2026-12-15",
                    "role": "landlord_rent",
                    "amount": "500.000"
                }]
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(
        journals(&migrator, company).await,
        journals_before + 1,
        "saving a rental share must not post another journal"
    );

    let summary = ok(
        &app,
        "GET",
        &format!(
            "/companies/{company}/rental-summary?source_kind=supplier_bill&source_id={bill_id}&as_of=2026-12-31"
        ),
        &token,
        None,
    )
    .await;
    let tenants = summary["shares"][0]["result"]["tenants"]
        .as_array()
        .unwrap();
    assert_eq!(tenants.len(), 10, "{summary}");
    assert_eq!(
        summary["shares"][0]["result"]["summary"]["tenant_rent_earned"],
        "1000.000"
    );
    assert_eq!(
        summary["shares"][0]["result"]["summary"]["rental_margin_before_other_costs"],
        "500.000"
    );
    assert_eq!(posted["state"], "posted");
    assert_eq!(
        summary["shares"][0]["result"]["summary"]["landlord_rent_cost"],
        "500.000"
    );

    let hidd_bill = post_bill(
        &app,
        &token,
        company,
        &books,
        &supplier,
        "HIDD-DEC",
        "300.000",
        "hidd-bill",
    )
    .await;
    share_bill(
        &app,
        &token,
        company,
        &hidd_bill,
        other_property_id,
        "300.000",
    )
    .await;
    let salmabad = ok(
        &app,
        "POST",
        &format!("/companies/{company}/business-results/activities"),
        &token,
        Some(&json!({"name": "Salmabad Warehouse", "rental_category_id": warehouse}).to_string()),
    )
    .await;
    let salmabad_id = salmabad["id"].as_str().unwrap();
    let salmabad_tenant = party(&app, &token, company, "Salmabad Tenant", true, "220000588").await;
    let salmabad_job = ok(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        &token,
        Some(&rent_body(
            &books,
            &admin_id,
            salmabad_id,
            &salmabad_tenant,
            "Bay 2",
            "200.000",
            "salmabad-tenant",
        )),
    )
    .await;
    run_recurring_billing_on(&pool, day("2026-12-01"))
        .await
        .unwrap();
    let salmabad_history = job_history(
        &app,
        &token,
        company,
        salmabad_job["job"]["id"].as_str().unwrap(),
    )
    .await;
    issue(
        &app,
        &token,
        company,
        salmabad_history[0]["invoice_id"].as_str().unwrap(),
        "issue-salmabad",
    )
    .await;
    let salmabad_bill = post_bill(
        &app,
        &token,
        company,
        &books,
        &supplier,
        "SALM-DEC",
        "80.000",
        "salmabad-bill",
    )
    .await;
    share_bill(&app, &token, company, &salmabad_bill, salmabad_id, "80.000").await;

    let office_again = bill_summary(&app, &token, company, bill_id).await;
    assert_eq!(
        office_again["shares"][0]["result"]["tenants"]
            .as_array()
            .unwrap()
            .len(),
        10
    );
    assert_eq!(
        office_again["shares"][0]["result"]["summary"]["landlord_rent_cost"],
        "500.000"
    );
    assert_eq!(
        office_again["shares"][0]["result"]["summary"]["tenant_rent_earned"],
        "1000.000"
    );
    let hidd_summary = bill_summary(&app, &token, company, &hidd_bill).await;
    assert_eq!(
        hidd_summary["shares"][0]["result"]["tenants"]
            .as_array()
            .unwrap()
            .len(),
        1
    );
    assert_eq!(
        hidd_summary["shares"][0]["result"]["summary"]["tenant_rent_earned"],
        "999.000"
    );
    assert_eq!(
        hidd_summary["shares"][0]["result"]["summary"]["landlord_rent_cost"],
        "300.000"
    );
    let salmabad_summary = bill_summary(&app, &token, company, &salmabad_bill).await;
    assert_eq!(
        salmabad_summary["shares"][0]["result"]["tenants"]
            .as_array()
            .unwrap()
            .len(),
        1
    );
    assert_eq!(
        salmabad_summary["shares"][0]["result"]["summary"]["tenant_rent_earned"],
        "200.000"
    );
    assert_eq!(
        salmabad_summary["shares"][0]["result"]["summary"]["landlord_rent_cost"],
        "80.000"
    );
    let warehouses = ok(
        &app,
        "GET",
        &format!("/companies/{company}/rental-result?category=warehouse&period=2026-12-01&as_of=2026-12-31"),
        &token,
        None,
    )
    .await;
    assert_eq!(warehouses["category"]["label"], "Warehouse Rental");
    assert_eq!(warehouses["group"]["name"], "All");
    assert_eq!(warehouses["summary"]["tenant_rent_earned"], "1199.000");
    assert_eq!(warehouses["summary"]["landlord_rent_cost"], "380.000");
    let grouped = warehouses["groups"].as_array().unwrap();
    assert_eq!(grouped.len(), 2, "{warehouses}");
    let offices = ok(
        &app,
        "GET",
        &format!(
            "/companies/{company}/rental-result?category=office&period=2026-12-01&as_of=2026-12-31"
        ),
        &token,
        None,
    )
    .await;
    let office_names: Vec<&str> = offices["groups"]
        .as_array()
        .unwrap()
        .iter()
        .map(|group| group["name"].as_str().unwrap())
        .collect();
    assert_eq!(office_names, vec!["Edama Offices"], "{offices}");
    let earned_sum: f64 = grouped
        .iter()
        .map(|group| {
            group["summary"]["tenant_rent_earned"]
                .as_str()
                .unwrap()
                .parse::<f64>()
                .unwrap()
        })
        .sum();
    assert!((earned_sum - 1199.0).abs() < 0.001, "{earned_sum}");

    for (index, (customer, invoice_id, _)) in issued.iter().take(8).enumerate() {
        ok(
            &app,
            "POST",
            &format!("/companies/{company}/receipts"),
            &token,
            Some(&receipt(
                &books,
                customer,
                "2026-12-20",
                "100.000",
                &format!("collect-{index}"),
                invoice_id,
            )),
        )
        .await;
    }
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/supplier-payments"),
        &token,
        Some(&payment(
            &books,
            &supplier,
            "2026-12-28",
            "500.000",
            "pay-edama",
            bill_id,
        )),
    )
    .await;

    let december = result(
        &app,
        &token,
        company,
        property_id,
        "2026-12-01",
        "2026-12-31",
    )
    .await;
    assert_eq!(december["summary"]["tenant_rent_earned"], "1000.000");
    assert_eq!(december["summary"]["landlord_rent_cost"], "500.000");
    assert_eq!(
        december["summary"]["rental_margin_before_other_costs"],
        "500.000"
    );
    assert_eq!(december["summary"]["rent_collected"], "800.000");
    assert_eq!(december["summary"]["tenant_outstanding"], "200.000");
    assert_eq!(december["summary"]["landlord_paid"], "500.000");
    assert_eq!(december["summary"]["net_cash"], "300.000");
    assert_eq!(december["tenants"].as_array().unwrap().len(), 10);

    let expense = ok(
        &app,
        "POST",
        &format!("/companies/{company}/expenses"),
        &token,
        Some(&expense_body(&books, "2026-12-29", "25.000")),
    )
    .await;
    let expense_id = expense["id"].as_str().unwrap();
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/expenses/{expense_id}/post"),
        &token,
        Some(
            &json!({"version": expense["version"], "idempotency_key": "other-cost-post"})
                .to_string(),
        ),
    )
    .await;
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/rental-shares"),
        &token,
        Some(
            &json!({
                "source_kind": "direct_expense",
                "source_id": expense_id,
                "shares": [{
                    "property_activity_id": property_id,
                    "period": "2026-12-01",
                    "role": "other",
                    "amount": "25.000"
                }]
            })
            .to_string(),
        ),
    )
    .await;
    let with_other = result(
        &app,
        &token,
        company,
        property_id,
        "2026-12-01",
        "2026-12-31",
    )
    .await;
    assert_eq!(
        with_other["summary"]["rental_margin_before_other_costs"],
        "500.000"
    );
    assert_eq!(with_other["summary"]["other_property_costs"], "25.000");
    assert_eq!(with_other["summary"]["margin_after_other_costs"], "475.000");
    assert_eq!(with_other["summary"]["net_cash"], "275.000");
    assert_eq!(with_other["summary"]["tenant_outstanding"], "200.000");

    for (index, (customer, invoice_id, _)) in issued.iter().skip(8).enumerate() {
        ok(
            &app,
            "POST",
            &format!("/companies/{company}/receipts"),
            &token,
            Some(&receipt(
                &books,
                customer,
                "2027-01-15",
                "100.000",
                &format!("collect-late-{index}"),
                invoice_id,
            )),
        )
        .await;
    }
    let current = result(
        &app,
        &token,
        company,
        property_id,
        "2026-12-01",
        "2027-01-31",
    )
    .await;
    assert_eq!(current["summary"]["tenant_outstanding"], "0.000");
    assert_eq!(
        current["summary"]["rental_margin_before_other_costs"],
        "500.000"
    );
    assert_eq!(current["summary"]["net_cash"], "475.000");
    let still_december = result(
        &app,
        &token,
        company,
        property_id,
        "2026-12-01",
        "2026-12-31",
    )
    .await;
    assert_eq!(still_december["summary"]["tenant_outstanding"], "200.000");
    assert_eq!(
        still_december["summary"]["rental_margin_before_other_costs"],
        "500.000"
    );
    assert_eq!(still_december["summary"]["net_cash"], "275.000");

    let quarterly = ok(
        &app,
        "POST",
        &format!("/companies/{company}/bills"),
        &token,
        Some(&bill(
            &books,
            &supplier,
            "2026-01-02",
            "EDAMA-Q1",
            "300.000",
        )),
    )
    .await;
    let quarterly_id = quarterly["id"].as_str().unwrap();
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/bills/{quarterly_id}/post"),
        &token,
        Some(
            &json!({"version": quarterly["version"], "idempotency_key": "edama-q1-post"})
                .to_string(),
        ),
    )
    .await;
    let quarter_summary = ok(
        &app,
        "POST",
        &format!("/companies/{company}/rental-shares"),
        &token,
        Some(
            &json!({
                "source_kind": "supplier_bill",
                "source_id": quarterly_id,
                "shares": [
                    {"property_activity_id": property_id, "period": "2026-01-01", "role": "landlord_rent", "amount": "100.000"},
                    {"property_activity_id": property_id, "period": "2026-02-01", "role": "landlord_rent", "amount": "100.000"},
                    {"property_activity_id": property_id, "period": "2026-03-01", "role": "landlord_rent", "amount": "100.000"}
                ]
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(quarter_summary["shares"].as_array().unwrap().len(), 3);
    let december_after_quarter = result(
        &app,
        &token,
        company,
        property_id,
        "2026-12-01",
        "2026-12-31",
    )
    .await;
    assert_eq!(
        december_after_quarter["summary"]["landlord_rent_cost"],
        "500.000"
    );
    let january = result(
        &app,
        &token,
        company,
        property_id,
        "2026-01-01",
        "2026-01-31",
    )
    .await;
    assert_eq!(january["summary"]["landlord_rent_cost"], "100.000");
    let other_result = result(
        &app,
        &token,
        company,
        other_property_id,
        "2026-12-01",
        "2026-12-31",
    )
    .await;
    assert_eq!(other_result["summary"]["tenant_rent_earned"], "999.000");
    assert_eq!(other_result["summary"]["landlord_rent_cost"], "300.000");
    assert_eq!(other_result["tenants"].as_array().unwrap().len(), 1);

    let hand = ok(
        &app,
        "POST",
        &format!("/companies/{company}/invoices"),
        &token,
        Some(&manual_invoice(
            &books,
            &issued[0].0,
            "2026-01-10",
            "40.000",
        )),
    )
    .await;
    let hand_issued = issue(
        &app,
        &token,
        company,
        hand["id"].as_str().unwrap(),
        "issue-hand",
    )
    .await;
    let before_link = result(
        &app,
        &token,
        company,
        property_id,
        "2026-01-01",
        "2026-01-31",
    )
    .await;
    assert_eq!(before_link["summary"]["tenant_rent_earned"], "0.000");
    let journals_at_link = journals(&migrator, company).await;
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/rental-income-links"),
        &token,
        Some(
            &json!({
                "invoice_number": hand_issued["document_number"],
                "property_activity_id": property_id,
                "period_start": "2026-01-01",
                "period_end": "2026-01-31"
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(journals(&migrator, company).await, journals_at_link);
    let linked = result(
        &app,
        &token,
        company,
        property_id,
        "2026-01-01",
        "2026-01-31",
    )
    .await;
    assert_eq!(linked["summary"]["tenant_rent_earned"], "40.000");
    assert_eq!(
        result(
            &app,
            &token,
            company,
            property_id,
            "2026-12-01",
            "2026-12-31"
        )
        .await["summary"]["tenant_rent_earned"],
        "1000.000"
    );

    ok(
        &app,
        "POST",
        &format!("/companies/{company}/customer-corrections"),
        &token,
        Some(&credit(&issued[0].1, "2027-01-20", "credit-january")),
    )
    .await;
    let after_credit_december = result(
        &app,
        &token,
        company,
        property_id,
        "2026-12-01",
        "2026-12-31",
    )
    .await;
    assert_eq!(
        after_credit_december["summary"]["tenant_rent_earned"],
        "1000.000"
    );
    assert_eq!(
        after_credit_december["summary"]["rental_margin_before_other_costs"],
        "500.000"
    );
    assert_eq!(
        after_credit_december["summary"]["tenant_outstanding"],
        "200.000"
    );
    let after_credit = result(
        &app,
        &token,
        company,
        property_id,
        "2026-12-01",
        "2027-01-31",
    )
    .await;
    assert_eq!(after_credit["summary"]["tenant_rent_earned"], "900.000");
    assert_eq!(
        after_credit["summary"]["rental_margin_before_other_costs"],
        "400.000"
    );

    let late_id: Uuid = sqlx::query_scalar(
        "SELECT id FROM customer_receipts WHERE company_id = $1 AND reference = 'collect-late-0'",
    )
    .bind(company)
    .fetch_one(&migrator)
    .await
    .unwrap();
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/receipts/{late_id}/reverse"),
        &token,
        Some(
            &json!({
                "idempotency_key": "reverse-late-0",
                "reversal_date": "2027-01-25",
                "reason": "Bank returned the January receipt"
            })
            .to_string(),
        ),
    )
    .await;
    let after_reversal = result(
        &app,
        &token,
        company,
        property_id,
        "2026-12-01",
        "2027-01-31",
    )
    .await;
    assert_eq!(after_reversal["summary"]["tenant_outstanding"], "100.000");
    assert_eq!(
        after_reversal["summary"]["rental_margin_before_other_costs"],
        "400.000"
    );
    let december_untouched = result(
        &app,
        &token,
        company,
        property_id,
        "2026-12-01",
        "2026-12-31",
    )
    .await;
    assert_eq!(
        december_untouched["summary"]["tenant_outstanding"],
        "200.000"
    );
    assert_eq!(december_untouched["summary"]["rent_collected"], "800.000");
    assert_eq!(
        december_untouched["summary"]["rental_margin_before_other_costs"],
        "500.000"
    );

    let viewer = sign_in(&app, "rental.viewer").await;
    let seen = result(
        &app,
        &viewer,
        company,
        property_id,
        "2026-12-01",
        "2026-12-31",
    )
    .await;
    assert_eq!(seen["summary"]["tenant_rent_earned"], "1000.000");
    let limited = sign_in(&app, "rental.limited").await;
    let denied = call(
        &app,
        "GET",
        &format!(
            "/companies/{company}/rental-result?property_id={property_id}&period=2026-12-01&as_of=2026-12-31"
        ),
        &limited,
        None,
    )
    .await;
    assert_eq!(denied.0, StatusCode::FORBIDDEN, "{}", denied.1);
    assert!(denied.1.contains("company_wide_required"), "{}", denied.1);
    let wrong_vertical = call(
        &app,
        "GET",
        &format!(
            "/companies/{company}/rental-result?property_id={property_id}&period=2026-12-01&as_of=2026-12-31&vertical={}",
            books.vertical
        ),
        &limited,
        None,
    )
    .await;
    assert_eq!(
        wrong_vertical.0,
        StatusCode::FORBIDDEN,
        "{}",
        wrong_vertical.1
    );
    let own_vertical = result_vertical(
        &app,
        &limited,
        company,
        property_id,
        "2026-12-31",
        &other_vertical.to_string(),
    )
    .await;
    assert_eq!(own_vertical["summary"]["tenant_rent_earned"], "0.000");
    assert_eq!(own_vertical["summary"]["landlord_rent_cost"], "0.000");
    assert!(own_vertical["tenants"].as_array().unwrap().is_empty());
}

struct Books {
    vertical: String,
    revenue: String,
    tax: String,
    cash: String,
    expense: String,
}

fn day(text: &str) -> CivilDate {
    CivilDate::parse(text).unwrap()
}

async fn result(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    property: &str,
    period: &str,
    as_of: &str,
) -> Value {
    ok(
        app,
        "GET",
        &format!(
            "/companies/{company}/rental-result?property_id={property}&period={period}&as_of={as_of}"
        ),
        token,
        None,
    )
    .await
}

async fn result_vertical(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    property: &str,
    as_of: &str,
    vertical: &str,
) -> Value {
    ok(
        app,
        "GET",
        &format!(
            "/companies/{company}/rental-result?property_id={property}&period=2026-12-01&as_of={as_of}&vertical={vertical}"
        ),
        token,
        None,
    )
    .await
}

fn rent_body(
    books: &Books,
    admin_id: &Uuid,
    property: &str,
    customer: &str,
    unit: &str,
    rent: &str,
    key: &str,
) -> String {
    json!({
        "name": unit,
        "kind": "recurring",
        "vertical_id": books.vertical,
        "organization_id": customer,
        "responsible_user_id": admin_id,
        "stage": "in_progress",
        "idempotency_key": key,
        "recurring": {
            "property_activity_id": property,
            "unit_label": unit,
            "rent_amount": rent,
            "currency_code": "BHD",
            "tax_code_id": books.tax,
            "revenue_account_id": books.revenue,
            "frequency": "monthly",
            "first_billing_date": "2026-12-01",
            "due_days": 0,
            "contract_end": "2026-12-31"
        }
    })
    .to_string()
}

async fn post_bill(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    books: &Books,
    supplier: &str,
    number: &str,
    price: &str,
    key: &str,
) -> String {
    let draft = ok(
        app,
        "POST",
        &format!("/companies/{company}/bills"),
        token,
        Some(&bill(books, supplier, "2026-12-05", number, price)),
    )
    .await;
    ok(
        app,
        "POST",
        &format!(
            "/companies/{company}/bills/{}/post",
            draft["id"].as_str().unwrap()
        ),
        token,
        Some(&json!({"version": draft["version"], "idempotency_key": key}).to_string()),
    )
    .await;
    draft["id"].as_str().unwrap().to_owned()
}

async fn share_bill(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    bill_id: &str,
    group_id: &str,
    amount: &str,
) {
    ok(
        app,
        "POST",
        &format!("/companies/{company}/rental-shares"),
        token,
        Some(
            &json!({
                "source_kind": "supplier_bill",
                "source_id": bill_id,
                "shares": [{
                    "property_activity_id": group_id,
                    "period": "2026-12-01",
                    "role": "landlord_rent",
                    "amount": amount
                }]
            })
            .to_string(),
        ),
    )
    .await;
}

async fn bill_summary(app: &axum::Router, token: &str, company: Uuid, bill_id: &str) -> Value {
    ok(
        app,
        "GET",
        &format!(
            "/companies/{company}/rental-summary?source_kind=supplier_bill&source_id={bill_id}&as_of=2026-12-31"
        ),
        token,
        None,
    )
    .await
}

fn bill(books: &Books, supplier: &str, date: &str, number: &str, price: &str) -> String {
    json!({
        "organization_id": supplier,
        "vertical_id": books.vertical,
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
            "tax_code_id": books.tax,
            "account_id": books.expense,
            "classification": "expense",
            "recoverable": true
        }]
    })
    .to_string()
}

fn expense_body(books: &Books, date: &str, price: &str) -> String {
    json!({
        "vertical_id": books.vertical,
        "settlement": "paid",
        "expense_date": date,
        "cash_account_id": books.cash,
        "description": "Property maintenance",
        "supplier_document_number": "",
        "lines": [{
            "description": "Property maintenance",
            "quantity": "1",
            "unit_price": price,
            "discount_kind": "amount",
            "discount_value": "0.000",
            "tax_code_id": books.tax,
            "account_id": books.expense,
            "classification": "expense",
            "recoverable": true
        }]
    })
    .to_string()
}

fn receipt(
    books: &Books,
    customer: &str,
    date: &str,
    amount: &str,
    key: &str,
    invoice_id: &str,
) -> String {
    json!({
        "idempotency_key": key,
        "organization_id": customer,
        "vertical_id": books.vertical,
        "receipt_date": date,
        "cash_account_id": books.cash,
        "amount": amount,
        "reference": key,
        "description": key,
        "allocations": [{"invoice_id": invoice_id, "amount": amount}]
    })
    .to_string()
}

fn payment(
    books: &Books,
    supplier: &str,
    date: &str,
    amount: &str,
    key: &str,
    bill_id: &str,
) -> String {
    json!({
        "organization_id": supplier,
        "vertical_id": books.vertical,
        "payment_date": date,
        "cash_account_id": books.cash,
        "amount": amount,
        "reference": key,
        "description": "Supplier payment",
        "liability_role": "accounts_payable",
        "idempotency_key": key,
        "allocations": [{"target_id": bill_id, "amount": amount}]
    })
    .to_string()
}

fn manual_invoice(books: &Books, customer: &str, date: &str, price: &str) -> String {
    json!({
        "organization_id": customer,
        "vertical_id": books.vertical,
        "document_date": date,
        "secondary_date": date,
        "reference": "hand-january",
        "description": "Hand invoice",
        "lines": [{
            "description": "Hand invoice",
            "quantity": "1",
            "unit_price": price,
            "discount_kind": "amount",
            "discount_value": "0.000",
            "tax_code_id": books.tax,
            "revenue_account_id": books.revenue
        }]
    })
    .to_string()
}

fn credit(invoice_id: &str, date: &str, key: &str) -> String {
    json!({
        "idempotency_key": key,
        "source_id": invoice_id,
        "kind": "credit",
        "correction_date": date,
        "reference": key,
        "description": key,
        "lines": [{
            "line_number": 1,
            "basis": "amount",
            "net_amount": "100.000"
        }]
    })
    .to_string()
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
    ok(
        app,
        "POST",
        &format!("/companies/{company}/fiscal-periods"),
        token,
        Some(
            &json!({"name": "2027", "starts_on": "2027-01-01", "ends_on": "2027-12-31"})
                .to_string(),
        ),
    )
    .await;
    let cash = account(app, token, company, "1200", "Cash", "asset", "asset").await;
    let receivable = account(app, token, company, "1100", "Receivable", "asset", "asset").await;
    let payable = account(
        app,
        token,
        company,
        "2000",
        "Payable",
        "liability",
        "liability",
    )
    .await;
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
    let expense = account(
        app,
        token,
        company,
        "5000",
        "Rent expense",
        "expense",
        "operating_expense",
    )
    .await;
    for (role, id) in [
        ("accounts_receivable", &receivable),
        ("accounts_payable", &payable),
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
    Books {
        vertical: vertical.to_string(),
        revenue,
        tax: tax["id"].as_str().unwrap().to_owned(),
        cash,
        expense,
    }
}

async fn party(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    name: &str,
    customer: bool,
    tax_identifier: &str,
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
                "is_supplier": !customer,
                "billing_address": "Manama",
                "tax_identifier": tax_identifier,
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
        Some(&json!({"version": draft["version"], "idempotency_key": key}).to_string()),
    )
    .await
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

async fn journals(pool: &PgPool, company: Uuid) -> i64 {
    sqlx::query_scalar("SELECT COUNT(*) FROM journals WHERE company_id = $1")
        .bind(company)
        .fetch_one(pool)
        .await
        .unwrap()
}

fn test_config() -> Config {
    let mut config = Config::from_env().expect("runtime configuration");
    config.database.name = "zoom_accounting_test".to_owned();
    config
}

fn migrator_pool() -> PgPool {
    let mut config = Config::migrator_from_env().expect("migrator configuration");
    config.database.name = "zoom_accounting_test".to_owned();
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
    let companies = "(SELECT id FROM companies WHERE name = 'Test Rental Profit')";
    for table in [
        "rental_income_links",
        "rental_cost_shares",
        "receipt_allocations",
        "customer_credit_allocations",
        "customer_corrections",
        "customer_receipts",
        "recurring_billing_periods",
        "sales_invoices",
        "recurring_agreements",
        "supplier_payment_allocations",
        "supplier_payments",
        "supplier_bills",
        "direct_expenses",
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
    sqlx::query("DELETE FROM companies WHERE name = 'Test Rental Profit'")
        .execute(pool)
        .await
        .unwrap();
    sqlx::query("DELETE FROM users WHERE username LIKE 'rental.%'")
        .execute(pool)
        .await
        .unwrap();
}

async fn current_database(pool: &PgPool) -> String {
    sqlx::query_scalar("SELECT current_database()")
        .fetch_one(pool)
        .await
        .unwrap()
}

async fn company_id(pool: &PgPool, name: &str) -> Uuid {
    sqlx::query_scalar("SELECT id FROM companies WHERE name = $1")
        .bind(name)
        .fetch_one(pool)
        .await
        .unwrap()
}

async fn sign_in(app: &axum::Router, username: &str) -> String {
    let (status, body) = call(
        app,
        "POST",
        "/login",
        "",
        Some(&json!({"username": username, "password": PASSWORD}).to_string()),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    serde_json::from_str::<Value>(&body).unwrap()["token"]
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
