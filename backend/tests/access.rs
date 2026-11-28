use std::sync::Arc;

use axum::body::Body;
use axum::http::{Request, StatusCode};
use http_body_util::BodyExt;
use serde_json::{Value, json};
use sqlx::PgPool;
use tower::ServiceExt;
use uuid::Uuid;
use zoom_accounting_backend::{
    Config, PgProbe, VerticalGrant, api_router, create_company, create_user, create_vertical,
    grant_membership, lazy_pool,
};

const PASSWORD: &str = "Test-Access-Pass-1";
const NEW_USER_PASSWORD: &str = "Test-Access-Created-9";

#[tokio::test]
#[ignore]
async fn company_and_vertical_scope_is_enforced_on_the_server() {
    let runtime = test_config();
    let migrator = migrator_pool();
    reset(&migrator).await;
    create_user(&migrator, "acc.user.platform", PASSWORD, true)
        .await
        .unwrap();
    for name in [
        "acc.user.owner",
        "acc.user.north",
        "acc.user.south",
        "acc.user.lead",
        "acc.user.group",
        "acc.user.legacy",
    ] {
        create_user(&migrator, name, PASSWORD, false).await.unwrap();
    }
    create_company(&migrator, "Test Access Alpha")
        .await
        .unwrap();
    create_company(&migrator, "Test Access Beta").await.unwrap();
    create_vertical(&migrator, "Test Access Alpha", "NORTH", "North trading")
        .await
        .unwrap();
    create_vertical(&migrator, "Test Access Alpha", "SOUTH", "South trading")
        .await
        .unwrap();
    create_vertical(&migrator, "Test Access Beta", "BETA1", "Beta trading")
        .await
        .unwrap();
    let grants = [
        (
            "acc.user.owner",
            "company_administrator",
            VerticalGrant::All,
        ),
        (
            "acc.user.north",
            "accountant",
            VerticalGrant::Selected(vec!["NORTH".to_owned()]),
        ),
        (
            "acc.user.south",
            "accountant",
            VerticalGrant::Selected(vec!["SOUTH".to_owned()]),
        ),
        (
            "acc.user.lead",
            "company_administrator",
            VerticalGrant::Selected(vec!["NORTH".to_owned()]),
        ),
    ];
    for (user, role, verticals) in &grants {
        grant_membership(&migrator, user, "Test Access Alpha", role, verticals)
            .await
            .unwrap();
    }
    let alpha = company_id(&migrator, "Test Access Alpha").await;
    let beta = company_id(&migrator, "Test Access Beta").await;
    let north = vertical_id(&migrator, alpha, "NORTH").await;
    let south = vertical_id(&migrator, alpha, "SOUTH").await;
    let beta1 = vertical_id(&migrator, beta, "BETA1").await;

    // A membership written the way earlier releases wrote it reaches no vertical.
    let legacy_user = user_id(&migrator, "acc.user.legacy").await;
    sqlx::query(
        "INSERT INTO company_memberships (user_id, company_id, role) VALUES ($1, $2, 'accountant')",
    )
    .bind(legacy_user)
    .bind(beta)
    .execute(&migrator)
    .await
    .unwrap();
    let legacy_all: bool = sqlx::query_scalar(
        "SELECT all_verticals FROM company_memberships WHERE user_id = $1 AND company_id = $2",
    )
    .bind(legacy_user)
    .bind(beta)
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert!(!legacy_all);

    let app = app(runtime);
    let platform = token(&app, "acc.user.platform").await;
    let owner = token(&app, "acc.user.owner").await;
    let north_user = token(&app, "acc.user.north").await;
    let south_user = token(&app, "acc.user.south").await;
    let lead = token(&app, "acc.user.lead").await;
    let group_admin = token(&app, "acc.user.group").await;
    let legacy = token(&app, "acc.user.legacy").await;

    let companies = ok(&app, "GET", "/companies", &north_user, None).await;
    assert_eq!(companies["companies"].as_array().unwrap().len(), 1);
    assert_eq!(companies["companies"][0]["all_verticals"], false);
    assert_eq!(companies["companies"][0]["vertical_count"], 1);
    let visible = ok(
        &app,
        "GET",
        &format!("/companies/{alpha}/verticals"),
        &north_user,
        None,
    )
    .await;
    let codes: Vec<&str> = visible["verticals"]
        .as_array()
        .unwrap()
        .iter()
        .map(|vertical| vertical["code"].as_str().unwrap())
        .collect();
    assert_eq!(codes, ["NORTH"]);
    assert_eq!(visible["unassigned_visible"], false);

    // Login grants a platform administrator every company and all verticals.
    let platform_journals = call(
        &app,
        "GET",
        &format!("/companies/{alpha}/journals"),
        Some(&platform),
        None,
    )
    .await;
    assert_eq!(platform_journals.0, StatusCode::OK);
    let legacy_trial = call(
        &app,
        "GET",
        &format!("/companies/{beta}/reports/trial-balance?to=2026-12-31"),
        Some(&legacy),
        None,
    )
    .await;
    assert_eq!(legacy_trial.0, StatusCode::FORBIDDEN, "{}", legacy_trial.1);
    assert!(legacy_trial.1.contains("company_wide_required"));

    ok(
        &app,
        "POST",
        &format!("/companies/{alpha}/accounting-settings"),
        &owner,
        None,
    )
    .await;
    ok(
        &app,
        "PUT",
        &format!("/companies/{alpha}/accounting-profile"),
        &owner,
        Some(
            &json!({
                "legal_name": "Access Test W.L.L.",
                "address": "Manama",
                "tax_identifier": "220000009",
                "phone": "17000009",
                "email": "accounts@access.test"
            })
            .to_string(),
        ),
    )
    .await;
    ok(
        &app,
        "POST",
        &format!("/companies/{alpha}/fiscal-periods"),
        &owner,
        Some(
            &json!({"name": "2026", "starts_on": "2026-01-01", "ends_on": "2026-12-31"})
                .to_string(),
        ),
    )
    .await;
    let cash = account(&app, &owner, alpha, "1000", "Cash", "asset", "asset").await;
    let receivable = account(&app, &owner, alpha, "1200", "Receivables", "asset", "asset").await;
    let equity = account(
        &app,
        &owner,
        alpha,
        "3900",
        "Opening equity",
        "equity",
        "equity",
    )
    .await;
    let revenue = account(&app, &owner, alpha, "4000", "Sales", "income", "revenue").await;
    map_control(&app, &owner, alpha, "accounts_receivable", &receivable).await;
    map_control(&app, &owner, alpha, "default_cash", &cash).await;
    map_control(&app, &owner, alpha, "opening_balance_equity", &equity).await;

    // Writes need an explicit vertical the member holds.
    let missing = call(
        &app,
        "POST",
        &format!("/companies/{alpha}/journals"),
        Some(&north_user),
        Some(&journal(None, &cash, &revenue, "10.000", "No vertical")),
    )
    .await;
    assert_eq!(missing.0, StatusCode::FORBIDDEN, "{}", missing.1);
    assert!(missing.1.contains("vertical_required"));
    let foreign = call(
        &app,
        "POST",
        &format!("/companies/{alpha}/journals"),
        Some(&north_user),
        Some(&journal(
            Some(south),
            &cash,
            &revenue,
            "10.000",
            "Wrong vertical",
        )),
    )
    .await;
    assert_eq!(foreign.0, StatusCode::FORBIDDEN, "{}", foreign.1);
    assert!(foreign.1.contains("vertical_unavailable"));
    let other_company = call(
        &app,
        "POST",
        &format!("/companies/{alpha}/journals"),
        Some(&owner),
        Some(&journal(
            Some(beta1),
            &cash,
            &revenue,
            "10.000",
            "Beta vertical",
        )),
    )
    .await;
    assert_eq!(
        other_company.0,
        StatusCode::FORBIDDEN,
        "{}",
        other_company.1
    );
    let cross = sqlx::query(
        "INSERT INTO journals (company_id, created_by, vertical_id) VALUES ($1, $2, $3)",
    )
    .bind(alpha)
    .bind(user_id(&migrator, "acc.user.owner").await)
    .bind(beta1)
    .execute(&migrator)
    .await;
    let cross = cross.unwrap_err();
    assert_eq!(
        cross
            .as_database_error()
            .and_then(|error| error.code())
            .as_deref(),
        Some("23503"),
        "a journal cannot use another company's vertical"
    );

    let north_draft = ok(
        &app,
        "POST",
        &format!("/companies/{alpha}/journals"),
        &north_user,
        Some(&journal(
            Some(north),
            &cash,
            &revenue,
            "25.000",
            "North sale",
        )),
    )
    .await;
    assert_eq!(north_draft["vertical_code"], "NORTH");
    let north_journal = north_draft["id"].as_str().unwrap().to_owned();
    let south_draft = ok(
        &app,
        "POST",
        &format!("/companies/{alpha}/journals"),
        &owner,
        Some(&journal(
            Some(south),
            &cash,
            &revenue,
            "40.000",
            "South sale",
        )),
    )
    .await;
    let south_journal = south_draft["id"].as_str().unwrap().to_owned();
    let company_draft = ok(
        &app,
        "POST",
        &format!("/companies/{alpha}/journals"),
        &owner,
        Some(&journal(None, &cash, &revenue, "5.000", "Company level")),
    )
    .await;
    let company_journal = company_draft["id"].as_str().unwrap().to_owned();
    assert!(company_draft["vertical_id"].is_null());

    let moved = call(
        &app,
        "PUT",
        &format!("/companies/{alpha}/journals/{north_journal}"),
        Some(&north_user),
        Some(&update(1, Some(south), &cash, &revenue, "25.000", "Moved")),
    )
    .await;
    assert_eq!(moved.0, StatusCode::FORBIDDEN, "{}", moved.1);

    let listed = ok(
        &app,
        "GET",
        &format!("/companies/{alpha}/journals"),
        &north_user,
        None,
    )
    .await;
    let ids: Vec<&str> = listed["journals"]
        .as_array()
        .unwrap()
        .iter()
        .map(|row| row["id"].as_str().unwrap())
        .collect();
    assert_eq!(ids, [north_journal.as_str()]);
    for hidden in [&south_journal, &company_journal] {
        let (status, _) = call(
            &app,
            "GET",
            &format!("/companies/{alpha}/journals/{hidden}"),
            Some(&north_user),
            None,
        )
        .await;
        assert_eq!(status, StatusCode::NOT_FOUND);
    }
    let foreign_post = call(
        &app,
        "POST",
        &format!("/companies/{alpha}/journals/{south_journal}/post"),
        Some(&north_user),
        Some(&json!({"version": 1, "idempotency_key": "acc-foreign-post"}).to_string()),
    )
    .await;
    assert_eq!(foreign_post.0, StatusCode::NOT_FOUND);
    let unassigned_list = call(
        &app,
        "GET",
        &format!("/companies/{alpha}/journals?vertical=unassigned"),
        Some(&north_user),
        None,
    )
    .await;
    assert_eq!(unassigned_list.0, StatusCode::FORBIDDEN);
    let owner_unassigned = ok(
        &app,
        "GET",
        &format!("/companies/{alpha}/journals?vertical=unassigned"),
        &owner,
        None,
    )
    .await;
    assert_eq!(owner_unassigned["journals"].as_array().unwrap().len(), 1);
    assert_eq!(
        owner_unassigned["journals"][0]["id"],
        company_journal.as_str()
    );

    for (draft, token, key) in [
        (&north_draft, &north_user, "acc-post-north"),
        (&south_draft, &owner, "acc-post-south"),
        (&company_draft, &owner, "acc-post-company"),
    ] {
        ok(
            &app,
            "POST",
            &format!(
                "/companies/{alpha}/journals/{}/post",
                draft["id"].as_str().unwrap()
            ),
            token,
            Some(&json!({"version": draft["version"], "idempotency_key": key}).to_string()),
        )
        .await;
    }
    let relabel = sqlx::query("UPDATE journals SET vertical_id = $2 WHERE id = $1")
        .bind(Uuid::parse_str(&north_journal).unwrap())
        .bind(south)
        .execute(&migrator)
        .await;
    assert!(relabel.is_err(), "posted classification cannot change");

    // Reports: complete books need every vertical; partial views say so.
    let partial = call(
        &app,
        "GET",
        &format!("/companies/{alpha}/reports/trial-balance?to=2026-12-31"),
        Some(&north_user),
        None,
    )
    .await;
    assert_eq!(partial.0, StatusCode::FORBIDDEN);
    assert!(partial.1.contains("company_wide_required"));
    let north_trial = ok(
        &app,
        "GET",
        &format!("/companies/{alpha}/reports/trial-balance?to=2026-12-31&vertical={north}"),
        &north_user,
        None,
    )
    .await;
    assert_eq!(north_trial["scope"]["kind"], "vertical");
    assert_eq!(north_trial["scope"]["complete"], false);
    assert_eq!(north_trial["debit_total"], "25.000");
    let south_trial = call(
        &app,
        "GET",
        &format!("/companies/{alpha}/reports/trial-balance?to=2026-12-31&vertical={south}"),
        Some(&north_user),
        None,
    )
    .await;
    assert_eq!(south_trial.0, StatusCode::FORBIDDEN);
    let company_trial = ok(
        &app,
        "GET",
        &format!("/companies/{alpha}/reports/trial-balance?to=2026-12-31"),
        &owner,
        None,
    )
    .await;
    assert_eq!(company_trial["scope"]["complete"], true);
    assert_eq!(company_trial["debit_total"], "70.000");
    let day_book = ok(
        &app,
        "GET",
        &format!(
            "/companies/{alpha}/reports/day-book?from=2026-01-01&to=2026-12-31&vertical={north}"
        ),
        &north_user,
        None,
    )
    .await;
    assert_eq!(day_book["journals"].as_array().unwrap().len(), 1);
    let ledger = ok(
        &app,
        "GET",
        &format!(
            "/companies/{alpha}/reports/general-ledger?from=2026-01-01&to=2026-12-31&vertical=unassigned"
        ),
        &owner,
        None,
    )
    .await;
    assert_eq!(ledger["scope"]["kind"], "unassigned");
    assert_eq!(ledger["movement_debit_total"], "5.000");

    // Openings carry the chosen vertical into the posted journal.
    let opening = ok(
        &app,
        "POST",
        &format!("/companies/{alpha}/opening-balances"),
        &owner,
        Some(
            &json!({
                "vertical_id": south,
                "account_id": cash,
                "accounting_date": "2026-01-01",
                "debit": "100.000",
                "credit": "0.000",
                "idempotency_key": "acc-opening-1"
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(opening["vertical_id"], south.to_string());

    // Sales documents follow the same rules, and receipts stay in one vertical.
    for (kind, prefix) in [("invoice", "INV"), ("receipt", "RCT")] {
        ok(
            &app,
            "PUT",
            &format!("/companies/{alpha}/document-sequences"),
            &owner,
            Some(&json!({"document_kind": kind, "prefix": prefix, "next_number": 1}).to_string()),
        )
        .await;
    }
    sqlx::query(
        "INSERT INTO reference_vertical_bindings (company_id, vertical_id, official_code, explicit)
         SELECT company_id, id, CASE code WHEN 'NORTH' THEN 'EVN' ELSE 'REA' END, true
         FROM business_verticals
         WHERE company_id = $1 AND code IN ('NORTH', 'SOUTH')
         ON CONFLICT DO NOTHING",
    )
    .bind(alpha)
    .execute(&migrator)
    .await
    .unwrap();
    sqlx::query(
        "SELECT initialize_reference_series(verticals.company_id, NULL, verticals.id, false, types.code, 1, 'Test series start')
         FROM business_verticals verticals
         JOIN reference_document_types types ON types.legacy_kind IN ('invoice', 'receipt')
         WHERE verticals.company_id = $1 AND verticals.code IN ('NORTH', 'SOUTH')",
    )
    .bind(alpha)
    .execute(&migrator)
    .await
    .unwrap();
    let customer = ok(
        &app,
        "POST",
        &format!("/companies/{alpha}/organizations"),
        &owner,
        Some(
            &json!({
                "name": "Access Customer",
                "is_customer": true,
                "is_supplier": false,
                "billing_address": "Manama",
                "tax_identifier": "200000009",
                "phone": "",
                "email": ""
            })
            .to_string(),
        ),
    )
    .await;
    let customer_id = customer["id"].as_str().unwrap().to_owned();
    let notax = ok(
        &app,
        "POST",
        &format!("/companies/{alpha}/tax-codes"),
        &owner,
        Some(
            &json!({
                "code": "NOTAX",
                "name": "Out of scope",
                "treatment": "out_of_scope",
                "rate": "0.000",
                "output_account_id": null
            })
            .to_string(),
        ),
    )
    .await;
    let notax_id = notax["id"].as_str().unwrap().to_owned();
    let draft_invoice = ok(
        &app,
        "POST",
        &format!("/companies/{alpha}/invoices"),
        &north_user,
        Some(&invoice(Some(north), &customer_id, &notax_id, &revenue)),
    )
    .await;
    let invoice_id = draft_invoice["id"].as_str().unwrap().to_owned();
    let issued = ok(
        &app,
        "POST",
        &format!("/companies/{alpha}/invoices/{invoice_id}/issue"),
        &north_user,
        Some(
            &json!({"version": draft_invoice["version"], "idempotency_key": "acc-inv-1"})
                .to_string(),
        ),
    )
    .await;
    assert_eq!(
        journal_vertical(&migrator, issued["journal_id"].as_str().unwrap()).await,
        Some(north)
    );
    let south_invoices = ok(
        &app,
        "GET",
        &format!("/companies/{alpha}/invoices"),
        &south_user,
        None,
    )
    .await;
    assert_eq!(south_invoices["invoices"].as_array().unwrap().len(), 0);
    for path in ["", "/pdf"] {
        let (status, _) = call(
            &app,
            "GET",
            &format!("/companies/{alpha}/invoices/{invoice_id}{path}"),
            Some(&south_user),
            None,
        )
        .await;
        assert_eq!(status, StatusCode::NOT_FOUND, "invoice{path}");
    }
    let crossed = call(
        &app,
        "POST",
        &format!("/companies/{alpha}/receipts"),
        Some(&owner),
        Some(&receipt(
            Some(south),
            &customer_id,
            &cash,
            &invoice_id,
            "acc-rct-cross",
        )),
    )
    .await;
    assert_eq!(crossed.0, StatusCode::UNPROCESSABLE_ENTITY, "{}", crossed.1);
    assert!(crossed.1.contains("allocation_vertical"));
    let paid = ok(
        &app,
        "POST",
        &format!("/companies/{alpha}/receipts"),
        &north_user,
        Some(&receipt(
            Some(north),
            &customer_id,
            &cash,
            &invoice_id,
            "acc-rct-north",
        )),
    )
    .await;
    assert_eq!(paid["vertical_id"], north.to_string());
    assert_eq!(
        journal_vertical(&migrator, paid["journal_id"].as_str().unwrap()).await,
        Some(north)
    );
    let aging_all = call(
        &app,
        "GET",
        &format!("/companies/{alpha}/reports/receivables-aging?as_of=2026-12-31"),
        Some(&north_user),
        None,
    )
    .await;
    assert_eq!(aging_all.0, StatusCode::FORBIDDEN);
    let aging_north = ok(
        &app,
        "GET",
        &format!("/companies/{alpha}/reports/receivables-aging?as_of=2026-12-31&vertical={north}"),
        &north_user,
        None,
    )
    .await;
    assert_eq!(aging_north["scope"]["complete"], false);

    // Administration stays inside the administrator's own scope.
    let created = ok(
        &app,
        "POST",
        "/admin/users",
        &lead,
        Some(&json!({"username": "acc.user.new", "password": NEW_USER_PASSWORD}).to_string()),
    )
    .await;
    assert!(created["id"].is_string());
    let new_user = token_with(&app, "acc.user.new", NEW_USER_PASSWORD).await;
    let membership = |username: &str, role: &str, all: bool, verticals: Vec<Uuid>| {
        json!({
            "username": username,
            "role": role,
            "all_verticals": all,
            "vertical_ids": verticals
        })
        .to_string()
    };
    let members_uri = format!("/admin/companies/{alpha}/members");
    assert_eq!(
        call(
            &app,
            "PUT",
            &members_uri,
            Some(&lead),
            Some(&membership("acc.user.new", "viewer", false, vec![north]))
        )
        .await
        .0,
        StatusCode::NO_CONTENT
    );
    for (body, code) in [
        (
            membership("acc.user.new", "viewer", false, vec![south]),
            "outside_scope",
        ),
        (
            membership("acc.user.new", "viewer", true, vec![]),
            "outside_scope",
        ),
        (
            membership("acc.user.owner", "viewer", false, vec![north]),
            "outside_scope",
        ),
        (
            membership("acc.user.lead", "company_administrator", true, vec![]),
            "self_change",
        ),
    ] {
        let denied = call(&app, "PUT", &members_uri, Some(&lead), Some(&body)).await;
        assert_eq!(denied.0, StatusCode::FORBIDDEN, "{}", denied.1);
        assert!(denied.1.contains(code), "{}", denied.1);
    }
    let by_accountant = call(
        &app,
        "PUT",
        &members_uri,
        Some(&north_user),
        Some(&membership("acc.user.new", "viewer", false, vec![north])),
    )
    .await;
    assert_eq!(by_accountant.0, StatusCode::FORBIDDEN);
    assert!(by_accountant.1.contains("admin_forbidden"));
    let vertical_by_lead = call(
        &app,
        "POST",
        &format!("/admin/companies/{alpha}/verticals"),
        Some(&lead),
        Some(&json!({"code": "EAST", "name": "East"}).to_string()),
    )
    .await;
    assert_eq!(vertical_by_lead.0, StatusCode::FORBIDDEN);
    let members = ok(&app, "GET", &members_uri, &lead, None).await;
    let new_member = members["members"]
        .as_array()
        .unwrap()
        .iter()
        .find(|member| member["username"] == "acc.user.new")
        .unwrap();
    assert_eq!(new_member["verticals"], json!(["NORTH"]));
    assert_eq!(new_member["complete_books"], false);
    assert_eq!(
        new_member["permissions"],
        json!(["view_company", "read_ledger"])
    );
    let new_journals = ok(
        &app,
        "GET",
        &format!("/companies/{alpha}/journals"),
        &new_user,
        None,
    )
    .await;
    let new_rows = new_journals["journals"].as_array().unwrap();
    assert_eq!(
        new_rows.len(),
        3,
        "north manual, invoice, and receipt journals"
    );
    assert!(
        new_rows
            .iter()
            .all(|row| row["vertical_id"] == north.to_string())
    );
    assert_eq!(
        call(
            &app,
            "DELETE",
            &format!("{members_uri}/{}", created["id"].as_str().unwrap()),
            Some(&lead),
            None
        )
        .await
        .0,
        StatusCode::NO_CONTENT
    );
    let (status, _) = call(
        &app,
        "GET",
        &format!("/companies/{alpha}/journals"),
        Some(&new_user),
        None,
    )
    .await;
    assert_eq!(
        status,
        StatusCode::NOT_FOUND,
        "revocation applies to the next request"
    );

    // New verticals reach nobody until an administrator grants them.
    let east = ok(
        &app,
        "POST",
        &format!("/admin/companies/{alpha}/verticals"),
        &owner,
        Some(&json!({"code": "EAST", "name": "East trading"}).to_string()),
    )
    .await;
    let still_north = ok(
        &app,
        "GET",
        &format!("/companies/{alpha}/verticals"),
        &lead,
        None,
    )
    .await;
    assert_eq!(still_north["verticals"].as_array().unwrap().len(), 1);
    assert!(east["id"].is_string());
    assert_eq!(
        call(
            &app,
            "PUT",
            &format!("/admin/companies/{alpha}/verticals/{south}"),
            Some(&owner),
            Some(&json!({"name": "South trading", "active": false}).to_string()),
        )
        .await
        .0,
        StatusCode::NO_CONTENT
    );
    let inactive = call(
        &app,
        "POST",
        &format!("/companies/{alpha}/journals"),
        Some(&south_user),
        Some(&journal(Some(south), &cash, &revenue, "1.000", "Inactive")),
    )
    .await;
    assert_eq!(inactive.0, StatusCode::FORBIDDEN);
    assert!(inactive.1.contains("vertical_unavailable"));
    ok(
        &app,
        "GET",
        &format!("/companies/{alpha}/journals/{south_journal}"),
        &south_user,
        None,
    )
    .await;

    // Business groups: explicit linking, no silent financial access.
    let group = ok(
        &app,
        "POST",
        "/admin/groups",
        &platform,
        Some(&json!({"name": "Test Access Group"}).to_string()),
    )
    .await;
    let group_id = group["id"].as_str().unwrap().to_owned();
    let by_owner = call(
        &app,
        "POST",
        "/admin/groups",
        Some(&owner),
        Some(&json!({"name": "Test Access Rogue"}).to_string()),
    )
    .await;
    assert_eq!(by_owner.0, StatusCode::FORBIDDEN);
    let link = json!({"company_id": alpha}).to_string();
    let link_uri = format!("/admin/groups/{group_id}/companies");
    assert_eq!(
        call(&app, "POST", &link_uri, Some(&platform), Some(&link))
            .await
            .0,
        StatusCode::NO_CONTENT
    );
    let relink = call(&app, "POST", &link_uri, Some(&platform), Some(&link)).await;
    assert_eq!(relink.0, StatusCode::CONFLICT);
    assert!(relink.1.contains("company_already_linked"));
    assert_eq!(
        call(
            &app,
            "PUT",
            &format!("/admin/groups/{group_id}/administrators"),
            Some(&platform),
            Some(&json!({"username": "acc.user.group", "grant": true}).to_string()),
        )
        .await
        .0,
        StatusCode::NO_CONTENT
    );
    let (status, _) = call(
        &app,
        "GET",
        &format!("/companies/{alpha}/journals"),
        Some(&group_admin),
        None,
    )
    .await;
    assert_eq!(status, StatusCode::NOT_FOUND);
    let context = ok(&app, "GET", "/admin/context", &group_admin, None).await;
    assert_eq!(context["companies"][0]["authority"], "group");
    let self_grant = call(
        &app,
        "PUT",
        &members_uri,
        Some(&group_admin),
        Some(&membership("acc.user.group", "viewer", true, vec![])),
    )
    .await;
    assert_eq!(self_grant.0, StatusCode::FORBIDDEN);
    assert!(self_grant.1.contains("self_change"));

    let overview = ok(&app, "GET", "/group-overview", &owner, None).await;
    assert!(
        overview["note"]
            .as_str()
            .unwrap()
            .contains("not consolidated")
    );
    assert_eq!(overview["companies"][0]["currency_code"], "BHD");
    assert!(overview["companies"][0]["receivables_outstanding"].is_string());
    let limited = ok(&app, "GET", "/group-overview", &north_user, None).await;
    assert!(limited["companies"][0]["receivables_outstanding"].is_null());
    assert!(limited["companies"][0]["withheld_reason"].is_string());

    let leaked: i64 = sqlx::query_scalar(
        "SELECT COUNT(*)::bigint FROM security_audit_events
         WHERE coalesce(detail, '') LIKE '%' || $1 || '%' OR coalesce(username, '') LIKE '%' || $1 || '%'",
    )
    .bind(NEW_USER_PASSWORD)
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert_eq!(leaked, 0);
    let granted: i64 = sqlx::query_scalar(
        "SELECT COUNT(*)::bigint FROM security_audit_events
         WHERE event_type = 'membership_granted' AND company_id = $1
           AND actor_user_id = $2 AND detail = 'role viewer; verticals 1 selected'",
    )
    .bind(alpha)
    .bind(user_id(&migrator, "acc.user.lead").await)
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert_eq!(granted, 1);

    reset(&migrator).await;
}

fn journal(
    vertical: Option<Uuid>,
    debit: &str,
    credit: &str,
    amount: &str,
    description: &str,
) -> String {
    json!({
        "vertical_id": vertical,
        "accounting_date": "2026-03-01",
        "description": description,
        "reference": null,
        "lines": [
            {"account_id": debit, "description": description, "debit": amount, "credit": "0.000"},
            {"account_id": credit, "description": description, "debit": "0.000", "credit": amount}
        ]
    })
    .to_string()
}

fn update(
    version: i64,
    vertical: Option<Uuid>,
    debit: &str,
    credit: &str,
    amount: &str,
    description: &str,
) -> String {
    let mut body: Value =
        serde_json::from_str(&journal(vertical, debit, credit, amount, description)).unwrap();
    body["version"] = json!(version);
    body.to_string()
}

fn invoice(vertical: Option<Uuid>, customer: &str, tax_code: &str, revenue: &str) -> String {
    json!({
        "vertical_id": vertical,
        "organization_id": customer,
        "contact_id": null,
        "document_date": "2026-03-02",
        "secondary_date": "2026-04-01",
        "reference": "ACC-1",
        "description": "Access invoice",
        "operation_reference": "",
        "lines": [{
            "description": "Service",
            "quantity": "1.0000",
            "unit_price": "30.000",
            "discount_kind": "amount",
            "discount_value": "0.000",
            "tax_code_id": tax_code,
            "revenue_account_id": revenue
        }]
    })
    .to_string()
}

fn receipt(
    vertical: Option<Uuid>,
    customer: &str,
    cash: &str,
    invoice_id: &str,
    key: &str,
) -> String {
    json!({
        "vertical_id": vertical,
        "idempotency_key": key,
        "organization_id": customer,
        "receipt_date": "2026-03-05",
        "cash_account_id": cash,
        "amount": "30.000",
        "reference": key,
        "description": key,
        "allocations": [{"invoice_id": invoice_id, "amount": "30.000"}]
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

async fn journal_vertical(pool: &PgPool, journal_id: &str) -> Option<Uuid> {
    sqlx::query_scalar("SELECT vertical_id FROM journals WHERE id = $1")
        .bind(Uuid::parse_str(journal_id).unwrap())
        .fetch_one(pool)
        .await
        .unwrap()
}

async fn vertical_id(pool: &PgPool, company: Uuid, code: &str) -> Uuid {
    sqlx::query_scalar("SELECT id FROM business_verticals WHERE company_id = $1 AND code = $2")
        .bind(company)
        .bind(code)
        .fetch_one(pool)
        .await
        .unwrap()
}

async fn user_id(pool: &PgPool, username: &str) -> Uuid {
    sqlx::query_scalar("SELECT id FROM users WHERE username = $1")
        .bind(username)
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
        "DELETE FROM receipt_allocations WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Access %')",
        "DELETE FROM customer_receipts WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Access %')",
        "DELETE FROM sales_invoices WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Access %')",
        "DELETE FROM sales_quotations WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Access %')",
        "DELETE FROM journals WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Access %')",
        "DELETE FROM membership_verticals WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Access %')",
        "DELETE FROM company_memberships WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Access %')",
        "DELETE FROM business_verticals WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Access %')",
        "DELETE FROM companies WHERE name LIKE 'Test Access %'",
        "DELETE FROM business_group_administrators WHERE group_id IN (SELECT id FROM business_groups WHERE name LIKE 'Test Access %')",
        "DELETE FROM business_groups WHERE name LIKE 'Test Access %'",
        "DELETE FROM users WHERE username LIKE 'acc.user.%'",
    ] {
        sqlx::query(statement).execute(pool).await.unwrap();
    }
}

async fn token(app: &axum::Router, username: &str) -> String {
    token_with(app, username, PASSWORD).await
}

async fn token_with(app: &axum::Router, username: &str, password: &str) -> String {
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
