use std::str::FromStr;

use rust_decimal::Decimal;
use serde_json::Value;
use sqlx::{PgPool, Row};
use zoom_accounting_backend::{Config, lazy_pool};

// The same cases run against the Rust API and the Flutter preview. See docs/PRICING.md.
fn cases() -> Value {
    serde_json::from_str(include_str!("../../docs/pricing_golden_cases.json")).unwrap()
}

fn migrator_pool() -> PgPool {
    let config = Config::migrator_from_env().expect("migrator configuration");
    assert_eq!(config.database.name, "zoom_accounting_test");
    lazy_pool(&config)
}

fn amount(value: &Value) -> Decimal {
    Decimal::from_str(value.as_str().unwrap()).unwrap()
}

fn optional(value: &Value) -> Option<String> {
    value.as_str().map(str::to_owned)
}

#[tokio::test]
#[ignore = "requires the migrated zoom_accounting_test database"]
async fn database_pricing_matches_the_golden_cases() {
    let pool = migrator_pool();
    let cases = cases();

    for case in cases["lines"].as_array().unwrap() {
        if case.get("error").is_some() {
            continue;
        }
        let name = case["name"].as_str().unwrap();
        let row = sqlx::query(
            "SELECT extended_amount::text, discount_amount::text, net_amount::text, \
             tax_amount::text, line_total::text \
             FROM sales_line_amounts($1::numeric, $2::numeric, $3, $4::numeric, $5::numeric)",
        )
        .bind(case["quantity"].as_str())
        .bind(case["unit_price"].as_str())
        .bind(case["discount_kind"].as_str())
        .bind(case["discount_value"].as_str())
        .bind(case["tax_rate"].as_str())
        .fetch_one(&pool)
        .await
        .unwrap_or_else(|error| panic!("{name}: {error}"));
        let expect = &case["expect"];
        for (index, key) in ["extended", "discount", "net", "tax", "total"]
            .iter()
            .enumerate()
        {
            let found: String = row.get(index);
            assert_eq!(
                Decimal::from_str(&found).unwrap(),
                amount(&expect[*key]),
                "{name} {key}"
            );
        }
    }

    for case in cases["purchase_costs"].as_array().unwrap() {
        let name = case["name"].as_str().unwrap();
        let cost: String =
            sqlx::query_scalar("SELECT purchase_line_cost($1::numeric, $2::numeric, $3)::text")
                .bind(case["net"].as_str())
                .bind(case["tax"].as_str())
                .bind(case["recoverable"].as_bool())
                .fetch_one(&pool)
                .await
                .unwrap_or_else(|error| panic!("{name}: {error}"));
        assert_eq!(
            Decimal::from_str(&cost).unwrap(),
            amount(&case["expect"]["cost"]),
            "{name}"
        );
    }

    for case in cases["correction_slices"].as_array().unwrap() {
        let name = case["name"].as_str().unwrap();
        let (original, used) = (&case["original"], &case["used"]);
        let result = sqlx::query(
            "SELECT quantity::text, net_amount::text, tax_amount::text FROM correction_slice(\
             $1, $2::numeric, $3::numeric, $4::numeric, $5::numeric, $6::numeric, \
             $7::numeric, $8::numeric, $9::numeric)",
        )
        .bind(case["basis"].as_str())
        .bind(optional(&case["quantity"]))
        .bind(optional(&case["net"]))
        .bind(original["quantity"].as_str())
        .bind(original["net"].as_str())
        .bind(original["tax"].as_str())
        .bind(used["quantity"].as_str())
        .bind(used["net"].as_str())
        .bind(used["tax"].as_str())
        .fetch_one(&pool)
        .await;
        if let Some(code) = case["error"].as_str() {
            let error = result.expect_err(name);
            let message = error
                .as_database_error()
                .map(|error| error.message().to_owned());
            assert_eq!(message.as_deref(), Some(code), "{name}");
            continue;
        }
        let row = result.unwrap_or_else(|error| panic!("{name}: {error}"));
        let expect = &case["expect"];
        for (index, key) in ["quantity", "net", "tax"].iter().enumerate() {
            let found: String = row.get(index);
            assert_eq!(
                Decimal::from_str(&found).unwrap(),
                amount(&expect[*key]),
                "{name} {key}"
            );
        }
    }
}
