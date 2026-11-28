//! Recurring bill accounts and the reminders they create.
//!
//! An account is saved once. A saved bill, an accepted import, and a confirmed
//! upload share one matching path. A preview does not call this module.
//! Check dates and payment dates stay separate. Nothing here posts a journal
//! or sends a payment.

use rust_decimal::Decimal;
use serde::Deserialize;
use serde_json::{Value, json};
use sqlx::PgPool;
use uuid::Uuid;

use crate::api_error::ApiError;
use crate::assets_rules::CivilDate;

#[derive(Clone, Copy)]
struct DueDecision {
    date: Option<CivilDate>,
    state: &'static str,
}

pub fn check_date(year: i32, month: u8, check_day: Option<i32>, month_end: bool) -> CivilDate {
    let last = last_day(year, month);
    if month_end {
        return last;
    }
    let wanted = check_day.unwrap_or(1).clamp(1, 31) as u8;
    CivilDate {
        year,
        month,
        day: wanted.min(last.day),
    }
}

fn decide_due(
    rule: &str,
    payment_day: Option<i32>,
    period: CivilDate,
    document_due: Option<CivilDate>,
) -> DueDecision {
    let documented = match rule {
        "month_end" => Some(last_day(period.year, period.month)),
        "day" => Some(check_date(period.year, period.month, payment_day, false)),
        _ => None,
    };
    match (documented, document_due) {
        (Some(rule_day), Some(actual)) if rule_day != actual => DueDecision {
            date: None,
            state: "needs_review",
        },
        (Some(rule_day), _) => DueDecision {
            date: Some(rule_day),
            state: "known",
        },
        (None, Some(actual)) => DueDecision {
            date: Some(actual),
            state: "known",
        },
        (None, None) => DueDecision {
            date: None,
            state: "needs_review",
        },
    }
}

fn last_day(year: i32, month: u8) -> CivilDate {
    for day in [31, 30, 29, 28] {
        let text = format!("{year:04}-{month:02}-{day:02}");
        if let Some(date) = CivilDate::parse(&text) {
            return date;
        }
    }
    CivilDate {
        year,
        month,
        day: 28,
    }
}

fn month_name(month: u8) -> &'static str {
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

fn period_of(date: CivilDate) -> (CivilDate, String) {
    (
        CivilDate {
            year: date.year,
            month: date.month,
            day: 1,
        },
        format!("{:04}-{:02}", date.year, date.month),
    )
}

fn limited(value: &str, max: usize) -> String {
    value.trim().chars().take(max).collect()
}

fn zero_money(amount: &str) -> bool {
    amount
        .parse::<Decimal>()
        .ok()
        .is_some_and(|value| value == Decimal::ZERO)
}

fn default_offsets() -> Vec<i32> {
    vec![7, 1, 0, -1]
}

fn from_bill_rule() -> String {
    "from_bill".to_owned()
}

fn reminders_on() -> bool {
    true
}

#[derive(Debug, Deserialize)]
pub struct AccountBody {
    pub kind: String,
    pub title: String,
    #[serde(default)]
    pub organization_id: Option<Uuid>,
    #[serde(default)]
    pub supplier_name: Option<String>,
    #[serde(default)]
    pub vertical_id: Option<Uuid>,
    #[serde(default)]
    pub vertical_code: Option<String>,
    #[serde(default)]
    pub account_reference: String,
    #[serde(default)]
    pub responsible_user_id: Option<Uuid>,
    #[serde(default)]
    pub responsible_username: Option<String>,
    #[serde(default)]
    pub check_day: Option<i32>,
    #[serde(default)]
    pub check_month_end: bool,
    #[serde(default = "from_bill_rule")]
    pub payment_rule: String,
    #[serde(default)]
    pub payment_day: Option<i32>,
    #[serde(default)]
    pub payment_offsets: Vec<i32>,
    #[serde(default = "reminders_on")]
    pub reminders_enabled: bool,
}

#[derive(Debug, Deserialize)]
pub struct LinkDocumentBody {
    pub document_kind: String,
    pub document_id: Uuid,
    #[serde(default)]
    pub account_id: Option<Uuid>,
    #[serde(default)]
    pub kind: Option<String>,
    #[serde(default)]
    pub title: Option<String>,
    #[serde(default)]
    pub account_reference: Option<String>,
    #[serde(default)]
    pub check_day: Option<i32>,
    #[serde(default)]
    pub check_month_end: bool,
    #[serde(default)]
    pub payment_rule: Option<String>,
    #[serde(default)]
    pub payment_day: Option<i32>,
    #[serde(default)]
    pub payment_offsets: Vec<i32>,
}

#[derive(Debug, Deserialize)]
pub struct ConfirmBody {
    pub recurring_account_id: Uuid,
}

#[derive(Debug, Deserialize)]
pub struct ObligationBillBody {
    #[serde(default)]
    pub bill_id: Option<Uuid>,
    #[serde(default)]
    pub supplier_document_number: String,
}

struct AccountRow {
    id: Uuid,
    kind: String,
    title: String,
    organization_id: Option<Uuid>,
    account_reference: String,
    responsible_user_id: Option<Uuid>,
    check_day: Option<i32>,
    check_month_end: bool,
    payment_rule: String,
    payment_day: Option<i32>,
    payment_offsets: Vec<i32>,
}

struct DocumentRow {
    kind: &'static str,
    id: Uuid,
    organization_id: Option<Uuid>,
    reference: String,
    supplier_number: String,
    description: String,
    document_date: CivilDate,
    document_due: Option<CivilDate>,
    number: String,
    paid_at_entry: bool,
    outstanding: String,
    settled: bool,
    cancelled: bool,
}

pub async fn list_accounts(pool: &PgPool, company_id: Uuid) -> Result<Value, ApiError> {
    let rows: Vec<Value> = sqlx::query_scalar(
        "SELECT jsonb_build_object(
            'id', id, 'kind', kind, 'title', title,
            'organization_id', organization_id, 'vertical_id', vertical_id,
            'account_reference', account_reference,
            'responsible_user_id', responsible_user_id,
            'check_day', check_day, 'check_month_end', check_month_end,
            'payment_rule', payment_rule, 'payment_day', payment_day,
            'payment_offsets', to_jsonb(payment_offsets),
            'reminders_enabled', reminders_enabled, 'version', version
         )
         FROM recurring_accounts
         WHERE company_id = $1
         ORDER BY lower(title), id",
    )
    .bind(company_id)
    .fetch_all(pool)
    .await?;
    Ok(json!({ "accounts": rows }))
}

pub async fn create_account(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    body: AccountBody,
) -> Result<Value, ApiError> {
    let id = insert_account(pool, company_id, actor, &body).await?;
    ensure_company(pool, company_id).await?;
    Ok(json!({ "id": id, "posted": false }))
}

pub async fn link_document(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    body: LinkDocumentBody,
) -> Result<Value, ApiError> {
    let account_id = if let Some(account_id) = body.account_id {
        account_id
    } else {
        let title = body.title.unwrap_or_default();
        let kind = body.kind.unwrap_or_else(|| "other".to_owned());
        let reference = body.account_reference.unwrap_or_default();
        if let Some(existing) = find_title(pool, company_id, &title).await? {
            existing
        } else {
            let document = load_document(pool, company_id, &body.document_kind, body.document_id)
                .await?
                .ok_or(ApiError::NotFound)?;
            insert_account(
                pool,
                company_id,
                actor,
                &AccountBody {
                    kind,
                    title,
                    organization_id: document.organization_id,
                    supplier_name: None,
                    vertical_id: None,
                    vertical_code: None,
                    account_reference: reference,
                    responsible_user_id: Some(actor),
                    responsible_username: None,
                    check_day: body.check_day,
                    check_month_end: body.check_month_end,
                    payment_rule: body.payment_rule.unwrap_or_else(from_bill_rule),
                    payment_day: body.payment_day,
                    payment_offsets: body.payment_offsets,
                    reminders_enabled: true,
                },
            )
            .await?
        }
    };
    force_link(
        pool,
        company_id,
        actor,
        account_id,
        &body.document_kind,
        body.document_id,
    )
    .await?;
    ensure_company(pool, company_id).await?;
    Ok(json!({
        "account_id": account_id,
        "document_id": body.document_id,
        "posted": false
    }))
}

pub async fn confirm_question(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    question_id: Uuid,
    body: ConfirmBody,
) -> Result<Value, ApiError> {
    let row = sqlx::query_as::<_, (String, Uuid, String)>(
        "SELECT document_kind, document_id, status
         FROM recurring_match_questions
         WHERE company_id = $1 AND id = $2",
    )
    .bind(company_id)
    .bind(question_id)
    .fetch_optional(pool)
    .await?
    .ok_or(ApiError::NotFound)?;
    if row.2 != "open" {
        return Err(ApiError::conflict(
            "already_matched",
            "This bill was already matched to an account.",
        ));
    }
    force_link(
        pool,
        company_id,
        actor,
        body.recurring_account_id,
        &row.0,
        row.1,
    )
    .await?;
    sqlx::query(
        "UPDATE recurring_match_questions
         SET status = 'confirmed'
         WHERE company_id = $1 AND id = $2",
    )
    .bind(company_id)
    .bind(question_id)
    .execute(pool)
    .await?;
    Ok(json!({ "id": question_id, "posted": false }))
}

pub async fn link_obligation_bill(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    obligation_id: Uuid,
    body: ObligationBillBody,
) -> Result<Value, ApiError> {
    let account_id = sqlx::query_scalar::<_, Option<Uuid>>(
        "SELECT recurring_account_id FROM company_obligations
         WHERE company_id = $1 AND id = $2 AND reminder_role = 'check'",
    )
    .bind(company_id)
    .bind(obligation_id)
    .fetch_optional(pool)
    .await?
    .ok_or(ApiError::NotFound)?;
    let Some(account_id) = account_id else {
        return Err(ApiError::validation(
            "recurring_account",
            "This reminder is not a monthly account check.",
        ));
    };
    let bill_id = if let Some(bill_id) = body.bill_id {
        bill_id
    } else {
        let number = body.supplier_document_number.trim();
        if number.is_empty() {
            return Err(ApiError::validation(
                "bill",
                "Enter the supplier invoice number or choose the bill.",
            ));
        }
        let ids: Vec<Uuid> = sqlx::query_scalar(
            "SELECT id FROM supplier_bills
             WHERE company_id = $1 AND lower(btrim(supplier_document_number)) = lower($2)
               AND state <> 'cancelled'",
        )
        .bind(company_id)
        .bind(number)
        .fetch_all(pool)
        .await?;
        match ids.as_slice() {
            [id] => *id,
            [] => {
                return Err(ApiError::validation(
                    "bill",
                    "No open bill uses that supplier invoice number.",
                ));
            }
            _ => {
                return Err(ApiError::validation(
                    "bill",
                    "More than one bill uses that supplier invoice number.",
                ));
            }
        }
    };
    force_link(
        pool,
        company_id,
        actor,
        account_id,
        "supplier_bill",
        bill_id,
    )
    .await?;
    Ok(json!({
        "obligation_id": obligation_id,
        "bill_id": bill_id,
        "posted": false
    }))
}

pub async fn choice_rows(pool: &PgPool, company_id: Uuid) -> Result<Vec<Value>, ApiError> {
    let questions: Vec<(Uuid, String, Uuid, String, Uuid, String, String)> = sqlx::query_as(
        "SELECT q.id, q.document_kind, q.document_id, q.billing_period::text, q.organization_id,
                COALESCE(o.name, ''),
                COALESCE(b.supplier_document_number, e.supplier_document_number, '')
         FROM recurring_match_questions q
         LEFT JOIN organizations o ON o.id = q.organization_id
         LEFT JOIN supplier_bills b
           ON q.document_kind = 'supplier_bill' AND b.id = q.document_id AND b.company_id = q.company_id
         LEFT JOIN direct_expenses e
           ON q.document_kind = 'direct_expense' AND e.id = q.document_id AND e.company_id = q.company_id
         WHERE q.company_id = $1 AND q.status = 'open'
         ORDER BY q.created_at, q.id",
    )
    .bind(company_id)
    .fetch_all(pool)
    .await?;
    let mut rows = Vec::new();
    for (id, kind, document_id, period, organization_id, supplier, number) in questions {
        let accounts: Vec<Value> = sqlx::query_scalar(
            "SELECT jsonb_build_object('id', id, 'title', title)
             FROM recurring_accounts
             WHERE company_id = $1 AND reminders_enabled
               AND organization_id = $2
             ORDER BY lower(title), id",
        )
        .bind(company_id)
        .bind(organization_id)
        .fetch_all(pool)
        .await?;
        let label = if number.trim().is_empty() {
            supplier
        } else {
            number
        };
        rows.push(json!({
            "id": id,
            "kind": "ewa",
            "title": format!("Choose the account for {label}"),
            "recurrence": "none",
            "next_due": period,
            "status": "active",
            "month_end": false,
            "overdue": false,
            "version": 1,
            "source_note": "This bill matches more than one account. Choose it once. Nothing was posted.",
            "reminder_role": "choice",
            "document_kind": kind,
            "document_id": document_id,
            "payment_due_state": "none",
            "choices": accounts
        }));
    }
    Ok(rows)
}

pub async fn ensure_current_checks(pool: &PgPool) -> Result<(), ApiError> {
    let companies: Vec<Uuid> = sqlx::query_scalar("SELECT id FROM companies")
        .fetch_all(pool)
        .await?;
    for company_id in companies {
        ensure_company(pool, company_id).await?;
    }
    Ok(())
}

pub async fn after_supplier_bill(
    pool: &PgPool,
    company_id: Uuid,
    bill_id: Uuid,
) -> Result<(), ApiError> {
    let Some(document) = load_document(pool, company_id, "supplier_bill", bill_id).await? else {
        return Ok(());
    };
    match_document(pool, company_id, &document).await
}

pub async fn after_direct_expense(
    pool: &PgPool,
    company_id: Uuid,
    expense_id: Uuid,
) -> Result<(), ApiError> {
    let Some(document) = load_document(pool, company_id, "direct_expense", expense_id).await?
    else {
        return Ok(());
    };
    match_document(pool, company_id, &document).await
}

pub async fn after_supplier_payment(
    pool: &PgPool,
    company_id: Uuid,
    payment_id: Uuid,
) -> Result<(), ApiError> {
    let targets: Vec<(Option<Uuid>, Option<Uuid>)> = sqlx::query_as(
        "SELECT bill_id, expense_id FROM supplier_payment_allocations WHERE payment_id = $1",
    )
    .bind(payment_id)
    .fetch_all(pool)
    .await?;
    for (bill_id, expense_id) in targets {
        if let Some(bill_id) = bill_id {
            after_supplier_bill(pool, company_id, bill_id).await?;
        }
        if let Some(expense_id) = expense_id {
            after_direct_expense(pool, company_id, expense_id).await?;
        }
    }
    Ok(())
}

pub async fn ensure_company_checks(pool: &PgPool, company_id: Uuid) -> Result<(), ApiError> {
    ensure_company(pool, company_id).await
}

async fn ensure_company(pool: &PgPool, company_id: Uuid) -> Result<(), ApiError> {
    let today = company_today(pool).await?;
    let (period, key) = period_of(today);
    let accounts = load_accounts(pool, company_id).await?;
    for account in accounts {
        insert_check(pool, company_id, &account, period, &key, None, false).await?;
    }
    Ok(())
}

async fn match_document(
    pool: &PgPool,
    company_id: Uuid,
    document: &DocumentRow,
) -> Result<(), ApiError> {
    if document.cancelled {
        refresh_existing(pool, company_id, document).await?;
        return Ok(());
    }
    if existing_payment(pool, company_id, document)
        .await?
        .is_some()
    {
        refresh_existing(pool, company_id, document).await?;
        return Ok(());
    }
    match resolve_account(pool, company_id, document).await? {
        Resolved::One(account) => {
            apply_account(pool, company_id, &account, document).await?;
        }
        Resolved::Many => {
            if let Some(organization_id) = document.organization_id {
                let (period, _) = period_of(document.document_date);
                sqlx::query(
                    "INSERT INTO recurring_match_questions (
                        company_id, document_kind, document_id, organization_id, billing_period
                     ) VALUES ($1, $2, $3, $4, $5::date)
                     ON CONFLICT (company_id, document_kind, document_id) DO NOTHING",
                )
                .bind(company_id)
                .bind(document.kind)
                .bind(document.id)
                .bind(organization_id)
                .bind(period.iso())
                .execute(pool)
                .await?;
            }
        }
        Resolved::None => {}
    }
    Ok(())
}

async fn force_link(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    account_id: Uuid,
    document_kind: &str,
    document_id: Uuid,
) -> Result<(), ApiError> {
    let account = load_account(pool, company_id, account_id)
        .await?
        .ok_or(ApiError::NotFound)?;
    let document = load_document(pool, company_id, document_kind, document_id)
        .await?
        .ok_or(ApiError::NotFound)?;
    if let Some(organization_id) = document.organization_id {
        if !account.account_reference.trim().is_empty() {
            sqlx::query(
                "INSERT INTO recurring_account_mappings (
                    company_id, organization_id, account_reference, recurring_account_id, created_by
                 ) VALUES ($1, $2, $3, $4, $5)
                 ON CONFLICT (company_id, organization_id, lower(account_reference))
                 DO UPDATE SET recurring_account_id = EXCLUDED.recurring_account_id",
            )
            .bind(company_id)
            .bind(organization_id)
            .bind(account.account_reference.trim())
            .bind(account.id)
            .bind(actor)
            .execute(pool)
            .await?;
        }
    }
    apply_account(pool, company_id, &account, &document).await
}

async fn apply_account(
    pool: &PgPool,
    company_id: Uuid,
    account: &AccountRow,
    document: &DocumentRow,
) -> Result<(), ApiError> {
    let (period, key) = period_of(document.document_date);
    let linked_bill = (document.kind == "supplier_bill").then_some(document.id);
    insert_check(pool, company_id, account, period, &key, linked_bill, true).await?;
    close_tasks_for_check(pool, company_id, account.id, &key).await?;
    if document.paid_at_entry {
        if let Some(payment_id) = existing_payment(pool, company_id, document).await? {
            settle_payment(pool, company_id, payment_id, &document.outstanding).await?;
        }
        return Ok(());
    }
    upsert_payment(pool, company_id, account, document, period, &key).await
}

async fn insert_check(
    pool: &PgPool,
    company_id: Uuid,
    account: &AccountRow,
    period: CivilDate,
    period_key: &str,
    linked_id: Option<Uuid>,
    arrived: bool,
) -> Result<(), ApiError> {
    let due = check_date(
        period.year,
        period.month,
        account.check_day,
        account.check_month_end,
    );
    let check_offsets = vec![0_i32, -1];
    let title = limited(
        &format!("Check {} – {}", account.title, month_name(period.month)),
        160,
    );
    let source_key = format!("check:{}:{period_key}", account.id);
    let status = if arrived { "completed" } else { "active" };
    let linked_bill = if arrived { linked_id } else { None };
    sqlx::query(
        "INSERT INTO company_obligations (
            company_id, kind, title, organization_id, account_reference, responsible_user_id,
            recurrence, next_due, reminder_offsets, status, source_note, recurring_account_id,
            billing_period, reminder_role, check_date, payment_due_state, linked_bill_id, source_key
         ) VALUES (
            $1, $2, $3, $4, $5, $6, 'none', $7::date, $8, $9, $10, $11, $12::date,
            'check', $7::date, 'none', $13, $14
         )
         ON CONFLICT (company_id, source_key) WHERE source_key IS NOT NULL
         DO UPDATE SET status = CASE
                WHEN EXCLUDED.status = 'completed' THEN 'completed'
                ELSE company_obligations.status
            END,
            linked_bill_id = COALESCE(EXCLUDED.linked_bill_id, company_obligations.linked_bill_id),
            version = company_obligations.version + 1,
            updated_at = now()
         WHERE EXCLUDED.status = 'completed'",
    )
    .bind(company_id)
    .bind(&account.kind)
    .bind(&title)
    .bind(account.organization_id)
    .bind(&account.account_reference)
    .bind(account.responsible_user_id)
    .bind(due.iso())
    .bind(&check_offsets)
    .bind(status)
    .bind("Look for this month's bill. Nothing was posted.")
    .bind(account.id)
    .bind(period.iso())
    .bind(linked_bill)
    .bind(&source_key)
    .execute(pool)
    .await?;
    if arrived {
        close_tasks_for_check(pool, company_id, account.id, period_key).await?;
    }
    Ok(())
}

async fn upsert_payment(
    pool: &PgPool,
    company_id: Uuid,
    account: &AccountRow,
    document: &DocumentRow,
    period: CivilDate,
    period_key: &str,
) -> Result<(), ApiError> {
    let decision = decide_due(
        &account.payment_rule,
        account.payment_day,
        period,
        document.document_due,
    );
    let next_due = decision.date.unwrap_or(document.document_date).iso();
    let offsets = if decision.state == "needs_review" {
        vec![0]
    } else {
        account.payment_offsets.clone()
    };
    let number = if document.number.trim().is_empty() {
        document.supplier_number.clone()
    } else {
        document.number.clone()
    };
    let title = limited(&format!("Pay {} – {}", account.title, number.trim()), 160);
    let source_key = format!(
        "pay:{}:{period_key}:{}:{}",
        account.id, document.kind, document.id
    );
    let note = if decision.state == "needs_review" {
        "Due date needs review. Nothing was posted."
    } else {
        "Payment reminder. Nothing was posted."
    };
    let settled = document.settled || document.cancelled;
    let status = if settled { "completed" } else { "active" };
    let payment_due = decision.date.map(|date| date.iso());
    let linked_bill = (document.kind == "supplier_bill").then_some(document.id);
    let linked_expense = (document.kind == "direct_expense").then_some(document.id);
    if let Some(existing) = existing_payment(pool, company_id, document).await? {
        let previous = sqlx::query_as::<_, (String, Option<String>)>(
            "SELECT status, outstanding_amount::text FROM company_obligations WHERE id = $1",
        )
        .bind(existing)
        .fetch_one(pool)
        .await?;
        let reopen = previous.0 == "completed"
            && previous.1.as_deref().is_some_and(zero_money)
            && !settled
            && !document.cancelled;
        let status = if settled {
            "completed"
        } else if reopen {
            "active"
        } else if previous.0 == "completed" {
            "completed"
        } else {
            previous.0.as_str()
        };
        sqlx::query(
            "UPDATE company_obligations
             SET title = $2, next_due = $3::date, reminder_offsets = $4, source_note = $5,
                 payment_due = $6::date, payment_due_state = $7, outstanding_amount = $8::numeric,
                 status = $9, version = version + 1, updated_at = now()
             WHERE id = $1",
        )
        .bind(existing)
        .bind(&title)
        .bind(&next_due)
        .bind(&offsets)
        .bind(note)
        .bind(payment_due.as_deref())
        .bind(decision.state)
        .bind(&document.outstanding)
        .bind(status)
        .execute(pool)
        .await?;
        if status == "completed" {
            close_tasks(pool, company_id, existing).await?;
        }
        return Ok(());
    }
    sqlx::query(
        "INSERT INTO company_obligations (
            company_id, kind, title, organization_id, account_reference, responsible_user_id,
            recurrence, next_due, reminder_offsets, status, source_note, recurring_account_id,
            billing_period, reminder_role, check_date, payment_due, payment_due_state,
            linked_bill_id, linked_expense_id, outstanding_amount, source_key
         ) VALUES (
            $1, $2, $3, $4, $5, $6, 'none', $7::date, $8, $9, $10, $11, $12::date, 'payment',
            NULL, $13::date, $14, $15, $16, $17::numeric, $18
         )
         ON CONFLICT (company_id, source_key) WHERE source_key IS NOT NULL DO NOTHING",
    )
    .bind(company_id)
    .bind(&account.kind)
    .bind(&title)
    .bind(account.organization_id)
    .bind(&account.account_reference)
    .bind(account.responsible_user_id)
    .bind(&next_due)
    .bind(&offsets)
    .bind(status)
    .bind(note)
    .bind(account.id)
    .bind(period.iso())
    .bind(payment_due.as_deref())
    .bind(decision.state)
    .bind(linked_bill)
    .bind(linked_expense)
    .bind(&document.outstanding)
    .bind(&source_key)
    .execute(pool)
    .await?;
    Ok(())
}

async fn refresh_existing(
    pool: &PgPool,
    company_id: Uuid,
    document: &DocumentRow,
) -> Result<(), ApiError> {
    let Some(payment_id) = existing_payment(pool, company_id, document).await? else {
        return Ok(());
    };
    if document.cancelled || document.paid_at_entry || document.settled {
        settle_payment(pool, company_id, payment_id, &document.outstanding).await?;
        return Ok(());
    }
    let account_id: Option<Uuid> =
        sqlx::query_scalar("SELECT recurring_account_id FROM company_obligations WHERE id = $1")
            .bind(payment_id)
            .fetch_one(pool)
            .await?;
    let Some(account_id) = account_id else {
        return Ok(());
    };
    let Some(account) = load_account(pool, company_id, account_id).await? else {
        return Ok(());
    };
    let (period, key) = period_of(document.document_date);
    upsert_payment(pool, company_id, &account, document, period, &key).await
}

async fn settle_payment(
    pool: &PgPool,
    company_id: Uuid,
    payment_id: Uuid,
    outstanding: &str,
) -> Result<(), ApiError> {
    sqlx::query(
        "UPDATE company_obligations
         SET status = 'completed', outstanding_amount = $2::numeric,
             version = version + 1, updated_at = now()
         WHERE id = $1",
    )
    .bind(payment_id)
    .bind(outstanding)
    .execute(pool)
    .await?;
    close_tasks(pool, company_id, payment_id).await
}

async fn existing_payment(
    pool: &PgPool,
    company_id: Uuid,
    document: &DocumentRow,
) -> Result<Option<Uuid>, ApiError> {
    let id = if document.kind == "supplier_bill" {
        sqlx::query_scalar(
            "SELECT id FROM company_obligations
             WHERE company_id = $1 AND reminder_role = 'payment' AND linked_bill_id = $2
             LIMIT 1",
        )
        .bind(company_id)
        .bind(document.id)
        .fetch_optional(pool)
        .await?
    } else {
        sqlx::query_scalar(
            "SELECT id FROM company_obligations
             WHERE company_id = $1 AND reminder_role = 'payment' AND linked_expense_id = $2
             LIMIT 1",
        )
        .bind(company_id)
        .bind(document.id)
        .fetch_optional(pool)
        .await?
    };
    Ok(id)
}

enum Resolved {
    None,
    One(AccountRow),
    Many,
}

async fn resolve_account(
    pool: &PgPool,
    company_id: Uuid,
    document: &DocumentRow,
) -> Result<Resolved, ApiError> {
    let tokens = [
        document.reference.trim(),
        document.supplier_number.trim(),
        document.description.trim(),
    ];
    if let Some(organization_id) = document.organization_id {
        for token in tokens.iter().filter(|token| !token.is_empty()) {
            if let Some(account_id) = sqlx::query_scalar::<_, Uuid>(
                "SELECT recurring_account_id FROM recurring_account_mappings
                 WHERE company_id = $1 AND organization_id = $2
                   AND lower(account_reference) = lower($3)",
            )
            .bind(company_id)
            .bind(organization_id)
            .bind(token)
            .fetch_optional(pool)
            .await?
            {
                if let Some(account) = load_account(pool, company_id, account_id).await? {
                    return Ok(Resolved::One(account));
                }
            }
        }
    }
    let accounts = load_accounts(pool, company_id).await?;
    let referenced: Vec<&AccountRow> = accounts
        .iter()
        .filter(|account| {
            let reference = account.account_reference.trim();
            !reference.is_empty()
                && tokens
                    .iter()
                    .any(|token| !token.is_empty() && token.eq_ignore_ascii_case(reference))
                && match (account.organization_id, document.organization_id) {
                    (Some(account_supplier), Some(supplier)) => account_supplier == supplier,
                    (None, _) => true,
                    (Some(_), None) => false,
                }
        })
        .collect();
    if referenced.len() == 1 {
        return Ok(Resolved::One(referenced[0].clone_row()));
    }
    if referenced.len() > 1 {
        return Ok(Resolved::Many);
    }
    if let Some(organization_id) = document.organization_id {
        let same_supplier: Vec<&AccountRow> = accounts
            .iter()
            .filter(|account| account.organization_id == Some(organization_id))
            .collect();
        return Ok(match same_supplier.as_slice() {
            [account] => Resolved::One(account.clone_row()),
            [] => Resolved::None,
            _ => Resolved::Many,
        });
    }
    Ok(Resolved::None)
}

impl AccountRow {
    fn clone_row(&self) -> Self {
        Self {
            id: self.id,
            kind: self.kind.clone(),
            title: self.title.clone(),
            organization_id: self.organization_id,
            account_reference: self.account_reference.clone(),
            responsible_user_id: self.responsible_user_id,
            check_day: self.check_day,
            check_month_end: self.check_month_end,
            payment_rule: self.payment_rule.clone(),
            payment_day: self.payment_day,
            payment_offsets: self.payment_offsets.clone(),
        }
    }
}

async fn load_accounts(pool: &PgPool, company_id: Uuid) -> Result<Vec<AccountRow>, ApiError> {
    let rows = sqlx::query_as::<
        _,
        (
            Uuid,
            String,
            String,
            Option<Uuid>,
            String,
            Option<Uuid>,
            Option<i32>,
            bool,
            String,
            Option<i32>,
            Vec<i32>,
        ),
    >(
        "SELECT id, kind, title, organization_id, account_reference, responsible_user_id,
                check_day, check_month_end, payment_rule, payment_day, payment_offsets
         FROM recurring_accounts
         WHERE company_id = $1 AND reminders_enabled
         ORDER BY lower(title), id",
    )
    .bind(company_id)
    .fetch_all(pool)
    .await?;
    Ok(rows
        .into_iter()
        .map(|row| AccountRow {
            id: row.0,
            kind: row.1,
            title: row.2,
            organization_id: row.3,
            account_reference: row.4,
            responsible_user_id: row.5,
            check_day: row.6,
            check_month_end: row.7,
            payment_rule: row.8,
            payment_day: row.9,
            payment_offsets: row.10,
        })
        .collect())
}

async fn load_account(
    pool: &PgPool,
    company_id: Uuid,
    account_id: Uuid,
) -> Result<Option<AccountRow>, ApiError> {
    Ok(load_accounts(pool, company_id)
        .await?
        .into_iter()
        .find(|account| account.id == account_id))
}

async fn load_document(
    pool: &PgPool,
    company_id: Uuid,
    kind: &str,
    document_id: Uuid,
) -> Result<Option<DocumentRow>, ApiError> {
    if kind == "supplier_bill" {
        let row = sqlx::query_as::<
            _,
            (
                Uuid,
                Option<Uuid>,
                String,
                String,
                String,
                String,
                String,
                String,
                Option<String>,
                String,
            ),
        >(
            "SELECT id, organization_id, reference, supplier_document_number, description,
                    bill_date::text, due_date::text, state,
                    document_number,
                    CASE WHEN state = 'posted' THEN bill_open_as_of(id, 'infinity'::date)::text
                         WHEN state = 'cancelled' THEN '0.000'
                         ELSE total::text END
             FROM supplier_bills
             WHERE company_id = $1 AND id = $2",
        )
        .bind(company_id)
        .bind(document_id)
        .fetch_optional(pool)
        .await?;
        let Some(row) = row else {
            return Ok(None);
        };
        let Some(document_date) = CivilDate::parse(&row.5) else {
            return Ok(None);
        };
        let cancelled = row.7 == "cancelled";
        let outstanding = if cancelled { "0.000".to_owned() } else { row.9 };
        return Ok(Some(DocumentRow {
            kind: "supplier_bill",
            id: row.0,
            organization_id: row.1,
            reference: row.2,
            supplier_number: row.3,
            description: row.4,
            document_date,
            document_due: CivilDate::parse(&row.6),
            number: row.8.unwrap_or_default(),
            paid_at_entry: false,
            settled: cancelled || zero_money(&outstanding),
            outstanding,
            cancelled,
        }));
    }
    if kind != "direct_expense" {
        return Err(ApiError::validation(
            "document_kind",
            "Choose a bill or an expense.",
        ));
    }
    let row = sqlx::query_as::<
        _,
        (
            Uuid,
            Option<Uuid>,
            String,
            String,
            String,
            String,
            String,
            String,
            Option<String>,
            String,
        ),
    >(
        "SELECT id, organization_id, reference, supplier_document_number, description,
                expense_date::text, settlement, state, document_number, total::text
         FROM direct_expenses
         WHERE company_id = $1 AND id = $2",
    )
    .bind(company_id)
    .bind(document_id)
    .fetch_optional(pool)
    .await?;
    let Some(row) = row else {
        return Ok(None);
    };
    let Some(document_date) = CivilDate::parse(&row.5) else {
        return Ok(None);
    };
    let paid = row.6 == "paid";
    let cancelled = row.7 == "cancelled";
    let outstanding = if paid || cancelled {
        "0.000".to_owned()
    } else if row.7 == "posted" {
        sqlx::query_scalar::<_, String>(
            "SELECT (e.total - COALESCE((
                    SELECT SUM(amount) FROM supplier_payment_allocations
                    WHERE expense_id = e.id AND release_date IS NULL
                ), 0))::text
             FROM direct_expenses e WHERE e.id = $1",
        )
        .bind(document_id)
        .fetch_one(pool)
        .await?
    } else {
        row.9.clone()
    };
    Ok(Some(DocumentRow {
        kind: "direct_expense",
        id: row.0,
        organization_id: row.1,
        reference: row.2,
        supplier_number: row.3,
        description: row.4,
        document_date,
        document_due: None,
        number: row.8.unwrap_or_default(),
        paid_at_entry: paid,
        settled: paid || cancelled || zero_money(&outstanding),
        outstanding,
        cancelled,
    }))
}

async fn insert_account(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    body: &AccountBody,
) -> Result<Uuid, ApiError> {
    if !matches!(body.kind.as_str(), "ewa" | "lmra" | "gosi" | "other") {
        return Err(ApiError::validation(
            "kind",
            "Choose EWA, LMRA, SIO/GOSI, or a custom obligation.",
        ));
    }
    let title = body.title.trim();
    if title.is_empty() || title.chars().count() > 160 {
        return Err(ApiError::validation(
            "title",
            "Enter a name for this account, such as EWA - Office.",
        ));
    }
    if find_title(pool, company_id, title).await?.is_some() {
        return Err(ApiError::conflict(
            "account_name",
            "An account with this name already exists. Office and warehouse stay separate.",
        ));
    }
    let reference = body.account_reference.trim();
    if reference.chars().count() > 80 {
        return Err(ApiError::validation(
            "account_reference",
            "The account, CR, or unit reference is too long.",
        ));
    }
    if !matches!(
        body.payment_rule.as_str(),
        "from_bill" | "month_end" | "day"
    ) {
        return Err(ApiError::validation(
            "payment_rule",
            "Take the payment date from the bill, month end, or a day of the month.",
        ));
    }
    let (check_month_end, check_day) = if body.check_month_end {
        (true, None)
    } else {
        let day = body.check_day.unwrap_or(1);
        if !(1..=31).contains(&day) {
            return Err(ApiError::validation(
                "check_day",
                "Enter the day of the month to look for the bill, from 1 to 31.",
            ));
        }
        (false, Some(day))
    };
    let payment_day = if body.payment_rule == "day" {
        let day = body.payment_day.unwrap_or(0);
        if !(1..=31).contains(&day) {
            return Err(ApiError::validation(
                "payment_day",
                "Enter the payment day, from 1 to 31.",
            ));
        }
        Some(day)
    } else {
        None
    };
    let offsets = if body.payment_offsets.is_empty() {
        default_offsets()
    } else {
        body.payment_offsets.clone()
    };
    if offsets.len() > 8 || offsets.iter().any(|offset| !(-1..=366).contains(offset)) {
        return Err(ApiError::validation(
            "payment_offsets",
            "Use up to eight alerts, such as 7 days before, 1 day before, the due date, and once overdue.",
        ));
    }
    let organization_id = resolve_supplier(pool, company_id, body).await?;
    let vertical_id = resolve_vertical(pool, company_id, body).await?;
    let responsible = resolve_user(pool, company_id, body).await?;
    let id = sqlx::query_scalar(
        "INSERT INTO recurring_accounts (
            company_id, kind, title, organization_id, vertical_id, account_reference,
            responsible_user_id, check_day, check_month_end, payment_rule, payment_day,
            payment_offsets, reminders_enabled, created_by
         ) VALUES (
            $1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14
         ) RETURNING id",
    )
    .bind(company_id)
    .bind(&body.kind)
    .bind(title)
    .bind(organization_id)
    .bind(vertical_id)
    .bind(reference)
    .bind(responsible)
    .bind(check_day)
    .bind(check_month_end)
    .bind(&body.payment_rule)
    .bind(payment_day)
    .bind(&offsets)
    .bind(body.reminders_enabled)
    .bind(actor)
    .fetch_one(pool)
    .await?;
    Ok(id)
}

async fn find_title(
    pool: &PgPool,
    company_id: Uuid,
    title: &str,
) -> Result<Option<Uuid>, ApiError> {
    Ok(sqlx::query_scalar(
        "SELECT id FROM recurring_accounts
         WHERE company_id = $1 AND lower(title) = lower($2)",
    )
    .bind(company_id)
    .bind(title.trim())
    .fetch_optional(pool)
    .await?)
}

async fn resolve_supplier(
    pool: &PgPool,
    company_id: Uuid,
    body: &AccountBody,
) -> Result<Option<Uuid>, ApiError> {
    if let Some(organization_id) = body.organization_id {
        let found: Option<Uuid> = sqlx::query_scalar(
            "SELECT id FROM organizations
             WHERE company_id = $1 AND id = $2 AND is_supplier",
        )
        .bind(company_id)
        .bind(organization_id)
        .fetch_optional(pool)
        .await?;
        if found.is_none() {
            return Err(ApiError::validation(
                "supplier",
                "Choose a supplier that belongs to this company.",
            ));
        }
        return Ok(Some(organization_id));
    }
    let Some(name) = body
        .supplier_name
        .as_deref()
        .map(str::trim)
        .filter(|name| !name.is_empty())
    else {
        return Ok(None);
    };
    let ids: Vec<Uuid> = sqlx::query_scalar(
        "SELECT id FROM organizations
         WHERE company_id = $1 AND is_supplier AND lower(name) = lower($2)",
    )
    .bind(company_id)
    .bind(name)
    .fetch_all(pool)
    .await?;
    match ids.as_slice() {
        [id] => Ok(Some(*id)),
        [] => Err(ApiError::validation(
            "supplier",
            "No supplier uses that name.",
        )),
        _ => Err(ApiError::validation(
            "supplier",
            "More than one supplier uses that name.",
        )),
    }
}

async fn resolve_vertical(
    pool: &PgPool,
    company_id: Uuid,
    body: &AccountBody,
) -> Result<Option<Uuid>, ApiError> {
    if let Some(vertical_id) = body.vertical_id {
        let found: Option<Uuid> = sqlx::query_scalar(
            "SELECT id FROM business_verticals WHERE company_id = $1 AND id = $2",
        )
        .bind(company_id)
        .bind(vertical_id)
        .fetch_optional(pool)
        .await?;
        if found.is_none() {
            return Err(ApiError::validation(
                "vertical",
                "Choose a CR that belongs to this company.",
            ));
        }
        return Ok(Some(vertical_id));
    }
    let Some(code) = body
        .vertical_code
        .as_deref()
        .map(str::trim)
        .filter(|code| !code.is_empty())
    else {
        return Ok(None);
    };
    let id: Option<Uuid> = sqlx::query_scalar(
        "SELECT id FROM business_verticals
         WHERE company_id = $1 AND lower(code) = lower($2)",
    )
    .bind(company_id)
    .bind(code)
    .fetch_optional(pool)
    .await?;
    id.ok_or_else(|| ApiError::validation("vertical", "No CR uses that code."))
        .map(Some)
}

async fn resolve_user(
    pool: &PgPool,
    company_id: Uuid,
    body: &AccountBody,
) -> Result<Option<Uuid>, ApiError> {
    if let Some(user_id) = body.responsible_user_id {
        let found: Option<Uuid> = sqlx::query_scalar(
            "SELECT user_id FROM company_memberships WHERE company_id = $1 AND user_id = $2",
        )
        .bind(company_id)
        .bind(user_id)
        .fetch_optional(pool)
        .await?;
        if found.is_none() {
            return Err(ApiError::validation(
                "responsible_user",
                "Choose a person who belongs to this company.",
            ));
        }
        return Ok(Some(user_id));
    }
    let Some(username) = body
        .responsible_username
        .as_deref()
        .map(str::trim)
        .filter(|username| !username.is_empty())
    else {
        return Ok(None);
    };
    let id: Option<Uuid> = sqlx::query_scalar(
        "SELECT users.id FROM users
         JOIN company_memberships memberships ON memberships.user_id = users.id
         WHERE memberships.company_id = $1 AND lower(users.username) = lower($2)",
    )
    .bind(company_id)
    .bind(username)
    .fetch_optional(pool)
    .await?;
    id.ok_or_else(|| ApiError::validation("responsible_user", "No company user uses that name."))
        .map(Some)
}

async fn close_tasks(pool: &PgPool, company_id: Uuid, obligation_id: Uuid) -> Result<(), ApiError> {
    sqlx::query(
        "UPDATE record_activities
         SET state = 'done', finished_at = now()
         WHERE company_id = $1 AND record_kind = 'company_obligation'
           AND record_id = $2 AND state = 'open'",
    )
    .bind(company_id)
    .bind(obligation_id)
    .execute(pool)
    .await?;
    Ok(())
}

async fn close_tasks_for_check(
    pool: &PgPool,
    company_id: Uuid,
    account_id: Uuid,
    period_key: &str,
) -> Result<(), ApiError> {
    let source_key = format!("check:{account_id}:{period_key}");
    let id: Option<Uuid> = sqlx::query_scalar(
        "SELECT id FROM company_obligations WHERE company_id = $1 AND source_key = $2",
    )
    .bind(company_id)
    .bind(&source_key)
    .fetch_optional(pool)
    .await?;
    if let Some(id) = id {
        close_tasks(pool, company_id, id).await?;
    }
    Ok(())
}

async fn company_today(pool: &PgPool) -> Result<CivilDate, ApiError> {
    let text: String = sqlx::query_scalar(
        "SELECT (now() AT TIME ZONE business_timezone)::date::text FROM reference_settings",
    )
    .fetch_one(pool)
    .await?;
    CivilDate::parse(&text).ok_or(ApiError::Unavailable)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn february_month_end_respects_leap_years() {
        assert_eq!(check_date(2028, 2, None, true).iso(), "2028-02-29");
        assert_eq!(check_date(2027, 2, None, true).iso(), "2027-02-28");
        assert_eq!(check_date(2027, 2, Some(31), false).iso(), "2027-02-28");
        assert_eq!(check_date(2026, 11, Some(1), false).iso(), "2026-11-01");
    }

    #[test]
    fn a_contradictory_or_missing_due_date_is_not_invented() {
        let period = CivilDate::parse("2026-11-01").unwrap();
        let different = decide_due("month_end", None, period, CivilDate::parse("2026-11-15"));
        assert_eq!(different.state, "needs_review");
        assert!(different.date.is_none());
        let missing = decide_due("from_bill", None, period, None);
        assert_eq!(missing.state, "needs_review");
        let agreed = decide_due("month_end", None, period, CivilDate::parse("2026-11-30"));
        assert_eq!(agreed.state, "known");
        assert_eq!(agreed.date.unwrap().iso(), "2026-11-30");
    }
}
