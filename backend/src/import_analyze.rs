//! Workbook recognition. This module proposes a mapping and joins related
//! worksheets. It does not create or post accounting records.

use std::collections::{BTreeMap, BTreeSet, HashSet};
use std::io::{ErrorKind, Read, Write};

use rust_decimal::Decimal;
use std::net::{SocketAddr, TcpStream};
use std::time::Duration;

use serde::Serialize;
use serde_json::{Map, Value};

use crate::import_parse::{
    self, ColumnMap, DateOrder, MapOptions, PreparedDocument, Sheet, SourceRow, Suggestion,
    suggest_mapping,
};

#[derive(Debug, Clone, Serialize)]
pub struct SheetPlan {
    pub name: String,
    pub role: String,
    pub header_row: usize,
    pub included: bool,
    pub columns: Vec<ColumnMap>,
    pub reason: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct WorkbookAnalysis {
    pub import_type: String,
    pub join: String,
    pub invoice_count: usize,
    pub line_count: usize,
    pub unmatched_lines: usize,
    pub date_order: Option<DateOrder>,
    pub date_question: bool,
    pub needs_account: bool,
    pub tax_rates: Vec<String>,
    pub sheets: Vec<SheetPlan>,
    pub questions: Vec<String>,
    pub notes: Vec<String>,
    pub local_ai: String,
    pub reading: String,
    pub ocr_pages: usize,
    pub model_calls: usize,
    pub category_totals: Vec<CategoryTotal>,
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct CategoryTotal {
    pub category: String,
    pub amount: String,
    pub count: usize,
}

#[derive(Debug, Clone)]
pub struct SavedLayout {
    pub name: String,
    pub headers: Vec<String>,
    pub columns: Vec<ColumnMap>,
}

#[derive(Debug, Clone)]
pub struct AnalysisChoices {
    pub date_order: Option<DateOrder>,
    pub account_code: String,
    pub tax_codes: Vec<(String, String)>,
    pub remember: bool,
}

impl Default for AnalysisChoices {
    fn default() -> Self {
        Self {
            date_order: None,
            account_code: String::new(),
            tax_codes: Vec::new(),
            remember: false,
        }
    }
}

pub fn analyze_workbook(
    import_type: &str,
    sheets: &[Sheet],
    saved: &[SavedLayout],
) -> WorkbookAnalysis {
    let mut plans = Vec::new();
    for sheet in sheets {
        plans.push(plan_sheet(import_type, sheet, saved));
    }
    let mut header_at = plans
        .iter()
        .enumerate()
        .filter(|(_, plan)| plan.role == "header")
        .map(|(index, _)| index)
        .collect::<Vec<_>>();
    let mut line_at = plans
        .iter()
        .enumerate()
        .filter(|(_, plan)| plan.role == "lines")
        .map(|(index, _)| index)
        .collect::<Vec<_>>();
    if header_at.len() > 1 {
        let keep = best_plan(&plans, &header_at);
        for index in header_at {
            if index != keep {
                plans[index].included = false;
                plans[index].role = "ignored".to_owned();
                plans[index].reason = format!(
                    "{} This worksheet repeats the {} header. It was not imported again.",
                    plans[index].reason,
                    record_noun(import_type)
                );
            }
        }
        header_at = vec![keep];
    }
    if line_at.len() > 1 {
        let keep = best_plan(&plans, &line_at);
        for index in line_at {
            if index != keep {
                plans[index].included = false;
                plans[index].role = "ignored".to_owned();
                plans[index].reason = format!(
                    "{} This worksheet repeats the {} lines. It was not imported again.",
                    plans[index].reason,
                    record_noun(import_type)
                );
            }
        }
        line_at = vec![keep];
    }
    let join = if header_at.len() == 1 && line_at.len() == 1 {
        "header_lines"
    } else if plans.iter().any(|plan| plan.included) {
        "single"
    } else {
        "none"
    };
    if join == "header_lines" {
        for plan in &mut plans {
            if plan.role == "records" {
                plan.included = false;
                plan.role = "ignored".to_owned();
                plan.reason = format!(
                    "{} {}",
                    plan.reason, "This worksheet was not joined, so it was left out."
                );
            }
        }
    }
    let unresolved = unresolved_headers(import_type, sheets, &plans);
    let (local_ai, extra, model_calls) = local_suggestions(import_type, &unresolved);
    for (header, target, evidence) in extra {
        apply_ai_column(sheets, &mut plans, &header, &target, &evidence);
    }
    let reading_note = sheets
        .iter()
        .flat_map(|sheet| sheet.notes.iter())
        .find_map(|note| note.strip_prefix("reading:"))
        .unwrap_or(if import_type == "detected_documents" {
            "rules"
        } else {
            "spreadsheet"
        });
    let ocr_pages = sheets
        .iter()
        .flat_map(|sheet| sheet.notes.iter())
        .find_map(|note| note.strip_prefix("ocr_pages:"))
        .and_then(|value| value.parse().ok())
        .unwrap_or(0);
    let mut analysis = WorkbookAnalysis {
        import_type: import_type.to_owned(),
        join: join.to_owned(),
        invoice_count: 0,
        line_count: 0,
        unmatched_lines: 0,
        date_order: detect_date_order(sheets, &plans),
        date_question: false,
        needs_account: false,
        tax_rates: Vec::new(),
        sheets: plans,
        questions: Vec::new(),
        notes: {
            let mut notes =
                vec!["Columns were recognized from the header names and sample values.".to_owned()];
            for note in sheets.iter().flat_map(|sheet| sheet.notes.iter()) {
                if note.contains("was joined from wrapped lines") {
                    notes.push(note.clone());
                }
            }
            notes
        },
        local_ai,
        reading: reading_note.to_owned(),
        ocr_pages,
        model_calls,
        category_totals: Vec::new(),
    };
    if analysis.date_order.is_none()
        && date_samples(sheets, &analysis.sheets)
            .iter()
            .any(|value| value.contains('/'))
    {
        analysis.date_question = true;
        analysis.questions.push(
            "Some dates can be read as day/month or month/day. Choose one order. It will be used for the whole file.".to_owned(),
        );
    }
    analysis
        .questions
        .extend(structure_questions(import_type, &analysis));
    analysis
}

pub fn documents_from_analysis(
    import_type: &str,
    sheets: &[Sheet],
    analysis: &WorkbookAnalysis,
    choices: &AnalysisChoices,
) -> Result<(Vec<PreparedDocument>, WorkbookAnalysis), import_parse::ParseFailure> {
    let mut analysis = analysis.clone();
    if let Some(order) = choices.date_order {
        analysis.date_order = Some(order);
        analysis.date_question = false;
        analysis
            .questions
            .retain(|question| !question.contains("day/month"));
    }
    let options = MapOptions {
        columns: Vec::new(),
        replacements: Vec::new(),
        defaults: Vec::new(),
        date_order: analysis.date_order,
        decimal_separator: ".".to_owned(),
        thousands_separator: ",".to_owned(),
        excel_dates: true,
        include_totals: false,
        dollar_currency: None,
        dollar_confirmed: false,
    };
    let (mut documents, skipped_items) = if analysis.join == "header_lines" {
        join_header_and_lines(import_type, sheets, &analysis, &options)?
    } else {
        (
            single_sheet_documents(import_type, sheets, &analysis, &options)?,
            0,
        )
    };
    let mut rates = BTreeSet::new();
    for document in &mut documents {
        if import_type == "expenses" {
            normalize_expense_settlement(&mut document.fields);
        }
        clean_document_keys(document);
        for line in document.lines.iter_mut() {
            if let Some(percent) = line
                .get("tax_percent")
                .and_then(Value::as_str)
                .map(normalize_percent)
            {
                if !percent.is_empty() {
                    rates.insert(percent.clone());
                    if let Some((_, code)) = choices
                        .tax_codes
                        .iter()
                        .find(|(rate, _)| normalize_percent(rate) == percent)
                    {
                        if !code.trim().is_empty() {
                            line.insert(
                                "tax_code".to_owned(),
                                Value::String(code.trim().to_owned()),
                            );
                        }
                    }
                }
            }
            if line
                .get("account_code")
                .and_then(Value::as_str)
                .is_none_or(|value| value.trim().is_empty())
                && !choices.account_code.trim().is_empty()
            {
                line.insert(
                    "account_code".to_owned(),
                    Value::String(choices.account_code.trim().to_owned()),
                );
            }
        }
        if analysis.join == "header_lines" || import_type == "expenses" {
            import_parse::check_document(import_type, document, &options, '.', ',');
        }
    }
    analysis.tax_rates = rates.into_iter().collect();
    analysis.needs_account = documents.iter().any(|document| {
        document.lines.iter().any(|line| {
            line.get("account_code")
                .and_then(Value::as_str)
                .is_none_or(|value| value.trim().is_empty())
        })
    });
    analysis.invoice_count = documents
        .iter()
        .filter(|document| !is_unmatched(document))
        .count();
    analysis.line_count = documents.iter().map(|document| document.lines.len()).sum();
    analysis.unmatched_lines = documents
        .iter()
        .filter(|document| is_unmatched(document))
        .count();
    if !analysis.tax_rates.is_empty()
        && documents.iter().any(|document| {
            document.lines.iter().any(|line| {
                line.get("tax_code")
                    .and_then(Value::as_str)
                    .is_none_or(|value| value.is_empty())
            })
        })
    {
        analysis.questions.push(format!(
            "The file shows tax percents {}. Name the tax code for each percent, for example 10=VAT10. A percent was not treated as a tax code.",
            analysis.tax_rates.join(", ")
        ));
    }
    if analysis.needs_account {
        let account = match import_type {
            "customer_invoices" => "income account",
            "supplier_bills" | "expenses" => "expense account",
            _ => "income or expense account",
        };
        analysis.questions.push(format!(
            "Choose the {account} to use on every line that does not name one."
        ));
    }
    if matches!(
        import_type,
        "customer_invoices" | "supplier_bills" | "detected_documents"
    ) {
        analysis.notes.push(
            "A header total was not turned into a quantity or a price. Lines come only from a line worksheet joined by the document number and the party.".to_owned(),
        );
    }
    if import_type == "expenses" {
        attach_party_wrap_notes(&mut documents, sheets);
        relax_expense_blanks(&mut documents, &mut analysis.notes);
        analysis.category_totals = expense_category_totals(&documents);
    }
    if skipped_items > 0 {
        analysis.notes.push(format!(
            "{skipped_items} item rows were not attached. An expense uses an item row only when the order number matches one expense number. The other item rows were not imported as extra expenses, and row order was not used."
        ));
    }
    Ok((documents, analysis))
}

fn line_import(import_type: &str) -> bool {
    matches!(
        import_type,
        "customer_invoices" | "supplier_bills" | "expenses" | "detected_documents"
    )
}

fn record_noun(import_type: &str) -> &'static str {
    match import_type {
        "customer_invoices" => "invoice",
        "supplier_bills" => "bill",
        "expenses" => "expense",
        "customer_receipts" => "receipt",
        "supplier_payments" => "supplier payment",
        "party_openings" => "opening balance",
        "customers" => "customer",
        "suppliers" => "supplier",
        "assets" => "asset",
        "staff_records" => "staff",
        "company_documents" => "document",
        "detected_documents" => "document",
        _ => "record",
    }
}

fn party_noun(import_type: &str) -> &'static str {
    match import_type {
        "customer_invoices" => "customer",
        "supplier_bills" => "supplier",
        "expenses" => "payee",
        _ => "party",
    }
}

fn identity_fields(import_type: &str) -> &'static [&'static str] {
    match import_type {
        "staff_records" => &["name", "staff_number", "external_id"],
        "assets" => &["name", "asset_reference", "external_id"],
        "customers" | "suppliers" => &["party_name", "external_id"],
        "company_documents" => &["reference", "party_name", "external_id"],
        "customer_receipts" | "supplier_payments" | "party_openings" => {
            &["party_name", "amount", "external_id", "reference"]
        }
        _ => &["document_key", "party_name", "external_id"],
    }
}

fn plan_sheet(import_type: &str, sheet: &Sheet, saved: &[SavedLayout]) -> SheetPlan {
    let header_row = detect_header_row(import_type, sheet);
    let headers = import_parse::headers_of(sheet, header_row);
    let (columns, profile_name) =
        if let Some(saved) = saved.iter().find(|layout| layout.headers == headers) {
            (saved.columns.clone(), Some(saved.name.clone()))
        } else {
            (propose_columns(import_type, &headers), None)
        };
    let targets = columns
        .iter()
        .map(|column| column.target.as_str())
        .collect::<HashSet<_>>();
    let line = targets.contains("quantity")
        || targets.contains("line_description")
        || targets.contains("unit_price");
    let header = targets.contains("document_key") && targets.contains("party_name") && !line;
    let identified = identity_fields(import_type)
        .iter()
        .any(|field| targets.contains(field));
    let (role, included) = if header {
        ("header", true)
    } else if line && targets.contains("document_key") {
        ("lines", true)
    } else if identified {
        ("records", true)
    } else {
        ("ignored", false)
    };
    let recognized = columns
        .iter()
        .filter_map(|column| {
            headers
                .get(column.column)
                .map(|header| format!("{header} → {}", column.target))
        })
        .collect::<Vec<_>>()
        .join(", ");
    SheetPlan {
        name: sheet.name.clone(),
        role: role.to_owned(),
        header_row,
        included,
        columns,
        reason: {
            let saved = profile_name
                .map(|name| format!("Saved profile {name}. "))
                .unwrap_or_default();
            if recognized.is_empty() {
                format!("{saved}No recognized columns on row {header_row}.")
            } else {
                format!("{saved}Header row {header_row}. {recognized}.")
            }
        },
    }
}

fn best_plan(plans: &[SheetPlan], indexes: &[usize]) -> usize {
    indexes
        .iter()
        .copied()
        .max_by_key(|index| plans[*index].columns.len())
        .unwrap_or(indexes[0])
}

fn detect_header_row(import_type: &str, sheet: &Sheet) -> usize {
    let mut best = (
        0usize,
        sheet.rows.first().map(|row| row.number).unwrap_or(1),
    );
    for row in sheet.rows.iter().take(25) {
        let headers = row
            .cells
            .iter()
            .map(|cell| cell.value.clone())
            .collect::<Vec<_>>();
        let score = suggest_mapping(import_type, &headers)
            .iter()
            .filter(|suggestion| !suggestion.target.is_empty() && !suggestion.ambiguous)
            .count();
        if score > best.0 {
            best = (score, row.number);
        }
    }
    if best.0 >= 2 { best.1 } else { 1 }
}

fn propose_columns(import_type: &str, headers: &[String]) -> Vec<ColumnMap> {
    let mut suggestions = suggest_mapping(import_type, headers);
    if matches!(
        import_type,
        "supplier_bills" | "expenses" | "detected_documents"
    ) {
        prefer_supplier_as_payee(&mut suggestions);
    }
    let mut used = HashSet::new();
    let mut columns = Vec::new();
    for suggestion in suggestions {
        if suggestion.target.is_empty()
            || suggestion.ambiguous
            || !used.insert(suggestion.target.clone())
        {
            continue;
        }
        columns.push(ColumnMap {
            column: suggestion.column,
            target: suggestion.target,
        });
    }
    columns
}

/// A bill can name both the supplier and the customer the work was for.
/// The supplier stays the payee. The customer column is attribution.
fn prefer_supplier_as_payee(suggestions: &mut [Suggestion]) {
    let Some(supplier) = suggestions
        .iter()
        .position(|item| item.target == "party_name" && header_is_payee(&item.header))
    else {
        return;
    };
    let attribution_taken = suggestions
        .iter()
        .any(|item| item.target == "customer_attribution");
    for (index, item) in suggestions.iter_mut().enumerate() {
        if index == supplier || item.target != "party_name" {
            continue;
        }
        if !attribution_taken && header_is_customer(&item.header) {
            item.target = "customer_attribution".to_owned();
        } else {
            item.target.clear();
        }
    }
}

fn header_is_payee(header: &str) -> bool {
    matches!(
        normalize_header(header).as_str(),
        "supplier" | "supplier name" | "vendor" | "payee" | "party" | "party name"
    )
}

fn header_is_customer(header: &str) -> bool {
    matches!(
        normalize_header(header).as_str(),
        "customer" | "customer name" | "client" | "project customer"
    )
}

fn normalize_header(value: &str) -> String {
    value
        .trim()
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .to_ascii_lowercase()
}

fn join_header_and_lines(
    import_type: &str,
    sheets: &[Sheet],
    analysis: &WorkbookAnalysis,
    _options: &MapOptions,
) -> Result<(Vec<PreparedDocument>, usize), import_parse::ParseFailure> {
    let header_plan = analysis
        .sheets
        .iter()
        .find(|plan| plan.role == "header" && plan.included)
        .ok_or_else(|| {
            import_parse::ParseFailure::new("worksheet", "The header worksheet could not be read.")
        })?;
    let line_plan = analysis
        .sheets
        .iter()
        .find(|plan| plan.role == "lines" && plan.included)
        .ok_or_else(|| {
            import_parse::ParseFailure::new("worksheet", "The line worksheet could not be read.")
        })?;
    let header_sheet = sheets
        .iter()
        .find(|sheet| sheet.name == header_plan.name)
        .ok_or_else(|| {
            import_parse::ParseFailure::new("worksheet", "The header worksheet is missing.")
        })?;
    let line_sheet = sheets
        .iter()
        .find(|sheet| sheet.name == line_plan.name)
        .ok_or_else(|| {
            import_parse::ParseFailure::new("worksheet", "The line worksheet is missing.")
        })?;
    let header_headers = import_parse::headers_of(header_sheet, header_plan.header_row);
    let line_headers = import_parse::headers_of(line_sheet, line_plan.header_row);
    let mut documents = Vec::new();
    let mut by_number: BTreeMap<String, Vec<usize>> = BTreeMap::new();
    let mut skipped_items = 0usize;
    let noun = record_noun(import_type);
    let party_name = party_noun(import_type);
    for row in data_rows(header_sheet, header_plan.header_row, &header_headers) {
        let values = import_parse::mapped_values(row, &header_plan.columns, &[]);
        let number = plain_key(values.get("document_key").map(String::as_str).unwrap_or(""));
        let party = values.get("party_name").cloned().unwrap_or_default();
        if import_type != "expenses" && (number.is_empty() || party.trim().is_empty()) {
            documents.push(orphan_row(
                header_sheet,
                row.number,
                &number,
                &format!("This header row has no {noun} number and {party_name}. It was not joined to another row."),
                &format!("Fill in the {noun} number and the {party_name}."),
            ));
            continue;
        }
        if !number.is_empty()
            && documents.iter().any(|document| {
                !is_unmatched(document)
                    && plain_key(field_str(&document.fields, "document_key")) == number
                    && same_party(field_str(&document.fields, "party_name"), &party)
            })
        {
            if let Some(existing) = documents.iter_mut().find(|document| {
                plain_key(field_str(&document.fields, "document_key")) == number
                    && same_party(field_str(&document.fields, "party_name"), &party)
            }) {
                existing.issues.push(import_parse::issue(
                    "error",
                    "duplicate_key",
                    &format!("This {noun} number and {party_name} appear on more than one header row. The later row was not imported as a second {noun}."),
                    &format!("Keep one header row for this {party_name} and {noun} number."),
                    &header_sheet.name,
                    Some(row.number as i32),
                    "document_key",
                    &number,
                ));
            }
            continue;
        }
        let mut fields = serde_json::Map::new();
        for (field, value) in &values {
            if !is_line_field(field) && !value.trim().is_empty() {
                fields.insert(field.clone(), Value::String(plain_key_if_key(field, value)));
            }
        }
        if !fields.contains_key("reference") && !number.is_empty() {
            fields.insert("reference".to_owned(), Value::String(number.clone()));
        }
        let index = documents.len();
        let source_key = if number.is_empty() {
            format!("row-{}", row.number)
        } else {
            number.clone()
        };
        if !number.is_empty() {
            by_number.entry(number.clone()).or_default().push(index);
        }
        documents.push(PreparedDocument {
            source_key,
            sheet_name: header_sheet.name.clone(),
            source_rows: vec![row.number as i32],
            fields,
            lines: Vec::new(),
            issues: Vec::new(),
        });
    }
    let mut unmatched = Vec::new();
    let mut loose_items = Vec::new();
    for row in data_rows(line_sheet, line_plan.header_row, &line_headers) {
        let values = import_parse::mapped_values(row, &line_plan.columns, &[]);
        let number = plain_key(values.get("document_key").map(String::as_str).unwrap_or(""));
        let party = values.get("party_name").cloned().unwrap_or_default();
        let candidates = by_number.get(&number).cloned().unwrap_or_default();
        let chosen = candidates
            .iter()
            .copied()
            .filter(|index| {
                let header_party = field_str(&documents[*index].fields, "party_name");
                party.trim().is_empty() || same_party(header_party, &party)
            })
            .collect::<Vec<_>>();
        if number.is_empty()
            || chosen.len() != 1
            || (candidates.len() > 1 && party.trim().is_empty())
        {
            if import_type == "expenses" {
                loose_items.push((row.number, values));
                continue;
            }
            unmatched.push(PreparedDocument {
                source_key: format!("line-{}", row.number),
                sheet_name: line_sheet.name.clone(),
                source_rows: vec![row.number as i32],
                fields: serde_json::Map::new(),
                lines: vec![import_parse::line_from(&values, row.number)],
                issues: vec![import_parse::issue(
                    "error",
                    "unmatched_line",
                    &format!("This line does not match one {noun} header by {noun} number and {party_name}. It was not imported as its own {noun}, and row order was not used."),
                    &format!("Check the {noun} number and {party_name} on the header worksheet."),
                    &line_sheet.name,
                    Some(row.number as i32),
                    "document_key",
                    &number,
                )],
            });
            continue;
        }
        let document = &mut documents[chosen[0]];
        if !party.trim().is_empty()
            && !same_party(field_str(&document.fields, "party_name"), &party)
        {
            continue;
        }
        document.source_rows.push(row.number as i32);
        document.lines.push(if import_type == "expenses" {
            expense_line_from(&values, row.number)
        } else {
            import_parse::line_from(&values, row.number)
        });
    }
    if import_type == "expenses" {
        skipped_items += attach_expense_items_by_date_and_category(&mut documents, &loose_items);
    }
    for document in &mut documents {
        if is_unmatched(document) {
            continue;
        }
        if document.lines.is_empty() {
            if import_type == "expenses" {
                if let Some(line) = expense_total_line(document) {
                    document.lines.push(line);
                    continue;
                }
            }
            document.issues.push(import_parse::issue(
                "error",
                "lines",
                &format!("The item worksheet has no line for this {noun}. The header total was not turned into a quantity or a price."),
                &format!("Add the item rows, or leave this {noun} out."),
                &document.sheet_name,
                document.source_rows.first().copied(),
                "lines",
                field_str(&document.fields, "document_key"),
            ));
        }
    }
    finish_identity(import_type, &mut documents);
    documents.append(&mut unmatched);
    Ok((documents, skipped_items))
}

/// Item rows without an order number are attached by date, category and
/// party. The party is on both worksheets, so an item of one supplier is not
/// put on another supplier's expense of the same day. When one party has more
/// than one expense in that group, consecutive item rows are attached only if
/// every expense's items add up to its total. Otherwise nothing is guessed.
fn attach_expense_items_by_date_and_category(
    documents: &mut [PreparedDocument],
    items: &[(usize, BTreeMap<String, String>)],
) -> usize {
    let mut used = vec![false; items.len()];
    attach_expense_item_pass(documents, items, &mut used, true);
    attach_expense_item_pass(documents, items, &mut used, false);
    used.iter().filter(|item| !**item).count()
}

fn attach_expense_item_pass(
    documents: &mut [PreparedDocument],
    items: &[(usize, BTreeMap<String, String>)],
    used: &mut [bool],
    by_party: bool,
) {
    struct OpenExpense {
        index: usize,
        date: String,
        category: String,
        party: String,
        total: Decimal,
    }
    let mut open = Vec::new();
    for (index, document) in documents.iter().enumerate() {
        if is_unmatched(document) || !document.lines.is_empty() {
            continue;
        }
        let date = field_str(&document.fields, "document_date")
            .trim()
            .to_owned();
        let category =
            crate::expense_import::category_key(field_str(&document.fields, "expense_category"));
        let Some(total) = money_amount(field_str(&document.fields, "file_total")) else {
            continue;
        };
        if date.is_empty() || category.is_empty() {
            continue;
        }
        open.push(OpenExpense {
            index,
            date,
            category,
            party: party_group_key(field_str(&document.fields, "party_name")),
            total,
        });
    }
    let group_of = |date: &str, category: &str, party: &str| {
        if by_party {
            format!("{date}|{category}|{party}")
        } else {
            format!("{date}|{category}")
        }
    };
    let mut groups: BTreeMap<String, Vec<usize>> = BTreeMap::new();
    for (slot, expense) in open.iter().enumerate() {
        groups
            .entry(group_of(&expense.date, &expense.category, &expense.party))
            .or_default()
            .push(slot);
    }
    let mut grouped_items: BTreeMap<String, Vec<usize>> = BTreeMap::new();
    for (slot, (_, values)) in items.iter().enumerate() {
        if used[slot] {
            continue;
        }
        let Some((date, category)) = expense_item_group_key(values) else {
            continue;
        };
        let party = party_group_key(values.get("party_name").map(String::as_str).unwrap_or(""));
        grouped_items
            .entry(group_of(&date, &category, &party))
            .or_default()
            .push(slot);
    }
    let close = Decimal::new(2, 2);
    for (key, expense_slots) in &groups {
        let all = grouped_items.get(key).map(Vec::as_slice).unwrap_or(&[]);
        if all.is_empty() {
            continue;
        }
        if expense_slots.len() == 1 {
            let expense = &open[expense_slots[0]];
            // Without the party in the key, an item that names another party
            // does not belong to this expense.
            let candidates = all
                .iter()
                .copied()
                .filter(|slot| {
                    !used[*slot]
                        && same_item_party(
                            &expense.party,
                            items[*slot].1.get("party_name").map(String::as_str),
                        )
                })
                .collect::<Vec<_>>();
            if candidates.is_empty() {
                continue;
            }
            let index = expense.index;
            let mut missing_row = None;
            for slot in candidates {
                if item_amount(&items[slot].1).is_none() && missing_row.is_none() {
                    missing_row = Some(items[slot].0);
                }
                attach_item(documents, index, items[slot].0, &items[slot].1);
                used[slot] = true;
            }
            if let Some(row) = missing_row {
                let sheet = documents[index].sheet_name.clone();
                documents[index].issues.push(import_parse::issue(
                    "review",
                    "line_amount",
                    "An item row has no quantity, unit price, or amount. It stays on this expense so the other items are not replaced.",
                    "Fill in the quantity and unit price, or the line amount.",
                    &sheet,
                    Some(row as i32),
                    "line_amount",
                    "",
                ));
            }
            continue;
        }
        for expense_slot in expense_slots {
            let expense = &open[*expense_slot];
            if !documents[expense.index].lines.is_empty() {
                continue;
            }
            let same_total = expense_slots
                .iter()
                .filter(|slot| (open[**slot].total - expense.total).abs() <= close)
                .count();
            if same_total != 1 {
                continue;
            }
            let hits = all
                .iter()
                .copied()
                .filter(|slot| {
                    !used[*slot]
                        && same_item_party(
                            &expense.party,
                            items[*slot].1.get("party_name").map(String::as_str),
                        )
                        && item_amount(&items[*slot].1)
                            .is_some_and(|amount| (amount - expense.total).abs() <= close)
                })
                .collect::<Vec<_>>();
            if hits.len() == 1 {
                let slot = hits[0];
                attach_item(documents, expense.index, items[slot].0, &items[slot].1);
                used[slot] = true;
            }
        }
        if by_party {
            let waiting = expense_slots
                .iter()
                .copied()
                .filter(|slot| documents[open[*slot].index].lines.is_empty())
                .collect::<Vec<_>>();
            let free = all
                .iter()
                .copied()
                .filter(|slot| !used[*slot])
                .collect::<Vec<_>>();
            let totals = waiting
                .iter()
                .map(|slot| open[*slot].total)
                .collect::<Vec<_>>();
            let amounts = free
                .iter()
                .map(|slot| item_amount(&items[*slot].1))
                .collect::<Vec<_>>();
            if let Some(runs) = consecutive_runs(&totals, &amounts, close) {
                for (position, run) in runs.into_iter().enumerate() {
                    let index = open[waiting[position]].index;
                    for offset in run {
                        let slot = free[offset];
                        attach_item(documents, index, items[slot].0, &items[slot].1);
                        used[slot] = true;
                    }
                }
            }
        }
    }
}

/// Splits item amounts, in worksheet order, into one consecutive run per
/// expense, also in worksheet order. Each run must add up to its expense's
/// total and every item must be used. Anything else returns None.
fn consecutive_runs(
    totals: &[Decimal],
    amounts: &[Option<Decimal>],
    close: Decimal,
) -> Option<Vec<Vec<usize>>> {
    if totals.len() < 2 || amounts.is_empty() {
        return None;
    }
    let mut runs = Vec::new();
    let mut next = 0usize;
    for total in totals {
        let mut sum = Decimal::ZERO;
        let mut run = Vec::new();
        while next < amounts.len() {
            sum += amounts[next]?;
            run.push(next);
            next += 1;
            if (sum - *total).abs() <= close {
                break;
            }
        }
        if run.is_empty() || (sum - *total).abs() > close {
            return None;
        }
        runs.push(run);
    }
    if next == amounts.len() {
        Some(runs)
    } else {
        None
    }
}

fn party_group_key(name: &str) -> String {
    name.split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .to_lowercase()
}

fn same_item_party(expense_party: &str, item_party: Option<&str>) -> bool {
    let item = party_group_key(item_party.unwrap_or(""));
    expense_party.is_empty() || item.is_empty() || item == expense_party
}

fn expense_item_group_key(values: &BTreeMap<String, String>) -> Option<(String, String)> {
    let date = values
        .get("document_date")
        .map(|value| value.trim())
        .unwrap_or("");
    let category = crate::expense_import::category_key(
        values
            .get("expense_category")
            .map(String::as_str)
            .unwrap_or(""),
    );
    if date.is_empty() || category.is_empty() {
        None
    } else {
        Some((date.to_owned(), category))
    }
}

fn attach_item(
    documents: &mut [PreparedDocument],
    index: usize,
    row: usize,
    values: &BTreeMap<String, String>,
) {
    let document = &mut documents[index];
    document.source_rows.push(row as i32);
    document.lines.push(expense_line_from(values, row));
}

fn expense_line_from(
    values: &BTreeMap<String, String>,
    row: usize,
) -> serde_json::Map<String, Value> {
    let mut values = values.clone();
    let item = values
        .get("line_description")
        .map(|value| value.trim().to_owned())
        .unwrap_or_default();
    let extra = values
        .get("description")
        .map(|value| value.trim().to_owned())
        .unwrap_or_default();
    if !item.is_empty() {
        values.insert("line_description".to_owned(), item);
    } else if !extra.is_empty() {
        values.insert("line_description".to_owned(), extra);
    }
    values.remove("description");
    import_parse::line_from(&values, row)
}

fn item_amount(values: &BTreeMap<String, String>) -> Option<Decimal> {
    if let Some(amount) = supplied_amount(values, "line_amount") {
        return Some(amount);
    }
    if let Some(amount) = supplied_amount(values, "file_total") {
        return Some(amount);
    }
    let quantity = money_amount(values.get("quantity").map(String::as_str).unwrap_or("1"))?;
    let price = money_amount(values.get("unit_price").map(String::as_str).unwrap_or(""))?;
    let net = quantity * price;
    if let Some(tax) = supplied_amount(values, "tax_amount") {
        return Some(net + tax);
    }
    if let Some(percent) = values
        .get("tax_percent")
        .map(|value| value.trim().trim_end_matches('%').trim())
        .filter(|value| !value.is_empty())
    {
        let rate = money_amount(percent)?;
        return Some(net + (net * rate / Decimal::from(100)));
    }
    Some(net)
}

fn supplied_amount(values: &BTreeMap<String, String>, field: &str) -> Option<Decimal> {
    let value = values.get(field).map(String::as_str).unwrap_or("").trim();
    if value.is_empty() {
        None
    } else {
        money_amount(value)
    }
}

fn expense_category_totals(documents: &[PreparedDocument]) -> Vec<CategoryTotal> {
    let mut buckets: BTreeMap<String, (String, Decimal, usize)> = BTreeMap::new();
    for document in documents {
        if is_unmatched(document) {
            continue;
        }
        let written = field_str(&document.fields, "expense_category");
        let key = crate::expense_import::category_key(written);
        if key.is_empty() {
            continue;
        }
        let shown = crate::expense_import::display_label(written);
        let amount =
            money_amount(field_str(&document.fields, "file_total")).unwrap_or(Decimal::ZERO);
        let entry = buckets.entry(key).or_insert((shown, Decimal::ZERO, 0));
        entry.1 += amount;
        entry.2 += 1;
    }
    let mut rows = buckets.into_values().collect::<Vec<_>>();
    rows.sort_by(|left, right| {
        right
            .1
            .cmp(&left.1)
            .then_with(|| left.0.to_lowercase().cmp(&right.0.to_lowercase()))
    });
    rows.into_iter()
        .map(|(category, amount, count)| CategoryTotal {
            category,
            amount: crate::sales_math::format_money(amount),
            count,
        })
        .collect()
}

fn money_amount(value: &str) -> Option<Decimal> {
    let read = import_parse::read_amount(value.trim(), '.', ',').ok()?;
    let amount = Decimal::from_str_exact(&read.canonical).ok()?;
    Some(if read.negative { -amount } else { amount })
}

fn expense_total_line(document: &PreparedDocument) -> Option<serde_json::Map<String, Value>> {
    let total = field_str(&document.fields, "file_total");
    if total.trim().is_empty() {
        return None;
    }
    let named = field_str(&document.fields, "description");
    let description = if named.trim().is_empty() {
        "Expense"
    } else {
        named
    };
    let mut line = serde_json::Map::new();
    let row = document.source_rows.first().copied().unwrap_or(0);
    line.insert("source_row".to_owned(), Value::from(i64::from(row)));
    line.insert(
        "line_description".to_owned(),
        Value::String(description.to_owned()),
    );
    line.insert("quantity".to_owned(), Value::String("1".to_owned()));
    line.insert("unit_price".to_owned(), Value::String(total.to_owned()));
    Some(line)
}

fn normalize_expense_settlement(fields: &mut serde_json::Map<String, Value>) {
    let Some(value) = fields.get("settlement").and_then(Value::as_str) else {
        return;
    };
    let normalized = match value.trim().to_ascii_lowercase().as_str() {
        "paid" => "paid",
        "employee" | "reimbursement" | "reimburse" => "employee",
        _ => return,
    };
    fields.insert(
        "settlement".to_owned(),
        Value::String(normalized.to_owned()),
    );
}

fn single_sheet_documents(
    import_type: &str,
    sheets: &[Sheet],
    analysis: &WorkbookAnalysis,
    options: &MapOptions,
) -> Result<Vec<PreparedDocument>, import_parse::ParseFailure> {
    let plan = analysis
        .sheets
        .iter()
        .find(|plan| plan.included)
        .ok_or_else(|| {
            import_parse::ParseFailure::new(
                "worksheet",
                format!(
                    "No worksheet has recognizable {} columns.",
                    record_noun(import_type)
                ),
            )
        })?;
    let sheet = sheets
        .iter()
        .find(|sheet| sheet.name == plan.name)
        .ok_or_else(|| {
            import_parse::ParseFailure::new("worksheet", "The recognized worksheet is missing.")
        })?;
    let line_sheet = plan.role == "lines"
        || plan.columns.iter().any(|column| {
            matches!(
                column.target.as_str(),
                "quantity" | "unit_price" | "line_description"
            )
        });
    if !line_sheet {
        return header_only_documents(import_type, sheet, plan, options);
    }
    let mut mapped = options.clone();
    mapped.columns = plan.columns.clone();
    let end = sheet
        .rows
        .iter()
        .map(|row| row.number)
        .max()
        .unwrap_or(plan.header_row);
    import_parse::build_documents(
        import_type,
        &[(
            sheet.clone(),
            true,
            plan.header_row,
            plan.header_row + 1,
            end,
            false,
        )],
        &mapped,
    )
}

fn header_only_documents(
    import_type: &str,
    sheet: &Sheet,
    plan: &SheetPlan,
    options: &MapOptions,
) -> Result<Vec<PreparedDocument>, import_parse::ParseFailure> {
    let headers = import_parse::headers_of(sheet, plan.header_row);
    let mut documents = Vec::new();
    for row in data_rows(sheet, plan.header_row, &headers) {
        let values = import_parse::mapped_values(row, &plan.columns, &[]);
        let party = values.get("party_name").cloned().unwrap_or_default();
        let identity = identity_fields(import_type).iter().find_map(|field| {
            let value = values.get(*field)?.trim();
            let key = plain_key(value);
            if key.is_empty() { None } else { Some(key) }
        });
        let mut fields = serde_json::Map::new();
        for (field, value) in &values {
            if !value.trim().is_empty() && !is_line_field(field) {
                fields.insert(field.clone(), Value::String(plain_key_if_key(field, value)));
            }
        }
        let total = values
            .get("file_total")
            .map(String::as_str)
            .unwrap_or("")
            .trim();
        let mut lines = Vec::new();
        let mut issues = Vec::new();
        if import_type == "expenses" && !total.is_empty() {
            let description = values
                .get("description")
                .map(|value| value.trim())
                .filter(|value| !value.is_empty())
                .unwrap_or("Expense");
            let mut line = serde_json::Map::new();
            line.insert("source_row".to_owned(), Value::from(row.number as i64));
            line.insert(
                "line_description".to_owned(),
                Value::String(description.to_owned()),
            );
            line.insert("quantity".to_owned(), Value::String("1".to_owned()));
            line.insert("unit_price".to_owned(), Value::String(total.to_owned()));
            lines.push(line);
        } else if line_import(import_type) {
            issues.push(import_parse::issue(
                "error",
                "lines",
                "This worksheet has totals but no item quantity or price. Those values were not invented from the total.",
                "Import the worksheet that lists the items, or add quantity and price columns.",
                &sheet.name,
                Some(row.number as i32),
                "lines",
                &party,
            ));
        }
        let mut document = PreparedDocument {
            source_key: identity.unwrap_or_else(|| format!("row-{}", row.number)),
            sheet_name: sheet.name.clone(),
            source_rows: vec![row.number as i32],
            fields,
            lines,
            issues,
        };
        import_parse::check_document(import_type, &mut document, options, '.', ',');
        documents.push(document);
    }
    if documents.is_empty() {
        return Err(import_parse::ParseFailure::new(
            "no_rows",
            format!(
                "No {} rows were found below the header.",
                record_noun(import_type)
            ),
        ));
    }
    finish_identity(import_type, &mut documents);
    Ok(documents)
}

fn finish_identity(import_type: &str, documents: &mut [PreparedDocument]) {
    let mut number_use = BTreeMap::<String, usize>::new();
    for document in documents.iter() {
        if is_unmatched(document) {
            continue;
        }
        let number = plain_key(field_str(&document.fields, "document_key"));
        if !number.is_empty() {
            *number_use.entry(number).or_default() += 1;
        }
    }
    for document in documents.iter_mut() {
        if is_unmatched(document) {
            continue;
        }
        let number = plain_key(field_str(&document.fields, "document_key"));
        let party = field_str(&document.fields, "party_name").to_owned();
        let row = document.source_rows.first().copied();
        let sheet_name = document.sheet_name.clone();
        let shared = number_use.get(&number).copied().unwrap_or(0) > 1;
        if !number.is_empty() {
            document.source_key = if shared {
                import_parse::fit_source_key(&number, &party)
            } else {
                import_parse::take_chars(&number, 80)
            };
            if import_type != "expenses" {
                document.issues.push(import_parse::issue(
                    "review",
                    "identity_grouping",
                    &format!(
                        "These rows were grouped by {} and original number because the file has no source ID. The number alone is not the identity.",
                        party_noun(import_type)
                    ),
                    &format!(
                        "Accept the review only if this {} and this original number are one {}.",
                        party_noun(import_type),
                        record_noun(import_type)
                    ),
                    &sheet_name,
                    row,
                    "document_key",
                    &number,
                ));
            }
        }
        if shared {
            document.issues.push(import_parse::issue(
                "review",
                "shared_number",
                &format!("Original number {number} is also used for another party. Those documents stay separate."),
                &format!(
                    "Do not treat the shared number as one {}.",
                    record_noun(import_type)
                ),
                &sheet_name,
                row,
                "document_key",
                &number,
            ));
        }
    }
}

fn data_rows<'a>(
    sheet: &'a Sheet,
    header_row: usize,
    headers: &'a [String],
) -> impl Iterator<Item = &'a SourceRow> {
    sheet.rows.iter().filter(move |row| {
        row.number > header_row
            && !row.hidden
            && !import_parse::row_is_blank(row)
            && !import_parse::row_repeats_header(row, headers)
            && !import_parse::row_is_total(row)
    })
}

fn orphan_row(
    sheet: &Sheet,
    number: usize,
    key: &str,
    message: &str,
    suggestion: &str,
) -> PreparedDocument {
    PreparedDocument {
        source_key: format!("row-{number}"),
        sheet_name: sheet.name.clone(),
        source_rows: vec![number as i32],
        fields: serde_json::Map::new(),
        lines: Vec::new(),
        issues: vec![import_parse::issue(
            "error",
            "document_key",
            message,
            suggestion,
            &sheet.name,
            Some(number as i32),
            "document_key",
            key,
        )],
    }
}

fn structure_questions(import_type: &str, analysis: &WorkbookAnalysis) -> Vec<String> {
    let mut questions = Vec::new();
    if analysis.join == "none" {
        questions.push(format!(
            "The worksheets do not show recognizable {} columns. Choose the columns under Advanced.",
            record_noun(import_type)
        ));
    }
    questions
}

fn unresolved_headers(
    import_type: &str,
    sheets: &[Sheet],
    plans: &[SheetPlan],
) -> Vec<(String, Vec<String>)> {
    let _ = import_type;
    let mut unresolved = Vec::new();
    for plan in plans.iter().filter(|plan| plan.included) {
        let Some(sheet) = sheets.iter().find(|sheet| sheet.name == plan.name) else {
            continue;
        };
        let Some(header_row) = sheet.rows.iter().find(|row| row.number == plan.header_row) else {
            continue;
        };
        for (index, cell) in header_row.cells.iter().enumerate() {
            let header = cell.value.trim();
            if header.is_empty() || plan.columns.iter().any(|column| column.column == index) {
                continue;
            }
            let samples = sheet
                .rows
                .iter()
                .filter(|row| row.number > plan.header_row)
                .filter_map(|row| row.cells.get(index))
                .map(|cell| cell.value.trim())
                .filter(|value| !value.is_empty())
                .take(3)
                .map(|value| value.chars().take(80).collect::<String>())
                .collect::<Vec<_>>();
            unresolved.push((header.to_owned(), samples));
        }
    }
    unresolved
}

fn apply_ai_column(
    sheets: &[Sheet],
    plans: &mut [SheetPlan],
    header: &str,
    target: &str,
    evidence: &str,
) {
    let known = [
        "document_key",
        "party_name",
        "document_date",
        "due_date",
        "line_description",
        "quantity",
        "unit_price",
        "file_total",
        "tax_percent",
        "description",
        "activity",
        "customer_attribution",
        "project",
        "issuer",
        "recipient",
        "vertical",
        "pages",
        "tax_code",
        "account_code",
        "expense_category",
    ];
    if !known.contains(&target) || evidence.trim().is_empty() {
        return;
    }
    for plan in plans.iter_mut().filter(|plan| plan.included) {
        if plan.columns.iter().any(|column| column.target == target) {
            continue;
        }
        let Some(sheet) = sheets.iter().find(|sheet| sheet.name == plan.name) else {
            continue;
        };
        let Some(header_row) = sheet.rows.iter().find(|row| row.number == plan.header_row) else {
            continue;
        };
        let Some(column) = header_row
            .cells
            .iter()
            .position(|cell| cell.value.trim().eq_ignore_ascii_case(header))
        else {
            continue;
        };
        if plan.columns.iter().any(|item| item.column == column) {
            continue;
        }
        plan.columns.push(ColumnMap {
            column,
            target: target.to_owned(),
        });
        plan.reason = format!(
            "{} Local model suggested {header} → {target} because {evidence}.",
            plan.reason
        );
    }
}

fn detect_date_order(sheets: &[Sheet], plans: &[SheetPlan]) -> Option<DateOrder> {
    let samples = date_samples(sheets, plans);
    let mut dmy = false;
    let mut mdy = false;
    let mut ymd = false;
    for sample in samples {
        let parts: Vec<&str> = sample.split(['/', '-', '.']).collect();
        if parts.len() != 3 {
            continue;
        }
        let numbers: Vec<u32> = parts.iter().filter_map(|part| part.parse().ok()).collect();
        if numbers.len() != 3 {
            continue;
        }
        if numbers[0] > 31 {
            ymd = true;
        } else if numbers[0] > 12 && numbers[1] <= 12 {
            dmy = true;
        } else if numbers[1] > 12 && numbers[0] <= 12 {
            mdy = true;
        }
    }
    if dmy && !mdy {
        Some(DateOrder::Dmy)
    } else if mdy && !dmy {
        Some(DateOrder::Mdy)
    } else if ymd && !dmy && !mdy {
        Some(DateOrder::Ymd)
    } else {
        None
    }
}

fn date_samples(sheets: &[Sheet], plans: &[SheetPlan]) -> Vec<String> {
    let mut samples = Vec::new();
    for plan in plans.iter().filter(|plan| plan.included) {
        let Some(sheet) = sheets.iter().find(|sheet| sheet.name == plan.name) else {
            continue;
        };
        let Some(column) = plan
            .columns
            .iter()
            .find(|column| column.target == "document_date")
        else {
            continue;
        };
        for row in sheet
            .rows
            .iter()
            .filter(|row| row.number > plan.header_row)
            .take(40)
        {
            if let Some(value) = row
                .cells
                .get(column.column)
                .map(|cell| cell.value.trim())
                .filter(|value| !value.is_empty())
            {
                samples.push(value.to_owned());
            }
        }
    }
    samples
}

#[derive(Clone, Debug)]
pub struct ModelProbe {
    pub state: &'static str,
    pub model: String,
    pub inference: bool,
}

pub fn local_model_presence() -> ModelProbe {
    match selected_local_model() {
        Ok(model) => ModelProbe {
            state: "ready",
            model,
            inference: false,
        },
        Err("timed_out") => ModelProbe {
            state: "timed_out",
            model: String::new(),
            inference: false,
        },
        Err(_) => ModelProbe {
            state: "unavailable",
            model: String::new(),
            inference: false,
        },
    }
}

#[cfg(test)]
pub fn probe_local_model() -> ModelProbe {
    let model = match selected_local_model() {
        Ok(model) => model,
        Err("timed_out") => {
            return ModelProbe {
                state: "timed_out",
                model: String::new(),
                inference: false,
            };
        }
        Err(_) => {
            return ModelProbe {
                state: "unavailable",
                model: String::new(),
                inference: false,
            };
        }
    };
    let payload = serde_json::json!({
        "model": model,
        "prompt": "Reply with the single word ready.",
        "stream": false
    });
    match http_local_outcome(
        "POST",
        "/api/generate",
        Some(&payload.to_string()),
        Duration::from_secs(45),
    ) {
        Ok(answer) => {
            let parsed = serde_json::from_str::<Value>(&answer).ok();
            let text = parsed
                .as_ref()
                .and_then(|value| value.get("response"))
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim();
            if text.is_empty() {
                ModelProbe {
                    state: "unavailable",
                    model,
                    inference: false,
                }
            } else {
                ModelProbe {
                    state: "ready",
                    model,
                    inference: true,
                }
            }
        }
        Err("timed_out") => ModelProbe {
            state: "timed_out",
            model,
            inference: false,
        },
        Err(_) => ModelProbe {
            state: "unavailable",
            model,
            inference: false,
        },
    }
}

#[cfg(test)]
pub fn vehicle_model_json(model: &str, excerpt: &str) -> Result<String, &'static str> {
    let prompt = format!(
        "Return one JSON object and nothing else. Use this shape: {{\"kind\":\"vehicle_insurance\",\"evidence\":\"quote copied from the text\",\"fields\":[{{\"field\":\"document_number\",\"value\":\"value copied from the text\",\"evidence\":\"quote that contains the value\",\"page\":1}}]}}. kind is vehicle_insurance for a motor policy, cover schedule, or certificate; vehicle_registration for a licence or ownership card; vehicle_inspection for an inspection; cv for a curriculum vitae; otherwise unknown. field must be exactly one of plate_number, chassis_vin, document_number, owner_name, insured_party, issuer_name, make, model, manufacture_year, registration_category, issue_date, expiry_date, inspection_result. A policy reference is document_number. An automobile or plate number is plate_number. A 17 character chassis is chassis_vin. A cover end date is expiry_date. Copy every value and every quote from the text. Each evidence quote must be one short line, not the whole page. Return at most four fields. Do not invent a value. Text:\n{excerpt}"
    );
    let payload = serde_json::json!({
        "model": model,
        "prompt": prompt,
        "stream": false,
        "format": "json",
        "options": { "temperature": 0, "num_predict": 220 }
    });
    let answer = http_local_outcome(
        "POST",
        "/api/generate",
        Some(&payload.to_string()),
        Duration::from_secs(110),
    )?;
    let parsed = serde_json::from_str::<Value>(&answer).map_err(|_| "unavailable")?;
    parsed
        .get("response")
        .and_then(Value::as_str)
        .map(str::to_owned)
        .ok_or("unavailable")
}

pub fn local_document_json(excerpt: &str) -> Option<String> {
    let body = http_local("GET", "/api/ps", None, Duration::from_millis(400))?;
    let running = serde_json::from_str::<Value>(&body).ok()?;
    let model = running
        .get("models")
        .and_then(Value::as_array)?
        .iter()
        .filter_map(|item| item.get("name").and_then(Value::as_str))
        .find(|name| model_is_usable(name))?;
    let prompt = format!(
        "Return JSON only. kind is one of cpr, passport, residence_permit, lmra_work_permit, staff_contract, cv, cr_certificate, invoice, supplier_bill, unknown. evidence must be a short quote from the text. fields is an array of field, value, evidence, page. field is holder_name, document_number, branch, issue_date, or expiry_date. Copy values exactly from the text. Do not invent a value. Text:\n{excerpt}"
    );
    let payload = serde_json::json!({
        "model": model,
        "prompt": prompt,
        "stream": false,
        "format": "json"
    });
    let answer = http_local(
        "POST",
        "/api/generate",
        Some(&payload.to_string()),
        Duration::from_secs(8),
    )?;
    let parsed = serde_json::from_str::<Value>(&answer).ok()?;
    parsed
        .get("response")
        .and_then(Value::as_str)
        .map(str::to_owned)
}

fn local_suggestions(
    import_type: &str,
    unresolved: &[(String, Vec<String>)],
) -> (String, Vec<(String, String, String)>, usize) {
    if unresolved.is_empty() {
        return (
            "The local model was not asked. The header names were enough, and no cloud service was used.".to_owned(),
            Vec::new(),
            0,
        );
    }
    let pending = unresolved
        .iter()
        .map(|(header, _)| header.as_str())
        .collect::<Vec<_>>()
        .join(", ");
    let Some(model) = running_local_model() else {
        return (
            format!(
                "No local model is running. These fields still need a choice: {pending}. Documents that could be read from the file were kept. Nothing was sent off this computer."
            ),
            Vec::new(),
            0,
        );
    };
    let fields = import_parse::field_names(import_type).join(", ");
    let prompt = format!(
        "Return JSON only in this shape: {{\"mappings\":[{{\"header\":\"\",\"target\":\"\",\"evidence\":\"\"}}]}}. Copy header exactly from an unresolved header. target must be one of: {fields}. evidence must be a short quote copied from the source text. Do not rename a header to a target. Do not invent a header, a target, or a value. If no target fits, return {{\"mappings\":[]}}. Unresolved headers and source text: {}",
        unresolved
            .iter()
            .map(|(header, samples)| {
                format!(
                    "Unresolved header: {header}. Sample values: {}.",
                    samples.join(", ")
                )
            })
            .collect::<Vec<_>>()
            .join("; ")
    );
    let payload = serde_json::json!({
        "model": model,
        "prompt": prompt,
        "stream": false,
        "format": "json",
        "options": { "temperature": 0, "num_predict": 160 }
    });
    let Some(answer) = http_local(
        "POST",
        "/api/generate",
        Some(&payload.to_string()),
        Duration::from_secs(8),
    ) else {
        return (
            format!(
                "The local model did not answer in time. These fields still need a choice: {pending}. Recognition used the file text."
            ),
            Vec::new(),
            1,
        );
    };
    let parsed = serde_json::from_str::<Value>(&answer).ok();
    let text = parsed
        .as_ref()
        .and_then(|value| value.get("response"))
        .and_then(Value::as_str)
        .unwrap_or("");
    let suggestion = serde_json::from_str::<Value>(text).ok();
    let mut accepted = Vec::new();
    let allowed = import_parse::field_names(import_type)
        .into_iter()
        .collect::<HashSet<_>>();
    if let Some(rows) = suggestion
        .as_ref()
        .and_then(|value| value.get("mappings"))
        .and_then(Value::as_array)
    {
        for row in rows {
            let header = row
                .get("header")
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim();
            let target = row
                .get("target")
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim();
            let evidence = row
                .get("evidence")
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim();
            if unresolved.iter().any(|(item, _)| item == header)
                && allowed.contains(target)
                && !evidence.is_empty()
            {
                accepted.push((header.to_owned(), target.to_owned(), evidence.to_owned()));
            }
        }
    }
    (
        format!(
            "A local model ({model}) suggested leftover columns. Each suggestion was checked against the file. Nothing was posted. Fields still empty were not invented."
        ),
        accepted,
        1,
    )
}

fn running_local_model() -> Option<String> {
    let body = http_local("GET", "/api/ps", None, Duration::from_millis(400))?;
    first_usable_model(&body)
}

fn selected_local_model() -> Result<String, &'static str> {
    match http_local_outcome("GET", "/api/ps", None, Duration::from_secs(2)) {
        Ok(body) => {
            if let Some(model) = first_usable_model(&body) {
                return Ok(model);
            }
        }
        Err(error) => return Err(error),
    }
    let installed = http_local_outcome("GET", "/api/tags", None, Duration::from_secs(2))?;
    first_usable_model(&installed).ok_or("unavailable")
}

fn first_usable_model(body: &str) -> Option<String> {
    let value = serde_json::from_str::<Value>(body).ok()?;
    let models = value.get("models")?.as_array()?;
    let mut names = models
        .iter()
        .filter_map(|item| item.get("name").and_then(Value::as_str))
        .filter(|name| model_is_usable(name))
        .map(str::to_owned)
        .collect::<Vec<_>>();
    names.sort_by_key(|name| model_preference(name));
    names.into_iter().next()
}

fn model_preference(name: &str) -> u8 {
    let name = name.to_ascii_lowercase();
    if name.contains("7b") || name.contains("8b") {
        0
    } else if name.contains("3b") {
        1
    } else {
        2
    }
}

fn model_is_usable(name: &str) -> bool {
    let name = name.to_ascii_lowercase();
    if name.contains("70b")
        || name.contains("32b")
        || name.contains("14b")
        || name.contains("cloud")
    {
        return false;
    }
    name.contains("1b")
        || name.contains("3b")
        || name.contains("7b")
        || name.contains("8b")
        || name.contains("mini")
        || name.contains("small")
}

fn http_local(method: &str, path: &str, body: Option<&str>, timeout: Duration) -> Option<String> {
    http_local_outcome(method, path, body, timeout).ok()
}

fn http_local_outcome(
    method: &str,
    path: &str,
    body: Option<&str>,
    timeout: Duration,
) -> Result<String, &'static str> {
    let address: SocketAddr = "127.0.0.1:11434".parse().map_err(|_| "unavailable")?;
    let mut stream = TcpStream::connect_timeout(&address, Duration::from_millis(300))
        .map_err(|_| "unavailable")?;
    stream
        .set_read_timeout(Some(timeout))
        .map_err(|_| "unavailable")?;
    stream
        .set_write_timeout(Some(timeout))
        .map_err(|_| "unavailable")?;
    let length = body.map(str::len).unwrap_or(0);
    let request = format!(
        "{method} {path} HTTP/1.1\r\nHost: 127.0.0.1:11434\r\nContent-Type: application/json\r\nContent-Length: {length}\r\nConnection: close\r\n\r\n{}",
        body.unwrap_or("")
    );
    stream
        .write_all(request.as_bytes())
        .map_err(|error| local_io_class(&error))?;
    let mut buffer = Vec::new();
    let mut chunk = [0u8; 2048];
    loop {
        if buffer.len() > 262_144 {
            break;
        }
        match stream.read(&mut chunk) {
            Ok(0) => break,
            Ok(count) => buffer.extend_from_slice(&chunk[..count]),
            Err(error) => {
                if buffer.is_empty() {
                    return Err(local_io_class(&error));
                }
                break;
            }
        }
    }
    let text = String::from_utf8_lossy(&buffer);
    http_body(&text)
}

fn http_body(raw: &str) -> Result<String, &'static str> {
    let (headers, body) = raw.split_once("\r\n\r\n").ok_or("unavailable")?;
    if !headers.starts_with("HTTP/1.1 200") && !headers.starts_with("HTTP/1.0 200") {
        return Err("unavailable");
    }
    if headers
        .to_ascii_lowercase()
        .contains("transfer-encoding: chunked")
    {
        decode_chunks(body).ok_or("unavailable")
    } else {
        Ok(body.to_owned())
    }
}

fn decode_chunks(mut body: &str) -> Option<String> {
    let mut output = String::new();
    loop {
        let (size_line, rest) = body.split_once("\r\n")?;
        let size = usize::from_str_radix(size_line.split(';').next()?.trim(), 16).ok()?;
        if size == 0 {
            return Some(output);
        }
        if rest.len() < size {
            return None;
        }
        output.push_str(&rest[..size]);
        body = rest[size..].strip_prefix("\r\n")?;
    }
}

fn local_io_class(error: &std::io::Error) -> &'static str {
    match error.kind() {
        ErrorKind::TimedOut | ErrorKind::WouldBlock => "timed_out",
        _ => "unavailable",
    }
}

fn is_unmatched(document: &PreparedDocument) -> bool {
    document
        .issues
        .iter()
        .any(|issue| issue.code == "unmatched_line" || issue.code == "document_key")
}

fn is_line_field(field: &str) -> bool {
    matches!(
        field,
        "line_description"
            | "quantity"
            | "unit"
            | "unit_price"
            | "discount"
            | "tax_code"
            | "tax_percent"
            | "account_code"
            | "classification"
    )
}

fn same_party(left: &str, right: &str) -> bool {
    left.trim().eq_ignore_ascii_case(right.trim())
}

fn field_str<'a>(fields: &'a serde_json::Map<String, Value>, field: &str) -> &'a str {
    fields.get(field).and_then(Value::as_str).unwrap_or("")
}

fn plain_key(value: &str) -> String {
    let trimmed = value.trim();
    let Some(raw) = trimmed.strip_prefix("[number]") else {
        return trimmed.to_owned();
    };
    let raw = raw.trim();
    if let Some(whole) = raw.strip_suffix(".0") {
        if !whole.is_empty() && whole.chars().all(|character| character.is_ascii_digit()) {
            return whole.to_owned();
        }
    }
    raw.to_owned()
}

fn plain_key_if_key(field: &str, value: &str) -> String {
    if field == "document_key" || field == "reference" {
        plain_key(value)
    } else {
        value.to_owned()
    }
}

fn clean_document_keys(document: &mut PreparedDocument) {
    for field in ["document_key", "reference"] {
        if let Some(value) = document
            .fields
            .get(field)
            .and_then(Value::as_str)
            .map(str::to_owned)
        {
            let plain = plain_key(&value);
            if plain != value {
                document
                    .fields
                    .insert(field.to_owned(), Value::String(plain));
            }
        }
    }
}

/// Pick a company tax code from a file percent. A percent is used only when
/// exactly one active code has that rate. A 0% that could be zero-rated,
/// exempt, or out of scope is left for staff to choose: the percent alone
/// does not say which treatment applies.
pub fn choose_tax_code(percent: &str, codes: &[(&str, &str, &str)]) -> Option<String> {
    let wanted = normalize_percent(percent);
    if wanted.is_empty() {
        return None;
    }
    let matches: Vec<_> = codes
        .iter()
        .filter(|(_, _, rate)| normalize_percent(rate) == wanted)
        .collect();
    if matches.len() == 1 {
        Some(matches[0].0.to_owned())
    } else {
        None
    }
}

pub fn choose_account(codes: &[String]) -> Option<String> {
    if codes.len() == 1 {
        Some(codes[0].clone())
    } else {
        None
    }
}

/// Account substitution is only for expenses. Invoices and bills stay strict.
pub fn expense_books(import_type: &str) -> bool {
    import_type == "expenses"
}

pub fn expense_payee_rule(settlement: &str) -> &'static str {
    match settlement.trim() {
        "paid" => "review",
        "employee" => "required",
        _ => "choose_settlement",
    }
}

/// A paid row with no supplier stays in review when the file still has an
/// invoice number, a description, or a non-zero total.
pub fn paid_expense_needs_payee_review(
    settlement: &str,
    party: &str,
    invoice: &str,
    description: &str,
    total: &str,
) -> bool {
    if expense_payee_rule(settlement) != "review" || !party.trim().is_empty() {
        return false;
    }
    if !invoice.trim().is_empty() || !description.trim().is_empty() {
        return true;
    }
    let trimmed = total.trim();
    if trimmed.is_empty() {
        return false;
    }
    let body = trimmed.trim_start_matches('-').trim();
    match import_parse::read_amount(body, '.', ',') {
        Ok(read) => Decimal::from_str_exact(&read.canonical).is_ok_and(|amount| !amount.is_zero()),
        Err(_) => false,
    }
}

pub fn blank_payee_review_open(
    settlement: &str,
    party: &str,
    invoice: &str,
    description: &str,
    total: &str,
    decision: Option<&str>,
) -> bool {
    decision != Some("none")
        && paid_expense_needs_payee_review(settlement, party, invoice, description, total)
}

pub fn expense_source_line(
    date: &str,
    invoice: &str,
    description: &str,
    total: &str,
    status: &str,
) -> String {
    let parts = [date, invoice, description, total, status]
        .into_iter()
        .map(str::trim)
        .filter(|part| !part.is_empty())
        .collect::<Vec<_>>();
    if parts.is_empty() {
        "Extracted line: no supplier was read.".to_owned()
    } else {
        format!("Extracted line: {}", parts.join(" · "))
    }
}

pub fn party_from_wrap_note(note: &str) -> Option<&str> {
    let rest = note.split_once(": ")?.1;
    let marker = " was joined from wrapped lines.";
    let index = rest.find(marker)?;
    let name = rest[..index].trim();
    if name.is_empty() { None } else { Some(name) }
}

pub fn wrapped_party_needs_decision(note: &str, decision: Option<&str>) -> bool {
    note.lines().any(|line| {
        line.contains("was joined from wrapped lines")
            && party_from_wrap_note(line.trim()).is_some()
    }) && !matches!(decision, Some("use") | Some("create"))
}

pub fn attach_party_wrap_notes(documents: &mut [PreparedDocument], sheets: &[Sheet]) {
    let notes = sheets
        .iter()
        .flat_map(|sheet| sheet.notes.iter())
        .filter(|note| note.contains("was joined from wrapped lines"))
        .cloned()
        .collect::<Vec<_>>();
    if notes.is_empty() {
        return;
    }
    for document in documents.iter_mut() {
        let party = field_str(&document.fields, "party_name").trim();
        if party.is_empty() {
            continue;
        }
        let matched = notes
            .iter()
            .filter(|note| {
                party_from_wrap_note(note).is_some_and(|name| name.eq_ignore_ascii_case(party))
            })
            .cloned()
            .collect::<Vec<_>>();
        if matched.is_empty() {
            continue;
        }
        document.fields.insert(
            "party_wrap_note".to_owned(),
            Value::String(matched.join("\n")),
        );
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ExpenseHold {
    Write,
    PendingReview,
    AlreadyImported,
    LeaveOut,
}

pub fn expense_hold(action: &str, status: &str, review_codes: &[String]) -> ExpenseHold {
    if status == "committed" {
        return ExpenseHold::AlreadyImported;
    }
    let duplicate = review_codes.iter().any(|code| code == "duplicate_expense");
    if action == "skip" || status == "invalid" {
        return if duplicate {
            ExpenseHold::AlreadyImported
        } else {
            ExpenseHold::LeaveOut
        };
    }
    if !review_codes.is_empty() {
        ExpenseHold::PendingReview
    } else {
        ExpenseHold::Write
    }
}

pub fn expense_commit_notice(saved: u32, pending: u32, already: u32) -> String {
    let mut parts = Vec::new();
    if saved > 0 {
        let noun = if saved == 1 { "draft" } else { "drafts" };
        parts.push(format!("{saved} {noun} saved"));
    }
    if pending > 0 {
        let verb = if pending == 1 { "needs" } else { "need" };
        parts.push(format!("{pending} {verb} review"));
    }
    if already > 0 {
        parts.push(format!("{already} already imported"));
    }
    if parts.is_empty() {
        String::new()
    } else {
        format!("{}.", parts.join(" · "))
    }
}

pub fn expense_amount_outcome(amount: &str) -> &'static str {
    match import_parse::read_amount(amount.trim(), '.', ',') {
        Ok(read) => {
            let parsed = Decimal::from_str_exact(&read.canonical).unwrap_or(Decimal::ZERO);
            let signed = if read.negative { -parsed } else { parsed };
            if signed.is_sign_negative() {
                "left_out"
            } else {
                "kept"
            }
        }
        Err(_) => "left_out",
    }
}

/// A missing tax percent may use the company's only out-of-scope code.
/// A stated percent is not handled here and is never invented.
pub fn sole_missing_tax<'a>(
    codes: &'a [(&'a str, &'a str, &'a str)],
) -> Option<(&'a str, &'static str)> {
    let zero_rate =
        |rate: &str| Decimal::from_str_exact(rate.trim()).is_ok_and(|rate| rate == Decimal::ZERO);
    // A line with no tax in the file never gains VAT: a sole standard-rated
    // code would add 10% the source document did not charge.
    if codes.len() == 1 && zero_rate(codes[0].2) {
        return Some((codes[0].0, "it is the only tax code in this company"));
    }
    let out_of_scope: Vec<_> = codes.iter().filter(|row| row.1 == "out_of_scope").collect();
    if out_of_scope.len() == 1 {
        return Some((
            out_of_scope[0].0,
            "the file stated no tax and this is the only out-of-scope code",
        ));
    }
    let zero: Vec<_> = codes
        .iter()
        .filter(|row| Decimal::from_str_exact(row.2.trim()).is_ok_and(|rate| rate == Decimal::ZERO))
        .collect();
    if zero.len() == 1 {
        return Some((
            zero[0].0,
            "the file stated no tax and this is the only zero-rate code",
        ));
    }
    None
}

pub fn expense_account_used(code: &str) -> String {
    // Also used for the sales default, so it does not say "expense".
    format!(
        "Account {code} was used because it is the only account of that kind (running costs, or sales revenue) in this company."
    )
}

pub fn cash_account_used(code: &str) -> String {
    format!("Account {code} was used because it is the only cash account in this company.")
}

pub fn choose_expense_account() -> &'static str {
    "Choose an existing expense account for this line. The other expenses can still be saved."
}

pub fn choose_cash_account() -> &'static str {
    "Choose an existing cash account for this line. The other expenses can still be saved."
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AccountListing {
    pub code: String,
    pub name: String,
    pub reporting_category: String,
    pub cash: bool,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct AccountFill {
    pub expense_code: String,
    pub expense_rows: i64,
    pub cash_code: String,
    pub cash_rows: i64,
    pub choose_expense: i64,
    pub choose_cash: i64,
    pub changed: bool,
}

impl AccountFill {
    pub fn merge(&mut self, other: &AccountFill) {
        if self.expense_code.is_empty() {
            self.expense_code = other.expense_code.clone();
        }
        if self.cash_code.is_empty() {
            self.cash_code = other.cash_code.clone();
        }
        self.expense_rows += other.expense_rows;
        self.cash_rows += other.cash_rows;
        self.choose_expense += other.choose_expense;
        self.choose_cash += other.choose_cash;
        self.changed |= other.changed;
    }
}

pub fn account_fill_notes(fill: &AccountFill) -> Vec<String> {
    let mut notes = Vec::new();
    if fill.expense_rows > 0 && !fill.expense_code.is_empty() {
        notes.push(expense_account_used(&fill.expense_code));
    }
    if fill.cash_rows > 0 && !fill.cash_code.is_empty() {
        notes.push(cash_account_used(&fill.cash_code));
    }
    notes
}

enum AccountHit {
    Missing,
    One(String),
    Many,
}

enum AccountPlace {
    Keep(String),
    Use(String),
    Choose,
}

fn account_hit(value: &str, accounts: &[AccountListing]) -> AccountHit {
    let value = value.trim();
    if value.is_empty() {
        return AccountHit::Missing;
    }
    let mut codes = Vec::new();
    for account in accounts {
        if account.code.eq_ignore_ascii_case(value) || account.name.eq_ignore_ascii_case(value) {
            if !codes
                .iter()
                .any(|code: &String| code.eq_ignore_ascii_case(&account.code))
            {
                codes.push(account.code.clone());
            }
        }
    }
    match codes.as_slice() {
        [] => AccountHit::Missing,
        [code] => AccountHit::One(code.clone()),
        _ => AccountHit::Many,
    }
}

fn sole_codes(accounts: &[AccountListing], cash: bool) -> Vec<String> {
    let mut codes = Vec::new();
    for account in accounts {
        let keep = if cash {
            account.cash
        } else {
            account.reporting_category == "operating_expense"
        };
        if keep && !codes.iter().any(|code: &String| code == &account.code) {
            codes.push(account.code.clone());
        }
    }
    codes
}

fn place_account(current: &str, accounts: &[AccountListing], cash: bool) -> AccountPlace {
    match account_hit(current, accounts) {
        AccountHit::One(code) => AccountPlace::Keep(code),
        AccountHit::Many => AccountPlace::Choose,
        AccountHit::Missing => {
            let codes = sole_codes(accounts, cash);
            if codes.len() == 1 {
                AccountPlace::Use(codes[0].clone())
            } else {
                AccountPlace::Choose
            }
        }
    }
}

fn put_code(map: &mut Map<String, Value>, key: &str, code: &str) -> bool {
    let current = map.get(key).and_then(Value::as_str).unwrap_or("").trim();
    if current == code {
        return false;
    }
    map.insert(key.to_owned(), Value::String(code.to_owned()));
    true
}

fn clear_code(map: &mut Map<String, Value>, key: &str) -> bool {
    let current = map.get(key).and_then(Value::as_str).unwrap_or("").trim();
    if current.is_empty() {
        return false;
    }
    map.insert(key.to_owned(), Value::String(String::new()));
    true
}

/// Missing or unknown expense accounts use the company's only expense account.
/// A payment type that is not an account uses the only cash account.
/// Several accounts stay for the user. No account code is invented.
pub fn fill_expense_accounts(
    fields: &mut Map<String, Value>,
    lines: &mut [Map<String, Value>],
    accounts: &[AccountListing],
) -> AccountFill {
    let mut fill = AccountFill::default();
    for line in lines.iter_mut() {
        let current = line
            .get("account_code")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_owned();
        match place_account(&current, accounts, false) {
            AccountPlace::Keep(code) => {
                fill.changed |= put_code(line, "account_code", &code);
            }
            AccountPlace::Use(code) => {
                fill.changed |= put_code(line, "account_code", &code);
                fill.expense_code = code;
                fill.expense_rows += 1;
            }
            AccountPlace::Choose => {
                fill.changed |= clear_code(line, "account_code");
                fill.choose_expense += 1;
            }
        }
    }
    if field_str(fields, "settlement") == "paid" {
        let current = field_str(fields, "cash_account").to_owned();
        match place_account(&current, accounts, true) {
            AccountPlace::Keep(code) => {
                fill.changed |= put_code(fields, "cash_account", &code);
            }
            AccountPlace::Use(code) => {
                fill.changed |= put_code(fields, "cash_account", &code);
                fill.cash_code = code;
                fill.cash_rows += 1;
            }
            AccountPlace::Choose => {
                fill.changed |= clear_code(fields, "cash_account");
                fill.choose_cash += 1;
            }
        }
    }
    fill
}

pub fn fill_expense_documents(
    documents: &mut [PreparedDocument],
    accounts: &[AccountListing],
) -> AccountFill {
    let mut total = AccountFill::default();
    for document in documents {
        let part = fill_expense_accounts(&mut document.fields, &mut document.lines, accounts);
        if part.choose_expense > 0 {
            document.issues.push(import_parse::issue(
                "error",
                "account_code",
                choose_expense_account(),
                "Pick one of the expense accounts already in this company.",
                &document.sheet_name,
                document.source_rows.first().copied(),
                "account_code",
                "",
            ));
        }
        if part.choose_cash > 0 {
            document.issues.push(import_parse::issue(
                "error",
                "cash_account",
                choose_cash_account(),
                "Pick one of the cash or bank accounts already in this company.",
                &document.sheet_name,
                document.source_rows.first().copied(),
                "cash_account",
                "",
            ));
        }
        total.merge(&part);
    }
    total
}

fn relax_expense_blanks(documents: &mut [PreparedDocument], notes: &mut Vec<String>) {
    let mut blank_quantity = 0i64;
    let mut blank_description = 0i64;
    for document in documents {
        for line in &mut document.lines {
            let quantity = line
                .get("quantity")
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim();
            let price = line
                .get("unit_price")
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim();
            if quantity.is_empty() && !price.is_empty() {
                line.insert("quantity".to_owned(), Value::String("1".to_owned()));
                blank_quantity += 1;
            }
            let description = line
                .get("line_description")
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim();
            if description.is_empty() {
                blank_description += 1;
                line.insert(
                    "line_description".to_owned(),
                    Value::String("Expense".to_owned()),
                );
            }
        }
    }
    if blank_quantity > 0 {
        notes.push(format!(
            "{blank_quantity} expense lines had no quantity. They were saved with quantity 1. A quantity was not invented for an invoice or a bill."
        ));
    }
    if blank_description > 0 {
        notes.push("A blank description was saved as Expense.".to_owned());
    }
}

pub(crate) fn normalize_percent(value: &str) -> String {
    let trimmed = value.trim().trim_end_matches('%').trim();
    if trimmed.is_empty() {
        return String::new();
    }
    // Exact decimals: `10`, `10.0` and `10.000` match; `10.0000001` does not.
    match Decimal::from_str_exact(trimmed) {
        Ok(number) => number.normalize().to_string(),
        Err(_) => trimmed.to_owned(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::import_parse::{Cell, CellKind, ParseOptions, SourceRow, parse_upload};

    fn text_row(number: usize, values: &[&str]) -> SourceRow {
        SourceRow {
            number,
            hidden: false,
            cells: values
                .iter()
                .map(|value| Cell {
                    value: (*value).to_owned(),
                    kind: if value.is_empty() {
                        CellKind::Empty
                    } else {
                        CellKind::Text
                    },
                })
                .collect(),
        }
    }

    fn sheet(name: &str, rows: Vec<SourceRow>) -> Sheet {
        Sheet {
            name: name.to_owned(),
            kind: "worksheet".to_owned(),
            rows,
            notes: Vec::new(),
        }
    }

    fn sale_workbook() -> Vec<Sheet> {
        vec![
            sheet(
                "Sale Report",
                vec![
                    text_row(1, &["Sale Report"]),
                    text_row(
                        4,
                        &["Date", "Invoice No", "Party Name", "Total", "Due Date"],
                    ),
                    text_row(5, &["29/10/2026", "100", "Alpha", "15.000", "29/10/2026"]),
                    text_row(6, &["29/10/2026", "100", "Beta", "8.000", "29/10/2026"]),
                    text_row(7, &["01/02/2026", "200", "Alpha", "3.000", "01/02/2026"]),
                ],
            ),
            sheet(
                "Item Details",
                vec![
                    text_row(
                        1,
                        &[
                            "Date",
                            "Invoice No./Txn No.",
                            "Party",
                            "Item",
                            "Qty",
                            "UnitPrice",
                            "Tax %",
                        ],
                    ),
                    text_row(
                        2,
                        &["29/10/2026", "100", "Alpha", "Paint", "1", "10.000", "10"],
                    ),
                    text_row(
                        3,
                        &["29/10/2026", "100", "Alpha", "Labour", "1", "5.000", "10"],
                    ),
                    text_row(
                        4,
                        &["29/10/2026", "100", "Beta", "Parts", "2", "4.000", "0"],
                    ),
                    text_row(
                        5,
                        &["03/02/2026", "999", "Nobody", "Orphan", "1", "1.000", "0"],
                    ),
                ],
            ),
        ]
    }

    #[test]
    fn related_sheets_join_on_the_invoice_number_and_customer() {
        let sheets = sale_workbook();
        let analysis = analyze_workbook("customer_invoices", &sheets, &[]);
        assert_eq!(analysis.join, "header_lines");
        assert_eq!(analysis.date_order, Some(DateOrder::Dmy));
        let (documents, analysis) = documents_from_analysis(
            "customer_invoices",
            &sheets,
            &analysis,
            &AnalysisChoices::default(),
        )
        .unwrap();
        let invoices: Vec<_> = documents
            .iter()
            .filter(|document| !is_unmatched(document))
            .collect();
        assert_eq!(invoices.len(), 3);
        assert_eq!(analysis.unmatched_lines, 1);
        let alpha = invoices
            .iter()
            .find(|document| {
                field_str(&document.fields, "party_name") == "Alpha"
                    && field_str(&document.fields, "document_key") == "100"
            })
            .unwrap();
        assert_eq!(alpha.lines.len(), 2);
        assert!(
            alpha
                .lines
                .iter()
                .all(|line| line.get("quantity").is_some())
        );
        assert!(invoices.iter().any(|document| document.lines.is_empty()
            && document.issues.iter().any(|issue| issue.code == "lines")));
        assert!(documents.iter().any(|document| {
            document
                .issues
                .iter()
                .any(|issue| issue.code == "unmatched_line" && issue.message.contains("invoice"))
        }));
        assert_ne!(documents.len(), 4 + 5);
    }

    #[test]
    fn reordered_and_renamed_columns_still_join() {
        let sheets = vec![
            sheet(
                "Headers",
                vec![
                    text_row(1, &["Customer", "Invoice Number", "Date"]),
                    text_row(2, &["Alpha", "INV-9", "29/10/2026"]),
                ],
            ),
            sheet(
                "Lines",
                vec![
                    text_row(
                        1,
                        &["Qty", "Item", "Invoice No", "Party Name", "Unit Price"],
                    ),
                    text_row(2, &["2", "Work", "INV-9", "Alpha", "4.500"]),
                ],
            ),
        ];
        let analysis = analyze_workbook("customer_invoices", &sheets, &[]);
        let (documents, _) = documents_from_analysis(
            "customer_invoices",
            &sheets,
            &analysis,
            &AnalysisChoices::default(),
        )
        .unwrap();
        let invoice = documents
            .iter()
            .find(|document| !is_unmatched(document))
            .unwrap();
        assert_eq!(field_str(&invoice.fields, "document_key"), "INV-9");
        assert_eq!(invoice.lines.len(), 1);
        assert_eq!(
            invoice.lines[0].get("quantity").and_then(Value::as_str),
            Some("2.000")
        );
    }

    #[test]
    fn expense_category_amounts_use_the_file_total() {
        let sheets = vec![sheet(
            "Expense Report",
            vec![
                text_row(
                    1,
                    &[
                        "Date",
                        "Invoice No",
                        "Party Name",
                        "Category Name",
                        "Total Amount",
                        "Status",
                    ],
                ),
                text_row(2, &["01/01/2026", "1", "A", "Batelco", "10", "Paid"]),
                text_row(3, &["02/01/2026", "2", "B", "batelco", "2.500", "Paid"]),
                text_row(4, &["03/01/2026", "3", "C", "Petrol", "4", "Paid"]),
                text_row(5, &["04/01/2026", "", "", "", "1", "Paid"]),
            ],
        )];
        let analysis = analyze_workbook("expenses", &sheets, &[]);
        let (_, analysis) =
            documents_from_analysis("expenses", &sheets, &analysis, &AnalysisChoices::default())
                .unwrap();
        assert_eq!(
            analysis
                .category_totals
                .iter()
                .map(|row| format!("{} {} {}", row.category, row.amount, row.count))
                .collect::<Vec<_>>(),
            vec!["Batelco 12.500 2".to_owned(), "Petrol 4.000 1".to_owned(),]
        );
        let sales = analyze_workbook("customer_invoices", &sheets, &[]);
        let (_, sales) = documents_from_analysis(
            "customer_invoices",
            &sheets,
            &sales,
            &AnalysisChoices::default(),
        )
        .unwrap();
        assert!(sales.category_totals.is_empty());
        assert!(
            sales
                .notes
                .iter()
                .all(|note| note != "Amount in the file by category")
        );
        assert!(
            analysis.notes.iter().all(|note| {
                *note != "Amount in the file by category" && !note.contains(" · ")
            })
        );
    }

    #[test]
    fn an_expense_total_keeps_each_category_case() {
        let sheets = vec![sheet(
            "Expense Report",
            vec![
                text_row(
                    1,
                    &[
                        "Date",
                        "Invoice No",
                        "Party Name",
                        "Total Amount",
                        "Category Name",
                        "Description",
                        "Status",
                    ],
                ),
                text_row(
                    2,
                    &[
                        "15/03/2026",
                        "EXP-1",
                        "Gulf Press",
                        "10.000",
                        "Batelco",
                        "Phone",
                        "paid",
                    ],
                ),
                text_row(
                    3,
                    &[
                        "15/03/2026",
                        "EXP-2",
                        "Gulf Press",
                        "5.000",
                        "",
                        "No category",
                        "paid",
                    ],
                ),
                text_row(
                    4,
                    &[
                        "15/03/2026",
                        "EXP-3",
                        "Gulf Press",
                        "7.000",
                        "Mystery Levy",
                        "Unknown",
                        "paid",
                    ],
                ),
            ],
        )];
        let analysis = analyze_workbook("expenses", &sheets, &[]);
        assert!(
            analysis.sheets[0]
                .columns
                .iter()
                .any(|column| column.target == "expense_category")
        );
        assert!(
            analysis.sheets[0]
                .columns
                .iter()
                .any(|column| column.target == "settlement")
        );
        let (documents, _) =
            documents_from_analysis("expenses", &sheets, &analysis, &AnalysisChoices::default())
                .unwrap();
        assert_eq!(documents.len(), 3);
        assert!(documents.iter().all(|document| document.lines.len() == 1));
        assert!(
            documents
                .iter()
                .all(|document| { document.issues.iter().all(|issue| issue.code != "lines") })
        );
        assert_eq!(
            field_str(&documents[0].fields, "expense_category"),
            "Batelco"
        );
        assert_eq!(field_str(&documents[1].fields, "expense_category"), "");
        assert_eq!(
            field_str(&documents[2].fields, "expense_category"),
            "Mystery Levy"
        );
        assert_eq!(
            documents[0].lines[0]
                .get("unit_price")
                .and_then(Value::as_str),
            Some("10.000")
        );
        assert_eq!(field_str(&documents[0].fields, "settlement"), "paid");
    }

    #[test]
    fn expense_items_join_without_replacing_the_header_category() {
        let sheets = vec![
            sheet(
                "Expense Report",
                vec![
                    text_row(
                        1,
                        &[
                            "Date",
                            "Invoice No",
                            "Party Name",
                            "Total Amount",
                            "Category Name",
                        ],
                    ),
                    text_row(
                        2,
                        &["15/03/2026", "EXP-1", "Gulf Press", "15.000", "Batelco"],
                    ),
                    text_row(3, &["16/03/2026", "EXP-2", "Gulf Press", "8.000", ""]),
                    text_row(4, &["17/03/2026", "EXP-3", "Gulf Press", "9.000", ""]),
                ],
            ),
            sheet(
                "Item Details",
                vec![
                    text_row(
                        1,
                        &[
                            "Date",
                            "Order No.",
                            "Party Name",
                            "Item Name",
                            "Quantity",
                            "UnitPrice",
                            "Category Name",
                        ],
                    ),
                    text_row(
                        2,
                        &[
                            "15/03/2026",
                            "EXP-1",
                            "Gulf Press",
                            "Call",
                            "1",
                            "10.000",
                            "Warehouse Rent",
                        ],
                    ),
                    text_row(
                        3,
                        &[
                            "16/03/2026",
                            "EXP-2",
                            "Gulf Press",
                            "Rent",
                            "1",
                            "8.000",
                            "Warehouse Rent",
                        ],
                    ),
                    text_row(
                        4,
                        &[
                            "17/03/2026",
                            "EXP-3",
                            "Gulf Press",
                            "One",
                            "1",
                            "4.000",
                            "Batelco",
                        ],
                    ),
                    text_row(
                        5,
                        &[
                            "17/03/2026",
                            "EXP-3",
                            "Gulf Press",
                            "Two",
                            "1",
                            "5.000",
                            "Warehouse Rent",
                        ],
                    ),
                ],
            ),
        ];
        let analysis = analyze_workbook("expenses", &sheets, &[]);
        assert_eq!(analysis.join, "header_lines");
        let (documents, _) =
            documents_from_analysis("expenses", &sheets, &analysis, &AnalysisChoices::default())
                .unwrap();
        let named = documents
            .iter()
            .find(|document| field_str(&document.fields, "document_key") == "EXP-1")
            .unwrap();
        assert_eq!(field_str(&named.fields, "expense_category"), "Batelco");
        assert_eq!(named.lines.len(), 1);
        assert_eq!(
            named.lines[0]
                .get("expense_category")
                .and_then(Value::as_str),
            Some("Warehouse Rent")
        );
        let agreed = documents
            .iter()
            .find(|document| field_str(&document.fields, "document_key") == "EXP-2")
            .unwrap();
        assert_eq!(field_str(&agreed.fields, "expense_category"), "");
        assert_eq!(
            agreed.lines[0]
                .get("expense_category")
                .and_then(Value::as_str),
            Some("Warehouse Rent")
        );
        let mixed = documents
            .iter()
            .find(|document| field_str(&document.fields, "document_key") == "EXP-3")
            .unwrap();
        assert_eq!(field_str(&mixed.fields, "expense_category"), "");
        assert_eq!(mixed.lines.len(), 2);
    }

    #[test]
    fn a_summary_sheet_does_not_invent_lines() {
        let sheets = vec![sheet(
            "Sale Report",
            vec![
                text_row(1, &["Date", "Invoice No", "Party Name", "Total"]),
                text_row(2, &["29/10/2026", "15", "Alpha", "15.000"]),
            ],
        )];
        let analysis = analyze_workbook("customer_invoices", &sheets, &[]);
        let (documents, _) = documents_from_analysis(
            "customer_invoices",
            &sheets,
            &analysis,
            &AnalysisChoices::default(),
        )
        .unwrap();
        assert_eq!(documents.len(), 1);
        assert!(documents[0].lines.is_empty());
        assert!(
            documents[0]
                .issues
                .iter()
                .any(|issue| issue.code == "lines")
        );
    }

    #[test]
    fn ambiguous_dates_stay_a_question() {
        let sheets = vec![sheet(
            "Lines",
            vec![
                text_row(
                    1,
                    &["Date", "Invoice No", "Party", "Item", "Qty", "UnitPrice"],
                ),
                text_row(2, &["02/03/2026", "1", "Alpha", "Work", "1", "5"]),
                text_row(3, &["04/05/2026", "2", "Beta", "Work", "1", "5"]),
            ],
        )];
        let analysis = analyze_workbook("customer_invoices", &sheets, &[]);
        assert!(analysis.date_question);
        assert!(analysis.date_order.is_none());
    }

    #[test]
    fn the_same_number_for_two_customers_stays_two_invoices() {
        let sheets = sale_workbook();
        let analysis = analyze_workbook("customer_invoices", &sheets, &[]);
        let (documents, _) = documents_from_analysis(
            "customer_invoices",
            &sheets,
            &analysis,
            &AnalysisChoices::default(),
        )
        .unwrap();
        let shared: Vec<_> = documents
            .iter()
            .filter(|document| field_str(&document.fields, "document_key") == "100")
            .collect();
        assert_eq!(shared.len(), 2);
        assert_ne!(shared[0].source_key, shared[1].source_key);
    }

    #[test]
    fn the_real_sales_workbook_is_joined_when_the_file_is_present() {
        let path = r"C:\Users\DELL\Downloads\sales - january 1 to october 31-2026.xlsx";
        if !std::path::Path::new(path).exists() {
            eprintln!(
                "REAL FILE NOT VERIFIED: {path} is not on this computer. Fixture tests still ran."
            );
            return;
        }
        let bytes = std::fs::read(path).unwrap();
        let parsed = parse_upload("sales.xlsx", &bytes, &ParseOptions::default()).unwrap();
        let analysis = analyze_workbook("customer_invoices", &parsed.sheets, &[]);
        assert_eq!(
            analysis.join,
            "header_lines",
            "sheets: {:?}",
            analysis
                .sheets
                .iter()
                .map(|sheet| (&sheet.name, &sheet.role, &sheet.reason))
                .collect::<Vec<_>>()
        );
        let (documents, analysis) = documents_from_analysis(
            "customer_invoices",
            &parsed.sheets,
            &analysis,
            &AnalysisChoices::default(),
        )
        .unwrap();
        let invoices: Vec<_> = documents
            .iter()
            .filter(|document| !is_unmatched(document))
            .collect();
        assert_eq!(
            invoices.len(),
            267,
            "unmatched {}",
            analysis.unmatched_lines
        );
        assert!(
            invoices
                .iter()
                .all(|document| !field_str(&document.fields, "party_name").is_empty())
        );
        assert!(
            invoices
                .iter()
                .any(|document| !field_str(&document.fields, "file_total").is_empty())
        );
        assert!(invoices.iter().any(|document| document.lines.len() > 1));
        let max_lines = invoices
            .iter()
            .map(|document| document.lines.len())
            .max()
            .unwrap_or(0);
        assert!(max_lines <= 40, "one invoice has {max_lines} lines");
        let missing_due = invoices
            .iter()
            .filter(|document| field_str(&document.fields, "due_date").is_empty())
            .count();
        assert!(
            missing_due <= 1,
            "invoices without a due date: {missing_due}"
        );
        let line_rows: usize = invoices.iter().map(|document| document.lines.len()).sum();
        assert!(line_rows > invoices.len());
        assert!(
            analysis
                .tax_rates
                .iter()
                .any(|rate| rate == "10" || rate == "0")
        );
    }

    #[test]
    fn tax_percent_uses_one_matching_company_code() {
        let codes = [
            ("EXEMPT", "exempt", "0.000"),
            ("NOTAX", "out_of_scope", "0"),
            ("VAT10", "standard", "10.000"),
            ("ZERO", "zero_rated", "0.000"),
        ];
        assert_eq!(choose_tax_code("10", &codes).as_deref(), Some("VAT10"));
        assert!(
            choose_tax_code("0", &codes).is_none(),
            "0% could be exempt, zero-rated, or out of scope"
        );
        assert_eq!(
            choose_tax_code(
                "0",
                &[("ZERO", "zero_rated", "0"), ("VAT10", "standard", "10")]
            )
            .as_deref(),
            Some("ZERO")
        );
        assert!(choose_tax_code("", &codes).is_none());
        assert_eq!(sole_missing_tax(&codes).map(|row| row.0), Some("NOTAX"));
        let two_out = [
            ("NOTAX", "out_of_scope", "0"),
            ("OUT2", "out_of_scope", "0"),
            ("VAT10", "standard", "10"),
        ];
        assert!(sole_missing_tax(&two_out).is_none());
        // A file line without tax must not gain 10% from a sole VAT10 code.
        assert!(sole_missing_tax(&[("VAT10", "standard", "10.000")]).is_none());
        assert_eq!(
            sole_missing_tax(&[("NOTAX", "out_of_scope", "0.000")]).map(|row| row.0),
            Some("NOTAX")
        );
        assert_eq!(normalize_percent("10.000"), "10");
        assert_eq!(normalize_percent("10%"), "10");
        assert_eq!(normalize_percent("0.00"), "0");
        assert_eq!(
            normalize_percent("10.0000000000000001"),
            "10.0000000000000001"
        );
        assert_eq!(
            choose_tax_code("10.0000000000000001", &[("VAT10", "standard", "10.000")]),
            None
        );
        assert_eq!(
            choose_account(&["4000".to_owned()]).as_deref(),
            Some("4000")
        );
        assert!(choose_account(&["4000".to_owned(), "7000".to_owned()]).is_none());
        assert!(!expense_books("customer_invoices"));
        assert!(!expense_books("supplier_bills"));
        assert!(expense_books("expenses"));
    }

    #[test]
    fn staff_columns_stay_staff_and_a_cv_is_not_an_invoice() {
        let sheets = vec![sheet(
            "Staff",
            vec![
                text_row(1, &["Name", "Staff number", "Email"]),
                text_row(2, &["Farzeen", "S-1", "farzeen@example.com"]),
            ],
        )];
        let analysis = analyze_workbook("staff_records", &sheets, &[]);
        assert!(analysis.sheets.iter().any(|plan| plan.included));
        let (documents, analysis) = documents_from_analysis(
            "staff_records",
            &sheets,
            &analysis,
            &AnalysisChoices::default(),
        )
        .unwrap();
        assert_eq!(documents.len(), 1);
        assert_eq!(field_str(&documents[0].fields, "name"), "Farzeen");
        assert_eq!(field_str(&documents[0].fields, "staff_number"), "S-1");
        assert!(
            documents[0]
                .issues
                .iter()
                .all(|issue| issue.code != "lines")
        );
        assert!(analysis.notes.iter().all(|note| !note.contains("invoice")));
        let cv = vec![sheet("Page 1", vec![text_row(1, &["Curriculum vitae"])])];
        let analysis = analyze_workbook("staff_records", &cv, &[]);
        let error =
            documents_from_analysis("staff_records", &cv, &analysis, &AnalysisChoices::default())
                .unwrap_err();
        assert!(error.message.contains("staff"));
        assert!(!error.message.contains("invoice"));
    }

    #[test]
    fn a_bill_sheet_is_not_described_as_an_invoice() {
        let sheets = vec![sheet("Bills", vec![text_row(1, &["Memo"])])];
        let analysis = analyze_workbook("supplier_bills", &sheets, &[]);
        let error = documents_from_analysis(
            "supplier_bills",
            &sheets,
            &analysis,
            &AnalysisChoices::default(),
        )
        .unwrap_err();
        assert!(error.message.contains("bill"));
        assert!(!error.message.contains("invoice"));
    }

    #[test]
    fn a_bill_line_is_described_as_a_bill() {
        let sheets = vec![
            sheet(
                "Bills",
                vec![
                    text_row(1, &["Supplier", "Bill No", "Date", "Total"]),
                    text_row(2, &["Gulf Press", "B-1", "15/03/2026", "10.000"]),
                ],
            ),
            sheet(
                "Items",
                vec![
                    text_row(1, &["Bill No", "Item", "Qty", "Price"]),
                    text_row(2, &["B-9", "Paper", "1", "10.000"]),
                ],
            ),
        ];
        let analysis = analyze_workbook("supplier_bills", &sheets, &[]);
        assert_eq!(analysis.join, "header_lines");
        let (documents, _) = documents_from_analysis(
            "supplier_bills",
            &sheets,
            &analysis,
            &AnalysisChoices::default(),
        )
        .unwrap();
        let line = documents
            .iter()
            .find(|document| {
                document
                    .issues
                    .iter()
                    .any(|issue| issue.code == "unmatched_line")
            })
            .unwrap();
        let message = &line
            .issues
            .iter()
            .find(|issue| issue.code == "unmatched_line")
            .unwrap()
            .message;
        assert!(message.contains("bill"));
        assert!(!message.contains("invoice"));
    }

    #[test]
    fn an_expense_whose_description_starts_with_total_is_kept() {
        let sheets = vec![
            sheet(
                "Expense Report",
                vec![
                    text_row(
                        1,
                        &[
                            "Date",
                            "Invoice No",
                            "Party Name",
                            "Category Name",
                            "Total Amount",
                            "Status",
                            "Description",
                        ],
                    ),
                    text_row(
                        2,
                        &[
                            "11/01/2026",
                            "319",
                            "",
                            "SHIPMENT",
                            "111",
                            "Paid",
                            "TOTAL 115.Amount due to OSL is 111",
                        ],
                    ),
                ],
            ),
            sheet(
                "Item Details",
                vec![
                    text_row(1, &["Order No.", "Item Name", "Quantity", "UnitPrice"]),
                    text_row(2, &["", "Fuel", "1", "4"]),
                    text_row(3, &["319", "Labour", "1", "61"]),
                ],
            ),
        ];
        let analysis = analyze_workbook("expenses", &sheets, &[]);
        let (documents, analysis) =
            documents_from_analysis("expenses", &sheets, &analysis, &AnalysisChoices::default())
                .unwrap();
        let expense = documents
            .iter()
            .find(|document| field_str(&document.fields, "document_key") == "319")
            .unwrap();
        assert_eq!(field_str(&expense.fields, "expense_category"), "SHIPMENT");
        assert_eq!(expense.lines.len(), 1);
        assert_eq!(
            expense.lines[0]
                .get("line_description")
                .and_then(Value::as_str),
            Some("Labour")
        );
        assert!(documents.iter().all(|document| {
            document
                .issues
                .iter()
                .all(|issue| issue.code != "unmatched_line")
        }));
        assert_eq!(analysis.unmatched_lines, 0);
        assert!(
            analysis
                .notes
                .iter()
                .any(|note| note.contains("1 item rows were not attached"))
        );
    }

    fn vyapar_expense_workbook(headers: &[[&str; 4]], items: &[[&str; 8]]) -> Vec<Sheet> {
        let mut report = vec![text_row(
            1,
            &[
                "Date",
                "Invoice No",
                "Party Name",
                "Category Name",
                "Total Amount",
                "Status",
            ],
        )];
        for (offset, row) in headers.iter().enumerate() {
            let [date, party, category, total] = *row;
            report.push(text_row(
                offset + 2,
                &[date, "", party, category, total, "Paid"],
            ));
        }
        let mut lines = vec![text_row(
            1,
            &[
                "Date",
                "Order No.",
                "Party Name",
                "Category Name",
                "Item Name",
                "Quantity",
                "UnitPrice",
                "Tax Percent",
                "Tax",
                "Amount",
            ],
        )];
        for (offset, row) in items.iter().enumerate() {
            let [date, party, category, item, quantity, price, tax, amount] = *row;
            let percent = if tax.is_empty() || tax == "0" {
                "0"
            } else {
                "10"
            };
            lines.push(text_row(
                offset + 2,
                &[
                    date, "", party, category, item, quantity, price, percent, tax, amount,
                ],
            ));
        }
        vec![
            sheet("Expense Report", report),
            sheet("Item Details", lines),
        ]
    }

    fn expense_lines_of(documents: &[PreparedDocument], party: &str, total: &str) -> Vec<String> {
        documents
            .iter()
            .find(|document| {
                field_str(&document.fields, "party_name") == party
                    && money_amount(field_str(&document.fields, "file_total"))
                        == money_amount(total)
            })
            .unwrap_or_else(|| panic!("no expense {party} {total}"))
            .lines
            .iter()
            .map(|line| {
                format!(
                    "{}|{}|{}|{}|{}",
                    line.get("line_description")
                        .and_then(Value::as_str)
                        .unwrap_or(""),
                    line.get("quantity").and_then(Value::as_str).unwrap_or(""),
                    line.get("unit_price").and_then(Value::as_str).unwrap_or(""),
                    line.get("tax_amount").and_then(Value::as_str).unwrap_or(""),
                    line.get("line_amount")
                        .and_then(Value::as_str)
                        .unwrap_or(""),
                )
            })
            .collect()
    }

    /// Victory 1 Feb 2026 shared its date and category with two other
    /// suppliers, so its five VAT item rows were dropped and it became one
    /// 0% line of 660.000. The party on the item rows decides.
    #[test]
    fn item_rows_stay_with_the_supplier_that_sold_them() {
        let day = "01/02/2026";
        let sheets = vyapar_expense_workbook(
            &[
                [day, "ROLANDA CHOCOLATES & FLOWERS", "Other Exp", "105"],
                [day, "AL SHEROOQ PRINTING HOUSE", "Other Exp", "17.6"],
                [day, "VICTORY GENERAL TRADING CO W.L.L", "Other Exp", "660"],
            ],
            &[
                [
                    day,
                    "ROLANDA CHOCOLATES & FLOWERS",
                    "Other Exp",
                    "HAND BOQUET",
                    "1",
                    "81.818",
                    "8.182",
                    "90",
                ],
                [
                    day,
                    "ROLANDA CHOCOLATES & FLOWERS",
                    "Other Exp",
                    "HAND BOQUET",
                    "1",
                    "13.636",
                    "1.364",
                    "15",
                ],
                [
                    day,
                    "AL SHEROOQ PRINTING HOUSE",
                    "Other Exp",
                    "ID CARDS",
                    "320",
                    "0.05",
                    "1.6",
                    "17.6",
                ],
                [
                    day,
                    "VICTORY GENERAL TRADING CO W.L.L",
                    "Other Exp",
                    "CRYSTAL SCD01 A",
                    "4",
                    "20",
                    "8",
                    "88",
                ],
                [
                    day,
                    "VICTORY GENERAL TRADING CO W.L.L",
                    "Other Exp",
                    "CRYSTAL PSA",
                    "19",
                    "15",
                    "28.5",
                    "313.5",
                ],
                [
                    day,
                    "VICTORY GENERAL TRADING CO W.L.L",
                    "Other Exp",
                    "FALCON SMALL",
                    "4",
                    "20",
                    "8",
                    "88",
                ],
                [
                    day,
                    "VICTORY GENERAL TRADING CO W.L.L",
                    "Other Exp",
                    "SHIP 6221M",
                    "2",
                    "48.5",
                    "9.7",
                    "106.7",
                ],
                [
                    day,
                    "VICTORY GENERAL TRADING CO W.L.L",
                    "Other Exp",
                    "CAMEL AND PALM",
                    "1",
                    "58",
                    "5.8",
                    "63.8",
                ],
            ],
        );
        let analysis = analyze_workbook("expenses", &sheets, &[]);
        let (documents, summary) =
            documents_from_analysis("expenses", &sheets, &analysis, &AnalysisChoices::default())
                .unwrap();
        let victory = expense_lines_of(&documents, "VICTORY GENERAL TRADING CO W.L.L", "660");
        assert_eq!(victory.len(), 5, "{victory:?}");
        assert!(victory[0].starts_with("CRYSTAL SCD01 A|4"), "{victory:?}");
        assert!(
            victory.iter().all(|line| !line.starts_with("Expense|")),
            "{victory:?}"
        );
        let vat: Decimal = documents
            .iter()
            .find(|document| field_str(&document.fields, "party_name").starts_with("VICTORY"))
            .unwrap()
            .lines
            .iter()
            .map(|line| {
                money_amount(line.get("tax_amount").and_then(Value::as_str).unwrap()).unwrap()
            })
            .sum();
        assert_eq!(vat, Decimal::new(60_000, 3));
        assert_eq!(
            expense_lines_of(&documents, "ROLANDA CHOCOLATES & FLOWERS", "105").len(),
            2
        );
        assert_eq!(
            expense_lines_of(&documents, "AL SHEROOQ PRINTING HOUSE", "17.6").len(),
            1
        );
        assert!(
            summary
                .notes
                .iter()
                .all(|note| !note.contains("item rows were not attached")),
            "{:?}",
            summary.notes
        );
    }

    /// OSL Cargo had two expenses on 17 Mar 2026 (111 and 50.5). The item
    /// rows split into consecutive runs that add up to each total exactly.
    #[test]
    fn two_expenses_of_one_supplier_split_only_by_exact_item_totals() {
        let day = "17/03/2026";
        let osl = "OSL CARGO CLEARANCE";
        let sheets = vyapar_expense_workbook(
            &[
                [day, osl, "SHIPMENT", "111"],
                [day, osl, "SHIPMENT", "50.5"],
            ],
            &[
                [day, osl, "SHIPMENT", "clearance", "1", "15", "0", "15"],
                [
                    day,
                    osl,
                    "SHIPMENT",
                    "transport charge",
                    "1",
                    "32",
                    "0",
                    "32",
                ],
                [day, osl, "SHIPMENT", "LABOUR CHARGE", "1", "64", "0", "64"],
                [day, osl, "SHIPMENT", "clearance", "1", "15", "0", "15"],
                [
                    day,
                    osl,
                    "SHIPMENT",
                    "transport charge",
                    "1",
                    "32",
                    "0",
                    "32",
                ],
                [day, osl, "SHIPMENT", "bayan charge", "1", "3.5", "0", "3.5"],
            ],
        );
        let analysis = analyze_workbook("expenses", &sheets, &[]);
        let (documents, _) =
            documents_from_analysis("expenses", &sheets, &analysis, &AnalysisChoices::default())
                .unwrap();
        let first = expense_lines_of(&documents, osl, "111");
        let second = expense_lines_of(&documents, osl, "50.5");
        assert_eq!(first.len(), 3, "{first:?}");
        assert!(first[2].starts_with("LABOUR CHARGE"), "{first:?}");
        assert_eq!(second.len(), 3, "{second:?}");
        assert!(second[2].starts_with("bayan charge"), "{second:?}");
    }

    #[test]
    fn items_that_do_not_add_up_are_not_split_between_expenses() {
        let day = "17/03/2026";
        let osl = "OSL CARGO CLEARANCE";
        let sheets = vyapar_expense_workbook(
            &[[day, osl, "SHIPMENT", "100"], [day, osl, "SHIPMENT", "50"]],
            &[
                [day, osl, "SHIPMENT", "a", "1", "60", "0", "60"],
                [day, osl, "SHIPMENT", "b", "1", "60", "0", "60"],
                [day, osl, "SHIPMENT", "c", "1", "30", "0", "30"],
            ],
        );
        let analysis = analyze_workbook("expenses", &sheets, &[]);
        let (documents, summary) =
            documents_from_analysis("expenses", &sheets, &analysis, &AnalysisChoices::default())
                .unwrap();
        for total in ["100", "50"] {
            let lines = expense_lines_of(&documents, osl, total);
            assert_eq!(lines.len(), 1, "{lines:?}");
            assert!(lines[0].starts_with("Expense|1.000|"), "{lines:?}");
        }
        assert!(
            summary
                .notes
                .iter()
                .any(|note| note.contains("3 item rows were not attached")),
            "{:?}",
            summary.notes
        );
    }

    #[test]
    fn consecutive_runs_need_every_total_and_every_item() {
        let close = Decimal::new(2, 2);
        let amount = |text: &str| Some(Decimal::from_str_exact(text).unwrap());
        let totals = [Decimal::new(111, 0), Decimal::new(505, 1)];
        let items = [
            amount("15"),
            amount("32"),
            amount("64"),
            amount("15"),
            amount("32"),
            amount("3.5"),
        ];
        assert_eq!(
            consecutive_runs(&totals, &items, close),
            Some(vec![vec![0, 1, 2], vec![3, 4, 5]])
        );
        assert_eq!(consecutive_runs(&totals, &items[..5], close), None);
        assert_eq!(consecutive_runs(&totals[..1], &items, close), None);
        let mut gap = items;
        gap[3] = None;
        assert_eq!(consecutive_runs(&totals, &gap, close), None);
    }

    #[test]
    fn an_expense_without_an_order_number_keeps_the_item_tax() {
        let sheets = vec![
            sheet(
                "Expense Report",
                vec![
                    text_row(
                        1,
                        &[
                            "Date",
                            "Invoice No",
                            "Party Name",
                            "Category Name",
                            "Total Amount",
                            "Status",
                        ],
                    ),
                    text_row(2, &["01/01/2026", "", "", "Petrol", "4", "Paid"]),
                ],
            ),
            sheet(
                "Item Details",
                vec![
                    text_row(
                        1,
                        &[
                            "Date",
                            "Order No.",
                            "Category Name",
                            "Item Name",
                            "Quantity",
                            "UnitPrice",
                            "Tax Percent",
                            "Amount",
                        ],
                    ),
                    text_row(
                        2,
                        &["01/01/2026", "", "Petrol", "Fuel", "1", "4", "10", "4"],
                    ),
                ],
            ),
        ];
        let analysis = analyze_workbook("expenses", &sheets, &[]);
        let (documents, _) =
            documents_from_analysis("expenses", &sheets, &analysis, &AnalysisChoices::default())
                .unwrap();
        let expense = documents
            .iter()
            .find(|document| field_str(&document.fields, "expense_category") == "Petrol")
            .unwrap();
        assert_eq!(
            expense.lines[0].get("tax_percent").and_then(Value::as_str),
            Some("10")
        );
        assert!(
            expense
                .issues
                .iter()
                .all(|issue| issue.code != "unmatched_line")
        );
    }

    #[test]
    fn wrapped_party_note_stays_on_the_review_list() {
        let mut report = sheet(
            "Expense Report",
            vec![
                text_row(1, &["Date", "Invoice No", "Party Name", "Total"]),
                text_row(2, &["03/01/2026", "1", "Cold Store", "2.000"]),
            ],
        );
        report.notes.push(
            "Page 4: Cold Store was joined from wrapped lines. Review this supplier before import."
                .to_owned(),
        );
        let analysis = analyze_workbook("expenses", &[report.clone()], &[]);
        assert!(
            analysis.notes.iter().any(|note| {
                note.contains("Page 4:")
                    && note.contains("Cold Store")
                    && note.contains("was joined from wrapped lines")
            }),
            "{:?}",
            analysis.notes
        );
        let (documents, _) = documents_from_analysis(
            "expenses",
            &[report],
            &analysis,
            &AnalysisChoices::default(),
        )
        .unwrap();
        assert!(
            documents[0]
                .fields
                .get("party_wrap_note")
                .and_then(Value::as_str)
                .is_some_and(|note| note.contains("Cold Store"))
        );
    }

    #[test]
    fn expense_import_review_keeps_blank_payees_wraps_and_reports_the_rest() {
        assert!(paid_expense_needs_payee_review(
            "paid",
            "",
            "FIL-BLANK",
            "",
            "1.000"
        ));
        assert!(blank_payee_review_open(
            "paid",
            "",
            "FIL-BLANK",
            "Fuel",
            "0",
            None
        ));
        assert!(!blank_payee_review_open(
            "paid",
            "",
            "FIL-BLANK",
            "Fuel",
            "0",
            Some("none")
        ));
        assert!(!paid_expense_needs_payee_review("paid", "", "", "", "0"));
        assert!(!paid_expense_needs_payee_review("paid", "", "", "", ""));
        assert!(!paid_expense_needs_payee_review(
            "employee",
            "",
            "FIL-BLANK",
            "Fuel",
            "1.000"
        ));
        assert!(!paid_expense_needs_payee_review(
            "paid", "Lama", "FIL-1", "Fuel", "1.000"
        ));
        assert_eq!(
            expense_source_line("2026-01-04", "FIL-BLANK", "Paper", "5.000", "paid"),
            "Extracted line: 2026-01-04 · FIL-BLANK · Paper · 5.000 · paid"
        );

        let note =
            "Page 4: Cold Store was joined from wrapped lines. Review this supplier before import.";
        assert_eq!(party_from_wrap_note(note), Some("Cold Store"));
        assert!(wrapped_party_needs_decision(note, None));
        assert!(wrapped_party_needs_decision(note, Some("none")));
        assert!(!wrapped_party_needs_decision(note, Some("use")));
        assert!(!wrapped_party_needs_decision(note, Some("create")));

        let mut report = sheet(
            "Expense Report",
            vec![
                text_row(
                    1,
                    &[
                        "Date",
                        "Invoice No",
                        "Party Name",
                        "Total Amount",
                        "Status",
                        "Description",
                    ],
                ),
                text_row(
                    2,
                    &["03/01/2026", "1", "Cold Store", "2.000", "Paid", "Ice"],
                ),
                text_row(
                    3,
                    &["04/01/2026", "2", "Cold Store", "3.000", "Paid", "Ice"],
                ),
                text_row(
                    4,
                    &["05/01/2026", "3", "Gulf Press", "4.000", "Paid", "Print"],
                ),
                text_row(
                    5,
                    &["06/01/2026", "FIL-BLANK", "", "5.000", "Paid", "Paper"],
                ),
            ],
        );
        report.notes.push(note.to_owned());
        let analysis = analyze_workbook("expenses", &[report.clone()], &[]);
        let (documents, _) = documents_from_analysis(
            "expenses",
            &[report],
            &analysis,
            &AnalysisChoices::default(),
        )
        .unwrap();
        let wrapped: Vec<_> = documents
            .iter()
            .filter(|document| {
                field_str(&document.fields, "party_wrap_note").contains("Cold Store")
            })
            .collect();
        assert_eq!(wrapped.len(), 2);
        assert_eq!(
            field_str(&wrapped[0].fields, "party_name").to_lowercase(),
            field_str(&wrapped[1].fields, "party_name").to_lowercase()
        );
        assert!(documents.iter().any(|document| {
            field_str(&document.fields, "party_name") == "Gulf Press"
                && field_str(&document.fields, "party_wrap_note").is_empty()
        }));
        assert!(documents.iter().any(|document| {
            field_str(&document.fields, "document_key") == "FIL-BLANK"
                && field_str(&document.fields, "party_name").is_empty()
                && paid_expense_needs_payee_review("paid", "", "FIL-BLANK", "Paper", "5.000")
        }));

        assert_eq!(
            expense_hold("create", "valid", &["payee_missing".to_owned()]),
            ExpenseHold::PendingReview
        );
        assert_eq!(
            expense_hold("create", "valid", &["wrapped_party".to_owned()]),
            ExpenseHold::PendingReview
        );
        assert_eq!(
            expense_hold("create", "valid", &["total_difference".to_owned()]),
            ExpenseHold::PendingReview
        );
        assert_eq!(expense_hold("create", "valid", &[]), ExpenseHold::Write);
        assert_eq!(
            expense_hold("skip", "valid", &["duplicate_expense".to_owned()]),
            ExpenseHold::AlreadyImported
        );
        assert_eq!(
            expense_hold("create", "committed", &[]),
            ExpenseHold::AlreadyImported
        );
        assert_eq!(
            expense_hold("skip", "invalid", &["lines".to_owned()]),
            ExpenseHold::LeaveOut
        );
        assert_eq!(
            expense_commit_notice(8, 2, 1),
            "8 drafts saved · 2 need review · 1 already imported."
        );
        assert_eq!(
            expense_commit_notice(1, 1, 0),
            "1 draft saved · 1 needs review."
        );
        assert_eq!(
            expense_commit_notice(3, 1, 0),
            "3 drafts saved · 1 needs review."
        );
        assert_eq!(expense_commit_notice(0, 2, 0), "2 need review.");
        let partial = expense_commit_notice(3, 1, 1);
        assert!(partial.starts_with("3 drafts saved · "));
        assert!(partial.contains("1 needs review"));
        assert!(partial.contains("1 already imported"));
        assert!(!partial.contains("Imported"));

        let kind = import_parse::import_type("expenses").unwrap();
        assert!(kind.saves_draft);
        assert!(!kind.posts_immediately);
        assert_eq!(kind.note, "Saves draft expenses. It does not post them.");
    }

    #[test]
    fn a_printer_bill_for_nex_keeps_the_printer_as_the_payee() {
        let sheets = vec![sheet(
            "Bills",
            vec![
                text_row(
                    1,
                    &["Customer", "Supplier", "Invoice", "Item", "Qty", "Price"],
                ),
                text_row(2, &["NEX", "Gulf Press", "PR-1", "Print", "1", "10.000"]),
            ],
        )];
        let analysis = analyze_workbook("supplier_bills", &sheets, &[]);
        let (documents, _) = documents_from_analysis(
            "supplier_bills",
            &sheets,
            &analysis,
            &AnalysisChoices::default(),
        )
        .unwrap();
        let bill = documents
            .iter()
            .find(|document| !is_unmatched(document))
            .expect("bill");
        assert_eq!(field_str(&bill.fields, "party_name"), "Gulf Press");
        assert_eq!(field_str(&bill.fields, "customer_attribution"), "NEX");
        assert_eq!(field_str(&bill.fields, "document_key"), "PR-1");
    }

    #[test]
    fn a_card_expense_without_an_invoice_keeps_its_category() {
        let sheets = vec![
            sheet(
                "Expense Report",
                vec![
                    text_row(
                        1,
                        &[
                            "Date",
                            "Invoice No",
                            "Party Name",
                            "Category Name",
                            "Payment Type",
                            "Total Amount",
                            "Status",
                            "Description",
                        ],
                    ),
                    text_row(
                        2,
                        &[
                            "01/01/2026",
                            "",
                            "",
                            "Batelco",
                            "Cash",
                            "7.54",
                            "Paid",
                            "Phone",
                        ],
                    ),
                ],
            ),
            sheet(
                "Item Details",
                vec![text_row(
                    1,
                    &[
                        "Date",
                        "Order No.",
                        "Party Name",
                        "Item Name",
                        "Quantity",
                        "UnitPrice",
                    ],
                )],
            ),
        ];
        let analysis = analyze_workbook("expenses", &sheets, &[]);
        assert_eq!(analysis.join, "header_lines");
        let (documents, _) =
            documents_from_analysis("expenses", &sheets, &analysis, &AnalysisChoices::default())
                .unwrap();
        let expense = documents
            .iter()
            .find(|document| !is_unmatched(document))
            .unwrap();
        assert_eq!(field_str(&expense.fields, "expense_category"), "Batelco");
        assert_eq!(field_str(&expense.fields, "settlement"), "paid");
        assert_eq!(field_str(&expense.fields, "cash_account"), "Cash");
        assert_eq!(expense.lines.len(), 1);
        assert!(expense.issues.iter().all(|issue| issue.code != "lines"));
    }

    #[test]
    fn the_real_expense_workbook_keeps_categories_when_the_file_is_present() {
        let path = r"C:\Users\DELL\Downloads\exp jan 1 to 30 sep.xlsx";
        if !std::path::Path::new(path).exists() {
            eprintln!(
                "REAL FILE NOT VERIFIED: {path} is not on this computer. Fixture tests still ran."
            );
            return;
        }
        let started = std::time::Instant::now();
        let bytes = std::fs::read(path).unwrap();
        let parsed = parse_upload("expenses.xlsx", &bytes, &ParseOptions::default()).unwrap();
        let analysis = analyze_workbook("expenses", &parsed.sheets, &[]);
        assert_eq!(analysis.join, "header_lines");
        let header = analysis
            .sheets
            .iter()
            .find(|sheet| sheet.name == "Expense Report")
            .unwrap();
        assert!(
            header
                .columns
                .iter()
                .any(|column| column.target == "expense_category")
        );
        assert!(
            header
                .columns
                .iter()
                .any(|column| column.target == "settlement")
        );
        assert!(
            header
                .columns
                .iter()
                .any(|column| column.target == "cash_account")
        );
        let (documents, analysis) = documents_from_analysis(
            "expenses",
            &parsed.sheets,
            &analysis,
            &AnalysisChoices::default(),
        )
        .unwrap();
        let expenses: Vec<_> = documents
            .iter()
            .filter(|document| !is_unmatched(document))
            .collect();
        let batelco = expenses
            .iter()
            .filter(|document| field_str(&document.fields, "expense_category") == "Batelco")
            .count();
        let blank = expenses
            .iter()
            .filter(|document| field_str(&document.fields, "expense_category").is_empty())
            .count();
        let paid = expenses
            .iter()
            .filter(|document| field_str(&document.fields, "settlement") == "paid")
            .count();
        let lined = expenses
            .iter()
            .filter(|document| !document.lines.is_empty())
            .count();
        let line_errors = expenses
            .iter()
            .filter(|document| document.issues.iter().any(|issue| issue.code == "lines"))
            .count();
        assert!(
            expenses.len() >= 450,
            "expenses {} batelco {batelco} blank {blank} paid {paid}",
            expenses.len()
        );
        assert!(batelco >= 19, "batelco {batelco}");
        assert!(blank <= 2, "blank {blank}");
        assert!(
            paid + 5 >= expenses.len(),
            "paid {paid} of {}",
            expenses.len()
        );
        assert_eq!(lined, expenses.len());
        assert_eq!(line_errors, 0);
        assert_eq!(analysis.unmatched_lines, 0);
        let taxed = expenses
            .iter()
            .filter(|document| {
                document.lines.iter().any(|line| {
                    line.get("tax_percent")
                        .and_then(Value::as_str)
                        .is_some_and(|value| !value.trim().is_empty())
                })
            })
            .count();
        assert!(taxed >= 150, "expenses with a tax percent {taxed}");
        assert!(documents.iter().all(|document| {
            document
                .issues
                .iter()
                .all(|issue| !issue.message.to_ascii_lowercase().contains("invoice"))
        }));
        let reported: Vec<String> = expenses
            .iter()
            .flat_map(|document| document.issues.iter())
            .map(|issue| format!("{} {} {}", issue.severity, issue.code, issue.message))
            .collect();
        assert!(
            reported.is_empty(),
            "the expense file still reports {} issues: {}",
            reported.len(),
            reported.join(" | ")
        );
        assert!(
            analysis.notes.iter().all(|note| !note.contains(" · ")),
            "category amounts stay in the table, not in loose notes"
        );
        assert!(
            analysis.model_calls <= 1,
            "model calls {}",
            analysis.model_calls
        );
        assert!(
            !analysis.local_ai.to_ascii_lowercase().contains("fail"),
            "{}",
            analysis.local_ai
        );
        let chart = company_chart();
        let mut filled = documents
            .iter()
            .filter(|document| !is_unmatched(document))
            .cloned()
            .collect::<Vec<_>>();
        let stats = fill_expense_documents(&mut filled, &chart);
        assert_eq!(stats.choose_cash, 0);
        assert_eq!(stats.choose_expense, 0);
        assert!(filled.iter().all(|document| {
            document
                .lines
                .iter()
                .all(|line| line.get("account_code").and_then(Value::as_str) == Some("6000"))
                && (field_str(&document.fields, "settlement") != "paid"
                    || field_str(&document.fields, "cash_account") == "1000")
        }));
        assert!(
            started.elapsed().as_secs() < 20,
            "reading the expense file took {:?}. A local model must not hold the upload.",
            started.elapsed()
        );
    }

    fn company_chart() -> Vec<AccountListing> {
        vec![
            AccountListing {
                code: "1000".to_owned(),
                name: "Cash".to_owned(),
                reporting_category: "asset".to_owned(),
                cash: true,
            },
            AccountListing {
                code: "6000".to_owned(),
                name: "Operating Expenses".to_owned(),
                reporting_category: "operating_expense".to_owned(),
                cash: false,
            },
            AccountListing {
                code: "5000".to_owned(),
                name: "Cost of Sales".to_owned(),
                reporting_category: "cost_of_sales".to_owned(),
                cash: false,
            },
            AccountListing {
                code: "7100".to_owned(),
                name: "Other Expenses".to_owned(),
                reporting_category: "other_expense".to_owned(),
                cash: false,
            },
        ]
    }

    fn expense_sheet(rows: Vec<SourceRow>) -> Vec<Sheet> {
        vec![sheet("Expense Report", rows)]
    }

    #[test]
    fn expense_card_payment_uses_the_only_cash_account_and_keeps_the_row_number() {
        let sheets = expense_sheet(vec![
            text_row(
                1,
                &[
                    "Date",
                    "Invoice No",
                    "Party Name",
                    "Category Name",
                    "Payment Type",
                    "Total Amount",
                    "Status",
                    "Description",
                ],
            ),
            text_row(
                52,
                &[
                    "31/01/2026",
                    "",
                    "",
                    "WEB DEVELOPMENT",
                    "KHCB CORPORATE CRDIT CARD 2127",
                    "7.560",
                    "Paid",
                    "",
                ],
            ),
            text_row(
                53,
                &[
                    "01/02/2026",
                    "",
                    "",
                    "Petrol",
                    "Cash",
                    "3.000",
                    "Paid",
                    "Fuel",
                ],
            ),
        ]);
        let analysis = analyze_workbook("expenses", &sheets, &[]);
        let (mut documents, analysis) =
            documents_from_analysis("expenses", &sheets, &analysis, &AnalysisChoices::default())
                .unwrap();
        assert!(analysis.notes.iter().all(|note| !note.contains(" · ")));
        assert_eq!(documents.len(), 2);
        assert_eq!(documents[0].source_key, "row-52");
        assert_eq!(documents[1].source_key, "row-53");
        assert_ne!(documents[0].source_key, documents[1].source_key);
        assert_eq!(field_str(&documents[0].fields, "party_name"), "");
        assert_eq!(field_str(&documents[0].fields, "settlement"), "paid");
        assert_eq!(
            field_str(&documents[0].fields, "expense_category"),
            "WEB DEVELOPMENT"
        );
        assert_eq!(
            documents[0].lines[0]
                .get("line_description")
                .and_then(Value::as_str),
            Some("Expense")
        );
        let stats = fill_expense_documents(&mut documents, &company_chart());
        assert_eq!(stats.cash_code, "1000");
        assert!(stats.cash_rows >= 1);
        assert_eq!(field_str(&documents[0].fields, "cash_account"), "1000");
        assert_eq!(field_str(&documents[1].fields, "cash_account"), "1000");
        assert_eq!(
            documents[0].lines[0]
                .get("account_code")
                .and_then(Value::as_str),
            Some("6000")
        );
        assert_eq!(
            account_fill_notes(&stats),
            vec![expense_account_used("6000"), cash_account_used("1000"),]
        );
        assert!(documents.iter().all(|document| {
            document
                .issues
                .iter()
                .all(|issue| issue.message != "That account code is not in this company.")
        }));
    }

    #[test]
    fn expense_several_accounts_are_left_for_the_user_and_nothing_is_invented() {
        let mut accounts = company_chart();
        accounts.push(AccountListing {
            code: "6100".to_owned(),
            name: "Rent".to_owned(),
            reporting_category: "operating_expense".to_owned(),
            cash: false,
        });
        accounts.push(AccountListing {
            code: "1010".to_owned(),
            name: "Bank".to_owned(),
            reporting_category: "asset".to_owned(),
            cash: true,
        });
        let sheets = expense_sheet(vec![
            text_row(
                1,
                &[
                    "Date",
                    "Invoice No",
                    "Party Name",
                    "Payment Type",
                    "Total Amount",
                    "Status",
                    "Description",
                ],
            ),
            text_row(
                2,
                &[
                    "02/01/2026",
                    "",
                    "Gulf",
                    "KHCB CC 0694",
                    "4.000",
                    "Paid",
                    "Card",
                ],
            ),
            text_row(
                3,
                &[
                    "03/01/2026",
                    "INV-9",
                    "Gulf",
                    "Cash",
                    "2.000",
                    "Paid",
                    "Till",
                ],
            ),
        ]);
        let analysis = analyze_workbook("expenses", &sheets, &[]);
        let (mut documents, _) =
            documents_from_analysis("expenses", &sheets, &analysis, &AnalysisChoices::default())
                .unwrap();
        let stats = fill_expense_documents(&mut documents, &accounts);
        assert_eq!(stats.expense_rows, 0);
        assert_eq!(stats.cash_rows, 0);
        assert!(stats.choose_expense >= 1);
        assert!(stats.choose_cash >= 1);
        assert_eq!(
            documents[0].lines[0]
                .get("account_code")
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim(),
            ""
        );
        assert_eq!(field_str(&documents[0].fields, "cash_account"), "");
        assert_eq!(field_str(&documents[1].fields, "cash_account"), "1000");
        assert!(documents[0].issues.iter().any(|issue| {
            issue.message == choose_expense_account() || issue.message == choose_cash_account()
        }));
        assert!(documents.iter().all(|document| {
            document.lines.iter().all(|line| {
                let code = line
                    .get("account_code")
                    .and_then(Value::as_str)
                    .unwrap_or("");
                code.is_empty() || accounts.iter().any(|account| account.code == code)
            })
        }));
    }

    #[test]
    fn expense_blank_fields_have_defined_outcomes() {
        let sheets = expense_sheet(vec![
            text_row(
                1,
                &[
                    "Date",
                    "Invoice No",
                    "Party Name",
                    "Category Name",
                    "Payment Type",
                    "Total Amount",
                    "Status",
                    "Description",
                    "Tax Percent",
                ],
            ),
            text_row(
                2,
                &[
                    "04/01/2026",
                    "",
                    "",
                    "",
                    "Cash",
                    "5.000",
                    "Paid",
                    "Paper",
                    "",
                ],
            ),
            text_row(3, &["", "", "Lama", "EDAMAH", "Cash", "0", "", "Zero", ""]),
            text_row(
                4,
                &[
                    "05/01/2026",
                    "",
                    "Lama",
                    "EDAMAH",
                    "Cash",
                    "-2.000",
                    "Employee",
                    "Refund",
                    "10",
                ],
            ),
        ]);
        let analysis = analyze_workbook("expenses", &sheets, &[]);
        let (documents, analysis) =
            documents_from_analysis("expenses", &sheets, &analysis, &AnalysisChoices::default())
                .unwrap();
        let blank = documents
            .iter()
            .find(|document| document.source_key == "row-2")
            .unwrap();
        assert_eq!(field_str(&blank.fields, "expense_category"), "");
        assert_eq!(field_str(&blank.fields, "party_name"), "");
        assert_eq!(expense_payee_rule("paid"), "review");
        assert!(paid_expense_needs_payee_review(
            "paid", "", "", "Paper", "5.000"
        ));
        assert_eq!(field_str(&blank.fields, "document_key"), "");
        assert!(
            blank.lines[0]
                .get("tax_percent")
                .and_then(Value::as_str)
                .unwrap_or("")
                .is_empty()
        );
        assert!(choose_tax_code("", &[]).is_none());
        let zero = documents
            .iter()
            .find(|document| field_str(&document.fields, "description") == "Zero")
            .unwrap();
        assert_eq!(field_str(&zero.fields, "document_date"), "");
        assert_eq!(expense_amount_outcome("0"), "kept");
        assert_eq!(expense_amount_outcome("0.000"), "kept");
        assert_eq!(expense_payee_rule(""), "choose_settlement");
        assert_eq!(field_str(&zero.fields, "expense_category"), "EDAMAH");
        let negative = documents
            .iter()
            .find(|document| field_str(&document.fields, "description") == "Refund")
            .unwrap();
        assert_eq!(expense_payee_rule("employee"), "required");
        assert_eq!(field_str(&negative.fields, "settlement"), "employee");
        assert!(
            negative
                .issues
                .iter()
                .any(|issue| issue.code == "negative_amount")
        );
        assert_eq!(expense_amount_outcome("-2.000"), "left_out");
        assert!(analysis.notes.iter().all(|note| !note.contains("EDAMAH ·")));
        let priced = expense_sheet(vec![
            text_row(
                1,
                &[
                    "Date",
                    "Invoice No",
                    "Party Name",
                    "Item",
                    "Qty",
                    "UnitPrice",
                    "Tax Percent",
                ],
            ),
            text_row(2, &["06/01/2026", "E-1", "Gulf", "Tape", "", "1.500", "10"]),
        ]);
        let analysis = analyze_workbook("expenses", &priced, &[]);
        let (documents, analysis) =
            documents_from_analysis("expenses", &priced, &analysis, &AnalysisChoices::default())
                .unwrap();
        assert_eq!(
            documents[0].lines[0]
                .get("quantity")
                .and_then(Value::as_str),
            Some("1")
        );
        assert_eq!(
            documents[0].lines[0]
                .get("tax_percent")
                .and_then(Value::as_str),
            Some("10")
        );
        assert_eq!(
            choose_tax_code("10", &[("VAT10", "standard", "10")]).as_deref(),
            Some("VAT10")
        );
        assert!(
            analysis
                .notes
                .iter()
                .any(|note| note.contains("quantity 1"))
        );
        let invoices = expense_sheet(vec![
            text_row(
                1,
                &[
                    "Date",
                    "Invoice No",
                    "Party Name",
                    "Item",
                    "Qty",
                    "UnitPrice",
                ],
            ),
            text_row(2, &["06/01/2026", "15", "Alpha", "Work", "", "5.000"]),
        ]);
        let analysis = analyze_workbook("customer_invoices", &invoices, &[]);
        let (documents, _) = documents_from_analysis(
            "customer_invoices",
            &invoices,
            &analysis,
            &AnalysisChoices::default(),
        )
        .unwrap();
        assert_eq!(
            documents[0].lines[0]
                .get("quantity")
                .and_then(Value::as_str),
            Some("")
        );
        assert!(documents[0].lines.iter().all(|line| {
            line.get("account_code")
                .and_then(Value::as_str)
                .unwrap_or("")
                .is_empty()
        }));
    }

    fn line_text(line: &serde_json::Map<String, Value>, field: &str) -> String {
        line.get(field)
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_owned()
    }

    #[test]
    fn item_amount_includes_known_tax() {
        let mut values = BTreeMap::new();
        values.insert("quantity".to_owned(), "1".to_owned());
        values.insert("unit_price".to_owned(), "7".to_owned());
        values.insert("tax_percent".to_owned(), "10".to_owned());
        assert_eq!(item_amount(&values), money_amount("7.7"));
        values.insert("tax_amount".to_owned(), "0.7".to_owned());
        assert_eq!(item_amount(&values), money_amount("7.7"));
        values.insert("line_amount".to_owned(), "7.7".to_owned());
        assert_eq!(item_amount(&values), money_amount("7.7"));
        values.insert("quantity".to_owned(), String::new());
        values.insert("unit_price".to_owned(), String::new());
        values.insert("line_amount".to_owned(), String::new());
        values.insert("tax_amount".to_owned(), String::new());
        values.insert("tax_percent".to_owned(), String::new());
        assert!(item_amount(&values).is_none());
    }

    #[test]
    fn blank_order_expense_keeps_tax_inclusive_item_lines() {
        let sheets = vec![
            sheet(
                "Expense Report",
                vec![
                    text_row(
                        1,
                        &[
                            "Date",
                            "Invoice No",
                            "Party Name",
                            "Category Name",
                            "Total Amount",
                            "Description",
                            "Status",
                        ],
                    ),
                    text_row(
                        149,
                        &[
                            "12/04/2026",
                            "",
                            "HAYA QUICK SERVE",
                            "Office Maintenance",
                            "106.700",
                            "kallath office work / ware house work sitra",
                            "Paid",
                        ],
                    ),
                ],
            ),
            sheet(
                "Item Details",
                vec![
                    text_row(
                        1,
                        &[
                            "Date",
                            "Order No.",
                            "Party Name",
                            "Category Name",
                            "Item Name",
                            "Description",
                            "Quantity",
                            "UnitPrice",
                            "Tax Percent",
                            "Tax",
                            "Amount",
                        ],
                    ),
                    text_row(
                        183,
                        &[
                            "12/04/2026",
                            "",
                            "HAYA QUICK SERVE",
                            "Office Maintenance",
                            "electric service sitra",
                            "",
                            "1",
                            "30",
                            "10",
                            "3",
                            "33",
                        ],
                    ),
                    text_row(
                        184,
                        &[
                            "12/04/2026",
                            "",
                            "HAYA QUICK SERVE",
                            "Office Maintenance",
                            "painting work with material",
                            "",
                            "1",
                            "30",
                            "10",
                            "3",
                            "33",
                        ],
                    ),
                    text_row(
                        185,
                        &[
                            "12/04/2026",
                            "",
                            "HAYA QUICK SERVE",
                            "Office Maintenance",
                            "plumbing -maintenance",
                            "",
                            "1",
                            "7",
                            "10",
                            "0.7",
                            "7.7",
                        ],
                    ),
                    text_row(
                        186,
                        &[
                            "12/04/2026",
                            "",
                            "HAYA QUICK SERVE",
                            "Office Maintenance",
                            "carpenter work- cavoard sheet fix,door lock,other fitting",
                            "",
                            "1",
                            "30",
                            "10",
                            "3",
                            "33",
                        ],
                    ),
                ],
            ),
        ];
        let analysis = analyze_workbook("expenses", &sheets, &[]);
        let (documents, _) =
            documents_from_analysis("expenses", &sheets, &analysis, &AnalysisChoices::default())
                .unwrap();
        let expenses: Vec<_> = documents
            .iter()
            .filter(|document| !is_unmatched(document))
            .collect();
        assert_eq!(expenses.len(), 1);
        let expense = expenses[0];
        assert_eq!(field_str(&expense.fields, "document_key"), "");
        assert_eq!(field_str(&expense.fields, "reference"), "");
        assert_eq!(
            field_str(&expense.fields, "description"),
            "kallath office work / ware house work sitra"
        );
        assert_eq!(expense.lines.len(), 4);
        let names = [
            "electric service sitra",
            "painting work with material",
            "plumbing -maintenance",
            "carpenter work- cavoard sheet fix,door lock,other fitting",
        ];
        let prices = ["30", "30", "7", "30"];
        let amounts = ["33", "33", "7.7", "33"];
        let mut sum = Decimal::ZERO;
        for (index, line) in expense.lines.iter().enumerate() {
            assert_eq!(line_text(line, "line_description"), names[index]);
            assert_ne!(
                line_text(line, "line_description"),
                field_str(&expense.fields, "description")
            );
            assert_eq!(
                money_amount(&line_text(line, "quantity")),
                money_amount("1")
            );
            assert_eq!(
                money_amount(&line_text(line, "unit_price")),
                money_amount(prices[index])
            );
            assert_eq!(line_text(line, "tax_percent"), "10");
            assert_eq!(line_text(line, "line_amount"), amounts[index]);
            sum += money_amount(&amounts[index]).unwrap();
        }
        assert_eq!(sum, money_amount("106.700").unwrap());
    }

    #[test]
    fn priced_items_stay_when_the_header_total_differs() {
        let sheets = vec![
            sheet(
                "Expense Report",
                vec![
                    text_row(
                        1,
                        &[
                            "Date",
                            "Invoice No",
                            "Party Name",
                            "Category Name",
                            "Total Amount",
                            "Description",
                        ],
                    ),
                    text_row(
                        2,
                        &[
                            "12/04/2026",
                            "",
                            "HAYA QUICK SERVE",
                            "Office Maintenance",
                            "200.000",
                            "kallath office work",
                        ],
                    ),
                ],
            ),
            sheet(
                "Item Details",
                vec![
                    text_row(
                        1,
                        &[
                            "Date",
                            "Order No.",
                            "Category Name",
                            "Item Name",
                            "Quantity",
                            "UnitPrice",
                            "Tax Percent",
                        ],
                    ),
                    text_row(
                        2,
                        &[
                            "12/04/2026",
                            "",
                            "Office Maintenance",
                            "electric service sitra",
                            "1",
                            "30",
                            "10",
                        ],
                    ),
                    text_row(
                        3,
                        &[
                            "12/04/2026",
                            "",
                            "Office Maintenance",
                            "painting work with material",
                            "1",
                            "30",
                            "10",
                        ],
                    ),
                ],
            ),
        ];
        let analysis = analyze_workbook("expenses", &sheets, &[]);
        let (documents, _) =
            documents_from_analysis("expenses", &sheets, &analysis, &AnalysisChoices::default())
                .unwrap();
        let expense = documents
            .iter()
            .find(|document| !is_unmatched(document))
            .unwrap();
        assert_eq!(expense.lines.len(), 2);
        assert_eq!(
            line_text(&expense.lines[0], "line_description"),
            "electric service sitra"
        );
        assert_eq!(
            line_text(&expense.lines[1], "line_description"),
            "painting work with material"
        );
        assert_eq!(
            field_str(&expense.fields, "description"),
            "kallath office work"
        );
        assert!(
            expense
                .lines
                .iter()
                .all(|line| { line_text(line, "line_description") != "kallath office work" })
        );
    }

    #[test]
    fn a_header_only_expense_stays_one_line() {
        let sheets = vec![
            sheet(
                "Expense Report",
                vec![
                    text_row(
                        1,
                        &[
                            "Date",
                            "Invoice No",
                            "Party Name",
                            "Category Name",
                            "Total Amount",
                            "Description",
                        ],
                    ),
                    text_row(
                        2,
                        &["02/01/2026", "", "Gulf", "Petrol", "4.000", "Fuel stop"],
                    ),
                ],
            ),
            sheet(
                "Item Details",
                vec![text_row(
                    1,
                    &["Date", "Order No.", "Item Name", "Quantity", "UnitPrice"],
                )],
            ),
        ];
        let analysis = analyze_workbook("expenses", &sheets, &[]);
        let (documents, _) =
            documents_from_analysis("expenses", &sheets, &analysis, &AnalysisChoices::default())
                .unwrap();
        let expense = documents
            .iter()
            .find(|document| !is_unmatched(document))
            .unwrap();
        assert_eq!(expense.lines.len(), 1);
        assert_eq!(
            line_text(&expense.lines[0], "line_description"),
            "Fuel stop"
        );
        assert_eq!(
            money_amount(&line_text(&expense.lines[0], "quantity")),
            money_amount("1")
        );
        assert_eq!(
            money_amount(&line_text(&expense.lines[0], "unit_price")),
            money_amount("4.000")
        );
        assert_eq!(field_str(&expense.fields, "description"), "Fuel stop");
    }

    #[test]
    fn two_expenses_in_one_workbook_stay_two() {
        let sheets = vec![
            sheet(
                "Expense Report",
                vec![
                    text_row(
                        1,
                        &[
                            "Date",
                            "Invoice No",
                            "Party Name",
                            "Category Name",
                            "Total Amount",
                            "Description",
                        ],
                    ),
                    text_row(
                        2,
                        &[
                            "12/04/2026",
                            "",
                            "HAYA QUICK SERVE",
                            "Office Maintenance",
                            "33",
                            "office work",
                        ],
                    ),
                    text_row(3, &["13/04/2026", "", "Gulf", "Petrol", "4", "fuel run"]),
                ],
            ),
            sheet(
                "Item Details",
                vec![
                    text_row(
                        1,
                        &[
                            "Date",
                            "Order No.",
                            "Category Name",
                            "Item Name",
                            "Quantity",
                            "UnitPrice",
                            "Amount",
                        ],
                    ),
                    text_row(
                        2,
                        &[
                            "12/04/2026",
                            "",
                            "Office Maintenance",
                            "electric service sitra",
                            "1",
                            "30",
                            "33",
                        ],
                    ),
                    text_row(3, &["13/04/2026", "", "Petrol", "Fuel", "1", "4", "4"]),
                ],
            ),
        ];
        let analysis = analyze_workbook("expenses", &sheets, &[]);
        let (documents, _) =
            documents_from_analysis("expenses", &sheets, &analysis, &AnalysisChoices::default())
                .unwrap();
        let expenses: Vec<_> = documents
            .iter()
            .filter(|document| !is_unmatched(document))
            .collect();
        assert_eq!(expenses.len(), 2);
        let office = expenses
            .iter()
            .find(|document| {
                field_str(&document.fields, "expense_category") == "Office Maintenance"
            })
            .unwrap();
        let petrol = expenses
            .iter()
            .find(|document| field_str(&document.fields, "expense_category") == "Petrol")
            .unwrap();
        assert_eq!(office.lines.len(), 1);
        assert_eq!(
            line_text(&office.lines[0], "line_description"),
            "electric service sitra"
        );
        assert_eq!(petrol.lines.len(), 1);
        assert_eq!(line_text(&petrol.lines[0], "line_description"), "Fuel");
    }

    #[test]
    fn an_item_without_an_amount_stays_and_is_flagged() {
        let sheets = vec![
            sheet(
                "Expense Report",
                vec![
                    text_row(
                        1,
                        &[
                            "Date",
                            "Invoice No",
                            "Party Name",
                            "Category Name",
                            "Total Amount",
                            "Description",
                        ],
                    ),
                    text_row(
                        2,
                        &[
                            "12/04/2026",
                            "",
                            "HAYA QUICK SERVE",
                            "Office Maintenance",
                            "50.000",
                            "kallath office work",
                        ],
                    ),
                ],
            ),
            sheet(
                "Item Details",
                vec![
                    text_row(
                        1,
                        &[
                            "Date",
                            "Order No.",
                            "Category Name",
                            "Item Name",
                            "Description",
                            "Quantity",
                            "UnitPrice",
                            "Amount",
                        ],
                    ),
                    text_row(
                        2,
                        &[
                            "12/04/2026",
                            "",
                            "Office Maintenance",
                            "electric service sitra",
                            "",
                            "1",
                            "30",
                            "33",
                        ],
                    ),
                    text_row(
                        3,
                        &[
                            "12/04/2026",
                            "",
                            "Office Maintenance",
                            "site measure",
                            "",
                            "",
                            "",
                            "",
                        ],
                    ),
                    text_row(
                        4,
                        &[
                            "12/04/2026",
                            "",
                            "Office Maintenance",
                            "painting work with material",
                            "",
                            "1",
                            "20",
                            "20",
                        ],
                    ),
                ],
            ),
        ];
        let analysis = analyze_workbook("expenses", &sheets, &[]);
        let (documents, _) =
            documents_from_analysis("expenses", &sheets, &analysis, &AnalysisChoices::default())
                .unwrap();
        let expense = documents
            .iter()
            .find(|document| !is_unmatched(document))
            .unwrap();
        assert_eq!(expense.lines.len(), 3);
        assert_eq!(
            line_text(&expense.lines[0], "line_description"),
            "electric service sitra"
        );
        assert_eq!(
            line_text(&expense.lines[1], "line_description"),
            "site measure"
        );
        assert_eq!(
            line_text(&expense.lines[2], "line_description"),
            "painting work with material"
        );
        assert!(
            expense
                .lines
                .iter()
                .all(|line| { line_text(line, "line_description") != "kallath office work" })
        );
        assert!(
            expense
                .issues
                .iter()
                .any(|issue| { issue.severity == "review" && issue.code == "line_amount" })
        );
    }

    #[test]
    fn an_order_number_joins_before_the_blank_order_fallback() {
        let sheets = vec![
            sheet(
                "Expense Report",
                vec![
                    text_row(
                        1,
                        &[
                            "Date",
                            "Invoice No",
                            "Party Name",
                            "Category Name",
                            "Total Amount",
                            "Description",
                        ],
                    ),
                    text_row(
                        2,
                        &[
                            "18/04/2026",
                            "2026-00165",
                            "Gulf",
                            "Vehicle maintenance",
                            "40",
                            "ac compressor complaints",
                        ],
                    ),
                ],
            ),
            sheet(
                "Item Details",
                vec![
                    text_row(
                        1,
                        &[
                            "Date",
                            "Order No.",
                            "Category Name",
                            "Item Name",
                            "Description",
                            "Quantity",
                            "UnitPrice",
                            "Amount",
                        ],
                    ),
                    text_row(
                        2,
                        &[
                            "18/04/2026",
                            "2026-00165",
                            "Vehicle maintenance",
                            "ASX relay",
                            "",
                            "1",
                            "10",
                            "10",
                        ],
                    ),
                    text_row(
                        3,
                        &[
                            "18/04/2026",
                            "2026-00165",
                            "Vehicle maintenance",
                            "sensor",
                            "",
                            "1",
                            "10",
                            "10",
                        ],
                    ),
                    text_row(
                        4,
                        &[
                            "18/04/2026",
                            "2026-00165",
                            "Vehicle maintenance",
                            "3rd party diagnose",
                            "",
                            "1",
                            "10",
                            "10",
                        ],
                    ),
                    text_row(
                        5,
                        &[
                            "18/04/2026",
                            "2026-00165",
                            "Vehicle maintenance",
                            "gas charging",
                            "",
                            "1",
                            "10",
                            "10",
                        ],
                    ),
                    text_row(
                        6,
                        &[
                            "18/04/2026",
                            "",
                            "Vehicle maintenance",
                            "loose extra",
                            "",
                            "1",
                            "5",
                            "5",
                        ],
                    ),
                ],
            ),
        ];
        let analysis = analyze_workbook("expenses", &sheets, &[]);
        let (documents, _) =
            documents_from_analysis("expenses", &sheets, &analysis, &AnalysisChoices::default())
                .unwrap();
        let expense = documents
            .iter()
            .find(|document| field_str(&document.fields, "document_key") == "2026-00165")
            .unwrap();
        assert_eq!(
            field_str(&expense.fields, "description"),
            "ac compressor complaints"
        );
        assert_eq!(
            expense
                .lines
                .iter()
                .map(|line| line_text(line, "line_description"))
                .collect::<Vec<_>>(),
            vec![
                "ASX relay".to_owned(),
                "sensor".to_owned(),
                "3rd party diagnose".to_owned(),
                "gas charging".to_owned(),
            ]
        );
    }
}
