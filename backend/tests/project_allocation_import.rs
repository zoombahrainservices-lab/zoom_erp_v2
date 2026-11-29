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
    lazy_pool,
};

const MIT_COMPANY: &str = "263d069f-ae65-4186-83b4-c64db9be9239";
const MIT_JOB: &str = "db8b441a-09b8-4e39-ae0d-2e047a9bcdcc";

#[tokio::test]
async fn project_allocation_import_matches_and_confirms_without_new_documents() {
    let runtime = test_config();
    let migrator = migrator_pool();
    let database: String = sqlx::query_scalar("SELECT current_database()")
        .fetch_one(&migrator)
        .await
        .unwrap();
    assert_eq!(
        database, "zoom_accounting_test",
        "refusing to write {database}"
    );
    let mit_before = mit_snapshot(&migrator).await;
    cleanup(&migrator).await;

    let stamp = Uuid::new_v4().simple().to_string();
    let company_name = format!("Test Alloc Import {stamp}");
    let admin_name = format!("allocimp.{stamp}");
    let viewer_name = format!("allocimp.v.{stamp}");
    let limited_name = format!("allocimp.l.{stamp}");
    create_user(&migrator, &admin_name, "alloc-admin-pass", false)
        .await
        .unwrap();
    create_user(&migrator, &viewer_name, "alloc-viewer-pass", false)
        .await
        .unwrap();
    create_user(&migrator, &limited_name, "alloc-limited-pass", false)
        .await
        .unwrap();
    create_company(&migrator, &company_name).await.unwrap();
    grant_membership(
        &migrator,
        &admin_name,
        &company_name,
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    grant_membership(
        &migrator,
        &viewer_name,
        &company_name,
        "viewer",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    let app = app(runtime);
    let admin = sign_in(&app, &admin_name, "alloc-admin-pass").await;
    let viewer = sign_in(&app, &viewer_name, "alloc-viewer-pass").await;
    let company = company_id(&migrator, &company_name).await;
    let books = setup_books(&app, &admin, &migrator, company).await;
    grant_membership(
        &migrator,
        &limited_name,
        &company_name,
        "accountant",
        &VerticalGrant::Selected(vec!["LOG".to_owned()]),
    )
    .await
    .unwrap();
    let limited = sign_in(&app, &limited_name, "alloc-limited-pass").await;

    let job = ok(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        &admin,
        Some(
            &json!({
                "code": "ALLOC-001",
                "name": "Allocation proof",
                "vertical_id": books.vertical,
                "organization_id": books.customer,
                "stage": "in_progress"
            })
            .to_string(),
        ),
    )
    .await;
    let job_id = job["job"]["id"].as_str().unwrap().to_owned();
    let other = ok(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        &admin,
        Some(
            &json!({
                "code": "ALLOC-002",
                "name": "Second project",
                "vertical_id": books.vertical,
                "organization_id": books.customer,
                "stage": "in_progress"
            })
            .to_string(),
        ),
    )
    .await;
    let other_id = other["job"]["id"].as_str().unwrap().to_owned();
    let log_job = ok(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        &admin,
        Some(
            &json!({
                "code": "ALLOC-LOG",
                "name": "Logistics project",
                "vertical_id": books.logistics,
                "organization_id": books.customer,
                "stage": "in_progress"
            })
            .to_string(),
        ),
    )
    .await;
    let log_job_id = log_job["job"]["id"].as_str().unwrap().to_owned();

    let hidden = call(
        &app,
        "POST",
        &format!("/companies/{company}/jobs/{job_id}/allocation-import/preview"),
        Some(&viewer),
        Some(&json!({"rows": []}).to_string()),
    )
    .await;
    assert_eq!(hidden.0, StatusCode::FORBIDDEN, "{}", hidden.1);
    assert!(hidden.1.contains("project_costs_hidden"), "{}", hidden.1);

    let invoice = issue_invoice(
        &app,
        &admin,
        company,
        &books,
        "2026-04-01",
        "ALLOC-3000",
        "3000.000",
    )
    .await;
    let photo = posted_bill(
        &app,
        &admin,
        company,
        &books,
        &books.lens,
        "2026-04-02",
        "300.000",
        "LENS-ALLOC",
        Some(&books.customer),
        None,
    )
    .await;
    let ads = posted_bill(
        &app,
        &admin,
        company,
        &books,
        &books.ads,
        "2026-04-03",
        "500.000",
        "ADW-ALLOC",
        Some(&books.customer),
        None,
    )
    .await;
    let souvenirs = posted_expense(
        &app,
        &admin,
        company,
        &books,
        None,
        Some(&books.customer),
        "2026-04-04",
        "200.000",
        "SOUV-ALLOC",
        "souvenirs",
    )
    .await;

    let before = tally(&migrator, company).await;
    let preview_before = before;
    let ready = preview_rows(
        &app,
        &admin,
        company,
        &job_id,
        &json!({
            "exclude_drafts": true,
            "rows": [
                row("inv", "sales_invoice", "ALLOC-3000", "", "2026-04-01", "3000.000", "3000.000", "", "MIT"),
                row("photo", "supplier_bill", "LENS-ALLOC", "", "2026-04-02", "300.000", "300.000", "Lens Studio", "MIT"),
                row("ads", "supplier_bill", "ADW-ALLOC", "", "2026-04-03", "500.000", "500.000", "AdWorks Media", "MIT"),
                row("exp", "direct_expense", "SOUV-ALLOC", "", "2026-04-04", "200.000", "200.000", "", "MIT")
            ]
        }),
    )
    .await;
    assert_eq!(ready["writes"], false, "{ready}");
    for id in ["inv", "photo", "ads", "exp"] {
        let link = by_client(&ready, id);
        assert_eq!(link["status"], "ready_to_link", "{id} {link}");
        assert_eq!(link["label"], "Ready to link", "{link}");
    }
    assert_eq!(
        tally(&migrator, company).await,
        preview_before,
        "preview wrote"
    );

    let confirm_body = confirm_whole(
        &job_id,
        &[
            ("inv", "sales_invoice", &invoice),
            ("photo", "supplier_bill", &photo),
            ("ads", "supplier_bill", &ads),
            ("exp", "direct_expense", &souvenirs),
        ],
    );
    let (status, applied) = confirm(&app, &admin, company, &job_id, &confirm_body).await;
    assert_eq!(status, StatusCode::OK, "{applied}");
    assert!(
        applied["results"]
            .as_array()
            .unwrap()
            .iter()
            .all(|row| row["applied"] == true && row["changed"] == true),
        "{applied}"
    );
    let after = tally(&migrator, company).await;
    assert_eq!(
        after.invoices, before.invoices,
        "confirm created an invoice"
    );
    assert_eq!(after.bills, before.bills, "confirm created a bill");
    assert_eq!(
        after.expenses, before.expenses,
        "confirm created an expense"
    );
    assert_eq!(after.parties, before.parties, "confirm created a party");
    assert_eq!(after.journals, before.journals, "confirm created a journal");
    assert_eq!(
        after.allocations,
        before.allocations + 4,
        "{before:?} {after:?}"
    );
    eprintln!(
        "66.67 counts before confirm invoices={} bills={} expenses={} parties={} journals={} allocations={}",
        before.invoices,
        before.bills,
        before.expenses,
        before.parties,
        before.journals,
        before.allocations
    );
    eprintln!(
        "66.67 counts after confirm invoices={} bills={} expenses={} parties={} journals={} allocations={}",
        after.invoices,
        after.bills,
        after.expenses,
        after.parties,
        after.journals,
        after.allocations
    );
    let figures = job_profit(&app, &admin, company, &job_id).await;
    assert_eq!(figures["revenue"], "3000.000", "{figures}");
    assert_eq!(figures["cost"], "1000.000", "{figures}");
    assert_eq!(figures["margin"], "2000.000", "{figures}");
    assert_eq!(figures["margin_percent"], "66.67", "{figures}");
    let origins: Vec<(String, Uuid)> = sqlx::query_as(
        "SELECT origin, created_by FROM job_allocations
         WHERE company_id = $1 AND job_id = $2 AND released_at IS NULL",
    )
    .bind(company)
    .bind(Uuid::parse_str(&job_id).unwrap())
    .fetch_all(&migrator)
    .await
    .unwrap();
    let admin_id: Uuid = sqlx::query_scalar("SELECT id FROM users WHERE username = $1")
        .bind(&admin_name)
        .fetch_one(&migrator)
        .await
        .unwrap();
    assert!(
        origins
            .iter()
            .all(|(origin, actor)| origin == "manual" && *actor == admin_id),
        "{origins:?}"
    );

    let (again_status, again) = confirm(&app, &admin, company, &job_id, &confirm_body).await;
    assert_eq!(again_status, StatusCode::OK, "{again}");
    assert!(
        again["results"].as_array().unwrap().iter().all(|row| {
            row["status"] == "already_linked" && row["applied"] == false && row["changed"] == false
        }),
        "{again}"
    );
    let after_retry = tally(&migrator, company).await;
    assert_eq!(after_retry.allocations, after.allocations);
    let figures_again = job_profit(&app, &admin, company, &job_id).await;
    assert_eq!(figures_again["margin"], "2000.000");
    assert_eq!(figures_again["margin_percent"], "66.67");

    let date_only = preview_rows(
        &app,
        &admin,
        company,
        &job_id,
        &json!({"rows": [row("one", "supplier_bill", "", "", "2026-04-02", "300.000", "300.000", "Lens Studio", "MIT")]}),
    )
    .await;
    let one = by_client(&date_only, "one");
    assert_eq!(one["status"], "needs_review", "{one}");
    assert_eq!(one["label"], "Needs review");
    assert_ne!(one["status"], "ready_to_link");
    assert!(one["candidate"].is_object(), "{one}");
    assert!(!one["alternatives"].as_array().unwrap().is_empty(), "{one}");

    posted_expense(
        &app,
        &admin,
        company,
        &books,
        None,
        Some(&books.customer),
        "2026-11-18",
        "75.000",
        "",
        "same-day-a",
    )
    .await;
    posted_expense(
        &app,
        &admin,
        company,
        &books,
        None,
        Some(&books.customer),
        "2026-11-18",
        "75.000",
        "",
        "same-day-b",
    )
    .await;
    let two = preview_rows(
        &app,
        &admin,
        company,
        &job_id,
        &json!({"rows": [row("pair", "direct_expense", "", "", "2026-11-18", "75.000", "75.000", "", "MIT")]}),
    )
    .await;
    let pair = by_client(&two, "pair");
    assert_eq!(pair["status"], "needs_review", "{pair}");
    assert!(pair["candidate"].is_null(), "{pair}");
    assert_eq!(pair["alternatives"].as_array().unwrap().len(), 2, "{pair}");

    let conflict = preview_rows(
        &app,
        &admin,
        company,
        &job_id,
        &json!({
            "rows": [
                row("date", "sales_invoice", "ALLOC-3000", "", "2026-04-09", "3000.000", "3000.000", "", "MIT"),
                row("currency", "sales_invoice", "ALLOC-3000", "", "2026-04-01", "3000.000", "3000.000", "", "MIT"),
                row("amount", "sales_invoice", "ALLOC-3000", "", "2026-04-01", "1600.000", "1600.000", "", "MIT"),
                row("customer", "sales_invoice", "ALLOC-3000", "", "2026-04-01", "3000.000", "3000.000", "", "Someone Else")
            ]
        }),
    )
    .await;
    let currency = conflict["links"]
        .as_array()
        .unwrap()
        .iter()
        .find(|link| link["client_row_id"] == "currency")
        .unwrap();
    let currency_row = json!({
        "client_row_id": "currency",
        "document_kind": "sales_invoice",
        "source_reference": "ALLOC-3000",
        "source_date": "2026-04-01",
        "source_currency": "USD",
        "source_amount": "3000.000",
        "project_allocation": "3000.000",
        "source_customer": "MIT"
    });
    let conflict = preview_rows(
        &app,
        &admin,
        company,
        &job_id,
        &json!({
            "rows": [
                row("date", "sales_invoice", "ALLOC-3000", "", "2026-04-09", "3000.000", "3000.000", "", "MIT"),
                currency_row,
                row("amount", "sales_invoice", "ALLOC-3000", "", "2026-04-01", "1600.000", "1600.000", "", "MIT"),
                row("customer", "sales_invoice", "ALLOC-3000", "", "2026-04-01", "3000.000", "3000.000", "", "Someone Else")
            ]
        }),
    )
    .await;
    for id in ["date", "currency", "amount", "customer"] {
        let link = by_client(&conflict, id);
        assert_eq!(link["status"], "needs_review", "{id} {link}");
        assert_eq!(link["reason"], "reference_conflict", "{id} {link}");
        assert_eq!(
            link["candidate"]["document_id"], invoice,
            "substituted a different document: {link}"
        );
    }
    let _ = currency;

    let zero = posted_bill(
        &app,
        &admin,
        company,
        &books,
        &books.lens,
        "2026-05-01",
        "10.000",
        "00042",
        Some(&books.customer),
        None,
    )
    .await;
    let plain = posted_bill(
        &app,
        &admin,
        company,
        &books,
        &books.lens,
        "2026-05-01",
        "11.000",
        "42",
        Some(&books.customer),
        None,
    )
    .await;
    let zeros = preview_rows(
        &app,
        &admin,
        company,
        &job_id,
        &json!({"rows": [row("z", "supplier_bill", "00042", "", "2026-05-01", "10.000", "10.000", "Lens Studio", "MIT")]}),
    )
    .await;
    let z = by_client(&zeros, "z");
    assert_eq!(z["status"], "ready_to_link", "{z}");
    assert_eq!(z["candidate"]["document_id"], zero, "{z}");
    assert_ne!(z["candidate"]["document_id"], plain);

    let lens_dup = posted_bill(
        &app,
        &admin,
        company,
        &books,
        &books.lens,
        "2026-05-02",
        "80.000",
        "DUP-REF",
        Some(&books.customer),
        None,
    )
    .await;
    let repeated = preview_rows(
        &app,
        &admin,
        company,
        &job_id,
        &json!({
            "rows": [
                row("lens", "supplier_bill", "DUP-REF", "", "2026-05-02", "80.000", "80.000", "Lens Studio", "MIT"),
                row("ads-dup", "supplier_bill", "DUP-REF", "", "2026-05-02", "80.000", "80.000", "AdWorks Media", "MIT")
            ]
        }),
    )
    .await;
    assert_eq!(
        by_client(&repeated, "lens")["candidate"]["document_id"],
        lens_dup
    );
    assert_eq!(by_client(&repeated, "ads-dup")["status"], "no_match");
    assert_eq!(by_client(&repeated, "ads-dup")["label"], "No match");

    let bare = posted_expense(
        &app,
        &admin,
        company,
        &books,
        Some(&books.ads),
        None,
        "2026-05-03",
        "25.000",
        "NO-CUST-25",
        "unattributed",
    )
    .await;
    let bare_before: (Option<Uuid>, Option<Uuid>) = sqlx::query_as(
        "SELECT organization_id, customer_organization_id FROM direct_expenses WHERE id = $1",
    )
    .bind(Uuid::parse_str(&bare).unwrap())
    .fetch_one(&migrator)
    .await
    .unwrap();
    let unattributed = preview_rows(
        &app,
        &admin,
        company,
        &job_id,
        &json!({"rows": [row("bare", "direct_expense", "NO-CUST-25", "", "2026-05-03", "25.000", "25.000", "AdWorks Media", "")]}),
    )
    .await;
    let bare_link = by_client(&unattributed, "bare");
    assert_eq!(bare_link["status"], "needs_review", "{bare_link}");
    assert_eq!(
        bare_link["reason"], "no_customer_attribution",
        "{bare_link}"
    );
    assert!(bare_link["candidate"].is_null(), "{bare_link}");
    let found = ok(
        &app,
        "GET",
        &format!("/companies/{company}/jobs/{job_id}/allocation-import/existing?kind=direct_expense&q=NO-CUST-25"),
        &admin,
        None,
    )
    .await;
    let hit = &found["documents"][0];
    assert_eq!(hit["document_id"], bare, "{found}");
    assert!(hit["customer_organization_id"].is_null(), "{hit}");
    assert_eq!(hit["payee_name"], "AdWorks Media", "{hit}");
    let by_payee = ok(
        &app,
        "GET",
        &format!(
            "/companies/{company}/jobs/{job_id}/allocation-import/existing?kind=direct_expense&q=AdWorks"
        ),
        &admin,
        None,
    )
    .await;
    assert!(
        by_payee["documents"]
            .as_array()
            .unwrap()
            .iter()
            .any(|doc| doc["document_id"] == bare),
        "payee name was not searchable: {by_payee}"
    );
    let by_customer = ok(
        &app,
        "GET",
        &format!(
            "/companies/{company}/jobs/{job_id}/allocation-import/existing?kind=sales_invoice&q=mit"
        ),
        &admin,
        None,
    )
    .await;
    assert!(
        by_customer["documents"]
            .as_array()
            .unwrap()
            .iter()
            .any(|doc| doc["document_id"] == invoice && doc["customer_name"] == "MIT"),
        "customer name was not searchable: {by_customer}"
    );
    let missed = ok(
        &app,
        "GET",
        &format!(
            "/companies/{company}/jobs/{job_id}/allocation-import/existing?kind=direct_expense&q=not-a-party"
        ),
        &admin,
        None,
    )
    .await;
    assert!(
        missed["documents"]
            .as_array()
            .unwrap()
            .iter()
            .all(|doc| doc["document_id"] != bare),
        "{missed}"
    );
    let source = ok(
        &app,
        "GET",
        &format!("/companies/{company}/job-sources/direct_expense/{bare}"),
        &admin,
        None,
    )
    .await;
    let bare_line = source["lines"][0]["source_line_id"].as_str().unwrap();
    let bare_confirm = json!({
        "links": [{
            "client_row_id": "bare",
            "idempotency_key": format!("job:{job_id}:direct_expense:{bare}:expense_line:{bare_line}:100"),
            "document_kind": "direct_expense",
            "document_id": bare,
            "mode": "lines",
            "lines": [{"source_kind": "expense_line", "source_line_id": bare_line, "percent": "100"}]
        }]
    });
    let (bare_status, bare_body) = confirm(&app, &admin, company, &job_id, &bare_confirm).await;
    assert_eq!(bare_status, StatusCode::OK, "{bare_body}");
    assert_eq!(bare_body["results"][0]["applied"], true, "{bare_body}");
    let bare_after: (Option<Uuid>, Option<Uuid>) = sqlx::query_as(
        "SELECT organization_id, customer_organization_id FROM direct_expenses WHERE id = $1",
    )
    .bind(Uuid::parse_str(&bare).unwrap())
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert_eq!(bare_after, bare_before);

    let linked_null = posted_expense(
        &app,
        &admin,
        company,
        &books,
        None,
        None,
        "2026-05-03",
        "18.000",
        "LINKED-NULL",
        "linked-null",
    )
    .await;
    let linked_source = ok(
        &app,
        "GET",
        &format!("/companies/{company}/job-sources/direct_expense/{linked_null}"),
        &admin,
        None,
    )
    .await;
    let linked_line = linked_source["lines"][0]["source_line_id"]
        .as_str()
        .unwrap()
        .to_owned();
    allocate(
        &app,
        &admin,
        company,
        &job_id,
        "expense_line",
        &linked_line,
        "100",
    )
    .await;
    let linked_customer_before: Option<Uuid> =
        sqlx::query_scalar("SELECT customer_organization_id FROM direct_expenses WHERE id = $1")
            .bind(Uuid::parse_str(&linked_null).unwrap())
            .fetch_one(&migrator)
            .await
            .unwrap();
    assert!(linked_customer_before.is_none());
    let linked_allocations = tally(&migrator, company).await.allocations;
    let linked_preview = preview_rows(
        &app,
        &admin,
        company,
        &job_id,
        &json!({"rows": [row("linked-null", "direct_expense", "LINKED-NULL", "", "2026-05-03", "18.000", "18.000", "", "")]}),
    )
    .await;
    let linked_link = by_client(&linked_preview, "linked-null");
    assert_eq!(linked_link["status"], "already_linked", "{linked_link}");
    assert_eq!(linked_link["label"], "Already linked", "{linked_link}");
    assert_eq!(
        linked_link["candidate"]["document_id"], linked_null,
        "{linked_link}"
    );
    assert!(
        linked_link["candidate"]["customer_organization_id"].is_null(),
        "{linked_link}"
    );
    assert_eq!(
        tally(&migrator, company).await.allocations,
        linked_allocations
    );
    let linked_confirm = line_confirm(
        &job_id,
        "linked-null",
        "direct_expense",
        &linked_null,
        "expense_line",
        &linked_line,
        "100",
        false,
    );
    let (linked_status, linked_body) =
        confirm(&app, &admin, company, &job_id, &linked_confirm).await;
    assert_eq!(linked_status, StatusCode::OK, "{linked_body}");
    assert_eq!(
        linked_body["results"][0]["status"], "already_linked",
        "{linked_body}"
    );
    assert_eq!(linked_body["results"][0]["applied"], false, "{linked_body}");
    assert_eq!(
        tally(&migrator, company).await.allocations,
        linked_allocations
    );
    let linked_customer_after: Option<Uuid> =
        sqlx::query_scalar("SELECT customer_organization_id FROM direct_expenses WHERE id = $1")
            .bind(Uuid::parse_str(&linked_null).unwrap())
            .fetch_one(&migrator)
            .await
            .unwrap();
    assert!(linked_customer_after.is_none());

    let open_null = posted_expense(
        &app,
        &admin,
        company,
        &books,
        None,
        None,
        "2026-05-03",
        "19.000",
        "OPEN-NULL",
        "open-null",
    )
    .await;
    let open_allocations = tally(&migrator, company).await.allocations;
    let open_preview = preview_rows(
        &app,
        &admin,
        company,
        &job_id,
        &json!({"rows": [row("open-null", "direct_expense", "OPEN-NULL", "", "2026-05-03", "19.000", "19.000", "", "")]}),
    )
    .await;
    let open_link = by_client(&open_preview, "open-null");
    assert_eq!(open_link["status"], "needs_review", "{open_link}");
    assert_eq!(
        open_link["reason"], "no_customer_attribution",
        "{open_link}"
    );
    assert!(open_link["candidate"].is_null(), "{open_link}");
    let (open_status, open_body) = confirm(
        &app,
        &admin,
        company,
        &job_id,
        &json!({
            "links": [{
                "client_row_id": "open-null",
                "idempotency_key": "alloc-open-null-unselected",
                "document_kind": "direct_expense",
                "mode": "whole_document"
            }]
        }),
    )
    .await;
    assert_eq!(open_status, StatusCode::BAD_REQUEST, "{open_body}");
    assert_eq!(
        tally(&migrator, company).await.allocations,
        open_allocations
    );
    let open_customer: Option<Uuid> =
        sqlx::query_scalar("SELECT customer_organization_id FROM direct_expenses WHERE id = $1")
            .bind(Uuid::parse_str(&open_null).unwrap())
            .fetch_one(&migrator)
            .await
            .unwrap();
    assert!(open_customer.is_none());

    let header_bill = draft_bill(
        &app,
        &admin,
        company,
        &books,
        &books.ads,
        "2026-05-04",
        "500.000",
        "HEAD-500",
    )
    .await;
    classify(
        &app,
        &admin,
        company,
        "supplier_bill",
        &header_bill.id,
        Some(&books.customer),
        Some(&job_id),
    )
    .await;
    issue_draft(
        &app,
        &admin,
        company,
        "bills",
        &header_bill.id,
        &header_bill.version,
        "head-500-post",
    )
    .await;
    let partial = preview_rows(
        &app,
        &admin,
        company,
        &job_id,
        &json!({"rows": [row("part", "supplier_bill", "HEAD-500", "", "2026-05-04", "500.000", "200.000", "AdWorks Media", "MIT")]}),
    )
    .await;
    let part = by_client(&partial, "part");
    assert_eq!(part["status"], "needs_review", "{part}");
    assert_eq!(part["reason"], "header_linked_partial", "{part}");
    assert_eq!(part["source"]["project_allocation"], "200.000", "{part}");
    let proposed = &part["candidate"]["lines"][0];
    assert_eq!(proposed["proposed_amount"], "200.000", "{proposed}");
    assert_eq!(proposed["proposed_percent"], "40", "{proposed}");
    let part_line = proposed["source_line_id"].as_str().unwrap();
    let part_confirm = json!({
        "links": [{
            "client_row_id": "part",
            "idempotency_key": format!("job:{job_id}:supplier_bill:{}:bill_line:{part_line}:40", header_bill.id),
            "document_kind": "supplier_bill",
            "document_id": header_bill.id,
            "mode": "lines",
            "lines": [{"source_kind": "bill_line", "source_line_id": part_line, "percent": "40"}]
        }]
    });
    let allocations_before_partial = tally(&migrator, company).await.allocations;
    let (part_status, part_body) = confirm(&app, &admin, company, &job_id, &part_confirm).await;
    assert_eq!(part_status, StatusCode::CONFLICT, "{part_body}");
    assert_eq!(part_body["error"], "document_has_job", "{part_body}");
    assert_eq!(
        tally(&migrator, company).await.allocations,
        allocations_before_partial
    );
    let header_job: Option<Uuid> =
        sqlx::query_scalar("SELECT job_id FROM supplier_bills WHERE id = $1")
            .bind(Uuid::parse_str(&header_bill.id).unwrap())
            .fetch_one(&migrator)
            .await
            .unwrap();
    assert_eq!(header_job, Some(Uuid::parse_str(&job_id).unwrap()));

    let split = draft_bill_lines(
        &app,
        &admin,
        company,
        &books,
        &books.lens,
        "2026-05-05",
        "SPLIT-250",
        &[("250.000", "left"), ("250.000", "right")],
    )
    .await;
    classify(
        &app,
        &admin,
        company,
        "supplier_bill",
        &split.id,
        Some(&books.customer),
        None,
    )
    .await;
    issue_draft(
        &app,
        &admin,
        company,
        "bills",
        &split.id,
        &split.version,
        "split-post",
    )
    .await;
    let split_preview = preview_rows(
        &app,
        &admin,
        company,
        &job_id,
        &json!({"rows": [row("split", "supplier_bill", "SPLIT-250", "", "2026-05-05", "500.000", "250.000", "Lens Studio", "MIT")]}),
    )
    .await;
    let split_link = by_client(&split_preview, "split");
    assert_eq!(split_link["reason"], "line_split_required", "{split_link}");
    assert!(
        split_link["candidate"]["lines"]
            .as_array()
            .unwrap()
            .iter()
            .all(|line| line["proposed_percent"].is_null()),
        "{split_link}"
    );

    let odd = posted_bill(
        &app,
        &admin,
        company,
        &books,
        &books.lens,
        "2026-05-06",
        "300.000",
        "ODD-300",
        Some(&books.customer),
        None,
    )
    .await;
    let odd_preview = preview_rows(
        &app,
        &admin,
        company,
        &job_id,
        &json!({"rows": [row("odd", "supplier_bill", "ODD-300", "", "2026-05-06", "300.000", "100.000", "Lens Studio", "MIT")]}),
    )
    .await;
    assert_eq!(
        by_client(&odd_preview, "odd")["reason"],
        "percent_not_exact"
    );
    let _ = odd;

    let shared = posted_bill(
        &app,
        &admin,
        company,
        &books,
        &books.lens,
        "2026-05-07",
        "100.000",
        "SHARE-100",
        Some(&books.customer),
        None,
    )
    .await;
    let shared_source = ok(
        &app,
        "GET",
        &format!("/companies/{company}/job-sources/supplier_bill/{shared}"),
        &admin,
        None,
    )
    .await;
    let shared_line = shared_source["lines"][0]["source_line_id"]
        .as_str()
        .unwrap()
        .to_owned();
    allocate(
        &app,
        &admin,
        company,
        &job_id,
        "bill_line",
        &shared_line,
        "60",
    )
    .await;
    allocate(
        &app,
        &admin,
        company,
        &other_id,
        "bill_line",
        &shared_line,
        "40",
    )
    .await;
    let shared_preview = preview_rows(
        &app,
        &admin,
        company,
        &job_id,
        &json!({
            "rows": [
                row("same", "supplier_bill", "SHARE-100", "", "2026-05-07", "100.000", "60.000", "Lens Studio", "MIT"),
                row("diff", "supplier_bill", "SHARE-100", "", "2026-05-07", "100.000", "50.000", "Lens Studio", "MIT")
            ]
        }),
    )
    .await;
    assert_eq!(
        by_client(&shared_preview, "same")["status"],
        "already_linked"
    );
    assert_eq!(by_client(&shared_preview, "diff")["status"], "needs_review");
    let same_confirm = line_confirm(
        &job_id,
        "same",
        "supplier_bill",
        &shared,
        "bill_line",
        &shared_line,
        "60",
        false,
    );
    let (same_status, same_body) = confirm(&app, &admin, company, &job_id, &same_confirm).await;
    assert_eq!(same_status, StatusCode::OK, "{same_body}");
    assert_eq!(same_body["results"][0]["applied"], false, "{same_body}");
    let diff_confirm = line_confirm(
        &job_id,
        "diff",
        "supplier_bill",
        &shared,
        "bill_line",
        &shared_line,
        "50",
        false,
    );
    let active_before = active_percents(&migrator, &shared_line).await;
    let (diff_status, diff_body) = confirm(&app, &admin, company, &job_id, &diff_confirm).await;
    assert_eq!(diff_status, StatusCode::CONFLICT, "{diff_body}");
    assert_eq!(diff_body["error"], "allocation_exists", "{diff_body}");
    assert_eq!(
        active_percents(&migrator, &shared_line).await,
        active_before
    );
    let replace_confirm = line_confirm(
        &job_id,
        "diff",
        "supplier_bill",
        &shared,
        "bill_line",
        &shared_line,
        "50",
        true,
    );
    let (replace_status, replace_body) =
        confirm(&app, &admin, company, &job_id, &replace_confirm).await;
    assert_eq!(replace_status, StatusCode::OK, "{replace_body}");
    assert_eq!(
        replace_body["results"][0]["changed"], true,
        "{replace_body}"
    );
    let replaced = active_percents(&migrator, &shared_line).await;
    assert_eq!(replaced.len(), 2, "{replaced:?}");
    assert!(
        replaced
            .iter()
            .any(|(_, percent)| percent == "50" || percent.starts_with("50.")),
        "{replaced:?}"
    );
    assert!(
        replaced
            .iter()
            .any(|(_, percent)| percent == "40" || percent.starts_with("40.")),
        "{replaced:?}"
    );

    let missing = preview_rows(
        &app,
        &admin,
        company,
        &job_id,
        &json!({"rows": [row("none", "supplier_bill", "DOES-NOT-EXIST-991", "", "2026-01-01", "1.000", "1.000", "Nobody Ltd", "MIT")]}),
    )
    .await;
    assert_eq!(by_client(&missing, "none")["status"], "no_match");
    assert_eq!(by_client(&missing, "none")["label"], "No match");

    let first_page = issue_invoice(
        &app,
        &admin,
        company,
        &books,
        "2026-01-15",
        "PAGE-FIRST",
        "7.000",
    )
    .await;
    for index in 0..25 {
        issue_invoice(
            &app,
            &admin,
            company,
            &books,
            "2026-06-01",
            &format!("PAGE-{index:02}"),
            "8.000",
        )
        .await;
    }
    let paged = preview_rows(
        &app,
        &admin,
        company,
        &job_id,
        &json!({"rows": [row("page", "sales_invoice", "PAGE-FIRST", "", "2026-01-15", "7.000", "7.000", "", "MIT")]}),
    )
    .await;
    let page_link = by_client(&paged, "page");
    assert_eq!(page_link["status"], "ready_to_link", "{page_link}");
    assert_eq!(
        page_link["candidate"]["document_id"], first_page,
        "{page_link}"
    );

    let draft = draft_bill(
        &app,
        &admin,
        company,
        &books,
        &books.lens,
        "2026-05-08",
        "50.000",
        "LS-DRAFT-PROOF",
    )
    .await;
    classify(
        &app,
        &admin,
        company,
        "supplier_bill",
        &draft.id,
        Some(&books.customer),
        Some(&job_id),
    )
    .await;
    let profit_before_draft = job_profit(&app, &admin, company, &job_id).await;
    let draft_preview = preview_rows(
        &app,
        &admin,
        company,
        &job_id,
        &json!({"exclude_drafts": true, "rows": [row("draft", "supplier_bill", "LS-DRAFT-PROOF", "", "2026-05-08", "50.000", "50.000", "Lens Studio", "MIT")]}),
    )
    .await;
    let draft_link = by_client(&draft_preview, "draft");
    assert_eq!(draft_link["status"], "needs_review", "{draft_link}");
    assert_eq!(draft_link["reason"], "draft_excluded", "{draft_link}");
    assert_eq!(
        draft_link["candidate"]["counts_in_profit"], false,
        "{draft_link}"
    );
    let draft_source = ok(
        &app,
        "GET",
        &format!(
            "/companies/{company}/job-sources/supplier_bill/{}",
            draft.id
        ),
        &admin,
        None,
    )
    .await;
    let draft_line = draft_source["lines"][0]["source_line_id"].as_str().unwrap();
    let draft_confirm = line_confirm(
        &job_id,
        "draft",
        "supplier_bill",
        &draft.id,
        "bill_line",
        draft_line,
        "100",
        false,
    );
    let (draft_status, draft_body) = confirm(&app, &admin, company, &job_id, &draft_confirm).await;
    assert_eq!(draft_status, StatusCode::CONFLICT, "{draft_body}");
    assert_eq!(draft_body["error"], "source_not_eligible", "{draft_body}");
    let draft_state: (String, Option<Uuid>) =
        sqlx::query_as("SELECT state, job_id FROM supplier_bills WHERE id = $1")
            .bind(Uuid::parse_str(&draft.id).unwrap())
            .fetch_one(&migrator)
            .await
            .unwrap();
    assert_eq!(draft_state.0, "draft");
    assert_eq!(draft_state.1, Some(Uuid::parse_str(&job_id).unwrap()));
    assert_eq!(
        job_profit(&app, &admin, company, &job_id).await["margin"],
        profit_before_draft["margin"]
    );

    let hidden_doc = preview_rows(
        &app,
        &limited,
        company,
        &log_job_id,
        &json!({"rows": [row("hidden", "sales_invoice", "ALLOC-3000", "", "2026-04-01", "3000.000", "3000.000", "", "MIT")]}),
    )
    .await;
    assert_eq!(
        by_client(&hidden_doc, "hidden")["status"],
        "no_match",
        "{hidden_doc}"
    );
    let hidden_find = ok(
        &app,
        "GET",
        &format!("/companies/{company}/jobs/{log_job_id}/allocation-import/existing?kind=sales_invoice&q=ALLOC-3000"),
        &limited,
        None,
    )
    .await;
    assert!(
        hidden_find["documents"].as_array().unwrap().is_empty(),
        "{hidden_find}"
    );
    let (missing_doc, missing_body) = confirm(
        &app,
        &limited,
        company,
        &log_job_id,
        &confirm_whole(&log_job_id, &[("hidden", "sales_invoice", &invoice)]),
    )
    .await;
    assert_eq!(missing_doc, StatusCode::NOT_FOUND, "{missing_body}");

    let role_csv = "\
document_type,original_reference,document_date,currency,payee,customer,amount,amount_meaning
supplier_bill,ADW-ALLOC,2026-04-03,BHD,AdWorks Media,MIT,500.000,unspecified
supplier_bill,LENS-ALLOC,2026-04-02,BHD,Lens Studio,MIT,300.000,allocate_whole_document
";
    let role_preview = preview_file(
        &app,
        &admin,
        company,
        &job_id,
        "K_amount_column.csv",
        role_csv,
    )
    .await;
    assert_eq!(
        by_reference(&role_preview, "ADW-ALLOC")["reason"],
        "amount_role_required"
    );
    assert_eq!(
        by_reference(&role_preview, "LENS-ALLOC")["status"],
        "already_linked"
    );

    let fresh = issue_invoice(
        &app,
        &admin,
        company,
        &books,
        "2026-07-01",
        "WHOLE-NEW",
        "15.000",
    )
    .await;
    let (whole_status, whole_body) = confirm(
        &app,
        &admin,
        company,
        &job_id,
        &confirm_whole(&job_id, &[("whole", "sales_invoice", &fresh)]),
    )
    .await;
    assert_eq!(whole_status, StatusCode::OK, "{whole_body}");
    let whole_origin: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM job_allocations
         WHERE document_id = $1 AND origin = 'manual' AND released_at IS NULL AND percent = 100",
    )
    .bind(Uuid::parse_str(&fresh).unwrap())
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert_eq!(whole_origin, 1);

    let race = issue_invoice(
        &app,
        &admin,
        company,
        &books,
        "2026-07-02",
        "RACE-100",
        "21.000",
    )
    .await;
    let race_source = ok(
        &app,
        "GET",
        &format!("/companies/{company}/job-sources/sales_invoice/{race}"),
        &admin,
        None,
    )
    .await;
    let race_line = race_source["lines"][0]["source_line_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let first = line_confirm(
        &job_id,
        "race-a",
        "sales_invoice",
        &race,
        "invoice_line",
        &race_line,
        "60",
        false,
    );
    let second = line_confirm(
        &other_id,
        "race-b",
        "sales_invoice",
        &race,
        "invoice_line",
        &race_line,
        "60",
        false,
    );
    let (left, right) = tokio::join!(
        confirm(&app, &admin, company, &job_id, &first),
        confirm(&app, &admin, company, &other_id, &second),
    );
    let statuses = [left.0, right.0];
    assert!(
        statuses.contains(&StatusCode::OK) && statuses.contains(&StatusCode::UNPROCESSABLE_ENTITY),
        "{left:?} {right:?}"
    );
    let over = if left.0 == StatusCode::UNPROCESSABLE_ENTITY {
        &left.1
    } else {
        &right.1
    };
    assert_eq!(over["error"], "allocation_over_line", "{over}");
    assert!(over.get("remaining_percent").is_some(), "{over}");
    let race_rows: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM job_allocations WHERE source_line_id = $1 AND released_at IS NULL",
    )
    .bind(Uuid::parse_str(&race_line).unwrap())
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert_eq!(race_rows, 1, "both racing confirms were stored");

    let kept = issue_invoice(
        &app,
        &admin,
        company,
        &books,
        "2026-07-03",
        "BATCH-KEEP",
        "4.000",
    )
    .await;
    let failed = issue_invoice(
        &app,
        &admin,
        company,
        &books,
        "2026-07-04",
        "BATCH-RETRY",
        "6.000",
    )
    .await;
    let failed_source = ok(
        &app,
        "GET",
        &format!("/companies/{company}/job-sources/sales_invoice/{failed}"),
        &admin,
        None,
    )
    .await;
    let failed_line = failed_source["lines"][0]["source_line_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let mut batch = confirm_whole(&job_id, &[("keep", "sales_invoice", &kept)]);
    batch["links"].as_array_mut().unwrap().push(json!({
        "client_row_id": "fail",
        "idempotency_key": format!("job:{job_id}:sales_invoice:{failed}:invoice_line:{failed_line}:150"),
        "document_kind": "sales_invoice",
        "document_id": failed,
        "mode": "lines",
        "lines": [{"source_kind": "invoice_line", "source_line_id": failed_line, "percent": "150"}]
    }));
    let (batch_status, batch_body) = confirm(&app, &admin, company, &job_id, &batch).await;
    assert_eq!(
        batch_status,
        StatusCode::UNPROCESSABLE_ENTITY,
        "{batch_body}"
    );
    let kept_rows: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM job_allocations WHERE document_id = $1 AND released_at IS NULL",
    )
    .bind(Uuid::parse_str(&kept).unwrap())
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert_eq!(
        kept_rows, 1,
        "the first document of the interrupted batch was lost"
    );
    let failed_rows: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM job_allocations WHERE document_id = $1 AND released_at IS NULL",
    )
    .bind(Uuid::parse_str(&failed).unwrap())
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert_eq!(failed_rows, 0);
    let mut retry = confirm_whole(
        &job_id,
        &[
            ("keep", "sales_invoice", &kept),
            ("fail", "sales_invoice", &failed),
        ],
    );
    let (retry_status, retry_body) = confirm(&app, &admin, company, &job_id, &retry).await;
    assert_eq!(retry_status, StatusCode::OK, "{retry_body}");
    assert_eq!(retry_body["results"][0]["applied"], false, "{retry_body}");
    assert_eq!(retry_body["results"][1]["applied"], true, "{retry_body}");
    retry["links"][1]["idempotency_key"] = json!("retry-again");
    let (third_status, third_body) = confirm(&app, &admin, company, &job_id, &retry).await;
    assert_eq!(third_status, StatusCode::OK, "{third_body}");
    assert_eq!(third_body["results"][1]["applied"], false, "{third_body}");
    let failed_rows: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM job_allocations WHERE document_id = $1 AND released_at IS NULL",
    )
    .bind(Uuid::parse_str(&failed).unwrap())
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert_eq!(failed_rows, 1);

    let pdf = std::fs::read(format!(
        "{}/../test_fixtures/project_allocation_import/L_digital_invoice.pdf",
        env!("CARGO_MANIFEST_DIR")
    ))
    .unwrap();
    let pdf_draft = ok(
        &app,
        "POST",
        &format!("/companies/{company}/invoices"),
        &admin,
        Some(
            &json!({
                "organization_id": books.customer,
                "vertical_id": books.vertical,
                "document_date": "2026-11-10",
                "secondary_date": "2026-11-10",
                "reference": "mit-invoice-one",
                "description": "mit-invoice-one",
                "lines": [{
                    "description": "mit-invoice-one",
                    "quantity": "1",
                    "unit_price": "1500.000",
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
    let pdf_invoice = pdf_draft["id"].as_str().unwrap().to_owned();
    classify(
        &app,
        &admin,
        company,
        "sales_invoice",
        &pdf_invoice,
        None,
        Some(&job_id),
    )
    .await;
    let pdf_version = reload_version(&app, &admin, company, "invoices", &pdf_invoice).await;
    issue_draft(
        &app,
        &admin,
        company,
        "invoices",
        &pdf_invoice,
        &pdf_version,
        "issue-mit-invoice-one",
    )
    .await;
    let pdf_counts = tally(&migrator, company).await;
    let pdf_preview = preview_bytes(
        &app,
        &admin,
        company,
        &job_id,
        "L_digital_invoice.pdf",
        &pdf,
        "application/pdf",
    )
    .await;
    assert_eq!(pdf_preview["writes"], false, "{pdf_preview}");
    assert_eq!(
        by_reference(&pdf_preview, "mit-invoice-one")["status"],
        "already_linked",
        "{pdf_preview}"
    );
    assert_eq!(
        tally(&migrator, company).await,
        pdf_counts,
        "pdf preview wrote"
    );

    let no_client = ok(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        &admin,
        Some(
            &json!({"code": "ALLOC-NONE", "name": "No client", "vertical_id": books.vertical})
                .to_string(),
        ),
    )
    .await;
    let no_client_id = no_client["job"]["id"].as_str().unwrap();
    let no_client_preview = preview_rows(
        &app,
        &admin,
        company,
        no_client_id,
        &json!({"rows": [row("x", "sales_invoice", "ALLOC-3000", "", "2026-04-01", "3000.000", "3000.000", "", "MIT")]}),
    )
    .await;
    assert_eq!(
        by_client(&no_client_preview, "x")["reason"],
        "project_has_no_client"
    );

    cleanup(&migrator).await;
    let mit_after = mit_snapshot(&migrator).await;
    assert_eq!(
        mit_after, mit_before,
        "Zoom Project Summary Test changed\n{mit_before}\n{mit_after}"
    );
}

#[derive(Debug, Clone, Copy, PartialEq)]
struct Tally {
    invoices: i64,
    bills: i64,
    expenses: i64,
    parties: i64,
    journals: i64,
    allocations: i64,
}

async fn tally(pool: &PgPool, company: Uuid) -> Tally {
    let row: (i64, i64, i64, i64, i64, i64) = sqlx::query_as(
        "SELECT
            (SELECT COUNT(*) FROM sales_invoices WHERE company_id = $1),
            (SELECT COUNT(*) FROM supplier_bills WHERE company_id = $1),
            (SELECT COUNT(*) FROM direct_expenses WHERE company_id = $1),
            (SELECT COUNT(*) FROM organizations WHERE company_id = $1),
            (SELECT COUNT(*) FROM journals WHERE company_id = $1),
            (SELECT COUNT(*) FROM job_allocations WHERE company_id = $1 AND released_at IS NULL)",
    )
    .bind(company)
    .fetch_one(pool)
    .await
    .unwrap();
    Tally {
        invoices: row.0,
        bills: row.1,
        expenses: row.2,
        parties: row.3,
        journals: row.4,
        allocations: row.5,
    }
}

async fn mit_snapshot(pool: &PgPool) -> String {
    let company = Uuid::parse_str(MIT_COMPANY).unwrap();
    let job = Uuid::parse_str(MIT_JOB).unwrap();
    let name: Option<String> = sqlx::query_scalar("SELECT name FROM companies WHERE id = $1")
        .bind(company)
        .fetch_optional(pool)
        .await
        .unwrap();
    assert_eq!(name.as_deref(), Some("Zoom Project Summary Test"));
    let counts = tally(pool, company).await;
    let profit: (String, String, String, Option<String>) = sqlx::query_as(
        "SELECT revenue::text, cost::text, margin::text, margin_percent::text FROM (
            SELECT 1
        ) s, LATERAL (
            SELECT round(COALESCE(SUM(job_revenue), 0), 3) AS revenue,
                   round(COALESCE(SUM(job_cost), 0), 3) AS cost,
                   round(COALESCE(SUM(job_revenue), 0) - COALESCE(SUM(job_cost), 0), 3) AS margin,
                   CASE WHEN COALESCE(SUM(job_revenue), 0) = 0 THEN NULL
                        ELSE round((SUM(job_revenue) - COALESCE(SUM(job_cost), 0)) * 100 / SUM(job_revenue), 2)
                   END AS margin_percent
            FROM (
                SELECT round(l.net_amount * COALESCE(a.percent, CASE WHEN i.job_id = $2 AND NOT EXISTS (
                    SELECT 1 FROM job_allocations x WHERE x.source_line_id = l.id AND x.released_at IS NULL
                ) THEN 100 ELSE 0 END) / 100, 3) AS job_revenue, 0::numeric AS job_cost
                FROM sales_invoices i
                JOIN sales_invoice_lines l ON l.invoice_id = i.id
                LEFT JOIN job_allocations a ON a.source_line_id = l.id AND a.job_id = $2 AND a.released_at IS NULL
                WHERE i.company_id = $1 AND i.state = 'issued'
                  AND (a.id IS NOT NULL OR (i.job_id = $2 AND NOT EXISTS (
                      SELECT 1 FROM job_allocations x WHERE x.source_line_id = l.id AND x.released_at IS NULL)))
                UNION ALL
                SELECT 0, round((CASE WHEN l.recoverable THEN l.net_amount ELSE l.line_total END)
                    * COALESCE(a.percent, CASE WHEN b.job_id = $2 AND NOT EXISTS (
                        SELECT 1 FROM job_allocations x WHERE x.source_line_id = l.id AND x.released_at IS NULL
                    ) THEN 100 ELSE 0 END) / 100, 3)
                FROM supplier_bills b
                JOIN supplier_bill_lines l ON l.bill_id = b.id
                LEFT JOIN job_allocations a ON a.source_line_id = l.id AND a.job_id = $2 AND a.released_at IS NULL
                WHERE b.company_id = $1 AND b.state = 'posted'
                  AND (a.id IS NOT NULL OR (b.job_id = $2 AND NOT EXISTS (
                      SELECT 1 FROM job_allocations x WHERE x.source_line_id = l.id AND x.released_at IS NULL)))
                UNION ALL
                SELECT 0, round((CASE WHEN l.recoverable THEN l.net_amount ELSE l.line_total END)
                    * COALESCE(a.percent, CASE WHEN x.job_id = $2 AND NOT EXISTS (
                        SELECT 1 FROM job_allocations y WHERE y.source_line_id = l.id AND y.released_at IS NULL
                    ) THEN 100 ELSE 0 END) / 100, 3)
                FROM direct_expenses x
                JOIN direct_expense_lines l ON l.expense_id = x.id
                LEFT JOIN job_allocations a ON a.source_line_id = l.id AND a.job_id = $2 AND a.released_at IS NULL
                WHERE x.company_id = $1 AND x.state = 'posted'
                  AND (a.id IS NOT NULL OR (x.job_id = $2 AND NOT EXISTS (
                      SELECT 1 FROM job_allocations y WHERE y.source_line_id = l.id AND y.released_at IS NULL)))
            ) lines
        ) figures",
    )
    .bind(company)
    .bind(job)
    .fetch_one(pool)
    .await
    .unwrap();
    let allocations: Vec<(Uuid, String)> = sqlx::query_as(
        "SELECT id, percent::text FROM job_allocations
         WHERE company_id = $1 AND released_at IS NULL ORDER BY id",
    )
    .bind(company)
    .fetch_all(pool)
    .await
    .unwrap();
    format!("{counts:?}|{profit:?}|{allocations:?}")
}

struct Books {
    vertical: String,
    logistics: String,
    cash: String,
    revenue: String,
    expense: String,
    zero: String,
    customer: String,
    lens: String,
    ads: String,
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
    let cash = account(app, admin, company, "1200", "Cash", "asset", "asset").await;
    let receivable = account(app, admin, company, "1100", "Receivable", "asset", "asset").await;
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
    let vertical = ensure_vertical(migrator, company, "EVN", "Zoom Events").await;
    let logistics = ensure_vertical(migrator, company, "LOG", "Zoom Logistics").await;
    for (kind, prefix) in [
        ("invoice", "INV"),
        ("receipt", "RCT"),
        ("bill", "BILL"),
        ("expense", "EXP"),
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
    let customer = ok(
        app,
        "POST",
        &format!("/companies/{company}/organizations"),
        admin,
        Some(&party("MIT", true, false)),
    )
    .await;
    let lens = ok(
        app,
        "POST",
        &format!("/companies/{company}/organizations"),
        admin,
        Some(&party("Lens Studio", false, true)),
    )
    .await;
    let ads = ok(
        app,
        "POST",
        &format!("/companies/{company}/organizations"),
        admin,
        Some(&party("AdWorks Media", false, true)),
    )
    .await;
    Books {
        vertical: vertical.to_string(),
        logistics: logistics.to_string(),
        cash,
        revenue,
        expense,
        zero: zero["id"].as_str().unwrap().to_owned(),
        customer: customer["id"].as_str().unwrap().to_owned(),
        lens: lens["id"].as_str().unwrap().to_owned(),
        ads: ads["id"].as_str().unwrap().to_owned(),
    }
}

struct Draft {
    id: String,
    version: Value,
}

async fn issue_invoice(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    books: &Books,
    date: &str,
    reference: &str,
    price: &str,
) -> String {
    let created = ok(
        app,
        "POST",
        &format!("/companies/{company}/invoices"),
        token,
        Some(
            &json!({
                "organization_id": books.customer,
                "vertical_id": books.vertical,
                "document_date": date,
                "secondary_date": date,
                "reference": reference,
                "description": reference,
                "lines": [{
                    "description": reference,
                    "quantity": "1",
                    "unit_price": price,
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
    let id = created["id"].as_str().unwrap().to_owned();
    ok(
        app,
        "POST",
        &format!("/companies/{company}/invoices/{id}/issue"),
        token,
        Some(&json!({"version": created["version"], "idempotency_key": format!("alloc-issue-{reference}")}).to_string()),
    )
    .await;
    id
}

async fn draft_bill(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    books: &Books,
    supplier: &str,
    date: &str,
    price: &str,
    number: &str,
) -> Draft {
    draft_bill_lines(
        app,
        token,
        company,
        books,
        supplier,
        date,
        number,
        &[(price, number)],
    )
    .await
}

async fn draft_bill_lines(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    books: &Books,
    supplier: &str,
    date: &str,
    number: &str,
    lines: &[(&str, &str)],
) -> Draft {
    let lines: Vec<Value> = lines
        .iter()
        .map(|(price, description)| {
            json!({
                "description": description,
                "quantity": "1",
                "unit_price": price,
                "discount_kind": "amount",
                "discount_value": "0.000",
                "tax_code_id": books.zero,
                "account_id": books.expense,
                "classification": "expense",
                "recoverable": false
            })
        })
        .collect();
    let created = ok(
        app,
        "POST",
        &format!("/companies/{company}/bills"),
        token,
        Some(
            &json!({
                "organization_id": supplier,
                "vertical_id": books.vertical,
                "bill_date": date,
                "supply_date": date,
                "due_date": date,
                "supplier_document_number": number,
                "description": number,
                "lines": lines
            })
            .to_string(),
        ),
    )
    .await;
    Draft {
        id: created["id"].as_str().unwrap().to_owned(),
        version: created["version"].clone(),
    }
}

async fn posted_bill(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    books: &Books,
    supplier: &str,
    date: &str,
    price: &str,
    number: &str,
    customer: Option<&str>,
    job: Option<&str>,
) -> String {
    let draft = draft_bill(app, token, company, books, supplier, date, price, number).await;
    if customer.is_some() || job.is_some() {
        classify(
            app,
            token,
            company,
            "supplier_bill",
            &draft.id,
            customer,
            job,
        )
        .await;
    }
    let version = reload_version(app, token, company, "bills", &draft.id).await;
    issue_draft(
        app,
        token,
        company,
        "bills",
        &draft.id,
        &version,
        &format!("alloc-post-{number}"),
    )
    .await;
    draft.id
}

async fn posted_expense(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    books: &Books,
    payee: Option<&str>,
    customer: Option<&str>,
    date: &str,
    price: &str,
    reference: &str,
    key: &str,
) -> String {
    let mut body = json!({
        "vertical_id": books.vertical,
        "settlement": "paid",
        "expense_date": date,
        "cash_account_id": books.cash,
        "reference": reference,
        "description": key,
        "idempotency_key": key,
        "lines": [{
            "description": key,
            "quantity": "1",
            "unit_price": price,
            "discount_kind": "amount",
            "discount_value": "0.000",
            "tax_code_id": books.zero,
            "account_id": books.expense,
            "classification": "expense",
            "recoverable": false
        }]
    });
    if let Some(payee) = payee {
        body["organization_id"] = json!(payee);
    }
    if let Some(customer) = customer {
        body["customer_organization_id"] = json!(customer);
    }
    let created = ok(
        app,
        "POST",
        &format!("/companies/{company}/expenses"),
        token,
        Some(&body.to_string()),
    )
    .await;
    let id = created["id"].as_str().unwrap().to_owned();
    issue_draft(
        app,
        token,
        company,
        "expenses",
        &id,
        &created["version"],
        &format!("alloc-post-{key}"),
    )
    .await;
    id
}

async fn classify(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    kind: &str,
    document_id: &str,
    customer: Option<&str>,
    job: Option<&str>,
) {
    let mut body = serde_json::Map::new();
    if let Some(job) = job {
        body.insert("job_id".to_owned(), json!(job));
    }
    if customer.is_some() {
        body.insert(
            "classification".to_owned(),
            json!({"customer_organization_id": customer}),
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

async fn reload_version(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    collection: &str,
    document_id: &str,
) -> Value {
    ok(
        app,
        "GET",
        &format!("/companies/{company}/{collection}/{document_id}"),
        token,
        None,
    )
    .await["version"]
        .clone()
}

async fn allocate(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    job: &str,
    kind: &str,
    line: &str,
    percent: &str,
) {
    ok(
        app,
        "POST",
        &format!("/companies/{company}/jobs/{job}/allocations"),
        token,
        Some(&json!({"source_kind": kind, "source_line_id": line, "percent": percent}).to_string()),
    )
    .await;
}

async fn job_profit(app: &axum::Router, token: &str, company: Uuid, job: &str) -> Value {
    ok(
        app,
        "GET",
        &format!("/companies/{company}/jobs/{job}?as_of=2026-12-31"),
        token,
        None,
    )
    .await["profit"]
        .clone()
}

fn row(
    id: &str,
    kind: &str,
    reference: &str,
    number: &str,
    date: &str,
    total: &str,
    share: &str,
    payee: &str,
    customer: &str,
) -> Value {
    json!({
        "client_row_id": id,
        "document_kind": kind,
        "source_reference": reference,
        "source_number": number,
        "source_date": date,
        "source_currency": "BHD",
        "source_amount": total,
        "project_allocation": share,
        "source_payee": payee,
        "source_customer": customer
    })
}

fn confirm_whole(job: &str, documents: &[(&str, &str, &str)]) -> Value {
    json!({
        "exclude_drafts": true,
        "links": documents.iter().map(|(id, kind, document)| json!({
            "client_row_id": id,
            "idempotency_key": format!("job:{job}:{kind}:{document}:whole:100"),
            "document_kind": kind,
            "document_id": document,
            "mode": "whole_document"
        })).collect::<Vec<_>>()
    })
}

fn line_confirm(
    job: &str,
    id: &str,
    kind: &str,
    document: &str,
    source_kind: &str,
    line: &str,
    percent: &str,
    replace_existing: bool,
) -> Value {
    json!({
        "links": [{
            "client_row_id": id,
            "idempotency_key": format!("job:{job}:{kind}:{document}:{source_kind}:{line}:{percent}"),
            "document_kind": kind,
            "document_id": document,
            "mode": "lines",
            "replace_existing": replace_existing,
            "lines": [{"source_kind": source_kind, "source_line_id": line, "percent": percent}]
        }]
    })
}

async fn preview_rows(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    job: &str,
    body: &Value,
) -> Value {
    ok(
        app,
        "POST",
        &format!("/companies/{company}/jobs/{job}/allocation-import/preview"),
        token,
        Some(&body.to_string()),
    )
    .await
}

async fn preview_file(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    job: &str,
    name: &str,
    csv: &str,
) -> Value {
    preview_bytes(app, token, company, job, name, csv.as_bytes(), "text/csv").await
}

async fn preview_bytes(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    job: &str,
    name: &str,
    bytes: &[u8],
    content_type: &str,
) -> Value {
    let boundary = "allocboundary";
    let mut body = Vec::new();
    body.extend(format!("--{boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"{name}\"\r\nContent-Type: {content_type}\r\n\r\n").into_bytes());
    body.extend(bytes);
    body.extend(format!("\r\n--{boundary}--\r\n").into_bytes());
    let request = Request::builder()
        .method("POST")
        .uri(format!(
            "/companies/{company}/jobs/{job}/allocation-import/preview"
        ))
        .header(
            "content-type",
            format!("multipart/form-data; boundary={boundary}"),
        )
        .header("authorization", format!("Bearer {token}"))
        .body(Body::from(body))
        .unwrap();
    let response = app.clone().oneshot(request).await.unwrap();
    let status = response.status();
    let bytes = response.into_body().collect().await.unwrap().to_bytes();
    let text = String::from_utf8_lossy(&bytes).into_owned();
    assert_eq!(status, StatusCode::OK, "{text}");
    serde_json::from_str(&text).unwrap()
}

async fn confirm(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    job: &str,
    body: &Value,
) -> (StatusCode, Value) {
    let (status, text) = call(
        app,
        "POST",
        &format!("/companies/{company}/jobs/{job}/allocation-import/confirm"),
        Some(token),
        Some(&body.to_string()),
    )
    .await;
    let parsed = serde_json::from_str(&text).unwrap_or(json!({"raw": text}));
    (status, parsed)
}

fn by_client<'a>(body: &'a Value, id: &str) -> &'a Value {
    body["links"]
        .as_array()
        .unwrap()
        .iter()
        .find(|link| link["client_row_id"] == id)
        .unwrap_or_else(|| panic!("missing {id} in {body}"))
}

fn by_reference<'a>(body: &'a Value, reference: &str) -> &'a Value {
    body["links"]
        .as_array()
        .unwrap()
        .iter()
        .find(|link| link["source"]["reference"] == reference)
        .unwrap_or_else(|| panic!("missing {reference} in {body}"))
}

async fn active_percents(pool: &PgPool, line: &str) -> Vec<(Uuid, String)> {
    sqlx::query_as(
        "SELECT job_id, percent::text FROM job_allocations
         WHERE source_line_id = $1 AND released_at IS NULL ORDER BY percent",
    )
    .bind(Uuid::parse_str(line).unwrap())
    .fetch_all(pool)
    .await
    .unwrap()
}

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

async fn ensure_vertical(pool: &PgPool, company: Uuid, code: &str, name: &str) -> Uuid {
    if let Some(id) = sqlx::query_scalar(
        "SELECT id FROM business_verticals WHERE company_id = $1 AND lower(code) = lower($2)",
    )
    .bind(company)
    .bind(code)
    .fetch_optional(pool)
    .await
    .unwrap()
    {
        return id;
    }
    sqlx::query_scalar(
        "INSERT INTO business_verticals (company_id, code, name) VALUES ($1, $2, $3) RETURNING id",
    )
    .bind(company)
    .bind(code)
    .bind(name)
    .fetch_one(pool)
    .await
    .unwrap()
}

async fn cleanup(pool: &PgPool) {
    let companies = "(SELECT id FROM companies WHERE name LIKE 'Test Alloc Import %')";
    for table in [
        "job_allocations",
        "job_suggestion_dismissals",
        "record_notes",
        "record_activities",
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
        "organizations",
    ] {
        sqlx::query(sqlx::AssertSqlSafe(format!(
            "DELETE FROM {table} WHERE company_id IN {companies}"
        )))
        .execute(pool)
        .await
        .unwrap();
    }
    sqlx::query("DELETE FROM companies WHERE name LIKE 'Test Alloc Import %'")
        .execute(pool)
        .await
        .unwrap();
    sqlx::query("DELETE FROM users WHERE username LIKE 'allocimp.%'")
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
