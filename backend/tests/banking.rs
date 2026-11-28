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
    Config, PgProbe, VerticalGrant, api_router, create_company, create_user, create_vertical,
    grant_membership, lazy_pool,
};

const PASSWORD: &str = "Test-Banking-Admin-1";
static GATE: Semaphore = Semaphore::const_new(1);

#[tokio::test]
#[ignore]
async fn banking_registers_transfers_statements_and_reconciliation() {
    let _permit = GATE.acquire().await.unwrap();
    let runtime = test_config();
    let migrator = migrator_pool();
    reset(&migrator).await;
    create_user(&migrator, "bank.user.admin", PASSWORD, false)
        .await
        .unwrap();
    create_user(&migrator, "bank.user.viewer", PASSWORD, false)
        .await
        .unwrap();
    create_user(&migrator, "bank.user.vertical", PASSWORD, false)
        .await
        .unwrap();
    create_user(&migrator, "bank.user.other", PASSWORD, false)
        .await
        .unwrap();
    create_company(&migrator, "Test Banking Primary")
        .await
        .unwrap();
    create_company(&migrator, "Test Banking Other")
        .await
        .unwrap();
    create_vertical(&migrator, "Test Banking Primary", "EVN", "Events")
        .await
        .unwrap();
    let vertical: Uuid = sqlx::query_scalar(
        "SELECT id FROM business_verticals WHERE code = 'EVN'
         AND company_id = (SELECT id FROM companies WHERE name = 'Test Banking Primary')",
    )
    .fetch_one(&migrator)
    .await
    .unwrap();
    grant_membership(
        &migrator,
        "bank.user.admin",
        "Test Banking Primary",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    grant_membership(
        &migrator,
        "bank.user.viewer",
        "Test Banking Primary",
        "viewer",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    grant_membership(
        &migrator,
        "bank.user.vertical",
        "Test Banking Primary",
        "accountant",
        &VerticalGrant::Selected(vec!["EVN".to_owned()]),
    )
    .await
    .unwrap();
    grant_membership(
        &migrator,
        "bank.user.other",
        "Test Banking Other",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();

    let app = app(runtime);
    let admin = token(&app, "bank.user.admin").await;
    let viewer = token(&app, "bank.user.viewer").await;
    let limited = token(&app, "bank.user.vertical").await;
    let other = token(&app, "bank.user.other").await;
    let company = company_id(&migrator, "Test Banking Primary").await;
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
    for (code, group) in [
        ("JNL", true),
        ("TRF", true),
        ("RCT", false),
        ("PAY", false),
        ("JNL", false),
    ] {
        sqlx::query(
            "SELECT initialize_reference_series($1, NULL, $2, $3, $4, 1, 'Banking test series')",
        )
        .bind(company)
        .bind(if group { None } else { Some(vertical) })
        .bind(group)
        .bind(code)
        .execute(&migrator)
        .await
        .unwrap();
    }

    let cash = account(&app, &admin, company, "1000", "Cash", "asset", "asset").await;
    let bank_a = account(
        &app,
        &admin,
        company,
        "1100",
        "Operating bank",
        "asset",
        "asset",
    )
    .await;
    let bank_b = account(
        &app,
        &admin,
        company,
        "1110",
        "Second bank",
        "asset",
        "asset",
    )
    .await;
    let bank_c = account(
        &app,
        &admin,
        company,
        "1120",
        "Transfer bank",
        "asset",
        "asset",
    )
    .await;
    let bank_d = account(
        &app,
        &admin,
        company,
        "1130",
        "Baseline bank",
        "asset",
        "asset",
    )
    .await;
    let clearing = account(
        &app,
        &admin,
        company,
        "1150",
        "Transfers clearing",
        "asset",
        "asset",
    )
    .await;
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
    let payable = account(
        &app,
        &admin,
        company,
        "2000",
        "Payables",
        "liability",
        "liability",
    )
    .await;
    let charges = account(
        &app,
        &admin,
        company,
        "6100",
        "Bank charges",
        "expense",
        "operating_expense",
    )
    .await;
    let interest = account(
        &app,
        &admin,
        company,
        "7100",
        "Bank interest",
        "income",
        "other_income",
    )
    .await;
    map_control(&app, &admin, company, "default_cash", &cash).await;
    map_control(&app, &admin, company, "accounts_receivable", &receivable).await;
    map_control(&app, &admin, company, "accounts_payable", &payable).await;
    map_control(&app, &admin, company, "transfer_clearing", &clearing).await;
    map_control(&app, &admin, company, "bank_charges", &charges).await;
    map_control(&app, &admin, company, "bank_interest", &interest).await;
    let customer = party(&app, &admin, company, "Banking Customer", false).await;
    let supplier = party(&app, &admin, company, "Banking Supplier", true).await;

    assert_eq!(trial_amount(&app, &admin, company, "1100").await, "0.000");
    let history = ok(
        &app,
        "POST",
        &format!("/companies/{company}/journals"),
        &admin,
        Some(
            &json!({
                "accounting_date": "2026-03-10",
                "description": "Posted before the bank was registered",
                "reference": "receipt-bank-010",
                "lines": [
                    {"account_id": bank_a, "description": "Bank", "debit": "10.000", "credit": "0.000"},
                    {"account_id": interest, "description": "Interest", "debit": "0.000", "credit": "10.000"}
                ]
            })
            .to_string(),
        ),
    )
    .await;
    let history_id = history["id"].as_str().unwrap().to_owned();
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/journals/{history_id}/post"),
        &admin,
        Some(
            &json!({"version": history["version"], "idempotency_key": "receipt-bank-010"})
                .to_string(),
        ),
    )
    .await;
    let posted = trial_amount(&app, &admin, company, "1100").await;
    let mapped = save_bank(&app, &admin, company, &bank_a, "Operating", "11112222").await;
    let bank_a_id = mapped["id"].as_str().unwrap().to_owned();
    assert_eq!(trial_amount(&app, &admin, company, "1100").await, posted);
    let listed = ok(
        &app,
        "GET",
        &format!("/companies/{company}/bank-accounts"),
        &admin,
        None,
    )
    .await;
    assert_eq!(listed["accounts"][0]["book_balance"], "10.000");
    assert_eq!(listed["accounts"][0]["account_number_masked"], "••••2222");
    assert!(listed["accounts"][0].get("account_number").is_none());

    payment(
        &app,
        &admin,
        company,
        vertical,
        &supplier,
        &bank_a,
        "4.000",
        "payment-bank-004",
        "2026-03-11",
    )
    .await;
    assert_eq!(trial_amount(&app, &admin, company, "1100").await, "6.000");
    let book = bank_book(&app, &admin, company, &bank_a_id).await;
    assert_eq!(count_kind(&book, "customer_receipt"), 0);
    assert_eq!(
        book["lines"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|line| line["source_kind"].is_null())
            .count(),
        1,
        "{book}"
    );
    assert_eq!(count_kind(&book, "supplier_payment"), 1);

    let (income, expense) = profit(&migrator, company).await;
    let same_day = transfer(
        &app,
        &admin,
        company,
        "same_day",
        Some(&bank_a_id),
        None,
        &bank_a,
        &bank_c,
        "2.000",
        "2026-03-12",
        "transfer-same-day",
    )
    .await;
    assert_eq!(same_day["state"], "posted");
    assert!(same_day["journal_id"].is_string());
    assert_eq!(profit(&migrator, company).await, (income, expense));
    assert_eq!(trial_amount(&app, &admin, company, "1100").await, "4.000");
    assert_eq!(trial_amount(&app, &admin, company, "1120").await, "2.000");
    let replay = transfer(
        &app,
        &admin,
        company,
        "same_day",
        Some(&bank_a_id),
        None,
        &bank_a,
        &bank_c,
        "2.000",
        "2026-03-12",
        "transfer-same-day",
    )
    .await;
    assert_eq!(replay["id"], same_day["id"]);
    assert_eq!(trial_amount(&app, &admin, company, "1120").await, "2.000");
    let listed_transfers = ok(
        &app,
        "GET",
        &format!("/companies/{company}/bank-transfers"),
        &admin,
        None,
    )
    .await;
    let listed_row = &listed_transfers["transfers"][0];
    assert_eq!(listed_row["amount"], "2.000");
    assert_eq!(listed_row["settlement"], "settled");
    assert!(
        listed_row["source_name"]
            .as_str()
            .unwrap()
            .contains("Operating")
    );
    assert!(
        listed_row["destination_name"]
            .as_str()
            .unwrap()
            .contains("1120")
    );
    let classified = bank_book(&app, &admin, company, &bank_a_id).await;
    let out_label = classified["lines"]
        .as_array()
        .unwrap()
        .iter()
        .find(|line| line["source_kind"] == "bank_transfer" && line["credit"] == "2.000")
        .unwrap();
    assert_eq!(out_label["classification"], "internal_transfer_out");
    assert!(
        out_label["movement_label"]
            .as_str()
            .unwrap()
            .starts_with("Internal transfer out"),
        "{}",
        out_label
    );
    let duplicate = call(
        &app,
        "POST",
        &format!("/companies/{company}/bank-transfers"),
        &admin,
        &json!({
            "idempotency_key": "transfer-confirm-01",
            "mode": "same_day",
            "confirm_new": false,
            "source_bank_account_id": bank_a_id,
            "destination_ledger_account_id": bank_b,
            "source_ledger_account_id": bank_a,
            "amount": "2.000",
            "accounting_date": "2026-03-12",
            "reference": "transfer-same-day"
        })
        .to_string(),
    )
    .await;
    assert_eq!(duplicate.0, StatusCode::CONFLICT, "{}", duplicate.1);
    assert!(
        duplicate.1.contains("transfer_candidate"),
        "{}",
        duplicate.1
    );
    let profit_before_chain = profit(&migrator, company).await;
    let receipts_before = source_count(&migrator, company, "customer_receipt").await;
    let payments_before = source_count(&migrator, company, "supplier_payment").await;
    let chain = transfer(
        &app,
        &admin,
        company,
        "same_day",
        Some(&bank_a_id),
        None,
        &bank_a,
        &bank_b,
        "1.000",
        "2026-03-12",
        "transfer-chain-ab1",
    )
    .await;
    let chain_on = transfer(
        &app,
        &admin,
        company,
        "same_day",
        None,
        None,
        &bank_b,
        &bank_d,
        "1.000",
        "2026-03-12",
        "transfer-chain-bd1",
    )
    .await;
    assert_ne!(chain["id"], chain_on["id"]);
    assert_ne!(chain["business_reference"], chain_on["business_reference"]);
    assert_eq!(chain_on["reference"], "transfer-chain-bd1");
    assert_eq!(trial_amount(&app, &admin, company, "1100").await, "3.000");
    assert_eq!(trial_amount(&app, &admin, company, "1110").await, "0.000");
    assert_eq!(trial_amount(&app, &admin, company, "1130").await, "1.000");
    assert_eq!(profit(&migrator, company).await, profit_before_chain);
    transfer(
        &app,
        &admin,
        company,
        "same_day",
        None,
        Some(&bank_a_id),
        &cash,
        &bank_a,
        "0.500",
        "2026-03-12",
        "transfer-cash-bank",
    )
    .await;
    assert_eq!(trial_amount(&app, &admin, company, "1000").await, "-0.500");
    assert_eq!(trial_amount(&app, &admin, company, "1100").await, "3.500");
    transfer(
        &app,
        &admin,
        company,
        "same_day",
        Some(&bank_a_id),
        None,
        &bank_a,
        &cash,
        "0.250",
        "2026-03-12",
        "transfer-bank-cash",
    )
    .await;
    assert_eq!(trial_amount(&app, &admin, company, "1000").await, "-0.250");
    assert_eq!(trial_amount(&app, &admin, company, "1100").await, "3.250");
    assert_eq!(
        source_count(&migrator, company, "customer_receipt").await,
        receipts_before
    );
    assert_eq!(
        source_count(&migrator, company, "supplier_payment").await,
        payments_before
    );
    let flow = ok(
        &app,
        "GET",
        &format!("/companies/{company}/reports/cash-flow?from=2026-01-01&to=2026-12-31"),
        &admin,
        None,
    )
    .await;
    assert_eq!(flow["reconciled"], true);
    assert!(
        flow["basis"]
            .as_str()
            .unwrap()
            .contains("excluded from operating"),
        "{}",
        flow["basis"]
    );
    let cash_codes: Vec<&str> = flow["lines"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|line| line["code"].as_str())
        .collect();
    for code in ["1000", "1100"] {
        assert!(
            !cash_codes.contains(&code),
            "cash account {code} appeared in the cash-flow categories"
        );
    }
    assert!(
        cash_codes.contains(&"1110"),
        "a transfer into an account outside the cash perimeter was excluded"
    );
    let partial = ok(
        &app,
        "GET",
        &format!("/companies/{company}/reports/cash-flow?from=2026-01-01&to=2026-12-31&vertical={vertical}"),
        &limited,
        None,
    )
    .await;
    assert_eq!(partial["scope"]["complete"], false);
    assert!(
        partial["basis"]
            .as_str()
            .unwrap()
            .contains("not a complete company cash-flow statement"),
        "{}",
        partial["basis"]
    );

    let bank_c_id = save_bank(&app, &admin, company, &bank_c, "Destination", "33334444").await;
    let bank_c_id = bank_c_id["id"].as_str().unwrap();
    let transit = transfer(
        &app,
        &admin,
        company,
        "in_transit",
        Some(&bank_a_id),
        Some(bank_c_id),
        &bank_a,
        &bank_c,
        "5.000",
        "2026-03-13",
        "transfer-transit-1",
    )
    .await;
    assert_eq!(transit["state"], "in_transit");
    assert_eq!(trial_amount(&app, &admin, company, "1150").await, "5.000");
    let cleared = ok(
        &app,
        "POST",
        &format!(
            "/companies/{company}/bank-transfers/{}/clear",
            transit["id"].as_str().unwrap()
        ),
        &admin,
        Some(
            &json!({"idempotency_key": "clear-transit-0001", "clearance_date": "2026-03-16"})
                .to_string(),
        ),
    )
    .await;
    assert_eq!(cleared["state"], "cleared");
    assert_eq!(trial_amount(&app, &admin, company, "1150").await, "0.000");
    assert_eq!(trial_amount(&app, &admin, company, "1120").await, "7.000");

    let source_book = bank_book(&app, &admin, company, &bank_a_id).await;
    let destination_book = bank_book(&app, &admin, company, bank_c_id).await;
    let source_line = find_line(&source_book, "bank_transfer", "5.000");
    let destination_line = find_line(&destination_book, "bank_transfer", "5.000");
    let journals_before_import = posted_count(&migrator, company).await;
    let first_csv = "Date,Description,Reference,Amount\n13/03/2026,Transfer out,TRF-OUT,-5.000\n16/03/2026,Transfer in,TRF-IN,5.000\n10/03/2026,Twin item,,1.000\n10/03/2026,Twin item,,1.000\n";
    let imported = import(
        &app,
        &admin,
        company,
        &bank_a_id,
        "one.csv",
        first_csv,
        "import-key-000001",
    )
    .await;
    assert_eq!(
        posted_count(&migrator, company).await,
        journals_before_import
    );
    assert_eq!(imported["suspected"], 2);
    let replay_import = import(
        &app,
        &admin,
        company,
        &bank_a_id,
        "one.csv",
        first_csv,
        "import-key-000001",
    )
    .await;
    assert_eq!(replay_import["import_id"], imported["import_id"]);
    let duplicate = call(
        &app,
        "POST",
        &format!("/companies/{company}/bank-statements"),
        &admin,
        &import_body(&bank_a_id, "one-again.csv", first_csv, "import-key-000002"),
    )
    .await;
    assert_eq!(duplicate.0, StatusCode::CONFLICT);
    assert!(duplicate.1.contains("duplicate_file"));
    let overlap = import(
        &app, &admin, company, &bank_a_id, "two.csv",
        "Date,Description,Reference,Amount\n17/03/2026,New item,NEW-1,3.000\n13/03/2026,Transfer out,TRF-OUT,-5.000\n",
        "import-key-000003",
    ).await;
    assert_eq!(overlap["accepted"], 1);
    assert_eq!(overlap["rejected"], 1);

    let session = save_session(
        &app,
        &admin,
        company,
        &bank_a_id,
        "2026-03-01",
        "2026-03-31",
        "0.000",
        "0.000",
    )
    .await;
    let session_id = session["id"].as_str().unwrap();
    let out_line = statement_line(&app, &admin, company, &bank_a_id, "TRF-OUT").await;
    let matched = match_lines(
        &app,
        &admin,
        company,
        session_id,
        &out_line,
        source_line,
        "5.000",
    )
    .await;
    assert_eq!(matched.0, StatusCode::OK, "{}", matched.1);
    let dest_session = save_session(
        &app,
        &admin,
        company,
        bank_c_id,
        "2026-03-01",
        "2026-03-31",
        "0.000",
        "0.000",
    )
    .await;
    let destination_csv = import(
        &app,
        &admin,
        company,
        bank_c_id,
        "dest.csv",
        "Date,Description,Reference,Amount\n16/03/2026,Transfer in,TRF-IN,5.000\n",
        "import-key-000004",
    )
    .await;
    assert_eq!(destination_csv["accepted"], 1);
    let in_line = statement_line(&app, &admin, company, bank_c_id, "TRF-IN").await;
    let matched_in = match_lines(
        &app,
        &admin,
        company,
        dest_session["id"].as_str().unwrap(),
        &in_line,
        destination_line,
        "5.000",
    )
    .await;
    assert_eq!(matched_in.0, StatusCode::OK, "{}", matched_in.1);

    receipt(
        &app,
        &admin,
        company,
        vertical,
        &customer,
        &bank_a,
        "4.000",
        "receipt-bank-004",
        "2026-03-18",
    )
    .await;
    receipt(
        &app,
        &admin,
        company,
        vertical,
        &customer,
        &bank_a,
        "6.000",
        "receipt-bank-006",
        "2026-03-18",
    )
    .await;
    let many = import(
        &app, &admin, company, &bank_a_id, "many.csv",
        "Date,Description,Reference,Amount\n18/03/2026,Combined,COMBINED,10.000\n18/03/2026,Part one,PART-A,3.000\n18/03/2026,Part two,PART-B,6.000\n",
        "import-key-000005",
    ).await;
    assert_eq!(many["accepted"], 3);
    let fresh = bank_book(&app, &admin, company, &bank_a_id).await;
    let four = find_line(&fresh, "customer_receipt", "4.000");
    let six = find_line(&fresh, "customer_receipt", "6.000");
    let combined = statement_line(&app, &admin, company, &bank_a_id, "COMBINED").await;
    assert_eq!(
        match_lines(&app, &admin, company, session_id, &combined, four, "4.000")
            .await
            .0,
        StatusCode::OK
    );
    assert_eq!(
        match_lines(&app, &admin, company, session_id, &combined, six, "6.000")
            .await
            .0,
        StatusCode::OK
    );
    receipt(
        &app,
        &admin,
        company,
        vertical,
        &customer,
        &bank_a,
        "9.000",
        "receipt-bank-009",
        "2026-03-19",
    )
    .await;
    let nine_book = bank_book(&app, &admin, company, &bank_a_id).await;
    let nine = find_line(&nine_book, "customer_receipt", "9.000");
    let part_a = statement_line(&app, &admin, company, &bank_a_id, "PART-A").await;
    let part_b = statement_line(&app, &admin, company, &bank_a_id, "PART-B").await;
    assert_eq!(
        match_lines(&app, &admin, company, session_id, &part_a, nine, "3.000")
            .await
            .0,
        StatusCode::OK
    );
    assert_eq!(
        match_lines(&app, &admin, company, session_id, &part_b, nine, "6.000")
            .await
            .0,
        StatusCode::OK
    );
    let too_much = match_lines(&app, &admin, company, session_id, &part_b, nine, "0.001").await;
    assert_eq!(too_much.0, StatusCode::CONFLICT);
    assert!(too_much.1.contains("overmatch"));

    receipt(
        &app,
        &admin,
        company,
        vertical,
        &customer,
        &bank_a,
        "8.000",
        "receipt-bank-008",
        "2026-03-20",
    )
    .await;
    import(
        &app,
        &admin,
        company,
        &bank_a_id,
        "race.csv",
        "Date,Description,Reference,Amount\n20/03/2026,Race,RACE-8,8.000\n",
        "import-key-000006",
    )
    .await;
    let race_page = bank_book(&app, &admin, company, &bank_a_id).await;
    let race_book = find_line(&race_page, "customer_receipt", "8.000");
    let race_line = statement_line(&app, &admin, company, &bank_a_id, "RACE-8").await;
    let left = app.clone();
    let right = app.clone();
    let (first, second) = tokio::join!(
        match_lines(
            &left, &admin, company, session_id, &race_line, race_book, "8.000"
        ),
        match_lines(
            &right, &admin, company, session_id, &race_line, race_book, "8.000"
        ),
    );
    let statuses = [first.0, second.0];
    assert!(statuses.contains(&StatusCode::OK), "{first:?} {second:?}");
    assert!(
        statuses.contains(&StatusCode::CONFLICT),
        "{first:?} {second:?}"
    );

    let profit_before_fee = profit(&migrator, company).await;
    let charge = ok(
        &app, "POST", &format!("/companies/{company}/bank-charges"), &admin,
        Some(&json!({"idempotency_key": "bank-charge-0001", "bank_account_id": bank_a_id, "amount": "1.500", "accounting_date": "2026-03-21", "notes": "Service fee"}).to_string()),
    ).await;
    let charge_again = ok(
        &app, "POST", &format!("/companies/{company}/bank-charges"), &admin,
        Some(&json!({"idempotency_key": "bank-charge-0001", "bank_account_id": bank_a_id, "amount": "1.500", "accounting_date": "2026-03-21", "notes": "Service fee"}).to_string()),
    ).await;
    assert_eq!(charge["id"], charge_again["id"]);
    assert_eq!(source_count(&migrator, company, "bank_charge").await, 1);
    let profit_after_fee = profit(&migrator, company).await;
    assert_eq!(profit_after_fee.0, profit_before_fee.0);
    assert_ne!(profit_after_fee.1, profit_before_fee.1);
    let still = ok(
        &app,
        "GET",
        &format!("/companies/{company}/bank-transfers"),
        &admin,
        None,
    )
    .await;
    assert!(still["transfers"].as_array().unwrap().iter().any(|row| {
        row["business_reference"] == same_day["business_reference"] && row["amount"] == "2.000"
    }));
    ok(
        &app, "POST", &format!("/companies/{company}/bank-interest"), &admin,
        Some(&json!({"idempotency_key": "bank-interest-001", "bank_account_id": bank_a_id, "amount": "0.250", "accounting_date": "2026-03-21", "notes": "Interest"}).to_string()),
    ).await;
    assert_eq!(source_count(&migrator, company, "bank_interest").await, 1);

    let bank_d_id = save_bank(&app, &admin, company, &bank_d, "Baseline", "55556666").await;
    let bank_d_id = bank_d_id["id"].as_str().unwrap();
    receipt(
        &app,
        &admin,
        company,
        vertical,
        &customer,
        &bank_d,
        "0.001",
        "receipt-bank-milli",
        "2026-01-15",
    )
    .await;
    let tiny = save_session(
        &app,
        &admin,
        company,
        bank_d_id,
        "2026-02-01",
        "2026-02-28",
        "0.000",
        "0.000",
    )
    .await;
    let blocked = call(
        &app,
        "POST",
        &format!(
            "/companies/{company}/bank-reconciliations/{}/finalize",
            tiny["id"].as_str().unwrap()
        ),
        &admin,
        r#"{"idempotency_key":"finalize-milli-001"}"#,
    )
    .await;
    assert_eq!(blocked.0, StatusCode::UNPROCESSABLE_ENTITY);
    assert!(
        blocked.1.contains("reconciliation_difference"),
        "{}",
        blocked.1
    );

    let bank_b_id = save_bank(&app, &admin, company, &bank_b, "Carry", "77778888").await;
    let bank_b_id = bank_b_id["id"].as_str().unwrap();
    payment(
        &app,
        &admin,
        company,
        vertical,
        &supplier,
        &bank_b,
        "10.000",
        "payment-carry-010",
        "2026-01-20",
    )
    .await;
    let january = save_session(
        &app,
        &admin,
        company,
        bank_b_id,
        "2026-01-01",
        "2026-01-31",
        "0.000",
        "0.000",
    )
    .await;
    assert_eq!(january["difference"], "0.000");
    assert_eq!(january["outstanding_payments"], "10.000");
    let january_final = ok(
        &app,
        "POST",
        &format!(
            "/companies/{company}/bank-reconciliations/{}/finalize",
            january["id"].as_str().unwrap()
        ),
        &admin,
        Some(&json!({"idempotency_key": "finalize-january-1"}).to_string()),
    )
    .await;
    assert_eq!(january_final["status"], "finalized");
    let february = save_session(
        &app,
        &admin,
        company,
        bank_b_id,
        "2026-02-01",
        "2026-02-28",
        "0.000",
        "0.000",
    )
    .await;
    assert_eq!(february["outstanding_payments"], "10.000");
    assert_eq!(february["difference"], "0.000");
    let february_final = ok(
        &app,
        "POST",
        &format!(
            "/companies/{company}/bank-reconciliations/{}/finalize",
            february["id"].as_str().unwrap()
        ),
        &admin,
        Some(&json!({"idempotency_key": "finalize-february1"}).to_string()),
    )
    .await;
    let reopened = ok(
        &app, "POST",
        &format!("/companies/{company}/bank-reconciliations/{}/reopen", february_final["id"].as_str().unwrap()),
        &admin,
        Some(&json!({"idempotency_key": "reopen-february01", "reason": "A matched document was reversed."}).to_string()),
    ).await;
    assert_eq!(reopened["status"], "reopened");
    let history: i64 = sqlx::query_scalar(
        "SELECT COUNT(*)::bigint FROM bank_reconciliation_history WHERE reconciliation_id = $1",
    )
    .bind(
        february_final["id"]
            .as_str()
            .unwrap()
            .parse::<Uuid>()
            .unwrap(),
    )
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert!(history >= 2, "finalized snapshot was not preserved");

    let denied = call(
        &app,
        "GET",
        &format!("/companies/{company}/bank-accounts/{bank_a_id}/statement-lines"),
        &limited,
        "",
    )
    .await;
    assert_eq!(denied.0, StatusCode::FORBIDDEN);
    let filtered = ok(
        &app,
        "GET",
        &format!(
            "/companies/{company}/bank-accounts/{bank_a_id}/book?from=2026-01-01&to=2026-12-31"
        ),
        &limited,
        None,
    )
    .await;
    assert_eq!(filtered["scope"]["complete"], false);
    let outsider = call(
        &app,
        "GET",
        &format!("/companies/{company}/bank-accounts"),
        &other,
        "",
    )
    .await;
    assert_eq!(outsider.0, StatusCode::NOT_FOUND);
    let viewer_post = call(
        &app,
        "POST",
        &format!("/companies/{company}/bank-transfers"),
        &viewer,
        &transfer_body(
            "viewer-cannot-1",
            "same_day",
            Some(&bank_a_id),
            Some(bank_c_id),
            &bank_a,
            &bank_c,
            "1.000",
            "2026-03-22",
        ),
    )
    .await;
    assert_eq!(viewer_post.0, StatusCode::FORBIDDEN);

    let periods = ok(
        &app,
        "GET",
        &format!("/companies/{company}/fiscal-periods"),
        &admin,
        None,
    )
    .await;
    let period_id = periods["periods"][0]["id"].as_str().unwrap();
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/fiscal-periods/{period_id}/close"),
        &admin,
        None,
    )
    .await;
    let closed = call(
        &app,
        "POST",
        &format!("/companies/{company}/bank-transfers"),
        &admin,
        &transfer_body(
            "closed-period-01",
            "same_day",
            Some(&bank_a_id),
            Some(bank_c_id),
            &bank_a,
            &bank_c,
            "1.000",
            "2026-03-25",
        ),
    )
    .await;
    assert_eq!(closed.0, StatusCode::UNPROCESSABLE_ENTITY);
    assert!(closed.1.contains("period_not_open"), "{}", closed.1);

    let exported = call(
        &app, "GET",
        &format!("/companies/{company}/banking/reports/transfers?format=csv&from=2026-01-01&to=2026-12-31"),
        &admin, "",
    ).await;
    assert_eq!(exported.0, StatusCode::OK);
    assert!(
        exported.1.contains("2.000") || exported.1.contains("posted"),
        "{}",
        exported.1
    );

    let cheque_journals = posted_count(&migrator, company).await;
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/cheques"),
        &admin,
        Some(
            &json!({
                "idempotency_key": "cheque-register-1",
                "direction": "incoming",
                "cheque_number": "1001",
                "bank_account_id": bank_a_id,
                "amount": "10.000",
                "issue_date": "2026-03-01",
                "notes": "Metadata only"
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(posted_count(&migrator, company).await, cheque_journals);
}

fn import_body(bank: &str, name: &str, csv: &str, key: &str) -> String {
    json!({
        "idempotency_key": key,
        "bank_account_id": bank,
        "file_name": name,
        "csv": csv,
        "date_format": "DMY",
        "amount_mode": "signed",
        "debit_meaning": "money_out",
        "columns": {
            "booking_date": "Date",
            "description": "Description",
            "bank_reference": "Reference",
            "amount": "Amount"
        }
    })
    .to_string()
}

async fn import(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    bank: &str,
    name: &str,
    csv: &str,
    key: &str,
) -> Value {
    ok(
        app,
        "POST",
        &format!("/companies/{company}/bank-statements"),
        token,
        Some(&import_body(bank, name, csv, key)),
    )
    .await
}

#[allow(clippy::too_many_arguments)]
fn transfer_body(
    key: &str,
    mode: &str,
    source_bank: Option<&str>,
    destination_bank: Option<&str>,
    source: &str,
    destination: &str,
    amount: &str,
    date: &str,
) -> String {
    json!({
        "idempotency_key": key,
        "mode": mode,
        "source_bank_account_id": source_bank,
        "destination_bank_account_id": destination_bank,
        "source_ledger_account_id": source,
        "destination_ledger_account_id": destination,
        "amount": amount,
        "accounting_date": date,
        "reference": key,
        "notes": "test"
    })
    .to_string()
}

#[allow(clippy::too_many_arguments)]
async fn transfer(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    mode: &str,
    source_bank: Option<&str>,
    destination_bank: Option<&str>,
    source: &str,
    destination: &str,
    amount: &str,
    date: &str,
    key: &str,
) -> Value {
    ok(
        app,
        "POST",
        &format!("/companies/{company}/bank-transfers"),
        token,
        Some(&transfer_body(
            key,
            mode,
            source_bank,
            destination_bank,
            source,
            destination,
            amount,
            date,
        )),
    )
    .await
}

async fn save_bank(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    ledger: &str,
    name: &str,
    number: &str,
) -> Value {
    ok(
        app,
        "POST",
        &format!("/companies/{company}/bank-accounts"),
        token,
        Some(
            &json!({
                "display_name": name,
                "bank_name": "Test Bank",
                "account_holder": "Test Banking Primary",
                "account_number": number,
                "ledger_account_id": ledger
            })
            .to_string(),
        ),
    )
    .await
}

#[allow(clippy::too_many_arguments)]
async fn save_session(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    bank: &str,
    start: &str,
    end: &str,
    opening: &str,
    closing: &str,
) -> Value {
    ok(
        app,
        "POST",
        &format!("/companies/{company}/bank-reconciliations"),
        token,
        Some(
            &json!({
                "bank_account_id": bank,
                "period_start": start,
                "period_end": end,
                "opening_balance": opening,
                "closing_balance": closing
            })
            .to_string(),
        ),
    )
    .await
}

async fn match_lines(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    session: &str,
    statement: &str,
    journal_line: &str,
    amount: &str,
) -> (StatusCode, String) {
    call(app, "POST", &format!("/companies/{company}/bank-reconciliations/{session}/matches"), token, &json!({
        "links": [{"statement_line_id": statement, "journal_line_id": journal_line, "amount": amount}]
    }).to_string()).await
}

async fn bank_book(app: &axum::Router, token: &str, company: Uuid, bank: &str) -> Value {
    ok(
        app,
        "GET",
        &format!("/companies/{company}/bank-accounts/{bank}/book?from=2026-01-01&to=2026-12-31"),
        token,
        None,
    )
    .await
}

fn find_line<'a>(book: &'a Value, kind: &str, amount: &str) -> &'a str {
    book["lines"]
        .as_array()
        .unwrap()
        .iter()
        .find(|line| {
            line["source_kind"] == kind && (line["debit"] == amount || line["credit"] == amount)
        })
        .unwrap()["journal_line_id"]
        .as_str()
        .unwrap()
}

fn count_kind(book: &Value, kind: &str) -> usize {
    book["lines"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|line| line["source_kind"] == kind)
        .count()
}

async fn statement_line(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    bank: &str,
    reference: &str,
) -> String {
    let page = ok(
        app,
        "GET",
        &format!("/companies/{company}/bank-accounts/{bank}/statement-lines"),
        token,
        None,
    )
    .await;
    page["lines"]
        .as_array()
        .unwrap()
        .iter()
        .find(|line| line["bank_reference"] == reference)
        .unwrap_or_else(|| panic!("{reference} missing from {page}"))["id"]
        .as_str()
        .unwrap()
        .to_owned()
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
    date: &str,
) {
    ok(
        app,
        "POST",
        &format!("/companies/{company}/receipts"),
        token,
        Some(
            &json!({
                "idempotency_key": key,
                "organization_id": customer,
                "receipt_date": date,
                "cash_account_id": cash,
                "amount": amount,
                "reference": key,
                "description": key,
                "vertical_id": vertical,
                "allocations": []
            })
            .to_string(),
        ),
    )
    .await;
}

#[allow(clippy::too_many_arguments)]
async fn payment(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    vertical: Uuid,
    supplier: &str,
    cash: &str,
    amount: &str,
    key: &str,
    date: &str,
) {
    ok(
        app,
        "POST",
        &format!("/companies/{company}/supplier-payments"),
        token,
        Some(
            &json!({
                "idempotency_key": key,
                "organization_id": supplier,
                "payment_date": date,
                "cash_account_id": cash,
                "amount": amount,
                "reference": key,
                "description": key,
                "liability_role": "accounts_payable",
                "vertical_id": vertical,
                "allocations": []
            })
            .to_string(),
        ),
    )
    .await;
}

async fn trial_amount(app: &axum::Router, token: &str, company: Uuid, code: &str) -> String {
    let report = ok(
        app,
        "GET",
        &format!("/companies/{company}/reports/trial-balance?to=2026-12-31"),
        token,
        None,
    )
    .await;
    let zero = json!({"debit": "0.000", "credit": "0.000"});
    let account = report["accounts"]
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["code"] == code)
        .unwrap_or(&zero);
    let net = fils(account["debit"].as_str().unwrap()) - fils(account["credit"].as_str().unwrap());
    format_fils(net)
}

fn fils(value: &str) -> i64 {
    let negative = value.trim().starts_with('-');
    let digits: String = value
        .chars()
        .filter(|character| character.is_ascii_digit())
        .collect();
    let parsed = digits.parse::<i64>().unwrap_or(0);
    if negative { -parsed } else { parsed }
}

fn format_fils(value: i64) -> String {
    let sign = if value < 0 { "-" } else { "" };
    let absolute = value.abs();
    format!("{sign}{}.{:03}", absolute / 1000, absolute % 1000)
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
    ok(app, "POST", &format!("/companies/{company}/accounts"), token, Some(&json!({
        "code": code, "name": name, "account_type": account_type, "reporting_category": category
    }).to_string())).await["id"].as_str().unwrap().to_owned()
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

async fn party(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    name: &str,
    supplier: bool,
) -> String {
    ok(
        app,
        "POST",
        &format!("/companies/{company}/organizations"),
        token,
        Some(
            &json!({
                "name": name, "is_customer": !supplier, "is_supplier": supplier,
                "billing_address": "Manama", "tax_identifier": "", "phone": "", "email": ""
            })
            .to_string(),
        ),
    )
    .await["id"]
        .as_str()
        .unwrap()
        .to_owned()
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

async fn source_count(pool: &PgPool, company: Uuid, kind: &str) -> i64 {
    sqlx::query_scalar("SELECT COUNT(*)::bigint FROM journals WHERE company_id = $1 AND state = 'posted' AND source_kind = $2")
        .bind(company).bind(kind).fetch_one(pool).await.unwrap()
}

async fn profit(pool: &PgPool, company: Uuid) -> (String, String) {
    sqlx::query_as(
        "SELECT COALESCE(SUM(CASE WHEN a.account_type = 'income' THEN l.credit - l.debit ELSE 0 END), 0)::text,
                COALESCE(SUM(CASE WHEN a.account_type = 'expense' THEN l.debit - l.credit ELSE 0 END), 0)::text
         FROM journal_lines l
         JOIN journals j ON j.id = l.journal_id
         JOIN accounting_accounts a ON a.id = l.account_id
         WHERE j.company_id = $1 AND j.state = 'posted'",
    )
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
    for sql in [
        "DELETE FROM bank_matches WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Banking %')",
        "DELETE FROM bank_reconciliation_history WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Banking %')",
        "DELETE FROM bank_reconciliations WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Banking %')",
        "DELETE FROM bank_statement_lines WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Banking %')",
        "DELETE FROM bank_statement_imports WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Banking %')",
        "DELETE FROM bank_adjustments WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Banking %')",
        "DELETE FROM bank_transfers WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Banking %')",
        "DELETE FROM cheque_status_events WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Banking %')",
        "DELETE FROM cheques WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Banking %')",
        "DELETE FROM banking_idempotency_keys WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Banking %')",
        "DELETE FROM bank_accounts WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Banking %')",
        "DELETE FROM customer_receipts WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Banking %')",
        "DELETE FROM supplier_payments WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Banking %')",
        "DELETE FROM journals WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Banking %')",
    ] {
        sqlx::query(sql).execute(pool).await.ok();
    }
    sqlx::query("DELETE FROM companies WHERE name LIKE 'Test Banking %'")
        .execute(pool)
        .await
        .ok();
    sqlx::query("DELETE FROM users WHERE username LIKE 'bank.user.%'")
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

async fn token(app: &axum::Router, username: &str) -> String {
    let (status, body) = call(
        app,
        "POST",
        "/login",
        "",
        &json!({"username": username, "password": PASSWORD}).to_string(),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    serde_json::from_str::<Value>(&body).unwrap()["token"]
        .as_str()
        .unwrap()
        .to_owned()
}

async fn ok(app: &axum::Router, method: &str, uri: &str, token: &str, body: Option<&str>) -> Value {
    let (status, body) = call(app, method, uri, token, body.unwrap_or("")).await;
    assert_eq!(status, StatusCode::OK, "{uri} {body}");
    if body.is_empty() {
        return json!({});
    }
    serde_json::from_str(&body).unwrap()
}

async fn call(
    app: &axum::Router,
    method: &str,
    uri: &str,
    token: &str,
    body: &str,
) -> (StatusCode, String) {
    let mut builder = Request::builder().method(method).uri(uri);
    if !token.is_empty() {
        builder = builder.header("authorization", format!("Bearer {token}"));
    }
    let response = app
        .clone()
        .oneshot(
            builder
                .header("content-type", "application/json")
                .body(Body::from(body.to_owned()))
                .unwrap(),
        )
        .await
        .unwrap();
    let status = response.status();
    let bytes = response.into_body().collect().await.unwrap().to_bytes();
    (status, String::from_utf8_lossy(&bytes).into_owned())
}
