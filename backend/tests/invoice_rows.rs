use std::sync::Arc;

use axum::body::Body;
use axum::http::{HeaderMap, Request, StatusCode};
use http_body_util::BodyExt;
use serde_json::{Value, json};
use sqlx::PgPool;
use tower::ServiceExt;
use uuid::Uuid;
use zoom_accounting_backend::{
    Config, PgProbe, VerticalGrant, api_router, create_company, create_user, grant_membership,
    lazy_pool,
};

const PASSWORD: &str = "Test-Rows-Password-1";

/// The invoice-rows list returns the same invoices, order, amounts, totals,
/// and cursors as the invoice list for every filter and permission, reads
/// nothing it should not, and writes nothing. Draft saves that lose a race
/// with another save or an issue are refused without touching the ledger.
#[tokio::test]
#[ignore]
async fn invoice_rows_match_the_invoice_list_and_conflicts_write_nothing() {
    let migrator = migrator_pool();
    assert_disposable_database(&migrator).await;
    reset(&migrator).await;
    for user in [
        "rows.user.admin",
        "rows.user.accountant",
        "rows.user.viewer",
        "rows.user.limited",
        "rows.user.outsider",
    ] {
        create_user(&migrator, user, PASSWORD, false).await.unwrap();
    }
    create_company(&migrator, "Test Rows Primary")
        .await
        .unwrap();
    create_company(&migrator, "Test Rows Other").await.unwrap();
    let app = app(test_config());
    let company = company_id(&migrator, "Test Rows Primary").await;
    let events = vertical(&migrator, company, "EVN", "Zoom Events").await;
    let logistics = vertical(&migrator, company, "LOG", "Zoom Logistics").await;
    for (user, company, role, grant) in [
        (
            "rows.user.admin",
            "Test Rows Primary",
            "company_administrator",
            VerticalGrant::All,
        ),
        (
            "rows.user.accountant",
            "Test Rows Primary",
            "accountant",
            VerticalGrant::All,
        ),
        (
            "rows.user.viewer",
            "Test Rows Primary",
            "viewer",
            VerticalGrant::All,
        ),
        (
            "rows.user.limited",
            "Test Rows Primary",
            "accountant",
            VerticalGrant::Selected(vec!["EVN".to_owned()]),
        ),
        (
            "rows.user.outsider",
            "Test Rows Other",
            "company_administrator",
            VerticalGrant::All,
        ),
    ] {
        grant_membership(&migrator, user, company, role, &grant)
            .await
            .unwrap();
    }
    let admin = token(&app, "rows.user.admin").await;
    let accountant = token(&app, "rows.user.accountant").await;
    let viewer = token(&app, "rows.user.viewer").await;
    let limited = token(&app, "rows.user.limited").await;
    let outsider = token(&app, "rows.user.outsider").await;

    let base = format!("/companies/{company}");
    ok(
        &app,
        "POST",
        &format!("{base}/accounting-settings"),
        &admin,
        None,
    )
    .await;
    ok(
        &app,
        "POST",
        &format!("{base}/fiscal-periods"),
        &admin,
        Some(json!({"name": "2026", "starts_on": "2026-01-01", "ends_on": "2026-12-31"})),
    )
    .await;
    let cash = account(&app, &admin, company, "1000", "Cash", "asset", "asset").await;
    let receivable = account(
        &app,
        &admin,
        company,
        "1200",
        "Receivables",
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
        "Opening equity",
        "equity",
        "equity",
    )
    .await;
    let revenue = account(&app, &admin, company, "4000", "Sales", "income", "revenue").await;
    let gain = account(
        &app, &admin, company, "4900", "FX gain", "income", "revenue",
    )
    .await;
    let loss = account(
        &app,
        &admin,
        company,
        "6900",
        "FX loss",
        "expense",
        "other_expense",
    )
    .await;
    for (role, id) in [
        ("accounts_receivable", &receivable),
        ("default_cash", &cash),
        ("opening_balance_equity", &equity),
        ("vat_output", &vat),
    ] {
        ok(
            &app,
            "PUT",
            &format!("{base}/control-accounts"),
            &admin,
            Some(json!({"role": role, "account_id": id})),
        )
        .await;
    }
    ok(
        &app,
        "PUT",
        &format!("{base}/fx-accounts"),
        &admin,
        Some(json!({"gain_account_id": gain, "loss_account_id": loss})),
    )
    .await;
    for (kind, prefix) in [
        ("invoice", "INV"),
        ("receipt", "RCT"),
        ("customer_credit", "CCN"),
        ("customer_charge", "CCH"),
        ("customer_refund", "CRF"),
    ] {
        ok(
            &app,
            "PUT",
            &format!("{base}/document-sequences"),
            &admin,
            Some(json!({"document_kind": kind, "prefix": prefix, "next_number": 1})),
        )
        .await;
    }
    let north = party(&app, &admin, company, "North Rows Customer").await;
    let south = party(&app, &admin, company, "South Rows Customer").await;
    let notax = ok(
        &app,
        "POST",
        &format!("{base}/tax-codes"),
        &admin,
        Some(json!({"code": "NOTAX", "name": "No tax", "treatment": "out_of_scope", "rate": "0.000"})),
    )
    .await["id"]
        .as_str()
        .unwrap()
        .to_owned();
    let standard = ok(
        &app,
        "POST",
        &format!("{base}/tax-codes"),
        &admin,
        Some(json!({
            "code": "STD10", "name": "Standard 10", "treatment": "standard",
            "rate": "10.000", "output_account_id": vat
        })),
    )
    .await["id"]
        .as_str()
        .unwrap()
        .to_owned();

    let bhd = |customer: &str, vertical: Uuid, date: &str, due: &str, price: &str| {
        json!({
            "organization_id": customer,
            "vertical_id": vertical,
            "document_date": date,
            "secondary_date": due,
            "reference": format!("REF-{date}-{price}"),
            "description": "Rows test",
            "operation_reference": "",
            "lines": [{
                "description": "Service", "quantity": "1.0000", "unit_price": price,
                "discount_kind": "amount", "discount_value": "0.000",
                "tax_code_id": notax, "revenue_account_id": revenue
            }]
        })
    };
    let draft_events = create(
        &app,
        &admin,
        company,
        bhd(&north, events, "2026-01-05", "2026-02-05", "100.000"),
    )
    .await;
    let draft_logistics = create(
        &app,
        &admin,
        company,
        bhd(&south, logistics, "2026-01-06", "2026-02-06", "50.000"),
    )
    .await;
    let overdue = issue(
        &app,
        &admin,
        company,
        bhd(&north, events, "2026-01-10", "2026-01-20", "200.000"),
        "rows-overdue",
    )
    .await;
    let part_paid = issue(
        &app,
        &admin,
        company,
        bhd(&south, events, "2026-02-01", "2026-12-01", "300.000"),
        "rows-part",
    )
    .await;
    let paid = issue(
        &app,
        &admin,
        company,
        bhd(&north, events, "2026-02-02", "2026-12-02", "80.000"),
        "rows-paid",
    )
    .await;
    let credited = issue(
        &app,
        &admin,
        company,
        bhd(&south, events, "2026-03-01", "2026-12-01", "60.000"),
        "rows-credit",
    )
    .await;
    let reversed = issue(
        &app,
        &admin,
        company,
        bhd(&south, events, "2026-03-02", "2026-12-02", "90.000"),
        "rows-reversed",
    )
    .await;
    let foreign = issue(
        &app,
        &admin,
        company,
        json!({
            "organization_id": north,
            "vertical_id": events,
            "document_date": "2026-03-03",
            "secondary_date": "2026-12-03",
            "description": "USD advisory",
            "currency_code": "USD",
            "accounting_rate": "0.376000",
            "vat_rate": "0.376000",
            "rate_date": "2026-03-03",
            "rate_source": "Documented test quote",
            "rate_note": "Test quote",
            "lines": [{
                "description": "Advisory", "quantity": "1.0000", "unit_price": "100.00",
                "discount_kind": "percent", "discount_value": "0",
                "tax_code_id": standard, "revenue_account_id": revenue
            }]
        }),
        "rows-usd",
    )
    .await;
    assert_eq!(foreign["total"], "41.360", "{foreign}");
    let cancelled = create(
        &app,
        &admin,
        company,
        bhd(&north, events, "2026-03-04", "2026-04-04", "70.000"),
    )
    .await;
    ok(
        &app,
        "POST",
        &format!("{base}/invoices/{}/cancel", id(&cancelled)),
        &admin,
        Some(json!({"version": cancelled["version"]})),
    )
    .await;
    receipt(
        &app,
        &admin,
        company,
        events,
        &south,
        &cash,
        "120.000",
        "rows-receipt-1",
        &part_paid,
    )
    .await;
    receipt(
        &app,
        &admin,
        company,
        events,
        &north,
        &cash,
        "80.000",
        "rows-receipt-2",
        &paid,
    )
    .await;
    let undone = receipt(
        &app,
        &admin,
        company,
        events,
        &south,
        &cash,
        "90.000",
        "rows-receipt-3",
        &reversed,
    )
    .await;
    ok(
        &app,
        "POST",
        &format!("{base}/receipts/{}/reverse", id(&undone)),
        &admin,
        Some(json!({
            "idempotency_key": "rows-r3-reverse",
            "reversal_date": "2026-03-10",
            "reason": "Bounced"
        })),
    )
    .await;
    ok(
        &app,
        "POST",
        &format!("{base}/customer-corrections"),
        &admin,
        Some(json!({
            "idempotency_key": "rows-credit-note",
            "source_id": id(&credited),
            "kind": "credit",
            "correction_date": "2026-03-05",
            "reference": "rows-credit-note",
            "description": "Full credit",
            "lines": [{"line_number": 1, "basis": "quantity", "quantity": "1", "net_amount": null}]
        })),
    )
    .await;

    let writes = ledger_fingerprint(&migrator, company).await;

    // The same filters, order, amounts, totals, and cursors, page by page.
    let searches = ["", "North", "INV", "REF-2026-03"];
    let states = ["", "draft", "issued", "cancelled"];
    for user in [&admin, &viewer, &limited] {
        for search in searches {
            for state in states {
                for extra in [
                    String::new(),
                    format!("&organization_id={north}"),
                    "&from=2026-02-01&to=2026-03-31".to_owned(),
                ] {
                    let mut query = "limit=2".to_owned();
                    if !search.is_empty() {
                        query.push_str(&format!("&search={search}"));
                    }
                    if !state.is_empty() {
                        query.push_str(&format!("&state={state}"));
                    }
                    query.push_str(&extra);
                    compare(&app, user, company, &query).await;
                }
            }
        }
    }

    let everything = rows(&app, &admin, company, "limit=100").await;
    let ids = row_ids(&everything);
    for expected in [
        &draft_events,
        &draft_logistics,
        &overdue,
        &part_paid,
        &paid,
        &reversed,
        &foreign,
    ] {
        assert!(
            ids.contains(&id(expected)),
            "{} missing from {everything}",
            id(expected)
        );
    }
    assert!(
        !ids.contains(&id(&credited)),
        "a fully credited invoice is listed: {everything}"
    );
    assert!(
        !ids.contains(&id(&cancelled)),
        "a cancelled invoice is listed: {everything}"
    );
    let closed = row_ids(&rows(&app, &admin, company, "limit=100&state=cancelled").await);
    assert!(closed.contains(&id(&credited)) && closed.contains(&id(&cancelled)));
    let find = |page: &Value, target: &Value| -> Value {
        page["invoices"]
            .as_array()
            .unwrap()
            .iter()
            .find(|row| row["id"] == target["id"])
            .cloned()
            .unwrap()
    };
    assert_eq!(find(&everything, &overdue)["overdue"], true);
    assert_eq!(find(&everything, &part_paid)["settlement"], "part_paid");
    assert_eq!(find(&everything, &part_paid)["outstanding"], "180.000");
    assert_eq!(find(&everything, &paid)["settlement"], "paid");
    assert_eq!(find(&everything, &reversed)["settlement"], "unpaid");
    assert_eq!(find(&everything, &reversed)["outstanding"], "90.000");
    assert_eq!(find(&everything, &foreign)["total"], "41.360");
    assert_eq!(
        find(&everything, &draft_events)["customer_name"],
        "North Rows Customer"
    );
    let lean: Vec<&String> = everything["invoices"][0]
        .as_object()
        .unwrap()
        .keys()
        .collect();
    for hidden in ["organization_id", "applied_credits", "operation_reference"] {
        assert!(
            !lean.iter().any(|key| key.as_str() == hidden),
            "{hidden} in {lean:?}"
        );
    }
    let legacy = ok(
        &app,
        "GET",
        &format!("{base}/invoices?limit=1"),
        &admin,
        None,
    )
    .await;
    for kept in ["organization_id", "applied_credits", "operation_reference"] {
        assert!(
            legacy["invoices"][0].get(kept).is_some(),
            "the invoice list lost {kept}"
        );
    }

    // Totals cover every matching invoice, not the page.
    let small = rows(&app, &admin, company, "limit=1").await;
    assert_eq!(small["invoices"].as_array().unwrap().len(), 1);
    assert_eq!(small["total_count"], everything["total_count"]);
    assert_eq!(small["total_amount"], everything["total_amount"]);
    assert_eq!(small["total_outstanding"], everything["total_outstanding"]);
    assert_eq!(
        rows(&app, &admin, company, "limit=0").await["invoices"]
            .as_array()
            .unwrap()
            .len(),
        1
    );

    // A vertical-limited user sees only that vertical.
    let narrow = row_ids(&rows(&app, &limited, company, "limit=100").await);
    assert!(!narrow.contains(&id(&draft_logistics)));
    assert!(narrow.contains(&id(&draft_events)));

    // Other companies, missing sessions, and caches are refused.
    let (status, _, _) = call(
        &app,
        "GET",
        &format!("{base}/invoice-rows"),
        Some(&outsider),
        None,
    )
    .await;
    let (legacy_status, _, _) = call(
        &app,
        "GET",
        &format!("{base}/invoices"),
        Some(&outsider),
        None,
    )
    .await;
    assert_eq!(status, legacy_status);
    assert!(
        status == StatusCode::NOT_FOUND || status == StatusCode::FORBIDDEN,
        "{status}"
    );
    let (status, _, _) = call(&app, "GET", &format!("{base}/invoice-rows"), None, None).await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);
    let (_, headers, _) = call(
        &app,
        "GET",
        &format!("{base}/invoice-rows"),
        Some(&viewer),
        None,
    )
    .await;
    assert_eq!(headers["cache-control"], "private, no-store");
    let (status, _, body) = call(
        &app,
        "GET",
        &format!("{base}/invoice-rows?state=posted"),
        Some(&admin),
        None,
    )
    .await;
    let (legacy_status, _, _) = call(
        &app,
        "GET",
        &format!("{base}/invoices?state=posted"),
        Some(&admin),
        None,
    )
    .await;
    assert_eq!(status, legacy_status, "{body}");
    assert!(status.is_client_error(), "{status} {body}");
    let details = ok(&app, "GET", &base, &admin, None).await;
    assert_eq!(details["features"]["invoice_list_pilot"], false);

    // Browsing and previewing write nothing.
    ok(
        &app,
        "GET",
        &format!("{base}/invoices/{}", id(&foreign)),
        &viewer,
        None,
    )
    .await;
    let (status, _, _) = call(
        &app,
        "GET",
        &format!("{base}/invoices/{}/pdf", id(&foreign)),
        Some(&viewer),
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(ledger_fingerprint(&migrator, company).await, writes);

    // Two staff save one draft: the second save is refused and the first stays.
    let opened = ok(
        &app,
        "GET",
        &format!("{base}/invoices/{}", id(&draft_events)),
        &accountant,
        None,
    )
    .await;
    let mut first = bhd(&north, events, "2026-01-05", "2026-02-05", "100.000");
    first["description"] = json!("Saved by the administrator");
    first["version"] = opened["version"].clone();
    let winner = ok(
        &app,
        "PUT",
        &format!("{base}/invoices/{}", id(&draft_events)),
        &admin,
        Some(first),
    )
    .await;
    let mut second = bhd(&north, events, "2026-01-05", "2026-02-05", "999.000");
    second["description"] = json!("Saved by the accountant");
    second["version"] = opened["version"].clone();
    let (status, _, body) = call(
        &app,
        "PUT",
        &format!("{base}/invoices/{}", id(&draft_events)),
        Some(&accountant),
        Some(second.clone()),
    )
    .await;
    assert_eq!(status, StatusCode::CONFLICT, "{body}");
    assert!(
        body.contains("stale_version") && body.contains("Someone else saved"),
        "{body}"
    );
    let stored = ok(
        &app,
        "GET",
        &format!("{base}/invoices/{}", id(&draft_events)),
        &admin,
        None,
    )
    .await;
    assert_eq!(stored["description"], "Saved by the administrator");
    assert_eq!(stored["total"], "100.000");
    assert_eq!(stored["version"], winner["version"]);

    // The server committed an edit and the client never saw the response.
    // Repeating that edit with the version still on screen does not write again.
    let opened_logistics = ok(
        &app,
        "GET",
        &format!("{base}/invoices/{}", id(&draft_logistics)),
        &admin,
        None,
    )
    .await;
    let mut lost = bhd(&south, logistics, "2026-01-06", "2026-02-06", "50.000");
    lost["description"] = json!("Saved before the response was lost");
    lost["version"] = opened_logistics["version"].clone();
    let committed = ok(
        &app,
        "PUT",
        &format!("{base}/invoices/{}", id(&draft_logistics)),
        &admin,
        Some(lost.clone()),
    )
    .await;
    let (status, _, body) = call(
        &app,
        "PUT",
        &format!("{base}/invoices/{}", id(&draft_logistics)),
        Some(&admin),
        Some(lost),
    )
    .await;
    assert_eq!(status, StatusCode::CONFLICT, "{body}");
    let kept = ok(
        &app,
        "GET",
        &format!("{base}/invoices/{}", id(&draft_logistics)),
        &admin,
        None,
    )
    .await;
    assert_eq!(kept["description"], "Saved before the response was lost");
    assert_eq!(kept["version"], committed["version"]);
    let mut other = bhd(&south, logistics, "2026-01-06", "2026-02-06", "50.000");
    other["description"] = json!("Saved by the other accountant");
    other["version"] = committed["version"].clone();
    let intervened = ok(
        &app,
        "PUT",
        &format!("{base}/invoices/{}", id(&draft_logistics)),
        &accountant,
        Some(other),
    )
    .await;
    let mut again = bhd(&south, logistics, "2026-01-06", "2026-02-06", "50.000");
    again["description"] = json!("Saved before the response was lost");
    again["version"] = opened_logistics["version"].clone();
    let (status, _, body) = call(
        &app,
        "PUT",
        &format!("{base}/invoices/{}", id(&draft_logistics)),
        Some(&admin),
        Some(again),
    )
    .await;
    assert_eq!(status, StatusCode::CONFLICT, "{body}");
    let after_other = ok(
        &app,
        "GET",
        &format!("{base}/invoices/{}", id(&draft_logistics)),
        &viewer,
        None,
    )
    .await;
    assert_eq!(after_other["description"], "Saved by the other accountant");
    assert_eq!(after_other["version"], intervened["version"]);

    // The draft is issued while the accountant's editor is still open.
    let before_issue = ledger_fingerprint(&migrator, company).await;
    let issued = ok(
        &app,
        "POST",
        &format!("{base}/invoices/{}/issue", id(&draft_events)),
        &admin,
        Some(json!({"version": winner["version"], "idempotency_key": "rows-issue-open"})),
    )
    .await;
    let journal = issued["journal_id"].as_str().unwrap().to_owned();
    let posted_lines = journal_lines(&migrator, &journal).await;
    let after_issue = ledger_fingerprint(&migrator, company).await;
    assert_ne!(after_issue, before_issue);
    second["version"] = winner["version"].clone();
    let (status, _, body) = call(
        &app,
        "PUT",
        &format!("{base}/invoices/{}", id(&draft_events)),
        Some(&accountant),
        Some(second),
    )
    .await;
    assert_eq!(status, StatusCode::CONFLICT, "{body}");
    assert!(
        body.contains("credit_note_required") && body.contains("after you opened it"),
        "{body}"
    );
    assert_eq!(journal_lines(&migrator, &journal).await, posted_lines);
    assert_eq!(ledger_fingerprint(&migrator, company).await, after_issue);
    let kept = ok(
        &app,
        "GET",
        &format!("{base}/invoices/{}", id(&draft_events)),
        &admin,
        None,
    )
    .await;
    assert_eq!(kept["state"], "issued");
    assert_eq!(kept["total"], "100.000");
}

async fn compare(app: &axum::Router, token: &str, company: Uuid, query: &str) {
    let mut cursor: Option<String> = None;
    let mut seen = 0;
    loop {
        let page_query = match &cursor {
            Some(next) => format!("{query}&cursor={}", urlencode(next)),
            None => query.to_owned(),
        };
        let old = ok(
            app,
            "GET",
            &format!("/companies/{company}/invoices?{page_query}"),
            token,
            None,
        )
        .await;
        let new = rows(app, token, company, &page_query).await;
        for key in [
            "total_count",
            "total_amount",
            "total_outstanding",
            "next_cursor",
        ] {
            assert_eq!(
                old[key], new[key],
                "{key} for {page_query}\nold {old}\nnew {new}"
            );
        }
        let old_rows = old["invoices"].as_array().unwrap();
        let new_rows = new["invoices"].as_array().unwrap();
        assert_eq!(old_rows.len(), new_rows.len(), "{page_query}");
        for (before, after) in old_rows.iter().zip(new_rows) {
            for key in [
                "id",
                "invoice_date",
                "due_date",
                "document_number",
                "state",
                "settlement",
                "overdue",
                "customer_name",
                "total",
                "outstanding",
                "allocated_receipts",
                "delivery_note_count",
            ] {
                assert_eq!(before[key], after[key], "{key} for {page_query}");
            }
        }
        seen += new_rows.len();
        match new["next_cursor"].as_str() {
            Some(next) if !new_rows.is_empty() => cursor = Some(next.to_owned()),
            _ => break,
        }
    }
    let total = rows(app, token, company, query).await["total_count"]
        .as_i64()
        .unwrap();
    assert_eq!(seen as i64, total, "paging {query} missed rows");
}

async fn rows(app: &axum::Router, token: &str, company: Uuid, query: &str) -> Value {
    ok(
        app,
        "GET",
        &format!("/companies/{company}/invoice-rows?{query}"),
        token,
        None,
    )
    .await
}

fn row_ids(page: &Value) -> Vec<String> {
    page["invoices"]
        .as_array()
        .unwrap()
        .iter()
        .map(|row| row["id"].as_str().unwrap().to_owned())
        .collect()
}

fn id(value: &Value) -> String {
    value["id"].as_str().unwrap().to_owned()
}

fn urlencode(text: &str) -> String {
    text.bytes()
        .map(|byte| match byte {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'.' | b'_' => {
                (byte as char).to_string()
            }
            _ => format!("%{byte:02X}"),
        })
        .collect()
}

async fn create(app: &axum::Router, token: &str, company: Uuid, body: Value) -> Value {
    ok(
        app,
        "POST",
        &format!("/companies/{company}/invoices"),
        token,
        Some(body),
    )
    .await
}

async fn issue(app: &axum::Router, token: &str, company: Uuid, body: Value, key: &str) -> Value {
    let draft = create(app, token, company, body).await;
    ok(
        app,
        "POST",
        &format!("/companies/{company}/invoices/{}/issue", id(&draft)),
        token,
        Some(json!({"version": draft["version"], "idempotency_key": key})),
    )
    .await
}

#[allow(clippy::too_many_arguments)]
async fn receipt(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    vertical: Uuid,
    customer: &str,
    cash: &str,
    amount: &str,
    key: &str,
    invoice: &Value,
) -> Value {
    ok(
        app,
        "POST",
        &format!("/companies/{company}/receipts"),
        token,
        Some(json!({
            "idempotency_key": key,
            "organization_id": customer,
            "receipt_date": "2026-03-06",
            "cash_account_id": cash,
            "amount": amount,
            "reference": key,
            "description": key,
            "vertical_id": vertical,
            "allocations": [{"invoice_id": invoice["id"], "amount": amount}]
        })),
    )
    .await
}

async fn party(app: &axum::Router, token: &str, company: Uuid, name: &str) -> String {
    id(&ok(
        app,
        "POST",
        &format!("/companies/{company}/organizations"),
        token,
        Some(json!({
            "name": name, "is_customer": true, "is_supplier": false,
            "billing_address": "Manama", "tax_identifier": "200000001",
            "phone": "", "email": "", "duplicate_confirmed": true
        })),
    )
    .await)
}

#[allow(clippy::too_many_arguments)]
async fn account(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    code: &str,
    name: &str,
    account_type: &str,
    category: &str,
) -> String {
    id(&ok(
        app,
        "POST",
        &format!("/companies/{company}/accounts"),
        token,
        Some(json!({
            "code": code, "name": name, "account_type": account_type,
            "reporting_category": category
        })),
    )
    .await)
}

async fn vertical(pool: &PgPool, company: Uuid, code: &str, name: &str) -> Uuid {
    let existing: Option<Uuid> = sqlx::query_scalar(
        "SELECT id FROM business_verticals WHERE company_id = $1 AND lower(code) = lower($2)",
    )
    .bind(company)
    .bind(code)
    .fetch_optional(pool)
    .await
    .unwrap();
    if let Some(id) = existing {
        return id;
    }
    let id: Uuid = sqlx::query_scalar(
        "INSERT INTO business_verticals (company_id, code, name) VALUES ($1, $2, $3) RETURNING id",
    )
    .bind(company)
    .bind(code)
    .bind(name)
    .fetch_one(pool)
    .await
    .unwrap();
    sqlx::query(
        "SELECT initialize_reference_series($1, NULL, $2, false, 'JNL', 1, 'Test journal series')",
    )
    .bind(company)
    .bind(id)
    .execute(pool)
    .await
    .unwrap();
    id
}

/// Every financial row and audit event for the company, so a read that
/// writes anything changes it.
async fn ledger_fingerprint(pool: &PgPool, company: Uuid) -> Vec<i64> {
    let mut counts = Vec::new();
    for statement in [
        "SELECT COUNT(*)::bigint FROM journals WHERE company_id = $1",
        "SELECT COUNT(*)::bigint FROM journal_lines l JOIN journals j ON j.id = l.journal_id WHERE j.company_id = $1",
        "SELECT COALESCE(SUM(version), 0)::bigint FROM sales_invoices WHERE company_id = $1",
        "SELECT COUNT(*)::bigint FROM sales_invoices WHERE company_id = $1",
        "SELECT COUNT(*)::bigint FROM receipt_allocations WHERE company_id = $1",
        "SELECT COUNT(*)::bigint FROM customer_credit_allocations WHERE company_id = $1",
        "SELECT COUNT(*)::bigint FROM customer_receipts WHERE company_id = $1",
        "SELECT COUNT(*)::bigint FROM security_audit_events WHERE company_id = $1",
    ] {
        counts.push(
            sqlx::query_scalar(statement)
                .bind(company)
                .fetch_one(pool)
                .await
                .unwrap(),
        );
    }
    counts
}

async fn journal_lines(pool: &PgPool, journal: &str) -> Vec<(String, String, String)> {
    sqlx::query_as(
        "SELECT account_id::text, debit::text, credit::text FROM journal_lines
         WHERE journal_id = $1::uuid ORDER BY account_id, debit, credit",
    )
    .bind(journal)
    .fetch_all(pool)
    .await
    .unwrap()
}

async fn ok(
    app: &axum::Router,
    method: &str,
    uri: &str,
    token: &str,
    body: Option<Value>,
) -> Value {
    let (status, _, text) = call(app, method, uri, Some(token), body).await;
    assert_eq!(status, StatusCode::OK, "{method} {uri} {text}");
    serde_json::from_str(&text).unwrap()
}

async fn call(
    app: &axum::Router,
    method: &str,
    uri: &str,
    token: Option<&str>,
    body: Option<Value>,
) -> (StatusCode, HeaderMap, String) {
    let mut builder = Request::builder().method(method).uri(uri);
    if let Some(token) = token {
        builder = builder.header("authorization", format!("Bearer {token}"));
    }
    let response = app
        .clone()
        .oneshot(
            builder
                .header("content-type", "application/json")
                .body(Body::from(
                    body.map(|value| value.to_string()).unwrap_or_default(),
                ))
                .unwrap(),
        )
        .await
        .unwrap();
    let status = response.status();
    let headers = response.headers().clone();
    let bytes = response.into_body().collect().await.unwrap().to_bytes();
    (
        status,
        headers,
        String::from_utf8_lossy(&bytes).into_owned(),
    )
}

async fn token(app: &axum::Router, username: &str) -> String {
    let (status, _, body) = call(
        app,
        "POST",
        "/login",
        None,
        Some(json!({"username": username, "password": PASSWORD})),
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
    for statement in [
        "DELETE FROM customer_refund_applications WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Rows %')",
        "DELETE FROM customer_refunds WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Rows %')",
        "DELETE FROM customer_credit_allocations WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Rows %')",
        "DELETE FROM customer_corrections WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Rows %')",
        "DELETE FROM receipt_allocations WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Rows %')",
        "DELETE FROM customer_receipts WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Rows %')",
        "DELETE FROM sales_invoices WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Rows %')",
        "DELETE FROM journals WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Rows %')",
        "DELETE FROM companies WHERE name LIKE 'Test Rows %'",
        "DELETE FROM users WHERE username LIKE 'rows.user.%'",
    ] {
        sqlx::query(statement).execute(pool).await.unwrap();
    }
}
