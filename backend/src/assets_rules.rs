//! Calendar and document rules for the asset register.
//!
//! Asia/Bahrain is a fixed UTC+3 zone. Document expiry, the next inspection,
//! a retest deadline, and reminder lead times stay separate. A plate number
//! is not a vehicle's identity. Nothing here decides that a file is authentic.

use rust_decimal::Decimal;
use uuid::Uuid;

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct CivilDate {
    pub year: i32,
    pub month: u8,
    pub day: u8,
}

impl CivilDate {
    pub fn parse(text: &str) -> Option<Self> {
        let mut parts = text.trim().split('-');
        let year: i32 = parts.next()?.parse().ok()?;
        let month: u8 = parts.next()?.parse().ok()?;
        let day: u8 = parts.next()?.parse().ok()?;
        if parts.next().is_some() || !(1..=12).contains(&month) {
            return None;
        }
        if day == 0 || day > days_in_month(year, month) {
            return None;
        }
        Some(Self { year, month, day })
    }

    pub fn iso(self) -> String {
        format!("{:04}-{:02}-{:02}", self.year, self.month, self.day)
    }

    pub fn add_days(self, days: i32) -> Self {
        Self::from_epoch_days(self.to_epoch_days() + i64::from(days))
    }

    /// Days from this date until `other`. Negative when `other` is earlier.
    pub fn days_until(self, other: Self) -> i32 {
        i32::try_from(other.to_epoch_days() - self.to_epoch_days()).unwrap_or(i32::MAX)
    }

    pub fn add_months(self, months: i32) -> Self {
        let mut month = i32::from(self.month) + months;
        let mut year = self.year;
        while month > 12 {
            month -= 12;
            year += 1;
        }
        while month < 1 {
            month += 12;
            year -= 1;
        }
        let month = u8::try_from(month).unwrap_or(1);
        let day = self.day.min(days_in_month(year, month));
        Self { year, month, day }
    }

    /// A real calendar day. A day past the end of the month uses that month's last day.
    pub fn clamped(year: i32, month: u8, day: u8) -> Option<Self> {
        if !(1..=9999).contains(&year) || !(1..=12).contains(&month) {
            return None;
        }
        let last = days_in_month(year, month);
        if last == 0 {
            return None;
        }
        Some(Self {
            year,
            month,
            day: day.clamp(1, last),
        })
    }

    fn to_epoch_days(self) -> i64 {
        days_from_civil(self.year, u32::from(self.month), u32::from(self.day))
    }

    fn from_epoch_days(days: i64) -> Self {
        let (year, month, day) = civil_from_days(days);
        Self {
            year,
            month: u8::try_from(month).unwrap_or(1),
            day: u8::try_from(day).unwrap_or(1),
        }
    }
}

fn days_in_month(year: i32, month: u8) -> u8 {
    match month {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        4 | 6 | 9 | 11 => 30,
        2 if is_leap(year) => 29,
        2 => 28,
        _ => 0,
    }
}

fn is_leap(year: i32) -> bool {
    year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
}

/// Howard Hinnant's civil calendar conversion. Day 0 is 1970-01-01.
fn days_from_civil(mut year: i32, month: u32, day: u32) -> i64 {
    year -= i32::from(month <= 2);
    let era = if year >= 0 { year } else { year - 399 } / 400;
    let yoe = (year - era * 400) as u32;
    let shifted = if month > 2 { month - 3 } else { month + 9 };
    let doy = (153 * shifted + 2) / 5 + day - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    i64::from(era) * 146097 + i64::from(doe) - 719468
}

fn civil_from_days(days: i64) -> (i32, u32, u32) {
    let z = days + 719468;
    let era = if z >= 0 { z } else { z - 146096 } / 146097;
    let doe = (z - era * 146097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    let mut year = yoe as i64 + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    if month <= 2 {
        year += 1;
    }
    (year as i32, month as u32, day as u32)
}

/// Company-local date for the only zone this database allows, Asia/Bahrain.
pub fn bahrain_local_date(unix_seconds: i64) -> CivilDate {
    let shifted = unix_seconds + 3 * 3600;
    CivilDate::from_epoch_days(shifted.div_euclid(86_400))
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct DocumentState {
    pub review: &'static str,
    pub revoked: bool,
    pub no_expiry: bool,
    pub expiry_state: &'static str,
    pub expiry: Option<CivilDate>,
    pub valid_from: Option<CivilDate>,
    pub superseded: bool,
}

pub fn lifecycle(document: DocumentState, today: CivilDate) -> &'static str {
    if document.revoked {
        return "revoked";
    }
    if document.superseded {
        return "superseded";
    }
    if document.valid_from.is_some_and(|date| date > today) {
        return "upcoming";
    }
    if document.review != "confirmed" {
        return "unconfirmed";
    }
    if document.expiry_state == "not_applicable" {
        return "not_applicable";
    }
    if document.expiry_state == "unknown" || (!document.no_expiry && document.expiry.is_none()) {
        return "incomplete";
    }
    if !document.no_expiry && document.expiry.is_some_and(|date| date < today) {
        return "expired";
    }
    "current"
}

pub fn summary_badge(lifecycle: &str, review: &str, inspection: Option<&str>) -> &'static str {
    if inspection == Some("failed") && !matches!(lifecycle, "superseded" | "revoked" | "upcoming") {
        return "failed_inspection";
    }
    match lifecycle {
        "expired" => "expired",
        "incomplete" => "dates_unknown",
        "upcoming" => "upcoming",
        "superseded" => "superseded",
        "revoked" => "revoked",
        "current" if review == "confirmed" => "current",
        _ => match review {
            "rejected" => "rejected",
            "extracted" | "needs_review" => "needs_review",
            _ => "unconfirmed",
        },
    }
}

#[derive(Clone, Debug)]
pub struct RenewalDoc {
    pub id: Uuid,
    pub predecessor_id: Option<Uuid>,
    pub review: String,
    pub revoked: bool,
    pub valid_from: Option<CivilDate>,
}

/// A confirmed successor replaces its predecessor only when its valid-from
/// date is known and is not in the future.
pub fn superseded_ids(documents: &[RenewalDoc], today: CivilDate) -> Vec<Uuid> {
    let mut ids: Vec<Uuid> = documents
        .iter()
        .filter(|document| {
            document.predecessor_id != Some(document.id)
                && document.review == "confirmed"
                && !document.revoked
                && document.valid_from.is_some_and(|date| date <= today)
        })
        .filter_map(|document| document.predecessor_id)
        .collect();
    ids.sort();
    ids.dedup();
    ids
}

#[derive(Clone, Debug)]
pub struct InspectionView {
    pub result: Option<String>,
    pub review: String,
    pub revoked: bool,
    pub superseded: bool,
}

pub fn failed_inspection_active(rows: &[InspectionView]) -> bool {
    rows.iter().any(|row| {
        row.result.as_deref() == Some("failed")
            && row.review == "confirmed"
            && !row.revoked
            && !row.superseded
    })
}

#[derive(Clone, Debug)]
pub struct VehicleFacts {
    pub category_kind: String,
    pub registration_category: String,
    pub manufacture_date: Option<CivilDate>,
    pub manufacture_year: Option<i32>,
}

#[derive(Clone, Debug)]
pub struct RuleFacts {
    pub applies_to: String,
    pub category_match: String,
    pub registration_category: String,
    pub min_age_years: Option<i32>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Applicability {
    Applies,
    NotApplicable,
    Unresolved,
}

pub fn rule_applies(vehicle: &VehicleFacts, rule: &RuleFacts, today: CivilDate) -> Applicability {
    let kind_ok = match rule.applies_to.as_str() {
        "vehicle" => vehicle.category_kind == "vehicle",
        "equipment" => matches!(
            vehicle.category_kind.as_str(),
            "equipment" | "machinery" | "tool"
        ),
        "asset" => true,
        _ => false,
    };
    if !kind_ok {
        return Applicability::NotApplicable;
    }
    let category = vehicle.registration_category.trim();
    let expected = rule.registration_category.trim();
    match rule.category_match.as_str() {
        "equals" => {
            if category.is_empty() {
                return Applicability::Unresolved;
            }
            if !category.eq_ignore_ascii_case(expected) {
                return Applicability::NotApplicable;
            }
        }
        "not_equals" => {
            if category.is_empty() {
                return Applicability::Unresolved;
            }
            if category.eq_ignore_ascii_case(expected) {
                return Applicability::NotApplicable;
            }
        }
        _ => {}
    }
    let Some(years) = rule.min_age_years else {
        return Applicability::Applies;
    };
    if let Some(date) = vehicle.manufacture_date {
        return if today > date.add_months(years * 12) {
            Applicability::Applies
        } else {
            Applicability::NotApplicable
        };
    }
    let Some(year) = vehicle.manufacture_year else {
        return Applicability::Unresolved;
    };
    match today.year.cmp(&(year + years)) {
        std::cmp::Ordering::Greater => Applicability::Applies,
        std::cmp::Ordering::Less => Applicability::NotApplicable,
        std::cmp::Ordering::Equal => Applicability::Unresolved,
    }
}

/// The stated next-inspection date wins. Otherwise the configured interval is
/// counted from a known inspection date. Manufacture date is not used.
pub fn schedule_due(
    inspection_date: Option<CivilDate>,
    stated_next: Option<CivilDate>,
    interval_months: Option<i32>,
) -> Option<CivilDate> {
    if let Some(stated) = stated_next {
        return Some(stated);
    }
    match (inspection_date, interval_months) {
        (Some(date), Some(months)) if months > 0 => Some(date.add_months(months)),
        _ => None,
    }
}

pub fn offsets_due(
    today: CivilDate,
    anchor: CivilDate,
    offsets: &[i32],
    already: &[i32],
) -> Vec<i32> {
    offsets
        .iter()
        .copied()
        .filter(|offset| !already.contains(offset))
        .filter(|offset| offset_reached(today, anchor, *offset))
        .collect()
}

fn offset_reached(today: CivilDate, anchor: CivilDate, offset: i32) -> bool {
    if offset >= 0 {
        today >= anchor.add_days(-offset)
    } else {
        today > anchor
    }
}

/// The one notice to send now. A restart that finds several thresholds already
/// passed sends only the current one, so missed 60- and 30-day notices are
/// not created late. Notices that were already sent stay where they are.
pub fn notice_offset(
    today: CivilDate,
    anchor: CivilDate,
    offsets: &[i32],
    already: &[i32],
) -> Option<i32> {
    let current = offsets
        .iter()
        .copied()
        .filter(|offset| offset_reached(today, anchor, *offset))
        .min()?;
    if already.contains(&current) {
        None
    } else {
        Some(current)
    }
}

/// Colour and words for a document expiry. Bill payment dates do not use this.
/// `No expiry` is returned only for that explicit state.
pub fn expiry_presentation(
    confirmed: bool,
    expiry_state: &str,
    days: Option<i32>,
) -> (&'static str, String) {
    match expiry_state {
        "no_expiry" => return ("none", "No expiry".to_owned()),
        "not_applicable" => return ("none", "Not applicable".to_owned()),
        _ => {}
    }
    let Some(days) = days else {
        return ("review", "Expiry needs review".to_owned());
    };
    if !confirmed || expiry_state != "dated" {
        return ("review", "Expiry needs review".to_owned());
    }
    let (tone, label) = match days {
        15.. => ("neutral", format!("{days} days remaining")),
        8..=14 => ("warning", format!("{days} days remaining")),
        2..=7 => ("danger", format!("{days} days remaining")),
        1 => ("danger", "1 day remaining".to_owned()),
        0 => ("danger", "Expires today".to_owned()),
        _ => {
            let count = -days;
            if count == 1 {
                ("danger", "Expired 1 day ago".to_owned())
            } else {
                ("danger", format!("Expired {count} days ago"))
            }
        }
    };
    (tone, label)
}

/// The old document expires before the replacement starts.
pub fn renewal_gap(expiry: Option<CivilDate>, valid_from: Option<CivilDate>) -> bool {
    match (expiry, valid_from) {
        (Some(end), Some(start)) => start > end,
        _ => false,
    }
}

/// Next occurrence of a schedule the company configured.
///
/// `month_end` lands on the last day of the target month, including 29 February
/// in a leap year. `none` has no following date. This does not invent a
/// statutory due date or a fee.
pub fn next_recurrence(
    current: CivilDate,
    recurrence: &str,
    interval_months: i32,
    month_end: bool,
) -> Option<CivilDate> {
    let months = match recurrence {
        "monthly" => interval_months.max(1),
        "yearly" => 12,
        "custom" if interval_months > 0 => interval_months,
        _ => return None,
    };
    let advanced = current.add_months(months);
    if !month_end {
        return Some(advanced);
    }
    Some(CivilDate {
        year: advanced.year,
        month: advanced.month,
        day: days_in_month(advanced.year, advanced.month),
    })
}

/// The next month for a fixed company date. February clamps day 30, and March
/// returns to the 30th.
pub fn next_scheduled_due(current: CivilDate, kind: &str, title: &str) -> Option<CivilDate> {
    let day = match kind {
        "gosi" => 15,
        "lmra" => 25,
        "ewa" => 30,
        "other" if title.to_ascii_lowercase().contains("edama") => 25,
        _ => return None,
    };
    let advanced = current.add_months(1);
    Some(CivilDate {
        year: advanced.year,
        month: advanced.month,
        day: day.min(days_in_month(advanced.year, advanced.month)),
    })
}

/// A shift used only to describe lateness. It is not a pay rule.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ShiftWindow {
    pub start_minute: i32,
    pub end_minute: i32,
    pub overnight: bool,
}

fn arrived_late(shift: ShiftWindow, check_in: i32) -> bool {
    if !shift.overnight {
        return check_in > shift.start_minute;
    }
    if check_in >= shift.start_minute {
        return check_in > shift.start_minute;
    }
    check_in > shift.end_minute
}

/// Leave, day off, and an explicit present or absent entry are kept.
/// Lateness is described only when a shift exists and a check-in is after it.
/// A missing schedule does not become absence or a deduction.
pub fn derived_attendance(
    shift: Option<ShiftWindow>,
    status: &str,
    check_in: Option<i32>,
) -> &'static str {
    match status {
        "leave" => "leave",
        "day_off" => "day_off",
        "absent" => "absent",
        "present" => match (shift, check_in) {
            (Some(shift), Some(minute)) if arrived_late(shift, minute) => "late",
            _ => "present",
        },
        _ => match shift {
            None => "unscheduled",
            Some(_) if check_in.is_none() => "absent",
            Some(shift) if check_in.is_some_and(|minute| arrived_late(shift, minute)) => "late",
            Some(_) => "present",
        },
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Suggestion {
    pub field: &'static str,
    pub value: String,
    pub confidence: &'static str,
    pub uncertain: bool,
    pub evidence: String,
}

pub fn suggest_from_text(text: &str) -> Vec<Suggestion> {
    let mut found = Vec::new();
    let lower = text.to_ascii_lowercase();
    for (label, field) in [
        ("next inspection", "next_inspection_due"),
        ("retest", "retest_deadline"),
        ("inspection date", "inspection_date"),
        ("test date", "inspection_date"),
        ("valid from", "valid_from"),
        ("effective", "valid_from"),
        ("expiry", "expiry_date"),
        ("expires", "expiry_date"),
        ("issue date", "issue_date"),
        ("issued", "issue_date"),
    ] {
        if let Some(index) = lower.find(label) {
            let window = &text[index..(index + 80).min(text.len())];
            if let Some(token) = first_date_token(window) {
                found.push(date_suggestion(field, token));
            }
        }
    }
    if found.iter().all(|item| item.field != "expiry_date")
        && let Some(token) = first_date_token(text)
    {
        found.push(Suggestion {
            field: "unmarked_date",
            value: token.to_owned(),
            confidence: "low",
            uncertain: true,
            evidence: token.to_owned(),
        });
    }
    if let Some(vin) = find_vin(text) {
        let standard = vin.len() == 17
            && vin
                .chars()
                .all(|character| matches!(character, 'A'..='H' | 'J'..='N' | 'P' | 'R'..='Z' | '0'..='9'));
        found.push(Suggestion {
            field: "chassis_vin",
            value: vin,
            confidence: if standard { "high" } else { "low" },
            uncertain: !standard,
            evidence: "identifier in the text".to_owned(),
        });
    }
    for (label, field) in [
        ("plate", "plate_number"),
        ("policy no", "reference_number"),
        ("policy number", "reference_number"),
        ("certificate no", "reference_number"),
        ("certificate number", "reference_number"),
        ("reference", "reference_number"),
    ] {
        if let Some(index) = lower.find(label) {
            let after = &text[index + label.len()..];
            if let Some(token) = token_after_label(after) {
                found.push(Suggestion {
                    field,
                    value: token,
                    confidence: "low",
                    uncertain: field == "plate_number",
                    evidence: label.to_owned(),
                });
            }
        }
    }
    let type_hits: Vec<&str> = [
        ("ownership card", "vehicle_registration"),
        ("vehicle registration", "vehicle_registration"),
        ("insurance", "vehicle_insurance"),
        ("takaful", "vehicle_insurance"),
        ("technical inspection", "technical_inspection"),
        ("test paper", "technical_inspection"),
        ("driving licence", "driver_licence"),
        ("driving license", "driver_licence"),
    ]
    .into_iter()
    .filter(|(label, _)| lower.contains(label))
    .map(|(_, code)| code)
    .collect();
    let mut unique_types = type_hits.clone();
    unique_types.sort_unstable();
    unique_types.dedup();
    if unique_types.len() == 1 {
        found.push(Suggestion {
            field: "document_type",
            value: unique_types[0].to_owned(),
            confidence: "low",
            uncertain: false,
            evidence: "words in the text".to_owned(),
        });
    } else if unique_types.len() > 1 {
        found.push(Suggestion {
            field: "document_type",
            value: unique_types.join(","),
            confidence: "low",
            uncertain: true,
            evidence: "more than one document kind is mentioned".to_owned(),
        });
    }
    for name in KNOWN_INSURERS {
        if lower.contains(&name.to_ascii_lowercase()) {
            found.push(Suggestion {
                field: "issuer_name",
                value: (*name).to_owned(),
                confidence: "low",
                uncertain: false,
                evidence: (*name).to_owned(),
            });
            break;
        }
    }
    found
}

const KNOWN_INSURERS: &[&str] = &[
    "Bahrain National Insurance",
    "Al Ahlia Insurance",
    "Solidarity General Takaful",
    "AXA Insurance",
    "Takaful International",
    "Medgulf Takaful",
    "Bahrain Kuwait Insurance",
    "Saudi National Insurance",
    "Royal and Sun Alliance",
    "T'azur",
    "New India Assurance",
    "Gulf Union Insurance",
    "Saudi Arabian Insurance",
    "Arabia Insurance",
];

fn first_date_token(text: &str) -> Option<&str> {
    let bytes = text.as_bytes();
    let mut index = 0;
    while index < bytes.len() {
        if bytes[index].is_ascii_digit() {
            let start = index;
            let mut seen = 0;
            while index < bytes.len()
                && (bytes[index].is_ascii_digit() || matches!(bytes[index], b'/' | b'-'))
            {
                if matches!(bytes[index], b'/' | b'-') {
                    seen += 1;
                }
                index += 1;
            }
            let token = &text[start..index];
            if seen == 2 && token.len() >= 8 {
                return Some(token);
            }
        } else {
            index += 1;
        }
    }
    None
}

fn date_suggestion(field: &'static str, token: &str) -> Suggestion {
    if let Some(date) = CivilDate::parse(token) {
        return Suggestion {
            field,
            value: date.iso(),
            confidence: "high",
            uncertain: false,
            evidence: token.to_owned(),
        };
    }
    let parts: Vec<&str> = token.split(['/', '-']).collect();
    if parts.len() == 3 {
        let first: u32 = parts[0].parse().unwrap_or(0);
        let second: u32 = parts[1].parse().unwrap_or(0);
        if (first > 12 || second > 12)
            && let Some(date) = unambiguous_numeric(parts[0], parts[1], parts[2])
        {
            return Suggestion {
                field,
                value: date.iso(),
                confidence: "low",
                uncertain: false,
                evidence: token.to_owned(),
            };
        }
    }
    Suggestion {
        field,
        value: token.to_owned(),
        confidence: "low",
        uncertain: true,
        evidence: token.to_owned(),
    }
}

fn unambiguous_numeric(first: &str, second: &str, year: &str) -> Option<CivilDate> {
    let day_first: u8 = first.parse().ok()?;
    let month_second: u8 = second.parse().ok()?;
    let year = normalize_year(year)?;
    if day_first > 12 && month_second <= 12 {
        return CivilDate::parse(&format!("{year:04}-{month_second:02}-{day_first:02}"));
    }
    if month_second > 12 && day_first <= 12 {
        return CivilDate::parse(&format!("{year:04}-{day_first:02}-{month_second:02}"));
    }
    None
}

fn normalize_year(text: &str) -> Option<i32> {
    let year: i32 = text.parse().ok()?;
    if (1900..=2100).contains(&year) {
        Some(year)
    } else if (0..=99).contains(&year) {
        Some(2000 + year)
    } else {
        None
    }
}

fn find_vin(text: &str) -> Option<String> {
    let mut token = String::new();
    let mut best: Option<String> = None;
    for character in text.chars().chain(std::iter::once(' ')) {
        if character.is_ascii_alphanumeric() {
            token.push(character.to_ascii_uppercase());
        } else if token.len() >= 11 && token.len() <= 17 {
            if best
                .as_ref()
                .is_none_or(|current| token.len() > current.len())
            {
                best = Some(token.clone());
            }
            token.clear();
        } else {
            token.clear();
        }
    }
    best
}

fn token_after_label(rest: &str) -> Option<String> {
    let token: String = rest
        .trim()
        .trim_start_matches(|character: char| matches!(character, ':' | '#' | '-' | '.' | ' '))
        .split_whitespace()
        .next()?
        .trim_matches(|character: char| matches!(character, ',' | '.' | ';' | ':'))
        .chars()
        .take(40)
        .collect();
    if token.chars().count() < 2 {
        None
    } else {
        Some(token)
    }
}

pub fn identity_match(vin_matches: usize, plate_matches: usize) -> Option<(&'static str, bool)> {
    if vin_matches == 1 {
        Some(("vin", false))
    } else if vin_matches > 1 || plate_matches > 1 {
        Some(("ambiguous", true))
    } else if plate_matches == 1 {
        Some(("plate", true))
    } else {
        None
    }
}

#[allow(dead_code)]
pub fn ranges_overlap(start_a: i64, end_a: Option<i64>, start_b: i64, end_b: Option<i64>) -> bool {
    let end_a = end_a.unwrap_or(i64::MAX);
    let end_b = end_b.unwrap_or(i64::MAX);
    start_a < end_b && start_b < end_a
}

pub fn allocation_fits(existing: &[Decimal], addition: Decimal, line_cost: Decimal) -> bool {
    if addition <= Decimal::ZERO || addition.scale() > 3 {
        return false;
    }
    let taken: Decimal = existing.iter().copied().sum();
    taken + addition <= line_cost
}

pub fn insurance_cover(
    registration_start: Option<CivilDate>,
    insurance_expiry: Option<CivilDate>,
    no_expiry: bool,
) -> &'static str {
    if no_expiry {
        return "no_expiry";
    }
    match (registration_start, insurance_expiry) {
        (Some(start), Some(expiry)) => {
            if expiry >= start.add_months(12) {
                "covers"
            } else {
                "short"
            }
        }
        _ => "unresolved",
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RequirementGap {
    Missing,
    Unresolved,
}

pub fn requirement_gap(
    applies: Applicability,
    has_current: bool,
    waived: bool,
) -> Option<RequirementGap> {
    if waived || applies == Applicability::NotApplicable {
        return None;
    }
    if applies == Applicability::Unresolved {
        return Some(RequirementGap::Unresolved);
    }
    if has_current {
        None
    } else {
        Some(RequirementGap::Missing)
    }
}

pub fn normalize_identifier(value: &str) -> String {
    value.trim().to_ascii_lowercase()
}

/// One open renewal task for a document and a date kind. The date is not part
/// of the key, so a changed expiry updates that task instead of adding another.
pub fn renewal_task_key(document_id: Uuid, kind: &str) -> String {
    format!("renewal:{document_id}:{kind}")
}

/// One open reminder task for an obligation cycle. Offsets notify; they do not
/// each create a task.
pub fn obligation_task_key(obligation_id: Uuid) -> String {
    format!("obligation-task:{obligation_id}")
}

pub fn mask_identifier(value: &str) -> String {
    let chars: Vec<char> = value.chars().collect();
    if chars.is_empty() {
        return String::new();
    }
    if chars.len() <= 4 {
        return "•".repeat(chars.len());
    }
    let hidden = chars.len() - 3;
    format!(
        "{}{}",
        "•".repeat(hidden),
        chars[hidden..].iter().collect::<String>()
    )
}

pub fn looks_like_credential(text: &str) -> bool {
    let lower = text.to_ascii_lowercase();
    lower.contains("password")
        || lower.contains("passcode")
        || lower.contains("one-time")
        || lower.contains(" otp")
        || lower.starts_with("otp")
        || lower.contains("ekey pin")
        || lower.contains("portal pin")
        || lower.contains("portal password")
}

#[derive(Clone, Debug)]
pub struct StaffProfile {
    pub residence_class: String,
    pub residence_basis: String,
    pub job_title: String,
    pub status: String,
}

#[derive(Clone, Debug)]
pub struct StaffRequirement {
    pub code: String,
    pub type_code: String,
    pub type_name: String,
    pub nationality_class: String,
    pub residence_basis: String,
    pub role_match: String,
    pub when_status: String,
    pub sensitivity: String,
}

#[derive(Clone, Debug)]
pub struct HeldDocument {
    pub type_code: String,
    pub review: String,
    pub revoked: bool,
    pub expiry_state: String,
    pub expiry: Option<CivilDate>,
    pub valid_from: Option<CivilDate>,
    pub superseded: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ChecklistRow {
    pub rule_code: String,
    pub type_code: String,
    pub type_name: String,
    pub state: &'static str,
    pub days_remaining: Option<i32>,
}

pub fn staff_requirement_applies(staff: &StaffProfile, rule: &StaffRequirement) -> Applicability {
    if !rule.when_status.is_empty() && staff.status != rule.when_status {
        return Applicability::NotApplicable;
    }
    if !rule.nationality_class.is_empty() {
        if staff.residence_class.trim().is_empty() {
            return Applicability::Unresolved;
        }
        if !staff
            .residence_class
            .eq_ignore_ascii_case(rule.nationality_class.trim())
        {
            return Applicability::NotApplicable;
        }
    }
    if !rule.residence_basis.is_empty() {
        if staff.residence_basis.trim().is_empty() {
            return Applicability::Unresolved;
        }
        if !staff
            .residence_basis
            .eq_ignore_ascii_case(rule.residence_basis.trim())
        {
            return Applicability::NotApplicable;
        }
    }
    if !rule.role_match.is_empty() {
        let title = staff.job_title.trim();
        if title.is_empty() {
            return Applicability::Unresolved;
        }
        if !title
            .to_ascii_lowercase()
            .contains(&rule.role_match.trim().to_ascii_lowercase())
        {
            return Applicability::NotApplicable;
        }
    }
    Applicability::Applies
}

fn held_rank(document: &HeldDocument, today: CivilDate) -> (&'static str, Option<i32>) {
    if document.revoked || document.superseded || document.review == "rejected" {
        return ("ignored", None);
    }
    if document.review != "confirmed" {
        return ("needs_review", None);
    }
    if document.valid_from.is_some_and(|date| date > today) {
        return ("upcoming", None);
    }
    match document.expiry_state.as_str() {
        "not_applicable" => ("not_applicable", None),
        "no_expiry" => ("current", None),
        "unknown" => ("unknown_date", None),
        "dated" => match document.expiry {
            Some(expiry) if expiry < today => ("expired", Some(today.days_until(expiry))),
            Some(expiry) if today.days_until(expiry) <= 60 => {
                ("expiring", Some(today.days_until(expiry)))
            }
            Some(expiry) => ("current", Some(today.days_until(expiry))),
            None => ("unknown_date", None),
        },
        _ => ("unknown_date", None),
    }
}

/// Bahraini, GCC, and other employees do not share one checklist. A future
/// document does not satisfy the requirement the current document still covers.
pub fn staff_checklist(
    staff: &StaffProfile,
    rules: &[StaffRequirement],
    documents: &[HeldDocument],
    today: CivilDate,
) -> Vec<ChecklistRow> {
    let mut by_type: Vec<String> = rules.iter().map(|rule| rule.type_code.clone()).collect();
    by_type.sort();
    by_type.dedup();
    let mut rows = Vec::new();
    for type_code in by_type {
        let matching: Vec<&StaffRequirement> = rules
            .iter()
            .filter(|rule| rule.type_code == type_code)
            .collect();
        let applicability: Vec<Applicability> = matching
            .iter()
            .map(|rule| staff_requirement_applies(staff, rule))
            .collect();
        if applicability
            .iter()
            .all(|item| *item == Applicability::NotApplicable)
        {
            continue;
        }
        let rule_code = matching
            .iter()
            .zip(applicability.iter())
            .find(|(_, item)| **item == Applicability::Applies)
            .or_else(|| {
                matching
                    .iter()
                    .zip(applicability.iter())
                    .find(|(_, item)| **item == Applicability::Unresolved)
            })
            .map(|(rule, _)| rule.code.clone())
            .unwrap_or_else(|| matching[0].code.clone());
        let type_name = matching[0].type_name.clone();
        if !applicability
            .iter()
            .any(|item| *item == Applicability::Applies)
        {
            let class_specific = matching
                .iter()
                .all(|rule| !rule.nationality_class.is_empty());
            let required_for_every_class = ["bahraini", "gcc", "other"].iter().all(|class| {
                matching
                    .iter()
                    .any(|rule| rule.nationality_class.eq_ignore_ascii_case(class))
            });
            if class_specific && !required_for_every_class {
                continue;
            }
            rows.push(ChecklistRow {
                rule_code,
                type_code,
                type_name,
                state: "unresolved",
                days_remaining: None,
            });
            continue;
        }
        let held: Vec<(&str, Option<i32>)> = documents
            .iter()
            .filter(|document| document.type_code == type_code)
            .map(|document| held_rank(document, today))
            .filter(|(state, _)| *state != "ignored")
            .collect();
        let state = if held.iter().any(|(state, _)| *state == "current") {
            "current"
        } else if held.iter().any(|(state, _)| *state == "expiring") {
            "expiring"
        } else if held.iter().any(|(state, _)| *state == "upcoming") {
            "renewal_in_progress"
        } else if held.iter().any(|(state, _)| *state == "not_applicable") {
            "not_applicable"
        } else if held.iter().any(|(state, _)| *state == "unknown_date") {
            "unknown_date"
        } else if held.iter().any(|(state, _)| *state == "needs_review") {
            "needs_review"
        } else if held.iter().any(|(state, _)| *state == "expired") {
            "expired"
        } else {
            "missing"
        };
        let days_remaining = held
            .iter()
            .filter(|(name, _)| *name == state || (*name == "current" && state == "current"))
            .filter_map(|(_, days)| *days)
            .min();
        rows.push(ChecklistRow {
            rule_code,
            type_code,
            type_name,
            state,
            days_remaining,
        });
    }
    rows
}

pub fn profile_document_status(rows: &[ChecklistRow]) -> &'static str {
    const ORDER: [&str; 7] = [
        "expired",
        "missing",
        "unknown_date",
        "expiring",
        "needs_review",
        "unresolved",
        "renewal_in_progress",
    ];
    for state in ORDER {
        if rows.iter().any(|row| row.state == state) {
            return state;
        }
    }
    "clear"
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TextSuggestion {
    pub field: &'static str,
    pub value: String,
    pub evidence: String,
    pub uncertain: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TextFlag {
    pub code: &'static str,
    pub message: &'static str,
}

/// Reads labels in the text. A similar name is not a person link. Dates are
/// kept only when a label sits beside them. Nothing here is a government check.
pub fn suggest_personnel_text(text: &str) -> (Vec<TextSuggestion>, Vec<TextFlag>) {
    let mut found = Vec::new();
    let mut flags = Vec::new();
    let lower = text.to_ascii_lowercase();
    let type_hits: Vec<&str> = [
        ("commercial registration", "cr_certificate"),
        ("c.r.", "cr_certificate"),
        ("passport", "passport"),
        ("residence permit", "residence_permit"),
        ("residency permit", "residence_permit"),
        ("work permit", "lmra_work_permit"),
        ("lmra", "lmra_work_permit"),
        ("visa", "visa"),
        ("cpr", "cpr"),
        ("identity card", "cpr"),
    ]
    .into_iter()
    .filter(|(label, _)| lower.contains(label))
    .map(|(_, code)| code)
    .collect();
    let mut unique = type_hits.clone();
    unique.sort_unstable();
    unique.dedup();
    if unique.len() == 1 {
        found.push(TextSuggestion {
            field: "document_type",
            value: unique[0].to_owned(),
            evidence: "words in the file".to_owned(),
            uncertain: false,
        });
    } else if unique.len() > 1 {
        flags.push(TextFlag {
            code: "type_conflict",
            message: "The file mentions more than one document kind. Choose the type yourself.",
        });
    }
    for (label, field) in [
        ("valid from", "valid_from"),
        ("date of issue", "issue_date"),
        ("issue date", "issue_date"),
        ("issued", "issue_date"),
        ("expiry", "expiry_date"),
        ("expires", "expiry_date"),
        ("date of birth", "date_of_birth"),
    ] {
        if let Some(index) = lower.find(label) {
            let window = &text[index..(index + 48).min(text.len())];
            if let Some(token) = first_date_token(window) {
                found.push(TextSuggestion {
                    field,
                    value: token.to_owned(),
                    evidence: label.to_owned(),
                    uncertain: false,
                });
            }
        }
    }
    if !found.iter().any(|item| item.field == "expiry_date") && lower.contains("no expiry") {
        found.push(TextSuggestion {
            field: "expiry_state",
            value: "no_expiry".to_owned(),
            evidence: "no expiry".to_owned(),
            uncertain: false,
        });
    }
    let mut numbers = Vec::new();
    for (label, field) in [
        ("cpr no", "reference_number"),
        ("cpr number", "reference_number"),
        ("passport no", "reference_number"),
        ("passport number", "reference_number"),
        ("permit no", "reference_number"),
        ("cr no", "cr_number"),
        ("c.r.", "cr_number"),
    ] {
        if let Some(index) = lower.find(label) {
            let after = &text[index + label.len()..];
            if let Some(token) = token_after_label(after) {
                numbers.push((field, token));
            }
        }
    }
    let mut distinct = numbers.clone();
    distinct.sort();
    distinct.dedup();
    let id_values: Vec<&str> = distinct
        .iter()
        .filter(|(field, _)| *field == "reference_number")
        .map(|(_, value)| value.as_str())
        .collect();
    if id_values.len() > 1 {
        flags.push(TextFlag {
            code: "identifier_conflict",
            message: "The file contains more than one identity number. None was selected.",
        });
    } else if let Some((field, value)) = distinct.first() {
        found.push(TextSuggestion {
            field,
            value: value.clone(),
            evidence: "label beside the number".to_owned(),
            uncertain: false,
        });
    }
    if lower.contains("name") {
        flags.push(TextFlag {
            code: "name_is_not_a_link",
            message: "A name in the file is not used to choose a person. Confirm the staff record yourself.",
        });
    }
    if text
        .trim()
        .chars()
        .filter(|character| character.is_alphanumeric())
        .count()
        < 12
    {
        flags.push(TextFlag {
            code: "unreadable",
            message: "Very little text was read. Enter the document details yourself.",
        });
    }
    (found, flags)
}

/// Exact commercial-registration text only. A similar company name is not a match.
pub fn exact_registration<'a>(extracted: &str, known: &'a [(&str, &str)]) -> Option<&'a str> {
    let wanted = extracted.trim();
    if wanted.is_empty() {
        return None;
    }
    known
        .iter()
        .find(|(number, _)| *number == wanted)
        .map(|(_, id)| *id)
}

#[cfg(test)]
mod tests {
    use std::str::FromStr;

    use super::*;

    fn date(text: &str) -> CivilDate {
        CivilDate::parse(text).unwrap()
    }

    fn state(
        review: &'static str,
        no_expiry: bool,
        expiry: Option<&str>,
        valid_from: Option<&str>,
    ) -> DocumentState {
        DocumentState {
            review,
            revoked: false,
            no_expiry,
            expiry_state: if no_expiry {
                "no_expiry"
            } else if expiry.is_some() {
                "dated"
            } else {
                "unknown"
            },
            expiry: expiry.map(date),
            valid_from: valid_from.map(date),
            superseded: false,
        }
    }

    #[test]
    fn civil_dates_cross_months_and_leap_days() {
        assert_eq!(date("1970-01-01").to_epoch_days(), 0);
        assert_eq!(date("2024-02-28").add_days(1).iso(), "2024-02-29");
        assert_eq!(date("2024-02-29").add_days(1).iso(), "2024-03-01");
        assert_eq!(date("2026-01-31").add_months(1).iso(), "2026-02-28");
        assert!(CivilDate::parse("2026-02-31").is_none());
    }

    #[test]
    fn bahrain_date_changes_at_21_utc() {
        let midnight = date("2026-11-12").to_epoch_days() * 86_400;
        assert_eq!(bahrain_local_date(midnight).iso(), "2026-11-12");
        let still_today = midnight + 20 * 3600 + 59 * 60;
        assert_eq!(bahrain_local_date(still_today).iso(), "2026-11-12");
        let next_day = midnight + 21 * 3600;
        assert_eq!(bahrain_local_date(next_day).iso(), "2026-11-13");
    }

    #[test]
    fn unknown_expiry_is_not_no_expiry_and_future_renewal_stays_upcoming() {
        let today = date("2026-11-12");
        assert_eq!(
            lifecycle(state("confirmed", false, None, Some("2026-01-01")), today),
            "incomplete"
        );
        assert_eq!(
            lifecycle(state("confirmed", true, None, Some("2026-01-01")), today),
            "current"
        );
        assert_eq!(
            lifecycle(
                state("confirmed", false, Some("2027-01-01"), Some("2026-12-01")),
                today
            ),
            "upcoming"
        );
        assert_eq!(
            lifecycle(
                state("needs_review", false, Some("2027-01-01"), None),
                today
            ),
            "unconfirmed"
        );
    }

    #[test]
    fn future_successor_does_not_supersede_and_failed_inspection_stays_active() {
        let today = date("2026-11-12");
        let older = Uuid::from_u128(1);
        let future = Uuid::from_u128(2);
        let effective = Uuid::from_u128(3);
        let documents = vec![
            RenewalDoc {
                id: future,
                predecessor_id: Some(older),
                review: "confirmed".to_owned(),
                revoked: false,
                valid_from: Some(date("2026-12-01")),
            },
            RenewalDoc {
                id: effective,
                predecessor_id: Some(older),
                review: "confirmed".to_owned(),
                revoked: false,
                valid_from: Some(date("2026-11-01")),
            },
        ];
        assert!(superseded_ids(&documents[..1], today).is_empty());
        assert_eq!(superseded_ids(&documents, today), vec![older]);
        let rows = [
            InspectionView {
                result: Some("passed".to_owned()),
                review: "confirmed".to_owned(),
                revoked: false,
                superseded: false,
            },
            InspectionView {
                result: Some("failed".to_owned()),
                review: "confirmed".to_owned(),
                revoked: false,
                superseded: false,
            },
        ];
        assert!(failed_inspection_active(&rows));
        assert_eq!(
            summary_badge("current", "confirmed", Some("failed")),
            "failed_inspection"
        );
        assert_eq!(
            summary_badge("current", "confirmed", Some("passed")),
            "current"
        );
    }

    #[test]
    fn bahrain_private_cars_are_not_given_one_schedule() {
        let today = date("2026-11-12");
        let private_rule = RuleFacts {
            applies_to: "vehicle".to_owned(),
            category_match: "equals".to_owned(),
            registration_category: "Private".to_owned(),
            min_age_years: Some(5),
        };
        let other_rule = RuleFacts {
            applies_to: "vehicle".to_owned(),
            category_match: "not_equals".to_owned(),
            registration_category: "Private".to_owned(),
            min_age_years: None,
        };
        let young = VehicleFacts {
            category_kind: "vehicle".to_owned(),
            registration_category: "Private".to_owned(),
            manufacture_date: Some(date("2024-01-01")),
            manufacture_year: Some(2024),
        };
        let old = VehicleFacts {
            manufacture_date: Some(date("2018-01-01")),
            manufacture_year: Some(2018),
            ..young.clone()
        };
        let commercial = VehicleFacts {
            registration_category: "Commercial".to_owned(),
            manufacture_date: Some(date("2025-06-01")),
            manufacture_year: Some(2025),
            ..young.clone()
        };
        let unknown = VehicleFacts {
            registration_category: String::new(),
            manufacture_date: None,
            manufacture_year: None,
            ..young.clone()
        };
        assert_eq!(
            rule_applies(&young, &private_rule, today),
            Applicability::NotApplicable
        );
        assert_eq!(
            rule_applies(&old, &private_rule, today),
            Applicability::Applies
        );
        assert_eq!(
            rule_applies(&commercial, &other_rule, today),
            Applicability::Applies
        );
        assert_eq!(
            rule_applies(&unknown, &other_rule, today),
            Applicability::Unresolved
        );
        assert_eq!(
            schedule_due(None, None, Some(12)),
            None,
            "a missing inspection does not invent a due date"
        );
        assert_eq!(
            schedule_due(Some(date("2026-01-15")), None, Some(12))
                .unwrap()
                .iso(),
            "2027-01-15"
        );
        assert_eq!(
            requirement_gap(Applicability::Applies, false, false),
            Some(RequirementGap::Missing)
        );
        assert_eq!(requirement_gap(Applicability::Applies, false, true), None);
    }

    #[test]
    fn reminders_catch_up_once_and_do_not_repeat() {
        let anchor = date("2026-12-01");
        let offsets = [60, 30, 14, 7, 0, -1];
        assert!(offsets_due(date("2026-10-01"), anchor, &offsets, &[]).is_empty());
        assert_eq!(
            offsets_due(date("2026-10-02"), anchor, &offsets, &[]),
            vec![60]
        );
        let caught_up = offsets_due(date("2026-12-02"), anchor, &offsets, &[]);
        assert_eq!(caught_up, vec![60, 30, 14, 7, 0, -1]);
        assert!(offsets_due(date("2026-12-02"), anchor, &offsets, &caught_up).is_empty());
        assert_eq!(
            notice_offset(date("2026-12-02"), anchor, &offsets, &[]),
            Some(-1),
            "a restart sends the current urgency, not every missed warning"
        );
        assert_eq!(
            notice_offset(date("2026-11-17"), anchor, &offsets, &[60, 30]),
            Some(14)
        );
        assert_eq!(
            notice_offset(date("2026-12-02"), anchor, &offsets, &[-1]),
            None
        );
        let today = date("2026-11-17");
        for (extra, tone, label) in [
            (15, "neutral", "15 days remaining"),
            (14, "warning", "14 days remaining"),
            (8, "warning", "8 days remaining"),
            (7, "danger", "7 days remaining"),
            (1, "danger", "1 day remaining"),
            (0, "danger", "Expires today"),
            (-1, "danger", "Expired 1 day ago"),
        ] {
            let expiry = today.add_days(extra);
            let days = today.days_until(expiry);
            assert_eq!(
                expiry_presentation(true, "dated", Some(days)),
                (tone, label.to_owned())
            );
        }
        assert_eq!(
            expiry_presentation(false, "dated", Some(10)),
            ("review", "Expiry needs review".to_owned())
        );
        assert_eq!(
            expiry_presentation(true, "unknown", None),
            ("review", "Expiry needs review".to_owned())
        );
        assert_eq!(
            expiry_presentation(true, "no_expiry", None),
            ("none", "No expiry".to_owned())
        );
        assert!(renewal_gap(
            Some(date("2026-11-30")),
            Some(date("2026-12-05"))
        ));
        assert!(!renewal_gap(
            Some(date("2026-12-05")),
            Some(date("2026-12-01"))
        ));
    }

    #[test]
    fn extraction_keeps_ambiguous_dates_and_does_not_invent_them() {
        let suggestions = suggest_from_text(
            "Policy no: POL-9\nExpiry 05/06/2027\nPlate 12345\nVIN WAUZZZ8V9KA123456\nBahrain National Insurance",
        );
        let expiry = suggestions
            .iter()
            .find(|item| item.field == "expiry_date")
            .unwrap();
        assert!(expiry.uncertain);
        assert_eq!(expiry.value, "05/06/2027");
        assert!(
            suggestions
                .iter()
                .any(|item| item.field == "chassis_vin" && !item.uncertain)
        );
        assert!(suggestions.iter().any(|item| item.field == "issuer_name"));
        assert!(
            suggestions
                .iter()
                .all(|item| item.field != "expiry_date" || item.value.contains("05"))
        );
        let clear = suggest_from_text("Expiry date: 2027-06-05");
        let dated = clear
            .iter()
            .find(|item| item.field == "expiry_date")
            .unwrap();
        assert!(!dated.uncertain);
        assert_eq!(dated.value, "2027-06-05");
        assert!(suggest_from_text("No dates here").is_empty());
    }

    #[test]
    fn plate_match_is_uncertain_and_assignments_do_not_overlap_a_return() {
        assert_eq!(identity_match(1, 4), Some(("vin", false)));
        assert_eq!(identity_match(0, 1), Some(("plate", true)));
        assert!(!ranges_overlap(1, Some(5), 5, None));
        assert!(ranges_overlap(1, None, 2, Some(3)));
        let cost = Decimal::from_str("10.500").unwrap();
        let part = Decimal::from_str("4.250").unwrap();
        assert!(allocation_fits(&[part], part, cost));
        assert!(!allocation_fits(&[part, part], part, cost));
        assert_eq!(
            insurance_cover(Some(date("2026-01-01")), None, false),
            "unresolved"
        );
        assert_eq!(
            insurance_cover(Some(date("2026-01-01")), Some(date("2026-06-01")), false),
            "short"
        );
        assert_eq!(normalize_identifier(" AbC "), normalize_identifier("abc"));
    }

    #[test]
    fn recurrence_keeps_month_end_and_leap_day_and_does_not_invent_a_schedule() {
        let jan = date("2024-01-31");
        assert_eq!(
            next_recurrence(jan, "monthly", 1, true).unwrap(),
            date("2024-02-29")
        );
        assert_eq!(
            next_recurrence(date("2023-01-31"), "monthly", 1, true).unwrap(),
            date("2023-02-28")
        );
        assert_eq!(
            next_recurrence(date("2026-03-15"), "yearly", 1, false).unwrap(),
            date("2027-03-15")
        );
        assert!(next_recurrence(jan, "none", 1, false).is_none());
        assert!(next_recurrence(jan, "custom", 0, false).is_none());
        assert_eq!(
            next_scheduled_due(date("2026-01-30"), "ewa", "EWA").unwrap(),
            date("2026-02-28")
        );
        assert_eq!(
            next_scheduled_due(date("2026-02-28"), "ewa", "EWA").unwrap(),
            date("2026-03-30")
        );
        assert_eq!(
            next_scheduled_due(date("2026-11-15"), "gosi", "SIO contributions").unwrap(),
            date("2026-12-15")
        );
        assert!(next_scheduled_due(date("2026-11-25"), "other", "Wages through WPS").is_none());
    }

    #[test]
    fn attendance_is_not_inferred_without_a_shift() {
        let day = ShiftWindow {
            start_minute: 8 * 60,
            end_minute: 17 * 60,
            overnight: false,
        };
        let night = ShiftWindow {
            start_minute: 22 * 60,
            end_minute: 6 * 60,
            overnight: true,
        };
        assert_eq!(derived_attendance(None, "", None), "unscheduled");
        assert_eq!(derived_attendance(None, "present", None), "present");
        assert_eq!(
            derived_attendance(Some(day), "present", Some(8 * 60 + 20)),
            "late"
        );
        assert_eq!(
            derived_attendance(Some(day), "present", Some(8 * 60)),
            "present"
        );
        assert_eq!(derived_attendance(Some(day), "leave", None), "leave");
        assert_eq!(
            derived_attendance(Some(night), "present", Some(22 * 60 + 15)),
            "late"
        );
        assert_eq!(
            derived_attendance(Some(night), "present", Some(2 * 60)),
            "present"
        );
        assert_eq!(derived_attendance(Some(day), "", None), "absent");
    }

    fn staff(class: &str, basis: &str, title: &str, status: &str) -> StaffProfile {
        StaffProfile {
            residence_class: class.to_owned(),
            residence_basis: basis.to_owned(),
            job_title: title.to_owned(),
            status: status.to_owned(),
        }
    }

    fn rule(
        code: &str,
        type_code: &str,
        class: &str,
        basis: &str,
        role: &str,
        when_status: &str,
    ) -> StaffRequirement {
        StaffRequirement {
            code: code.to_owned(),
            type_code: type_code.to_owned(),
            type_name: type_code.to_owned(),
            nationality_class: class.to_owned(),
            residence_basis: basis.to_owned(),
            role_match: role.to_owned(),
            when_status: when_status.to_owned(),
            sensitivity: "ordinary".to_owned(),
        }
    }

    fn held(
        type_code: &str,
        expiry_state: &str,
        expiry: Option<&str>,
        valid_from: Option<&str>,
    ) -> HeldDocument {
        HeldDocument {
            type_code: type_code.to_owned(),
            review: "confirmed".to_owned(),
            revoked: false,
            expiry_state: expiry_state.to_owned(),
            expiry: expiry.map(date),
            valid_from: valid_from.map(date),
            superseded: false,
        }
    }

    #[test]
    fn staff_checklists_differ_and_unknown_dates_stay_open() {
        let rules = vec![
            rule("cpr-bh", "cpr", "bahraini", "", "", ""),
            rule("cpr-gcc", "cpr", "gcc", "", "", ""),
            rule("cpr-other", "cpr", "other", "", "", ""),
            rule("passport-gcc", "passport", "gcc", "", "", ""),
            rule("passport-other", "passport", "other", "", "", ""),
            rule("rp", "residence_permit", "other", "sponsored", "", ""),
            rule("visa", "visa", "other", "sponsored", "", ""),
            rule("lmra", "lmra_work_permit", "other", "sponsored", "", ""),
            rule("contract", "staff_contract", "", "", "", ""),
        ];
        let today = date("2026-11-15");
        let bahraini = staff_checklist(
            &staff("bahraini", "citizen", "Accountant", "active"),
            &rules,
            &[],
            today,
        );
        let codes: Vec<&str> = bahraini.iter().map(|row| row.type_code.as_str()).collect();
        assert_eq!(codes, vec!["cpr", "staff_contract"]);
        let sponsored = staff_checklist(
            &staff("other", "sponsored", "Driver", "active"),
            &rules,
            &[held("cpr", "dated", Some("2027-06-01"), Some("2024-01-01"))],
            today,
        );
        assert!(
            sponsored
                .iter()
                .any(|row| row.type_code == "residence_permit" && row.state == "missing")
        );
        assert!(
            sponsored
                .iter()
                .any(|row| row.type_code == "cpr" && row.state == "current")
        );
        let unknown = staff_checklist(&staff("", "", "", "active"), &rules, &[], today);
        assert!(
            unknown
                .iter()
                .any(|row| row.type_code == "cpr" && row.state == "unresolved")
        );
        assert!(unknown.iter().all(|row| row.type_code != "passport"));
        let dated = staff_checklist(
            &staff("bahraini", "citizen", "Accountant", "active"),
            &rules,
            &[
                held("cpr", "unknown", None, None),
                held("staff_contract", "no_expiry", None, Some("2020-01-01")),
            ],
            today,
        );
        assert!(
            dated
                .iter()
                .any(|row| row.type_code == "cpr" && row.state == "unknown_date")
        );
        assert!(
            dated
                .iter()
                .any(|row| row.type_code == "staff_contract" && row.state == "current")
        );
    }

    #[test]
    fn a_future_replacement_does_not_clear_the_current_document() {
        let rules = vec![rule("cpr-bh", "cpr", "bahraini", "", "", "")];
        let today = date("2026-11-15");
        let rows = staff_checklist(
            &staff("bahraini", "citizen", "Accountant", "active"),
            &rules,
            &[
                held("cpr", "dated", Some("2026-12-01"), Some("2024-01-01")),
                held("cpr", "dated", Some("2028-12-01"), Some("2026-12-01")),
            ],
            today,
        );
        assert_eq!(rows[0].state, "expiring");
        assert_eq!(rows[0].days_remaining, Some(16));
    }

    #[test]
    fn extraction_keeps_dates_apart_and_does_not_link_a_name() {
        let text = "PASSPORT\nName: Sara Ali\nPassport no: P1234567\nDate of issue: 2020-01-02\nExpiry: 2030-01-02\nCPR no: 123456789";
        let (found, flags) = suggest_personnel_text(text);
        assert!(flags.iter().any(|flag| flag.code == "name_is_not_a_link"));
        assert!(
            flags
                .iter()
                .any(|flag| flag.code == "identifier_conflict" || flag.code == "type_conflict")
        );
        assert!(
            found
                .iter()
                .any(|item| item.field == "issue_date" && item.value == "2020-01-02")
        );
        assert!(
            found
                .iter()
                .any(|item| item.field == "expiry_date" && item.value == "2030-01-02")
        );
        assert!(
            exact_registration("68542-01", &[("68542-01", "reg-1"), ("68542-1", "other")])
                .is_some()
        );
        assert!(exact_registration("68542-1", &[("68542-01", "reg-1")]).is_none());
        assert_eq!(mask_identifier("123456789"), "••••••789");
        let id = Uuid::from_u128(9);
        assert_eq!(
            renewal_task_key(id, "expiry"),
            renewal_task_key(id, "expiry")
        );
        assert_ne!(renewal_task_key(id, "expiry"), obligation_task_key(id));
        assert!(looks_like_credential("eKey password: secret"));
        assert!(!looks_like_credential(
            "Commercial registration certificate"
        ));
    }
}
