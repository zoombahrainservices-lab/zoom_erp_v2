//! Local file reading for Import Centre.
//!
//! Spreadsheet formulas are never calculated. External links are never opened.
//! Macros and embedded scripts are ignored. OCR runs only when Tesseract is
//! installed on this computer.

use std::io::{Cursor, Read};
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

use encoding_rs::{Encoding, UTF_8, WINDOWS_1256};
use flate2::read::ZlibDecoder;
use image::{ImageFormat, ImageReader, Limits};
use rust_decimal::Decimal;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use uuid::Uuid;
use zip::ZipArchive;

pub const MAX_UPLOAD_BYTES: usize = 20 * 1024 * 1024;
pub const MAX_ROWS: usize = 5_000;
pub const MAX_COLUMNS: usize = 40;
pub const MAX_PAGES: usize = 30;
pub const MAX_UNCOMPRESSED: u64 = 40 * 1024 * 1024;
pub const OCR_SETUP: &str = "Install Tesseract OCR 5 and put tesseract.exe on PATH. Arabic pages also need the ara traineddata file beside Tesseract. Zoom reads the image on this computer and does not send it anywhere.";
const SCAN_SETUP: &str = "Install Poppler and put pdftoppm.exe on PATH, and install Tesseract as well. A scanned PDF is turned into page images on this computer. A digital PDF that already contains text does not need Poppler.";

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParseFailure {
    pub code: &'static str,
    pub message: String,
}

impl ParseFailure {
    pub(crate) fn new(code: &'static str, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
        }
    }
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "snake_case")]
pub enum CellKind {
    #[default]
    Text,
    Number,
    Date,
    Formula,
    Bool,
    Empty,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct Cell {
    pub value: String,
    pub kind: CellKind,
}

pub(crate) fn without_nulls(value: &str) -> String {
    if !value.contains('\0') {
        return value.to_owned();
    }
    value
        .chars()
        .filter(|character| *character != '\0')
        .collect()
}

impl Cell {
    fn text(value: impl Into<String>) -> Self {
        let value = without_nulls(&value.into());
        let kind = if value.is_empty() {
            CellKind::Empty
        } else {
            CellKind::Text
        };
        Self { value, kind }
    }

    fn empty() -> Self {
        Self {
            value: String::new(),
            kind: CellKind::Empty,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SourceRow {
    pub number: usize,
    pub hidden: bool,
    pub cells: Vec<Cell>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct Sheet {
    pub name: String,
    pub kind: String,
    pub rows: Vec<SourceRow>,
    pub notes: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ParsedFile {
    pub format: String,
    pub sheets: Vec<Sheet>,
    pub warnings: Vec<String>,
    pub attachment_only: bool,
    pub attachment_reason: String,
}

#[derive(Debug, Clone)]
pub struct ParseOptions {
    pub encoding: String,
    pub separator: String,
    pub pages: Vec<usize>,
}

impl Default for ParseOptions {
    fn default() -> Self {
        Self {
            encoding: "auto".to_owned(),
            separator: "auto".to_owned(),
            pages: Vec::new(),
        }
    }
}

#[derive(Debug, Clone, Serialize)]
pub struct Capability {
    pub id: &'static str,
    pub label: &'static str,
    pub available: bool,
    pub detail: String,
}

#[derive(Debug, Clone, Copy, Serialize)]
pub struct ImportType {
    pub id: &'static str,
    pub label: &'static str,
    pub posts_immediately: bool,
    pub saves_draft: bool,
    pub note: &'static str,
}

pub const IMPORT_TYPES: &[ImportType] = &[
    ImportType {
        id: "detected_documents",
        label: "Auto-detect files",
        posts_immediately: false,
        saves_draft: true,
        note: "Reads invoices and bills dropped together. A sale is recognized when a Zoom company issued it. A purchase is recognized when a Zoom company received it. Nothing is posted.",
    },
    ImportType {
        id: "customers",
        label: "Customers",
        posts_immediately: false,
        saves_draft: false,
        note: "Creates or updates a customer. No journal is posted.",
    },
    ImportType {
        id: "suppliers",
        label: "Suppliers",
        posts_immediately: false,
        saves_draft: false,
        note: "Creates or updates a supplier. No journal is posted.",
    },
    ImportType {
        id: "customer_invoices",
        label: "Customer invoices",
        posts_immediately: false,
        saves_draft: true,
        note: "Saves draft invoices. It does not issue them or post a journal.",
    },
    ImportType {
        id: "supplier_bills",
        label: "Supplier bills",
        posts_immediately: false,
        saves_draft: true,
        note: "Saves draft bills. It does not post them.",
    },
    ImportType {
        id: "expenses",
        label: "Expenses",
        posts_immediately: false,
        saves_draft: true,
        note: "Saves draft expenses. It does not post them.",
    },
    ImportType {
        id: "customer_receipts",
        label: "Customer receipts",
        posts_immediately: true,
        saves_draft: false,
        note: "A receipt is not a draft. Confirming the review does not post it. Post imported records posts it through the normal receipt function.",
    },
    ImportType {
        id: "supplier_payments",
        label: "Supplier payments",
        posts_immediately: true,
        saves_draft: false,
        note: "A supplier payment is not a draft. Confirming the review does not post it. Post imported records posts it through the normal payment function.",
    },
    ImportType {
        id: "assets",
        label: "Assets",
        posts_immediately: false,
        saves_draft: false,
        note: "Creates or keeps an asset register row. It does not post a journal or capitalize the asset.",
    },
    ImportType {
        id: "party_openings",
        label: "Party opening balances",
        posts_immediately: true,
        saves_draft: false,
        note: "A party opening posts when you use Post imported records. It is not a draft, and it is not an account-level opening.",
    },
    ImportType {
        id: "staff_records",
        label: "Staff records",
        posts_immediately: false,
        saves_draft: false,
        note: "Creates or keeps a staff record. It does not create a login and it does not post a journal.",
    },
    ImportType {
        id: "company_documents",
        label: "Documents and certificates",
        posts_immediately: false,
        saves_draft: false,
        note: "Stages a document for review. It does not confirm the file or post a journal.",
    },
];

pub fn import_type(id: &str) -> Option<&'static ImportType> {
    IMPORT_TYPES.iter().find(|kind| kind.id == id)
}

pub fn capabilities() -> Vec<Capability> {
    let tesseract = command_ok("tesseract", &["--version"]);
    let poppler = command_ok("pdftoppm", &["-v"]) || command_ok("pdftoppm", &["-h"]);
    vec![
        Capability {
            id: "csv",
            label: "CSV",
            available: true,
            detail: "Comma, semicolon, tab, or pipe. UTF-8, UTF-16, or Windows-1256. The separator and encoding are confirmed before rows are read.".to_owned(),
        },
        Capability {
            id: "xlsx",
            label: "Excel workbook",
            available: true,
            detail: "XLSX values are read locally. Formulas are not calculated. A formula without a stored result must be saved as values only. Macros are not run.".to_owned(),
        },
        Capability {
            id: "pdf_text",
            label: "Digital PDF",
            available: true,
            detail: "Text and simple tables are read from an unencrypted PDF on this computer. Pages you do not select are ignored. A PDF whose text cannot be read is flagged, not guessed.".to_owned(),
        },
        Capability {
            id: "docx",
            label: "Word document",
            available: true,
            detail: "Tables and paragraphs are read locally. A Word file with no readable text can be stored as an attachment and is not turned into records.".to_owned(),
        },
        Capability {
            id: "image",
            label: "JPEG and PNG",
            available: true,
            detail: "The image is checked locally. Text is read only when Tesseract is installed.".to_owned(),
        },
        Capability {
            id: "ocr",
            label: "OCR",
            available: tesseract,
            detail: if tesseract {
                "Tesseract is available on this computer. Low-confidence words are flagged for review.".to_owned()
            } else {
                OCR_SETUP.to_owned()
            },
        },
        Capability {
            id: "scanned_pdf",
            label: "Scanned PDF",
            available: tesseract && poppler,
            detail: if tesseract && poppler {
                "Poppler and Tesseract are available. Selected scanned pages can be read on this computer.".to_owned()
            } else if !poppler {
                SCAN_SETUP.to_owned()
            } else {
                OCR_SETUP.to_owned()
            },
        },
    ]
}

pub fn sha256_hex(bytes: &[u8]) -> String {
    let mut hasher = Sha256::new();
    hasher.update(bytes);
    hasher
        .finalize()
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect()
}

pub fn display_name(name: &str) -> Result<String, ParseFailure> {
    let base = name
        .rsplit(['/', '\\'])
        .next()
        .unwrap_or(name)
        .trim()
        .trim_matches('"');
    if base.is_empty()
        || base == "."
        || base == ".."
        || base.contains([':', '*', '?', '<', '>', '|'])
        || base.chars().count() > 180
    {
        return Err(ParseFailure::new(
            "file_name",
            "Use a file name such as customers.csv, without a folder.",
        ));
    }
    Ok(base.to_owned())
}

pub fn extension_of(name: &str) -> String {
    name.rsplit_once('.')
        .map(|(_, extension)| extension.to_ascii_lowercase())
        .unwrap_or_default()
}

pub fn stored_without_extraction(name: &str, bytes: &[u8]) -> Result<ParsedFile, ParseFailure> {
    display_name(name)?;
    if bytes.is_empty() {
        return Err(ParseFailure::new(
            "empty_file",
            "The file is empty. Choose the exported file again.",
        ));
    }
    if bytes.len() > MAX_UPLOAD_BYTES {
        return Err(ParseFailure::new(
            "file_too_large",
            "The file is larger than 20 MB. Split it and import each part.",
        ));
    }
    if is_program(bytes) {
        return Err(ParseFailure::new(
            "unsupported_file",
            "This file is a program. Upload the document or spreadsheet. The program was not opened.",
        ));
    }
    let extension = extension_of(name);
    let sniffed = sniff_upload(bytes);
    let format = match extension.as_str() {
        "csv" | "txt" | "tsv" => "csv",
        "jpg" | "jpeg" => "jpeg",
        "xlsx" | "pdf" | "png" | "docx" => extension.as_str(),
        _ => match sniffed {
            "csv" | "xlsx" | "pdf" | "jpeg" | "png" | "docx" => sniffed,
            _ => "file",
        },
    };
    Ok(attachment_only(
        format,
        "The file was stored. Text was not extracted. No records were created.",
    ))
}

pub fn parse_upload(
    name: &str,
    bytes: &[u8],
    options: &ParseOptions,
) -> Result<ParsedFile, ParseFailure> {
    if bytes.is_empty() {
        return Err(ParseFailure::new(
            "empty_file",
            "The file is empty. Choose the exported file again.",
        ));
    }
    if bytes.len() > MAX_UPLOAD_BYTES {
        return Err(ParseFailure::new(
            "file_too_large",
            "The file is larger than 20 MB. Split it and import each part.",
        ));
    }
    let extension = extension_of(name);
    let kind = match extension.as_str() {
        "csv" | "txt" | "tsv" => "csv",
        "xlsx" => "xlsx",
        "pdf" => "pdf",
        "jpg" | "jpeg" => "jpeg",
        "png" => "png",
        "docx" => "docx",
        _ => sniff_upload(bytes),
    };
    match kind {
        "csv" => parse_csv(bytes, options),
        "xlsx" => parse_xlsx(bytes),
        "pdf" => parse_pdf(bytes, &options.pages),
        "jpeg" => parse_image(bytes, ImageFormat::Jpeg, "jpeg"),
        "png" => parse_image(bytes, ImageFormat::Png, "png"),
        "docx" => parse_docx(bytes),
        "program" => Err(ParseFailure::new(
            "unsupported_file",
            "This file is a program. Upload the document or spreadsheet. The program was not opened.",
        )),
        _ => Ok(attachment_only(
            "file",
            "The file was stored. Zoom could not read rows or text from this format, so no records were created.",
        )),
    }
}

fn sniff_upload(bytes: &[u8]) -> &'static str {
    if is_program(bytes) {
        return "program";
    }
    if bytes.starts_with(b"%PDF") {
        return "pdf";
    }
    if bytes.starts_with(&[0xFF, 0xD8, 0xFF]) {
        return "jpeg";
    }
    if bytes.starts_with(b"\x89PNG\r\n\x1a\n") {
        return "png";
    }
    if bytes.starts_with(b"PK") {
        let sample = String::from_utf8_lossy(&bytes[..bytes.len().min(8_000)]);
        if sample.contains("word/") {
            return "docx";
        }
        if sample.contains("xl/") {
            return "xlsx";
        }
        return "keep";
    }
    if looks_like_text(bytes) {
        "csv"
    } else {
        "keep"
    }
}

fn is_program(bytes: &[u8]) -> bool {
    bytes.starts_with(b"MZ") || bytes.starts_with(b"#!") || bytes.starts_with(b"\x7fELF")
}

fn looks_like_text(bytes: &[u8]) -> bool {
    let sample = &bytes[..bytes.len().min(4_096)];
    if sample.is_empty() || sample.contains(&0) {
        return false;
    }
    let readable = sample
        .iter()
        .filter(|byte| byte.is_ascii_graphic() || byte.is_ascii_whitespace() || **byte >= 128)
        .count();
    readable * 100 / sample.len() >= 90
}

fn parse_csv(bytes: &[u8], options: &ParseOptions) -> Result<ParsedFile, ParseFailure> {
    if bytes.starts_with(b"PK") || bytes.starts_with(b"%PDF") {
        return Err(ParseFailure::new(
            "contents_mismatch",
            "This file is named as CSV, but its contents are a workbook or a PDF. Rename it to match the contents, or export a real CSV.",
        ));
    }
    let (text, encoding_note) = decode_text(bytes, &options.encoding)?;
    let separator = choose_separator(&text, &options.separator)?;
    let table = split_csv(&text, separator)?;
    if table.len() > MAX_ROWS {
        return Err(too_many_rows());
    }
    let width = table.iter().map(Vec::len).max().unwrap_or(0);
    if width > MAX_COLUMNS {
        return Err(too_many_columns());
    }
    let rows: Vec<SourceRow> = table
        .into_iter()
        .enumerate()
        .map(|(index, cells)| SourceRow {
            number: index + 1,
            hidden: false,
            cells: cells.into_iter().map(Cell::text).collect(),
        })
        .collect();
    let mut warnings = vec![
        encoding_note,
        format!("Separator: {}", separator_name(separator)),
    ];
    if text_has_formula(&rows) {
        warnings.push(
            "A cell starts with =. It is kept as text and is not calculated. Amounts need a values-only file."
                .to_owned(),
        );
    }
    Ok(ParsedFile {
        format: "csv".to_owned(),
        sheets: vec![Sheet {
            name: "CSV".to_owned(),
            kind: "worksheet".to_owned(),
            rows,
            notes: vec!["reading:spreadsheet".to_owned()],
        }],
        warnings,
        attachment_only: false,
        attachment_reason: String::new(),
    })
}

fn decode_text(bytes: &[u8], encoding: &str) -> Result<(String, String), ParseFailure> {
    let (bom, rest) = match bytes {
        [0xEF, 0xBB, 0xBF, rest @ ..] => (Some("utf-8"), rest),
        [0xFF, 0xFE, rest @ ..] => (Some("utf-16le"), rest),
        _ => (None, bytes),
    };
    let requested = if encoding == "auto" {
        bom.unwrap_or("utf-8")
    } else {
        encoding
    };
    let decoder: &Encoding = match requested {
        "utf-8" => UTF_8,
        "utf-16le" => encoding_rs::UTF_16LE,
        "windows-1256" => WINDOWS_1256,
        _ => {
            return Err(ParseFailure::new(
                "encoding",
                "Choose UTF-8, UTF-16, or Windows-1256.",
            ));
        }
    };
    let (text, _, had_errors) = decoder.decode(rest);
    if had_errors {
        return Err(ParseFailure::new(
            "encoding",
            "The file is not valid in the selected encoding. Choose UTF-8 or Windows-1256 and upload it again. Nothing was guessed.",
        ));
    }
    if text.contains('\u{0000}') {
        return Err(ParseFailure::new(
            "damaged_file",
            "The CSV contains characters that are not text. Export it again as CSV.",
        ));
    }
    Ok((text.into_owned(), format!("Encoding: {requested}")))
}

fn choose_separator(text: &str, requested: &str) -> Result<char, ParseFailure> {
    if requested != "auto" {
        return match requested {
            "," | "comma" => Ok(','),
            ";" | "semicolon" => Ok(';'),
            "tab" | "\t" => Ok('\t'),
            "|" | "pipe" => Ok('|'),
            _ => Err(ParseFailure::new(
                "separator",
                "Choose a comma, semicolon, tab, or pipe separator.",
            )),
        };
    }
    let sample: String = text.lines().take(20).collect::<Vec<_>>().join("\n");
    let mut scores = [(',', 0usize), (';', 0), ('\t', 0), ('|', 0)];
    let mut in_quotes = false;
    for character in sample.chars() {
        if character == '"' {
            in_quotes = !in_quotes;
            continue;
        }
        if in_quotes {
            continue;
        }
        if let Some(score) = scores.iter_mut().find(|(mark, _)| *mark == character) {
            score.1 += 1;
        }
    }
    scores.sort_by_key(|(_, count)| std::cmp::Reverse(*count));
    if scores[0].1 == 0 || scores[0].1 == scores[1].1 {
        return Err(ParseFailure::new(
            "separator",
            "The separator is not obvious. Choose comma, semicolon, tab, or pipe.",
        ));
    }
    Ok(scores[0].0)
}

fn separator_name(separator: char) -> &'static str {
    match separator {
        ',' => "comma",
        ';' => "semicolon",
        '\t' => "tab",
        '|' => "pipe",
        _ => "custom",
    }
}

fn split_csv(text: &str, separator: char) -> Result<Vec<Vec<String>>, ParseFailure> {
    let mut rows = Vec::new();
    let mut row = Vec::new();
    let mut cell = String::new();
    let mut chars = text.chars().peekable();
    let mut in_quotes = false;
    while let Some(character) = chars.next() {
        if in_quotes {
            if character == '"' {
                if chars.peek() == Some(&'"') {
                    chars.next();
                    cell.push('"');
                } else {
                    in_quotes = false;
                }
            } else {
                cell.push(character);
            }
            continue;
        }
        if character == '"' && cell.is_empty() {
            in_quotes = true;
            continue;
        }
        if character == separator {
            row.push(std::mem::take(&mut cell));
            continue;
        }
        if character == '\n' {
            row.push(std::mem::take(&mut cell));
            rows.push(std::mem::take(&mut row));
            continue;
        }
        if character == '\r' {
            continue;
        }
        cell.push(character);
    }
    if in_quotes {
        return Err(ParseFailure::new(
            "damaged_file",
            "A quoted CSV value was not closed. Export the file again.",
        ));
    }
    if !cell.is_empty() || !row.is_empty() {
        row.push(cell);
        rows.push(row);
    }
    Ok(rows)
}

fn parse_xlsx(bytes: &[u8]) -> Result<ParsedFile, ParseFailure> {
    if !bytes.starts_with(b"PK") {
        return Err(ParseFailure::new(
            "contents_mismatch",
            "This file is named as an Excel workbook, but it is not a workbook. Export it as XLSX.",
        ));
    }
    let mut archive = ZipArchive::new(Cursor::new(bytes)).map_err(|_| {
        ParseFailure::new(
            "damaged_file",
            "The workbook could not be opened. If it has a password, save a copy without one. Zoom does not try passwords.",
        )
    })?;
    let mut uncompressed = 0u64;
    for index in 0..archive.len() {
        let file = archive.by_index(index).map_err(zip_failure)?;
        uncompressed = uncompressed.saturating_add(file.size());
        if uncompressed > MAX_UNCOMPRESSED || file.size() > MAX_UNCOMPRESSED {
            return Err(ParseFailure::new(
                "file_too_large",
                "The workbook expands to more than 40 MB. Remove unused sheets and upload it again.",
            ));
        }
    }
    let mut warnings = Vec::new();
    if archive.by_name("xl/vbaProject.bin").is_ok() {
        warnings.push(
            "The workbook contains macros. They were not run and will not be run.".to_owned(),
        );
    }
    let names: Vec<String> = (0..archive.len())
        .filter_map(|index| {
            archive
                .by_index(index)
                .ok()
                .map(|file| file.name().to_owned())
        })
        .collect();
    if names.iter().any(|name| name.contains("externalLinks")) {
        warnings.push(
            "The workbook refers to another file. That link was not opened and its values were not fetched."
                .to_owned(),
        );
    }
    let shared = read_zip_text(&mut archive, "xl/sharedStrings.xml").unwrap_or_default();
    let strings = shared_strings(&shared);
    let styles = read_zip_text(&mut archive, "xl/styles.xml").unwrap_or_default();
    let date_styles = date_style_indexes(&styles);
    let workbook = read_zip_text(&mut archive, "xl/workbook.xml").map_err(|_| {
        ParseFailure::new(
            "damaged_file",
            "The workbook has no worksheets. Save it again as XLSX.",
        )
    })?;
    let rels = read_zip_text(&mut archive, "xl/_rels/workbook.xml.rels").unwrap_or_default();
    let sheets = workbook_sheets(&workbook, &rels);
    if sheets.is_empty() {
        return Err(ParseFailure::new(
            "damaged_file",
            "The workbook has no worksheets. Save it again as XLSX.",
        ));
    }
    if sheets.len() > MAX_PAGES {
        return Err(ParseFailure::new(
            "too_many_pages",
            "The workbook has more than 30 worksheets. Split it before importing.",
        ));
    }
    let mut parsed = Vec::new();
    for (name, path) in sheets {
        let xml = read_zip_text(&mut archive, &path).map_err(|_| {
            ParseFailure::new(
                "damaged_file",
                format!("Worksheet {name} could not be read. Save the workbook again."),
            )
        })?;
        parsed.push(worksheet_from_xml(&name, &xml, &strings, &date_styles)?);
    }
    for sheet in &mut parsed {
        sheet.notes.push("reading:spreadsheet".to_owned());
    }
    Ok(ParsedFile {
        format: "xlsx".to_owned(),
        sheets: parsed,
        warnings,
        attachment_only: false,
        attachment_reason: String::new(),
    })
}

fn zip_failure(error: zip::result::ZipError) -> ParseFailure {
    let text = error.to_string();
    if text.to_ascii_lowercase().contains("password")
        || text.to_ascii_lowercase().contains("encrypt")
    {
        ParseFailure::new(
            "encrypted_file",
            "This workbook is password-protected. Save a copy without a password. Zoom does not try passwords.",
        )
    } else {
        ParseFailure::new(
            "damaged_file",
            "The workbook could not be read. Save it again as XLSX.",
        )
    }
}

fn read_zip_text(archive: &mut ZipArchive<Cursor<&[u8]>>, name: &str) -> Result<String, ()> {
    let mut file = archive.by_name(name).map_err(|_| ())?;
    if file.size() > MAX_UNCOMPRESSED {
        return Err(());
    }
    let mut bytes = Vec::new();
    file.read_to_end(&mut bytes).map_err(|_| ())?;
    if bytes.len() as u64 > MAX_UNCOMPRESSED {
        return Err(());
    }
    Ok(String::from_utf8_lossy(&bytes).into_owned())
}

fn shared_strings(xml: &str) -> Vec<String> {
    xml.split("<si")
        .skip(1)
        .map(|item| {
            let body = item.split("</si>").next().unwrap_or("");
            tagged_text(body, "t")
        })
        .collect()
}

fn tagged_text(xml: &str, tag: &str) -> String {
    let open = format!("<{tag}");
    let close = format!("</{tag}>");
    let mut output = String::new();
    let mut rest = xml;
    while let Some(start) = rest.find(&open) {
        let after = &rest[start + open.len()..];
        let Some(gt) = after.find('>') else {
            break;
        };
        let content = &after[gt + 1..];
        let Some(end) = content.find(&close) else {
            break;
        };
        output.push_str(&unescape_xml(&content[..end]));
        rest = &content[end + close.len()..];
    }
    output
}

fn date_style_indexes(xml: &str) -> Vec<bool> {
    let mut custom = Vec::new();
    for item in xml.split("<numFmt").skip(1) {
        let tag = item.split('>').next().unwrap_or("");
        let id = attr(tag, "numFmtId").unwrap_or_default();
        let code = attr(tag, "formatCode").unwrap_or_default();
        if let Ok(id) = id.parse::<usize>() {
            if custom.len() <= id {
                custom.resize(id + 1, false);
            }
            custom[id] = format_looks_like_date(&code);
        }
    }
    let mut flags = Vec::new();
    for item in xml.split("<xf").skip(1) {
        let tag = item.split(['>', '/']).next().unwrap_or("");
        if !tag.contains("numFmtId") {
            continue;
        }
        let id = attr(tag, "numFmtId").unwrap_or("0");
        let Ok(id) = id.parse::<usize>() else {
            flags.push(false);
            continue;
        };
        let builtin = matches!(id, 14..=22 | 45..=47);
        let custom_date = custom.get(id).copied().unwrap_or(false);
        flags.push(builtin || custom_date);
    }
    flags
}

fn format_looks_like_date(code: &str) -> bool {
    let lower = code.to_ascii_lowercase();
    if lower.contains('d') || lower.contains('y') {
        return !lower.contains('#') && !lower.contains('0');
    }
    false
}

fn workbook_sheets(workbook: &str, rels: &str) -> Vec<(String, String)> {
    let mut targets = Vec::new();
    for item in rels.split("<Relationship").skip(1) {
        let tag = item.split('>').next().unwrap_or("");
        let id = attr(tag, "Id").unwrap_or_default();
        let target = attr(tag, "Target").unwrap_or_default();
        if !id.is_empty() && !target.is_empty() && !target.contains("://") {
            let path = if target.starts_with('/') {
                target.trim_start_matches('/').to_owned()
            } else if target.starts_with("xl/") {
                target.to_owned()
            } else {
                format!("xl/{target}")
            };
            targets.push((id, path));
        }
    }
    let mut sheets = Vec::new();
    for item in workbook.split("<sheet").skip(1) {
        let tag = item.split('>').next().unwrap_or("");
        let name = attr(tag, "name").unwrap_or("Sheet");
        let id = attr(tag, "r:id").or_else(|| attr(tag, "id")).unwrap_or("");
        if let Some((_, path)) = targets.iter().find(|(rid, _)| *rid == id) {
            sheets.push((unescape_xml(name), path.clone()));
        }
    }
    sheets
}

fn worksheet_from_xml(
    name: &str,
    xml: &str,
    strings: &[String],
    date_styles: &[bool],
) -> Result<Sheet, ParseFailure> {
    let mut merges = Vec::new();
    if let Some(section) = xml.split("<mergeCells").nth(1) {
        let body = section.split("</mergeCells>").next().unwrap_or("");
        for item in body.split("<mergeCell").skip(1) {
            let tag = item.split('>').next().unwrap_or("");
            if let Some(reference) = attr(tag, "ref") {
                merges.push(reference.to_owned());
            }
        }
    }
    let mut rows = Vec::new();
    let mut formula_gaps = Vec::new();
    let mut formula_cached = false;
    for item in xml.split("<row").skip(1) {
        let tag = item.split('>').next().unwrap_or("");
        let number = attr(tag, "r")
            .and_then(|value| value.parse().ok())
            .unwrap_or(rows.len() + 1);
        let hidden = attr(tag, "hidden").is_some_and(|value| value == "1" || value == "true");
        let body = item.split("</row>").next().unwrap_or("");
        let mut cells = Vec::new();
        for cell_xml in body.split("<c ").skip(1) {
            let cell_tag = cell_xml.split('>').next().unwrap_or("");
            let reference = attr(cell_tag, "r").unwrap_or("");
            let column = column_index(reference);
            if column >= MAX_COLUMNS {
                return Err(too_many_columns());
            }
            while cells.len() < column {
                cells.push(Cell::empty());
            }
            let kind = attr(cell_tag, "t").unwrap_or("");
            let has_formula = cell_xml.contains("<f>") || cell_xml.contains("<f ");
            let raw = element_text(cell_xml, "v");
            let inline = cell_xml
                .split("<is")
                .nth(1)
                .map(|part| tagged_text(part, "t"))
                .unwrap_or_default();
            if has_formula && raw.is_empty() && inline.is_empty() {
                formula_gaps.push(if reference.is_empty() {
                    format!("row {number}")
                } else {
                    reference.to_owned()
                });
            }
            if has_formula && (!raw.is_empty() || !inline.is_empty()) {
                formula_cached = true;
            }
            let style = attr(cell_tag, "s")
                .and_then(|value| value.parse::<usize>().ok())
                .unwrap_or(0);
            let dated = date_styles.get(style).copied().unwrap_or(false);
            let cell = if kind == "s" {
                let index = raw.parse::<usize>().ok();
                Cell::text(
                    index
                        .and_then(|index| strings.get(index))
                        .cloned()
                        .unwrap_or_default(),
                )
            } else if !inline.is_empty() {
                Cell::text(inline)
            } else if raw.is_empty() {
                Cell::empty()
            } else if kind == "b" {
                Cell {
                    value: if raw == "1" { "true" } else { "false" }.to_owned(),
                    kind: CellKind::Bool,
                }
            } else if kind == "e" {
                Cell {
                    value: String::new(),
                    kind: CellKind::Empty,
                }
            } else if dated && kind != "str" {
                Cell {
                    value: excel_serial_to_iso(&raw).unwrap_or(raw),
                    kind: CellKind::Date,
                }
            } else if has_formula {
                Cell {
                    value: raw,
                    kind: CellKind::Formula,
                }
            } else if kind == "str" {
                Cell::text(raw)
            } else {
                Cell {
                    value: raw,
                    kind: CellKind::Number,
                }
            };
            cells.push(cell);
        }
        if rows.len() >= MAX_ROWS {
            return Err(too_many_rows());
        }
        rows.push(SourceRow {
            number,
            hidden,
            cells,
        });
    }
    if !formula_gaps.is_empty() {
        let sample = formula_gaps
            .into_iter()
            .take(8)
            .collect::<Vec<_>>()
            .join(", ");
        return Err(ParseFailure::new(
            "formula_values_required",
            format!(
                "These cells contain formulas and no stored result: {sample}. Save a values-only copy and upload that file. Zoom does not calculate spreadsheet formulas."
            ),
        ));
    }
    let mut notes = Vec::new();
    if formula_cached {
        notes.push(
            "Some cells show the stored result of a formula. Zoom did not calculate them. Confirm those values or upload a values-only file."
                .to_owned(),
        );
    }
    if !merges.is_empty() {
        notes.push(format!(
            "Merged cells keep the value in the top-left cell only: {}. The other cells stay empty. Zoom does not copy the value across the merge.",
            merges.into_iter().take(8).collect::<Vec<_>>().join(", ")
        ));
    }
    let hidden = rows.iter().filter(|row| row.hidden).count();
    if hidden > 0 {
        notes.push(format!(
            "{hidden} hidden rows are excluded unless you include hidden rows."
        ));
    }
    Ok(Sheet {
        name: name.to_owned(),
        kind: "worksheet".to_owned(),
        rows,
        notes,
    })
}

fn column_index(reference: &str) -> usize {
    let mut index = 0usize;
    for character in reference.chars() {
        if character.is_ascii_alphabetic() {
            index = index * 26 + (character.to_ascii_uppercase() as usize - 'A' as usize + 1);
        } else {
            break;
        }
    }
    index.saturating_sub(1)
}

fn element_text(xml: &str, name: &str) -> String {
    tagged_text(xml, name)
}

fn attr<'a>(tag: &'a str, name: &str) -> Option<&'a str> {
    let pattern = format!("{name}=\"");
    let start = tag.find(&pattern)? + pattern.len();
    let rest = &tag[start..];
    Some(rest.split('"').next().unwrap_or(""))
}

fn unescape_xml(value: &str) -> String {
    value
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&quot;", "\"")
        .replace("&apos;", "'")
        .replace("&amp;", "&")
}

fn parse_docx(bytes: &[u8]) -> Result<ParsedFile, ParseFailure> {
    if !bytes.starts_with(b"PK") {
        return Err(ParseFailure::new(
            "contents_mismatch",
            "This file is named as a Word document, but it is not a DOCX file.",
        ));
    }
    let mut archive = ZipArchive::new(Cursor::new(bytes)).map_err(|_| {
        ParseFailure::new(
            "encrypted_file",
            "This Word document could not be opened. If it has a password, save a copy without one.",
        )
    })?;
    let xml = match read_zip_text(&mut archive, "word/document.xml") {
        Ok(xml) => xml,
        Err(()) => {
            return Ok(attachment_only(
                "docx",
                "This Word document has no readable document text. It can be stored with Upload attachment, and it was not turned into records.",
            ));
        }
    };
    let tables = docx_tables(&xml);
    if !tables.is_empty() {
        let sheets = tables
            .into_iter()
            .enumerate()
            .map(|(index, table)| {
                sheet_from_text_rows(&format!("Table {}", index + 1), "table", table)
            })
            .collect();
        return Ok(ParsedFile {
            format: "docx".to_owned(),
            sheets,
            warnings: vec![
                "Word tables were read as text. Pictures in the document were not read.".to_owned(),
            ],
            attachment_only: false,
            attachment_reason: String::new(),
        });
    }
    let paragraphs = docx_paragraphs(&xml);
    if paragraphs.is_empty() {
        return Ok(attachment_only(
            "docx",
            "This Word document has no text Zoom can read. Store it with Upload attachment on the record it belongs to. No records were created.",
        ));
    }
    Ok(ParsedFile {
        format: "docx".to_owned(),
        sheets: vec![sheet_from_text_rows(
            "Paragraphs",
            "table",
            paragraphs.into_iter().map(|line| vec![line]).collect(),
        )],
        warnings: vec![
            "This Word file has paragraphs rather than a table. Each paragraph is one row. If that is not the record layout, use Upload attachment instead."
                .to_owned(),
        ],
        attachment_only: false,
        attachment_reason: String::new(),
    })
}

fn docx_tables(xml: &str) -> Vec<Vec<Vec<String>>> {
    xml.split("<w:tbl")
        .skip(1)
        .map(|table| {
            let body = table.split("</w:tbl>").next().unwrap_or("");
            body.split("<w:tr")
                .skip(1)
                .map(|row| {
                    let row_body = row.split("</w:tr>").next().unwrap_or("");
                    row_body
                        .split("<w:tc")
                        .skip(1)
                        .map(|cell| tagged_text(cell, "w:t"))
                        .collect()
                })
                .collect()
        })
        .collect()
}

fn docx_paragraphs(xml: &str) -> Vec<String> {
    xml.split("<w:p")
        .skip(1)
        .filter_map(|paragraph| {
            let body = paragraph.split("</w:p>").next().unwrap_or("");
            let text = tagged_text(body, "w:t");
            let trimmed = text.trim().to_owned();
            if trimmed.is_empty() {
                None
            } else {
                Some(trimmed)
            }
        })
        .collect()
}

fn sheet_from_text_rows(name: &str, kind: &str, rows: Vec<Vec<String>>) -> Sheet {
    let limited = rows
        .into_iter()
        .take(MAX_ROWS)
        .enumerate()
        .map(|(index, cells)| SourceRow {
            number: index + 1,
            hidden: false,
            cells: cells
                .into_iter()
                .take(MAX_COLUMNS)
                .map(Cell::text)
                .collect(),
        })
        .collect();
    Sheet {
        name: name.to_owned(),
        kind: kind.to_owned(),
        rows: limited,
        notes: Vec::new(),
    }
}

fn attachment_only(format: &str, reason: &str) -> ParsedFile {
    ParsedFile {
        format: format.to_owned(),
        sheets: Vec::new(),
        warnings: vec![reason.to_owned()],
        attachment_only: true,
        attachment_reason: reason.to_owned(),
    }
}

fn parse_pdf(bytes: &[u8], pages: &[usize]) -> Result<ParsedFile, ParseFailure> {
    if !bytes.starts_with(b"%PDF") {
        return Err(ParseFailure::new(
            "contents_mismatch",
            "This file is named as a PDF, but it does not start as a PDF. Export it again.",
        ));
    }
    if bytes.windows(8).any(|window| window == b"/Encrypt") {
        return Err(ParseFailure::new(
            "encrypted_pdf",
            "This PDF is encrypted. Save an unprotected copy or upload a spreadsheet. Zoom does not ask for PDF passwords.",
        ));
    }
    let extracted = pdf_pages(bytes)?;
    if extracted.is_empty() {
        return Err(ParseFailure::new(
            "damaged_file",
            "The PDF has no pages Zoom could open. If it is damaged, export it again.",
        ));
    }
    if extracted.len() > MAX_PAGES {
        return Err(too_many_pages());
    }
    let selected: Vec<&PdfPage> = if pages.is_empty() {
        extracted.iter().collect()
    } else {
        extracted
            .iter()
            .filter(|page| pages.contains(&page.number))
            .collect()
    };
    if selected.is_empty() {
        return Err(ParseFailure::new(
            "pages",
            "None of the selected pages are in this PDF.",
        ));
    }
    let mut warnings = Vec::new();
    let mut reads = Vec::new();
    let mut ocr_pages = 0usize;
    let can_ocr = command_ok("tesseract", &["--version"])
        && (command_ok("pdftoppm", &["-v"]) || command_ok("pdftoppm", &["-h"]));
    for page in selected {
        if page.text.trim().is_empty() {
            if can_ocr && ocr_pages < 8 {
                if let Ok(read) = ocr_pdf_page(bytes, page.number) {
                    ocr_pages += 1;
                    let text = read
                        .lines
                        .iter()
                        .map(|line| line.text.clone())
                        .collect::<Vec<_>>()
                        .join("\n");
                    reads.push((page.number, text, true));
                    continue;
                }
            }
            warnings.push(format!(
                "Page {} has no text layer. It was not turned into records. A scanned page is read only when Poppler and Tesseract are installed.",
                page.number
            ));
            reads.push((page.number, String::new(), false));
            continue;
        }
        if !text_is_readable(&page.text) {
            warnings.push(format!(
                "Page {} text is incomplete. Missing characters were not invented.",
                page.number
            ));
        }
        reads.push((page.number, page.text.clone(), false));
    }
    if reads
        .iter()
        .any(|(_, text, _)| text.trim().is_empty() || !text_is_readable(text))
    {
        if let Some(text) = poppler_document_text(bytes) {
            if text_is_readable(&text) {
                warnings.retain(|warning| {
                    !warning.contains("text is incomplete") && !warning.contains("no text layer")
                });
                reads = vec![(1, text, false)];
            }
        }
    }
    if is_sales_register(&reads) {
        return Err(ParseFailure::new(
            "sales_register_pdf",
            "This PDF is a sales report that lists many transactions, not one invoice. Zoom does not read sales registers from PDF, so nothing was taken from it. Export the same report to Excel or CSV and import that file as Customer invoices.",
        ));
    }
    if let Some(mut sheets) = expense_report_sheets(&reads) {
        for sheet in &mut sheets {
            sheet.notes.push("reading:pdf_text".to_owned());
            sheet.notes.push(format!("ocr_pages:{ocr_pages}"));
        }
        warnings.push("reading:pdf_text".to_owned());
        warnings.push(format!("ocr_pages:{ocr_pages}"));
        return Ok(ParsedFile {
            format: "pdf".to_owned(),
            sheets,
            warnings,
            attachment_only: false,
            attachment_reason: String::new(),
        });
    }
    let readable = reads
        .iter()
        .any(|(_, text, _)| !text.trim().is_empty() && text_is_readable(text));
    if readable {
        if let Some(mut sheet) = structured_documents(&reads) {
            let reading = if reads.iter().any(|page| page.2)
                && reads.iter().any(|page| !page.2 && !page.1.is_empty())
            {
                "pdf_text+ocr"
            } else if reads.iter().any(|page| page.2) {
                "ocr"
            } else {
                "pdf_text"
            };
            sheet.notes.push(format!("reading:{reading}"));
            sheet.notes.push(format!("ocr_pages:{ocr_pages}"));
            warnings.push(format!("reading:{reading}"));
            warnings.push(format!("ocr_pages:{ocr_pages}"));
            return Ok(ParsedFile {
                format: "pdf".to_owned(),
                sheets: vec![sheet],
                warnings,
                attachment_only: false,
                attachment_reason: String::new(),
            });
        }
    }
    let mut sheets = Vec::new();
    for (number, text, ocr) in &reads {
        if text.trim().is_empty() || !text_is_readable(text) {
            sheets.push(Sheet {
                name: format!("Page {number}"),
                kind: "page".to_owned(),
                rows: Vec::new(),
                notes: vec!["No readable text on this page.".to_owned()],
            });
            continue;
        }
        let lines = text
            .lines()
            .map(str::trim)
            .filter(|line| !line.is_empty())
            .map(|line| vec![line.to_owned()])
            .collect();
        let mut sheet = sheet_from_text_rows(&format!("Page {number}"), "page", lines);
        if *ocr {
            sheet.notes.push(
                "This page had no text layer. The words were read on this computer. Correct them before import."
                    .to_owned(),
            );
        }
        sheets.push(sheet);
    }
    Ok(ParsedFile {
        format: "pdf".to_owned(),
        sheets,
        warnings,
        attachment_only: false,
        attachment_reason: String::new(),
    })
}

fn poppler_document_text(bytes: &[u8]) -> Option<String> {
    if !command_ok("pdftotext", &["-v"]) && !command_ok("pdftotext", &["-h"]) {
        return None;
    }
    let folder = TempWork::new().ok()?;
    let pdf = folder.0.join("source.pdf");
    let txt = folder.0.join("text.txt");
    std::fs::write(&pdf, bytes).ok()?;
    let output = run_command(
        Command::new(tool_path("pdftotext"))
            .arg("-layout")
            .arg(&pdf)
            .arg(&txt),
        Duration::from_secs(60),
    )
    .ok()?;
    if !output.status.success() {
        return None;
    }
    let text = std::fs::read_to_string(&txt).ok()?;
    let text = text.trim();
    if text.is_empty() || text.len() > 2_000_000 {
        return None;
    }
    Some(text.to_owned())
}

#[derive(Clone, Copy)]
struct ReportColumns {
    invoice: usize,
    party: usize,
    category: usize,
    payment: usize,
    total: usize,
    due: usize,
    status: usize,
}

struct ReportItem {
    name: String,
    quantity: String,
    price: String,
    tax_percent: String,
    tax: String,
    amount: String,
}

struct ReportExpense {
    date: String,
    invoice: String,
    party: String,
    category: String,
    payment: String,
    total: String,
    paid: String,
    balance: String,
    due: String,
    status: String,
    description: String,
    items: Vec<ReportItem>,
    party_anchors: Vec<usize>,
    name_lines: usize,
    page: usize,
    // A wrapped word was accepted from outside the party column.
    uncertain: bool,
}

fn expand_report_pages(pages: &[(usize, String, bool)]) -> Vec<(usize, String)> {
    let mut expanded = Vec::new();
    for (number, text, _) in pages {
        if text.contains('\u{000c}') {
            for (index, part) in text.split('\u{000c}').enumerate() {
                expanded.push((index + 1, part.to_owned()));
            }
        } else {
            expanded.push((*number, text.clone()));
        }
    }
    expanded
}

fn expense_report_sheets(pages: &[(usize, String, bool)]) -> Option<Vec<Sheet>> {
    let pages = expand_report_pages(pages);
    if !pages
        .iter()
        .any(|(_, text)| text.contains("Expense Report"))
    {
        return None;
    }
    let mut columns: Option<ReportColumns> = None;
    let mut category_at = None;
    let mut payment_at = None;
    let mut expenses = Vec::new();
    let mut current: Option<ReportExpense> = None;
    let mut prefix: Vec<String> = Vec::new();
    let mut items = false;
    let mut describing = false;
    // After the items or the memo, party-column lines belong to the next expense.
    // A repeated page header must not cancel this and glue that name onto the previous row.
    let mut holding = false;
    let mut pending_item = String::new();
    for (page, text) in &pages {
        if text.trim().is_empty() {
            continue;
        }
        for line in text.lines() {
            if let Some(found) = report_columns(line, category_at, payment_at) {
                columns = Some(found);
                continue;
            }
            if line.contains("CATEGORY") && line.contains("PAYMENT") && !line.contains("DATE") {
                category_at = line.find("CATEGORY");
                payment_at = line.find("PAYMENT");
                continue;
            }
            let Some(columns) = columns else {
                continue;
            };
            let bands = report_bands(columns);
            if let Some(item) = report_round_off(line) {
                if let Some(expense) = current.as_mut() {
                    if expense.items.len() < 40 {
                        expense.items.push(item);
                    }
                }
                continue;
            }
            if items && report_total_line(line) {
                if let Some(expense) = current.as_mut() {
                    flush_item_lead(expense, &mut pending_item);
                }
                items = false;
                holding = true;
                continue;
            }
            if report_noise(line) {
                continue;
            }
            if report_item_header(line) {
                if !items {
                    pending_item.clear();
                }
                items = true;
                describing = false;
                holding = false;
                continue;
            }
            if report_date(&report_field(line, 0, columns.invoice)).is_some() {
                if let Some(mut expense) = current.take() {
                    flush_item_lead(&mut expense, &mut pending_item);
                    expenses.push(expense);
                }
                if expenses.len() >= 4_500 {
                    break;
                }
                let mut expense = report_expense(line, columns);
                expense.page = *page;
                for extra in prefix.drain(..) {
                    report_absorb(&mut expense, &extra, columns, false);
                }
                report_absorb(&mut expense, line, columns, true);
                current = Some(expense);
                items = false;
                describing = false;
                holding = false;
                pending_item.clear();
                continue;
            }
            if report_description_label(line) {
                if let Some(expense) = current.as_mut() {
                    flush_item_lead(expense, &mut pending_item);
                }
                describing = true;
                items = false;
                holding = true;
                continue;
            }
            if items {
                if let Some(mut item) = report_item(line) {
                    let lead = std::mem::take(&mut pending_item);
                    let lead = lead.trim();
                    if item.name.trim().is_empty() {
                        item.name = lead.to_owned();
                    } else if !lead.is_empty() {
                        let first_item = current
                            .as_ref()
                            .is_none_or(|expense| expense.items.is_empty());
                        if first_item {
                            item.name = format!("{lead} {}", item.name.trim());
                        } else if let Some(previous) = current
                            .as_mut()
                            .and_then(|expense| expense.items.last_mut())
                        {
                            report_append(&mut previous.name, lead);
                        }
                    }
                    if let Some(expense) = current.as_mut() {
                        if expense.items.len() < 40 {
                            expense.items.push(item);
                        }
                    }
                    continue;
                }
                let extra = line.trim();
                if extra.is_empty() || report_first_text(line) < bands.party {
                    continue;
                }
                report_append(&mut pending_item, extra);
                continue;
            }
            if describing
                && report_first_text(line) < bands.party
                && !report_has_later_column(line, columns)
            {
                if let Some(expense) = current.as_mut() {
                    report_append(&mut expense.description, line.trim());
                }
                continue;
            }
            // A wrapped invoice sits in the invoice column, so the line starts
            // left of the party band. Words further along that line are still
            // the supplier, category, and payment.
            if holding || describing || current.is_none() {
                prefix.push(line.to_owned());
            } else if let Some(expense) = current.as_mut() {
                report_absorb(expense, line, columns, false);
            }
        }
    }
    if let Some(mut expense) = current {
        flush_item_lead(&mut expense, &mut pending_item);
        expenses.push(expense);
    }
    if expenses.is_empty() {
        return None;
    }
    Some(vec![
        report_header_sheet(&expenses),
        report_item_sheet(&expenses),
    ])
}

fn report_columns(
    line: &str,
    category_at: Option<usize>,
    payment_at: Option<usize>,
) -> Option<ReportColumns> {
    let trimmed = line.trim_start();
    if !trimmed.starts_with("DATE") || !line.contains("INVOICE") || !line.contains("TOTAL") {
        return None;
    }
    let invoice = line.find("INVOICE")?;
    let party = line.find("PARTY")?;
    let total = line.find("TOTAL")?;
    let due = line.find("DUE DATE").unwrap_or(total);
    let status = line.find("STATUS").unwrap_or(line.len());
    if !(invoice < party && party < total) {
        return None;
    }
    let category = category_at
        .filter(|at| *at > party && *at < total)
        .unwrap_or(0);
    let payment = payment_at
        .filter(|at| *at > category && *at < total)
        .unwrap_or(0);
    Some(ReportColumns {
        invoice,
        party,
        category,
        payment,
        total,
        due,
        status,
    })
}

fn report_header_words(line: &str) -> bool {
    let words: Vec<&str> = line.split_whitespace().collect();
    !words.is_empty()
        && words.iter().all(|word| {
            matches!(
                word.trim_matches(|character: char| !character.is_ascii_alphanumeric())
                    .to_ascii_uppercase()
                    .as_str(),
                "NAME"
                    | "TYPE"
                    | "PAID"
                    | "DUE"
                    | "BALANCE"
                    | "RECEIVED"
                    | "DATE"
                    | "STATUS"
                    | "INVOICE"
                    | "NO"
                    | "PARTY"
                    | "TOTAL"
                    | "CATEGORY"
                    | "PAYMENT"
                    | "ITEM"
            )
        })
}

fn report_noise(line: &str) -> bool {
    let trimmed = line.trim();
    trimmed.is_empty()
        || trimmed == "Expense Report"
        || trimmed.starts_with("Duration:")
        || trimmed.starts_with("Firm:")
        || trimmed.starts_with("Sub Total")
        || trimmed.contains("PARTY NAME")
        || trimmed.starts_with("DATE ")
        || report_header_words(trimmed)
        || (trimmed.contains("CATEGORY") && trimmed.contains("PAYMENT"))
        || matches!(
            trimmed,
            "NAME" | "TYPE" | "PAID" | "DUE" | "BALANCE" | "RECEIVED /" | "RECEIVED / PAID"
        )
}

fn report_item_header(line: &str) -> bool {
    let trimmed = line.trim();
    trimmed.starts_with('#') && trimmed.to_ascii_lowercase().contains("item")
}

fn report_description_label(line: &str) -> bool {
    line.trim().eq_ignore_ascii_case("Description:")
}

fn report_total_line(line: &str) -> bool {
    let trimmed = line.trim();
    trimmed.starts_with("Total") || trimmed.starts_with("Sub Total")
}

fn report_field(line: &str, start: usize, end: usize) -> String {
    let Some(start_at) = line.char_indices().nth(start) else {
        return String::new();
    };
    let end_at = line
        .char_indices()
        .nth(end)
        .map(|(index, _)| index)
        .unwrap_or(line.len());
    if start_at.0 >= end_at {
        return String::new();
    }
    line[start_at.0..end_at].trim().to_owned()
}

fn report_date(value: &str) -> Option<String> {
    let token = value.split_whitespace().next().unwrap_or("");
    let bytes = token.as_bytes();
    if bytes.len() == 10
        && bytes[2] == b'/'
        && bytes[5] == b'/'
        && bytes.iter().filter(|byte| byte.is_ascii_digit()).count() == 8
    {
        Some(token.to_owned())
    } else {
        None
    }
}

fn report_first_text(line: &str) -> usize {
    line.char_indices()
        .find(|(_, character)| !character.is_whitespace())
        .map(|(index, _)| index)
        .unwrap_or(usize::MAX)
}

fn report_expense(line: &str, columns: ReportColumns) -> ReportExpense {
    let date = report_date(&report_field(line, 0, columns.invoice)).unwrap_or_default();
    let amounts = report_amounts(line);
    let due = report_date(&report_field(line, columns.due, columns.status))
        .filter(|found| found != &date)
        .or_else(|| {
            line.split_whitespace()
                .filter_map(|token| report_date(token))
                .find(|found| found != &date)
        })
        .unwrap_or_default();
    let status_field = report_field(line, columns.status, usize::MAX);
    let status = status_field
        .split_whitespace()
        .last()
        .filter(|word| report_status(word))
        .unwrap_or("")
        .to_owned();
    ReportExpense {
        date,
        invoice: String::new(),
        party: String::new(),
        category: String::new(),
        payment: String::new(),
        total: amounts.first().cloned().unwrap_or_default(),
        paid: amounts.get(1).cloned().unwrap_or_default(),
        balance: amounts.get(2).cloned().unwrap_or_default(),
        due,
        status,
        description: String::new(),
        items: Vec::new(),
        party_anchors: Vec::new(),
        name_lines: 0,
        page: 0,
        uncertain: false,
    }
}

#[derive(Clone, Copy)]
struct ReportBands {
    party: usize,
    category: usize,
    payment: usize,
}

fn report_bands(columns: ReportColumns) -> ReportBands {
    let party = columns.party.saturating_sub(8).max(11);
    let category = if columns.category > columns.party {
        let slack = ((columns.category - columns.party) / 2).min(8);
        columns.category.saturating_sub(slack).max(party + 1)
    } else {
        usize::MAX
    };
    let payment = if columns.payment > columns.party {
        let previous = if columns.category > columns.party {
            columns.category
        } else {
            columns.party
        };
        let slack = ((columns.payment.saturating_sub(previous)) / 2).min(8);
        columns
            .payment
            .saturating_sub(slack)
            .max(category.saturating_add(1).min(columns.payment))
    } else {
        usize::MAX
    };
    ReportBands {
        party,
        category,
        payment,
    }
}

fn report_words(line: &str) -> Vec<(usize, &str)> {
    let mut words = Vec::new();
    let mut start = None;
    for (index, character) in line.char_indices() {
        if character.is_whitespace() {
            if let Some(from) = start.take() {
                words.push((from, &line[from..index]));
            }
        } else if start.is_none() {
            start = Some(index);
        }
    }
    if let Some(from) = start {
        words.push((from, &line[from..]));
    }
    words
}

fn report_skip_word(word: &str) -> bool {
    word.eq_ignore_ascii_case("BD")
        || word == "/"
        || report_date(word).is_some()
        || report_status(word)
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum ReportWord {
    Before,
    Party,
    Category,
    Payment,
}

fn report_party_suffix(word: &str) -> bool {
    matches!(
        word.to_ascii_uppercase().as_str(),
        "CO" | "CO." | "W.L.L" | "WLL" | "&" | "AND" | "EL" | "LTD" | "LTD." | "LLC"
    )
}

fn report_word_role(
    index: usize,
    word: &str,
    previous: Option<(usize, ReportWord)>,
    anchors: &[usize],
    bands: ReportBands,
    columns: ReportColumns,
) -> ReportWord {
    if index < bands.party {
        return ReportWord::Before;
    }
    if columns.payment > 0 && index >= bands.payment {
        return ReportWord::Payment;
    }
    if let Some((end, role)) = previous {
        if index <= end.saturating_add(1) && role != ReportWord::Before {
            // One space keeps the supplier together, including a short suffix
            // that crosses into the category slack. A category word does not.
            let into_category = role == ReportWord::Party && index >= bands.category;
            if !into_category || report_party_suffix(word) {
                return role;
            }
        }
    }
    if columns.category > 0
        && index < columns.category
        && anchors.iter().any(|anchor| index.abs_diff(*anchor) <= 2)
    {
        return ReportWord::Party;
    }
    if index < bands.category {
        ReportWord::Party
    } else if index < bands.payment {
        ReportWord::Category
    } else {
        ReportWord::Payment
    }
}

fn report_invoice(invoice: &mut String, word: &str, date_line: bool) {
    let digits = word.bytes().all(|byte| byte.is_ascii_digit());
    if invoice.is_empty() {
        *invoice = word.to_owned();
        return;
    }
    if invoice.ends_with('-') && digits {
        invoice.push_str(word);
        return;
    }
    if date_line && invoice.ends_with('-') {
        *invoice = word.to_owned();
    }
}

fn report_absorb(expense: &mut ReportExpense, line: &str, columns: ReportColumns, date_line: bool) {
    let bands = report_bands(columns);
    let before = expense.party.len();
    let mut previous = None;
    for (index, word) in report_words(line) {
        if report_skip_word(word) || (report_number(word) && index + 4 >= columns.total) {
            continue;
        }
        let end = index + word.len();
        let role = report_word_role(
            index,
            word,
            previous,
            &expense.party_anchors,
            bands,
            columns,
        );
        previous = Some((end, role));
        match role {
            ReportWord::Before => {
                if word.chars().any(|character| character.is_ascii_digit()) {
                    report_invoice(&mut expense.invoice, word, date_line);
                }
            }
            ReportWord::Party => {
                report_append(&mut expense.party, word);
                if (index < bands.party || index >= bands.category) && !report_party_suffix(word) {
                    expense.uncertain = true;
                }
                if !expense
                    .party_anchors
                    .iter()
                    .any(|anchor| index.abs_diff(*anchor) <= 2)
                {
                    expense.party_anchors.push(index);
                }
            }
            ReportWord::Category => report_append(&mut expense.category, word),
            ReportWord::Payment => report_append(&mut expense.payment, word),
        }
    }
    if expense.party.len() > before {
        expense.name_lines += 1;
    }
    report_keep_category_phrase(expense);
}

fn report_has_later_column(line: &str, columns: ReportColumns) -> bool {
    let bands = report_bands(columns);
    let mut previous_end = None;
    for (index, word) in report_words(line) {
        if let Some(end) = previous_end {
            if index >= bands.party
                && index >= end + 4
                && !report_skip_word(word)
                && !report_number(word)
            {
                return true;
            }
        }
        previous_end = Some(index + word.len());
    }
    false
}

fn report_keep_category_phrase(expense: &mut ReportExpense) {
    const PAIRS: &[(&str, &str)] = &[
        ("other", "exp"),
        ("petty", "expense"),
        ("office", "maintenance"),
        ("vehicle", "maintenance"),
        ("warehouse", "rent"),
        ("warehouse", "maintenance"),
    ];
    let mut party: Vec<String> = expense
        .party
        .split_whitespace()
        .map(str::to_owned)
        .collect();
    let category_lead = expense
        .category
        .split_whitespace()
        .next()
        .unwrap_or("")
        .to_ascii_lowercase();
    let mut moved = false;
    party.retain(|word| {
        let lead = word.to_ascii_lowercase();
        if PAIRS
            .iter()
            .any(|(first, second)| lead == *first && category_lead == *second)
        {
            expense.category = format!("{word} {}", expense.category.trim());
            moved = true;
            false
        } else {
            true
        }
    });
    if moved {
        expense.party = party.join(" ");
    }
    let category_tail = expense
        .category
        .split_whitespace()
        .last()
        .unwrap_or("")
        .to_ascii_lowercase();
    let mut payment: Vec<String> = expense
        .payment
        .split_whitespace()
        .map(str::to_owned)
        .collect();
    if let Some(first) = payment.first() {
        let tail = first.to_ascii_lowercase();
        if PAIRS
            .iter()
            .any(|(lead, second)| category_tail == *lead && tail == *second)
        {
            let taken = payment.remove(0);
            report_append(&mut expense.category, &taken);
            expense.payment = payment.join(" ");
        }
    }
}

fn flush_item_lead(expense: &mut ReportExpense, pending: &mut String) {
    let lead = std::mem::take(pending);
    let lead = lead.trim();
    if lead.is_empty() {
        return;
    }
    if let Some(item) = expense.items.last_mut() {
        report_append(&mut item.name, lead);
    }
}

fn report_round_off(line: &str) -> Option<ReportItem> {
    let trimmed = line.trim();
    let lower = trimmed.to_ascii_lowercase();
    let start = lower.find("round off")?;
    if start != 0 {
        return None;
    }
    let printed = report_amounts(line).into_iter().next_back()?;
    let after = trimmed.get(start + "round off".len()..).unwrap_or("");
    let negative = after.split("BD").next().unwrap_or("").contains('-');
    let signed = if negative {
        format!("-{printed}")
    } else {
        printed
    };
    Some(ReportItem {
        name: "Round off".to_owned(),
        quantity: "1".to_owned(),
        price: signed.clone(),
        tax_percent: "0".to_owned(),
        tax: "0".to_owned(),
        amount: signed,
    })
}

fn report_phrase_present(target: &str, extra: &str) -> bool {
    let extra_words: Vec<&str> = extra.split_whitespace().collect();
    if extra_words.is_empty() {
        return true;
    }
    let words: Vec<&str> = target.split_whitespace().collect();
    words
        .windows(extra_words.len())
        .any(|window| window == extra_words.as_slice())
}

fn report_append(target: &mut String, extra: &str) {
    let extra = extra.trim();
    if extra.is_empty() || report_phrase_present(target, extra) {
        return;
    }
    if !target.is_empty() {
        target.push(' ');
    }
    target.push_str(extra);
}

fn report_amounts(line: &str) -> Vec<String> {
    let bytes = line.as_bytes();
    let mut amounts = Vec::new();
    let mut index = 0;
    while index + 2 < bytes.len() {
        if bytes[index..].starts_with(b"BD") {
            let mut cursor = index + 2;
            while bytes.get(cursor) == Some(&b' ') {
                cursor += 1;
            }
            let start = cursor;
            while bytes
                .get(cursor)
                .is_some_and(|byte| byte.is_ascii_digit() || *byte == b'.' || *byte == b',')
            {
                cursor += 1;
            }
            if cursor > start {
                amounts.push(line[start..cursor].replace(',', ""));
                index = cursor;
                continue;
            }
        }
        index += 1;
    }
    amounts
}

fn report_status(word: &str) -> bool {
    matches!(
        word.to_ascii_lowercase().as_str(),
        "paid" | "unpaid" | "partial" | "overdue" | "due" | "draft" | "cancelled" | "canceled"
    )
}

fn report_item(line: &str) -> Option<ReportItem> {
    let mut tokens = line.split_whitespace().collect::<Vec<_>>();
    let number = tokens.first()?;
    if !number.bytes().all(|byte| byte.is_ascii_digit()) {
        return None;
    }
    tokens.remove(0);
    let percent_at = tokens.iter().rposition(|token| token.ends_with('%'))?;
    let amount_at = tokens.iter().rposition(|token| report_number(token))?;
    if amount_at <= percent_at {
        return None;
    }
    let tax = tokens[percent_at + 1..amount_at]
        .iter()
        .rev()
        .find(|token| report_number(token))
        .map(|token| (*token).replace(',', ""))
        .unwrap_or_default();
    let price_at = tokens[..percent_at]
        .iter()
        .rposition(|token| report_number(token))?;
    let quantity_at = tokens[..price_at]
        .iter()
        .rposition(|token| report_number(token))?;
    Some(ReportItem {
        name: tokens[..quantity_at].join(" "),
        quantity: tokens[quantity_at].replace(',', ""),
        price: tokens[price_at].replace(',', ""),
        tax_percent: tokens[percent_at].trim_end_matches('%').to_owned(),
        tax,
        amount: tokens[amount_at].replace(',', ""),
    })
}

fn report_number(token: &str) -> bool {
    let mut dot = false;
    !token.is_empty()
        && token.bytes().all(|byte| {
            if byte == b'.' {
                if dot {
                    return false;
                }
                dot = true;
                return true;
            }
            byte.is_ascii_digit()
        })
}

fn report_header_sheet(expenses: &[ReportExpense]) -> Sheet {
    let mut rows = vec![vec![
        "Date".to_owned(),
        "Invoice No".to_owned(),
        "Party Name".to_owned(),
        "Category Name".to_owned(),
        "Payment Type".to_owned(),
        "Total Amount".to_owned(),
        "Received/Paid Amount".to_owned(),
        "Balance Due".to_owned(),
        "Due Date".to_owned(),
        "Status".to_owned(),
        "Description".to_owned(),
    ]];
    for expense in expenses {
        rows.push(vec![
            expense.date.clone(),
            expense.invoice.clone(),
            expense.party.clone(),
            expense.category.clone(),
            expense.payment.clone(),
            expense.total.clone(),
            expense.paid.clone(),
            expense.balance.clone(),
            expense.due.clone(),
            expense.status.clone(),
            expense.description.clone(),
        ]);
    }
    let mut sheet = grid_sheet("Expense Report", rows);
    sheet.notes.push(
        "Expense report rows were read from the PDF text. Check the party, category, and payment before import."
            .to_owned(),
    );
    for expense in expenses {
        if expense.uncertain && !expense.party.trim().is_empty() {
            sheet.notes.push(format!(
                "Page {}: {} was joined from wrapped lines. Review this supplier before import.",
                expense.page.max(1),
                expense.party
            ));
        }
    }
    sheet
}

fn report_item_sheet(expenses: &[ReportExpense]) -> Sheet {
    let mut rows = vec![vec![
        "Date".to_owned(),
        "Order No.".to_owned(),
        "Party Name".to_owned(),
        "Category Name".to_owned(),
        "Item Name".to_owned(),
        "Quantity".to_owned(),
        "UnitPrice".to_owned(),
        "Tax Percent".to_owned(),
        "Tax".to_owned(),
        "Amount".to_owned(),
    ]];
    for expense in expenses {
        for item in &expense.items {
            if rows.len() >= 5_000 {
                break;
            }
            rows.push(vec![
                expense.date.clone(),
                expense.invoice.clone(),
                expense.party.clone(),
                expense.category.clone(),
                item.name.clone(),
                item.quantity.clone(),
                item.price.clone(),
                item.tax_percent.clone(),
                item.tax.clone(),
                item.amount.clone(),
            ]);
        }
    }
    grid_sheet("Item Details", rows)
}

struct ReadDocument {
    kind: String,
    number: String,
    date: String,
    issuer: String,
    recipient: String,
    currency: String,
    total: String,
    tax_percent: String,
    tax_code: String,
    account: String,
    activity: String,
    project: String,
    customer: String,
    vertical: String,
    pages: Vec<usize>,
    lines: Vec<(String, String, String)>,
    text: String,
    uncertain: bool,
}

fn structured_documents(pages: &[(usize, String, bool)]) -> Option<Sheet> {
    let mut documents = Vec::new();
    let mut current: Option<ReadDocument> = None;
    for (number, text, _) in pages {
        let uncertain = text.contains("could not separate these");
        let lines: Vec<&str> = text
            .lines()
            .map(str::trim)
            .filter(|line| !line.is_empty())
            .collect();
        let starts = lines
            .first()
            .is_some_and(|line| document_title(without_review(line)))
            && current
                .as_ref()
                .is_some_and(|document| !document.number.is_empty() || !document.lines.is_empty());
        if starts {
            if let Some(document) = current.take() {
                documents.push(document);
            }
        }
        if current.is_none()
            && (lines
                .iter()
                .any(|line| document_title(without_review(line)))
                || lines
                    .iter()
                    .any(|line| labelled(without_review(line)).is_some()))
        {
            current = Some(ReadDocument {
                kind: lines
                    .iter()
                    .map(|line| without_review(line))
                    .find(|line| document_title(line))
                    .map(|line| line.to_owned())
                    .unwrap_or_else(|| "Tax Invoice".to_owned()),
                number: String::new(),
                date: String::new(),
                issuer: String::new(),
                recipient: String::new(),
                currency: String::new(),
                total: String::new(),
                tax_percent: String::new(),
                tax_code: String::new(),
                account: String::new(),
                activity: String::new(),
                project: String::new(),
                customer: String::new(),
                vertical: String::new(),
                pages: Vec::new(),
                lines: Vec::new(),
                text: String::new(),
                uncertain,
            });
        }
        let Some(document) = current.as_mut() else {
            continue;
        };
        if !document.pages.contains(number) {
            document.pages.push(*number);
        }
        if uncertain {
            document.uncertain = true;
        }
        document.text.push_str(text);
        document.text.push('\n');
        for line in lines {
            let parsed = without_review(line);
            if document_title(parsed) && document.kind.is_empty() {
                document.kind = parsed.to_owned();
            }
            let Some((label, value)) = labelled(parsed) else {
                continue;
            };
            match label.as_str() {
                "invoice number" | "invoice no" | "bill number" | "bill no" | "number"
                | "reference" => {
                    if document.number.is_empty() {
                        document.number = value;
                    }
                }
                "date" | "invoice date" | "bill date" => document.date = value,
                "issuer" | "from" | "seller" | "issued by" => document.issuer = value,
                "recipient" | "to" | "bill to" | "billed to" => document.recipient = value,
                "currency" => document.currency = value,
                "total" | "invoice total" | "amount due" => document.total = value,
                "tax percent" | "vat percent" => document.tax_percent = value,
                "tax code" | "vat code" => document.tax_code = value,
                "account" => document.account = value,
                "activity" => document.activity = value,
                "project" | "job" => document.project = value,
                "customer attribution" | "customer" => document.customer = value,
                "vertical" => document.vertical = value,
                "item" | "description" => {
                    document.lines.push((value, String::new(), String::new()))
                }
                "quantity" => {
                    if let Some(line) = document.lines.last_mut() {
                        line.1 = value;
                    }
                }
                "unit price" | "price" => {
                    if let Some(line) = document.lines.last_mut() {
                        line.2 = value;
                    }
                }
                _ => {}
            }
        }
    }
    if let Some(document) = current {
        documents.push(document);
    }
    let useful = documents
        .iter()
        .any(|document| !document.number.is_empty() || document_title(&document.kind));
    if !useful {
        return None;
    }
    let headers = [
        "Document type",
        "Issuer",
        "Recipient",
        "Invoice number",
        "Date",
        "Item",
        "Quantity",
        "Unit price",
        "Discount",
        "Currency",
        "Total",
        "Tax percent",
        "Tax code",
        "Account",
        "Activity",
        "Project",
        "Customer attribution",
        "Vertical",
        "Pages",
        "Page text",
        "Page boundary",
    ];
    let mut rows = vec![
        headers
            .iter()
            .map(|header| (*header).to_owned())
            .collect::<Vec<_>>(),
    ];
    for document in documents {
        let pages = if document.pages.len() == 1 {
            document.pages[0].to_string()
        } else {
            format!(
                "{}-{}",
                document.pages[0],
                document.pages[document.pages.len() - 1]
            )
        };
        let boundary = if document.uncertain { "uncertain" } else { "" };
        let excerpt: String = document.text.chars().take(1500).collect();
        let lines = if document.lines.is_empty() {
            vec![("Imported line".to_owned(), "1".to_owned(), String::new())]
        } else {
            document.lines
        };
        for (index, line) in lines.into_iter().enumerate() {
            rows.push(vec![
                document.kind.clone(),
                document.issuer.clone(),
                document.recipient.clone(),
                document.number.clone(),
                document.date.clone(),
                line.0,
                if line.1.is_empty() {
                    "1".to_owned()
                } else {
                    line.1
                },
                line.2,
                "0".to_owned(),
                document.currency.clone(),
                if index == 0 {
                    document.total.clone()
                } else {
                    String::new()
                },
                document.tax_percent.clone(),
                document.tax_code.clone(),
                document.account.clone(),
                document.activity.clone(),
                document.project.clone(),
                document.customer.clone(),
                document.vertical.clone(),
                pages.clone(),
                if index == 0 {
                    excerpt.clone()
                } else {
                    String::new()
                },
                boundary.to_owned(),
            ]);
        }
    }
    Some(grid_sheet("Documents", rows))
}

fn without_review(line: &str) -> &str {
    line.trim().strip_prefix("[review] ").unwrap_or(line).trim()
}

fn document_title(line: &str) -> bool {
    let key = line.trim().trim_end_matches(':').to_ascii_lowercase();
    matches!(
        key.as_str(),
        "tax invoice"
            | "invoice"
            | "bill"
            | "supplier bill"
            | "quotation"
            | "quote"
            | "proforma"
            | "proforma invoice"
            | "statement"
            | "supplier statement"
            | "curriculum vitae"
            | "resume"
            | "cv"
    )
}

fn labelled(line: &str) -> Option<(String, String)> {
    let (label, value) = line.split_once(':')?;
    let label = normalize_header(label);
    let value = value.trim();
    if label.is_empty() || value.is_empty() || label.len() > 40 {
        return None;
    }
    Some((label, value.to_owned()))
}

fn grid_sheet(name: &str, rows: Vec<Vec<String>>) -> Sheet {
    let width = rows.iter().map(Vec::len).max().unwrap_or(0);
    Sheet {
        name: name.to_owned(),
        kind: "worksheet".to_owned(),
        notes: vec!["The PDF text was read into columns on this computer.".to_owned()],
        rows: rows
            .into_iter()
            .enumerate()
            .map(|(index, row)| SourceRow {
                number: index + 1,
                hidden: false,
                cells: (0..width)
                    .map(|column| {
                        row.get(column)
                            .filter(|value| !value.is_empty())
                            .map(|value| Cell::text(value.clone()))
                            .unwrap_or_else(Cell::empty)
                    })
                    .collect(),
            })
            .collect(),
    }
}

struct PdfPage {
    number: usize,
    text: String,
}

fn too_many_pages() -> ParseFailure {
    ParseFailure::new(
        "too_many_pages",
        "The PDF has more than 30 pages, so it was not read. Split it into files of 30 pages or fewer. A sales or purchase register should be imported from its Excel or CSV export.",
    )
}

/// A Vyapar-style "Sale Report" lists every transaction of a period. It is
/// not one invoice, and reading it as one would give an empty document.
fn is_sales_register(pages: &[(usize, String, bool)]) -> bool {
    pages.iter().any(|(_, text, _)| {
        text.lines().take(40).any(|line| {
            let line = line.trim().to_ascii_lowercase();
            line == "sale report" || line == "sales report" || line.starts_with("sale report ")
        })
    })
}

fn pdf_pages(bytes: &[u8]) -> Result<Vec<PdfPage>, ParseFailure> {
    let text = String::from_utf8_lossy(bytes);
    let mut page_objects = Vec::new();
    let mut search = 0usize;
    while let Some(found) = text[search..].find("/Type") {
        let at = search + found;
        if pdf_name_after_type(&text, at) == Some("/Page") {
            page_objects.push(at);
        }
        search = at + 5;
        if page_objects.len() > MAX_PAGES {
            break;
        }
    }
    // The limit is checked on the page objects, before any text is read or
    // pages are merged. A merged text block would otherwise count as one page.
    if page_objects.len() > MAX_PAGES {
        return Err(too_many_pages());
    }
    let page_count = page_objects.len().max(1);
    let mut streams = Vec::new();
    let mut index = 0usize;
    let raw = bytes;
    while let Some(found) = find_bytes(raw, b"stream", index) {
        let mut start = found + 6;
        if raw.get(start) == Some(&b'\r') {
            start += 1;
        }
        if raw.get(start) == Some(&b'\n') {
            start += 1;
        }
        let Some(end) = find_bytes(raw, b"endstream", start) else {
            break;
        };
        let dict_start = index.min(raw.len());
        let dict_end = found.min(raw.len());
        let dictionary = String::from_utf8_lossy(&raw[dict_start..dict_end]);
        if dictionary.contains("/Subtype") && dictionary.contains("Image") {
            index = end + 9;
            continue;
        }
        if dictionary.contains("/FlateDecode") {
            let mut decoder = ZlibDecoder::new(&raw[start..end]);
            let mut inflated = Vec::new();
            if decoder.read_to_end(&mut inflated).is_ok()
                && inflated.len() as u64 <= MAX_UNCOMPRESSED
            {
                streams.push(String::from_utf8_lossy(&inflated).into_owned());
            }
        } else if !dictionary.contains("/Filter") {
            streams.push(String::from_utf8_lossy(&raw[start..end]).into_owned());
        }
        index = end + 9;
    }
    if streams.is_empty() && page_objects.is_empty() {
        // No page and no content stream: this is not a scanned page, the file
        // is damaged or is not really a PDF.
        return Err(ParseFailure::new(
            "damaged_file",
            "The PDF is damaged: Zoom found no pages in it. Export it again from the program that made it.",
        ));
    }
    if streams.is_empty() && page_count > 0 {
        return Ok((1..=page_count)
            .map(|number| PdfPage {
                number,
                text: String::new(),
            })
            .collect());
    }
    let texts: Vec<String> = streams
        .into_iter()
        .map(|stream| pdf_text(&stream))
        .collect();
    let joined = texts.join("\n");
    if page_count <= 1 {
        return Ok(vec![PdfPage {
            number: 1,
            text: joined,
        }]);
    }
    let chunks: Vec<&str> = if texts.len() == page_count {
        texts.iter().map(String::as_str).collect()
    } else {
        vec![joined.as_str()]
    };
    if chunks.len() == 1 && page_count > 1 {
        return Ok(vec![PdfPage {
            number: 1,
            text: format!(
                "{joined}\n\nZoom could not separate these {page_count} pages cleanly. Select pages again after checking the text, or upload a spreadsheet."
            ),
        }]);
    }
    Ok(chunks
        .into_iter()
        .enumerate()
        .map(|(index, text)| PdfPage {
            number: index + 1,
            text: text.to_owned(),
        })
        .collect())
}

fn pdf_name_after_type(text: &str, at: usize) -> Option<&str> {
    let rest = text.get(at + "/Type".len()..)?.trim_start();
    if !rest.starts_with('/') {
        return None;
    }
    let end = rest[1..]
        .find(|character: char| !character.is_ascii_alphanumeric())
        .map(|index| index + 1)
        .unwrap_or(rest.len());
    Some(&rest[..end])
}

fn find_bytes(haystack: &[u8], needle: &[u8], from: usize) -> Option<usize> {
    haystack[from..]
        .windows(needle.len())
        .position(|window| window == needle)
        .map(|position| position + from)
}

fn language_hits(text: &str) -> usize {
    const WORDS: &[&str] = &[
        "the",
        "and",
        "for",
        "policy",
        "vehicle",
        "insurance",
        "date",
        "number",
        "name",
        "from",
        "with",
        "cover",
    ];
    text.split_whitespace()
        .filter(|token| {
            let word: String = token
                .chars()
                .filter(|character| character.is_ascii_alphabetic())
                .flat_map(|character| character.to_lowercase())
                .collect();
            WORDS.contains(&word.as_str())
        })
        .count()
}

fn clearer_pdf_text(bytes: &[u8], current: &[(i32, String)]) -> Option<Vec<(i32, String)>> {
    let current_hits = current
        .iter()
        .map(|(_, text)| language_hits(text))
        .sum::<usize>();
    let folder = TempWork::new().ok()?;
    let pdf = folder.0.join("source.pdf");
    std::fs::write(&pdf, bytes).ok()?;
    let output = run_command(
        Command::new(tool_path("pdftotext"))
            .arg("-layout")
            .arg(&pdf)
            .arg("-"),
        Duration::from_secs(15),
    )
    .ok()?;
    if !output.status.success() {
        return None;
    }
    let text = String::from_utf8_lossy(&output.stdout);
    let pages = text
        .split('\u{000c}')
        .map(str::trim)
        .filter(|page| !page.is_empty())
        .enumerate()
        .map(|(index, page)| ((index + 1) as i32, page.to_owned()))
        .take(8)
        .collect::<Vec<_>>();
    let hits = pages
        .iter()
        .map(|(_, page)| language_hits(page))
        .sum::<usize>();
    if hits < current_hits {
        return None;
    }
    Some(pages)
}

fn pdf_text(stream: &str) -> String {
    let mut output = String::new();
    let chars: Vec<char> = stream.chars().collect();
    let mut index = 0;
    while index < chars.len() {
        if chars[index] == '(' {
            let (text, next) = pdf_literal(&chars, index + 1);
            output.push_str(&text);
            let gap_end = chars[next..]
                .iter()
                .position(|character| *character == '(')
                .map(|position| next + position)
                .unwrap_or(chars.len());
            let gap: String = chars[next..gap_end].iter().collect();
            if pdf_gap_breaks_line(&gap) {
                output.push('\n');
            } else if !text.ends_with(char::is_whitespace) {
                output.push(' ');
            }
            index = next;
            continue;
        }
        index += 1;
    }
    output
}

fn pdf_gap_breaks_line(gap: &str) -> bool {
    gap.contains("T*") || gap.contains("Td") || gap.contains("TD") || gap.contains('\'')
}

fn pdf_literal(chars: &[char], mut index: usize) -> (String, usize) {
    let mut text = String::new();
    while index < chars.len() {
        let character = chars[index];
        if character == '\\' && index + 1 < chars.len() {
            text.push(chars[index + 1]);
            index += 2;
            continue;
        }
        if character == ')' {
            return (text, index + 1);
        }
        text.push(character);
        index += 1;
    }
    (text, index)
}

fn text_is_readable(text: &str) -> bool {
    let meaningful = text
        .chars()
        .filter(|character| {
            character.is_alphanumeric() || character.is_whitespace() || is_arabic(*character)
        })
        .count();
    let total = text
        .chars()
        .filter(|character| !character.is_whitespace())
        .count();
    total == 0 || meaningful * 100 / total.max(1) >= 60
}

fn is_arabic(character: char) -> bool {
    ('\u{0600}'..='\u{06FF}').contains(&character)
}

fn parse_image(bytes: &[u8], format: ImageFormat, label: &str) -> Result<ParsedFile, ParseFailure> {
    let expected = match format {
        ImageFormat::Jpeg => bytes.starts_with(&[0xFF, 0xD8, 0xFF]),
        ImageFormat::Png => bytes.starts_with(b"\x89PNG\r\n\x1a\n"),
        _ => false,
    };
    if !expected || !decode_image(format, bytes) {
        return Err(ParseFailure::new(
            "damaged_file",
            format!("This {label} file is damaged or is not a {label}. Export it again."),
        ));
    }
    if !command_ok("tesseract", &["--version"]) {
        return Ok(attachment_only(
            label,
            &format!(
                "The {label} file was checked, but Tesseract is not installed, so no text was read. {OCR_SETUP} You can store the image with Upload attachment. No records were created."
            ),
        ));
    }
    match ocr_image(bytes, label) {
        Ok(text) => {
            let lines = text.lines.into_iter().map(|line| vec![line.text]).collect();
            let mut sheet = sheet_from_text_rows("OCR", "page", lines);
            sheet.notes = text.notes;
            Ok(ParsedFile {
                format: label.to_owned(),
                sheets: vec![sheet],
                warnings: vec![
                    "OCR text is a reading, not a source of record. Uncertain words are flagged. Correct them before import."
                        .to_owned(),
                ],
                attachment_only: false,
                attachment_reason: String::new(),
            })
        }
        Err(message) => Ok(attachment_only(label, &message)),
    }
}

pub struct OcrLine {
    pub text: String,
}

pub struct OcrText {
    pub lines: Vec<OcrLine>,
    pub notes: Vec<String>,
}

/// A PDF page with no text layer is rasterized. Image uploads are a separate path.
pub fn pdf_needs_rasterizer(bytes: &[u8]) -> bool {
    pdf_pages(bytes)
        .map(|pages| pages.iter().any(|page| page.text.trim().is_empty()))
        .unwrap_or(false)
}

pub fn document_pages(bytes: &[u8], content_type: &str) -> Result<Vec<(i32, String)>, String> {
    match content_type {
        "application/pdf" => {
            let pages = pdf_pages(bytes).map_err(|error| error.message)?;
            let mut read = Vec::new();
            for page in pages.into_iter().take(8) {
                let mut text = page.text;
                if text.trim().is_empty() {
                    if let Ok(ocr) = ocr_pdf_page(bytes, page.number) {
                        text = ocr
                            .lines
                            .into_iter()
                            .map(|line| line.text)
                            .collect::<Vec<_>>()
                            .join("\n");
                    }
                }
                read.push((page.number as i32, text));
            }
            if read.iter().all(|(_, text)| text.trim().is_empty()) {
                Err("This PDF has no text layer Zoom can read on this computer. Nothing was guessed and the file was not sent out.".to_owned())
            } else if let Some(clearer) = clearer_pdf_text(bytes, &read) {
                Ok(clearer)
            } else {
                Ok(read)
            }
        }
        "image/jpeg" | "image/png" => {
            let text = local_document_text(bytes, content_type)?;
            Ok(vec![(1, text)])
        }
        _ => Err("Use a PDF, JPEG, or PNG. The file stays on this computer.".to_owned()),
    }
}

pub fn local_document_text(bytes: &[u8], content_type: &str) -> Result<String, String> {
    match content_type {
        "application/pdf" => {
            let pages = pdf_pages(bytes).map_err(|error| error.message)?;
            let text = pages
                .into_iter()
                .map(|page| page.text)
                .collect::<Vec<_>>()
                .join("\n");
            let trimmed = text.trim();
            if trimmed.is_empty() {
                match ocr_pdf_page(bytes, 1) {
                    Ok(read) => {
                        let text = read
                            .lines
                            .into_iter()
                            .map(|line| line.text)
                            .collect::<Vec<_>>()
                            .join("\n");
                        if text.trim().is_empty() {
                            Err("This PDF has no text layer Zoom can read on this computer. Nothing was guessed and the file was not sent out.".to_owned())
                        } else {
                            Ok(text)
                        }
                    }
                    Err(message) => Err(message),
                }
            } else {
                Ok(trimmed.to_owned())
            }
        }
        "image/jpeg" | "image/png" => {
            let suffix = if content_type.ends_with("png") {
                "png"
            } else {
                "jpg"
            };
            let read = ocr_image(bytes, suffix)?;
            let text = read
                .lines
                .into_iter()
                .map(|line| line.text)
                .collect::<Vec<_>>()
                .join("\n");
            if text.trim().is_empty() {
                Err("No text was read from this image. Nothing was guessed.".to_owned())
            } else {
                Ok(text)
            }
        }
        _ => Err("Use a PDF, JPEG, or PNG. The file stays on this computer.".to_owned()),
    }
}

pub fn ocr_image(bytes: &[u8], suffix: &str) -> Result<OcrText, String> {
    if !command_ok("tesseract", &["--version"]) {
        return Err(OCR_SETUP.to_owned());
    }
    let folder = TempWork::new()?;
    let path = ocr_input(&folder, bytes, suffix)?;
    let first = run_tesseract(&path, "6")?;
    let first_text = parse_ocr_tsv(&first)?;
    if !vehicle_photo_needs_another_pass(&ocr_plain(&first_text)) {
        return Ok(first_text);
    }
    let second = run_tesseract(&path, "4")?;
    let second_text = parse_ocr_tsv(&second)?;
    if vehicle_read_score(&ocr_plain(&second_text)) > vehicle_read_score(&ocr_plain(&first_text)) {
        Ok(second_text)
    } else {
        Ok(first_text)
    }
}

fn ocr_input(folder: &TempWork, bytes: &[u8], suffix: &str) -> Result<PathBuf, String> {
    if let Some(prepared) = enlarge_for_ocr(bytes) {
        let path = folder.0.join("page.png");
        std::fs::write(&path, prepared)
            .map_err(|_| "The image could not be prepared for OCR.".to_owned())?;
        return Ok(path);
    }
    let path = folder.0.join(format!("page.{suffix}"));
    std::fs::write(&path, bytes)
        .map_err(|_| "The image could not be prepared for OCR.".to_owned())?;
    Ok(path)
}

fn enlarge_for_ocr(bytes: &[u8]) -> Option<Vec<u8>> {
    let decoded = ImageReader::new(Cursor::new(bytes))
        .with_guessed_format()
        .ok()?
        .decode()
        .ok()?;
    if decoded.width() >= 1400 || decoded.height() >= 1800 {
        return None;
    }
    let scale = (1400.0 / decoded.width().max(1) as f32).clamp(1.5, 3.0);
    let width = (decoded.width() as f32 * scale).round() as u32;
    let height = (decoded.height() as f32 * scale).round() as u32;
    let enlarged = decoded.resize(width, height, image::imageops::FilterType::CatmullRom);
    let mut output = Cursor::new(Vec::new());
    enlarged.write_to(&mut output, ImageFormat::Png).ok()?;
    Some(output.into_inner())
}

fn ocr_plain(text: &OcrText) -> String {
    text.lines
        .iter()
        .map(|line| line.text.as_str())
        .collect::<Vec<_>>()
        .join("\n")
}

fn vehicle_photo_needs_another_pass(text: &str) -> bool {
    let lower = text.to_ascii_lowercase();
    let vehicle = lower.contains("vehicle registration")
        || lower.contains("vehicle renewal")
        || lower.contains("directorate of traffic")
        || lower.contains("motor insurance")
        || lower.contains("insurance certificate")
        || lower.contains("takaful");
    vehicle && vehicle_read_score(&lower) < 16
}

fn vehicle_read_score(text: &str) -> i32 {
    let tokens: Vec<&str> = text.split_whitespace().collect();
    let mut score = 0;
    if tokens.iter().any(|token| {
        let token = token.trim_matches(|character: char| {
            matches!(
                character,
                ',' | ';' | ':' | '.' | '(' | ')' | '*' | '[' | ']'
            )
        });
        token.matches('/').count() == 2
            && token.split('/').all(|part| {
                !part.is_empty() && part.chars().all(|character| character.is_ascii_digit())
            })
    }) {
        score += 8;
    }
    for pair in tokens.windows(2) {
        let plate = pair[0].trim_matches(|character: char| matches!(character, '|' | ':' | '.'));
        let kind = pair[1].trim_matches(|character: char| matches!(character, '|' | ':' | '.'));
        if (5..=8).contains(&plate.len())
            && plate.chars().all(|character| character.is_ascii_digit())
            && matches!(
                kind.to_ascii_lowercase().as_str(),
                "private" | "commercial" | "taxi" | "bus" | "motorcycle"
            )
        {
            score += 8;
        }
    }
    score
}

pub fn ocr_pdf_page(bytes: &[u8], page: usize) -> Result<OcrText, String> {
    if page == 0 || page > MAX_PAGES {
        return Err("Choose a page from 1 to 30.".to_owned());
    }
    if !command_ok("pdftoppm", &["-v"]) && !command_ok("pdftoppm", &["-h"]) {
        return Err(SCAN_SETUP.to_owned());
    }
    if !command_ok("tesseract", &["--version"]) {
        return Err(OCR_SETUP.to_owned());
    }
    let folder = TempWork::new()?;
    let pdf = folder.0.join("source.pdf");
    std::fs::write(&pdf, bytes).map_err(|_| "The PDF could not be prepared.".to_owned())?;
    let prefix = folder.0.join("page");
    let status = Command::new(tool_path("pdftoppm"))
        .arg("-png")
        .arg("-f")
        .arg(page.to_string())
        .arg("-l")
        .arg(page.to_string())
        .arg("-r")
        .arg("150")
        .arg(&pdf)
        .arg(&prefix)
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map_err(|_| SCAN_SETUP.to_owned())?;
    if !status.success() {
        return Err(
            "Poppler could not render that page. The page was not sent anywhere.".to_owned(),
        );
    }
    let rendered = std::fs::read_dir(&folder.0)
        .ok()
        .and_then(|entries| {
            entries.filter_map(Result::ok).find_map(|entry| {
                let name = entry.file_name();
                let name = name.to_string_lossy();
                if name.ends_with(".png") {
                    Some(entry.path())
                } else {
                    None
                }
            })
        })
        .ok_or_else(|| "The selected page did not produce an image.".to_owned())?;
    let output = run_tesseract(&rendered, "6")?;
    parse_ocr_tsv(&output)
}

struct TempWork(PathBuf);

impl TempWork {
    fn new() -> Result<Self, String> {
        let path = std::env::temp_dir().join(format!("zoom-import-{}", Uuid::new_v4()));
        std::fs::create_dir_all(&path)
            .map_err(|_| "A temporary folder could not be created.".to_owned())?;
        Ok(Self(path))
    }
}

impl Drop for TempWork {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn run_tesseract(image: &std::path::Path, page_mode: &str) -> Result<String, String> {
    let languages = [("eng+ara", true), ("eng", false)];
    let mut last = OCR_SETUP.to_owned();
    for (language, arabic) in languages {
        match run_command(
            Command::new(tool_path("tesseract"))
                .arg(image)
                .arg("stdout")
                .arg("-l")
                .arg(language)
                .arg("--psm")
                .arg(page_mode)
                .arg("tsv"),
            Duration::from_secs(20),
        ) {
            Ok(output) if output.status.success() => {
                let text = String::from_utf8_lossy(&output.stdout).into_owned();
                if !arabic && language == "eng" {
                    return Ok(format!("arabic-data-missing\n{text}"));
                }
                return Ok(text);
            }
            Ok(output) => last = String::from_utf8_lossy(&output.stderr).into_owned(),
            Err(message) => last = message,
        }
    }
    if last.trim().is_empty() {
        Err(OCR_SETUP.to_owned())
    } else {
        Err(format!("Tesseract did not read this image. {OCR_SETUP}"))
    }
}

fn run_command(command: &mut Command, timeout: Duration) -> Result<std::process::Output, String> {
    let mut child = command
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|_| "The local tool could not be started.".to_owned())?;
    let started = Instant::now();
    loop {
        match child.try_wait() {
            Ok(Some(_)) => {
                return child
                    .wait_with_output()
                    .map_err(|_| "The local tool did not finish.".to_owned());
            }
            Ok(None) if started.elapsed() > timeout => {
                let _ = child.kill();
                return Err(
                    "Reading the page took too long and was stopped. Try fewer pages.".to_owned(),
                );
            }
            Ok(None) => thread::sleep(Duration::from_millis(50)),
            Err(_) => return Err("The local tool could not be watched.".to_owned()),
        }
    }
}

fn parse_ocr_tsv(text: &str) -> Result<OcrText, String> {
    let arabic_missing = text.starts_with("arabic-data-missing");
    let body = text.trim_start_matches("arabic-data-missing\n");
    let mut groups: Vec<(String, String, bool)> = Vec::new();
    for line in body.lines().skip(1) {
        let columns: Vec<&str> = line.split('\t').collect();
        if columns.len() < 12 || (columns[0] != "5" && columns[0] != "word") {
            continue;
        }
        let key = format!(
            "{}:{}:{}:{}",
            columns[1], columns[2], columns[3], columns[4]
        );
        let confidence: f32 = columns[10].parse().unwrap_or(-1.0);
        let word = columns[11].trim();
        if word.is_empty() {
            continue;
        }
        let uncertain = (0.0..70.0).contains(&confidence);
        if let Some(existing) = groups.iter_mut().find(|(id, _, _)| id == &key) {
            existing.1.push(' ');
            existing.1.push_str(word);
            existing.2 |= uncertain;
        } else {
            groups.push((key, word.to_owned(), uncertain));
        }
    }
    if groups.is_empty() {
        return Err(
            "Tesseract did not read any words. Type the values in the review, or upload a spreadsheet. No text was invented."
                .to_owned(),
        );
    }
    let mut notes = Vec::new();
    if groups.iter().any(|(_, _, uncertain)| *uncertain) {
        notes.push(
            "Some words were hard to read and are marked. Compare them with the image before import."
                .to_owned(),
        );
    }
    if arabic_missing {
        notes.push(
            "Arabic trained data was not found, so only English data was used. Install ara.traineddata and read the page again."
                .to_owned(),
        );
    }
    Ok(OcrText {
        lines: groups
            .into_iter()
            .map(|(_, text, uncertain)| OcrLine {
                text: if uncertain {
                    format!("[review] {text}")
                } else {
                    text
                },
            })
            .collect(),
        notes,
    })
}

fn find_tool(dir: &std::path::Path, program: &str, depth: u8) -> Option<std::path::PathBuf> {
    if depth > 4 || !dir.is_dir() {
        return None;
    }
    let named = dir.join(format!("{program}.exe"));
    if named.is_file() {
        return Some(named);
    }
    let nested = dir
        .join("Library")
        .join("bin")
        .join(format!("{program}.exe"));
    if nested.is_file() {
        return Some(nested);
    }
    let entries = std::fs::read_dir(dir).ok()?;
    for entry in entries.filter_map(Result::ok) {
        let path = entry.path();
        if path.is_dir() {
            if let Some(found) = find_tool(&path, program, depth + 1) {
                return Some(found);
            }
        }
    }
    None
}

fn command_ok(program: &str, args: &[&str]) -> bool {
    Command::new(tool_path(program))
        .args(args)
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map(|status| status.success())
        .unwrap_or(false)
}

fn tool_path(program: &str) -> std::path::PathBuf {
    if let Some(found) = std::env::var_os("PATH").and_then(|path| {
        std::env::split_paths(&path).find_map(|dir| {
            let candidate = dir.join(format!("{program}.exe"));
            candidate.is_file().then_some(candidate)
        })
    }) {
        return found;
    }
    let roots = [
        std::path::PathBuf::from(r"C:\Program Files\Tesseract-OCR"),
        std::path::PathBuf::from(r"C:\Program Files\poppler\Library\bin"),
        std::path::PathBuf::from(r"C:\Program Files\poppler\bin"),
    ];
    for root in roots {
        let candidate = root.join(format!("{program}.exe"));
        if candidate.is_file() {
            return candidate;
        }
    }
    if let Ok(local) = std::env::var("LOCALAPPDATA") {
        let packages = std::path::PathBuf::from(local).join(r"Microsoft\WinGet\Packages");
        if let Some(found) = find_tool(&packages, program, 0) {
            return found;
        }
    }
    std::path::PathBuf::from(format!("{program}.exe"))
}

fn decode_image(format: ImageFormat, bytes: &[u8]) -> bool {
    let mut reader = ImageReader::new(Cursor::new(bytes));
    reader.set_format(format);
    let mut limits = Limits::default();
    limits.max_alloc = Some(32 * 1024 * 1024);
    limits.max_image_width = Some(10_000);
    limits.max_image_height = Some(10_000);
    reader.limits(limits);
    reader.decode().is_ok()
}

fn too_many_rows() -> ParseFailure {
    ParseFailure::new(
        "too_many_rows",
        "The file has more than 5,000 rows. Split it into smaller files.",
    )
}

fn too_many_columns() -> ParseFailure {
    ParseFailure::new(
        "too_many_columns",
        "The file has more than 40 columns. Remove unused columns and upload it again.",
    )
}

fn text_has_formula(rows: &[SourceRow]) -> bool {
    rows.iter().any(|row| {
        row.cells.iter().any(|cell| {
            let trimmed = cell.value.trim_start();
            trimmed.starts_with('=') || trimmed.starts_with('@')
        })
    })
}

pub fn excel_serial_to_iso(raw: &str) -> Option<String> {
    let serial: i64 = raw.trim().parse().ok()?;
    if !(1..=2958465).contains(&serial) || serial == 60 {
        return None;
    }
    let adjusted = if serial > 60 { serial - 1 } else { serial };
    let shifted = adjusted + 693_594;
    let era = if shifted >= 0 {
        shifted
    } else {
        shifted - 146_096
    };
    let era_day = (era % 146_097 + 146_097) % 146_097;
    let year_of_era = (era_day - era_day / 1_460 + era_day / 36_524 - era_day / 146_096) / 365;
    let day_of_year = era_day - (365 * year_of_era + year_of_era / 4 - year_of_era / 100);
    let month_part = (5 * day_of_year + 2) / 153;
    let day = day_of_year - (153 * month_part + 2) / 5 + 1;
    let month = month_part + if month_part < 10 { 3 } else { -9 };
    let year = year_of_era + if month <= 2 { 1 } else { 0 };
    if !(1900..=2200).contains(&year) {
        return None;
    }
    Some(format!("{year:04}-{month:02}-{day:02}"))
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum DateOrder {
    Dmy,
    Mdy,
    Ymd,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DateRead {
    pub original: String,
    pub iso: String,
    pub ambiguous: bool,
    pub other: String,
}

pub fn read_date(
    original: &str,
    order: Option<DateOrder>,
    kind: CellKind,
) -> Result<DateRead, ParseFailure> {
    let trimmed = original.trim();
    if trimmed.is_empty() {
        return Err(ParseFailure::new("date", "The date is empty."));
    }
    if kind == CellKind::Date || looks_iso(trimmed) {
        let iso = normalize_iso(trimmed)
            .ok_or_else(|| ParseFailure::new("date", format!("{trimmed} is not a real date.")))?;
        return Ok(DateRead {
            original: trimmed.to_owned(),
            iso,
            ambiguous: false,
            other: String::new(),
        });
    }
    if kind == CellKind::Number {
        return Err(ParseFailure::new(
            "excel_date",
            format!(
                "{trimmed} is a spreadsheet number. Confirm that it is an Excel date before it is converted. Zoom will not guess."
            ),
        ));
    }
    let normalized = ascii_digits(trimmed);
    let parts: Vec<&str> = normalized.split(['/', '-', '.']).collect();
    if parts.len() != 3 {
        return Err(ParseFailure::new(
            "date",
            format!(
                "{trimmed} is not a date Zoom can read. Use a day, month, and year, or YYYY-MM-DD."
            ),
        ));
    }
    let numbers: Vec<u32> = parts
        .iter()
        .map(|part| {
            part.parse()
                .map_err(|_| ParseFailure::new("date", format!("{trimmed} is not a date.")))
        })
        .collect::<Result<_, _>>()?;
    let (year, left, right) = if numbers[0] > 31 {
        (numbers[0], numbers[1], numbers[2])
    } else if numbers[2] > 31 {
        (numbers[2], numbers[0], numbers[1])
    } else {
        return Err(ParseFailure::new(
            "date",
            format!("{trimmed} does not show which number is the year."),
        ));
    };
    let year = if year < 100 { 2000 + year } else { year };
    let (day, month, other_day, other_month, ambiguous) = match order {
        Some(DateOrder::Ymd) => (right, left, 0, 0, false),
        Some(DateOrder::Dmy) => (left, right, 0, 0, false),
        Some(DateOrder::Mdy) => (right, left, 0, 0, false),
        None if left > 12 && right <= 12 => (left, right, 0, 0, false),
        None if right > 12 && left <= 12 => (right, left, 0, 0, false),
        None if left == right => (left, right, 0, 0, false),
        None => (left, right, right, left, true),
    };
    let iso = calendar_date(year, month, day)
        .ok_or_else(|| ParseFailure::new("date", format!("{trimmed} is not a real date.")))?;
    if ambiguous {
        let other = calendar_date(year, other_month, other_day).unwrap_or_default();
        return Err(ParseFailure::new(
            "ambiguous_date",
            format!(
                "{trimmed} could be {iso} or {other}. Choose day/month or month/day. Nothing was chosen for you."
            ),
        ));
    }
    Ok(DateRead {
        original: trimmed.to_owned(),
        iso,
        ambiguous: false,
        other: String::new(),
    })
}

fn looks_iso(value: &str) -> bool {
    let bytes = value.as_bytes();
    bytes.len() >= 10
        && bytes[4] == b'-'
        && bytes[7] == b'-'
        && bytes[..4].iter().all(u8::is_ascii_digit)
}

fn normalize_iso(value: &str) -> Option<String> {
    let mut parts = value.split('-');
    let year: u32 = parts.next()?.parse().ok()?;
    let month: u32 = parts.next()?.parse().ok()?;
    let day: u32 = parts.next()?.parse().ok()?;
    calendar_date(year, month, day)
}

fn calendar_date(year: u32, month: u32, day: u32) -> Option<String> {
    if !(1900..=2200).contains(&year) || !(1..=12).contains(&month) {
        return None;
    }
    let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0);
    let max_day = match month {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        4 | 6 | 9 | 11 => 30,
        2 if leap => 29,
        2 => 28,
        _ => 0,
    };
    if day == 0 || day > max_day {
        return None;
    }
    Some(format!("{year:04}-{month:02}-{day:02}"))
}

pub fn ascii_digits(value: &str) -> String {
    value
        .chars()
        .map(|character| match character {
            '٠'..='٩' => {
                char::from_u32('0' as u32 + (character as u32 - '٠' as u32)).unwrap_or(character)
            }
            '۰'..='۹' => {
                char::from_u32('0' as u32 + (character as u32 - '۰' as u32)).unwrap_or(character)
            }
            _ => character,
        })
        .collect()
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AmountRead {
    pub original: String,
    pub canonical: String,
    pub negative: bool,
    pub difference: String,
    pub currency: Option<String>,
}

pub fn read_amount(
    original: &str,
    decimal_separator: char,
    thousands_separator: char,
) -> Result<AmountRead, ParseFailure> {
    read_amount_in(
        original,
        decimal_separator,
        thousands_separator,
        None,
        false,
    )
}

pub fn read_amount_in(
    original: &str,
    decimal_separator: char,
    thousands_separator: char,
    dollar_currency: Option<&str>,
    dollar_confirmed: bool,
) -> Result<AmountRead, ParseFailure> {
    let trimmed = ascii_digits(original.trim());
    if trimmed.is_empty() {
        return Err(ParseFailure::new("amount", "The amount is empty."));
    }
    if trimmed.contains('=') {
        return Err(ParseFailure::new(
            "formula_values_required",
            "This amount is formula text. Save a values-only file. Zoom does not calculate it.",
        ));
    }
    let mut body = trimmed.replace([' ', '\u{00A0}', '\u{066C}'], "");
    for word in ["BHD", "BD", "د.ب", "BahrainiDinar"] {
        if body.contains(word) {
            body = body.replace(word, "");
        }
    }
    let currency = match named_currency(&body, dollar_currency, dollar_confirmed) {
        Ok(code) => code,
        Err((code, message)) => return Err(ParseFailure::new(code, message)),
    };
    if let Some(code) = currency.as_deref() {
        let upper = body.to_ascii_uppercase();
        if let Some(start) = upper.find(code) {
            body.replace_range(start..start + code.len(), "");
        }
        body = body.replace(['$', '€', '£'], "");
    }
    let negative = body.starts_with('(') && body.ends_with(')');
    if negative {
        body = body
            .trim_start_matches('(')
            .trim_end_matches(')')
            .to_owned();
    }
    if body.starts_with('-') {
        return Err(ParseFailure::new(
            "negative_amount",
            format!(
                "{original} is negative. A negative invoice, bill, or payment is not created. Classify a credit note or refund on its own screen."
            ),
        ));
    }
    body.retain(|character| {
        character.is_ascii_digit()
            || character == decimal_separator
            || character == thousands_separator
    });
    if body.is_empty() {
        return Err(ParseFailure::new(
            "amount",
            format!("{original} is not an amount in BHD."),
        ));
    }
    let canonical_body = if thousands_separator != '\0' && body.contains(thousands_separator) {
        let fraction = body.rsplit(decimal_separator).next().unwrap_or("");
        if body.matches(decimal_separator).count() > 1
            || (decimal_separator != thousands_separator
                && body.matches(thousands_separator).count() > 0
                && fraction.contains(thousands_separator))
        {
            return Err(ParseFailure::new(
                "amount_format",
                format!(
                    "{original} does not match the decimal and thousands separators you chose."
                ),
            ));
        }
        let without = body.replace(thousands_separator, "");
        if decimal_separator == '.' {
            without
        } else {
            without.replace(decimal_separator, ".")
        }
    } else if body.contains(decimal_separator) {
        body.replace(decimal_separator, ".")
    } else {
        body
    };
    if canonical_body.matches('.').count() > 1 {
        return Err(ParseFailure::new(
            "amount_format",
            format!("Choose the decimal separator for {original} before it is read."),
        ));
    }
    let scale = canonical_body.split('.').nth(1).map(str::len).unwrap_or(0);
    let parsed = Decimal::from_str_exact(&canonical_body)
        .map_err(|_| ParseFailure::new("amount", format!("{original} is not an amount in BHD.")))?;
    if parsed.is_sign_negative() {
        return Err(ParseFailure::new(
            "negative_amount",
            format!("{original} is negative. Classify a credit note or refund separately."),
        ));
    }
    if let Some(code) = currency.clone().filter(|code| code != "BHD") {
        let minor = crate::currencies::find(&code)
            .and_then(|entry| entry.minor_units)
            .unwrap_or(2);
        let rounded = parsed.round_dp_with_strategy(
            minor as u32,
            rust_decimal::RoundingStrategy::MidpointAwayFromZero,
        );
        let gap = (parsed - rounded).abs().normalize().to_string();
        if scale > minor as usize && !amount_difference_is_noise(&gap) {
            return Err(ParseFailure::new(
                "currency_scale",
                format!(
                    "{original} has more decimal places than {code} allows. It was not rounded."
                ),
            ));
        }
        return Ok(AmountRead {
            original: original.trim().to_owned(),
            canonical: crate::currencies::format_foreign(rounded, minor),
            negative: false,
            difference: String::new(),
            currency: Some(code),
        });
    }
    let rounded =
        parsed.round_dp_with_strategy(3, rust_decimal::RoundingStrategy::MidpointAwayFromZero);
    let gap = (parsed - rounded).abs().normalize().to_string();
    // A stored spreadsheet number such as 195.37700000000001 is 195.377.
    // A real extra digit, such as 0.0001, is still reported.
    let difference = if scale > 3 && !amount_difference_is_noise(&gap) {
        gap
    } else {
        String::new()
    };
    let mut scaled = rounded;
    if scaled.scale() < 3 {
        scaled.rescale(3);
    }
    if negative {
        return Err(ParseFailure::new(
            "negative_amount",
            format!(
                "{original} is shown in parentheses, so it is negative. It was not imported as an invoice or payment."
            ),
        ));
    }
    Ok(AmountRead {
        original: original.trim().to_owned(),
        canonical: scaled.to_string(),
        negative: false,
        difference,
        currency: None,
    })
}

fn named_currency(
    body: &str,
    dollar_currency: Option<&str>,
    dollar_confirmed: bool,
) -> Result<Option<String>, (&'static str, String)> {
    let upper = body.to_ascii_uppercase();
    let mut word = String::new();
    let mut found = None;
    for character in upper.chars().chain(std::iter::once(' ')) {
        if character.is_ascii_alphabetic() {
            word.push(character);
            continue;
        }
        if word.len() == 3 {
            if let Some(entry) = crate::currencies::find(&word) {
                if found.is_some() && found.as_deref() != Some(word.as_str()) {
                    return Err((
                        "currency_required",
                        "This amount names more than one currency. Choose one currency for the document.".to_owned(),
                    ));
                }
                if entry.kind != crate::iso4217::Kind::Ordinary {
                    return Err(("not_a_currency", crate::currencies::describe(&word)));
                }
                found = Some(word.clone());
            }
        }
        word.clear();
    }
    for (symbol, code) in [("€", "EUR"), ("£", "GBP")] {
        if body.contains(symbol) {
            if found.is_some() && found.as_deref() != Some(code) {
                return Err((
                    "currency_required",
                    "This amount names more than one currency. Choose one currency for the document.".to_owned(),
                ));
            }
            found = Some(code.to_owned());
        }
    }
    if body.contains('$') && found.is_none() {
        let mapped = dollar_currency
            .map(str::trim)
            .filter(|value| !value.is_empty())
            .map(str::to_ascii_uppercase);
        return match mapped {
            Some(code) if dollar_confirmed => {
                match crate::currencies::resolve_dollar(body, Some(code.as_str())) {
                    Ok(Some(resolved)) => Ok(Some(resolved)),
                    Ok(None) => Err((
                        "currency_required",
                        crate::currencies::dollar_message().to_owned(),
                    )),
                    Err(error) => Err((error, crate::currencies::user_message(error).to_owned())),
                }
            }
            Some(code) => Err((
                "currency_required",
                format!(
                    "A mapping from $ to {code} is saved but not confirmed. Confirm it before this import uses it. The row was not treated as US dollars."
                ),
            )),
            None => Err((
                "currency_required",
                crate::currencies::dollar_message().to_owned(),
            )),
        };
    }
    if body.contains('$') {
        if let (Some(found_code), Some(mapped)) = (
            found.as_deref(),
            dollar_currency
                .map(str::trim)
                .filter(|value| !value.is_empty())
                .map(|value| value.to_ascii_uppercase()),
        ) {
            if found_code != mapped {
                return Err((
                    "currency_required",
                    format!(
                        "This amount is marked with $ and also names {found_code}, which does not match the saved mapping {mapped}. Choose one currency."
                    ),
                ));
            }
        }
    }
    if found.as_deref() == Some("BHD") {
        return Ok(None);
    }
    Ok(found)
}

pub fn amount_difference_is_noise(difference: &str) -> bool {
    let Ok(amount) = Decimal::from_str_exact(difference) else {
        return false;
    };
    amount.abs() < Decimal::new(5, 7)
}

pub fn sanitize_spreadsheet_text(value: &str) -> String {
    let trimmed = value.trim_start();
    if trimmed.starts_with(['=', '+', '-', '@']) || value.starts_with(['\t', '\r']) {
        format!("'{value}")
    } else {
        value.to_owned()
    }
}

#[derive(Clone, Copy)]
struct FieldDef {
    name: &'static str,
    aliases: &'static [&'static str],
}

pub fn field_names(import_type: &str) -> Vec<&'static str> {
    mapping_fields(import_type)
        .iter()
        .map(|field| field.name)
        .collect()
}

fn mapping_fields(import_type: &str) -> Vec<FieldDef> {
    let mut fields = fields_for(import_type).to_vec();
    if import_type == "expenses" {
        for field in &mut fields {
            if field.name == "document_key" {
                field.aliases = &[
                    "invoice",
                    "invoice no",
                    "invoice no.",
                    "invoice number",
                    "invoice no./txn no.",
                    "inv no",
                    "order no",
                    "order no.",
                    "order number",
                    "txn no",
                    "txn no.",
                    "bill",
                    "bill no",
                    "document",
                    "رقم الفاتورة",
                ];
            }
            if field.name == "settlement" {
                field.aliases = &["settlement", "paid by", "status"];
            }
            if field.name == "cash_account" {
                field.aliases = &["bank", "cash", "cash account", "payment type"];
            }
        }
        fields.push(FieldDef {
            name: "expense_category",
            aliases: &["category", "category name", "expense category"],
        });
        fields.push(FieldDef {
            name: "line_amount",
            aliases: &["amount", "line amount"],
        });
        fields.push(FieldDef {
            name: "tax_amount",
            aliases: &["tax", "tax amount", "vat amount"],
        });
    }
    if import_type == "customer_invoices" {
        // A sales register often carries what was already paid. The invoice
        // import does not record receipts, so these columns are read only to
        // tell staff which invoices still need a receipt.
        fields.extend(PAYMENT_FIELDS);
    }
    fields
}

const PAYMENT_FIELDS: [FieldDef; 4] = [
    FieldDef {
        name: "amount_received",
        aliases: &[
            "received",
            "received / paid",
            "received/paid",
            "amount received",
            "paid amount",
        ],
    },
    FieldDef {
        name: "balance_due",
        aliases: &["balance", "balance due"],
    },
    FieldDef {
        name: "payment_type",
        aliases: &["payment type", "payment mode", "payment method"],
    },
    FieldDef {
        name: "payment_status",
        aliases: &["status", "payment status"],
    },
];

fn fields_for(import_type: &str) -> &'static [FieldDef] {
    match import_type {
        "staff_records" => &[
            FieldDef {
                name: "external_id",
                aliases: &["external id", "source id", "staff id"],
            },
            FieldDef {
                name: "staff_number",
                aliases: &["staff number", "employee number", "employee no", "number"],
            },
            FieldDef {
                name: "name",
                aliases: &["name", "staff name", "employee", "employee name"],
            },
            FieldDef {
                name: "status",
                aliases: &["status", "employment status"],
            },
            FieldDef {
                name: "department",
                aliases: &["department", "vertical"],
            },
            FieldDef {
                name: "job_title",
                aliases: &["job title", "title", "position"],
            },
            FieldDef {
                name: "work_location",
                aliases: &["location", "work location", "site"],
            },
            FieldDef {
                name: "phone",
                aliases: &["phone", "mobile", "tel"],
            },
            FieldDef {
                name: "email",
                aliases: &["email", "e-mail"],
            },
            FieldDef {
                name: "hired_on",
                aliases: &["hired", "hire date", "start date", "joined"],
            },
            FieldDef {
                name: "contract_reference",
                aliases: &["contract", "contract number"],
            },
        ],
        "assets" => &[
            FieldDef {
                name: "external_id",
                aliases: &["external id", "source id", "asset id"],
            },
            FieldDef {
                name: "asset_reference",
                aliases: &[
                    "reference",
                    "asset reference",
                    "asset no",
                    "asset number",
                    "code",
                ],
            },
            FieldDef {
                name: "name",
                aliases: &["name", "asset name"],
            },
            FieldDef {
                name: "description",
                aliases: &["description", "details", "notes"],
            },
            FieldDef {
                name: "category_code",
                aliases: &["category", "category code", "type"],
            },
            FieldDef {
                name: "ownership_class",
                aliases: &["ownership", "owned", "leased"],
            },
            FieldDef {
                name: "manufacturer",
                aliases: &["manufacturer", "make"],
            },
            FieldDef {
                name: "model",
                aliases: &["model"],
            },
            FieldDef {
                name: "serial_number",
                aliases: &["serial", "serial number"],
            },
            FieldDef {
                name: "location",
                aliases: &["location", "site"],
            },
            FieldDef {
                name: "acquisition_date",
                aliases: &["acquisition date", "purchase date", "date acquired"],
            },
            FieldDef {
                name: "plate_number",
                aliases: &["plate", "plate number", "registration number"],
            },
            FieldDef {
                name: "registration_category",
                aliases: &["registration category", "registration type"],
            },
            FieldDef {
                name: "chassis_vin",
                aliases: &["vin", "chassis", "chassis number"],
            },
            FieldDef {
                name: "make",
                aliases: &["vehicle make"],
            },
            FieldDef {
                name: "vehicle_model",
                aliases: &["vehicle model"],
            },
            FieldDef {
                name: "manufacture_year",
                aliases: &["year", "manufacture year", "year of manufacture"],
            },
            FieldDef {
                name: "manufacture_date",
                aliases: &["manufacture date"],
            },
            FieldDef {
                name: "fuel_type",
                aliases: &["fuel", "fuel type"],
            },
            FieldDef {
                name: "odometer",
                aliases: &["odometer", "mileage", "hours"],
            },
            FieldDef {
                name: "odometer_unit",
                aliases: &["unit", "odometer unit"],
            },
        ],
        "customers" | "suppliers" => &[
            FieldDef {
                name: "external_id",
                aliases: &["external id", "customer id", "supplier id", "code", "رقم"],
            },
            FieldDef {
                name: "party_name",
                aliases: &[
                    "name",
                    "customer",
                    "customer name",
                    "supplier",
                    "supplier name",
                    "client",
                    "company",
                    "company name",
                    "party",
                    "الاسم",
                    "اسم",
                ],
            },
            FieldDef {
                name: "tax_identifier",
                aliases: &["vat", "vat number", "tax", "tax id", "trn", "الرقم الضريبي"],
            },
            FieldDef {
                name: "cr_number",
                aliases: &["cr", "cr number", "commercial registration", "السجل"],
            },
            FieldDef {
                name: "owning_cr",
                aliases: &["owning cr", "zoom cr", "handling cr"],
            },
            FieldDef {
                name: "phone",
                aliases: &["phone", "mobile", "tel", "هاتف", "جوال"],
            },
            FieldDef {
                name: "email",
                aliases: &["email", "e-mail", "بريد"],
            },
            FieldDef {
                name: "billing_address",
                aliases: &["address", "billing address", "العنوان"],
            },
            FieldDef {
                name: "building",
                aliases: &["building", "مبنى"],
            },
            FieldDef {
                name: "street",
                aliases: &["street", "road", "شارع"],
            },
            FieldDef {
                name: "block",
                aliases: &["block", "مجمع"],
            },
            FieldDef {
                name: "city",
                aliases: &["city", "مدينة"],
            },
            FieldDef {
                name: "country",
                aliases: &["country", "بلد"],
            },
            FieldDef {
                name: "credit_limit",
                aliases: &["credit limit", "حد الائتمان"],
            },
        ],
        "customer_invoices" | "supplier_bills" | "expenses" | "detected_documents" => &[
            FieldDef {
                name: "document_key",
                aliases: &[
                    "invoice",
                    "invoice no",
                    "invoice no.",
                    "invoice number",
                    "invoice no./txn no.",
                    "inv no",
                    "txn no",
                    "txn no.",
                    "bill",
                    "bill no",
                    "document",
                    "رقم الفاتورة",
                ],
            },
            FieldDef {
                name: "document_kind",
                aliases: &["type", "document type", "النوع"],
            },
            FieldDef {
                name: "issuer",
                aliases: &["issuer", "issued by", "seller", "from"],
            },
            FieldDef {
                name: "recipient",
                aliases: &["recipient", "bill to", "billed to", "addressed to"],
            },
            FieldDef {
                name: "vertical",
                aliases: &["vertical", "department"],
            },
            FieldDef {
                name: "pages",
                aliases: &["pages", "source pages"],
            },
            FieldDef {
                name: "page_text",
                aliases: &["page text"],
            },
            FieldDef {
                name: "page_boundary",
                aliases: &["page boundary"],
            },
            FieldDef {
                name: "external_id",
                aliases: &["external id", "source id"],
            },
            FieldDef {
                name: "party_name",
                aliases: &[
                    "customer",
                    "customer name",
                    "client",
                    "supplier",
                    "supplier name",
                    "vendor",
                    "payee",
                    "party",
                    "party name",
                ],
            },
            FieldDef {
                name: "party_external_id",
                aliases: &["customer id", "supplier id", "party id"],
            },
            FieldDef {
                name: "document_date",
                aliases: &[
                    "date",
                    "invoice date",
                    "bill date",
                    "expense date",
                    "التاريخ",
                ],
            },
            FieldDef {
                name: "due_date",
                aliases: &["due", "due date", "تاريخ الاستحقاق"],
            },
            FieldDef {
                name: "supply_date",
                aliases: &["supply date", "delivery date"],
            },
            FieldDef {
                name: "reference",
                aliases: &["reference", "your reference", "المصدر"],
            },
            FieldDef {
                name: "description",
                aliases: &["description", "memo", "البيان"],
            },
            FieldDef {
                name: "line_description",
                aliases: &["item", "item name", "line", "product", "service", "details"],
            },
            FieldDef {
                name: "quantity",
                aliases: &["qty", "quantity", "الكمية"],
            },
            FieldDef {
                name: "unit",
                aliases: &["unit", "uom"],
            },
            FieldDef {
                name: "unit_price",
                aliases: &["price", "unit price", "unitprice", "rate", "السعر"],
            },
            FieldDef {
                name: "discount",
                aliases: &["discount", "خصم"],
            },
            FieldDef {
                name: "tax_code",
                aliases: &["vat code", "tax code", "ضريبة"],
            },
            FieldDef {
                name: "tax_percent",
                aliases: &["tax %", "tax percent", "vat %", "vat percent"],
            },
            FieldDef {
                name: "account_code",
                aliases: &["account", "account code", "revenue", "expense account"],
            },
            FieldDef {
                name: "classification",
                aliases: &["classification", "expense type"],
            },
            FieldDef {
                name: "recoverable",
                aliases: &["recoverable", "vat recoverable"],
            },
            FieldDef {
                name: "activity",
                aliases: &["activity", "business activity"],
            },
            FieldDef {
                name: "customer_attribution",
                aliases: &[
                    "customer attribution",
                    "attributed customer",
                    "for customer",
                ],
            },
            FieldDef {
                name: "project",
                aliases: &["project", "job", "job code"],
            },
            FieldDef {
                name: "currency",
                aliases: &["currency", "ccy", "العملة"],
            },
            FieldDef {
                name: "file_total",
                aliases: &[
                    "total",
                    "total amount",
                    "invoice total",
                    "grand total",
                    "المجموع",
                    "الإجمالي",
                ],
            },
            FieldDef {
                name: "settlement",
                aliases: &["settlement", "paid by"],
            },
            FieldDef {
                name: "cash_account",
                aliases: &["bank", "cash", "cash account"],
            },
        ],
        _ => &[
            FieldDef {
                name: "external_id",
                aliases: &["external id", "source id"],
            },
            FieldDef {
                name: "party_name",
                aliases: &["customer", "supplier", "name", "party"],
            },
            FieldDef {
                name: "party_external_id",
                aliases: &["customer id", "supplier id"],
            },
            FieldDef {
                name: "document_date",
                aliases: &["date", "receipt date", "payment date", "opening date"],
            },
            FieldDef {
                name: "due_date",
                aliases: &["due", "due date"],
            },
            FieldDef {
                name: "amount",
                aliases: &["amount", "value", "المبلغ"],
            },
            FieldDef {
                name: "reference",
                aliases: &["reference", "number"],
            },
            FieldDef {
                name: "description",
                aliases: &["description", "memo"],
            },
            FieldDef {
                name: "currency",
                aliases: &["currency", "ccy"],
            },
            FieldDef {
                name: "cash_account",
                aliases: &["bank", "cash", "cash account"],
            },
            FieldDef {
                name: "opening_kind",
                aliases: &["kind", "opening type", "receivable", "payable"],
            },
            FieldDef {
                name: "allocate_to",
                aliases: &["invoice", "bill", "applies to"],
            },
            FieldDef {
                name: "document_kind",
                aliases: &["type", "document type"],
            },
        ],
    }
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct Suggestion {
    pub column: usize,
    pub header: String,
    pub target: String,
    pub ambiguous: bool,
    pub candidates: Vec<String>,
}

pub fn suggest_mapping(import_type: &str, headers: &[String]) -> Vec<Suggestion> {
    let fields = mapping_fields(import_type);
    headers
        .iter()
        .enumerate()
        .map(|(column, header)| {
            let key = normalize_header(header);
            let mut scores: Vec<(&str, usize)> = fields
                .iter()
                .filter_map(|field| {
                    let score = field
                        .aliases
                        .iter()
                        .chain(std::iter::once(&field.name))
                        .map(|alias| header_score(&key, alias))
                        .max()
                        .unwrap_or(0);
                    (score > 0).then_some((field.name, score))
                })
                .collect();
            scores.sort_by_key(|(_, score)| std::cmp::Reverse(*score));
            let ambiguous = scores.len() >= 2 && scores[0].1 == scores[1].1;
            let target = if ambiguous || scores.is_empty() {
                String::new()
            } else {
                scores[0].0.to_owned()
            };
            Suggestion {
                column,
                header: header.clone(),
                target,
                ambiguous,
                candidates: scores
                    .into_iter()
                    .take(3)
                    .map(|(name, _)| name.to_owned())
                    .collect(),
            }
        })
        .collect()
}

fn normalize_header(value: &str) -> String {
    value
        .trim()
        .trim_end_matches(['*', ':'])
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .to_ascii_lowercase()
}

fn header_score(header: &str, alias: &str) -> usize {
    let alias = normalize_header(alias);
    if header == alias {
        3
    } else if header.replace(' ', "") == alias.replace(' ', "") {
        2
    } else {
        0
    }
}

pub fn headers_of(sheet: &Sheet, header_row: usize) -> Vec<String> {
    let Some(row) = sheet.rows.iter().find(|row| row.number == header_row) else {
        return Vec::new();
    };
    row.cells
        .iter()
        .enumerate()
        .map(|(index, cell)| {
            let text = cell.value.trim();
            if text.is_empty() {
                format!("Column {}", index + 1)
            } else {
                text.to_owned()
            }
        })
        .collect()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ColumnMap {
    pub column: usize,
    pub target: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Replacement {
    pub from: String,
    pub to: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ApprovedDefault {
    pub field: String,
    pub value: String,
    pub approved: bool,
}

#[derive(Debug, Clone, Deserialize)]
pub struct MapOptions {
    pub columns: Vec<ColumnMap>,
    pub replacements: Vec<Replacement>,
    pub defaults: Vec<ApprovedDefault>,
    pub date_order: Option<DateOrder>,
    pub decimal_separator: String,
    pub thousands_separator: String,
    pub excel_dates: bool,
    pub include_totals: bool,
    #[serde(default)]
    pub dollar_currency: Option<String>,
    #[serde(default)]
    pub dollar_confirmed: bool,
}

#[derive(Debug, Clone, Serialize)]
pub struct PreparedIssue {
    pub severity: String,
    pub code: String,
    pub message: String,
    pub suggestion: String,
    pub sheet_name: String,
    pub source_row: Option<i32>,
    pub field: String,
    pub original_value: String,
    pub source_key: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct PreparedDocument {
    pub source_key: String,
    pub sheet_name: String,
    pub source_rows: Vec<i32>,
    pub fields: serde_json::Map<String, serde_json::Value>,
    pub lines: Vec<serde_json::Map<String, serde_json::Value>>,
    pub issues: Vec<PreparedIssue>,
}

pub fn build_documents(
    import_type: &str,
    sheets: &[(Sheet, bool, usize, usize, usize, bool)],
    options: &MapOptions,
) -> Result<Vec<PreparedDocument>, ParseFailure> {
    if self::import_type(import_type).is_none() {
        return Err(ParseFailure::new(
            "import_type",
            "That import type is not available.",
        ));
    }
    let decimal = options.decimal_separator.chars().next().unwrap_or('.');
    let thousands = options.thousands_separator.chars().next().unwrap_or(',');
    let mut documents = Vec::new();
    let mut loose_rows = Vec::new();
    for (sheet, included, header_row, data_start, data_end, include_hidden) in sheets {
        if !included {
            continue;
        }
        let headers = headers_of(sheet, *header_row);
        if headers.is_empty() {
            return Err(ParseFailure::new(
                "header_row",
                format!("{} has no header on row {header_row}.", sheet.name),
            ));
        }
        for row in &sheet.rows {
            if row.number < *data_start || row.number > *data_end || row.number == *header_row {
                continue;
            }
            if row.hidden && !include_hidden {
                continue;
            }
            if row_is_blank(row) || row_repeats_header(row, &headers) {
                continue;
            }
            if row_is_total(row) && !options.include_totals {
                continue;
            }
            let values = mapped_values(row, &options.columns, &options.replacements);
            loose_rows.push((sheet.name.clone(), row.number, values));
        }
    }
    if loose_rows.is_empty() {
        return Err(ParseFailure::new(
            "no_rows",
            "No data rows are inside the selected range. Check the header row and the first and last data rows.",
        ));
    }
    let line_document = matches!(
        import_type,
        "customer_invoices" | "supplier_bills" | "expenses" | "detected_documents"
    );
    if line_document
        && !options
            .columns
            .iter()
            .any(|column| column.target == "document_key")
    {
        return Err(ParseFailure::new(
            "document_key",
            "Choose the column that identifies each invoice or bill. Every line is not a separate document.",
        ));
    }
    if line_document {
        let mut groups: Vec<PreparedDocument> = Vec::new();
        let mut blanks: Vec<PreparedDocument> = Vec::new();
        for (sheet_name, number, values) in loose_rows {
            let external = values
                .get("external_id")
                .map(|value| value.trim().to_owned())
                .filter(|value| !value.is_empty());
            let party = values
                .get("party_name")
                .map(|value| value.trim().to_owned())
                .unwrap_or_default();
            let number_key = values
                .get("document_key")
                .map(|value| value.trim().to_owned())
                .unwrap_or_default();
            // A source ID is the identity. Without one, the customer and the
            // original number together are only a proposed key. The number
            // alone never joins rows, including blank numbers.
            let identity = if let Some(external) = &external {
                format!("id\u{1f}{external}")
            } else if !number_key.is_empty() && !party.is_empty() {
                format!("party\u{1f}{party}\u{1f}{number_key}")
            } else if !number_key.is_empty()
                && (values
                    .get("issuer")
                    .is_some_and(|value| !value.trim().is_empty())
                    || values
                        .get("recipient")
                        .is_some_and(|value| !value.trim().is_empty()))
            {
                format!(
                    "doc\u{1f}{}\u{1f}{}\u{1f}{number_key}",
                    values.get("issuer").map(|value| value.trim()).unwrap_or(""),
                    values
                        .get("recipient")
                        .map(|value| value.trim())
                        .unwrap_or("")
                )
            } else {
                String::new()
            };
            if identity.is_empty() {
                let mut document = PreparedDocument {
                    source_key: format!("row-{number}"),
                    sheet_name: sheet_name.clone(),
                    source_rows: vec![number as i32],
                    fields: serde_json::Map::new(),
                    lines: Vec::new(),
                    issues: vec![issue(
                        "error",
                        "document_key",
                        "This row has no source ID, or it has no customer with the original number. It was not merged with other blank or unmatched rows.",
                        "Add a source ID, or fill in both the customer and the original invoice or bill number.",
                        &sheet_name,
                        Some(number as i32),
                        "document_key",
                        &number_key,
                    )],
                };
                document.issues[0].source_key = document.source_key.clone();
                blanks.push(document);
                continue;
            }
            if let Some(existing) = groups
                .iter_mut()
                .find(|document| document.source_key == identity)
            {
                for field in [
                    "party_name",
                    "document_date",
                    "due_date",
                    "currency",
                    "reference",
                    "document_key",
                    "external_id",
                    "expense_category",
                ] {
                    if let (Some(left), Some(right)) =
                        (existing.fields.get(field), values.get(field))
                    {
                        if !left.as_str().unwrap_or("").is_empty()
                            && !right.is_empty()
                            && left.as_str() != Some(right.as_str())
                        {
                            existing.issues.push(issue(
                                "error",
                                "conflicting_header",
                                &format!("Rows for this document do not agree on {field}."),
                                "Use one customer, date, currency, and source ID for the document. A second reference needs its own source ID or a reviewed alias.",
                                &sheet_name,
                                Some(number as i32),
                                field,
                                right,
                            ));
                        }
                    } else if field == "external_id" {
                        let existing_id = existing
                            .fields
                            .get("external_id")
                            .and_then(|value| value.as_str())
                            .unwrap_or("");
                        if existing_id.is_empty() != external.is_none() {
                            existing.issues.push(issue(
                                "error",
                                "conflicting_header",
                                "Some rows for this document have a source ID and some do not.",
                                "Put the same source ID on every line, or leave it off every line.",
                                &sheet_name,
                                Some(number as i32),
                                "external_id",
                                external.as_deref().unwrap_or(""),
                            ));
                        }
                    }
                }
                existing.source_rows.push(number as i32);
                existing.lines.push(line_from(&values, number));
            } else {
                let mut fields = serde_json::Map::new();
                for (field, value) in &values {
                    if !matches!(
                        field.as_str(),
                        "line_description"
                            | "quantity"
                            | "unit"
                            | "unit_price"
                            | "discount"
                            | "tax_code"
                            | "tax_percent"
                            | "account_code"
                    ) {
                        fields.insert(field.clone(), serde_json::Value::String(value.clone()));
                    }
                }
                if !fields.contains_key("reference") && !number_key.is_empty() {
                    fields.insert(
                        "reference".to_owned(),
                        serde_json::Value::String(number_key.clone()),
                    );
                }
                apply_defaults(&mut fields, &options.defaults);
                groups.push(PreparedDocument {
                    source_key: identity,
                    sheet_name: sheet_name.clone(),
                    source_rows: vec![number as i32],
                    fields,
                    lines: vec![line_from(&values, number)],
                    issues: Vec::new(),
                });
            }
        }
        let mut number_use = std::collections::BTreeMap::<String, usize>::new();
        for document in &groups {
            if document.source_key.starts_with("id\u{1f}") {
                continue;
            }
            if let Some(number) = document
                .fields
                .get("document_key")
                .and_then(|value| value.as_str())
            {
                if !number.is_empty() {
                    *number_use.entry(number.to_owned()).or_insert(0) += 1;
                }
            }
        }
        for document in &mut groups {
            let number = document
                .fields
                .get("document_key")
                .and_then(|value| value.as_str())
                .unwrap_or("")
                .to_owned();
            let party = document
                .fields
                .get("party_name")
                .and_then(|value| value.as_str())
                .unwrap_or("")
                .to_owned();
            let row = document.source_rows.first().copied();
            let sheet_name = document.sheet_name.clone();
            if let Some(external) = document
                .source_key
                .strip_prefix("id\u{1f}")
                .map(str::to_owned)
            {
                if external.chars().count() > 80 {
                    document.issues.push(issue(
                        "error",
                        "external_id",
                        "The source ID is longer than 80 characters, so it cannot be stored.",
                        "Shorten the source ID. The invoice number was not used in its place.",
                        &sheet_name,
                        row,
                        "external_id",
                        &external,
                    ));
                }
                document.source_key = take_chars(&external, 80);
            } else {
                let shared = number_use.get(&number).copied().unwrap_or(0) > 1;
                let financial =
                    import_type == "customer_invoices" || import_type == "supplier_bills";
                document.source_key = if financial && !party.trim().is_empty() {
                    fit_source_key(&number, &party)
                } else if shared {
                    fit_source_key(&number, &party)
                } else {
                    take_chars(&number, 80)
                };
                if financial && party.trim().is_empty() {
                    document.issues.push(issue(
                        "review",
                        "party_required_for_identity",
                        "The original number is not an identity on its own. The customer or supplier is missing, so this was not matched to another company or supplier.",
                        "Map the party column. The same number at two suppliers stays two documents.",
                        &sheet_name,
                        row,
                        "party_name",
                        &party,
                    ));
                }
                document.issues.push(issue(
                    "review",
                    "identity_grouping",
                    "These rows were grouped by customer and original number because the file has no source ID. The number alone is not the identity.",
                    "Accept the review only if this customer and this original number are one document.",
                    &sheet_name,
                    row,
                    "document_key",
                    &number,
                ));
                if shared {
                    document.issues.push(issue(
                        "review",
                        "shared_number",
                        &format!("Original number {number} is also used for another party. Those documents stay separate."),
                        "Do not treat the shared number as one invoice or bill.",
                        &sheet_name,
                        row,
                        "document_key",
                        &number,
                    ));
                }
            }
        }
        documents = groups;
        documents.append(&mut blanks);
    } else {
        for (sheet_name, number, mut values) in loose_rows {
            apply_default_map(&mut values, &options.defaults);
            let source_key = values
                .get("external_id")
                .or_else(|| {
                    if import_type == "assets" {
                        values.get("asset_reference")
                    } else {
                        None
                    }
                })
                .or_else(|| values.get("reference"))
                .cloned()
                .filter(|value| !value.is_empty())
                .unwrap_or_else(|| format!("row-{number}"));
            let mut fields = serde_json::Map::new();
            for (field, value) in values {
                fields.insert(field, serde_json::Value::String(value));
            }
            documents.push(PreparedDocument {
                source_key,
                sheet_name,
                source_rows: vec![number as i32],
                fields,
                lines: Vec::new(),
                issues: Vec::new(),
            });
        }
    }
    for document in &mut documents {
        check_document(import_type, document, options, decimal, thousands);
    }
    Ok(documents)
}

pub(crate) fn mapped_values(
    row: &SourceRow,
    columns: &[ColumnMap],
    replacements: &[Replacement],
) -> std::collections::BTreeMap<String, String> {
    let mut values = std::collections::BTreeMap::new();
    for column in columns {
        if column.target.is_empty() || column.target == "ignore" {
            continue;
        }
        let mut value = row
            .cells
            .get(column.column)
            .map(|cell| cell.value.trim().to_owned())
            .unwrap_or_default();
        let kind = row
            .cells
            .get(column.column)
            .map(|cell| cell.kind)
            .unwrap_or(CellKind::Empty);
        if matches!(
            column.target.as_str(),
            "phone"
                | "tax_identifier"
                | "cr_number"
                | "external_id"
                | "party_external_id"
                | "document_key"
                | "chassis_vin"
                | "plate_number"
                | "serial_number"
                | "asset_reference"
        ) && kind == CellKind::Number
            && !value.is_empty()
        {
            value = format!("[number]{value}");
        }
        for replacement in replacements {
            if value == replacement.from {
                value = replacement.to.clone();
            }
        }
        if column.target == "party_name" && value.contains(',') {
            let (last, first) = value.split_once(',').unwrap();
            if !first.trim().is_empty()
                && !last.trim().is_empty()
                && !values.contains_key("__split_party")
            {
                values.insert(
                    "__split_party".to_owned(),
                    format!("{} {}", first.trim(), last.trim()),
                );
            }
        }
        values.insert(column.target.clone(), value);
    }
    if let Some(split) = values.get("__split_party").cloned() {
        values.insert("party_name_split".to_owned(), split);
    }
    values.remove("__split_party");
    values
}

fn apply_defaults(
    fields: &mut serde_json::Map<String, serde_json::Value>,
    defaults: &[ApprovedDefault],
) {
    for item in defaults {
        if item.approved && !fields.contains_key(&item.field) {
            fields.insert(
                item.field.clone(),
                serde_json::Value::String(item.value.clone()),
            );
        }
    }
}

fn apply_default_map(
    values: &mut std::collections::BTreeMap<String, String>,
    defaults: &[ApprovedDefault],
) {
    for item in defaults {
        if item.approved && !values.contains_key(&item.field) {
            values.insert(item.field.clone(), item.value.clone());
        }
    }
}

pub(crate) fn line_from(
    values: &std::collections::BTreeMap<String, String>,
    number: usize,
) -> serde_json::Map<String, serde_json::Value> {
    let mut line = serde_json::Map::new();
    line.insert(
        "source_row".to_owned(),
        serde_json::Value::from(number as i64),
    );
    for field in [
        "line_description",
        "quantity",
        "unit",
        "unit_price",
        "line_amount",
        "discount",
        "tax_code",
        "tax_percent",
        "tax_amount",
        "account_code",
        "classification",
        "expense_category",
        "activity",
        "project",
        "customer_attribution",
        "recoverable",
    ] {
        if let Some(value) = values.get(field) {
            line.insert(
                (*field).to_owned(),
                serde_json::Value::String(value.clone()),
            );
        }
    }
    line
}

pub(crate) fn check_document(
    import_type: &str,
    document: &mut PreparedDocument,
    options: &MapOptions,
    decimal: char,
    thousands: char,
) {
    if document.source_key.starts_with("row-") && import_type != "expenses" {
        document.issues.push(issue(
            "review",
            "row_number_identity",
            "This row has no stable source ID. The spreadsheet row number was not used as the identity of the record.",
            "Map an external ID, staff number, or original document number before a repeat import.",
            &document.sheet_name.clone(),
            document.source_rows.first().copied(),
            "external_id",
            &document.source_key.clone(),
        ));
    }
    if import_type == "supplier_bills" || import_type == "detected_documents" {
        for field in ["document_kind", "description", "reference"] {
            if document
                .fields
                .get(field)
                .and_then(|value| value.as_str())
                .is_some_and(non_bill_label)
            {
                document.issues.push(issue(
                    "error",
                    "not_a_bill",
                    "This looks like a supplier statement, quotation, or proforma. It was not treated as a bill.",
                    "Import it only after it is a supplier bill. Nothing was posted.",
                    &document.sheet_name.clone(),
                    document.source_rows.first().copied(),
                    field,
                    "",
                ));
                break;
            }
        }
    }
    if let Some(kind) = document
        .fields
        .get("document_kind")
        .and_then(|value| value.as_str())
    {
        if let Some((message, suggestion)) = kind_issue(import_type, kind) {
            document.issues.push(issue(
                "error",
                "document_kind",
                &message,
                suggestion,
                &document.sheet_name,
                document.source_rows.first().copied(),
                "document_kind",
                kind,
            ));
        }
    }
    for field in [
        "document_date",
        "due_date",
        "supply_date",
        "acquisition_date",
        "manufacture_date",
        "hired_on",
    ] {
        if let Some(value) = document
            .fields
            .get(field)
            .and_then(|value| value.as_str())
            .map(str::to_owned)
        {
            if value.is_empty() {
                continue;
            }
            let source = value.clone();
            let value = if options.excel_dates {
                excel_serial_to_iso(&source).unwrap_or_else(|| source.clone())
            } else {
                source.clone()
            };
            match read_date(&value, options.date_order, CellKind::Text) {
                Ok(read) => {
                    document
                        .fields
                        .insert(field.to_owned(), serde_json::Value::String(read.iso));
                    document.fields.insert(
                        format!("{field}_original"),
                        serde_json::Value::String(source),
                    );
                }
                Err(error) => document.issues.push(issue(
                    "error",
                    error.code,
                    &error.message,
                    "Correct the date or choose the day/month order.",
                    &document.sheet_name,
                    document.source_rows.first().copied(),
                    field,
                    &value,
                )),
            }
        }
    }
    check_amounts(document, decimal, thousands, options);
    normalize_lines(document, decimal, thousands, options);
    for identifier in [
        "phone",
        "chassis_vin",
        "plate_number",
        "serial_number",
        "asset_reference",
    ] {
        let Some(value) = document
            .fields
            .get(identifier)
            .and_then(|value| value.as_str())
        else {
            continue;
        };
        if let Some(number) = value.strip_prefix("[number]") {
            document.issues.push(issue(
                "error",
                "leading_zero_lost",
                &format!("The {identifier} {number} was stored as a number, so a leading zero is not in the file. Zoom will not add one."),
                "Format the column as text and upload the file again.",
                &document.sheet_name,
                document.source_rows.first().copied(),
                identifier,
                number,
            ));
        }
    }
    if let Some(split) = document
        .fields
        .get("party_name_split")
        .and_then(|value| value.as_str())
        .map(str::to_owned)
    {
        document.issues.push(issue(
            "review",
            "name_split",
            &format!("The name looks like 'Last, First'. The suggested order is {split}. It is not applied until you confirm it."),
            "Edit the party name if the suggested order is right.",
            &document.sheet_name,
            document.source_rows.first().copied(),
            "party_name",
            document.fields.get("party_name").and_then(|value| value.as_str()).unwrap_or(""),
        ));
    }
}

fn check_amounts(
    document: &mut PreparedDocument,
    decimal: char,
    thousands: char,
    options: &MapOptions,
) {
    for field in [
        "file_total",
        "amount",
        "credit_limit",
        "unit_price",
        "discount",
    ] {
        let Some(value) = document
            .fields
            .get(field)
            .and_then(|value| value.as_str())
            .map(str::to_owned)
        else {
            continue;
        };
        if value.is_empty() {
            continue;
        }
        match read_amount_in(
            &value,
            decimal,
            thousands,
            options.dollar_currency.as_deref(),
            options.dollar_confirmed,
        ) {
            Ok(read) => {
                if let Some(code) = read.currency.clone() {
                    document.fields.insert(
                        "currency_code".to_owned(),
                        serde_json::Value::String(code.clone()),
                    );
                    if !document.fields.contains_key("accounting_rate") {
                        document.issues.push(issue(
                            "error",
                            "exchange_rate_required",
                            &format!("{code} needs a documented exchange rate before this document can be saved. It was not converted at 1."),
                            "Enter the rate, its date, the source, and a short note.",
                            &document.sheet_name,
                            document.source_rows.first().copied(),
                            "currency_code",
                            &code,
                        ));
                    }
                }
                document.fields.insert(
                    field.to_owned(),
                    serde_json::Value::String(read.canonical.clone()),
                );
                if !read.difference.is_empty() {
                    document.issues.push(issue(
                        "error",
                        "rounding",
                        &format!("{value} has more than three decimal places. Half-fils rounding would make it {}. The difference is {}.", read.canonical, read.difference),
                        "Confirm this rounding on the document, or upload the amount already at three decimal places.",
                        &document.sheet_name,
                        document.source_rows.first().copied(),
                        field,
                        &value,
                    ));
                }
            }
            Err(error) => document.issues.push(issue(
                "error",
                error.code,
                &error.message,
                "Correct the amount, or name one currency and enter a documented rate. A dollar sign uses a confirmed mapping for $. A missing or conflicting mapping stays for review, and no rate is guessed.",
                &document.sheet_name,
                document.source_rows.first().copied(),
                field,
                &value,
            )),
        }
    }
}

fn normalize_lines(
    document: &mut PreparedDocument,
    decimal: char,
    thousands: char,
    options: &MapOptions,
) {
    for index in 0..document.lines.len() {
        let row = document.lines[index]
            .get("source_row")
            .and_then(|value| value.as_i64())
            .map(|value| value as i32);
        for field in ["unit_price", "discount"] {
            let Some(value) = document.lines[index]
                .get(field)
                .and_then(|item| item.as_str())
                .map(str::to_owned)
            else {
                continue;
            };
            if value.is_empty() {
                continue;
            }
            match read_amount_in(
                &value,
                decimal,
                thousands,
                options.dollar_currency.as_deref(),
                options.dollar_confirmed,
            ) {
                Ok(read) => {
                    if let Some(code) = read.currency.clone() {
                        if !document.fields.contains_key("currency_code") {
                            document.fields.insert(
                                "currency_code".to_owned(),
                                serde_json::Value::String(code.clone()),
                            );
                            if !document.fields.contains_key("accounting_rate") {
                                document.issues.push(issue(
                                    "error",
                                    "exchange_rate_required",
                                    &format!("{code} needs a documented exchange rate before this document can be saved. It was not converted at 1."),
                                    "Enter the rate, its date, the source, and a short note.",
                                    &document.sheet_name.clone(),
                                    row,
                                    "currency_code",
                                    &code,
                                ));
                            }
                        }
                    }
                    document.lines[index].insert(
                        field.to_owned(),
                        serde_json::Value::String(read.canonical.clone()),
                    );
                    document.lines[index].insert(
                        format!("{field}_original"),
                        serde_json::Value::String(value.clone()),
                    );
                    if !read.difference.is_empty() {
                        document.lines[index].insert(
                            "rounding_difference".to_owned(),
                            serde_json::Value::String(read.difference.clone()),
                        );
                        document.issues.push(issue(
                            "error",
                            "rounding",
                            &format!("{value} has more than three decimal places. Half-fils rounding would make it {}. The difference is {}.", read.canonical, read.difference),
                            "Confirm this rounding, or upload the amount already at three decimal places.",
                            &document.sheet_name.clone(),
                            row,
                            field,
                            &value,
                        ));
                    }
                }
                Err(error) => document.issues.push(issue(
                    "error",
                    error.code,
                    &error.message,
                    "Correct the line amount. Foreign currency is not converted, and a negative line is not an invoice.",
                    &document.sheet_name.clone(),
                    row,
                    field,
                    &value,
                )),
            }
        }
        let Some(value) = document.lines[index]
            .get("quantity")
            .and_then(|item| item.as_str())
            .map(str::to_owned)
        else {
            continue;
        };
        if value.is_empty() {
            continue;
        }
        match read_amount(&value, decimal, thousands) {
            Ok(read) if read.difference.is_empty() => {
                document.lines[index].insert(
                    "quantity".to_owned(),
                    serde_json::Value::String(read.canonical),
                );
            }
            Ok(_) => document.issues.push(issue(
                "error",
                "quantity",
                &format!("{value} has more decimal places than a quantity allows."),
                "Use at most three decimal places for the quantity.",
                &document.sheet_name.clone(),
                row,
                "quantity",
                &value,
            )),
            Err(error) => document.issues.push(issue(
                "error",
                "quantity",
                &error.message,
                "Correct the quantity. A blank or negative quantity is not a line.",
                &document.sheet_name.clone(),
                row,
                "quantity",
                &value,
            )),
        }
    }
}

fn non_bill_label(value: &str) -> bool {
    let key = value.trim().to_ascii_lowercase();
    [
        "statement",
        "quotation",
        "quote",
        "proforma",
        "pro-forma",
        "pro forma",
        "كشف حساب",
        "عرض سعر",
    ]
    .iter()
    .any(|word| key.contains(word))
}

/// The error for a labelled document type that this import does not create.
/// It is checked when the file is read and again at every validation, so a
/// credit note can never be saved as a positive invoice or bill.
pub(crate) fn kind_issue(import_type: &str, kind: &str) -> Option<(String, &'static str)> {
    if kind.trim().is_empty() || kind_matches(import_type, kind) {
        return None;
    }
    let key = kind.trim().to_ascii_lowercase();
    let credit = ["credit", "refund", "return", "اشعار دائن", "مرتجع"]
        .iter()
        .any(|label| key.contains(label));
    let message = match import_type {
        "detected_documents" => {
            format!("'{kind}' is not a sales invoice or a supplier bill. It was not saved.")
        }
        "customer_invoices" if credit => format!(
            "'{kind}' is a credit note, not a sales invoice. It was not saved, because it would be booked as a positive invoice. A credit note is raised against the original issued invoice, and this row does not name that invoice."
        ),
        "supplier_bills" if credit => format!(
            "'{kind}' is a supplier credit, not a bill. It was not saved, because it would be booked as a positive bill. A supplier credit is raised against the original posted bill."
        ),
        "customer_invoices" => format!(
            "'{kind}' is not a sales invoice. It was not saved. Only invoice or Sale rows are created by this import."
        ),
        _ => format!(
            "'{kind}' is not a {import_type} row. Credit notes, refunds, and journal entries are not created by this import."
        ),
    };
    Some((
        message,
        "Skip the row, or enter it on the credit note, refund, or journal screen against the original document.",
    ))
}

pub(crate) fn kind_matches(import_type: &str, value: &str) -> bool {
    let key = value.trim().to_ascii_lowercase();
    if import_type == "supplier_bills" && non_bill_label(&key) {
        return false;
    }
    let blocked = [
        "credit",
        "credit note",
        "refund",
        "return",
        "journal",
        "اشعار دائن",
        "مرتجع",
    ];
    if blocked.iter().any(|label| key.contains(label)) {
        return false;
    }
    match import_type {
        // Vyapar and similar registers label an ordinary sales invoice "Sale".
        "customer_invoices" => {
            key.contains("invoice")
                || key.contains("فاتورة")
                || key == "inv"
                || key == "sale"
                || key == "sales"
        }
        "supplier_bills" => {
            // A Bahrain supplier document is often titled Tax Invoice. The
            // session type is already supplier bills. Quotation, proforma, and
            // statement were rejected above, so the word invoice does not by
            // itself choose the sales module.
            key.contains("bill")
                || key.contains("supplier")
                || key.contains("invoice")
                || key.contains("فاتورة")
                || key == "purchase"
                || key == "purchases"
        }
        "detected_documents" => {
            if non_bill_label(&key)
                || key.contains("curriculum")
                || key.contains("resume")
                || key == "cv"
            {
                false
            } else {
                key.contains("invoice") || key.contains("bill") || key.contains("فاتورة")
            }
        }
        "expenses" => key.contains("expense"),
        "customer_receipts" => key.contains("receipt"),
        "supplier_payments" => key.contains("payment"),
        "party_openings" => key.contains("opening"),
        _ => true,
    }
}

pub(crate) fn row_is_blank(row: &SourceRow) -> bool {
    row.cells.iter().all(|cell| cell.value.trim().is_empty())
}

pub(crate) fn row_repeats_header(row: &SourceRow, headers: &[String]) -> bool {
    !headers.is_empty()
        && row
            .cells
            .iter()
            .map(|cell| cell.value.trim())
            .zip(headers)
            .all(|(cell, header)| cell.eq_ignore_ascii_case(header))
}

pub(crate) fn row_is_total(row: &SourceRow) -> bool {
    row.cells.iter().any(|cell| {
        let key = cell.value.trim().to_ascii_lowercase();
        matches!(
            key.as_str(),
            "total" | "grand total" | "subtotal" | "المجموع" | "الإجمالي" | "الاجمالي"
        ) || total_amount_label(&key)
    })
}

fn total_amount_label(key: &str) -> bool {
    let Some(rest) = key.strip_prefix("total ") else {
        return false;
    };
    let rest = rest.trim();
    !rest.is_empty()
        && rest.chars().all(|character| {
            character.is_ascii_digit() || matches!(character, ',' | '.' | ' ' | '-')
        })
}

pub(crate) fn take_chars(value: &str, limit: usize) -> String {
    value.chars().take(limit).collect()
}

pub(crate) fn fit_source_key(number: &str, party: &str) -> String {
    let raw = format!("{number} | {party}");
    if raw.chars().count() <= 80 {
        return raw;
    }
    let stamp = party.bytes().fold(0u32, |acc, byte| {
        acc.wrapping_mul(31).wrapping_add(u32::from(byte))
    });
    format!("{} | {stamp:08x}", take_chars(number, 68))
}

pub(crate) fn issue(
    severity: &str,
    code: &str,
    message: &str,
    suggestion: &str,
    sheet: &str,
    row: Option<i32>,
    field: &str,
    original: &str,
) -> PreparedIssue {
    PreparedIssue {
        severity: severity.to_owned(),
        code: code.to_owned(),
        message: message.chars().take(500).collect(),
        suggestion: suggestion.chars().take(500).collect(),
        sheet_name: sheet.to_owned(),
        source_row: row,
        field: field.to_owned(),
        original_value: original.chars().take(500).collect(),
        source_key: String::new(),
    }
}

pub fn profile_difference(saved: &[String], current: &[String]) -> Option<String> {
    if saved == current {
        None
    } else {
        Some(format!(
            "This mapping was saved for columns [{}]. This file has [{}]. Confirm the mapping again. The old profile was not applied.",
            saved.join(", "),
            current.join(", ")
        ))
    }
}

#[cfg(test)]
mod tests {
    use std::io::Write;

    use super::*;
    use zip::write::SimpleFileOptions;

    fn options() -> MapOptions {
        MapOptions {
            columns: vec![
                ColumnMap {
                    column: 0,
                    target: "document_key".to_owned(),
                },
                ColumnMap {
                    column: 1,
                    target: "party_name".to_owned(),
                },
                ColumnMap {
                    column: 2,
                    target: "document_date".to_owned(),
                },
                ColumnMap {
                    column: 3,
                    target: "line_description".to_owned(),
                },
                ColumnMap {
                    column: 4,
                    target: "quantity".to_owned(),
                },
                ColumnMap {
                    column: 5,
                    target: "unit_price".to_owned(),
                },
                ColumnMap {
                    column: 6,
                    target: "file_total".to_owned(),
                },
            ],
            replacements: Vec::new(),
            defaults: Vec::new(),
            date_order: Some(DateOrder::Dmy),
            decimal_separator: ".".to_owned(),
            thousands_separator: ",".to_owned(),
            excel_dates: false,
            include_totals: false,
            dollar_currency: None,
            dollar_confirmed: false,
        }
    }

    #[test]
    fn csv_keeps_arabic_text_and_leading_zeros() {
        let bytes = "الاسم,الهاتف\nشركة زوم,017000000\n".as_bytes();
        let parsed = parse_upload(
            "parties.csv",
            bytes,
            &ParseOptions {
                separator: ",".to_owned(),
                ..ParseOptions::default()
            },
        )
        .unwrap();
        assert_eq!(parsed.sheets[0].rows[1].cells[0].value, "شركة زوم");
        assert_eq!(parsed.sheets[0].rows[1].cells[1].value, "017000000");
    }

    #[test]
    fn windows_1256_csv_round_trips() {
        let (encoded, _, _) = WINDOWS_1256.encode("الاسم,الهاتف\nشركة,017\n");
        let parsed = parse_upload(
            "arabic.csv",
            &encoded,
            &ParseOptions {
                encoding: "windows-1256".to_owned(),
                separator: ",".to_owned(),
                ..ParseOptions::default()
            },
        )
        .unwrap();
        assert_eq!(parsed.sheets[0].rows[0].cells[0].value, "الاسم");
        assert_eq!(parsed.sheets[0].rows[1].cells[0].value, "شركة");
        assert_eq!(parsed.sheets[0].rows[1].cells[1].value, "017");
    }

    #[test]
    fn ambiguous_dates_and_decimal_formats_are_shown() {
        let error = read_date("01/02/2026", None, CellKind::Text).unwrap_err();
        assert_eq!(error.code, "ambiguous_date");
        assert!(error.message.contains("2026-02-01"));
        assert!(error.message.contains("2026-01-02"));
        let chosen = read_date("01/02/2026", Some(DateOrder::Dmy), CellKind::Text).unwrap();
        assert_eq!(chosen.iso, "2026-02-01");
        let amount = read_amount("1,234.500", '.', ',').unwrap();
        assert_eq!(amount.canonical, "1234.500");
        let rounded = read_amount("10.1239", '.', ',').unwrap();
        assert_eq!(rounded.canonical, "10.124");
        assert_eq!(rounded.difference, "0.0001");
        let noise = read_amount("195.37700000000001", '.', ',').unwrap();
        assert_eq!(noise.canonical, "195.377");
        assert_eq!(noise.difference, "");
        assert_eq!(
            read_amount("(10.000)", '.', ',').unwrap_err().code,
            "negative_amount"
        );
        let dollars = read_amount("USD 10.000", '.', ',').unwrap();
        assert_eq!(dollars.currency.as_deref(), Some("USD"));
        assert_eq!(dollars.canonical, "10.00");
        assert_eq!(
            read_amount("$ 10.00", '.', ',').unwrap_err().code,
            "currency_required"
        );
        let mapped = read_amount_in("$ 10.00", '.', ',', Some("USD"), true).unwrap();
        assert_eq!(mapped.currency.as_deref(), Some("USD"));
        assert_eq!(mapped.canonical, "10.00");
        let euro = read_amount_in("$ 10.00", '.', ',', Some("EUR"), true).unwrap();
        assert_eq!(euro.currency.as_deref(), Some("EUR"));
        let pending = read_amount_in("$ 10.00", '.', ',', Some("USD"), false).unwrap_err();
        assert!(pending.message.contains("not confirmed"));
        let conflict = read_amount_in("USD $ 10.00", '.', ',', Some("EUR"), true).unwrap_err();
        assert!(conflict.message.contains("does not match"));
        let agreed = read_amount_in("USD $ 10.00", '.', ',', Some("USD"), true).unwrap();
        assert_eq!(agreed.currency.as_deref(), Some("USD"));
        assert_eq!(agreed.canonical, "10.00");
        assert_eq!(
            read_amount("JPY 1500.5", '.', ',').unwrap_err().code,
            "currency_scale"
        );
    }

    #[test]
    fn invoice_lines_group_and_totals_are_not_documents() {
        let sheet = parse_upload(
            "invoices.csv",
            b"Invoice,Customer,Date,Item,Qty,Price,Total\nINV-1,Acme,01/02/2026,Work,1,100.000,110.000\nINV-1,Acme,01/02/2026,Parts,2,5.000,110.000\nTotal,,,,,,220.000\n",
            &ParseOptions { separator: ",".to_owned(), ..ParseOptions::default() },
        ).unwrap().sheets.remove(0);
        let documents = build_documents(
            "customer_invoices",
            &[(sheet, true, 1, 2, 20, false)],
            &options(),
        )
        .unwrap();
        assert_eq!(documents.len(), 1);
        assert_eq!(documents[0].source_key, "INV-1 | Acme");
        assert_eq!(documents[0].lines.len(), 2);
        assert_eq!(documents[0].fields["document_date"], "2026-02-01");
        assert_eq!(documents[0].lines[0]["unit_price"], "100.000");
    }

    #[test]
    fn invoice_line_amounts_use_the_chosen_separators() {
        let sheet = parse_upload(
            "bills.csv",
            "Bill,Supplier,Date,Item,Qty,Price\nB-1,Acme,01/02/2026,Paper,\"1,5\",\"1.234,500\"\n"
                .as_bytes(),
            &ParseOptions {
                separator: ",".to_owned(),
                ..ParseOptions::default()
            },
        )
        .unwrap()
        .sheets
        .remove(0);
        let mut options = options();
        options.decimal_separator = ",".to_owned();
        options.thousands_separator = ".".to_owned();
        let documents = build_documents(
            "supplier_bills",
            &[(sheet, true, 1, 2, 10, false)],
            &options,
        )
        .unwrap();
        assert_eq!(documents[0].lines[0]["unit_price"], "1234.500");
        assert_eq!(documents[0].lines[0]["quantity"], "1.500");
        assert!(
            documents[0]
                .issues
                .iter()
                .all(|issue| issue.code != "amount")
        );
    }

    #[test]
    fn conflicting_invoice_headers_are_rejected() {
        let sheet = parse_upload(
            "invoices.csv",
            b"Invoice,Customer,Date,Item,Qty,Price,Total\nINV-1,Acme,01/02/2026,Work,1,100.000,100.000\nINV-1,Acme,03/02/2026,Parts,1,5.000,5.000\n",
            &ParseOptions { separator: ",".to_owned(), ..ParseOptions::default() },
        ).unwrap().sheets.remove(0);
        let documents = build_documents(
            "customer_invoices",
            &[(sheet, true, 1, 2, 10, false)],
            &options(),
        )
        .unwrap();
        assert_eq!(documents.len(), 1);
        assert!(
            documents[0]
                .issues
                .iter()
                .any(|issue| issue.code == "conflicting_header")
        );
    }

    #[test]
    fn the_same_number_for_two_parties_stays_two_documents() {
        let sheet = parse_upload(
            "bills.csv",
            b"Bill,Supplier,Date,Item,Qty,Price\n100,Alpha,01/02/2026,Paper,1,10.000\n100,Beta,01/02/2026,Ink,1,12.000\n",
            &ParseOptions { separator: ",".to_owned(), ..ParseOptions::default() },
        ).unwrap().sheets.remove(0);
        let documents = build_documents(
            "supplier_bills",
            &[(sheet, true, 1, 2, 10, false)],
            &options(),
        )
        .unwrap();
        assert_eq!(documents.len(), 2);
        assert!(documents.iter().all(|document| {
            document
                .issues
                .iter()
                .any(|issue| issue.code == "shared_number")
        }));
        assert_ne!(documents[0].source_key, documents[1].source_key);
        assert!(
            documents
                .iter()
                .all(|document| document.fields["reference"] == "100")
        );
    }

    #[test]
    fn blank_document_numbers_are_not_merged() {
        let sheet = parse_upload(
            "invoices.csv",
            b"Invoice,Customer,Date,Item,Qty,Price\n,Acme,01/02/2026,Work,1,10.000\n,Acme,01/02/2026,Parts,1,5.000\n",
            &ParseOptions { separator: ",".to_owned(), ..ParseOptions::default() },
        ).unwrap().sheets.remove(0);
        let documents = build_documents(
            "customer_invoices",
            &[(sheet, true, 1, 2, 10, false)],
            &options(),
        )
        .unwrap();
        assert_eq!(documents.len(), 2);
        assert!(documents.iter().all(|document| document.lines.is_empty()));
        assert!(documents.iter().all(|document| {
            document
                .issues
                .iter()
                .any(|issue| issue.code == "document_key")
        }));
    }

    #[test]
    fn a_source_id_joins_lines_and_a_changed_reference_conflicts() {
        let sheet = parse_upload(
            "invoices.csv",
            b"Source,Invoice,Customer,Date,Item,Qty,Price\nSRC-1,OLD,Acme,01/02/2026,Work,1,10.000\nSRC-1,NEW,Acme,01/02/2026,Parts,1,5.000\n",
            &ParseOptions { separator: ",".to_owned(), ..ParseOptions::default() },
        ).unwrap().sheets.remove(0);
        let mut options = options();
        options.columns.insert(
            0,
            ColumnMap {
                column: 0,
                target: "external_id".to_owned(),
            },
        );
        for column in &mut options.columns {
            if column.target != "external_id" {
                column.column += 1;
            }
        }
        let documents = build_documents(
            "customer_invoices",
            &[(sheet, true, 1, 2, 10, false)],
            &options,
        )
        .unwrap();
        assert_eq!(documents.len(), 1);
        assert_eq!(documents[0].source_key, "SRC-1");
        assert_eq!(documents[0].lines.len(), 2);
        assert!(
            documents[0]
                .issues
                .iter()
                .any(|issue| issue.code == "conflicting_header" && issue.field == "document_key")
        );
        assert!(
            documents[0]
                .issues
                .iter()
                .all(|issue| issue.code != "identity_grouping")
        );
    }

    #[test]
    fn suggestions_are_not_final_when_names_overlap() {
        let suggestions = suggest_mapping(
            "customers",
            &[
                "Client".to_owned(),
                "Customer Name".to_owned(),
                "Company Name".to_owned(),
            ],
        );
        assert!(
            suggestions
                .iter()
                .all(|item| item.target == "party_name" || item.ambiguous)
        );
        assert!(suggestions.iter().any(|item| item.target == "party_name"));
    }

    #[test]
    fn a_changed_header_blocks_an_old_profile() {
        let difference = profile_difference(
            &["Name".to_owned(), "Phone".to_owned()],
            &["Customer".to_owned(), "Phone".to_owned()],
        );
        assert!(difference.unwrap().contains("was not applied"));
        assert!(profile_difference(&["Name".to_owned()], &["Name".to_owned()]).is_none());
    }

    #[test]
    fn xlsx_reads_values_and_refuses_formulas_without_results() {
        let workbook = sample_xlsx(false);
        let parsed = parse_upload("customers.xlsx", &workbook, &ParseOptions::default()).unwrap();
        assert_eq!(parsed.sheets[0].rows[1].cells[0].value, "017");
        assert_eq!(parsed.sheets[0].rows[1].cells[0].kind, CellKind::Text);
        assert!(
            parsed
                .warnings
                .iter()
                .any(|warning| warning.contains("macros"))
        );
        let formulas = sample_xlsx(true);
        let error =
            parse_upload("customers.xlsx", &formulas, &ParseOptions::default()).unwrap_err();
        assert_eq!(error.code, "formula_values_required");
    }

    #[test]
    fn a_pdf_with_binary_bytes_does_not_crash() {
        let mut bytes = b"%PDF-1.4\n".to_vec();
        bytes.push(0xFF);
        bytes.extend_from_slice(
            b"\n1 0 obj << /Type /Page >>\nstream\n(Invoice 9) Tj\nendstream\nendobj\n%%EOF",
        );
        assert!(parse_upload("invoice.pdf", &bytes, &ParseOptions::default()).is_ok());
    }

    #[test]
    fn pdf_text_drops_nulls_and_a_stored_pdf_keeps_its_format() {
        let bytes = b"%PDF-1.4\n1 0 obj << /Type /Page >>\nstream\n(Inv\0oice 7) Tj\nendstream\nendobj\n%%EOF";
        let parsed = parse_upload("invoice.pdf", bytes, &ParseOptions::default()).unwrap();
        let grid = serde_json::to_string(&parsed.sheets).unwrap();
        assert!(!grid.contains('\0'));
        assert!(!grid.contains("\\u0000"));
        assert!(grid.contains("Invoice 7"));
        let stored = stored_without_extraction("invoice.pdf", bytes).unwrap();
        assert_eq!(stored.format, "pdf");
        assert_eq!(
            stored_without_extraction("notes.bin", &[0, 1, 2, 3, 255])
                .unwrap()
                .format,
            "file"
        );
    }

    #[test]
    fn a_plain_file_can_be_stored_and_a_program_is_refused() {
        let stored = stored_without_extraction("notes.bin", b"hello").unwrap();
        assert!(stored.attachment_only);
        assert!(stored.sheets.is_empty());
        let program = stored_without_extraction("run.exe", b"MZ not opened").unwrap_err();
        assert_eq!(program.code, "unsupported_file");
    }

    #[test]
    fn pdf_text_is_extracted_and_encrypted_files_are_refused() {
        let parsed = parse_upload(
            "invoice.pdf",
            &simple_pdf("Invoice 1001"),
            &ParseOptions::default(),
        )
        .unwrap();
        assert!(
            parsed.sheets[0]
                .rows
                .iter()
                .any(|row| row.cells[0].value.contains("Invoice 1001"))
        );
        let compressed = parse_upload(
            "invoice.pdf",
            &flate_pdf("Customer Zoom"),
            &ParseOptions::default(),
        )
        .unwrap();
        assert!(
            compressed.sheets[0]
                .rows
                .iter()
                .any(|row| row.cells[0].value.contains("Customer Zoom"))
        );
        let error = parse_upload(
            "secret.pdf",
            b"%PDF-1.4\n1 0 obj << /Encrypt 2 0 R >> endobj\n",
            &ParseOptions::default(),
        )
        .unwrap_err();
        assert_eq!(error.code, "encrypted_pdf");
        let garbage = parse_upload(
            "noise.pdf",
            &simple_pdf("@@@@ #### $$$$ %%%% ^^^^ &&&& TRN: 99 **** {{{{ |||| ~~~~"),
            &ParseOptions::default(),
        )
        .unwrap();
        let noise = serde_json::to_string(&garbage.sheets).unwrap();
        assert!(
            !noise.contains("Imported line"),
            "unreadable PDF text was turned into an invoice: {noise}"
        );
        let report = parse_upload(
            "expenses.pdf",
            &simple_pdf(&expense_report_fixture()),
            &ParseOptions::default(),
        )
        .unwrap();
        let expense = &report.sheets[0];
        let items = &report.sheets[1];
        assert_eq!(expense.name, "Expense Report");
        assert_eq!(items.name, "Item Details");
        assert_eq!(expense.rows[1].cells[0].value, "03/01/2026");
        assert_eq!(expense.rows[1].cells[1].value, "1291");
        assert_eq!(expense.rows[1].cells[2].value, "COLD STORE");
        assert_eq!(expense.rows[1].cells[5].value, "2.05");
        assert_eq!(expense.rows[1].cells[9].value, "Paid");
        assert_eq!(expense.rows[1].cells[10].value, "PANTRY");
        assert_eq!(items.rows[1].cells[4].value, "SUGAR CUBE");
        assert_eq!(items.rows[1].cells[7].value, "10");
        assert_eq!(items.rows[1].cells[9].value, "0.85");
        assert_eq!(items.rows[2].cells[4].value, "ANCHOR DAILY");
        assert_eq!(items.rows[2].cells[9].value, "1.2");
        let damaged =
            parse_upload("broken.pdf", b"not a pdf", &ParseOptions::default()).unwrap_err();
        assert_eq!(damaged.code, "contents_mismatch");
    }

    #[test]
    fn saved_expense_report_pdf_keeps_its_rows() {
        let path = std::path::Path::new(
            r"C:\Users\DELL\Downloads\ExpenseReport_01_01_26_to_31_10_26eeeeeeee.pdf",
        );
        if !path.is_file() {
            return;
        }
        let bytes = std::fs::read(path).unwrap();
        let parsed = parse_upload(
            "ExpenseReport_01_01_26_to_31_10_26eeeeeeee.pdf",
            &bytes,
            &ParseOptions::default(),
        )
        .unwrap_or_else(|error| panic!("{} {}", error.code, error.message));
        let report = parsed
            .sheets
            .iter()
            .find(|sheet| sheet.name == "Expense Report")
            .expect("expense report sheet");
        let row = |index: usize| {
            report.rows[index]
                .cells
                .iter()
                .map(|cell| cell.value.as_str())
                .collect::<Vec<_>>()
        };
        let first = row(1);
        let second = row(2);
        let third = row(3);
        assert_eq!(first[0], "01/01/2026", "{first:?}");
        assert_eq!(first[3], "WEB DEVELOPMENT", "{first:?}");
        assert_eq!(first[4], "KHCB CORPORATE CRDIT CARD 2127", "{first:?}");
        assert_eq!(first[5], "7.54", "{first:?}");
        assert_eq!(first[10], "INV-DXA2WXPH-0001 WEB DEVELOP USD", "{first:?}");
        assert_eq!(second[0], "03/01/2026", "{second:?}");
        assert_eq!(second[1], "1291", "{second:?}");
        assert_eq!(second[2], "UNIVERSAL COLD STORE TRGD", "{second:?}");
        assert_eq!(second[3], "Petty Expense", "{second:?}");
        assert_eq!(second[5], "2.05", "{second:?}");
        assert_eq!(second[10], "PANTRY", "{second:?}");
        assert_eq!(third[0], "05/01/2026", "{third:?}");
        assert_eq!(third[1], "26/DCM/002871", "{third:?}");
        assert_eq!(third[2], "ALKARRAR TRADING ESTABLISHMENT", "{third:?}");
        assert_eq!(third[3], "Office Maintenance", "{third:?}");
        assert_eq!(third[4], "Cash", "{third:?}");
        assert_eq!(third[5], "6.6", "{third:?}");
        assert_eq!(third[10], "PURCHASED BY MUSTAFA", "{third:?}");
        assert!(
            report.rows.len() > 400,
            "expected the dated expenses, got {}",
            report.rows.len()
        );
        let parties: Vec<&str> = report
            .rows
            .iter()
            .skip(1)
            .map(|row| row.cells[2].value.as_str())
            .collect();
        assert!(
            parties
                .iter()
                .any(|party| *party == "Ramez trading and marketing"),
            "missing joined Ramez name in {parties:?}"
        );
        assert!(parties.iter().all(|party| *party != "and marketing"));
        assert!(parties.iter().all(|party| *party != "market W.L.L"));
        let palace = report.rows.iter().find(|row| row.cells[1].value == "21632");
        let palace = palace.expect("invoice 21632");
        assert_eq!(palace.cells[2].value, "PALACE ENTERPRISES");
        assert!(
            parties
                .iter()
                .any(|party| *party == "Emirates gift market W.L.L")
        );
        let items = parsed
            .sheets
            .iter()
            .find(|sheet| sheet.name == "Item Details")
            .expect("items");
        let haya: Vec<&str> = items
            .rows
            .iter()
            .skip(1)
            .filter(|row| row.cells[2].value.contains("HAYA QUICK"))
            .map(|row| row.cells[4].value.as_str())
            .collect();
        assert!(
            haya.windows(4).any(|names| {
                names
                    == [
                        "electric service sitra",
                        "painting work with material",
                        "plumbing -maintenance",
                        "carpenter work- cavoard sheet fix,door lock,other fitting",
                    ]
            }),
            "{haya:?}"
        );
        let gift: Vec<&str> = items
            .rows
            .iter()
            .skip(1)
            .filter(|row| row.cells[1].value == "97237")
            .map(|row| row.cells[4].value.as_str())
            .collect();
        assert!(gift.iter().any(|name| *name == "Round off"), "{gift:?}");
    }

    #[test]
    fn docx_tables_are_read_and_empty_documents_are_attachments() {
        let parsed =
            parse_upload("parties.docx", &sample_docx(true), &ParseOptions::default()).unwrap();
        assert_eq!(parsed.sheets[0].rows[1].cells[1].value, "012345");
        let empty = parse_upload(
            "picture.docx",
            &sample_docx(false),
            &ParseOptions::default(),
        )
        .unwrap();
        assert!(empty.attachment_only);
        assert!(empty.attachment_reason.contains("Upload attachment"));
    }

    #[test]
    fn error_reports_do_not_keep_active_formula_text() {
        assert_eq!(sanitize_spreadsheet_text("=cmd()"), "'=cmd()");
        assert_eq!(sanitize_spreadsheet_text("Zoom"), "Zoom");
    }

    #[test]
    fn ocr_capability_matches_the_local_tool() {
        let report = capabilities();
        let ocr = report.iter().find(|item| item.id == "ocr").unwrap();
        let installed = command_ok("tesseract", &["--version"]);
        assert_eq!(ocr.available, installed);
        if !installed {
            assert!(ocr.detail.contains("Tesseract"));
        }
    }

    fn sample_xlsx(formula_without_value: bool) -> Vec<u8> {
        let formula = if formula_without_value {
            "<c r=\"C2\"><f>1+1</f></c>"
        } else {
            "<c r=\"C2\"><v>2</v></c>"
        };
        let sheet = format!(
            r#"<?xml version="1.0" encoding="UTF-8"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
<sheetData>
<row r="1"><c r="A1" t="s"><v>0</v></c><c r="B1" t="s"><v>1</v></c></row>
<row r="2" hidden="0"><c r="A2" t="s"><v>2</v></c><c r="B2" t="s"><v>3</v></c>{formula}</row>
</sheetData>
</worksheet>"#
        );
        let mut cursor = Cursor::new(Vec::new());
        {
            let mut writer = zip::ZipWriter::new(&mut cursor);
            let options =
                SimpleFileOptions::default().compression_method(zip::CompressionMethod::Deflated);
            let files = [
                (
                    "xl/workbook.xml",
                    r#"<?xml version="1.0"?><workbook xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="Customers" sheetId="1" r:id="rId1"/></sheets></workbook>"#,
                ),
                (
                    "xl/_rels/workbook.xml.rels",
                    r#"<?xml version="1.0"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="worksheet" Target="worksheets/sheet1.xml"/></Relationships>"#,
                ),
                (
                    "xl/sharedStrings.xml",
                    r#"<?xml version="1.0"?><sst><si><t>Phone</t></si><si><t>Name</t></si><si><t>017</t></si><si><t>Zoom</t></si></sst>"#,
                ),
                ("xl/worksheets/sheet1.xml", sheet.as_str()),
                ("xl/vbaProject.bin", "not-executed"),
            ];
            for (name, body) in files {
                writer.start_file(name, options).unwrap();
                writer.write_all(body.as_bytes()).unwrap();
            }
            writer.finish().unwrap();
        }
        cursor.into_inner()
    }

    fn placed(parts: &[(usize, &str)]) -> String {
        let mut line = String::new();
        for &(at, word) in parts {
            if line.len() < at {
                line.push_str(&" ".repeat(at - line.len()));
            } else if !line.is_empty() && !line.ends_with(' ') {
                line.push(' ');
            }
            line.push_str(word);
        }
        line
    }

    fn expense_layout_header() -> String {
        format!(
            "Expense Report\nDuration: From 01/01/2026 to 31/10/2026\n{}\n{}\n{}\n",
            placed(&[(55, "CATEGORY"), (72, "PAYMENT")]),
            placed(&[
                (0, "DATE"),
                (15, "INVOICE NO."),
                (31, "PARTY NAME"),
                (92, "TOTAL"),
                (110, "DUE DATE"),
                (125, "STATUS"),
            ]),
            placed(&[(55, "NAME"), (72, "TYPE"), (110, "PAID"), (125, "DUE")]),
        )
    }

    fn expense_sheets(pages: &[(usize, String)]) -> Vec<Sheet> {
        let reads: Vec<(usize, String, bool)> = pages
            .iter()
            .map(|(page, text)| (*page, text.clone(), false))
            .collect();
        expense_report_sheets(&reads).unwrap_or_default()
    }

    fn sheet_named<'a>(sheets: &'a [Sheet], name: &str) -> &'a Sheet {
        sheets.iter().find(|sheet| sheet.name == name).unwrap()
    }

    fn cell_rows(sheet: &Sheet) -> Vec<Vec<String>> {
        sheet
            .rows
            .iter()
            .skip(1)
            .map(|row| row.cells.iter().map(|cell| cell.value.clone()).collect())
            .collect()
    }

    #[test]
    fn expense_row_wrapped_party_fragment_stays_on_the_same_expense() {
        let header = expense_layout_header();
        let text = format!(
            "{header}{}\n{}\n# Item name Quantity Price/ Unit VAT % VAT Amount Amount\n1 WIDGET 1 BD 1 0% BD 0 BD 1\nTotal\nSub Total\n{}\n{}\n{}\n# Item name Quantity Price/ Unit VAT % VAT Amount Amount\n1 PANTRY 1 BD 3.355 10% BD 0.335 BD 3.69\nDescription:\nNESCAFE AND PAPER CUPS\n",
            placed(&[
                (0, "01/02/2026"),
                (15, "100"),
                (31, "ANCHOR"),
                (55, "Petty"),
                (61, "Expense"),
                (92, "BD 1"),
                (125, "Paid"),
            ]),
            placed(&[(31, "STORE")]),
            placed(&[(31, "Ramez"), (37, "trading")]),
            placed(&[
                (0, "02/02/2026"),
                (55, "Petty"),
                (61, "Expense"),
                (92, "BD 3.69"),
                (125, "Paid"),
            ]),
            placed(&[(31, "and"), (35, "marketing")]),
        );
        let sheets = expense_sheets(&[(1, text)]);
        let report = sheet_named(&sheets, "Expense Report");
        let rows = cell_rows(report);
        let parties: Vec<&str> = rows.iter().map(|row| row[2].as_str()).collect();
        assert!(
            parties
                .iter()
                .any(|party| *party == "Ramez trading and marketing"),
            "parties: {parties:?}"
        );
        assert!(
            parties.iter().all(|party| *party != "and marketing"),
            "fragment party: {parties:?}"
        );
        assert!(
            report
                .notes
                .iter()
                .all(|note| !note.contains("was joined from wrapped lines")),
            "a party-column wrap is one supplier: {:?}",
            report.notes
        );
        let universal = format!(
            "{header}{}\n{}\n{}\n{}\n# Item name Quantity Price/ Unit VAT % VAT Amount Amount\n1 SUGAR 1 BD 0.773 10% BD 0.077 BD 0.85\nDescription:\nPANTRY\n",
            placed(&[(31, "UNIVERSAL")]),
            placed(&[
                (0, "03/01/2026"),
                (15, "1291"),
                (31, "COLD"),
                (36, "STORE"),
                (55, "Petty"),
                (61, "Expense"),
                (92, "BD 2.05"),
                (125, "Paid"),
            ]),
            placed(&[(31, "TRGD")]),
            placed(&[(0, "")]),
        );
        let universal_rows = cell_rows(&{
            let sheets = expense_sheets(&[(1, universal)]);
            sheet_named(&sheets, "Expense Report").clone()
        });
        assert_eq!(universal_rows[0][2], "UNIVERSAL COLD STORE TRGD");
        let fish = format!(
            "{header}{}\n# Item name Quantity Price/ Unit VAT % VAT Amount Amount\n1 BAPCO 1 BD 5 0% BD 0 BD 5\nTotal\nSub Total\n{}\n{}\n{}\n# Item name Quantity Price/ Unit VAT % VAT Amount Amount\n1 LUNCH 1 BD 26.364 10% BD 2.636 BD 29\n",
            placed(&[
                (0, "31/05/2026"),
                (31, "BAPCO"),
                (55, "Petrol"),
                (92, "BD 5"),
                (125, "Paid"),
            ]),
            placed(&[(31, "KARAVALI"), (40, "FISH")]),
            placed(&[
                (0, "31/05/2026"),
                (55, "REFRESHMENT"),
                (92, "BD 29"),
                (125, "Paid"),
            ]),
            placed(&[(31, "&"), (33, "GRILLS")]),
        );
        let fish_rows = cell_rows(sheet_named(&expense_sheets(&[(1, fish)]), "Expense Report"));
        assert_eq!(fish_rows[0][2], "BAPCO", "{fish_rows:?}");
        assert_eq!(fish_rows[1][2], "KARAVALI FISH & GRILLS", "{fish_rows:?}");
        let hassam = format!(
            "{header}{}\n# Item name Quantity Price/ Unit VAT % VAT Amount Amount\n1 X 1 BD 1 0% BD 0 BD 1\nTotal\n{}\n{}\n{}\n{}\n{}\n# Item name Quantity Price/ Unit VAT % VAT Amount Amount\n1 MIXER 1 BD 2 10% BD 0.2 BD 2.2\n",
            placed(&[
                (0, "05/05/2026"),
                (31, "ANCHOR"),
                (55, "Petrol"),
                (92, "BD 1"),
                (125, "Paid"),
            ]),
            placed(&[(31, "UM"), (34, "AL"), (37, "HASSAM")]),
            placed(&[(31, "BUILDING"), (55, "Office")]),
            placed(&[(0, "06/05/2026"), (92, "BD 2.2"), (125, "Paid"),]),
            placed(&[(31, "MATERIALS"), (55, "Maintenance")]),
            placed(&[(31, "W.L.L")]),
        );
        let hassam_rows = cell_rows(sheet_named(
            &expense_sheets(&[(1, hassam)]),
            "Expense Report",
        ));
        assert_eq!(hassam_rows[0][2], "ANCHOR", "{hassam_rows:?}");
        assert_eq!(
            hassam_rows[1][2], "UM AL HASSAM BUILDING MATERIALS W.L.L",
            "{hassam_rows:?}"
        );
        assert_eq!(hassam_rows[1][3], "Office Maintenance", "{hassam_rows:?}");
        let bright = format!(
            "{header}{}\n{}\n{}\n# Item name Quantity Price/ Unit VAT % VAT Amount Amount\n1 JOB 1 BD 357.5 0% BD 0 BD 357.5\n",
            placed(&[(31, "EVER"), (40, "BRIGHT"), (47, "CO")]),
            placed(&[
                (0, "31/01/2026"),
                (55, "Other"),
                (61, "Exp"),
                (92, "BD 357.5"),
                (125, "Paid"),
            ]),
            placed(&[(31, "W.L.L")]),
        );
        let bright_rows = cell_rows(sheet_named(
            &expense_sheets(&[(1, bright)]),
            "Expense Report",
        ));
        assert_eq!(bright_rows[0][2], "EVER BRIGHT CO W.L.L", "{bright_rows:?}");
        assert_eq!(bright_rows[0][3], "Other Exp", "{bright_rows:?}");
    }

    #[test]
    fn expense_row_party_on_an_invoice_wrap_stays_the_payee() {
        // Page 6 of the expense PDF: the invoice is split around the date
        // (DXA2WXPH- / 0002) on lines that also carry the category, and a
        // supplier at the party column (29, same as SUIT & TIE on that page)
        // shares the invoice line. Those lines start in the invoice column.
        let header = format!(
            "Expense Report\nDuration: From 01/01/2026 to 31/10/2026\n{}\n{}\n{}\n",
            placed(&[(47, "CATEGORY"), (63, "PAYMENT")]),
            placed(&[
                (0, "DATE"),
                (15, "INVOICE NO."),
                (29, "PARTY NAME"),
                (88, "TOTAL"),
                (134, "DUE DATE"),
                (143, "STATUS"),
            ]),
            placed(&[(47, "NAME"), (63, "TYPE")]),
        );
        let text = format!(
            "{header}{}\n# Item name Quantity Price/ Unit VAT % VAT Amount Amount\n1 FUEL 1 BD 4.5 0% BD 0 BD 4.5\nDescription:\nFUEL\n{}\n{}\n{}\n{}\n# Item name Quantity Price/ Unit VAT % VAT Amount Amount\n1 cursor pro 1 BD 7.54 0% BD 0 BD 7.54\nDescription:\nWEB DEVELOP INV-DXA2WXPH-0002 20 US DOLLAR\n",
            placed(&[
                (0, "18/01/2026"),
                (29, "BAPCO"),
                (47, "Petrol"),
                (84, "BD 4.5"),
                (149, "Paid"),
            ]),
            placed(&[
                (11, "DXA2WXPH-"),
                (29, "ZED"),
                (47, "WEB"),
                (59, "CORPORATE")
            ]),
            placed(&[
                (0, "19/01/2026"),
                (84, "BD 7.54"),
                (104, "BD 7.54"),
                (126, "BD 0"),
                (149, "Paid"),
            ]),
            placed(&[
                (11, "0002"),
                (29, "SUPPLIES"),
                (47, "DEVELOPMENT"),
                (59, "CRDIT"),
                (65, "CARD"),
            ]),
            placed(&[(59, "2127")]),
        );
        let sheets = expense_sheets(&[(6, text)]);
        let rows = cell_rows(sheet_named(&sheets, "Expense Report"));
        assert_eq!(rows.len(), 2, "{rows:?}");
        assert_eq!(rows[0][2], "BAPCO", "{rows:?}");
        assert_eq!(rows[0][3], "Petrol", "{rows:?}");
        assert_eq!(rows[0][10], "FUEL", "{rows:?}");
        assert_eq!(rows[1][1], "DXA2WXPH-0002", "{rows:?}");
        assert_eq!(rows[1][2], "ZED SUPPLIES", "{rows:?}");
        assert_eq!(rows[1][3], "WEB DEVELOPMENT", "{rows:?}");
        assert!(
            !rows[1][2].contains("WEB") && !rows[1][2].contains("DEVELOPMENT"),
            "category became the payee: {rows:?}"
        );
    }

    #[test]
    fn expense_row_page_header_does_not_glue_the_next_supplier() {
        let header = expense_layout_header();
        let first = format!(
            "{header}{}\n{}\n{}\n# Item name Quantity Price/ Unit VAT % VAT Amount Amount\n1 BASE 3 BD 17 10% BD 5.1 BD 56.1\nTotal\nSub Total\nDescription:\nthree arising chrome star on round wooden base\n",
            placed(&[(31, "PALACE")]),
            placed(&[
                (0, "14/01/2026"),
                (15, "21632"),
                (55, "Other"),
                (61, "Exp"),
                (92, "BD 56.1"),
                (125, "Paid"),
            ]),
            placed(&[(31, "ENTERPRISES")]),
        );
        let second = format!(
            "{header}{}\n{}\n{}\n# Item name Quantity Price/ Unit VAT % VAT Amount Amount\n1 NESCAFE 1 BD 2 10% BD 0.2 BD 2.2\nDescription:\nPANTRY\nMIT EVENT\n",
            placed(&[(31, "Emirates"), (40, "gift")]),
            placed(&[
                (0, "14/01/2026"),
                (55, "Petty"),
                (61, "Expense"),
                (92, "BD 2.86"),
                (125, "Paid"),
            ]),
            placed(&[(31, "market"), (38, "W.L.L")]),
        );
        let sheets = expense_sheets(&[(1, first), (2, second)]);
        let report = sheet_named(&sheets, "Expense Report");
        let rows = cell_rows(report);
        assert_eq!(rows.len(), 2, "{rows:?}");
        assert_eq!(rows[0][2], "PALACE ENTERPRISES", "{rows:?}");
        assert!(
            !rows[0][2].contains("Emirates"),
            "next supplier glued onto palace: {rows:?}"
        );
        assert_eq!(rows[1][2], "Emirates gift market W.L.L", "{rows:?}");
        assert_ne!(rows[1][2], "market W.L.L");
        assert!(
            !rows[1][2].contains("MIT"),
            "memo became the supplier: {rows:?}"
        );
        assert!(rows[1][10].contains("MIT EVENT"), "{rows:?}");
        assert!(
            report
                .notes
                .iter()
                .all(|note| !note.contains("was joined from wrapped lines")),
            "a party-column wrap does not need review: {:?}",
            report.notes
        );
    }

    #[test]
    fn expense_row_uncertain_party_join_names_its_page() {
        let header = expense_layout_header();
        let text = format!(
            "{header}{}\n{}\n# Item name Quantity Price/ Unit VAT % VAT Amount Amount\n1 WIDGET 1 BD 1 0% BD 0 BD 1\n",
            placed(&[(0, "01/02/2026"), (45, "A"), (92, "BD 1"), (125, "Paid")]),
            placed(&[(47, "BX")]),
        );
        let sheets = expense_sheets(&[(4, text)]);
        let report = sheet_named(&sheets, "Expense Report");
        let rows = cell_rows(report);
        assert_eq!(rows[0][2], "A BX", "{rows:?}");
        assert!(
            report.notes.iter().any(|note| {
                note.contains("Page 4:")
                    && note.contains("A BX")
                    && note.contains("was joined from wrapped lines")
            }),
            "notes: {:?}",
            report.notes
        );
    }

    #[test]
    fn expense_row_four_items_stay_in_source_order_with_a_separate_memo() {
        let header = expense_layout_header();
        let text = format!(
            "{header}{}\n{}\n{}\n# Item name Quantity Price/ Unit VAT % VAT Amount Amount\n1 electric service sitra 1 BD 30 10% BD 3 BD 33\n2 painting work with material 1 BD 30 10% BD 3 BD 33\n{header}3 plumbing -maintenance 1 BD 7 10% BD 0.7 BD 7.7\n{}\n4 1 BD 30 10% BD 3 BD 33\n{}\nTotal\nSub Total\nDescription:\nkallath office work ware house work sitra\n",
            placed(&[(31, "HAYA"), (36, "QUICK")]),
            placed(&[
                (0, "12/04/2026"),
                (55, "Office"),
                (92, "BD 106.7"),
                (125, "Paid"),
            ]),
            placed(&[
                (31, "SERVE"),
                (37, "CO"),
                (40, "W.L.L"),
                (55, "Maintenance")
            ]),
            placed(&[(31, "carpenter work- cavoard sheet")]),
            placed(&[(31, "fix,door lock,other fitting")]),
        );
        let sheets = expense_sheets(&[(1, text)]);
        let rows = cell_rows(sheet_named(&sheets, "Expense Report"));
        assert_eq!(rows.len(), 1, "{rows:?}");
        assert_eq!(rows[0][2], "HAYA QUICK SERVE CO W.L.L", "{rows:?}");
        assert_eq!(rows[0][3], "Office Maintenance", "{rows:?}");
        assert_eq!(
            rows[0][10], "kallath office work ware house work sitra",
            "{rows:?}"
        );
        let items = cell_rows(sheet_named(&sheets, "Item Details"));
        let names: Vec<&str> = items.iter().map(|row| row[4].as_str()).collect();
        assert_eq!(
            names,
            vec![
                "electric service sitra",
                "painting work with material",
                "plumbing -maintenance",
                "carpenter work- cavoard sheet fix,door lock,other fitting",
            ],
            "{names:?}"
        );
        assert_eq!(items[2][8], "0.7");
        assert_eq!(items[2][9], "7.7");
    }

    #[test]
    fn expense_row_round_off_stays_on_the_expense() {
        let header = expense_layout_header();
        let text = format!(
            "{header}{}\n# Item name Quantity Price/ Unit VAT % VAT Amount Amount\n1 Gift Set 50 BD 2.57 0% BD 0 BD 128.5\nTotal\nSub Total\nRound off BD 0.500\n{}\n# Item name Quantity Price/ Unit VAT % VAT Amount Amount\n1 ASPEN GOSI 1 BD 2142.15 0% BD 0 BD 2142.15\nTotal\nSub Total\nRound off - BD 0.15\n",
            placed(&[
                (0, "17/01/2026"),
                (15, "97237"),
                (31, "AK"),
                (34, "FLASH"),
                (92, "BD 129"),
                (125, "Paid"),
            ]),
            placed(&[
                (0, "18/01/2026"),
                (55, "GOSI"),
                (92, "BD 2142"),
                (125, "Paid"),
            ]),
        );
        let sheets = expense_sheets(&[(1, text)]);
        let rows = cell_rows(sheet_named(&sheets, "Expense Report"));
        assert_eq!(rows[0][5], "129");
        assert_eq!(rows[1][5], "2142");
        let items = cell_rows(sheet_named(&sheets, "Item Details"));
        let gift: Vec<&Vec<String>> = items.iter().filter(|row| row[1] == "97237").collect();
        assert!(
            gift.iter().any(|row| row[4] == "Gift Set"
                && row[5] == "50"
                && row[6] == "2.57"
                && row[9] == "128.5"),
            "{gift:?}"
        );
        assert!(
            gift.iter()
                .any(|row| row[4] == "Round off" && row[6] == "0.500" && row[9] == "0.500"),
            "{gift:?}"
        );
        let gosi: Vec<&Vec<String>> = items.iter().filter(|row| row[0] == "18/01/2026").collect();
        assert!(
            gosi.iter()
                .any(|row| row[4] == "Round off" && row[6] == "-0.15" && row[9] == "-0.15"),
            "{gosi:?}"
        );
    }

    #[test]
    fn expense_row_one_line_expense_stays_one_line() {
        let header = expense_layout_header();
        let text = format!(
            "{header}{}\n# Item name Quantity Price/ Unit VAT % VAT Amount Amount\n{}\n1 Nights Double 1 BD 10 0% BD 0 BD 10\n{}\nTotal\nSub Total\nDescription:\nFUEL\n",
            placed(&[
                (0, "06/01/2026"),
                (31, "SOLO"),
                (55, "Petrol"),
                (92, "BD 10"),
                (125, "Paid"),
            ]),
            placed(&[(31, "5 X Superior Single Room")]),
            placed(&[(31, "night X 2 Nights")]),
        );
        let sheets = expense_sheets(&[(1, text)]);
        let rows = cell_rows(sheet_named(&sheets, "Expense Report"));
        assert_eq!(rows.len(), 1, "{rows:?}");
        assert_eq!(rows[0][2], "SOLO");
        assert_eq!(rows[0][10], "FUEL");
        let items = cell_rows(sheet_named(&sheets, "Item Details"));
        assert_eq!(items.len(), 1, "{items:?}");
        assert!(
            items[0][4].contains("5 X Superior Single Room"),
            "{items:?}"
        );
        assert!(items[0][4].contains("Nights Double"), "{items:?}");
        assert!(items[0][4].contains("night X 2 Nights"), "{items:?}");
        assert_eq!(items[0][5], "1");
        assert_eq!(items[0][6], "10");
        assert_eq!(items[0][9], "10");
    }

    #[test]
    fn expense_row_empty_page_does_not_become_an_expense() {
        let header = expense_layout_header();
        let text = format!(
            "{header}{}\n# Item name Quantity Price/ Unit VAT % VAT Amount Amount\n1 FUEL 1 BD 4 0% BD 0 BD 4\nDescription:\nFUEL\n",
            placed(&[
                (0, "06/01/2026"),
                (31, "BAPCO"),
                (55, "Petrol"),
                (92, "BD 4"),
                (125, "Paid"),
            ]),
        );
        let sheets = expense_sheets(&[
            (1, text),
            (2, String::new()),
            (3, " \n\n".to_owned()),
            (4, expense_layout_header()),
        ]);
        let rows = cell_rows(sheet_named(&sheets, "Expense Report"));
        assert_eq!(rows.len(), 1, "{rows:?}");
        assert_eq!(rows[0][2], "BAPCO");
        let items = cell_rows(sheet_named(&sheets, "Item Details"));
        assert_eq!(items.len(), 1, "{items:?}");
    }

    fn expense_report_fixture() -> String {
        let header = format!(
            "{:<15}{:<14}{:<30}{:<18}{:<12}{}",
            "DATE", "INVOICE NO.", "PARTY NAME", "TOTAL", "DUE DATE", "STATUS"
        );
        let expense = format!(
            "{:<15}{:<14}{:<30}{:<18}{:<12}{}",
            "03/01/2026", "1291", "COLD STORE", "BD 2.05", "20/01/2026", "Paid"
        );
        format!(
            "Expense Report\n{header}\n{expense}\n# Item name Quantity Price/ Unit VAT % VAT Amount Amount\n1 SUGAR CUBE 1 BD 0.773 10% BD 0.077 BD 0.85\n2 ANCHOR DAILY 1 BD 1.091 10% BD 0.109 BD 1.2\nDescription:\nPANTRY\n"
        )
    }

    fn simple_pdf(text: &str) -> Vec<u8> {
        pdf_with_stream(&format!("BT /F1 12 Tf ({text}) Tj ET"), false)
    }

    fn flate_pdf(text: &str) -> Vec<u8> {
        pdf_with_stream(&format!("BT ({text}) Tj ET"), true)
    }

    fn pdf_with_stream(stream: &str, compress: bool) -> Vec<u8> {
        let (data, filter) = if compress {
            use flate2::Compression;
            use flate2::write::ZlibEncoder;
            let mut encoder = ZlibEncoder::new(Vec::new(), Compression::default());
            encoder.write_all(stream.as_bytes()).unwrap();
            (encoder.finish().unwrap(), "/Filter /FlateDecode ")
        } else {
            (stream.as_bytes().to_vec(), "")
        };
        let objects = vec![
            b"1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n".to_vec(),
            b"2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj\n".to_vec(),
            b"3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 300 144] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >> endobj\n".to_vec(),
            format!("4 0 obj << {filter}/Length {} >> stream\n", data.len()).into_bytes(),
            b"5 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Helvetica >> endobj\n".to_vec(),
        ];
        let mut body = b"%PDF-1.4\n".to_vec();
        let mut offsets = Vec::new();
        for (index, object) in objects.iter().enumerate() {
            offsets.push(body.len());
            if index == 3 {
                body.extend(object);
                body.extend(&data);
                body.extend(b"\nendstream endobj\n");
            } else {
                body.extend(object);
            }
        }
        let xref = body.len();
        let mut trailer = format!("xref\n0 6\n0000000000 65535 f \n");
        for offset in offsets {
            trailer.push_str(&format!("{offset:010} 00000 n \n"));
        }
        trailer.push_str(&format!(
            "trailer << /Size 6 /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF"
        ));
        body.extend(trailer.as_bytes());
        body
    }

    fn sample_docx(with_text: bool) -> Vec<u8> {
        let document = if with_text {
            r#"<?xml version="1.0"?><w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body><w:tbl><w:tr><w:tc><w:p><w:r><w:t>Name</w:t></w:r></w:p></w:tc><w:tc><w:p><w:r><w:t>Phone</w:t></w:r></w:p></w:tc></w:tr><w:tr><w:tc><w:p><w:r><w:t>Zoom</w:t></w:r></w:p></w:tc><w:tc><w:p><w:r><w:t>012345</w:t></w:r></w:p></w:tc></w:tr></w:tbl></w:body></w:document>"#
        } else {
            r#"<?xml version="1.0"?><w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body><w:p></w:p></w:body></w:document>"#
        };
        let mut cursor = Cursor::new(Vec::new());
        {
            let mut writer = zip::ZipWriter::new(&mut cursor);
            writer
                .start_file("word/document.xml", SimpleFileOptions::default())
                .unwrap();
            writer.write_all(document.as_bytes()).unwrap();
            writer.finish().unwrap();
        }
        cursor.into_inner()
    }

    #[test]
    fn register_document_types_map_only_to_what_the_import_creates() {
        // A Vyapar "Sale" row is an ordinary sales invoice.
        assert!(kind_issue("customer_invoices", "Sale").is_none());
        assert!(kind_issue("customer_invoices", "Sales").is_none());
        assert!(kind_issue("customer_invoices", "Tax Invoice").is_none());
        assert!(kind_issue("customer_invoices", "").is_none());
        assert!(kind_issue("supplier_bills", "Purchase").is_none());
        // A credit note or return would be booked as a positive document.
        for credit in ["Credit Note", "credit note", "Sale Return", "Refund"] {
            let (message, _) = kind_issue("customer_invoices", credit).expect(credit);
            assert!(message.contains("credit note"), "{message}");
        }
        assert!(kind_issue("supplier_bills", "Purchase Return").is_some());
        // An unknown type is not guessed to be an invoice.
        for other in ["Sale Order", "Estimate", "Delivery Challan", "Payment-In"] {
            assert!(kind_issue("customer_invoices", other).is_some(), "{other}");
        }
    }

    #[test]
    fn a_pdf_over_the_page_limit_is_refused_before_pages_are_merged() {
        let mut bytes = b"%PDF-1.4\n".to_vec();
        for page in 0..=MAX_PAGES {
            bytes.extend(format!("{} 0 obj << /Type /Page >> endobj\n", page + 3).into_bytes());
        }
        // Fewer text streams than pages used to merge everything into one page.
        bytes.extend(
            b"40 0 obj << /Length 20 >> stream\nBT (Sale Report) Tj ET\nendstream endobj\n",
        );
        let refused = pdf_pages(&bytes).err().expect("over the limit");
        assert_eq!(refused.code, "too_many_pages");
        let refused = parse_pdf(&bytes, &[]).err().expect("over the limit");
        assert_eq!(refused.code, "too_many_pages");
    }

    #[test]
    fn a_damaged_pdf_is_not_reported_as_a_scanned_page() {
        let refused = parse_pdf(b"%PDF-1.4\n\x00\x01garbage that is not a pdf", &[])
            .err()
            .expect("damaged");
        assert_eq!(refused.code, "damaged_file");
    }

    #[test]
    fn a_sales_register_pdf_gets_the_spreadsheet_route() {
        let refused = parse_pdf(&simple_pdf("Sale Report"), &[])
            .err()
            .expect("sales register");
        assert_eq!(refused.code, "sales_register_pdf");
        assert!(refused.message.contains("Excel or CSV"));
        assert!(is_sales_register(&[(
            1,
            "Company W.L.L\nSale Report\nDuration: From 01/01/2026 to 30/11/2026".to_owned(),
            false
        )]));
        assert!(!is_sales_register(&[(
            1,
            "Tax Invoice\nSale Reporting services 100.000".to_owned(),
            false
        )]));
    }

    #[test]
    fn statements_quotations_and_proformas_are_not_bills() {
        assert!(!kind_matches("supplier_bills", "Supplier statement"));
        assert!(!kind_matches("supplier_bills", "Proforma invoice"));
        assert!(!kind_matches("supplier_bills", "Quotation"));
        assert!(kind_matches("supplier_bills", "Supplier bill"));
        assert!(kind_matches("supplier_bills", "Tax Invoice"));
    }

    #[test]
    fn a_repeated_bill_number_keeps_the_supplier_in_the_source_key() {
        let alpha = fit_source_key("1001", "Alpha Trading");
        let beta = fit_source_key("1001", "Beta Supplies");
        assert_ne!(alpha, beta);
        assert_ne!(alpha, "1001");
    }

    #[test]
    fn activity_customer_and_project_do_not_take_the_party_column() {
        let suggestions = suggest_mapping(
            "supplier_bills",
            &[
                "Customer".to_owned(),
                "Supplier".to_owned(),
                "Activity".to_owned(),
                "Customer attribution".to_owned(),
                "Project".to_owned(),
                "NEX".to_owned(),
            ],
        );
        let target = |header: &str| {
            suggestions
                .iter()
                .find(|item| item.header == header)
                .map(|item| item.target.as_str())
                .unwrap_or("")
        };
        assert_eq!(target("Customer"), "party_name");
        assert_eq!(target("Supplier"), "party_name");
        assert_eq!(target("Activity"), "activity");
        assert_eq!(target("Customer attribution"), "customer_attribution");
        assert_eq!(target("Project"), "project");
        assert_eq!(target("NEX"), "");
    }

    #[test]
    fn expense_category_stays_separate_from_payee_activity_and_account() {
        let suggestions = suggest_mapping(
            "expenses",
            &[
                "Payee".to_owned(),
                "Activity".to_owned(),
                "Expense Account".to_owned(),
                "Expense Category".to_owned(),
                "Category".to_owned(),
                "Category Name".to_owned(),
                "Status".to_owned(),
                "Payment Type".to_owned(),
                "Batelco".to_owned(),
            ],
        );
        let target = |header: &str| {
            suggestions
                .iter()
                .find(|item| item.header == header)
                .map(|item| (item.target.as_str(), item.ambiguous))
                .unwrap_or(("", true))
        };
        assert_eq!(target("Payee"), ("party_name", false));
        assert_eq!(target("Activity"), ("activity", false));
        assert_eq!(target("Expense Account"), ("account_code", false));
        assert_eq!(target("Expense Category"), ("expense_category", false));
        assert_eq!(target("Category"), ("expense_category", false));
        assert_eq!(target("Category Name"), ("expense_category", false));
        assert_eq!(target("Batelco"), ("", false));
        assert_eq!(target("Status"), ("settlement", false));
        assert_eq!(target("Payment Type"), ("cash_account", false));

        let parsed = parse_upload(
            "expenses.csv",
            b"Invoice,Payee,Category,Activity,Expense Account\nE-1,Gulf Press,Batelco,Events,6100\n",
            &ParseOptions::default(),
        )
        .unwrap();
        let mut mapped = options();
        mapped.columns = vec![
            ColumnMap {
                column: 0,
                target: "document_key".to_owned(),
            },
            ColumnMap {
                column: 1,
                target: "party_name".to_owned(),
            },
            ColumnMap {
                column: 2,
                target: "expense_category".to_owned(),
            },
            ColumnMap {
                column: 3,
                target: "activity".to_owned(),
            },
            ColumnMap {
                column: 4,
                target: "account_code".to_owned(),
            },
        ];
        let documents = build_documents(
            "expenses",
            &[(parsed.sheets[0].clone(), true, 1, 2, 2, false)],
            &mapped,
        )
        .unwrap();
        assert_eq!(
            documents[0].fields["party_name"].as_str(),
            Some("Gulf Press")
        );
        assert_eq!(
            documents[0].fields["expense_category"].as_str(),
            Some("Batelco")
        );
        assert_eq!(documents[0].fields["activity"].as_str(), Some("Events"));
        assert_eq!(documents[0].lines[0]["account_code"].as_str(), Some("6100"));
    }
}
