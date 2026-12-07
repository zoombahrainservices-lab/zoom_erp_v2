//! Several vehicle papers reviewed together before a form is filled.
//!
//! A registration and a matching policy can be combined. A staff document,
//! an unrelated invoice, or a paper for a different vehicle cannot. Nothing
//! here confirms a document or posts a journal.

use serde_json::{Value, json};

use crate::document_read::{self, Field, Page, Reading};

#[derive(Clone, Debug)]
pub struct BatchFile {
    pub name: String,
    pub pages: Vec<Page>,
    pub ocr: bool,
}

#[derive(Clone, Debug)]
pub struct ModelAssist {
    pub state: &'static str,
    pub model: String,
    pub json: Option<String>,
    pub document: &'static str,
}

struct Paper {
    file_name: String,
    pages: Vec<i32>,
    kind: &'static str,
    fields: Vec<Field>,
    ocr: bool,
    needed_model: bool,
    model_used: bool,
    plate: String,
    vin: String,
    fleet: Vec<(String, String)>,
    text: String,
}

pub fn review_vehicle_files(files: &[BatchFile], assist: &ModelAssist) -> Value {
    let mut papers = Vec::new();
    for file in files {
        papers.extend(papers_in(file, assist));
    }
    let anchor = papers
        .iter()
        .position(|paper| paper.kind == "vehicle_registration" && has_identifier(paper));
    let anchor_plate = anchor.map(|at| papers[at].plate.clone());
    let anchor_vin = anchor.map(|at| papers[at].vin.clone());
    let mut roles = vec!["contribute"; papers.len()];
    let mut messages = vec![String::new(); papers.len()];
    for index in 0..papers.len() {
        let kind = papers[index].kind;
        if let Some(message) = personal_message(kind) {
            roles[index] = "rejected";
            messages[index] = message.to_owned();
            continue;
        }
        if kind == "driving_licence" {
            roles[index] = "rejected";
            messages[index] =
                "This looks like a driving licence. It was left out of the vehicle record."
                    .to_owned();
            continue;
        }
        if kind == "invoice" || kind == "supplier_bill" {
            roles[index] = invoice_role(
                &papers[index].text,
                &papers[index].plate,
                &papers[index].vin,
                anchor_plate.as_deref().unwrap_or(""),
                anchor_vin.as_deref().unwrap_or(""),
                anchor.is_some(),
            );
            messages[index] = if roles[index] == "maintenance" {
                "This looks like a repair invoice for this vehicle. It can be attached as maintenance evidence. Registration and insurance were not changed.".to_owned()
            } else {
                "This looks like a sales invoice. It was left out of the vehicle record.".to_owned()
            };
            continue;
        }
        if papers[index].fleet.len() > 1 {
            roles[index] = "choose";
            messages[index] = "This policy lists more than one vehicle. Choose the matching vehicle before its fields are used.".to_owned();
            continue;
        }
        if !is_vehicle_kind(kind) {
            roles[index] = "review";
            messages[index] = needs_review_message(&papers[index], assist);
            continue;
        }
        if papers[index]
            .fields
            .iter()
            .all(|field| field.value.is_empty())
        {
            roles[index] = "review";
            messages[index] = needs_review_message(&papers[index], assist);
            continue;
        }
        let Some(anchor_at) = anchor else {
            if papers[index].plate.is_empty()
                && papers[index].vin.is_empty()
                && kind != "vehicle_registration"
            {
                roles[index] = "confirm";
                messages[index] = confirm_message(kind);
            }
            continue;
        };
        if index == anchor_at {
            continue;
        }
        match compare_ids(
            anchor_plate.as_deref().unwrap_or(""),
            anchor_vin.as_deref().unwrap_or(""),
            &papers[index].plate,
            &papers[index].vin,
        ) {
            Compare::Match => {}
            Compare::PlateChoice => {
                messages[index] =
                    "The chassis matches, but the plates differ. Choose which plate to keep."
                        .to_owned();
            }
            Compare::DifferentVehicle => {
                roles[index] = "held";
                messages[index] = "These documents may belong to different vehicles.".to_owned();
            }
            Compare::Unidentified => {
                roles[index] = "confirm";
                messages[index] = confirm_message(kind);
            }
        }
    }
    for index in 0..papers.len() {
        if messages[index].is_empty()
            && papers[index]
                .text
                .to_ascii_lowercase()
                .contains("could not separate")
        {
            messages[index] = "The page boundaries in this file are unclear. Check the source page of each value.".to_owned();
        }
    }
    let mut proposals = Vec::new();
    let mut conflicts = Vec::new();
    let mut seen: Vec<(&str, String, String, i32, String)> = Vec::new();
    let mut order: Vec<usize> = (0..papers.len()).collect();
    order.sort_by_key(|index| {
        if papers[*index].kind == "vehicle_registration" {
            0
        } else {
            1
        }
    });
    for index in order {
        let paper = &papers[index];
        if roles[index] != "contribute" && roles[index] != "choose" {
            continue;
        }
        if roles[index] == "choose" {
            continue;
        }
        for field in &paper.fields {
            let Some(name) = canonical(paper.kind, field.field) else {
                continue;
            };
            if field.value.is_empty() || field.needs_attention {
                continue;
            }
            if let Some(previous) = seen.iter().find(|item| item.0 == name) {
                if previous.1 != field.value {
                    conflicts.push(json!({
                        "field": name,
                        "options": [
                            {"value": previous.1, "file_name": previous.2, "page": previous.3, "kind": previous.4},
                            {"value": field.value, "file_name": paper.file_name, "page": field.source_page, "kind": paper.kind}
                        ]
                    }));
                }
                continue;
            }
            seen.push((
                name,
                field.value.clone(),
                paper.file_name.clone(),
                field.source_page,
                paper.kind.to_owned(),
            ));
            proposals.push(json!({
                "field": name,
                "value": field.value,
                "file_name": paper.file_name,
                "page": field.source_page,
                "kind": paper.kind
            }));
        }
    }
    proposals.retain(|item| {
        !conflicts
            .iter()
            .any(|conflict| conflict["field"] == item["field"])
    });
    let documents: Vec<Value> = papers
        .iter()
        .enumerate()
        .map(|(index, paper)| {
            let review = paper
                .fields
                .iter()
                .filter(|field| field.needs_attention || field.value.is_empty())
                .count();
            json!({
                "file_name": paper.file_name,
                "pages": paper.pages,
                "kind": paper.kind,
                "role": roles[index],
                "message": messages[index],
                "status": file_status(paper, assist, review),
            "accepted": roles[index] != "rejected"
                && roles[index] != "held"
                && roles[index] != "review"
                && (roles[index] == "maintenance" || paper_ready(paper)),
                "fields": paper.fields.iter().filter(|field| !field.value.is_empty()).map(|field| json!({
                    "field": canonical(paper.kind, field.field).unwrap_or(field.field),
                    "value": field.value,
                    "page": field.source_page,
                    "file_name": paper.file_name,
                    "kind": paper.kind
                })).collect::<Vec<_>>(),
                "choices": paper.fleet.iter().map(|(plate, vin)| json!({
                    "plate": plate,
                    "chassis_vin": vin
                })).collect::<Vec<_>>()
            })
        })
        .collect();
    json!({
        "service": {
            "state": assist.state,
            "model": assist.model,
            "detail": service_detail(assist)
        },
        "documents": documents,
        "proposals": proposals,
        "conflicts": conflicts
    })
}

fn papers_in(file: &BatchFile, assist: &ModelAssist) -> Vec<Paper> {
    let mut grouped: Vec<Paper> = Vec::new();
    for page in &file.pages {
        let (reading, needed, used) = read_page(page, assist);
        let kind = reading.kind;
        if let Some(last) = grouped.last_mut() {
            if last.kind == kind && last.file_name == file.name {
                last.pages.push(page.number);
                last.fields.extend(reading.fields);
                last.text.push('\n');
                last.text.push_str(&page.text);
                last.needed_model |= needed;
                last.model_used |= used;
                continue;
            }
        }
        grouped.push(Paper {
            file_name: file.name.clone(),
            pages: vec![page.number],
            kind,
            fields: reading.fields,
            ocr: file.ocr,
            needed_model: needed,
            model_used: used,
            plate: String::new(),
            vin: String::new(),
            fleet: Vec::new(),
            text: page.text.clone(),
        });
    }
    let joined = file
        .pages
        .iter()
        .map(|page| page.text.as_str())
        .collect::<Vec<_>>()
        .join("\n");
    if let Some(name) = document_read::insurer_on(&joined) {
        for paper in &mut grouped {
            if paper.kind == "vehicle_insurance"
                && field_value(&paper.fields, "issuer_name").is_empty()
            {
                paper.fields.push(document_read::Field {
                    field: "issuer_name",
                    value: name.to_owned(),
                    source_page: paper.pages.first().copied().unwrap_or(1),
                    needs_attention: false,
                    evidence: name.to_owned(),
                });
            }
        }
    }
    for paper in &mut grouped {
        paper.plate = field_value(&paper.fields, "plate_number");
        paper.vin = field_value(&paper.fields, "chassis_vin");
        paper.fleet = fleet_entries(&paper.text);
        if paper.fleet.len() > 1 {
            continue;
        }
        if paper.plate.is_empty() {
            if let Some((plate, _)) = paper.fleet.first() {
                paper.plate = plate.clone();
            }
        }
        if paper.vin.is_empty() {
            if let Some((_, vin)) = paper.fleet.first() {
                paper.vin = vin.clone();
            }
        }
    }
    grouped
}

fn read_page(page: &Page, assist: &ModelAssist) -> (Reading, bool, bool) {
    let mut reading = document_read::read_pages(std::slice::from_ref(page), None);
    let unclear = reading.kind == "unknown" || !reading.accepted;
    if !unclear {
        return (reading, false, false);
    }
    let Some(json) = assist.json.as_deref() else {
        return (reading, true, false);
    };
    if assist.state != "ready" {
        return (reading, true, false);
    }
    document_read::apply_model(&mut reading, std::slice::from_ref(page), json);
    let recognized =
        reading.kind != "unknown" || reading.fields.iter().any(|field| !field.value.is_empty());
    (reading, true, recognized)
}

fn field_value(fields: &[Field], name: &str) -> String {
    fields
        .iter()
        .find(|field| field.field == name && !field.value.is_empty() && !field.needs_attention)
        .map(|field| field.value.clone())
        .unwrap_or_default()
}

fn fleet_entries(text: &str) -> Vec<(String, String)> {
    let mut found: Vec<(String, String)> = Vec::new();
    for line in text.lines() {
        let lower = line.to_ascii_lowercase();
        if !(lower.contains("plate")
            || lower.contains("registration")
            || lower.contains("chassis")
            || lower.contains("vin"))
        {
            continue;
        }
        let mut plate = String::new();
        let mut vin = String::new();
        for token in line.split_whitespace() {
            let cleaned = token.trim_matches(|character: char| {
                matches!(character, ':' | ',' | ';' | '.' | '(' | ')' | '#')
            });
            if is_vin(cleaned) {
                vin = cleaned.to_ascii_uppercase();
            } else if is_plate_token(cleaned) && plate.is_empty() {
                plate = cleaned.to_owned();
            }
        }
        if plate.is_empty() && vin.is_empty() {
            continue;
        }
        found.push((plate, vin));
    }
    let distinct = |index: usize| {
        let mut values = found
            .iter()
            .map(|row| norm(if index == 0 { &row.0 } else { &row.1 }))
            .filter(|value| !value.is_empty())
            .collect::<Vec<_>>();
        values.sort();
        values.dedup();
        values.len()
    };
    if distinct(0) <= 1 && distinct(1) <= 1 {
        let plate = found
            .iter()
            .find(|(plate, _)| !plate.is_empty())
            .map(|(plate, _)| plate.clone())
            .unwrap_or_default();
        let vin = found
            .iter()
            .find(|(_, vin)| !vin.is_empty())
            .map(|(_, vin)| vin.clone())
            .unwrap_or_default();
        if plate.is_empty() && vin.is_empty() {
            Vec::new()
        } else {
            vec![(plate, vin)]
        }
    } else {
        found
    }
}

fn is_vin(token: &str) -> bool {
    let vin = token.to_ascii_uppercase();
    vin.len() == 17
        && vin.chars().all(
            |character| matches!(character, 'A'..='H' | 'J'..='N' | 'P' | 'R'..='Z' | '0'..='9'),
        )
}

fn is_plate_token(token: &str) -> bool {
    let digits = token
        .chars()
        .filter(|character| character.is_ascii_digit())
        .count();
    digits >= 1
        && digits <= 8
        && token
            .chars()
            .all(|character| character.is_ascii_alphanumeric())
        && !is_vin(token)
        && token
            .parse::<i32>()
            .ok()
            .is_none_or(|year| !(1900..=2100).contains(&year))
}

fn norm(value: &str) -> String {
    value
        .chars()
        .filter(|character| character.is_ascii_alphanumeric())
        .collect::<String>()
        .to_ascii_uppercase()
}

enum Compare {
    Match,
    PlateChoice,
    DifferentVehicle,
    Unidentified,
}

fn compare_ids(
    anchor_plate: &str,
    anchor_vin: &str,
    other_plate: &str,
    other_vin: &str,
) -> Compare {
    if other_plate.is_empty() && other_vin.is_empty() {
        return Compare::Unidentified;
    }
    let plates = !anchor_plate.is_empty() && !other_plate.is_empty();
    let vins = !anchor_vin.is_empty() && !other_vin.is_empty();
    let same_plate = norm(anchor_plate) == norm(other_plate);
    let same_vin = norm(anchor_vin) == norm(other_vin);
    if plates && same_plate && vins && !same_vin {
        return Compare::DifferentVehicle;
    }
    if vins && !same_vin {
        return Compare::DifferentVehicle;
    }
    if plates && !same_plate && !(vins && same_vin) {
        return Compare::DifferentVehicle;
    }
    if vins && same_vin && plates && !same_plate {
        return Compare::PlateChoice;
    }
    Compare::Match
}

fn has_identifier(paper: &Paper) -> bool {
    !paper.plate.is_empty() || !paper.vin.is_empty()
}

fn is_vehicle_kind(kind: &str) -> bool {
    matches!(
        kind,
        "vehicle_registration" | "vehicle_insurance" | "vehicle_inspection"
    )
}

fn needs_review_message(paper: &Paper, assist: &ModelAssist) -> String {
    let letters = paper
        .text
        .chars()
        .filter(|character| character.is_alphanumeric())
        .count();
    if letters < 12 {
        return "Unreadable scan. The page did not produce enough text. Nothing was copied."
            .to_owned();
    }
    if assist.document == "not_needed" {
        return "Needs review. The printed fields were not clear enough to copy. Nothing was copied."
            .to_owned();
    }
    if paper.needed_model && (assist.document == "timed_out" || assist.state == "timed_out") {
        return "Needs review. The local model did not answer in time, so nothing was copied."
            .to_owned();
    }
    if paper.needed_model && assist.document == "unavailable" {
        return "Needs review. The local model did not return a usable reading. Nothing was copied."
            .to_owned();
    }
    if paper.model_used || (paper.needed_model && assist.document == "ready") {
        return "Needs review. The local model read this page and the evidence was not enough to copy its fields. Nothing was copied.".to_owned();
    }
    if paper.needed_model && assist.state != "ready" {
        return "Needs review. The rules could not identify this page and the local model was not available. Nothing was copied.".to_owned();
    }
    if paper.needed_model {
        return "Needs review. The local model did not return enough evidence from this page. Nothing was copied.".to_owned();
    }
    "Needs review. The printed fields were not clear enough to copy. Nothing was copied.".to_owned()
}

pub fn failed_read_status(message: &str) -> &'static str {
    let lower = message.to_ascii_lowercase();
    if lower.contains("use a pdf") || lower.contains("program") || lower.contains("damaged") {
        "Unsupported format"
    } else if lower.contains("no text")
        || lower.contains("text layer")
        || lower.contains("unreadable")
        || lower.contains("tesseract")
        || lower.contains("poppler")
    {
        "Unreadable scan"
    } else {
        "Needs attention"
    }
}

fn personal_message(kind: &str) -> Option<&'static str> {
    match kind {
        "cv" => Some("This looks like a staff CV. It was left out of the vehicle record."),
        "cpr" => Some("This looks like a CPR card. It was left out of the vehicle record."),
        "passport" => Some("This looks like a passport. It was left out of the vehicle record."),
        "residence_permit" => {
            Some("This looks like a residence permit. It was left out of the vehicle record.")
        }
        "lmra_work_permit" => {
            Some("This looks like a work permit. It was left out of the vehicle record.")
        }
        "staff_contract" => {
            Some("This looks like a staff contract. It was left out of the vehicle record.")
        }
        _ => None,
    }
}

fn confirm_message(kind: &str) -> String {
    if kind == "vehicle_inspection" {
        "This inspection certificate has no plate or chassis. Does it belong to this vehicle?"
            .to_owned()
    } else {
        "This policy has no plate or chassis. Does it belong to this vehicle?".to_owned()
    }
}

fn invoice_role(
    text: &str,
    plate: &str,
    vin: &str,
    anchor_plate: &str,
    anchor_vin: &str,
    has_anchor: bool,
) -> &'static str {
    let lower = text.to_ascii_lowercase();
    let repair = lower.contains("repair")
        || lower.contains("garage")
        || lower.contains("workshop")
        || lower.contains("labour")
        || lower.contains("labor")
        || lower.contains("service");
    if !repair || (plate.is_empty() && vin.is_empty()) {
        return "rejected";
    }
    if has_anchor {
        let plate_ok = !plate.is_empty() && norm(plate) == norm(anchor_plate);
        let vin_ok = !vin.is_empty() && norm(vin) == norm(anchor_vin);
        if plate_ok || vin_ok {
            return "maintenance";
        }
        return "rejected";
    }
    "maintenance"
}

fn paper_ready(paper: &Paper) -> bool {
    let has = |name: &str| {
        paper
            .fields
            .iter()
            .any(|field| field.field == name && !field.value.is_empty() && !field.needs_attention)
    };
    match paper.kind {
        "vehicle_registration" => {
            (has("plate_number") || has("document_number"))
                && (has("chassis_vin") || has("expiry_date"))
        }
        "vehicle_insurance" => has("document_number") && has("expiry_date"),
        "vehicle_inspection" => has("document_number") || has("issue_date"),
        _ => false,
    }
}

fn canonical(kind: &str, field: &str) -> Option<&'static str> {
    match (kind, field) {
        ("vehicle_registration", "plate_number") => Some("plate_number"),
        ("vehicle_registration", "document_number") => Some("registration_number"),
        ("vehicle_registration", "chassis_vin") => Some("chassis_vin"),
        ("vehicle_registration", "owner_name") => Some("registered_owner"),
        ("vehicle_registration", "make") => Some("make"),
        ("vehicle_registration", "model") => Some("model"),
        ("vehicle_registration", "manufacture_year") => Some("manufacture_year"),
        ("vehicle_registration", "registration_category") => Some("registration_category"),
        ("vehicle_registration", "issue_date") => Some("registration_issue"),
        ("vehicle_registration", "expiry_date") => Some("registration_expiry"),
        ("vehicle_insurance", "issuer_name") => Some("insurer"),
        ("vehicle_insurance", "document_number") => Some("policy_number"),
        ("vehicle_insurance", "issue_date") => Some("insurance_issue"),
        ("vehicle_insurance", "expiry_date") => Some("insurance_expiry"),
        ("vehicle_insurance", "insured_party") => Some("insured_party"),
        ("vehicle_insurance", "plate_number") => Some("plate_number"),
        ("vehicle_insurance", "chassis_vin") => Some("chassis_vin"),
        ("vehicle_insurance", "make") => Some("make"),
        ("vehicle_insurance", "model") => Some("model"),
        ("vehicle_insurance", "manufacture_year") => Some("manufacture_year"),
        ("vehicle_insurance", "registration_category") => Some("registration_category"),
        ("vehicle_inspection", "document_number") => Some("inspection_certificate"),
        ("vehicle_inspection", "issue_date") => Some("inspection_date"),
        ("vehicle_inspection", "expiry_date") => Some("inspection_due"),
        ("vehicle_inspection", "inspection_result") => Some("inspection_result"),
        ("vehicle_inspection", "plate_number") => Some("plate_number"),
        ("vehicle_inspection", "chassis_vin") => Some("chassis_vin"),
        ("vehicle_inspection", "make") => Some("make"),
        ("vehicle_inspection", "model") => Some("model"),
        ("vehicle_inspection", "manufacture_year") => Some("manufacture_year"),
        ("vehicle_inspection", "registration_category") => Some("registration_category"),
        _ => None,
    }
}

fn file_status(paper: &Paper, assist: &ModelAssist, review: usize) -> String {
    let head = if paper.ocr {
        "OCR completed"
    } else {
        "PDF text read"
    };
    let pending = if review == 0 {
        "Review the file".to_owned()
    } else {
        format!("Review {review} fields")
    };
    if assist.document == "not_needed" {
        return format!("{head} · AI not needed");
    }
    if paper.model_used || (paper.needed_model && assist.document == "ready") {
        return format!("{head} · Local AI used");
    }
    if paper.needed_model && assist.document == "timed_out" {
        return format!("{head} · AI timed out · {pending}");
    }
    if paper.needed_model {
        return format!("{head} · AI unavailable · {pending}");
    }
    format!("{head} · AI not needed")
}

fn service_detail(assist: &ModelAssist) -> String {
    match assist.state {
        "ready" => format!("Local AI ready. Model {} answered a check.", assist.model),
        "timed_out" => format!(
            "Local AI timed out. Model {} did not answer in time.",
            assist.model
        ),
        _ => "Local AI unavailable. No model answered a check on this computer.".to_owned(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn file(name: &str, pages: Vec<(&str, i32)>) -> BatchFile {
        BatchFile {
            name: name.to_owned(),
            pages: pages
                .into_iter()
                .map(|(text, number)| Page {
                    number,
                    text: text.to_owned(),
                })
                .collect(),
            ocr: false,
        }
    }

    fn assist_off() -> ModelAssist {
        ModelAssist {
            state: "unavailable",
            model: String::new(),
            json: None,
            document: "unavailable",
        }
    }

    fn value_of(review: &Value, field: &str) -> String {
        review["proposals"]
            .as_array()
            .unwrap()
            .iter()
            .find(|item| item["field"] == field)
            .map(|item| item["value"].as_str().unwrap_or("").to_owned())
            .unwrap_or_default()
    }

    fn registration() -> &'static str {
        "Kingdom of Bahrain\nVehicle Licence\nOwnership card\nPlate: 001234\nRegistration number: VL-2026-0042\nChassis / VIN: JTDBR32E720123456\nMake: Toyota\nModel: Hilux\nYear: 2022\nRegistration category: Private\nIssue date: 2026-01-15\nExpiry date: 2027-01-14\nRegistered owner: Zoom Transport\n"
    }

    fn insurance() -> &'static str {
        "Bahrain National Insurance\nCertificate of Motor Insurance\nPolicy number: MTP-2026-1188\nName of insured: Zoom Transport\nFrom: 15/02/2026\nTo: 31/01/2027\nVehicle registration no: 001234\nChassis no: JTDBR32E720123456\n"
    }

    #[test]
    fn registration_and_insurance_merge_in_either_order_and_keep_both_expiries() {
        for order in [
            vec![
                file("registration.pdf", vec![(registration(), 1)]),
                file("policy.pdf", vec![(insurance(), 1)]),
            ],
            vec![
                file("policy.pdf", vec![(insurance(), 1)]),
                file("registration.pdf", vec![(registration(), 1)]),
            ],
        ] {
            let review = review_vehicle_files(&order, &assist_off());
            assert_eq!(value_of(&review, "plate_number"), "001234");
            assert_eq!(value_of(&review, "registration_number"), "VL-2026-0042");
            assert_eq!(value_of(&review, "chassis_vin"), "JTDBR32E720123456");
            assert_eq!(value_of(&review, "registered_owner"), "Zoom Transport");
            assert_eq!(value_of(&review, "registration_expiry"), "2027-01-14");
            assert_eq!(value_of(&review, "policy_number"), "MTP-2026-1188");
            assert_eq!(value_of(&review, "insurer"), "Bahrain National Insurance");
            assert_eq!(value_of(&review, "insured_party"), "Zoom Transport");
            assert_eq!(value_of(&review, "insurance_expiry"), "2027-01-31");
            assert_ne!(
                value_of(&review, "registration_expiry"),
                value_of(&review, "insurance_expiry")
            );
            let registration_page = review["proposals"]
                .as_array()
                .unwrap()
                .iter()
                .find(|item| item["field"] == "registration_expiry")
                .unwrap();
            assert_eq!(registration_page["file_name"], "registration.pdf");
            assert_eq!(registration_page["page"], 1);
            assert!(
                review["documents"][0]["status"]
                    .as_str()
                    .unwrap()
                    .contains("AI not needed")
            );
        }
    }

    #[test]
    fn the_same_plate_with_a_different_chassis_is_not_merged() {
        let other = "Bahrain National Insurance\nCertificate of Motor Insurance\nPolicy number: MTP-9\nFrom: 15/02/2026\nTo: 31/01/2027\nVehicle registration no: 001234\nChassis no: 1HGBH41JXMN109186\n";
        let review = review_vehicle_files(
            &[
                file("registration.pdf", vec![(registration(), 1)]),
                file("other-policy.pdf", vec![(other, 1)]),
            ],
            &assist_off(),
        );
        let held = review["documents"]
            .as_array()
            .unwrap()
            .iter()
            .find(|item| item["file_name"] == "other-policy.pdf")
            .unwrap();
        assert_eq!(held["role"], "held");
        assert_eq!(
            held["message"],
            "These documents may belong to different vehicles."
        );
        assert_eq!(value_of(&review, "policy_number"), "");
        assert_eq!(value_of(&review, "plate_number"), "001234");
    }

    #[test]
    fn an_unrelated_file_stays_out_and_a_blank_scan_is_not_called_unrecognised() {
        let review = review_vehicle_files(
            &[
                file("registration.pdf", vec![(registration(), 1)]),
                file(
                    "agenda.pdf",
                    vec![("Office catering agenda for the staff meeting next week.", 1)],
                ),
                BatchFile {
                    name: "scan.pdf".to_owned(),
                    pages: vec![Page {
                        number: 1,
                        text: "xx".to_owned(),
                    }],
                    ocr: true,
                },
            ],
            &assist_off(),
        );
        assert_eq!(value_of(&review, "plate_number"), "001234");
        assert_eq!(value_of(&review, "registration_expiry"), "2027-01-14");
        let agenda = review["documents"]
            .as_array()
            .unwrap()
            .iter()
            .find(|item| item["file_name"] == "agenda.pdf")
            .unwrap();
        assert_eq!(agenda["role"], "review");
        assert_eq!(agenda["accepted"], false);
        assert!(
            agenda["message"]
                .as_str()
                .unwrap()
                .starts_with("Needs review.")
        );
        let scan = review["documents"]
            .as_array()
            .unwrap()
            .iter()
            .find(|item| item["file_name"] == "scan.pdf")
            .unwrap();
        assert_eq!(
            scan["message"],
            "Unreadable scan. The page did not produce enough text. Nothing was copied."
        );
        assert_eq!(
            failed_read_status(
                "This PDF has no text layer Zoom can read on this computer. Nothing was guessed and the file was not sent out."
            ),
            "Unreadable scan"
        );
        assert_eq!(
            failed_read_status("Use a PDF, JPEG, or PNG. The file stays on this computer."),
            "Unsupported format"
        );
        assert_eq!(
            failed_read_status("These documents may belong to different vehicles."),
            "Needs attention"
        );
    }

    #[test]
    fn a_policy_without_a_vehicle_identifier_asks_before_it_is_used() {
        let bare = "Bahrain National Insurance\nCertificate of Motor Insurance\nPolicy number: MTP-1\nName of insured: Zoom Transport\nExpiry date: 2027-01-31\n";
        let review = review_vehicle_files(
            &[
                file("registration.pdf", vec![(registration(), 1)]),
                file("bare-policy.pdf", vec![(bare, 1)]),
            ],
            &assist_off(),
        );
        let policy = review["documents"]
            .as_array()
            .unwrap()
            .iter()
            .find(|item| item["file_name"] == "bare-policy.pdf")
            .unwrap();
        assert_eq!(policy["role"], "confirm");
        assert!(
            policy["message"]
                .as_str()
                .unwrap()
                .contains("no plate or chassis")
        );
        assert_eq!(value_of(&review, "policy_number"), "");
        assert!(
            policy["fields"]
                .as_array()
                .unwrap()
                .iter()
                .any(|field| field["field"] == "policy_number" && field["value"] == "MTP-1")
        );
    }

    #[test]
    fn a_fleet_policy_requires_a_vehicle_choice() {
        let fleet = "Bahrain National Insurance\nCertificate of Motor Insurance\nPolicy number: FLT-1\nExpiry date: 2027-01-31\nSchedule of vehicles\nPlate: 001234 Chassis: JTDBR32E720123456\nPlate: 222222 Chassis: 1HGBH41JXMN109186\n";
        let review = review_vehicle_files(&[file("fleet.pdf", vec![(fleet, 1)])], &assist_off());
        let policy = &review["documents"][0];
        assert_eq!(policy["role"], "choose");
        assert_eq!(policy["choices"].as_array().unwrap().len(), 2);
        assert_eq!(value_of(&review, "policy_number"), "");
    }

    #[test]
    fn a_two_page_pdf_assigns_each_value_to_its_page() {
        let bytes = crate::document_read::dummy_registration_and_insurance_pdf();
        let pages = crate::import_parse::document_pages(&bytes, "application/pdf").unwrap();
        assert_eq!(pages.len(), 2);
        let review = review_vehicle_files(
            &[BatchFile {
                name: "both.pdf".to_owned(),
                pages: pages
                    .into_iter()
                    .map(|(number, text)| Page { number, text })
                    .collect(),
                ocr: false,
            }],
            &assist_off(),
        );
        assert_eq!(value_of(&review, "registration_expiry"), "2027-01-14");
        assert_eq!(value_of(&review, "insurance_expiry"), "2027-01-31");
        let policy = review["proposals"]
            .as_array()
            .unwrap()
            .iter()
            .find(|item| item["field"] == "policy_number")
            .unwrap();
        assert_eq!(policy["page"], 2);
        assert_eq!(policy["file_name"], "both.pdf");
    }

    #[test]
    fn unclear_page_boundaries_are_reported() {
        let review = review_vehicle_files(
            &[file(
                "joined.pdf",
                vec![(
                    "Vehicle Licence\nOwnership card\nPlate: 001234\nExpiry date: 2027-01-14\nZoom could not separate these 2 pages cleanly.",
                    1,
                )],
            )],
            &assist_off(),
        );
        assert_eq!(
            review["documents"][0]["message"],
            "The page boundaries in this file are unclear. Check the source page of each value."
        );
    }

    #[test]
    fn a_combined_pdf_keeps_the_page_of_each_value() {
        let review = review_vehicle_files(
            &[file(
                "both.pdf",
                vec![(registration(), 1), (insurance(), 2)],
            )],
            &assist_off(),
        );
        let plate = review["proposals"]
            .as_array()
            .unwrap()
            .iter()
            .find(|item| item["field"] == "plate_number")
            .unwrap();
        let policy = review["proposals"]
            .as_array()
            .unwrap()
            .iter()
            .find(|item| item["field"] == "policy_number")
            .unwrap();
        assert_eq!(plate["page"], 1);
        assert_eq!(policy["page"], 2);
        assert_eq!(plate["file_name"], "both.pdf");
        assert_eq!(policy["file_name"], "both.pdf");
    }

    #[test]
    fn personal_documents_and_an_unrelated_invoice_stay_out() {
        let cv = "Curriculum Vitae\nName: Sara Ali\nWork experience\nEducation\n";
        let cpr = "Identity card\nCPR No: 001234567\nName: Sara Ali\n";
        let passport = "Passport\nPassport No: P1234567\nName: Sara Ali\n";
        let invoice = "Tax invoice\nInvoice number: INV-9\nName: Zoom Trading\n";
        let review = review_vehicle_files(
            &[
                file("registration.pdf", vec![(registration(), 1)]),
                file("registration.pdf", vec![(cv, 1)]),
                file("cpr.png", vec![(cpr, 1)]),
                file("passport.pdf", vec![(passport, 1)]),
                file("invoice.pdf", vec![(invoice, 1)]),
            ],
            &assist_off(),
        );
        let message = |name: &str| {
            review["documents"]
                .as_array()
                .unwrap()
                .iter()
                .find(|item| item["file_name"] == name && item["role"] == "rejected")
                .unwrap()["message"]
                .as_str()
                .unwrap()
                .to_owned()
        };
        assert_eq!(
            message("registration.pdf"),
            "This looks like a staff CV. It was left out of the vehicle record."
        );
        assert!(message("cpr.png").contains("CPR"));
        assert!(message("passport.pdf").contains("passport"));
        assert!(message("invoice.pdf").contains("sales invoice"));
        assert_eq!(value_of(&review, "plate_number"), "001234");
        assert_eq!(value_of(&review, "policy_number"), "");
    }

    #[test]
    fn a_garage_invoice_that_names_the_vehicle_is_maintenance_only() {
        let bill = "Tax invoice\nGarage repair\nLabour\nPlate: 001234\nInvoice number: GR-4\n";
        let review = review_vehicle_files(
            &[
                file("registration.pdf", vec![(registration(), 1)]),
                file("garage.pdf", vec![(bill, 1)]),
            ],
            &assist_off(),
        );
        let garage = review["documents"]
            .as_array()
            .unwrap()
            .iter()
            .find(|item| item["file_name"] == "garage.pdf")
            .unwrap();
        assert_eq!(garage["role"], "maintenance");
        assert_eq!(value_of(&review, "registration_expiry"), "2027-01-14");
        assert_eq!(value_of(&review, "policy_number"), "");
    }

    #[test]
    fn an_inspection_certificate_fills_its_own_dates_and_not_a_guessed_result() {
        let passed = "Vehicle test certificate\nCertificate no: IN-77\nInspection date: 2026-03-01\nNext inspection: 2027-03-01\nResult: Passed\nPlate: 001234\nChassis: JTDBR32E720123456\n";
        let review = review_vehicle_files(
            &[
                file("registration.pdf", vec![(registration(), 1)]),
                file("inspection.pdf", vec![(passed, 1)]),
            ],
            &assist_off(),
        );
        assert_eq!(value_of(&review, "inspection_certificate"), "IN-77");
        assert_eq!(value_of(&review, "inspection_date"), "2026-03-01");
        assert_eq!(value_of(&review, "inspection_due"), "2027-03-01");
        assert_eq!(value_of(&review, "inspection_result"), "passed");
        assert_ne!(
            value_of(&review, "inspection_due"),
            value_of(&review, "registration_expiry")
        );
        let silent = "Vehicle test certificate\nCertificate no: IN-78\nInspection date: 2026-04-01\nPlate: 001234\n";
        let quiet =
            review_vehicle_files(&[file("inspection.pdf", vec![(silent, 1)])], &assist_off());
        assert_eq!(value_of(&quiet, "inspection_result"), "");
    }

    #[test]
    fn a_photographed_insurance_page_is_read_by_ocr() {
        let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../desktop/samples/dummy-motor-insurance.png");
        let bytes = std::fs::read(&path).expect("the photographed insurance sample is missing");
        let pages = crate::import_parse::document_pages(&bytes, "image/png")
            .expect("ocr should read the photographed insurance page");
        let ocr_text = pages
            .iter()
            .map(|(_, text)| text.as_str())
            .collect::<Vec<_>>()
            .join("\n");
        let review = review_vehicle_files(
            &[BatchFile {
                name: "dummy-motor-insurance.png".to_owned(),
                pages: pages
                    .into_iter()
                    .map(|(number, text)| Page { number, text })
                    .collect(),
                ocr: true,
            }],
            &assist_off(),
        );
        let status = review["documents"][0]["status"].as_str().unwrap();
        assert!(status.starts_with("OCR completed"), "status was {status}");
        assert_eq!(
            value_of(&review, "policy_number"),
            "MTP-2026-1188",
            "{ocr_text}"
        );
        assert_eq!(
            value_of(&review, "insurance_expiry"),
            "2027-01-31",
            "{ocr_text}"
        );
        assert_eq!(value_of(&review, "plate_number"), "001234", "{ocr_text}");
        assert_eq!(
            value_of(&review, "chassis_vin"),
            "JTDBR32E720123456",
            "{ocr_text}"
        );
    }

    #[test]
    fn the_local_model_probe_uses_a_real_answer() {
        let probe = crate::import_analyze::probe_local_model();
        eprintln!(
            "LIVE_MODEL state={} model={} probe_inference={}",
            probe.state, probe.model, probe.inference
        );
        let excerpt = "Please file this vehicle paper.\nPlate: 001234\n";
        let (document_state, json, document_inference) = if probe.state == "ready" {
            match crate::import_analyze::vehicle_model_json(&probe.model, excerpt) {
                Ok(json) => {
                    eprintln!("LIVE_MODEL_JSON {json}");
                    ("ready", Some(json), true)
                }
                Err(error) => {
                    eprintln!("LIVE_MODEL_DOCUMENT {error}");
                    (error, None, false)
                }
            }
        } else {
            (probe.state, None, false)
        };
        let review = review_vehicle_files(
            &[file("ambiguous-plate.txt", vec![(excerpt, 1)])],
            &ModelAssist {
                state: if document_inference {
                    "ready"
                } else {
                    probe.state
                },
                model: probe.model.clone(),
                json,
                document: document_state,
            },
        );
        let accepted = review["documents"][0]["fields"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|field| field["value"].as_str().unwrap_or("").trim() != "")
            .map(|field| {
                format!(
                    "{}={} page={}",
                    field["field"].as_str().unwrap_or(""),
                    field["value"].as_str().unwrap_or(""),
                    field["page"].as_i64().unwrap_or(0)
                )
            })
            .collect::<Vec<_>>()
            .join(", ");
        eprintln!(
            "LIVE_ACCEPTED model={} inference={} fields={}",
            probe.model,
            document_inference,
            if accepted.is_empty() {
                "(none)"
            } else {
                &accepted
            }
        );
        match probe.state {
            "ready" => {
                assert!(probe.inference);
                assert!(!probe.model.is_empty());
            }
            "unavailable" | "timed_out" => assert!(!probe.inference),
            other => panic!("unexpected model state {other}"),
        }
    }

    #[test]
    fn the_local_model_is_used_only_when_it_answers_and_the_outage_keeps_the_text_read() {
        // The page supports the model's proposed kind, but lacks the heading
        // that would let the rules recognize it without the model.
        let unclear = "Registration paperwork\nPlate: 001234\n";
        let ready = ModelAssist {
            state: "ready",
            model: "test-small".to_owned(),
            json: Some(
                r#"{"kind":"vehicle_registration","evidence":"Registration paperwork","fields":[{"field":"plate_number","value":"001234","evidence":"Plate: 001234","page":1}]}"#
                    .to_owned(),
            ),
            document: "ready",
        };
        let helped = review_vehicle_files(&[file("note.pdf", vec![(unclear, 1)])], &ready);
        assert_eq!(value_of(&helped, "plate_number"), "001234");
        assert!(
            helped["documents"][0]["status"]
                .as_str()
                .unwrap()
                .contains("Local AI used")
        );
        assert_eq!(helped["service"]["model"], "test-small");
        let down = ModelAssist {
            state: "unavailable",
            model: String::new(),
            json: None,
            document: "unavailable",
        };
        let offline = review_vehicle_files(&[file("note.pdf", vec![(unclear, 1)])], &down);
        assert_eq!(value_of(&offline, "plate_number"), "");
        assert!(
            offline["documents"][0]["status"]
                .as_str()
                .unwrap()
                .contains("AI unavailable")
        );
        let slow = ModelAssist {
            state: "timed_out",
            model: "test-small".to_owned(),
            json: None,
            document: "timed_out",
        };
        let timed = review_vehicle_files(&[file("note.pdf", vec![(unclear, 1)])], &slow);
        assert!(
            timed["documents"][0]["status"]
                .as_str()
                .unwrap()
                .contains("AI timed out")
        );
        assert_eq!(value_of(&timed, "plate_number"), "");
    }

    #[test]
    fn a_textless_scanned_pdf_is_read_by_ocr() {
        let path = std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .join("../desktop/samples/dummy-scanned-registration.pdf");
        let bytes = std::fs::read(&path).expect("scanned pdf fixture");
        let content_at = bytes
            .windows(6)
            .position(|window| window == b"stream")
            .expect("content stream");
        let content_end = bytes
            .windows(9)
            .position(|window| window == b"endstream")
            .expect("content end");
        let content = &bytes[content_at + 6..content_end];
        assert!(
            !content.windows(2).any(|window| window == b"Tj"),
            "the page content stream must not draw text"
        );
        assert!(content.windows(2).any(|window| window == b"Do"));
        let pages = crate::import_parse::document_pages(&bytes, "application/pdf")
            .unwrap_or_else(|error| panic!("SCANNED_PDF {error}"));
        let text = pages
            .iter()
            .map(|(_, text)| text.as_str())
            .collect::<Vec<_>>()
            .join("\n");
        eprintln!("SCANNED_OCR {text}");
        let review = review_vehicle_files(
            &[BatchFile {
                name: "dummy-scanned-registration.pdf".to_owned(),
                pages: pages
                    .into_iter()
                    .map(|(number, text)| Page { number, text })
                    .collect(),
                ocr: true,
            }],
            &assist_off(),
        );
        let status = review["documents"][0]["status"].as_str().unwrap();
        eprintln!("SCANNED_STATUS {status}");
        assert!(status.starts_with("OCR completed"), "{status}");
        assert_eq!(value_of(&review, "plate_number"), "001234", "{text}");
    }
}
