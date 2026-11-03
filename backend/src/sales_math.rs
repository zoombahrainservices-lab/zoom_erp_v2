use rust_decimal::Decimal;
use rust_decimal::RoundingStrategy;
use std::str::FromStr;

use crate::money::{self, format_bhd};

/// Bahrain standard VAT rate since 1 January 2022, from the NBR VAT FAQ.
pub const BAHRAIN_STANDARD_VAT_RATE: &str = "10.000";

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

pub fn round_fils(value: Decimal) -> Decimal {
    value.round_dp_with_strategy(3, RoundingStrategy::MidpointAwayFromZero)
}

pub fn price_line(
    quantity: Decimal,
    unit_price: Decimal,
    discount_kind: &str,
    discount_value: Decimal,
    tax_rate: Decimal,
) -> Result<LineAmounts, &'static str> {
    if quantity <= Decimal::ZERO || quantity.scale() > 4 {
        return Err("quantity_invalid");
    }
    if unit_price.is_sign_negative() || unit_price.scale() > 3 {
        return Err("amount_invalid");
    }
    let extended = round_fils(quantity * unit_price);
    if extended > money::parse_amount(money::MAX_AMOUNT).expect("maximum") {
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
            round_fils((extended * discount_value) / Decimal::from(100))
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
    let tax = round_fils((net * tax_rate) / Decimal::from(100));
    Ok(LineAmounts {
        extended,
        discount,
        net,
        tax,
        total: net + tax,
    })
}

pub fn sum_lines(lines: &[LineAmounts]) -> Result<DocumentTotals, &'static str> {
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
    if totals.total <= Decimal::ZERO {
        return Err("invoice_total");
    }
    Ok(totals)
}

pub fn parse_quantity(input: &str) -> Result<Decimal, &'static str> {
    parse_scaled(input, 4, false, "quantity_invalid").and_then(|value| {
        if value > Decimal::ZERO {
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
