use rust_decimal::Decimal;
use std::str::FromStr;

pub const MAX_AMOUNT: &str = "99999999999999999.999";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AmountError {
    Invalid,
    Scale,
    Range,
}

pub fn parse_amount(input: &str) -> Result<Decimal, AmountError> {
    let text = input.trim();
    if text.is_empty() || text.len() > 40 {
        return Err(AmountError::Invalid);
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
            return Err(AmountError::Invalid);
        }
        seen_digit = true;
        if seen_dot {
            fraction += 1;
            if fraction > 3 {
                return Err(AmountError::Scale);
            }
        } else {
            integer_digits += 1;
            if integer_digits > 17 {
                return Err(AmountError::Range);
            }
        }
    }
    if !seen_digit || (seen_dot && fraction == 0) {
        return Err(AmountError::Invalid);
    }
    let integer = text.split('.').next().unwrap_or(text);
    if integer.len() > 1 && integer.starts_with('0') {
        return Err(AmountError::Invalid);
    }
    let value = Decimal::from_str(text).map_err(|_| AmountError::Invalid)?;
    if value.is_sign_negative() || value.scale() > 3 {
        return Err(AmountError::Invalid);
    }
    if value > Decimal::from_str(MAX_AMOUNT).expect("maximum amount") {
        return Err(AmountError::Range);
    }
    Ok(value)
}

pub fn format_bhd(value: Decimal) -> String {
    let mut scaled = value;
    if scaled.scale() < 3 {
        scaled.rescale(3);
    }
    scaled.to_string()
}

/// Display grouping. API and storage keep [format_bhd].
pub fn group_amount(value: &str) -> String {
    let text = value.trim();
    let (sign, rest) = if let Some(stripped) = text.strip_prefix('-') {
        ("-", stripped)
    } else {
        ("", text)
    };
    let Some((integer, fraction)) = rest.split_once('.') else {
        return value.to_owned();
    };
    if integer.is_empty()
        || !integer.bytes().all(|byte| byte.is_ascii_digit())
        || fraction.is_empty()
        || !fraction.bytes().all(|byte| byte.is_ascii_digit())
    {
        return value.to_owned();
    }
    if integer.len() <= 3 {
        return text.to_owned();
    }
    let mut grouped = String::new();
    for (index, character) in integer.chars().rev().enumerate() {
        if index > 0 && index % 3 == 0 {
            grouped.push(',');
        }
        grouped.push(character);
    }
    let whole: String = grouped.chars().rev().collect();
    format!("{sign}{whole}.{fraction}")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn accepts_bhd_scale_and_rejects_binary_floating_input() {
        let amount = parse_amount("100.000").unwrap();
        assert_eq!(format_bhd(amount), "100.000");
        assert_eq!(format_bhd(parse_amount("100").unwrap()), "100.000");
        assert_eq!(group_amount("100000.000"), "100,000.000");
        assert_eq!(group_amount("100000.00"), "100,000.00");
        assert_eq!(group_amount("-4000.000"), "-4,000.000");
        assert_eq!(group_amount("100.000"), "100.000");
        assert_eq!(group_amount("INV-1000"), "INV-1000");
        assert_eq!(format_bhd(parse_amount("100").unwrap()), "100.000");
        assert_eq!(
            parse_amount("100.5").unwrap() + parse_amount("0.125").unwrap(),
            parse_amount("100.625").unwrap()
        );
        assert_eq!(parse_amount("100.0001"), Err(AmountError::Scale));
        assert_eq!(parse_amount("-1.000"), Err(AmountError::Invalid));
        assert_eq!(parse_amount("NaN"), Err(AmountError::Invalid));
        assert_eq!(parse_amount("1e2"), Err(AmountError::Invalid));
        assert_eq!(
            parse_amount("100000000000000000.000"),
            Err(AmountError::Range)
        );
    }

    #[test]
    fn line_limit_and_journal_totals_stay_exact_past_i64() {
        let maximum = parse_amount(MAX_AMOUNT).unwrap();
        assert_eq!(format_bhd(maximum), MAX_AMOUNT);
        assert_eq!(
            parse_amount("100000000000000000.000"),
            Err(AmountError::Range)
        );

        let boundary = parse_amount("9223372036854775.807").unwrap();
        let above = parse_amount("9223372036854775.808").unwrap();
        assert_eq!(format_bhd(boundary), "9223372036854775.807");
        assert_eq!(format_bhd(above), "9223372036854775.808");

        let half = parse_amount("5000000000000000.000").unwrap();
        assert_eq!(format_bhd(half + half), "10000000000000000.000");

        let mut forty_lines = Decimal::ZERO;
        for _ in 0..40 {
            forty_lines += maximum;
        }
        assert_eq!(format_bhd(forty_lines), "3999999999999999999.960");

        let short = parse_amount("99999999999999999.998").unwrap();
        assert_eq!(format_bhd(maximum - short), "0.001");

        let encoded = serde_json::to_string(&format_bhd(maximum)).unwrap();
        assert_eq!(encoded, "\"99999999999999999.999\"");
        let decoded: String = serde_json::from_str(&encoded).unwrap();
        assert_eq!(format_bhd(parse_amount(&decoded).unwrap()), MAX_AMOUNT);
    }
}
