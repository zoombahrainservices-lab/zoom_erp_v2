use rust_decimal::Decimal;
use sqlx::PgPool;
use uuid::Uuid;

use crate::access::RowFilter;
use crate::money::{self, format_bhd, parse_amount};

#[derive(Debug)]
pub enum LedgerError {
    NotFound,
    Unavailable,
    Validation(&'static str, &'static str),
    Conflict(&'static str, &'static str),
    Field {
        conflict: bool,
        code: &'static str,
        message: &'static str,
        field: String,
    },
}

#[derive(Debug, Clone)]
pub struct Settings {
    pub configured: bool,
    pub currency_code: String,
    pub decimal_places: i32,
}

#[derive(Debug, Clone)]
pub struct Period {
    pub id: Uuid,
    pub name: String,
    pub starts_on: String,
    pub ends_on: String,
    pub state: String,
}

#[derive(Debug, Clone)]
pub struct Account {
    pub id: Uuid,
    pub code: String,
    pub name: String,
    pub account_type: String,
    pub reporting_category: String,
    pub active: bool,
    pub cash_equivalent: bool,
    pub archived: bool,
}

#[derive(Debug, Clone)]
pub struct JournalLineInput {
    pub account_id: Uuid,
    pub description: String,
    pub debit: String,
    pub credit: String,
}

#[derive(Debug, Clone)]
pub struct JournalDraft {
    pub vertical_id: Option<Uuid>,
    pub group_numbering: bool,
    pub accounting_date: Option<String>,
    pub description: String,
    pub reference: Option<String>,
    pub lines: Vec<JournalLineInput>,
}

#[derive(Debug, Clone)]
pub struct JournalLine {
    pub id: Uuid,
    pub account_id: Uuid,
    pub account_code: String,
    pub account_name: String,
    pub account_active: bool,
    pub description: String,
    pub debit: String,
    pub credit: String,
}

#[derive(Debug, Clone)]
pub struct Journal {
    pub id: Uuid,
    pub vertical_id: Option<Uuid>,
    pub vertical_code: Option<String>,
    pub vertical_name: Option<String>,
    pub accounting_date: Option<String>,
    pub description: String,
    pub reference: Option<String>,
    pub state: String,
    pub version: i64,
    pub posted_number: Option<i64>,
    pub business_reference: Option<String>,
    pub reversal_of_journal_id: Option<Uuid>,
    pub reversed_by_journal_id: Option<Uuid>,
    pub reversal_reason: Option<String>,
    pub debit_total: String,
    pub credit_total: String,
    pub settlement_document_kind: Option<String>,
    pub settlement_document_id: Option<Uuid>,
    pub lines: Vec<JournalLine>,
}

#[derive(Debug, Clone)]
pub struct JournalSummary {
    pub id: Uuid,
    pub vertical_id: Option<Uuid>,
    pub accounting_date: Option<String>,
    pub description: String,
    pub state: String,
    pub posted_number: Option<i64>,
    pub business_reference: Option<String>,
}

pub async fn settings(pool: &PgPool, company_id: Uuid) -> Result<Settings, LedgerError> {
    let row = sqlx::query_as::<_, (String, i32)>(
        "SELECT currency_code, decimal_places::integer FROM accounting_settings WHERE company_id = $1",
    )
    .bind(company_id)
    .fetch_optional(pool)
    .await
    .map_err(database)?;
    Ok(match row {
        Some((currency_code, decimal_places)) => Settings {
            configured: true,
            currency_code,
            decimal_places,
        },
        None => Settings {
            configured: false,
            currency_code: String::new(),
            decimal_places: 3,
        },
    })
}

pub async fn configure_bhd(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
) -> Result<Settings, LedgerError> {
    let mut tx = pool.begin().await.map_err(database)?;
    let inserted = sqlx::query(
        "INSERT INTO accounting_settings (company_id, currency_code, decimal_places, created_by)
         VALUES ($1, 'BHD', 3, $2)
         ON CONFLICT (company_id) DO NOTHING",
    )
    .bind(company_id)
    .bind(actor)
    .execute(&mut *tx)
    .await
    .map_err(database)?;
    if inserted.rows_affected() == 0 {
        return Err(LedgerError::Conflict(
            "settings_exist",
            "Accounting settings already exist for this company.",
        ));
    }
    record(
        &mut tx,
        "accounting_settings_created",
        actor,
        company_id,
        None,
        "BHD settings created",
    )
    .await?;
    tx.commit().await.map_err(database)?;
    settings(pool, company_id).await
}

pub async fn periods(pool: &PgPool, company_id: Uuid) -> Result<Vec<Period>, LedgerError> {
    sqlx::query_as::<_, (Uuid, String, String, String, String)>(
        "SELECT id, name, starts_on::text, ends_on::text, state
         FROM fiscal_periods
         WHERE company_id = $1
         ORDER BY starts_on, id",
    )
    .bind(company_id)
    .fetch_all(pool)
    .await
    .map_err(database)
    .map(|rows| {
        rows.into_iter()
            .map(|(id, name, starts_on, ends_on, state)| Period {
                id,
                name,
                starts_on,
                ends_on,
                state,
            })
            .collect()
    })
}

pub async fn create_period(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    name: &str,
    starts_on: &str,
    ends_on: &str,
) -> Result<Period, LedgerError> {
    let name = clean_text(name, 1, 80, "period_name")?;
    let starts_on = parse_date(starts_on)?;
    let ends_on = parse_date(ends_on)?;
    if ends_on < starts_on {
        return Err(LedgerError::Validation(
            "period_dates",
            "The period end date must be on or after the start date.",
        ));
    }
    let mut tx = pool.begin().await.map_err(database)?;
    require_settings(&mut tx, company_id).await?;
    let row = sqlx::query_as::<_, (Uuid, String, String, String, String)>(
        "INSERT INTO fiscal_periods (company_id, name, starts_on, ends_on)
         VALUES ($1, $2, $3::date, $4::date)
         RETURNING id, name, starts_on::text, ends_on::text, state",
    )
    .bind(company_id)
    .bind(&name)
    .bind(&starts_on)
    .bind(&ends_on)
    .fetch_one(&mut *tx)
    .await
    .map_err(database)?;
    record(
        &mut tx,
        "fiscal_period_created",
        actor,
        company_id,
        None,
        "fiscal period created",
    )
    .await?;
    tx.commit().await.map_err(database)?;
    Ok(Period {
        id: row.0,
        name: row.1,
        starts_on: row.2,
        ends_on: row.3,
        state: row.4,
    })
}

pub async fn close_period(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    period_id: Uuid,
) -> Result<Period, LedgerError> {
    let mut tx = pool.begin().await.map_err(database)?;
    let updated = sqlx::query(
        "UPDATE fiscal_periods
         SET state = 'closed', closed_at = now(), closed_by = $3
         WHERE id = $1 AND company_id = $2 AND state = 'open'",
    )
    .bind(period_id)
    .bind(company_id)
    .bind(actor)
    .execute(&mut *tx)
    .await
    .map_err(database)?;
    if updated.rows_affected() == 0 {
        return Err(LedgerError::NotFound);
    }
    record(
        &mut tx,
        "fiscal_period_closed",
        actor,
        company_id,
        None,
        "fiscal period closed",
    )
    .await?;
    tx.commit().await.map_err(database)?;
    periods(pool, company_id)
        .await?
        .into_iter()
        .find(|period| period.id == period_id)
        .ok_or(LedgerError::NotFound)
}

pub async fn accounts(pool: &PgPool, company_id: Uuid) -> Result<Vec<Account>, LedgerError> {
    let rows = sqlx::query_as::<_, (Uuid, String, String, String, String, bool, bool, bool)>(
        "SELECT id, code, name, account_type, reporting_category, active, is_cash_equivalent,
                (archived_at IS NOT NULL)
         FROM accounting_accounts
         WHERE company_id = $1
         ORDER BY lower(code), id",
    )
    .bind(company_id)
    .fetch_all(pool)
    .await
    .map_err(database)?;
    Ok(rows
        .into_iter()
        .map(
            |(
                id,
                code,
                name,
                account_type,
                reporting_category,
                active,
                cash_equivalent,
                archived,
            )| Account {
                id,
                code,
                name,
                account_type,
                reporting_category,
                active,
                cash_equivalent,
                archived,
            },
        )
        .collect())
}

pub async fn create_account(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    code: &str,
    name: &str,
    account_type: &str,
    reporting_category: &str,
) -> Result<Account, LedgerError> {
    let code = clean_code(code)?;
    let name = clean_text(name, 1, 120, "account_name")?;
    validate_classification(account_type, reporting_category)?;
    let mut tx = pool.begin().await.map_err(database)?;
    let row = sqlx::query_as::<_, (Uuid, String, String, String, String, bool, bool, bool)>(
        "INSERT INTO accounting_accounts
            (company_id, code, name, account_type, reporting_category)
         VALUES ($1, $2, $3, $4, $5)
         RETURNING id, code, name, account_type, reporting_category, active, is_cash_equivalent,
                   (archived_at IS NOT NULL)",
    )
    .bind(company_id)
    .bind(&code)
    .bind(&name)
    .bind(account_type)
    .bind(reporting_category)
    .fetch_one(&mut *tx)
    .await
    .map_err(database)?;
    record(
        &mut tx,
        "account_created",
        actor,
        company_id,
        None,
        "account created",
    )
    .await?;
    tx.commit().await.map_err(database)?;
    Ok(account_from_row(row))
}

pub async fn create_starter_chart(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
) -> Result<Vec<Account>, LedgerError> {
    const STARTER: &[(&str, &str, &str, &str)] = &[
        ("1000", "Cash", "asset", "asset"),
        ("2000", "Accounts Payable", "liability", "liability"),
        ("3000", "Owner Capital", "equity", "equity"),
        ("4000", "Sales Revenue", "income", "revenue"),
        ("5000", "Cost of Sales", "expense", "cost_of_sales"),
        ("6000", "Operating Expenses", "expense", "operating_expense"),
        ("7000", "Other Income", "income", "other_income"),
        ("7100", "Other Expenses", "expense", "other_expense"),
    ];
    let mut tx = pool.begin().await.map_err(database)?;
    let existing: i64 = sqlx::query_scalar(
        "SELECT COUNT(*)::bigint FROM accounting_accounts WHERE company_id = $1",
    )
    .bind(company_id)
    .fetch_one(&mut *tx)
    .await
    .map_err(database)?;
    if existing > 0 {
        return Err(LedgerError::Conflict(
            "accounts_exist",
            "The starter chart can only be added to a company with no accounts.",
        ));
    }
    for (code, name, account_type, category) in STARTER {
        sqlx::query(
            "INSERT INTO accounting_accounts
                (company_id, code, name, account_type, reporting_category, is_cash_equivalent)
             VALUES ($1, $2, $3, $4, $5, $6)",
        )
        .bind(company_id)
        .bind(*code)
        .bind(*name)
        .bind(*account_type)
        .bind(*category)
        .bind(*code == "1000")
        .execute(&mut *tx)
        .await
        .map_err(database)?;
    }
    record(
        &mut tx,
        "starter_chart_created",
        actor,
        company_id,
        None,
        "starter chart created",
    )
    .await?;
    tx.commit().await.map_err(database)?;
    accounts(pool, company_id).await
}

pub async fn update_account(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    account_id: Uuid,
    name: &str,
    active: bool,
) -> Result<Account, LedgerError> {
    let name = clean_text(name, 1, 120, "account_name")?;
    let mut tx = pool.begin().await.map_err(database)?;
    let row = sqlx::query_as::<_, (Uuid, String, String, String, String, bool, bool, bool)>(
        "UPDATE accounting_accounts
         SET name = $3, active = $4, updated_at = now()
         WHERE id = $1 AND company_id = $2
         RETURNING id, code, name, account_type, reporting_category, active, is_cash_equivalent,
                   (archived_at IS NOT NULL)",
    )
    .bind(account_id)
    .bind(company_id)
    .bind(&name)
    .bind(active)
    .fetch_optional(&mut *tx)
    .await
    .map_err(database)?;
    let Some(row) = row else {
        return Err(LedgerError::NotFound);
    };
    record(
        &mut tx,
        "account_updated",
        actor,
        company_id,
        None,
        "account updated",
    )
    .await?;
    tx.commit().await.map_err(database)?;
    Ok(account_from_row(row))
}

pub async fn create_journal(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    draft: &JournalDraft,
) -> Result<Journal, LedgerError> {
    let mut tx = pool.begin().await.map_err(database)?;
    let journal_id = sqlx::query_scalar(
        "INSERT INTO journals (company_id, created_by, vertical_id) VALUES ($1, $2, $3) RETURNING id",
    )
    .bind(company_id)
    .bind(actor)
    .bind(draft.vertical_id)
    .fetch_one(&mut *tx)
    .await
    .map_err(database)?;
    write_draft(&mut tx, company_id, journal_id, 1, draft).await?;
    record(
        &mut tx,
        "journal_saved",
        actor,
        company_id,
        Some(journal_id),
        "draft created",
    )
    .await?;
    let journal = load_journal(&mut tx, company_id, journal_id).await?;
    tx.commit().await.map_err(database)?;
    Ok(journal)
}

pub async fn update_journal(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    journal_id: Uuid,
    version: i64,
    draft: &JournalDraft,
) -> Result<Journal, LedgerError> {
    let mut tx = pool.begin().await.map_err(database)?;
    write_draft(&mut tx, company_id, journal_id, version, draft).await?;
    record(
        &mut tx,
        "journal_saved",
        actor,
        company_id,
        Some(journal_id),
        "draft updated",
    )
    .await?;
    let journal = load_journal(&mut tx, company_id, journal_id).await?;
    tx.commit().await.map_err(database)?;
    Ok(journal)
}

pub async fn cancel_journal(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    journal_id: Uuid,
    version: i64,
) -> Result<Journal, LedgerError> {
    let mut tx = pool.begin().await.map_err(database)?;
    let updated = sqlx::query(
        "UPDATE journals
         SET state = 'cancelled',
             cancelled_at = now(),
             cancelled_by = $4,
             version = version + 1,
             updated_at = now()
         WHERE id = $1 AND company_id = $2 AND state = 'draft' AND version = $3",
    )
    .bind(journal_id)
    .bind(company_id)
    .bind(version)
    .bind(actor)
    .execute(&mut *tx)
    .await
    .map_err(database)?;
    if updated.rows_affected() == 0 {
        return Err(draft_miss(&mut tx, company_id, journal_id).await);
    }
    record(
        &mut tx,
        "journal_cancelled",
        actor,
        company_id,
        Some(journal_id),
        "draft cancelled",
    )
    .await?;
    let journal = load_journal(&mut tx, company_id, journal_id).await?;
    tx.commit().await.map_err(database)?;
    Ok(journal)
}

#[allow(clippy::too_many_arguments)]
pub async fn list_journals(
    pool: &PgPool,
    company_id: Uuid,
    state: Option<&str>,
    from: Option<&str>,
    to: Option<&str>,
    cursor: Option<&str>,
    limit: i64,
    filter: &RowFilter,
) -> Result<(Vec<JournalSummary>, Option<String>), LedgerError> {
    let state = match state {
        Some(value) if matches!(value, "draft" | "posted" | "cancelled") => Some(value.to_owned()),
        Some(_) => {
            return Err(LedgerError::Validation(
                "journal_state",
                "State must be draft, posted, or cancelled.",
            ));
        }
        None => None,
    };
    let from = match from {
        Some(value) => Some(parse_date(value)?),
        None => None,
    };
    let to = match to {
        Some(value) => Some(parse_date(value)?),
        None => None,
    };
    let (cursor_time, cursor_id) = match cursor {
        Some(value) => decode_cursor(value)?,
        None => (None, None),
    };
    let limit = limit.clamp(1, 100);
    let rows = sqlx::query_as::<
        _,
        (
            Uuid,
            Option<String>,
            String,
            String,
            Option<i64>,
            String,
            Option<Uuid>,
            Option<String>,
        ),
    >(
        "SELECT id, accounting_date::text, description, state, posted_number, created_at::text,
                vertical_id, business_reference
         FROM journals
         WHERE company_id = $1
           AND ($2::text IS NULL OR state = $2)
           AND ($3::date IS NULL OR accounting_date >= $3::date)
           AND ($4::date IS NULL OR accounting_date <= $4::date)
           AND (
                $5::date IS NULL
                OR (COALESCE(accounting_date, 'infinity'::date), id) < ($5::date, $6::uuid)
           )
           AND ($8::uuid[] IS NULL OR vertical_id = ANY($8::uuid[]) OR ($9::boolean AND vertical_id IS NULL))
         ORDER BY COALESCE(accounting_date, 'infinity'::date) DESC, id DESC
         LIMIT $7",
    )
    .bind(company_id)
    .bind(state)
    .bind(from)
    .bind(to)
    .bind(cursor_time)
    .bind(cursor_id)
    .bind(limit)
    .bind(filter.ids.clone())
    .bind(filter.unassigned)
    .fetch_all(pool)
    .await
    .map_err(database)?;
    let next = if rows.len() as i64 == limit {
        // Newest accounting date first. Undated drafts sort above every date.
        rows.last().map(|row| {
            let date = row.1.as_deref().unwrap_or("infinity");
            format!("{date}|{}", row.0)
        })
    } else {
        None
    };
    let summaries = rows
        .into_iter()
        .map(
            |(
                id,
                accounting_date,
                description,
                state,
                posted_number,
                _created_at,
                vertical_id,
                business_reference,
            )| {
                JournalSummary {
                    id,
                    vertical_id,
                    accounting_date,
                    description,
                    state,
                    posted_number,
                    business_reference,
                }
            },
        )
        .collect();
    Ok((summaries, next))
}

pub async fn journal(
    pool: &PgPool,
    company_id: Uuid,
    journal_id: Uuid,
) -> Result<Journal, LedgerError> {
    let mut connection = pool.acquire().await.map_err(database)?;
    load_journal(&mut connection, company_id, journal_id).await
}

pub async fn journal_vertical(
    pool: &PgPool,
    company_id: Uuid,
    journal_id: Uuid,
) -> Result<Option<Uuid>, LedgerError> {
    sqlx::query_scalar::<_, Option<Uuid>>(
        "SELECT vertical_id FROM journals WHERE id = $1 AND company_id = $2",
    )
    .bind(journal_id)
    .bind(company_id)
    .fetch_optional(pool)
    .await
    .map_err(database)?
    .ok_or(LedgerError::NotFound)
}

pub async fn post_journal(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    journal_id: Uuid,
    version: i64,
    idempotency_key: &str,
) -> Result<Journal, LedgerError> {
    validate_key(idempotency_key)?;
    let mut tx = pool.begin().await.map_err(database)?;
    let posted = sqlx::query_scalar::<_, Uuid>(
        "SELECT journal_id FROM post_journal_as_session($1, $2, $3, $4, $5)",
    )
    .bind(company_id)
    .bind(journal_id)
    .bind(actor)
    .bind(idempotency_key)
    .bind(version)
    .fetch_one(&mut *tx)
    .await
    .map_err(database)?;
    let journal = load_journal(&mut tx, company_id, posted).await?;
    tx.commit().await.map_err(database)?;
    Ok(journal)
}

pub async fn reverse_journal(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    journal_id: Uuid,
    idempotency_key: &str,
    accounting_date: &str,
    reason: &str,
) -> Result<Journal, LedgerError> {
    validate_key(idempotency_key)?;
    let accounting_date = parse_date(accounting_date)?;
    let reason = clean_text(reason, 1, 200, "reversal_reason")?;
    let mut tx = pool.begin().await.map_err(database)?;
    let reversal = sqlx::query_scalar::<_, Uuid>(
        "SELECT journal_id FROM reverse_journal_as_session($1, $2, $3, $4, $5::date, $6)",
    )
    .bind(company_id)
    .bind(journal_id)
    .bind(actor)
    .bind(idempotency_key)
    .bind(&accounting_date)
    .bind(&reason)
    .fetch_one(&mut *tx)
    .await
    .map_err(database)?;
    let journal = load_journal(&mut tx, company_id, reversal).await?;
    tx.commit().await.map_err(database)?;
    Ok(journal)
}

async fn write_draft(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    journal_id: Uuid,
    version: i64,
    draft: &JournalDraft,
) -> Result<(), LedgerError> {
    if draft.lines.len() > 40 {
        return Err(LedgerError::Validation(
            "too_many_lines",
            "A journal can contain at most 40 lines.",
        ));
    }
    let description = bounded(&draft.description, 0, 200, "description")?;
    let reference = match &draft.reference {
        Some(value) if !value.trim().is_empty() => Some(bounded(value, 1, 40, "reference")?),
        _ => None,
    };
    let accounting_date = match &draft.accounting_date {
        Some(value) if !value.trim().is_empty() => Some(parse_date(value)?),
        _ => None,
    };
    let prepared = prepare_lines(&draft.lines)?;
    if draft.group_numbering && draft.vertical_id.is_some() {
        return Err(LedgerError::Validation(
            "numbering_context_conflict",
            "A reference belongs to one vertical or to the group, not both.",
        ));
    }
    let updated = sqlx::query(
        "UPDATE journals
         SET accounting_date = $4::date,
             description = $5,
             reference = $6,
             vertical_id = $7,
             group_numbering = $8,
             version = version + 1,
             updated_at = now()
         WHERE id = $1 AND company_id = $2 AND state = 'draft' AND version = $3",
    )
    .bind(journal_id)
    .bind(company_id)
    .bind(version)
    .bind(accounting_date)
    .bind(description)
    .bind(reference)
    .bind(draft.vertical_id)
    .bind(draft.group_numbering)
    .execute(&mut **tx)
    .await
    .map_err(database)?;
    if updated.rows_affected() == 0 {
        return Err(draft_miss(tx, company_id, journal_id).await);
    }
    sqlx::query("DELETE FROM journal_lines WHERE journal_id = $1")
        .bind(journal_id)
        .execute(&mut **tx)
        .await
        .map_err(database)?;
    for (index, line) in prepared.into_iter().enumerate() {
        let owned = sqlx::query_scalar::<_, i64>(
            "SELECT COUNT(*)::bigint FROM accounting_accounts
             WHERE id = $1 AND company_id = $2 AND active",
        )
        .bind(line.account_id)
        .bind(company_id)
        .fetch_one(&mut **tx)
        .await
        .map_err(database)?;
        if owned != 1 {
            let exists = sqlx::query_scalar::<_, i64>(
                "SELECT COUNT(*)::bigint FROM accounting_accounts WHERE id = $1 AND company_id = $2",
            )
            .bind(line.account_id)
            .bind(company_id)
            .fetch_one(&mut **tx)
            .await
            .map_err(database)?;
            if exists == 1 {
                return Err(LedgerError::Validation(
                    "inactive_account",
                    "Inactive accounts cannot be used on a new journal line.",
                ));
            }
            return Err(LedgerError::Validation(
                "cross_company_account",
                "Every account must belong to this company.",
            ));
        }
        sqlx::query(
            "INSERT INTO journal_lines
                (journal_id, line_number, account_id, description, debit, credit)
             VALUES ($1, $2, $3, $4, $5::numeric, $6::numeric)",
        )
        .bind(journal_id)
        .bind((index + 1) as i32)
        .bind(line.account_id)
        .bind(line.description)
        .bind(format_bhd(line.debit))
        .bind(format_bhd(line.credit))
        .execute(&mut **tx)
        .await
        .map_err(database)?;
    }
    Ok(())
}

struct PreparedLine {
    account_id: Uuid,
    description: String,
    debit: Decimal,
    credit: Decimal,
}

fn prepare_lines(lines: &[JournalLineInput]) -> Result<Vec<PreparedLine>, LedgerError> {
    let mut prepared = Vec::with_capacity(lines.len());
    for line in lines {
        let debit = parse_amount(&line.debit).map_err(amount_error)?;
        let credit = parse_amount(&line.credit).map_err(amount_error)?;
        if debit > Decimal::ZERO && credit > Decimal::ZERO {
            return Err(LedgerError::Validation(
                "line_both_sides",
                "A line cannot have both a debit and a credit.",
            ));
        }
        prepared.push(PreparedLine {
            account_id: line.account_id,
            description: bounded(&line.description, 0, 200, "line_description")?,
            debit,
            credit,
        });
    }
    Ok(prepared)
}

async fn load_journal(
    connection: &mut sqlx::PgConnection,
    company_id: Uuid,
    journal_id: Uuid,
) -> Result<Journal, LedgerError> {
    let header = sqlx::query_as::<_, HeaderRow>(
        "SELECT journals.id, journals.vertical_id, verticals.code AS vertical_code,
                verticals.name AS vertical_name, journals.accounting_date::text AS accounting_date,
                journals.description, journals.reference, journals.state, journals.version,
                journals.posted_number, journals.business_reference, journals.reversal_of_journal_id, journals.reversal_reason
         FROM journals
         LEFT JOIN business_verticals verticals ON verticals.id = journals.vertical_id
         WHERE journals.id = $1 AND journals.company_id = $2",
    )
    .bind(journal_id)
    .bind(company_id)
    .fetch_optional(&mut *connection)
    .await
    .map_err(database)?;
    let Some(header) = header else {
        return Err(LedgerError::NotFound);
    };
    let lines = sqlx::query_as::<_, LineRow>(
        "SELECT journal_lines.id, journal_lines.account_id,
                accounting_accounts.code AS account_code,
                accounting_accounts.name AS account_name,
                accounting_accounts.active AS account_active,
                journal_lines.description,
                journal_lines.debit::text AS debit,
                journal_lines.credit::text AS credit
         FROM journal_lines
         JOIN accounting_accounts ON accounting_accounts.id = journal_lines.account_id
         WHERE journal_lines.journal_id = $1
         ORDER BY journal_lines.line_number",
    )
    .bind(journal_id)
    .fetch_all(&mut *connection)
    .await
    .map_err(database)?;
    let reversed_by = sqlx::query_scalar::<_, Uuid>(
        "SELECT id FROM journals
         WHERE reversal_of_journal_id = $1 AND state = 'posted'
         LIMIT 1",
    )
    .bind(journal_id)
    .fetch_optional(&mut *connection)
    .await
    .map_err(database)?;
    let owner = sqlx::query_as::<_, (String, Uuid)>(
        "SELECT document_kind, document_id FROM settlement_journal_owner($1)",
    )
    .bind(journal_id)
    .fetch_optional(&mut *connection)
    .await
    .map_err(database)?;
    let mut debit_total = Decimal::ZERO;
    let mut credit_total = Decimal::ZERO;
    let lines = lines
        .into_iter()
        .map(|line| {
            let debit = parse_amount(&line.debit).unwrap_or(Decimal::ZERO);
            let credit = parse_amount(&line.credit).unwrap_or(Decimal::ZERO);
            debit_total += debit;
            credit_total += credit;
            JournalLine {
                id: line.id,
                account_id: line.account_id,
                account_code: line.account_code,
                account_name: line.account_name,
                account_active: line.account_active,
                description: line.description,
                debit: format_bhd(debit),
                credit: format_bhd(credit),
            }
        })
        .collect();
    Ok(Journal {
        id: header.id,
        vertical_id: header.vertical_id,
        vertical_code: header.vertical_code,
        vertical_name: header.vertical_name,
        accounting_date: header.accounting_date,
        description: header.description,
        reference: header.reference,
        state: header.state,
        version: header.version,
        posted_number: header.posted_number,
        business_reference: header.business_reference,
        reversal_of_journal_id: header.reversal_of_journal_id,
        reversed_by_journal_id: reversed_by,
        reversal_reason: header.reversal_reason,
        debit_total: format_bhd(debit_total),
        credit_total: format_bhd(credit_total),
        settlement_document_kind: owner.as_ref().map(|row| row.0.clone()),
        settlement_document_id: owner.as_ref().map(|row| row.1),
        lines,
    })
}

#[derive(sqlx::FromRow)]
struct HeaderRow {
    id: Uuid,
    vertical_id: Option<Uuid>,
    vertical_code: Option<String>,
    vertical_name: Option<String>,
    accounting_date: Option<String>,
    description: String,
    reference: Option<String>,
    state: String,
    version: i64,
    posted_number: Option<i64>,
    business_reference: Option<String>,
    reversal_of_journal_id: Option<Uuid>,
    reversal_reason: Option<String>,
}

#[derive(sqlx::FromRow)]
struct LineRow {
    id: Uuid,
    account_id: Uuid,
    account_code: String,
    account_name: String,
    account_active: bool,
    description: String,
    debit: String,
    credit: String,
}

async fn require_settings(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
) -> Result<(), LedgerError> {
    let exists: bool = sqlx::query_scalar(
        "SELECT EXISTS (SELECT 1 FROM accounting_settings WHERE company_id = $1)",
    )
    .bind(company_id)
    .fetch_one(&mut **tx)
    .await
    .map_err(database)?;
    if exists {
        Ok(())
    } else {
        Err(LedgerError::Validation(
            "settings_required",
            "Choose BHD accounting settings before adding a fiscal period.",
        ))
    }
}

async fn draft_miss(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    journal_id: Uuid,
) -> LedgerError {
    let state = sqlx::query_scalar::<_, String>(
        "SELECT state FROM journals WHERE id = $1 AND company_id = $2",
    )
    .bind(journal_id)
    .bind(company_id)
    .fetch_optional(&mut **tx)
    .await
    .ok()
    .flatten();
    match state.as_deref() {
        Some("draft") => LedgerError::Conflict(
            "stale_version",
            "This draft was saved somewhere else. Review it before trying again.",
        ),
        Some(_) => {
            LedgerError::Conflict("journal_not_draft", "Only a draft journal can be changed.")
        }
        None => LedgerError::NotFound,
    }
}

async fn record(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    event_type: &str,
    actor: Uuid,
    company_id: Uuid,
    journal_id: Option<Uuid>,
    detail: &str,
) -> Result<(), LedgerError> {
    sqlx::query(
        "INSERT INTO security_audit_events
            (event_type, outcome, actor_user_id, company_id, journal_id, detail)
         VALUES ($1, 'success', $2, $3, $4, $5)",
    )
    .bind(event_type)
    .bind(actor)
    .bind(company_id)
    .bind(journal_id)
    .bind(detail)
    .execute(&mut **tx)
    .await
    .map_err(database)?;
    Ok(())
}

fn account_from_row(row: (Uuid, String, String, String, String, bool, bool, bool)) -> Account {
    Account {
        id: row.0,
        code: row.1,
        name: row.2,
        account_type: row.3,
        reporting_category: row.4,
        active: row.5,
        cash_equivalent: row.6,
        archived: row.7,
    }
}

fn validate_classification(account_type: &str, category: &str) -> Result<(), LedgerError> {
    let valid = matches!(
        (account_type, category),
        ("asset", "asset")
            | ("liability", "liability")
            | ("equity", "equity")
            | ("income", "revenue")
            | ("income", "other_income")
            | ("expense", "cost_of_sales")
            | ("expense", "operating_expense")
            | ("expense", "other_expense")
            | ("expense", "finance_cost")
            | ("expense", "income_tax")
            | ("asset", "inventory")
    );
    if valid {
        Ok(())
    } else {
        Err(LedgerError::Validation(
            "account_classification",
            "The account type and reporting category do not match.",
        ))
    }
}

fn clean_code(input: &str) -> Result<String, LedgerError> {
    let value = input.trim();
    if (1..=20).contains(&value.chars().count())
        && value
            .chars()
            .all(|character| character.is_ascii_alphanumeric() || character == '-')
    {
        Ok(value.to_owned())
    } else {
        Err(LedgerError::Validation(
            "account_code",
            "Account codes must be 1-20 letters, digits, or hyphens.",
        ))
    }
}

fn clean_text(
    input: &str,
    min: usize,
    max: usize,
    code: &'static str,
) -> Result<String, LedgerError> {
    bounded(input.trim(), min, max, code)
}

fn bounded(input: &str, min: usize, max: usize, code: &'static str) -> Result<String, LedgerError> {
    let length = input.chars().count();
    if (min..=max).contains(&length) {
        Ok(input.to_owned())
    } else {
        Err(LedgerError::Validation(
            code,
            "A text field is missing or too long.",
        ))
    }
}

pub(crate) fn parse_date(input: &str) -> Result<String, LedgerError> {
    let parts: Vec<&str> = input.trim().split('-').collect();
    if parts.len() != 3 || parts[0].len() != 4 || parts[1].len() != 2 || parts[2].len() != 2 {
        return Err(LedgerError::Validation(
            "accounting_date",
            "Dates must use YYYY-MM-DD.",
        ));
    }
    let year: i32 = parts[0].parse().unwrap_or(0);
    let month: u32 = parts[1].parse().unwrap_or(0);
    let day: u32 = parts[2].parse().unwrap_or(0);
    let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0);
    let max_day = match month {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        4 | 6 | 9 | 11 => 30,
        2 if leap => 29,
        2 => 28,
        _ => 0,
    };
    if !(1900..=2200).contains(&year) || day == 0 || day > max_day {
        return Err(LedgerError::Validation(
            "accounting_date",
            "The accounting date is not a real date.",
        ));
    }
    Ok(format!("{year:04}-{month:02}-{day:02}"))
}

pub(crate) fn validate_key(key: &str) -> Result<(), LedgerError> {
    if (8..=80).contains(&key.len())
        && key.chars().all(|character| {
            character.is_ascii_alphanumeric() || character == '_' || character == '-'
        })
    {
        Ok(())
    } else {
        Err(LedgerError::Validation(
            "invalid_idempotency_key",
            "The idempotency key must be 8-80 letters, digits, underscores, or hyphens.",
        ))
    }
}

fn decode_cursor(cursor: &str) -> Result<(Option<String>, Option<Uuid>), LedgerError> {
    let Some((time, id)) = cursor.split_once('|') else {
        return Err(LedgerError::Validation(
            "invalid_cursor",
            "The page cursor is not valid.",
        ));
    };
    let id = Uuid::parse_str(id)
        .map_err(|_| LedgerError::Validation("invalid_cursor", "The page cursor is not valid."))?;
    Ok((Some(time.to_owned()), Some(id)))
}

fn amount_error(error: money::AmountError) -> LedgerError {
    match error {
        money::AmountError::Scale => LedgerError::Validation(
            "amount_scale",
            "BHD amounts cannot use more than three decimal places.",
        ),
        money::AmountError::Range => {
            LedgerError::Validation("amount_range", "The amount is outside the supported range.")
        }
        money::AmountError::Invalid => LedgerError::Validation(
            "amount_invalid",
            "Enter a non-negative decimal amount such as 100.000.",
        ),
    }
}

pub(crate) fn database(error: sqlx::Error) -> LedgerError {
    if let Some(database) = error.as_database_error() {
        if database.code().as_deref() == Some("23505") {
            let constraint = database.constraint().unwrap_or("");
            if constraint.contains("one_opening") {
                return LedgerError::Conflict(
                    "opening_already_posted",
                    "This account already has an opening balance. Reverse it before posting another.",
                );
            }
            if constraint.contains("idempotency") {
                return LedgerError::Conflict(
                    "idempotency_conflict",
                    "This idempotency key was already used for a different request.",
                );
            }
            if constraint == "control_accounts_company_id_account_id_key" {
                return LedgerError::Field {
                    conflict: true,
                    code: "control_account_taken",
                    message: "That account is already used for another control role. Choose a different Accounts payable account.",
                    field: "payable".to_owned(),
                };
            }
            if constraint == "accounting_accounts_code_key" {
                return LedgerError::Field {
                    conflict: true,
                    code: "account_code",
                    message: "That account code is already used. Choose another code for this bank.",
                    field: "account_code".to_owned(),
                };
            }
            if constraint.contains("supplier_number")
                || constraint == "supplier_bills_posted_reference_check"
            {
                return LedgerError::Field {
                    conflict: constraint.contains("supplier_number"),
                    code: if constraint.contains("supplier_number") {
                        "duplicate_supplier_document"
                    } else {
                        "supplier_document_number"
                    },
                    message: if constraint.contains("supplier_number") {
                        "This supplier invoice reference is already posted."
                    } else {
                        "Enter the supplier’s invoice reference."
                    },
                    field: "supplier_document_number".to_owned(),
                };
            }
            return LedgerError::Conflict("already_exists", "That record already exists.");
        }
        return match database.message() {
            "period_overlap" => LedgerError::Conflict(
                "period_overlap",
                "Fiscal periods in one company cannot overlap.",
            ),
            "period_boundaries_locked" => LedgerError::Conflict(
                "period_boundaries_locked",
                "A period that contains a posted journal cannot change its dates.",
            ),
            "currency_immutable" => LedgerError::Conflict(
                "currency_immutable",
                "The accounting currency cannot be changed.",
            ),
            "account_referenced" => LedgerError::Conflict(
                "account_referenced",
                "An account used on a journal cannot be deleted.",
            ),
            "account_classification_locked" => LedgerError::Conflict(
                "account_classification_locked",
                "A posted account cannot change type or reporting category.",
            ),
            "account_code_immutable" => LedgerError::Conflict(
                "account_code_immutable",
                "An account code cannot be changed.",
            ),
            "posted_journal_immutable" => LedgerError::Conflict(
                "posted_journal_immutable",
                "Posted journal content cannot be changed or deleted.",
            ),
            "cross_company_account" => LedgerError::Validation(
                "cross_company_account",
                "Every account must belong to this company.",
            ),
            "inactive_account" => LedgerError::Validation(
                "inactive_account",
                "Inactive accounts cannot receive a new posting.",
            ),
            "unbalanced_journal" => LedgerError::Validation(
                "unbalanced_journal",
                "A posted journal needs at least two lines and equal debit and credit totals.",
            ),
            "settings_required" => LedgerError::Validation(
                "settings_required",
                "Configure BHD settings before posting.",
            ),
            "journal_incomplete" => LedgerError::Validation(
                "journal_incomplete",
                "A posted journal needs a description and an accounting date.",
            ),
            "period_not_open" => LedgerError::Validation(
                "period_not_open",
                "The accounting date is not inside an open fiscal period.",
            ),
            "stale_version" => LedgerError::Conflict(
                "stale_version",
                "This draft was saved somewhere else. Review it before trying again.",
            ),
            "already_posted" => {
                LedgerError::Conflict("already_posted", "This journal is no longer a draft.")
            }
            "already_reversed" => LedgerError::Conflict(
                "already_reversed",
                "This journal already has a posted reversal.",
            ),
            "idempotency_conflict" => LedgerError::Conflict(
                "idempotency_conflict",
                "This idempotency key was already used for a different request.",
            ),
            "journal_not_posted" => LedgerError::Validation(
                "journal_not_posted",
                "Only a posted journal can be reversed.",
            ),
            "authentication_required" => {
                LedgerError::Validation("authentication_required", "Sign in again before posting.")
            }
            "forbidden" => {
                LedgerError::Validation("forbidden", "Your role does not allow this action.")
            }
            "not_found" => LedgerError::NotFound,
            "opening_one_side" => LedgerError::Validation(
                "opening_one_side",
                "An opening balance needs an amount on one side only.",
            ),
            "opening_equity_required" => LedgerError::Validation(
                "opening_equity_required",
                "Map an equity account as the opening-balance offset before posting an opening balance.",
            ),
            "opening_offset_account" => LedgerError::Validation(
                "opening_offset_account",
                "The opening-balance offset account cannot be the account being opened.",
            ),
            "control_account_type" => LedgerError::Validation(
                "control_account_type",
                "That account type does not match this control-account role.",
            ),
            "sequence_required" => LedgerError::Validation(
                "sequence_required",
                "Set a document number sequence before issuing that document.",
            ),
            "amount_invalid" => LedgerError::Validation(
                "amount_invalid",
                "Enter a non-negative decimal amount such as 100.000.",
            ),
            "invalid_idempotency_key" => LedgerError::Validation(
                "invalid_idempotency_key",
                "The idempotency key must be 8-80 letters, digits, underscores, or hyphens.",
            ),
            "reversal_reason_required" | "accounting_date_required" => LedgerError::Validation(
                "reversal_incomplete",
                "A reversal needs a reason and an accounting date.",
            ),
            "opening_double_count" => LedgerError::Conflict(
                "opening_double_count",
                "This control account already has either a party opening or an account opening. Reverse that opening before posting the other kind.",
            ),
            "supplier_credit_required" => LedgerError::Conflict(
                "supplier_credit_required",
                "A posted supplier bill stays in the books. Record a supplier credit or a supplier additional charge.",
            ),
            "expense_correction_unconfigured" => LedgerError::Conflict(
                "expense_correction_unconfigured",
                "A posted expense is reversed from the expense, which also reverses its exchange difference. The journal itself is not reversed from here.",
            ),
            "settlement_journal_owned" => LedgerError::Conflict(
                "settlement_journal_owned",
                "This journal belongs to a receipt, payment, or expense. Reverse that document so the cash journal and the exchange journal are reversed together.",
            ),
            "expense_not_posted" => LedgerError::Conflict(
                "expense_not_posted",
                "Only a posted expense can be reversed.",
            ),
            "bank_matched" => LedgerError::Conflict(
                "bank_matched",
                "This transaction is matched on a bank statement. Remove the match before reversing it.",
            ),
            "record_has_history" => LedgerError::Conflict(
                "record_has_history",
                "This record has history, so it was not deleted. Archive it instead.",
            ),
            "credit_exceeds_remaining" => LedgerError::Conflict(
                "credit_exceeds_remaining",
                "The correction is larger than the quantity or amount still available on that line.",
            ),
            "correction_before_source" => LedgerError::Validation(
                "correction_before_source",
                "The correction date cannot be before the original document date.",
            ),
            "correction_kind" | "correction_basis" => LedgerError::Validation(
                "correction_kind",
                "Choose a credit note or an additional charge, and correct each line by quantity or amount.",
            ),
            "source_not_posted" => LedgerError::Conflict(
                "source_not_posted",
                "Only a posted invoice or supplier bill can be corrected.",
            ),
            "duplicate_line" => LedgerError::Validation(
                "duplicate_line",
                "Correct each source line once in the same document.",
            ),
            "correction_text" => {
                LedgerError::Validation("correction_text", "Shorten the reference or description.")
            }
            "correction_reversed" => LedgerError::Conflict(
                "correction_reversed",
                "This correction has already been reversed.",
            ),
            "not_credit" => LedgerError::Validation(
                "not_credit",
                "Only a posted credit note can be allocated or refunded. An additional charge is collected, not refunded as a credit.",
            ),
            "allocation_exceeds_credit" | "refund_exceeds_credit" => LedgerError::Conflict(
                "refund_exceeds_credit",
                "That amount is larger than the unapplied credit or unused advance.",
            ),
            "refund_applied" => LedgerError::Conflict(
                "refund_applied",
                "Reverse the cash refund before reversing the credit or the original receipt or payment.",
            ),
            "refund_target" => LedgerError::Validation(
                "refund_target",
                "Each refund line settles either one credit note or one unused advance.",
            ),
            "refund_account" => LedgerError::Validation(
                "refund_account",
                "The selected credits and advances do not post to the same control account.",
            ),
            "reimbursement_unchanged" => LedgerError::Validation(
                "reimbursement_unchanged",
                "Employee reimbursements stay on their current payable. A supplier refund does not settle them.",
            ),
            "correction_locked" => LedgerError::Conflict(
                "correction_locked",
                "A posted correction cannot be edited. Reverse it in an open period.",
            ),
            "payable_required" | "employee_payable_required" => {
                LedgerError::Validation("payable_required", "Accounts payable is not set up.")
            }
            "not_supplier" => LedgerError::Field {
                conflict: false,
                code: "not_supplier",
                message: "Choose a supplier.",
                field: "organization_id".to_owned(),
            },
            "purchase_account" => LedgerError::Field {
                conflict: false,
                code: "purchase_account",
                message: "Choose an account that matches the classification.",
                field: "lines[0].account_id".to_owned(),
            },
            "input_vat_required" | "input_vat_account" => LedgerError::Validation(
                "input_vat_required",
                "Recoverable input VAT needs an input VAT asset account on the tax code.",
            ),
            "bill_not_draft" | "bill_post_required" => LedgerError::Conflict(
                "bill_not_draft",
                "Only a draft supplier bill can be changed or posted.",
            ),
            "expense_not_draft" | "expense_post_required" => LedgerError::Conflict(
                "expense_not_draft",
                "Only a draft expense can be changed or posted.",
            ),
            "payment_locked" | "payment_reversed" => LedgerError::Conflict(
                "payment_reversed",
                "This supplier payment can no longer be changed.",
            ),
            "payment_role" => LedgerError::Validation(
                "payment_role",
                "Choose accounts payable or employee reimbursements.",
            ),
            "opening_kind" => LedgerError::Validation(
                "opening_kind",
                "A party opening is either receivable or payable.",
            ),
            "credit_note_required" => LedgerError::Conflict(
                "credit_note_required",
                "A posted invoice stays in the books. Issue a customer credit note or an additional charge.",
            ),
            "quotation_locked" | "quotation_state" => LedgerError::Conflict(
                "quotation_locked",
                "This quotation can no longer be changed.",
            ),
            "quotation_not_convertible" => LedgerError::Conflict(
                "quotation_not_convertible",
                "Issue or accept the quotation before converting it.",
            ),
            "quotation_already_converted" => LedgerError::Conflict(
                "quotation_already_converted",
                "This quotation already became an invoice.",
            ),
            "invoice_not_draft" | "invoice_issue_required" => LedgerError::Conflict(
                "invoice_not_draft",
                "Only a draft invoice can be changed or issued.",
            ),
            "amounts_changed" => LedgerError::Conflict(
                "amounts_changed",
                "Save the draft again so the stored totals match the current tax codes.",
            ),
            "no_lines" => LedgerError::Validation("no_lines", "Add at least one line."),
            "control_account_requires_document" => LedgerError::Validation(
                "control_account_requires_document",
                "Receivables and payables control accounts change only through customer or supplier documents. Use an invoice, bill, receipt, payment, credit, additional charge, refund, or party opening balance.",
            ),
            "receivable_required" => LedgerError::Validation(
                "receivable_required",
                "Map an accounts receivable control account before issuing an invoice or posting a receipt.",
            ),
            "not_customer" | "inactive_customer" => {
                LedgerError::Validation("not_customer", "Choose an active customer.")
            }
            "contact_mismatch" => LedgerError::Validation(
                "contact_mismatch",
                "That contact does not belong to the selected customer.",
            ),
            "revenue_account" => LedgerError::Field {
                conflict: false,
                code: "revenue_account",
                message: "Choose a revenue account.",
                field: "lines[0].revenue_account_id".to_owned(),
            },
            "tax_code_required" | "tax_code_inactive" | "tax_treatment" | "tax_rate" => {
                LedgerError::Validation(
                    "tax_code",
                    "Choose an active tax code. A missing code is not zero-rated.",
                )
            }
            "tax_account_required" => LedgerError::Validation(
                "tax_account_required",
                "A standard-rated tax code needs an output VAT liability account.",
            ),
            "discount_invalid" | "discount_kind" | "discount_exceeds_line" => {
                LedgerError::Validation(
                    "discount_invalid",
                    "The discount must be a percentage from 0 to 100 or an amount that does not exceed the line.",
                )
            }
            "quantity_invalid" => LedgerError::Validation(
                "quantity_invalid",
                "Quantity must be greater than zero and use at most four decimal places.",
            ),
            "due_before_invoice" => LedgerError::Validation(
                "due_before_invoice",
                "The due date cannot be before the invoice date.",
            ),
            "allocation_exceeds_receipt" => LedgerError::Conflict(
                "allocation_exceeds_receipt",
                "The allocations are larger than the receipt amount still available.",
            ),
            "allocation_exceeds_invoice" => LedgerError::Conflict(
                "allocation_exceeds_invoice",
                "The allocation is larger than the invoice amount still outstanding.",
            ),
            "allocation_customer" => LedgerError::Validation(
                "allocation_customer",
                "A receipt can only be allocated to invoices for the same customer.",
            ),
            "allocation_direction" => LedgerError::Validation(
                "allocation_direction",
                "A customer receipt can only be allocated to an issued customer invoice.",
            ),
            "allocation_date" => LedgerError::Validation(
                "allocation_date",
                "The allocation date cannot be before the receipt date.",
            ),
            "receipt_reversed" => LedgerError::Conflict(
                "receipt_reversed",
                "This receipt has already been reversed.",
            ),
            "receipt_locked" => LedgerError::Conflict(
                "receipt_locked",
                "A posted receipt cannot be edited. Reverse it in an open period.",
            ),
            "cash_account" => LedgerError::Validation(
                "cash_account",
                "Choose an active cash or bank asset account that is not the receivables control account.",
            ),
            "duplicate_invoice_allocation" => LedgerError::Validation(
                "duplicate_invoice_allocation",
                "Allocate each invoice once in the same request.",
            ),
            "date_range" => LedgerError::Validation(
                "date_range",
                "The start date cannot be after the end date.",
            ),
            "vertical_locked" => LedgerError::Conflict(
                "vertical_locked",
                "The business vertical cannot change after a document leaves draft.",
            ),
            "allocation_vertical" => LedgerError::Validation(
                "allocation_vertical",
                "A receipt can only be allocated to invoices in the same business vertical.",
            ),
            "vertical_unavailable" => LedgerError::Validation(
                "vertical_unavailable",
                "Choose an active business vertical of this company.",
            ),
            "vertical_code_immutable" => LedgerError::Conflict(
                "vertical_code_immutable",
                "A business vertical's company and code cannot change.",
            ),
            "numbering_context_required" => LedgerError::Validation(
                "numbering_context_required",
                "Choose a business vertical with a registered code, or an explicit group reference. A missing vertical is not numbered as the group.",
            ),
            "numbering_context_conflict" => LedgerError::Validation(
                "numbering_context_conflict",
                "A reference belongs to one vertical or to the group, not both.",
            ),
            "vertical_unmapped" => LedgerError::Validation(
                "vertical_unmapped",
                "This business vertical is not bound to an official reference code.",
            ),
            "series_required" => LedgerError::Validation(
                "series_required",
                "Initialize the document series for this vertical and type before issuing.",
            ),
            "reference_series_exhausted" => LedgerError::Conflict(
                "reference_series_exhausted",
                "This document series has reached its maximum number.",
            ),
            "reference_type_not_implemented" => LedgerError::Validation(
                "reference_type_not_implemented",
                "That document type is registered but no workflow allocates it yet.",
            ),
            "document_date_required" => LedgerError::Validation(
                "document_date_required",
                "The document needs an official date before it can be numbered.",
            ),
            "reference_below_high_water" => LedgerError::Conflict(
                "reference_below_high_water",
                "The next number cannot start below the verified legacy high-water mark.",
            ),
            "reference_reason_required" => LedgerError::Validation(
                "reference_reason_required",
                "Give a reason of 8 to 200 characters.",
            ),
            "reference_immutable" => LedgerError::Conflict(
                "reference_immutable",
                "An issued reference cannot be changed.",
            ),
            "document_number_used" => LedgerError::Conflict(
                "document_number_used",
                "The next document number cannot move backward.",
            ),
            "admin_forbidden" => LedgerError::Validation(
                "admin_forbidden",
                "A company administrator needs to add this company.",
            ),
            "document_kind"
            | "reference_year_invalid"
            | "reference_number_invalid"
            | "document_number" => LedgerError::Validation(
                "document_number",
                "The document type or next number is not valid.",
            ),
            "bank_account_fields" | "bank_iban" => LedgerError::Validation(
                "bank_account_fields",
                "Check the bank name, holder, account number, and IBAN.",
            ),
            "bank_ledger" | "bank_ledger_locked" => LedgerError::Validation(
                "bank_ledger",
                "Choose an active asset account in this company that is not already used as a bank, receivable, VAT, or clearing account.",
            ),
            "duplicate_bank_mapping" => LedgerError::Conflict(
                "duplicate_bank_mapping",
                "That ledger account is already linked to a bank register.",
            ),
            "bank_account_inactive" => LedgerError::Validation(
                "bank_account_inactive",
                "Choose an active bank or cash account in this company.",
            ),
            "bank_account_in_use" => LedgerError::Conflict(
                "bank_account_in_use",
                "A bank account with history cannot be deleted. Deactivate it instead.",
            ),
            "same_account" => LedgerError::Validation(
                "same_account",
                "The source and destination accounts must be different.",
            ),
            "transfer_mode" | "transfer_state" => LedgerError::Conflict(
                "transfer_state",
                "This transfer is not in a state that allows that action.",
            ),
            "transfer_clearing_required" => LedgerError::Validation(
                "transfer_clearing_required",
                "Map a transfer-clearing asset before posting a transfer that clears on another date.",
            ),
            "clearance_date" => LedgerError::Validation(
                "clearance_date",
                "The clearance date must be after the transfer date. A same-day transfer does not use the clearing account.",
            ),
            "banking_reversal_required" => LedgerError::Conflict(
                "banking_reversal_required",
                "Reverse this bank entry from Banking so the register stays consistent.",
            ),
            "bank_offset_required" => LedgerError::Validation(
                "bank_offset_required",
                "Map the bank-charge expense or bank-interest income account before posting that adjustment.",
            ),
            "duplicate_file" => LedgerError::Conflict(
                "duplicate_file",
                "This statement file was already imported for this bank account.",
            ),
            "statement_file" => LedgerError::Validation(
                "statement_file",
                "The statement file could not be identified.",
            ),
            "duplicate_review" => LedgerError::Validation(
                "duplicate_review",
                "Review applies to a suspected duplicate, with a note of 8 to 200 characters.",
            ),
            "reconciliation_period" => LedgerError::Validation(
                "reconciliation_period",
                "Enter a statement period and opening and closing balances in BHD.",
            ),
            "reconciliation_finalized" => LedgerError::Conflict(
                "reconciliation_finalized",
                "This reconciliation is finalized. Reopen it before changing matches.",
            ),
            "statement_line" | "statement_already_matched" => LedgerError::Conflict(
                "statement_line",
                "That statement line cannot be matched on this bank account.",
            ),
            "matching_draft" => LedgerError::Validation(
                "matching_draft",
                "Only a posted book entry can be matched.",
            ),
            "cross_bank" => LedgerError::Validation(
                "cross_bank",
                "Match book entries on the selected bank account only.",
            ),
            "overmatch" => LedgerError::Conflict(
                "overmatch",
                "That match is larger than the amount still available.",
            ),
            "wrong_sign" => LedgerError::Validation(
                "wrong_sign",
                "The matched book entries do not have the same net direction as the statement line.",
            ),
            "statement_arithmetic" => LedgerError::Validation(
                "statement_arithmetic",
                "The opening balance plus the included statement lines does not equal the closing balance.",
            ),
            "statement_continuity" => LedgerError::Validation(
                "statement_continuity",
                "The opening balance must equal the previous finalized statement closing balance.",
            ),
            "statement_overlap" => LedgerError::Conflict(
                "statement_overlap",
                "This statement period overlaps a finalized reconciliation.",
            ),
            "duplicate_unresolved" => LedgerError::Validation(
                "duplicate_unresolved",
                "Review every suspected duplicate before finalizing.",
            ),
            "statement_unaccounted" => LedgerError::Validation(
                "statement_unaccounted",
                "Every included statement line must be fully matched before finalizing.",
            ),
            "reconciliation_difference" => LedgerError::Validation(
                "reconciliation_difference",
                "The reconciliation difference must be exactly 0.000 before finalizing. No plug is posted.",
            ),
            "reopen_reason" => LedgerError::Validation(
                "reopen_reason",
                "Give a reason of 8 to 200 characters to reopen a finalized reconciliation.",
            ),
            "cheque_fields" | "cheque_status" => LedgerError::Validation(
                "cheque_fields",
                "Check the cheque number, direction, amount, and status note. A cheque register entry does not post to the ledger.",
            ),
            "one_customer_invoice" => LedgerError::Conflict(
                "one_customer_invoice",
                "A logistics shipment has one customer invoice. This project already has one.",
            ),
            "one_invoice_per_period" => LedgerError::Conflict(
                "one_invoice_per_period",
                "This recurring project already has an invoice for that billing date.",
            ),
            "company_wide_required" => LedgerError::Validation(
                "company_wide_required",
                "A complete bank statement needs access to every vertical. This filtered view is not a company reconciliation.",
            ),
            _ => {
                tracing::warn!("database request failed");
                LedgerError::Unavailable
            }
        };
    }
    tracing::warn!("database request failed");
    LedgerError::Unavailable
}
