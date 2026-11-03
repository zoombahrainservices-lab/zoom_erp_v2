use std::collections::BTreeMap;
use std::str::FromStr;

use rust_decimal::Decimal;
use sqlx::PgPool;
use uuid::Uuid;

use crate::access::RowFilter;
use crate::ledger::{self, LedgerError};
use crate::money::format_bhd;

pub const DAY_BOOK_BASIS: &str = "Posted journals only, on their accounting dates. Drafts are excluded. A reversal is a separate posted journal and appears on its own date. Totals cover every matching line.";
pub const LEDGER_BASIS: &str = "Posted journals only. Opening is debit minus credit before From. Movement is posted activity from From through To. Closing is opening plus movement debits minus movement credits. A negative amount is a credit balance. Accounts with no opening and no movement are omitted.";
pub const TRIAL_BALANCE_BASIS: &str = "Posted journals on or before the end date. Each account is netted to one side: a debit excess in Debit, a credit excess in Credit. Zero balances are omitted. Drafts are excluded. Reversals count on their own accounting date. Totals cover every included account.";

#[derive(Debug, Clone)]
pub struct DayBookLine {
    pub line_number: i32,
    pub account_code: String,
    pub account_name: String,
    pub description: String,
    pub debit: String,
    pub credit: String,
}

#[derive(Debug, Clone)]
pub struct DayBookJournal {
    pub id: Uuid,
    pub posted_number: i64,
    pub accounting_date: String,
    pub description: String,
    pub reference: Option<String>,
    pub party_name: String,
    pub lines: Vec<DayBookLine>,
}

#[derive(Debug, Clone)]
pub struct DayBook {
    pub from: String,
    pub to: String,
    pub basis: &'static str,
    pub debit_total: String,
    pub credit_total: String,
    pub journals: Vec<DayBookJournal>,
}

#[derive(Debug, Clone)]
pub struct LedgerLine {
    pub journal_id: Uuid,
    pub posted_number: i64,
    pub accounting_date: String,
    pub journal_description: String,
    pub line_number: i32,
    pub description: String,
    pub debit: String,
    pub credit: String,
    pub party_name: String,
}

#[derive(Debug, Clone)]
pub struct LedgerAccount {
    pub account_id: Uuid,
    pub code: String,
    pub name: String,
    pub account_type: String,
    pub opening: String,
    pub movement_debit: String,
    pub movement_credit: String,
    pub closing: String,
    pub lines: Vec<LedgerLine>,
}

#[derive(Debug, Clone)]
pub struct GeneralLedger {
    pub from: String,
    pub to: String,
    pub basis: &'static str,
    pub opening_total: String,
    pub movement_debit_total: String,
    pub movement_credit_total: String,
    pub closing_total: String,
    pub accounts: Vec<LedgerAccount>,
}

#[derive(Debug, Clone)]
pub struct TrialBalanceRow {
    pub account_id: Uuid,
    pub code: String,
    pub name: String,
    pub account_type: String,
    pub debit: String,
    pub credit: String,
}

#[derive(Debug, Clone)]
pub struct TrialBalance {
    pub to: String,
    pub basis: &'static str,
    pub debit_total: String,
    pub credit_total: String,
    pub accounts: Vec<TrialBalanceRow>,
}

pub async fn day_book(
    pool: &PgPool,
    company_id: Uuid,
    from: &str,
    to: &str,
    filter: &RowFilter,
) -> Result<DayBook, LedgerError> {
    let (from, to) = range(from, to)?;
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    sqlx::query("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")
        .execute(&mut *tx)
        .await
        .map_err(ledger::database)?;
    let rows = sqlx::query_as::<
        _,
        (
            Uuid,
            Option<i64>,
            String,
            String,
            Option<String>,
            i32,
            String,
            String,
            String,
            String,
            String,
            String,
        ),
    >(
        "SELECT j.id, j.posted_number, j.accounting_date::text, j.description, j.reference,
                l.line_number, a.code, a.name, l.description, l.debit::text, l.credit::text,
                COALESCE(
                    (SELECT COALESCE(NULLIF(i.customer_name, ''), o.name)
                     FROM sales_invoices i
                     LEFT JOIN organizations o ON o.id = i.organization_id
                     WHERE i.journal_id = j.id
                     LIMIT 1),
                    (SELECT COALESCE(NULLIF(r.customer_name, ''), o.name)
                     FROM customer_receipts r
                     LEFT JOIN organizations o ON o.id = r.organization_id
                     WHERE r.journal_id = j.id OR r.reversal_journal_id = j.id
                     LIMIT 1),
                    (SELECT COALESCE(NULLIF(b.supplier_name, ''), o.name)
                     FROM supplier_bills b
                     LEFT JOIN organizations o ON o.id = b.organization_id
                     WHERE b.journal_id = j.id
                     LIMIT 1),
                    (SELECT COALESCE(NULLIF(p.supplier_name, ''), o.name)
                     FROM supplier_payments p
                     LEFT JOIN organizations o ON o.id = p.organization_id
                     WHERE p.journal_id = j.id OR p.reversal_journal_id = j.id
                     LIMIT 1),
                    (SELECT NULLIF(e.payee_name, '')
                     FROM direct_expenses e
                     WHERE e.journal_id = j.id
                     LIMIT 1),
                    ''
                )
         FROM journals j
         INNER JOIN journal_lines l ON l.journal_id = j.id
         INNER JOIN accounting_accounts a ON a.id = l.account_id
         WHERE j.company_id = $1
           AND j.state = 'posted'
           AND j.accounting_date >= $2::date
           AND j.accounting_date <= $3::date
           AND ($4::uuid[] IS NULL OR j.vertical_id = ANY($4::uuid[]) OR ($5::boolean AND j.vertical_id IS NULL))
         ORDER BY j.accounting_date, j.posted_number, l.line_number",
    )
    .bind(company_id)
    .bind(&from)
    .bind(&to)
    .bind(filter.ids.clone())
    .bind(filter.unassigned)
    .fetch_all(&mut *tx)
    .await
    .map_err(ledger::database)?;
    tx.commit().await.map_err(ledger::database)?;

    let mut journals: Vec<DayBookJournal> = Vec::new();
    let mut debit_total = Decimal::ZERO;
    let mut credit_total = Decimal::ZERO;
    for row in rows {
        let debit = money(&row.9)?;
        let credit = money(&row.10)?;
        debit_total += debit;
        credit_total += credit;
        let line = DayBookLine {
            line_number: row.5,
            account_code: row.6,
            account_name: row.7,
            description: row.8,
            debit: format_bhd(debit),
            credit: format_bhd(credit),
        };
        if journals.last().is_some_and(|journal| journal.id == row.0) {
            journals.last_mut().expect("journal").lines.push(line);
        } else {
            journals.push(DayBookJournal {
                id: row.0,
                posted_number: row.1.ok_or(LedgerError::Unavailable)?,
                accounting_date: row.2,
                description: row.3,
                reference: row.4,
                party_name: row.11,
                lines: vec![line],
            });
        }
    }
    Ok(DayBook {
        from,
        to,
        basis: DAY_BOOK_BASIS,
        debit_total: format_bhd(debit_total),
        credit_total: format_bhd(credit_total),
        journals,
    })
}

pub async fn general_ledger(
    pool: &PgPool,
    company_id: Uuid,
    from: &str,
    to: &str,
    account_id: Option<Uuid>,
    filter: &RowFilter,
) -> Result<GeneralLedger, LedgerError> {
    let (from, to) = range(from, to)?;
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    sqlx::query("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")
        .execute(&mut *tx)
        .await
        .map_err(ledger::database)?;
    let totals =
        sqlx::query_as::<_, (Uuid, String, String, String, String, String, String, String)>(
            "SELECT a.id, a.code, a.name, a.account_type,
                COALESCE(SUM(l.debit) FILTER (WHERE j.accounting_date < $2::date), 0)::text,
                COALESCE(SUM(l.credit) FILTER (WHERE j.accounting_date < $2::date), 0)::text,
                COALESCE(SUM(l.debit) FILTER (
                    WHERE j.accounting_date >= $2::date AND j.accounting_date <= $3::date
                ), 0)::text,
                COALESCE(SUM(l.credit) FILTER (
                    WHERE j.accounting_date >= $2::date AND j.accounting_date <= $3::date
                ), 0)::text
         FROM accounting_accounts a
         LEFT JOIN journal_lines l ON l.account_id = a.id
         LEFT JOIN journals j
           ON j.id = l.journal_id
          AND j.company_id = a.company_id
          AND j.state = 'posted'
          AND ($5::uuid[] IS NULL OR j.vertical_id = ANY($5::uuid[]) OR ($6::boolean AND j.vertical_id IS NULL))
         WHERE a.company_id = $1
           AND ($4::uuid IS NULL OR a.id = $4)
         GROUP BY a.id, a.code, a.name, a.account_type
         HAVING COALESCE(SUM(l.debit) FILTER (WHERE j.accounting_date < $2::date), 0)
              - COALESCE(SUM(l.credit) FILTER (WHERE j.accounting_date < $2::date), 0) <> 0
             OR COALESCE(SUM(l.debit) FILTER (
                    WHERE j.accounting_date >= $2::date AND j.accounting_date <= $3::date
                ), 0) <> 0
             OR COALESCE(SUM(l.credit) FILTER (
                    WHERE j.accounting_date >= $2::date AND j.accounting_date <= $3::date
                ), 0) <> 0
         ORDER BY a.code",
        )
        .bind(company_id)
        .bind(&from)
        .bind(&to)
        .bind(account_id)
        .bind(filter.ids.clone())
        .bind(filter.unassigned)
        .fetch_all(&mut *tx)
        .await
        .map_err(ledger::database)?;
    let lines = sqlx::query_as::<
        _,
        (
            Uuid,
            Uuid,
            Option<i64>,
            String,
            String,
            i32,
            String,
            String,
            String,
            String,
        ),
    >(
        "SELECT a.id, j.id, j.posted_number, j.accounting_date::text, j.description,
                l.line_number, l.description, l.debit::text, l.credit::text,
                COALESCE(
                    (SELECT COALESCE(NULLIF(i.customer_name, ''), o.name)
                     FROM sales_invoices i
                     LEFT JOIN organizations o ON o.id = i.organization_id
                     WHERE i.journal_id = j.id
                     LIMIT 1),
                    (SELECT COALESCE(NULLIF(r.customer_name, ''), o.name)
                     FROM customer_receipts r
                     LEFT JOIN organizations o ON o.id = r.organization_id
                     WHERE r.journal_id = j.id OR r.reversal_journal_id = j.id
                     LIMIT 1),
                    (SELECT COALESCE(NULLIF(b.supplier_name, ''), o.name)
                     FROM supplier_bills b
                     LEFT JOIN organizations o ON o.id = b.organization_id
                     WHERE b.journal_id = j.id
                     LIMIT 1),
                    (SELECT COALESCE(NULLIF(p.supplier_name, ''), o.name)
                     FROM supplier_payments p
                     LEFT JOIN organizations o ON o.id = p.organization_id
                     WHERE p.journal_id = j.id OR p.reversal_journal_id = j.id
                     LIMIT 1),
                    (SELECT NULLIF(e.payee_name, '')
                     FROM direct_expenses e
                     WHERE e.journal_id = j.id
                     LIMIT 1),
                    ''
                )
         FROM journal_lines l
         INNER JOIN journals j ON j.id = l.journal_id
         INNER JOIN accounting_accounts a ON a.id = l.account_id
         WHERE j.company_id = $1
           AND j.state = 'posted'
           AND j.accounting_date >= $2::date
           AND j.accounting_date <= $3::date
           AND ($4::uuid IS NULL OR a.id = $4)
           AND ($5::uuid[] IS NULL OR j.vertical_id = ANY($5::uuid[]) OR ($6::boolean AND j.vertical_id IS NULL))
         ORDER BY a.code, j.accounting_date, j.posted_number, l.line_number",
    )
    .bind(company_id)
    .bind(&from)
    .bind(&to)
    .bind(account_id)
    .bind(filter.ids.clone())
    .bind(filter.unassigned)
    .fetch_all(&mut *tx)
    .await
    .map_err(ledger::database)?;
    tx.commit().await.map_err(ledger::database)?;

    let mut grouped: BTreeMap<Uuid, Vec<LedgerLine>> = BTreeMap::new();
    for row in lines {
        grouped.entry(row.0).or_default().push(LedgerLine {
            journal_id: row.1,
            posted_number: row.2.ok_or(LedgerError::Unavailable)?,
            accounting_date: row.3,
            journal_description: row.4,
            line_number: row.5,
            description: row.6,
            debit: format_bhd(money(&row.7)?),
            credit: format_bhd(money(&row.8)?),
            party_name: row.9,
        });
    }

    let mut opening_total = Decimal::ZERO;
    let mut movement_debit_total = Decimal::ZERO;
    let mut movement_credit_total = Decimal::ZERO;
    let mut accounts = Vec::new();
    for row in totals {
        let opening = money(&row.4)? - money(&row.5)?;
        let movement_debit = money(&row.6)?;
        let movement_credit = money(&row.7)?;
        let closing = opening + movement_debit - movement_credit;
        opening_total += opening;
        movement_debit_total += movement_debit;
        movement_credit_total += movement_credit;
        accounts.push(LedgerAccount {
            account_id: row.0,
            code: row.1,
            name: row.2,
            account_type: row.3,
            opening: format_bhd(opening),
            movement_debit: format_bhd(movement_debit),
            movement_credit: format_bhd(movement_credit),
            closing: format_bhd(closing),
            lines: grouped.remove(&row.0).unwrap_or_default(),
        });
    }
    Ok(GeneralLedger {
        from,
        to,
        basis: LEDGER_BASIS,
        opening_total: format_bhd(opening_total),
        movement_debit_total: format_bhd(movement_debit_total),
        movement_credit_total: format_bhd(movement_credit_total),
        closing_total: format_bhd(opening_total + movement_debit_total - movement_credit_total),
        accounts,
    })
}

pub async fn trial_balance(
    pool: &PgPool,
    company_id: Uuid,
    to: &str,
    filter: &RowFilter,
) -> Result<TrialBalance, LedgerError> {
    let to = ledger::parse_date(to)?;
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    sqlx::query("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")
        .execute(&mut *tx)
        .await
        .map_err(ledger::database)?;
    let rows = sqlx::query_as::<_, (Uuid, String, String, String, String, String)>(
        "SELECT a.id, a.code, a.name, a.account_type,
                COALESCE(SUM(l.debit), 0)::text,
                COALESCE(SUM(l.credit), 0)::text
         FROM accounting_accounts a
         INNER JOIN journal_lines l ON l.account_id = a.id
         INNER JOIN journals j ON j.id = l.journal_id
         WHERE j.company_id = $1
           AND j.state = 'posted'
           AND j.accounting_date <= $2::date
           AND ($3::uuid[] IS NULL OR j.vertical_id = ANY($3::uuid[]) OR ($4::boolean AND j.vertical_id IS NULL))
         GROUP BY a.id, a.code, a.name, a.account_type
         ORDER BY a.code",
    )
    .bind(company_id)
    .bind(&to)
    .bind(filter.ids.clone())
    .bind(filter.unassigned)
    .fetch_all(&mut *tx)
    .await
    .map_err(ledger::database)?;
    tx.commit().await.map_err(ledger::database)?;

    let mut debit_total = Decimal::ZERO;
    let mut credit_total = Decimal::ZERO;
    let mut accounts = Vec::new();
    for row in rows {
        let net = money(&row.4)? - money(&row.5)?;
        if net.is_zero() {
            continue;
        }
        let (debit, credit) = if net.is_sign_positive() {
            (net, Decimal::ZERO)
        } else {
            (Decimal::ZERO, -net)
        };
        debit_total += debit;
        credit_total += credit;
        accounts.push(TrialBalanceRow {
            account_id: row.0,
            code: row.1,
            name: row.2,
            account_type: row.3,
            debit: format_bhd(debit),
            credit: format_bhd(credit),
        });
    }
    Ok(TrialBalance {
        to,
        basis: TRIAL_BALANCE_BASIS,
        debit_total: format_bhd(debit_total),
        credit_total: format_bhd(credit_total),
        accounts,
    })
}

fn range(from: &str, to: &str) -> Result<(String, String), LedgerError> {
    let from = ledger::parse_date(from)?;
    let to = ledger::parse_date(to)?;
    if from > to {
        return Err(LedgerError::Validation(
            "date_range",
            "The start date cannot be after the end date.",
        ));
    }
    Ok((from, to))
}

fn money(value: &str) -> Result<Decimal, LedgerError> {
    Decimal::from_str(value.trim()).map_err(|_| LedgerError::Unavailable)
}
