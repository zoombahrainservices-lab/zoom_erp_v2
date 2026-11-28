use std::collections::BTreeMap;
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
    lazy_pool,
};

const ADMIN_PASSWORD: &str = "Test-Settle-Admin-1";

static GATE: Semaphore = Semaphore::const_new(1);

struct Books {
    app: axum::Router,
    migrator: PgPool,
    admin: String,
    company: Uuid,
    vertical: Uuid,
    cash: String,
    out_of_scope: String,
}

/// One company with March, April, and May 2026 open, a mapped cash account,
/// and exchange gain and loss accounts.
async fn books(name: &str) -> Books {
    let runtime = test_config();
    let migrator = migrator_pool();
    assert_disposable_database(&migrator).await;
    create_company(&migrator, name).await.unwrap();
    grant_membership(
        &migrator,
        "settle.user.admin",
        name,
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    let app = app(runtime);
    let admin = token(&app, "settle.user.admin", ADMIN_PASSWORD).await;
    let company = company_id(&migrator, name).await;
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/accounting-settings"),
        &admin,
        None,
    )
    .await;
    for (period, starts, ends) in [
        ("2026-03", "2026-03-01", "2026-03-31"),
        ("2026-04", "2026-04-01", "2026-04-30"),
        ("2026-05", "2026-05-01", "2026-05-31"),
    ] {
        ok(
            &app,
            "POST",
            &format!("/companies/{company}/fiscal-periods"),
            &admin,
            Some(&json!({"name": period, "starts_on": starts, "ends_on": ends}).to_string()),
        )
        .await;
    }
    let cash = account(&app, &admin, company, "1000", "Cash", "asset", "asset").await;
    let receivable = account(
        &app,
        &admin,
        company,
        "1200",
        "Accounts receivable",
        "asset",
        "asset",
    )
    .await;
    account(
        &app,
        &admin,
        company,
        "1500",
        "Prepayments",
        "asset",
        "asset",
    )
    .await;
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
    let output_vat = account(
        &app,
        &admin,
        company,
        "2100",
        "Output VAT",
        "liability",
        "liability",
    )
    .await;
    let input_vat = account(&app, &admin, company, "1300", "Input VAT", "asset", "asset").await;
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
    account(&app, &admin, company, "4000", "Sales", "income", "revenue").await;
    account(
        &app,
        &admin,
        company,
        "5000",
        "Cost of sales",
        "expense",
        "cost_of_sales",
    )
    .await;
    account(
        &app,
        &admin,
        company,
        "5100",
        "Operating expense",
        "expense",
        "operating_expense",
    )
    .await;
    let gain = account(
        &app,
        &admin,
        company,
        "4900",
        "Exchange gain",
        "income",
        "revenue",
    )
    .await;
    let loss = account(
        &app,
        &admin,
        company,
        "6900",
        "Exchange loss",
        "expense",
        "other_expense",
    )
    .await;
    for (role, id) in [
        ("default_cash", &cash),
        ("accounts_receivable", &receivable),
        ("accounts_payable", &payable),
        ("vat_output", &output_vat),
        ("vat_input", &input_vat),
        ("opening_balance_equity", &equity),
    ] {
        ok(
            &app,
            "PUT",
            &format!("/companies/{company}/control-accounts"),
            &admin,
            Some(&json!({"role": role, "account_id": id}).to_string()),
        )
        .await;
    }
    ok(
        &app,
        "PUT",
        &format!("/companies/{company}/fx-accounts"),
        &admin,
        Some(&json!({"gain_account_id": gain, "loss_account_id": loss}).to_string()),
    )
    .await;
    let vertical: Uuid = sqlx::query_scalar(
        "INSERT INTO business_verticals (company_id, code, name) VALUES ($1, 'EVN', 'Zoom Events') RETURNING id",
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
    for (code, note) in [
        ("PAY", "Test payment series"),
        ("EXP", "Test expense series"),
    ] {
        sqlx::query("SELECT initialize_reference_series($1, NULL, $2, false, $3, 1, $4)")
            .bind(company)
            .bind(vertical)
            .bind(code)
            .bind(note)
            .execute(&migrator)
            .await
            .unwrap();
    }
    for (kind, prefix) in [
        ("invoice", "INV"),
        ("receipt", "RCT"),
        ("bill", "BILL"),
        ("payment", "PAY"),
        ("expense", "EXP"),
    ] {
        ok(
            &app,
            "PUT",
            &format!("/companies/{company}/document-sequences"),
            &admin,
            Some(&json!({"document_kind": kind, "prefix": prefix, "next_number": 1}).to_string()),
        )
        .await;
    }
    let out_of_scope = ok(
        &app,
        "POST",
        &format!("/companies/{company}/tax-codes"),
        &admin,
        Some(
            &json!({"code": "OUT", "name": "Out of scope", "treatment": "out_of_scope", "rate": "0.000"})
                .to_string(),
        ),
    )
    .await["id"]
        .as_str()
        .unwrap()
        .to_owned();
    Books {
        app,
        migrator,
        admin,
        company,
        vertical,
        cash,
        out_of_scope,
    }
}

impl Books {
    async fn ok(&self, method: &str, uri: &str, body: Value) -> Value {
        ok(
            &self.app,
            method,
            &format!("/companies/{}{uri}", self.company),
            &self.admin,
            Some(&body.to_string()),
        )
        .await
    }

    async fn call(&self, method: &str, uri: &str, body: Value) -> (StatusCode, String) {
        call(
            &self.app,
            method,
            &format!("/companies/{}{uri}", self.company),
            Some(&self.admin),
            Some(&body.to_string()),
        )
        .await
    }

    async fn account_id(&self, code: &str) -> String {
        sqlx::query_scalar::<_, Uuid>(
            "SELECT id FROM accounting_accounts WHERE company_id = $1 AND code = $2",
        )
        .bind(self.company)
        .bind(code)
        .fetch_one(&self.migrator)
        .await
        .unwrap()
        .to_string()
    }

    async fn close(&self, starts_on: &str) {
        let period: Uuid = sqlx::query_scalar(
            "SELECT id FROM fiscal_periods WHERE company_id = $1 AND starts_on = $2::date",
        )
        .bind(self.company)
        .bind(starts_on)
        .fetch_one(&self.migrator)
        .await
        .unwrap();
        ok(
            &self.app,
            "POST",
            &format!("/companies/{}/fiscal-periods/{period}/close", self.company),
            &self.admin,
            None,
        )
        .await;
    }

    /// Posted journals, receipts, payments, allocations, and settlement slices.
    async fn footprint(&self) -> (i64, i64, i64, i64, i64, i64) {
        sqlx::query_as(
            "SELECT
                (SELECT COUNT(*) FROM journals WHERE company_id = $1 AND state = 'posted'),
                (SELECT COUNT(*) FROM customer_receipts WHERE company_id = $1),
                (SELECT COUNT(*) FROM receipt_allocations WHERE company_id = $1),
                (SELECT COUNT(*) FROM supplier_payments WHERE company_id = $1),
                (SELECT COUNT(*) FROM supplier_payment_allocations WHERE company_id = $1),
                (SELECT COUNT(*) FROM settlement_slices WHERE company_id = $1)",
        )
        .bind(self.company)
        .fetch_one(&self.migrator)
        .await
        .unwrap()
    }

    /// Debit minus credit by account code over the given journals.
    async fn net(&self, journals: &[Uuid]) -> BTreeMap<String, String> {
        sqlx::query_as::<_, (String, String)>(
            "SELECT a.code, (SUM(l.debit) - SUM(l.credit))::numeric(18,3)::text
             FROM journal_lines l
             JOIN accounting_accounts a ON a.id = l.account_id
             WHERE l.journal_id = ANY($1)
             GROUP BY a.code
             HAVING SUM(l.debit) <> SUM(l.credit)
             ORDER BY a.code",
        )
        .bind(journals)
        .fetch_all(&self.migrator)
        .await
        .unwrap()
        .into_iter()
        .collect()
    }

    async fn print_entries(&self, label: &str, journals: &[Uuid]) {
        let rows = sqlx::query_as::<_, (String, String, String, String, String)>(
            "SELECT j.accounting_date::text, j.description, a.code, l.debit::text, l.credit::text
             FROM journal_lines l
             JOIN journals j ON j.id = l.journal_id
             JOIN accounting_accounts a ON a.id = l.account_id
             WHERE l.journal_id = ANY($1)
             ORDER BY j.accounting_date, j.description, a.code",
        )
        .bind(journals)
        .fetch_all(&self.migrator)
        .await
        .unwrap();
        for (date, description, code, debit, credit) in rows {
            println!("ENTRY {label} | {date} | {description} | {code} | Dr {debit} | Cr {credit}");
        }
    }

    async fn journal_date(&self, journal: Uuid) -> String {
        sqlx::query_scalar("SELECT accounting_date::text FROM journals WHERE id = $1")
            .bind(journal)
            .fetch_one(&self.migrator)
            .await
            .unwrap()
    }

    async fn balanced(&self) {
        let (debit, credit): (String, String) = sqlx::query_as(
            "SELECT COALESCE(SUM(l.debit), 0)::numeric(18,3)::text, COALESCE(SUM(l.credit), 0)::numeric(18,3)::text
             FROM journal_lines l JOIN journals j ON j.id = l.journal_id
             WHERE j.company_id = $1 AND j.state = 'posted'",
        )
        .bind(self.company)
        .fetch_one(&self.migrator)
        .await
        .unwrap();
        assert_eq!(debit, credit);
    }

    async fn control_balance(&self, code: &str) -> String {
        sqlx::query_scalar(
            "SELECT COALESCE(SUM(l.debit) - SUM(l.credit), 0)::numeric(18,3)::text
             FROM journal_lines l
             JOIN journals j ON j.id = l.journal_id
             JOIN accounting_accounts a ON a.id = l.account_id
             WHERE j.company_id = $1 AND j.state = 'posted' AND a.code = $2",
        )
        .bind(self.company)
        .bind(code)
        .fetch_one(&self.migrator)
        .await
        .unwrap()
    }
}

/// `amounts` is USD settled, BHD received, settlement rate, and rate date.
fn receipt_body(
    key: &str,
    date: &str,
    cash_account: &str,
    invoice: &str,
    amounts: [&str; 4],
) -> Value {
    let [usd, bhd, rate, rate_date] = amounts;
    json!({
        "idempotency_key": key,
        "receipt_date": date,
        "cash_account_id": cash_account,
        "amount": bhd,
        "settlement_rate": rate,
        "settlement_rate_date": rate_date,
        "settlement_rate_source": "Bank credit advice",
        "settlement_rate_note": "Rate on the bank advice",
        "allocations": [{"invoice_id": invoice, "amount": bhd, "foreign_amount": usd}]
    })
}

#[tokio::test]
#[ignore]
async fn customer_receipt_exchange_difference_posts_on_the_cash_day() {
    let _permit = GATE.acquire().await.unwrap();
    let migrator = migrator_pool();
    assert_disposable_database(&migrator).await;
    reset(&migrator).await;
    create_user(&migrator, "settle.user.admin", ADMIN_PASSWORD, false)
        .await
        .unwrap();
    let books = books("Test Settle Receipts").await;
    let other = {
        create_company(&migrator, "Test Settle Other")
            .await
            .unwrap();
        let other_company = company_id(&migrator, "Test Settle Other").await;
        sqlx::query_scalar::<_, Uuid>(
            "INSERT INTO accounting_accounts
                (company_id, code, name, account_type, reporting_category, is_cash_equivalent)
             VALUES ($1, '1000', 'Other company cash', 'asset', 'asset', true)
             RETURNING id",
        )
        .bind(other_company)
        .fetch_one(&migrator)
        .await
        .unwrap()
        .to_string()
    };
    let customer = books
        .ok(
            "POST",
            "/organizations",
            json!({
                "name": "Dollar Customer", "is_customer": true, "is_supplier": false,
                "billing_address": "Manama", "tax_identifier": "", "phone": "", "email": ""
            }),
        )
        .await;
    let draft = books
        .ok(
            "POST",
            "/invoices",
            json!({
                "organization_id": customer["id"],
                "vertical_id": books.vertical,
                "document_date": "2026-03-01",
                "secondary_date": "2026-03-31",
                "description": "USD advisory",
                "currency_code": "USD",
                "accounting_rate": "0.376000",
                "vat_rate": "0.376000",
                "rate_date": "2026-03-01",
                "rate_source": "Documented test quote",
                "rate_note": "Rate for 1 USD on the invoice date",
                "lines": [{
                    "description": "Advisory",
                    "quantity": "1.0000",
                    "unit_price": "100.00",
                    "discount_kind": "percent",
                    "discount_value": "0",
                    "tax_code_id": books.out_of_scope,
                    "revenue_account_id": books.account_id("4000").await
                }]
            }),
        )
        .await;
    assert_eq!(draft["total"], "37.600");
    let invoice = draft["id"].as_str().unwrap().to_owned();
    books
        .ok(
            "POST",
            &format!("/invoices/{invoice}/issue"),
            json!({"version": draft["version"], "idempotency_key": "settle-issue"}),
        )
        .await;
    let pay = format!("/invoices/{invoice}/record-payment");
    let outstanding = |value: Value| {
        (
            value["outstanding"].as_str().unwrap().to_owned(),
            value["currency"]["foreign_outstanding"]
                .as_str()
                .unwrap()
                .to_owned(),
        )
    };

    // Not a money account: a plain asset, the receivable control, and another
    // company's cash account. Nothing is written.
    let before = books.footprint().await;
    let prepayments = books.account_id("1500").await;
    let receivable = books.account_id("1200").await;
    for (label, account) in [
        ("plain asset", prepayments.as_str()),
        ("receivable control", receivable.as_str()),
        ("other company", other.as_str()),
    ] {
        let rejected = books
            .call(
                "POST",
                &pay,
                receipt_body(
                    &format!("settle-bad-{}", label.replace(' ', "-")),
                    "2026-04-02",
                    account,
                    &invoice,
                    ["40.00", "15.200", "0.380000", "2026-03-31"],
                ),
            )
            .await;
        assert_eq!(
            rejected.0,
            StatusCode::UNPROCESSABLE_ENTITY,
            "{label}: {}",
            rejected.1
        );
        assert!(
            rejected.1.contains("cash_account"),
            "{label}: {}",
            rejected.1
        );
        assert_eq!(books.footprint().await, before, "{label}");
    }
    let unchanged = books
        .ok("GET", &format!("/invoices/{invoice}"), json!(null))
        .await;
    assert_eq!(
        outstanding(unchanged.clone()),
        ("37.600".into(), "100.00".into())
    );
    assert_eq!(unchanged["state"], "issued");

    // USD 40 at 0.380 against a carrying rate of 0.376, quoted on 31 March and
    // received on 2 April: every entry is dated 2 April.
    let first = books
        .ok(
            "POST",
            &pay,
            receipt_body(
                "settle-usd-40",
                "2026-04-02",
                &books.cash,
                &invoice,
                ["40.00", "15.200", "0.380000", "2026-03-31"],
            ),
        )
        .await;
    assert_eq!(first["bhd_paid"], "15.200");
    let first_id = Uuid::parse_str(first["id"].as_str().unwrap()).unwrap();
    let (cash_journal, fx_journal): (Uuid, Option<Uuid>) =
        sqlx::query_as("SELECT journal_id, fx_journal_id FROM customer_receipts WHERE id = $1")
            .bind(first_id)
            .fetch_one(&migrator)
            .await
            .unwrap();
    let fx_journal = fx_journal.expect("exchange journal");
    books
        .print_entries("customer-gain", &[cash_journal, fx_journal])
        .await;
    assert_eq!(books.journal_date(cash_journal).await, "2026-04-02");
    assert_eq!(books.journal_date(fx_journal).await, "2026-04-02");
    assert_eq!(
        books.net(&[cash_journal, fx_journal]).await,
        BTreeMap::from([
            ("1000".to_owned(), "15.200".to_owned()),
            ("1200".to_owned(), "-15.040".to_owned()),
            ("4900".to_owned(), "-0.160".to_owned()),
        ])
    );
    let slice: (String, String, String, String, String) = sqlx::query_as(
        "SELECT s.settlement_rate::numeric(12,6)::text, s.settlement_rate_date::text,
                s.carrying_amount::text, s.cash_amount::text, s.foreign_amount::numeric(12,2)::text
         FROM settlement_slices s
         JOIN receipt_allocations a ON a.id = s.allocation_id
         WHERE a.receipt_id = $1",
    )
    .bind(first_id)
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert_eq!(
        slice,
        (
            "0.380000".into(),
            "2026-03-31".into(),
            "15.040".into(),
            "15.200".into(),
            "40.00".into()
        )
    );

    // A retry returns the same receipt and writes nothing.
    let after_first = books.footprint().await;
    let retried = books
        .ok(
            "POST",
            &pay,
            receipt_body(
                "settle-usd-40",
                "2026-04-02",
                &books.cash,
                &invoice,
                ["40.00", "15.200", "0.380000", "2026-03-31"],
            ),
        )
        .await;
    assert_eq!(retried["id"], first["id"]);
    assert_eq!(books.footprint().await, after_first);

    // At the carrying rate there is no exchange journal.
    let level = books
        .ok(
            "POST",
            &pay,
            receipt_body(
                "settle-usd-10",
                "2026-04-10",
                &books.cash,
                &invoice,
                ["10.00", "3.760", "0.376000", "2026-04-10"],
            ),
        )
        .await;
    let level_fx: Option<Uuid> =
        sqlx::query_scalar("SELECT fx_journal_id FROM customer_receipts WHERE id = $1")
            .bind(Uuid::parse_str(level["id"].as_str().unwrap()).unwrap())
            .fetch_one(&migrator)
            .await
            .unwrap();
    assert_eq!(level_fx, None);
    assert_eq!(books.footprint().await.0, after_first.0 + 1);

    // March is closed. A rate quoted in March still settles in open April,
    // and the loss is dated on the receipt.
    books.close("2026-03-01").await;
    let lossy = books
        .ok(
            "POST",
            &pay,
            receipt_body(
                "settle-usd-30",
                "2026-04-20",
                &books.cash,
                &invoice,
                ["30.00", "11.100", "0.370000", "2026-03-31"],
            ),
        )
        .await;
    let (loss_cash, loss_fx): (Uuid, Option<Uuid>) =
        sqlx::query_as("SELECT journal_id, fx_journal_id FROM customer_receipts WHERE id = $1")
            .bind(Uuid::parse_str(lossy["id"].as_str().unwrap()).unwrap())
            .fetch_one(&migrator)
            .await
            .unwrap();
    let loss_fx = loss_fx.expect("exchange journal");
    books
        .print_entries("customer-loss", &[loss_cash, loss_fx])
        .await;
    assert_eq!(books.journal_date(loss_fx).await, "2026-04-20");
    assert_eq!(
        books.net(&[loss_cash, loss_fx]).await,
        BTreeMap::from([
            ("1000".to_owned(), "11.100".to_owned()),
            ("1200".to_owned(), "-11.280".to_owned()),
            ("6900".to_owned(), "0.180".to_owned()),
        ])
    );

    // A receipt dated in the closed month is refused as a whole.
    let before_locked = books.footprint().await;
    let locked = books
        .call(
            "POST",
            &pay,
            receipt_body(
                "settle-usd-locked",
                "2026-03-25",
                &books.cash,
                &invoice,
                ["10.00", "3.800", "0.380000", "2026-03-25"],
            ),
        )
        .await;
    assert_ne!(locked.0, StatusCode::OK, "{}", locked.1);
    assert!(locked.1.contains("period"), "{}", locked.1);
    assert_eq!(books.footprint().await, before_locked);
    let open = books
        .ok("GET", &format!("/invoices/{invoice}"), json!(null))
        .await;
    assert_eq!(outstanding(open), ("7.520".into(), "20.00".into()));

    // The paired reversal undoes the cash and the exchange journal together.
    let journals_before_reverse = books.footprint().await.0;
    books
        .ok(
            "POST",
            &format!("/receipts/{first_id}/reverse"),
            json!({
                "idempotency_key": "settle-reverse-40",
                "reversal_date": "2026-04-25",
                "reason": "Reverse the first dollar receipt"
            }),
        )
        .await;
    assert_eq!(books.footprint().await.0, journals_before_reverse + 2);
    let reversals: Vec<(Uuid, String)> = sqlx::query_as(
        "SELECT id, accounting_date::text FROM journals
         WHERE reversal_of_journal_id = ANY($1) AND state = 'posted' ORDER BY id",
    )
    .bind(&[cash_journal, fx_journal][..])
    .fetch_all(&migrator)
    .await
    .unwrap();
    assert_eq!(reversals.len(), 2);
    assert!(reversals.iter().all(|(_, date)| date == "2026-04-25"));
    let mut whole = vec![cash_journal, fx_journal];
    whole.extend(reversals.iter().map(|(id, _)| *id));
    assert!(books.net(&whole).await.is_empty());
    let reopened = books
        .ok("GET", &format!("/invoices/{invoice}"), json!(null))
        .await;
    assert_eq!(outstanding(reopened), ("22.560".into(), "60.00".into()));

    books.balanced().await;
    assert_eq!(books.control_balance("1200").await, "22.560");
}

#[tokio::test]
#[ignore]
async fn supplier_payment_and_paid_expense_exchange_difference_post_on_the_cash_day() {
    let _permit = GATE.acquire().await.unwrap();
    let migrator = migrator_pool();
    assert_disposable_database(&migrator).await;
    reset(&migrator).await;
    create_user(&migrator, "settle.user.admin", ADMIN_PASSWORD, false)
        .await
        .unwrap();
    let books = books("Test Settle Payments").await;
    let supplier = books
        .ok(
            "POST",
            "/organizations",
            json!({
                "name": "Dollar Supplier", "is_customer": false, "is_supplier": true,
                "billing_address": "Manama", "tax_identifier": "", "phone": "", "email": ""
            }),
        )
        .await;
    let supplier = supplier["id"].as_str().unwrap().to_owned();
    let draft = books
        .ok(
            "POST",
            "/bills",
            json!({
                "organization_id": supplier,
                "vertical_id": books.vertical,
                "bill_date": "2026-03-01",
                "supply_date": "2026-03-01",
                "due_date": "2026-03-31",
                "supplier_document_number": "USD-SETTLE-1",
                "description": "USD supplier bill",
                "currency_code": "USD",
                "accounting_rate": "0.376000",
                "vat_rate": "0.376000",
                "rate_date": "2026-03-01",
                "rate_source": "Documented supplier quote",
                "rate_note": "Rate for 1 USD on the bill date",
                "lines": [{
                    "description": "Goods",
                    "quantity": "1",
                    "unit_price": "100.00",
                    "discount_kind": "percent",
                    "discount_value": "0",
                    "tax_code_id": books.out_of_scope,
                    "account_id": books.account_id("5000").await,
                    "classification": "expense",
                    "recoverable": true
                }]
            }),
        )
        .await;
    let bill = draft["id"].as_str().unwrap().to_owned();
    let posted = books
        .ok(
            "POST",
            &format!("/bills/{bill}/post"),
            json!({"version": draft["version"], "idempotency_key": "settle-bill"}),
        )
        .await;
    assert_eq!(posted["total"], "37.600");
    books.close("2026-03-01").await;
    let payment = |key: &str, date: &str, usd: &str, bhd: &str, rate: &str| {
        json!({
            "organization_id": supplier,
            "vertical_id": books.vertical,
            "payment_date": date,
            "cash_account_id": books.cash,
            "amount": bhd,
            "reference": key,
            "description": "Dollar supplier payment",
            "liability_role": "accounts_payable",
            "idempotency_key": key,
            "settlement_rate": rate,
            "settlement_rate_date": "2026-03-31",
            "settlement_rate_source": "Bank debit advice",
            "settlement_rate_note": "Rate quoted at March month end",
            "allocations": [{
                "target_id": bill,
                "target_kind": "supplier_bill",
                "amount": bhd,
                "foreign_amount": usd
            }]
        })
    };

    // USD 40 paid at 0.380 against 0.376: a loss of 0.160 on 2 April, with
    // the rate quoted in closed March.
    let first = books
        .ok(
            "POST",
            "/supplier-payments",
            payment("settle-pay-40", "2026-04-02", "40.00", "15.200", "0.380000"),
        )
        .await;
    let first_id = Uuid::parse_str(first["id"].as_str().unwrap()).unwrap();
    let (cash_journal, fx_journal): (Uuid, Option<Uuid>) =
        sqlx::query_as("SELECT journal_id, fx_journal_id FROM supplier_payments WHERE id = $1")
            .bind(first_id)
            .fetch_one(&migrator)
            .await
            .unwrap();
    let fx_journal = fx_journal.expect("exchange journal");
    books
        .print_entries("supplier-loss", &[cash_journal, fx_journal])
        .await;
    assert_eq!(books.journal_date(cash_journal).await, "2026-04-02");
    assert_eq!(books.journal_date(fx_journal).await, "2026-04-02");
    assert_eq!(
        books.net(&[cash_journal, fx_journal]).await,
        BTreeMap::from([
            ("1000".to_owned(), "-15.200".to_owned()),
            ("2000".to_owned(), "15.040".to_owned()),
            ("6900".to_owned(), "0.160".to_owned()),
        ])
    );
    let after_first = books.footprint().await;
    let retried = books
        .ok(
            "POST",
            "/supplier-payments",
            payment("settle-pay-40", "2026-04-02", "40.00", "15.200", "0.380000"),
        )
        .await;
    assert_eq!(retried["id"], first["id"]);
    assert_eq!(books.footprint().await, after_first);

    // USD 30 paid at 0.370: a gain of 0.180 on 15 April.
    let second = books
        .ok(
            "POST",
            "/supplier-payments",
            payment("settle-pay-30", "2026-04-15", "30.00", "11.100", "0.370000"),
        )
        .await;
    let (gain_cash, gain_fx): (Uuid, Option<Uuid>) =
        sqlx::query_as("SELECT journal_id, fx_journal_id FROM supplier_payments WHERE id = $1")
            .bind(Uuid::parse_str(second["id"].as_str().unwrap()).unwrap())
            .fetch_one(&migrator)
            .await
            .unwrap();
    let gain_fx = gain_fx.expect("exchange journal");
    assert_eq!(books.journal_date(gain_fx).await, "2026-04-15");
    assert_eq!(
        books.net(&[gain_cash, gain_fx]).await,
        BTreeMap::from([
            ("1000".to_owned(), "-11.100".to_owned()),
            ("2000".to_owned(), "11.280".to_owned()),
            ("4900".to_owned(), "-0.180".to_owned()),
        ])
    );

    // A payment dated in closed March is refused as a whole.
    let before_locked = books.footprint().await;
    let locked = books
        .call(
            "POST",
            "/supplier-payments",
            payment(
                "settle-pay-locked",
                "2026-03-30",
                "10.00",
                "3.800",
                "0.380000",
            ),
        )
        .await;
    assert_ne!(locked.0, StatusCode::OK, "{}", locked.1);
    assert!(locked.1.contains("period"), "{}", locked.1);
    assert_eq!(books.footprint().await, before_locked);

    let journals_before_reverse = books.footprint().await.0;
    books
        .ok(
            "POST",
            &format!("/supplier-payments/{first_id}/reverse"),
            json!({
                "idempotency_key": "settle-pay-reverse",
                "reversal_date": "2026-04-20",
                "reason": "Reverse the first dollar payment"
            }),
        )
        .await;
    assert_eq!(books.footprint().await.0, journals_before_reverse + 2);
    let reopened = books
        .ok("GET", &format!("/bills/{bill}"), json!(null))
        .await;
    assert_eq!(reopened["outstanding"], "26.320");
    assert_eq!(reopened["currency"]["foreign_outstanding"], "70.00");

    // A foreign expense paid on 6 April at a rate quoted in closed March.
    let expense = books
        .ok(
            "POST",
            "/expenses",
            json!({
                "organization_id": supplier,
                "vertical_id": books.vertical,
                "settlement": "paid",
                "expense_date": "2026-04-06",
                "cash_account_id": books.cash,
                "description": "USD expense paid at another rate",
                "currency_code": "USD",
                "accounting_rate": "0.376000",
                "rate_date": "2026-04-06",
                "rate_source": "Documented expense quote",
                "rate_note": "Accounting rate for the expense",
                "settlement_rate": "0.380000",
                "settlement_rate_date": "2026-03-31",
                "settlement_rate_source": "Bank debit advice",
                "settlement_rate_note": "Rate quoted at March month end",
                "lines": [{
                    "description": "Overseas fee",
                    "quantity": "1",
                    "unit_price": "100.00",
                    "discount_kind": "percent",
                    "discount_value": "0",
                    "tax_code_id": books.out_of_scope,
                    "account_id": books.account_id("5100").await,
                    "classification": "expense",
                    "recoverable": false
                }]
            }),
        )
        .await;
    books
        .ok(
            "POST",
            &format!("/expenses/{}/post", expense["id"].as_str().unwrap()),
            json!({"version": expense["version"], "idempotency_key": "settle-expense"}),
        )
        .await;
    let (expense_cash, expense_fx): (Uuid, Option<Uuid>) =
        sqlx::query_as("SELECT journal_id, fx_journal_id FROM direct_expenses WHERE id = $1")
            .bind(Uuid::parse_str(expense["id"].as_str().unwrap()).unwrap())
            .fetch_one(&migrator)
            .await
            .unwrap();
    let expense_fx = expense_fx.expect("expense exchange journal");
    books
        .print_entries("expense-loss", &[expense_cash, expense_fx])
        .await;
    assert_eq!(books.journal_date(expense_cash).await, "2026-04-06");
    assert_eq!(books.journal_date(expense_fx).await, "2026-04-06");
    assert_eq!(
        books.net(&[expense_cash, expense_fx]).await,
        BTreeMap::from([
            ("1000".to_owned(), "-38.000".to_owned()),
            ("5100".to_owned(), "37.600".to_owned()),
            ("6900".to_owned(), "0.400".to_owned()),
        ])
    );

    books.balanced().await;
    assert_eq!(books.control_balance("2000").await, "-26.320");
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
    let body = body.filter(|text| *text != "null");
    let (status, body) = call(app, method, uri, Some(token), body).await;
    assert_eq!(status, StatusCode::OK, "{uri} {body}");
    serde_json::from_str(&body).unwrap()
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
    for table in [
        "receipt_allocations",
        "customer_receipts",
        "sales_invoices",
        "supplier_payment_allocations",
        "supplier_payments",
        "supplier_bills",
        "direct_expenses",
        "purchase_idempotency_keys",
        "sales_idempotency_keys",
        "journals",
    ] {
        sqlx::query(sqlx::AssertSqlSafe(format!(
            "DELETE FROM {table}
             WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Settle %')"
        )))
        .execute(pool)
        .await
        .unwrap();
    }
    sqlx::query("DELETE FROM companies WHERE name LIKE 'Test Settle %'")
        .execute(pool)
        .await
        .unwrap();
    sqlx::query("DELETE FROM users WHERE username LIKE 'settle.user.%'")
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
