//! Recurring rental projects.
//!
//! One agreement keeps one project for its whole term. Each billing date gets
//! one draft sales invoice. Creating that draft does not post income and does
//! not send anything to the customer. The assigned staff member is reminded
//! to review the draft, then to collect the balance after it is issued.
//!
//! The billing day is the day of the first billing date. A short month uses
//! its last day, and the following month returns to the original day.

use std::collections::BTreeSet;
use std::str::FromStr;

use rust_decimal::Decimal;
use serde::Deserialize;
use serde_json::{Value, json};
use sqlx::{PgPool, Postgres, Transaction};
use uuid::Uuid;

use crate::api_error::{self, ApiError};
use crate::assets_rules::CivilDate;
use crate::currencies::{self, CurrencyInput};
use crate::money;
use crate::sales::{self, DocumentInput, LineInput};

const MONTHS_CAP: i32 = 480;

#[derive(Clone, Deserialize)]
pub struct AgreementInput {
    pub unit_label: String,
    pub rent_amount: String,
    #[serde(default = "bhd_code")]
    pub currency_code: String,
    pub tax_code_id: Uuid,
    pub revenue_account_id: Uuid,
    pub frequency: String,
    /// First date Zoom may create a draft. Earlier agreement months are not drafted.
    pub first_billing_date: String,
    /// When the lease or service began. May be earlier than `first_billing_date`.
    #[serde(default)]
    pub agreement_start: Option<String>,
    #[serde(default)]
    pub due_days: i32,
    #[serde(default)]
    pub contract_end: Option<String>,
    #[serde(default)]
    pub accounting_rate: Option<String>,
    #[serde(default)]
    pub vat_rate: Option<String>,
    #[serde(default)]
    pub rate_date: Option<String>,
    #[serde(default)]
    pub rate_source: Option<String>,
    #[serde(default)]
    pub rate_note: Option<String>,
    /// The property or head lease. Office Rent and Warehouse Rent stay categories.
    #[serde(default)]
    pub property_activity_id: Option<Uuid>,
}

fn bhd_code() -> String {
    "BHD".to_owned()
}

#[derive(Clone, Deserialize)]
pub struct PreviewInput {
    pub frequency: String,
    pub first_billing_date: String,
    #[serde(default)]
    pub agreement_start: Option<String>,
    #[serde(default)]
    pub due_days: i32,
    #[serde(default)]
    pub contract_end: Option<String>,
}

pub struct PreparedAgreement {
    pub unit_label: String,
    pub rent_amount: String,
    pub currency_code: String,
    pub tax_code_id: Uuid,
    pub revenue_account_id: Uuid,
    pub frequency: String,
    pub anchor_day: i16,
    pub agreement_start: String,
    pub first_billing_date: String,
    pub due_days: i32,
    pub contract_end: Option<String>,
    pub accounting_rate: Option<String>,
    pub vat_rate: Option<String>,
    pub rate_date: Option<String>,
    pub rate_source: String,
    pub rate_note: String,
    pub property_activity_id: Option<Uuid>,
}

struct Agreement {
    company_id: Uuid,
    job_id: Uuid,
    code: String,
    vertical_id: Option<Uuid>,
    organization_id: Option<Uuid>,
    responsible_user_id: Option<Uuid>,
    stage: String,
    unit_label: String,
    rent_amount: String,
    currency_code: String,
    tax_code_id: Uuid,
    revenue_account_id: Uuid,
    frequency: String,
    anchor_day: i16,
    agreement_start: String,
    first_billing_date: String,
    due_days: i32,
    contract_end: Option<String>,
    status: String,
    ended_on: Option<String>,
    accounting_rate: Option<String>,
    vat_rate: Option<String>,
    rate_date: Option<String>,
    rate_source: String,
    rate_note: String,
    property_activity_id: Option<Uuid>,
}

pub fn normalize_kind(kind: Option<&str>) -> Result<&'static str, ApiError> {
    match kind.map(str::trim).filter(|kind| !kind.is_empty()) {
        None | Some("standard") => Ok("standard"),
        Some("logistics_shipment") => Ok("logistics_shipment"),
        Some("recurring") => Ok("recurring"),
        Some(_) => Err(ApiError::validation(
            "job_kind",
            "Choose Project, Logistics shipment, or Recurring project.",
        )),
    }
}

pub fn agreement_fingerprint(agreement: &PreparedAgreement) -> String {
    format!(
        "{}\n{}\n{}\n{}\n{}\n{}\n{}\n{}\n{}\n{}\n{}\n{}",
        agreement.unit_label,
        agreement.rent_amount,
        agreement.currency_code,
        agreement.tax_code_id,
        agreement.revenue_account_id,
        agreement.frequency,
        agreement.agreement_start,
        agreement.first_billing_date,
        agreement.due_days,
        agreement.contract_end.as_deref().unwrap_or(""),
        agreement.accounting_rate.as_deref().unwrap_or(""),
        agreement
            .property_activity_id
            .map(|id| id.to_string())
            .unwrap_or_default(),
    )
}

/// Days from the due date. Negative is before it, zero is the due date, and
/// positive is after it. One reminder carries all three dates.
pub const COLLECTION_OFFSETS: [i32; 3] = [-3, 0, 3];

/// The collection reminder is shown from three days before the due date, and
/// stays while a balance remains. That includes the due date and three days after.
#[cfg(test)]
pub fn collection_notice(today: CivilDate, due: CivilDate) -> bool {
    due.days_until(today) >= -3
}

pub fn months_per_step(frequency: &str) -> i32 {
    match frequency {
        "quarterly" => 3,
        "yearly" => 12,
        _ => 1,
    }
}

/// Billing date `step` periods after the first one. The anchor day does not
/// move when a short month clamps it.
pub fn billing_date(
    first: CivilDate,
    anchor_day: u8,
    step: i32,
    months_per_step: i32,
) -> CivilDate {
    let index = first.year * 12 + i32::from(first.month) - 1 + step * months_per_step;
    let year = index.div_euclid(12);
    let month = u8::try_from(index.rem_euclid(12) + 1).unwrap_or(1);
    CivilDate::clamped(year, month, anchor_day).unwrap_or(first)
}

fn first_on_or_after(
    first: CivilDate,
    anchor_day: u8,
    step_months: i32,
    today: CivilDate,
    contract_end: Option<CivilDate>,
) -> Option<CivilDate> {
    for step in 0..MONTHS_CAP {
        let date = billing_date(first, anchor_day, step, step_months);
        if contract_end.is_some_and(|end| date > end) {
            return None;
        }
        if date >= today {
            return Some(date);
        }
    }
    None
}

fn allowed(date: CivilDate, contract_end: Option<CivilDate>, ended_on: Option<CivilDate>) -> bool {
    contract_end.is_none_or(|end| date <= end) && ended_on.is_none_or(|end| date <= end)
}

pub fn periods_through(
    first: CivilDate,
    anchor_day: u8,
    step_months: i32,
    through: CivilDate,
    contract_end: Option<CivilDate>,
    ended_on: Option<CivilDate>,
) -> Vec<CivilDate> {
    let mut dates = Vec::new();
    for step in 0..MONTHS_CAP {
        let date = billing_date(first, anchor_day, step, step_months);
        if !allowed(date, contract_end, ended_on) || date > through {
            break;
        }
        dates.push(date);
    }
    dates
}

fn next_unbilled(
    first: CivilDate,
    anchor_day: u8,
    step_months: i32,
    billed: &BTreeSet<CivilDate>,
    contract_end: Option<CivilDate>,
    ended_on: Option<CivilDate>,
) -> Option<CivilDate> {
    for step in 0..MONTHS_CAP {
        let date = billing_date(first, anchor_day, step, step_months);
        if !allowed(date, contract_end, ended_on) {
            return None;
        }
        if !billed.contains(&date) {
            return Some(date);
        }
    }
    None
}

fn parse_day(
    value: &str,
    field: &'static str,
    message: &'static str,
) -> Result<CivilDate, ApiError> {
    CivilDate::parse(value.trim()).ok_or(ApiError::validation(field, message))
}

fn frequency(value: &str) -> Result<&'static str, ApiError> {
    match value.trim() {
        "monthly" => Ok("monthly"),
        "quarterly" => Ok("quarterly"),
        "yearly" => Ok("yearly"),
        _ => Err(ApiError::validation(
            "billing_frequency",
            "Choose monthly, quarterly, or yearly billing.",
        )),
    }
}

fn due_days(days: i32) -> Result<i32, ApiError> {
    if (0..=365).contains(&days) {
        Ok(days)
    } else {
        Err(ApiError::validation(
            "due_days",
            "Payment is due on the invoice date or up to 365 days after it.",
        ))
    }
}

pub fn preview(input: &PreviewInput, today: CivilDate) -> Result<Value, ApiError> {
    let frequency = frequency(&input.frequency)?;
    let first = parse_day(
        &input.first_billing_date,
        "first_billing_date",
        "Enter the first billing date.",
    )?;
    let days = due_days(input.due_days)?;
    let contract_end = match input.contract_end.as_deref() {
        Some(value) if !value.trim().is_empty() => Some(parse_day(
            value,
            "contract_end",
            "Enter a real contract end date, or leave it blank.",
        )?),
        _ => None,
    };
    if contract_end.is_some_and(|end| end < first) {
        return Err(ApiError::validation(
            "contract_end",
            "The contract end cannot be before Start ERP billing from.",
        ));
    }
    let agreement_start = match input.agreement_start.as_deref() {
        Some(value) if !value.trim().is_empty() => Some(parse_day(
            value,
            "agreement_start",
            "Enter the agreement start date, or leave it blank.",
        )?),
        _ => None,
    };
    if agreement_start.is_some_and(|start| start > first) {
        return Err(ApiError::validation(
            "first_billing_date",
            "Start ERP billing from cannot be earlier than the agreement start date.",
        ));
    }
    let anchor = first.day;
    let step = months_per_step(frequency);
    let due_now = if first > today {
        Vec::new()
    } else {
        periods_through(first, anchor, step, today, contract_end, None)
    };
    let upcoming = first_on_or_after(first, anchor, step, today, contract_end);
    let next = upcoming.unwrap_or(first);
    let note = if first > today {
        "No draft is created until Start ERP billing from."
    } else if !due_now.is_empty() {
        "Drafts are created for billing dates from Start ERP billing from through today. Each period is created once. Periods before that date are not drafted."
    } else {
        ""
    };
    let periods: Vec<Value> = due_now
        .iter()
        .map(|date| {
            json!({
                "date": date.iso(),
                "label": period_label(*date, frequency),
            })
        })
        .collect();
    Ok(json!({
        "next_invoice_date": next.iso(),
        "payment_due_date": next.add_days(days).iso(),
        "first_invoice_date": first.iso(),
        "first_payment_due_date": first.add_days(days).iso(),
        "anchor_day": anchor,
        "past_draft_count": due_now.len(),
        "past_periods": periods,
        "no_draft_until": if first > today { Some(first.iso()) } else { None },
        "note": note,
    }))
}

pub async fn prepare(
    pool: &PgPool,
    company_id: Uuid,
    customer_id: Option<Uuid>,
    responsible_user_id: Option<Uuid>,
    input: AgreementInput,
) -> Result<PreparedAgreement, ApiError> {
    if customer_id.is_none() {
        return Err(ApiError::validation(
            "job_customer",
            "Choose the customer for this rental agreement.",
        ));
    }
    if responsible_user_id.is_none() {
        return Err(ApiError::validation(
            "responsible_user",
            "Choose the staff member who reviews the rent invoices.",
        ));
    }
    let unit_label = input.unit_label.trim().to_owned();
    if unit_label.is_empty() || unit_label.chars().count() > 120 {
        return Err(ApiError::validation(
            "unit_label",
            "Enter the office, unit, or service in 120 characters or fewer.",
        ));
    }
    let frequency = frequency(&input.frequency)?.to_owned();
    let first = parse_day(
        &input.first_billing_date,
        "first_billing_date",
        "Enter Start ERP billing from.",
    )?;
    let agreement_start = match input.agreement_start.as_deref() {
        Some(value) if !value.trim().is_empty() => {
            parse_day(value, "agreement_start", "Enter the agreement start date.")?
        }
        _ => first,
    };
    if agreement_start > first {
        return Err(ApiError::validation(
            "first_billing_date",
            "Start ERP billing from cannot be earlier than the agreement start date.",
        ));
    }
    let days = due_days(input.due_days)?;
    let contract_end = match input.contract_end.as_deref() {
        Some(value) if !value.trim().is_empty() => Some(parse_day(
            value,
            "contract_end",
            "Enter a real contract end date, or leave it blank.",
        )?),
        _ => None,
    };
    if contract_end.is_some_and(|end| end < first) {
        return Err(ApiError::validation(
            "contract_end",
            "The contract end cannot be before Start ERP billing from.",
        ));
    }
    let currency_code = input.currency_code.trim().to_ascii_uppercase();
    let entry = currencies::find(&currency_code).ok_or(ApiError::validation(
        "currency_code",
        "Choose a currency from the ISO list.",
    ))?;
    if entry.kind != crate::iso4217::Kind::Ordinary {
        return Err(ApiError::validation(
            "currency_code",
            "Choose a currency from the ISO list.",
        ));
    }
    let minor = entry.minor_units.unwrap_or(0);
    let rent_amount = rent_text(&input.rent_amount, minor, currency_code == "BHD")?;
    let (accounting_rate, vat_rate, rate_date, rate_source, rate_note) = if currency_code == "BHD" {
        if input
            .accounting_rate
            .as_deref()
            .is_some_and(|value| !value.trim().is_empty())
            || input
                .rate_date
                .as_deref()
                .is_some_and(|value| !value.trim().is_empty())
        {
            return Err(ApiError::validation(
                "currency_code",
                "BHD is the accounting currency and does not take an exchange rate.",
            ));
        }
        (None, None, None, String::new(), String::new())
    } else {
        let rate = required_text(input.accounting_rate.as_deref(), 40, "accounting_rate")?;
        let source = required_text(input.rate_source.as_deref(), 80, "rate_source")?;
        let rate_day = parse_day(
            input.rate_date.as_deref().unwrap_or(""),
            "rate_date",
            "Enter the date of the exchange rate.",
        )?;
        let note = input.rate_note.unwrap_or_default().trim().to_owned();
        if note.chars().count() > 200 {
            return Err(ApiError::validation(
                "rate_note",
                "The rate note can be up to 200 characters.",
            ));
        }
        let vat = match input
            .vat_rate
            .as_deref()
            .map(str::trim)
            .filter(|value| !value.is_empty())
        {
            Some(value) if value.chars().count() <= 40 => Some(value.to_owned()),
            Some(_) => {
                return Err(ApiError::validation(
                    "vat_rate",
                    "Enter the VAT exchange rate in 40 characters or fewer.",
                ));
            }
            None => None,
        };
        (Some(rate), vat, Some(rate_day.iso()), source, note)
    };
    let currency = CurrencyInput {
        code: currency_code.clone(),
        accounting_rate: accounting_rate.clone(),
        vat_rate: vat_rate.clone(),
        rate_date: rate_date.clone(),
        rate_source: Some(rate_source.clone()).filter(|value| !value.is_empty()),
        rate_note: Some(rate_note.clone()).filter(|value| !value.is_empty()),
        supply_date: None,
        tax_point_date: None,
        settlement_rate: None,
        settlement_rate_date: None,
        settlement_rate_source: None,
        settlement_rate_note: None,
    };
    crate::fx::lock_input(&currency, &first.iso())?;
    let tax_ok = sqlx::query_scalar::<_, bool>(
        "SELECT EXISTS (
            SELECT 1 FROM tax_codes WHERE id = $1 AND company_id = $2 AND active
         )",
    )
    .bind(input.tax_code_id)
    .bind(company_id)
    .fetch_one(pool)
    .await?;
    if !tax_ok {
        return Err(ApiError::validation(
            "tax_code",
            "Choose an active tax code of this company.",
        ));
    }
    let income_ok = sqlx::query_scalar::<_, bool>(
        "SELECT EXISTS (
            SELECT 1 FROM accounting_accounts
            WHERE id = $1 AND company_id = $2 AND active AND account_type = 'income'
         )",
    )
    .bind(input.revenue_account_id)
    .bind(company_id)
    .fetch_one(pool)
    .await?;
    if !income_ok {
        return Err(ApiError::validation(
            "revenue_account",
            "Choose an active income account for the rent invoice.",
        ));
    }
    if let Some(property_id) = input.property_activity_id {
        let property_ok = sqlx::query_scalar::<_, bool>(
            "SELECT EXISTS (
                SELECT 1 FROM business_activities
                WHERE id = $1 AND company_id = $2 AND rental_category_id IS NOT NULL
                  AND archived_at IS NULL
             )",
        )
        .bind(property_id)
        .bind(company_id)
        .fetch_one(pool)
        .await?;
        if !property_ok {
            return Err(ApiError::validation(
                "rental_property",
                "Choose a rental group under Office Rental or Warehouse Rental.",
            ));
        }
    }
    Ok(PreparedAgreement {
        unit_label,
        rent_amount,
        currency_code,
        tax_code_id: input.tax_code_id,
        revenue_account_id: input.revenue_account_id,
        frequency,
        anchor_day: i16::from(first.day),
        agreement_start: agreement_start.iso(),
        first_billing_date: first.iso(),
        due_days: days,
        contract_end: contract_end.map(|date| date.iso()),
        accounting_rate,
        vat_rate,
        rate_date,
        rate_source,
        rate_note,
        property_activity_id: input.property_activity_id,
    })
}

fn required_text(value: Option<&str>, max: usize, field: &'static str) -> Result<String, ApiError> {
    let text = value.unwrap_or("").trim().to_owned();
    if text.is_empty() || text.chars().count() > max {
        Err(ApiError::validation(
            match field {
                "accounting_rate" => "accounting_rate",
                "rate_source" => "rate_source",
                _ => "currency_code",
            },
            match field {
                "accounting_rate" => "Enter the exchange rate into BHD.",
                "rate_source" => "Enter where the exchange rate was taken from.",
                _ => "Enter the currency rate.",
            },
        ))
    } else {
        Ok(text)
    }
}

fn rent_text(value: &str, minor: u8, bhd: bool) -> Result<String, ApiError> {
    let amount = Decimal::from_str(value.trim()).map_err(|_| {
        ApiError::validation(
            "rent_amount",
            "Enter the rent amount with up to 3 decimals, such as 500.000.",
        )
    })?;
    if amount <= Decimal::ZERO
        || amount.scale() > 3
        || amount.scale() > u32::from(minor)
        || amount >= Decimal::from(100_000_000_000_000_i64)
    {
        return Err(ApiError::validation(
            "rent_amount",
            "Enter the rent amount with up to 3 decimals, such as 500.000.",
        ));
    }
    if bhd {
        Ok(money::format_bhd(amount))
    } else {
        let mut scaled = amount;
        scaled.rescale(u32::from(minor));
        Ok(scaled.to_string())
    }
}

pub async fn save_agreement(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    job_id: Uuid,
    agreement: &PreparedAgreement,
) -> Result<(), ApiError> {
    sqlx::query(
        "INSERT INTO recurring_agreements (
            company_id, job_id, unit_label, rent_amount, currency_code, tax_code_id,
            revenue_account_id, frequency, anchor_day, agreement_start, first_billing_date,
            due_days, contract_end, accounting_rate, vat_rate, rate_date, rate_source, rate_note,
            property_activity_id
         ) VALUES (
            $1, $2, $3, $4::numeric, $5, $6, $7, $8, $9, $10::date, $11::date, $12, $13::date,
            $14, $15, $16::date, $17, $18, $19
         )",
    )
    .bind(company_id)
    .bind(job_id)
    .bind(&agreement.unit_label)
    .bind(&agreement.rent_amount)
    .bind(&agreement.currency_code)
    .bind(agreement.tax_code_id)
    .bind(agreement.revenue_account_id)
    .bind(&agreement.frequency)
    .bind(agreement.anchor_day)
    .bind(&agreement.agreement_start)
    .bind(&agreement.first_billing_date)
    .bind(agreement.due_days)
    .bind(agreement.contract_end.as_deref())
    .bind(agreement.accounting_rate.as_deref())
    .bind(agreement.vat_rate.as_deref())
    .bind(agreement.rate_date.as_deref())
    .bind(&agreement.rate_source)
    .bind(&agreement.rate_note)
    .bind(agreement.property_activity_id)
    .execute(&mut **tx)
    .await?;
    Ok(())
}

pub async fn sync_contract_end(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    job_id: Uuid,
    contract_end: Option<&str>,
) -> Result<(), ApiError> {
    sqlx::query(
        "UPDATE recurring_agreements
         SET contract_end = $3::date, updated_at = now()
         WHERE company_id = $1 AND job_id = $2",
    )
    .bind(company_id)
    .bind(job_id)
    .bind(contract_end)
    .execute(&mut **tx)
    .await?;
    Ok(())
}

pub async fn company_today(pool: &PgPool) -> Result<CivilDate, ApiError> {
    let text: String = sqlx::query_scalar(
        "SELECT (now() AT TIME ZONE business_timezone)::date::text FROM reference_settings",
    )
    .fetch_one(pool)
    .await?;
    CivilDate::parse(&text).ok_or(ApiError::Unavailable)
}

pub async fn end_agreement(
    pool: &PgPool,
    company_id: Uuid,
    job_id: Uuid,
) -> Result<Value, ApiError> {
    let today = company_today(pool).await?;
    let updated = sqlx::query(
        "UPDATE recurring_agreements
         SET status = 'ended', ended_on = $3::date, updated_at = now()
         WHERE company_id = $1 AND job_id = $2 AND status = 'active'",
    )
    .bind(company_id)
    .bind(job_id)
    .bind(today.iso())
    .execute(pool)
    .await?;
    if updated.rows_affected() == 0 {
        let exists = sqlx::query_scalar::<_, bool>(
            "SELECT EXISTS (
                SELECT 1 FROM recurring_agreements WHERE company_id = $1 AND job_id = $2
             )",
        )
        .bind(company_id)
        .bind(job_id)
        .fetch_one(pool)
        .await?;
        if !exists {
            return Err(ApiError::validation(
                "recurring_project",
                "This project is not a recurring agreement.",
            ));
        }
    }
    if let Some(agreement) = load_agreement(pool, company_id, job_id).await? {
        sync_agreement(pool, &agreement, today).await?;
    }
    billing_history(pool, company_id, job_id).await
}

pub async fn billing_history(
    pool: &PgPool,
    company_id: Uuid,
    job_id: Uuid,
) -> Result<Value, ApiError> {
    let Some(agreement) = load_agreement(pool, company_id, job_id).await? else {
        return Ok(Value::Null);
    };
    history_body(pool, &agreement).await
}

async fn history_body(pool: &PgPool, agreement: &Agreement) -> Result<Value, ApiError> {
    let rows = invoice_rows(pool, agreement).await?;
    let minor = currencies::find(&agreement.currency_code)
        .and_then(|entry| entry.minor_units)
        .unwrap_or(3);
    let billed_dates: BTreeSet<CivilDate> = rows
        .iter()
        .filter_map(|row| CivilDate::parse(&row.period))
        .collect();
    let first = CivilDate::parse(&agreement.first_billing_date).ok_or(ApiError::Unavailable)?;
    let contract_end = agreement.contract_end.as_deref().and_then(CivilDate::parse);
    let ended_on = if agreement.status == "ended" {
        agreement.ended_on.as_deref().and_then(CivilDate::parse)
    } else {
        None
    };
    let stopped = agreement.stage == "cancelled";
    let next = if stopped {
        None
    } else {
        next_unbilled(
            first,
            agreement.anchor_day as u8,
            months_per_step(&agreement.frequency),
            &billed_dates,
            contract_end,
            ended_on,
        )
    };
    let history: Vec<Value> = rows
        .iter()
        .map(|row| {
            json!({
                "period": row.period,
                "period_label": row.label,
                "invoice_id": row.invoice_id,
                "invoice_number": row.number,
                "state": row.state,
                "billed": money_text(&row.total, minor),
                "collected": money_text(&row.collected, minor),
                "outstanding": money_text(&row.outstanding, minor),
                "currency_code": agreement.currency_code,
            })
        })
        .collect();
    Ok(json!({
        "status": agreement.status,
        "unit_label": agreement.unit_label,
        "rent_amount": money_text(&agreement.rent_amount, minor),
        "currency_code": agreement.currency_code,
        "frequency": agreement.frequency,
        "agreement_start": agreement.agreement_start,
        "first_billing_date": agreement.first_billing_date,
        "contract_end": agreement.contract_end,
        "ended_on": agreement.ended_on,
        "due_days": agreement.due_days,
        "anchor_day": agreement.anchor_day,
        "next_billing_date": next.map(|date| date.iso()),
        "next_payment_due_date": next.map(|date| date.add_days(agreement.due_days).iso()),
        "property_activity_id": agreement.property_activity_id,
        "history": history,
    }))
}

struct InvoiceRow {
    period: String,
    label: String,
    invoice_id: Uuid,
    number: Option<String>,
    state: String,
    total: String,
    collected: String,
    outstanding: String,
    due: String,
}

async fn invoice_rows(pool: &PgPool, agreement: &Agreement) -> Result<Vec<InvoiceRow>, ApiError> {
    let rows = sqlx::query_as::<_, (String, Uuid, Option<String>, String, String, String, String, String)>(
        "SELECT p.period_date::text, i.id, i.document_number, i.state, i.total::text, i.due_date::text,
                COALESCE((
                    SELECT SUM(amount) FROM receipt_allocations
                    WHERE invoice_id = i.id AND release_date IS NULL
                ), 0)::text,
                COALESCE((
                    SELECT SUM(amount) FROM customer_credit_allocations
                    WHERE invoice_id = i.id AND release_date IS NULL
                ), 0)::text
         FROM recurring_billing_periods p
         JOIN sales_invoices i ON i.id = p.invoice_id
         WHERE p.company_id = $1 AND p.job_id = $2
         ORDER BY p.period_date",
    )
    .bind(agreement.company_id)
    .bind(agreement.job_id)
    .fetch_all(pool)
    .await?;
    let mut invoices = Vec::with_capacity(rows.len());
    for (period, invoice_id, number, state, total, due, receipts, credits) in rows {
        let label = CivilDate::parse(&period)
            .map(|date| period_label(date, &agreement.frequency))
            .unwrap_or(period.clone());
        let issued = state == "issued";
        let collected = if issued {
            receipts.clone()
        } else {
            "0".to_owned()
        };
        let outstanding = if issued {
            open_amount(&total, &receipts, &credits)
        } else {
            "0".to_owned()
        };
        invoices.push(InvoiceRow {
            period,
            label,
            invoice_id,
            number,
            state,
            total,
            collected,
            outstanding,
            due,
        });
    }
    Ok(invoices)
}

fn open_amount(total: &str, receipts: &str, credits: &str) -> String {
    let total = Decimal::from_str(total).unwrap_or(Decimal::ZERO);
    let receipts = Decimal::from_str(receipts).unwrap_or(Decimal::ZERO);
    let credits = Decimal::from_str(credits).unwrap_or(Decimal::ZERO);
    (total - receipts - credits).max(Decimal::ZERO).to_string()
}

fn money_text(value: &str, minor: u8) -> String {
    let Ok(amount) = Decimal::from_str(value.trim()) else {
        return if minor >= 3 {
            "0.000".to_owned()
        } else {
            "0".to_owned()
        };
    };
    let amount = amount.max(Decimal::ZERO);
    if minor >= 3 {
        money::format_bhd(amount)
    } else {
        let mut scaled = amount;
        scaled.rescale(u32::from(minor));
        scaled.to_string()
    }
}

/// First and last day of the months this billing date covers.
fn covered_period(billing: CivilDate, frequency: &str) -> (String, String) {
    let start = CivilDate {
        year: billing.year,
        month: billing.month,
        day: 1,
    };
    let last = start.add_months(months_per_step(frequency) - 1);
    let end = last.add_months(1).add_days(-1);
    (start.iso(), end.iso())
}

fn period_label(date: CivilDate, frequency: &str) -> String {
    match frequency {
        "yearly" => date.year.to_string(),
        "quarterly" => format!("Q{} {}", (date.month - 1) / 3 + 1, date.year),
        _ => format!("{} {}", month_name(date.month), date.year),
    }
}

fn month_name(month: u8) -> &'static str {
    match month {
        1 => "January",
        2 => "February",
        3 => "March",
        4 => "April",
        5 => "May",
        6 => "June",
        7 => "July",
        8 => "August",
        9 => "September",
        10 => "October",
        11 => "November",
        _ => "December",
    }
}

pub async fn process_due(pool: &PgPool) -> Result<i64, ApiError> {
    process_on(pool, company_today(pool).await?).await
}

pub async fn process_on(pool: &PgPool, today: CivilDate) -> Result<i64, ApiError> {
    let agreements = load_agreements(pool).await?;
    let mut created = 0_i64;
    for agreement in agreements {
        created += bill_agreement(pool, &agreement, today).await?;
        sync_agreement(pool, &agreement, today).await?;
    }
    Ok(created)
}

pub async fn sync_company(pool: &PgPool, company_id: Uuid) -> Result<(), ApiError> {
    let today = company_today(pool).await?;
    for agreement in load_agreements(pool).await? {
        if agreement.company_id == company_id {
            sync_agreement(pool, &agreement, today).await?;
        }
    }
    Ok(())
}

async fn bill_agreement(
    pool: &PgPool,
    agreement: &Agreement,
    today: CivilDate,
) -> Result<i64, ApiError> {
    if agreement.stage == "cancelled" || agreement.organization_id.is_none() {
        return Ok(0);
    }
    let Some(actor) = agreement.responsible_user_id else {
        tracing::warn!(job_id = %agreement.job_id, "recurring project has no responsible staff member");
        return Ok(0);
    };
    let first = CivilDate::parse(&agreement.first_billing_date).ok_or(ApiError::Unavailable)?;
    let contract_end = agreement.contract_end.as_deref().and_then(CivilDate::parse);
    let ended_on = (agreement.status == "ended")
        .then(|| agreement.ended_on.as_deref().and_then(CivilDate::parse))
        .flatten();
    let dates = periods_through(
        first,
        agreement.anchor_day as u8,
        months_per_step(&agreement.frequency),
        today,
        contract_end,
        ended_on,
    );
    let mut created = 0_i64;
    for date in dates {
        if create_period(pool, agreement, actor, date).await? {
            created += 1;
        }
    }
    Ok(created)
}

async fn create_period(
    pool: &PgPool,
    agreement: &Agreement,
    actor: Uuid,
    billing: CivilDate,
) -> Result<bool, ApiError> {
    let mut tx = pool.begin().await?;
    sqlx::query(
        "SELECT job_id FROM recurring_agreements
         WHERE company_id = $1 AND job_id = $2 FOR UPDATE",
    )
    .bind(agreement.company_id)
    .bind(agreement.job_id)
    .execute(&mut *tx)
    .await?;
    let exists = sqlx::query_scalar::<_, bool>(
        "SELECT EXISTS (
            SELECT 1 FROM recurring_billing_periods
            WHERE company_id = $1 AND job_id = $2 AND period_date = $3::date
         )",
    )
    .bind(agreement.company_id)
    .bind(agreement.job_id)
    .bind(billing.iso())
    .fetch_one(&mut *tx)
    .await?;
    if exists {
        tx.rollback().await?;
        return Ok(false);
    }
    let due = billing.add_days(agreement.due_days);
    let label = period_label(billing, &agreement.frequency);
    let description = clip(&format!("{} · {label}", agreement.unit_label), 200);
    let currency = CurrencyInput {
        code: agreement.currency_code.clone(),
        accounting_rate: agreement.accounting_rate.clone(),
        vat_rate: agreement.vat_rate.clone(),
        rate_date: agreement.rate_date.clone(),
        rate_source: Some(agreement.rate_source.clone()).filter(|value| !value.is_empty()),
        rate_note: Some(agreement.rate_note.clone()).filter(|value| !value.is_empty()),
        supply_date: None,
        tax_point_date: None,
        settlement_rate: None,
        settlement_rate_date: None,
        settlement_rate_source: None,
        settlement_rate_note: None,
    };
    let input = DocumentInput {
        vertical_id: agreement.vertical_id,
        group_numbering: agreement.vertical_id.is_none(),
        vertical_code: None,
        organization_id: agreement.organization_id.ok_or(ApiError::Unavailable)?,
        contact_id: None,
        document_date: billing.iso(),
        secondary_date: Some(due.iso()),
        reference: billing.iso(),
        description: description.clone(),
        operation_reference: clip(&agreement.code, 80),
        lines: vec![LineInput {
            description: description.clone(),
            quantity: "1".to_owned(),
            unit: if agreement.frequency == "monthly" {
                "month".to_owned()
            } else {
                String::new()
            },
            unit_price: agreement.rent_amount.clone(),
            discount_kind: "amount".to_owned(),
            discount_value: "0.000".to_owned(),
            tax_code_id: agreement.tax_code_id,
            revenue_account_id: Some(agreement.revenue_account_id),
        }],
        idempotency_key: None,
        bank_account_id: None,
        currency,
        link_job: false,
        job_id: None,
    };
    let invoice_id = sales::insert_draft(&mut tx, agreement.company_id, actor, &input).await?;
    link_draft(&mut tx, agreement, actor, invoice_id).await?;
    if let Some(property_id) = agreement.property_activity_id {
        let (period_start, period_end) = covered_period(billing, &agreement.frequency);
        sqlx::query(
            "UPDATE sales_invoices
             SET activity_id = $3, rental_period = $4::date, rental_period_end = $5::date
             WHERE id = $1 AND company_id = $2 AND state = 'draft'",
        )
        .bind(invoice_id)
        .bind(agreement.company_id)
        .bind(property_id)
        .bind(period_start)
        .bind(period_end)
        .execute(&mut *tx)
        .await?;
    }
    let inserted = sqlx::query(
        "INSERT INTO recurring_billing_periods (
            company_id, job_id, period_date, due_date, invoice_id
         ) VALUES ($1, $2, $3::date, $4::date, $5)
         ON CONFLICT (company_id, job_id, period_date) DO NOTHING",
    )
    .bind(agreement.company_id)
    .bind(agreement.job_id)
    .bind(billing.iso())
    .bind(due.iso())
    .bind(invoice_id)
    .execute(&mut *tx)
    .await?;
    if inserted.rows_affected() == 0 {
        tx.rollback().await?;
        return Ok(false);
    }
    api_error::audit(
        &mut tx,
        "sales_invoice_saved",
        actor,
        agreement.company_id,
        ("sales_invoice", invoice_id),
        &format!("draft rent invoice {label}; income was not posted"),
    )
    .await?;
    tx.commit().await?;
    Ok(true)
}

async fn link_draft(
    tx: &mut Transaction<'_, Postgres>,
    agreement: &Agreement,
    actor: Uuid,
    invoice_id: Uuid,
) -> Result<(), ApiError> {
    let job = crate::jobs::lock_job(tx, agreement.company_id, agreement.job_id).await?;
    crate::jobs::require_open_job(&job)?;
    let owner =
        crate::jobs::document_owner(tx, agreement.company_id, "sales_invoice", invoice_id).await?;
    crate::jobs::check_project_owner(tx, agreement.company_id, &job, &owner, true).await?;
    let updated = sqlx::query(
        "UPDATE sales_invoices
         SET job_id = $3, responsible_user_id = $4
         WHERE id = $1 AND company_id = $2 AND state = 'draft'",
    )
    .bind(invoice_id)
    .bind(agreement.company_id)
    .bind(agreement.job_id)
    .bind(agreement.responsible_user_id)
    .execute(&mut **tx)
    .await?;
    if updated.rows_affected() == 0 {
        return Err(ApiError::conflict(
            "invoice_not_draft",
            "The rent invoice could not be linked while it was a draft.",
        ));
    }
    api_error::audit(
        &mut *tx,
        "job_link_changed",
        actor,
        agreement.company_id,
        ("job", agreement.job_id),
        "sales invoice draft linked",
    )
    .await?;
    Ok(())
}

async fn sync_agreement(
    pool: &PgPool,
    agreement: &Agreement,
    today: CivilDate,
) -> Result<(), ApiError> {
    let rows = invoice_rows(pool, agreement).await?;
    let minor = currencies::find(&agreement.currency_code)
        .and_then(|entry| entry.minor_units)
        .unwrap_or(3);
    for row in &rows {
        let period = CivilDate::parse(&row.period).unwrap_or(today);
        let label = period_label(period, &agreement.frequency);
        let review_done = row.state != "draft";
        upsert_obligation(
            pool,
            agreement,
            &format!("rent-review:{}", row.invoice_id),
            "review",
            &clip(
                &format!("Review rent draft · {} · {label}", agreement.unit_label),
                160,
            ),
            period,
            None,
            "0",
            if review_done { "completed" } else { "active" },
            "A draft rent invoice is ready to review and issue. Income was not posted. Nothing was sent to the customer.",
            &[0],
            Some(row.invoice_id),
            "none",
        )
        .await?;
        let due = CivilDate::parse(&row.due).unwrap_or(period);
        let collect_key = format!("rent-collect:{}", row.invoice_id);
        if row.state == "issued" {
            let outstanding = money_text(&row.outstanding, minor);
            let settled =
                Decimal::from_str(&row.outstanding).unwrap_or(Decimal::ZERO) == Decimal::ZERO;
            upsert_obligation(
                pool,
                agreement,
                &collect_key,
                "payment",
                &clip(
                    &format!(
                        "Collect rent · {} · {label} · {} {outstanding}",
                        agreement.unit_label, agreement.currency_code
                    ),
                    160,
                ),
                due,
                Some(due),
                &outstanding,
                if settled { "completed" } else { "active" },
                "Rent is still outstanding. This reminder does not post income and does not send anything to the customer.",
                &COLLECTION_OFFSETS,
                Some(row.invoice_id),
                "known",
            )
            .await?;
        } else {
            sqlx::query(
                "UPDATE company_obligations
                 SET status = 'completed', version = version + 1, updated_at = now()
                 WHERE company_id = $1 AND source_key = $2 AND status <> 'completed'",
            )
            .bind(agreement.company_id)
            .bind(&collect_key)
            .execute(pool)
            .await?;
        }
    }
    sync_renewal(pool, agreement).await
}

async fn sync_renewal(pool: &PgPool, agreement: &Agreement) -> Result<(), ApiError> {
    let key = format!("rent-renewal:{}", agreement.job_id);
    let Some(end) = agreement.contract_end.as_deref().and_then(CivilDate::parse) else {
        sqlx::query(
            "UPDATE company_obligations
             SET status = 'completed', version = version + 1, updated_at = now()
             WHERE company_id = $1 AND source_key = $2 AND status <> 'completed'",
        )
        .bind(agreement.company_id)
        .bind(&key)
        .execute(pool)
        .await?;
        return Ok(());
    };
    let due = end.add_days(-30);
    upsert_obligation(
        pool,
        agreement,
        &key,
        "renewal",
        &clip(
            &format!(
                "Renew rental · {} · ends {}",
                agreement.unit_label,
                end.iso()
            ),
            160,
        ),
        due,
        None,
        "0",
        "active",
        "The rental agreement is 30 days from its end. Ending it stops later invoices. Unpaid issued invoices stay open. Nothing was sent to the customer.",
        &[0],
        None,
        "none",
    )
    .await
}

#[allow(clippy::too_many_arguments)]
async fn upsert_obligation(
    pool: &PgPool,
    agreement: &Agreement,
    source_key: &str,
    role: &str,
    title: &str,
    next_due: CivilDate,
    payment_due: Option<CivilDate>,
    outstanding: &str,
    status: &str,
    note: &str,
    offsets: &[i32],
    invoice_id: Option<Uuid>,
    due_state: &str,
) -> Result<(), ApiError> {
    let keep_done = role == "renewal";
    sqlx::query(
        "INSERT INTO company_obligations (
            company_id, kind, title, organization_id, responsible_user_id, recurrence, next_due,
            reminder_offsets, status, source_note, billing_period, reminder_role, payment_due,
            payment_due_state, linked_invoice_id, job_id, outstanding_amount, source_key
         ) VALUES (
            $1, 'rent', $2, $3, $4, 'none', $5::date, $6, $7, $8, $5::date, $9, $10::date,
            $11, $12, $13, $14::numeric, $15
         )
         ON CONFLICT (company_id, source_key) WHERE source_key IS NOT NULL
         DO UPDATE SET
            title = EXCLUDED.title,
            next_due = EXCLUDED.next_due,
            reminder_offsets = EXCLUDED.reminder_offsets,
            responsible_user_id = EXCLUDED.responsible_user_id,
            payment_due = EXCLUDED.payment_due,
            payment_due_state = EXCLUDED.payment_due_state,
            linked_invoice_id = EXCLUDED.linked_invoice_id,
            outstanding_amount = EXCLUDED.outstanding_amount,
            source_note = EXCLUDED.source_note,
            status = CASE
                WHEN $16 AND company_obligations.status = 'completed' THEN 'completed'
                ELSE EXCLUDED.status
            END,
            version = company_obligations.version + 1,
            updated_at = now()",
    )
    .bind(agreement.company_id)
    .bind(title)
    .bind(agreement.organization_id)
    .bind(agreement.responsible_user_id)
    .bind(next_due.iso())
    .bind(offsets)
    .bind(status)
    .bind(note)
    .bind(role)
    .bind(payment_due.map(|date| date.iso()))
    .bind(due_state)
    .bind(invoice_id)
    .bind(agreement.job_id)
    .bind(outstanding)
    .bind(source_key)
    .bind(keep_done)
    .execute(pool)
    .await?;
    Ok(())
}

fn clip(value: &str, max: usize) -> String {
    value.trim().chars().take(max).collect()
}

async fn load_agreement(
    pool: &PgPool,
    company_id: Uuid,
    job_id: Uuid,
) -> Result<Option<Agreement>, ApiError> {
    Ok(load_agreements(pool)
        .await?
        .into_iter()
        .find(|agreement| agreement.company_id == company_id && agreement.job_id == job_id))
}

async fn load_agreements(pool: &PgPool) -> Result<Vec<Agreement>, ApiError> {
    let rows = sqlx::query_as::<_, AgreementRow>(
        "SELECT a.company_id, a.job_id, j.code, j.vertical_id, j.organization_id, j.responsible_user_id,
                j.stage, a.unit_label, a.rent_amount::text, a.currency_code, a.tax_code_id,
                a.revenue_account_id, a.frequency, a.anchor_day::int, a.agreement_start::text,
                a.first_billing_date::text,
                a.due_days, a.contract_end::text, a.status, a.ended_on::text, a.accounting_rate,
                a.vat_rate, a.rate_date::text, a.rate_source, a.rate_note, a.property_activity_id
         FROM recurring_agreements a
         JOIN jobs j ON j.company_id = a.company_id AND j.id = a.job_id
         ORDER BY a.company_id, j.code",
    )
    .fetch_all(pool)
    .await?;
    Ok(rows.into_iter().map(Agreement::from).collect())
}

#[derive(sqlx::FromRow)]
struct AgreementRow {
    company_id: Uuid,
    job_id: Uuid,
    code: String,
    vertical_id: Option<Uuid>,
    organization_id: Option<Uuid>,
    responsible_user_id: Option<Uuid>,
    stage: String,
    unit_label: String,
    rent_amount: String,
    currency_code: String,
    tax_code_id: Uuid,
    revenue_account_id: Uuid,
    frequency: String,
    anchor_day: i32,
    agreement_start: String,
    first_billing_date: String,
    due_days: i32,
    contract_end: Option<String>,
    status: String,
    ended_on: Option<String>,
    accounting_rate: Option<String>,
    vat_rate: Option<String>,
    rate_date: Option<String>,
    rate_source: String,
    rate_note: String,
    property_activity_id: Option<Uuid>,
}

impl From<AgreementRow> for Agreement {
    fn from(row: AgreementRow) -> Self {
        Self {
            company_id: row.company_id,
            job_id: row.job_id,
            code: row.code,
            vertical_id: row.vertical_id,
            organization_id: row.organization_id,
            responsible_user_id: row.responsible_user_id,
            stage: row.stage,
            unit_label: row.unit_label,
            rent_amount: row.rent_amount,
            currency_code: row.currency_code,
            tax_code_id: row.tax_code_id,
            revenue_account_id: row.revenue_account_id,
            frequency: row.frequency,
            anchor_day: row.anchor_day as i16,
            agreement_start: row.agreement_start,
            first_billing_date: row.first_billing_date,
            due_days: row.due_days,
            contract_end: row.contract_end,
            status: row.status,
            ended_on: row.ended_on,
            accounting_rate: row.accounting_rate,
            vat_rate: row.vat_rate,
            rate_date: row.rate_date,
            rate_source: row.rate_source,
            rate_note: row.rate_note,
            property_activity_id: row.property_activity_id,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_31st_monthly_schedule_returns_after_february() {
        let first = CivilDate::parse("2026-01-31").unwrap();
        assert_eq!(billing_date(first, 31, 0, 1).iso(), "2026-01-31");
        assert_eq!(billing_date(first, 31, 1, 1).iso(), "2026-02-28");
        assert_eq!(billing_date(first, 31, 2, 1).iso(), "2026-03-31");
        let leap = CivilDate::parse("2024-01-31").unwrap();
        assert_eq!(billing_date(leap, 31, 1, 1).iso(), "2024-02-29");
        assert_eq!(billing_date(leap, 31, 2, 1).iso(), "2024-03-31");
    }

    #[test]
    fn preview_shows_the_upcoming_date_and_its_due_date() {
        let input = PreviewInput {
            frequency: "monthly".to_owned(),
            first_billing_date: "2026-01-31".to_owned(),
            agreement_start: None,
            due_days: 0,
            contract_end: None,
        };
        let today = CivilDate::parse("2026-11-28").unwrap();
        let body = preview(&input, today).unwrap();
        assert_eq!(body["next_invoice_date"], "2026-11-30");
        assert_eq!(body["payment_due_date"], "2026-11-30");
        assert_eq!(body["first_invoice_date"], "2026-01-31");
        let future = PreviewInput {
            frequency: "monthly".to_owned(),
            first_billing_date: "2026-12-31".to_owned(),
            agreement_start: None,
            due_days: 7,
            contract_end: None,
        };
        let shown = preview(&future, today).unwrap();
        assert_eq!(shown["next_invoice_date"], "2026-12-31");
        assert_eq!(shown["payment_due_date"], "2027-01-07");
        assert_eq!(shown["past_draft_count"], 0);
        assert_eq!(shown["no_draft_until"], "2026-12-31");
    }

    #[test]
    fn billing_start_skips_months_already_invoiced_outside_erp() {
        let input = PreviewInput {
            frequency: "monthly".to_owned(),
            agreement_start: Some("2026-01-15".to_owned()),
            first_billing_date: "2026-11-15".to_owned(),
            due_days: 0,
            contract_end: None,
        };
        let today = CivilDate::parse("2026-11-28").unwrap();
        let body = preview(&input, today).unwrap();
        assert_eq!(body["past_draft_count"], 1);
        assert_eq!(body["past_periods"][0]["date"], "2026-11-15");
        assert_eq!(body["past_periods"][0]["label"], "November 2026");
        assert_eq!(body["anchor_day"], 15);
        let due = CivilDate::parse("2026-11-15").unwrap();
        assert!(collection_notice(due.add_days(-3), due));
        assert!(collection_notice(due, due));
        assert!(collection_notice(due.add_days(3), due));
        assert!(!collection_notice(due.add_days(-4), due));
        assert_eq!(COLLECTION_OFFSETS, [-3, 0, 3]);
    }

    #[test]
    fn anchor_day_comes_from_the_billing_start() {
        let billing = CivilDate::parse("2026-11-30").unwrap();
        assert_eq!(billing_date(billing, billing.day, 1, 1).iso(), "2026-12-30");
        assert_eq!(billing_date(billing, billing.day, 3, 1).iso(), "2027-02-28");
        assert_eq!(billing_date(billing, billing.day, 4, 1).iso(), "2027-03-30");
    }

    #[test]
    fn catch_up_includes_missed_periods_once_each() {
        let first = CivilDate::parse("2026-01-31").unwrap();
        let dates = periods_through(
            first,
            31,
            1,
            CivilDate::parse("2026-03-31").unwrap(),
            None,
            None,
        );
        assert_eq!(
            dates.iter().map(|date| date.iso()).collect::<Vec<_>>(),
            vec!["2026-01-31", "2026-02-28", "2026-03-31"]
        );
        let ended = periods_through(
            first,
            31,
            1,
            CivilDate::parse("2026-05-31").unwrap(),
            Some(CivilDate::parse("2026-02-28").unwrap()),
            None,
        );
        assert_eq!(
            ended.iter().map(|date| date.iso()).collect::<Vec<_>>(),
            vec!["2026-01-31", "2026-02-28"]
        );
    }
}
