//! Foreign-currency drafts, locked rates, and settlement differences.
//!
//! The ledger stays in Bahraini dinar. A foreign document stores the rate that
//! was used and the foreign amounts beside the dinar amounts. Posting reads
//! those stored figures. A later quote does not change them.

use rust_decimal::Decimal;
use sha2::{Digest, Sha256};
use sqlx::PgConnection;
use std::str::FromStr;
use uuid::Uuid;

use crate::currencies::{self, CurrencyInput, CurrencyView, LockedRates, OpenForeign};
use crate::ledger::{self, LedgerError};
use crate::sales_math::{self, format_money};

#[derive(Clone, Debug)]
pub struct StoredForeignLine {
    pub quantity: Decimal,
    pub unit_price: Decimal,
    pub discount_kind: String,
    pub discount_value: Decimal,
    pub net: Decimal,
    pub tax: Decimal,
}

#[derive(Clone, Debug)]
pub struct PlannedSlice {
    pub document_id: Uuid,
    pub document_kind: &'static str,
    pub foreign_amount: Decimal,
    pub carrying: Decimal,
    pub cash: Decimal,
}

#[derive(Clone, Debug)]
pub struct SettlementPlan {
    pub carrying: Decimal,
    pub cash: Decimal,
    pub difference: Decimal,
    pub rate: Decimal,
    pub rate_date: String,
    pub source: String,
    pub note: String,
    pub vertical_id: Option<Uuid>,
    pub slices: Vec<PlannedSlice>,
}

pub fn lock_input(input: &CurrencyInput, document_date: &str) -> Result<LockedRates, LedgerError> {
    currencies::lock_rates(input, document_date).map_err(invalid)
}

pub fn invalid(code: &'static str) -> LedgerError {
    LedgerError::Validation(code, currencies::user_message(code))
}

#[derive(Clone, Debug)]
pub struct SettlementQuote {
    pub rate: String,
    pub date: String,
    pub source: String,
    pub note: String,
}

pub fn settlement_quote(input: &CurrencyInput) -> Result<Option<SettlementQuote>, LedgerError> {
    let rate = trimmed(&input.settlement_rate);
    let date = trimmed(&input.settlement_rate_date);
    let source = trimmed(&input.settlement_rate_source);
    let note = trimmed(&input.settlement_rate_note);
    if rate.is_none() && date.is_none() && source.is_none() && note.is_none() {
        return Ok(None);
    }
    let rate = rate.ok_or_else(|| invalid("settlement_rate_required"))?;
    let parsed = currencies::parse_rate(&rate).map_err(|_| invalid("settlement_rate_required"))?;
    let date = date.ok_or_else(|| invalid("rate_documentation"))?;
    if date.len() != 10 {
        return Err(invalid("rate_date"));
    }
    let source = source.ok_or_else(|| invalid("rate_documentation"))?;
    let note = note.ok_or_else(|| invalid("rate_documentation"))?;
    if source.chars().count() < 3
        || note.chars().count() < 3
        || source.chars().count() > 200
        || note.chars().count() > 200
    {
        return Err(invalid("rate_documentation"));
    }
    Ok(Some(SettlementQuote {
        rate: currencies::format_rate(parsed),
        date,
        source,
        note,
    }))
}

fn trimmed(value: &Option<String>) -> Option<String> {
    value
        .as_deref()
        .map(str::trim)
        .filter(|text| !text.is_empty())
        .map(str::to_owned)
}

pub async fn store(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    kind: &str,
    document_id: Uuid,
    locked: &LockedRates,
    lines: &[StoredForeignLine],
    settlement: Option<&SettlementQuote>,
) -> Result<(), LedgerError> {
    if locked.code == currencies::ACCOUNTING_CURRENCY || lines.is_empty() {
        return clear(&mut *tx, kind, document_id).await;
    }
    let mut subtotal = Decimal::ZERO;
    let mut discount = Decimal::ZERO;
    let mut tax = Decimal::ZERO;
    let mut total = Decimal::ZERO;
    for line in lines {
        let extended = currencies::round_minor(line.quantity * line.unit_price, locked.minor_units);
        subtotal += extended;
        let line_discount = extended - line.net;
        discount += line_discount;
        tax += line.tax;
        total += line.net + line.tax;
    }
    sqlx::query("DELETE FROM document_currencies WHERE document_kind = $1 AND document_id = $2")
        .bind(kind)
        .bind(document_id)
        .execute(&mut **tx)
        .await
        .map_err(ledger::database)?;
    sqlx::query(
        "INSERT INTO document_currencies (
            company_id, document_kind, document_id, currency_code, accounting_rate, vat_rate,
            rate_date, rate_source, rate_note, supply_date, tax_point_date,
            foreign_subtotal, foreign_discount, foreign_tax, foreign_total, rates_locked,
            settlement_rate, settlement_rate_date, settlement_rate_source, settlement_rate_note
         ) VALUES (
            $1, $2, $3, $4, $5::numeric, $6::numeric, $7::date, $8, $9, $10::date, $11::date,
            $12::numeric, $13::numeric, $14::numeric, $15::numeric, false,
            $16::numeric, $17::date, $18, $19
         )",
    )
    .bind(company_id)
    .bind(kind)
    .bind(document_id)
    .bind(&locked.code)
    .bind(currencies::format_rate(locked.accounting_rate))
    .bind(currencies::format_rate(locked.vat_rate))
    .bind(&locked.rate_date)
    .bind(&locked.rate_source)
    .bind(&locked.rate_note)
    .bind(&locked.supply_date)
    .bind(&locked.tax_point_date)
    .bind(currencies::format_foreign(subtotal, locked.minor_units))
    .bind(currencies::format_foreign(discount, locked.minor_units))
    .bind(currencies::format_foreign(tax, locked.minor_units))
    .bind(currencies::format_foreign(total, locked.minor_units))
    .bind(settlement.map(|item| item.rate.clone()))
    .bind(settlement.map(|item| item.date.clone()))
    .bind(settlement.map(|item| item.source.clone()))
    .bind(settlement.map(|item| item.note.clone()))
    .execute(&mut **tx)
    .await
    .map_err(ledger::database)?;
    for (index, line) in lines.iter().enumerate() {
        sqlx::query(
            "INSERT INTO document_currency_lines (
                company_id, document_kind, document_id, line_number, foreign_quantity,
                foreign_unit_price, foreign_discount_kind, foreign_discount_value,
                foreign_net, foreign_tax
             ) VALUES (
                $1, $2, $3, $4, $5::numeric, $6::numeric, $7, $8::numeric, $9::numeric, $10::numeric
             )",
        )
        .bind(company_id)
        .bind(kind)
        .bind(document_id)
        .bind((index + 1) as i32)
        .bind(sales_math::format_places(line.quantity, 4))
        .bind(currencies::format_foreign(
            line.unit_price,
            locked.minor_units,
        ))
        .bind(&line.discount_kind)
        .bind(if line.discount_kind == "percent" {
            sales_math::format_places(line.discount_value, 4)
        } else {
            currencies::format_foreign(line.discount_value, locked.minor_units)
        })
        .bind(currencies::format_foreign(line.net, locked.minor_units))
        .bind(currencies::format_foreign(line.tax, locked.minor_units))
        .execute(&mut **tx)
        .await
        .map_err(ledger::database)?;
    }
    Ok(())
}

pub async fn clear(
    conn: &mut PgConnection,
    kind: &str,
    document_id: Uuid,
) -> Result<(), LedgerError> {
    sqlx::query("DELETE FROM document_currencies WHERE document_kind = $1 AND document_id = $2 AND NOT rates_locked")
        .bind(kind)
        .bind(document_id)
        .execute(&mut *conn)
        .await
        .map_err(ledger::database)?;
    Ok(())
}

pub async fn view(
    conn: &mut PgConnection,
    kind: &str,
    document_id: Uuid,
    bhd_total: &str,
) -> Result<CurrencyView, LedgerError> {
    load_view(conn, kind, document_id, bhd_total).await
}

async fn load_view(
    conn: &mut PgConnection,
    kind: &str,
    document_id: Uuid,
    bhd_total: &str,
) -> Result<CurrencyView, LedgerError> {
    let row = sqlx::query_as::<
        _,
        (
            String,
            String,
            String,
            String,
            String,
            String,
            String,
            String,
            String,
            String,
            bool,
        ),
    >(
        "SELECT currency_code, accounting_rate::text, vat_rate::text, rate_date::text, rate_source,
                rate_note, supply_date::text, tax_point_date::text, foreign_total::text,
                (
                    foreign_total - COALESCE((
                        SELECT SUM(foreign_amount) FROM settlement_slices
                        WHERE document_kind = document_currencies.document_kind
                          AND document_id = document_currencies.document_id
                          AND released_on IS NULL
                    ), 0)
                )::text,
                rates_locked
         FROM document_currencies
         WHERE document_kind = $1 AND document_id = $2",
    )
    .bind(kind)
    .bind(document_id)
    .fetch_optional(&mut *conn)
    .await
    .map_err(ledger::database)?;
    let Some((
        code,
        accounting,
        vat,
        rate_date,
        source,
        note,
        supply,
        tax_point,
        foreign_total,
        foreign_open,
        locked_flag,
    )) = row
    else {
        return Ok(CurrencyView::bhd(bhd_total));
    };
    let entry = currencies::find(&code).ok_or_else(|| invalid("unknown_currency"))?;
    let minor = entry.minor_units.unwrap_or(2);
    let accounting_rate = Decimal::from_str(&accounting).map_err(|_| invalid("exchange_rate"))?;
    let vat_rate = Decimal::from_str(&vat).map_err(|_| invalid("exchange_rate"))?;
    let foreign_total = Decimal::from_str(&foreign_total).map_err(|_| invalid("amount_invalid"))?;
    let foreign_open = Decimal::from_str(&foreign_open).map_err(|_| invalid("amount_invalid"))?;
    let bhd = Decimal::from_str(bhd_total).unwrap_or(Decimal::ZERO);
    let mut view = currencies::CurrencyView::from_locked(
        &currencies::LockedRates {
            code: code.clone(),
            name: entry.name.to_owned(),
            minor_units: minor,
            accounting_rate,
            vat_rate,
            rate_date,
            rate_source: source,
            rate_note: note,
            supply_date: supply,
            tax_point_date: tax_point,
            direction: currencies::direction(&code, accounting_rate),
            vat_direction: currencies::direction(&code, vat_rate),
        },
        foreign_total,
        Some(foreign_open),
        bhd,
        locked_flag,
    );
    view.nbr_note = currencies::NBR_NOTE.to_owned();
    Ok(view)
}

pub async fn foreign_prices(
    conn: &mut PgConnection,
    kind: &str,
    document_id: Uuid,
) -> Result<Vec<(i32, String, String, String)>, LedgerError> {
    let rows = sqlx::query_as::<_, (i32, String, String, String, String)>(
        "SELECT l.line_number, l.foreign_unit_price::text, l.foreign_net::text, l.foreign_tax::text,
                c.currency_code
         FROM document_currency_lines l
         INNER JOIN document_currencies c
           ON c.document_kind = l.document_kind AND c.document_id = l.document_id
         WHERE l.document_kind = $1 AND l.document_id = $2
         ORDER BY l.line_number",
    )
    .bind(kind)
    .bind(document_id)
    .fetch_all(&mut *conn)
    .await
    .map_err(ledger::database)?;
    let mut prices = Vec::new();
    for (line, unit, net, tax, code) in rows {
        let minor = currencies::find(&code)
            .and_then(|entry| entry.minor_units)
            .unwrap_or(2);
        let unit = Decimal::from_str(&unit).map_err(|_| invalid("amount_invalid"))?;
        let net = Decimal::from_str(&net).map_err(|_| invalid("amount_invalid"))?;
        let tax = Decimal::from_str(&tax).map_err(|_| invalid("amount_invalid"))?;
        prices.push((
            line,
            currencies::format_foreign(unit, minor),
            currencies::format_foreign(net, minor),
            currencies::format_foreign(tax, minor),
        ));
    }
    Ok(prices)
}

pub async fn copy(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    from_kind: &str,
    from_id: Uuid,
    to_kind: &str,
    to_id: Uuid,
) -> Result<(), LedgerError> {
    sqlx::query(
        "INSERT INTO document_currencies (
            company_id, document_kind, document_id, currency_code, accounting_rate, vat_rate,
            rate_date, rate_source, rate_note, supply_date, tax_point_date,
            foreign_subtotal, foreign_discount, foreign_tax, foreign_total, rates_locked
         )
         SELECT company_id, $3, $4, currency_code, accounting_rate, vat_rate,
                rate_date, rate_source, rate_note, supply_date, tax_point_date,
                foreign_subtotal, foreign_discount, foreign_tax, foreign_total, false
         FROM document_currencies
         WHERE document_kind = $1 AND document_id = $2
         ON CONFLICT (document_kind, document_id) DO NOTHING",
    )
    .bind(from_kind)
    .bind(from_id)
    .bind(to_kind)
    .bind(to_id)
    .execute(&mut **tx)
    .await
    .map_err(ledger::database)?;
    sqlx::query(
        "INSERT INTO document_currency_lines (
            company_id, document_kind, document_id, line_number, foreign_quantity,
            foreign_unit_price, foreign_discount_kind, foreign_discount_value, foreign_net, foreign_tax
         )
         SELECT company_id, $3, $4, line_number, foreign_quantity, foreign_unit_price,
                foreign_discount_kind, foreign_discount_value, foreign_net, foreign_tax
         FROM document_currency_lines
         WHERE document_kind = $1 AND document_id = $2
         ON CONFLICT (document_kind, document_id, line_number) DO NOTHING",
    )
    .bind(from_kind)
    .bind(from_id)
    .bind(to_kind)
    .bind(to_id)
    .execute(&mut **tx)
    .await
    .map_err(ledger::database)?;
    Ok(())
}

pub async fn lock(
    conn: &mut PgConnection,
    kind: &str,
    document_id: Uuid,
) -> Result<(), LedgerError> {
    sqlx::query(
        "UPDATE document_currencies SET rates_locked = true
         WHERE document_kind = $1 AND document_id = $2 AND NOT rates_locked",
    )
    .bind(kind)
    .bind(document_id)
    .execute(&mut *conn)
    .await
    .map_err(ledger::database)?;
    Ok(())
}

pub async fn arm(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    kind: &str,
    document_id: Uuid,
) -> Result<(), LedgerError> {
    let header = sqlx::query_as::<_, (String, String, String)>(
        "SELECT currency_code, accounting_rate::text, vat_rate::text
         FROM document_currencies WHERE document_kind = $1 AND document_id = $2",
    )
    .bind(kind)
    .bind(document_id)
    .fetch_optional(&mut **tx)
    .await
    .map_err(ledger::database)?;
    let Some((code, accounting, vat)) = header else {
        return Ok(());
    };
    if code == currencies::ACCOUNTING_CURRENCY {
        return Ok(());
    }
    let accounting_rate = Decimal::from_str(&accounting).map_err(|_| invalid("exchange_rate"))?;
    let vat_rate = Decimal::from_str(&vat).map_err(|_| invalid("exchange_rate"))?;
    let entry = currencies::find(&code).ok_or_else(|| invalid("unknown_currency"))?;
    let minor = entry.minor_units.ok_or_else(|| invalid("not_a_currency"))?;
    let lines = foreign_accounting_lines(&mut *tx, kind, document_id).await?;
    for line in &lines {
        let converted = currencies::convert_line(
            line.quantity,
            line.foreign_unit_price,
            &line.foreign_discount_kind,
            line.foreign_discount_value,
            line.tax_percent,
            &LockedRates {
                code: code.clone(),
                name: entry.name.to_owned(),
                minor_units: minor,
                accounting_rate,
                vat_rate,
                rate_date: String::new(),
                rate_source: "stored".to_owned(),
                rate_note: "stored".to_owned(),
                supply_date: "2000-01-01".to_owned(),
                tax_point_date: "2000-01-01".to_owned(),
                direction: String::new(),
                vat_direction: String::new(),
            },
        )
        .map_err(invalid)?;
        if converted.amounts.net != line.net || converted.amounts.tax != line.tax {
            return Err(LedgerError::Validation(
                "amounts_changed",
                "The dinar amounts no longer match the foreign amounts at the stored rate. Save the draft again before posting.",
            ));
        }
    }
    let payload = serde_json::Value::Array(
        lines
            .iter()
            .map(|line| {
                serde_json::json!({
                    "quantity": format_money_scale(line.quantity, 4),
                    "unit_price": format_money(line.unit_price),
                    "discount_kind": line.discount_kind,
                    "discount_value": format_money_scale(line.discount_value, 4),
                    "tax_rate": format_money(line.tax_percent),
                    "extended": format_money(line.extended),
                    "discount": format_money(line.discount),
                    "net": format_money(line.net),
                    "tax": format_money(line.tax),
                    "total": format_money(line.total),
                    "consumed": false
                })
            })
            .collect(),
    );
    sqlx::query("SELECT set_config('zoom.fx_lines', $1, true)")
        .bind(payload.to_string())
        .execute(&mut **tx)
        .await
        .map_err(ledger::database)?;
    sqlx::query("SELECT set_config('zoom.currency_code', $1, true)")
        .bind(&code)
        .execute(&mut **tx)
        .await
        .map_err(ledger::database)?;
    Ok(())
}

struct AccountingLine {
    _line_number: i32,
    quantity: Decimal,
    unit_price: Decimal,
    discount_kind: String,
    discount_value: Decimal,
    tax_percent: Decimal,
    foreign_unit_price: Decimal,
    foreign_discount_kind: String,
    foreign_discount_value: Decimal,
    extended: Decimal,
    discount: Decimal,
    net: Decimal,
    tax: Decimal,
    total: Decimal,
}

async fn foreign_accounting_lines(
    conn: &mut PgConnection,
    kind: &str,
    document_id: Uuid,
) -> Result<Vec<AccountingLine>, LedgerError> {
    let sql = match kind {
        "sales_invoice" => {
            "SELECT l.line_number, l.quantity::text, l.unit_price::text, l.discount_kind, l.discount_value::text,
                    t.rate::text, c.foreign_unit_price::text, c.foreign_discount_kind, c.foreign_discount_value::text,
                    l.extended_amount::text, l.discount_amount::text, l.net_amount::text, l.tax_amount::text, l.line_total::text
             FROM sales_invoice_lines l
             INNER JOIN tax_codes t ON t.id = l.tax_code_id
             INNER JOIN document_currency_lines c
               ON c.document_kind = 'sales_invoice' AND c.document_id = l.invoice_id AND c.line_number = l.line_number
             WHERE l.invoice_id = $1
             ORDER BY l.line_number"
        }
        "supplier_bill" => {
            "SELECT l.line_number, l.quantity::text, l.unit_price::text, l.discount_kind, l.discount_value::text,
                    t.rate::text, c.foreign_unit_price::text, c.foreign_discount_kind, c.foreign_discount_value::text,
                    l.extended_amount::text, l.discount_amount::text, l.net_amount::text, l.tax_amount::text, l.line_total::text
             FROM supplier_bill_lines l
             INNER JOIN tax_codes t ON t.id = l.tax_code_id
             INNER JOIN document_currency_lines c
               ON c.document_kind = 'supplier_bill' AND c.document_id = l.bill_id AND c.line_number = l.line_number
             WHERE l.bill_id = $1
             ORDER BY l.line_number"
        }
        "direct_expense" => {
            "SELECT l.line_number, l.quantity::text, l.unit_price::text, l.discount_kind, l.discount_value::text,
                    t.rate::text, c.foreign_unit_price::text, c.foreign_discount_kind, c.foreign_discount_value::text,
                    l.extended_amount::text, l.discount_amount::text, l.net_amount::text, l.tax_amount::text, l.line_total::text
             FROM direct_expense_lines l
             INNER JOIN tax_codes t ON t.id = l.tax_code_id
             INNER JOIN document_currency_lines c
               ON c.document_kind = 'direct_expense' AND c.document_id = l.expense_id AND c.line_number = l.line_number
             WHERE l.expense_id = $1
             ORDER BY l.line_number"
        }
        _ => return Ok(Vec::new()),
    };
    let rows = sqlx::query_as::<
        _,
        (
            i32,
            String,
            String,
            String,
            String,
            String,
            String,
            String,
            String,
            String,
            String,
            String,
            String,
            String,
        ),
    >(sql)
    .bind(document_id)
    .fetch_all(&mut *conn)
    .await
    .map_err(ledger::database)?;
    let mut lines = Vec::new();
    for row in rows {
        lines.push(AccountingLine {
            _line_number: row.0,
            quantity: parse_decimal(&row.1)?,
            unit_price: parse_decimal(&row.2)?,
            discount_kind: row.3,
            discount_value: parse_decimal(&row.4)?,
            tax_percent: parse_decimal(&row.5)?,
            foreign_unit_price: parse_decimal(&row.6)?,
            foreign_discount_kind: row.7,
            foreign_discount_value: parse_decimal(&row.8)?,
            extended: parse_decimal(&row.9)?,
            discount: parse_decimal(&row.10)?,
            net: parse_decimal(&row.11)?,
            tax: parse_decimal(&row.12)?,
            total: parse_decimal(&row.13)?,
        });
    }
    Ok(lines)
}

fn parse_decimal(value: &str) -> Result<Decimal, LedgerError> {
    Decimal::from_str(value.trim()).map_err(|_| invalid("amount_invalid"))
}

pub async fn customer_plan(
    conn: &mut PgConnection,
    company_id: Uuid,
    cash: &str,
    rate: Option<&str>,
    rate_date: Option<&str>,
    source: Option<&str>,
    note: Option<&str>,
    bank_fee: Option<&str>,
    slices: &[(Uuid, Option<&str>)],
) -> Result<Option<SettlementPlan>, LedgerError> {
    plan(
        conn,
        company_id,
        "sales_invoice",
        "sales_invoices",
        cash,
        rate,
        rate_date,
        source,
        note,
        bank_fee,
        slices,
    )
    .await
}

pub async fn supplier_plan(
    conn: &mut PgConnection,
    company_id: Uuid,
    cash: &str,
    rate: Option<&str>,
    rate_date: Option<&str>,
    source: Option<&str>,
    note: Option<&str>,
    bank_fee: Option<&str>,
    slices: &[(Uuid, &'static str, Option<&str>)],
) -> Result<Option<SettlementPlan>, LedgerError> {
    if slices.is_empty() {
        return Ok(None);
    }
    let mut foreign = false;
    let mut plans = Vec::new();
    let mut code = String::new();
    let mut minor = 0u8;
    let mut vertical = None;
    for (document_id, kind, requested) in slices {
        let open = open_amount(conn, company_id, kind, *document_id).await?;
        if open.code == currencies::ACCOUNTING_CURRENCY {
            if requested.is_some() {
                return Err(invalid("exchange_rate"));
            }
            continue;
        }
        foreign = true;
        if code.is_empty() {
            code = open.code.clone();
            minor = open.minor;
            vertical = open.vertical_id;
        } else if code != open.code {
            return Err(LedgerError::Validation(
                "currency_mismatch",
                "Settle one currency at a time.",
            ));
        }
        let Some(requested) = requested.filter(|value| !value.trim().is_empty()) else {
            return Err(LedgerError::Validation(
                "exchange_rate_required",
                "Enter the foreign amount being settled and the settlement rate. It was not treated as 1.",
            ));
        };
        let foreign_amount = currencies::parse_foreign(requested, minor).map_err(invalid)?;
        plans.push((open, foreign_amount, *kind));
    }
    if !foreign {
        return Ok(None);
    }
    finish_plan(
        conn, company_id, cash, rate, rate_date, source, note, bank_fee, minor, vertical, plans,
    )
    .await
}

async fn plan(
    conn: &mut PgConnection,
    company_id: Uuid,
    kind: &'static str,
    _table: &str,
    cash: &str,
    rate: Option<&str>,
    rate_date: Option<&str>,
    source: Option<&str>,
    note: Option<&str>,
    bank_fee: Option<&str>,
    slices: &[(Uuid, Option<&str>)],
) -> Result<Option<SettlementPlan>, LedgerError> {
    if slices.is_empty() {
        return Ok(None);
    }
    let mut foreign = false;
    let mut plans = Vec::new();
    let mut code = String::new();
    let mut minor = 0u8;
    let mut vertical = None;
    for (document_id, requested) in slices {
        let open = open_amount(conn, company_id, kind, *document_id).await?;
        if open.code == currencies::ACCOUNTING_CURRENCY {
            if requested.is_some() {
                return Err(invalid("exchange_rate"));
            }
            continue;
        }
        foreign = true;
        if code.is_empty() {
            code = open.code.clone();
            minor = open.minor;
            vertical = open.vertical_id;
        } else if code != open.code {
            return Err(LedgerError::Validation(
                "currency_mismatch",
                "Settle one currency at a time.",
            ));
        }
        let Some(requested) = requested.filter(|value| !value.trim().is_empty()) else {
            return Err(LedgerError::Validation(
                "exchange_rate_required",
                "Enter the foreign amount being settled and the settlement rate. It was not treated as 1.",
            ));
        };
        let foreign_amount = currencies::parse_foreign(requested, minor).map_err(invalid)?;
        plans.push((open, foreign_amount, kind));
    }
    if !foreign {
        return Ok(None);
    }
    finish_plan(
        conn, company_id, cash, rate, rate_date, source, note, bank_fee, minor, vertical, plans,
    )
    .await
}

struct OpenDocument {
    code: String,
    minor: u8,
    foreign_open: Decimal,
    bhd_open: Decimal,
    vertical_id: Option<Uuid>,
    document_id: Uuid,
}

async fn finish_plan(
    conn: &mut PgConnection,
    company_id: Uuid,
    cash: &str,
    rate: Option<&str>,
    rate_date: Option<&str>,
    source: Option<&str>,
    note: Option<&str>,
    bank_fee: Option<&str>,
    _minor: u8,
    vertical: Option<Uuid>,
    plans: Vec<(OpenDocument, Decimal, &'static str)>,
) -> Result<Option<SettlementPlan>, LedgerError> {
    if let Some(fee) = bank_fee
        .map(str::trim)
        .filter(|value| !value.is_empty() && *value != "0" && *value != "0.000")
    {
        let parsed = crate::money::parse_amount(fee).map_err(|_| invalid("bank_fee"))?;
        if parsed > Decimal::ZERO {
            return Err(invalid("bank_fee"));
        }
    }
    let rate = currencies::parse_rate(rate.unwrap_or(""))
        .map_err(|_| invalid("exchange_rate_required"))?;
    let rate_date = rate_date.unwrap_or("").trim();
    if rate_date.len() != 10 {
        return Err(invalid("rate_date"));
    }
    let source = source.unwrap_or("").trim();
    let note = note.unwrap_or("").trim();
    if source.chars().count() < 3 || note.chars().count() < 3 {
        return Err(invalid("rate_documentation"));
    }
    let mut planned = Vec::new();
    let mut carrying = Decimal::ZERO;
    let mut cash_total = Decimal::ZERO;
    for (open, foreign_amount, kind) in plans {
        let slice_carrying = currencies::carrying_slice(
            &OpenForeign {
                foreign_open: open.foreign_open,
                bhd_open: open.bhd_open,
            },
            foreign_amount,
        )
        .map_err(invalid)?;
        let slice_cash = currencies::cash_for(foreign_amount, rate).map_err(invalid)?;
        carrying += slice_carrying;
        cash_total += slice_cash;
        planned.push(PlannedSlice {
            document_id: open.document_id,
            document_kind: kind,
            foreign_amount,
            carrying: slice_carrying,
            cash: slice_cash,
        });
    }
    let stated = crate::money::parse_amount(cash).map_err(|_| invalid("cash_mismatch"))?;
    if stated != cash_total {
        return Err(invalid("cash_mismatch"));
    }
    if currencies::exchange_difference(cash_total, carrying) != Decimal::ZERO {
        let accounts: Option<(Uuid, Uuid)> = sqlx::query_as(
            "SELECT gain_account_id, loss_account_id FROM company_fx_accounts WHERE company_id = $1",
        )
        .bind(company_id)
        .fetch_optional(&mut *conn)
        .await
        .map_err(ledger::database)?;
        if accounts.is_none() {
            return Err(invalid("fx_accounts_required"));
        }
    }
    Ok(Some(SettlementPlan {
        carrying,
        cash: cash_total,
        difference: currencies::exchange_difference(cash_total, carrying),
        rate,
        rate_date: rate_date.to_owned(),
        source: source.to_owned(),
        note: note.to_owned(),
        vertical_id: vertical,
        slices: planned,
    }))
}

async fn open_amount(
    conn: &mut PgConnection,
    company_id: Uuid,
    kind: &str,
    document_id: Uuid,
) -> Result<OpenDocument, LedgerError> {
    let (bhd_sql, vertical_sql) = match kind {
        "sales_invoice" => (
            "SELECT (total - COALESCE((SELECT SUM(amount) FROM receipt_allocations WHERE invoice_id = sales_invoices.id AND release_date IS NULL), 0)
                     - COALESCE((SELECT SUM(amount) FROM customer_credit_allocations WHERE invoice_id = sales_invoices.id AND release_date IS NULL), 0))::text,
                    vertical_id
             FROM sales_invoices WHERE id = $1 AND company_id = $2 AND state = 'issued'",
            true,
        ),
        "supplier_bill" => (
            "SELECT (total - COALESCE((SELECT SUM(amount) FROM supplier_payment_allocations WHERE bill_id = supplier_bills.id AND release_date IS NULL), 0)
                     - COALESCE((SELECT SUM(amount) FROM supplier_credit_allocations WHERE bill_id = supplier_bills.id AND release_date IS NULL), 0))::text,
                    vertical_id
             FROM supplier_bills WHERE id = $1 AND company_id = $2 AND state = 'posted'",
            true,
        ),
        "direct_expense" => (
            "SELECT outstanding::text, vertical_id FROM (
                SELECT CASE WHEN settlement = 'employee' AND state = 'posted' THEN total ELSE 0 END AS outstanding, vertical_id
                FROM direct_expenses WHERE id = $1 AND company_id = $2
             ) AS expense",
            true,
        ),
        _ => return Err(LedgerError::NotFound),
    };
    let _ = vertical_sql;
    let row = sqlx::query_as::<_, (String, Option<Uuid>)>(bhd_sql)
        .bind(document_id)
        .bind(company_id)
        .fetch_optional(&mut *conn)
        .await
        .map_err(ledger::database)?
        .ok_or(LedgerError::NotFound)?;
    let currency = sqlx::query_as::<_, (String, String)>(
        "SELECT currency_code, foreign_total::text FROM document_currencies
         WHERE document_kind = $1 AND document_id = $2 AND company_id = $3",
    )
    .bind(kind)
    .bind(document_id)
    .bind(company_id)
    .fetch_optional(&mut *conn)
    .await
    .map_err(ledger::database)?;
    let bhd_open = Decimal::from_str(&row.0).map_err(|_| invalid("amount_invalid"))?;
    let Some((code, foreign_total)) = currency else {
        return Ok(OpenDocument {
            code: currencies::ACCOUNTING_CURRENCY.to_owned(),
            minor: 3,
            foreign_open: bhd_open,
            bhd_open,
            vertical_id: row.1,
            document_id,
        });
    };
    let entry = currencies::find(&code).ok_or_else(|| invalid("unknown_currency"))?;
    let minor = entry.minor_units.unwrap_or(2);
    let foreign_total = Decimal::from_str(&foreign_total).map_err(|_| invalid("amount_invalid"))?;
    let settled: String = sqlx::query_scalar(
        "SELECT COALESCE(SUM(foreign_amount), 0)::text FROM settlement_slices
         WHERE document_kind = $1 AND document_id = $2 AND released_on IS NULL",
    )
    .bind(kind)
    .bind(document_id)
    .fetch_one(&mut *conn)
    .await
    .map_err(ledger::database)?;
    let settled = Decimal::from_str(&settled).unwrap_or(Decimal::ZERO);
    Ok(OpenDocument {
        code,
        minor,
        foreign_open: foreign_total - settled,
        bhd_open,
        vertical_id: row.1,
        document_id,
    })
}

pub async fn finish_receipt(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    token: &[u8],
    receipt_id: Uuid,
    cash_account_id: Uuid,
    plan: &SettlementPlan,
    key: &str,
) -> Result<(), LedgerError> {
    let existing: Option<(Option<String>, String)> = sqlx::query_as(
        "SELECT r.bhd_paid::text, j.accounting_date::text
         FROM customer_receipts r JOIN journals j ON j.id = r.journal_id
         WHERE r.id = $1 AND r.company_id = $2",
    )
    .bind(receipt_id)
    .bind(company_id)
    .fetch_optional(&mut **tx)
    .await
    .map_err(ledger::database)?;
    let Some((bhd_paid, cash_date)) = existing else {
        return Err(LedgerError::NotFound);
    };
    if bhd_paid.is_some() {
        return Ok(());
    }
    let fx = post_difference(
        tx,
        company_id,
        token,
        cash_account_id,
        plan,
        &cash_date,
        key,
        false,
        "Exchange difference on customer receipt",
    )
    .await?;
    sqlx::query("SELECT record_receipt_settlement($1, $2, $3::numeric, $4)")
        .bind(company_id)
        .bind(receipt_id)
        .bind(format_money(plan.cash))
        .bind(fx)
        .execute(&mut **tx)
        .await
        .map_err(ledger::database)?;
    write_slices(tx, company_id, "customer_receipt", receipt_id, plan).await
}

pub async fn finish_payment(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    token: &[u8],
    payment_id: Uuid,
    cash_account_id: Uuid,
    plan: &SettlementPlan,
    key: &str,
) -> Result<(), LedgerError> {
    let existing: Option<(Option<String>, String)> = sqlx::query_as(
        "SELECT p.bhd_paid::text, j.accounting_date::text
         FROM supplier_payments p JOIN journals j ON j.id = p.journal_id
         WHERE p.id = $1 AND p.company_id = $2",
    )
    .bind(payment_id)
    .bind(company_id)
    .fetch_optional(&mut **tx)
    .await
    .map_err(ledger::database)?;
    let Some((bhd_paid, cash_date)) = existing else {
        return Err(LedgerError::NotFound);
    };
    if bhd_paid.is_some() {
        return Ok(());
    }
    let fx = post_difference(
        tx,
        company_id,
        token,
        cash_account_id,
        plan,
        &cash_date,
        key,
        true,
        "Exchange difference on supplier payment",
    )
    .await?;
    sqlx::query("SELECT record_payment_settlement($1, $2, $3::numeric, $4)")
        .bind(company_id)
        .bind(payment_id)
        .bind(format_money(plan.cash))
        .bind(fx)
        .execute(&mut **tx)
        .await
        .map_err(ledger::database)?;
    write_slices(tx, company_id, "supplier_payment", payment_id, plan).await
}

#[allow(clippy::too_many_arguments)]
async fn post_difference(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    token: &[u8],
    cash_account_id: Uuid,
    plan: &SettlementPlan,
    cash_date: &str,
    key: &str,
    outflow: bool,
    description: &str,
) -> Result<Option<Uuid>, LedgerError> {
    let signed = if outflow {
        -plan.difference
    } else {
        plan.difference
    };
    post_signed_difference(
        tx,
        company_id,
        token,
        cash_account_id,
        signed,
        cash_date,
        plan.vertical_id,
        key,
        description,
    )
    .await
}

async fn post_signed_difference(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    token: &[u8],
    cash_account_id: Uuid,
    signed: Decimal,
    cash_date: &str,
    vertical_id: Option<Uuid>,
    key: &str,
    description: &str,
) -> Result<Option<Uuid>, LedgerError> {
    if signed == Decimal::ZERO {
        return Ok(None);
    }
    let accounts: (Uuid, Uuid) = sqlx::query_as(
        "SELECT gain_account_id, loss_account_id FROM company_fx_accounts WHERE company_id = $1",
    )
    .bind(company_id)
    .fetch_optional(&mut **tx)
    .await
    .map_err(ledger::database)?
    .ok_or_else(|| invalid("fx_accounts_required"))?;
    let journal = sqlx::query_scalar::<_, Uuid>(
        "SELECT post_exchange_difference_as_session($1, $2, $3, $4::date, $5, $6, $7, $8::numeric, $9, $10)",
    )
    .bind(company_id)
    .bind(token)
        .bind(fx_key(key))
        .bind(cash_date)
        .bind(cash_account_id)
        .bind(accounts.0)
        .bind(accounts.1)
        .bind(format_money(signed))
        .bind(description)
        .bind(vertical_id)
    .fetch_one(&mut **tx)
    .await
    .map_err(ledger::database)?;
    Ok(Some(journal))
}

pub async fn settle_paid_expense(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    token: &[u8],
    expense_id: Uuid,
    key: &str,
) -> Result<(), LedgerError> {
    let row: Option<(
        String,
        Option<Uuid>,
        String,
        Option<Uuid>,
        Option<String>,
        String,
        Option<String>,
        Option<String>,
        Option<String>,
    )> = sqlx::query_as(
        "SELECT e.settlement, e.cash_account_id, e.total::text, e.vertical_id, e.bhd_paid::text,
                COALESCE((SELECT j.accounting_date FROM journals j WHERE j.id = e.journal_id),
                         e.expense_date)::text,
                c.currency_code, c.foreign_total::text, c.settlement_rate::text
         FROM direct_expenses e
         LEFT JOIN document_currencies c
           ON c.document_kind = 'direct_expense' AND c.document_id = e.id
         WHERE e.id = $1 AND e.company_id = $2",
    )
    .bind(expense_id)
    .bind(company_id)
    .fetch_optional(&mut **tx)
    .await
    .map_err(ledger::database)?;
    let Some((
        settlement,
        cash_account,
        total,
        vertical_id,
        bhd_paid,
        cash_date,
        currency,
        foreign_total,
        settlement_rate,
    )) = row
    else {
        return Ok(());
    };
    if bhd_paid.is_some()
        || currency
            .as_deref()
            .unwrap_or(currencies::ACCOUNTING_CURRENCY)
            == currencies::ACCOUNTING_CURRENCY
        || settlement != "paid"
    {
        return Ok(());
    }
    let rate = currencies::parse_rate(settlement_rate.as_deref().unwrap_or(""))
        .map_err(|_| invalid("settlement_rate_required"))?;
    let foreign = Decimal::from_str(foreign_total.as_deref().unwrap_or(""))
        .map_err(|_| invalid("settlement_rate_required"))?;
    let carrying = Decimal::from_str(total.trim()).map_err(|_| invalid("exchange_rate"))?;
    let cash = currencies::cash_for(foreign, rate).map_err(invalid)?;
    let cash_account = cash_account.ok_or_else(|| {
        LedgerError::Validation(
            "cash_account_required",
            "Choose the bank or cash account that paid this expense.",
        )
    })?;
    let signed = -currencies::exchange_difference(cash, carrying);
    let fx = post_signed_difference(
        tx,
        company_id,
        token,
        cash_account,
        signed,
        &cash_date,
        vertical_id,
        key,
        "Exchange difference on paid expense",
    )
    .await?;
    sqlx::query("SELECT record_expense_settlement($1, $2, $3::numeric, $4)")
        .bind(company_id)
        .bind(expense_id)
        .bind(format_money(cash))
        .bind(fx)
        .execute(&mut **tx)
        .await
        .map_err(ledger::database)?;
    Ok(())
}

async fn write_slices(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    allocation_kind: &str,
    parent_id: Uuid,
    plan: &SettlementPlan,
) -> Result<(), LedgerError> {
    let rows: Vec<(Uuid, Uuid, String)> = if allocation_kind == "customer_receipt" {
        sqlx::query_as(
            "SELECT id, invoice_id, amount::text FROM receipt_allocations
             WHERE receipt_id = $1 AND release_date IS NULL",
        )
        .bind(parent_id)
        .fetch_all(&mut **tx)
        .await
        .map_err(ledger::database)?
    } else {
        sqlx::query_as(
            "SELECT id, COALESCE(bill_id, expense_id), amount::text FROM supplier_payment_allocations
             WHERE payment_id = $1 AND release_date IS NULL",
        )
        .bind(parent_id)
        .fetch_all(&mut **tx)
        .await
        .map_err(ledger::database)?
    };
    for slice in &plan.slices {
        let allocation = rows.iter().find(|row| row.1 == slice.document_id);
        let Some(allocation) = allocation else {
            return Err(LedgerError::Validation(
                "allocation_exceeds_invoice",
                "The settlement could not be matched to the posted allocation.",
            ));
        };
        sqlx::query(
            "INSERT INTO settlement_slices (
                company_id, document_kind, document_id, allocation_kind, allocation_id,
                foreign_amount, carrying_amount, cash_amount, settlement_rate,
                settlement_rate_date, settlement_rate_source, settlement_rate_note
             ) VALUES (
                $1, $2, $3, $4, $5, $6::numeric, $7::numeric, $8::numeric, $9::numeric,
                $10::date, $11, $12
             )",
        )
        .bind(company_id)
        .bind(slice.document_kind)
        .bind(slice.document_id)
        .bind(allocation_kind)
        .bind(allocation.0)
        .bind(format_money_scale(slice.foreign_amount, 4))
        .bind(format_money(slice.carrying))
        .bind(format_money(slice.cash))
        .bind(currencies::format_rate(plan.rate))
        .bind(&plan.rate_date)
        .bind(&plan.source)
        .bind(&plan.note)
        .execute(&mut **tx)
        .await
        .map_err(ledger::database)?;
    }
    Ok(())
}

fn format_money_scale(amount: Decimal, scale: u32) -> String {
    let mut shown = amount;
    if shown.scale() < scale {
        shown.rescale(scale);
    }
    shown.to_string()
}

fn fx_key(key: &str) -> String {
    let digest = Sha256::digest(key.as_bytes());
    let mut encoded = String::from("fx");
    for byte in digest.iter().take(16) {
        encoded.push(char::from(b"0123456789abcdef"[(byte >> 4) as usize]));
        encoded.push(char::from(b"0123456789abcdef"[(byte & 0x0f) as usize]));
    }
    encoded
}

pub async fn stamp_credit(
    pool: &sqlx::PgPool,
    company_id: Uuid,
    correction_id: Uuid,
    source_kind: &str,
    source_id: Uuid,
    allocation_kind: &str,
) -> Result<(), LedgerError> {
    let mut conn = pool.acquire().await.map_err(ledger::database)?;
    let open = open_amount(&mut conn, company_id, source_kind, source_id).await?;
    if open.code == currencies::ACCOUNTING_CURRENCY {
        return Ok(());
    }
    let (allocation_id, amount): (Uuid, String) = if allocation_kind == "customer_credit" {
        sqlx::query_as(
            "SELECT id, amount::text FROM customer_credit_allocations
             WHERE correction_id = $1 AND invoice_id = $2 AND release_date IS NULL
             ORDER BY created_at DESC LIMIT 1",
        )
        .bind(correction_id)
        .bind(source_id)
        .fetch_optional(&mut *conn)
        .await
        .map_err(ledger::database)?
        .ok_or(LedgerError::NotFound)?
    } else {
        sqlx::query_as(
            "SELECT id, amount::text FROM supplier_credit_allocations
             WHERE correction_id = $1 AND bill_id = $2 AND release_date IS NULL
             ORDER BY created_at DESC LIMIT 1",
        )
        .bind(correction_id)
        .bind(source_id)
        .fetch_optional(&mut *conn)
        .await
        .map_err(ledger::database)?
        .ok_or(LedgerError::NotFound)?
    };
    let credit_bhd = Decimal::from_str(&amount).map_err(|_| invalid("amount_invalid"))?;
    let pre_bhd = open.bhd_open + credit_bhd;
    let foreign = if credit_bhd == pre_bhd {
        open.foreign_open
    } else {
        currencies::round_minor(open.foreign_open * credit_bhd / pre_bhd, open.minor)
    };
    if foreign <= Decimal::ZERO || foreign > open.foreign_open {
        return Err(invalid("settlement_rounding"));
    }
    sqlx::query(
        "INSERT INTO document_currencies (
            company_id, document_kind, document_id, currency_code, accounting_rate, vat_rate,
            rate_date, rate_source, rate_note, supply_date, tax_point_date,
            foreign_subtotal, foreign_discount, foreign_tax, foreign_total, rates_locked
         )
         SELECT company_id, $4, $5, currency_code, accounting_rate, vat_rate,
                rate_date, rate_source, rate_note, supply_date, tax_point_date,
                $6::numeric, 0, 0, $6::numeric, true
         FROM document_currencies
         WHERE document_kind = $1 AND document_id = $2
         ON CONFLICT (document_kind, document_id) DO NOTHING",
    )
    .bind(source_kind)
    .bind(source_id)
    .bind(company_id)
    .bind(if allocation_kind == "customer_credit" {
        "customer_correction"
    } else {
        "supplier_correction"
    })
    .bind(correction_id)
    .bind(format_money_scale(foreign, 4))
    .execute(&mut *conn)
    .await
    .map_err(ledger::database)?;
    sqlx::query(
        "INSERT INTO settlement_slices (
            company_id, document_kind, document_id, allocation_kind, allocation_id,
            foreign_amount, carrying_amount, settlement_rate_source, settlement_rate_note
         ) VALUES ($1, $2, $3, $4, $5, $6::numeric, $7::numeric, $8, $9)
         ON CONFLICT (allocation_kind, allocation_id) DO NOTHING",
    )
    .bind(company_id)
    .bind(source_kind)
    .bind(source_id)
    .bind(allocation_kind)
    .bind(allocation_id)
    .bind(format_money_scale(foreign, 4))
    .bind(format_money(credit_bhd))
    .bind("source document")
    .bind("The credit uses the rate locked on the source document.")
    .execute(&mut *conn)
    .await
    .map_err(ledger::database)?;
    Ok(())
}

pub fn quote_coverage() -> &'static str {
    currencies::RATE_COVERAGE
}

/// A repeated receipt key returns the receipt already posted. It does not
/// allocate the invoice again.
pub async fn replay_customer_receipt(
    conn: &mut PgConnection,
    company_id: Uuid,
    key: &str,
    receipt_date: &str,
    cash_account: Uuid,
    cash: &str,
    rate: Option<&str>,
    allocations: &[(Uuid, &str, Option<&str>)],
) -> Result<Option<Uuid>, LedgerError> {
    let existing: Option<Uuid> = sqlx::query_scalar(
        "SELECT document_id FROM sales_idempotency_keys
         WHERE company_id = $1 AND action = 'post_receipt' AND idempotency_key = $2",
    )
    .bind(company_id)
    .bind(key)
    .fetch_optional(&mut *conn)
    .await
    .map_err(ledger::database)?;
    let Some(document_id) = existing else {
        return Ok(None);
    };
    let header: Option<(String, Uuid, String, Option<String>)> = sqlx::query_as(
        "SELECT receipt_date::text, cash_account_id, amount::text, bhd_paid::text
         FROM customer_receipts WHERE id = $1 AND company_id = $2",
    )
    .bind(document_id)
    .bind(company_id)
    .fetch_optional(&mut *conn)
    .await
    .map_err(ledger::database)?;
    let stored: Vec<(Uuid, String, Option<String>, Option<String>, Option<String>)> = sqlx::query_as(
        "SELECT a.invoice_id, a.amount::text, s.foreign_amount::text, s.cash_amount::text, s.settlement_rate::text
         FROM receipt_allocations a
         LEFT JOIN settlement_slices s
           ON s.allocation_kind = 'customer_receipt' AND s.allocation_id = a.id AND s.released_on IS NULL
         WHERE a.receipt_id = $1 AND a.release_date IS NULL",
    )
    .bind(document_id)
    .fetch_all(&mut *conn)
    .await
    .map_err(ledger::database)?;
    same_movement(
        document_id,
        header,
        &stored,
        receipt_date,
        cash_account,
        cash,
        rate,
        allocations,
    )
}

pub async fn replay_supplier_payment(
    conn: &mut PgConnection,
    company_id: Uuid,
    key: &str,
    payment_date: &str,
    cash_account: Uuid,
    cash: &str,
    rate: Option<&str>,
    allocations: &[(Uuid, &str, Option<&str>)],
) -> Result<Option<Uuid>, LedgerError> {
    let existing: Option<Uuid> = sqlx::query_scalar(
        "SELECT document_id FROM purchase_idempotency_keys
         WHERE company_id = $1 AND action = 'post_payment' AND idempotency_key = $2",
    )
    .bind(company_id)
    .bind(key)
    .fetch_optional(&mut *conn)
    .await
    .map_err(ledger::database)?;
    let Some(document_id) = existing else {
        return Ok(None);
    };
    let header: Option<(String, Uuid, String, Option<String>)> = sqlx::query_as(
        "SELECT payment_date::text, cash_account_id, amount::text, bhd_paid::text
         FROM supplier_payments WHERE id = $1 AND company_id = $2",
    )
    .bind(document_id)
    .bind(company_id)
    .fetch_optional(&mut *conn)
    .await
    .map_err(ledger::database)?;
    let stored: Vec<(Uuid, String, Option<String>, Option<String>, Option<String>)> = sqlx::query_as(
        "SELECT COALESCE(a.bill_id, a.expense_id, a.opening_id), a.amount::text,
                s.foreign_amount::text, s.cash_amount::text, s.settlement_rate::text
         FROM supplier_payment_allocations a
         LEFT JOIN settlement_slices s
           ON s.allocation_kind = 'supplier_payment' AND s.allocation_id = a.id AND s.released_on IS NULL
         WHERE a.payment_id = $1 AND a.release_date IS NULL",
    )
    .bind(document_id)
    .fetch_all(&mut *conn)
    .await
    .map_err(ledger::database)?;
    same_movement(
        document_id,
        header,
        &stored,
        payment_date,
        cash_account,
        cash,
        rate,
        allocations,
    )
}

fn same_movement(
    document_id: Uuid,
    header: Option<(String, Uuid, String, Option<String>)>,
    stored: &[(Uuid, String, Option<String>, Option<String>, Option<String>)],
    movement_date: &str,
    cash_account: Uuid,
    cash: &str,
    rate: Option<&str>,
    allocations: &[(Uuid, &str, Option<&str>)],
) -> Result<Option<Uuid>, LedgerError> {
    let Some(header) = header else {
        return Err(LedgerError::NotFound);
    };
    let cash_same = same_decimal(header.3.as_deref().unwrap_or(&header.2), cash);
    let date_same = header.0 == movement_date && header.1 == cash_account;
    let lines_same = stored.len() == allocations.len()
        && allocations.iter().all(|(target, amount, foreign)| {
            stored.iter().any(|row| {
                row.0 == *target
                    && match (&row.2, foreign) {
                        (Some(stored_foreign), Some(requested)) => {
                            same_decimal(stored_foreign, requested)
                                && row.4.as_deref().is_some_and(|stored_rate| {
                                    rate.is_some_and(|requested_rate| {
                                        same_decimal(stored_rate, requested_rate)
                                    })
                                })
                        }
                        (None, None) => same_decimal(&row.1, amount),
                        _ => false,
                    }
            })
        });
    if cash_same && date_same && lines_same {
        Ok(Some(document_id))
    } else {
        Err(LedgerError::Conflict(
            "idempotency_conflict",
            "This payment was already saved with different details.",
        ))
    }
}

fn same_decimal(stored: &str, requested: &str) -> bool {
    Decimal::from_str(stored.trim()).ok() == Decimal::from_str(requested.trim()).ok()
}
