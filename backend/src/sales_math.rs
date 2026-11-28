use rust_decimal::Decimal;
use rust_decimal::RoundingStrategy;
use std::str::FromStr;

use crate::money::{self, format_bhd};

/// Bahrain standard VAT rate since 1 January 2022, from the NBR VAT FAQ.
pub const BAHRAIN_STANDARD_VAT_RATE: &str = "10.000";

/// Earlier Bahrain VAT rate, still accepted on a standard-rated tax code.
pub const BAHRAIN_REDUCED_VAT_RATE: &str = "5.000";

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LineAmounts {
    pub extended: Decimal,
    pub discount: Decimal,
    pub net: Decimal,
    pub tax: Decimal,
    pub total: Decimal,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DocumentTotals {
    pub subtotal: Decimal,
    pub discount: Decimal,
    pub tax: Decimal,
    pub total: Decimal,
}

/// The quantity column limit on quotation, invoice, and bill lines.
pub const MAX_QUANTITY: &str = "999999999999.9999";

pub fn round_fils(value: Decimal) -> Decimal {
    value.round_dp_with_strategy(3, RoundingStrategy::MidpointAwayFromZero)
}

fn maximum_amount() -> Decimal {
    money::parse_amount(money::MAX_AMOUNT).expect("maximum")
}

/// `numerator * factor / 100`, or `None` when the product is outside the
/// decimal range. Results inside the money limit are exact before rounding.
fn percent_of(numerator: Decimal, factor: Decimal) -> Option<Decimal> {
    numerator
        .checked_mul(factor)?
        .checked_div(Decimal::from(100))
        .map(round_fils)
}

pub fn price_line(
    quantity: Decimal,
    unit_price: Decimal,
    discount_kind: &str,
    discount_value: Decimal,
    tax_rate: Decimal,
) -> Result<LineAmounts, &'static str> {
    if quantity <= Decimal::ZERO
        || quantity.scale() > 4
        || quantity > Decimal::from_str(MAX_QUANTITY).expect("maximum quantity")
    {
        return Err("quantity_invalid");
    }
    if unit_price.is_sign_negative() || unit_price.scale() > 3 || unit_price > maximum_amount() {
        return Err("amount_invalid");
    }
    let extended = quantity
        .checked_mul(unit_price)
        .map(round_fils)
        .ok_or("amount_invalid")?;
    if extended > maximum_amount() {
        return Err("amount_invalid");
    }
    let discount = match discount_kind {
        "percent" => {
            if discount_value.is_sign_negative()
                || discount_value > Decimal::from(100)
                || discount_value.scale() > 4
            {
                return Err("discount_invalid");
            }
            percent_of(extended, discount_value).ok_or("amount_invalid")?
        }
        "amount" => {
            if discount_value.is_sign_negative() || discount_value.scale() > 3 {
                return Err("discount_invalid");
            }
            discount_value
        }
        _ => return Err("discount_kind"),
    };
    if discount > extended {
        return Err("discount_exceeds_line");
    }
    let net = extended - discount;
    if tax_rate.is_sign_negative() || tax_rate.scale() > 3 || tax_rate > Decimal::from(100) {
        return Err("tax_rate");
    }
    let tax = percent_of(net, tax_rate).ok_or("amount_invalid")?;
    Ok(LineAmounts {
        extended,
        discount,
        net,
        tax,
        total: net + tax,
    })
}

pub fn sum_lines(lines: &[LineAmounts]) -> Result<DocumentTotals, &'static str> {
    finish_totals(lines, false)
}

/// Expenses may total exactly zero. A negative total is still rejected.
/// Invoices and bills keep using `sum_lines`, which rejects zero.
pub fn sum_lines_allowing_zero(lines: &[LineAmounts]) -> Result<DocumentTotals, &'static str> {
    finish_totals(lines, true)
}

fn finish_totals(lines: &[LineAmounts], allow_zero: bool) -> Result<DocumentTotals, &'static str> {
    if lines.is_empty() || lines.len() > 40 {
        return Err(if lines.is_empty() {
            "no_lines"
        } else {
            "too_many_lines"
        });
    }
    let mut totals = DocumentTotals {
        subtotal: Decimal::ZERO,
        discount: Decimal::ZERO,
        tax: Decimal::ZERO,
        total: Decimal::ZERO,
    };
    for line in lines {
        totals.subtotal += line.extended;
        totals.discount += line.discount;
        totals.tax += line.tax;
        totals.total += line.total;
    }
    if totals.total.is_sign_negative() || (!allow_zero && totals.total.is_zero()) {
        return Err("invoice_total");
    }
    // The receivable or payable journal line carries the whole total.
    if totals.total > maximum_amount() {
        return Err("document_total_limit");
    }
    Ok(totals)
}

pub fn parse_quantity(input: &str) -> Result<Decimal, &'static str> {
    parse_scaled(input, 4, false, "quantity_invalid").and_then(|value| {
        if value > Decimal::ZERO
            && value <= Decimal::from_str(MAX_QUANTITY).expect("maximum quantity")
        {
            Ok(value)
        } else {
            Err("quantity_invalid")
        }
    })
}

pub fn parse_percent(input: &str) -> Result<Decimal, &'static str> {
    let value = parse_scaled(input, 4, true, "discount_invalid")?;
    if value > Decimal::from(100) {
        Err("discount_invalid")
    } else {
        Ok(value)
    }
}

pub fn parse_rate(input: &str) -> Result<Decimal, &'static str> {
    let value = parse_scaled(input, 3, true, "tax_rate")?;
    if value > Decimal::from(100) {
        Err("tax_rate")
    } else {
        Ok(value)
    }
}

pub fn format_places(value: Decimal, places: u32) -> String {
    let mut scaled = value;
    if scaled.scale() < places {
        scaled.rescale(places);
    }
    scaled.to_string()
}

pub fn format_money(value: Decimal) -> String {
    format_bhd(value)
}

fn parse_scaled(
    input: &str,
    max_fraction: usize,
    allow_zero: bool,
    scale_error: &'static str,
) -> Result<Decimal, &'static str> {
    let text = input.trim();
    if text.is_empty() || text.len() > 40 {
        return Err("amount_invalid");
    }
    let mut seen_digit = false;
    let mut seen_dot = false;
    let mut fraction = 0;
    let mut integer_digits = 0;
    for character in text.chars() {
        if character == '.' && !seen_dot {
            seen_dot = true;
            continue;
        }
        if !character.is_ascii_digit() {
            return Err("amount_invalid");
        }
        seen_digit = true;
        if seen_dot {
            fraction += 1;
            if fraction > max_fraction {
                return Err(scale_error);
            }
        } else {
            integer_digits += 1;
            if integer_digits > 17 {
                return Err("amount_invalid");
            }
        }
    }
    if !seen_digit || (seen_dot && fraction == 0) {
        return Err("amount_invalid");
    }
    let integer = text.split('.').next().unwrap_or(text);
    if integer.len() > 1 && integer.starts_with('0') {
        return Err("amount_invalid");
    }
    let value = Decimal::from_str(text).map_err(|_| "amount_invalid")?;
    if value.is_sign_negative() || (!allow_zero && value.is_zero()) {
        return Err(scale_error);
    }
    Ok(value)
}

#[cfg(test)]
mod tests {
    use super::*;
    use rust_decimal::Decimal;

    fn line(quantity: &str, price: &str, kind: &str, discount: &str, rate: &str) -> LineAmounts {
        price_line(
            parse_quantity(quantity).unwrap(),
            money::parse_amount(price).unwrap(),
            kind,
            if kind == "percent" {
                parse_percent(discount).unwrap()
            } else {
                money::parse_amount(discount).unwrap()
            },
            parse_rate(rate).unwrap(),
        )
        .unwrap()
    }

    #[test]
    fn an_expense_total_of_zero_is_kept_and_an_invoice_total_of_zero_is_not() {
        let zero = price_line(
            Decimal::ONE,
            Decimal::ZERO,
            "amount",
            Decimal::ZERO,
            Decimal::ZERO,
        )
        .unwrap();
        assert_eq!(
            format_money(sum_lines_allowing_zero(&[zero.clone()]).unwrap().total),
            "0.000"
        );
        assert_eq!(sum_lines(&[zero]).unwrap_err(), "invoice_total");
    }

    #[test]
    fn rounds_half_away_from_zero_before_tax_and_sums_line_tax() {
        assert_eq!(
            format_money(round_fils(Decimal::from_str("1.0005").unwrap())),
            "1.001"
        );
        assert_eq!(
            format_money(round_fils(Decimal::from_str("1.0004").unwrap())),
            "1.000"
        );
        let priced = line("1.5", "0.001", "amount", "0.000", "0.000");
        assert_eq!(format_money(priced.extended), "0.002");
        let midpoint = line("2.0005", "1.000", "amount", "0.000", "0.000");
        assert_eq!(format_money(midpoint.extended), "2.001");
        let percent = line("1", "10.005", "percent", "10", "10");
        assert_eq!(format_money(percent.discount), "1.001");
        assert_eq!(format_money(percent.net), "9.004");
        assert_eq!(format_money(percent.tax), "0.900");
        assert_eq!(format_money(percent.total), "9.904");
        let plain = line("1", "100", "amount", "0", "0");
        assert_eq!(format_money(plain.total), "100.000");
        assert_eq!(format_money(plain.tax), "0.000");
        let standard = line("1", "100", "amount", "0", "10");
        assert_eq!(format_money(standard.tax), "10.000");
        assert_eq!(format_money(standard.total), "110.000");
        let tiny_tax = line("1", "0.005", "amount", "0", "10");
        assert_eq!(format_money(tiny_tax.tax), "0.001");
        let first = line("1", "10.005", "percent", "10", "10");
        let second = line("2", "5.000", "amount", "1.000", "0");
        let totals = sum_lines(&[first, second]).unwrap();
        assert_eq!(
            format_money(totals.tax),
            format_money(line("1", "10.005", "percent", "10", "10").tax)
        );
        assert_eq!(format_money(totals.subtotal), "20.005");
    }

    fn golden_line(case: &serde_json::Value) -> Result<LineAmounts, &'static str> {
        let text = |key: &str| case[key].as_str().expect(key);
        let quantity = parse_quantity(text("quantity"))?;
        let unit_price = money::parse_amount(text("unit_price")).map_err(|_| "amount_invalid")?;
        let kind = text("discount_kind");
        let discount = if kind == "percent" {
            parse_percent(text("discount_value"))?
        } else {
            money::parse_amount(text("discount_value")).map_err(|_| "discount_invalid")?
        };
        price_line(
            quantity,
            unit_price,
            kind,
            discount,
            parse_rate(text("tax_rate"))?,
        )
    }

    #[test]
    fn pricing_golden_cases() {
        let cases: serde_json::Value =
            serde_json::from_str(include_str!("../../docs/pricing_golden_cases.json")).unwrap();
        let mut priced = std::collections::HashMap::new();
        for case in cases["lines"].as_array().unwrap() {
            let name = case["name"].as_str().unwrap();
            let result = golden_line(case);
            if let Some(code) = case["error"].as_str() {
                assert_eq!(result.err(), Some(code), "{name}");
                continue;
            }
            let line = result.unwrap_or_else(|error| panic!("{name}: {error}"));
            let expect = &case["expect"];
            for (key, value) in [
                ("extended", line.extended),
                ("discount", line.discount),
                ("net", line.net),
                ("tax", line.tax),
                ("total", line.total),
            ] {
                assert_eq!(
                    format_money(value),
                    expect[key].as_str().unwrap(),
                    "{name} {key}"
                );
            }
            priced.insert(name.to_owned(), line);
        }
        for case in cases["documents"].as_array().unwrap() {
            let name = case["name"].as_str().unwrap();
            let repeat = case["repeat"].as_u64().unwrap_or(1);
            let mut lines = Vec::new();
            for _ in 0..repeat {
                for line in case["lines"].as_array().unwrap() {
                    lines.push(priced[line.as_str().unwrap()].clone());
                }
            }
            let result = sum_lines(&lines);
            if let Some(code) = case["error"].as_str() {
                assert_eq!(result.err(), Some(code), "{name}");
                continue;
            }
            let totals = result.unwrap_or_else(|error| panic!("{name}: {error}"));
            let expect = &case["expect"];
            for (key, value) in [
                ("subtotal", totals.subtotal),
                ("discount", totals.discount),
                ("tax", totals.tax),
                ("total", totals.total),
            ] {
                assert_eq!(
                    format_money(value),
                    expect[key].as_str().unwrap(),
                    "{name} {key}"
                );
            }
        }
    }

    #[test]
    fn rejects_missing_precision_and_a_discount_above_the_line() {
        assert!(parse_quantity("0").is_err());
        assert!(parse_quantity("1.00000").is_err());
        assert!(parse_quantity("-1").is_err());
        assert!(
            price_line(
                parse_quantity("1").unwrap(),
                money::parse_amount("10.000").unwrap(),
                "amount",
                money::parse_amount("10.001").unwrap(),
                parse_rate("0").unwrap(),
            )
            .is_err()
        );
        assert!(parse_rate("").is_err());
    }
}
