//! Import sessions. Parsing and validation do not create business records.
//! Saving a party, draft, or posted document calls the same functions as the screen.

use std::collections::BTreeMap;

use rust_decimal::Decimal;
use serde_json::{Map, Value, json};
use sha2::{Digest, Sha256};
use sqlx::PgPool;
use uuid::Uuid;

use crate::access::Scope;
use crate::attachments::AttachmentStore;
use crate::company_setup::{self, AddressDraft, OrganizationInput};
use crate::import_parse::{
    self, CellKind, MapOptions, PreparedDocument, Sheet, SourceRow, amount_difference_is_noise,
    display_name, extension_of, import_type, read_amount, sanitize_spreadsheet_text, sha256_hex,
    suggest_mapping,
};
use crate::ledger::{self, LedgerError};
use crate::purchases::{self, BillInput, ExpenseInput, PaymentInput, PurchaseLineInput};
use crate::sales::{self, DocumentInput, LineInput};
use crate::sales_math::{self, price_line, sum_lines};

pub struct ImportError {
    pub status: u16,
    pub code: &'static str,
    pub message: String,
}

impl ImportError {
    pub fn new(status: u16, code: &'static str, message: impl Into<String>) -> Self {
        Self {
            status,
            code,
            message: message.into(),
        }
    }
}

fn unavailable() -> ImportError {
    ImportError::new(503, "database_unavailable", "The database is unavailable.")
}

/// Blocking issues that only the file read can see. Validation keeps them.
const READING_ERRORS: [&str; 3] = ["conflicting_header", "leading_zero_lost", "not_a_bill"];

fn not_found() -> ImportError {
    ImportError::new(404, "not_found", "That import was not found.")
}

#[derive(Clone)]
struct Session {
    id: Uuid,
    #[allow(dead_code)]
    company_id: Uuid,
    vertical_id: Option<Uuid>,
    group_context: bool,
    import_type: String,
    status: String,
    source_system: String,
    historical: bool,
    cutoff_date: Option<String>,
    dataset_token: String,
    validated_token: String,
    reviews_accepted: bool,
    #[allow(dead_code)]
    options: Value,
    summary: Value,
    version: i64,
}

pub async fn create_session(
    pool: &PgPool,
    scope: &Scope,
    actor: Uuid,
    import_type_id: &str,
    vertical_id: Option<Uuid>,
    group_context: bool,
    source_system: &str,
    historical: bool,
    cutoff_date: Option<&str>,
) -> Result<Value, ImportError> {
    let kind = import_type(import_type_id).ok_or_else(|| {
        ImportError::new(422, "import_type", "That import type is not available.")
    })?;
    let source = source_system.trim();
    if source.chars().count() > 80 {
        return Err(ImportError::new(
            422,
            "source_system",
            "Keep the source system name to 80 characters.",
        ));
    }
    if kind.posts_immediately || historical {
        if cutoff_date.is_none() && kind.id == "party_openings" {
            return Err(ImportError::new(
                422,
                "cutoff_required",
                "Enter the cutoff date. Opening balances and detailed history must not both record the same debt.",
            ));
        }
    }
    let cutoff = match cutoff_date {
        Some(value) if !value.is_empty() => Some(ledger::parse_date(value).map_err(ledger_error)?),
        _ => None,
    };
    if matches!(
        kind.id,
        "customer_invoices"
            | "supplier_bills"
            | "expenses"
            | "customer_receipts"
            | "supplier_payments"
            | "party_openings"
            | "staff_records"
            | "company_documents"
            | "detected_documents"
    ) {
        scope
            .require_writable(pool, vertical_id)
            .await
            .map_err(access_error)?;
    }
    let id = Uuid::new_v4();
    sqlx::query(
        "INSERT INTO import_sessions (
            id, company_id, vertical_id, group_context, import_type, source_system,
            historical, cutoff_date, created_by
         ) VALUES ($1, $2, $3, $4, $5, $6, $7, $8::date, $9)",
    )
    .bind(id)
    .bind(scope.company_id)
    .bind(vertical_id)
    .bind(group_context)
    .bind(kind.id)
    .bind(source)
    .bind(historical)
    .bind(cutoff)
    .bind(actor)
    .execute(pool)
    .await
    .map_err(|_| unavailable())?;
    session_body(pool, scope.company_id, id).await
}

pub async fn list_sessions(
    pool: &PgPool,
    company_id: Uuid,
    import_type_filter: Option<&str>,
) -> Result<Value, ImportError> {
    let rows = sqlx::query_as::<_, (Uuid, String, String, String, bool, String, i64, i64, i64)>(
        "SELECT s.id, s.import_type, s.status, s.source_system, s.historical, c.name,
                (SELECT COUNT(*) FROM import_issues i WHERE i.session_id = s.id AND i.severity = 'error'),
                (SELECT COUNT(*) FROM import_documents d WHERE d.session_id = s.id),
                (SELECT COUNT(*) FROM import_outcomes o WHERE o.session_id = s.id AND o.undone_at IS NULL)
         FROM import_sessions s
         JOIN companies c ON c.id = s.company_id
         WHERE s.company_id = $1
           AND ($2::text IS NULL OR s.import_type = $2)
         ORDER BY s.updated_at DESC, s.id DESC
         LIMIT 100",
    )
    .bind(company_id)
    .bind(import_type_filter)
    .fetch_all(pool)
    .await
    .map_err(|_| unavailable())?;
    Ok(json!({
        "sessions": rows.into_iter().map(|row| json!({
            "id": row.0, "import_type": row.1, "status": row.2,
            "source_system": row.3, "historical": row.4,
            "company_name": row.5,
            "exceptions": row.6,
            "documents": row.7,
            "results": row.8,
            "posts_immediately": import_type(&row.1).is_some_and(|kind| kind.posts_immediately)
        })).collect::<Vec<_>>()
    }))
}

pub async fn session_body(
    pool: &PgPool,
    company_id: Uuid,
    session_id: Uuid,
) -> Result<Value, ImportError> {
    let session = load_session(pool, company_id, session_id).await?;
    let file = sqlx::query_as::<_, (Uuid, String, String, String, i64, bool, String)>(
        "SELECT id, original_name, format, sha256, byte_size, duplicate_file, note
         FROM import_files WHERE company_id = $1 AND session_id = $2",
    )
    .bind(company_id)
    .bind(session_id)
    .fetch_optional(pool)
    .await
    .map_err(|_| unavailable())?;
    let sheets = sqlx::query_as::<
        _,
        (
            Uuid,
            i32,
            String,
            String,
            bool,
            Option<i32>,
            Option<i32>,
            Option<i32>,
            bool,
            i32,
            i32,
            String,
        ),
    >(
        "SELECT id, position, name, kind, included, header_row, data_start, data_end,
                include_hidden, row_count, column_count, notes::text
         FROM import_sheets WHERE company_id = $1 AND session_id = $2 ORDER BY position",
    )
    .bind(company_id)
    .bind(session_id)
    .fetch_all(pool)
    .await
    .map_err(|_| unavailable())?;
    let documents = sqlx::query_as::<_, (Uuid, i32, String, String, String, Option<Uuid>, Option<i64>, String, String)>(
        "SELECT id, position, source_key, action, status, target_id, target_version, payload::text, calculated::text
         FROM import_documents WHERE company_id = $1 AND session_id = $2 ORDER BY position",
    )
    .bind(company_id)
    .bind(session_id)
    .fetch_all(pool)
    .await
    .map_err(|_| unavailable())?;
    let issues = load_issues(pool, company_id, session_id).await?;
    let outcomes = sqlx::query_as::<_, (Uuid, String, String, Uuid, Option<i64>, Option<String>)>(
        "SELECT document_id, action, record_kind, record_id, record_version, undone_at::text
         FROM import_outcomes WHERE company_id = $1 AND session_id = $2 ORDER BY created_at",
    )
    .bind(company_id)
    .bind(session_id)
    .fetch_all(pool)
    .await
    .map_err(|_| unavailable())?;
    let kind = import_type(&session.import_type);
    Ok(json!({
        "session": {
            "id": session.id,
            "import_type": session.import_type,
            "label": kind.map(|kind| kind.label).unwrap_or(""),
            "status": session.status,
            "source_system": session.source_system,
            "historical": session.historical,
            "cutoff_date": session.cutoff_date,
            "vertical_id": session.vertical_id,
            "group_context": session.group_context,
            "version": session.version,
            "posts_immediately": kind.is_some_and(|kind| kind.posts_immediately),
            "saves_draft": kind.is_some_and(|kind| kind.saves_draft),
            "note": kind.map(|kind| kind.note).unwrap_or(""),
            "validated": !session.validated_token.is_empty() && session.validated_token == session.dataset_token,
            "reviews_accepted": session.reviews_accepted,
            "summary": session.summary,
        },
        "file": file.map(|row| json!({
            "id": row.0, "original_name": row.1, "format": row.2, "sha256": row.3,
            "byte_size": row.4, "duplicate_file": row.5, "note": row.6
        })),
        "sheets": sheets.into_iter().map(|row| json!({
            "id": row.0, "position": row.1, "name": row.2, "kind": row.3, "included": row.4,
            "header_row": row.5, "data_start": row.6, "data_end": row.7, "include_hidden": row.8,
            "row_count": row.9, "column_count": row.10,
            "notes": serde_json::from_str::<Value>(&row.11).unwrap_or(json!([]))
        })).collect::<Vec<_>>(),
        "documents": documents.into_iter().map(|row| json!({
            "id": row.0, "position": row.1, "source_key": row.2, "action": row.3, "status": row.4,
            "target_id": row.5, "target_version": row.6,
            "payload": serde_json::from_str::<Value>(&row.7).unwrap_or(json!({})),
            "calculated": serde_json::from_str::<Value>(&row.8).unwrap_or(json!({}))
        })).collect::<Vec<_>>(),
        "issues": issues,
        "outcomes": outcomes.into_iter().map(|row| json!({
            "document_id": row.0, "action": row.1, "record_kind": row.2, "record_id": row.3,
            "record_version": row.4, "undone": row.5.is_some()
        })).collect::<Vec<_>>(),
        "types": import_parse::IMPORT_TYPES,
        "capabilities": import_parse::capabilities(),
    }))
}

pub async fn store_file(
    pool: &PgPool,
    files: &dyn AttachmentStore,
    scope: &Scope,
    actor: Uuid,
    session_id: Uuid,
    original_name: &str,
    bytes: &[u8],
    intent: &str,
) -> Result<Value, ImportError> {
    let company_id = scope.company_id;
    let session = load_session(pool, company_id, session_id).await?;
    if matches!(session.status.as_str(), "committing" | "completed") {
        return Err(ImportError::new(
            409,
            "import_closed",
            "This import has already been saved. Start a new one to use another file.",
        ));
    }
    let name = display_name(original_name).map_err(parse_error)?;
    let store_only = intent == "store";
    let mut parsed = if store_only {
        import_parse::stored_without_extraction(&name, bytes).map_err(parse_error)?
    } else {
        match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            import_parse::parse_upload(&name, bytes, &import_parse::ParseOptions::default())
        })) {
            Ok(result) => result.map_err(parse_error)?,
            Err(_) => {
                return Err(ImportError::new(
                    422,
                    "file_unreadable",
                    "This file could not be read. Nothing was posted. Upload it without extraction, or try another file.",
                ));
            }
        }
    };
    let extension = extension_of(&name);
    if !store_only && !parsed.attachment_only {
        let claimed = match extension.as_str() {
            "csv" | "txt" | "tsv" => Some("csv"),
            "jpg" | "jpeg" => Some("jpeg"),
            "xlsx" | "pdf" | "png" | "docx" => Some(extension.as_str()),
            _ => None,
        };
        if claimed.is_some_and(|format| format != parsed.format) {
            return Err(ImportError::new(
                422,
                "contents_mismatch",
                "The file extension and its contents do not agree.",
            ));
        }
    }
    for sheet in &mut parsed.sheets {
        sheet.name = import_parse::without_nulls(&sheet.name);
        for note in &mut sheet.notes {
            *note = import_parse::without_nulls(note);
        }
        for row in &mut sheet.rows {
            for cell in &mut row.cells {
                if cell.value.contains('\0') {
                    cell.value = import_parse::without_nulls(&cell.value);
                }
            }
        }
    }
    parsed.attachment_reason = import_parse::without_nulls(&parsed.attachment_reason);
    for warning in &mut parsed.warnings {
        *warning = import_parse::without_nulls(warning);
    }
    let digest = sha256_hex(bytes);
    let prior_copies: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM import_files WHERE company_id = $1 AND sha256 = $2 AND session_id <> $3",
    )
    .bind(company_id)
    .bind(&digest)
    .bind(session_id)
    .fetch_one(pool)
    .await
    .map_err(|_| unavailable())?;
    // The same spreadsheet can be uploaded again for another test. A matching
    // checksum is not a saved invoice. Existing records are still checked later.
    let file_id = Uuid::new_v4();
    let old = sqlx::query_scalar::<_, Uuid>(
        "SELECT id FROM import_files WHERE company_id = $1 AND session_id = $2",
    )
    .bind(company_id)
    .bind(session_id)
    .fetch_optional(pool)
    .await
    .map_err(|_| unavailable())?;
    files.save_import(company_id, file_id, bytes).map_err(|_| {
        ImportError::new(
            503,
            "file_store",
            "The file could not be stored on this computer.",
        )
    })?;
    let mut note = if parsed.attachment_only {
        parsed.attachment_reason.clone()
    } else if intent == "both" {
        format!(
            "The original file was kept and the text was extracted. {}",
            parsed.warnings.join(" ")
        )
    } else {
        format!("The text was extracted. {}", parsed.warnings.join(" "))
    };
    if prior_copies > 0 {
        let lead = if session.import_type == "expenses" {
            "This file content was already uploaded. Expenses already saved from this file are left out. The other expenses can still be saved."
        } else {
            "This file content was already uploaded. A different file name does not make an existing bill or invoice new."
        };
        note = format!("{lead} {note}");
    }
    let mut tx = pool.begin().await.map_err(|_| unavailable())?;
    if let Some(old_id) = old {
        sqlx::query("DELETE FROM import_files WHERE company_id = $1 AND id = $2")
            .bind(company_id)
            .bind(old_id)
            .execute(&mut *tx)
            .await
            .map_err(|_| unavailable())?;
        let _ = files.remove_import(company_id, old_id);
    }
    sqlx::query("DELETE FROM import_sheets WHERE company_id = $1 AND session_id = $2")
        .bind(company_id)
        .bind(session_id)
        .execute(&mut *tx)
        .await
        .map_err(|_| unavailable())?;
    sqlx::query("DELETE FROM import_documents WHERE company_id = $1 AND session_id = $2")
        .bind(company_id)
        .bind(session_id)
        .execute(&mut *tx)
        .await
        .map_err(|_| unavailable())?;
    sqlx::query("DELETE FROM import_issues WHERE company_id = $1 AND session_id = $2")
        .bind(company_id)
        .bind(session_id)
        .execute(&mut *tx)
        .await
        .map_err(|_| unavailable())?;
    sqlx::query(
        "INSERT INTO import_files (
            id, company_id, session_id, original_name, format, sha256, byte_size, uploaded_by, duplicate_file, note
         ) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10)",
    )
    .bind(file_id)
    .bind(company_id)
    .bind(session_id)
    .bind(&name)
    .bind(&parsed.format)
    .bind(&digest)
    .bind(bytes.len() as i64)
    .bind(actor)
    .bind(prior_copies > 0)
    .bind(truncate(&note, 2000))
    .execute(&mut *tx)
    .await
    .map_err(|_| unavailable())?;
    for (position, sheet) in parsed.sheets.iter().enumerate() {
        let grid = serde_json::to_string(&sheet.rows).map_err(|_| unavailable())?;
        let notes = serde_json::to_string(&sheet.notes).unwrap_or_else(|_| "[]".to_owned());
        let width = sheet
            .rows
            .iter()
            .map(|row| row.cells.len())
            .max()
            .unwrap_or(0);
        sqlx::query(
            "INSERT INTO import_sheets (
                company_id, session_id, position, name, kind, row_count, column_count, grid, notes
             ) VALUES ($1, $2, $3, $4, $5, $6, $7, $8::jsonb, $9::jsonb)",
        )
        .bind(company_id)
        .bind(session_id)
        .bind(position as i32)
        .bind(truncate(&sheet.name, 120))
        .bind(&sheet.kind)
        .bind(sheet.rows.len() as i32)
        .bind(width as i32)
        .bind(grid)
        .bind(notes)
        .execute(&mut *tx)
        .await
        .map_err(|_| unavailable())?;
    }
    sqlx::query(
        "UPDATE import_sessions
         SET status = 'uploaded', dataset_token = '', validated_token = '', options = '{}'::jsonb,
             summary = $3::jsonb, version = version + 1, updated_at = now()
         WHERE company_id = $1 AND id = $2",
    )
    .bind(company_id)
    .bind(session_id)
    .bind(
        serde_json::to_string(&json!({
            "attachment_only": parsed.attachment_only,
            "warnings": parsed.warnings
        }))
        .unwrap_or_else(|_| "{}".to_owned()),
    )
    .execute(&mut *tx)
    .await
    .map_err(|_| unavailable())?;
    tx.commit().await.map_err(|_| unavailable())?;
    if parsed.attachment_only {
        return session_body(pool, company_id, session_id).await;
    }
    match apply_automatic_analysis(
        pool,
        scope,
        actor,
        session_id,
        &crate::import_analyze::AnalysisChoices::default(),
    )
    .await
    {
        Ok(body) => Ok(body),
        Err(error) => {
            let _ = sqlx::query(
                "UPDATE import_sessions SET summary = $3::jsonb, updated_at = now() WHERE company_id = $1 AND id = $2",
            )
            .bind(company_id)
            .bind(session_id)
            .bind(serde_json::json!({ "analysis": { "notes": [error.message], "questions": [], "join": "none" } }).to_string())
            .execute(pool)
            .await;
            session_body(pool, company_id, session_id).await
        }
    }
}

pub async fn apply_automatic_analysis(
    pool: &PgPool,
    scope: &Scope,
    actor: Uuid,
    session_id: Uuid,
    choices: &crate::import_analyze::AnalysisChoices,
) -> Result<Value, ImportError> {
    let session = load_session(pool, scope.company_id, session_id).await?;
    let rows = sqlx::query_as::<_, (String, String, String, String)>(
        "SELECT name, kind, grid::text, notes::text FROM import_sheets
         WHERE company_id = $1 AND session_id = $2 ORDER BY position",
    )
    .bind(scope.company_id)
    .bind(session_id)
    .fetch_all(pool)
    .await
    .map_err(|_| unavailable())?;
    if rows.is_empty() {
        return Err(ImportError::new(
            422,
            "no_sheet",
            "Upload a worksheet before analysis.",
        ));
    }
    let mut sheets = Vec::new();
    for row in &rows {
        let source: Vec<SourceRow> = serde_json::from_str(&row.2).map_err(|_| unavailable())?;
        let notes: Vec<String> = serde_json::from_str(&row.3).unwrap_or_default();
        sheets.push(Sheet {
            name: row.0.clone(),
            kind: row.1.clone(),
            rows: source,
            notes,
        });
    }
    let profiles = sqlx::query_as::<_, (String, String, String)>(
        "SELECT name, headers::text, mapping::text FROM import_mapping_profiles
         WHERE company_id = $1 AND import_type = $2",
    )
    .bind(scope.company_id)
    .bind(&session.import_type)
    .fetch_all(pool)
    .await
    .map_err(|_| unavailable())?;
    let saved = profiles
        .iter()
        .filter_map(|row| {
            let headers = serde_json::from_str::<Vec<String>>(&row.1).ok()?;
            let mapping = serde_json::from_str::<Value>(&row.2).ok()?;
            let columns = serde_json::from_value::<Vec<import_parse::ColumnMap>>(
                mapping.get("columns")?.clone(),
            )
            .ok()?;
            Some(crate::import_analyze::SavedLayout {
                name: row.0.clone(),
                headers,
                columns,
            })
        })
        .collect::<Vec<_>>();
    let analysis = crate::import_analyze::analyze_workbook(&session.import_type, &sheets, &saved);
    let (preview_documents, preview) = crate::import_analyze::documents_from_analysis(
        &session.import_type,
        &sheets,
        &analysis,
        choices,
    )
    .map_err(parse_error)?;
    let mut filled = choices.clone();
    let mut assumed = Vec::new();
    if filled.account_code.trim().is_empty() {
        if let Some(code) =
            default_account_code(pool, scope.company_id, &session.import_type).await?
        {
            assumed.push(crate::import_analyze::expense_account_used(&code));
            filled.account_code = code;
        }
    }
    let mut tax_choices = Vec::new();
    let mut tax_questions = Vec::new();
    for percent in &preview.tax_rates {
        if filled.tax_codes.iter().any(|(rate, _)| rate == percent) {
            continue;
        }
        if let Some(code) = tax_code_for_percent(pool, scope.company_id, percent).await? {
            assumed.push(format!(
                "Tax {percent}% used {code} because it is the only active tax code with that rate in this company."
            ));
            filled.tax_codes.push((percent.clone(), code));
            continue;
        }
        let codes = tax_codes_for_percent(pool, scope.company_id, percent).await?;
        if codes.len() > 1 {
            let listed = codes
                .iter()
                .map(|(code, name, _)| format!("{name} ({code})"))
                .collect::<Vec<_>>()
                .join(", ");
            tax_questions.push(format!(
                "Tax {percent}% matches more than one tax code: {listed}. Choose the one that applies to this file. Zoom did not pick one, and lines with {percent}% are not saved until a code is chosen."
            ));
            tax_choices.push(json!({
                "percent": percent,
                "codes": codes
                    .iter()
                    .map(|(code, name, treatment)| json!({"code": code, "name": name, "treatment": treatment}))
                    .collect::<Vec<_>>()
            }));
        }
    }
    let (mut documents, mut analysis) = if filled.account_code == choices.account_code
        && filled.tax_codes.len() == choices.tax_codes.len()
    {
        (preview_documents, preview)
    } else {
        crate::import_analyze::documents_from_analysis(
            &session.import_type,
            &sheets,
            &analysis,
            &filled,
        )
        .map_err(parse_error)?
    };
    if session.import_type == "expenses" {
        if let Some((code, reason)) = sole_expense_tax_code(pool, scope.company_id).await? {
            let mut filled_lines = 0i64;
            for document in &mut documents {
                for line in &mut document.lines {
                    let code_empty = line
                        .get("tax_code")
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .trim()
                        .is_empty();
                    let percent_empty = line
                        .get("tax_percent")
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .trim()
                        .is_empty();
                    if code_empty && percent_empty {
                        line.insert("tax_code".to_owned(), Value::String(code.clone()));
                        filled_lines += 1;
                    }
                }
            }
            if filled_lines > 0 {
                assumed.push(format!(
                    "Tax {code} was used on {filled_lines} expense lines that had no tax in the file, because {reason}."
                ));
            }
        }
        let accounts = listed_accounts(pool, scope.company_id).await?;
        let filled_accounts =
            crate::import_analyze::fill_expense_documents(&mut documents, &accounts);
        for note in crate::import_analyze::account_fill_notes(&filled_accounts) {
            if !analysis.notes.iter().any(|existing| existing == &note)
                && !assumed.iter().any(|existing| existing == &note)
            {
                assumed.push(note);
            }
        }
    }
    analysis.notes.extend(assumed);
    analysis.questions.extend(tax_questions);
    if session.import_type == "customer_invoices" {
        let paid = documents
            .iter()
            .filter_map(|document| file_payment(&document.fields).map(|_| document))
            .collect::<Vec<_>>();
        let has_columns = documents.iter().any(|document| {
            [
                "amount_received",
                "balance_due",
                "payment_type",
                "payment_status",
            ]
            .iter()
            .any(|field| document.fields.contains_key(*field))
        });
        if has_columns {
            let received = paid
                .iter()
                .filter_map(|document| {
                    signed_money(&text_field(&document.fields, "amount_received"))
                })
                .filter(|amount| *amount > Decimal::ZERO)
                .sum::<Decimal>();
            analysis.notes.push(format!(
                "This file has payment columns. This import saves invoices only: {} of {} invoices show a payment ({} received), and those payments are not recorded. Record the receipts separately with their real dates and accounts.",
                paid.len(),
                documents.len(),
                format_money(received)
            ));
        }
    }
    let mut analysis_json = serde_json::to_value(&analysis).map_err(|_| unavailable())?;
    if let Some(object) = analysis_json.as_object_mut() {
        object.insert("tax_choices".to_owned(), Value::Array(tax_choices));
    }
    let mapping_json = json!({
        "analysis": analysis_json,
        "date_order": analysis.date_order,
        "remembered": choices.remember
    });
    let mut tx = pool.begin().await.map_err(|_| unavailable())?;
    for plan in &analysis.sheets {
        sqlx::query(
            "UPDATE import_sheets
             SET included = $4, header_row = $5, data_start = $6, data_end = $7
             WHERE company_id = $1 AND session_id = $2 AND name = $3",
        )
        .bind(scope.company_id)
        .bind(session_id)
        .bind(&plan.name)
        .bind(plan.included)
        .bind(plan.header_row as i32)
        .bind((plan.header_row as i32).saturating_add(1))
        .bind(5_000_i32)
        .execute(&mut *tx)
        .await
        .map_err(|_| unavailable())?;
    }
    sqlx::query("DELETE FROM import_documents WHERE company_id = $1 AND session_id = $2")
        .bind(scope.company_id)
        .bind(session_id)
        .execute(&mut *tx)
        .await
        .map_err(|_| unavailable())?;
    sqlx::query("DELETE FROM import_issues WHERE company_id = $1 AND session_id = $2")
        .bind(scope.company_id)
        .bind(session_id)
        .execute(&mut *tx)
        .await
        .map_err(|_| unavailable())?;
    for (position, document) in documents.iter().enumerate() {
        let id = Uuid::new_v4();
        let key = format!("i{}", id.simple());
        let payload = json!({
            "fields": document.fields,
            "lines": document.lines,
            "source_rows": document.source_rows,
            "sheet_name": document.sheet_name,
            "rounding_acknowledged": false,
            "create_party": false,
            "create_despite_match": false,
            "on_account": false,
            "clears": []
        });
        sqlx::query(
            "INSERT INTO import_documents (
                id, company_id, session_id, position, source_key, payload, idempotency_key
             ) VALUES ($1, $2, $3, $4, $5, $6::jsonb, $7)",
        )
        .bind(id)
        .bind(scope.company_id)
        .bind(session_id)
        .bind(position as i32)
        .bind(truncate(&document.source_key, 80))
        .bind(payload.to_string())
        .bind(key)
        .execute(&mut *tx)
        .await
        .map_err(|_| unavailable())?;
        write_issues(
            &mut tx,
            scope.company_id,
            session_id,
            Some(id),
            &document.sheet_name,
            &document.source_key,
            &document.issues,
        )
        .await?;
    }
    if choices.remember {
        for plan in analysis.sheets.iter().filter(|plan| plan.included) {
            let headers = sheets
                .iter()
                .find(|sheet| sheet.name == plan.name)
                .map(|sheet| import_parse::headers_of(sheet, plan.header_row))
                .unwrap_or_default();
            let mut mapping = json!({ "columns": plan.columns, "date_order": analysis.date_order });
            if session.import_type == "expenses" {
                if let Some(object) = mapping.as_object_mut() {
                    object.insert(
                        "category_aliases".to_owned(),
                        crate::expense_import::alias_snapshot(pool, scope.company_id)
                            .await
                            .map_err(|_| unavailable())?,
                    );
                }
            }
            sqlx::query(
                "INSERT INTO import_mapping_profiles (company_id, import_type, source_system, name, headers, mapping, created_by)
                 VALUES ($1, $2, $3, $4, $5::jsonb, $6::jsonb, $7)
                 ON CONFLICT (company_id, import_type, lower(source_system), lower(name))
                 DO UPDATE SET headers = EXCLUDED.headers, mapping = EXCLUDED.mapping, created_at = now()",
            )
            .bind(scope.company_id)
            .bind(&session.import_type)
            .bind(&session.source_system)
            .bind(format!("Recognized {}", plan.role))
            .bind(serde_json::to_string(&headers).unwrap_or_else(|_| "[]".to_owned()))
            .bind(mapping.to_string())
            .bind(actor)
            .execute(&mut *tx)
            .await
            .map_err(|_| unavailable())?;
        }
    }
    let token = dataset_hash(&session, &mapping_json, &documents);
    let mut summary = json!({ "analysis": analysis_json });
    if session.import_type == "expenses" {
        let counted = analysis
            .category_totals
            .iter()
            .map(|row| (row.category.clone(), row.count))
            .collect::<Vec<_>>();
        let labels = crate::expense_import::unknown_file_groups(pool, scope.company_id, &counted)
            .await
            .map_err(|_| unavailable())?;
        let choices = crate::expense_import::active_category_choices(pool, scope.company_id)
            .await
            .map_err(|_| unavailable())?;
        let can_create = crate::access::scope(pool, actor, scope.company_id, "write_journals")
            .await
            .is_ok();
        summary.as_object_mut().expect("summary object").insert(
            "expense_categories".to_owned(),
            json!({
                "labels": labels,
                "choices": choices,
                "can_create": can_create
            }),
        );
    }
    sqlx::query(
        "UPDATE import_sessions
         SET status = 'mapped', options = $3::jsonb, dataset_token = $4, validated_token = '',
             summary = $5::jsonb, version = version + 1, updated_at = now()
         WHERE company_id = $1 AND id = $2",
    )
    .bind(scope.company_id)
    .bind(session_id)
    .bind(mapping_json.to_string())
    .bind(token)
    .bind(summary.to_string())
    .execute(&mut *tx)
    .await
    .map_err(|_| unavailable())?;
    tx.commit().await.map_err(|_| unavailable())?;
    validate_session(pool, scope, actor, session_id).await
}

pub async fn save_selection(
    pool: &PgPool,
    company_id: Uuid,
    session_id: Uuid,
    sheets: &[(Uuid, bool, i32, i32, i32, bool)],
) -> Result<Value, ImportError> {
    let _session = load_session(pool, company_id, session_id).await?;
    for (id, included, header, start, end, hidden) in sheets {
        if *start < 1 || *end < *start || *header < 1 {
            return Err(ImportError::new(
                422,
                "range",
                "The header row and data range are not valid.",
            ));
        }
        sqlx::query(
            "UPDATE import_sheets
             SET included = $4, header_row = $5, data_start = $6, data_end = $7, include_hidden = $8
             WHERE company_id = $1 AND session_id = $2 AND id = $3",
        )
        .bind(company_id)
        .bind(session_id)
        .bind(id)
        .bind(included)
        .bind(header)
        .bind(start)
        .bind(end)
        .bind(hidden)
        .execute(pool)
        .await
        .map_err(|_| unavailable())?;
    }
    invalidate(pool, company_id, session_id).await?;
    session_body(pool, company_id, session_id).await
}

pub async fn sheet_preview(
    pool: &PgPool,
    company_id: Uuid,
    session_id: Uuid,
    sheet_id: Uuid,
) -> Result<Value, ImportError> {
    let row = sqlx::query_as::<_, (String, String, String)>(
        "SELECT name, grid::text, notes::text FROM import_sheets
         WHERE company_id = $1 AND session_id = $2 AND id = $3",
    )
    .bind(company_id)
    .bind(session_id)
    .bind(sheet_id)
    .fetch_optional(pool)
    .await
    .map_err(|_| unavailable())?
    .ok_or_else(not_found)?;
    let rows: Vec<SourceRow> = serde_json::from_str(&row.1).map_err(|_| unavailable())?;
    let preview: Vec<Vec<String>> = rows
        .iter()
        .take(12)
        .map(|source| source.cells.iter().map(|cell| cell.value.clone()).collect())
        .collect();
    let headers = if let Some(first) = rows.first() {
        import_parse::headers_of(
            &Sheet {
                name: row.0.clone(),
                kind: "worksheet".to_owned(),
                rows: vec![first.clone()],
                notes: Vec::new(),
            },
            first.number,
        )
    } else {
        Vec::new()
    };
    Ok(json!({
        "name": row.0,
        "headers": headers,
        "preview": preview,
        "notes": serde_json::from_str::<Value>(&row.2).unwrap_or(json!([])),
        "row_count": rows.len()
    }))
}

pub async fn suggestions(
    pool: &PgPool,
    company_id: Uuid,
    session_id: Uuid,
) -> Result<Value, ImportError> {
    let session = load_session(pool, company_id, session_id).await?;
    let headers = included_headers(pool, company_id, session_id).await?;
    Ok(json!({
        "headers": headers,
        "fields": import_parse::field_names(&session.import_type),
        "suggestions": suggest_mapping(&session.import_type, &headers)
    }))
}

pub async fn save_mapping(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    session_id: Uuid,
    options: MapOptions,
    profile_name: Option<&str>,
    create_missing_parties: bool,
    on_account: bool,
) -> Result<Value, ImportError> {
    let session = load_session(pool, company_id, session_id).await?;
    let loaded = included_sheets(pool, company_id, session_id).await?;
    if loaded.is_empty() {
        return Err(ImportError::new(
            422,
            "no_sheet",
            "Choose at least one worksheet or page.",
        ));
    }
    let header_sets: Vec<Vec<String>> = loaded
        .iter()
        .map(|(sheet, _, header, _, _, _)| import_parse::headers_of(sheet, *header))
        .collect();
    if header_sets
        .iter()
        .skip(1)
        .any(|headers| headers != &header_sets[0])
    {
        return Err(ImportError::new(
            422,
            "headers_differ",
            "The included worksheets do not share the same header. Import one worksheet at a time.",
        ));
    }
    let mut options = options;
    let dollar: Option<(String, bool)> = sqlx::query_as(
        "SELECT currency_code, confirmed FROM import_currency_mappings WHERE company_id = $1 AND source_label = '$'",
    )
    .bind(company_id)
    .fetch_optional(pool)
    .await
    .map_err(|_| unavailable())?;
    options.dollar_currency = None;
    options.dollar_confirmed = false;
    if let Some((code, confirmed)) = dollar {
        options.dollar_currency = Some(code);
        options.dollar_confirmed = confirmed;
    }
    let mut documents = import_parse::build_documents(&session.import_type, &loaded, &options)
        .map_err(parse_error)?;
    if session.import_type == "expenses" {
        let sheets = loaded
            .iter()
            .map(|(sheet, _, _, _, _, _)| sheet.clone())
            .collect::<Vec<_>>();
        crate::import_analyze::attach_party_wrap_notes(&mut documents, &sheets);
    }
    let mut mapping_json = json!({
        "columns": options.columns,
        "replacements": options.replacements,
        "defaults": options.defaults,
        "date_order": options.date_order,
        "decimal_separator": options.decimal_separator,
        "thousands_separator": options.thousands_separator,
        "excel_dates": options.excel_dates,
        "include_totals": options.include_totals
    });
    if session.import_type == "expenses" {
        if let Some(object) = mapping_json.as_object_mut() {
            object.insert(
                "category_aliases".to_owned(),
                crate::expense_import::alias_snapshot(pool, company_id)
                    .await
                    .map_err(|_| unavailable())?,
            );
        }
    }
    let mut tx = pool.begin().await.map_err(|_| unavailable())?;
    sqlx::query("DELETE FROM import_documents WHERE company_id = $1 AND session_id = $2")
        .bind(company_id)
        .bind(session_id)
        .execute(&mut *tx)
        .await
        .map_err(|_| unavailable())?;
    sqlx::query("DELETE FROM import_issues WHERE company_id = $1 AND session_id = $2")
        .bind(company_id)
        .bind(session_id)
        .execute(&mut *tx)
        .await
        .map_err(|_| unavailable())?;
    for (position, document) in documents.iter().enumerate() {
        let id = Uuid::new_v4();
        let key = format!("i{}", id.simple());
        let payload = json!({
            "fields": document.fields,
            "lines": document.lines,
            "source_rows": document.source_rows,
            "sheet_name": document.sheet_name,
            "rounding_acknowledged": false,
            "create_party": create_missing_parties,
            "create_despite_match": false,
            "on_account": on_account,
            "clears": []
        });
        sqlx::query(
            "INSERT INTO import_documents (
                id, company_id, session_id, position, source_key, payload, idempotency_key
             ) VALUES ($1, $2, $3, $4, $5, $6::jsonb, $7)",
        )
        .bind(id)
        .bind(company_id)
        .bind(session_id)
        .bind(position as i32)
        .bind(truncate(&document.source_key, 80))
        .bind(payload.to_string())
        .bind(key)
        .execute(&mut *tx)
        .await
        .map_err(|_| unavailable())?;
        write_issues(
            &mut tx,
            company_id,
            session_id,
            Some(id),
            &document.sheet_name,
            &document.source_key,
            &document.issues,
        )
        .await?;
    }
    let token = dataset_hash(&session, &mapping_json, &documents);
    sqlx::query(
        "UPDATE import_sessions
         SET status = 'mapped', options = $3::jsonb, dataset_token = $4, validated_token = '',
             version = version + 1, updated_at = now()
         WHERE company_id = $1 AND id = $2",
    )
    .bind(company_id)
    .bind(session_id)
    .bind(mapping_json.to_string())
    .bind(token)
    .execute(&mut *tx)
    .await
    .map_err(|_| unavailable())?;
    if let Some(name) = profile_name.map(str::trim).filter(|name| !name.is_empty()) {
        sqlx::query(
            "INSERT INTO import_mapping_profiles (company_id, import_type, source_system, name, headers, mapping, created_by)
             VALUES ($1, $2, $3, $4, $5::jsonb, $6::jsonb, $7)
             ON CONFLICT (company_id, import_type, lower(source_system), lower(name))
             DO UPDATE SET headers = EXCLUDED.headers, mapping = EXCLUDED.mapping, created_at = now()",
        )
        .bind(company_id)
        .bind(&session.import_type)
        .bind(&session.source_system)
        .bind(name)
        .bind(serde_json::to_string(&header_sets[0]).unwrap_or_else(|_| "[]".to_owned()))
        .bind(mapping_json.to_string())
        .bind(actor)
        .execute(&mut *tx)
        .await
        .map_err(|_| unavailable())?;
    }
    tx.commit().await.map_err(|_| unavailable())?;
    session_body(pool, company_id, session_id).await
}

pub async fn saved_profiles(
    pool: &PgPool,
    company_id: Uuid,
    import_type_id: &str,
) -> Result<Value, ImportError> {
    let rows = sqlx::query_as::<_, (Uuid, String, String, String)>(
        "SELECT id, name, source_system, headers::text
         FROM import_mapping_profiles
         WHERE company_id = $1 AND import_type = $2
         ORDER BY lower(name)",
    )
    .bind(company_id)
    .bind(import_type_id)
    .fetch_all(pool)
    .await
    .map_err(|_| unavailable())?;
    Ok(json!({
        "profiles": rows.into_iter().map(|row| json!({
            "id": row.0, "name": row.1, "source_system": row.2,
            "headers": serde_json::from_str::<Value>(&row.3).unwrap_or(json!([]))
        })).collect::<Vec<_>>()
    }))
}

pub async fn apply_profile(
    pool: &PgPool,
    company_id: Uuid,
    session_id: Uuid,
    profile_id: Uuid,
) -> Result<Value, ImportError> {
    let current = included_headers(pool, company_id, session_id).await?;
    let saved = sqlx::query_as::<_, (String, String)>(
        "SELECT headers::text, mapping::text FROM import_mapping_profiles
         WHERE company_id = $1 AND id = $2",
    )
    .bind(company_id)
    .bind(profile_id)
    .fetch_optional(pool)
    .await
    .map_err(|_| unavailable())?
    .ok_or_else(not_found)?;
    let saved_headers: Vec<String> = serde_json::from_str(&saved.0).map_err(|_| unavailable())?;
    if let Some(message) = import_parse::profile_difference(&saved_headers, &current) {
        return Err(ImportError::new(422, "profile_stale", message));
    }
    Ok(json!({
        "applied": false,
        "mapping": serde_json::from_str::<Value>(&saved.1).unwrap_or(json!({})),
        "message": "The columns still match this profile. Review the mapping and save it. It has not been applied to the rows yet."
    }))
}

pub async fn update_document(
    pool: &PgPool,
    company_id: Uuid,
    session_id: Uuid,
    document_id: Uuid,
    action: &str,
    fields: Map<String, Value>,
    clears: Vec<String>,
    flags: Map<String, Value>,
    target_id: Option<Uuid>,
    replace_target: bool,
) -> Result<Value, ImportError> {
    if !matches!(action, "create" | "update" | "skip") {
        return Err(ImportError::new(
            422,
            "action",
            "Choose Create, Update, or Skip.",
        ));
    }
    let mut payload = document_payload(pool, company_id, session_id, document_id).await?;
    let existing = payload
        .get("fields")
        .and_then(Value::as_object)
        .cloned()
        .unwrap_or_default();
    let party_source = party_decision_source(&existing, &flags);
    let previous_total = existing
        .get("file_total")
        .and_then(Value::as_str)
        .map(str::to_owned);
    let mut merged = existing;
    for (key, value) in fields {
        merged.insert(key, value);
    }
    if let Some(lines) = payload.get_mut("lines").and_then(Value::as_array_mut) {
        follow_corrected_total(
            lines,
            previous_total.as_deref(),
            merged.get("file_total").and_then(Value::as_str),
        );
    }
    payload.insert("fields".to_owned(), Value::Object(merged));
    payload.insert("clears".to_owned(), json!(clears));
    for (key, value) in &flags {
        payload.insert(key.clone(), value.clone());
    }
    stamp_party_link(&mut payload, &flags, party_source.as_deref());
    let saved_payload = Value::Object(payload.clone());
    sqlx::query(
        "UPDATE import_documents SET action = $4, payload = $5::jsonb, status = 'pending',
            target_id = CASE WHEN $6 THEN $7 ELSE target_id END
         WHERE company_id = $1 AND session_id = $2 AND id = $3",
    )
    .bind(company_id)
    .bind(session_id)
    .bind(document_id)
    .bind(action)
    .bind(saved_payload.to_string())
    .bind(replace_target)
    .bind(target_id)
    .execute(pool)
    .await
    .map_err(|_| unavailable())?;
    if let Some(source) = party_source.as_deref() {
        let field = flags
            .get("party_field")
            .and_then(Value::as_str)
            .unwrap_or("");
        let siblings = sqlx::query_as::<_, (Uuid, String)>(
            "SELECT id, payload::text FROM import_documents
             WHERE company_id = $1 AND session_id = $2 AND id <> $3",
        )
        .bind(company_id)
        .bind(session_id)
        .bind(document_id)
        .fetch_all(pool)
        .await
        .map_err(|_| unavailable())?;
        for (id, text) in siblings {
            let mut sibling: Map<String, Value> =
                serde_json::from_str(&text).map_err(|_| unavailable())?;
            let current = sibling
                .get("fields")
                .and_then(Value::as_object)
                .and_then(|fields| fields.get(field))
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim();
            if !current.eq_ignore_ascii_case(source) {
                continue;
            }
            if let Some(fields_object) = sibling.get_mut("fields").and_then(Value::as_object_mut) {
                if let Some(saved_fields) = saved_payload.as_object() {
                    for key in [field, "billing_address", "owning_cr"] {
                        if let Some(value) = flags_field(saved_fields, key) {
                            fields_object.insert(key.to_owned(), Value::String(value));
                        }
                    }
                }
            }
            stamp_party_link(&mut sibling, &flags, Some(source));
            sqlx::query(
                "UPDATE import_documents SET payload = $2::jsonb, status = 'pending' WHERE id = $1",
            )
            .bind(id)
            .bind(Value::Object(sibling).to_string())
            .execute(pool)
            .await
            .map_err(|_| unavailable())?;
        }
    }
    invalidate(pool, company_id, session_id).await?;
    session_body(pool, company_id, session_id).await
}

/// A row read from a totals-only sheet has one line made from the total:
/// quantity 1, price equal to the total, no source amount or tax. When staff
/// correct that total, the line follows it. Any other edit (choosing a party,
/// a category, skip or create) leaves every line exactly as the file gave it.
fn follow_corrected_total(lines: &mut [Value], previous: Option<&str>, current: Option<&str>) {
    let (Some(previous), Some(current)) = (previous, current) else {
        return;
    };
    if previous.trim() == current.trim() || lines.len() != 1 {
        return;
    }
    let Some(line) = lines[0].as_object_mut() else {
        return;
    };
    let quantity = text_field(line, "quantity");
    let one = quantity.is_empty()
        || Decimal::from_str_exact(&quantity).is_ok_and(|value| value == Decimal::ONE);
    let price = text_field(line, "unit_price");
    let same_price = price == previous.trim()
        || matches!(
            (
                Decimal::from_str_exact(&price),
                Decimal::from_str_exact(previous.trim())
            ),
            (Ok(left), Ok(right)) if left == right
        );
    let from_total = one
        && same_price
        && ["line_amount", "tax_amount", "tax_percent", "discount"]
            .iter()
            .all(|field| text_field(line, field).is_empty());
    if !from_total {
        return;
    }
    line.insert("unit_price".to_owned(), Value::String(current.to_owned()));
    if quantity.is_empty() {
        line.insert("quantity".to_owned(), Value::String("1".to_owned()));
    }
}

fn party_decision_source(
    fields: &Map<String, Value>,
    flags: &Map<String, Value>,
) -> Option<String> {
    let decision = flags.get("party_decision").and_then(Value::as_str)?;
    if !matches!(decision, "use" | "create") {
        return None;
    }
    let field = flags.get("party_field").and_then(Value::as_str)?;
    if !matches!(field, "party_name" | "customer_attribution") {
        return None;
    }
    let source = fields
        .get(field)
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim()
        .to_owned();
    if source.is_empty() {
        None
    } else {
        Some(source)
    }
}

fn flags_field(payload: &Map<String, Value>, key: &str) -> Option<String> {
    payload
        .get("fields")
        .and_then(Value::as_object)
        .and_then(|fields| fields.get(key))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .map(str::to_owned)
}

fn stamp_party_link(
    payload: &mut Map<String, Value>,
    flags: &Map<String, Value>,
    source: Option<&str>,
) {
    let Some(decision) = flags.get("party_decision").and_then(Value::as_str) else {
        return;
    };
    if !matches!(decision, "use" | "create" | "none") {
        return;
    }
    let Some(field) = flags.get("party_field").and_then(Value::as_str) else {
        return;
    };
    if !matches!(field, "party_name" | "customer_attribution") {
        return;
    }
    let create = decision == "create" && flags.get("create_party") == Some(&Value::Bool(true));
    let mut link = Map::new();
    link.insert("decision".to_owned(), json!(decision));
    link.insert(
        "role".to_owned(),
        flags.get("party_role").cloned().unwrap_or(json!("")),
    );
    link.insert(
        "source_name".to_owned(),
        json!(source.unwrap_or("").to_owned()),
    );
    link.insert("create_party".to_owned(), json!(create));
    if let Some(id) = flags
        .get("party_id")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|id| !id.is_empty())
    {
        link.insert("id".to_owned(), json!(id));
    }
    let mut links = payload
        .get("party_links")
        .and_then(Value::as_object)
        .cloned()
        .unwrap_or_default();
    links.insert(field.to_owned(), Value::Object(link));
    payload.insert("party_links".to_owned(), Value::Object(links));
    payload.insert("party_decision".to_owned(), json!(decision));
    payload.insert("party_field".to_owned(), json!(field));
    if let Some(role) = flags.get("party_role") {
        payload.insert("party_role".to_owned(), role.clone());
    }
    if let Some(id) = flags.get("party_id") {
        payload.insert("party_id".to_owned(), id.clone());
    }
    payload.insert("create_party".to_owned(), json!(create));
}

pub async fn save_expense_categories(
    pool: &PgPool,
    scope: &Scope,
    actor: Uuid,
    session_id: Uuid,
    decisions: Vec<crate::expense_import::CategoryDecision>,
) -> Result<Value, ImportError> {
    let session = load_session(pool, scope.company_id, session_id).await?;
    if session.import_type != "expenses" {
        return Err(ImportError::new(
            422,
            "import_type",
            "Category choices are saved on an expense import.",
        ));
    }
    crate::expense_import::save_decisions(pool, scope.company_id, actor, &decisions)
        .await
        .map_err(category_decision_error)?;
    validate_session(pool, scope, actor, session_id).await
}

pub async fn validate_session(
    pool: &PgPool,
    scope: &Scope,
    actor: Uuid,
    session_id: Uuid,
) -> Result<Value, ImportError> {
    let session = load_session(pool, scope.company_id, session_id).await?;
    let documents = load_documents(pool, scope.company_id, session_id).await?;
    let mut tx = pool.begin().await.map_err(|_| unavailable())?;
    sqlx::query(
        "DELETE FROM import_issues WHERE company_id = $1 AND session_id = $2 AND code = 'rounding'",
    )
    .bind(scope.company_id)
    .bind(session_id)
    .execute(&mut *tx)
    .await
    .map_err(|_| unavailable())?;
    sqlx::query("DELETE FROM import_issues WHERE company_id = $1 AND session_id = $2 AND source_row IS NULL AND code <> 'name_split'")
        .bind(scope.company_id)
        .bind(session_id)
        .execute(&mut *tx)
        .await
        .map_err(|_| unavailable())?;
    let mut blocking = 0i64;
    let mut file_total = Decimal::ZERO;
    let mut calculated_total = Decimal::ZERO;
    let mut category_groups = BTreeMap::new();
    for document in &documents {
        if document.action == "skip" || document.status == "committed" {
            continue;
        }
        // Errors found while the file was read and that validation cannot
        // recompute (rows of one document that disagree, a lost leading zero,
        // a statement read as a bill) stay until the file is read again.
        // Every other issue is rebuilt below from the current document.
        sqlx::query(
            "DELETE FROM import_issues
             WHERE company_id = $1 AND session_id = $2 AND document_id = $3
               AND NOT (severity = 'error' AND code = ANY($4::text[]))",
        )
        .bind(scope.company_id)
        .bind(session_id)
        .bind(document.id)
        .bind(&READING_ERRORS[..])
        .execute(&mut *tx)
        .await
        .map_err(|_| unavailable())?;
        let (mut issues, mut calculated) =
            check_business(pool, scope, actor, &session, document).await?;
        let stated_total = document
            .payload
            .get("fields")
            .and_then(|fields| fields.get("file_total"))
            .and_then(Value::as_str)
            .unwrap_or("");
        let stated_out = crate::import_analyze::expense_books(&session.import_type)
            && !stated_total.is_empty()
            && crate::import_analyze::expense_amount_outcome(stated_total) == "left_out";
        if stated_out && !issues.iter().any(|issue| issue.1 == "lines") {
            issues.push(err_tuple(
                "review",
                "lines",
                "This expense total is negative or could not be read, so the row was left out.",
                "Enter zero or a positive amount, then import this row.",
                "file_total",
                stated_total,
            ));
        }
        let leave_out = crate::import_analyze::expense_books(&session.import_type)
            && (issues.iter().any(|issue| issue.1 == "duplicate_expense")
                || issues
                    .iter()
                    .any(|issue| issue.1 == "lines" && issue.2.contains("not a positive"))
                || stated_out);
        if leave_out {
            for issue in &mut issues {
                if issue.1 == "lines" && issue.2.contains("not a positive") {
                    issue.0 = "review".to_owned();
                    issue.2 = "This expense total is negative or could not be read, so the row was left out."
                        .to_owned();
                    issue.3 = "Enter zero or a positive amount, then import this row.".to_owned();
                }
            }
        }
        if session.import_type == "expenses" {
            crate::expense_import::accumulate_review(
                &mut category_groups,
                &calculated,
                source_row_count(document),
            );
        }
        let mut payload = document.payload.clone();
        if let Some(party) = calculated.get("party").and_then(Value::as_str) {
            if !party.is_empty() {
                if let Some(fields) = payload.get_mut("fields").and_then(Value::as_object_mut) {
                    if text_field(fields, "party_name").is_empty() {
                        fields.insert("party_name".to_owned(), Value::String(party.to_owned()));
                    }
                }
            }
        }
        if let Some(object) = payload.as_object_mut() {
            for key in [
                "destination",
                "destination_company_id",
                "destination_company_name",
                "filing_vertical",
                "vertical_evidence",
            ] {
                if let Some(value) = calculated.get(key) {
                    if !value.is_null() {
                        object.insert(key.to_owned(), value.clone());
                    }
                }
            }
        }
        if document.action == "update" {
            if let Some(target) = document.target_id {
                if let Some(seen) = organization_seen(pool, scope.company_id, target).await? {
                    if let Some(object) = calculated.as_object_mut() {
                        object.insert("seen".to_owned(), seen);
                    }
                }
            }
        }
        blocking += issues.iter().filter(|issue| issue.0 == "error").count() as i64;
        // A quotation, statement, or unreadable row is already an error from
        // the file read. Validation must keep that document out of the books.
        let reading_errors: i64 = sqlx::query_scalar(
            "SELECT COUNT(*) FROM import_issues
             WHERE company_id = $1 AND session_id = $2 AND document_id = $3 AND severity = 'error'",
        )
        .bind(scope.company_id)
        .bind(session_id)
        .bind(document.id)
        .fetch_one(&mut *tx)
        .await
        .map_err(|_| unavailable())?;
        blocking += reading_errors;
        if let Some(total) = calculated.get("total").and_then(Value::as_str) {
            if let Ok(amount) = Decimal::from_str_exact(total) {
                calculated_total += amount;
            }
        }
        if let Some(total) = document
            .payload
            .get("fields")
            .and_then(|fields| fields.get("file_total"))
            .and_then(Value::as_str)
        {
            if let Ok(amount) = Decimal::from_str_exact(total) {
                file_total += amount;
            }
        }
        let status = if reading_errors > 0 || issues.iter().any(|issue| issue.0 == "error") {
            "invalid"
        } else {
            "valid"
        };
        if leave_out {
            sqlx::query(
                "UPDATE import_documents SET action = 'skip' WHERE company_id = $1 AND id = $2 AND session_id = $3",
            )
            .bind(scope.company_id)
            .bind(document.id)
            .bind(session_id)
            .execute(&mut *tx)
            .await
            .map_err(|_| unavailable())?;
        }
        sqlx::query(
            "UPDATE import_documents SET status = $4, calculated = $5::jsonb, payload = $6::jsonb WHERE company_id = $1 AND id = $2 AND session_id = $3",
        )
        .bind(scope.company_id)
        .bind(document.id)
        .bind(session_id)
        .bind(status)
        .bind(calculated.to_string())
        .bind(payload.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| unavailable())?;
        let located_row = document
            .payload
            .get("source_rows")
            .and_then(Value::as_array)
            .and_then(|rows| rows.first())
            .and_then(Value::as_i64);
        for (severity, code, message, suggestion, field, original) in issues {
            let message = match located_row {
                Some(row) => format!("Row {row} ({}): {message}", document.source_key),
                None => format!("{}: {message}", document.source_key),
            };
            sqlx::query(
                "INSERT INTO import_issues (
                    company_id, session_id, document_id, sheet_name, source_row, field, original_value, severity, code, message, suggestion
                 ) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11)",
            )
            .bind(scope.company_id)
            .bind(session_id)
            .bind(document.id)
            .bind(truncate(document.payload.get("sheet_name").and_then(Value::as_str).unwrap_or(""), 120))
            .bind(located_row.map(|row| row as i32))
            .bind(truncate(&field, 80))
            .bind(truncate(&original, 500))
            .bind(severity)
            .bind(truncate(&code, 80))
            .bind(truncate(&message, 500))
            .bind(truncate(&suggestion, 500))
            .execute(&mut *tx)
            .await
            .map_err(|_| unavailable())?;
        }
    }
    let mut summary = json!({
        "file_total": format_money(file_total),
        "calculated_total": format_money(calculated_total),
        "difference": format_money((file_total - calculated_total).abs()),
        "blocking_errors": blocking,
        "documents": documents.len()
    });
    if let Some(analysis) = session.summary.get("analysis") {
        summary
            .as_object_mut()
            .expect("summary object")
            .insert("analysis".to_owned(), analysis.clone());
    }
    if let Some(progress) = session.summary.get("progress") {
        summary
            .as_object_mut()
            .expect("summary object")
            .insert("progress".to_owned(), progress.clone());
    }
    if session.import_type == "expenses" {
        let choices = crate::expense_import::active_category_choices(pool, scope.company_id)
            .await
            .map_err(|_| unavailable())?;
        let can_create = crate::access::scope(pool, actor, scope.company_id, "write_journals")
            .await
            .is_ok();
        summary.as_object_mut().expect("summary object").insert(
            "expense_categories".to_owned(),
            json!({
                "labels": category_groups.into_values().collect::<Vec<_>>(),
                "choices": choices,
                "can_create": can_create
            }),
        );
    }
    sqlx::query(
        "UPDATE import_sessions
         SET status = 'validated', validated_token = dataset_token,
             summary = $3::jsonb, version = version + 1, updated_at = now()
         WHERE company_id = $1 AND id = $2",
    )
    .bind(scope.company_id)
    .bind(session_id)
    .bind(summary.to_string())
    .execute(&mut *tx)
    .await
    .map_err(|_| unavailable())?;
    tx.commit().await.map_err(|_| unavailable())?;
    session_body(pool, scope.company_id, session_id).await
}

pub async fn commit_session(
    pool: &PgPool,
    files: &dyn crate::attachments::AttachmentStore,
    scope: &Scope,
    actor: Uuid,
    session_token: &[u8],
    session_id: Uuid,
    import_valid_only: bool,
    reviews_accepted: bool,
) -> Result<Value, ImportError> {
    let session = load_session(pool, scope.company_id, session_id).await?;
    if session.validated_token.is_empty() {
        return Err(ImportError::new(
            422,
            "validation_required",
            "Check this file before importing. Nothing was saved.",
        ));
    }
    if session.validated_token != session.dataset_token {
        return Err(ImportError::new(
            422,
            "validation_stale",
            "The file, mapping, or corrections changed after the last validation. Validate again. Nothing was saved.",
        ));
    }
    let claimed = sqlx::query_scalar::<_, Uuid>(
        "UPDATE import_sessions
         SET status = 'committing', reviews_accepted = $3, cancel_requested = false, updated_at = now()
         WHERE company_id = $1 AND id = $2
           AND (
             status IN ('validated', 'approved', 'interrupted', 'committing')
             OR (
               status = 'completed'
               AND (
                 NOT EXISTS (
                   SELECT 1 FROM import_outcomes
                   WHERE company_id = import_sessions.company_id
                     AND session_id = import_sessions.id
                     AND undone_at IS NULL
                 )
                 OR EXISTS (
                   SELECT 1 FROM import_documents
                   WHERE company_id = import_sessions.company_id
                     AND session_id = import_sessions.id
                     AND status <> 'committed'
                     AND action <> 'skip'
                 )
               )
             )
           )
           AND (status <> 'committing' OR updated_at < now() - interval '2 minutes')
         RETURNING id",
    )
    .bind(scope.company_id)
    .bind(session_id)
    .bind(reviews_accepted)
    .fetch_optional(pool)
    .await
    .map_err(|_| unavailable())?;
    if claimed.is_none() {
        let message = if session.status == "committing" {
            "This import is already being saved. Wait for it to finish."
        } else if session.status == "completed" {
            "These invoices were already imported. Use Reset test before importing this file again."
        } else {
            "This file has not been checked, so nothing was saved."
        };
        return Err(ImportError::new(409, "import_busy", message));
    }
    let total = sqlx::query_scalar::<_, i64>(
        "SELECT count(*) FROM import_documents WHERE company_id = $1 AND session_id = $2",
    )
    .bind(scope.company_id)
    .bind(session_id)
    .fetch_one(pool)
    .await
    .map_err(|_| unavailable())?;
    let _ = set_progress(pool, scope.company_id, session_id, 0, total, "checking").await;
    let expense_import = crate::import_analyze::expense_books(&session.import_type);
    if expense_import {
        refill_expense_accounts(pool, scope.company_id, session_id).await?;
        create_confirmed_expense_parties(pool, scope, actor, session_token, &session).await?;
    }
    let fresh = validate_session(pool, scope, actor, session_id).await?;
    sqlx::query("UPDATE import_sessions SET status = 'committing', updated_at = now() WHERE company_id = $1 AND id = $2")
        .bind(scope.company_id)
        .bind(session_id)
        .execute(pool)
        .await
        .map_err(|_| unavailable())?;
    let blocking = fresh["session"]["summary"]["blocking_errors"]
        .as_i64()
        .unwrap_or(1);
    let reviews = fresh["issues"].as_array().is_some_and(|issues| {
        issues
            .iter()
            .any(|issue| issue["severity"] == "review" || issue["severity"] == "error")
    });
    if blocking > 0 && !import_valid_only && !expense_import {
        let _ = mark_status(pool, scope.company_id, session_id, "validated").await;
        return Err(ImportError::new(
            422,
            "blocking_errors",
            "Resolve the blocking errors, or explicitly import only the valid documents. Nothing was saved.",
        ));
    }
    if reviews && !reviews_accepted && blocking == 0 && !expense_import {
        let _ = mark_status(pool, scope.company_id, session_id, "validated").await;
        return Err(ImportError::new(
            422,
            "reviews_pending",
            "Accept the review notes or correct them. Nothing was saved.",
        ));
    }
    let kind = import_type(&session.import_type).ok_or_else(|| {
        ImportError::new(422, "import_type", "That import type is not available.")
    })?;
    if kind.posts_immediately {
        sqlx::query("UPDATE import_sessions SET status = 'approved', updated_at = now() WHERE company_id = $1 AND id = $2")
            .bind(scope.company_id)
            .bind(session_id)
            .execute(pool)
            .await
            .map_err(|_| unavailable())?;
        let mut body = session_body(pool, scope.company_id, session_id).await?;
        body["message"] = json!(
            "The review is approved. These records post immediately, so they are still only in the import. Use Post imported records when you intend to post them."
        );
        return Ok(body);
    }
    let documents = load_documents(pool, scope.company_id, session_id).await?;
    let total = documents.len() as i64;
    let _ = set_progress(pool, scope.company_id, session_id, 0, total, "saving").await;
    let mut saved = 0u32;
    let mut pending = 0u32;
    let mut already = 0u32;
    let mut processed = 0i64;
    let mut failed = 0u32;
    let mut left_out = 0u32;
    let mut stopped = false;
    let keep_going =
        import_valid_only || crate::import_analyze::expense_books(&session.import_type);
    for document in documents {
        if cancel_requested(pool, scope.company_id, session_id).await? {
            mark_status(pool, scope.company_id, session_id, "interrupted").await?;
            stopped = true;
            break;
        }
        if expense_import {
            let codes = expense_review_codes(pool, scope.company_id, document.id).await?;
            match crate::import_analyze::expense_hold(&document.action, &document.status, &codes) {
                crate::import_analyze::ExpenseHold::AlreadyImported => {
                    if document.status != "committed" {
                        let _ = sqlx::query("UPDATE import_documents SET status = 'skipped' WHERE id = $1 AND status <> 'committed'")
                            .bind(document.id)
                            .execute(pool)
                            .await;
                    }
                    already += 1;
                    processed += 1;
                    let _ = set_progress(
                        pool,
                        scope.company_id,
                        session_id,
                        processed,
                        total,
                        "saving",
                    )
                    .await;
                    continue;
                }
                crate::import_analyze::ExpenseHold::LeaveOut => {
                    let _ = sqlx::query("UPDATE import_documents SET status = 'skipped' WHERE id = $1 AND status <> 'committed'")
                        .bind(document.id)
                        .execute(pool)
                        .await;
                    processed += 1;
                    let _ = set_progress(
                        pool,
                        scope.company_id,
                        session_id,
                        processed,
                        total,
                        "saving",
                    )
                    .await;
                    continue;
                }
                crate::import_analyze::ExpenseHold::PendingReview => {
                    let _ = sqlx::query(
                        "UPDATE import_documents SET status = 'pending' WHERE id = $1 AND status <> 'committed'",
                    )
                    .bind(document.id)
                    .execute(pool)
                    .await;
                    pending += 1;
                    processed += 1;
                    let _ = set_progress(
                        pool,
                        scope.company_id,
                        session_id,
                        processed,
                        total,
                        "saving",
                    )
                    .await;
                    continue;
                }
                crate::import_analyze::ExpenseHold::Write => {}
            }
        } else if document.action == "skip" || (document.status == "invalid" && keep_going) {
            let _ = sqlx::query("UPDATE import_documents SET status = 'skipped' WHERE id = $1 AND status <> 'committed'")
                .bind(document.id)
                .execute(pool)
                .await;
            left_out += 1;
            processed += 1;
            let _ = set_progress(
                pool,
                scope.company_id,
                session_id,
                processed,
                total,
                "saving",
            )
            .await;
            continue;
        }
        if document.status == "committed" {
            saved += 1;
            processed += 1;
            let _ = set_progress(
                pool,
                scope.company_id,
                session_id,
                processed,
                total,
                "saving",
            )
            .await;
            continue;
        }
        if document.status == "invalid" {
            mark_status(pool, scope.company_id, session_id, "interrupted").await?;
            return Err(ImportError::new(
                422,
                "blocking_errors",
                "A document became invalid before it was saved. Nothing further was saved.",
            ));
        }
        let outcome = write_document(
            pool,
            files,
            scope,
            actor,
            session_token,
            &session,
            &document,
        )
        .await;
        match outcome {
            Ok(()) => {
                saved += 1;
                sqlx::query("UPDATE import_sessions SET updated_at = now() WHERE id = $1")
                    .bind(session_id)
                    .execute(pool)
                    .await
                    .map_err(|_| unavailable())?;
            }
            Err(error) => {
                failed += 1;
                let located = ImportError::new(
                    error.status,
                    error.code,
                    format!("{}: {}", document.source_key, error.message),
                );
                record_issue(
                    pool,
                    scope.company_id,
                    session_id,
                    &document,
                    &located.message,
                )
                .await?;
                if !keep_going {
                    mark_status(pool, scope.company_id, session_id, "interrupted").await?;
                    return Err(located);
                }
            }
        }
        processed += 1;
        let _ = set_progress(
            pool,
            scope.company_id,
            session_id,
            processed,
            total,
            "saving",
        )
        .await;
    }
    if expense_import {
        let notice = crate::import_analyze::expense_commit_notice(saved, pending, already);
        if !(saved == 0 && pending == 0 && already == 0) {
            if saved == 0 {
                mark_status(pool, scope.company_id, session_id, "validated").await?;
            } else {
                mark_status(pool, scope.company_id, session_id, "completed").await?;
                audit(
                    pool,
                    actor,
                    scope.company_id,
                    "import_completed",
                    &format!("import {session_id} {}", session.import_type),
                )
                .await?;
            }
            let mut body = session_body(pool, scope.company_id, session_id).await?;
            if !notice.is_empty() {
                body["message"] = json!(notice);
            }
            return Ok(body);
        }
    }
    let outcome = json!({
        "total": total,
        "processed": processed,
        "saved": saved,
        "left_out": left_out,
        "failed": failed,
        "stopped": stopped
    });
    sqlx::query(
        "UPDATE import_sessions
         SET summary = jsonb_set(summary, '{commit}', $3::jsonb), updated_at = now()
         WHERE company_id = $1 AND id = $2",
    )
    .bind(scope.company_id)
    .bind(session_id)
    .bind(outcome.to_string())
    .execute(pool)
    .await
    .map_err(|_| unavailable())?;
    if stopped {
        // A stop is not a completed import. The session stays interrupted so
        // Import again continues with the rows not yet saved.
        audit(
            pool,
            actor,
            scope.company_id,
            "import_interrupted",
            &format!(
                "import {session_id} {} stopped after {processed} of {total}",
                session.import_type
            ),
        )
        .await?;
        let mut body = session_body(pool, scope.company_id, session_id).await?;
        body["message"] = json!(format!(
            "The import was stopped after {processed} of {total} rows. {saved} saved, {failed} failed, {left_out} left out. Import again to continue. Rows already saved are not saved twice."
        ));
        return Ok(body);
    }
    if saved == 0 {
        mark_status(pool, scope.company_id, session_id, "validated").await?;
        let detail = sqlx::query_scalar::<_, String>(
            "SELECT message FROM import_issues
             WHERE company_id = $1 AND session_id = $2 AND severity = 'error'
             ORDER BY (code = 'save_failed') DESC, source_row NULLS LAST, message
             LIMIT 1",
        )
        .bind(scope.company_id)
        .bind(session_id)
        .fetch_optional(pool)
        .await
        .map_err(|_| unavailable())?;
        let message = match detail {
            Some(text) => format!("The file was not imported. Nothing was saved. {text}"),
            None => "The file was not imported. Nothing was saved.".to_owned(),
        };
        return Err(ImportError::new(422, "nothing_saved", message));
    }
    mark_status(pool, scope.company_id, session_id, "completed").await?;
    audit(
        pool,
        actor,
        scope.company_id,
        "import_completed",
        &format!("import {session_id} {}", session.import_type),
    )
    .await?;
    let mut body = session_body(pool, scope.company_id, session_id).await?;
    if failed > 0 || left_out > 0 {
        body["message"] = json!(format!(
            "{saved} saved. {failed} failed when saved and {left_out} were left out; each is listed with its reason. Nothing else was changed."
        ));
    }
    Ok(body)
}

pub async fn post_approved(
    pool: &PgPool,
    scope: &Scope,
    actor: &[u8],
    actor_id: Uuid,
    session_id: Uuid,
) -> Result<Value, ImportError> {
    let session = load_session(pool, scope.company_id, session_id).await?;
    let kind = import_type(&session.import_type).ok_or_else(|| {
        ImportError::new(422, "import_type", "That import type is not available.")
    })?;
    if !kind.posts_immediately {
        return Err(ImportError::new(
            422,
            "not_posted_here",
            "These records are saved as drafts. Post each one from its own screen.",
        ));
    }
    if session.status != "approved"
        && session.status != "interrupted"
        && session.status != "completed"
    {
        return Err(ImportError::new(
            422,
            "not_approved",
            "Validate and confirm the review before posting. Posting has not started.",
        ));
    }
    scope
        .require_writable(pool, session.vertical_id)
        .await
        .map_err(access_error)?;
    let documents = load_documents(pool, scope.company_id, session_id).await?;
    for document in documents {
        if document.status == "committed" || document.action == "skip" {
            continue;
        }
        if cancel_requested(pool, scope.company_id, session_id).await? {
            mark_status(pool, scope.company_id, session_id, "interrupted").await?;
            break;
        }
        let result = post_one(pool, scope, actor, &session, &document).await;
        if let Err(error) = result {
            record_issue(
                pool,
                scope.company_id,
                session_id,
                &document,
                &error.message,
            )
            .await?;
            mark_status(pool, scope.company_id, session_id, "interrupted").await?;
            return Err(error);
        }
    }
    mark_status(pool, scope.company_id, session_id, "completed").await?;
    audit(
        pool,
        actor_id,
        scope.company_id,
        "import_posted",
        &format!("posted import {session_id}"),
    )
    .await?;
    session_body(pool, scope.company_id, session_id).await
}

pub async fn request_cancel(
    pool: &PgPool,
    company_id: Uuid,
    session_id: Uuid,
) -> Result<Value, ImportError> {
    sqlx::query("UPDATE import_sessions SET cancel_requested = true, updated_at = now() WHERE company_id = $1 AND id = $2")
        .bind(company_id)
        .bind(session_id)
        .execute(pool)
        .await
        .map_err(|_| unavailable())?;
    session_body(pool, company_id, session_id).await
}

pub async fn reset_imported_invoices(
    pool: &PgPool,
    scope: &Scope,
    actor: Uuid,
) -> Result<Value, ImportError> {
    let rows = sqlx::query_as::<_, (Uuid, Uuid)>(
        "SELECT o.document_id, o.record_id
         FROM import_outcomes o
         JOIN import_sessions s ON s.id = o.session_id AND s.company_id = o.company_id
         WHERE o.company_id = $1
           AND s.import_type = 'customer_invoices'
           AND o.record_kind = 'sales_invoice'
           AND o.undone_at IS NULL
         ORDER BY o.created_at DESC",
    )
    .bind(scope.company_id)
    .fetch_all(pool)
    .await
    .map_err(|_| unavailable())?;
    if rows.is_empty() {
        return Err(ImportError::new(
            422,
            "nothing_to_reset",
            "There is no imported invoice to reset.",
        ));
    }
    let mut removed = 0i64;
    let mut notes = Vec::new();
    for (document_id, record_id) in rows {
        match remove_imported_invoice(pool, scope.company_id, record_id).await {
            Ok(()) => {
                sqlx::query(
                    "UPDATE import_outcomes SET undone_at = now() WHERE company_id = $1 AND document_id = $2",
                )
                .bind(scope.company_id)
                .bind(document_id)
                .execute(pool)
                .await
                .map_err(|_| unavailable())?;
                removed += 1;
            }
            Err(error) => notes.push(error.message),
        }
    }
    if removed == 0 {
        return Err(ImportError::new(
            422,
            "reset_failed",
            notes
                .first()
                .cloned()
                .unwrap_or_else(|| "The imported invoices were not removed.".to_owned()),
        ));
    }
    audit(
        pool,
        actor,
        scope.company_id,
        "import_undo",
        "reset imported invoices",
    )
    .await?;
    Ok(json!({ "removed": removed, "notes": notes }))
}

pub async fn undo_session(
    pool: &PgPool,
    scope: &Scope,
    actor: Uuid,
    session_id: Uuid,
) -> Result<Value, ImportError> {
    let rows = sqlx::query_as::<_, (Uuid, String, Uuid, Option<i64>, String)>(
        "SELECT document_id, record_kind, record_id, record_version, action
         FROM import_outcomes
         WHERE company_id = $1 AND session_id = $2 AND undone_at IS NULL
         ORDER BY created_at DESC",
    )
    .bind(scope.company_id)
    .bind(session_id)
    .fetch_all(pool)
    .await
    .map_err(|_| unavailable())?;
    let mut notes = Vec::new();
    for (document_id, kind, record_id, version, action) in rows {
        let undone = match (kind.as_str(), action.as_str()) {
            ("sales_invoice", _) => {
                remove_imported_invoice(pool, scope.company_id, record_id).await
            }
            ("supplier_bill", _) => {
                let version = version.unwrap_or(0);
                purchases::cancel_bill(pool, scope.company_id, actor, record_id, version)
                    .await
                    .map(|_| ())
                    .map_err(ledger_error)
            }
            ("direct_expense", _) => {
                cancel_expense_draft(
                    pool,
                    scope.company_id,
                    actor,
                    record_id,
                    version.unwrap_or(0),
                )
                .await
            }
            ("organization", "created") => {
                undo_party(pool, scope.company_id, actor, record_id).await
            }
            ("customer_receipt" | "supplier_payment" | "party_opening", _) => {
                Err(ImportError::new(
                    422,
                    "posted_record",
                    "A posted receipt, payment, or opening is not removed by import undo. Use the normal reversal.",
                ))
            }
            _ => Err(ImportError::new(
                422,
                "undo_unavailable",
                "This imported record cannot be undone from here.",
            )),
        };
        match undone {
            Ok(()) => {
                sqlx::query("UPDATE import_outcomes SET undone_at = now() WHERE company_id = $1 AND document_id = $2")
                    .bind(scope.company_id)
                    .bind(document_id)
                    .execute(pool)
                    .await
                    .map_err(|_| unavailable())?;
            }
            Err(error) => notes.push(error.message),
        }
    }
    audit(
        pool,
        actor,
        scope.company_id,
        "import_undo",
        &format!("undo import {session_id}"),
    )
    .await?;
    let mut body = session_body(pool, scope.company_id, session_id).await?;
    body["undo_notes"] = json!(notes);
    Ok(body)
}

pub async fn error_csv(
    pool: &PgPool,
    company_id: Uuid,
    session_id: Uuid,
) -> Result<String, ImportError> {
    let issues = load_issues(pool, company_id, session_id).await?;
    let mut csv = String::from("sheet,row,field,original,severity,problem,suggestion\n");
    for issue in issues {
        let row = [
            issue["sheet_name"].as_str().unwrap_or(""),
            &issue["source_row"].to_string(),
            issue["field"].as_str().unwrap_or(""),
            issue["original_value"].as_str().unwrap_or(""),
            issue["severity"].as_str().unwrap_or(""),
            issue["message"].as_str().unwrap_or(""),
            issue["suggestion"].as_str().unwrap_or(""),
        ];
        csv.push_str(&row.map(csv_cell).join(","));
        csv.push('\n');
    }
    Ok(csv)
}

pub async fn guard_mixed_original(
    pool: &PgPool,
    actor: Uuid,
    company_id: Uuid,
    session_id: Uuid,
) -> Result<(), ImportError> {
    let session_vertical = sqlx::query_scalar::<_, Option<Uuid>>(
        "SELECT vertical_id FROM import_sessions WHERE company_id = $1 AND id = $2",
    )
    .bind(company_id)
    .bind(session_id)
    .fetch_optional(pool)
    .await
    .map_err(|_| unavailable())?
    .ok_or_else(not_found)?;
    let payloads = sqlx::query_scalar::<_, String>(
        "SELECT payload::text FROM import_documents WHERE company_id = $1 AND session_id = $2",
    )
    .bind(company_id)
    .bind(session_id)
    .fetch_all(pool)
    .await
    .map_err(|_| unavailable())?;
    let home = crate::access::scope(pool, actor, company_id, "import_records")
        .await
        .map_err(access_error)?;
    for payload in payloads {
        let value = serde_json::from_str::<Value>(&payload).unwrap_or(json!({}));
        let destination = value
            .get("destination_company_id")
            .and_then(Value::as_str)
            .and_then(|text| Uuid::parse_str(text).ok())
            .unwrap_or(company_id);
        let vertical = value
            .get("filing_vertical")
            .and_then(Value::as_str)
            .and_then(|text| Uuid::parse_str(text).ok())
            .or(if destination == company_id {
                session_vertical
            } else {
                None
            });
        let allowed = if destination == company_id {
            home.require_visible(vertical).is_ok()
        } else {
            match crate::access::scope(pool, actor, destination, "import_records").await {
                Ok(scope) => scope.require_visible(vertical).is_ok(),
                Err(_) => false,
            }
        };
        if !allowed {
            return Err(ImportError::new(
                403,
                "mixed_file",
                "This file contains another company or vertical. Open the draft you are allowed to see. That copy does not include the other pages.",
            ));
        }
    }
    Ok(())
}

pub async fn original_file(
    pool: &PgPool,
    files: &dyn AttachmentStore,
    company_id: Uuid,
    session_id: Uuid,
) -> Result<(String, Vec<u8>), ImportError> {
    let row = sqlx::query_as::<_, (Uuid, String, String)>(
        "SELECT id, original_name, format FROM import_files WHERE company_id = $1 AND session_id = $2",
    )
    .bind(company_id)
    .bind(session_id)
    .fetch_optional(pool)
    .await
    .map_err(|_| unavailable())?
    .ok_or_else(not_found)?;
    let bytes = files.read_import(company_id, row.0).map_err(|_| {
        ImportError::new(
            404,
            "file_missing",
            "The original file is no longer stored.",
        )
    })?;
    Ok((row.1, bytes))
}

struct StoredDocument {
    id: Uuid,
    action: String,
    status: String,
    #[allow(dead_code)]
    source_key: String,
    target_id: Option<Uuid>,
    target_version: Option<i64>,
    idempotency_key: String,
    payload: Value,
}

async fn check_business(
    pool: &PgPool,
    scope: &Scope,
    actor: Uuid,
    session: &Session,
    document: &StoredDocument,
) -> Result<(Vec<(String, String, String, String, String, String)>, Value), ImportError> {
    let mut issues = Vec::new();
    let mut extras = Vec::new();
    let mut line_total = None;
    let fields = document.payload.get("fields").and_then(Value::as_object);
    let Some(fields) = fields else {
        issues.push(err_tuple(
            "error",
            "payload",
            "The staged record is empty.",
            "",
            "",
            "",
        ));
        return Ok((issues, json!({})));
    };
    let _party_name = text_field(fields, "party_name");
    let external = text_field(fields, "external_id");
    if !external.is_empty() && session.source_system.trim().is_empty() {
        issues.push(err_tuple(
            "error",
            "source_system",
            "Name the source system before an external ID is used.",
            "Enter the source on the import.",
            "external_id",
            &external,
        ));
    }
    if !external.is_empty() {
        if let Some(existing) = find_external(
            pool,
            scope.company_id,
            &session.source_system,
            &session.import_type,
            &external,
        )
        .await?
        {
            if existing.suppressed && !recover_removed(session) && document.action != "skip" {
                issues.push(err_tuple(
                    "error",
                    "import_recovery_required",
                    "This source ID was already imported and that draft was removed. Recover the import identity before importing it again.",
                    "Use Recover on the removed draft. An ordinary retry does not create it again.",
                    "external_id",
                    &external,
                ));
                // A suppressed identity is not a live record to update.
            } else if existing.suppressed && recover_removed(session) {
                // Explicit recovery may create a new draft. The old identity row is reused.
            } else {
                let existing = existing.id;
                let party_import =
                    matches!(session.import_type.as_str(), "customers" | "suppliers");
                let hidden = party_import
                    && !crate::contacts::client_is_visible(pool, scope, existing)
                        .await
                        .unwrap_or(false);
                if hidden && document.action != "skip" {
                    issues.push(err_tuple(
                    "error",
                    "owning_cr_conflict",
                    "This client already belongs to another Zoom CR. That record was not opened and a second client was not created.",
                    "Use the existing contact if you can open it.",
                    "external_id",
                    &external,
                ));
                } else if document.action == "update" && document.target_id == Some(existing) {
                    issues.push(err_tuple(
                    "review",
                    "external_id_update",
                    &format!("Source ID {external} is already linked to {existing}. Update changes a draft only. A posted document is not overwritten."),
                    "Skip the row if the linked record should stay as it is.",
                    "external_id",
                    &external,
                ));
                } else if document.action != "skip" {
                    issues.push(err_tuple(
                    "error",
                    "external_id",
                    &format!("External ID {external} already belongs to record {existing}. Choose Update for that record, or Skip. It was not overwritten."),
                    "Customer, date, and amount do not establish that this is the same document.",
                    "external_id",
                    &external,
                ));
                }
            }
        }
    }
    let mut filing_json = Value::Null;
    match session.import_type.as_str() {
        "customers" | "suppliers" => {
            check_party(
                pool,
                scope,
                &session.import_type,
                document,
                fields,
                &mut issues,
            )
            .await?
        }
        "customer_invoices" | "supplier_bills" | "expenses" | "detected_documents" => {
            if matches!(
                session.import_type.as_str(),
                "customer_invoices" | "supplier_bills"
            ) {
                let kind = text_field(fields, "document_kind");
                if let Some((message, suggestion)) =
                    import_parse::kind_issue(&session.import_type, &kind)
                {
                    issues.push(err_tuple(
                        "error",
                        "document_kind",
                        &message,
                        suggestion,
                        "document_kind",
                        &kind,
                    ));
                }
                if session.vertical_id.is_none() && !session.group_context {
                    // The same rule numbering applies when the draft is saved.
                    issues.push(err_tuple(
                        "error",
                        "numbering_context_required",
                        "Choose a company for this import. The document number comes from that company.",
                        "Start the import again with a company chosen.",
                        "vertical_id",
                        "",
                    ));
                }
            }
            let found = crate::import_filing::assess(
                pool,
                scope,
                actor,
                &session.import_type,
                session.vertical_id,
                &document.payload,
            )
            .await?;
            for item in &found.issues {
                issues.push(err_tuple(
                    item.severity,
                    item.code,
                    &item.message,
                    &item.suggestion,
                    item.field,
                    "",
                ));
            }
            if !found.blocked {
                let mut working = session.clone();
                if let Some(kind) = &found.kind {
                    if matches!(
                        kind.as_str(),
                        "customer_invoices" | "supplier_bills" | "expenses"
                    ) {
                        working.import_type = kind.clone();
                    }
                }
                let mut patched = fields.clone();
                if text_field(&patched, "party_name").is_empty() && !found.party.is_empty() {
                    patched.insert("party_name".to_owned(), Value::String(found.party.clone()));
                }
                if matches!(
                    working.import_type.as_str(),
                    "customer_invoices" | "supplier_bills" | "expenses"
                ) {
                    check_lines(
                        pool,
                        scope,
                        &working,
                        document,
                        &patched,
                        &mut issues,
                        &mut line_total,
                        &mut extras,
                    )
                    .await?;
                }
            }
            filing_json = crate::import_filing::calculated_from(&found);
        }
        "customer_receipts" | "supplier_payments" | "party_openings" => {
            check_posting(pool, scope, session, document, fields, &mut issues).await?;
        }
        "assets" => {
            let found = crate::assets::review_asset_import(
                pool,
                scope.company_id,
                fields,
                &document.action,
            )
            .await
            .map_err(|_| unavailable())?;
            for item in found {
                issues.push(err_tuple(
                    item.severity,
                    item.code,
                    &item.message,
                    item.suggestion,
                    item.field,
                    &item.value,
                ));
            }
        }
        "staff_records" => {
            for item in crate::operations::review_staff_import(fields).await {
                issues.push(err_tuple(
                    item["severity"].as_str().unwrap_or("error"),
                    item["code"].as_str().unwrap_or("staff"),
                    item["message"].as_str().unwrap_or(""),
                    item["suggestion"].as_str().unwrap_or(""),
                    item["field"].as_str().unwrap_or(""),
                    "",
                ));
            }
        }
        "company_documents" => {
            if text_field(fields, "name").is_empty() && text_field(fields, "reference").is_empty() {
                issues.push(err_tuple(
                    "review",
                    "document_identity",
                    "This file has no document reference. A row number is not the document.",
                    "Map a reference before saving. The upload does not confirm the document.",
                    "reference",
                    "",
                ));
            }
        }
        _ => issues.push(err_tuple(
            "error",
            "import_type",
            "That import type is not available.",
            "",
            "",
            "",
        )),
    }
    let mut category_json = Value::Null;
    if session.import_type == "expenses" {
        let lines = document
            .payload
            .get("lines")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default();
        let preview =
            crate::expense_import::preview_expense_category(pool, scope.company_id, fields, &lines)
                .await
                .map_err(|_| unavailable())?;
        if let Some(message) = &preview.message {
            issues.push(err_tuple(
                "review",
                "expense_category",
                message,
                "This expense is saved with no category. Choose one here if you want it filed, or leave the label blank.",
                "expense_category",
                &preview.excel,
            ));
        }
        category_json = preview.json();
    }
    let mut calculated = json!({ "issues": issues.len() });
    if let (Some(target), Some(source)) = (calculated.as_object_mut(), filing_json.as_object()) {
        for (key, value) in source {
            target.insert(key.clone(), value.clone());
        }
    }
    if let Some(total) = line_total {
        if let Some(object) = calculated.as_object_mut() {
            object.insert("total".to_owned(), Value::String(total));
        }
    }
    if let (Some(object), Some(extra)) = (calculated.as_object_mut(), category_json.as_object()) {
        for (key, value) in extra {
            object.insert(key.clone(), value.clone());
        }
    }
    if let Some(object) = calculated.as_object_mut() {
        object.insert("issue_extras".to_owned(), Value::Array(extras));
    }
    Ok((issues, calculated))
}

async fn check_party(
    pool: &PgPool,
    scope: &Scope,
    import_type_id: &str,
    document: &StoredDocument,
    fields: &Map<String, Value>,
    issues: &mut Vec<(String, String, String, String, String, String)>,
) -> Result<(), ImportError> {
    let name = text_field(fields, "party_name");
    if name.trim().is_empty() {
        issues.push(err_tuple(
            "error",
            "party_name",
            "Enter the party name.",
            "",
            "party_name",
            "",
        ));
    }
    if text_field(fields, "billing_address").trim().is_empty()
        && text_field(fields, "city").trim().is_empty()
        && text_field(fields, "street").trim().is_empty()
    {
        issues.push(err_tuple(
            "error",
            "billing_address",
            "Enter a billing address.",
            "A new party needs an address.",
            "billing_address",
            "",
        ));
    }
    let tax = text_field(fields, "tax_identifier");
    let phone = text_field(fields, "phone");
    let email = text_field(fields, "email");
    let matches = party_candidates(pool, scope.company_id, &name, &tax, &phone, &email).await?;
    for (id, matched_name, matched_tax, matched_phone) in matches {
        let visible = crate::contacts::client_is_visible(pool, scope, id)
            .await
            .unwrap_or(false);
        let exact = (!tax.is_empty() && matched_tax == tax)
            || (!phone.is_empty() && matched_phone == phone);
        if exact && document.action == "create" {
            if visible {
                let label = sqlx::query_scalar::<_, String>(
                    "SELECT registrations.legal_name || ' (' || registrations.cr_number || ')'
                     FROM organizations
                     JOIN company_registrations AS registrations
                       ON registrations.id = organizations.owning_registration_id
                      AND registrations.company_id = organizations.company_id
                     WHERE organizations.id = $1 AND organizations.company_id = $2",
                )
                .bind(id)
                .bind(scope.company_id)
                .fetch_optional(pool)
                .await
                .ok()
                .flatten();
                let message = match label {
                    Some(label) => format!(
                        "This client already belongs to {label}. Use that contact. A second client was not created and existing invoices were not changed."
                    ),
                    None => format!(
                        "{matched_name} already uses this phone, email, or tax identifier. A second client was not created."
                    ),
                };
                issues.push(err_tuple(
                    "error",
                    "owning_cr_conflict",
                    &message,
                    "Use that contact. A shared name is not a separate client.",
                    "party_name",
                    &name,
                ));
            } else {
                issues.push(err_tuple(
                    "error",
                    "owning_cr_conflict",
                    "This client already belongs to another Zoom CR. That record was not opened and a second client was not created.",
                    "Existing invoices were not changed.",
                    "party_name",
                    &name,
                ));
            }
        } else if !exact && visible && matched_name.eq_ignore_ascii_case(&name) {
            issues.push(err_tuple(
                "review",
                "party_name_suggestion",
                &format!("A party named {matched_name} already exists ({id}). The name alone does not merge them."),
                "Choose Update if it is the same party.",
                "party_name",
                &name,
            ));
        }
    }
    if document.action == "update" && document.target_id.is_none() {
        issues.push(err_tuple(
            "error",
            "update_target",
            "Choose the existing party to update.",
            "",
            "party_name",
            &name,
        ));
    }
    let _ = import_type_id;
    Ok(())
}

async fn check_lines(
    pool: &PgPool,
    scope: &Scope,
    session: &Session,
    document: &StoredDocument,
    fields: &Map<String, Value>,
    issues: &mut Vec<(String, String, String, String, String, String)>,
    line_total: &mut Option<String>,
    extras: &mut Vec<Value>,
) -> Result<(), ImportError> {
    party_link_issue(pool, scope, session, document, fields, &mut *issues, extras).await?;
    if session.import_type == "expenses" {
        match crate::import_analyze::expense_payee_rule(&text_field(fields, "settlement")) {
            "choose_settlement" => {
                issues.push(err_tuple(
                    "error",
                    "settlement",
                    "Choose paid or employee. An empty settlement is not treated as paid.",
                    "Map the settlement column or set it on the row.",
                    "settlement",
                    "",
                ));
            }
            "required"
                if text_field(fields, "party_name").is_empty()
                    && text_field(fields, "party_external_id").is_empty() =>
            {
                issues.push(err_tuple(
                    "error",
                    "party",
                    "Choose the payee. A similar name is not used automatically.",
                    "Map the payee column. An employee settlement needs the person who paid.",
                    "party_name",
                    "",
                ));
            }
            _ => {}
        }
        if text_field(fields, "settlement") == "paid"
            && text_field(fields, "cash_account").is_empty()
        {
            issues.push(err_tuple(
                "error",
                "cash_account",
                crate::import_analyze::choose_cash_account(),
                "Pick one of the cash or bank accounts already in this company.",
                "cash_account",
                "",
            ));
        }
    } else if text_field(fields, "party_name").is_empty()
        && text_field(fields, "party_external_id").is_empty()
    {
        let (message, suggestion) = match session.import_type.as_str() {
            "expenses" => (
                "Choose the payee. A similar name is not used automatically.",
                "Map the payee column. An employee settlement needs the person who paid.",
            ),
            "supplier_bills" => (
                "Choose the supplier. A similar name is not used automatically.",
                "Map the supplier column. Creating a supplier still needs that name and a billing address.",
            ),
            "customer_invoices" => (
                "Choose the customer. A similar name is not used automatically.",
                "Map the customer column. Creating a customer still needs that name and a billing address.",
            ),
            _ => (
                "Choose the customer or supplier. A similar name is not used automatically.",
                "Map the party column. Creating a party still needs that name and a billing address.",
            ),
        };
        issues.push(err_tuple(
            "error",
            "party",
            message,
            suggestion,
            "party_name",
            "",
        ));
    }
    if matches!(
        session.import_type.as_str(),
        "customer_invoices" | "supplier_bills"
    ) && text_field(fields, "due_date").is_empty()
        && text_field(fields, "document_date").is_empty()
    {
        issues.push(err_tuple(
            "error",
            "due_date",
            "The file has no due date. One was not invented.",
            "Map the due date column or enter it on the row.",
            "due_date",
            "",
        ));
    }
    let date = text_field(fields, "document_date");
    if date.is_empty() {
        issues.push(err_tuple(
            "error",
            "document_date",
            "Enter the document date.",
            "",
            "document_date",
            "",
        ));
    } else {
        period_issue(pool, scope.company_id, &date, false, issues).await?;
        historical_issue(pool, scope.company_id, session, fields, &date, issues).await?;
    }
    let lines = document
        .payload
        .get("lines")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    if lines.is_empty() {
        issues.push(err_tuple(
            "error",
            "lines",
            "The document has no lines.",
            "",
            "lines",
            "",
        ));
        return Ok(());
    }
    let mut amounts = Vec::new();
    for line in &lines {
        let Some(line) = line.as_object() else {
            continue;
        };
        let quantity_text = text_field(line, "quantity");
        if zero_quantity(&quantity_text) {
            continue;
        }
        let price_text = text_field(line, "unit_price");
        let quantity = sales_math::parse_quantity(&quantity_text);
        let round_off = session.import_type == "expenses"
            && round_off_line(&text_field(line, "line_description"));
        let price = read_amount(price_text.trim_start_matches('-').trim(), '.', ',');
        if !quantity_text.is_empty() && quantity.is_err() {
            issues.push(err_tuple(
                "error",
                "quantity",
                "The quantity could not be read. Check the decimal separator.",
                "Preview again after choosing the separators.",
                "quantity",
                &quantity_text,
            ));
        }
        if !price_text.is_empty() && price.is_err() && !round_off {
            issues.push(err_tuple(
                "error",
                "unit_price",
                "The line price could not be read as BHD.",
                "Correct the amount or the separators. Foreign currency is not converted.",
                "unit_price",
                &price_text,
            ));
        }
        let invoice_or_bill = matches!(
            session.import_type.as_str(),
            "customer_invoices" | "supplier_bills"
        );
        if invoice_or_bill && price_text.trim_start().starts_with('-') {
            // The draft would refuse it when saved. A negative line is a
            // credit, which this import does not create.
            issues.push(err_tuple(
                "error",
                "unit_price",
                "A negative price is not saved by this import. Enter a non-negative amount such as 100.000.",
                "A refund or credit is entered against the original document.",
                "unit_price",
                &price_text,
            ));
        }
        if session.import_type == "customer_invoices" {
            let unit = import_unit(&text_field(line, "unit"));
            if sales::clean_unit(&unit).is_err() {
                issues.push(err_tuple(
                    "error",
                    "unit",
                    &format!("The unit {unit} is not a unit Zoom keeps. The invoice would be refused when saved."),
                    "Use pcs, box, ltr, kg, g, m, sqm, cbm, hr, day, month, set, ctn, pack, roll, pair, trip, or ton, or leave the unit empty.",
                    "unit",
                    &unit,
                ));
            }
        }
        if line
            .get("rounding_difference")
            .and_then(Value::as_str)
            .is_some_and(|value| !value.is_empty() && !amount_difference_is_noise(value))
            && document.payload.get("rounding_acknowledged") != Some(&Value::Bool(true))
        {
            issues.push(err_tuple("error", "rounding", "A line amount has more than three decimal places. The extra fils were not dropped.", "Change the file, or confirm the half-fils rounding on this document.", "unit_price", &price_text));
        }
        let tax_code = text_field(line, "tax_code");
        let account = text_field(line, "account_code");
        if !line.contains_key("discount")
            && matches!(
                session.import_type.as_str(),
                "customer_invoices" | "supplier_bills"
            )
        {
            issues.push(err_tuple(
                "review",
                "discount_default",
                "No discount was in the file. The line will be saved with no discount.",
                "Map a discount column if there is one.",
                "discount",
                "",
            ));
        }
        if text_field(line, "classification").is_empty() && session.import_type == "supplier_bills"
        {
            issues.push(err_tuple(
                "review",
                "classification_default",
                "No classification was in the file. The line will be saved as a cost.",
                "Set inventory or asset when that is what was bought.",
                "classification",
                "",
            ));
        }
        if tax_code.is_empty() {
            issues.push(err_tuple(
                "error",
                "tax_code",
                "Choose a tax code. A missing code is not zero-rated.",
                "",
                "tax_code",
                "",
            ));
        } else if lookup_tax(pool, scope.company_id, &tax_code)
            .await?
            .is_none()
        {
            issues.push(err_tuple(
                "error",
                "tax_code",
                "That tax code is not an active code in this company.",
                "Map the spreadsheet value to a tax code.",
                "tax_code",
                &tax_code,
            ));
        }
        if account.is_empty() {
            let account_message = match session.import_type.as_str() {
                "customer_invoices" => "Choose the income account.",
                "expenses" => crate::import_analyze::choose_expense_account(),
                "supplier_bills" => "Choose the expense account.",
                _ => "Choose the income or expense account.",
            };
            issues.push(err_tuple(
                "error",
                "account_code",
                account_message,
                "",
                "account_code",
                "",
            ));
        }
        if let (Ok(quantity), Ok(price)) = (quantity, price) {
            let rate = lookup_tax(pool, scope.company_id, &tax_code)
                .await?
                .map(|(_, rate, _)| rate)
                .unwrap_or(Decimal::ZERO);
            // The same discount the draft will carry, so the preview total
            // is the total that is saved.
            let discount = Decimal::from_str_exact(text_field(line, "discount").trim())
                .unwrap_or(Decimal::ZERO);
            if let Ok(priced) = price_line(
                quantity,
                Decimal::from_str_exact(&price.canonical).unwrap_or(Decimal::ZERO),
                "amount",
                discount,
                rate,
            ) {
                amounts.push(priced);
            }
        }
    }
    let noun = match session.import_type.as_str() {
        "supplier_bills" => "bill",
        "expenses" => "expense",
        _ => "invoice",
    };
    if amounts.len() != lines.len() && amounts.is_empty() {
        issues.push(err_tuple("error", "lines", "None of the lines could be calculated.", &format!("Correct the quantity, price, and tax code. The {noun} was not split into separate documents."), "lines", ""));
    }
    let summed = if session.import_type == "expenses" {
        sales_math::sum_lines_allowing_zero(&amounts)
    } else {
        sum_lines(&amounts)
    };
    match summed {
        Err(reason) if !amounts.is_empty() => issues.push(err_tuple(
            "error",
            "lines",
            &match reason {
                "too_many_lines" => {
                    format!("A document can have at most 40 lines. Split the {noun} in the file.")
                }
                "invoice_total" => "The calculated total is not a positive BHD amount.".to_owned(),
                "document_total_limit" => {
                    "The calculated total is larger than the books allow.".to_owned()
                }
                _ => "The lines could not be totalled.".to_owned(),
            },
            "Correct the lines before this document is saved.",
            "lines",
            "",
        )),
        Ok(totals) => {
            let calculated = format_money(totals.total);
            *line_total = Some(calculated.clone());
            let file_total = text_field(fields, "file_total");
            let differs = match (
                Decimal::from_str_exact(file_total.trim()),
                Decimal::from_str_exact(&calculated),
            ) {
                (Ok(stated), Ok(worked)) => stated != worked,
                _ => file_total != calculated,
            };
            if session.import_type != "expenses" && !file_total.is_empty() && differs {
                // Zoom prices each line to the fils and has no document
                // round-off, so any difference is a real one. It blocks the
                // document instead of riding on a bulk review acceptance.
                issues.push(err_tuple(
                    "error",
                    "total_difference",
                    &format!(
                        "The file total is {file_total} and Zoom calculates {calculated} from the lines. The {noun} was not saved with a different amount."
                    ),
                    "Correct the lines (price, quantity, discount, or tax code), or correct the file total on this document if the calculated amount is right.",
                    "file_total",
                    &file_total,
                ));
            }
        }
        Err(_) => {}
    }
    if session.import_type == "expenses" {
        note_expense_total(
            pool,
            scope.company_id,
            fields,
            &lines,
            issues,
            line_total,
            extras,
        )
        .await?;
    }
    if session.import_type == "expenses" {
        // The import identity is checked whatever the row's flags or edits:
        // "Different expense, import" answers only the approximate check below.
        let mut conn = pool.acquire().await.map_err(|_| unavailable())?;
        let prior = prior_saved_expense(&mut conn, scope.company_id, session.id, document).await?;
        drop(conn);
        if let Some((kind, id)) = prior {
            issues.push(err_tuple(
                "review",
                "duplicate_expense",
                &format!(
                    "This source row was already imported as {kind} {id}. It is not imported again, even if it is edited. The other expenses can still be saved."
                ),
                "Open the existing expense to correct it. A separate expense that is not in this file is entered on the Expenses screen.",
                "file",
                "",
            ));
        } else if !repeat_allowed(document) {
            possible_duplicate_issue(
                pool,
                scope.company_id,
                session.id,
                fields,
                line_total.as_deref(),
                issues,
                extras,
            )
            .await?;
        }
    } else if !repeat_allowed(document)
        && let Some((kind, id)) = prior_committed_file(pool, scope.company_id, session.id).await?
    {
        issues.push(err_tuple(
            "error",
            "duplicate_file",
            &format!(
                "This file was already imported as {kind} {id}. A different file name does not create another record."
            ),
            "Skip it, or open the existing record. Nothing new was saved.",
            "file",
            "",
        ));
    }
    if session.import_type == "supplier_bills" || session.import_type == "customer_invoices" {
        let number = text_field(fields, "document_key");
        let party = text_field(fields, "party_name");
        // The saved reference is the original number; it is compared as
        // written, so leading zeros and letters are kept.
        let mut numbers = vec![number.clone()];
        let saved_number = original_number(fields);
        if !saved_number.is_empty() && saved_number != number {
            numbers.push(saved_number);
        }
        // The party this row will be saved against, by the same rules the
        // save uses (remembered link, then exact name or alias). The text in
        // the file is not the identity.
        let resolved = resolved_party_id(pool, scope.company_id, session, document, fields).await?;
        if !number.is_empty() {
            let matches = if session.import_type == "supplier_bills" {
                sqlx::query_as::<_, (Uuid, Uuid, String)>(
                    "SELECT b.id, b.organization_id, o.name
                     FROM supplier_bills b
                     JOIN organizations o ON o.id = b.organization_id
                     WHERE b.company_id = $1 AND b.state <> 'cancelled'
                       AND b.supplier_document_number = ANY($2::text[])",
                )
                .bind(scope.company_id)
                .bind(&numbers)
                .fetch_all(pool)
                .await
                .map_err(|_| unavailable())?
            } else {
                sqlx::query_as::<_, (Uuid, Uuid, String)>(
                    "SELECT i.id, i.organization_id, o.name
                     FROM sales_invoices i
                     JOIN organizations o ON o.id = i.organization_id
                     WHERE i.company_id = $1 AND i.state <> 'cancelled'
                       AND i.reference = ANY($2::text[])",
                )
                .bind(scope.company_id)
                .bind(&numbers)
                .fetch_all(pool)
                .await
                .map_err(|_| unavailable())?
            };
            let same_code = if session.import_type == "supplier_bills" {
                "duplicate_bill"
            } else {
                "duplicate_invoice"
            };
            let shared_code = if session.import_type == "supplier_bills" {
                "shared_bill_number"
            } else {
                "shared_invoice_number"
            };
            let noun = if session.import_type == "supplier_bills" {
                "bill"
            } else {
                "invoice"
            };
            for (id, organization_id, name) in matches {
                let same_party = match resolved {
                    Some(resolved) => resolved == organization_id,
                    None => !party.is_empty() && name.eq_ignore_ascii_case(&party),
                };
                if same_party {
                    let severity = if repeat_allowed(document) {
                        "review"
                    } else {
                        "error"
                    };
                    issues.push(err_tuple(
                        severity,
                        same_code,
                        &format!("Party {name} already has original {noun} {number} ({id}). A different file name or a scan of the same document does not make it new."),
                        "Choose Update or Skip. It was not saved again.",
                        "document_key",
                        &number,
                    ));
                } else {
                    issues.push(err_tuple(
                        "review",
                        shared_code,
                        &format!("Original number {number} already exists for {name}. It was not treated as this party's {noun}."),
                        "Keep the parties separate. The number alone is not the identity.",
                        "document_key",
                        &number,
                    ));
                }
            }
        }
    }
    if session.import_type == "customer_invoices"
        && let Some(payment) = file_payment(fields)
    {
        issues.push(err_tuple(
            "review",
            "payment_not_recorded",
            &format!(
                "The file shows {payment}. This import saves the invoice only, so the invoice stays unpaid in Zoom until the receipt is recorded."
            ),
            "Record the receipt from the customer's payment records with its real date and bank or cash account. The file has no payment date, so none was assumed.",
            "amount_received",
            &text_field(fields, "amount_received"),
        ));
    }
    let raw_currency = text_field(fields, "currency");
    if !raw_currency.is_empty()
        && raw_currency
            .chars()
            .any(|character| !character.is_ascii_alphabetic())
    {
        issues.push(err_tuple(
            "error",
            "currency_ambiguous",
            &format!("{raw_currency} is not a currency code. It was not assumed to be BHD."),
            "Use the three-letter code, such as BHD.",
            "currency",
            &raw_currency,
        ));
    }
    let named_currency = document_currency(fields);
    if matches!(
        session.import_type.as_str(),
        "customer_invoices" | "supplier_bills" | "expenses"
    ) && !named_currency.is_empty()
        && !named_currency.eq_ignore_ascii_case("BHD")
        && text_field(fields, "accounting_rate").is_empty()
    {
        issues.push(err_tuple(
            "error",
            "exchange_rate_required",
            &format!("{named_currency} needs a documented exchange rate before this document can be saved. It was not converted at 1 and it was not saved as BHD."),
            "Enter the rate, its date, the source, and a short note.",
            "currency",
            &named_currency,
        ));
    }
    if document.action == "update" {
        if session.import_type == "expenses" {
            issues.push(err_tuple(
                "error",
                "update",
                "A draft expense is not updated by import. Skip it or cancel the draft first.",
                "",
                "action",
                "update",
            ));
        }
        if let Some(target) = document.target_id {
            let posted =
                document_is_posted(pool, scope.company_id, &session.import_type, target).await?;
            if posted {
                issues.push(err_tuple("error", "posted_document", "A posted document is not changed by import. Use a credit note or supplier credit.", "", "action", "update"));
            }
        }
    }
    if matches!(
        session.import_type.as_str(),
        "customer_invoices" | "supplier_bills" | "expenses"
    ) {
        let lines = document
            .payload
            .get("lines")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default();
        let notes = crate::business_results::review_import(
            pool,
            scope.company_id,
            &session.import_type,
            &text_field(fields, "party_name"),
            fields,
            &lines,
        )
        .await
        .map_err(|_| unavailable())?;
        for note in notes {
            issues.push(err_tuple(
                note.severity,
                note.code,
                &note.message,
                &note.remedy,
                note.field,
                "",
            ));
        }
    }
    Ok(())
}

async fn check_posting(
    pool: &PgPool,
    scope: &Scope,
    session: &Session,
    document: &StoredDocument,
    fields: &Map<String, Value>,
    issues: &mut Vec<(String, String, String, String, String, String)>,
) -> Result<(), ImportError> {
    let date = text_field(fields, "document_date");
    if date.is_empty() {
        issues.push(err_tuple(
            "error",
            "document_date",
            "Enter the date.",
            "",
            "document_date",
            "",
        ));
    } else {
        period_issue(pool, scope.company_id, &date, true, issues).await?;
    }
    if text_field(fields, "amount").is_empty() {
        issues.push(err_tuple(
            "error",
            "amount",
            "Enter the amount in BHD.",
            "",
            "amount",
            "",
        ));
    }
    if session.import_type == "party_openings" && session.cutoff_date.is_none() {
        issues.push(err_tuple(
            "error",
            "cutoff_required",
            "Enter the cutoff date for opening balances.",
            "",
            "cutoff_date",
            "",
        ));
    }
    if session.import_type == "party_openings" {
        let kind = text_field(fields, "opening_kind").to_ascii_lowercase();
        if !kind.contains("receiv") && !kind.contains("payab") {
            issues.push(err_tuple(
                "error",
                "opening_kind",
                "Choose receivable or payable. An empty kind is not treated as a supplier opening.",
                "Map the opening type column.",
                "opening_kind",
                &text_field(fields, "opening_kind"),
            ));
        }
    }
    if matches!(
        session.import_type.as_str(),
        "customer_receipts" | "supplier_payments"
    ) && text_field(fields, "cash_account").is_empty()
    {
        issues.push(err_tuple(
            "error",
            "cash_account",
            "Choose the cash or bank account. The payment was not posted.",
            "Map the account column to an account code.",
            "cash_account",
            "",
        ));
    }
    let mut ignored = Vec::new();
    party_link_issue(pool, scope, session, document, fields, issues, &mut ignored).await?;
    if session.import_type == "party_openings" {
        if let Some(cutoff) = session.cutoff_date.as_deref() {
            let name = text_field(fields, "party_name");
            let detailed = sqlx::query_scalar::<_, bool>(
                "SELECT EXISTS (
                    SELECT 1 FROM sales_invoices invoice
                    JOIN organizations party ON party.id = invoice.organization_id
                    WHERE invoice.company_id = $1 AND invoice.state = 'issued'
                      AND lower(party.name) = lower($2) AND invoice.invoice_date <= $3::date
                 ) OR EXISTS (
                    SELECT 1 FROM supplier_bills bill
                    JOIN organizations party ON party.id = bill.organization_id
                    WHERE bill.company_id = $1 AND bill.state = 'posted'
                      AND lower(party.name) = lower($2) AND bill.bill_date <= $3::date
                 )",
            )
            .bind(scope.company_id)
            .bind(&name)
            .bind(cutoff)
            .fetch_one(pool)
            .await
            .map_err(|_| unavailable())?;
            if detailed {
                issues.push(err_tuple(
                    "error",
                    "opening_double_count",
                    "This party already has an issued invoice or posted bill on or before the cutoff. An opening would count that debt again.",
                    "Keep the documents or the opening, not both.",
                    "document_date",
                    &text_field(fields, "document_date"),
                ));
            }
        }
    }
    let on_account = document.payload.get("on_account") == Some(&Value::Bool(true));
    if session.import_type != "party_openings"
        && text_field(fields, "allocate_to").is_empty()
        && !on_account
    {
        issues.push(err_tuple(
            "error",
            "allocation",
            "A Paid label in the file is not a receipt or a settlement. Allocate to an existing invoice or bill, or mark the amount as on account.",
            "Set on account only when the money should stay unallocated.",
            "allocate_to",
            "",
        ));
    }
    Ok(())
}

fn round_off_line(description: &str) -> bool {
    let key = description.trim().to_ascii_lowercase().replace('-', " ");
    let key = key.split_whitespace().collect::<Vec<_>>().join(" ");
    matches!(key.as_str(), "round off" | "rounding" | "roundoff")
}

fn party_fragment_name(name: &str) -> bool {
    let trimmed = name.trim();
    let lower = trimmed.to_ascii_lowercase();
    if lower == "and marketing" || lower == "& grills" || trimmed.starts_with('&') {
        return true;
    }
    let words: Vec<&str> = lower.split_whitespace().collect();
    words.len() <= 3 && words.first() == Some(&"and")
}

fn signed_money(value: &str) -> Option<Decimal> {
    let trimmed = value.trim();
    if trimmed.is_empty() {
        return None;
    }
    let negative = trimmed.starts_with('-');
    let body = trimmed.trim_start_matches('-').trim();
    let read = read_amount(body, '.', ',').ok()?;
    let amount = Decimal::from_str_exact(&read.canonical).ok()?;
    Some(if negative { -amount } else { amount })
}

async fn note_expense_total(
    pool: &PgPool,
    company_id: Uuid,
    fields: &Map<String, Value>,
    lines: &[Value],
    issues: &mut Vec<(String, String, String, String, String, String)>,
    line_total: &mut Option<String>,
    extras: &mut Vec<Value>,
) -> Result<(), ImportError> {
    let file_total = text_field(fields, "file_total");
    let Some(header) = signed_money(&file_total) else {
        return Ok(());
    };
    let mut sourced = Vec::new();
    // What the draft will actually hold for each line, from the line's
    // quantity, price, discount and tax code, next to what the file printed.
    let mut saved_total = Some(Decimal::ZERO);
    let mut changed_lines = Vec::new();
    for line in lines {
        let Some(line) = line.as_object() else {
            continue;
        };
        if zero_quantity(&text_field(line, "quantity")) {
            continue;
        }
        let description = text_field(line, "line_description");
        let label = if description.trim().is_empty() {
            "Expense".to_owned()
        } else {
            description.clone()
        };
        if round_off_line(&description) {
            let Some(amount) = signed_money(&text_field(line, "line_amount"))
                .or_else(|| signed_money(&text_field(line, "unit_price")))
            else {
                return Ok(());
            };
            sourced.push((label, amount));
            saved_total = saved_total.map(|sum| sum + amount);
            continue;
        }
        let quantity_text = text_field(line, "quantity");
        let quantity = if quantity_text.is_empty() {
            Decimal::ONE
        } else {
            match sales_math::parse_quantity(&quantity_text) {
                Ok(quantity) => quantity,
                Err(_) => {
                    let Some(printed) = signed_money(&text_field(line, "line_amount")) else {
                        return Ok(());
                    };
                    sourced.push((label, printed));
                    saved_total = None;
                    continue;
                }
            }
        };
        let price = signed_money(&text_field(line, "unit_price"));
        let discount = signed_money(&text_field(line, "discount")).unwrap_or(Decimal::ZERO);
        let rate = lookup_tax(pool, company_id, &text_field(line, "tax_code"))
            .await?
            .map(|(_, rate, _)| rate)
            .unwrap_or(Decimal::ZERO);
        let saved = price.and_then(|price| {
            price_line(quantity, price, "amount", discount, rate)
                .ok()
                .map(|priced| priced.total)
        });
        saved_total = match (saved_total, saved) {
            (Some(sum), Some(amount)) => Some(sum + amount),
            _ => None,
        };
        let printed = if let Some(printed) = signed_money(&text_field(line, "line_amount")) {
            printed
        } else if let (Some(price), Some(tax)) =
            (price, signed_money(&text_field(line, "tax_amount")))
        {
            quantity * price - discount + tax
        } else if let Some(amount) = saved {
            amount
        } else {
            return Ok(());
        };
        // Only a line whose file states its own tax is held: then the file
        // fixes the amount, and a different saved amount is an error, not a
        // tax code chosen for the import.
        let states_tax = !text_field(line, "tax_amount").is_empty()
            || !text_field(line, "tax_percent").is_empty();
        if let (true, Some(amount)) = (states_tax, saved)
            && saved_line_differs(printed, amount, quantity, rate)
        {
            changed_lines.push(format!(
                "{label}: the file shows {} and the draft would hold {}",
                format_money(printed),
                format_money(amount)
            ));
        }
        sourced.push((label, printed));
    }
    if sourced.is_empty() {
        return Ok(());
    }
    if !changed_lines.is_empty() {
        let listed = changed_lines.join("; ");
        issues.push(err_tuple(
            "review",
            "line_price_difference",
            &format!(
                "A line's quantity, price, and tax do not give the amount in the file. {listed}. The row was not saved."
            ),
            "Correct the quantity, unit price, or tax code on the line so it matches the source document.",
            "unit_price",
            &listed,
        ));
    }
    let total = sourced
        .iter()
        .fold(Decimal::ZERO, |sum, (_, amount)| sum + *amount);
    // The preview shows the total the draft will be saved with.
    let calculated = format_money(saved_total.unwrap_or(total));
    *line_total = Some(calculated.clone());
    if header == total {
        return Ok(());
    }
    let calculated = format_money(total);
    let source = format_money(header);
    let difference = format_money((header - total).abs());
    let names = sourced
        .iter()
        .map(|(name, _)| name.as_str())
        .collect::<Vec<_>>()
        .join(", ");
    issues.push(err_tuple(
        "review",
        "total_difference",
        &format!(
            "The file total is {source} and the calculated total is {calculated}. The difference is {difference}. Affected lines: {names}."
        ),
        "The line amounts are kept. The difference was not discarded.",
        "file_total",
        &file_total,
    ));
    extras.push(json!({
        "code": "total_difference",
        "field": "file_total",
        "original": file_total,
        "source_total": source,
        "calculated_total": calculated,
        "difference": difference,
        "affected_lines": sourced.iter().map(|(name, _)| name.clone()).collect::<Vec<_>>()
    }));
    Ok(())
}

/// A three-decimal unit price can be off by half a fil per unit from the
/// price the source used. More than that, plus one fil for the tax rounding,
/// is not rounding: the draft would not hold the source amount.
fn saved_line_differs(printed: Decimal, saved: Decimal, quantity: Decimal, rate: Decimal) -> bool {
    let half_fil = Decimal::new(5, 4);
    let allowed =
        half_fil * quantity.abs() * (Decimal::ONE + rate / Decimal::from(100)) + Decimal::new(1, 3);
    (printed - saved).abs() > allowed
}

struct NamedParty {
    id: Uuid,
    name: String,
    role: String,
    address: String,
    cr: String,
}

fn party_link_map(payload: &Value, field: &str) -> Option<Map<String, Value>> {
    payload
        .get("party_links")
        .and_then(Value::as_object)
        .and_then(|links| links.get(field))
        .and_then(Value::as_object)
        .cloned()
}

async fn named_parties(
    pool: &PgPool,
    company_id: Uuid,
    name: &str,
    role: &str,
) -> Result<Vec<NamedParty>, ImportError> {
    let choices = party_name_choices(name);
    if choices.is_empty() {
        return Ok(Vec::new());
    }
    let lowered: Vec<String> = choices.iter().map(|choice| choice.to_lowercase()).collect();
    let rows = sqlx::query_as::<_, (Uuid, String, bool, bool, String, String, String)>(
        "SELECT o.id, o.name, o.is_customer, o.is_supplier, o.billing_address,
                COALESCE(r.legal_name, ''), COALESCE(r.cr_number, '')
         FROM organizations o
         LEFT JOIN company_registrations r
           ON r.id = o.owning_registration_id AND r.company_id = o.company_id
         WHERE o.company_id = $1 AND o.active AND lower(btrim(o.name)) = ANY($2::text[])
           AND (($3 = 'supplier' AND o.is_supplier) OR ($3 = 'customer' AND o.is_customer))",
    )
    .bind(company_id)
    .bind(&lowered)
    .bind(role)
    .fetch_all(pool)
    .await
    .map_err(|_| unavailable())?;
    let mut parties = Vec::new();
    for (id, matched, is_customer, is_supplier, address, legal, number) in rows {
        if !parties.iter().any(|party: &NamedParty| party.id == id) {
            let cr = if !legal.is_empty() && !number.is_empty() {
                format!("{legal} ({number})")
            } else if !number.is_empty() {
                number
            } else {
                legal
            };
            let shown_role = if role == "customer" && is_customer {
                "customer"
            } else if role == "supplier" && is_supplier {
                "supplier"
            } else if is_customer && is_supplier {
                "supplier and customer"
            } else if is_customer {
                "customer"
            } else {
                "supplier"
            };
            parties.push(NamedParty {
                id,
                name: matched,
                role: shown_role.to_owned(),
                address,
                cr,
            });
        }
    }
    Ok(parties)
}

/// An existing customer can be the payee once it also has the supplier role.
/// The Contacts rules need the client's owning Zoom CR for any change to a
/// customer, so a customer without one cannot gain the role here.
async fn supplier_role_blocked(
    pool: &PgPool,
    company_id: Uuid,
    organization_id: Uuid,
) -> Result<bool, ImportError> {
    let row = sqlx::query_as::<_, (bool, bool, bool, bool)>(
        "SELECT o.is_customer, o.is_supplier, o.owning_registration_id IS NULL,
                EXISTS (SELECT 1 FROM company_registrations r WHERE r.company_id = o.company_id)
         FROM organizations o
         WHERE o.company_id = $1 AND o.id = $2",
    )
    .bind(company_id)
    .bind(organization_id)
    .fetch_optional(pool)
    .await
    .map_err(|_| unavailable())?;
    Ok(
        row.is_some_and(|(customer, supplier, no_owner, registrations)| {
            customer && !supplier && no_owner && registrations
        }),
    )
}

fn owning_cr_issue(
    field: &str,
    name: &str,
    party: &str,
    issues: &mut Vec<(String, String, String, String, String, String)>,
    extras: &mut Vec<Value>,
) {
    issues.push(err_tuple(
        "review",
        "owning_cr_required",
        &format!(
            "{party} is an existing customer with no owning Zoom CR, so the supplier role cannot be added to it. This row was not saved and a second party was not created."
        ),
        "Set the owning Zoom CR on this client in Contacts, then preview again.",
        field,
        name,
    ));
    push_party_extra(
        extras,
        "owning_cr_required",
        field,
        name,
        json!([]),
        false,
        json!({ "name": party }),
    );
}

/// Adds the supplier role to an existing party through the same function as
/// the Contacts screen, with the party's own owning CR. The customer role,
/// addresses, credit limit and every other detail stay as they are. It runs in
/// the expense's transaction: if the expense is not saved, neither is the role.
async fn ensure_supplier_role(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    pool: &PgPool,
    scope: &Scope,
    actor: Uuid,
    organization_id: Uuid,
) -> Result<(), ImportError> {
    // Locked until the expense commits or rolls back.
    let row = sqlx::query_as::<_, (bool, Option<Uuid>)>(
        "SELECT is_supplier, owning_registration_id FROM organizations
         WHERE company_id = $1 AND id = $2
         FOR UPDATE",
    )
    .bind(scope.company_id)
    .bind(organization_id)
    .fetch_optional(&mut **tx)
    .await
    .map_err(|_| unavailable())?;
    let Some((is_supplier, owning)) = row else {
        return Err(not_found());
    };
    if is_supplier {
        return Ok(());
    }
    if crate::access::scope(pool, actor, scope.company_id, "manage_accounting")
        .await
        .is_err()
    {
        return Err(ImportError::new(
            403,
            "supplier_role",
            "This payee is a customer. Adding the supplier role needs permission to manage contacts. The row was not saved.",
        ));
    }
    let current = company_setup::organization(pool, scope.company_id, organization_id)
        .await
        .map_err(ledger_error)?;
    let located = [
        &current.billing.building,
        &current.billing.street,
        &current.billing.block,
        &current.billing.city,
    ]
    .iter()
    .any(|part| !part.trim().is_empty());
    let billing = located.then(|| AddressDraft {
        building: current.billing.building.clone(),
        street: current.billing.street.clone(),
        block: current.billing.block.clone(),
        city: current.billing.city.clone(),
        country: current.billing.country.clone(),
        postal_code: current.billing.postal_code.clone(),
    });
    let input = OrganizationInput {
        name: &current.name,
        is_customer: current.is_customer,
        is_supplier: true,
        billing_address: &current.billing_address,
        billing,
        shipping_same_as_billing: None,
        shipping: None,
        tax_identifier: &current.tax_identifier,
        phone: &current.phone,
        email: &current.email,
        website: &current.website,
        social_media: &current.social_media,
        credit_limit: None,
        vertical_id: None,
        group_context: true,
        vertical_code: None,
        idempotency_key: None,
        duplicate_confirmed: true,
        owning_registration_id: owning,
        source_system: "",
        external_id: "",
    };
    match company_setup::update_organization_in(
        tx,
        scope.company_id,
        scope,
        actor,
        organization_id,
        input,
        current.active,
    )
    .await
    {
        Ok(_) => Ok(()),
        Err(company_setup::PartyWriteError::Ledger(error)) => Err(ledger_error(error)),
        Err(company_setup::PartyWriteError::Blocked(blocked)) => Err(blocked_import(blocked)),
    }
}

/// The role a candidate is chosen in. A customer-only match is offered as the
/// supplier, with its current role kept alongside.
fn supplier_candidate(party: &NamedParty, adds_supplier_role: bool) -> Value {
    let mut candidate = candidate_json(party);
    if adds_supplier_role && let Some(object) = candidate.as_object_mut() {
        object.insert("current_role".to_owned(), json!(party.role));
        object.insert("role".to_owned(), json!("supplier"));
        object.insert("adds_role".to_owned(), json!("supplier"));
    }
    candidate
}

fn candidate_json(party: &NamedParty) -> Value {
    json!({
        "id": party.id,
        "name": party.name,
        "role": party.role,
        "cr": party.cr,
        "address": party.address,
        "inaccessible": false
    })
}

fn push_party_extra(
    extras: &mut Vec<Value>,
    code: &str,
    field: &str,
    original: &str,
    candidates: Value,
    fragment: bool,
    detail: Value,
) {
    extras.push(json!({
        "code": code,
        "field": field,
        "original": original,
        "candidates": candidates,
        "fragment": fragment,
        "detail": detail
    }));
}

fn expense_row_description(fields: &Map<String, Value>, payload: &Value) -> String {
    let header = text_field(fields, "description");
    if !header.trim().is_empty() {
        return header;
    }
    payload
        .get("lines")
        .and_then(Value::as_array)
        .and_then(|lines| lines.first())
        .and_then(Value::as_object)
        .map(|line| text_field(line, "line_description"))
        .filter(|value| !value.trim().is_empty() && value.trim() != "Expense")
        .unwrap_or_default()
}

fn expense_evidence(fields: &Map<String, Value>, payload: &Value) -> String {
    crate::import_analyze::expense_source_line(
        &text_field(fields, "document_date"),
        &text_field(fields, "document_key"),
        &expense_row_description(fields, payload),
        &text_field(fields, "file_total"),
        &text_field(fields, "settlement"),
    )
}

async fn review_expense_field(
    pool: &PgPool,
    scope: &Scope,
    session: &Session,
    document: &StoredDocument,
    fields: &Map<String, Value>,
    field: &str,
    role: &str,
    issues: &mut Vec<(String, String, String, String, String, String)>,
    extras: &mut Vec<Value>,
) -> Result<(), ImportError> {
    let name = text_field(fields, field);
    let party_decision = party_link_map(&document.payload, field).and_then(|link| {
        link.get("decision")
            .and_then(Value::as_str)
            .map(str::to_owned)
    });
    if name.trim().is_empty() {
        if role != "customer"
            && crate::import_analyze::blank_payee_review_open(
                &text_field(fields, "settlement"),
                &name,
                &text_field(fields, "document_key"),
                &expense_row_description(fields, &document.payload),
                &text_field(fields, "file_total"),
                party_decision.as_deref(),
            )
        {
            let source = expense_evidence(fields, &document.payload);
            issues.push(err_tuple(
                "review",
                "payee_missing",
                &format!("This paid expense has no supplier. {source} It was not saved."),
                "Confirm that no supplier applies, or enter the supplier. The row stays here until you do.",
                field,
                &source,
            ));
            extras.push(json!({
                "code": "payee_missing",
                "field": field,
                "original": source,
                "source_line": source,
            }));
        }
        return Ok(());
    }
    let wrap_note = text_field(fields, "party_wrap_note");
    let wrap_open = role != "customer"
        && crate::import_analyze::wrapped_party_needs_decision(
            &wrap_note,
            party_decision.as_deref(),
        );
    if wrap_open {
        let source = expense_evidence(fields, &document.payload);
        issues.push(err_tuple(
            "review",
            "wrapped_party",
            &format!("{wrap_note} This row is not saved until you confirm the supplier."),
            "Confirm this supplier for every matching row, or correct the name. The file does not need to be uploaded again.",
            field,
            &name,
        ));
        extras.push(json!({
            "code": "wrapped_party",
            "field": field,
            "original": name,
            "wrap_note": wrap_note,
            "source_line": source,
        }));
    }
    let noun = if role == "customer" {
        "project customer"
    } else {
        "payee"
    };
    if let Some(link) = party_link_map(&document.payload, field) {
        let decision = link.get("decision").and_then(Value::as_str).unwrap_or("");
        if decision == "use" {
            if let Some(id) = link
                .get("id")
                .and_then(Value::as_str)
                .and_then(|value| Uuid::parse_str(value).ok())
            {
                let visible = crate::contacts::client_is_visible(pool, scope, id)
                    .await
                    .unwrap_or(false);
                if visible {
                    if role != "customer"
                        && supplier_role_blocked(pool, scope.company_id, id).await?
                    {
                        owning_cr_issue(field, &name, &name, issues, extras);
                        return Ok(());
                    }
                    let source = link
                        .get("source_name")
                        .and_then(Value::as_str)
                        .filter(|value| !value.trim().is_empty())
                        .unwrap_or(name.as_str());
                    bind_external(
                        pool,
                        scope.company_id,
                        session,
                        if role == "customer" {
                            "customer_attribution"
                        } else {
                            "party_name"
                        },
                        "organization",
                        &source.to_lowercase(),
                        id,
                    )
                    .await?;
                    return Ok(());
                }
                issues.push(err_tuple(
                    "review",
                    "owning_cr_conflict",
                    "A party with this name is not available to you. It was not opened and a second party was not created.",
                    "It was not opened and a second party was not created.",
                    field,
                    &name,
                ));
                push_party_extra(
                    extras,
                    "owning_cr_conflict",
                    field,
                    &name,
                    json!([{"inaccessible": true}]),
                    false,
                    json!({}),
                );
                return Ok(());
            }
        }
    }
    if let Some(hit) = find_external(
        pool,
        scope.company_id,
        &session.source_system,
        if role == "customer" {
            "customer_attribution"
        } else {
            "party_name"
        },
        &name.to_lowercase(),
    )
    .await?
    {
        if !hit.suppressed {
            let visible = crate::contacts::client_is_visible(pool, scope, hit.id)
                .await
                .unwrap_or(false);
            if visible {
                if role != "customer"
                    && supplier_role_blocked(pool, scope.company_id, hit.id).await?
                {
                    owning_cr_issue(field, &name, &name, issues, extras);
                    return Ok(());
                }
                if wrap_open {
                    if let Some(object) = extras.last_mut().and_then(Value::as_object_mut) {
                        if object.get("code").and_then(Value::as_str) == Some("wrapped_party") {
                            object.insert(
                                "candidates".to_owned(),
                                json!([{
                                    "id": hit.id,
                                    "name": name,
                                    "role": role
                                }]),
                            );
                        }
                    }
                }
                return Ok(());
            }
            issues.push(err_tuple(
                "review",
                "owning_cr_conflict",
                "A party with this name is not available to you. It was not opened and a second party was not created.",
                "It was not opened and a second party was not created.",
                field,
                &name,
            ));
            push_party_extra(
                extras,
                "owning_cr_conflict",
                field,
                &name,
                json!([{"inaccessible": true}]),
                false,
                json!({}),
            );
            return Ok(());
        }
    }
    let mut found = named_parties(pool, scope.company_id, &name, role).await?;
    // A payee that is already in Contacts as a customer only is the same
    // party. It is offered as the supplier, keeping its customer role, and a
    // second party with the same name is not suggested.
    let mut adds_supplier_role = false;
    if role == "supplier" && found.is_empty() {
        found = named_parties(pool, scope.company_id, &name, "customer").await?;
        adds_supplier_role = !found.is_empty();
    }
    let mut visible = Vec::new();
    let mut hidden = false;
    for party in found {
        if crate::contacts::client_is_visible(pool, scope, party.id)
            .await
            .unwrap_or(false)
        {
            visible.push(party);
        } else {
            hidden = true;
        }
    }
    if visible.is_empty() && hidden {
        issues.push(err_tuple(
            "review",
            "owning_cr_conflict",
            "A party with this name is not available to you. It was not opened and a second party was not created.",
            "It was not opened and a second party was not created.",
            field,
            &name,
        ));
        push_party_extra(
            extras,
            "owning_cr_conflict",
            field,
            &name,
            json!([{"inaccessible": true}]),
            false,
            json!({}),
        );
        return Ok(());
    }
    if visible.is_empty() && party_fragment_name(&name) {
        issues.push(err_tuple(
            "review",
            "party_fragment",
            "This text is not a party name. A new party was not offered.",
            "This name stays in review. A new party is not offered.",
            field,
            &name,
        ));
        push_party_extra(
            extras,
            "party_fragment",
            field,
            &name,
            json!([]),
            true,
            json!({}),
        );
        return Ok(());
    }
    if visible.len() > 1 {
        let listed = visible
            .iter()
            .map(|party| format!("{}, address {}.", party.name, party.address))
            .collect::<Vec<_>>()
            .join(" ");
        issues.push(err_tuple(
            "review",
            "party_ambiguous",
            &format!("More than one {role} matches {name}. Choose one. {listed}"),
            "Choose one of these parties.",
            field,
            &name,
        ));
        push_party_extra(
            extras,
            "party_ambiguous",
            field,
            &name,
            Value::Array(
                visible
                    .iter()
                    .map(|party| supplier_candidate(party, adds_supplier_role))
                    .collect(),
            ),
            false,
            json!({}),
        );
        return Ok(());
    }
    if let Some(party) = visible.first() {
        if adds_supplier_role && supplier_role_blocked(pool, scope.company_id, party.id).await? {
            owning_cr_issue(field, &name, &party.name, issues, extras);
            return Ok(());
        }
        let cr = if party.cr.is_empty() {
            "not recorded".to_owned()
        } else {
            party.cr.clone()
        };
        let role_note = if adds_supplier_role {
            " Choosing it adds the supplier role and keeps its customer role."
        } else {
            ""
        };
        issues.push(err_tuple(
            "review",
            "party_link",
            &format!("This {noun} matches {}, role {}, owning CR {cr}, address {}. The name alone is not linked until you choose this party.{role_note}", party.name, party.role, party.address),
            "Choose this party for every matching row in this file, or skip the row.",
            field,
            &name,
        ));
        push_party_extra(
            extras,
            "party_link",
            field,
            &name,
            json!([supplier_candidate(party, adds_supplier_role)]),
            false,
            json!({}),
        );
        return Ok(());
    }
    let code = if role == "customer" {
        "customer_attribution"
    } else {
        "party"
    };
    let detail = json!({
        "name": name,
        "cr": text_field(fields, "owning_cr"),
        "address": text_field(fields, "billing_address")
    });
    issues.push(err_tuple(
        "review",
        code,
        &format!("No {role} named {name} is available. A party was not created."),
        "Confirm the name, role, owning CR, and address before a party is created.",
        field,
        &name,
    ));
    push_party_extra(extras, code, field, &name, json!([]), false, detail);
    Ok(())
}

async fn party_link_issue(
    pool: &PgPool,
    scope: &Scope,
    session: &Session,
    document: &StoredDocument,
    fields: &Map<String, Value>,
    issues: &mut Vec<(String, String, String, String, String, String)>,
    extras: &mut Vec<Value>,
) -> Result<(), ImportError> {
    if session.import_type == "expenses" {
        review_expense_field(
            pool,
            scope,
            session,
            document,
            fields,
            "party_name",
            "supplier",
            issues,
            extras,
        )
        .await?;
        review_expense_field(
            pool,
            scope,
            session,
            document,
            fields,
            "customer_attribution",
            "customer",
            issues,
            extras,
        )
        .await?;
        return Ok(());
    }
    let company_id = scope.company_id;
    let name = text_field(fields, "party_name");
    let external = text_field(fields, "party_external_id");
    if name.trim().is_empty() && external.trim().is_empty() {
        return Ok(());
    }
    if !external.is_empty() {
        if find_external(
            pool,
            company_id,
            &session.source_system,
            "customers",
            &external,
        )
        .await?
        .is_some_and(|hit| !hit.suppressed)
            || find_external(
                pool,
                company_id,
                &session.source_system,
                "suppliers",
                &external,
            )
            .await?
            .is_some_and(|hit| !hit.suppressed)
        {
            return Ok(());
        }
    }
    if !name.trim().is_empty()
        && find_external(
            pool,
            company_id,
            &session.source_system,
            "party_name",
            &name.to_lowercase(),
        )
        .await?
        .is_some_and(|hit| !hit.suppressed)
    {
        return Ok(());
    }
    if name.trim().is_empty() {
        issues.push(err_tuple(
            "error",
            "party",
            "That external ID is not linked to a party in this company.",
            "Import the customer or supplier first, or use the party name and approve creating it.",
            "party_external_id",
            &external,
        ));
        return Ok(());
    }
    match match_party(pool, company_id, &name).await? {
        PartyMatch::One { id, name: matched } => issues.push(err_tuple(
            "review",
            "party_link",
            &format!("This row will use the existing party {matched} ({id}). The name alone is not applied until you accept the review."),
            "Accept the review if it is the same party. Otherwise skip the row.",
            "party_name",
            &name,
        )),
        PartyMatch::None if document.payload.get("create_party") == Some(&Value::Bool(true)) => {
            let address = text_field(fields, "billing_address");
            if address.trim().is_empty() && text_field(fields, "city").trim().is_empty() && text_field(fields, "street").trim().is_empty() {
                issues.push(err_tuple("error", "billing_address", "A new party needs a billing address. The invoice was not saved and the party was not created.", "Map an address column or add the party before the invoice.", "billing_address", ""));
            }
        }
        PartyMatch::None => issues.push(err_tuple(
            "error",
            "party",
            &format!("No party named {name} exists. Zoom did not create one and did not guess a similar name."),
            "Add the party first, or approve creating it and include a billing address.",
            "party_name",
            &name,
        )),
        PartyMatch::Several => issues.push(err_tuple(
            "error",
            "party_ambiguous",
            &format!("More than one party is named {name}. The row was not linked."),
            "Use an external ID that already belongs to one party.",
            "party_name",
            &name,
        )),
    }
    Ok(())
}

async fn period_issue(
    pool: &PgPool,
    company_id: Uuid,
    date: &str,
    must_be_open: bool,
    issues: &mut Vec<(String, String, String, String, String, String)>,
) -> Result<(), ImportError> {
    if ledger::parse_date(date).is_err() {
        issues.push(err_tuple(
            "error",
            "date",
            "The date is not a confirmed calendar date. An ambiguous day and month was not guessed.",
            "Choose day/month/year or correct the cell, then preview again.",
            "document_date",
            date,
        ));
        return Ok(());
    }
    let state = sqlx::query_scalar::<_, String>(
        "SELECT state FROM fiscal_periods
         WHERE company_id = $1 AND $2::date BETWEEN starts_on AND ends_on",
    )
    .bind(company_id)
    .bind(date)
    .fetch_optional(pool)
    .await
    .map_err(|_| unavailable())?;
    match state.as_deref() {
        Some("closed") => issues.push(err_tuple("error", "period_closed", "That date is in a closed period.", "Choose a date in an open period.", "document_date", date)),
        None if must_be_open => issues.push(err_tuple("error", "period_not_open", "That date is not in an open fiscal period, so it cannot be posted.", "Open the period or change the date.", "document_date", date)),
        None => issues.push(err_tuple("review", "period_missing", "No fiscal period covers this date. A draft can be saved, and posting will be rejected until a period is open.", "Create or open the period before posting.", "document_date", date)),
        _ => {}
    }
    Ok(())
}

async fn historical_issue(
    pool: &PgPool,
    company_id: Uuid,
    session: &Session,
    fields: &Map<String, Value>,
    date: &str,
    issues: &mut Vec<(String, String, String, String, String, String)>,
) -> Result<(), ImportError> {
    let Some(cutoff) = session.cutoff_date.as_deref() else {
        return Ok(());
    };
    if date > cutoff {
        return Ok(());
    }
    let name = text_field(fields, "party_name");
    let existing = sqlx::query_scalar::<_, bool>(
        "SELECT EXISTS (
            SELECT 1 FROM party_openings opening
            JOIN organizations party ON party.id = opening.organization_id
            WHERE opening.company_id = $1 AND opening.state = 'posted'
              AND lower(party.name) = lower($2) AND opening.document_date <= $3::date
         )",
    )
    .bind(company_id)
    .bind(&name)
    .bind(cutoff)
    .fetch_one(pool)
    .await
    .map_err(|_| unavailable())?;
    if existing {
        issues.push(err_tuple(
            "error",
            "opening_double_count",
            "This document is on or before the cutoff and the party already has a posted opening balance. The same debt would be recorded twice.",
            "Import the balance as an opening or as documents, not both.",
            "document_date",
            date,
        ));
    }
    Ok(())
}

async fn write_document(
    pool: &PgPool,
    files: &dyn crate::attachments::AttachmentStore,
    scope: &Scope,
    actor: Uuid,
    session_token: &[u8],
    session: &Session,
    document: &StoredDocument,
) -> Result<(), ImportError> {
    match session.import_type.as_str() {
        "customers" | "suppliers" => {
            write_party(pool, scope, actor, session_token, session, document).await
        }
        "assets" => write_asset_import(pool, scope, actor, session, document).await,
        "staff_records" => write_staff_import(pool, scope, actor, session, document).await,
        "company_documents" => write_company_document(pool, scope, actor, session, document).await,
        "customer_invoices" | "supplier_bills" | "expenses" | "detected_documents" => {
            write_financial(pool, files, scope, actor, session_token, session, document).await
        }
        _ => Err(ImportError::new(
            422,
            "import_type",
            "That record is posted from Post imported records, not from confirm.",
        )),
    }
}

async fn organization_seen(
    pool: &PgPool,
    company_id: Uuid,
    organization_id: Uuid,
) -> Result<Option<Value>, ImportError> {
    let row = sqlx::query_as::<_, (String, String, String, String, String, String)>(
        "SELECT name, tax_identifier, phone, email, website, billing_address
         FROM organizations WHERE company_id = $1 AND id = $2",
    )
    .bind(company_id)
    .bind(organization_id)
    .fetch_optional(pool)
    .await
    .map_err(|_| unavailable())?;
    Ok(row.map(|row| {
        json!({
            "name": row.0,
            "tax_identifier": row.1,
            "phone": row.2,
            "email": row.3,
            "website": row.4,
            "billing_address": row.5
        })
    }))
}

async fn write_asset_import(
    pool: &PgPool,
    scope: &Scope,
    actor: Uuid,
    session: &Session,
    document: &StoredDocument,
) -> Result<(), ImportError> {
    let fields = object(&document.payload, "fields");
    let saved = crate::assets::commit_asset_import(
        pool,
        scope,
        actor,
        session.vertical_id,
        &fields,
        &document.action,
    )
    .await
    .map_err(|error| match error {
        crate::api_error::ApiError::Validation { code, message }
        | crate::api_error::ApiError::Conflict { code, message } => {
            ImportError::new(422, code, message)
        }
        crate::api_error::ApiError::NotFound => ImportError::new(
            404,
            "not_found",
            "That asset was not found in this company.",
        ),
        _ => unavailable(),
    })?;
    remember(
        pool,
        scope.company_id,
        session,
        document,
        "asset",
        saved.id,
        Some(saved.version),
        saved.action,
    )
    .await?;
    bind_document_identity(pool, scope.company_id, session, &fields, "asset", saved.id).await?;
    Ok(())
}

async fn write_staff_import(
    pool: &PgPool,
    scope: &Scope,
    actor: Uuid,
    session: &Session,
    document: &StoredDocument,
) -> Result<(), ImportError> {
    let fields = object(&document.payload, "fields");
    let (id, version) = crate::operations::commit_staff_import(pool, scope, actor, &fields)
        .await
        .map_err(|error| match error {
            crate::api_error::ApiError::Validation { code, message }
            | crate::api_error::ApiError::Conflict { code, message } => {
                ImportError::new(422, code, message)
            }
            _ => unavailable(),
        })?;
    remember(
        pool,
        scope.company_id,
        session,
        document,
        "staff_member",
        id,
        Some(version),
        "created",
    )
    .await?;
    bind_document_identity(pool, scope.company_id, session, &fields, "staff_member", id).await?;
    Ok(())
}

async fn write_company_document(
    pool: &PgPool,
    scope: &Scope,
    actor: Uuid,
    session: &Session,
    document: &StoredDocument,
) -> Result<(), ImportError> {
    let fields = object(&document.payload, "fields");
    let id = crate::operations::commit_company_document(pool, scope, actor, &fields)
        .await
        .map_err(|error| match error {
            crate::api_error::ApiError::Validation { code, message } => {
                ImportError::new(422, code, message)
            }
            _ => unavailable(),
        })?;
    remember(
        pool,
        scope.company_id,
        session,
        document,
        "asset_document",
        id,
        Some(1),
        "created",
    )
    .await?;
    Ok(())
}

async fn write_party(
    pool: &PgPool,
    scope: &Scope,
    actor: Uuid,
    session_token: &[u8],
    session: &Session,
    document: &StoredDocument,
) -> Result<(), ImportError> {
    let fields = object(&document.payload, "fields");
    let name = text_field(&fields, "party_name");
    let billing_address = text_field(&fields, "billing_address");
    let tax_identifier = text_field(&fields, "tax_identifier");
    let phone = text_field(&fields, "phone")
        .trim_start_matches("[number]")
        .to_owned();
    let email = text_field(&fields, "email");
    let website = text_field(&fields, "website");
    let credit_limit = text_field(&fields, "credit_limit");
    let external = text_field(&fields, "external_id");
    let owning_cr = text_field(&fields, "owning_cr");
    let owning_registration_id = registration_id(pool, scope.company_id, &owning_cr).await?;
    if document.action == "update" {
        let target = document
            .target_id
            .ok_or_else(|| ImportError::new(422, "update_target", "Choose the party to update."))?;
        let current = organization_seen(pool, scope.company_id, target)
            .await?
            .ok_or_else(not_found)?;
        let seen = sqlx::query_scalar::<_, String>(
            "SELECT (calculated->'seen')::text FROM import_documents WHERE company_id = $1 AND id = $2",
        )
        .bind(scope.company_id)
        .bind(document.id)
        .fetch_optional(pool)
        .await
        .map_err(|_| unavailable())?
        .filter(|value| !value.is_empty());
        let Some(seen) = seen else {
            return Err(ImportError::new(
                422,
                "validation_stale",
                "Validate this update again before it is saved.",
            ));
        };
        let seen_json = serde_json::from_str::<Value>(&seen).map_err(|_| unavailable())?;
        if seen_json != current {
            return Err(ImportError::new(
                409,
                "concurrent_edit",
                "That party changed after validation. Validate again. Nothing was overwritten.",
            ));
        }
        let clears = document
            .payload
            .get("clears")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default();
        let keep = |field: &str, incoming: &str, current_value: &str| -> String {
            let clearing = clears.iter().any(|item| item.as_str() == Some(field));
            if incoming.trim().is_empty() && !clearing {
                current_value.to_owned()
            } else {
                incoming.to_owned()
            }
        };
        let name = keep("party_name", &name, current["name"].as_str().unwrap_or(""));
        let tax_identifier = keep(
            "tax_identifier",
            &tax_identifier,
            current["tax_identifier"].as_str().unwrap_or(""),
        );
        let phone = keep("phone", &phone, current["phone"].as_str().unwrap_or(""));
        let email = keep("email", &email, current["email"].as_str().unwrap_or(""));
        let website = keep(
            "website",
            &website,
            current["website"].as_str().unwrap_or(""),
        );
        let billing_address = keep(
            "billing_address",
            &billing_address,
            current["billing_address"].as_str().unwrap_or(""),
        );
        let input = OrganizationInput {
            name: &name,
            is_customer: session.import_type == "customers"
                || text_field(&fields, "also_customer") == "yes",
            is_supplier: session.import_type == "suppliers"
                || text_field(&fields, "also_supplier") == "yes",
            billing_address: &billing_address,
            billing: address_from(&fields),
            shipping_same_as_billing: None,
            shipping: None,
            tax_identifier: &tax_identifier,
            phone: &phone,
            email: &email,
            website: &website,
            social_media: "",
            credit_limit: if fields.contains_key("credit_limit") {
                Some(credit_limit.as_str())
            } else {
                None
            },
            vertical_id: session.vertical_id,
            group_context: session.group_context,
            vertical_code: None,
            idempotency_key: Some(&document.idempotency_key),
            duplicate_confirmed: true,
            owning_registration_id,
            source_system: &session.source_system,
            external_id: &external,
        };
        let updated = match company_setup::update_organization(
            pool,
            scope.company_id,
            scope,
            actor,
            target,
            input,
            true,
        )
        .await
        {
            Ok(organization) => organization,
            Err(company_setup::PartyWriteError::Ledger(error)) => return Err(ledger_error(error)),
            Err(company_setup::PartyWriteError::Blocked(blocked)) => {
                return Err(blocked_import(blocked));
            }
        };
        remember(
            pool,
            scope.company_id,
            session,
            document,
            "organization",
            updated.id,
            Some(1),
            "updated",
        )
        .await?;
        return Ok(());
    }
    let input = OrganizationInput {
        name: &name,
        is_customer: session.import_type == "customers"
            || text_field(&fields, "also_customer") == "yes",
        is_supplier: session.import_type == "suppliers"
            || text_field(&fields, "also_supplier") == "yes",
        billing_address: &billing_address,
        billing: address_from(&fields),
        shipping_same_as_billing: None,
        shipping: None,
        tax_identifier: &tax_identifier,
        phone: &phone,
        email: &email,
        website: &website,
        social_media: "",
        credit_limit: if fields.contains_key("credit_limit") {
            Some(credit_limit.as_str())
        } else {
            None
        },
        vertical_id: session.vertical_id,
        group_context: session.group_context,
        vertical_code: None,
        idempotency_key: Some(&document.idempotency_key),
        duplicate_confirmed: document.payload.get("create_despite_match")
            == Some(&Value::Bool(true)),
        owning_registration_id,
        source_system: &session.source_system,
        external_id: &external,
    };
    match company_setup::create_organization(
        pool,
        scope.company_id,
        actor,
        session_token,
        scope,
        input,
    )
    .await
    .map_err(ledger_error)?
    {
        company_setup::CreateParty::Created { organization, .. } => {
            remember(
                pool,
                scope.company_id,
                session,
                document,
                "organization",
                organization.id,
                Some(1),
                "created",
            )
            .await?;
            if !text_field(&fields, "external_id").is_empty() {
                bind_external(
                    pool,
                    scope.company_id,
                    session,
                    &session.import_type,
                    "organization",
                    &text_field(&fields, "external_id"),
                    organization.id,
                )
                .await?;
            }
            Ok(())
        }
        company_setup::CreateParty::Matches(_) => Err(ImportError::new(
            422,
            "party_match",
            "A similar party already exists. Choose Update, Skip, or confirm this is a different party. Nothing was created.",
        )),
        company_setup::CreateParty::Blocked(blocked) => Err(blocked_import(blocked)),
    }
}

async fn write_financial(
    pool: &PgPool,
    files: &dyn crate::attachments::AttachmentStore,
    scope: &Scope,
    actor: Uuid,
    session_token: &[u8],
    session: &Session,
    document: &StoredDocument,
) -> Result<(), ImportError> {
    let found = crate::import_filing::assess(
        pool,
        scope,
        actor,
        &session.import_type,
        session.vertical_id,
        &document.payload,
    )
    .await?;
    if found.blocked {
        let item = found
            .issues
            .iter()
            .find(|item| item.severity == "error")
            .or(found.issues.first());
        return Err(ImportError::new(
            422,
            item.map(|item| item.code).unwrap_or("filing"),
            item.map(|item| item.message.clone())
                .unwrap_or_else(|| "This document was not saved.".to_owned()),
        ));
    }
    let company_id = found.company_id.unwrap_or(scope.company_id);
    let target_scope = if company_id == scope.company_id {
        scope.clone()
    } else {
        crate::access::scope(pool, actor, company_id, "import_records")
            .await
            .map_err(|error| {
                ImportError::new(
                    if matches!(error, crate::access::AccessError::NotFound) {
                        404
                    } else {
                        403
                    },
                    error.code(),
                    error.message(),
                )
            })?
    };
    let vertical = found.vertical_id.or(if company_id == scope.company_id {
        session.vertical_id
    } else {
        None
    });
    target_scope
        .require_writable(pool, vertical)
        .await
        .map_err(|error| ImportError::new(403, error.code(), error.message()))?;
    let mut working = session.clone();
    working.vertical_id = vertical;
    if vertical.is_some() {
        working.group_context = false;
    }
    if let Some(kind) = found.kind {
        working.import_type = kind;
    }
    match working.import_type.as_str() {
        "customer_invoices" => {
            write_invoice(
                pool,
                files,
                &target_scope,
                actor,
                session_token,
                &working,
                document,
            )
            .await
        }
        "supplier_bills" => {
            write_bill(
                pool,
                files,
                &target_scope,
                actor,
                session_token,
                &working,
                document,
            )
            .await
        }
        "expenses" => {
            write_expense(
                pool,
                &target_scope,
                actor,
                session_token,
                &working,
                document,
            )
            .await
        }
        _ => Err(ImportError::new(
            422,
            "import_type",
            "This document was not recognized as a sales invoice, supplier bill, or expense.",
        )),
    }
}

async fn write_invoice(
    pool: &PgPool,
    files: &dyn crate::attachments::AttachmentStore,
    scope: &Scope,
    actor: Uuid,
    session_token: &[u8],
    session: &Session,
    document: &StoredDocument,
) -> Result<(), ImportError> {
    let fields = object(&document.payload, "fields");
    let organization_id =
        resolve_party(pool, scope, actor, session_token, session, document, true).await?;
    let original_number = original_number(&fields);
    // The duplicate check is repeated here, under a lock on this customer and
    // original number, so a stale preview, a second session, or two saves at
    // once cannot create a second draft. A retry of this same row finds its
    // own invoice through the idempotency key and is not refused.
    let mut guard = pool.begin().await.map_err(|_| unavailable())?;
    if document.action != "update"
        && !original_number.trim().is_empty()
        && !repeat_allowed(document)
    {
        sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))")
            .bind(format!(
                "import_invoice:{}:{organization_id}:{original_number}",
                scope.company_id
            ))
            .execute(&mut *guard)
            .await
            .map_err(|_| unavailable())?;
        let existing = sqlx::query_scalar::<_, Uuid>(
            "SELECT i.id FROM sales_invoices i
             WHERE i.company_id = $1 AND i.organization_id = $2 AND i.reference = $3
               AND i.state <> 'cancelled'
               AND NOT EXISTS (
                 SELECT 1 FROM sales_idempotency_keys k
                 WHERE k.company_id = $1 AND k.action = 'create_invoice'
                   AND k.idempotency_key = $4 AND k.document_id = i.id
               )
             LIMIT 1",
        )
        .bind(scope.company_id)
        .bind(organization_id)
        .bind(&original_number)
        .bind(&document.idempotency_key)
        .fetch_optional(&mut *guard)
        .await
        .map_err(|_| unavailable())?;
        if let Some(existing) = existing {
            return Err(ImportError::new(
                409,
                "duplicate_invoice",
                format!(
                    "This customer already has original invoice {original_number} ({existing}). It was not saved again."
                ),
            ));
        }
    }
    let input = DocumentInput {
        vertical_id: session.vertical_id,
        group_numbering: session.group_context,
        vertical_code: None,
        organization_id,
        contact_id: None,
        document_date: text_field(&fields, "document_date"),
        secondary_date: nonempty(&due_or_document_date(&fields)),
        reference: original_number.clone(),
        description: text_field(&fields, "description"),
        operation_reference: text_field(&fields, "operation_reference"),
        lines: invoice_lines(pool, scope.company_id, document).await?,
        idempotency_key: Some(document.idempotency_key.clone()),
        bank_account_id: None,
        currency: currency_from_fields(&fields),
        link_job: false,
        job_id: None,
    };
    let invoice = if document.action == "update" {
        let target = document.target_id.ok_or_else(|| {
            ImportError::new(422, "update_target", "Choose the draft invoice to update.")
        })?;
        let version = document.target_version.unwrap_or(0);
        sales::update_invoice(
            pool,
            scope.company_id,
            actor,
            session_token,
            target,
            version,
            input,
        )
        .await
        .map_err(ledger_error)?
    } else {
        sales::create_invoice(pool, scope.company_id, actor, session_token, input)
            .await
            .map_err(ledger_error)?
    };
    guard.commit().await.map_err(|_| unavailable())?;
    bind_document_identity(
        pool,
        scope.company_id,
        session,
        &fields,
        "sales_invoice",
        invoice.id,
    )
    .await?;
    classify_draft(
        pool,
        scope,
        actor,
        session,
        document,
        "sales_invoice",
        invoice.id,
    )
    .await?;
    link_original(
        pool,
        files,
        scope,
        actor,
        session,
        document,
        "customer_invoice",
        invoice.id,
    )
    .await?;
    remember(
        pool,
        session.company_id,
        session,
        document,
        "sales_invoice",
        invoice.id,
        Some(invoice.version),
        if document.action == "update" {
            "updated"
        } else {
            "created"
        },
    )
    .await?;
    Ok(())
}

async fn write_bill(
    pool: &PgPool,
    files: &dyn crate::attachments::AttachmentStore,
    scope: &Scope,
    actor: Uuid,
    session_token: &[u8],
    session: &Session,
    document: &StoredDocument,
) -> Result<(), ImportError> {
    let fields = object(&document.payload, "fields");
    let organization_id =
        resolve_party(pool, scope, actor, session_token, session, document, false).await?;
    let input = BillInput {
        vertical_id: session.vertical_id,
        group_numbering: session.group_context,
        vertical_code: None,
        organization_id,
        contact_id: None,
        bill_date: text_field(&fields, "document_date"),
        supply_date: nonempty(&text_field(&fields, "supply_date")),
        due_date: due_or_document_date(&fields),
        supplier_document_number: original_number(&fields),
        reference: original_number(&fields),
        description: text_field(&fields, "description"),
        lines: purchase_lines(pool, scope.company_id, document).await?,
        idempotency_key: Some(document.idempotency_key.clone()),
        category_id: None,
        currency: currency_from_fields(&fields),
    };
    let bill = if document.action == "update" {
        let target = document.target_id.ok_or_else(|| {
            ImportError::new(422, "update_target", "Choose the draft bill to update.")
        })?;
        purchases::update_bill(
            pool,
            scope.company_id,
            actor,
            session_token,
            target,
            document.target_version.unwrap_or(0),
            input,
        )
        .await
        .map_err(ledger_error)?
    } else {
        purchases::create_bill(pool, scope.company_id, actor, session_token, input)
            .await
            .map_err(ledger_error)?
    };
    bind_document_identity(
        pool,
        scope.company_id,
        session,
        &fields,
        "supplier_bill",
        bill.id,
    )
    .await?;
    classify_draft(
        pool,
        scope,
        actor,
        session,
        document,
        "supplier_bill",
        bill.id,
    )
    .await?;
    allocate_bill_lines(pool, scope, actor, document, bill.id).await?;
    link_original(
        pool,
        files,
        scope,
        actor,
        session,
        document,
        "supplier_bill",
        bill.id,
    )
    .await?;
    remember(
        pool,
        session.company_id,
        session,
        document,
        "supplier_bill",
        bill.id,
        Some(bill.version),
        if document.action == "update" {
            "updated"
        } else {
            "created"
        },
    )
    .await?;
    Ok(())
}

async fn allocate_bill_lines(
    pool: &PgPool,
    scope: &Scope,
    actor: Uuid,
    document: &StoredDocument,
    bill_id: Uuid,
) -> Result<(), ImportError> {
    let Some(lines) = document.payload.get("lines").and_then(Value::as_array) else {
        return Ok(());
    };
    let names = lines
        .iter()
        .filter_map(|line| line.get("activity").and_then(Value::as_str))
        .map(str::trim)
        .filter(|name| !name.is_empty())
        .map(str::to_owned)
        .collect::<Vec<_>>();
    if names
        .iter()
        .collect::<std::collections::BTreeSet<_>>()
        .len()
        < 2
    {
        return Ok(());
    }
    let saved = sqlx::query_as::<_, (Uuid, i32)>(
        "SELECT id, line_number FROM supplier_bill_lines WHERE bill_id = $1 ORDER BY line_number",
    )
    .bind(bill_id)
    .fetch_all(pool)
    .await
    .map_err(|_| unavailable())?;
    for (index, line) in lines.iter().enumerate() {
        let name = line
            .get("activity")
            .and_then(Value::as_str)
            .unwrap_or("")
            .trim();
        if name.is_empty() {
            continue;
        }
        let Some((line_id, _)) = saved.get(index) else {
            continue;
        };
        let activity_id = sqlx::query_scalar::<_, Uuid>(
            "SELECT id FROM business_activities
             WHERE company_id = $1 AND archived_at IS NULL
               AND (lower(name) = lower($2) OR lower(code) = lower($2))",
        )
        .bind(scope.company_id)
        .bind(name)
        .fetch_optional(pool)
        .await
        .map_err(|_| unavailable())?;
        let Some(activity_id) = activity_id else {
            return Err(ImportError::new(
                422,
                "activity",
                format!(
                    "Line activity {name} is not an activity in this company. The split was not guessed."
                ),
            ));
        };
        sqlx::query(
            "INSERT INTO activity_allocations (
                company_id, activity_id, source_kind, source_line_id, document_id, percent, origin, note, created_by
             )
             SELECT $1, $2, 'bill_line', $3, $4, 100, 'import', $5, $6
             WHERE NOT EXISTS (
                 SELECT 1 FROM activity_allocations existing
                 WHERE existing.source_kind = 'bill_line' AND existing.source_line_id = $3
                   AND existing.activity_id = $2 AND existing.released_at IS NULL
             )",
        )
        .bind(scope.company_id)
        .bind(activity_id)
        .bind(line_id)
        .bind(bill_id)
        .bind(format!("Imported line for {name}"))
        .bind(actor)
        .execute(pool)
        .await
        .map_err(|_| unavailable())?;
    }
    Ok(())
}

async fn link_original(
    pool: &PgPool,
    files: &dyn crate::attachments::AttachmentStore,
    scope: &Scope,
    actor: Uuid,
    session: &Session,
    document: &StoredDocument,
    source_kind: &str,
    source_id: Uuid,
) -> Result<(), ImportError> {
    let existing = sqlx::query_scalar::<_, i64>(
        "SELECT COUNT(*) FROM document_attachments
         WHERE company_id = $1 AND source_kind = $2 AND source_id = $3 AND availability = 'available'",
    )
    .bind(scope.company_id)
    .bind(source_kind)
    .bind(source_id)
    .fetch_one(pool)
    .await
    .map_err(|_| unavailable())?;
    if existing > 0 {
        return Ok(());
    }
    let file = sqlx::query_as::<_, (Uuid, String, String)>(
        "SELECT id, original_name, format FROM import_files WHERE company_id = $1 AND session_id = $2",
    )
    .bind(session.company_id)
    .bind(session.id)
    .fetch_optional(pool)
    .await
    .map_err(|_| unavailable())?;
    let Some((file_id, original_name, format)) = file else {
        return Ok(());
    };
    let original = files
        .read_import(session.company_id, file_id)
        .map_err(|_| {
            ImportError::new(
                422,
                "file_missing",
                "The uploaded file could not be attached to the draft.",
            )
        })?;
    let payloads = sqlx::query_scalar::<_, String>(
        "SELECT payload::text FROM import_documents WHERE company_id = $1 AND session_id = $2",
    )
    .bind(session.company_id)
    .bind(session.id)
    .fetch_all(pool)
    .await
    .map_err(|_| unavailable())?;
    let mut scopes = std::collections::BTreeSet::new();
    for payload in &payloads {
        let value = serde_json::from_str::<Value>(payload).unwrap_or(json!({}));
        let company = value
            .get("destination_company_id")
            .and_then(Value::as_str)
            .unwrap_or("");
        let vertical = value
            .get("filing_vertical")
            .and_then(Value::as_str)
            .unwrap_or("");
        scopes.insert(format!("{company}|{vertical}"));
    }
    let mixed = scopes.len() > 1;
    let pages = document
        .payload
        .get("fields")
        .and_then(|fields| fields.get("pages"))
        .and_then(Value::as_str)
        .unwrap_or("");
    let page_text = document
        .payload
        .get("fields")
        .and_then(|fields| fields.get("page_text"))
        .and_then(Value::as_str)
        .unwrap_or("");
    let (stored_name, content_type, bytes) =
        if mixed || !matches!(format.as_str(), "pdf" | "png" | "jpeg") {
            let excerpt = if page_text.is_empty() {
                format!(
                    "Pages {pages} of {original_name}. Other pages from that file are not included."
                )
            } else {
                page_text.to_owned()
            };
            (
                format!(
                    "{}-pages.pdf",
                    original_name
                        .rsplit_once('.')
                        .map(|(stem, _)| stem)
                        .unwrap_or(original_name.as_str())
                ),
                "application/pdf",
                excerpt_pdf(&excerpt),
            )
        } else {
            let content_type = match format.as_str() {
                "png" => "image/png",
                "jpeg" => "image/jpeg",
                _ => "application/pdf",
            };
            (original_name.clone(), content_type, original)
        };
    let stored_name = truncate(&stored_name, 160);
    let id = Uuid::new_v4();
    let path = files.staging_file(id).map_err(|_| {
        ImportError::new(
            422,
            "attachment",
            "The original file could not be stored on the draft.",
        )
    })?;
    std::fs::write(&path, &bytes).map_err(|_| {
        ImportError::new(
            422,
            "attachment",
            "The original file could not be stored on the draft.",
        )
    })?;
    files.promote(scope.company_id, id).map_err(|_| {
        ImportError::new(
            422,
            "attachment",
            "The original file could not be stored on the draft.",
        )
    })?;
    let checksum = crate::import_parse::sha256_hex(&bytes);
    let description =
        format!("Imported from {original_name}. Pages: {pages}. No second upload was required.");
    sqlx::query(
        "INSERT INTO document_attachments (
            id, company_id, source_kind, source_id, file_name, content_type, byte_size,
            content, created_by, storage_key, checksum_sha256, category, description,
            review_status, availability, storage_mode
         ) VALUES (
            $1, $2, $3, $4, $5, $6, $7,
            NULL, $8, $9, $10, 'supporting', $11,
            'not_required', 'available', 'filesystem'
         )",
    )
    .bind(id)
    .bind(scope.company_id)
    .bind(source_kind)
    .bind(source_id)
    .bind(&stored_name)
    .bind(content_type)
    .bind(bytes.len() as i32)
    .bind(actor)
    .bind(format!("{}/{}", scope.company_id, id))
    .bind(&checksum)
    .bind(truncate(&description, 200))
    .execute(pool)
    .await
    .map_err(|_| unavailable())?;
    Ok(())
}

fn excerpt_pdf(text: &str) -> Vec<u8> {
    let cleaned = text.replace(['\\', '(', ')'], " ");
    let mut commands = String::new();
    let mut y = 760;
    for line in cleaned.lines().take(40) {
        let shown: String = line.chars().take(90).collect();
        if shown.trim().is_empty() {
            continue;
        }
        commands.push_str(&format!("BT /F1 10 Tf 40 {y} Td ({shown}) Tj ET\n"));
        y -= 14;
        if y < 40 {
            break;
        }
    }
    if commands.is_empty() {
        commands.push_str("BT /F1 10 Tf 40 760 Td (Imported page) Tj ET\n");
    }
    format!(
        "%PDF-1.4\n1 0 obj<< /Type /Catalog /Pages 2 0 R >>endobj\n2 0 obj<< /Type /Pages /Kids [3 0 R] /Count 1 >>endobj\n3 0 obj<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R >>endobj\n4 0 obj<< /Length {} >>stream\n{commands}endstream\nendobj\ntrailer<< /Root 1 0 R >>\n%%EOF",
        commands.len()
    )
    .into_bytes()
}

fn linked_party_id(payload: &Value, field: &str) -> Option<Uuid> {
    party_link_map(payload, field)
        .and_then(|link| link.get("id").and_then(Value::as_str).map(str::to_owned))
        .and_then(|value| Uuid::parse_str(&value).ok())
        .filter(|_| {
            party_link_map(payload, field)
                .and_then(|link| {
                    link.get("decision")
                        .and_then(Value::as_str)
                        .map(str::to_owned)
                })
                .is_some_and(|decision| decision == "use")
        })
}

async fn expense_review_codes(
    pool: &PgPool,
    company_id: Uuid,
    document_id: Uuid,
) -> Result<Vec<String>, ImportError> {
    sqlx::query_scalar(
        "SELECT code FROM import_issues
         WHERE company_id = $1 AND document_id = $2 AND severity = 'review'",
    )
    .bind(company_id)
    .bind(document_id)
    .fetch_all(pool)
    .await
    .map_err(|_| unavailable())
}

async fn create_confirmed_expense_parties(
    pool: &PgPool,
    scope: &Scope,
    actor: Uuid,
    session_token: &[u8],
    session: &Session,
) -> Result<(), ImportError> {
    let documents = load_documents(pool, scope.company_id, session.id).await?;
    let mut groups: BTreeMap<(String, String), (String, String, String, String)> = BTreeMap::new();
    for document in &documents {
        let Some(payload) = document.payload.as_object() else {
            continue;
        };
        let Some(links) = payload.get("party_links").and_then(Value::as_object) else {
            continue;
        };
        let fields = payload.get("fields").and_then(Value::as_object);
        for (field, link) in links {
            let Some(link) = link.as_object() else {
                continue;
            };
            if link.get("decision").and_then(Value::as_str) != Some("create")
                || link.get("create_party") != Some(&Value::Bool(true))
                || link
                    .get("id")
                    .and_then(Value::as_str)
                    .is_some_and(|id| !id.is_empty())
            {
                continue;
            }
            let source = link
                .get("source_name")
                .and_then(Value::as_str)
                .filter(|value| !value.trim().is_empty())
                .or_else(|| {
                    fields
                        .and_then(|fields| fields.get(field))
                        .and_then(Value::as_str)
                })
                .unwrap_or("")
                .trim()
                .to_owned();
            if source.is_empty() || party_fragment_name(&source) {
                continue;
            }
            let role = link
                .get("role")
                .and_then(Value::as_str)
                .filter(|value| matches!(*value, "supplier" | "customer"))
                .unwrap_or(if field == "customer_attribution" {
                    "customer"
                } else {
                    "supplier"
                })
                .to_owned();
            let address = fields
                .and_then(|fields| fields.get("billing_address"))
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim()
                .to_owned();
            let owning = fields
                .and_then(|fields| fields.get("owning_cr"))
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim()
                .to_owned();
            groups
                .entry((field.clone(), source.to_lowercase()))
                .or_insert((source, role, address, owning));
        }
    }
    for ((field, _), (source, role, address, owning)) in groups {
        if address.trim().is_empty() {
            continue;
        }
        let existing = named_parties(pool, scope.company_id, &source, &role).await?;
        let mut visible = Vec::new();
        let mut hidden = false;
        for party in existing {
            if crate::contacts::client_is_visible(pool, scope, party.id)
                .await
                .unwrap_or(false)
            {
                visible.push(party.id);
            } else {
                hidden = true;
            }
        }
        if hidden && visible.is_empty() {
            continue;
        }
        let id = if visible.len() == 1 {
            visible[0]
        } else if visible.is_empty() {
            let slug: String = source
                .chars()
                .filter(|character| character.is_ascii_alphanumeric())
                .take(24)
                .collect();
            let slug = if slug.is_empty() {
                "party".to_owned()
            } else {
                slug
            };
            let key = format!(
                "i{}{}{slug}",
                &session.id.simple().to_string()[..10],
                if role == "customer" { "c" } else { "s" }
            );
            let created = company_setup::create_organization(
                pool,
                scope.company_id,
                actor,
                session_token,
                scope,
                OrganizationInput {
                    name: &source,
                    is_customer: role == "customer",
                    is_supplier: role != "customer",
                    billing_address: &address,
                    billing: None,
                    shipping_same_as_billing: None,
                    shipping: None,
                    tax_identifier: "",
                    phone: "",
                    email: "",
                    website: "",
                    social_media: "",
                    credit_limit: None,
                    vertical_id: session.vertical_id,
                    group_context: session.group_context,
                    vertical_code: None,
                    idempotency_key: Some(&key),
                    duplicate_confirmed: false,
                    owning_registration_id: registration_id(pool, scope.company_id, &owning)
                        .await?,
                    source_system: &session.source_system,
                    external_id: "",
                },
            )
            .await
            .map_err(ledger_error)?;
            match created {
                company_setup::CreateParty::Created { organization, .. } => organization.id,
                company_setup::CreateParty::Matches(matches) if matches.len() == 1 => matches[0].id,
                company_setup::CreateParty::Matches(_) | company_setup::CreateParty::Blocked(_) => {
                    continue;
                }
            }
        } else {
            continue;
        };
        let record_type = if field == "customer_attribution" {
            "customer_attribution"
        } else {
            "party_name"
        };
        bind_external(
            pool,
            scope.company_id,
            session,
            record_type,
            "organization",
            &source.to_lowercase(),
            id,
        )
        .await?;
        let rows = sqlx::query_as::<_, (Uuid, String)>(
            "SELECT id, payload::text FROM import_documents WHERE company_id = $1 AND session_id = $2",
        )
        .bind(scope.company_id)
        .bind(session.id)
        .fetch_all(pool)
        .await
        .map_err(|_| unavailable())?;
        for (document_id, text) in rows {
            let mut payload: Map<String, Value> =
                serde_json::from_str(&text).map_err(|_| unavailable())?;
            let current = payload
                .get("party_links")
                .and_then(Value::as_object)
                .and_then(|links| links.get(&field))
                .and_then(Value::as_object)
                .and_then(|link| link.get("source_name"))
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim();
            if !current.eq_ignore_ascii_case(&source) {
                continue;
            }
            if let Some(link) = payload
                .get_mut("party_links")
                .and_then(Value::as_object_mut)
                .and_then(|links| links.get_mut(&field))
                .and_then(Value::as_object_mut)
            {
                link.insert("id".to_owned(), json!(id));
                link.insert("decision".to_owned(), json!("use"));
                link.insert("create_party".to_owned(), json!(false));
            }
            payload.insert("create_party".to_owned(), json!(false));
            payload.insert("party_decision".to_owned(), json!("use"));
            payload.insert("party_id".to_owned(), json!(id));
            sqlx::query("UPDATE import_documents SET payload = $2::jsonb WHERE id = $1")
                .bind(document_id)
                .bind(Value::Object(payload).to_string())
                .execute(pool)
                .await
                .map_err(|_| unavailable())?;
        }
    }
    Ok(())
}

async fn write_expense(
    pool: &PgPool,
    scope: &Scope,
    actor: Uuid,
    session_token: &[u8],
    session: &Session,
    document: &StoredDocument,
) -> Result<(), ImportError> {
    if document.action == "update" {
        return Err(ImportError::new(
            422,
            "update",
            "A draft expense is not updated by import.",
        ));
    }
    let fields = object(&document.payload, "fields");
    let settlement = text_field(&fields, "settlement");
    if settlement != "paid" && settlement != "employee" {
        return Err(ImportError::new(
            422,
            "settlement",
            "Choose paid or employee before this expense is saved.",
        ));
    }
    let decision = party_link_map(&document.payload, "party_name").and_then(|link| {
        link.get("decision")
            .and_then(Value::as_str)
            .map(str::to_owned)
    });
    if crate::import_analyze::wrapped_party_needs_decision(
        &text_field(&fields, "party_wrap_note"),
        decision.as_deref(),
    ) {
        return Err(ImportError::new(
            422,
            "wrapped_party",
            "This supplier was joined from wrapped lines. Confirm it before the row is saved.",
        ));
    }
    if crate::import_analyze::blank_payee_review_open(
        &settlement,
        &text_field(&fields, "party_name"),
        &text_field(&fields, "document_key"),
        &expense_row_description(&fields, &document.payload),
        &text_field(&fields, "file_total"),
        decision.as_deref(),
    ) {
        return Err(ImportError::new(
            422,
            "payee_missing",
            "This paid expense has no supplier. Confirm that no supplier applies, or enter the supplier. It was not saved.",
        ));
    }
    let linked_payee = linked_party_id(&document.payload, "party_name");
    let organization_id = if let Some(id) = linked_payee {
        remember_party_link(pool, scope.company_id, session, &fields, false, id).await?;
        Some(id)
    } else if settlement == "employee"
        || !text_field(&fields, "party_external_id").is_empty()
        || find_external(
            pool,
            scope.company_id,
            &session.source_system,
            "party_name",
            &text_field(&fields, "party_name").to_lowercase(),
        )
        .await?
        .is_some_and(|hit| !hit.suppressed)
    {
        Some(resolve_party(pool, scope, actor, session_token, session, document, false).await?)
    } else {
        None
    };
    let paid = settlement == "paid";
    let cash = if settlement == "paid" {
        match lookup_account_id(pool, scope.company_id, &text_field(&fields, "cash_account")).await
        {
            Ok(id) => Some(id),
            Err(_) => {
                return Err(ImportError::new(
                    422,
                    "cash_account",
                    crate::import_analyze::choose_cash_account(),
                ));
            }
        }
    } else {
        None
    };
    let mut classified = import_classification(pool, scope, session, document).await?;
    if let Some(id) = linked_party_id(&document.payload, "customer_attribution") {
        classified.customer_organization_id = Some(id);
    } else if text_field(&fields, "customer_attribution").is_empty() {
        classified.customer_organization_id = None;
    }
    let lines = document
        .payload
        .get("lines")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    let category_id =
        crate::expense_import::draft_category(pool, scope.company_id, &fields, &lines)
            .await
            .map_err(|message| ImportError::new(422, "expense_category", message))?;
    let purchase = match purchase_lines(pool, scope.company_id, document).await {
        Ok(lines) => lines,
        Err(error)
            if error
                .message
                .contains("That account code is not in this company.") =>
        {
            return Err(ImportError::new(
                422,
                "account_code",
                crate::import_analyze::choose_expense_account(),
            ));
        }
        Err(error) => return Err(error),
    };
    // One transaction holds the identity check, the payee's supplier role, the
    // draft and the import outcome: a failure anywhere leaves the party with
    // its original roles and no expense, and a second session saving the same
    // source row waits here, then finds this one's expense.
    let mut tx = pool.begin().await.map_err(|_| unavailable())?;
    lock_expense_identity(&mut tx, scope.company_id, session.id, document).await?;
    if let Some((kind, id)) =
        prior_saved_expense(&mut tx, scope.company_id, session.id, document).await?
    {
        return Err(ImportError::new(
            409,
            "duplicate_expense",
            format!(
                "This source row was already imported as {kind} {id}. Nothing was saved again."
            ),
        ));
    }
    if paid && let Some(id) = organization_id {
        // The expense screen pays a supplier. A chosen customer gains the
        // role through the Contacts rules; it keeps its customer role.
        ensure_supplier_role(&mut tx, pool, scope, actor, id).await?;
    }
    let expense = purchases::create_expense_in(
        &mut tx,
        pool,
        scope.company_id,
        actor,
        session_token,
        ExpenseInput {
            vertical_id: session.vertical_id,
            vertical_code: None,
            group_numbering: false,
            organization_id,
            settlement,
            expense_date: text_field(&fields, "document_date"),
            cash_account_id: cash,
            reference: original_number(&fields),
            description: text_field(&fields, "description"),
            supplier_document_number: original_number(&fields),
            lines: purchase,
            idempotency_key: Some(document.idempotency_key.clone()),
            category_id,
            customer_organization_id: classified.customer_organization_id,
            currency: currency_from_fields(&fields),
        },
    )
    .await
    .map_err(ledger_error)?;
    remember_on(
        &mut tx,
        session.company_id,
        session,
        document,
        "direct_expense",
        expense.id,
        Some(expense.version),
        "created",
    )
    .await?;
    bind_document_identity(
        &mut *tx,
        scope.company_id,
        session,
        &fields,
        "direct_expense",
        expense.id,
    )
    .await?;
    tx.commit().await.map_err(|_| unavailable())?;
    purchases::after_expense_saved(pool, scope.company_id, expense.id).await;
    crate::business_results::apply_import_targets(
        pool,
        scope.company_id,
        actor,
        "direct_expense",
        expense.id,
        &classified,
    )
    .await
    .map_err(|error| ImportError::new(422, error.code, error.message))?;
    Ok(())
}

async fn post_one(
    pool: &PgPool,
    scope: &Scope,
    actor: &[u8],
    session: &Session,
    document: &StoredDocument,
) -> Result<(), ImportError> {
    let fields = object(&document.payload, "fields");
    let organization_id = find_party_id(
        pool,
        scope.company_id,
        session,
        &text_field(&fields, "party_external_id"),
        &text_field(&fields, "party_name"),
    )
    .await?;
    match session.import_type.as_str() {
        "customer_receipts" => {
            let allocations = receipt_allocations(
                pool,
                scope.company_id,
                organization_id,
                &text_field(&fields, "allocate_to"),
                &text_field(&fields, "amount"),
                document.payload.get("on_account") == Some(&Value::Bool(true)),
            )
            .await?;
            let receipt = sales::post_receipt(
                pool,
                scope.company_id,
                actor,
                &document.idempotency_key,
                sales::ReceiptInput {
                    vertical_id: session.vertical_id,
                    group_numbering: session.group_context,
                    organization_id,
                    receipt_date: text_field(&fields, "document_date"),
                    cash_account_id: lookup_account_id(
                        pool,
                        scope.company_id,
                        &text_field(&fields, "cash_account"),
                    )
                    .await?,
                    amount: text_field(&fields, "amount"),
                    reference: text_field(&fields, "reference"),
                    description: text_field(&fields, "description"),
                    allocations,
                    settlement_rate: nonempty(&text_field(&fields, "settlement_rate")),
                    settlement_rate_date: nonempty(&text_field(&fields, "settlement_rate_date")),
                    settlement_rate_source: nonempty(&text_field(
                        &fields,
                        "settlement_rate_source",
                    )),
                    settlement_rate_note: nonempty(&text_field(&fields, "settlement_rate_note")),
                    bank_fee: None,
                },
            )
            .await
            .map_err(ledger_error)?;
            bind_document_identity(
                pool,
                scope.company_id,
                session,
                &fields,
                "customer_receipt",
                receipt.id,
            )
            .await?;
            remember(
                pool,
                scope.company_id,
                session,
                document,
                "customer_receipt",
                receipt.id,
                None,
                "posted",
            )
            .await
        }
        "supplier_payments" => {
            let allocations = payment_allocations(
                pool,
                scope.company_id,
                organization_id,
                &text_field(&fields, "allocate_to"),
                &text_field(&fields, "amount"),
                document.payload.get("on_account") == Some(&Value::Bool(true)),
            )
            .await?;
            let payment = purchases::post_payment(
                pool,
                scope.company_id,
                actor,
                &document.idempotency_key,
                PaymentInput {
                    vertical_id: session.vertical_id,
                    organization_id,
                    payment_date: text_field(&fields, "document_date"),
                    cash_account_id: lookup_account_id(
                        pool,
                        scope.company_id,
                        &text_field(&fields, "cash_account"),
                    )
                    .await?,
                    amount: text_field(&fields, "amount"),
                    reference: text_field(&fields, "reference"),
                    description: text_field(&fields, "description"),
                    liability_role: "accounts_payable".to_owned(),
                    allocations,
                    settlement_rate: nonempty(&text_field(&fields, "settlement_rate")),
                    settlement_rate_date: nonempty(&text_field(&fields, "settlement_rate_date")),
                    settlement_rate_source: nonempty(&text_field(
                        &fields,
                        "settlement_rate_source",
                    )),
                    settlement_rate_note: nonempty(&text_field(&fields, "settlement_rate_note")),
                    bank_fee: None,
                },
            )
            .await
            .map_err(ledger_error)?;
            bind_document_identity(
                pool,
                scope.company_id,
                session,
                &fields,
                "supplier_payment",
                payment.id,
            )
            .await?;
            remember(
                pool,
                scope.company_id,
                session,
                document,
                "supplier_payment",
                payment.id,
                None,
                "posted",
            )
            .await
        }
        "party_openings" => {
            let raw = text_field(&fields, "opening_kind").to_ascii_lowercase();
            let kind = if raw.contains("receiv") {
                "receivable"
            } else if raw.contains("payab") {
                "payable"
            } else {
                return Err(ImportError::new(
                    422,
                    "opening_kind",
                    "Choose receivable or payable. The opening was not posted.",
                ));
            };
            let posted = purchases::post_party_opening(
                pool,
                scope.company_id,
                actor,
                &document.idempotency_key,
                organization_id,
                kind,
                &text_field(&fields, "document_date"),
                &text_field(&fields, "due_date"),
                &text_field(&fields, "amount"),
                &text_field(&fields, "reference"),
                &text_field(&fields, "description"),
                session.vertical_id,
            )
            .await
            .map_err(ledger_error)?;
            let id = posted
                .get("id")
                .and_then(Value::as_str)
                .and_then(|value| Uuid::parse_str(value).ok())
                .ok_or_else(unavailable)?;
            remember(
                pool,
                scope.company_id,
                session,
                document,
                "party_opening",
                id,
                None,
                "posted",
            )
            .await
        }
        _ => Err(ImportError::new(
            422,
            "import_type",
            "This import does not post.",
        )),
    }
}

async fn resolve_party(
    pool: &PgPool,
    scope: &Scope,
    actor: Uuid,
    session_token: &[u8],
    session: &Session,
    document: &StoredDocument,
    customer: bool,
) -> Result<Uuid, ImportError> {
    let fields = object(&document.payload, "fields");
    if document.payload.get("create_party") == Some(&Value::Bool(true)) {
        let name = text_field(&fields, "party_name");
        let key = format!("p{}", document.id.simple());
        let owning_cr = text_field(&fields, "owning_cr");
        let created = company_setup::create_organization(
            pool,
            scope.company_id,
            actor,
            session_token,
            scope,
            OrganizationInput {
                name: &name,
                is_customer: customer,
                is_supplier: !customer,
                billing_address: &text_field(&fields, "billing_address"),
                billing: None,
                shipping_same_as_billing: None,
                shipping: None,
                tax_identifier: "",
                phone: "",
                email: "",
                website: "",
                social_media: "",
                credit_limit: None,
                vertical_id: session.vertical_id,
                group_context: session.group_context,
                vertical_code: None,
                idempotency_key: Some(&key),
                duplicate_confirmed: document.payload.get("create_despite_match")
                    == Some(&Value::Bool(true)),
                owning_registration_id: registration_id(pool, scope.company_id, &owning_cr).await?,
                source_system: &session.source_system,
                external_id: &text_field(&fields, "party_external_id"),
            },
        )
        .await
        .map_err(ledger_error)?;
        return match created {
            company_setup::CreateParty::Created { organization, .. } => {
                remember_party_link(
                    pool,
                    scope.company_id,
                    session,
                    &fields,
                    customer,
                    organization.id,
                )
                .await?;
                Ok(organization.id)
            }
            company_setup::CreateParty::Matches(_) => Err(ImportError::new(
                422,
                "party_match",
                "The party was not created because a similar party exists. Approve it explicitly.",
            )),
            company_setup::CreateParty::Blocked(blocked) => Err(blocked_import(blocked)),
        };
    }
    let organization_id = find_party_id(
        pool,
        scope.company_id,
        session,
        &text_field(&fields, "party_external_id"),
        &text_field(&fields, "party_name"),
    )
    .await?;
    remember_party_link(
        pool,
        scope.company_id,
        session,
        &fields,
        customer,
        organization_id,
    )
    .await?;
    Ok(organization_id)
}

async fn receipt_allocations(
    pool: &PgPool,
    company_id: Uuid,
    organization_id: Uuid,
    reference: &str,
    amount: &str,
    on_account: bool,
) -> Result<Vec<sales::AllocationInput>, ImportError> {
    let parts = allocation_parts(reference, amount, on_account)?;
    let mut allocations = Vec::new();
    for (reference, part_amount) in parts {
        let rows = sqlx::query_scalar::<_, Uuid>(
            "SELECT id FROM sales_invoices
             WHERE company_id = $1 AND organization_id = $2 AND state = 'issued'
               AND (reference = $3 OR document_number = $3)",
        )
        .bind(company_id)
        .bind(organization_id)
        .bind(&reference)
        .fetch_all(pool)
        .await
        .map_err(|_| unavailable())?;
        match rows.as_slice() {
            [id] => allocations.push(sales::AllocationInput {
                invoice_id: *id,
                amount: part_amount,
                foreign_amount: None,
            }),
            [] => {
                return Err(ImportError::new(
                    422,
                    "allocation",
                    format!(
                        "No issued invoice matches {reference} for this customer. The receipt was not posted."
                    ),
                ));
            }
            _ => {
                return Err(ImportError::new(
                    422,
                    "allocation_ambiguous",
                    format!(
                        "More than one invoice matches {reference}. The receipt was not posted."
                    ),
                ));
            }
        }
    }
    Ok(allocations)
}

async fn payment_allocations(
    pool: &PgPool,
    company_id: Uuid,
    organization_id: Uuid,
    reference: &str,
    amount: &str,
    on_account: bool,
) -> Result<Vec<purchases::AllocationInput>, ImportError> {
    let parts = allocation_parts(reference, amount, on_account)?;
    let mut allocations = Vec::new();
    for (reference, part_amount) in parts {
        let rows = sqlx::query_scalar::<_, Uuid>(
            "SELECT id FROM supplier_bills
             WHERE company_id = $1 AND organization_id = $2 AND state = 'posted'
               AND (reference = $3 OR document_number = $3 OR supplier_document_number = $3)",
        )
        .bind(company_id)
        .bind(organization_id)
        .bind(&reference)
        .fetch_all(pool)
        .await
        .map_err(|_| unavailable())?;
        match rows.as_slice() {
            [id] => allocations.push(purchases::AllocationInput {
                target_id: *id,
                amount: part_amount,
                foreign_amount: None,
                target_kind: Some("supplier_bill".to_owned()),
            }),
            [] => {
                return Err(ImportError::new(
                    422,
                    "allocation",
                    format!(
                        "No posted bill matches {reference} for this supplier. The payment was not posted."
                    ),
                ));
            }
            _ => {
                return Err(ImportError::new(
                    422,
                    "allocation_ambiguous",
                    format!("More than one bill matches {reference}. The payment was not posted."),
                ));
            }
        }
    }
    Ok(allocations)
}

fn original_number(fields: &Map<String, Value>) -> String {
    let reference = text_field(fields, "reference");
    if reference.trim().is_empty() {
        text_field(fields, "document_key")
    } else {
        reference
    }
}

fn allocation_parts(
    reference: &str,
    amount: &str,
    on_account: bool,
) -> Result<Vec<(String, String)>, ImportError> {
    if reference.trim().is_empty() {
        if on_account {
            return Ok(Vec::new());
        }
        return Err(ImportError::new(
            422,
            "allocation",
            "Choose an existing document or mark the amount as on account. A Paid label is not a settlement.",
        ));
    }
    let mut parts = Vec::new();
    for part in reference
        .split(';')
        .map(str::trim)
        .filter(|part| !part.is_empty())
    {
        if let Some((reference, part_amount)) = part.split_once('=') {
            parts.push((
                reference.trim().to_owned(),
                Some(part_amount.trim().to_owned()),
            ));
        } else {
            parts.push((part.to_owned(), None));
        }
    }
    if parts.len() == 1 && parts[0].1.is_none() {
        return Ok(vec![(parts[0].0.clone(), amount.to_owned())]);
    }
    if parts.iter().any(|(_, part_amount)| part_amount.is_none()) {
        return Err(ImportError::new(
            422,
            "allocation",
            "Each document in a split payment needs its own amount, written as reference=amount and separated by semicolons.",
        ));
    }
    let mut total = Decimal::ZERO;
    let expected = Decimal::from_str_exact(amount)
        .map_err(|_| ImportError::new(422, "amount", "The receipt amount is not a BHD amount."))?;
    for (_, part_amount) in &parts {
        let part_amount =
            Decimal::from_str_exact(part_amount.as_deref().unwrap_or("")).map_err(|_| {
                ImportError::new(
                    422,
                    "allocation",
                    "An allocation amount is not a BHD amount. The difference was not dropped.",
                )
            })?;
        total += part_amount;
    }
    if total != expected {
        return Err(ImportError::new(
            422,
            "allocation",
            format!(
                "The allocations total {total} and the payment is {expected}. The difference was not dropped."
            ),
        ));
    }
    Ok(parts
        .into_iter()
        .map(|(reference, part_amount)| (reference, part_amount.unwrap_or_default()))
        .collect())
}

fn party_name_choices(name: &str) -> Vec<String> {
    let trimmed = name.trim();
    let mut choices = Vec::new();
    if trimmed.is_empty() {
        return choices;
    }
    choices.push(trimmed.to_owned());
    if let Some(open) = trimmed.rfind(" (") {
        if trimmed.ends_with(')') && open + 2 < trimmed.len() - 1 {
            let outside = trimmed[..open].trim();
            let inside = trimmed[open + 2..trimmed.len() - 1].trim();
            if !outside.is_empty()
                && !choices
                    .iter()
                    .any(|choice| choice.eq_ignore_ascii_case(outside))
            {
                choices.push(outside.to_owned());
            }
            if !inside.is_empty()
                && !choices
                    .iter()
                    .any(|choice| choice.eq_ignore_ascii_case(inside))
            {
                choices.push(inside.to_owned());
            }
        }
    }
    choices
}

enum PartyMatch {
    One { id: Uuid, name: String },
    None,
    Several,
}

async fn match_party(
    pool: &PgPool,
    company_id: Uuid,
    name: &str,
) -> Result<PartyMatch, ImportError> {
    let choices = party_name_choices(name);
    if choices.is_empty() {
        return Ok(PartyMatch::None);
    }
    let lowered: Vec<String> = choices.iter().map(|choice| choice.to_lowercase()).collect();
    let rows = sqlx::query_as::<_, (Uuid, String)>(
        "SELECT id, name FROM organizations
         WHERE company_id = $1 AND active AND lower(name) = ANY($2::text[])",
    )
    .bind(company_id)
    .bind(&lowered)
    .fetch_all(pool)
    .await
    .map_err(|_| unavailable())?;
    if let Some((id, matched)) = rows
        .iter()
        .find(|(_, matched)| matched.eq_ignore_ascii_case(name.trim()))
    {
        return Ok(PartyMatch::One {
            id: *id,
            name: matched.clone(),
        });
    }
    let mut ids = Vec::new();
    for (id, _) in &rows {
        if !ids.contains(id) {
            ids.push(*id);
        }
    }
    match ids.as_slice() {
        [id] => {
            let matched = rows
                .iter()
                .find(|(row_id, _)| row_id == id)
                .map(|(_, matched)| matched.clone())
                .unwrap_or_default();
            Ok(PartyMatch::One {
                id: *id,
                name: matched,
            })
        }
        [] => Ok(PartyMatch::None),
        _ => Ok(PartyMatch::Several),
    }
}

fn due_or_document_date(fields: &Map<String, Value>) -> String {
    let due = text_field(fields, "due_date");
    if due.is_empty() {
        text_field(fields, "document_date")
    } else {
        due
    }
}

fn line_text(line: &Map<String, Value>, fields: &Map<String, Value>) -> String {
    let own = text_field(line, "line_description");
    if !own.trim().is_empty() {
        return own;
    }
    let header = text_field(fields, "description");
    if !header.trim().is_empty() {
        return header;
    }
    "Sale".to_owned()
}

/// What a sales register says was already paid on this invoice, for the
/// staff note. None when the file has no payment columns or shows nothing paid.
fn file_payment(fields: &Map<String, Value>) -> Option<String> {
    let received = text_field(fields, "amount_received");
    let status = text_field(fields, "payment_status");
    let kind = text_field(fields, "payment_type");
    let amount = signed_money(received.trim());
    let paid_status = {
        let key = status.trim().to_ascii_lowercase();
        key == "paid" || key.starts_with("partial")
    };
    if !amount.is_some_and(|value| value > Decimal::ZERO) && !paid_status {
        return None;
    }
    let mut parts = Vec::new();
    match amount {
        Some(value) if value > Decimal::ZERO => {
            parts.push(format!("{} received", format_money(value)))
        }
        _ => parts.push("a payment".to_owned()),
    }
    if !kind.trim().is_empty() {
        parts.push(format!("by {}", kind.trim()));
    }
    if !status.trim().is_empty() {
        parts.push(format!("(status {})", status.trim()));
    }
    Some(parts.join(" "))
}

/// The existing party a row resolves to, by the rules `resolve_party` uses
/// when the draft is saved. None when the row creates a party or does not
/// resolve to exactly one; that row is blocked by its party issue anyway.
async fn resolved_party_id(
    pool: &PgPool,
    company_id: Uuid,
    session: &Session,
    document: &StoredDocument,
    fields: &Map<String, Value>,
) -> Result<Option<Uuid>, ImportError> {
    if document.payload.get("create_party") == Some(&Value::Bool(true)) {
        return Ok(None);
    }
    let external = text_field(fields, "party_external_id");
    let name = text_field(fields, "party_name");
    if external.trim().is_empty() && name.trim().is_empty() {
        return Ok(None);
    }
    match find_party_id(pool, company_id, session, &external, &name).await {
        Ok(id) => Ok(Some(id)),
        Err(error) if error.status >= 500 => Err(error),
        Err(_) => Ok(None),
    }
}

/// Registers such as Vyapar print a dash when an item has no unit. A dash
/// is the empty unit, not a unit name. Every other value is kept as written.
fn import_unit(value: &str) -> String {
    let trimmed = value.trim();
    if matches!(trimmed, "-" | "--" | "–" | "—") {
        String::new()
    } else {
        trimmed.to_owned()
    }
}

fn zero_quantity(value: &str) -> bool {
    read_amount(value, '.', ',').ok().is_some_and(|read| {
        Decimal::from_str_exact(&read.canonical)
            .ok()
            .is_some_and(|amount| amount.is_zero())
    })
}

async fn find_party_id(
    pool: &PgPool,
    company_id: Uuid,
    session: &Session,
    external: &str,
    name: &str,
) -> Result<Uuid, ImportError> {
    let source = session.source_system.as_str();
    for (kind, value) in [
        ("customers", external),
        ("suppliers", external),
        ("party_name", name.trim()),
    ] {
        if value.is_empty() {
            continue;
        }
        let looked = if kind == "party_name" {
            value.to_lowercase()
        } else {
            value.to_owned()
        };
        if let Some(hit) = find_external(pool, company_id, source, kind, &looked).await? {
            if hit.suppressed && !recover_removed(session) {
                return Err(ImportError::new(
                    422,
                    "import_recovery_required",
                    "This source ID was already imported and that draft was removed. Recover the import identity before importing it again.",
                ));
            }
            if !hit.suppressed {
                return Ok(hit.id);
            }
        }
    }
    match match_party(pool, company_id, name).await? {
        PartyMatch::One { id, .. } => Ok(id),
        PartyMatch::None => Err(ImportError::new(
            422,
            "party",
            "No party matches that name. Approve creating it, or correct the name. A guess was not used.",
        )),
        PartyMatch::Several => Err(ImportError::new(
            422,
            "party_ambiguous",
            "More than one party has that name. Use an external ID. The name was not used to choose one.",
        )),
    }
}

async fn invoice_lines(
    pool: &PgPool,
    company_id: Uuid,
    document: &StoredDocument,
) -> Result<Vec<LineInput>, ImportError> {
    let fields = object(&document.payload, "fields");
    let mut lines = Vec::new();
    for line in document
        .payload
        .get("lines")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
    {
        let Some(line) = line.as_object() else {
            continue;
        };
        if zero_quantity(&text_field(line, "quantity")) {
            continue;
        }
        let (tax_id, _, _) = lookup_tax(pool, company_id, &text_field(line, "tax_code"))
            .await?
            .ok_or_else(|| ImportError::new(422, "tax_code", "Choose an active tax code."))?;
        let account =
            lookup_account_id(pool, company_id, &text_field(line, "account_code")).await?;
        lines.push(LineInput {
            description: line_text(line, &fields),
            quantity: text_field(line, "quantity"),
            unit: import_unit(&text_field(line, "unit")),
            unit_price: text_field(line, "unit_price"),
            discount_kind: "amount".to_owned(),
            discount_value: {
                let discount = text_field(line, "discount");
                if discount.is_empty() {
                    "0.000".to_owned()
                } else {
                    discount
                }
            },
            tax_code_id: tax_id,
            revenue_account_id: Some(account),
        });
    }
    Ok(lines)
}

async fn purchase_lines(
    pool: &PgPool,
    company_id: Uuid,
    document: &StoredDocument,
) -> Result<Vec<PurchaseLineInput>, ImportError> {
    let mut lines = Vec::new();
    for line in document
        .payload
        .get("lines")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
    {
        let Some(line) = line.as_object() else {
            continue;
        };
        let (tax_id, rate, treatment) = lookup_tax(pool, company_id, &text_field(line, "tax_code"))
            .await?
            .ok_or_else(|| ImportError::new(422, "tax_code", "Choose an active tax code."))?;
        let account =
            lookup_account_id(pool, company_id, &text_field(line, "account_code")).await?;
        // "Yes" and "TRUE" from a spreadsheet mean the same as "yes". A blank
        // column follows a manual expense: standard-rated VAT on a code with an
        // input VAT account is recoverable. Any other answer keeps it in cost.
        let recoverable = match text_field(line, "recoverable")
            .trim()
            .to_ascii_lowercase()
            .as_str()
        {
            "yes" | "true" => true,
            "" => {
                treatment == "standard"
                    && rate > Decimal::ZERO
                    && tax_has_input_account(pool, company_id, tax_id).await?
            }
            _ => false,
        };
        let classification = {
            let value = text_field(line, "classification");
            if value.is_empty() {
                "expense".to_owned()
            } else {
                value
            }
        };
        lines.push(PurchaseLineInput {
            description: text_field(line, "line_description"),
            quantity: text_field(line, "quantity"),
            unit_price: text_field(line, "unit_price"),
            discount_kind: "amount".to_owned(),
            discount_value: {
                let discount = text_field(line, "discount");
                if discount.is_empty() {
                    "0.000".to_owned()
                } else {
                    discount
                }
            },
            tax_code_id: tax_id,
            account_id: Some(account),
            classification,
            recoverable,
        });
    }
    Ok(lines)
}

async fn tax_has_input_account(
    pool: &PgPool,
    company_id: Uuid,
    tax_id: Uuid,
) -> Result<bool, ImportError> {
    sqlx::query_scalar::<_, bool>(
        "SELECT input_account_id IS NOT NULL FROM tax_codes
         WHERE id = $1 AND company_id = $2",
    )
    .bind(tax_id)
    .bind(company_id)
    .fetch_optional(pool)
    .await
    .map(|found| found.unwrap_or(false))
    .map_err(|_| unavailable())
}

async fn listed_accounts(
    pool: &PgPool,
    company_id: Uuid,
) -> Result<Vec<crate::import_analyze::AccountListing>, ImportError> {
    let rows = sqlx::query_as::<_, (String, String, String, bool)>(
        "SELECT code, name, reporting_category, is_cash_equivalent
         FROM accounting_accounts
         WHERE company_id = $1 AND active
         ORDER BY code",
    )
    .bind(company_id)
    .fetch_all(pool)
    .await
    .map_err(|_| unavailable())?;
    Ok(rows
        .into_iter()
        .map(|row| crate::import_analyze::AccountListing {
            code: row.0,
            name: row.1,
            reporting_category: row.2,
            cash: row.3,
        })
        .collect())
}

async fn refill_expense_accounts(
    pool: &PgPool,
    company_id: Uuid,
    session_id: Uuid,
) -> Result<(), ImportError> {
    let accounts = listed_accounts(pool, company_id).await?;
    let rows = sqlx::query_as::<_, (Uuid, String)>(
        "SELECT id, payload::text FROM import_documents
         WHERE company_id = $1 AND session_id = $2 AND status <> 'committed'",
    )
    .bind(company_id)
    .bind(session_id)
    .fetch_all(pool)
    .await
    .map_err(|_| unavailable())?;
    let mut total = crate::import_analyze::AccountFill::default();
    for (id, payload_text) in rows {
        let mut payload: Value = serde_json::from_str(&payload_text).map_err(|_| unavailable())?;
        let mut fields = payload
            .get("fields")
            .and_then(Value::as_object)
            .cloned()
            .unwrap_or_default();
        let mut line_maps = payload
            .get("lines")
            .and_then(Value::as_array)
            .map(|lines| {
                lines
                    .iter()
                    .filter_map(|line| line.as_object().cloned())
                    .collect::<Vec<_>>()
            })
            .unwrap_or_default();
        let part =
            crate::import_analyze::fill_expense_accounts(&mut fields, &mut line_maps, &accounts);
        total.merge(&part);
        if !part.changed {
            continue;
        }
        if let Some(root) = payload.as_object_mut() {
            root.insert("fields".to_owned(), Value::Object(fields));
            root.insert(
                "lines".to_owned(),
                Value::Array(line_maps.into_iter().map(Value::Object).collect()),
            );
        }
        sqlx::query("UPDATE import_documents SET payload = $2::jsonb WHERE id = $1")
            .bind(id)
            .bind(payload.to_string())
            .execute(pool)
            .await
            .map_err(|_| unavailable())?;
    }
    let notes = crate::import_analyze::account_fill_notes(&total);
    if notes.is_empty() {
        return Ok(());
    }
    let summary_text = sqlx::query_scalar::<_, String>(
        "SELECT summary::text FROM import_sessions WHERE company_id = $1 AND id = $2",
    )
    .bind(company_id)
    .bind(session_id)
    .fetch_optional(pool)
    .await
    .map_err(|_| unavailable())?
    .unwrap_or_else(|| "{}".to_owned());
    let mut summary: Value = serde_json::from_str(&summary_text).unwrap_or_else(|_| json!({}));
    let analysis = summary.as_object_mut().map(|object| {
        object
            .entry("analysis".to_owned())
            .or_insert_with(|| json!({}))
    });
    if let Some(analysis) = analysis.and_then(Value::as_object_mut) {
        let list = analysis
            .entry("notes".to_owned())
            .or_insert_with(|| json!([]));
        if let Some(list) = list.as_array_mut() {
            for note in notes {
                if !list.iter().any(|item| item.as_str() == Some(note.as_str())) {
                    list.push(Value::String(note));
                }
            }
        }
    }
    sqlx::query("UPDATE import_sessions SET summary = $3::jsonb WHERE company_id = $1 AND id = $2")
        .bind(company_id)
        .bind(session_id)
        .bind(summary.to_string())
        .execute(pool)
        .await
        .map_err(|_| unavailable())?;
    Ok(())
}

async fn sole_expense_tax_code(
    pool: &PgPool,
    company_id: Uuid,
) -> Result<Option<(String, &'static str)>, ImportError> {
    let rows = sqlx::query_as::<_, (String, String, String)>(
        "SELECT code, treatment, rate::text FROM tax_codes WHERE company_id = $1 AND active ORDER BY code",
    )
    .bind(company_id)
    .fetch_all(pool)
    .await
    .map_err(|_| unavailable())?;
    let codes = rows
        .iter()
        .map(|row| (row.0.as_str(), row.1.as_str(), row.2.as_str()))
        .collect::<Vec<_>>();
    Ok(crate::import_analyze::sole_missing_tax(&codes)
        .map(|(code, reason)| (code.to_owned(), reason)))
}

async fn tax_code_for_percent(
    pool: &PgPool,
    company_id: Uuid,
    percent: &str,
) -> Result<Option<String>, ImportError> {
    let rows = sqlx::query_as::<_, (String, String, String)>(
        "SELECT code, treatment, rate::text FROM tax_codes WHERE company_id = $1 AND active",
    )
    .bind(company_id)
    .fetch_all(pool)
    .await
    .map_err(|_| unavailable())?;
    let codes = rows
        .iter()
        .map(|row| (row.0.as_str(), row.1.as_str(), row.2.as_str()))
        .collect::<Vec<_>>();
    Ok(crate::import_analyze::choose_tax_code(percent, &codes))
}

/// Every active tax code with this rate, for staff to choose from when the
/// rate alone does not decide the treatment.
async fn tax_codes_for_percent(
    pool: &PgPool,
    company_id: Uuid,
    percent: &str,
) -> Result<Vec<(String, String, String)>, ImportError> {
    let wanted = crate::import_analyze::normalize_percent(percent);
    let rows = sqlx::query_as::<_, (String, String, String, String)>(
        "SELECT code, name, treatment, rate::text FROM tax_codes
         WHERE company_id = $1 AND active ORDER BY code",
    )
    .bind(company_id)
    .fetch_all(pool)
    .await
    .map_err(|_| unavailable())?;
    Ok(rows
        .into_iter()
        .filter(|row| {
            !wanted.is_empty() && crate::import_analyze::normalize_percent(&row.3) == wanted
        })
        .map(|row| (row.0, row.1, row.2))
        .collect())
}

async fn default_account_code(
    pool: &PgPool,
    company_id: Uuid,
    import_type_id: &str,
) -> Result<Option<String>, ImportError> {
    // Bills and expenses share one rule: a blank account is the company's only
    // running-cost account, as on the purchase screens. A bill is not a direct
    // cost just because it arrived in a bill file.
    let category = match import_type_id {
        "customer_invoices" => "revenue",
        "supplier_bills" | "expenses" => "operating_expense",
        _ => return Ok(None),
    };
    let codes = sqlx::query_scalar::<_, String>(
        "SELECT code FROM accounting_accounts
         WHERE company_id = $1 AND active AND reporting_category = $2
         ORDER BY code",
    )
    .bind(company_id)
    .bind(category)
    .fetch_all(pool)
    .await
    .map_err(|_| unavailable())?;
    Ok(crate::import_analyze::choose_account(&codes))
}

async fn lookup_tax(
    pool: &PgPool,
    company_id: Uuid,
    code: &str,
) -> Result<Option<(Uuid, Decimal, String)>, ImportError> {
    if code.trim().is_empty() {
        return Ok(None);
    }
    let row = sqlx::query_as::<_, (Uuid, String, String)>(
        "SELECT id, rate::text, treatment FROM tax_codes
         WHERE company_id = $1 AND lower(code) = lower($2) AND active",
    )
    .bind(company_id)
    .bind(code.trim())
    .fetch_optional(pool)
    .await
    .map_err(|_| unavailable())?;
    Ok(row.and_then(|row| {
        Decimal::from_str_exact(&row.1)
            .ok()
            .map(|rate| (row.0, rate, row.2))
    }))
}

async fn lookup_account_id(
    pool: &PgPool,
    company_id: Uuid,
    code: &str,
) -> Result<Uuid, ImportError> {
    let rows = sqlx::query_scalar::<_, Uuid>(
        "SELECT id FROM accounting_accounts
         WHERE company_id = $1 AND active AND (lower(code) = lower($2) OR lower(name) = lower($2))",
    )
    .bind(company_id)
    .bind(code.trim())
    .fetch_all(pool)
    .await
    .map_err(|_| unavailable())?;
    match rows.as_slice() {
        [id] => Ok(*id),
        [] => Err(ImportError::new(
            422,
            "account",
            "That account code is not in this company.",
        )),
        _ => Err(ImportError::new(
            422,
            "account_ambiguous",
            "More than one account matches that name. Use the account code.",
        )),
    }
}

async fn document_is_posted(
    pool: &PgPool,
    company_id: Uuid,
    import_type_id: &str,
    id: Uuid,
) -> Result<bool, ImportError> {
    let sql = match import_type_id {
        "customer_invoices" => "SELECT state FROM sales_invoices WHERE company_id = $1 AND id = $2",
        "supplier_bills" => "SELECT state FROM supplier_bills WHERE company_id = $1 AND id = $2",
        _ => return Ok(false),
    };
    let state = sqlx::query_scalar::<_, String>(sql)
        .bind(company_id)
        .bind(id)
        .fetch_optional(pool)
        .await
        .map_err(|_| unavailable())?;
    Ok(state
        .as_deref()
        .is_some_and(|state| state != "draft" && state != "cancelled"))
}

async fn party_candidates(
    pool: &PgPool,
    company_id: Uuid,
    name: &str,
    tax: &str,
    phone: &str,
    email: &str,
) -> Result<Vec<(Uuid, String, String, String)>, ImportError> {
    sqlx::query_as(
        "SELECT id, name, tax_identifier, phone FROM organizations
         WHERE company_id = $1 AND (
            lower(name) = lower($2)
            OR ($3 <> '' AND tax_identifier = $3)
            OR ($4 <> '' AND phone = $4)
            OR ($5 <> '' AND lower(email) = lower($5))
         ) LIMIT 8",
    )
    .bind(company_id)
    .bind(name)
    .bind(tax)
    .bind(phone)
    .bind(email)
    .fetch_all(pool)
    .await
    .map_err(|_| unavailable())
}

#[derive(sqlx::FromRow)]
struct ExternalHit {
    id: Uuid,
    suppressed: bool,
}

async fn find_external(
    pool: &PgPool,
    company_id: Uuid,
    source: &str,
    record_type: &str,
    external: &str,
) -> Result<Option<ExternalHit>, ImportError> {
    if source.trim().is_empty() || external.trim().is_empty() {
        return Ok(None);
    }
    sqlx::query_as(
        "SELECT record_id AS id, suppressed FROM import_external_ids
         WHERE company_id = $1 AND source_system = $2 AND record_type = $3 AND external_id = $4",
    )
    .bind(company_id)
    .bind(source)
    .bind(record_type)
    .bind(external)
    .fetch_optional(pool)
    .await
    .map_err(|_| unavailable())
}

fn recover_removed(session: &Session) -> bool {
    session
        .options
        .get("recover_removed")
        .and_then(Value::as_bool)
        .unwrap_or(false)
}

async fn bind_external<'e>(
    pool: impl sqlx::PgExecutor<'e>,
    company_id: Uuid,
    session: &Session,
    record_type: &str,
    record_kind: &str,
    external: &str,
    record_id: Uuid,
) -> Result<(), ImportError> {
    if session.source_system.trim().is_empty() || external.trim().is_empty() {
        return Ok(());
    }
    sqlx::query(
        "INSERT INTO import_external_ids (company_id, source_system, record_type, external_id, record_kind, record_id, session_id)
         VALUES ($1, $2, $3, $4, $5, $6, $7)
         ON CONFLICT (company_id, source_system, record_type, external_id)
         DO UPDATE SET record_id = EXCLUDED.record_id, session_id = EXCLUDED.session_id,
                       record_kind = EXCLUDED.record_kind, suppressed = false, suppressed_reason = ''
         WHERE import_external_ids.suppressed",
    )
    .bind(company_id)
    .bind(&session.source_system)
    .bind(record_type)
    .bind(external)
    .bind(record_kind)
    .bind(record_id)
    .bind(session.id)
    .execute(pool)
    .await
    .map_err(|_| unavailable())?;
    Ok(())
}

async fn bind_document_identity<'e>(
    pool: impl sqlx::PgExecutor<'e>,
    company_id: Uuid,
    session: &Session,
    fields: &Map<String, Value>,
    record_kind: &str,
    record_id: Uuid,
) -> Result<(), ImportError> {
    let external = text_field(fields, "external_id");
    if external.is_empty() {
        return Ok(());
    }
    bind_external(
        pool,
        company_id,
        session,
        &session.import_type,
        record_kind,
        &external,
        record_id,
    )
    .await
}

async fn remember_party_link(
    pool: &PgPool,
    company_id: Uuid,
    session: &Session,
    fields: &Map<String, Value>,
    customer: bool,
    organization_id: Uuid,
) -> Result<(), ImportError> {
    let external = text_field(fields, "party_external_id");
    if !external.is_empty() {
        let record_type = if customer { "customers" } else { "suppliers" };
        bind_external(
            pool,
            company_id,
            session,
            record_type,
            "organization",
            &external,
            organization_id,
        )
        .await?;
    }
    let name = text_field(fields, "party_name");
    if !name.trim().is_empty() && name.chars().count() <= 80 {
        bind_external(
            pool,
            company_id,
            session,
            "party_name",
            "organization",
            &name.to_lowercase(),
            organization_id,
        )
        .await?;
    }
    Ok(())
}

async fn remember(
    pool: &PgPool,
    company_id: Uuid,
    session: &Session,
    document: &StoredDocument,
    record_kind: &str,
    record_id: Uuid,
    version: Option<i64>,
    action: &str,
) -> Result<(), ImportError> {
    let mut conn = pool.acquire().await.map_err(|_| unavailable())?;
    remember_on(
        &mut conn,
        company_id,
        session,
        document,
        record_kind,
        record_id,
        version,
        action,
    )
    .await
}

/// The outcome and the document's committed status, on the caller's
/// connection or transaction.
#[allow(clippy::too_many_arguments)]
async fn remember_on(
    conn: &mut sqlx::PgConnection,
    company_id: Uuid,
    session: &Session,
    document: &StoredDocument,
    record_kind: &str,
    record_id: Uuid,
    version: Option<i64>,
    action: &str,
) -> Result<(), ImportError> {
    sqlx::query(
        "INSERT INTO import_outcomes (company_id, session_id, document_id, action, record_kind, record_id, record_version)
         VALUES ($1, $2, $3, $4, $5, $6, $7)
         ON CONFLICT (session_id, document_id) DO NOTHING",
    )
    .bind(company_id)
    .bind(session.id)
    .bind(document.id)
    .bind(action)
    .bind(record_kind)
    .bind(record_id)
    .bind(version)
    .execute(&mut *conn)
    .await
    .map_err(|_| unavailable())?;
    sqlx::query("UPDATE import_documents SET status = 'committed', committed_kind = $2, committed_id = $3 WHERE id = $1")
        .bind(document.id)
        .bind(record_kind)
        .bind(record_id)
        .execute(&mut *conn)
        .await
        .map_err(|_| unavailable())?;
    Ok(())
}

async fn remove_imported_invoice(
    pool: &PgPool,
    company_id: Uuid,
    invoice_id: Uuid,
) -> Result<(), ImportError> {
    let state = sqlx::query_scalar::<_, String>(
        "SELECT state FROM sales_invoices WHERE company_id = $1 AND id = $2",
    )
    .bind(company_id)
    .bind(invoice_id)
    .fetch_optional(pool)
    .await
    .map_err(|_| unavailable())?;
    match state.as_deref() {
        None => Ok(()),
        Some("draft") => {
            sqlx::query(
                "DELETE FROM sales_invoice_lines
                 WHERE invoice_id = $2
                   AND EXISTS (
                     SELECT 1 FROM sales_invoices
                     WHERE company_id = $1 AND id = $2 AND state = 'draft'
                   )",
            )
            .bind(company_id)
            .bind(invoice_id)
            .execute(pool)
            .await
            .map_err(|_| unavailable())?;
            let deleted = sqlx::query(
                "DELETE FROM sales_invoices WHERE company_id = $1 AND id = $2 AND state = 'draft'",
            )
            .bind(company_id)
            .bind(invoice_id)
            .execute(pool)
            .await
            .map_err(|_| unavailable())?;
            if deleted.rows_affected() == 0 {
                return Err(ImportError::new(
                    409,
                    "stale_version",
                    "The invoice changed before it could be removed.",
                ));
            }
            let _ = sqlx::query(
                "UPDATE import_external_ids
                 SET suppressed = true, suppressed_reason = 'draft_removed'
                 WHERE company_id = $1 AND record_id = $2",
            )
            .bind(company_id)
            .bind(invoice_id)
            .execute(pool)
            .await;
            Ok(())
        }
        Some("issued") => Err(ImportError::new(
            422,
            "posted_record",
            "A posted invoice is not removed by reset. Use a credit note.",
        )),
        _ => Ok(()),
    }
}

async fn cancel_expense_draft(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    expense_id: Uuid,
    version: i64,
) -> Result<(), ImportError> {
    let updated = sqlx::query(
        "UPDATE direct_expenses SET state = 'cancelled', version = version + 1, updated_at = now()
         WHERE id = $1 AND company_id = $2 AND state = 'draft' AND version = $3",
    )
    .bind(expense_id)
    .bind(company_id)
    .bind(version)
    .execute(pool)
    .await
    .map_err(|_| unavailable())?;
    if updated.rows_affected() == 0 {
        return Err(ImportError::new(
            409,
            "stale_version",
            "The expense changed or is no longer a draft. It was not cancelled.",
        ));
    }
    audit(
        pool,
        actor,
        company_id,
        "direct_expense_cancelled",
        "import undo cancelled a draft expense",
    )
    .await
}

async fn undo_party(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    organization_id: Uuid,
) -> Result<(), ImportError> {
    let used = sqlx::query_scalar::<_, bool>(
        "SELECT EXISTS (
            SELECT 1 FROM sales_invoices WHERE organization_id = $1
            UNION ALL SELECT 1 FROM supplier_bills WHERE organization_id = $1
            UNION ALL SELECT 1 FROM direct_expenses WHERE organization_id = $1
            UNION ALL SELECT 1 FROM customer_receipts WHERE organization_id = $1
            UNION ALL SELECT 1 FROM supplier_payments WHERE organization_id = $1
            UNION ALL SELECT 1 FROM party_openings WHERE organization_id = $1
         )",
    )
    .bind(organization_id)
    .fetch_one(pool)
    .await
    .map_err(|_| unavailable())?;
    if used {
        return Err(ImportError::new(
            422,
            "party_in_use",
            "The imported party is used on a document, so it was not deactivated.",
        ));
    }
    company_setup::deactivate_organization(pool, company_id, actor, organization_id)
        .await
        .map_err(ledger_error)?;
    Ok(())
}

async fn load_session(
    pool: &PgPool,
    company_id: Uuid,
    session_id: Uuid,
) -> Result<Session, ImportError> {
    let row = sqlx::query_as::<_, (Uuid, Uuid, Option<Uuid>, bool, String, String, String, bool, Option<String>, String, String, bool, String, String, i64)>(
        "SELECT id, company_id, vertical_id, group_context, import_type, status, source_system, historical,
                cutoff_date::text, dataset_token, validated_token, reviews_accepted, options::text, summary::text, version
         FROM import_sessions WHERE company_id = $1 AND id = $2",
    )
    .bind(company_id)
    .bind(session_id)
    .fetch_optional(pool)
    .await
    .map_err(|_| unavailable())?
    .ok_or_else(not_found)?;
    Ok(Session {
        id: row.0,
        company_id: row.1,
        vertical_id: row.2,
        group_context: row.3,
        import_type: row.4,
        status: row.5,
        source_system: row.6,
        historical: row.7,
        cutoff_date: row.8,
        dataset_token: row.9,
        validated_token: row.10,
        reviews_accepted: row.11,
        options: serde_json::from_str(&row.12).unwrap_or(json!({})),
        summary: serde_json::from_str(&row.13).unwrap_or(json!({})),
        version: row.14,
    })
}

async fn included_sheets(
    pool: &PgPool,
    company_id: Uuid,
    session_id: Uuid,
) -> Result<Vec<(Sheet, bool, usize, usize, usize, bool)>, ImportError> {
    let rows = sqlx::query_as::<_, (String, String, String, bool, Option<i32>, Option<i32>, Option<i32>, bool, String)>(
        "SELECT name, kind, grid::text, included, header_row, data_start, data_end, include_hidden, COALESCE(notes::text, '[]')
         FROM import_sheets WHERE company_id = $1 AND session_id = $2 AND included ORDER BY position",
    )
    .bind(company_id)
    .bind(session_id)
    .fetch_all(pool)
    .await
    .map_err(|_| unavailable())?;
    let mut sheets = Vec::new();
    for row in rows {
        let source: Vec<SourceRow> = serde_json::from_str(&row.2).map_err(|_| unavailable())?;
        let notes: Vec<String> = serde_json::from_str(&row.8).unwrap_or_default();
        sheets.push((
            Sheet {
                name: row.0,
                kind: row.1,
                rows: source,
                notes,
            },
            row.3,
            row.4.unwrap_or(1) as usize,
            row.5.unwrap_or(2) as usize,
            row.6.unwrap_or(5_000) as usize,
            row.7,
        ));
    }
    Ok(sheets)
}

async fn included_headers(
    pool: &PgPool,
    company_id: Uuid,
    session_id: Uuid,
) -> Result<Vec<String>, ImportError> {
    let sheets = included_sheets(pool, company_id, session_id).await?;
    let Some((sheet, _, header, _, _, _)) = sheets.first() else {
        return Err(ImportError::new(
            422,
            "no_sheet",
            "Choose a worksheet or page first.",
        ));
    };
    Ok(import_parse::headers_of(sheet, *header))
}

async fn load_documents(
    pool: &PgPool,
    company_id: Uuid,
    session_id: Uuid,
) -> Result<Vec<StoredDocument>, ImportError> {
    let rows = sqlx::query_as::<_, (Uuid, String, String, String, Option<Uuid>, Option<i64>, Option<String>, String)>(
        "SELECT id, action, status, source_key, target_id, target_version, idempotency_key, payload::text
         FROM import_documents WHERE company_id = $1 AND session_id = $2 ORDER BY position",
    )
    .bind(company_id)
    .bind(session_id)
    .fetch_all(pool)
    .await
    .map_err(|_| unavailable())?;
    rows.into_iter()
        .map(|row| {
            Ok(StoredDocument {
                id: row.0,
                action: row.1,
                status: row.2,
                source_key: row.3,
                target_id: row.4,
                target_version: row.5,
                idempotency_key: row.6.unwrap_or_else(|| format!("i{}", row.0.simple())),
                payload: serde_json::from_str(&row.7).map_err(|_| unavailable())?,
            })
        })
        .collect()
}

async fn document_payload(
    pool: &PgPool,
    company_id: Uuid,
    session_id: Uuid,
    document_id: Uuid,
) -> Result<Map<String, Value>, ImportError> {
    let text = sqlx::query_scalar::<_, String>(
        "SELECT payload::text FROM import_documents WHERE company_id = $1 AND session_id = $2 AND id = $3",
    )
    .bind(company_id)
    .bind(session_id)
    .bind(document_id)
    .fetch_optional(pool)
    .await
    .map_err(|_| unavailable())?
    .ok_or_else(not_found)?;
    serde_json::from_str::<Value>(&text)
        .ok()
        .and_then(|value| value.as_object().cloned())
        .ok_or_else(unavailable)
}

async fn load_issues(
    pool: &PgPool,
    company_id: Uuid,
    session_id: Uuid,
) -> Result<Vec<Value>, ImportError> {
    let rows = sqlx::query_as::<_, (Option<Uuid>, String, Option<i32>, String, String, String, String, String, String)>(
        "SELECT document_id, sheet_name, source_row, field, original_value, severity, code, message, suggestion
         FROM import_issues WHERE company_id = $1 AND session_id = $2 ORDER BY severity, source_row NULLS LAST, id",
    )
    .bind(company_id)
    .bind(session_id)
    .fetch_all(pool)
    .await
    .map_err(|_| unavailable())?;
    let calculated = sqlx::query_as::<_, (Uuid, String)>(
        "SELECT id, calculated::text FROM import_documents WHERE company_id = $1 AND session_id = $2",
    )
    .bind(company_id)
    .bind(session_id)
    .fetch_all(pool)
    .await
    .map_err(|_| unavailable())?;
    let mut extras_by_document = BTreeMap::new();
    for (id, text) in calculated {
        if let Ok(value) = serde_json::from_str::<Value>(&text) {
            extras_by_document.insert(id, value);
        }
    }
    Ok(rows
        .into_iter()
        .map(|row| {
            let mut issue = json!({
                "document_id": row.0, "sheet_name": row.1, "source_row": row.2, "field": row.3,
                "original_value": row.4, "severity": row.5, "code": row.6, "message": row.7, "suggestion": row.8
            });
            if let Some(document_id) = row.0 {
                if let Some(extra) = extras_by_document
                    .get(&document_id)
                    .and_then(|value| value.get("issue_extras"))
                    .and_then(Value::as_array)
                    .and_then(|extras| {
                        extras.iter().find(|extra| {
                            extra["code"] == row.6
                                && extra["field"] == row.3
                                && extra["original"] == row.4
                        })
                    })
                {
                    if let Some(object) = issue.as_object_mut() {
                        for key in [
                            "candidates",
                            "duplicates",
                            "fragment",
                            "detail",
                            "source_total",
                            "calculated_total",
                            "difference",
                            "affected_lines",
                            "source_line",
                            "wrap_note",
                        ] {
                            if let Some(value) = extra.get(key) {
                                object.insert(key.to_owned(), value.clone());
                            }
                        }
                    }
                }
            }
            issue
        })
        .collect())
}

async fn write_issues(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    session_id: Uuid,
    document_id: Option<Uuid>,
    sheet: &str,
    source_key: &str,
    issues: &[import_parse::PreparedIssue],
) -> Result<(), ImportError> {
    for issue in issues {
        sqlx::query(
            "INSERT INTO import_issues (
                company_id, session_id, document_id, sheet_name, source_row, field, original_value, severity, code, message, suggestion
             ) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11)",
        )
        .bind(company_id)
        .bind(session_id)
        .bind(document_id)
        .bind(truncate(sheet, 120))
        .bind(issue.source_row)
        .bind(truncate(&issue.field, 80))
        .bind(truncate(&issue.original_value, 500))
        .bind(&issue.severity)
        .bind(truncate(&issue.code, 80))
        .bind(truncate(&issue.message, 500))
        .bind(truncate(&issue.suggestion, 500))
        .execute(&mut **tx)
        .await
        .map_err(|_| unavailable())?;
        let _ = source_key;
    }
    Ok(())
}

async fn invalidate(pool: &PgPool, company_id: Uuid, session_id: Uuid) -> Result<(), ImportError> {
    sqlx::query(
        "UPDATE import_sessions SET validated_token = '', version = version + 1, updated_at = now()
         WHERE company_id = $1 AND id = $2",
    )
    .bind(company_id)
    .bind(session_id)
    .execute(pool)
    .await
    .map_err(|_| unavailable())?;
    Ok(())
}

async fn set_progress(
    pool: &PgPool,
    company_id: Uuid,
    session_id: Uuid,
    done: i64,
    total: i64,
    stage: &str,
) -> Result<(), ImportError> {
    sqlx::query(
        "UPDATE import_sessions
         SET summary = jsonb_set(COALESCE(summary, '{}'::jsonb), '{progress}', $3::jsonb, true),
             updated_at = now()
         WHERE company_id = $1 AND id = $2",
    )
    .bind(company_id)
    .bind(session_id)
    .bind(json!({ "done": done, "total": total, "stage": stage }).to_string())
    .execute(pool)
    .await
    .map_err(|_| unavailable())?;
    Ok(())
}

pub async fn progress(
    pool: &PgPool,
    company_id: Uuid,
    session_id: Uuid,
) -> Result<Value, ImportError> {
    let row = sqlx::query_as::<_, (String, Option<String>)>(
        "SELECT status, (summary->'progress')::text
         FROM import_sessions WHERE company_id = $1 AND id = $2",
    )
    .bind(company_id)
    .bind(session_id)
    .fetch_optional(pool)
    .await
    .map_err(|_| unavailable())?
    .ok_or_else(not_found)?;
    let progress = row
        .1
        .as_deref()
        .and_then(|text| serde_json::from_str::<Value>(text).ok());
    Ok(json!({
        "status": row.0,
        "done": progress.as_ref().and_then(|item| item.get("done")).and_then(Value::as_i64).unwrap_or(0),
        "total": progress.as_ref().and_then(|item| item.get("total")).and_then(Value::as_i64).unwrap_or(0),
        "stage": progress.as_ref().and_then(|item| item.get("stage")).and_then(Value::as_str).unwrap_or(""),
    }))
}

async fn mark_status(
    pool: &PgPool,
    company_id: Uuid,
    session_id: Uuid,
    status: &str,
) -> Result<(), ImportError> {
    sqlx::query("UPDATE import_sessions SET status = $3, updated_at = now() WHERE company_id = $1 AND id = $2")
        .bind(company_id)
        .bind(session_id)
        .bind(status)
        .execute(pool)
        .await
        .map_err(|_| unavailable())?;
    Ok(())
}

async fn cancel_requested(
    pool: &PgPool,
    company_id: Uuid,
    session_id: Uuid,
) -> Result<bool, ImportError> {
    sqlx::query_scalar(
        "SELECT cancel_requested FROM import_sessions WHERE company_id = $1 AND id = $2",
    )
    .bind(company_id)
    .bind(session_id)
    .fetch_one(pool)
    .await
    .map_err(|_| unavailable())
}

async fn record_issue(
    pool: &PgPool,
    company_id: Uuid,
    session_id: Uuid,
    document: &StoredDocument,
    message: &str,
) -> Result<(), ImportError> {
    // The failure is filed against the document's first source row, so staff
    // see which row of the file was not saved.
    let row = document
        .payload
        .get("source_rows")
        .and_then(Value::as_array)
        .and_then(|rows| rows.first())
        .and_then(Value::as_i64)
        .map(|row| row as i32);
    sqlx::query(
        "INSERT INTO import_issues (company_id, session_id, document_id, sheet_name, source_row, severity, code, message)
         VALUES ($1, $2, $3, $4, $5, 'error', 'save_failed', $6)",
    )
    .bind(company_id)
    .bind(session_id)
    .bind(document.id)
    .bind(truncate(document.payload.get("sheet_name").and_then(Value::as_str).unwrap_or(""), 120))
    .bind(row)
    .bind(truncate(message, 500))
    .execute(pool)
    .await
    .map_err(|_| unavailable())?;
    sqlx::query("UPDATE import_documents SET status = 'conflict' WHERE id = $1")
        .bind(document.id)
        .execute(pool)
        .await
        .map_err(|_| unavailable())?;
    Ok(())
}

async fn audit(
    pool: &PgPool,
    actor: Uuid,
    company_id: Uuid,
    event: &str,
    detail: &str,
) -> Result<(), ImportError> {
    sqlx::query(
        "INSERT INTO security_audit_events (event_type, outcome, actor_user_id, company_id, detail)
         VALUES ($1, 'success', $2, $3, $4)",
    )
    .bind(event)
    .bind(actor)
    .bind(company_id)
    .bind(truncate(detail, 500))
    .execute(pool)
    .await
    .map_err(|_| unavailable())?;
    Ok(())
}

fn dataset_hash(session: &Session, mapping: &Value, documents: &[PreparedDocument]) -> String {
    let mut hasher = Sha256::new();
    hasher.update(session.id.as_bytes());
    hasher.update(mapping.to_string().as_bytes());
    for document in documents {
        hasher.update(document.source_key.as_bytes());
        hasher.update(
            serde_json::to_string(&document.fields)
                .unwrap_or_default()
                .as_bytes(),
        );
    }
    hasher
        .finalize()
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .take(64)
        .collect()
}

fn address_from(fields: &Map<String, Value>) -> Option<AddressDraft> {
    let draft = AddressDraft {
        building: text_field(fields, "building"),
        street: text_field(fields, "street"),
        block: text_field(fields, "block"),
        city: text_field(fields, "city"),
        country: text_field(fields, "country"),
        postal_code: text_field(fields, "postal_code"),
    };
    if draft.building.is_empty() && draft.street.is_empty() && draft.city.is_empty() {
        None
    } else {
        Some(draft)
    }
}

fn object(value: &Value, key: &str) -> Map<String, Value> {
    value
        .get(key)
        .and_then(Value::as_object)
        .cloned()
        .unwrap_or_default()
}

fn text_field(fields: &Map<String, Value>, key: &str) -> String {
    fields
        .get(key)
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim()
        .to_owned()
}

fn document_currency(fields: &Map<String, Value>) -> String {
    let code = text_field(fields, "currency_code");
    if code.is_empty() {
        text_field(fields, "currency")
    } else {
        code
    }
}

fn repeat_allowed(document: &StoredDocument) -> bool {
    document.action == "update"
        || document.payload.get("create_despite_match") == Some(&Value::Bool(true))
}

fn expense_identity_is_row_number(source_key: &str) -> bool {
    let Some(rest) = source_key.strip_prefix("row-") else {
        return false;
    };
    !rest.is_empty() && rest.chars().all(|character| character.is_ascii_digit())
}

#[derive(Debug, PartialEq, Eq)]
enum ExpenseDuplicate {
    Import,
    Skip,
}

/// A spreadsheet row number is not an expense. The same file checksum can skip
/// only the source key that was actually saved. An invoice number can skip a
/// saved expense. Another row in that file is not that expense.
fn expense_duplicate_decision(
    source_key: &str,
    invoice_number: &str,
    same_file_saved_this_key: bool,
    saved_invoice_number: bool,
) -> ExpenseDuplicate {
    if same_file_saved_this_key && !source_key.is_empty() {
        return ExpenseDuplicate::Skip;
    }
    if expense_identity_is_row_number(source_key) {
        return ExpenseDuplicate::Import;
    }
    let number = if invoice_number.trim().is_empty() {
        source_key
    } else {
        invoice_number.trim()
    };
    if number.is_empty() || expense_identity_is_row_number(number) {
        return ExpenseDuplicate::Import;
    }
    if saved_invoice_number {
        ExpenseDuplicate::Skip
    } else {
        ExpenseDuplicate::Import
    }
}

/// The import identity of an expense row: this source key in a file with the
/// same checksum, or the supplier invoice number. A match means the row is
/// already in the books. Unlike the approximate date-and-amount check, no flag
/// or edit lets the row be saved again.
async fn prior_saved_expense(
    conn: &mut sqlx::PgConnection,
    company_id: Uuid,
    session_id: Uuid,
    document: &StoredDocument,
) -> Result<Option<(String, Uuid)>, ImportError> {
    let fields = object(&document.payload, "fields");
    let number = original_number(&fields);
    let same_file =
        saved_from_same_file(conn, company_id, session_id, &document.source_key).await?;
    let invoice = if same_file.is_none()
        && !expense_identity_is_row_number(&document.source_key)
        && !number.trim().is_empty()
        && !expense_identity_is_row_number(number.trim())
    {
        saved_expense_number(conn, company_id, number.trim()).await?
    } else {
        None
    };
    if expense_duplicate_decision(
        &document.source_key,
        &number,
        same_file.is_some(),
        invoice.is_some(),
    ) == ExpenseDuplicate::Skip
    {
        Ok(same_file.or(invoice))
    } else {
        Ok(None)
    }
}

/// Serialises saves of one import identity (this file's source key, and the
/// supplier invoice number) until the transaction ends. A second session
/// saving the same row waits, then sees the first one's expense and outcome.
async fn lock_expense_identity(
    conn: &mut sqlx::PgConnection,
    company_id: Uuid,
    session_id: Uuid,
    document: &StoredDocument,
) -> Result<(), ImportError> {
    let checksum = sqlx::query_scalar::<_, String>(
        "SELECT sha256 FROM import_files WHERE company_id = $1 AND session_id = $2",
    )
    .bind(company_id)
    .bind(session_id)
    .fetch_optional(&mut *conn)
    .await
    .map_err(|_| unavailable())?;
    let number = original_number(&object(&document.payload, "fields"))
        .trim()
        .to_owned();
    let mut keys = Vec::new();
    if let Some(checksum) = checksum
        && !document.source_key.is_empty()
    {
        keys.push(format!(
            "import-expense-row:{company_id}:{checksum}:{}",
            document.source_key
        ));
    }
    if !number.is_empty() && !expense_identity_is_row_number(&number) {
        keys.push(format!("import-expense-number:{company_id}:{number}"));
    }
    // Always the same order, so two sessions cannot wait on each other.
    keys.sort();
    for key in keys {
        sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))")
            .bind(key)
            .execute(&mut *conn)
            .await
            .map_err(|_| unavailable())?;
    }
    Ok(())
}

/// An invoice number reduced to its letters and digits, for comparing a
/// spreadsheet number with one an earlier import stored. A spreadsheet row
/// number is not an invoice number.
fn comparable_invoice_number(number: &str) -> String {
    if expense_identity_is_row_number(number.trim()) {
        return String::new();
    }
    number
        .chars()
        .filter(char::is_ascii_alphanumeric)
        .map(|character| character.to_ascii_lowercase())
        .collect()
}

/// Vyapar rounds a report total by up to half a dinar, so the same expense can
/// be up to 0.500 apart between two exports.
const POSSIBLE_DUPLICATE_GAP: &str = "0.500";

/// A row with no shared identity (no invoice number, no saved key from this
/// file) is compared with expenses already in the books that came from
/// somewhere else, such as an earlier PDF import. The same date and an amount
/// within 0.500 do not prove it is the same expense, so the row is neither
/// skipped nor merged: it waits for a person to decide.
async fn possible_duplicate_issue(
    pool: &PgPool,
    company_id: Uuid,
    session_id: Uuid,
    fields: &Map<String, Value>,
    calculated: Option<&str>,
    issues: &mut Vec<(String, String, String, String, String, String)>,
    extras: &mut Vec<Value>,
) -> Result<(), ImportError> {
    let date = text_field(fields, "document_date");
    let amount = signed_money(&text_field(fields, "file_total"))
        .or_else(|| calculated.and_then(signed_money));
    let Some(amount) = amount else {
        return Ok(());
    };
    if date.is_empty() {
        return Ok(());
    }
    // Two clearly different supplier invoice numbers are two documents; see
    // `invoice_numbers_may_match` for the rule.
    let number = original_number(fields);
    let candidates = sqlx::query_as::<
        _,
        (
            Uuid,
            String,
            String,
            String,
            String,
            String,
            String,
            String,
            String,
        ),
    >(
        "SELECT e.id, COALESCE(e.document_number, ''), e.total::text, e.state,
                COALESCE(o.name, e.payee_name, ''), COALESCE(c.name, ''),
                e.expense_date::text, e.supplier_document_number, e.reference
         FROM direct_expenses e
         LEFT JOIN organizations o ON o.id = e.organization_id AND o.company_id = e.company_id
         LEFT JOIN expense_categories c ON c.id = e.category_id
         WHERE e.company_id = $1
           AND e.state <> 'cancelled'
           AND e.expense_date::text = $2
           AND abs(e.total - $3::numeric) <= $5::numeric
           AND NOT EXISTS (
             SELECT 1
             FROM import_outcomes outcome
             JOIN import_files earlier
               ON earlier.company_id = outcome.company_id AND earlier.session_id = outcome.session_id
             JOIN import_files current
               ON current.company_id = $1 AND current.session_id = $4 AND current.sha256 = earlier.sha256
             WHERE outcome.company_id = $1 AND outcome.record_id = e.id AND outcome.undone_at IS NULL
           )
         ORDER BY abs(e.total - $3::numeric), e.created_at, e.id",
    )
    .bind(company_id)
    .bind(&date)
    .bind(amount.to_string())
    .bind(session_id)
    .bind(POSSIBLE_DUPLICATE_GAP)
    .fetch_all(pool)
    .await
    .map_err(|_| unavailable())?;
    let rows = candidates
        .into_iter()
        .filter(|candidate| {
            invoice_numbers_may_match(&number, &[candidate.7.as_str(), candidate.8.as_str()])
        })
        .take(5)
        .collect::<Vec<_>>();
    if rows.is_empty() {
        return Ok(());
    }
    // The supplier's reference as the earlier import kept it; a spreadsheet
    // row number is not one.
    let reference = |supplier: &str, reference: &str| {
        [supplier, reference]
            .into_iter()
            .map(str::trim)
            .find(|value| !value.is_empty() && !expense_identity_is_row_number(value))
            .unwrap_or("")
            .to_owned()
    };
    let listed = rows
        .iter()
        .map(
            |(id, number, total, state, party, category, _, supplier, kept)| {
                let label = if number.is_empty() {
                    format!("{state} expense {id}")
                } else {
                    format!("{state} expense {number}")
                };
                let kept = reference(supplier, kept);
                let who = [party.as_str(), category.as_str(), kept.as_str()]
                    .into_iter()
                    .filter(|part| !part.trim().is_empty())
                    .collect::<Vec<_>>()
                    .join(", ");
                if who.is_empty() {
                    format!("{label} for {total}")
                } else {
                    format!("{label} for {total} ({who})")
                }
            },
        )
        .collect::<Vec<_>>()
        .join("; ");
    issues.push(err_tuple(
        "review",
        "possible_duplicate_expense",
        &format!(
            "This row may already be in the books: {listed}. The date and amount do not prove it is the same expense, so this row was held. Nothing was skipped or merged."
        ),
        "Leave it out if it is the same expense. Import it only if it is a different expense.",
        "document_date",
        &date,
    ));
    extras.push(json!({
        "code": "possible_duplicate_expense",
        "field": "document_date",
        "original": date,
        "duplicates": rows.iter().map(|(id, number, total, state, party, category, day, supplier, kept)| json!({
            "id": id,
            "number": number,
            "total": total,
            "state": state,
            "party": party,
            "category": category,
            "date": day,
            "reference": reference(supplier, kept),
        })).collect::<Vec<_>>(),
    }));
    Ok(())
}

/// Whether a row's supplier invoice number can be the same document as an
/// expense already in the books, for the approximate check only. Numbers are
/// compared by their letters and digits, ignoring case, spaces and
/// punctuation. They may match when they are equal, or when one ends with the
/// other and the extra leading part has no digit: an earlier import kept
/// "8356" for "INV 8356", or "HCAFMP7P-0010" for "INV NO=HCAFMP7P-0010".
/// "INV 8356" and "PO 8356", or "8356" and "18356", are different documents.
/// A row or an expense without a number (a spreadsheet row number is not one)
/// may match anything.
fn invoice_numbers_may_match(row: &str, kept: &[&str]) -> bool {
    let row = comparable_invoice_number(row);
    let kept = kept
        .iter()
        .map(|value| comparable_invoice_number(value))
        .filter(|value| !value.is_empty())
        .collect::<Vec<_>>();
    if row.is_empty() || kept.is_empty() {
        return true;
    }
    kept.iter().any(|kept| {
        let (long, short) = if kept.len() >= row.len() {
            (kept.as_str(), row.as_str())
        } else {
            (row.as_str(), kept.as_str())
        };
        long.strip_suffix(short)
            .is_some_and(|prefix| !prefix.chars().any(|character| character.is_ascii_digit()))
    })
}

async fn saved_from_same_file(
    conn: &mut sqlx::PgConnection,
    company_id: Uuid,
    session_id: Uuid,
    source_key: &str,
) -> Result<Option<(String, Uuid)>, ImportError> {
    if source_key.is_empty() {
        return Ok(None);
    }
    sqlx::query_as::<_, (String, Uuid)>(
        "SELECT o.record_kind, o.record_id
         FROM import_files current
         JOIN import_files prior
           ON prior.company_id = current.company_id
          AND prior.sha256 = current.sha256
          AND prior.session_id <> current.session_id
         JOIN import_documents prior_document
           ON prior_document.company_id = prior.company_id
          AND prior_document.session_id = prior.session_id
          AND prior_document.source_key = $3
         JOIN import_outcomes o
           ON o.company_id = prior_document.company_id
          AND o.session_id = prior_document.session_id
          AND o.document_id = prior_document.id
          AND o.undone_at IS NULL
          AND o.record_kind = 'direct_expense'
         JOIN direct_expenses expense
           ON expense.company_id = o.company_id
          AND expense.id = o.record_id
          AND expense.state <> 'cancelled'
         WHERE current.company_id = $1 AND current.session_id = $2
         LIMIT 1",
    )
    .bind(company_id)
    .bind(session_id)
    .bind(source_key)
    .fetch_optional(&mut *conn)
    .await
    .map_err(|_| unavailable())
}

async fn saved_expense_number(
    conn: &mut sqlx::PgConnection,
    company_id: Uuid,
    number: &str,
) -> Result<Option<(String, Uuid)>, ImportError> {
    if number.is_empty() || expense_identity_is_row_number(number) {
        return Ok(None);
    }
    sqlx::query_as::<_, (String, Uuid)>(
        "SELECT 'direct_expense'::text, id
         FROM direct_expenses
         WHERE company_id = $1
           AND state <> 'cancelled'
           AND (supplier_document_number = $2 OR reference = $2)
         LIMIT 1",
    )
    .bind(company_id)
    .bind(number)
    .fetch_optional(&mut *conn)
    .await
    .map_err(|_| unavailable())
}

async fn prior_committed_file(
    pool: &PgPool,
    company_id: Uuid,
    session_id: Uuid,
) -> Result<Option<(String, Uuid)>, ImportError> {
    sqlx::query_as::<_, (String, Uuid)>(
        "SELECT o.record_kind, o.record_id
         FROM import_files current
         JOIN import_files prior
           ON prior.company_id = current.company_id
          AND prior.sha256 = current.sha256
          AND prior.session_id <> current.session_id
         JOIN import_outcomes o
           ON o.company_id = prior.company_id
          AND o.session_id = prior.session_id
          AND o.undone_at IS NULL
         WHERE current.company_id = $1 AND current.session_id = $2
         LIMIT 1",
    )
    .bind(company_id)
    .bind(session_id)
    .fetch_optional(pool)
    .await
    .map_err(|_| unavailable())
}

fn currency_from_fields(
    fields: &serde_json::Map<String, Value>,
) -> crate::currencies::CurrencyInput {
    let code = document_currency(fields);
    crate::currencies::CurrencyInput {
        code: if code.is_empty() {
            "BHD".to_owned()
        } else {
            code
        },
        accounting_rate: nonempty(&text_field(fields, "accounting_rate")),
        vat_rate: nonempty(&text_field(fields, "vat_rate")),
        rate_date: nonempty(&text_field(fields, "rate_date")),
        rate_source: nonempty(&text_field(fields, "rate_source")),
        rate_note: nonempty(&text_field(fields, "rate_note")),
        supply_date: nonempty(&text_field(fields, "supply_date")),
        tax_point_date: nonempty(&text_field(fields, "tax_point_date")),
        settlement_rate: nonempty(&text_field(fields, "settlement_rate")),
        settlement_rate_date: nonempty(&text_field(fields, "settlement_rate_date")),
        settlement_rate_source: nonempty(&text_field(fields, "settlement_rate_source")),
        settlement_rate_note: nonempty(&text_field(fields, "settlement_rate_note")),
    }
}

fn nonempty(value: &str) -> Option<String> {
    if value.is_empty() {
        None
    } else {
        Some(value.to_owned())
    }
}

fn format_money(value: Decimal) -> String {
    let mut scaled = value;
    if scaled.scale() < 3 {
        scaled.rescale(3);
    }
    scaled.to_string()
}

fn truncate(value: &str, max: usize) -> String {
    value.chars().take(max).collect()
}

fn source_row_count(document: &StoredDocument) -> i64 {
    document
        .payload
        .get("source_rows")
        .and_then(Value::as_array)
        .map(|rows| rows.len() as i64)
        .filter(|count| *count > 0)
        .unwrap_or(1)
}

fn category_decision_error(error: crate::expense_import::DecisionError) -> ImportError {
    match error {
        crate::expense_import::DecisionError::Unavailable => unavailable(),
        crate::expense_import::DecisionError::Invalid(code, message) => {
            ImportError::new(422, code, message)
        }
        crate::expense_import::DecisionError::Forbidden(code, message) => {
            ImportError::new(403, code, message)
        }
    }
}

fn csv_cell(value: &str) -> String {
    let safe = sanitize_spreadsheet_text(value).replace('"', "\"\"");
    format!("\"{safe}\"")
}

async fn import_classification(
    pool: &PgPool,
    scope: &Scope,
    session: &Session,
    document: &StoredDocument,
) -> Result<crate::business_results::ImportTargets, ImportError> {
    let fields = object(&document.payload, "fields");
    let lines = document
        .payload
        .get("lines")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    crate::business_results::import_targets(
        pool,
        scope.company_id,
        &session.import_type,
        &text_field(&fields, "party_name"),
        &fields,
        &lines,
    )
    .await
    .map_err(|error| ImportError::new(422, error.code, error.message))
}

async fn classify_draft(
    pool: &PgPool,
    scope: &Scope,
    actor: Uuid,
    session: &Session,
    document: &StoredDocument,
    kind: &str,
    document_id: Uuid,
) -> Result<(), ImportError> {
    let targets = import_classification(pool, scope, session, document).await?;
    crate::business_results::apply_import_targets(
        pool,
        scope.company_id,
        actor,
        kind,
        document_id,
        &targets,
    )
    .await
    .map_err(|error| ImportError::new(422, error.code, error.message))
}

fn err_tuple(
    severity: &str,
    code: &str,
    message: &str,
    suggestion: &str,
    field: &str,
    original: &str,
) -> (String, String, String, String, String, String) {
    (
        severity.to_owned(),
        code.to_owned(),
        message.to_owned(),
        suggestion.to_owned(),
        field.to_owned(),
        original.to_owned(),
    )
}

fn parse_error(error: import_parse::ParseFailure) -> ImportError {
    ImportError::new(422, error.code, error.message)
}

async fn registration_id(
    pool: &PgPool,
    company_id: Uuid,
    number: &str,
) -> Result<Option<Uuid>, ImportError> {
    let number = number.trim();
    if number.is_empty() {
        return Ok(None);
    }
    let id = sqlx::query_scalar::<_, Uuid>(
        "SELECT id FROM company_registrations WHERE company_id = $1 AND cr_number = $2",
    )
    .bind(company_id)
    .bind(number)
    .fetch_optional(pool)
    .await
    .map_err(|_| unavailable())?;
    id.ok_or_else(|| {
        ImportError::new(
            422,
            "owning_cr_unknown",
            "That Zoom commercial registration was not found. The customer's own company number was not used in its place.",
        )
    })
    .map(Some)
}

fn blocked_import(blocked: crate::contacts::OwnershipBlock) -> ImportError {
    ImportError::new(blocked.http_status, blocked.code, blocked.message)
}

fn ledger_error(error: LedgerError) -> ImportError {
    match error {
        LedgerError::NotFound => ImportError::new(
            409,
            "stale_version",
            "The record changed or is no longer a draft. It was not overwritten.",
        ),
        LedgerError::Unavailable => unavailable(),
        LedgerError::Validation(code, message) | LedgerError::Conflict(code, message) => {
            ImportError::new(422, code, message)
        }
        LedgerError::Field { code, message, .. } => ImportError::new(422, code, message),
    }
}

fn access_error(error: crate::access::AccessError) -> ImportError {
    ImportError::new(403, error.code(), error.message())
}

#[allow(dead_code)]
fn _kind(kind: CellKind) -> CellKind {
    kind
}

#[allow(dead_code)]
fn _map() -> BTreeMap<String, String> {
    BTreeMap::new()
}

#[cfg(test)]
mod party_name_tests {
    use super::party_name_choices;

    #[test]
    fn a_name_in_parentheses_is_checked_as_its_own_exact_name() {
        let choices = party_name_choices("Random Solutions WLL (BRAIN O BRAIN W.L.L)");
        assert_eq!(
            choices,
            vec![
                "Random Solutions WLL (BRAIN O BRAIN W.L.L)".to_owned(),
                "Random Solutions WLL".to_owned(),
                "BRAIN O BRAIN W.L.L".to_owned(),
            ]
        );
    }
}

#[cfg(test)]
mod expense_line_tests {
    use super::{
        comparable_invoice_number, follow_corrected_total, invoice_numbers_may_match,
        saved_line_differs,
    };
    use rust_decimal::Decimal;
    use serde_json::{Value, json};

    fn palace_line() -> Value {
        json!({
            "line_description": "PALACE",
            "quantity": "3.000",
            "unit_price": "17.000",
            "tax_code": "VAT10",
            "tax_amount": "5.1",
            "line_amount": "56.1",
            "discount": "0.000"
        })
    }

    /// The reported defect: choosing the supplier on PALACE 21632 turned
    /// 3 x 17.000 into 3 x 56.100 = 185.130.
    #[test]
    fn choosing_a_party_leaves_the_source_line_alone() {
        let mut lines = vec![palace_line()];
        follow_corrected_total(&mut lines, Some("56.100"), Some("56.100"));
        assert_eq!(lines, vec![palace_line()]);
        follow_corrected_total(&mut lines, Some("56.100"), None);
        assert_eq!(lines, vec![palace_line()]);
    }

    #[test]
    fn a_corrected_total_does_not_rewrite_a_priced_line() {
        let mut lines = vec![palace_line()];
        follow_corrected_total(&mut lines, Some("56.100"), Some("60.000"));
        assert_eq!(lines, vec![palace_line()]);
        let mut two = vec![
            json!({"quantity": "1", "unit_price": "2.000"}),
            json!({"quantity": "1", "unit_price": "3.000"}),
        ];
        let before = two.clone();
        follow_corrected_total(&mut two, Some("5.000"), Some("6.000"));
        assert_eq!(two, before);
    }

    #[test]
    fn a_line_made_from_the_total_follows_a_corrected_total() {
        let mut lines = vec![json!({
            "line_description": "Expense",
            "quantity": "1",
            "unit_price": "660.000",
            "tax_code": "NOTAX"
        })];
        follow_corrected_total(&mut lines, Some("660"), Some("650.000"));
        assert_eq!(lines[0]["unit_price"], "650.000");
        assert_eq!(lines[0]["quantity"], "1");
        let mut blank = vec![json!({"unit_price": "4.000"})];
        follow_corrected_total(&mut blank, Some("4.000"), Some("5.000"));
        assert_eq!(blank[0]["unit_price"], "5.000");
        assert_eq!(blank[0]["quantity"], "1");
    }

    #[test]
    fn invoice_numbers_compare_by_letters_and_digits_only() {
        assert_eq!(comparable_invoice_number("INV 8356"), "inv8356");
        assert_eq!(
            comparable_invoice_number("INV NO=HCAFMP7P-0010"),
            "invnohcafmp7p0010"
        );
        assert_eq!(comparable_invoice_number("NO=HCAFMP7P-"), "nohcafmp7p");
        assert_eq!(comparable_invoice_number("row-22"), "");
        assert_eq!(comparable_invoice_number("  "), "");
    }

    /// The possible-duplicate hold compares supplier references this way.
    #[test]
    fn a_reshaped_reference_may_match_and_the_same_digits_alone_do_not() {
        // The same document kept in another shape: held for review.
        assert!(invoice_numbers_may_match("INV 8356", &["8356", "8356"]));
        assert!(invoice_numbers_may_match("8356", &["INV 8356", ""]));
        assert!(invoice_numbers_may_match("INV-8356", &["inv 8356", ""]));
        assert!(invoice_numbers_may_match(
            "INV NO=HCAFMP7P-0010",
            &["HCAFMP7P-0010", ""]
        ));
        // The same digits in two different references: not held.
        assert!(!invoice_numbers_may_match(
            "INV 8356",
            &["PO 8356", "PO 8356"]
        ));
        assert!(!invoice_numbers_may_match("8356", &["18356", ""]));
        assert!(!invoice_numbers_may_match("8356", &["83561", ""]));
        assert!(!invoice_numbers_may_match("INV 8356", &["INV 9999", ""]));
        // No number on either side: only the date and amount are left.
        assert!(invoice_numbers_may_match("", &["INV 8356", ""]));
        assert!(invoice_numbers_may_match("row-12", &["INV 8356", ""]));
        assert!(invoice_numbers_may_match("INV 8356", &["row-7", "row-7"]));
        assert!(invoice_numbers_may_match("INV 8356", &["", ""]));
    }

    #[test]
    fn a_saved_line_that_is_not_the_source_amount_is_caught() {
        let ten = Decimal::from(10);
        let money = |text: &str| Decimal::from_str_exact(text).unwrap();
        assert!(saved_line_differs(
            money("56.1"),
            money("185.130"),
            money("3"),
            ten
        ));
        assert!(saved_line_differs(
            money("18.04"),
            money("813.604"),
            money("41"),
            ten
        ));
        assert!(!saved_line_differs(
            money("56.1"),
            money("56.100"),
            money("3"),
            ten
        ));
        // Vyapar printed 3.690 for 3.355 + 10% VAT; the books round to 3.691.
        assert!(!saved_line_differs(
            money("3.690"),
            money("3.691"),
            Decimal::ONE,
            ten
        ));
        assert!(!saved_line_differs(
            money("17.6"),
            money("17.600"),
            money("320"),
            ten
        ));
    }
}

#[cfg(test)]
mod expense_duplicate_tests {
    use super::{ExpenseDuplicate, expense_duplicate_decision, expense_identity_is_row_number};

    #[test]
    fn expense_duplicate_row_number_does_not_block_another_row() {
        assert!(expense_identity_is_row_number("row-197"));
        assert!(expense_identity_is_row_number("row-52"));
        assert!(!expense_identity_is_row_number("26/DCM/002871"));
        assert!(!expense_identity_is_row_number("319"));
        assert!(!expense_identity_is_row_number("inv-3632"));
        assert!(!expense_identity_is_row_number("row-"));
        assert!(!expense_identity_is_row_number("row-197a"));

        assert_eq!(
            expense_duplicate_decision("row-197", "", false, false),
            ExpenseDuplicate::Import
        );
        assert_eq!(
            expense_duplicate_decision("row-5", "", true, false),
            ExpenseDuplicate::Skip
        );
        assert_eq!(
            expense_duplicate_decision("26/DCM/002871", "26/DCM/002871", false, true),
            ExpenseDuplicate::Skip
        );
        assert_eq!(
            expense_duplicate_decision("26/DCM/002871", "26/DCM/002871", true, true),
            ExpenseDuplicate::Skip
        );
        assert_eq!(
            expense_duplicate_decision("row-197", "", false, true),
            ExpenseDuplicate::Import
        );
        assert_eq!(
            expense_duplicate_decision("row-52", "", false, false),
            ExpenseDuplicate::Import
        );
        assert_eq!(
            expense_duplicate_decision("row-52", "", true, false),
            ExpenseDuplicate::Skip
        );
    }
}
