use rust_decimal::Decimal;
use serde::Serialize;
use sqlx::PgPool;
use uuid::Uuid;

use crate::access::{ReportScope, RowFilter};
use crate::ledger::{self, LedgerError};
use crate::money::format_bhd;

pub const PROFIT_BASIS: &str = "Posted journals in the selected dates. Revenue is income classified as revenue. Gross profit is that revenue minus cost of sales. Operating profit subtracts operating expenses. Net profit also includes other income, other expenses, finance costs, and income-tax expense. Receipts, supplier payments, recoverable VAT, capital movements, and internal transfers are not income or expense. This is a management statement, not an IFRS-certified report. The application does not post a closing journal, so current earnings stay in the income and expense accounts until an accountant posts one.";
pub const BALANCE_BASIS: &str = "Posted journals on or before the date. Assets, liabilities, and equity use account classifications. Current earnings are the unclosed net of every income and expense account and are included once in equity. A manual closing journal that moves those accounts into retained earnings reduces current earnings by the same amount. This is not an IFRS-certified balance sheet.";
pub const CASH_BASIS: &str = "Direct cash flow from posted journals that touch cash or cash equivalents. Cash equivalents are accounts marked cash-equivalent, mapped as default cash, default bank, or transfer clearing, and ledgers linked to a bank register. A transfer whose both sides are inside that perimeter, including an amount still in the clearing account, is excluded from operating, investing, and financing. It remains in opening and closing cash. A transfer is included when one side is outside that perimeter. A bank charge stays an operating expense and is not part of the transfer principal. This is not an IFRS-certified cash flow statement.";
pub const CASH_BASIS_PARTIAL: &str = "This is not a complete company cash-flow statement. It includes only the selected vertical scope, so an internal transfer can leave this view without leaving the company. The company report keeps transfers inside the cash perimeter out of operating, investing, and financing, and keeps transfer clearing inside cash until it is settled.";
pub const EQUITY_BASIS: &str = "Opening equity is equity accounts plus unclosed earnings before From. Profit is the period net profit. Other movements are equity-account postings in the period. Closing matches the balance sheet equity, including current earnings. Do not also post a closing journal that clears a prior period into this period; that would move last period's profit into this period's equity movement and reverse it in profit.";

#[derive(Debug, Clone, Serialize)]
pub struct StatementLine {
    pub code: String,
    pub name: String,
    pub category: String,
    pub amount: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct ProfitAndLoss {
    pub from: String,
    pub to: String,
    pub compare_from: String,
    pub compare_to: String,
    pub basis: &'static str,
    pub revenue: String,
    pub cost_of_sales: String,
    pub gross_profit: String,
    pub gross_margin: Option<String>,
    pub operating_expenses: String,
    pub operating_profit: String,
    pub other_income: String,
    pub other_expenses: String,
    pub finance_costs: String,
    pub income_tax: String,
    pub net_profit: String,
    pub net_margin: Option<String>,
    pub comparative_net_profit: String,
    pub lines: Vec<StatementLine>,
    pub scope: Option<ReportScope>,
}

#[derive(Debug, Clone, Serialize)]
pub struct BalanceSheet {
    pub as_of: String,
    pub basis: &'static str,
    pub assets: Vec<StatementLine>,
    pub asset_total: String,
    pub liabilities: Vec<StatementLine>,
    pub liability_total: String,
    pub equity: Vec<StatementLine>,
    pub current_earnings: String,
    pub equity_total: String,
    pub balances: bool,
    pub scope: Option<ReportScope>,
}

#[derive(Debug, Clone, Serialize)]
pub struct CashFlow {
    pub from: String,
    pub to: String,
    pub basis: &'static str,
    pub opening_cash: String,
    pub operating: String,
    pub investing: String,
    pub financing: String,
    pub net_change: String,
    pub closing_cash: String,
    pub reconciled: bool,
    pub lines: Vec<StatementLine>,
    pub scope: Option<ReportScope>,
}

#[derive(Debug, Clone, Serialize)]
pub struct EquityChange {
    pub from: String,
    pub to: String,
    pub basis: &'static str,
    pub opening: String,
    pub profit: String,
    pub other_movements: String,
    pub closing: String,
    pub reconciled: bool,
    pub scope: Option<ReportScope>,
}

struct Amounts {
    revenue: Decimal,
    cost_of_sales: Decimal,
    operating: Decimal,
    other_income: Decimal,
    other_expense: Decimal,
    finance: Decimal,
    tax: Decimal,
}

impl Amounts {
    fn profit(&self) -> Decimal {
        self.revenue - self.cost_of_sales - self.operating + self.other_income
            - self.other_expense
            - self.finance
            - self.tax
    }
}

pub async fn profit_and_loss(
    pool: &PgPool,
    company_id: Uuid,
    from: &str,
    to: &str,
    filter: &RowFilter,
) -> Result<ProfitAndLoss, LedgerError> {
    let (from, to) = parse_range(from, to)?;
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    sqlx::query("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")
        .execute(&mut *tx)
        .await
        .map_err(ledger::database)?;
    let (compare_from, compare_to) = comparative(&mut tx, &from, &to).await?;
    let current = category_amounts(&mut tx, company_id, &from, &to, filter, false).await?;
    let lines = category_lines(&mut tx, company_id, &from, &to, filter).await?;
    let previous = category_amounts(
        &mut tx,
        company_id,
        &compare_from,
        &compare_to,
        filter,
        false,
    )
    .await?;
    tx.commit().await.map_err(ledger::database)?;
    let totals = fold_profit(&current);
    let comparative = fold_profit(&previous);
    Ok(ProfitAndLoss {
        from,
        to,
        compare_from,
        compare_to,
        basis: PROFIT_BASIS,
        revenue: format_bhd(totals.revenue),
        cost_of_sales: format_bhd(totals.cost_of_sales),
        gross_profit: format_bhd(totals.revenue - totals.cost_of_sales),
        gross_margin: margin(totals.revenue - totals.cost_of_sales, totals.revenue),
        operating_expenses: format_bhd(totals.operating),
        operating_profit: format_bhd(totals.revenue - totals.cost_of_sales - totals.operating),
        other_income: format_bhd(totals.other_income),
        other_expenses: format_bhd(totals.other_expense),
        finance_costs: format_bhd(totals.finance),
        income_tax: format_bhd(totals.tax),
        net_profit: format_bhd(totals.profit()),
        net_margin: margin(totals.profit(), totals.revenue),
        comparative_net_profit: format_bhd(comparative.profit()),
        lines,
        scope: None,
    })
}

pub async fn balance_sheet(
    pool: &PgPool,
    company_id: Uuid,
    to: &str,
    filter: &RowFilter,
) -> Result<BalanceSheet, LedgerError> {
    let to = ledger::parse_date(to)?;
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    sqlx::query("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")
        .execute(&mut *tx)
        .await
        .map_err(ledger::database)?;
    let rows = account_balances(&mut tx, company_id, None, Some(&to), filter).await?;
    tx.commit().await.map_err(ledger::database)?;
    let mut assets = Vec::new();
    let mut liabilities = Vec::new();
    let mut equity = Vec::new();
    let mut asset_total = Decimal::ZERO;
    let mut liability_total = Decimal::ZERO;
    let mut equity_accounts = Decimal::ZERO;
    let mut earnings = Decimal::ZERO;
    for row in rows {
        let debit = money(&row.3)?;
        let credit = money(&row.4)?;
        match row.2.as_str() {
            "asset" => {
                let amount = debit - credit;
                if amount.is_zero() {
                    continue;
                }
                asset_total += amount;
                assets.push(line(&row, amount));
            }
            "liability" => {
                let amount = credit - debit;
                if amount.is_zero() {
                    continue;
                }
                liability_total += amount;
                liabilities.push(line(&row, amount));
            }
            "equity" => {
                let amount = credit - debit;
                if amount.is_zero() {
                    continue;
                }
                equity_accounts += amount;
                equity.push(line(&row, amount));
            }
            "income" => earnings += credit - debit,
            "expense" => earnings -= debit - credit,
            _ => {}
        }
    }
    let equity_total = equity_accounts + earnings;
    Ok(BalanceSheet {
        as_of: to,
        basis: BALANCE_BASIS,
        assets,
        asset_total: format_bhd(asset_total),
        liabilities,
        liability_total: format_bhd(liability_total),
        equity,
        current_earnings: format_bhd(earnings),
        equity_total: format_bhd(equity_total),
        balances: asset_total == liability_total + equity_total,
        scope: None,
    })
}

pub async fn cash_flow(
    pool: &PgPool,
    company_id: Uuid,
    from: &str,
    to: &str,
    filter: &RowFilter,
) -> Result<CashFlow, LedgerError> {
    let (from, to) = parse_range(from, to)?;
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    sqlx::query("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")
        .execute(&mut *tx)
        .await
        .map_err(ledger::database)?;
    let opening = cash_position(&mut tx, company_id, &from, false, filter).await?;
    let closing = cash_position(&mut tx, company_id, &to, true, filter).await?;
    let rows = sqlx::query_as::<_, (String, String, String, String, String)>(
        "SELECT CASE
                WHEN a.reporting_category = 'inventory'
                  OR a.account_type IN ('income', 'expense')
                  OR a.id IN (
                    SELECT account_id FROM control_accounts
                    WHERE company_id = $1 AND role IN (
                        'accounts_receivable', 'accounts_payable', 'vat_output', 'vat_input'
                    )
                  ) THEN 'operating'
                WHEN a.account_type = 'asset' THEN 'investing'
                ELSE 'financing'
            END,
            a.code, a.name, a.account_type,
            SUM(l.credit - l.debit)::text
         FROM journal_lines l
         INNER JOIN journals j ON j.id = l.journal_id
         INNER JOIN accounting_accounts a ON a.id = l.account_id
         WHERE j.company_id = $1 AND j.state = 'posted'
           AND j.accounting_date BETWEEN $2::date AND $3::date
           AND j.id IN (
                SELECT cash_line.journal_id
                FROM journal_lines cash_line
                INNER JOIN accounting_accounts cash_account ON cash_account.id = cash_line.account_id
                WHERE cash_account.company_id = $1 AND (
                    cash_account.is_cash_equivalent OR EXISTS (
                        SELECT 1 FROM control_accounts c
                        WHERE c.company_id = cash_account.company_id
                          AND c.account_id = cash_account.id
                          AND c.role IN ('default_cash', 'default_bank', 'transfer_clearing')
                    ) OR EXISTS (
                        SELECT 1 FROM bank_accounts registered
                        WHERE registered.company_id = cash_account.company_id
                          AND registered.ledger_account_id = cash_account.id
                    )
                )
           )
           AND NOT (
                a.is_cash_equivalent OR EXISTS (
                    SELECT 1 FROM control_accounts c
                    WHERE c.company_id = a.company_id AND c.account_id = a.id
                      AND c.role IN ('default_cash', 'default_bank', 'transfer_clearing')
                ) OR EXISTS (
                    SELECT 1 FROM bank_accounts registered
                    WHERE registered.company_id = a.company_id
                      AND registered.ledger_account_id = a.id
                )
           )
           AND ($4::uuid[] IS NULL OR j.vertical_id = ANY($4::uuid[]) OR ($5::boolean AND j.vertical_id IS NULL))
         GROUP BY 1, a.code, a.name, a.account_type
         ORDER BY 1, a.code",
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
    let mut operating = Decimal::ZERO;
    let mut investing = Decimal::ZERO;
    let mut financing = Decimal::ZERO;
    let mut lines = Vec::new();
    for row in rows {
        let amount = money(&row.4)?;
        match row.0.as_str() {
            "operating" => operating += amount,
            "investing" => investing += amount,
            _ => financing += amount,
        }
        lines.push(StatementLine {
            code: row.1,
            name: row.2,
            category: row.0,
            amount: format_bhd(amount),
        });
    }
    let net = operating + investing + financing;
    Ok(CashFlow {
        from,
        to,
        basis: CASH_BASIS,
        opening_cash: format_bhd(opening),
        operating: format_bhd(operating),
        investing: format_bhd(investing),
        financing: format_bhd(financing),
        net_change: format_bhd(net),
        closing_cash: format_bhd(closing),
        reconciled: opening + net == closing,
        lines,
        scope: None,
    })
}

pub async fn equity_change(
    pool: &PgPool,
    company_id: Uuid,
    from: &str,
    to: &str,
    filter: &RowFilter,
) -> Result<EquityChange, LedgerError> {
    let (from, to) = parse_range(from, to)?;
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    sqlx::query("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")
        .execute(&mut *tx)
        .await
        .map_err(ledger::database)?;
    let before = equity_position(&mut tx, company_id, &from, false, filter).await?;
    let profit_rows = category_amounts(&mut tx, company_id, &from, &to, filter, false).await?;
    let profit = fold_profit(&profit_rows).profit();
    let movement = equity_movement(&mut tx, company_id, &from, &to, filter).await?;
    let closing = equity_position(&mut tx, company_id, &to, true, filter).await?;
    tx.commit().await.map_err(ledger::database)?;
    Ok(EquityChange {
        from,
        to,
        basis: EQUITY_BASIS,
        opening: format_bhd(before),
        profit: format_bhd(profit),
        other_movements: format_bhd(movement),
        closing: format_bhd(closing),
        reconciled: before + profit + movement == closing,
        scope: None,
    })
}

fn fold_profit(rows: &[(String, String, Decimal, Decimal)]) -> Amounts {
    let mut totals = Amounts {
        revenue: Decimal::ZERO,
        cost_of_sales: Decimal::ZERO,
        operating: Decimal::ZERO,
        other_income: Decimal::ZERO,
        other_expense: Decimal::ZERO,
        finance: Decimal::ZERO,
        tax: Decimal::ZERO,
    };
    for (category, _account_type, credit_normal, debit_normal) in rows {
        match category.as_str() {
            "revenue" => totals.revenue += *credit_normal,
            "cost_of_sales" => totals.cost_of_sales += *debit_normal,
            "operating_expense" => totals.operating += *debit_normal,
            "other_income" => totals.other_income += *credit_normal,
            "other_expense" => totals.other_expense += *debit_normal,
            "finance_cost" => totals.finance += *debit_normal,
            "income_tax" => totals.tax += *debit_normal,
            _ => {}
        }
    }
    totals
}

fn margin(part: Decimal, revenue: Decimal) -> Option<String> {
    if revenue.is_zero() {
        None
    } else {
        Some(format_bhd((part / revenue).round_dp(3)))
    }
}

fn line(row: &(String, String, String, String, String), amount: Decimal) -> StatementLine {
    StatementLine {
        code: row.0.clone(),
        name: row.1.clone(),
        category: row.2.clone(),
        amount: format_bhd(amount),
    }
}

fn money(value: &str) -> Result<Decimal, LedgerError> {
    let text = value.trim();
    let (negative, digits) = match text.strip_prefix('-') {
        Some(rest) => (true, rest),
        None => (false, text),
    };
    let amount = crate::money::parse_amount(digits).map_err(|_| {
        LedgerError::Validation("amount_invalid", "A report amount could not be read.")
    })?;
    Ok(if negative { -amount } else { amount })
}

fn parse_range(from: &str, to: &str) -> Result<(String, String), LedgerError> {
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

async fn comparative(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    from: &str,
    to: &str,
) -> Result<(String, String), LedgerError> {
    let row = sqlx::query_as::<_, (String, String)>(
        "SELECT ($1::date - ($2::date - $1::date) - 1)::text, ($1::date - 1)::text",
    )
    .bind(from)
    .bind(to)
    .fetch_one(&mut **tx)
    .await
    .map_err(ledger::database)?;
    Ok(row)
}

async fn category_amounts(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    from: &str,
    to: &str,
    filter: &RowFilter,
    _inclusive_start: bool,
) -> Result<Vec<(String, String, Decimal, Decimal)>, LedgerError> {
    let rows = sqlx::query_as::<_, (String, String, String, String)>(
        "SELECT a.reporting_category, a.account_type,
                COALESCE(SUM(l.credit - l.debit), 0)::text,
                COALESCE(SUM(l.debit - l.credit), 0)::text
         FROM journal_lines l
         INNER JOIN journals j ON j.id = l.journal_id
         INNER JOIN accounting_accounts a ON a.id = l.account_id
         WHERE j.company_id = $1 AND j.state = 'posted'
           AND j.accounting_date BETWEEN $2::date AND $3::date
           AND ($4::uuid[] IS NULL OR j.vertical_id = ANY($4::uuid[]) OR ($5::boolean AND j.vertical_id IS NULL))
         GROUP BY a.reporting_category, a.account_type",
    )
    .bind(company_id)
    .bind(from)
    .bind(to)
    .bind(filter.ids.clone())
    .bind(filter.unassigned)
    .fetch_all(&mut **tx)
    .await
    .map_err(ledger::database)?;
    rows.into_iter()
        .map(|row| Ok((row.0, row.1, money(&row.2)?, money(&row.3)?)))
        .collect()
}

async fn category_lines(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    from: &str,
    to: &str,
    filter: &RowFilter,
) -> Result<Vec<StatementLine>, LedgerError> {
    let rows = sqlx::query_as::<_, (String, String, String, String, String)>(
        "SELECT a.code, a.name, a.reporting_category, a.account_type,
                COALESCE(SUM(l.credit - l.debit), 0)::text
         FROM journal_lines l
         INNER JOIN journals j ON j.id = l.journal_id
         INNER JOIN accounting_accounts a ON a.id = l.account_id
         WHERE j.company_id = $1 AND j.state = 'posted'
           AND a.account_type IN ('income', 'expense')
           AND j.accounting_date BETWEEN $2::date AND $3::date
           AND ($4::uuid[] IS NULL OR j.vertical_id = ANY($4::uuid[]) OR ($5::boolean AND j.vertical_id IS NULL))
         GROUP BY a.code, a.name, a.reporting_category, a.account_type
         ORDER BY a.code",
    )
    .bind(company_id)
    .bind(from)
    .bind(to)
    .bind(filter.ids.clone())
    .bind(filter.unassigned)
    .fetch_all(&mut **tx)
    .await
    .map_err(ledger::database)?;
    let mut lines = Vec::new();
    for row in rows {
        let credit_normal = money(&row.4)?;
        let amount = if row.3 == "expense" {
            -credit_normal
        } else {
            credit_normal
        };
        if amount.is_zero() {
            continue;
        }
        lines.push(StatementLine {
            code: row.0,
            name: row.1,
            category: row.2,
            amount: format_bhd(amount),
        });
    }
    Ok(lines)
}

async fn account_balances(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    from: Option<&str>,
    to: Option<&str>,
    filter: &RowFilter,
) -> Result<Vec<(String, String, String, String, String)>, LedgerError> {
    sqlx::query_as(
        "SELECT a.code, a.name, a.account_type,
                COALESCE(SUM(l.debit), 0)::text, COALESCE(SUM(l.credit), 0)::text
         FROM accounting_accounts a
         LEFT JOIN journal_lines l ON l.account_id = a.id
         LEFT JOIN journals j ON j.id = l.journal_id AND j.state = 'posted'
           AND ($2::date IS NULL OR j.accounting_date >= $2::date)
           AND ($3::date IS NULL OR j.accounting_date <= $3::date)
           AND ($4::uuid[] IS NULL OR j.vertical_id = ANY($4::uuid[]) OR ($5::boolean AND j.vertical_id IS NULL))
         WHERE a.company_id = $1
         GROUP BY a.code, a.name, a.account_type
         ORDER BY a.code",
    )
    .bind(company_id)
    .bind(from)
    .bind(to)
    .bind(filter.ids.clone())
    .bind(filter.unassigned)
    .fetch_all(&mut **tx)
    .await
    .map_err(ledger::database)
}

async fn cash_position(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    date: &str,
    inclusive: bool,
    filter: &RowFilter,
) -> Result<Decimal, LedgerError> {
    let sql = if inclusive {
        "SELECT COALESCE(SUM(l.debit - l.credit), 0)::text
         FROM journal_lines l
         INNER JOIN journals j ON j.id = l.journal_id
         WHERE j.company_id = $1 AND j.state = 'posted'
           AND j.accounting_date <= $2::date
           AND l.account_id IN (
                SELECT a.id FROM accounting_accounts a
                WHERE a.company_id = $1 AND (
                    a.is_cash_equivalent OR EXISTS (
                        SELECT 1 FROM control_accounts c
                        WHERE c.company_id = a.company_id AND c.account_id = a.id
                          AND c.role IN ('default_cash', 'default_bank', 'transfer_clearing')
                    ) OR EXISTS (
                        SELECT 1 FROM bank_accounts b
                        WHERE b.company_id = a.company_id AND b.ledger_account_id = a.id
                    )
                )
           )
           AND ($3::uuid[] IS NULL OR j.vertical_id = ANY($3::uuid[]) OR ($4::boolean AND j.vertical_id IS NULL))"
    } else {
        "SELECT COALESCE(SUM(l.debit - l.credit), 0)::text
         FROM journal_lines l
         INNER JOIN journals j ON j.id = l.journal_id
         WHERE j.company_id = $1 AND j.state = 'posted'
           AND j.accounting_date < $2::date
           AND l.account_id IN (
                SELECT a.id FROM accounting_accounts a
                WHERE a.company_id = $1 AND (
                    a.is_cash_equivalent OR EXISTS (
                        SELECT 1 FROM control_accounts c
                        WHERE c.company_id = a.company_id AND c.account_id = a.id
                          AND c.role IN ('default_cash', 'default_bank', 'transfer_clearing')
                    ) OR EXISTS (
                        SELECT 1 FROM bank_accounts b
                        WHERE b.company_id = a.company_id AND b.ledger_account_id = a.id
                    )
                )
           )
           AND ($3::uuid[] IS NULL OR j.vertical_id = ANY($3::uuid[]) OR ($4::boolean AND j.vertical_id IS NULL))"
    };
    let value = sqlx::query_scalar::<_, String>(sql)
        .bind(company_id)
        .bind(date)
        .bind(filter.ids.clone())
        .bind(filter.unassigned)
        .fetch_one(&mut **tx)
        .await
        .map_err(ledger::database)?;
    money(&value)
}

async fn equity_position(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    date: &str,
    inclusive: bool,
    filter: &RowFilter,
) -> Result<Decimal, LedgerError> {
    let sql = if inclusive {
        "SELECT COALESCE(SUM(
            CASE
                WHEN a.account_type = 'equity' THEN l.credit - l.debit
                WHEN a.account_type = 'income' THEN l.credit - l.debit
                WHEN a.account_type = 'expense' THEN l.credit - l.debit
                ELSE 0
            END
         ), 0)::text
         FROM journal_lines l
         INNER JOIN journals j ON j.id = l.journal_id
         INNER JOIN accounting_accounts a ON a.id = l.account_id
         WHERE j.company_id = $1 AND j.state = 'posted'
           AND j.accounting_date <= $2::date
           AND a.account_type IN ('equity', 'income', 'expense')
           AND ($3::uuid[] IS NULL OR j.vertical_id = ANY($3::uuid[]) OR ($4::boolean AND j.vertical_id IS NULL))"
    } else {
        "SELECT COALESCE(SUM(
            CASE
                WHEN a.account_type = 'equity' THEN l.credit - l.debit
                WHEN a.account_type = 'income' THEN l.credit - l.debit
                WHEN a.account_type = 'expense' THEN l.credit - l.debit
                ELSE 0
            END
         ), 0)::text
         FROM journal_lines l
         INNER JOIN journals j ON j.id = l.journal_id
         INNER JOIN accounting_accounts a ON a.id = l.account_id
         WHERE j.company_id = $1 AND j.state = 'posted'
           AND j.accounting_date < $2::date
           AND a.account_type IN ('equity', 'income', 'expense')
           AND ($3::uuid[] IS NULL OR j.vertical_id = ANY($3::uuid[]) OR ($4::boolean AND j.vertical_id IS NULL))"
    };
    let value = sqlx::query_scalar::<_, String>(sql)
        .bind(company_id)
        .bind(date)
        .bind(filter.ids.clone())
        .bind(filter.unassigned)
        .fetch_one(&mut **tx)
        .await
        .map_err(ledger::database)?;
    money(&value)
}

async fn equity_movement(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    from: &str,
    to: &str,
    filter: &RowFilter,
) -> Result<Decimal, LedgerError> {
    let value = sqlx::query_scalar::<_, String>(
        "SELECT COALESCE(SUM(l.credit - l.debit), 0)::text
         FROM journal_lines l
         INNER JOIN journals j ON j.id = l.journal_id
         INNER JOIN accounting_accounts a ON a.id = l.account_id
         WHERE j.company_id = $1 AND j.state = 'posted'
           AND a.account_type = 'equity'
           AND j.accounting_date BETWEEN $2::date AND $3::date
           AND ($4::uuid[] IS NULL OR j.vertical_id = ANY($4::uuid[]) OR ($5::boolean AND j.vertical_id IS NULL))",
    )
    .bind(company_id)
    .bind(from)
    .bind(to)
    .bind(filter.ids.clone())
    .bind(filter.unassigned)
    .fetch_one(&mut **tx)
    .await
    .map_err(ledger::database)?;
    money(&value)
}
