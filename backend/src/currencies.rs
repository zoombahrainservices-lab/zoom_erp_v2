//! Transaction currencies, with Bahraini dinar as the accounting currency.
//!
//! Decree-Law No. 48 of 2018, Article 40, requires a tax invoice in another
//! currency to be converted into Bahraini dinars at the Central Bank of Bahrain
//! rate on the date of supply, and the rate to be shown. Executive Regulations
//! Article 52 requires the dinar amounts and the VAT in dinars on the invoice.
//! Article 12 of the Law makes VAT due on the earliest of the date of supply,
//! the tax-invoice date, and the date a payment is received for the amount
//! received. That earliest date is the tax point stored with the VAT rate.
//!
//! The Central Bank of Bahrain publishes a daily table. It does not cover every
//! ISO 4217 code, and this server does not download a rate while posting. A
//! suggestion is used only when a stored quote names its source and date.
//! A missing quote is entered by an authorized user. A foreign amount is never
//! given a rate of 1 unless that rate was entered and documented.

use rust_decimal::Decimal;
use rust_decimal::RoundingStrategy;
use serde::Serialize;
use std::str::FromStr;

use crate::iso4217::{self, Entry, Kind};
use crate::sales_math::{LineAmounts, round_fils};

pub const ACCOUNTING_CURRENCY: &str = "BHD";

pub const NBR_NOTE: &str = "Bahrain VAT: a foreign-currency tax invoice is converted to BHD at the Central Bank of Bahrain rate for the tax point, which is the earliest of the supply date, the invoice date, and a payment date for the amount received. The invoice shows that rate and the VAT in BHD. The rate stored on a posted document is the rate that was used.";

pub const RATE_COVERAGE: &str = "A suggested rate is a quote stored on this computer for that currency and date. The Central Bank of Bahrain daily table does not list every ISO 4217 currency. When no quote is stored, an authorized user enters the rate, the date, and where it was taken from. Zoom does not guess a rate and does not use 1 for a foreign currency.";

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CurrencyInput {
    pub code: String,
    pub accounting_rate: Option<String>,
    pub vat_rate: Option<String>,
    pub rate_date: Option<String>,
    pub rate_source: Option<String>,
    pub rate_note: Option<String>,
    pub supply_date: Option<String>,
    pub tax_point_date: Option<String>,
    pub settlement_rate: Option<String>,
    pub settlement_rate_date: Option<String>,
    pub settlement_rate_source: Option<String>,
    pub settlement_rate_note: Option<String>,
}

impl Default for CurrencyInput {
    fn default() -> Self {
        Self::bhd()
    }
}

impl CurrencyInput {
    pub fn bhd() -> Self {
        Self {
            code: ACCOUNTING_CURRENCY.to_owned(),
            accounting_rate: None,
            vat_rate: None,
            rate_date: None,
            rate_source: None,
            rate_note: None,
            supply_date: None,
            tax_point_date: None,
            settlement_rate: None,
            settlement_rate_date: None,
            settlement_rate_source: None,
            settlement_rate_note: None,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LockedRates {
    pub code: String,
    pub name: String,
    pub minor_units: u8,
    pub accounting_rate: Decimal,
    pub vat_rate: Decimal,
    pub rate_date: String,
    pub rate_source: String,
    pub rate_note: String,
    pub supply_date: String,
    pub tax_point_date: String,
    pub direction: String,
    pub vat_direction: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CatalogueItem {
    pub code: String,
    pub numeric: String,
    pub name: String,
    pub minor_units: Option<u8>,
    pub kind: &'static str,
    pub selectable: bool,
    pub detail: String,
}

pub fn kind_name(kind: Kind) -> &'static str {
    match kind {
        Kind::Ordinary => "currency",
        Kind::PreciousMetal => "precious_metal",
        Kind::Fund => "fund",
        Kind::Testing => "testing",
        Kind::NoCurrency => "no_currency",
        Kind::Historical => "historical",
    }
}

pub fn find(code: &str) -> Option<&'static Entry> {
    let code = code.trim().to_ascii_uppercase();
    iso4217::ENTRIES.iter().find(|entry| entry.code == code)
}

pub fn catalogue() -> Vec<CatalogueItem> {
    iso4217::ENTRIES
        .iter()
        .map(|entry| CatalogueItem {
            code: entry.code.to_owned(),
            numeric: entry.numeric.to_owned(),
            name: entry.name.to_owned(),
            minor_units: entry.minor_units,
            kind: kind_name(entry.kind),
            selectable: entry.kind == Kind::Ordinary,
            detail: entry.detail.to_owned(),
        })
        .collect()
}

pub fn describe(code: &str) -> String {
    match find(code) {
        Some(entry) if entry.kind == Kind::Historical => format!(
            "{code} is a historical currency code ({}). Existing records can still show it. It cannot be used on a new document.",
            entry.detail
        ),
        Some(entry) if entry.kind != Kind::Ordinary => format!(
            "{code} is a {} code in ISO 4217 ({}). It is not a currency for a new invoice, bill, or expense.",
            kind_name(entry.kind),
            entry.name
        ),
        Some(entry) => format!("{code} · {}", entry.name),
        None if code.trim().len() == 3 => format!(
            "{code} is not in ISO 4217 List One of {} or List Three of {}. It cannot be used on a new document.",
            iso4217::LIST_ONE_PUBLISHED,
            iso4217::LIST_THREE_PUBLISHED
        ),
        None => "Enter a three-letter ISO 4217 currency code.".to_owned(),
    }
}

/// Rates for a draft. BHD needs no quote. A foreign currency needs a documented rate.
pub fn lock_rates(input: &CurrencyInput, document_date: &str) -> Result<LockedRates, &'static str> {
    let code = input.code.trim().to_ascii_uppercase();
    let code = if code.is_empty() {
        ACCOUNTING_CURRENCY.to_owned()
    } else {
        code
    };
    if code == ACCOUNTING_CURRENCY {
        return Ok(bhd_rates(document_date));
    }
    let entry = find(&code).ok_or("unknown_currency")?;
    if entry.kind == Kind::Historical {
        return Err("historical_currency");
    }
    if entry.kind != Kind::Ordinary {
        return Err("not_a_currency");
    }
    let minor = entry.minor_units.ok_or("not_a_currency")?;
    let accounting = required_rate(input.accounting_rate.as_deref())?;
    let vat = match input
        .vat_rate
        .as_deref()
        .map(str::trim)
        .filter(|value| !value.is_empty())
    {
        Some(value) => parse_rate(value)?,
        None => accounting,
    };
    let source = required_text(input.rate_source.as_deref(), "rate_source")?;
    let note = required_text(input.rate_note.as_deref(), "rate_note")?;
    let rate_date = required_text(input.rate_date.as_deref(), "rate_date")?;
    if !is_iso_date(&rate_date) {
        return Err("rate_date");
    }
    let supply =
        optional_date(input.supply_date.as_deref())?.unwrap_or_else(|| document_date.to_owned());
    let tax_point = optional_date(input.tax_point_date.as_deref())?
        .unwrap_or_else(|| earliest_date(&supply, document_date));
    if !is_iso_date(&supply) || !is_iso_date(&tax_point) || !is_iso_date(document_date) {
        return Err("tax_point_date");
    }
    Ok(LockedRates {
        code: code.clone(),
        name: entry.name.to_owned(),
        minor_units: minor,
        accounting_rate: accounting,
        vat_rate: vat,
        rate_date,
        rate_source: source,
        rate_note: note,
        supply_date: supply,
        tax_point_date: tax_point,
        direction: direction(&code, accounting),
        vat_direction: direction(&code, vat),
    })
}

pub fn bhd_rates(document_date: &str) -> LockedRates {
    let one = Decimal::ONE;
    LockedRates {
        code: ACCOUNTING_CURRENCY.to_owned(),
        name: "Bahraini Dinar".to_owned(),
        minor_units: 3,
        accounting_rate: one,
        vat_rate: one,
        rate_date: document_date.to_owned(),
        rate_source: String::new(),
        rate_note: String::new(),
        supply_date: document_date.to_owned(),
        tax_point_date: document_date.to_owned(),
        direction: "BHD is the accounting currency.".to_owned(),
        vat_direction: "BHD is the accounting currency.".to_owned(),
    }
}

pub fn direction(code: &str, rate: Decimal) -> String {
    format!("1 {code} = {} BHD", format_rate(rate))
}

pub fn format_rate(rate: Decimal) -> String {
    let mut shown = rate.normalize();
    if shown.scale() < 6 {
        shown.rescale(6);
    }
    shown.to_string()
}

pub fn parse_rate(input: &str) -> Result<Decimal, &'static str> {
    let text = input.trim();
    if text.is_empty() || text.len() > 40 || text.contains(['e', 'E', '+', '-']) {
        return Err("exchange_rate");
    }
    if !text
        .chars()
        .all(|character| character.is_ascii_digit() || character == '.')
    {
        return Err("exchange_rate");
    }
    if text.matches('.').count() > 1 || text.starts_with('.') || text.ends_with('.') {
        return Err("exchange_rate");
    }
    let fraction = text.split('.').nth(1).map(str::len).unwrap_or(0);
    if fraction > 12 {
        return Err("exchange_rate");
    }
    let rate = Decimal::from_str(text).map_err(|_| "exchange_rate")?;
    if rate <= Decimal::ZERO || rate.scale() > 12 {
        return Err("exchange_rate");
    }
    Ok(rate)
}

fn required_rate(input: Option<&str>) -> Result<Decimal, &'static str> {
    let Some(input) = input.map(str::trim).filter(|value| !value.is_empty()) else {
        return Err("exchange_rate_required");
    };
    parse_rate(input)
}

fn required_text(input: Option<&str>, _field: &str) -> Result<String, &'static str> {
    let text = input.unwrap_or("").trim();
    if text.chars().count() < 3 || text.chars().count() > 200 {
        return Err("rate_documentation");
    }
    Ok(text.to_owned())
}

fn optional_date(input: Option<&str>) -> Result<Option<String>, &'static str> {
    let Some(text) = input.map(str::trim).filter(|value| !value.is_empty()) else {
        return Ok(None);
    };
    if !is_iso_date(text) {
        return Err("tax_point_date");
    }
    Ok(Some(text.to_owned()))
}

fn is_iso_date(value: &str) -> bool {
    let mut parts = value.split('-');
    let year = parts.next().and_then(|part| part.parse::<i32>().ok());
    let month = parts.next().and_then(|part| part.parse::<u32>().ok());
    let day = parts.next().and_then(|part| part.parse::<u32>().ok());
    matches!((year, month, day, parts.next()), (Some(y), Some(m), Some(d), None) if (1900..=2200).contains(&y) && (1..=12).contains(&m) && (1..=31).contains(&d) && value.len() == 10)
}

fn earliest_date(left: &str, right: &str) -> String {
    if left <= right {
        left.to_owned()
    } else {
        right.to_owned()
    }
}

pub fn parse_foreign(input: &str, minor_units: u8) -> Result<Decimal, &'static str> {
    let text = input.trim();
    if text.is_empty() || text.len() > 40 || text.starts_with('-') || text.starts_with('+') {
        return Err("amount_invalid");
    }
    if !text
        .chars()
        .all(|character| character.is_ascii_digit() || character == '.')
    {
        return Err("amount_invalid");
    }
    if minor_units == 0 {
        if text.contains('.') || text.starts_with('0') && text != "0" {
            return Err("minor_units");
        }
    } else if text.matches('.').count() > 1 || text.ends_with('.') || text.starts_with('.') {
        return Err("amount_invalid");
    }
    let fraction = text.split('.').nth(1).map(str::len).unwrap_or(0);
    if fraction > minor_units as usize {
        return Err("minor_units");
    }
    let integer = text.split('.').next().unwrap_or(text);
    if integer.len() > 1 && integer.starts_with('0') {
        return Err("amount_invalid");
    }
    let amount = Decimal::from_str(text).map_err(|_| "amount_invalid")?;
    if amount < Decimal::ZERO {
        return Err("amount_invalid");
    }
    Ok(amount)
}

pub fn format_foreign(amount: Decimal, minor_units: u8) -> String {
    let mut shown = amount.round_dp_with_strategy(
        u32::from(minor_units),
        RoundingStrategy::MidpointAwayFromZero,
    );
    shown.rescale(u32::from(minor_units));
    shown.to_string()
}

pub fn to_bhd(amount: Decimal, rate: Decimal) -> Result<Decimal, &'static str> {
    amount
        .checked_mul(rate)
        .map(round_fils)
        .ok_or("amount_invalid")
}

/// VAT in BHD is the tax percent of the foreign net converted at the VAT rate.
pub fn vat_bhd(
    foreign_net: Decimal,
    vat_rate: Decimal,
    tax_percent: Decimal,
) -> Result<Decimal, &'static str> {
    let base = to_bhd(foreign_net, vat_rate)?;
    base.checked_mul(tax_percent)
        .and_then(|value| value.checked_div(Decimal::from(100)))
        .map(round_fils)
        .ok_or("amount_invalid")
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct OpenForeign {
    pub foreign_open: Decimal,
    pub bhd_open: Decimal,
}

/// The last foreign fils takes the remaining BHD so the document clears exactly.
pub fn carrying_slice(open: &OpenForeign, foreign_slice: Decimal) -> Result<Decimal, &'static str> {
    if foreign_slice <= Decimal::ZERO || foreign_slice > open.foreign_open {
        return Err("allocation_exceeds_invoice");
    }
    if open.bhd_open < Decimal::ZERO {
        return Err("allocation_exceeds_invoice");
    }
    if foreign_slice == open.foreign_open {
        if open.bhd_open <= Decimal::ZERO {
            return Err("allocation_exceeds_invoice");
        }
        return Ok(open.bhd_open);
    }
    let share = open
        .bhd_open
        .checked_mul(foreign_slice)
        .and_then(|value| value.checked_div(open.foreign_open))
        .map(round_fils)
        .ok_or("amount_invalid")?;
    if share <= Decimal::ZERO || share >= open.bhd_open {
        return Err("settlement_rounding");
    }
    Ok(share)
}

pub fn cash_for(foreign_slice: Decimal, settlement_rate: Decimal) -> Result<Decimal, &'static str> {
    to_bhd(foreign_slice, settlement_rate)
}

/// Positive means the bank movement is larger than the carrying amount.
pub fn exchange_difference(cash: Decimal, carrying: Decimal) -> Decimal {
    cash - carrying
}

/// `$` alone is not a currency. A confirmed mapping may name one.
pub fn resolve_dollar(raw: &str, mapped: Option<&str>) -> Result<Option<String>, &'static str> {
    let trimmed = raw.trim();
    let upper = trimmed.to_ascii_uppercase();
    if !trimmed.contains('$') {
        return Ok(None);
    }
    if upper
        .chars()
        .any(|character| character.is_ascii_alphabetic())
    {
        return Ok(None);
    }
    let Some(mapped) = mapped.map(str::trim).filter(|value| !value.is_empty()) else {
        return Err("currency_required");
    };
    let code = mapped.to_ascii_uppercase();
    let entry = find(&code).ok_or("unknown_currency")?;
    if entry.kind != Kind::Ordinary {
        return Err("not_a_currency");
    }
    Ok(Some(code))
}

pub fn dollar_message() -> &'static str {
    "This amount is marked with $. Choose the currency. A dollar sign is used by more than one currency, so it was not treated as US dollars or as Bahraini dinar."
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct CurrencyView {
    pub code: String,
    pub name: String,
    pub minor_units: u8,
    pub accounting_rate: String,
    pub vat_rate: String,
    pub rate_direction: String,
    pub vat_direction: String,
    pub rate_date: String,
    pub rate_source: String,
    pub rate_note: String,
    pub supply_date: String,
    pub tax_point_date: String,
    pub foreign_total: Option<String>,
    pub foreign_outstanding: Option<String>,
    pub bhd_equivalent: String,
    pub rates_locked: bool,
    pub rate_origin: String,
    pub nbr_note: String,
}

impl CurrencyView {
    pub fn bhd(total: &str) -> Self {
        Self {
            code: ACCOUNTING_CURRENCY.to_owned(),
            name: "Bahraini Dinar".to_owned(),
            minor_units: 3,
            accounting_rate: "1.000000".to_owned(),
            vat_rate: "1.000000".to_owned(),
            rate_direction: "BHD is the accounting currency.".to_owned(),
            vat_direction: "BHD is the accounting currency.".to_owned(),
            rate_date: String::new(),
            rate_source: String::new(),
            rate_note: String::new(),
            supply_date: String::new(),
            tax_point_date: String::new(),
            foreign_total: None,
            foreign_outstanding: None,
            bhd_equivalent: total.to_owned(),
            rates_locked: false,
            rate_origin: "accounting_currency".to_owned(),
            nbr_note: NBR_NOTE.to_owned(),
        }
    }

    pub fn from_locked(
        locked: &LockedRates,
        foreign_total: Decimal,
        foreign_outstanding: Option<Decimal>,
        bhd_equivalent: Decimal,
        rates_locked: bool,
    ) -> Self {
        Self {
            code: locked.code.clone(),
            name: locked.name.clone(),
            minor_units: locked.minor_units,
            accounting_rate: format_rate(locked.accounting_rate),
            vat_rate: format_rate(locked.vat_rate),
            rate_direction: locked.direction.clone(),
            vat_direction: locked.vat_direction.clone(),
            rate_date: locked.rate_date.clone(),
            rate_source: locked.rate_source.clone(),
            rate_note: locked.rate_note.clone(),
            supply_date: locked.supply_date.clone(),
            tax_point_date: locked.tax_point_date.clone(),
            foreign_total: Some(format_foreign(foreign_total, locked.minor_units)),
            foreign_outstanding: foreign_outstanding
                .map(|amount| format_foreign(amount, locked.minor_units)),
            bhd_equivalent: format_foreign(bhd_equivalent, 3),
            rates_locked,
            rate_origin: "manual".to_owned(),
            nbr_note: NBR_NOTE.to_owned(),
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ConvertedLine {
    pub foreign_quantity: Decimal,
    pub foreign_unit_price: Decimal,
    pub foreign_extended: Decimal,
    pub foreign_discount: Decimal,
    pub foreign_net: Decimal,
    pub foreign_tax: Decimal,
    pub bhd_unit_price: Decimal,
    pub bhd_discount_value: Decimal,
    pub amounts: LineAmounts,
}

/// Converts one line into the dinar amounts the ledger stores.
/// The foreign net is converted at the accounting rate. VAT uses the VAT rate.
pub fn convert_line(
    quantity: Decimal,
    foreign_unit_price: Decimal,
    discount_kind: &str,
    discount_value: Decimal,
    tax_percent: Decimal,
    rates: &LockedRates,
) -> Result<ConvertedLine, &'static str> {
    if rates.code == ACCOUNTING_CURRENCY {
        return Err("exchange_rate");
    }
    if quantity <= Decimal::ZERO || quantity.scale() > 4 {
        return Err("quantity_invalid");
    }
    let minor = rates.minor_units;
    let foreign_unit_price = foreign_unit_price.normalize();
    if foreign_unit_price.scale() > u32::from(minor) || foreign_unit_price < Decimal::ZERO {
        return Err("minor_units");
    }
    let extended = round_minor(
        quantity
            .checked_mul(foreign_unit_price)
            .ok_or("amount_invalid")?,
        minor,
    );
    let discount = match discount_kind {
        "percent" => {
            if discount_value < Decimal::ZERO
                || discount_value > Decimal::from(100)
                || discount_value.scale() > 4
            {
                return Err("discount_invalid");
            }
            round_minor(
                extended
                    .checked_mul(discount_value)
                    .and_then(|value| value.checked_div(Decimal::from(100)))
                    .ok_or("amount_invalid")?,
                minor,
            )
        }
        "amount" => {
            let discount_value = discount_value.normalize();
            if discount_value.scale() > u32::from(minor) || discount_value < Decimal::ZERO {
                return Err("minor_units");
            }
            discount_value
        }
        _ => return Err("discount_kind"),
    };
    if discount > extended {
        return Err("discount_exceeds_line");
    }
    let foreign_net = extended - discount;
    let mut bhd_extended = to_bhd(extended, rates.accounting_rate)?;
    let bhd_net = to_bhd(foreign_net, rates.accounting_rate)?;
    if bhd_net > bhd_extended {
        bhd_extended = bhd_net;
    }
    let bhd_discount = bhd_extended - bhd_net;
    let tax = if rates.vat_rate == rates.accounting_rate {
        bhd_net
            .checked_mul(tax_percent)
            .and_then(|value| value.checked_div(Decimal::from(100)))
            .map(round_fils)
            .ok_or("amount_invalid")?
    } else {
        vat_bhd(foreign_net, rates.vat_rate, tax_percent)?
    };
    if tax_percent < Decimal::ZERO || tax_percent > Decimal::from(100) {
        return Err("tax_rate");
    }
    let bhd_discount_value = if discount_kind == "percent" {
        discount_value
    } else {
        bhd_discount
    };
    Ok(ConvertedLine {
        foreign_quantity: quantity,
        foreign_unit_price,
        foreign_extended: extended,
        foreign_discount: discount,
        foreign_net,
        // The VAT charged in the document currency is the tax percent of the
        // foreign net whichever rate converts it to BHD. Only the BHD VAT
        // depends on the VAT rate. A zero here left the VAT out of the foreign
        // amount owed, so settling the foreign total wrote the VAT off as an
        // exchange difference.
        foreign_tax: round_minor(
            foreign_net
                .checked_mul(tax_percent)
                .and_then(|value| value.checked_div(Decimal::from(100)))
                .ok_or("amount_invalid")?,
            minor,
        ),
        bhd_unit_price: to_bhd(foreign_unit_price, rates.accounting_rate)?,
        bhd_discount_value,
        amounts: LineAmounts {
            extended: bhd_extended,
            discount: bhd_discount,
            net: bhd_net,
            tax,
            total: bhd_net + tax,
        },
    })
}

pub fn round_minor(value: Decimal, minor_units: u8) -> Decimal {
    value.round_dp_with_strategy(
        u32::from(minor_units),
        RoundingStrategy::MidpointAwayFromZero,
    )
}

pub fn user_message(code: &str) -> &'static str {
    match code {
        "exchange_rate_required" => {
            "Enter the exchange rate, the date, and where it was taken from. A foreign amount is not saved at 1."
        }
        "settlement_rate_required" => {
            "Enter the settlement rate, its date, the source, and a short note. The cash movement uses that rate. It is not taken from the accounting rate, and it is not guessed."
        }
        "exchange_rate" => "Enter the exchange rate as Bahraini dinars for 1 unit of the currency.",
        "historical_currency" => {
            "That currency code has been withdrawn. It can still be shown on an old record. Choose a current currency for this document."
        }
        "not_a_currency" => {
            "That ISO 4217 code is not a currency. Choose a currency from the list."
        }
        "unknown_currency" => "That code is not in the ISO 4217 list stored on this computer.",
        "rate_documentation" => {
            "Enter where the rate was taken from, and a short note. A rate without a source is not used."
        }
        "rate_date" | "tax_point_date" => "Enter the date as YYYY-MM-DD.",
        "minor_units" => {
            "This currency does not use that many decimal places. The extra digits were not rounded."
        }
        "currency_required" => dollar_message(),
        "settlement_rounding" => {
            "The foreign amount does not leave a valid dinar balance. Enter the remaining foreign amount to finish the document."
        }
        "fx_accounts_required" => {
            "Choose an exchange gain account and an exchange loss account before settling a foreign document."
        }
        "bank_fee" => "A bank fee is not part of this payment. Record it as its own expense.",
        "cash_mismatch" => "The BHD paid does not match the foreign amount at the documented rate.",
        "posted_currency_locked" => {
            "This document is posted. A later rate does not change its dinar amount, VAT, or journal."
        }
        _ => "Check the currency and the exchange rate.",
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn usd_input() -> CurrencyInput {
        CurrencyInput {
            code: "usd".to_owned(),
            accounting_rate: Some("0.376000".to_owned()),
            vat_rate: Some("0.376081".to_owned()),
            rate_date: Some("2026-03-01".to_owned()),
            rate_source: Some("Central Bank of Bahrain".to_owned()),
            rate_note: Some("Daily table saved for the tax point.".to_owned()),
            supply_date: Some("2026-03-02".to_owned()),
            tax_point_date: Some("2026-03-01".to_owned()),
            settlement_rate: None,
            settlement_rate_date: None,
            settlement_rate_source: None,
            settlement_rate_note: None,
        }
    }

    #[test]
    fn the_list_keeps_bhd_jpy_and_rejects_non_currencies() {
        let bhd = find("BHD").unwrap();
        assert_eq!(bhd.minor_units, Some(3));
        assert_eq!(bhd.kind, Kind::Ordinary);
        assert_eq!(find("JPY").unwrap().minor_units, Some(0));
        assert_eq!(find("USD").unwrap().minor_units, Some(2));
        assert_eq!(find("XAU").unwrap().kind, Kind::PreciousMetal);
        assert_eq!(find("XTS").unwrap().kind, Kind::Testing);
        assert_eq!(find("XXX").unwrap().kind, Kind::NoCurrency);
        assert_eq!(find("XDR").unwrap().kind, Kind::Fund);
        assert_eq!(find("BGN").unwrap().kind, Kind::Historical);
        assert!(
            catalogue()
                .iter()
                .any(|item| item.code == "BHD" && item.selectable)
        );
        assert!(
            catalogue()
                .iter()
                .any(|item| item.code == "XAU" && !item.selectable)
        );
        assert!(
            catalogue()
                .iter()
                .any(|item| item.code == "BGN" && !item.selectable)
        );
        assert!(describe("BGN").contains("historical"));
        assert!(describe("ZZZ").contains("not in ISO 4217"));
    }

    #[test]
    fn a_foreign_rate_is_not_invented_and_bhd_stays_one() {
        let bhd = lock_rates(&CurrencyInput::bhd(), "2026-03-01").unwrap();
        assert_eq!(bhd.accounting_rate, Decimal::ONE);
        assert_eq!(bhd.vat_rate, Decimal::ONE);
        let missing = CurrencyInput {
            code: "USD".to_owned(),
            ..CurrencyInput::bhd()
        };
        assert_eq!(
            lock_rates(&missing, "2026-03-01").unwrap_err(),
            "exchange_rate_required"
        );
        let silent = CurrencyInput {
            code: "USD".to_owned(),
            accounting_rate: Some("1".to_owned()),
            ..CurrencyInput::bhd()
        };
        assert_eq!(
            lock_rates(&silent, "2026-03-01").unwrap_err(),
            "rate_documentation"
        );
        let locked = lock_rates(&usd_input(), "2026-03-04").unwrap();
        assert_eq!(locked.direction, "1 USD = 0.376000 BHD");
        assert_eq!(locked.vat_direction, "1 USD = 0.376081 BHD");
        assert_eq!(locked.tax_point_date, "2026-03-01");
        assert_eq!(
            lock_rates(
                &CurrencyInput {
                    code: "XAU".to_owned(),
                    ..usd_input()
                },
                "2026-03-01"
            )
            .unwrap_err(),
            "not_a_currency"
        );
        assert_eq!(
            lock_rates(
                &CurrencyInput {
                    code: "BGN".to_owned(),
                    ..usd_input()
                },
                "2026-03-01"
            )
            .unwrap_err(),
            "historical_currency"
        );
    }

    #[test]
    fn two_payments_and_a_zero_decimal_currency_stay_exact() {
        let open = OpenForeign {
            foreign_open: Decimal::from_str("100.00").unwrap(),
            bhd_open: Decimal::from_str("37.600").unwrap(),
        };
        let first_foreign = Decimal::from_str("40.00").unwrap();
        let first_carrying = carrying_slice(&open, first_foreign).unwrap();
        assert_eq!(format_foreign(first_carrying, 3), "15.040");
        let first_cash = cash_for(first_foreign, Decimal::from_str("0.380").unwrap()).unwrap();
        assert_eq!(format_foreign(first_cash, 3), "15.200");
        assert_eq!(
            format_foreign(exchange_difference(first_cash, first_carrying), 3),
            "0.160"
        );
        let second_open = OpenForeign {
            foreign_open: Decimal::from_str("60.00").unwrap(),
            bhd_open: open.bhd_open - first_carrying,
        };
        let second_foreign = Decimal::from_str("60.00").unwrap();
        let second_carrying = carrying_slice(&second_open, second_foreign).unwrap();
        assert_eq!(format_foreign(second_carrying, 3), "22.560");
        let second_cash = cash_for(second_foreign, Decimal::from_str("0.370").unwrap()).unwrap();
        assert_eq!(format_foreign(second_cash, 3), "22.200");
        assert_eq!(
            format_foreign(exchange_difference(second_cash, second_carrying), 3),
            "-0.360"
        );
        assert_eq!(first_carrying + second_carrying, open.bhd_open);

        let yen = parse_foreign("1500", 0).unwrap();
        assert_eq!(format_foreign(yen, 0), "1500");
        assert_eq!(parse_foreign("1500.0", 0), Err("minor_units"));
        assert_eq!(
            format_foreign(
                to_bhd(yen, Decimal::from_str("0.002500").unwrap()).unwrap(),
                3
            ),
            "3.750"
        );
        assert_eq!(parse_foreign("10.001", 2), Err("minor_units"));
        assert_eq!(parse_foreign("0010", 2), Err("amount_invalid"));
    }

    #[test]
    fn a_dollar_sign_asks_for_a_currency() {
        assert_eq!(resolve_dollar("$10.00", None), Err("currency_required"));
        assert_eq!(
            resolve_dollar("$10.00", Some("USD")).unwrap(),
            Some("USD".to_owned())
        );
        assert_eq!(resolve_dollar("$10.00", Some("XAU")), Err("not_a_currency"));
        assert_eq!(resolve_dollar("USD 10.00", None).unwrap(), None);
        assert!(dollar_message().contains('$'));
    }

    #[test]
    fn one_hundred_dollars_converts_without_changing_the_foreign_price() {
        let locked = lock_rates(&usd_input(), "2026-03-04").unwrap();
        let line = convert_line(
            Decimal::ONE,
            Decimal::from_str("100.00").unwrap(),
            "percent",
            Decimal::ZERO,
            Decimal::from(10),
            &locked,
        )
        .unwrap();
        assert_eq!(format_foreign(line.foreign_unit_price, 2), "100.00");
        assert_eq!(format_foreign(line.amounts.net, 3), "37.600");
        assert_eq!(format_foreign(line.amounts.tax, 3), "3.761");
        assert_eq!(format_foreign(line.amounts.total, 3), "41.361");
        assert_eq!(
            convert_line(
                Decimal::ONE,
                Decimal::from_str("10.001").unwrap(),
                "amount",
                Decimal::ZERO,
                Decimal::ZERO,
                &locked,
            ),
            Err("minor_units")
        );
    }

    #[test]
    fn separate_vat_rate_uses_the_tax_point_conversion() {
        let net = Decimal::from_str("100.00").unwrap();
        let vat = vat_bhd(
            net,
            Decimal::from_str("0.376081").unwrap(),
            Decimal::from_str("10").unwrap(),
        )
        .unwrap();
        let accounting = to_bhd(net, Decimal::from_str("0.376000").unwrap()).unwrap();
        assert_eq!(format_foreign(accounting, 3), "37.600");
        assert_eq!(format_foreign(vat, 3), "3.761");
    }

    #[test]
    fn a_separate_vat_rate_keeps_the_vat_in_the_foreign_amount_owed() {
        let locked = lock_rates(&usd_input(), "2026-03-04").unwrap();
        assert_ne!(locked.vat_rate, locked.accounting_rate);
        let line = convert_line(
            Decimal::ONE,
            Decimal::from_str("100.00").unwrap(),
            "percent",
            Decimal::ZERO,
            Decimal::from(10),
            &locked,
        )
        .unwrap();
        assert_eq!(format_foreign(line.foreign_net, 2), "100.00");
        assert_eq!(format_foreign(line.foreign_tax, 2), "10.00");
        assert_eq!(format_foreign(line.amounts.tax, 3), "3.761");
        let zero_rated = convert_line(
            Decimal::ONE,
            Decimal::from_str("100.00").unwrap(),
            "percent",
            Decimal::ZERO,
            Decimal::ZERO,
            &locked,
        )
        .unwrap();
        assert_eq!(format_foreign(zero_rated.foreign_tax, 2), "0.00");
    }
}
