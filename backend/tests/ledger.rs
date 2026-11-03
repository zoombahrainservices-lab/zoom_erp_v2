use std::sync::Arc;

use axum::body::Body;
use axum::http::{Request, StatusCode};
use http_body_util::BodyExt;
use serde_json::{Value, json};
use sqlx::PgPool;
use tokio::sync::{Mutex, Semaphore};
use tower::ServiceExt;
use uuid::Uuid;
use zoom_accounting_backend::{
    ApiState, Config, PgProbe, VerticalGrant, api_router, create_company, create_user,
    grant_membership, lazy_pool,
};

static GATE: Mutex<()> = Mutex::const_new(());

const ADMIN_PASSWORD: &str = "Test-Ledger-Admin-1";
const ACCOUNTANT_PASSWORD: &str = "Test-Ledger-Acct-1";
const VIEWER_PASSWORD: &str = "Test-Ledger-View-1";

#[tokio::test]
#[ignore]
async fn manual_ledger_posting_reversal_and_safeguards() {
    let _guard = GATE.lock().await;
    let runtime_config = test_config();
    let migrator = migrator_pool();
    reset(&migrator).await;
    create_user(&migrator, "ledger.user.admin", ADMIN_PASSWORD, false)
        .await
        .unwrap();
    create_user(
        &migrator,
        "ledger.user.accountant",
        ACCOUNTANT_PASSWORD,
        false,
    )
    .await
    .unwrap();
    create_user(&migrator, "ledger.user.viewer", VIEWER_PASSWORD, false)
        .await
        .unwrap();
    create_company(&migrator, "Test Ledger Company")
        .await
        .unwrap();
    create_company(&migrator, "Test Ledger Other")
        .await
        .unwrap();
    grant_membership(
        &migrator,
        "ledger.user.admin",
        "Test Ledger Company",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    grant_membership(
        &migrator,
        "ledger.user.accountant",
        "Test Ledger Company",
        "accountant",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    grant_membership(
        &migrator,
        "ledger.user.viewer",
        "Test Ledger Company",
        "viewer",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    let company = company_id(&migrator, "Test Ledger Company").await;
    let other = company_id(&migrator, "Test Ledger Other").await;
    let app = app(runtime_config.clone());
    let runtime = lazy_pool(&runtime_config);

    let admin = token(&app, "ledger.user.admin", ADMIN_PASSWORD).await;
    let accountant = token(&app, "ledger.user.accountant", ACCOUNTANT_PASSWORD).await;
    let viewer = token(&app, "ledger.user.viewer", VIEWER_PASSWORD).await;
    let listed = call(
        &app,
        "GET",
        &format!("/companies/{company}/journals?limit=25"),
        Some(&admin),
        None,
    )
    .await;
    assert_eq!(listed.0, StatusCode::OK, "{}", listed.1);
    assert!(listed.1.contains("\"journals\":[]"));

    let denied = call(
        &app,
        "POST",
        &format!("/companies/{company}/accounting-settings"),
        Some(&viewer),
        None,
    )
    .await;
    assert_eq!(denied.0, StatusCode::FORBIDDEN);

    let missing_company = call(
        &app,
        "GET",
        &format!("/companies/{other}/accounts"),
        Some(&admin),
        None,
    )
    .await;
    assert_eq!(missing_company.0, StatusCode::NOT_FOUND);

    let (status, settings_body) = call(
        &app,
        "POST",
        &format!("/companies/{company}/accounting-settings"),
        Some(&admin),
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{settings_body}");
    let overlap_first = call(
        &app,
        "POST",
        &format!("/companies/{company}/fiscal-periods"),
        Some(&admin),
        Some(
            &json!({"name": "Year", "starts_on": "2026-01-01", "ends_on": "2026-12-31"})
                .to_string(),
        ),
    )
    .await;
    assert_eq!(overlap_first.0, StatusCode::OK);
    let period_id = serde_json::from_str::<Value>(&overlap_first.1).unwrap()["id"]
        .as_str()
        .unwrap()
        .to_owned();
    let overlap = call(
        &app,
        "POST",
        &format!("/companies/{company}/fiscal-periods"),
        Some(&admin),
        Some(
            &json!({"name": "Overlap", "starts_on": "2026-06-01", "ends_on": "2026-06-30"})
                .to_string(),
        ),
    )
    .await;
    assert_eq!(overlap.0, StatusCode::CONFLICT);
    assert!(overlap.1.contains("period_overlap"));

    let cash = create_account(&app, &admin, company, "1000", "Cash", "asset", "asset").await;
    let capital = create_account(
        &app,
        &admin,
        company,
        "3000",
        "Owner Capital",
        "equity",
        "equity",
    )
    .await;
    let foreign: Uuid = sqlx::query_scalar(
        "INSERT INTO accounting_accounts (company_id, code, name, account_type, reporting_category)
         VALUES ($1, '1000', 'Other Cash', 'asset', 'asset')
         RETURNING id",
    )
    .bind(other)
    .fetch_one(&migrator)
    .await
    .unwrap();
    let foreign = foreign.to_string();

    let bad_amount = draft(
        &app, &admin, company, &cash, &capital, "100.0001", "100.0001",
    )
    .await;
    assert_eq!(bad_amount.0, StatusCode::UNPROCESSABLE_ENTITY);
    assert!(bad_amount.1.contains("amount_scale"));
    let negative = draft(&app, &admin, company, &cash, &capital, "-1.000", "1.000").await;
    assert_eq!(negative.0, StatusCode::UNPROCESSABLE_ENTITY);
    let huge = draft(
        &app,
        &admin,
        company,
        &cash,
        &capital,
        "100000000000000000.000",
        "100000000000000000.000",
    )
    .await;
    assert_eq!(huge.0, StatusCode::UNPROCESSABLE_ENTITY);
    assert!(huge.1.contains("amount_range"));

    let (status, body) = draft(&app, &admin, company, &cash, &capital, "100.000", "90.000").await;
    assert_eq!(status, StatusCode::OK);
    let unbalanced: Value = serde_json::from_str(&body).unwrap();
    assert_eq!(unbalanced["state"], "draft");
    assert!(unbalanced["posted_number"].is_null());
    let unbalanced_id = unbalanced["id"].as_str().unwrap();
    let unbalanced_version = unbalanced["version"].as_i64().unwrap();
    let unbalanced_post = call(
        &app,
        "POST",
        &format!("/companies/{company}/journals/{unbalanced_id}/post"),
        Some(&admin),
        Some(
            &json!({"version": unbalanced_version, "idempotency_key": "unbalanced-post-1"})
                .to_string(),
        ),
    )
    .await;
    assert_eq!(unbalanced_post.0, StatusCode::UNPROCESSABLE_ENTITY);
    assert!(unbalanced_post.1.contains("unbalanced_journal"));
    let (status, zero_body) = draft(&app, &admin, company, &cash, &capital, "0.000", "0.000").await;
    assert_eq!(status, StatusCode::OK);
    let zero: Value = serde_json::from_str(&zero_body).unwrap();
    let zero_post = post(
        &app,
        &admin,
        company,
        zero["id"].as_str().unwrap(),
        zero["version"].as_i64().unwrap(),
        "zero-amount-post1",
    )
    .await;
    assert_eq!(zero_post.0, StatusCode::UNPROCESSABLE_ENTITY);
    assert!(zero_post.1.contains("unbalanced_journal"));

    let (status, body) = draft(
        &app,
        &accountant,
        company,
        &cash,
        &capital,
        "100.000",
        "100.000",
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    let journal: Value = serde_json::from_str(&body).unwrap();
    let journal_id = journal["id"].as_str().unwrap().to_owned();
    let version = journal["version"].as_i64().unwrap();
    assert_eq!(journal["debit_total"], "100.000");
    assert_eq!(journal["credit_total"], "100.000");

    let stale = call(
        &app,
        "PUT",
        &format!("/companies/{company}/journals/{journal_id}"),
        Some(&accountant),
        Some(
            &json!({
                "version": version + 5,
                "accounting_date": "2026-11-02",
                "description": "Opening",
                "reference": "TEST",
                "lines": lines(&cash, &capital, "100.000", "100.000")
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(stale.0, StatusCode::CONFLICT);
    assert!(stale.1.contains("stale_version"));

    let foreign_line = call(
        &app,
        "PUT",
        &format!("/companies/{company}/journals/{journal_id}"),
        Some(&accountant),
        Some(
            &json!({
                "version": version,
                "accounting_date": "2026-11-02",
                "description": "Opening",
                "reference": "TEST",
                "lines": [
                    {"account_id": foreign, "description": "", "debit": "100.000", "credit": "0.000"},
                    {"account_id": capital, "description": "", "debit": "0.000", "credit": "100.000"}
                ]
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(foreign_line.0, StatusCode::UNPROCESSABLE_ENTITY);
    assert!(foreign_line.1.contains("cross_company_account"));

    let posted = post(
        &app,
        &accountant,
        company,
        &journal_id,
        version,
        "post-key-0001",
    )
    .await;
    assert_eq!(posted.0, StatusCode::OK, "{}", posted.1);
    let posted_body: Value = serde_json::from_str(&posted.1).unwrap();
    assert_eq!(posted_body["state"], "posted");
    let number = posted_body["posted_number"].as_i64().unwrap();
    assert!(number > 0);
    let retry = post(
        &app,
        &accountant,
        company,
        &journal_id,
        version,
        "post-key-0001",
    )
    .await;
    assert_eq!(retry.0, StatusCode::OK);
    assert_eq!(
        serde_json::from_str::<Value>(&retry.1).unwrap()["posted_number"].as_i64(),
        Some(number)
    );
    let reused = post(
        &app,
        &accountant,
        company,
        &journal_id,
        version + 1,
        "post-key-0001",
    )
    .await;
    assert_eq!(reused.0, StatusCode::CONFLICT);
    assert!(reused.1.contains("idempotency_conflict"));

    let changed = sqlx::query("UPDATE journals SET description = 'changed' WHERE id = $1")
        .bind(Uuid::parse_str(&journal_id).unwrap())
        .execute(&runtime)
        .await;
    assert!(changed.is_err());
    let deleted = sqlx::query("DELETE FROM journals WHERE id = $1")
        .bind(Uuid::parse_str(&journal_id).unwrap())
        .execute(&runtime)
        .await;
    assert!(deleted.is_err());
    let line_change = sqlx::query("UPDATE journal_lines SET debit = 1 WHERE journal_id = $1")
        .bind(Uuid::parse_str(&journal_id).unwrap())
        .execute(&runtime)
        .await;
    assert!(line_change.is_err());
    let direct_post = sqlx::query(
        "INSERT INTO journals (company_id, description, state, accounting_date, posted_number, posted_at)
         VALUES ($1, 'Direct', 'posted', '2026-11-02', 99, now())",
    )
    .bind(company)
    .execute(&runtime)
    .await;
    assert!(direct_post.is_err());

    let boundary =
        sqlx::query("UPDATE fiscal_periods SET ends_on = '2026-11-01' WHERE company_id = $1")
            .bind(company)
            .execute(&runtime)
            .await;
    assert!(boundary.is_err());

    sqlx::query("UPDATE accounting_accounts SET active = false WHERE id = $1")
        .bind(Uuid::parse_str(&cash).unwrap())
        .execute(&migrator)
        .await
        .unwrap();
    let (status, inactive_body) = draft(
        &app,
        &accountant,
        company,
        &cash,
        &capital,
        "5.000",
        "5.000",
    )
    .await;
    assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY);
    assert!(inactive_body.contains("inactive_account"));
    sqlx::query("UPDATE accounting_accounts SET active = true WHERE id = $1")
        .bind(Uuid::parse_str(&cash).unwrap())
        .execute(&migrator)
        .await
        .unwrap();

    let reversal = call(
        &app,
        "POST",
        &format!("/companies/{company}/journals/{journal_id}/reverse"),
        Some(&accountant),
        Some(
            &json!({
                "idempotency_key": "reverse-key-001",
                "accounting_date": "2026-11-03",
                "reason": "Entered in error"
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(reversal.0, StatusCode::OK, "{}", reversal.1);
    let reversal_body: Value = serde_json::from_str(&reversal.1).unwrap();
    assert_eq!(reversal_body["accounting_date"], "2026-11-03");
    assert_eq!(reversal_body["reversal_of_journal_id"], journal_id);
    assert_eq!(reversal_body["lines"][0]["debit"], "0.000");
    assert_eq!(reversal_body["lines"][0]["credit"], "100.000");
    assert_ne!(reversal_body["posted_number"].as_i64(), Some(number));
    let original = call(
        &app,
        "GET",
        &format!("/companies/{company}/journals/{journal_id}"),
        Some(&viewer),
        None,
    )
    .await;
    let original_body: Value = serde_json::from_str(&original.1).unwrap();
    assert_eq!(original_body["accounting_date"], "2026-11-02");
    assert_eq!(original_body["state"], "posted");
    assert!(original_body["reversed_by_journal_id"].is_string());
    let second = call(
        &app,
        "POST",
        &format!("/companies/{company}/journals/{journal_id}/reverse"),
        Some(&accountant),
        Some(
            &json!({
                "idempotency_key": "reverse-key-002",
                "accounting_date": "2026-11-03",
                "reason": "Again"
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(second.0, StatusCode::CONFLICT);
    assert!(second.1.contains("already_reversed"));

    let close = call(
        &app,
        "POST",
        &format!("/companies/{company}/fiscal-periods/{period_id}/close"),
        Some(&admin),
        None,
    )
    .await;
    assert_eq!(close.0, StatusCode::OK);
    let (status, closed_draft) = draft(
        &app,
        &accountant,
        company,
        &cash,
        &capital,
        "1.000",
        "1.000",
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    let closed_journal: Value = serde_json::from_str(&closed_draft).unwrap();
    let closed_post = post(
        &app,
        &accountant,
        company,
        closed_journal["id"].as_str().unwrap(),
        closed_journal["version"].as_i64().unwrap(),
        "closed-period-post",
    )
    .await;
    assert_eq!(closed_post.0, StatusCode::UNPROCESSABLE_ENTITY);
    assert!(closed_post.1.contains("period_not_open"));

    let posted_count: i64 = sqlx::query_scalar(
        "SELECT COUNT(*)::bigint FROM journals WHERE company_id = $1 AND state = 'posted'",
    )
    .bind(company)
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert_eq!(posted_count, 2);
}

#[tokio::test]
#[ignore]
async fn posting_is_atomic_and_numbers_are_unique_under_concurrency() {
    let _guard = GATE.lock().await;
    let runtime_config = test_config();
    let migrator = migrator_pool();
    reset(&migrator).await;
    create_user(&migrator, "ledger.user.admin", ADMIN_PASSWORD, false)
        .await
        .unwrap();
    create_company(&migrator, "Test Ledger Company")
        .await
        .unwrap();
    grant_membership(
        &migrator,
        "ledger.user.admin",
        "Test Ledger Company",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    let company = company_id(&migrator, "Test Ledger Company").await;
    let app = app(runtime_config.clone());
    let runtime = lazy_pool(&runtime_config);
    let admin = token(&app, "ledger.user.admin", ADMIN_PASSWORD).await;
    call(
        &app,
        "POST",
        &format!("/companies/{company}/accounting-settings"),
        Some(&admin),
        None,
    )
    .await;
    call(
        &app,
        "POST",
        &format!("/companies/{company}/fiscal-periods"),
        Some(&admin),
        Some(
            &json!({"name": "Year", "starts_on": "2026-01-01", "ends_on": "2026-12-31"})
                .to_string(),
        ),
    )
    .await;
    let cash = create_account(&app, &admin, company, "1000", "Cash", "asset", "asset").await;
    let capital = create_account(
        &app,
        &admin,
        company,
        "3000",
        "Owner Capital",
        "equity",
        "equity",
    )
    .await;
    let (status, body) = draft(&app, &admin, company, &cash, &capital, "10.000", "10.000").await;
    assert_eq!(status, StatusCode::OK);
    let journal: Value = serde_json::from_str(&body).unwrap();
    let journal_id = Uuid::parse_str(journal["id"].as_str().unwrap()).unwrap();
    let version = journal["version"].as_i64().unwrap();
    let actor: Uuid =
        sqlx::query_scalar("SELECT id FROM users WHERE username = 'ledger.user.admin'")
            .fetch_one(&migrator)
            .await
            .unwrap();

    let mut tx = runtime.begin().await.unwrap();
    sqlx::query(
        "SELECT journal_id, posted_number, journal_state FROM post_journal($1, $2, $3, $4, $5)",
    )
    .bind(company)
    .bind(journal_id)
    .bind(actor)
    .bind("atomic-key-0001")
    .bind(version)
    .fetch_one(&mut *tx)
    .await
    .unwrap();
    let failed = sqlx::query("SELECT 1/0").execute(&mut *tx).await;
    assert!(failed.is_err());
    tx.rollback().await.unwrap();
    let state: String = sqlx::query_scalar("SELECT state FROM journals WHERE id = $1")
        .bind(journal_id)
        .fetch_one(&runtime)
        .await
        .unwrap();
    assert_eq!(state, "draft");
    let audits: i64 = sqlx::query_scalar(
        "SELECT COUNT(*)::bigint FROM security_audit_events WHERE journal_id = $1 AND event_type = 'journal_posted'",
    )
    .bind(journal_id)
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert_eq!(audits, 0);

    let first = draft(&app, &admin, company, &cash, &capital, "20.000", "20.000").await;
    let second = draft(&app, &admin, company, &cash, &capital, "30.000", "30.000").await;
    let first_body: Value = serde_json::from_str(&first.1).unwrap();
    let second_body: Value = serde_json::from_str(&second.1).unwrap();
    let left = post(
        &app,
        &admin,
        company,
        first_body["id"].as_str().unwrap(),
        first_body["version"].as_i64().unwrap(),
        "concurrent-left-1",
    );
    let right = post(
        &app,
        &admin,
        company,
        second_body["id"].as_str().unwrap(),
        second_body["version"].as_i64().unwrap(),
        "concurrent-right1",
    );
    let same = post(
        &app,
        &admin,
        company,
        first_body["id"].as_str().unwrap(),
        first_body["version"].as_i64().unwrap(),
        "concurrent-same-1",
    );
    let (left, right, same) = tokio::join!(left, right, same);
    assert_eq!(right.0, StatusCode::OK, "{}", right.1);
    let first_results = [left.0, same.0];
    assert!(
        first_results.contains(&StatusCode::OK),
        "one concurrent post should succeed: {left:?} {same:?}"
    );
    assert!(
        first_results.contains(&StatusCode::CONFLICT)
            || first_results == [StatusCode::OK, StatusCode::OK]
    );
    let left_number = if left.0 == StatusCode::OK {
        serde_json::from_str::<Value>(&left.1).unwrap()["posted_number"]
            .as_i64()
            .unwrap()
    } else {
        0
    };
    let right_number = serde_json::from_str::<Value>(&right.1).unwrap()["posted_number"]
        .as_i64()
        .unwrap();
    if left.0 == StatusCode::OK {
        assert_ne!(left_number, right_number);
    }
    let posted_rows: i64 = sqlx::query_scalar(
        "SELECT COUNT(*)::bigint FROM journals WHERE id = $1 AND state = 'posted'",
    )
    .bind(Uuid::parse_str(first_body["id"].as_str().unwrap()).unwrap())
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert_eq!(posted_rows, 1);

    let period_id: Uuid = sqlx::query_scalar("SELECT id FROM fiscal_periods WHERE company_id = $1")
        .bind(company)
        .fetch_one(&migrator)
        .await
        .unwrap();
    let race = draft(&app, &admin, company, &cash, &capital, "1.000", "1.000").await;
    let race_body: Value = serde_json::from_str(&race.1).unwrap();
    let close_path = format!("/companies/{company}/fiscal-periods/{period_id}/close");
    let closing = call(&app, "POST", &close_path, Some(&admin), None);
    let posting = post(
        &app,
        &admin,
        company,
        race_body["id"].as_str().unwrap(),
        race_body["version"].as_i64().unwrap(),
        "close-race-key-1",
    );
    let (closing, posting) = tokio::join!(closing, posting);
    assert_eq!(closing.0, StatusCode::OK, "{}", closing.1);
    let final_state: String = sqlx::query_scalar("SELECT state FROM journals WHERE id = $1")
        .bind(Uuid::parse_str(race_body["id"].as_str().unwrap()).unwrap())
        .fetch_one(&migrator)
        .await
        .unwrap();
    let period_state: String = sqlx::query_scalar("SELECT state FROM fiscal_periods WHERE id = $1")
        .bind(period_id)
        .fetch_one(&migrator)
        .await
        .unwrap();
    assert_eq!(period_state, "closed");
    if final_state == "posted" {
        assert_eq!(posting.0, StatusCode::OK, "{}", posting.1);
    } else {
        assert_eq!(final_state, "draft");
        assert_ne!(posting.0, StatusCode::OK);
    }
}

#[tokio::test]
#[ignore]
async fn large_line_amounts_post_exactly_and_a_one_fil_gap_does_not() {
    let _guard = GATE.lock().await;
    let runtime_config = test_config();
    let migrator = migrator_pool();
    reset(&migrator).await;
    create_user(&migrator, "ledger.user.range", ADMIN_PASSWORD, false)
        .await
        .unwrap();
    create_company(&migrator, "Test Ledger Range")
        .await
        .unwrap();
    grant_membership(
        &migrator,
        "ledger.user.range",
        "Test Ledger Range",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    let company = company_id(&migrator, "Test Ledger Range").await;
    let app = app(runtime_config);
    let admin = token(&app, "ledger.user.range", ADMIN_PASSWORD).await;
    call(
        &app,
        "POST",
        &format!("/companies/{company}/accounting-settings"),
        Some(&admin),
        None,
    )
    .await;
    call(
        &app,
        "POST",
        &format!("/companies/{company}/fiscal-periods"),
        Some(&admin),
        Some(
            &json!({"name": "Year", "starts_on": "2026-01-01", "ends_on": "2026-12-31"})
                .to_string(),
        ),
    )
    .await;
    let cash = create_account(&app, &admin, company, "1000", "Cash", "asset", "asset").await;
    let capital = create_account(
        &app,
        &admin,
        company,
        "3000",
        "Owner Capital",
        "equity",
        "equity",
    )
    .await;

    let maximum = "99999999999999999.999";
    let (status, body) = draft(&app, &admin, company, &cash, &capital, maximum, maximum).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let journal: Value = serde_json::from_str(&body).unwrap();
    let posted = post(
        &app,
        &admin,
        company,
        journal["id"].as_str().unwrap(),
        journal["version"].as_i64().unwrap(),
        "large-balanced-001",
    )
    .await;
    assert_eq!(posted.0, StatusCode::OK, "{}", posted.1);
    assert!(
        posted
            .1
            .contains("\"debit_total\":\"99999999999999999.999\"")
    );
    assert!(
        posted
            .1
            .contains("\"credit_total\":\"99999999999999999.999\"")
    );
    let stored_sum: String =
        sqlx::query_scalar("SELECT SUM(debit)::text FROM journal_lines WHERE journal_id = $1")
            .bind(Uuid::parse_str(journal["id"].as_str().unwrap()).unwrap())
            .fetch_one(&migrator)
            .await
            .unwrap();
    assert_eq!(stored_sum, maximum);

    let wide = call(
        &app,
        "POST",
        &format!("/companies/{company}/journals"),
        Some(&admin),
        Some(
            &json!({
                "accounting_date": "2026-11-02",
                "description": "Wide total",
                "reference": "WIDE",
                "lines": [
                    {"account_id": cash, "description": "A", "debit": "5000000000000000.000", "credit": "0.000"},
                    {"account_id": cash, "description": "B", "debit": "5000000000000000.000", "credit": "0.000"},
                    {"account_id": capital, "description": "C", "debit": "0.000", "credit": "5000000000000000.000"},
                    {"account_id": capital, "description": "D", "debit": "0.000", "credit": "5000000000000000.000"}
                ]
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(wide.0, StatusCode::OK, "{}", wide.1);
    let wide_body: Value = serde_json::from_str(&wide.1).unwrap();
    let wide_posted = post(
        &app,
        &admin,
        company,
        wide_body["id"].as_str().unwrap(),
        wide_body["version"].as_i64().unwrap(),
        "large-total-0001",
    )
    .await;
    assert_eq!(wide_posted.0, StatusCode::OK, "{}", wide_posted.1);
    assert!(
        wide_posted
            .1
            .contains("\"debit_total\":\"10000000000000000.000\"")
    );
    assert!(
        wide_posted
            .1
            .contains("\"credit_total\":\"10000000000000000.000\"")
    );

    let (status, gap_body) = draft(
        &app,
        &admin,
        company,
        &cash,
        &capital,
        maximum,
        "99999999999999999.998",
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{gap_body}");
    let gap: Value = serde_json::from_str(&gap_body).unwrap();
    let rejected = post(
        &app,
        &admin,
        company,
        gap["id"].as_str().unwrap(),
        gap["version"].as_i64().unwrap(),
        "large-gap-000001",
    )
    .await;
    assert_eq!(
        rejected.0,
        StatusCode::UNPROCESSABLE_ENTITY,
        "{}",
        rejected.1
    );
    assert!(rejected.1.contains("unbalanced_journal"));
    let gap_state: String = sqlx::query_scalar("SELECT state FROM journals WHERE id = $1")
        .bind(Uuid::parse_str(gap["id"].as_str().unwrap()).unwrap())
        .fetch_one(&migrator)
        .await
        .unwrap();
    assert_eq!(gap_state, "draft");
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

#[tokio::test]
#[ignore]
async fn posted_reports_ignore_drafts_and_use_each_journal_date() {
    let _guard = GATE.lock().await;
    let runtime_config = test_config();
    let migrator = migrator_pool();
    reset(&migrator).await;
    create_user(&migrator, "ledger.user.admin", ADMIN_PASSWORD, false)
        .await
        .unwrap();
    create_user(&migrator, "ledger.user.viewer", VIEWER_PASSWORD, false)
        .await
        .unwrap();
    create_company(&migrator, "Test Ledger Books")
        .await
        .unwrap();
    create_company(&migrator, "Test Ledger Other")
        .await
        .unwrap();
    grant_membership(
        &migrator,
        "ledger.user.admin",
        "Test Ledger Books",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    grant_membership(
        &migrator,
        "ledger.user.viewer",
        "Test Ledger Books",
        "viewer",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    let company = company_id(&migrator, "Test Ledger Books").await;
    let other = company_id(&migrator, "Test Ledger Other").await;
    let app = app(runtime_config);
    let admin = token(&app, "ledger.user.admin", ADMIN_PASSWORD).await;
    let viewer = token(&app, "ledger.user.viewer", VIEWER_PASSWORD).await;
    let settings = call(
        &app,
        "POST",
        &format!("/companies/{company}/accounting-settings"),
        Some(&admin),
        None,
    )
    .await;
    assert_eq!(settings.0, StatusCode::OK, "{}", settings.1);
    let period = call(
        &app,
        "POST",
        &format!("/companies/{company}/fiscal-periods"),
        Some(&admin),
        Some(
            &json!({"name": "Year", "starts_on": "2026-01-01", "ends_on": "2026-12-31"})
                .to_string(),
        ),
    )
    .await;
    assert_eq!(period.0, StatusCode::OK, "{}", period.1);
    let cash = create_account(&app, &admin, company, "1000", "Cash", "asset", "asset").await;
    let capital = create_account(
        &app,
        &admin,
        company,
        "3000",
        "Owner Capital",
        "equity",
        "equity",
    )
    .await;
    let (status, body) = call(
        &app,
        "POST",
        &format!("/companies/{company}/journals"),
        Some(&admin),
        Some(
            &json!({
                "accounting_date": "2026-01-15",
                "description": "Opening balance",
                "reference": "OB",
                "lines": lines(&cash, &capital, "100.000", "100.000")
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let journal: Value = serde_json::from_str(&body).unwrap();
    let posted = post(
        &app,
        &admin,
        company,
        journal["id"].as_str().unwrap(),
        journal["version"].as_i64().unwrap(),
        "books-post-key",
    )
    .await;
    assert_eq!(posted.0, StatusCode::OK, "{}", posted.1);
    let draft = call(
        &app,
        "POST",
        &format!("/companies/{company}/journals"),
        Some(&admin),
        Some(
            &json!({
                "accounting_date": "2026-01-20",
                "description": "Unposted draft",
                "lines": lines(&cash, &capital, "50.000", "50.000")
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(draft.0, StatusCode::OK, "{}", draft.1);

    let hidden = call(
        &app,
        "GET",
        &format!("/companies/{other}/reports/trial-balance?to=2026-01-31"),
        Some(&admin),
        None,
    )
    .await;
    assert_eq!(hidden.0, StatusCode::NOT_FOUND);

    let before = report(
        &app,
        &viewer,
        &format!("/companies/{company}/reports/trial-balance?to=2026-01-14"),
    )
    .await;
    assert_eq!(before["debit_total"], "0.000");
    assert_eq!(before["credit_total"], "0.000");
    assert!(before["accounts"].as_array().unwrap().is_empty());

    let january = report(
        &app,
        &viewer,
        &format!("/companies/{company}/reports/trial-balance?to=2026-01-31"),
    )
    .await;
    assert_eq!(january["debit_total"], "100.000");
    assert_eq!(january["credit_total"], "100.000");
    assert!(january.to_string().contains("\"code\":\"1000\""));
    assert!(january.to_string().contains("\"debit\":\"100.000\""));
    assert!(january.to_string().contains("\"code\":\"3000\""));
    assert!(january.to_string().contains("\"credit\":\"100.000\""));
    assert!(!january.to_string().contains("Unposted draft"));

    let day = report(
        &app,
        &viewer,
        &format!("/companies/{company}/reports/day-book?from=2026-01-01&to=2026-01-31"),
    )
    .await;
    assert_eq!(day["debit_total"], "100.000");
    assert_eq!(day["credit_total"], "100.000");
    assert!(day.to_string().contains("Opening balance"));
    assert!(!day.to_string().contains("Unposted draft"));

    let ledger = report(
        &app,
        &viewer,
        &format!("/companies/{company}/reports/general-ledger?from=2026-01-01&to=2026-01-31"),
    )
    .await;
    assert_eq!(ledger["opening_total"], "0.000");
    assert_eq!(ledger["movement_debit_total"], "100.000");
    assert_eq!(ledger["movement_credit_total"], "100.000");
    assert_eq!(ledger["closing_total"], "0.000");
    let cash_row = ledger["accounts"]
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["code"] == "1000")
        .unwrap();
    assert_eq!(cash_row["opening"], "0.000");
    assert_eq!(cash_row["movement_debit"], "100.000");
    assert_eq!(cash_row["closing"], "100.000");

    let reversed = call(
        &app,
        "POST",
        &format!(
            "/companies/{company}/journals/{}/reverse",
            journal["id"].as_str().unwrap()
        ),
        Some(&admin),
        Some(
            &json!({
                "idempotency_key": "books-reverse-key",
                "accounting_date": "2026-02-01",
                "reason": "Correct the opening"
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(reversed.0, StatusCode::OK, "{}", reversed.1);

    let still_january = report(
        &app,
        &viewer,
        &format!("/companies/{company}/reports/trial-balance?to=2026-01-31"),
    )
    .await;
    assert_eq!(still_january["debit_total"], "100.000");
    let cleared = report(
        &app,
        &viewer,
        &format!("/companies/{company}/reports/trial-balance?to=2026-02-01"),
    )
    .await;
    assert_eq!(cleared["debit_total"], "0.000");
    assert!(cleared["accounts"].as_array().unwrap().is_empty());
    let february = report(
        &app,
        &viewer,
        &format!("/companies/{company}/reports/general-ledger?from=2026-02-01&to=2026-02-28"),
    )
    .await;
    let february_cash = february["accounts"]
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["code"] == "1000")
        .unwrap();
    assert_eq!(february_cash["opening"], "100.000");
    assert_eq!(february_cash["movement_credit"], "100.000");
    assert_eq!(february_cash["closing"], "0.000");
}

async fn report(app: &axum::Router, token: &str, uri: &str) -> Value {
    let (status, body) = call(app, "GET", uri, Some(token), None).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    serde_json::from_str(&body).unwrap()
}

fn app(config: Config) -> axum::Router {
    let pool = lazy_pool(&config);
    api_router(ApiState {
        probe: Arc::new(PgProbe::new(
            pool.clone(),
            config.query_timeout,
            config.database.password().to_owned(),
        )),
        pool,
        auth: config.auth,
        hashes: Arc::new(Semaphore::new(2)),
    })
}

async fn reset(pool: &PgPool) {
    sqlx::query(
        "DELETE FROM journals
         WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Ledger %')",
    )
    .execute(pool)
    .await
    .unwrap();
    sqlx::query("DELETE FROM companies WHERE name LIKE 'Test Ledger %'")
        .execute(pool)
        .await
        .unwrap();
    sqlx::query("DELETE FROM users WHERE username LIKE 'ledger.user.%'")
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

async fn create_account(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    code: &str,
    name: &str,
    account_type: &str,
    category: &str,
) -> String {
    let (status, body) = call(
        app,
        "POST",
        &format!("/companies/{company}/accounts"),
        Some(token),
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
    assert_eq!(status, StatusCode::OK, "{body}");
    serde_json::from_str::<Value>(&body).unwrap()["id"]
        .as_str()
        .unwrap()
        .to_owned()
}

async fn draft(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    debit_account: &str,
    credit_account: &str,
    debit: &str,
    credit: &str,
) -> (StatusCode, String) {
    call(
        app,
        "POST",
        &format!("/companies/{company}/journals"),
        Some(token),
        Some(
            &json!({
                "accounting_date": "2026-11-02",
                "description": "Opening",
                "reference": "TEST",
                "lines": lines(debit_account, credit_account, debit, credit)
            })
            .to_string(),
        ),
    )
    .await
}

fn lines(debit_account: &str, credit_account: &str, debit: &str, credit: &str) -> Value {
    json!([
        {"account_id": debit_account, "description": "Cash", "debit": debit, "credit": "0.000"},
        {"account_id": credit_account, "description": "Capital", "debit": "0.000", "credit": credit}
    ])
}

async fn post(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    journal_id: &str,
    version: i64,
    key: &str,
) -> (StatusCode, String) {
    call(
        app,
        "POST",
        &format!("/companies/{company}/journals/{journal_id}/post"),
        Some(token),
        Some(&json!({"version": version, "idempotency_key": key}).to_string()),
    )
    .await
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
    (status, String::from_utf8(bytes.to_vec()).unwrap())
}
