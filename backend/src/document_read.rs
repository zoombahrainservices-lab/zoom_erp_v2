//! Local reading of a staff or company file.
//!
//! Digital text is read first. A scan uses the existing local OCR. A local
//! model may classify and extract only values that already appear on a page.
//! The result is a draft. It does not activate a staff record, confirm
//! identity, or post a journal. A CV never satisfies a CPR requirement.

use crate::assets_rules::CivilDate;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Page {
    pub number: i32,
    pub text: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Field {
    pub field: &'static str,
    pub value: String,
    pub source_page: i32,
    pub needs_attention: bool,
    pub evidence: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Flag {
    pub code: &'static str,
    pub message: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Reading {
    pub kind: &'static str,
    pub kind_name: &'static str,
    pub expected_kind: String,
    pub accepted: bool,
    pub message: String,
    pub activates_staff: bool,
    pub confirms_identity: bool,
    pub fields: Vec<Field>,
    pub flags: Vec<Flag>,
    pub model_status: String,
}

pub fn kind_name(kind: &str) -> &'static str {
    match kind {
        "cpr" => "CPR card",
        "passport" => "passport",
        "residence_permit" => "residence permit",
        "lmra_work_permit" => "work permit",
        "staff_contract" => "staff contract",
        "cv" => "CV",
        "cr_certificate" => "commercial registration",
        "invoice" => "invoice",
        "supplier_bill" => "supplier bill",
        "vehicle_registration" => "vehicle registration",
        "vehicle_insurance" => "motor insurance",
        "vehicle_inspection" => "inspection certificate",
        "driving_licence" => "driving licence",
        _ => "Unknown",
    }
}

pub fn confirms_identity(kind: &str) -> bool {
    matches!(kind, "cpr" | "passport")
}

pub fn read_pages(pages: &[Page], expected_kind: Option<&str>) -> Reading {
    let expected = expected_kind.unwrap_or("").trim().to_owned();
    let ranked = rank(pages);
    let kind = ranked.first().map(|item| item.0).unwrap_or("unknown");
    let mut reading = Reading {
        kind,
        kind_name: kind_name(kind),
        expected_kind: expected.clone(),
        accepted: expected.is_empty() || expected == kind,
        message: String::new(),
        activates_staff: false,
        confirms_identity: false,
        fields: Vec::new(),
        flags: Vec::new(),
        model_status: "The local model was not used. The text on this computer was read, and every field can be corrected.".to_owned(),
    };
    if ranked.len() > 1 && ranked[0].1 == ranked[1].1 {
        reading.kind = "unknown";
        reading.kind_name = "Unknown";
        reading.accepted = false;
        reading.flags.push(Flag {
            code: "type_conflict",
            message: "The file mentions more than one document kind. Choose the type yourself."
                .to_owned(),
        });
    }
    if reading.kind == "unknown" {
        reading.accepted = false;
        reading.message = "This file was not recognised. Choose the document type and enter the fields yourself. Nothing was saved.".to_owned();
    } else if !expected.is_empty() && expected != reading.kind {
        reading.accepted = false;
        reading.message = mismatch_message(reading.kind, &expected);
    } else {
        reading.message = format!(
            "This looks like a {}. The fields below are a draft. Check them before saving.",
            reading.kind_name
        );
        reading.confirms_identity = confirms_identity(reading.kind);
    }
    if reading.kind != "unknown" {
        reading.fields = extract(pages, reading.kind);
    }
    if reading.kind == "vehicle_registration"
        && reading.accepted
        && !licence_complete(&reading.fields)
    {
        reading.accepted = false;
        reading.message = "This file does not contain a readable vehicle registration. The vehicle number or plate, and the valid-until date or the chassis, must be readable. Nothing was saved.".to_owned();
    }
    if reading.kind == "vehicle_insurance"
        && reading.accepted
        && !insurance_complete(&reading.fields)
    {
        reading.accepted = false;
        reading.message = "This file does not contain a readable motor insurance certificate. The policy number and the expiry date must be readable. Nothing was saved.".to_owned();
    }
    if reading.kind == "vehicle_inspection"
        && reading.accepted
        && !inspection_complete(&reading.fields)
    {
        reading.accepted = false;
        reading.message = "This file does not contain a readable inspection certificate. The inspection date or certificate number must be readable. Nothing was saved.".to_owned();
    }
    if pages.iter().all(|page| {
        page.text
            .trim()
            .chars()
            .filter(|c| c.is_alphanumeric())
            .count()
            < 12
    }) {
        reading.flags.push(Flag {
            code: "unreadable",
            message: "Very little text was read. Enter the document details yourself.".to_owned(),
        });
    }
    reading
}

pub fn mismatch_message(detected: &str, expected: &str) -> String {
    if detected == "cv" && expected == "cpr" {
        return "This looks like a CV. Save it under CV, or choose the employee’s CPR card."
            .to_owned();
    }
    if detected == "cv" && expected == "vehicle_registration" {
        return "This looks like a CV. A vehicle registration is required, so this file was not used."
            .to_owned();
    }
    if detected == "cv" && expected == "vehicle_insurance" {
        return "This looks like a CV. A motor insurance certificate is required, so this file was not used."
            .to_owned();
    }
    format!(
        "This looks like a {}. Save it under {}, or choose the {}.",
        kind_name(detected),
        kind_name(detected),
        kind_name(expected)
    )
}

/// A local model may fill a blank field only when both the value and its
/// evidence are present on the named page. A conflicting kind is flagged.
pub fn apply_model(reading: &mut Reading, pages: &[Page], model_json: &str) {
    let Some(value) = salvage_model_json(model_json) else {
        reading.model_status =
            "The local model did not return usable text. The reading from the file was kept."
                .to_owned();
        return;
    };
    let proposed = value
        .get("kind")
        .and_then(|item| item.as_str())
        .unwrap_or("unknown");
    let evidence = value
        .get("evidence")
        .and_then(|item| item.as_str())
        .unwrap_or("");
    if reading.kind == "unknown"
        && proposed != "unknown"
        && page_contains(pages, 0, evidence)
        && known(proposed)
        && model_kind_supported(proposed, pages)
    {
        reading.kind = leak_kind(proposed);
        reading.kind_name = kind_name(reading.kind);
        reading.accepted =
            reading.expected_kind.is_empty() || reading.expected_kind == reading.kind;
        reading.flags.push(Flag {
            code: "model_classification",
            message: "The local model classified this file. The evidence was found on the page. Confirm the type before saving.".to_owned(),
        });
        if !reading.accepted && !reading.expected_kind.is_empty() {
            reading.message = mismatch_message(reading.kind, &reading.expected_kind);
        }
    } else if reading.kind != "unknown" && known(proposed) && proposed != reading.kind {
        reading.flags.push(Flag {
            code: "model_disagreed",
            message: "The local model suggested a different document type. The type from the file text was kept.".to_owned(),
        });
    }
    let Some(rows) = value.get("fields").and_then(|item| item.as_array()) else {
        reading.model_status =
            "A local model answered. Only values found on the page were kept.".to_owned();
        return;
    };
    for row in rows {
        let field = row
            .get("field")
            .and_then(|item| item.as_str())
            .unwrap_or("");
        let extracted = row
            .get("value")
            .and_then(|item| item.as_str())
            .unwrap_or("")
            .trim();
        let proof = row
            .get("evidence")
            .and_then(|item| item.as_str())
            .unwrap_or("")
            .trim();
        let slot = field_slot(field);
        if slot.is_none() || extracted.is_empty() || proof.is_empty() {
            continue;
        }
        let slot = slot.unwrap();
        if reading
            .fields
            .iter()
            .any(|item| item.field == slot && !item.value.is_empty())
        {
            continue;
        }
        let sourced = matches!(
            slot,
            "plate_number" | "chassis_vin" | "document_number" | "issue_date" | "expiry_date"
        );
        let Some(page) = named_page(
            pages,
            row.get("page").and_then(|item| item.as_i64()),
            sourced,
        ) else {
            reading.flags.push(Flag {
                code: "model_rejected",
                message: format!(
                    "A suggested {slot} had no identifiable source page, so it was left blank."
                ),
            });
            continue;
        };
        if !page_contains(pages, page, proof) {
            reading.flags.push(Flag {
                code: "model_rejected",
                message: format!("A suggested {slot} was not on the page, so it was left blank."),
            });
            continue;
        }
        let (stored, attention) = if matches!(slot, "issue_date" | "expiry_date") {
            match quoted_date(proof, extracted) {
                Some(iso) => (iso, false),
                None if quoted_uncertain_date(proof, extracted) => {
                    reading.flags.push(Flag {
                        code: "uncertain_date",
                        message: format!("The date {extracted} on page {page} can be read in more than one way, so it was left blank."),
                    });
                    (String::new(), true)
                }
                None => {
                    reading.flags.push(Flag {
                        code: "model_rejected",
                        message: format!(
                            "A suggested {slot} was not on the page, so it was left blank."
                        ),
                    });
                    continue;
                }
            }
        } else if sourced {
            let Some(value) = quoted_identifier(proof, extracted) else {
                reading.flags.push(Flag {
                    code: "model_rejected",
                    message: format!(
                        "A suggested {slot} was not on the page, so it was left blank."
                    ),
                });
                continue;
            };
            (value, false)
        } else if !page_contains(pages, page, extracted) {
            reading.flags.push(Flag {
                code: "model_rejected",
                message: format!("A suggested {slot} was not on the page, so it was left blank."),
            });
            continue;
        } else {
            (extracted.to_owned(), false)
        };
        reading.fields.push(Field {
            field: slot,
            value: stored,
            source_page: page,
            needs_attention: attention,
            evidence: proof.to_owned(),
        });
    }
    reading.model_status =
        "A local model answered. Only values found on the page were kept.".to_owned();
}

pub fn duplicate_message(file_name: &str) -> String {
    format!(
        "This file matches one already stored ({file_name}). It was not saved again. Open the existing document if you need a renewal."
    )
}

fn salvage_model_json(text: &str) -> Option<serde_json::Value> {
    if let Ok(value) = serde_json::from_str::<serde_json::Value>(text) {
        return Some(value);
    }
    let end = text.rfind('}')?;
    let mut repaired = text[..=end].to_owned();
    repaired.push_str("]}");
    serde_json::from_str(&repaired).ok()
}

fn model_kind_supported(kind: &str, pages: &[Page]) -> bool {
    let text = pages
        .iter()
        .map(|page| page.text.to_ascii_lowercase())
        .collect::<String>();
    match kind {
        "vehicle_insurance" => {
            text.contains("insurance")
                || text.contains("cover")
                || text.contains("policy")
                || text.contains("takaful")
        }
        "vehicle_registration" => {
            text.contains("licence")
                || text.contains("license")
                || text.contains("ownership")
                || text.contains("registration")
        }
        "vehicle_inspection" => text.contains("inspection") || text.contains("test certificate"),
        "cv" => {
            text.contains("curriculum") || text.contains("resume") || text.contains("experience")
        }
        _ => true,
    }
}

fn known(kind: &str) -> bool {
    !matches!(kind_name(kind), "Unknown")
}

fn leak_kind(kind: &str) -> &'static str {
    match kind {
        "cpr" => "cpr",
        "passport" => "passport",
        "residence_permit" => "residence_permit",
        "lmra_work_permit" => "lmra_work_permit",
        "staff_contract" => "staff_contract",
        "cv" => "cv",
        "cr_certificate" => "cr_certificate",
        "invoice" => "invoice",
        "supplier_bill" => "supplier_bill",
        "vehicle_registration" => "vehicle_registration",
        "vehicle_insurance" => "vehicle_insurance",
        "vehicle_inspection" => "vehicle_inspection",
        "driving_licence" => "driving_licence",
        _ => "unknown",
    }
}

fn field_slot(field: &str) -> Option<&'static str> {
    match field {
        "holder_name" | "name" => Some("holder_name"),
        "document_number" | "number" | "reference_number" => Some("document_number"),
        "branch" => Some("branch"),
        "issue_date" => Some("issue_date"),
        "expiry_date" => Some("expiry_date"),
        "plate_number" => Some("plate_number"),
        "chassis_vin" => Some("chassis_vin"),
        "make" => Some("make"),
        "model" => Some("model"),
        "manufacture_year" => Some("manufacture_year"),
        "registration_category" => Some("registration_category"),
        "owner_name" => Some("owner_name"),
        "issuer_name" | "insurer" => Some("issuer_name"),
        "insured_party" => Some("insured_party"),
        "inspection_result" => Some("inspection_result"),
        _ => None,
    }
}

fn rank(pages: &[Page]) -> Vec<(&'static str, i32)> {
    let text = pages
        .iter()
        .map(|page| page.text.to_ascii_lowercase())
        .collect::<Vec<_>>()
        .join("\n");
    let mut scores = vec![
        ("cv", score_cv(&text)),
        (
            "cpr",
            score_any(&text, &["cpr", "identity card", "smart card"]),
        ),
        ("passport", score_any(&text, &["passport"])),
        (
            "residence_permit",
            score_any(&text, &["residence permit", "residency permit", "rp card"]),
        ),
        (
            "lmra_work_permit",
            score_any(&text, &["work permit", "lmra"]),
        ),
        (
            "staff_contract",
            score_any(
                &text,
                &[
                    "employment contract",
                    "staff contract",
                    "contract of employment",
                ],
            ),
        ),
        (
            "cr_certificate",
            score_any(&text, &["commercial registration", "c.r.", "cr no"]),
        ),
        ("supplier_bill", score_bill(&text)),
        ("invoice", score_invoice(&text)),
        ("vehicle_registration", score_vehicle_licence(&text)),
        ("vehicle_insurance", score_motor_insurance(&text)),
        ("vehicle_inspection", score_vehicle_inspection(&text)),
        ("driving_licence", score_driving_licence(&text)),
    ];
    scores.retain(|(_, score)| *score > 0);
    scores.sort_by(|left, right| right.1.cmp(&left.1).then(left.0.cmp(right.0)));
    scores
}

fn score_any(text: &str, labels: &[&str]) -> i32 {
    labels.iter().filter(|label| text.contains(*label)).count() as i32 * 3
}

fn score_cv(text: &str) -> i32 {
    let mut score = 0;
    if text.contains("curriculum vitae") || text.contains("resume") || text.contains("résumé") {
        score += 8;
    }
    if text.contains("work experience") || text.contains("education") {
        score += 2;
    }
    score
}

fn score_invoice(text: &str) -> i32 {
    if text.contains("supplier") && (text.contains("bill") || text.contains("invoice")) {
        return 0;
    }
    if text.contains("tax invoice")
        || text.contains("invoice no")
        || text.contains("invoice number")
    {
        4
    } else if text.contains("invoice") {
        2
    } else {
        0
    }
}

fn score_bill(text: &str) -> i32 {
    if text.contains("supplier bill")
        || text.contains("purchase invoice")
        || (text.contains("supplier") && text.contains("bill"))
    {
        5
    } else {
        0
    }
}

fn score_vehicle_licence(text: &str) -> i32 {
    let mut score = 0;
    if text.contains("vehicle licence") || text.contains("vehicle license") {
        score += 8;
    }
    if text.contains("ownership card") || text.contains("vehicle registration") {
        score += 8;
    }
    if text.contains("istimara") || text.contains("registration card") {
        score += 6;
    }
    if text.contains("vehicle registration renewal")
        || (text.contains("general directorate of traffic") && text.contains("vehicle number"))
    {
        score += 8;
    }
    score
}

fn score_motor_insurance(text: &str) -> i32 {
    let mut score = 0;
    if text.contains("motor insurance")
        || text.contains("certificate of insurance")
        || text.contains("insurance certificate")
        || text.contains("motor takaful")
        || text.contains("takaful certificate")
    {
        score += 12;
    }
    if (text.contains("policy schedule") || text.contains("plan schedule"))
        && (text.contains("motor") || text.contains("vehicle"))
    {
        score += 10;
    }
    if score == 0
        && (text.contains("policy number") || text.contains("policy no"))
        && (text.contains("third party")
            || text.contains("comprehensive")
            || text.contains("period of insurance"))
    {
        score += 10;
    }
    score
}

fn score_vehicle_inspection(text: &str) -> i32 {
    if text.contains("technical inspection")
        || text.contains("inspection certificate")
        || text.contains("vehicle test certificate")
        || text.contains("test certificate")
        || text.contains("fitness certificate")
    {
        12
    } else {
        0
    }
}

fn score_driving_licence(text: &str) -> i32 {
    if text.contains("driving licence") || text.contains("driving license") {
        8
    } else {
        0
    }
}

fn licence_complete(fields: &[Field]) -> bool {
    let present = |name: &str| {
        fields
            .iter()
            .any(|field| field.field == name && !field.needs_attention && !field.value.is_empty())
    };
    (present("plate_number") || present("document_number"))
        && (present("chassis_vin") || present("expiry_date"))
}

fn insurance_complete(fields: &[Field]) -> bool {
    let present = |name: &str| {
        fields
            .iter()
            .any(|field| field.field == name && !field.needs_attention && !field.value.is_empty())
    };
    present("document_number") && present("expiry_date")
}

fn inspection_complete(fields: &[Field]) -> bool {
    let present = |name: &str| {
        fields
            .iter()
            .any(|field| field.field == name && !field.needs_attention && !field.value.is_empty())
    };
    present("document_number") || present("issue_date")
}

fn extract(pages: &[Page], kind: &str) -> Vec<Field> {
    if kind == "vehicle_registration" {
        return extract_vehicle_licence(pages);
    }
    if kind == "vehicle_insurance" {
        return extract_motor_insurance(pages);
    }
    if kind == "vehicle_inspection" {
        return extract_vehicle_inspection(pages);
    }
    let mut fields = Vec::new();
    if let Some(field) = labeled_line(pages, &["name", "holder", "employee name", "full name"]) {
        fields.push(field_named("holder_name", field.0, field.1, field.2));
    }
    let number_labels: &[&str] = match kind {
        "cpr" => &["cpr no", "cpr number", "cpr"],
        "passport" => &["passport no", "passport number", "passport no."],
        "residence_permit" => &["permit no", "rp no", "residence permit no", "id no"],
        "lmra_work_permit" => &["permit no", "work permit no", "lmra no"],
        "cr_certificate" => &["cr no", "c.r. no", "registration no"],
        "invoice" | "supplier_bill" => &["invoice no", "invoice number", "bill no"],
        _ => &["document no", "reference no", "number"],
    };
    if let Some((value, page, evidence)) = labeled_token(pages, number_labels) {
        fields.push(Field {
            field: "document_number",
            value,
            source_page: page,
            needs_attention: false,
            evidence,
        });
    }
    if let Some((value, page, evidence)) = labeled_line(pages, &["branch"]) {
        fields.push(field_named("branch", value, page, evidence));
    }
    push_date(
        &mut fields,
        pages,
        "issue_date",
        &["date of issue", "issue date", "issued on", "issued"],
    );
    push_date(
        &mut fields,
        pages,
        "expiry_date",
        &[
            "expiry date",
            "date of expiry",
            "expires",
            "expiry",
            "valid until",
        ],
    );
    fields
}

fn extract_vehicle_licence(pages: &[Page]) -> Vec<Field> {
    let mut fields = Vec::new();
    if let Some((value, page, evidence)) =
        labeled_token(pages, &["plate number", "plate no", "plate"])
    {
        fields.push(field_named("plate_number", value, page, evidence));
    }
    if let Some((value, page, evidence)) = labeled_token_avoiding(
        pages,
        &[
            "registration number",
            "licence number",
            "license number",
            "card number",
        ],
        &["commercial"],
    ) {
        fields.push(field_named("document_number", value, page, evidence));
    }
    if let Some((value, page, evidence)) = labeled_token(
        pages,
        &["chassis / vin", "chassis number", "chassis", "vin"],
    ) {
        let vin = value.to_ascii_uppercase();
        if vin.len() == 17
            && vin.chars().all(|character| {
                matches!(character, 'A'..='H' | 'J'..='N' | 'P' | 'R'..='Z' | '0'..='9')
            })
        {
            fields.push(field_named("chassis_vin", vin, page, evidence));
        }
    }
    if let Some((value, page, evidence)) = labeled_line(pages, &["make", "manufacturer"]) {
        fields.push(field_named("make", value, page, evidence));
    }
    if let Some((value, page, evidence)) = labeled_line(pages, &["model"]) {
        fields.push(field_named("model", value, page, evidence));
    }
    if let Some((value, page, evidence)) =
        labeled_token(pages, &["manufacture year", "year of manufacture", "year"])
    {
        if let Ok(year) = value.parse::<i32>()
            && (1950..=2100).contains(&year)
        {
            fields.push(field_named(
                "manufacture_year",
                year.to_string(),
                page,
                evidence,
            ));
        }
    }
    if let Some((value, page, evidence)) =
        labeled_line(pages, &["registration category", "vehicle category"])
    {
        fields.push(field_named("registration_category", value, page, evidence));
    }
    if let Some((value, page, evidence)) = labeled_line(pages, &["registered owner", "owner name"])
    {
        fields.push(field_named("owner_name", value, page, evidence));
    }
    push_date(
        &mut fields,
        pages,
        "issue_date",
        &["date of issue", "issue date", "issued on"],
    );
    push_date(
        &mut fields,
        pages,
        "expiry_date",
        &["date of expiry", "expiry date", "valid until", "expiry"],
    );
    fill_renewal_receipt(&mut fields, pages);
    fill_column_table(&mut fields, pages);
    fields
}

fn extract_motor_insurance(pages: &[Page]) -> Vec<Field> {
    let mut fields = Vec::new();
    if let Some((value, page, evidence)) = labeled_token(
        pages,
        &[
            "plan document number",
            "plan document no",
            "policy number",
            "policy no",
            "certificate number",
            "certificate no",
            "cover note no",
        ],
    ) {
        fields.push(field_named("document_number", value, page, evidence));
    }
    if let Some((value, page, evidence)) = labeled_token(
        pages,
        &[
            "vehicle registration no",
            "registration no",
            "registration mark",
            "regn no",
            "reg no",
            "vehicle number",
            "vehicle no",
            "plate number",
            "plate no",
            "plate",
        ],
    ) {
        fields.push(field_named("plate_number", value, page, evidence));
    }
    if let Some((value, page, evidence)) = labeled_token(
        pages,
        &[
            "chassis number",
            "chassis no",
            "chasis number",
            "chasis no",
            "chassis",
            "vin",
        ],
    ) {
        let vin = value.to_ascii_uppercase();
        if vin.len() == 17
            && vin.chars().all(|character| {
                matches!(character, 'A'..='H' | 'J'..='N' | 'P' | 'R'..='Z' | '0'..='9')
            })
        {
            fields.push(field_named("chassis_vin", vin, page, evidence));
        }
    }
    push_date(
        &mut fields,
        pages,
        "issue_date",
        &[
            "commencement date",
            "inception date",
            "effective date",
            "period from",
            "from date",
            "date of issue",
            "issue date",
        ],
    );
    push_date(
        &mut fields,
        pages,
        "expiry_date",
        &[
            "date of expiry",
            "expiry date",
            "period to",
            "valid until",
            "valid to",
            "to date",
        ],
    );
    let words = words_of(pages);
    if !has_value(&fields, "issue_date")
        && let Some((iso, page)) = date_after_word(&words, "from")
    {
        fields.push(field_named(
            "issue_date",
            iso,
            page,
            "period from".to_owned(),
        ));
    }
    if !has_value(&fields, "expiry_date")
        && let Some((iso, page)) = date_after_word(&words, "to")
    {
        fields.push(field_named(
            "expiry_date",
            iso,
            page,
            "period to".to_owned(),
        ));
    }
    let joined = pages
        .iter()
        .map(|page| page.text.as_str())
        .collect::<Vec<_>>()
        .join("\n");
    if let Some(name) = known_insurer(&joined) {
        fields.push(field_named(
            "issuer_name",
            name.to_owned(),
            pages.first().map(|page| page.number).unwrap_or(1),
            name.to_owned(),
        ));
    } else if let Some((value, page, evidence)) =
        labeled_line(pages, &["insurance company", "insurer"])
    {
        fields.push(field_named("issuer_name", value, page, evidence));
    }
    if !has_value(&fields, "insured_party")
        && let Some((value, page, evidence)) = labeled_line(
            pages,
            &[
                "name of the participant",
                "name of participant",
                "participant name",
                "name of the insured",
                "name of insured",
                "insured name",
                "name of the assured",
                "name of assured",
                "proposer name",
                "insured party",
            ],
        )
        && let Some(name) = party_name(&value)
    {
        fields.push(field_named("insured_party", name, page, evidence));
    }
    fill_period(&mut fields, pages);
    fill_column_table(&mut fields, pages);
    fields
}

fn extract_vehicle_inspection(pages: &[Page]) -> Vec<Field> {
    let mut fields = Vec::new();
    if let Some((value, page, evidence)) = labeled_token(
        pages,
        &[
            "certificate number",
            "certificate no",
            "inspection number",
            "inspection no",
        ],
    ) {
        fields.push(field_named("document_number", value, page, evidence));
    }
    if let Some((value, page, evidence)) = labeled_token(
        pages,
        &[
            "vehicle number",
            "registration no",
            "plate number",
            "plate no",
            "plate",
        ],
    ) {
        fields.push(field_named("plate_number", value, page, evidence));
    }
    if let Some((value, page, evidence)) = labeled_token(
        pages,
        &[
            "chassis number",
            "chassis no",
            "chasis number",
            "chasis no",
            "chassis",
            "vin",
        ],
    ) {
        let vin = value.to_ascii_uppercase();
        if vin.len() == 17
            && vin
                .chars()
                .all(|character| matches!(character, 'A'..='H' | 'J'..='N' | 'P' | 'R'..='Z' | '0'..='9'))
        {
            fields.push(field_named("chassis_vin", vin, page, evidence));
        }
    }
    push_date(
        &mut fields,
        pages,
        "issue_date",
        &["inspection date", "date of inspection", "test date"],
    );
    push_date(
        &mut fields,
        pages,
        "expiry_date",
        &[
            "next inspection",
            "retest date",
            "next test due",
            "next due",
        ],
    );
    if let Some((value, page)) = printed_result(pages) {
        fields.push(field_named(
            "inspection_result",
            value,
            page,
            "inspection result".to_owned(),
        ));
    }
    fill_column_table(&mut fields, pages);
    fields
}

const COLUMN_ALIASES: &[(&[&str], &str)] = &[
    (
        &[
            "registration mark",
            "registration no",
            "regn no",
            "reg no",
            "vehicle number",
            "vehicle no",
            "plate number",
            "plate no",
        ],
        "plate",
    ),
    (
        &[
            "chassis number",
            "chassis no",
            "chasis number",
            "chasis no",
            "vin no",
            "vin",
        ],
        "chassis",
    ),
    (
        &[
            "manufacturing year",
            "manufacture year",
            "year of manufacture",
            "year of make",
            "model year",
            "mfg year",
        ],
        "year",
    ),
    (
        &[
            "make and model",
            "make / model",
            "make & model",
            "vehicle type",
        ],
        "vehicle_type",
    ),
    (&["manufacturer", "make"], "make"),
    (&["model"], "model"),
    (
        &[
            "use of vehicle",
            "vehicle use",
            "class of use",
            "purpose of use",
            "registration category",
            "vehicle category",
        ],
        "use",
    ),
];

fn fill_column_table(fields: &mut Vec<Field>, pages: &[Page]) {
    for page in pages {
        let lines: Vec<&str> = page.text.lines().collect();
        let mut index = 0;
        while index < lines.len() {
            let headers = column_headers(lines[index]);
            if headers.len() < 2 {
                index += 1;
                continue;
            }
            let mut next = index + 1;
            while next < lines.len() && lines[next].trim().is_empty() {
                next += 1;
            }
            if next >= lines.len() {
                break;
            }
            if column_headers(lines[next]).len() >= 2 {
                index = next;
                continue;
            }
            apply_column_values(page.number, &headers, lines[next], fields);
            index = next + 1;
        }
    }
}

fn column_headers(line: &str) -> Vec<(usize, &'static str)> {
    let lower = line.to_ascii_lowercase();
    let mut found = Vec::new();
    for (aliases, field) in COLUMN_ALIASES {
        for alias in *aliases {
            if let Some(index) = find_label(&lower, alias) {
                found.push((index, alias.len(), *field));
                break;
            }
        }
    }
    found.sort_by(|left, right| left.0.cmp(&right.0).then(right.1.cmp(&left.1)));
    let mut kept = Vec::new();
    let mut covered_until = 0;
    for (index, len, field) in found {
        if index < covered_until || kept.iter().any(|(_, existing)| *existing == field) {
            continue;
        }
        kept.push((index, field));
        covered_until = index + len;
    }
    kept
}

fn line_tokens(line: &str) -> Vec<(usize, String)> {
    let mut tokens = Vec::new();
    let mut current = String::new();
    let mut start = 0;
    for (index, character) in line.chars().enumerate() {
        if character.is_whitespace() {
            if !current.is_empty() {
                tokens.push((start, std::mem::take(&mut current)));
            }
        } else if current.is_empty() {
            start = index;
            current.push(character);
        } else {
            current.push(character);
        }
    }
    if !current.is_empty() {
        tokens.push((start, current));
    }
    tokens
}

fn column_index(headers: &[(usize, &str)], token_at: usize) -> Option<usize> {
    headers
        .iter()
        .enumerate()
        .find(|(offset, (header_at, _))| {
            let start = if *offset == 0 {
                0
            } else {
                (headers[offset - 1].0 + *header_at) / 2
            };
            let end = headers
                .get(offset + 1)
                .map(|(next, _)| (*header_at + *next) / 2)
                .unwrap_or(usize::MAX);
            token_at >= start && token_at < end
        })
        .map(|(offset, _)| offset)
}

fn find_label(lower: &str, label: &str) -> Option<usize> {
    let mut from = 0;
    while let Some(relative) = lower[from..].find(label) {
        let index = from + relative;
        let before = index == 0 || !lower.as_bytes()[index - 1].is_ascii_alphanumeric();
        let after = index + label.len();
        let after = after >= lower.len() || !lower.as_bytes()[after].is_ascii_alphanumeric();
        if before && after {
            return Some(index);
        }
        from = index + label.len();
    }
    None
}

fn apply_column_values(
    page: i32,
    headers: &[(usize, &str)],
    value_line: &str,
    fields: &mut Vec<Field>,
) {
    let mut cells: Vec<String> = headers.iter().map(|_| String::new()).collect();
    for (token_at, token) in line_tokens(value_line) {
        let Some(index) = column_index(headers, token_at) else {
            continue;
        };
        if !cells[index].is_empty() {
            cells[index].push(' ');
        }
        cells[index].push_str(&token);
    }
    for (index, (_, field)) in headers.iter().enumerate() {
        let raw = cells[index].trim();
        if blank_cell(raw) {
            continue;
        }
        match *field {
            "plate" if !has_value(fields, "plate_number") => {
                if let Some(plate) = plate_token(raw) {
                    fields.push(field_named(
                        "plate_number",
                        plate,
                        page,
                        "registration no".to_owned(),
                    ));
                }
            }
            "chassis" if !has_value(fields, "chassis_vin") => {
                if let Some(vin) = raw.split_whitespace().find(|token| vin_like(token)) {
                    fields.push(field_named(
                        "chassis_vin",
                        vin.to_ascii_uppercase(),
                        page,
                        "chassis no".to_owned(),
                    ));
                }
            }
            "year" if !has_value(fields, "manufacture_year") => {
                if let Some(year) = raw.split_whitespace().find_map(|token| year_token(token)) {
                    fields.push(field_named(
                        "manufacture_year",
                        year,
                        page,
                        "manufacturing year".to_owned(),
                    ));
                }
            }
            "vehicle_type" => {
                let (make, model) = split_make_model(raw);
                if !has_value(fields, "make") && !make.is_empty() {
                    fields.push(field_named("make", make, page, "vehicle type".to_owned()));
                }
                if !has_value(fields, "model") && !model.is_empty() {
                    fields.push(field_named("model", model, page, "vehicle type".to_owned()));
                }
            }
            "make" if !has_value(fields, "make") => {
                fields.push(field_named("make", raw.to_owned(), page, "make".to_owned()));
            }
            "model" if !has_value(fields, "model") => {
                fields.push(field_named(
                    "model",
                    raw.to_owned(),
                    page,
                    "model".to_owned(),
                ));
            }
            "use" if !has_value(fields, "registration_category") => {
                if let Some(category) = category_value(raw) {
                    fields.push(field_named(
                        "registration_category",
                        category,
                        page,
                        "use of vehicle".to_owned(),
                    ));
                }
            }
            _ => {}
        }
    }
}

fn fill_period(fields: &mut Vec<Field>, pages: &[Page]) {
    let words = words_of(pages);
    for (index, word) in words.iter().enumerate() {
        if word.lower != "from" {
            continue;
        }
        let Some(start) = words.get(index + 1) else {
            continue;
        };
        let Some(middle) = words.get(index + 2) else {
            continue;
        };
        if middle.lower != "to" {
            continue;
        }
        let Some(end) = words.get(index + 3) else {
            continue;
        };
        let Some(end_iso) = accept_day_first(&end.text) else {
            continue;
        };
        if !has_value(fields, "issue_date")
            && let Some(start_iso) = accept_day_first(&start.text)
        {
            fields.push(field_named(
                "issue_date",
                start_iso,
                start.page,
                "period from".to_owned(),
            ));
        }
        if !has_value(fields, "expiry_date") {
            fields.push(field_named(
                "expiry_date",
                end_iso,
                end.page,
                "period to".to_owned(),
            ));
        }
        return;
    }
}

fn accept_day_first(raw: &str) -> Option<String> {
    match accept_date(raw) {
        DateRead::Certain(iso) => Some(iso),
        DateRead::Uncertain(token) => {
            let parts: Vec<&str> = token.split(['/', '-']).collect();
            if parts.len() != 3 {
                return None;
            }
            let day: u32 = parts[0].parse().ok()?;
            let month: u32 = parts[1].parse().ok()?;
            let year = normalize_year(parts[2])?;
            if (1..=31).contains(&day) && (1..=12).contains(&month) {
                CivilDate::parse(&format!("{year:04}-{month:02}-{day:02}")).map(|date| date.iso())
            } else {
                None
            }
        }
        DateRead::Blank => None,
    }
}

fn party_name(value: &str) -> Option<String> {
    let cleaned = value
        .trim()
        .trim_matches(|character: char| matches!(character, ':' | '.' | '-' | ','))
        .trim();
    if cleaned.chars().count() < 3 || blank_cell(cleaned) {
        return None;
    }
    let lower = cleaned.to_ascii_lowercase();
    const GENERIC: &[&str] = &[
        "vehicle",
        "the vehicle",
        "insured vehicle",
        "car",
        "private",
        "as agreed",
    ];
    if GENERIC.contains(&lower.as_str()) {
        return None;
    }
    Some(cleaned.to_owned())
}

fn blank_cell(value: &str) -> bool {
    let lower = value.trim().trim_end_matches('.').to_ascii_lowercase();
    lower.is_empty()
        || matches!(
            lower.as_str(),
            "n/a" | "na" | "nil" | "none" | "-" | "—" | "n.a"
        )
}

fn plate_token(value: &str) -> Option<String> {
    let token = value
        .split_whitespace()
        .next()?
        .trim_matches(|character: char| matches!(character, '.' | ',' | ':' | '#' | ';'));
    let digits = token
        .chars()
        .filter(|character| character.is_ascii_digit())
        .count();
    if (1..=8).contains(&digits)
        && token.len() <= 10
        && token
            .chars()
            .all(|character| character.is_ascii_alphanumeric())
        && !vin_like(token)
        && token
            .parse::<i32>()
            .ok()
            .is_none_or(|year| !(1900..=2100).contains(&year))
    {
        Some(token.to_owned())
    } else {
        None
    }
}

fn vin_like(token: &str) -> bool {
    let vin = token.to_ascii_uppercase();
    vin.len() == 17
        && vin.chars().all(
            |character| matches!(character, 'A'..='H' | 'J'..='N' | 'P' | 'R'..='Z' | '0'..='9'),
        )
}

fn year_token(token: &str) -> Option<String> {
    let year: i32 = token
        .trim_matches(|character: char| matches!(character, '.' | ','))
        .parse()
        .ok()?;
    (1950..=2100).contains(&year).then(|| year.to_string())
}

fn split_make_model(value: &str) -> (String, String) {
    let value = meaningful(value);
    for separator in [" - ", " – ", " / ", " | "] {
        if let Some((make, model)) = value.split_once(separator) {
            return (meaningful(make), meaningful(model));
        }
    }
    (value, String::new())
}

fn meaningful(value: &str) -> String {
    value
        .split_whitespace()
        .skip_while(|token| blank_cell(token))
        .collect::<Vec<_>>()
        .join(" ")
}

fn category_value(value: &str) -> Option<String> {
    let lower = value.to_ascii_lowercase();
    const NAMES: &[(&str, &str)] = &[
        ("private", "Private"),
        ("commercial", "Commercial"),
        ("taxi", "Taxi"),
        ("motorcycle", "Motorcycle"),
        ("public", "Public transport"),
        ("bus", "Bus"),
    ];
    NAMES
        .iter()
        .find(|(needle, _)| lower.contains(needle))
        .map(|(_, name)| (*name).to_owned())
}

fn printed_result(pages: &[Page]) -> Option<(String, i32)> {
    for page in pages {
        let lower = page.text.to_ascii_lowercase();
        let words: std::collections::HashSet<&str> = lower
            .split(|character: char| !character.is_ascii_alphanumeric())
            .filter(|word| !word.is_empty())
            .collect();
        let result = if words.contains("unsatisfactory")
            || words.contains("failed")
            || words.contains("fail")
        {
            "failed"
        } else if words.contains("satisfactory")
            || words.contains("passed")
            || words.contains("pass")
        {
            "passed"
        } else {
            continue;
        };
        if words.contains("result") || words.contains("inspection") {
            return Some((result.to_owned(), page.number));
        }
    }
    None
}

fn date_after_word(words: &[Word], label: &str) -> Option<(String, i32)> {
    for (index, word) in words.iter().enumerate() {
        if word.lower != label {
            continue;
        }
        let Some(next) = words.get(index + 1) else {
            continue;
        };
        if let DateRead::Certain(iso) = accept_date(&next.text) {
            return Some((iso, next.page));
        }
    }
    None
}

pub(crate) fn insurer_on(text: &str) -> Option<&'static str> {
    known_insurer(text)
}

fn known_insurer(text: &str) -> Option<&'static str> {
    let lower = text.to_ascii_lowercase();
    let mut names = MOTOR_INSURERS.to_vec();
    names.sort_by_key(|pair| std::cmp::Reverse(pair.0.len()));
    names
        .into_iter()
        .find(|(needle, _)| lower.contains(needle))
        .map(|(_, name)| name)
}

const MOTOR_INSURERS: &[(&str, &str)] = &[
    ("bahrain national insurance", "Bahrain National Insurance"),
    ("bahrain kuwait insurance", "Bahrain Kuwait Insurance"),
    ("solidarity general takaful", "Solidarity General Takaful"),
    ("solidarity bahrain", "Solidarity Bahrain"),
    ("takaful international", "Takaful International"),
    ("al ahlia insurance", "Al Ahlia Insurance"),
    ("saudi national insurance", "Saudi National Insurance"),
    ("saudi arabian insurance", "Saudi Arabian Insurance"),
    ("gulf union insurance", "Gulf Union Insurance"),
    ("new india assurance", "New India Assurance"),
    ("medgulf takaful", "Medgulf Takaful"),
    ("arabia insurance", "Arabia Insurance"),
    ("axa insurance", "AXA Insurance"),
    ("royal & sun alliance", "Royal & Sun Alliance"),
    ("royal and sun alliance", "Royal & Sun Alliance"),
    ("t'azur", "T'azur"),
    ("tazur", "T'azur"),
];

fn fill_renewal_receipt(fields: &mut Vec<Field>, pages: &[Page]) {
    let words = words_of(pages);
    let vehicle_at = phrase_ends(&words, &["vehicle", "number"]);
    let type_at = phrase_ends(&words, &["registration", "type"]);
    let until_at = phrase_ends(&words, &["valid", "until"]);
    let paid_at = phrase_ends(&words, &["date", "and", "time"]);
    if !has_value(fields, "registration_category") {
        if let Some((name, page)) = first_category(&words, &type_at) {
            fields.push(field_named(
                "registration_category",
                name.to_owned(),
                page,
                "registration type".to_owned(),
            ));
        }
    }
    if !has_value(fields, "plate_number") && !vehicle_at.is_empty() {
        if let Some(word) = first_match(&words, &vehicle_at, 40, is_plate) {
            fields.push(field_named(
                "plate_number",
                word.text.clone(),
                word.page,
                "vehicle number".to_owned(),
            ));
        }
    }
    if !has_value(fields, "expiry_date") && !until_at.is_empty() {
        if let Some(word) = first_match(&words, &until_at, 40, looks_like_date) {
            if let DateRead::Certain(iso) = accept_date(&word.text) {
                fields.push(field_named(
                    "expiry_date",
                    iso,
                    word.page,
                    "valid until".to_owned(),
                ));
            }
        }
    }
    if !has_value(fields, "issue_date") && !paid_at.is_empty() {
        if let Some(word) = first_match(&words, &paid_at, 12, looks_like_date) {
            if let DateRead::Certain(iso) = accept_date(&word.text) {
                fields.push(field_named(
                    "issue_date",
                    iso,
                    word.page,
                    "date and time".to_owned(),
                ));
            }
        }
    }
    if renewal_receipt(&words)
        && !has_value(fields, "plate_number")
        && let Some((plate, category, page, expiry)) = plate_beside_category(&words)
    {
        fields.push(field_named(
            "plate_number",
            plate,
            page,
            "vehicle number".to_owned(),
        ));
        if !has_value(fields, "registration_category") {
            fields.push(field_named(
                "registration_category",
                category.to_owned(),
                page,
                "registration type".to_owned(),
            ));
        }
        if !has_value(fields, "expiry_date")
            && let Some(iso) = expiry
        {
            fields.push(field_named(
                "expiry_date",
                iso,
                page,
                "valid until".to_owned(),
            ));
        }
    }
}

fn renewal_receipt(words: &[Word]) -> bool {
    let text = words
        .iter()
        .map(|word| word.lower.as_str())
        .collect::<Vec<_>>()
        .join(" ");
    text.contains("vehicle renewal")
        || text.contains("vehicle registration")
        || (text.contains("directorate of traffic") && text.contains("vehicle"))
}

fn plate_beside_category(words: &[Word]) -> Option<(String, &'static str, i32, Option<String>)> {
    for (index, word) in words.iter().enumerate() {
        let category = match word.lower.as_str() {
            "private" => "Private",
            "commercial" => "Commercial",
            "taxi" => "Taxi",
            "bus" => "Bus",
            "motorcycle" => "Motorcycle",
            _ => continue,
        };
        let Some(previous) = index.checked_sub(1) else {
            continue;
        };
        if !is_plate(&words[previous].text) {
            continue;
        }
        let start = previous.saturating_sub(8);
        let end = (index + 8).min(words.len());
        let expiry = words[start..end].iter().find_map(|near| {
            if !looks_like_date(&near.text) {
                return None;
            }
            match accept_date(&near.text) {
                DateRead::Certain(iso) => Some(iso),
                _ => None,
            }
        });
        return Some((
            words[previous].text.clone(),
            category,
            words[previous].page,
            expiry,
        ));
    }
    None
}

struct Word {
    page: i32,
    text: String,
    lower: String,
}

fn words_of(pages: &[Page]) -> Vec<Word> {
    let mut words = Vec::new();
    for page in pages {
        for raw in page.text.split_whitespace() {
            let text = raw
                .trim_matches(|character: char| {
                    matches!(
                        character,
                        ',' | ';' | ':' | '.' | '(' | ')' | '*' | '[' | ']' | '"' | '\''
                    )
                })
                .to_owned();
            if text.is_empty() || text.eq_ignore_ascii_case("review") {
                continue;
            }
            let lower = text.to_ascii_lowercase();
            words.push(Word {
                page: page.number,
                text,
                lower,
            });
        }
    }
    words
}

fn phrase_ends(words: &[Word], phrase: &[&str]) -> Vec<usize> {
    let mut found = Vec::new();
    if phrase.is_empty() || words.len() < phrase.len() {
        return found;
    }
    let last = words.len() - phrase.len();
    for index in 0..=last {
        if phrase
            .iter()
            .enumerate()
            .all(|(offset, word)| words[index + offset].lower == *word)
        {
            found.push(index + phrase.len());
        }
    }
    found
}

fn first_match<'a>(
    words: &'a [Word],
    starts: &[usize],
    window: usize,
    predicate: fn(&str) -> bool,
) -> Option<&'a Word> {
    for start in starts {
        let end = (start + window).min(words.len());
        if let Some(word) = words[*start..end].iter().find(|word| predicate(&word.text)) {
            return Some(word);
        }
    }
    None
}

fn first_category(words: &[Word], starts: &[usize]) -> Option<(&'static str, i32)> {
    for start in starts {
        let end = (start + 40).min(words.len());
        for (offset, word) in words[*start..end].iter().enumerate() {
            let name = match word.lower.as_str() {
                "private" => Some("Private"),
                "commercial" => Some("Commercial"),
                "taxi" => Some("Taxi"),
                "bus" => Some("Bus"),
                "motorcycle" => Some("Motorcycle"),
                "public" => {
                    let next = words
                        .get(*start + offset + 1)
                        .map(|item| item.lower.as_str());
                    if matches!(next, Some("transport" | "transportation")) {
                        Some("Public transport")
                    } else {
                        None
                    }
                }
                _ => None,
            };
            if let Some(name) = name {
                return Some((name, word.page));
            }
        }
    }
    None
}

fn is_plate(token: &str) -> bool {
    if token.contains('/') || token.contains(':') || token.contains('.') {
        return false;
    }
    if !token.chars().all(|character| character.is_ascii_digit()) {
        return false;
    }
    let digits = token.len();
    if !(1..=8).contains(&digits) {
        return false;
    }
    let number: i32 = token.parse().unwrap_or(0);
    !(1900..=2100).contains(&number)
}

fn looks_like_date(token: &str) -> bool {
    if CivilDate::parse(token).is_some() {
        return true;
    }
    let parts: Vec<&str> = token.split(['/', '-']).collect();
    parts.len() == 3
        && parts.iter().all(|part| {
            !part.is_empty() && part.chars().all(|character| character.is_ascii_digit())
        })
}

fn has_value(fields: &[Field], name: &str) -> bool {
    fields
        .iter()
        .any(|field| field.field == name && !field.needs_attention && !field.value.is_empty())
}

#[cfg(test)]
pub fn dummy_vehicle_licence_pdf() -> Vec<u8> {
    text_pdf(&[
        "Kingdom of Bahrain",
        "Vehicle Licence",
        "Ownership card",
        "Plate: 123456",
        "Registration number: VL-2026-0042",
        "Chassis / VIN: JTDBR32E720123456",
        "Make: Toyota",
        "Model: Hilux",
        "Year: 2022",
        "Registration category: Private",
        "Issue date: 2026-01-15",
        "Expiry date: 2027-01-14",
        "Registered owner: Zoom Transport",
    ])
}

#[cfg(test)]
pub fn dummy_motor_insurance_pdf() -> Vec<u8> {
    text_pdf(&[
        "Bahrain National Insurance",
        "Certificate of Motor Insurance",
        "Policy number: MTP-2026-1188",
        "Insured: Zoom Transport",
        "Period of insurance",
        "From: 15/02/2026",
        "To: 31/01/2027",
        "Vehicle registration no: 176056",
        "Chassis no: JTDBR32E720123456",
        "Type of cover: Comprehensive",
    ])
}

#[cfg(test)]
pub fn dummy_inspection_pdf() -> Vec<u8> {
    text_pdf(&[
        "Vehicle test certificate",
        "Certificate no: IN-77",
        "Inspection date: 2026-03-01",
        "Next inspection: 2027-03-01",
        "Result: Passed",
        "Plate: 001234",
        "Chassis: JTDBR32E720123456",
    ])
}

#[cfg(test)]
pub fn dummy_cv_pdf() -> Vec<u8> {
    text_pdf(&[
        "Curriculum Vitae",
        "Name: Sara Ali",
        "Work experience",
        "Education",
        "Accountant, 2019 to 2025",
    ])
}

#[cfg(test)]
pub fn dummy_sales_invoice_pdf() -> Vec<u8> {
    text_pdf(&[
        "Tax invoice",
        "Invoice number: INV-9",
        "Name: Zoom Trading",
        "Office supplies",
        "Amount: 25.000",
    ])
}

#[cfg(test)]
pub fn dummy_garage_invoice_pdf() -> Vec<u8> {
    text_pdf(&[
        "Tax invoice",
        "Garage repair",
        "Labour",
        "Plate: 001234",
        "Invoice number: GR-4",
    ])
}

#[cfg(test)]
pub fn dummy_matching_registration_pdf() -> Vec<u8> {
    text_pdf(&[
        "Kingdom of Bahrain",
        "Vehicle Licence",
        "Ownership card",
        "Plate: 001234",
        "Registration number: VL-2026-0042",
        "Chassis / VIN: JTDBR32E720123456",
        "Make: Toyota",
        "Model: Hilux",
        "Year: 2022",
        "Registration category: Private",
        "Issue date: 2026-01-15",
        "Expiry date: 2027-01-14",
        "Registered owner: Zoom Transport",
    ])
}

#[cfg(test)]
pub fn dummy_matching_insurance_pdf() -> Vec<u8> {
    text_pdf(&[
        "Bahrain National Insurance",
        "Certificate of Motor Insurance",
        "Policy number: MTP-2026-1188",
        "Name of insured: Zoom Transport",
        "From: 15/02/2026",
        "To: 31/01/2027",
        "Vehicle registration no: 001234",
        "Chassis no: JTDBR32E720123456",
    ])
}

#[cfg(test)]
pub fn dummy_conflicting_insurance_pdf() -> Vec<u8> {
    text_pdf(&[
        "Bahrain National Insurance",
        "Certificate of Motor Insurance",
        "Policy number: MTP-9",
        "From: 15/02/2026",
        "To: 31/01/2027",
        "Vehicle registration no: 001234",
        "Chassis no: 1HGBH41JXMN109186",
    ])
}

#[cfg(test)]
pub fn dummy_unidentified_insurance_pdf() -> Vec<u8> {
    text_pdf(&[
        "Bahrain National Insurance",
        "Certificate of Motor Insurance",
        "Policy number: MTP-1",
        "Name of insured: Zoom Transport",
        "Expiry date: 2027-01-31",
    ])
}

#[cfg(test)]
pub fn dummy_fleet_insurance_pdf() -> Vec<u8> {
    text_pdf(&[
        "Bahrain National Insurance",
        "Certificate of Motor Insurance",
        "Policy number: FLT-1",
        "Expiry date: 2027-01-31",
        "Schedule of vehicles",
        "Plate: 001234 Chassis: JTDBR32E720123456",
        "Plate: 222222 Chassis: 1HGBH41JXMN109186",
    ])
}

#[cfg(test)]
pub fn dummy_registration_and_insurance_pdf() -> Vec<u8> {
    pages_pdf(&[
        &[
            "Kingdom of Bahrain",
            "Vehicle Licence",
            "Ownership card",
            "Plate: 001234",
            "Registration number: VL-2026-0042",
            "Chassis / VIN: JTDBR32E720123456",
            "Make: Toyota",
            "Model: Hilux",
            "Year: 2022",
            "Registration category: Private",
            "Issue date: 2026-01-15",
            "Expiry date: 2027-01-14",
            "Registered owner: Zoom Transport",
        ],
        &[
            "Bahrain National Insurance",
            "Certificate of Motor Insurance",
            "Policy number: MTP-2026-1188",
            "Name of insured: Zoom Transport",
            "From: 15/02/2026",
            "To: 31/01/2027",
            "Vehicle registration no: 001234",
            "Chassis no: JTDBR32E720123456",
        ],
    ])
}

#[cfg(test)]
pub fn dummy_registration_receipt_pdf() -> Vec<u8> {
    text_pdf(&[
        "Ministry of Interior",
        "General Directorate of Traffic",
        "Vehicle Registration Renewal Payment Receipt",
        "Payment Authorization Code 218878",
        "Transaction Id 202600250002522201",
        "Date and Time 26/01/2026 6:03 PM",
        "Payment Amount BD 15.000",
        "Identity Type Commercial Registration Number",
        "Identity Number 6854201",
        "Vehicle Renewal Payment Details",
        "Vehicle Number Registration Type Valid Until Traffic Fees (BD) Transportation Fees (BD) Receipt Number",
        "170656 PRIVATE 31/01/2027 12:00 AM 15.000 0.000 23233883",
    ])
}

#[cfg(test)]
fn pages_pdf(pages: &[&[&str]]) -> Vec<u8> {
    let mut body = String::from("%PDF-1.4\n");
    body.push_str("1 0 obj<< /Type /Catalog /Outlines 2 0 R >>endobj\n");
    let mut kids = String::new();
    for index in 0..pages.len() {
        let page_id = 3 + index * 2;
        if !kids.is_empty() {
            kids.push(' ');
        }
        kids.push_str(&format!("{page_id} 0 R"));
    }
    body.push_str(&format!(
        "2 0 obj<< /Type /Pages /Kids [{kids}] /Count {} >>endobj\n",
        pages.len()
    ));
    for (index, lines) in pages.iter().enumerate() {
        let page_id = 3 + index * 2;
        let content_id = page_id + 1;
        let text = lines
            .iter()
            .map(|line| line.replace(['(', ')', '\\'], " "))
            .collect::<Vec<_>>()
            .join(") Tj T* (");
        let stream = format!("BT /F1 12 Tf 40 760 Td ({text}) Tj ET");
        body.push_str(&format!(
            "{page_id} 0 obj<< /Type /Page /Parent 2 0 R /MediaBox [0 0 400 800] /Contents {content_id} 0 R >>endobj\n"
        ));
        body.push_str(&format!(
            "{content_id} 0 obj<< /Length {} >>stream\n{stream}\nendstream\nendobj\n",
            stream.len()
        ));
    }
    body.push_str("trailer<< /Root 1 0 R >>\n%%EOF");
    body.into_bytes()
}

#[cfg(test)]
fn text_pdf(lines: &[&str]) -> Vec<u8> {
    pages_pdf(&[lines])
}

fn field_named(field: &'static str, value: String, page: i32, evidence: String) -> Field {
    Field {
        field,
        value,
        source_page: page,
        needs_attention: false,
        evidence,
    }
}

fn push_date(fields: &mut Vec<Field>, pages: &[Page], field: &'static str, labels: &[&str]) {
    let Some((raw, page, evidence)) = labeled_token(pages, labels) else {
        return;
    };
    match accept_date(&raw) {
        DateRead::Certain(iso) => fields.push(Field {
            field,
            value: iso,
            source_page: page,
            needs_attention: false,
            evidence,
        }),
        DateRead::Uncertain(raw) => {
            fields.push(Field {
                field,
                value: String::new(),
                source_page: page,
                needs_attention: true,
                evidence: format!("{evidence}: {raw}"),
            });
        }
        DateRead::Blank => {}
    }
}

enum DateRead {
    Certain(String),
    Uncertain(String),
    Blank,
}

fn accept_date(raw: &str) -> DateRead {
    let token = raw
        .trim()
        .trim_matches(|character: char| matches!(character, '.' | ',' | ';' | ':'));
    if token.is_empty() {
        return DateRead::Blank;
    }
    if let Some(date) = CivilDate::parse(token) {
        return DateRead::Certain(date.iso());
    }
    let parts: Vec<&str> = token.split(['/', '-']).collect();
    if parts.len() != 3 {
        return DateRead::Uncertain(token.to_owned());
    }
    let first: u32 = parts[0].parse().unwrap_or(99);
    let second: u32 = parts[1].parse().unwrap_or(99);
    let year = normalize_year(parts[2]);
    let Some(year) = year else {
        return DateRead::Uncertain(token.to_owned());
    };
    if first > 12 && second <= 12 {
        if let Some(date) = CivilDate::parse(&format!("{year:04}-{second:02}-{first:02}")) {
            return DateRead::Certain(date.iso());
        }
    }
    if second > 12 && first <= 12 {
        if let Some(date) = CivilDate::parse(&format!("{year:04}-{first:02}-{second:02}")) {
            return DateRead::Certain(date.iso());
        }
    }
    if first <= 12 && second <= 12 {
        return DateRead::Uncertain(token.to_owned());
    }
    DateRead::Uncertain(token.to_owned())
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

fn labeled_line(pages: &[Page], labels: &[&str]) -> Option<(String, i32, String)> {
    for page in pages {
        let lower = page.text.to_ascii_lowercase();
        for label in labels {
            let Some(index) = lower.find(label) else {
                continue;
            };
            let rest = &page.text[index + label.len()..];
            let line = rest
                .lines()
                .next()
                .unwrap_or("")
                .trim()
                .trim_start_matches([':', '-', '#', '.'])
                .trim();
            let value: String = line.chars().take(80).collect();
            if value.chars().count() >= 2
                && !value.chars().all(|character| character.is_ascii_digit())
            {
                return Some((value, page.number, (*label).to_owned()));
            }
        }
    }
    None
}

fn labeled_token(pages: &[Page], labels: &[&str]) -> Option<(String, i32, String)> {
    labeled_token_avoiding(pages, labels, &[])
}

fn labeled_token_avoiding(
    pages: &[Page],
    labels: &[&str],
    avoid_before: &[&str],
) -> Option<(String, i32, String)> {
    let labels: Vec<&str> = {
        let mut labels = labels.to_vec();
        labels.sort_by_key(|label| std::cmp::Reverse(label.len()));
        labels
    };
    for page in pages {
        let lower = page.text.to_ascii_lowercase();
        for label in &labels {
            let mut from = 0;
            while let Some(relative) = lower[from..].find(label) {
                let index = from + relative;
                from = index + label.len();
                let preceded = avoid_before
                    .iter()
                    .any(|prefix| lower[..index].trim_end().ends_with(prefix));
                if preceded {
                    continue;
                }
                let rest = &page.text[index + label.len()..];
                let token: String = rest
                    .trim_start_matches(|character: char| {
                        matches!(character, ' ' | ':' | '#' | '-' | '.')
                    })
                    .split_whitespace()
                    .next()
                    .unwrap_or("")
                    .trim_matches(|character: char| matches!(character, ',' | '.' | ';' | ':'))
                    .chars()
                    .take(40)
                    .collect();
                if token.chars().any(|character| character.is_ascii_digit()) {
                    return Some((token, page.number, (*label).to_owned()));
                }
            }
        }
    }
    None
}

fn named_page(pages: &[Page], given: Option<i64>, strict: bool) -> Option<i32> {
    let Some(number) = given else {
        return (!strict).then_some(1);
    };
    if number <= 0 || number > i32::MAX as i64 {
        return None;
    }
    let number = number as i32;
    if strict && !pages.iter().any(|item| item.number == number) {
        return None;
    }
    Some(number)
}

/// The quote must contain the identifier as its own token. `001234` is not
/// the same token as `1234`, so a leading zero is kept or the value is dropped.
fn quoted_identifier(proof: &str, extracted: &str) -> Option<String> {
    let wanted = extracted.trim();
    if wanted.is_empty() || wanted.chars().any(char::is_whitespace) {
        return None;
    }
    let digits = wanted.chars().all(|character| character.is_ascii_digit());
    let source: Vec<char> = proof.chars().collect();
    let needle: Vec<char> = wanted.chars().collect();
    let mut index = 0;
    while index + needle.len() <= source.len() {
        let window = &source[index..index + needle.len()];
        let same = if digits {
            window == needle.as_slice()
        } else {
            window
                .iter()
                .zip(needle.iter())
                .all(|(left, right)| left.eq_ignore_ascii_case(right))
        };
        if same {
            let before = index == 0 || !identifier_char(source[index - 1]);
            let after = index + needle.len();
            let after = after == source.len() || !identifier_char(source[after]);
            if before && after {
                return Some(window.iter().collect());
            }
        }
        index += 1;
    }
    None
}

/// A date is kept only when the quote itself contains that date.
fn quoted_date(proof: &str, extracted: &str) -> Option<String> {
    let wanted = match accept_date(extracted) {
        DateRead::Certain(value) => value,
        DateRead::Uncertain(_) | DateRead::Blank => return None,
    };
    let mut tokens = Vec::new();
    if quoted_identifier(proof, extracted).is_some() {
        tokens.push(extracted.to_owned());
    }
    for token in proof.split_whitespace() {
        let cleaned = token
            .trim_matches(|character: char| matches!(character, ':' | ',' | '.' | ';' | '(' | ')'));
        if !cleaned.is_empty() {
            tokens.push(cleaned.to_owned());
        }
    }
    tokens
        .into_iter()
        .find_map(|token| match accept_date(&token) {
            DateRead::Certain(value) if value == wanted => Some(wanted.clone()),
            _ => None,
        })
}

fn quoted_uncertain_date(proof: &str, extracted: &str) -> bool {
    quoted_identifier(proof, extracted).is_some()
        && matches!(accept_date(extracted), DateRead::Uncertain(_))
}

fn identifier_char(character: char) -> bool {
    character.is_ascii_alphanumeric() || matches!(character, '-' | '/')
}

fn page_contains(pages: &[Page], page: i32, needle: &str) -> bool {
    let needle = needle.trim();
    if needle.is_empty() {
        return false;
    }
    let wanted = needle.to_ascii_lowercase();
    pages.iter().any(|item| {
        (page == 0 || item.number == page) && item.text.to_ascii_lowercase().contains(&wanted)
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn page(number: i32, text: &str) -> Page {
        Page {
            number,
            text: text.to_owned(),
        }
    }

    #[test]
    fn a_cv_in_the_cpr_slot_stays_open_and_does_not_confirm_identity() {
        let reading = read_pages(
            &[page(
                1,
                "Curriculum Vitae\nName: Sara Ali\nWork experience\nEducation\n",
            )],
            Some("cpr"),
        );
        assert_eq!(reading.kind, "cv");
        assert_eq!(
            reading.message,
            "This looks like a CV. Save it under CV, or choose the employee’s CPR card."
        );
        assert!(!reading.accepted);
        assert!(!reading.activates_staff);
        assert!(!reading.confirms_identity);
        assert_eq!(
            reading
                .fields
                .iter()
                .find(|field| field.field == "holder_name")
                .unwrap()
                .value,
            "Sara Ali"
        );
    }

    #[test]
    fn a_residence_permit_keeps_leading_zeros_and_the_expiry_page() {
        let reading = read_pages(
            &[page(
                2,
                "Residence Permit\nName: HASSAN YUSUF\nRP No: 001234567\nBranch: Manama\nDate of issue: 15/01/2024\nExpiry date: 14/01/2026\n",
            )],
            Some("residence_permit"),
        );
        assert!(reading.accepted);
        assert!(!reading.activates_staff);
        assert!(!reading.confirms_identity);
        let number = reading
            .fields
            .iter()
            .find(|field| field.field == "document_number")
            .unwrap();
        assert_eq!(number.value, "001234567");
        assert_eq!(number.source_page, 2);
        let expiry = reading
            .fields
            .iter()
            .find(|field| field.field == "expiry_date")
            .unwrap();
        assert_eq!(expiry.value, "2026-01-14");
        assert!(!expiry.needs_attention);
        let branch = reading
            .fields
            .iter()
            .find(|field| field.field == "branch")
            .unwrap();
        assert_eq!(branch.value, "Manama");
    }

    #[test]
    fn an_ambiguous_date_is_left_blank_beside_its_page() {
        let reading = read_pages(
            &[page(
                1,
                "Passport\nPassport No: P1234567\nExpiry: 05/06/2027\n",
            )],
            Some("passport"),
        );
        let expiry = reading
            .fields
            .iter()
            .find(|field| field.field == "expiry_date")
            .unwrap();
        assert!(expiry.value.is_empty());
        assert!(expiry.needs_attention);
        assert_eq!(expiry.source_page, 1);
        assert!(reading.confirms_identity);
        assert!(!reading.activates_staff);
    }

    #[test]
    fn an_unknown_file_and_a_rejected_model_value_stay_blank() {
        let mut reading = read_pages(
            &[page(
                1,
                "Please find attached the signed copy for the file.",
            )],
            None,
        );
        assert_eq!(reading.kind, "unknown");
        assert!(!reading.accepted);
        apply_model(
            &mut reading,
            &[page(
                1,
                "Please find attached the signed copy for the file.",
            )],
            r#"{"kind":"cpr","evidence":"not on the page","fields":[{"field":"document_number","value":"999","evidence":"999","page":1}]}"#,
        );
        assert_eq!(reading.kind, "unknown");
        assert!(reading.fields.iter().all(|field| field.value != "999"));
    }

    #[test]
    fn a_simulated_model_keeps_001234_when_the_page_shows_it() {
        let pages = [page(
            1,
            "Please file this vehicle paper.\nPlate: 001234\nIssue date: 15/01/2026\n",
        )];
        let mut reading = read_pages(&pages, None);
        apply_model(
            &mut reading,
            &pages,
            r#"{"kind":"vehicle_registration","evidence":"Plate: 001234","fields":[{"field":"plate_number","value":"001234","evidence":"Plate: 001234","page":1},{"field":"issue_date","value":"2026-01-15","evidence":"Issue date: 15/01/2026","page":1}]}"#,
        );
        let plate = reading
            .fields
            .iter()
            .find(|field| field.field == "plate_number")
            .unwrap();
        assert_eq!(plate.value, "001234");
        assert_eq!(plate.source_page, 1);
        assert!(plate.evidence.contains("001234"));
        let issued = reading
            .fields
            .iter()
            .find(|field| field.field == "issue_date")
            .unwrap();
        assert_eq!(issued.value, "2026-01-15");
        assert_eq!(issued.source_page, 1);
        let mut shortened = read_pages(&pages, None);
        apply_model(
            &mut shortened,
            &pages,
            r#"{"kind":"vehicle_registration","evidence":"Plate: 001234","fields":[{"field":"plate_number","value":"1234","evidence":"Plate: 001234","page":1}]}"#,
        );
        assert!(
            shortened
                .fields
                .iter()
                .all(|field| field.field != "plate_number" || field.value.is_empty())
        );
    }

    #[test]
    fn a_simulated_model_drops_001234_when_the_page_does_not_show_it() {
        let pages = [page(
            1,
            "Please file this vehicle paper.\nNo registration number is printed.\n",
        )];
        let suggestion = r#"{"kind":"vehicle_registration","evidence":"Plate: 001234","fields":[{"field":"plate_number","value":"001234","evidence":"Plate: 001234","page":1},{"field":"issue_date","value":"2026-01-15","evidence":"Issue date: 15/01/2026","page":1}]}"#;
        let mut reading = read_pages(&pages, None);
        apply_model(&mut reading, &pages, suggestion);
        assert!(
            reading
                .fields
                .iter()
                .all(|field| field.value != "001234" && field.value != "2026-01-15")
        );
        let shown = [page(1, "Please file this vehicle paper.\nPlate: 001234\n")];
        let mut missing_page = read_pages(&shown, None);
        apply_model(
            &mut missing_page,
            &shown,
            r#"{"kind":"vehicle_registration","evidence":"Plate: 001234","fields":[{"field":"plate_number","value":"001234","evidence":"Plate: 001234"}]}"#,
        );
        assert!(
            missing_page
                .fields
                .iter()
                .all(|field| field.field != "plate_number" || field.value.is_empty())
        );
    }

    #[test]
    fn a_schedule_table_uses_registration_no_as_the_plate() {
        let reading = read_pages(
            &[page(
                1,
                "Motor insurance\nPlan schedule\nSpecification of the Insured Vehicle:\n     Registration No.                 Chassis No.               Engine No.           Manufacturing Year\n\n           884422                  JTDBR32E720123456            ENG998877                    2022\n        Body Type                     Vehicle Type             Use of Vehicle\n            N/A                    Toyota - Hilux                 Private\nPlan Document Number                                            : MTP-2026-4401\nName of the Participant                                         : Gulf Transport\nInsurance Period                                                : From 01/02/2026 to 31/01/2027\nSolidarity Bahrain B.S.C\n",
            )],
            None,
        );
        assert_eq!(reading.kind, "vehicle_insurance");
        let value = |name: &str| {
            reading
                .fields
                .iter()
                .find(|field| field.field == name)
                .map(|field| field.value.as_str())
                .unwrap_or("")
        };
        assert_eq!(value("plate_number"), "884422");
        assert_eq!(value("chassis_vin"), "JTDBR32E720123456");
        assert_eq!(value("manufacture_year"), "2022");
        assert_eq!(value("make"), "Toyota");
        assert_eq!(value("model"), "Hilux");
        assert_eq!(value("registration_category"), "Private");
        assert_eq!(value("document_number"), "MTP-2026-4401");
        assert_eq!(value("insured_party"), "Gulf Transport");
        assert_eq!(value("issue_date"), "2026-02-01");
        assert_eq!(value("expiry_date"), "2027-01-31");
        assert_eq!(value("issuer_name"), "Solidarity Bahrain");
        assert_ne!(value("insured_party"), "Vehicle");
    }

    #[test]
    fn a_supplier_bill_is_not_read_as_a_sales_invoice() {
        let reading = read_pages(
            &[page(
                1,
                "Supplier bill\nInvoice No: SB-100\nName: Gulf Supplies\n",
            )],
            Some("supplier_bill"),
        );
        assert_eq!(reading.kind, "supplier_bill");
        assert!(reading.accepted);
        assert_eq!(
            reading
                .fields
                .iter()
                .find(|field| field.field == "document_number")
                .unwrap()
                .value,
            "SB-100"
        );
    }

    #[test]
    fn a_vehicle_licence_fills_the_form_and_other_files_do_not() {
        let reading = read_pages(
            &[page(
                1,
                "Kingdom of Bahrain\nVehicle Licence\nOwnership card\nPlate: 123456\nRegistration number: VL-2026-0042\nChassis / VIN: JTDBR32E720123456\nMake: Toyota\nModel: Hilux\nYear: 2022\nRegistration category: Private\nIssue date: 2026-01-15\nExpiry date: 2027-01-14\nRegistered owner: Zoom Transport\n",
            )],
            Some("vehicle_registration"),
        );
        assert!(reading.accepted);
        assert_eq!(reading.kind, "vehicle_registration");
        let value = |name: &str| {
            reading
                .fields
                .iter()
                .find(|field| field.field == name)
                .map(|field| field.value.as_str())
                .unwrap_or("")
        };
        assert_eq!(value("plate_number"), "123456");
        assert_eq!(value("document_number"), "VL-2026-0042");
        assert_eq!(value("chassis_vin"), "JTDBR32E720123456");
        assert_eq!(value("make"), "Toyota");
        assert_eq!(value("model"), "Hilux");
        assert_eq!(value("manufacture_year"), "2022");
        assert_eq!(value("registration_category"), "Private");
        assert_eq!(value("issue_date"), "2026-01-15");
        assert_eq!(value("expiry_date"), "2027-01-14");
        assert_eq!(value("owner_name"), "Zoom Transport");

        let cv = read_pages(
            &[page(
                1,
                "Curriculum Vitae\nName: Sara Ali\nWork experience\nEducation\n",
            )],
            Some("vehicle_registration"),
        );
        assert!(!cv.accepted);
        assert!(cv.message.contains("CV"));

        let invoice = read_pages(
            &[page(1, "Tax invoice\nInvoice number: INV-9\nName: Zoom\n")],
            Some("vehicle_registration"),
        );
        assert!(!invoice.accepted);

        let thin = read_pages(
            &[page(1, "Vehicle Licence\nOwnership card\n")],
            Some("vehicle_registration"),
        );
        assert!(!thin.accepted);

        let pages =
            crate::import_parse::document_pages(&dummy_vehicle_licence_pdf(), "application/pdf")
                .expect("dummy licence text");
        let from_pdf = read_pages(
            &pages
                .iter()
                .map(|(number, text)| Page {
                    number: *number,
                    text: text.clone(),
                })
                .collect::<Vec<_>>(),
            Some("vehicle_registration"),
        );
        assert!(from_pdf.accepted, "{}", from_pdf.message);
        let pdf_value = |name: &str| {
            from_pdf
                .fields
                .iter()
                .find(|field| field.field == name)
                .map(|field| field.value.as_str())
                .unwrap_or("")
        };
        assert_eq!(pdf_value("plate_number"), "123456");
        assert_eq!(pdf_value("document_number"), "VL-2026-0042");
        assert_eq!(pdf_value("chassis_vin"), "JTDBR32E720123456");
        assert_eq!(pdf_value("make"), "Toyota");
        assert_eq!(pdf_value("model"), "Hilux");
        assert_eq!(pdf_value("manufacture_year"), "2022");
        assert_eq!(pdf_value("registration_category"), "Private");
        assert_eq!(pdf_value("issue_date"), "2026-01-15");
        assert_eq!(pdf_value("expiry_date"), "2027-01-14");
        assert_eq!(pdf_value("owner_name"), "Zoom Transport");

        let other = crate::import_parse::document_pages(
            b"PK\x03\x04this is a cv.docx",
            "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
        );
        assert!(other.is_err());
        assert!(
            crate::attachments::inspect_bytes(
                "setup.exe",
                "application/octet-stream",
                b"MZ\x90\x00",
            )
            .is_err()
        );
        let directory = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../desktop/samples");
        std::fs::create_dir_all(&directory).unwrap();
        std::fs::write(
            directory.join("dummy-vehicle-licence.pdf"),
            dummy_vehicle_licence_pdf(),
        )
        .unwrap();
        std::fs::write(
            directory.join("dummy-vehicle-registration.pdf"),
            dummy_matching_registration_pdf(),
        )
        .unwrap();
        std::fs::write(
            directory.join("dummy-motor-insurance.pdf"),
            dummy_matching_insurance_pdf(),
        )
        .unwrap();
        std::fs::write(
            directory.join("dummy-conflicting-insurance.pdf"),
            dummy_conflicting_insurance_pdf(),
        )
        .unwrap();
        std::fs::write(
            directory.join("dummy-unidentified-insurance.pdf"),
            dummy_unidentified_insurance_pdf(),
        )
        .unwrap();
        std::fs::write(
            directory.join("dummy-fleet-insurance.pdf"),
            dummy_fleet_insurance_pdf(),
        )
        .unwrap();
        std::fs::write(
            directory.join("dummy-registration-and-insurance.pdf"),
            dummy_registration_and_insurance_pdf(),
        )
        .unwrap();
        std::fs::write(
            directory.join("dummy-inspection.pdf"),
            dummy_inspection_pdf(),
        )
        .unwrap();
        std::fs::write(directory.join("dummy-staff-cv.pdf"), dummy_cv_pdf()).unwrap();
        std::fs::write(directory.join("registration.pdf"), dummy_cv_pdf()).unwrap();
        std::fs::write(
            directory.join("dummy-sales-invoice.pdf"),
            dummy_sales_invoice_pdf(),
        )
        .unwrap();
        std::fs::write(
            directory.join("dummy-garage-invoice.pdf"),
            dummy_garage_invoice_pdf(),
        )
        .unwrap();
    }

    #[test]
    fn a_bahrain_vehicle_registration_receipt_fills_the_form() {
        let header = "Ministry of Interior\nGeneral Directorate of Traffic\nVehicle Registration Renewal Payment Receipt\nPayment Authorization Code 218878\nTransaction Id 202600250002522201\nPayment Method Credit Card (Visa Card)\nDate and Time 26/01/2026 6:03 PM\nPayment Amount BD 15.000\nIdentity Type Commercial Registration Number\nIdentity Number 6854201\nVehicle Renewal Payment Details\n";
        let layouts = [
            format!(
                "{header}Vehicle Number Registration Type Valid Until Traffic Fees (BD) Transportation Fees (BD) Receipt Number\n170656 PRIVATE 31/01/2027 12:00 AM 15.000 0.000 23233883\n"
            ),
            format!(
                "{header}Vehicle Number\nRegistration Type\nValid Until\nTraffic Fees (BD)\nTransportation Fees (BD)\nReceipt Number\n170656\nPRIVATE\n31/01/2027 12:00 AM\n15.000\n0.000\n23233883\n"
            ),
            format!(
                "{header}Vehicle Number\n170656\nRegistration Type\nPRIVATE\nValid Until\n31/01/2027 12:00 AM\nReceipt Number\n23233883\n"
            ),
            format!(
                "{header}Vehicle Number: 170656\nRegistration Type: PRIVATE\nValid Until: 31/01/2027 12:00 AM\nReceipt Number: 23233883\n"
            ),
        ];
        for layout in &layouts {
            let reading = read_pages(&[page(1, layout)], Some("vehicle_registration"));
            assert!(reading.accepted, "{}\n{layout}", reading.message);
            let value = |name: &str| {
                reading
                    .fields
                    .iter()
                    .find(|field| field.field == name)
                    .map(|field| field.value.as_str())
                    .unwrap_or("")
            };
            assert_eq!(value("plate_number"), "170656", "{layout}");
            assert_eq!(value("registration_category"), "Private", "{layout}");
            assert_eq!(value("expiry_date"), "2027-01-31", "{layout}");
            assert_eq!(value("issue_date"), "2026-01-26", "{layout}");
            assert_eq!(value("document_number"), "", "{layout}");
            assert_eq!(value("chassis_vin"), "", "{layout}");
            assert_eq!(value("owner_name"), "", "{layout}");
            assert_ne!(value("plate_number"), "218878");
            assert_ne!(value("plate_number"), "6854201");
        }

        let pages = crate::import_parse::document_pages(
            &dummy_registration_receipt_pdf(),
            "application/pdf",
        )
        .expect("receipt text");
        let from_pdf = read_pages(
            &pages
                .iter()
                .map(|(number, text)| Page {
                    number: *number,
                    text: text.clone(),
                })
                .collect::<Vec<_>>(),
            Some("vehicle_registration"),
        );
        assert!(from_pdf.accepted, "{}", from_pdf.message);
        let pdf_value = |name: &str| {
            from_pdf
                .fields
                .iter()
                .find(|field| field.field == name)
                .map(|field| field.value.as_str())
                .unwrap_or("")
        };
        assert_eq!(pdf_value("plate_number"), "170656");
        assert_eq!(pdf_value("registration_category"), "Private");
        assert_eq!(pdf_value("expiry_date"), "2027-01-31");
        assert_eq!(pdf_value("issue_date"), "2026-01-26");

        let letter = read_pages(
            &[page(
                1,
                "Please renew the vehicle registration when the office opens.\n",
            )],
            Some("vehicle_registration"),
        );
        assert!(!letter.accepted);

        let ambiguous = read_pages(
            &[page(
                1,
                "Vehicle Registration Renewal Payment Receipt\nVehicle Number 170656\nRegistration Type PRIVATE\nValid Until 05/06/2027\n",
            )],
            Some("vehicle_registration"),
        );
        assert!(!ambiguous.accepted);

        let invoice = read_pages(
            &[page(1, "Tax invoice\nInvoice number: INV-9\nName: Zoom\n")],
            Some("vehicle_registration"),
        );
        assert!(!invoice.accepted);
        let cv = read_pages(
            &[page(
                1,
                "Curriculum Vitae\nName: Sara Ali\nWork experience\nEducation\n",
            )],
            Some("vehicle_registration"),
        );
        assert!(!cv.accepted);

        let photographed = "Ministry of Interior\nGeneral Directorate of Traffic\nVehicle Registration Renewal Payment Receipt\nPayment Authorization Code 218878\nTransaction Id 202600250002522201\nDate and Time 26/01/2026 6:03 PM\nPayment Amount BD 15.000\nIdentity Type Commercial Registration Number\nIdentity Number 6854201\nVehicle Renewal Payment Details\nTraffic\nValid Until Fees\n(BD)\n31/01/2027\n176056 PRIVATE 12-00 AM 15.000 23233883\n";
        let photo = read_pages(&[page(1, photographed)], Some("vehicle_registration"));
        assert!(photo.accepted, "{}", photo.message);
        let photo_value = |name: &str| {
            photo
                .fields
                .iter()
                .find(|field| field.field == name)
                .map(|field| field.value.as_str())
                .unwrap_or("")
        };
        assert_eq!(photo_value("plate_number"), "176056");
        assert_eq!(photo_value("registration_category"), "Private");
        assert_eq!(photo_value("expiry_date"), "2027-01-31");
        assert_eq!(photo_value("issue_date"), "2026-01-26");
        assert_eq!(photo_value("document_number"), "");

        let unreadable = "Vehicle Registration Renewal Payment Receipt\nVehicle | Registration | 5.4 acd = Transportation | Receipt\nNumber | Type Fees\n= @py\nae | SoinezT\n";
        let missed = read_pages(&[page(1, unreadable)], Some("vehicle_registration"));
        assert!(!missed.accepted);
    }

    #[test]
    fn a_motor_insurance_certificate_fills_the_policy_and_other_files_do_not() {
        let certificate = "Bahrain National Insurance\nCertificate of Motor Insurance\nPolicy number: MTP-2026-1188\nInsured: Zoom Transport\nPeriod of insurance\nFrom: 15/02/2026\nTo: 31/01/2027\nVehicle registration no: 176056\nChassis no: JTDBR32E720123456\nType of cover: Comprehensive\n";
        let reading = read_pages(&[page(1, certificate)], Some("vehicle_insurance"));
        assert!(reading.accepted, "{}", reading.message);
        assert_eq!(reading.kind, "vehicle_insurance");
        let value = |name: &str| {
            reading
                .fields
                .iter()
                .find(|field| field.field == name)
                .map(|field| field.value.as_str())
                .unwrap_or("")
        };
        assert_eq!(value("issuer_name"), "Bahrain National Insurance");
        assert_eq!(value("document_number"), "MTP-2026-1188");
        assert_eq!(value("issue_date"), "2026-02-15");
        assert_eq!(value("expiry_date"), "2027-01-31");
        assert_eq!(value("plate_number"), "176056");
        assert_eq!(value("chassis_vin"), "JTDBR32E720123456");
        assert_ne!(value("document_number"), "176056");

        let takaful = "Solidarity General Takaful\nMotor Takaful Certificate\nCertificate no: TK-44921\nCommencement date: 15/02/2026\nExpiry date: 14/02/2027\n";
        let solidarity = read_pages(&[page(1, takaful)], Some("vehicle_insurance"));
        assert!(solidarity.accepted, "{}", solidarity.message);
        let takaful_value = |name: &str| {
            solidarity
                .fields
                .iter()
                .find(|field| field.field == name)
                .map(|field| field.value.as_str())
                .unwrap_or("")
        };
        assert_eq!(takaful_value("issuer_name"), "Solidarity General Takaful");
        assert_eq!(takaful_value("document_number"), "TK-44921");
        assert_eq!(takaful_value("issue_date"), "2026-02-15");
        assert_eq!(takaful_value("expiry_date"), "2027-02-14");

        let gig = "GIG Gulf\nInsurance company: GIG Gulf\nCertificate of Insurance\nPolicy no: GG-100\nExpiry date: 2027-03-01\n";
        let custom = read_pages(&[page(1, gig)], Some("vehicle_insurance"));
        assert!(custom.accepted, "{}", custom.message);
        assert_eq!(
            custom
                .fields
                .iter()
                .find(|field| field.field == "issuer_name")
                .unwrap()
                .value,
            "GIG Gulf"
        );

        let thin = read_pages(
            &[page(
                1,
                "Certificate of Motor Insurance\nPolicy number: MTP-1\n",
            )],
            Some("vehicle_insurance"),
        );
        assert!(!thin.accepted);

        let receipt = read_pages(
            &[page(
                1,
                "Vehicle Registration Renewal Payment Receipt\nVehicle Number 176056\nValid Until 31/01/2027\n",
            )],
            Some("vehicle_insurance"),
        );
        assert!(!receipt.accepted);
        assert!(receipt.message.contains("vehicle registration"));

        let cv = read_pages(
            &[page(
                1,
                "Curriculum Vitae\nName: Sara Ali\nWork experience\nEducation\n",
            )],
            Some("vehicle_insurance"),
        );
        assert!(!cv.accepted);
        assert!(cv.message.contains("CV"));

        let invoice = read_pages(
            &[page(1, "Tax invoice\nInvoice number: INV-9\nName: Zoom\n")],
            Some("vehicle_insurance"),
        );
        assert!(!invoice.accepted);

        let pages =
            crate::import_parse::document_pages(&dummy_motor_insurance_pdf(), "application/pdf")
                .expect("insurance text");
        let from_pdf = read_pages(
            &pages
                .iter()
                .map(|(number, text)| Page {
                    number: *number,
                    text: text.clone(),
                })
                .collect::<Vec<_>>(),
            Some("vehicle_insurance"),
        );
        assert!(from_pdf.accepted, "{}", from_pdf.message);
        assert_eq!(
            from_pdf
                .fields
                .iter()
                .find(|field| field.field == "document_number")
                .unwrap()
                .value,
            "MTP-2026-1188"
        );
    }

    #[test]
    fn the_receipt_screenshot_is_read_after_it_is_enlarged() {
        let path = std::path::Path::new(
            r"C:\Users\DELL\.cursor\projects\c-Users-DELL-Desktop-zoom-erp-v2\assets\image-89f85b75-d19e-4b60-b519-547e31c7bb13.png",
        );
        if !path.is_file() {
            return;
        }
        let bytes = std::fs::read(path).expect("receipt image");
        let ocr = crate::import_parse::ocr_image(&bytes, "png").expect("ocr");
        let text = ocr
            .lines
            .iter()
            .map(|line| line.text.as_str())
            .collect::<Vec<_>>()
            .join("\n");
        let reading = read_pages(&[page(1, &text)], Some("vehicle_registration"));
        assert!(reading.accepted, "{}\n{text}", reading.message);
        let value = |name: &str| {
            reading
                .fields
                .iter()
                .find(|field| field.field == name)
                .map(|field| field.value.as_str())
                .unwrap_or("")
        };
        assert_eq!(value("plate_number"), "176056");
        assert_eq!(value("registration_category"), "Private");
        assert_eq!(value("expiry_date"), "2027-01-31");
        assert_ne!(value("plate_number"), "6854201");
        assert_ne!(value("plate_number"), "218878");
    }
}
