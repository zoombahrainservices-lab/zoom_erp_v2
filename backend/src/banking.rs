use std::fmt::Write as _;

use rust_decimal::Decimal;
use rust_decimal::prelude::FromStr;
use serde::Serialize;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use sqlx::PgPool;
use uuid::Uuid;

use crate::access::{self, RowFilter, Scope, View};
use crate::ledger::{self, LedgerError};
use crate::money::{self, format_bhd};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DateFormat {
    Dmy,
    Mdy,
    Ymd,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AmountMode {
    Signed,
    DebitCredit,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DebitMeaning {
    MoneyOut,
    MoneyIn,
}

#[derive(Debug, Clone)]
pub struct ColumnMap {
    pub booking_date: String,
    pub value_date: Option<String>,
    pub description: String,
    pub bank_reference: Option<String>,
    pub amount: Option<String>,
    pub debit: Option<String>,
    pub credit: Option<String>,
    pub balance: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct PreviewRow {
    pub row_number: i32,
    pub booking_date: Option<String>,
    pub value_date: Option<String>,
    pub description: String,
    pub bank_reference: String,
    pub signed_amount: Option<String>,
    pub running_balance: Option<String>,
    pub raw_booking_date: String,
    pub raw_value_date: String,
    pub raw_description: String,
    pub raw_reference: String,
    pub raw_amount: String,
    pub raw_debit: String,
    pub raw_credit: String,
    pub raw_balance: String,
    pub reject_reason: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct StatementPreview {
    pub file_sha256: String,
    pub duplicate_file: bool,
    pub rows: Vec<PreviewRow>,
}

pub fn file_sha256(bytes: &[u8]) -> String {
    let mut hasher = Sha256::new();
    hasher.update(bytes);
    hasher
        .finalize()
        .iter()
        .fold(String::new(), |mut output, byte| {
            let _ = write!(output, "{byte:02x}");
            output
        })
}

pub fn parse_date_format(value: &str) -> Result<DateFormat, LedgerError> {
    match value {
        "DMY" => Ok(DateFormat::Dmy),
        "MDY" => Ok(DateFormat::Mdy),
        "YMD" => Ok(DateFormat::Ymd),
        _ => Err(LedgerError::Validation(
            "date_format",
            "Choose DMY, MDY, or YMD. The import does not guess an ambiguous date.",
        )),
    }
}

pub fn parse_amount_mode(value: &str) -> Result<AmountMode, LedgerError> {
    match value {
        "signed" => Ok(AmountMode::Signed),
        "debit_credit" => Ok(AmountMode::DebitCredit),
        _ => Err(LedgerError::Validation(
            "amount_mode",
            "Choose a signed amount column or separate debit and credit columns.",
        )),
    }
}

pub fn parse_debit_meaning(value: &str) -> Result<DebitMeaning, LedgerError> {
    match value {
        "money_out" => Ok(DebitMeaning::MoneyOut),
        "money_in" => Ok(DebitMeaning::MoneyIn),
        _ => Err(LedgerError::Validation(
            "debit_meaning",
            "Say whether a debit column is money out of the bank or money into the bank.",
        )),
    }
}

pub fn parse_signed_amount(input: &str) -> Result<Decimal, money::AmountError> {
    let text = input.trim();
    let (negative, digits) = if let Some(rest) = text.strip_prefix('-') {
        (true, rest)
    } else {
        (false, text)
    };
    let magnitude = money::parse_amount(digits)?;
    Ok(if negative { -magnitude } else { magnitude })
}

fn statement_cell(row: &[String], index: usize) -> &str {
    match row.get(index) {
        Some(value) => value.trim(),
        None => "",
    }
}

pub fn parse_csv(text: &str) -> Result<Vec<Vec<String>>, LedgerError> {
    let mut rows = Vec::new();
    let mut row = Vec::new();
    let mut field = String::new();
    let mut quoted = false;
    let mut chars = text.chars().peekable();
    while let Some(character) = chars.next() {
        if quoted {
            if character == '"' {
                if chars.peek() == Some(&'"') {
                    chars.next();
                    field.push('"');
                } else {
                    quoted = false;
                }
            } else {
                field.push(character);
            }
            continue;
        }
        match character {
            '"' if field.is_empty() => quoted = true,
            ',' => {
                row.push(std::mem::take(&mut field));
            }
            '\n' => {
                row.push(std::mem::take(&mut field));
                if !(row.len() == 1 && row[0].is_empty()) {
                    rows.push(std::mem::take(&mut row));
                } else {
                    row.clear();
                }
            }
            '\r' => {}
            _ => field.push(character),
        }
    }
    if quoted {
        return Err(LedgerError::Validation(
            "statement_csv",
            "A quoted CSV field was not closed.",
        ));
    }
    if !field.is_empty() || !row.is_empty() {
        row.push(field);
        rows.push(row);
    }
    if rows.is_empty() {
        return Err(LedgerError::Validation(
            "statement_csv",
            "The statement file has no rows.",
        ));
    }
    Ok(rows)
}

pub fn preview_csv(
    bytes: &[u8],
    date_format: DateFormat,
    amount_mode: AmountMode,
    debit_meaning: DebitMeaning,
    columns: &ColumnMap,
) -> Result<StatementPreview, LedgerError> {
    let text = std::str::from_utf8(bytes).map_err(|_| {
        LedgerError::Validation("statement_csv", "The statement file must be UTF-8 text.")
    })?;
    let table = parse_csv(text)?;
    let headers = table.first().cloned().unwrap_or_default();
    let index = |name: &str| {
        headers
            .iter()
            .position(|header| header.trim().eq_ignore_ascii_case(name.trim()))
    };
    let require = |name: &str| {
        index(name).ok_or(LedgerError::Validation(
            "column_mapping",
            "One of the mapped columns is not in the file header.",
        ))
    };
    let booking_index = require(&columns.booking_date)?;
    let description_index = require(&columns.description)?;
    let value_index = columns.value_date.as_deref().map(require).transpose()?;
    let reference_index = columns.bank_reference.as_deref().map(require).transpose()?;
    let balance_index = columns.balance.as_deref().map(require).transpose()?;
    let amount_index = match amount_mode {
        AmountMode::Signed => Some(require(columns.amount.as_deref().unwrap_or(""))?),
        AmountMode::DebitCredit => None,
    };
    let debit_index = match amount_mode {
        AmountMode::DebitCredit => Some(require(columns.debit.as_deref().unwrap_or(""))?),
        AmountMode::Signed => None,
    };
    let credit_index = match amount_mode {
        AmountMode::DebitCredit => Some(require(columns.credit.as_deref().unwrap_or(""))?),
        AmountMode::Signed => None,
    };
    let cell = statement_cell;
    let mut rows = Vec::new();
    for (offset, row) in table.iter().skip(1).enumerate() {
        let raw_booking = cell(row, booking_index).to_owned();
        let raw_value = value_index
            .map(|index| cell(row, index).to_owned())
            .unwrap_or_default();
        let raw_description = cell(row, description_index).to_owned();
        let raw_reference = reference_index
            .map(|index| cell(row, index).to_owned())
            .unwrap_or_default();
        let raw_amount = amount_index
            .map(|index| cell(row, index).to_owned())
            .unwrap_or_default();
        let raw_debit = debit_index
            .map(|index| cell(row, index).to_owned())
            .unwrap_or_default();
        let raw_credit = credit_index
            .map(|index| cell(row, index).to_owned())
            .unwrap_or_default();
        let raw_balance = balance_index
            .map(|index| cell(row, index).to_owned())
            .unwrap_or_default();
        let mut reject = None;
        let booking_date = match normalize_date(&raw_booking, date_format) {
            Ok(value) => Some(value),
            Err(reason) => {
                reject = Some(reason);
                None
            }
        };
        let value_date = if reject.is_none() && !raw_value.is_empty() {
            match normalize_date(&raw_value, date_format) {
                Ok(value) => Some(value),
                Err(_) => {
                    reject = Some("value_date".to_owned());
                    None
                }
            }
        } else {
            None
        };
        let signed = if reject.is_none() {
            match signed_from_columns(
                amount_mode,
                debit_meaning,
                &raw_amount,
                &raw_debit,
                &raw_credit,
            ) {
                Ok(value) => Some(value),
                Err(reason) => {
                    reject = Some(reason);
                    None
                }
            }
        } else {
            None
        };
        let running = if reject.is_none() && !raw_balance.is_empty() {
            match parse_signed_amount(&raw_balance) {
                Ok(value) => Some(format_bhd(value)),
                Err(_) => {
                    reject = Some("running_balance".to_owned());
                    None
                }
            }
        } else {
            None
        };
        rows.push(PreviewRow {
            row_number: (offset + 2) as i32,
            booking_date,
            value_date,
            description: raw_description.clone(),
            bank_reference: raw_reference.clone(),
            signed_amount: signed,
            running_balance: running,
            raw_booking_date: raw_booking,
            raw_value_date: raw_value,
            raw_description,
            raw_reference,
            raw_amount,
            raw_debit,
            raw_credit,
            raw_balance,
            reject_reason: reject,
        });
    }
    Ok(StatementPreview {
        file_sha256: file_sha256(bytes),
        duplicate_file: false,
        rows,
    })
}

fn normalize_date(value: &str, format: DateFormat) -> Result<String, String> {
    let parts: Vec<&str> = value.split(['/', '-']).collect();
    if parts.len() != 3 {
        return Err("booking_date".to_owned());
    }
    let numbers: Result<Vec<i32>, _> = parts.iter().map(|part| part.parse::<i32>()).collect();
    let Ok(numbers) = numbers else {
        return Err("booking_date".to_owned());
    };
    let (year, month, day) = match format {
        DateFormat::Ymd => (numbers[0], numbers[1], numbers[2]),
        DateFormat::Dmy => (numbers[2], numbers[1], numbers[0]),
        DateFormat::Mdy => (numbers[2], numbers[0], numbers[1]),
    };
    if !(1900..=2200).contains(&year) || !(1..=12).contains(&month) || !(1..=31).contains(&day) {
        return Err("booking_date".to_owned());
    }
    let candidate = chrono_date(year, month, day);
    if !candidate {
        return Err("booking_date".to_owned());
    }
    Ok(format!("{year:04}-{month:02}-{day:02}"))
}

fn chrono_date(year: i32, month: i32, day: i32) -> bool {
    let leap = year % 400 == 0 || (year % 4 == 0 && year % 100 != 0);
    let max = match month {
        2 if leap => 29,
        2 => 28,
        4 | 6 | 9 | 11 => 30,
        _ => 31,
    };
    day <= max
}

fn signed_from_columns(
    mode: AmountMode,
    meaning: DebitMeaning,
    amount: &str,
    debit: &str,
    credit: &str,
) -> Result<String, String> {
    match mode {
        AmountMode::Signed => {
            if amount.trim().is_empty() {
                return Err("amount".to_owned());
            }
            let parsed = parse_signed_amount(amount).map_err(|_| "amount".to_owned())?;
            if parsed.is_zero() {
                return Err("amount".to_owned());
            }
            Ok(format_signed(parsed))
        }
        AmountMode::DebitCredit => {
            let debit_amount = if debit.trim().is_empty() {
                Decimal::ZERO
            } else {
                money::parse_amount(debit.trim()).map_err(|_| "debit".to_owned())?
            };
            let credit_amount = if credit.trim().is_empty() {
                Decimal::ZERO
            } else {
                money::parse_amount(credit.trim()).map_err(|_| "credit".to_owned())?
            };
            if (debit_amount.is_zero() && credit_amount.is_zero())
                || (!debit_amount.is_zero() && !credit_amount.is_zero())
            {
                return Err("debit_credit".to_owned());
            }
            let magnitude = if debit_amount.is_zero() {
                credit_amount
            } else {
                debit_amount
            };
            let into_bank = if !debit_amount.is_zero() {
                meaning == DebitMeaning::MoneyIn
            } else {
                meaning == DebitMeaning::MoneyOut
            };
            let signed = if into_bank { magnitude } else { -magnitude };
            Ok(format_signed(signed))
        }
    }
}

fn format_signed(value: Decimal) -> String {
    if value.is_sign_negative() {
        format!("-{}", format_bhd(-value))
    } else {
        format_bhd(value)
    }
}

pub fn rows_payload(rows: &[PreviewRow]) -> Value {
    Value::Array(
        rows.iter()
            .map(|row| {
                json!({
                    "row_number": row.row_number,
                    "booking_date": row.booking_date,
                    "value_date": row.value_date,
                    "description": row.description,
                    "bank_reference": row.bank_reference,
                    "signed_amount": row.signed_amount,
                    "running_balance": row.running_balance,
                    "raw_booking_date": row.raw_booking_date,
                    "raw_value_date": row.raw_value_date,
                    "raw_description": row.raw_description,
                    "raw_reference": row.raw_reference,
                    "raw_amount": row.raw_amount,
                    "raw_debit": row.raw_debit,
                    "raw_credit": row.raw_credit,
                    "raw_balance": row.raw_balance,
                    "reject_reason": row.reject_reason,
                })
            })
            .collect(),
    )
}

fn money_text(value: &str) -> Result<String, LedgerError> {
    let parsed = Decimal::from_str_exact(value).or_else(|_| Decimal::from_str(value));
    let Ok(parsed) = parsed else {
        return Err(LedgerError::Unavailable);
    };
    Ok(if parsed.is_sign_negative() {
        format!("-{}", format_bhd(-parsed))
    } else {
        format_bhd(parsed)
    })
}

pub fn mask_account(value: &str) -> String {
    let trimmed = value.trim();
    let chars: Vec<char> = trimmed.chars().collect();
    if chars.len() <= 4 {
        return "••••".to_owned();
    }
    let tail: String = chars[chars.len() - 4..].iter().collect();
    format!("••••{tail}")
}

#[derive(Debug, Serialize)]
pub struct BankAccount {
    pub id: Uuid,
    pub display_name: String,
    pub bank_name: String,
    pub account_holder: String,
    pub account_number_masked: String,
    pub iban_masked: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub account_number: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub iban: Option<String>,
    pub currency_code: String,
    pub ledger_account_id: Uuid,
    pub ledger_code: String,
    pub ledger_name: String,
    pub active: bool,
    pub notes: Option<String>,
    pub book_balance: String,
    pub latest_reconciled_statement_balance: Option<String>,
    pub unmatched_statement_count: i64,
    pub unmatched_statement_amount: String,
    pub outstanding_deposits: String,
    pub outstanding_payments: String,
    pub labels: &'static str,
}

const POSITION_LABELS: &str = "Book balance is the posted ledger total. The reconciled statement balance is the last finalized bank closing balance. Unmatched statement lines are imported rows with no complete match. Outstanding deposits and payments are posted book entries that are not fully matched.";

pub async fn list_accounts(
    pool: &PgPool,
    company_id: Uuid,
    as_of: &str,
    reveal: bool,
) -> Result<Vec<BankAccount>, LedgerError> {
    let rows = sqlx::query_as::<_, AccountRow>(
        "SELECT b.id, b.display_name, b.bank_name, b.account_holder, b.account_number, b.iban,
                b.currency_code, b.ledger_account_id, a.code, a.name, b.active, b.notes
         FROM bank_accounts b
         JOIN accounting_accounts a ON a.id = b.ledger_account_id
         WHERE b.company_id = $1
         ORDER BY b.display_name",
    )
    .bind(company_id)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    let mut accounts = Vec::new();
    for row in rows {
        accounts.push(account_with_position(pool, company_id, row, as_of, reveal).await?);
    }
    Ok(accounts)
}

#[derive(Debug, Serialize, sqlx::FromRow)]
pub struct EligibleAccount {
    pub id: Uuid,
    pub code: String,
    pub name: String,
}

pub async fn eligible_accounts(
    pool: &PgPool,
    company_id: Uuid,
) -> Result<Vec<EligibleAccount>, LedgerError> {
    sqlx::query_as::<_, EligibleAccount>(
        "SELECT a.id, a.code, a.name
         FROM accounting_accounts a
         WHERE a.company_id = $1
           AND a.active
           AND a.account_type = 'asset'
           AND a.reporting_category = 'asset'
           AND NOT EXISTS (
               SELECT 1 FROM control_accounts c
               WHERE c.company_id = a.company_id
                 AND c.account_id = a.id
                 AND c.role IN ('accounts_receivable', 'vat_input', 'transfer_clearing')
           )
         ORDER BY a.code",
    )
    .bind(company_id)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)
}

pub async fn statement_lines(
    pool: &PgPool,
    company_id: Uuid,
    bank_account_id: Uuid,
) -> Result<Value, LedgerError> {
    let value = sqlx::query_scalar::<_, Value>(
        "SELECT COALESCE(
             jsonb_agg(to_jsonb(lines) ORDER BY lines.booking_date NULLS LAST, lines.row_number),
             '[]'::jsonb
         )
         FROM (
             SELECT id, import_id, row_number, booking_date::text AS booking_date,
                    value_date::text AS value_date, description, bank_reference,
                    signed_amount::text AS signed_amount, running_balance::text AS running_balance,
                    raw_booking_date, raw_description, raw_reference, raw_amount, raw_debit, raw_credit,
                    status, duplicate_status, reject_reason, review_note
             FROM bank_statement_lines
             WHERE company_id = $1 AND bank_account_id = $2
         ) lines",
    )
    .bind(company_id)
    .bind(bank_account_id)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    Ok(value)
}

pub async fn session_matches(
    pool: &PgPool,
    company_id: Uuid,
    session_id: Uuid,
) -> Result<Value, LedgerError> {
    sqlx::query_scalar::<_, Value>(
        "SELECT COALESCE(json_agg(json_build_object(
                'id', m.id, 'statement_line_id', m.statement_line_id,
                'journal_line_id', m.journal_line_id, 'amount', m.amount::text, 'book_sign', m.book_sign
            )), '[]'::json)
         FROM bank_matches m
         JOIN bank_reconciliations r ON r.id = m.reconciliation_id
         WHERE r.company_id = $1 AND r.id = $2",
    )
    .bind(company_id)
    .bind(session_id)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)
}

pub async fn get_account(
    pool: &PgPool,
    company_id: Uuid,
    account_id: Uuid,
    as_of: &str,
) -> Result<BankAccount, LedgerError> {
    let row = sqlx::query_as::<_, AccountRow>(
        "SELECT b.id, b.display_name, b.bank_name, b.account_holder, b.account_number, b.iban,
                b.currency_code, b.ledger_account_id, a.code, a.name, b.active, b.notes
         FROM bank_accounts b
         JOIN accounting_accounts a ON a.id = b.ledger_account_id
         WHERE b.company_id = $1 AND b.id = $2",
    )
    .bind(company_id)
    .bind(account_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?
    .ok_or(LedgerError::NotFound)?;
    account_with_position(pool, company_id, row, as_of, true).await
}

#[derive(sqlx::FromRow)]
struct AccountRow {
    id: Uuid,
    display_name: String,
    bank_name: String,
    account_holder: String,
    account_number: String,
    iban: Option<String>,
    currency_code: String,
    ledger_account_id: Uuid,
    code: String,
    name: String,
    active: bool,
    notes: Option<String>,
}

async fn account_with_position(
    pool: &PgPool,
    company_id: Uuid,
    row: AccountRow,
    as_of: &str,
    reveal: bool,
) -> Result<BankAccount, LedgerError> {
    let book = sqlx::query_scalar::<_, String>(
        "SELECT COALESCE(SUM(l.debit - l.credit), 0)::text
         FROM journal_lines l
         JOIN journals j ON j.id = l.journal_id
         WHERE j.company_id = $1 AND j.state = 'posted' AND l.account_id = $2
           AND j.accounting_date <= $3::date",
    )
    .bind(company_id)
    .bind(row.ledger_account_id)
    .bind(as_of)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    let reconciled = sqlx::query_scalar::<_, String>(
        "SELECT closing_balance::text FROM bank_reconciliations
         WHERE company_id = $1 AND bank_account_id = $2 AND status = 'finalized'
         ORDER BY period_end DESC LIMIT 1",
    )
    .bind(company_id)
    .bind(row.id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?;
    let unmatched = sqlx::query_as::<_, (i64, String)>(
        "SELECT COUNT(*)::bigint, COALESCE(SUM(signed_amount), 0)::text
         FROM bank_statement_lines s
         WHERE s.company_id = $1 AND s.bank_account_id = $2 AND s.status = 'accepted'
           AND s.duplicate_status IN ('clear', 'accepted_by_review')
           AND s.signed_amount IS DISTINCT FROM COALESCE((
                SELECT SUM(m.amount * m.book_sign) FROM bank_matches m WHERE m.statement_line_id = s.id
           ), 0)",
    )
    .bind(company_id)
    .bind(row.id)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    Ok(BankAccount {
        id: row.id,
        display_name: row.display_name,
        bank_name: row.bank_name,
        account_holder: row.account_holder,
        account_number_masked: mask_account(&row.account_number),
        iban_masked: row.iban.as_deref().map(mask_account),
        account_number: reveal.then_some(row.account_number),
        iban: if reveal { row.iban } else { None },
        currency_code: row.currency_code,
        ledger_account_id: row.ledger_account_id,
        ledger_code: row.code,
        ledger_name: row.name,
        active: row.active,
        notes: row.notes,
        book_balance: money_text(&book)?,
        latest_reconciled_statement_balance: reconciled.as_deref().map(money_text).transpose()?,
        unmatched_statement_count: unmatched.0,
        unmatched_statement_amount: money_text(&unmatched.1)?,
        outstanding_deposits: outstanding_side(
            pool,
            company_id,
            row.ledger_account_id,
            as_of,
            true,
        )
        .await?,
        outstanding_payments: outstanding_side(
            pool,
            company_id,
            row.ledger_account_id,
            as_of,
            false,
        )
        .await?,
        labels: POSITION_LABELS,
    })
}

async fn outstanding_side(
    pool: &PgPool,
    company_id: Uuid,
    ledger_id: Uuid,
    as_of: &str,
    deposits: bool,
) -> Result<String, LedgerError> {
    let sql = if deposits {
        "SELECT COALESCE(SUM(GREATEST(l.debit - COALESCE((SELECT SUM(amount) FROM bank_matches m WHERE m.journal_line_id = l.id), 0), 0)), 0)::text
         FROM journal_lines l
         JOIN journals j ON j.id = l.journal_id
         WHERE j.company_id = $1 AND j.state = 'posted' AND l.account_id = $2
           AND j.accounting_date <= $3::date AND l.debit > 0"
    } else {
        "SELECT COALESCE(SUM(GREATEST(l.credit - COALESCE((SELECT SUM(amount) FROM bank_matches m WHERE m.journal_line_id = l.id), 0), 0)), 0)::text
         FROM journal_lines l
         JOIN journals j ON j.id = l.journal_id
         WHERE j.company_id = $1 AND j.state = 'posted' AND l.account_id = $2
           AND j.accounting_date <= $3::date AND l.credit > 0"
    };
    let value = sqlx::query_scalar::<_, String>(sql)
        .bind(company_id)
        .bind(ledger_id)
        .bind(as_of)
        .fetch_one(pool)
        .await
        .map_err(ledger::database)?;
    money_text(&value)
}

#[allow(clippy::too_many_arguments)]
pub async fn save_account(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    id: Option<Uuid>,
    display_name: &str,
    bank_name: &str,
    holder: &str,
    number: &str,
    iban: Option<&str>,
    ledger_id: Uuid,
    notes: Option<&str>,
) -> Result<BankAccount, LedgerError> {
    let saved = sqlx::query_scalar::<_, Uuid>(
        "SELECT save_bank_account_as_session($1, $2, $3, $4, $5, $6, $7, $8, $9, $10)",
    )
    .bind(company_id)
    .bind(actor)
    .bind(id)
    .bind(display_name)
    .bind(bank_name)
    .bind(holder)
    .bind(number)
    .bind(iban)
    .bind(ledger_id)
    .bind(notes)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    let today = sqlx::query_scalar::<_, String>("SELECT CURRENT_DATE::text")
        .fetch_one(pool)
        .await
        .map_err(ledger::database)?;
    get_account(pool, company_id, saved, &today).await
}

pub async fn deactivate_account(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    id: Uuid,
) -> Result<(), LedgerError> {
    sqlx::query("SELECT deactivate_bank_account_as_session($1, $2, $3)")
        .bind(company_id)
        .bind(actor)
        .bind(id)
        .execute(pool)
        .await
        .map_err(ledger::database)?;
    Ok(())
}

#[derive(Debug, Serialize)]
pub struct Transfer {
    pub id: Uuid,
    pub mode: String,
    pub state: String,
    pub source_bank_account_id: Option<Uuid>,
    pub destination_bank_account_id: Option<Uuid>,
    pub source_ledger_account_id: Uuid,
    pub destination_ledger_account_id: Uuid,
    pub amount: String,
    pub accounting_date: String,
    pub clearance_date: Option<String>,
    pub reference: Option<String>,
    pub notes: Option<String>,
    pub business_reference: Option<String>,
    pub journal_id: Option<Uuid>,
    pub clearance_journal_id: Option<Uuid>,
    pub source_name: String,
    pub destination_name: String,
    pub settlement: String,
    pub source_match: String,
    pub destination_match: String,
}

#[allow(clippy::too_many_arguments)]
pub async fn post_transfer(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    key: &str,
    fingerprint: &str,
    mode: &str,
    source_bank: Option<Uuid>,
    destination_bank: Option<Uuid>,
    source_ledger: Uuid,
    destination_ledger: Uuid,
    amount: &str,
    date: &str,
    reference: Option<&str>,
    notes: Option<&str>,
) -> Result<Transfer, LedgerError> {
    ledger::validate_key(key)?;
    let amount = money::parse_amount(amount).map_err(|_| LedgerError::Field {
        conflict: false,
        code: "amount_invalid",
        message: "Enter a positive BHD amount with up to three decimal places.",
        field: "amount".to_owned(),
    })?;
    let date = ledger::parse_date(date)?;
    let id = sqlx::query_scalar::<_, Uuid>(
        "SELECT post_bank_transfer_as_session($1, $2, $3, $4, $5, $6, $7, $8, $9, $10::numeric, $11::date, $12, $13)",
    )
    .bind(company_id)
    .bind(actor)
    .bind(key)
    .bind(fingerprint)
    .bind(mode)
    .bind(source_bank)
    .bind(destination_bank)
    .bind(source_ledger)
    .bind(destination_ledger)
    .bind(format_bhd(amount))
    .bind(date)
    .bind(reference)
    .bind(notes)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    load_transfer(pool, company_id, id).await
}

#[allow(clippy::too_many_arguments)]
pub async fn save_draft(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    key: &str,
    fingerprint: &str,
    mode: &str,
    source_bank: Option<Uuid>,
    destination_bank: Option<Uuid>,
    source_ledger: Uuid,
    destination_ledger: Uuid,
    amount: &str,
    date: &str,
    reference: Option<&str>,
    notes: Option<&str>,
) -> Result<Transfer, LedgerError> {
    ledger::validate_key(key)?;
    let amount = money::parse_amount(amount).map_err(|_| LedgerError::Field {
        conflict: false,
        code: "amount_invalid",
        message: "Enter a positive BHD amount with up to three decimal places.",
        field: "amount".to_owned(),
    })?;
    let date = ledger::parse_date(date)?;
    let id = sqlx::query_scalar::<_, Uuid>(
        "SELECT save_bank_transfer_draft_as_session($1, $2, $3, $4, $5, $6, $7, $8, $9, $10::numeric, $11::date, $12, $13)",
    )
    .bind(company_id)
    .bind(actor)
    .bind(key)
    .bind(fingerprint)
    .bind(mode)
    .bind(source_bank)
    .bind(destination_bank)
    .bind(source_ledger)
    .bind(destination_ledger)
    .bind(format_bhd(amount))
    .bind(date)
    .bind(reference)
    .bind(notes)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    load_transfer(pool, company_id, id).await
}

#[allow(clippy::too_many_arguments)]
pub async fn post_saved(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    key: &str,
    fingerprint: &str,
    transfer_id: Uuid,
    mode: &str,
    source_bank: Option<Uuid>,
    destination_bank: Option<Uuid>,
    source_ledger: Uuid,
    destination_ledger: Uuid,
    amount: &str,
    date: &str,
    reference: Option<&str>,
    notes: Option<&str>,
) -> Result<Transfer, LedgerError> {
    ledger::validate_key(key)?;
    let amount = money::parse_amount(amount).map_err(|_| LedgerError::Field {
        conflict: false,
        code: "amount_invalid",
        message: "Enter a positive BHD amount with up to three decimal places.",
        field: "amount".to_owned(),
    })?;
    let date = ledger::parse_date(date)?;
    let id = sqlx::query_scalar::<_, Uuid>(
        "SELECT post_saved_bank_transfer_as_session($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11::numeric, $12::date, $13, $14)",
    )
    .bind(company_id)
    .bind(actor)
    .bind(key)
    .bind(fingerprint)
    .bind(transfer_id)
    .bind(mode)
    .bind(source_bank)
    .bind(destination_bank)
    .bind(source_ledger)
    .bind(destination_ledger)
    .bind(format_bhd(amount))
    .bind(date)
    .bind(reference)
    .bind(notes)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    load_transfer(pool, company_id, id).await
}

pub async fn clear_transfer(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    key: &str,
    fingerprint: &str,
    transfer_id: Uuid,
    date: &str,
) -> Result<Transfer, LedgerError> {
    ledger::validate_key(key)?;
    let date = ledger::parse_date(date)?;
    let id = sqlx::query_scalar::<_, Uuid>(
        "SELECT clear_bank_transfer_as_session($1, $2, $3, $4, $5, $6::date)",
    )
    .bind(company_id)
    .bind(actor)
    .bind(key)
    .bind(fingerprint)
    .bind(transfer_id)
    .bind(date)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    load_transfer(pool, company_id, id).await
}

#[allow(clippy::too_many_arguments)]
pub async fn reverse_transfer(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    key: &str,
    fingerprint: &str,
    transfer_id: Uuid,
    date: &str,
    reason: &str,
) -> Result<Transfer, LedgerError> {
    ledger::validate_key(key)?;
    let date = ledger::parse_date(date)?;
    let id = sqlx::query_scalar::<_, Uuid>(
        "SELECT reverse_bank_transfer_as_session($1, $2, $3, $4, $5, $6::date, $7)",
    )
    .bind(company_id)
    .bind(actor)
    .bind(key)
    .bind(fingerprint)
    .bind(transfer_id)
    .bind(date)
    .bind(reason)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    load_transfer(pool, company_id, id).await
}

async fn load_transfer(pool: &PgPool, company_id: Uuid, id: Uuid) -> Result<Transfer, LedgerError> {
    let row = sqlx::query_as::<_, TransferRow>(transfer_listing_sql("one"))
        .bind(company_id)
        .bind(id)
        .fetch_optional(pool)
        .await
        .map_err(ledger::database)?
        .ok_or(LedgerError::NotFound)?;
    row.into_transfer()
}

#[derive(sqlx::FromRow)]
struct TransferRow {
    id: Uuid,
    mode: String,
    state: String,
    source_bank_account_id: Option<Uuid>,
    destination_bank_account_id: Option<Uuid>,
    source_ledger_account_id: Uuid,
    destination_ledger_account_id: Uuid,
    amount: String,
    accounting_date: String,
    clearance_date: Option<String>,
    reference: Option<String>,
    notes: Option<String>,
    business_reference: Option<String>,
    journal_id: Option<Uuid>,
    clearance_journal_id: Option<Uuid>,
    source_name: String,
    destination_name: String,
    settlement: String,
    source_match: String,
    destination_match: String,
}

impl TransferRow {
    fn into_transfer(self) -> Result<Transfer, LedgerError> {
        Ok(Transfer {
            id: self.id,
            mode: self.mode,
            state: self.state,
            source_bank_account_id: self.source_bank_account_id,
            destination_bank_account_id: self.destination_bank_account_id,
            source_ledger_account_id: self.source_ledger_account_id,
            destination_ledger_account_id: self.destination_ledger_account_id,
            amount: money_text(&self.amount)?,
            accounting_date: self.accounting_date,
            clearance_date: self.clearance_date,
            reference: self.reference,
            notes: self.notes,
            business_reference: self.business_reference,
            journal_id: self.journal_id,
            clearance_journal_id: self.clearance_journal_id,
            source_name: self.source_name,
            destination_name: self.destination_name,
            settlement: self.settlement,
            source_match: self.source_match,
            destination_match: self.destination_match,
        })
    }
}

fn transfer_listing_sql(kind: &str) -> &'static str {
    use std::sync::OnceLock;
    static ONE: OnceLock<String> = OnceLock::new();
    static TRANSIT: OnceLock<String> = OnceLock::new();
    static ALL: OnceLock<String> = OnceLock::new();
    fn cached(slot: &'static OnceLock<String>, suffix: &str) -> &'static str {
        slot.get_or_init(|| format!("{TRANSFER_LISTING}{suffix}"))
            .as_str()
    }
    match kind {
        "one" => cached(&ONE, " WHERE t.company_id = $1 AND t.id = $2"),
        "transit" => cached(
            &TRANSIT,
            " WHERE t.company_id = $1 AND t.state = 'in_transit' ORDER BY t.accounting_date DESC, t.id DESC",
        ),
        _ => cached(
            &ALL,
            " WHERE t.company_id = $1 ORDER BY t.accounting_date DESC, t.id DESC",
        ),
    }
}

const TRANSFER_LISTING: &str = "
SELECT t.id, t.mode, t.state, t.source_bank_account_id, t.destination_bank_account_id,
       t.source_ledger_account_id, t.destination_ledger_account_id, t.amount::text AS amount,
       t.accounting_date::text AS accounting_date, t.clearance_date::text AS clearance_date,
       t.reference, t.notes, t.business_reference, t.journal_id, t.clearance_journal_id,
       COALESCE(sb.display_name, sa.code || ' ' || sa.name) AS source_name,
       COALESCE(db.display_name, da.code || ' ' || da.name) AS destination_name,
       CASE t.state
           WHEN 'in_transit' THEN 'in_transit'
           WHEN 'posted' THEN 'settled'
           WHEN 'cleared' THEN 'settled'
           ELSE t.state
       END AS settlement,
       CASE
           WHEN t.journal_id IS NULL THEN 'not_posted'
           WHEN EXISTS (
               SELECT 1 FROM journal_lines l
               WHERE l.journal_id = t.journal_id AND l.account_id = t.source_ledger_account_id
                 AND (CASE WHEN l.debit > 0 THEN l.debit ELSE l.credit END)
                     > COALESCE((SELECT SUM(m.amount) FROM bank_matches m WHERE m.journal_line_id = l.id), 0)
           ) THEN 'unmatched'
           ELSE 'matched'
       END AS source_match,
       CASE
           WHEN t.state = 'in_transit' THEN 'not_settled'
           WHEN t.journal_id IS NULL AND t.clearance_journal_id IS NULL THEN 'not_posted'
           WHEN t.mode = 'same_day' AND EXISTS (
               SELECT 1 FROM journal_lines l
               WHERE l.journal_id = t.journal_id AND l.account_id = t.destination_ledger_account_id
                 AND (CASE WHEN l.debit > 0 THEN l.debit ELSE l.credit END)
                     > COALESCE((SELECT SUM(m.amount) FROM bank_matches m WHERE m.journal_line_id = l.id), 0)
           ) THEN 'unmatched'
           WHEN t.clearance_journal_id IS NOT NULL AND EXISTS (
               SELECT 1 FROM journal_lines l
               WHERE l.journal_id = t.clearance_journal_id
                 AND l.account_id = t.destination_ledger_account_id
                 AND (CASE WHEN l.debit > 0 THEN l.debit ELSE l.credit END)
                     > COALESCE((SELECT SUM(m.amount) FROM bank_matches m WHERE m.journal_line_id = l.id), 0)
           ) THEN 'unmatched'
           WHEN t.mode = 'same_day' OR t.clearance_journal_id IS NOT NULL THEN 'matched'
           ELSE 'unmatched'
       END AS destination_match
FROM bank_transfers t
LEFT JOIN bank_accounts sb ON sb.id = t.source_bank_account_id
LEFT JOIN bank_accounts db ON db.id = t.destination_bank_account_id
JOIN accounting_accounts sa ON sa.id = t.source_ledger_account_id
JOIN accounting_accounts da ON da.id = t.destination_ledger_account_id";

pub async fn list_transfers(
    pool: &PgPool,
    company_id: Uuid,
    in_transit_only: bool,
) -> Result<Vec<Transfer>, LedgerError> {
    let sql = transfer_listing_sql(if in_transit_only { "transit" } else { "all" });
    let rows = sqlx::query_as::<_, TransferRow>(sql)
        .bind(company_id)
        .fetch_all(pool)
        .await
        .map_err(ledger::database)?;
    rows.into_iter().map(TransferRow::into_transfer).collect()
}

pub async fn open_transfer_exists(
    pool: &PgPool,
    company_id: Uuid,
    source_bank: Option<Uuid>,
    destination_bank: Option<Uuid>,
    amount: &str,
) -> Result<bool, LedgerError> {
    let amount = money_text(amount)?;
    let rows = list_transfers(pool, company_id, false).await?;
    Ok(rows.iter().any(|row| {
        row.amount == amount
            && matches!(row.state.as_str(), "posted" | "in_transit" | "cleared")
            && ((source_bank.is_some()
                && row.source_bank_account_id == source_bank
                && row.source_match == "unmatched")
                || (destination_bank.is_some()
                    && row.destination_bank_account_id == destination_bank
                    && row.destination_match == "unmatched"))
    }))
}

#[allow(clippy::too_many_arguments)]
pub async fn post_adjustment(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    kind: &str,
    key: &str,
    fingerprint: &str,
    bank_id: Uuid,
    amount: &str,
    date: &str,
    notes: Option<&str>,
) -> Result<Uuid, LedgerError> {
    ledger::validate_key(key)?;
    let amount = money::parse_amount(amount).map_err(|_| {
        LedgerError::Validation(
            "amount_invalid",
            "Enter a positive BHD amount with up to three decimal places.",
        )
    })?;
    let date = ledger::parse_date(date)?;
    let function = if kind == "charge" {
        "SELECT post_bank_charge_as_session($1, $2, $3, $4, $5, $6::numeric, $7::date, $8)"
    } else {
        "SELECT post_bank_interest_as_session($1, $2, $3, $4, $5, $6::numeric, $7::date, $8)"
    };
    sqlx::query_scalar::<_, Uuid>(function)
        .bind(company_id)
        .bind(actor)
        .bind(key)
        .bind(fingerprint)
        .bind(bank_id)
        .bind(format_bhd(amount))
        .bind(date)
        .bind(notes)
        .fetch_one(pool)
        .await
        .map_err(ledger::database)
}

pub async fn duplicate_file(
    pool: &PgPool,
    company_id: Uuid,
    bank_id: Uuid,
    hash: &str,
) -> Result<bool, LedgerError> {
    sqlx::query_scalar::<_, bool>(
        "SELECT EXISTS (
            SELECT 1 FROM bank_statement_imports
            WHERE company_id = $1 AND bank_account_id = $2 AND file_sha256 = $3
         )",
    )
    .bind(company_id)
    .bind(bank_id)
    .bind(hash)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)
}

#[allow(clippy::too_many_arguments)]
pub async fn import_statement(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    key: &str,
    fingerprint: &str,
    bank_id: Uuid,
    file_name: &str,
    hash: &str,
    metadata: Value,
    rows: &[PreviewRow],
) -> Result<Uuid, LedgerError> {
    ledger::validate_key(key)?;
    sqlx::query_scalar::<_, Uuid>(
        "SELECT import_bank_statement_as_session($1, $2, $3, $4, $5, $6, $7, $8, $9)",
    )
    .bind(company_id)
    .bind(actor)
    .bind(key)
    .bind(fingerprint)
    .bind(bank_id)
    .bind(file_name)
    .bind(hash)
    .bind(metadata)
    .bind(rows_payload(rows))
    .fetch_one(pool)
    .await
    .map_err(ledger::database)
}

#[derive(Debug, Serialize)]
pub struct ImportSummary {
    pub import_id: Uuid,
    pub accepted: i32,
    pub rejected: i32,
    pub suspected: i32,
}

pub async fn import_summary(
    pool: &PgPool,
    company_id: Uuid,
    id: Uuid,
) -> Result<ImportSummary, LedgerError> {
    sqlx::query_as::<_, (Uuid, i32, i32, i32)>(
        "SELECT id, accepted_count, rejected_count, suspected_count
         FROM bank_statement_imports WHERE company_id = $1 AND id = $2",
    )
    .bind(company_id)
    .bind(id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?
    .map(|row| ImportSummary {
        import_id: row.0,
        accepted: row.1,
        rejected: row.2,
        suspected: row.3,
    })
    .ok_or(LedgerError::NotFound)
}

pub async fn require_company_wide(scope: &Scope) -> Result<(), LedgerError> {
    if scope.all_verticals {
        Ok(())
    } else {
        Err(LedgerError::Validation(
            "company_wide_required",
            "A complete bank statement needs access to every vertical. This filtered view is not a company reconciliation.",
        ))
    }
}

pub fn book_scope(
    scope: &Scope,
    view: View,
) -> Result<(RowFilter, access::ReportScope), LedgerError> {
    let filter = scope.list_filter(view).map_err(access_error)?;
    let mut report = scope.list_scope(view);
    if !scope.all_verticals {
        report.complete = false;
        report.note = "Filtered bank activity for your verticals. This is not a complete company reconciliation.";
    }
    Ok((filter, report))
}

fn access_error(error: access::AccessError) -> LedgerError {
    LedgerError::Validation(error.code(), error.message())
}

#[derive(Debug, Serialize)]
pub struct BookLine {
    pub journal_line_id: Uuid,
    pub journal_id: Uuid,
    pub accounting_date: String,
    pub source_kind: Option<String>,
    pub source_id: Option<Uuid>,
    pub source_number: Option<String>,
    pub description: String,
    pub debit: String,
    pub credit: String,
    pub open_amount: String,
    pub classification: String,
    pub movement_label: String,
    pub counterpart: String,
}

pub async fn bank_book(
    pool: &PgPool,
    company_id: Uuid,
    bank_id: Uuid,
    from: &str,
    to: &str,
    filter: &RowFilter,
) -> Result<Vec<BookLine>, LedgerError> {
    let ledger_id = ledger_for_bank(pool, company_id, bank_id).await?;
    let rows = sqlx::query_as::<_, BookRow>(
        "SELECT l.id, j.id, j.accounting_date::text, j.source_kind, j.source_id,
                CASE j.source_kind
                    WHEN 'customer_receipt' THEN (SELECT document_number FROM customer_receipts WHERE id = j.source_id)
                    WHEN 'supplier_payment' THEN (SELECT document_number FROM supplier_payments WHERE id = j.source_id)
                    WHEN 'customer_refund' THEN (SELECT document_number FROM customer_refunds WHERE id = j.source_id)
                    WHEN 'supplier_refund' THEN (SELECT document_number FROM supplier_refunds WHERE id = j.source_id)
                    WHEN 'direct_expense' THEN (SELECT document_number FROM direct_expenses WHERE id = j.source_id)
                    WHEN 'bank_transfer' THEN t.business_reference
                    WHEN 'bank_charge' THEN 'Bank charge'
                    WHEN 'bank_interest' THEN 'Bank interest'
                    ELSE j.reference
                END,
                COALESCE(l.description, j.description, ''), l.debit::text, l.credit::text,
                (CASE WHEN l.debit > 0 THEN l.debit ELSE l.credit END
                  - COALESCE((SELECT SUM(amount) FROM bank_matches m WHERE m.journal_line_id = l.id), 0))::text,
                CASE j.source_kind
                    WHEN 'customer_receipt' THEN 'customer_receipt'
                    WHEN 'supplier_payment' THEN 'supplier_payment'
                    WHEN 'customer_refund' THEN 'customer_refund'
                    WHEN 'supplier_refund' THEN 'supplier_refund'
                    WHEN 'bank_charge' THEN 'bank_charge'
                    WHEN 'bank_interest' THEN 'bank_interest'
                    WHEN 'direct_expense' THEN 'expense'
                    WHEN 'bank_transfer' THEN CASE
                        WHEN l.account_id = t.source_ledger_account_id AND l.credit > 0 THEN 'internal_transfer_out'
                        WHEN l.account_id = t.destination_ledger_account_id AND l.debit > 0 THEN 'internal_transfer_in'
                        ELSE 'internal_transfer'
                    END
                    ELSE 'other'
                END,
                CASE
                    WHEN j.source_kind = 'bank_transfer' AND l.account_id = t.source_ledger_account_id AND l.credit > 0
                        THEN 'Internal transfer out → ' || COALESCE(dest_bank.display_name, dest_account.code || ' ' || dest_account.name, '')
                    WHEN j.source_kind = 'bank_transfer' AND l.account_id = t.destination_ledger_account_id AND l.debit > 0
                        THEN 'Internal transfer in ← ' || COALESCE(source_bank.display_name, source_account.code || ' ' || source_account.name, '')
                    WHEN j.source_kind = 'customer_receipt' THEN 'Customer receipt'
                    WHEN j.source_kind = 'supplier_payment' THEN 'Supplier payment'
                    WHEN j.source_kind = 'customer_refund' THEN 'Customer refund'
                    WHEN j.source_kind = 'supplier_refund' THEN 'Supplier refund'
                    WHEN j.source_kind = 'bank_charge' THEN 'Bank charge'
                    WHEN j.source_kind = 'bank_interest' THEN 'Bank interest income'
                    WHEN j.source_kind = 'direct_expense' THEN 'Expense'
                    ELSE 'Other movement'
                END,
                CASE
                    WHEN j.source_kind = 'bank_transfer' AND l.account_id = t.source_ledger_account_id
                        THEN COALESCE(dest_bank.display_name, dest_account.code || ' ' || dest_account.name, '')
                    WHEN j.source_kind = 'bank_transfer' AND l.account_id = t.destination_ledger_account_id
                        THEN COALESCE(source_bank.display_name, source_account.code || ' ' || source_account.name, '')
                    ELSE ''
                END
         FROM journal_lines l
         JOIN journals j ON j.id = l.journal_id
         LEFT JOIN bank_transfers t ON j.source_kind = 'bank_transfer' AND t.id = j.source_id
         LEFT JOIN bank_accounts source_bank ON source_bank.id = t.source_bank_account_id
         LEFT JOIN bank_accounts dest_bank ON dest_bank.id = t.destination_bank_account_id
         LEFT JOIN accounting_accounts source_account ON source_account.id = t.source_ledger_account_id
         LEFT JOIN accounting_accounts dest_account ON dest_account.id = t.destination_ledger_account_id
         WHERE j.company_id = $1 AND j.state = 'posted' AND l.account_id = $2
           AND j.accounting_date BETWEEN $3::date AND $4::date
           AND ($5::uuid[] IS NULL OR j.vertical_id = ANY($5::uuid[]) OR ($6::boolean AND j.vertical_id IS NULL))
         ORDER BY j.accounting_date, j.posted_number, l.line_number",
    )
    .bind(company_id)
    .bind(ledger_id)
    .bind(from)
    .bind(to)
    .bind(filter.ids.clone())
    .bind(filter.unassigned)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    rows.into_iter()
        .map(|row| {
            Ok(BookLine {
                journal_line_id: row.0,
                journal_id: row.1,
                accounting_date: row.2,
                source_kind: row.3,
                source_id: row.4,
                source_number: row.5,
                description: row.6,
                debit: money_text(&row.7)?,
                credit: money_text(&row.8)?,
                open_amount: money_text(&row.9)?,
                classification: row.10,
                movement_label: row.11,
                counterpart: row.12,
            })
        })
        .collect()
}

type BookRow = (
    Uuid,
    Uuid,
    String,
    Option<String>,
    Option<Uuid>,
    Option<String>,
    String,
    String,
    String,
    String,
    String,
    String,
    String,
);

async fn ledger_for_bank(
    pool: &PgPool,
    company_id: Uuid,
    bank_id: Uuid,
) -> Result<Uuid, LedgerError> {
    sqlx::query_scalar::<_, Uuid>(
        "SELECT ledger_account_id FROM bank_accounts WHERE company_id = $1 AND id = $2",
    )
    .bind(company_id)
    .bind(bank_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?
    .ok_or(LedgerError::NotFound)
}

#[allow(clippy::too_many_arguments)]
pub async fn save_reconciliation(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    id: Option<Uuid>,
    bank_id: Uuid,
    start: &str,
    end: &str,
    opening: &str,
    closing: &str,
) -> Result<Uuid, LedgerError> {
    let start = ledger::parse_date(start)?;
    let end = ledger::parse_date(end)?;
    let opening = parse_signed_amount(opening).map_err(|_| {
        LedgerError::Validation(
            "reconciliation_period",
            "Enter the statement opening balance.",
        )
    })?;
    let closing = parse_signed_amount(closing).map_err(|_| {
        LedgerError::Validation(
            "reconciliation_period",
            "Enter the statement closing balance.",
        )
    })?;
    sqlx::query_scalar::<_, Uuid>(
        "SELECT save_bank_reconciliation_as_session($1, $2, $3, $4, $5::date, $6::date, $7::numeric, $8::numeric)",
    )
    .bind(company_id)
    .bind(actor)
    .bind(id)
    .bind(bank_id)
    .bind(start)
    .bind(end)
    .bind(format_signed(opening))
    .bind(format_signed(closing))
    .fetch_one(pool)
    .await
    .map_err(ledger::database)
}

pub async fn match_lines(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    session_id: Uuid,
    links: Value,
) -> Result<(), LedgerError> {
    sqlx::query("SELECT match_bank_lines_as_session($1, $2, $3, $4)")
        .bind(company_id)
        .bind(actor)
        .bind(session_id)
        .bind(links)
        .execute(pool)
        .await
        .map_err(ledger::database)?;
    Ok(())
}

pub async fn unmatch(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    match_id: Uuid,
) -> Result<(), LedgerError> {
    sqlx::query("SELECT unmatch_bank_line_as_session($1, $2, $3)")
        .bind(company_id)
        .bind(actor)
        .bind(match_id)
        .execute(pool)
        .await
        .map_err(ledger::database)?;
    Ok(())
}

pub async fn finalize(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    key: &str,
    fingerprint: &str,
    session_id: Uuid,
) -> Result<Uuid, LedgerError> {
    ledger::validate_key(key)?;
    sqlx::query_scalar::<_, Uuid>(
        "SELECT finalize_bank_reconciliation_as_session($1, $2, $3, $4, $5)",
    )
    .bind(company_id)
    .bind(actor)
    .bind(key)
    .bind(fingerprint)
    .bind(session_id)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)
}

pub async fn reopen(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    key: &str,
    fingerprint: &str,
    session_id: Uuid,
    reason: &str,
) -> Result<Uuid, LedgerError> {
    ledger::validate_key(key)?;
    sqlx::query_scalar::<_, Uuid>(
        "SELECT reopen_bank_reconciliation_as_session($1, $2, $3, $4, $5, $6)",
    )
    .bind(company_id)
    .bind(actor)
    .bind(key)
    .bind(fingerprint)
    .bind(session_id)
    .bind(reason)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)
}

#[derive(Debug, Serialize)]
pub struct ReconciliationView {
    pub id: Uuid,
    pub bank_account_id: Uuid,
    pub period_start: String,
    pub period_end: String,
    pub opening_balance: String,
    pub closing_balance: String,
    pub status: String,
    pub book_balance: String,
    pub outstanding_deposits: String,
    pub outstanding_payments: String,
    pub difference: String,
    pub unaccounted_lines: i32,
    pub unresolved_duplicates: i32,
    pub arithmetic_ok: bool,
    pub snapshot: Option<Value>,
    pub complete: bool,
    pub note: &'static str,
}

pub async fn reconciliation(
    pool: &PgPool,
    company_id: Uuid,
    session_id: Uuid,
) -> Result<ReconciliationView, LedgerError> {
    let header = sqlx::query_as::<
        _,
        (
            Uuid,
            Uuid,
            String,
            String,
            String,
            String,
            String,
            Option<Value>,
        ),
    >(
        "SELECT id, bank_account_id, period_start::text, period_end::text, opening_balance::text,
                closing_balance::text, status, snapshot
         FROM bank_reconciliations WHERE company_id = $1 AND id = $2",
    )
    .bind(company_id)
    .bind(session_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?
    .ok_or(LedgerError::NotFound)?;
    let figures = sqlx::query_as::<_, (String, String, String, String, i32, i32, bool)>(
        "SELECT book_balance::text, outstanding_deposits::text, outstanding_payments::text,
                difference::text, unaccounted_lines, unresolved_duplicates, arithmetic_ok
         FROM bank_reconciliation_figures($1)",
    )
    .bind(session_id)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    Ok(ReconciliationView {
        id: header.0,
        bank_account_id: header.1,
        period_start: header.2,
        period_end: header.3,
        opening_balance: money_text(&header.4)?,
        closing_balance: money_text(&header.5)?,
        status: header.6,
        book_balance: money_text(&figures.0)?,
        outstanding_deposits: money_text(&figures.1)?,
        outstanding_payments: money_text(&figures.2)?,
        difference: money_text(&figures.3)?,
        unaccounted_lines: figures.4,
        unresolved_duplicates: figures.5,
        arithmetic_ok: figures.6,
        snapshot: header.7,
        complete: true,
        note: "Complete company reconciliation for this bank account. It includes every vertical.",
    })
}

pub async fn review_line(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    line_id: Uuid,
    decision: &str,
    note: &str,
) -> Result<(), LedgerError> {
    sqlx::query("SELECT review_statement_line_as_session($1, $2, $3, $4, $5)")
        .bind(company_id)
        .bind(actor)
        .bind(line_id)
        .bind(decision)
        .bind(note)
        .execute(pool)
        .await
        .map_err(ledger::database)?;
    Ok(())
}

#[allow(clippy::too_many_arguments)]
pub async fn save_cheque(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    key: &str,
    fingerprint: &str,
    id: Option<Uuid>,
    direction: &str,
    number: &str,
    bank_id: Option<Uuid>,
    organization_id: Option<Uuid>,
    amount: &str,
    issue: Option<&str>,
    due: Option<&str>,
    source_kind: Option<&str>,
    source_id: Option<Uuid>,
    notes: Option<&str>,
) -> Result<Uuid, LedgerError> {
    ledger::validate_key(key)?;
    let amount = money::parse_amount(amount)
        .map_err(|_| LedgerError::Validation("cheque_fields", "Enter the cheque amount in BHD."))?;
    let issue = match issue {
        Some(value) if !value.is_empty() => Some(ledger::parse_date(value)?),
        _ => None,
    };
    let due = match due {
        Some(value) if !value.is_empty() => Some(ledger::parse_date(value)?),
        _ => None,
    };
    sqlx::query_scalar::<_, Uuid>(
        "SELECT save_cheque_as_session($1, $2, $3, $4, $5, $6, $7, $8, $9, $10::numeric, $11::date, $12::date, $13, $14, $15)",
    )
    .bind(company_id)
    .bind(actor)
    .bind(key)
    .bind(fingerprint)
    .bind(id)
    .bind(direction)
    .bind(number)
    .bind(bank_id)
    .bind(organization_id)
    .bind(format_bhd(amount))
    .bind(issue)
    .bind(due)
    .bind(source_kind)
    .bind(source_id)
    .bind(notes)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)
}

pub async fn set_cheque_status(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    cheque_id: Uuid,
    status: &str,
    clearance: Option<&str>,
    reason: &str,
) -> Result<(), LedgerError> {
    let clearance = match clearance {
        Some(value) if !value.is_empty() => Some(ledger::parse_date(value)?),
        _ => None,
    };
    sqlx::query("SELECT set_cheque_status_as_session($1, $2, $3, $4, $5::date, $6)")
        .bind(company_id)
        .bind(actor)
        .bind(cheque_id)
        .bind(status)
        .bind(clearance)
        .bind(reason)
        .execute(pool)
        .await
        .map_err(ledger::database)?;
    Ok(())
}

#[derive(Debug, Serialize)]
pub struct Cheque {
    pub id: Uuid,
    pub direction: String,
    pub cheque_number: String,
    pub bank_account_id: Option<Uuid>,
    pub organization_id: Option<Uuid>,
    pub amount: String,
    pub issue_date: Option<String>,
    pub due_date: Option<String>,
    pub clearance_date: Option<String>,
    pub source_kind: Option<String>,
    pub source_id: Option<Uuid>,
    pub status: String,
    pub notes: Option<String>,
    pub posts_to_ledger: bool,
}

pub async fn list_cheques(pool: &PgPool, company_id: Uuid) -> Result<Vec<Cheque>, LedgerError> {
    let rows = sqlx::query_as::<_, ChequeRow>(
        "SELECT id, direction, cheque_number, bank_account_id, organization_id, amount::text,
                issue_date::text, due_date::text, clearance_date::text, source_kind, source_id, status, notes
         FROM cheques WHERE company_id = $1 ORDER BY issue_date DESC NULLS LAST, cheque_number DESC",
    )
    .bind(company_id)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    rows.into_iter()
        .map(|row| {
            Ok(Cheque {
                id: row.id,
                direction: row.direction,
                cheque_number: row.cheque_number,
                bank_account_id: row.bank_account_id,
                organization_id: row.organization_id,
                amount: money_text(&row.amount)?,
                issue_date: row.issue_date,
                due_date: row.due_date,
                clearance_date: row.clearance_date,
                source_kind: row.source_kind,
                source_id: row.source_id,
                status: row.status,
                notes: row.notes,
                posts_to_ledger: false,
            })
        })
        .collect()
}

#[derive(sqlx::FromRow)]
struct ChequeRow {
    id: Uuid,
    direction: String,
    cheque_number: String,
    bank_account_id: Option<Uuid>,
    organization_id: Option<Uuid>,
    amount: String,
    issue_date: Option<String>,
    due_date: Option<String>,
    clearance_date: Option<String>,
    source_kind: Option<String>,
    source_id: Option<Uuid>,
    status: String,
    notes: Option<String>,
}

#[derive(Debug, Serialize)]
pub struct Recovered {
    pub recorded: bool,
    pub document_id: Option<Uuid>,
}

pub async fn operation(
    pool: &PgPool,
    company_id: Uuid,
    action: &str,
    key: &str,
) -> Result<Recovered, LedgerError> {
    ledger::validate_key(key)?;
    let id = sqlx::query_scalar::<_, Uuid>(
        "SELECT document_id FROM banking_idempotency_keys
         WHERE company_id = $1 AND action = $2 AND idempotency_key = $3",
    )
    .bind(company_id)
    .bind(action)
    .bind(key)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?;
    Ok(Recovered {
        recorded: id.is_some(),
        document_id: id,
    })
}

pub fn simple_pdf(title: &str, lines: &[String]) -> Vec<u8> {
    let mut text = format!("BT /F1 12 Tf 48 760 Td ({}) Tj\n", pdf_escape(title));
    for line in lines.iter().take(40) {
        let _ = writeln!(text, "0 -16 Td ({}) Tj", pdf_escape(line));
    }
    text.push_str("ET");
    let objects = [
        "<< /Type /Catalog /Pages 2 0 R >>".to_owned(),
        "<< /Type /Pages /Count 1 /Kids [3 0 R] >>".to_owned(),
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>".to_owned(),
        format!("<< /Length {} >>\nstream\n{text}\nendstream", text.len()),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>".to_owned(),
    ];
    let mut body = String::from("%PDF-1.4\n");
    let mut offsets = Vec::new();
    for (index, object) in objects.iter().enumerate() {
        offsets.push(body.len());
        let _ = write!(body, "{} 0 obj\n{object}\nendobj\n", index + 1);
    }
    let xref = body.len();
    let _ = write!(body, "xref\n0 {}\n", objects.len() + 1);
    body.push_str("0000000000 65535 f \n");
    for offset in offsets {
        let _ = writeln!(body, "{offset:010} 00000 n ");
    }
    let _ = write!(
        body,
        "trailer << /Size {} /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF",
        objects.len() + 1
    );
    body.into_bytes()
}

fn pdf_escape(value: &str) -> String {
    value
        .chars()
        .map(|character| match character {
            '(' | ')' | '\\' => format!("\\{character}"),
            character if character.is_ascii() => character.to_string(),
            _ => "?".to_owned(),
        })
        .collect()
}

pub fn csv_document(headers: &[&str], rows: &[Vec<String>]) -> String {
    let mut output = headers.join(",");
    output.push('\n');
    for row in rows {
        output.push_str(
            &row.iter()
                .map(|cell| csv_cell(cell))
                .collect::<Vec<_>>()
                .join(","),
        );
        output.push('\n');
    }
    output
}

fn csv_cell(value: &str) -> String {
    if value.contains([',', '"', '\n']) {
        format!("\"{}\"", value.replace('"', "\"\""))
    } else {
        value.to_owned()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn signed_amounts_stay_exact_and_csv_keeps_both_identical_rows() {
        assert_eq!(
            format_signed(parse_signed_amount("-3.000").unwrap()),
            "-3.000"
        );
        assert!(parse_signed_amount("1.0005").is_err());
        let preview = preview_csv(
            b"Date,Description,Amount\n01/02/2026,Rent,100.000\n01/02/2026,Rent,100.000\n",
            DateFormat::Dmy,
            AmountMode::Signed,
            DebitMeaning::MoneyOut,
            &ColumnMap {
                booking_date: "Date".to_owned(),
                value_date: None,
                description: "Description".to_owned(),
                bank_reference: None,
                amount: Some("Amount".to_owned()),
                debit: None,
                credit: None,
                balance: None,
            },
        )
        .unwrap();
        assert_eq!(preview.rows.len(), 2);
        assert_eq!(preview.rows[0].booking_date.as_deref(), Some("2026-02-01"));
        assert_eq!(preview.rows[0].signed_amount.as_deref(), Some("100.000"));
        assert!(preview.rows[1].reject_reason.is_none());
        let american = preview_csv(
            b"Date,Description,Amount\n01/02/2026,Rent,100.000\n",
            DateFormat::Mdy,
            AmountMode::Signed,
            DebitMeaning::MoneyOut,
            &ColumnMap {
                booking_date: "Date".to_owned(),
                value_date: None,
                description: "Description".to_owned(),
                bank_reference: None,
                amount: Some("Amount".to_owned()),
                debit: None,
                credit: None,
                balance: None,
            },
        )
        .unwrap();
        assert_eq!(american.rows[0].booking_date.as_deref(), Some("2026-01-02"));
    }

    #[test]
    fn debit_credit_direction_is_explicit() {
        let preview = preview_csv(
            b"Date,Narrative,Debit,Credit\n2026-03-01,Fee,3.000,\n2026-03-02,Receipt,,97.000\n",
            DateFormat::Ymd,
            AmountMode::DebitCredit,
            DebitMeaning::MoneyOut,
            &ColumnMap {
                booking_date: "Date".to_owned(),
                value_date: None,
                description: "Narrative".to_owned(),
                bank_reference: None,
                amount: None,
                debit: Some("Debit".to_owned()),
                credit: Some("Credit".to_owned()),
                balance: None,
            },
        )
        .unwrap();
        assert_eq!(preview.rows[0].signed_amount.as_deref(), Some("-3.000"));
        assert_eq!(preview.rows[1].signed_amount.as_deref(), Some("97.000"));
    }
}
