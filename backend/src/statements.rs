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
    /// Revenue plus other income. Net profit is this minus total expenses.
    pub total_income: String,
    /// Cost of sales, operating and other expenses, finance costs and income tax.
    pub total_expenses: String,
    pub vat_summary: VatSummary,
    /// Document totals including VAT, for reference beside the statement.
    pub gross_totals: GrossTotals,
    pub net_margin: Option<String>,
    pub comparative_net_profit: String,
    /// The same totals for the comparative period, for a side-by-side column.
    pub comparative: ProfitTotals,
    pub lines: Vec<StatementLine>,
    /// What makes up each total: revenue by business line, and each expense
    /// section by expense category (the account name for postings without
    /// one). The lines of a section add up to that section's total.
    pub breakdown: Vec<ProfitLine>,
    /// Classification gaps a reader must know about. The figures themselves
    /// are never adjusted to hide them.
    pub notices: Vec<String>,
    pub scope: Option<ReportScope>,
}

#[derive(Debug, Clone, Serialize)]
pub struct ProfitTotals {
    pub revenue: String,
    pub cost_of_sales: String,
    pub gross_profit: String,
    /// None without direct costs, as for the period itself.
    pub gross_margin: Option<String>,
    pub operating_expenses: String,
    pub operating_profit: String,
    pub other_income: String,
    pub other_expenses: String,
    pub finance_costs: String,
    pub income_tax: String,
    pub net_profit: String,
    pub net_margin: Option<String>,
}

impl ProfitTotals {
    fn from_amounts(totals: &Amounts) -> Self {
        Self {
            revenue: format_bhd(totals.revenue),
            cost_of_sales: format_bhd(totals.cost_of_sales),
            gross_profit: format_bhd(totals.revenue - totals.cost_of_sales),
            // The period's own notice already explains a missing margin.
            gross_margin: gross_margin(totals, &mut Vec::new()),
            operating_expenses: format_bhd(totals.operating),
            operating_profit: format_bhd(totals.revenue - totals.cost_of_sales - totals.operating),
            other_income: format_bhd(totals.other_income),
            other_expenses: format_bhd(totals.other_expense),
            finance_costs: format_bhd(totals.finance),
            income_tax: format_bhd(totals.tax),
            net_profit: format_bhd(totals.profit()),
            net_margin: margin(totals.profit(), totals.revenue),
        }
    }
}

#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct ProfitLine {
    /// The reporting category the line belongs to, such as revenue or operating_expense.
    pub section: String,
    pub label: String,
    pub amount: String,
    pub comparative: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct VatSummary {
    pub output_vat: Option<String>,
    pub recoverable_input_vat: Option<String>,
    pub net_movement: Option<String>,
}

/// What the posted documents came to including VAT: not income or expense,
/// but what customers were billed and what was spent.
#[derive(Debug, Clone, Serialize)]
pub struct GrossTotals {
    /// Sales invoices and customer charges: their income plus output VAT.
    pub sales_incl_vat: String,
    /// Customer credit notes the same way, as a positive amount.
    pub credit_notes_incl_vat: String,
    /// Sales less credit notes.
    pub net_sales_incl_vat: String,
    /// Expenses, supplier bills and charges less supplier credits: what they
    /// charged to expense accounts plus their input VAT.
    pub purchases_incl_vat: String,
    /// Manual journals on the VAT accounts, debit positive: VAT paid to the
    /// tax authority and VAT adjustments.
    pub vat_settled: String,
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
    fn income(&self) -> Decimal {
        self.revenue + self.other_income
    }

    fn expenses(&self) -> Decimal {
        self.cost_of_sales + self.operating + self.other_expense + self.finance + self.tax
    }

    fn profit(&self) -> Decimal {
        self.income() - self.expenses()
    }
}

const NO_DIRECT_COSTS: &str = "No direct costs (cost of sales) are posted in these dates, so gross profit equals revenue and no gross margin is shown. Costs of delivering customer work, such as carrier, customs, or subcontractor charges, belong in a direct-cost expense category.";
const UNCLASSIFIED: &str = "Some income or expense accounts have no profit and loss classification and are left out of these totals. Give each account a reporting category in the chart of accounts.";

/// Gross margin is not shown while direct costs are missing: 100 percent
/// would look like a result when it is a classification gap.
fn gross_margin(totals: &Amounts, notices: &mut Vec<String>) -> Option<String> {
    if totals.revenue > Decimal::ZERO && totals.cost_of_sales.is_zero() {
        notices.push(NO_DIRECT_COSTS.to_owned());
        return None;
    }
    margin(totals.revenue - totals.cost_of_sales, totals.revenue)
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
    let (vat_summary, gross_totals) = period_vat(&mut tx, company_id, &from, &to, filter).await?;
    let previous = category_amounts(
        &mut tx,
        company_id,
        &compare_from,
        &compare_to,
        filter,
        false,
    )
    .await?;
    let breakdown = merge_breakdown(
        section_lines(&mut tx, company_id, &from, &to, filter).await?,
        section_lines(&mut tx, company_id, &compare_from, &compare_to, filter).await?,
    );
    tx.commit().await.map_err(ledger::database)?;
    let totals = fold_profit(&current);
    let comparative = fold_profit(&previous);
    let mut notices = Vec::new();
    let gross_margin = gross_margin(&totals, &mut notices);
    if lines
        .iter()
        .any(|line| !PROFIT_CATEGORIES.contains(&line.category.as_str()))
    {
        notices.push(UNCLASSIFIED.to_owned());
    }
    Ok(ProfitAndLoss {
        from,
        to,
        compare_from,
        compare_to,
        basis: PROFIT_BASIS,
        revenue: format_bhd(totals.revenue),
        cost_of_sales: format_bhd(totals.cost_of_sales),
        gross_profit: format_bhd(totals.revenue - totals.cost_of_sales),
        gross_margin,
        operating_expenses: format_bhd(totals.operating),
        operating_profit: format_bhd(totals.revenue - totals.cost_of_sales - totals.operating),
        other_income: format_bhd(totals.other_income),
        other_expenses: format_bhd(totals.other_expense),
        finance_costs: format_bhd(totals.finance),
        income_tax: format_bhd(totals.tax),
        net_profit: format_bhd(totals.profit()),
        total_income: format_bhd(totals.income()),
        total_expenses: format_bhd(totals.expenses()),
        vat_summary,
        gross_totals,
        net_margin: margin(totals.profit(), totals.revenue),
        comparative_net_profit: format_bhd(comparative.profit()),
        comparative: ProfitTotals::from_amounts(&comparative),
        lines,
        breakdown,
        notices,
        scope: None,
    })
}

async fn period_vat(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    from: &str,
    to: &str,
    filter: &RowFilter,
) -> Result<(VatSummary, GrossTotals), LedgerError> {
    // Posting functions assign these VAT line descriptions, including on credits
    // and charges. Reversals copy them and swap the actual BHD debits/credits.
    // Restrict them to their originating document workflow: a settlement or a
    // manual journal can use the same account and description.
    // Keep retired tax-code mappings usable for historical periods when there
    // are no active standard codes.
    // A document's amount including VAT is what it posted to income or expense
    // accounts plus its VAT lines; a reversal counts against its original.
    // Manual journals on a VAT account are VAT paid to or received from the
    // tax authority, or VAT adjustments.
    let row = sqlx::query_as::<_, (Option<String>, Option<String>, String, String, String, String)>(
        "WITH RECURSIVE origins AS (
            SELECT j.id AS journal_id, j.source_kind, j.reversal_of_journal_id
            FROM journals j
            WHERE j.company_id = $1 AND j.state = 'posted'
              AND j.accounting_date BETWEEN $2::date AND $3::date
              AND ($4::uuid[] IS NULL OR j.vertical_id = ANY($4) OR ($5 AND j.vertical_id IS NULL))
            UNION ALL
            SELECT o.journal_id, j.source_kind, j.reversal_of_journal_id
            FROM origins o JOIN journals j ON j.id = o.reversal_of_journal_id
            WHERE j.company_id = $1
         ), vat_accounts AS (
            SELECT output_account_id AS id FROM tax_codes
             WHERE company_id = $1 AND output_account_id IS NOT NULL
            UNION
            SELECT input_account_id FROM tax_codes
             WHERE company_id = $1 AND input_account_id IS NOT NULL
            UNION
            SELECT account_id FROM control_accounts
             WHERE company_id = $1 AND role IN ('vat_output', 'vat_input')
         ), lines AS (
            SELECT o.source_kind, l.debit, l.credit, l.account_id, a.account_type,
                   l.description IN ('Output VAT', 'Output VAT credit', 'Output VAT charge') AS output_vat,
                   l.description IN ('Input VAT', 'Input VAT credit', 'Input VAT charge') AS input_vat
            FROM origins o
            JOIN journal_lines l ON l.journal_id = o.journal_id
            JOIN accounting_accounts a ON a.id = l.account_id
            WHERE o.reversal_of_journal_id IS NULL
         ), movement AS (
            SELECT SUM(credit - debit) FILTER (
                     WHERE source_kind IN ('sales_invoice', 'customer_credit', 'customer_charge') AND output_vat
                   ) AS output,
                   SUM(debit - credit) FILTER (
                     WHERE source_kind IN ('supplier_bill', 'direct_expense', 'supplier_credit', 'supplier_charge') AND input_vat
                   ) AS input,
                   SUM(credit - debit) FILTER (
                     WHERE source_kind IN ('sales_invoice', 'customer_charge') AND (account_type = 'income' OR output_vat)
                   ) AS sales,
                   SUM(debit - credit) FILTER (
                     WHERE source_kind = 'customer_credit' AND (account_type = 'income' OR output_vat)
                   ) AS credits,
                   SUM(debit - credit) FILTER (
                     WHERE source_kind IN ('supplier_bill', 'direct_expense', 'supplier_credit', 'supplier_charge')
                       AND (account_type = 'expense' OR input_vat)
                   ) AS purchases,
                   SUM(debit - credit) FILTER (
                     WHERE source_kind IS NULL AND account_id IN (SELECT id FROM vat_accounts)
                   ) AS settled
            FROM lines
         ), mappings AS (
            SELECT COALESCE(bool_and(output_account_id IS NOT NULL) FILTER (WHERE active),
                            bool_or(output_account_id IS NOT NULL)) AS output,
                   COALESCE(bool_and(input_account_id IS NOT NULL) FILTER (WHERE active),
                            bool_or(input_account_id IS NOT NULL)) AS input
            FROM tax_codes WHERE company_id = $1 AND treatment = 'standard'
         )
         SELECT CASE WHEN COALESCE(m.output, EXISTS (SELECT 1 FROM control_accounts WHERE company_id = $1 AND role = 'vat_output'))
                     THEN COALESCE(v.output, 0)::text END,
                CASE WHEN COALESCE(m.input, EXISTS (SELECT 1 FROM control_accounts WHERE company_id = $1 AND role = 'vat_input'))
                     THEN COALESCE(v.input, 0)::text END,
                COALESCE(v.sales, 0)::text,
                COALESCE(v.credits, 0)::text,
                COALESCE(v.purchases, 0)::text,
                COALESCE(v.settled, 0)::text
         FROM mappings m CROSS JOIN movement v",
    )
    .bind(company_id)
    .bind(from)
    .bind(to)
    .bind(&filter.ids)
    .bind(filter.unassigned)
    .fetch_one(&mut **tx)
    .await
    .map_err(ledger::database)?;
    let (output, input, sales, credits, purchases, settled) = row;
    let output = output.as_deref().map(money).transpose()?;
    let input = input.as_deref().map(money).transpose()?;
    let sales = money(&sales)?;
    let credits = money(&credits)?;
    Ok((
        VatSummary {
            output_vat: output.map(format_bhd),
            recoverable_input_vat: input.map(format_bhd),
            net_movement: output.zip(input).map(|(o, i)| format_bhd(o - i)),
        },
        GrossTotals {
            sales_incl_vat: format_bhd(sales),
            credit_notes_incl_vat: format_bhd(credits),
            net_sales_incl_vat: format_bhd(sales - credits),
            purchases_incl_vat: format_bhd(money(&purchases)?),
            vat_settled: format_bhd(money(&settled)?),
        },
    ))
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

/// The reporting categories the profit and loss adds up. The ledger allows no
/// other category on an income or expense account (migration 0010).
const PROFIT_CATEGORIES: [&str; 7] = [
    "revenue",
    "cost_of_sales",
    "operating_expense",
    "other_income",
    "other_expense",
    "finance_cost",
    "income_tax",
];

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

/// A margin as a percentage of revenue with two decimals, the same figure the
/// business results report shows. No revenue, or negative revenue after
/// credit notes, gives no margin: the percentage would mislead.
fn margin(part: Decimal, revenue: Decimal) -> Option<String> {
    if revenue <= Decimal::ZERO {
        None
    } else {
        Some(crate::business_results::margin_text(part, revenue))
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

/// The amounts behind each profit and loss total, from the same posted
/// journal lines as [`category_amounts`]: revenue by the journal's business
/// line, every other section by the expense category of the expense or bill
/// that posted it (a reversal counts against its original), or by the account
/// name for a posting with no category, such as a manual journal.
async fn section_lines(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    from: &str,
    to: &str,
    filter: &RowFilter,
) -> Result<Vec<(String, String, Decimal)>, LedgerError> {
    let rows = sqlx::query_as::<_, (String, String, String)>(
        "WITH posted AS (
            SELECT l.debit, l.credit, a.reporting_category AS section, a.name AS account_name,
                   j.vertical_id,
                   COALESCE(o.source_kind, j.source_kind) AS source_kind,
                   COALESCE(o.source_id, j.source_id) AS source_id
              FROM journal_lines l
              JOIN journals j ON j.id = l.journal_id
              LEFT JOIN journals o ON o.id = j.reversal_of_journal_id AND o.company_id = j.company_id
              JOIN accounting_accounts a ON a.id = l.account_id
             WHERE j.company_id = $1 AND j.state = 'posted'
               AND a.account_type IN ('income', 'expense')
               AND j.accounting_date BETWEEN $2::date AND $3::date
               AND ($4::uuid[] IS NULL OR j.vertical_id = ANY($4::uuid[]) OR ($5::boolean AND j.vertical_id IS NULL))
         )
         SELECT p.section,
                CASE WHEN p.section = 'revenue'
                     THEN COALESCE(v.name, 'No business line')
                     ELSE COALESCE(c.name, p.account_name) END,
                SUM(CASE WHEN p.section IN ('revenue', 'other_income')
                         THEN p.credit - p.debit ELSE p.debit - p.credit END)::text
           FROM posted p
           LEFT JOIN business_verticals v ON v.id = p.vertical_id AND v.company_id = $1
           LEFT JOIN direct_expenses e ON p.source_kind = 'direct_expense' AND e.id = p.source_id AND e.company_id = $1
           LEFT JOIN supplier_bills b ON p.source_kind = 'supplier_bill' AND b.id = p.source_id AND b.company_id = $1
           LEFT JOIN expense_categories c ON c.id = COALESCE(e.category_id, b.category_id) AND c.company_id = $1
          GROUP BY 1, 2",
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
        .filter(|row| PROFIT_CATEGORIES.contains(&row.0.as_str()))
        .map(|row| Ok((row.0, row.1, money(&row.2)?)))
        .collect()
}

/// Puts the period and comparative amounts side by side. Sections keep the
/// statement order; inside a section the largest current amount comes first.
/// A line that is zero in both periods is left out.
fn merge_breakdown(
    current: Vec<(String, String, Decimal)>,
    previous: Vec<(String, String, Decimal)>,
) -> Vec<ProfitLine> {
    let mut merged: std::collections::BTreeMap<(String, String), (Decimal, Decimal)> =
        std::collections::BTreeMap::new();
    for (section, label, amount) in current {
        merged.entry((section, label)).or_default().0 += amount;
    }
    for (section, label, amount) in previous {
        merged.entry((section, label)).or_default().1 += amount;
    }
    let order = |section: &str| {
        PROFIT_CATEGORIES
            .iter()
            .position(|known| *known == section)
            .unwrap_or(PROFIT_CATEGORIES.len())
    };
    let mut lines: Vec<_> = merged
        .into_iter()
        .filter(|(_, (now, before))| !now.is_zero() || !before.is_zero())
        .collect();
    lines.sort_by(
        |((a_section, a_label), (a_now, a_before)), ((b_section, b_label), (b_now, b_before))| {
            order(a_section)
                .cmp(&order(b_section))
                .then(b_now.cmp(a_now))
                .then(b_before.cmp(a_before))
                .then(a_label.cmp(b_label))
        },
    );
    lines
        .into_iter()
        .map(|((section, label), (now, before))| ProfitLine {
            section,
            label,
            amount: format_bhd(now),
            comparative: format_bhd(before),
        })
        .collect()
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

#[cfg(test)]
mod tests {
    use super::{fold_profit, gross_margin, margin, merge_breakdown};
    use rust_decimal::Decimal;

    #[test]
    fn breakdown_keeps_statement_order_largest_first_and_both_periods() {
        let line = |section: &str, label: &str, fils: i64| {
            (section.to_owned(), label.to_owned(), Decimal::new(fils, 3))
        };
        let lines = merge_breakdown(
            vec![
                line("operating_expense", "GOSI", 85_600_750),
                line("operating_expense", "Rent", 111_846_990),
                line("revenue", "Zoom Real Estate", 75_295_262),
                line("revenue", "Zoom Warehousing", 103_370_636),
                line("operating_expense", "Nothing", 0),
            ],
            vec![
                line("revenue", "Zoom Real Estate", 1_900_000),
                line("other_expense", "Bank fees", 5_000),
            ],
        );
        let shown: Vec<_> = lines
            .iter()
            .map(|l| {
                (
                    l.section.as_str(),
                    l.label.as_str(),
                    l.amount.as_str(),
                    l.comparative.as_str(),
                )
            })
            .collect();
        assert_eq!(
            shown,
            vec![
                ("revenue", "Zoom Warehousing", "103370.636", "0.000"),
                ("revenue", "Zoom Real Estate", "75295.262", "1900.000"),
                ("operating_expense", "Rent", "111846.990", "0.000"),
                ("operating_expense", "GOSI", "85600.750", "0.000"),
                ("other_expense", "Bank fees", "0.000", "5.000"),
            ]
        );
    }

    fn row(category: &str, credit_normal: i64) -> (String, String, Decimal, Decimal) {
        let amount = Decimal::new(credit_normal, 3);
        (category.to_owned(), String::new(), amount, -amount)
    }

    #[test]
    fn bahrain_vat_example_profit_excludes_vat() {
        // Brief example 2: sales 10,000, direct costs 3,000, operating 2,000.
        // VAT sits in balance-sheet accounts, so no VAT row reaches the fold.
        let totals = fold_profit(&[
            row("revenue", 10_000_000),
            row("cost_of_sales", -3_000_000),
            row("operating_expense", -2_000_000),
        ]);
        let mut notices = Vec::new();
        assert_eq!(
            gross_margin(&totals, &mut notices).as_deref(),
            Some("70.00")
        );
        assert!(notices.is_empty());
        assert_eq!(totals.income(), Decimal::new(10_000_000, 3));
        assert_eq!(totals.expenses(), Decimal::new(5_000_000, 3));
        assert_eq!(totals.profit(), Decimal::new(5_000_000, 3));
        assert_eq!(
            margin(totals.profit(), totals.revenue).as_deref(),
            Some("50.00")
        );
    }

    #[test]
    fn missing_direct_costs_withhold_the_gross_margin_with_a_notice() {
        let totals = fold_profit(&[
            row("revenue", 176_291_600),
            row("operating_expense", -12_125_507),
            row("other_expense", -1_650_000),
        ]);
        let mut notices = Vec::new();
        assert_eq!(gross_margin(&totals, &mut notices), None);
        assert_eq!(notices.len(), 1);
        // The profit figure itself is not changed.
        assert_eq!(totals.profit(), Decimal::new(162_516_093, 3));
        let mut none = Vec::new();
        assert_eq!(gross_margin(&fold_profit(&[]), &mut none), None);
        assert!(none.is_empty(), "no revenue is not a classification gap");
    }

    #[test]
    fn negative_revenue_has_no_margin() {
        assert_eq!(margin(Decimal::new(-5, 0), Decimal::new(-10, 0)), None);
    }

    #[test]
    fn margin_is_a_percentage_of_revenue() {
        let revenue = Decimal::new(176_291_600, 3);
        assert_eq!(margin(revenue, revenue).as_deref(), Some("100.00"));
        assert_eq!(
            margin(Decimal::new(162_516_093, 3), revenue).as_deref(),
            Some("92.19")
        );
        assert_eq!(margin(Decimal::ONE, Decimal::ZERO), None);
    }
}
