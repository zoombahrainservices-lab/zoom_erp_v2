use std::fs::{self, File, OpenOptions};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

use image::{ImageFormat, ImageReader, Limits};
use serde::Serialize;
use sha2::{Digest, Sha256};
use sqlx::PgPool;
use uuid::Uuid;

use crate::ledger::{self, LedgerError};
use crate::sales::{self, AllocationInput, ReceiptInput};

pub const MAX_ATTACHMENT_BYTES: usize = 20 * 1024 * 1024;
const STAGING_MAX_AGE: Duration = Duration::from_secs(24 * 60 * 60);
const IMAGE_DECODE_LIMIT: u64 = 32 * 1024 * 1024;

#[derive(Debug)]
pub enum StoreError {
    InvalidName,
    Escape,
    Exists,
    Missing,
    Io(std::io::Error),
}

impl std::fmt::Display for StoreError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::InvalidName => write!(formatter, "The attachment name is not valid."),
            Self::Escape => {
                write!(
                    formatter,
                    "The attachment is outside the storage directory."
                )
            }
            Self::Exists => write!(formatter, "The attachment file already exists."),
            Self::Missing => write!(formatter, "The attachment file is missing."),
            Self::Io(_) => write!(formatter, "The attachment file could not be stored."),
        }
    }
}

impl std::error::Error for StoreError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Io(error) => Some(error),
            _ => None,
        }
    }
}

pub trait AttachmentStore: Send + Sync {
    fn staging_file(&self, id: Uuid) -> Result<PathBuf, StoreError>;
    fn staged_path(&self, id: Uuid) -> Result<PathBuf, StoreError>;
    fn promote(&self, company_id: Uuid, id: Uuid) -> Result<(), StoreError>;
    fn remove_final(&self, company_id: Uuid, id: Uuid) -> Result<(), StoreError>;
    fn remove_staging(&self, id: Uuid);
    fn open_final(&self, company_id: Uuid, id: Uuid) -> Result<File, StoreError>;
    fn sweep_staging(&self, max_age: Duration) -> usize;
    fn final_exists(&self, company_id: Uuid, id: Uuid) -> bool;
    fn save_import(&self, company_id: Uuid, id: Uuid, bytes: &[u8]) -> Result<(), StoreError>;
    fn read_import(&self, company_id: Uuid, id: Uuid) -> Result<Vec<u8>, StoreError>;
    fn remove_import(&self, company_id: Uuid, id: Uuid) -> Result<(), StoreError>;
}

#[derive(Debug)]
pub struct LocalAttachmentStore {
    root: PathBuf,
}

impl LocalAttachmentStore {
    pub fn open(directory: &Path) -> Result<Self, StoreError> {
        if directory.as_os_str().is_empty() {
            return Err(StoreError::InvalidName);
        }
        fs::create_dir_all(directory.join("files")).map_err(StoreError::Io)?;
        fs::create_dir_all(directory.join("staging")).map_err(StoreError::Io)?;
        fs::create_dir_all(directory.join("imports")).map_err(StoreError::Io)?;
        let root = directory.canonicalize().map_err(StoreError::Io)?;
        Ok(Self { root })
    }

    fn staging_path(&self, id: Uuid) -> Result<PathBuf, StoreError> {
        Ok(self.root.join("staging").join(format!("{id}.part")))
    }

    fn final_path(&self, company_id: Uuid, id: Uuid) -> Result<PathBuf, StoreError> {
        let key = format!("{company_id}/{id}");
        let (company_id, id) = parse_storage_key(&key)?;
        let path = self
            .root
            .join("files")
            .join(company_id.to_string())
            .join(id.to_string());
        Ok(path)
    }

    fn import_path(&self, company_id: Uuid, id: Uuid) -> Result<PathBuf, StoreError> {
        let company = company_id.to_string();
        let name = id.to_string();
        if company.contains(['/', '\\']) || name.contains(['/', '\\']) {
            return Err(StoreError::InvalidName);
        }
        Ok(self.root.join("imports").join(company).join(name))
    }

    fn ensure_inside(&self, path: &Path) -> Result<(), StoreError> {
        let canonical = path.canonicalize().map_err(StoreError::Io)?;
        if canonical.starts_with(&self.root) {
            Ok(())
        } else {
            Err(StoreError::Escape)
        }
    }
}

impl AttachmentStore for LocalAttachmentStore {
    fn staging_file(&self, id: Uuid) -> Result<PathBuf, StoreError> {
        let path = self.staging_path(id)?;
        OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&path)
            .map_err(StoreError::Io)?;
        self.ensure_inside(&path)?;
        Ok(path)
    }

    fn staged_path(&self, id: Uuid) -> Result<PathBuf, StoreError> {
        let path = self.staging_path(id)?;
        if path.exists() {
            self.ensure_inside(&path)?;
        }
        Ok(path)
    }

    fn promote(&self, company_id: Uuid, id: Uuid) -> Result<(), StoreError> {
        let staging = self.staging_path(id)?;
        self.ensure_inside(&staging)?;
        let destination = self.final_path(company_id, id)?;
        if destination.exists() {
            return Err(StoreError::Exists);
        }
        if let Some(parent) = destination.parent() {
            fs::create_dir_all(parent).map_err(StoreError::Io)?;
        }
        fs::rename(&staging, &destination).map_err(StoreError::Io)?;
        if let Err(error) = self.ensure_inside(&destination) {
            let _ = fs::remove_file(&destination);
            return Err(error);
        }
        Ok(())
    }

    fn remove_final(&self, company_id: Uuid, id: Uuid) -> Result<(), StoreError> {
        let path = self.final_path(company_id, id)?;
        if !path.exists() {
            return Ok(());
        }
        self.ensure_inside(&path)?;
        fs::remove_file(path).map_err(StoreError::Io)
    }

    fn remove_staging(&self, id: Uuid) {
        if let Ok(path) = self.staging_path(id)
            && path
                .file_name()
                .and_then(|name| name.to_str())
                .is_some_and(|name| name == format!("{id}.part"))
        {
            let _ = fs::remove_file(path);
        }
    }

    fn open_final(&self, company_id: Uuid, id: Uuid) -> Result<File, StoreError> {
        let path = self.final_path(company_id, id)?;
        if !path.is_file() {
            return Err(StoreError::Missing);
        }
        self.ensure_inside(&path)?;
        File::open(path).map_err(StoreError::Io)
    }

    fn sweep_staging(&self, max_age: Duration) -> usize {
        let directory = self.root.join("staging");
        let Ok(entries) = fs::read_dir(&directory) else {
            return 0;
        };
        let mut removed = 0;
        for entry in entries.flatten() {
            let Ok(file_type) = entry.file_type() else {
                continue;
            };
            if !file_type.is_file() {
                continue;
            }
            let name = entry.file_name();
            let Some(name) = name.to_str() else {
                continue;
            };
            if !name.ends_with(".part") || name.contains(['/', '\\', ':']) || name.contains("..") {
                continue;
            }
            let Ok(modified) = entry.metadata().and_then(|metadata| metadata.modified()) else {
                continue;
            };
            let Ok(age) = SystemTime::now().duration_since(modified) else {
                continue;
            };
            if age >= max_age && fs::remove_file(entry.path()).is_ok() {
                removed += 1;
            }
        }
        removed
    }

    fn final_exists(&self, company_id: Uuid, id: Uuid) -> bool {
        self.final_path(company_id, id)
            .ok()
            .is_some_and(|path| path.is_file())
    }

    fn save_import(&self, company_id: Uuid, id: Uuid, bytes: &[u8]) -> Result<(), StoreError> {
        let path = self.import_path(company_id, id)?;
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent).map_err(StoreError::Io)?;
        }
        if path.exists() {
            return Err(StoreError::Exists);
        }
        let mut file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&path)
            .map_err(StoreError::Io)?;
        file.write_all(bytes).map_err(StoreError::Io)?;
        file.sync_all().map_err(StoreError::Io)?;
        self.ensure_inside(&path)
    }

    fn read_import(&self, company_id: Uuid, id: Uuid) -> Result<Vec<u8>, StoreError> {
        let path = self.import_path(company_id, id)?;
        if !path.is_file() {
            return Err(StoreError::Missing);
        }
        self.ensure_inside(&path)?;
        fs::read(path).map_err(StoreError::Io)
    }

    fn remove_import(&self, company_id: Uuid, id: Uuid) -> Result<(), StoreError> {
        let path = self.import_path(company_id, id)?;
        if !path.exists() {
            return Ok(());
        }
        self.ensure_inside(&path)?;
        fs::remove_file(path).map_err(StoreError::Io)
    }
}

pub fn parse_storage_key(key: &str) -> Result<(Uuid, Uuid), StoreError> {
    if key.contains(['\\', ':', '.']) || key.contains("..") {
        return Err(StoreError::InvalidName);
    }
    let Some((company, id)) = key.split_once('/') else {
        return Err(StoreError::InvalidName);
    };
    if company.contains('/') || id.contains('/') {
        return Err(StoreError::InvalidName);
    }
    let company_id = Uuid::parse_str(company).map_err(|_| StoreError::InvalidName)?;
    let attachment_id = Uuid::parse_str(id).map_err(|_| StoreError::InvalidName)?;
    if format!("{company_id}/{attachment_id}") != key {
        return Err(StoreError::InvalidName);
    }
    Ok((company_id, attachment_id))
}

pub fn display_name(raw: &str) -> Result<String, LedgerError> {
    let name = raw.trim();
    if name.is_empty()
        || name.chars().count() > 160
        || name.contains(['/', '\\', ':', '\0'])
        || name.contains("..")
        || name.starts_with('.')
        || name.chars().any(char::is_control)
    {
        return Err(LedgerError::Validation(
            "attachment_name",
            "Use a file name such as proof.pdf, without a folder or an alternate data stream.",
        ));
    }
    Ok(name.to_owned())
}

pub fn source_kind(route: &str) -> Result<&'static str, LedgerError> {
    match route {
        "customer-invoices" => Ok("customer_invoice"),
        "customer-receipts" => Ok("customer_receipt"),
        "supplier-bills" => Ok("supplier_bill"),
        "expenses" => Ok("direct_expense"),
        "supplier-payments" => Ok("supplier_payment"),
        "bank-transfers" => Ok("bank_transfer"),
        "cheques" => Ok("cheque"),
        "assets" => Ok("asset"),
        "asset-documents" => Ok("asset_document"),
        "asset-maintenance" => Ok("asset_maintenance"),
        _ => Err(LedgerError::NotFound),
    }
}

#[derive(Debug, Clone, Serialize)]
pub struct Attachment {
    pub id: Uuid,
    pub source_kind: String,
    pub source_id: Uuid,
    pub file_name: String,
    pub content_type: String,
    pub byte_size: i64,
    pub checksum_sha256: Option<String>,
    pub category: String,
    pub description: Option<String>,
    pub review_status: String,
    pub reviewed_at: Option<String>,
    pub review_note: Option<String>,
    pub availability: String,
    pub created_at: String,
    pub created_by: Option<Uuid>,
    pub uploader: Option<String>,
    pub linked_receipt_id: Option<Uuid>,
    pub linked_receipt_number: Option<String>,
    pub replaced_by: Option<Uuid>,
    pub storage_mode: String,
}

#[derive(Debug, Serialize)]
pub struct UploadResult {
    pub attachment: Attachment,
    pub duplicate: bool,
    pub message: Option<&'static str>,
}

#[derive(Debug, Serialize)]
pub struct RecordedPayment {
    pub attachment: Attachment,
    pub receipt: sales::Receipt,
}

pub struct Download {
    pub file_name: String,
    pub content_type: String,
    pub byte_size: i64,
    pub file: Option<File>,
    pub bytes: Option<Vec<u8>>,
}

#[derive(Debug, Clone, serde::Deserialize, Serialize, PartialEq, Eq)]
pub struct ManifestEntry {
    pub id: Uuid,
    pub company_id: Uuid,
    pub checksum_sha256: String,
    pub byte_size: u64,
    pub storage_key: String,
}

struct Parent {
    vertical_id: Option<Uuid>,
    group_numbering: bool,
    organization_id: Option<Uuid>,
    state: String,
}

#[derive(sqlx::FromRow)]
struct AttachmentRow {
    id: Uuid,
    source_kind: String,
    source_id: Uuid,
    file_name: String,
    content_type: String,
    byte_size: i64,
    checksum_sha256: Option<String>,
    category: String,
    description: Option<String>,
    review_status: String,
    reviewed_at: Option<String>,
    review_note: Option<String>,
    availability: String,
    created_at: String,
    created_by: Option<Uuid>,
    uploader: Option<String>,
    linked_receipt_id: Option<Uuid>,
    linked_receipt_number: Option<String>,
    replaced_by: Option<Uuid>,
    storage_mode: String,
}

impl From<AttachmentRow> for Attachment {
    fn from(row: AttachmentRow) -> Self {
        Self {
            id: row.id,
            source_kind: row.source_kind,
            source_id: row.source_id,
            file_name: row.file_name,
            content_type: row.content_type,
            byte_size: row.byte_size,
            checksum_sha256: row.checksum_sha256,
            category: row.category,
            description: row.description,
            review_status: row.review_status,
            reviewed_at: row.reviewed_at,
            review_note: row.review_note,
            availability: row.availability,
            created_at: row.created_at,
            created_by: row.created_by,
            uploader: row.uploader,
            linked_receipt_id: row.linked_receipt_id,
            linked_receipt_number: row.linked_receipt_number,
            replaced_by: row.replaced_by,
            storage_mode: row.storage_mode,
        }
    }
}

pub(crate) struct CheckedFile {
    file_name: String,
    content_type: &'static str,
    checksum: String,
    size: i64,
}

pub fn sweep_old_staging(store: &dyn AttachmentStore) -> usize {
    store.sweep_staging(STAGING_MAX_AGE)
}

pub async fn list_for_document(
    pool: &PgPool,
    company_id: Uuid,
    kind: &str,
    source_id: Uuid,
) -> Result<Vec<Attachment>, LedgerError> {
    let _parent = visible_parent(pool, company_id, kind, source_id).await?;
    let rows = sqlx::query_as::<_, AttachmentRow>(SELECT_LIST)
        .bind(company_id)
        .bind(kind)
        .bind(source_id)
        .bind(kind == "customer_receipt")
        .fetch_all(pool)
        .await
        .map_err(ledger::database)?;
    Ok(rows.into_iter().map(Attachment::from).collect())
}

#[allow(clippy::too_many_arguments)]
pub async fn publish_bytes(
    pool: &PgPool,
    files: &dyn AttachmentStore,
    max_bytes: u64,
    company_id: Uuid,
    actor: Uuid,
    kind: &str,
    source_id: Uuid,
    file_name: &str,
    declared_type: &str,
    category: &str,
    description: Option<&str>,
    bytes: &[u8],
) -> Result<UploadResult, LedgerError> {
    let _parent = visible_parent(pool, company_id, kind, source_id).await?;
    if bytes.is_empty() || bytes.len() as u64 > max_bytes {
        return Err(size_error());
    }
    let id = Uuid::new_v4();
    let staging = files.staging_file(id).map_err(store_error)?;
    let write = (|| -> Result<(), StoreError> {
        let mut file = OpenOptions::new()
            .write(true)
            .truncate(true)
            .open(&staging)
            .map_err(StoreError::Io)?;
        file.write_all(bytes).map_err(StoreError::Io)?;
        file.sync_all().map_err(StoreError::Io)?;
        Ok(())
    })();
    if let Err(error) = write {
        files.remove_staging(id);
        return Err(store_error(error));
    }
    finish_staged(
        pool,
        files,
        max_bytes,
        company_id,
        actor,
        kind,
        source_id,
        id,
        file_name,
        declared_type,
        category,
        description,
        None,
    )
    .await
}

#[allow(clippy::too_many_arguments)]
pub async fn finish_staged(
    pool: &PgPool,
    files: &dyn AttachmentStore,
    max_bytes: u64,
    company_id: Uuid,
    actor: Uuid,
    kind: &str,
    source_id: Uuid,
    id: Uuid,
    file_name: &str,
    declared_type: &str,
    category: &str,
    description: Option<&str>,
    supersedes: Option<Uuid>,
) -> Result<UploadResult, LedgerError> {
    let outcome = finish_staged_inner(
        pool,
        files,
        max_bytes,
        company_id,
        actor,
        kind,
        source_id,
        id,
        file_name,
        declared_type,
        category,
        description,
        supersedes,
    )
    .await;
    if outcome.is_err() {
        files.remove_staging(id);
    }
    outcome
}

#[allow(clippy::too_many_arguments)]
async fn finish_staged_inner(
    pool: &PgPool,
    files: &dyn AttachmentStore,
    max_bytes: u64,
    company_id: Uuid,
    actor: Uuid,
    kind: &str,
    source_id: Uuid,
    id: Uuid,
    file_name: &str,
    declared_type: &str,
    category: &str,
    description: Option<&str>,
    supersedes: Option<Uuid>,
) -> Result<UploadResult, LedgerError> {
    let _parent = visible_parent(pool, company_id, kind, source_id).await?;
    let description = clean_note(description)?;
    let category = canonical_category(kind, category)?;
    let checked = check_staged(files, id, max_bytes, file_name, declared_type)?;
    if kind == "asset" && claims_vehicle_licence(description.as_deref()) {
        let path = files.staged_path(id).map_err(store_error)?;
        let bytes = read_limited(&path, max_bytes)?;
        require_vehicle_licence(checked.content_type, &bytes)?;
    }
    if kind == "asset" && claims_vehicle_insurance(description.as_deref()) {
        let path = files.staged_path(id).map_err(store_error)?;
        let bytes = read_limited(&path, max_bytes)?;
        require_vehicle_document(
            checked.content_type,
            &bytes,
            "vehicle_insurance",
            "Use a PDF or a photo of the motor insurance certificate. A CV, spreadsheet, or program is not stored.",
            "The motor insurance certificate could not be read. A file without the policy number and expiry is not stored.",
            "This file is not a motor insurance certificate. It was not stored.",
        )?;
    }
    if kind == "asset" && claims_vehicle_inspection(description.as_deref()) {
        let path = files.staged_path(id).map_err(store_error)?;
        let bytes = read_limited(&path, max_bytes)?;
        require_vehicle_document(
            checked.content_type,
            &bytes,
            "vehicle_inspection",
            "Use a PDF or a photo of the inspection certificate. A CV, spreadsheet, or program is not stored.",
            "The inspection certificate could not be read. A file without the inspection date or certificate number is not stored.",
            "This file is not an inspection certificate. It was not stored.",
        )?;
    }
    if kind == "asset" && claims_vehicle_maintenance(description.as_deref()) {
        let path = files.staged_path(id).map_err(store_error)?;
        let bytes = read_limited(&path, max_bytes)?;
        require_vehicle_maintenance(checked.content_type, &bytes)?;
    }
    if let Some(existing) =
        find_duplicate(pool, company_id, kind, source_id, &checked.checksum).await?
    {
        files.remove_staging(id);
        return Ok(UploadResult {
            attachment: existing,
            duplicate: true,
            message: Some("This file is already attached to this document."),
        });
    }
    files.promote(company_id, id).map_err(store_error)?;
    let review_status = if category == "payment_proof" {
        "pending"
    } else {
        "not_required"
    };
    let inserted = insert_file(
        pool,
        company_id,
        actor,
        kind,
        source_id,
        id,
        &checked,
        category,
        description.as_deref(),
        review_status,
        supersedes,
    )
    .await;
    match inserted {
        Ok(()) => Ok(UploadResult {
            attachment: load_public(pool, company_id, id).await?,
            duplicate: false,
            message: None,
        }),
        Err(error) => {
            files.remove_final(company_id, id).ok();
            if let Some(existing) =
                find_duplicate(pool, company_id, kind, source_id, &checked.checksum).await?
            {
                return Ok(UploadResult {
                    attachment: existing,
                    duplicate: true,
                    message: Some("This file is already attached to this document."),
                });
            }
            Err(error)
        }
    }
}

fn claims_vehicle_licence(description: Option<&str>) -> bool {
    matches!(
        description
            .unwrap_or("")
            .trim()
            .to_ascii_lowercase()
            .as_str(),
        "registration" | "vehicle licence" | "vehicle license"
    )
}

fn claims_vehicle_insurance(description: Option<&str>) -> bool {
    matches!(
        description
            .unwrap_or("")
            .trim()
            .to_ascii_lowercase()
            .as_str(),
        "insurance" | "motor insurance" | "vehicle insurance"
    )
}

fn claims_vehicle_inspection(description: Option<&str>) -> bool {
    matches!(
        description
            .unwrap_or("")
            .trim()
            .to_ascii_lowercase()
            .as_str(),
        "inspection" | "vehicle inspection" | "test certificate"
    )
}

fn claims_vehicle_maintenance(description: Option<&str>) -> bool {
    matches!(
        description
            .unwrap_or("")
            .trim()
            .to_ascii_lowercase()
            .as_str(),
        "maintenance" | "garage invoice" | "repair invoice"
    )
}

fn require_vehicle_licence(content_type: &str, bytes: &[u8]) -> Result<(), LedgerError> {
    require_vehicle_document(
        content_type,
        bytes,
        "vehicle_registration",
        "Use a PDF or a photo of the vehicle licence. A CV, spreadsheet, or program is not stored.",
        "The vehicle licence could not be read. A file without the printed plate and chassis is not stored.",
        "This file is not a vehicle licence. It was not stored.",
    )
}

fn require_vehicle_document(
    content_type: &str,
    bytes: &[u8],
    expected_kind: &str,
    type_message: &'static str,
    read_message: &'static str,
    reject_message: &'static str,
) -> Result<(), LedgerError> {
    if !matches!(content_type, "application/pdf" | "image/jpeg" | "image/png") {
        return Err(LedgerError::Validation("vehicle_licence", type_message));
    }
    let pages = crate::import_parse::document_pages(bytes, content_type)
        .map_err(|_| LedgerError::Validation("vehicle_licence", read_message))?;
    let typed = pages
        .into_iter()
        .map(|(number, text)| crate::document_read::Page { number, text })
        .collect::<Vec<_>>();
    let review = crate::vehicle_batch::review_vehicle_files(
        &[crate::vehicle_batch::BatchFile {
            name: "upload".to_owned(),
            pages: typed,
            ocr: content_type.starts_with("image/"),
        }],
        &crate::vehicle_batch::ModelAssist {
            state: "unavailable",
            model: String::new(),
            json: None,
            document: "not_needed",
        },
    );
    let accepted = review["documents"].as_array().is_some_and(|documents| {
        documents.iter().any(|document| {
            document["kind"] == expected_kind
                && document["accepted"] == true
                && document["role"] == "contribute"
        })
    });
    if !accepted {
        return Err(LedgerError::Validation("vehicle_licence", reject_message));
    }
    Ok(())
}

fn require_vehicle_maintenance(content_type: &str, bytes: &[u8]) -> Result<(), LedgerError> {
    if !matches!(content_type, "application/pdf" | "image/jpeg" | "image/png") {
        return Err(LedgerError::Validation(
            "vehicle_licence",
            "Use a PDF or a photo of the repair invoice. A CV, spreadsheet, or program is not stored.",
        ));
    }
    let pages = crate::import_parse::document_pages(bytes, content_type).map_err(|_| {
        LedgerError::Validation(
            "vehicle_licence",
            "The repair invoice could not be read. It was not stored.",
        )
    })?;
    let typed = pages
        .into_iter()
        .map(|(number, text)| crate::document_read::Page { number, text })
        .collect::<Vec<_>>();
    let review = crate::vehicle_batch::review_vehicle_files(
        &[crate::vehicle_batch::BatchFile {
            name: "upload".to_owned(),
            pages: typed,
            ocr: content_type.starts_with("image/"),
        }],
        &crate::vehicle_batch::ModelAssist {
            state: "unavailable",
            model: String::new(),
            json: None,
            document: "not_needed",
        },
    );
    let accepted = review["documents"].as_array().is_some_and(|documents| {
        documents
            .iter()
            .any(|document| document["role"] == "maintenance" && document["accepted"] == true)
    });
    if !accepted {
        return Err(LedgerError::Validation(
            "vehicle_licence",
            "This file is not a repair invoice for a vehicle. It was not stored.",
        ));
    }
    Ok(())
}

fn check_staged(
    files: &dyn AttachmentStore,
    id: Uuid,
    max_bytes: u64,
    file_name: &str,
    declared_type: &str,
) -> Result<CheckedFile, LedgerError> {
    let path = files.staged_path(id).map_err(store_error)?;
    let bytes = read_limited(&path, max_bytes)?;
    inspect_bytes(file_name, declared_type, &bytes)
}

pub(crate) fn inspect_bytes(
    file_name: &str,
    declared_type: &str,
    bytes: &[u8],
) -> Result<CheckedFile, LedgerError> {
    if bytes.is_empty() || bytes.len() > MAX_ATTACHMENT_BYTES {
        return Err(size_error());
    }
    let file_name = display_name(file_name)?;
    let content_type = agreed_type(&file_name, declared_type)?;
    if !magic_matches(content_type, bytes) || !parsed(content_type, bytes) {
        return Err(LedgerError::Validation(
            "attachment_content",
            "The file is empty, damaged, or a program. A program is not stored.",
        ));
    }
    let mut hasher = Sha256::new();
    hasher.update(bytes);
    Ok(CheckedFile {
        file_name,
        content_type,
        checksum: hex(&hasher.finalize()),
        size: i64::try_from(bytes.len()).map_err(|_| size_error())?,
    })
}

pub async fn download(
    pool: &PgPool,
    files: &dyn AttachmentStore,
    company_id: Uuid,
    attachment_id: Uuid,
) -> Result<Download, LedgerError> {
    let row = load_row(pool, company_id, attachment_id).await?;
    let _parent = visible_parent(pool, company_id, &row.source_kind, row.source_id).await?;
    if row.storage_mode == "database" {
        let bytes: Vec<u8> = sqlx::query_scalar(
            "SELECT content FROM document_attachments
             WHERE id = $1 AND company_id = $2 AND storage_mode = 'database'",
        )
        .bind(attachment_id)
        .bind(company_id)
        .fetch_one(pool)
        .await
        .map_err(ledger::database)?;
        if bytes.is_empty() || bytes.len() as i64 != row.byte_size {
            return Err(LedgerError::Validation(
                "attachment_content",
                "The stored attachment does not match its recorded size.",
            ));
        }
        return Ok(Download {
            file_name: row.file_name,
            content_type: row.content_type,
            byte_size: row.byte_size,
            file: None,
            bytes: Some(bytes),
        });
    }
    let checksum = row.checksum_sha256.clone().ok_or(LedgerError::NotFound)?;
    let hash = hash_final(files, company_id, attachment_id, row.byte_size as u64)?;
    if hash != checksum {
        tracing::warn!(%attachment_id, "attachment checksum did not match");
        return Err(LedgerError::Validation(
            "attachment_checksum",
            "The stored file does not match its checksum.",
        ));
    }
    let file = files
        .open_final(company_id, attachment_id)
        .map_err(store_error)?;
    Ok(Download {
        file_name: row.file_name,
        content_type: row.content_type,
        byte_size: row.byte_size,
        file: Some(file),
        bytes: None,
    })
}

pub async fn link_receipt(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    attachment_id: Uuid,
    receipt_id: Uuid,
) -> Result<Attachment, LedgerError> {
    let row = load_row(pool, company_id, attachment_id).await?;
    if row.category != "payment_proof" || row.availability != "available" {
        return Err(LedgerError::Validation(
            "attachment_link",
            "Link a payment proof that is still active.",
        ));
    }
    let invoice = visible_parent(pool, company_id, &row.source_kind, row.source_id).await?;
    let receipt = visible_parent(pool, company_id, "customer_receipt", receipt_id).await?;
    if invoice.organization_id.is_none()
        || invoice.organization_id != receipt.organization_id
        || invoice.vertical_id != receipt.vertical_id
        || receipt.state != "posted"
    {
        return Err(LedgerError::Validation(
            "attachment_link",
            "Choose a posted receipt for the same customer and vertical. Linking does not allocate the receipt.",
        ));
    }
    if row.linked_receipt_id == Some(receipt_id) {
        return Ok(row.into());
    }
    if row.linked_receipt_id.is_some() {
        return Err(LedgerError::Conflict(
            "attachment_already_linked",
            "This proof is already linked to a receipt.",
        ));
    }
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    let updated = sqlx::query(
        "UPDATE document_attachments
         SET linked_receipt_id = $1
         WHERE id = $2 AND company_id = $3 AND linked_receipt_id IS NULL
           AND category = 'payment_proof' AND availability = 'available'",
    )
    .bind(receipt_id)
    .bind(attachment_id)
    .bind(company_id)
    .execute(&mut *tx)
    .await
    .map_err(ledger::database)?;
    if updated.rows_affected() != 1 {
        return Err(LedgerError::Conflict(
            "attachment_already_linked",
            "This proof is already linked to a receipt.",
        ));
    }
    audit(
        &mut tx,
        "attachment_linked",
        actor,
        company_id,
        &format!("linked {attachment_id} {receipt_id}"),
    )
    .await?;
    tx.commit().await.map_err(ledger::database)?;
    load_public(pool, company_id, attachment_id).await
}

pub struct PaymentRequest<'a> {
    pub idempotency_key: &'a str,
    pub receipt_date: &'a str,
    pub cash_account_id: Uuid,
    pub amount: &'a str,
    pub reference: &'a str,
    pub description: &'a str,
    pub organization_id: Option<Uuid>,
    pub allocations: Vec<(Uuid, String)>,
}

pub async fn record_payment(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    session: &[u8],
    attachment_id: Uuid,
    request: PaymentRequest<'_>,
) -> Result<RecordedPayment, LedgerError> {
    let row = load_row(pool, company_id, attachment_id).await?;
    if row.category != "payment_proof"
        || row.source_kind != "customer_invoice"
        || row.availability != "available"
    {
        return Err(LedgerError::Validation(
            "attachment_payment",
            "Record a payment from an active payment proof on a customer invoice.",
        ));
    }
    let invoice = visible_parent(pool, company_id, &row.source_kind, row.source_id).await?;
    let customer = invoice.organization_id.ok_or(LedgerError::Validation(
        "attachment_payment",
        "This invoice has no customer.",
    ))?;
    // An issued invoice with no vertical stays unassigned. Do not ask for another company.
    let group_numbering = invoice.group_numbering || invoice.vertical_id.is_none();
    let vertical_id = if group_numbering {
        None
    } else {
        invoice.vertical_id
    };
    crate::numbering::ensure_series_if_absent(
        pool,
        company_id,
        session,
        vertical_id,
        group_numbering,
        &["RCT", "JNL"],
    )
    .await?;
    if request
        .organization_id
        .is_some_and(|organization| organization != customer)
    {
        return Err(LedgerError::Validation(
            "attachment_customer",
            "The receipt must use the customer on the invoice.",
        ));
    }
    if request
        .allocations
        .iter()
        .any(|(invoice_id, _)| *invoice_id != row.source_id)
    {
        return Err(LedgerError::Validation(
            "attachment_allocation",
            "Allocate this payment only to the invoice that holds the proof.",
        ));
    }
    if let Some(linked) = row.linked_receipt_id {
        let same_attempt = idempotent_receipt(pool, company_id, request.idempotency_key)
            .await?
            .is_some_and(|existing| existing == linked);
        if !same_attempt {
            return Err(LedgerError::Conflict(
                "attachment_already_linked",
                "This proof is already linked to a receipt. Recording it again would create another payment.",
            ));
        }
    }
    let receipt = sales::post_receipt(
        pool,
        company_id,
        session,
        request.idempotency_key,
        ReceiptInput {
            vertical_id,
            group_numbering,
            organization_id: customer,
            receipt_date: request.receipt_date.to_owned(),
            cash_account_id: request.cash_account_id,
            amount: request.amount.to_owned(),
            reference: request.reference.to_owned(),
            description: request.description.to_owned(),
            allocations: request
                .allocations
                .iter()
                .map(|(invoice_id, amount)| AllocationInput {
                    invoice_id: *invoice_id,
                    amount: amount.clone(),
                    foreign_amount: None,
                })
                .collect(),
            settlement_rate: None,
            settlement_rate_date: None,
            settlement_rate_source: None,
            settlement_rate_note: None,
            bank_fee: None,
        },
    )
    .await?;
    let attachment = if row.linked_receipt_id == Some(receipt.id) {
        row.into()
    } else {
        link_receipt(pool, company_id, actor, attachment_id, receipt.id).await?
    };
    Ok(RecordedPayment {
        attachment,
        receipt,
    })
}

pub async fn review(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    attachment_id: Uuid,
    decision: &str,
    note: Option<&str>,
) -> Result<Attachment, LedgerError> {
    let decision = match decision {
        "reviewed" | "rejected" => decision,
        _ => {
            return Err(LedgerError::Validation(
                "attachment_review",
                "Mark the proof reviewed or rejected.",
            ));
        }
    };
    let note = clean_note(note)?;
    if decision == "rejected" && note.is_none() {
        return Err(LedgerError::Validation(
            "attachment_review",
            "Add a note when rejecting payment proof.",
        ));
    }
    let row = load_row(pool, company_id, attachment_id).await?;
    let _parent = visible_parent(pool, company_id, &row.source_kind, row.source_id).await?;
    if row.category != "payment_proof" || row.availability != "available" {
        return Err(LedgerError::Validation(
            "attachment_review",
            "Review an active payment proof. This does not reconcile the bank or mark the invoice paid.",
        ));
    }
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    sqlx::query(
        "UPDATE document_attachments
         SET review_status = $1, reviewed_by = $2, reviewed_at = now(), review_note = $3
         WHERE id = $4 AND company_id = $5 AND category = 'payment_proof'
           AND availability = 'available'",
    )
    .bind(decision)
    .bind(actor)
    .bind(note.as_deref())
    .bind(attachment_id)
    .bind(company_id)
    .execute(&mut *tx)
    .await
    .map_err(ledger::database)?;
    audit(
        &mut tx,
        "attachment_reviewed",
        actor,
        company_id,
        &format!("{decision} {attachment_id}"),
    )
    .await?;
    tx.commit().await.map_err(ledger::database)?;
    load_public(pool, company_id, attachment_id).await
}

pub async fn archive(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    attachment_id: Uuid,
) -> Result<Attachment, LedgerError> {
    let row = load_row(pool, company_id, attachment_id).await?;
    let _parent = visible_parent(pool, company_id, &row.source_kind, row.source_id).await?;
    if row.availability != "available" {
        return Err(LedgerError::Validation(
            "attachment_archive",
            "This attachment is already archived or superseded.",
        ));
    }
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    let updated = sqlx::query(
        "UPDATE document_attachments
         SET availability = 'archived'
         WHERE id = $1 AND company_id = $2 AND availability = 'available'",
    )
    .bind(attachment_id)
    .bind(company_id)
    .execute(&mut *tx)
    .await
    .map_err(ledger::database)?;
    if updated.rows_affected() != 1 {
        return Err(LedgerError::NotFound);
    }
    audit(
        &mut tx,
        "attachment_archived",
        actor,
        company_id,
        &format!("archived {attachment_id}"),
    )
    .await?;
    tx.commit().await.map_err(ledger::database)?;
    load_public(pool, company_id, attachment_id).await
}

pub async fn import_stored(
    pool: &PgPool,
    files: &dyn AttachmentStore,
    company_id: Uuid,
    actor: Uuid,
    attachment_id: Uuid,
) -> Result<Attachment, LedgerError> {
    let row = load_row(pool, company_id, attachment_id).await?;
    let _parent = visible_parent(pool, company_id, &row.source_kind, row.source_id).await?;
    if row.storage_mode == "filesystem" {
        return Ok(row.into());
    }
    let bytes: Vec<u8> = sqlx::query_scalar(
        "SELECT content FROM document_attachments
         WHERE id = $1 AND company_id = $2 AND storage_mode = 'database'",
    )
    .bind(attachment_id)
    .bind(company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?
    .ok_or(LedgerError::NotFound)?;
    let checked = inspect_bytes(&row.file_name, &row.content_type, &bytes)?;
    if files.final_exists(company_id, attachment_id) {
        let hash = hash_final(files, company_id, attachment_id, checked.size as u64)?;
        if hash != checked.checksum {
            return Err(LedgerError::Conflict(
                "attachment_import",
                "A stored file already exists for this attachment and was left in place.",
            ));
        }
    } else {
        let staging = files.staging_file(attachment_id).map_err(store_error)?;
        let write = (|| -> Result<(), StoreError> {
            let mut file = OpenOptions::new()
                .write(true)
                .truncate(true)
                .open(&staging)
                .map_err(StoreError::Io)?;
            file.write_all(&bytes).map_err(StoreError::Io)?;
            file.sync_all().map_err(StoreError::Io)?;
            Ok(())
        })();
        if let Err(error) = write {
            files.remove_staging(attachment_id);
            return Err(store_error(error));
        }
        if let Err(error) = files.promote(company_id, attachment_id) {
            files.remove_staging(attachment_id);
            return Err(store_error(error));
        }
    }
    let key = format!("{company_id}/{attachment_id}");
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    let updated = sqlx::query(
        "UPDATE document_attachments
         SET content = NULL, storage_mode = 'filesystem', storage_key = $1, checksum_sha256 = $2
         WHERE id = $3 AND company_id = $4 AND storage_mode = 'database'",
    )
    .bind(&key)
    .bind(&checked.checksum)
    .bind(attachment_id)
    .bind(company_id)
    .execute(&mut *tx)
    .await
    .map_err(ledger::database);
    let updated = match updated {
        Ok(updated) => updated,
        Err(error) => {
            files.remove_final(company_id, attachment_id).ok();
            return Err(error);
        }
    };
    if updated.rows_affected() != 1 {
        files.remove_final(company_id, attachment_id).ok();
        return Err(LedgerError::NotFound);
    }
    audit(
        &mut tx,
        "attachment_imported",
        actor,
        company_id,
        &format!("imported {attachment_id}"),
    )
    .await?;
    if let Err(error) = tx.commit().await.map_err(ledger::database) {
        files.remove_final(company_id, attachment_id).ok();
        return Err(error);
    }
    load_public(pool, company_id, attachment_id).await
}

pub fn verify_restored_files(root: &Path, entries: &[ManifestEntry]) -> Vec<String> {
    let mut problems = Vec::new();
    let mut expected = std::collections::HashSet::new();
    for entry in entries {
        let Ok((company_id, id)) = parse_storage_key(&entry.storage_key) else {
            problems.push(format!("broken reference {}", entry.id));
            continue;
        };
        if company_id != entry.company_id || id != entry.id {
            problems.push(format!("broken reference {}", entry.id));
            continue;
        }
        expected.insert(entry.storage_key.clone());
        let path = root
            .join("files")
            .join(company_id.to_string())
            .join(id.to_string());
        if !path.is_file() {
            problems.push(format!("missing {}", entry.id));
            continue;
        }
        match hash_path(&path, entry.byte_size) {
            Ok(hash) if hash == entry.checksum_sha256 => {}
            Ok(_) => problems.push(format!("checksum {}", entry.id)),
            Err(_) => problems.push(format!("checksum {}", entry.id)),
        }
    }
    let files_root = root.join("files");
    if let Ok(companies) = fs::read_dir(&files_root) {
        for company in companies.flatten() {
            if company
                .file_type()
                .ok()
                .is_some_and(|kind| kind.is_symlink())
            {
                problems.push("unexpected link".to_owned());
                continue;
            }
            let Ok(files) = fs::read_dir(company.path()) else {
                continue;
            };
            for file in files.flatten() {
                if file.file_type().ok().is_some_and(|kind| kind.is_symlink()) {
                    problems.push("unexpected link".to_owned());
                    continue;
                }
                let company_name = company.file_name();
                let file_name = file.file_name();
                let Some(company_name) = company_name.to_str() else {
                    problems.push("unexpected entry".to_owned());
                    continue;
                };
                let Some(file_name) = file_name.to_str() else {
                    problems.push("unexpected entry".to_owned());
                    continue;
                };
                let key = format!("{company_name}/{file_name}");
                if !expected.contains(&key) {
                    problems.push(format!("unlisted {key}"));
                }
            }
        }
    }
    problems
}

pub async fn document_vertical(
    pool: &PgPool,
    company_id: Uuid,
    kind: &str,
    source_id: Uuid,
) -> Result<Option<Uuid>, LedgerError> {
    Ok(visible_parent(pool, company_id, kind, source_id)
        .await?
        .vertical_id)
}

pub async fn anchor(
    pool: &PgPool,
    company_id: Uuid,
    attachment_id: Uuid,
) -> Result<(String, Uuid, Option<Uuid>), LedgerError> {
    let row = load_row(pool, company_id, attachment_id).await?;
    let parent = visible_parent(pool, company_id, &row.source_kind, row.source_id).await?;
    Ok((row.source_kind, row.source_id, parent.vertical_id))
}

const SELECT_LIST: &str = "
    SELECT a.id, a.source_kind, a.source_id, a.file_name, a.content_type, a.byte_size,
           a.checksum_sha256, a.category, a.description, a.review_status,
           a.reviewed_at::text AS reviewed_at, a.review_note, a.availability,
           a.created_at::text AS created_at, a.created_by, users.username AS uploader,
           a.linked_receipt_id, receipts.document_number AS linked_receipt_number,
           a.replaced_by, a.storage_mode
    FROM document_attachments a
    LEFT JOIN users ON users.id = a.created_by
    LEFT JOIN customer_receipts receipts
      ON receipts.id = a.linked_receipt_id AND receipts.company_id = a.company_id
    WHERE a.company_id = $1
      AND (
           (a.source_kind = $2 AND a.source_id = $3)
           OR ($4 AND a.linked_receipt_id = $3)
      )
    ORDER BY a.created_at, a.id
";

const SELECT_ONE: &str = "
    SELECT a.id, a.source_kind, a.source_id, a.file_name, a.content_type, a.byte_size,
           a.checksum_sha256, a.category, a.description, a.review_status,
           a.reviewed_at::text AS reviewed_at, a.review_note, a.availability,
           a.created_at::text AS created_at, a.created_by, users.username AS uploader,
           a.linked_receipt_id, receipts.document_number AS linked_receipt_number,
           a.replaced_by, a.storage_mode
    FROM document_attachments a
    LEFT JOIN users ON users.id = a.created_by
    LEFT JOIN customer_receipts receipts
      ON receipts.id = a.linked_receipt_id AND receipts.company_id = a.company_id
    WHERE a.company_id = $1 AND a.id = $2
";

const SELECT_DUPLICATE: &str = "
    SELECT a.id, a.source_kind, a.source_id, a.file_name, a.content_type, a.byte_size,
           a.checksum_sha256, a.category, a.description, a.review_status,
           a.reviewed_at::text AS reviewed_at, a.review_note, a.availability,
           a.created_at::text AS created_at, a.created_by, users.username AS uploader,
           a.linked_receipt_id, receipts.document_number AS linked_receipt_number,
           a.replaced_by, a.storage_mode
    FROM document_attachments a
    LEFT JOIN users ON users.id = a.created_by
    LEFT JOIN customer_receipts receipts
      ON receipts.id = a.linked_receipt_id AND receipts.company_id = a.company_id
    WHERE a.company_id = $1 AND a.source_kind = $2 AND a.source_id = $3
      AND a.checksum_sha256 = $4 AND a.availability = 'available'
";

async fn visible_parent(
    pool: &PgPool,
    company_id: Uuid,
    kind: &str,
    source_id: Uuid,
) -> Result<Parent, LedgerError> {
    let sql = match kind {
        "customer_invoice" => {
            "SELECT vertical_id, group_numbering, organization_id, state FROM sales_invoices WHERE id = $1 AND company_id = $2"
        }
        "customer_receipt" => {
            "SELECT vertical_id, group_numbering, organization_id, state FROM customer_receipts WHERE id = $1 AND company_id = $2"
        }
        "supplier_bill" => {
            "SELECT vertical_id, group_numbering, organization_id, state FROM supplier_bills WHERE id = $1 AND company_id = $2"
        }
        "direct_expense" => {
            "SELECT vertical_id, group_numbering, organization_id, state FROM direct_expenses WHERE id = $1 AND company_id = $2"
        }
        "supplier_payment" => {
            "SELECT vertical_id, group_numbering, organization_id, state FROM supplier_payments WHERE id = $1 AND company_id = $2"
        }
        "bank_transfer" => {
            "SELECT NULL::uuid, group_numbering, NULL::uuid, state FROM bank_transfers WHERE id = $1 AND company_id = $2"
        }
        "cheque" => {
            "SELECT NULL::uuid, false, organization_id, 'posted' FROM cheques WHERE id = $1 AND company_id = $2"
        }
        "asset" => {
            "SELECT vertical_id, false, NULL::uuid, 'posted' FROM assets WHERE id = $1 AND company_id = $2"
        }
        "asset_document" => {
            "SELECT vertical_id, false, NULL::uuid, 'posted' FROM asset_documents WHERE id = $1 AND company_id = $2"
        }
        "asset_maintenance" => {
            "SELECT a.vertical_id, false, NULL::uuid, 'posted'
             FROM asset_maintenance m
             JOIN assets a ON a.id = m.asset_id
             WHERE m.id = $1 AND m.company_id = $2"
        }
        _ => return Err(LedgerError::NotFound),
    };
    let row = sqlx::query_as::<_, (Option<Uuid>, bool, Option<Uuid>, String)>(sql)
        .bind(source_id)
        .bind(company_id)
        .fetch_optional(pool)
        .await
        .map_err(ledger::database)?
        .ok_or(LedgerError::NotFound)?;
    if !matches!(
        row.3.as_str(),
        "draft" | "issued" | "posted" | "reversed" | "in_transit" | "cleared"
    ) {
        return Err(LedgerError::Validation(
            "attachment_document",
            "Save the draft, or open a posted document, before attaching a file. Cancelled documents cannot take a new file.",
        ));
    }
    Ok(Parent {
        vertical_id: row.0,
        group_numbering: row.1,
        organization_id: row.2,
        state: row.3,
    })
}

async fn load_row(
    pool: &PgPool,
    company_id: Uuid,
    attachment_id: Uuid,
) -> Result<AttachmentRow, LedgerError> {
    sqlx::query_as::<_, AttachmentRow>(SELECT_ONE)
        .bind(company_id)
        .bind(attachment_id)
        .fetch_optional(pool)
        .await
        .map_err(ledger::database)?
        .ok_or(LedgerError::NotFound)
}

async fn load_public(
    pool: &PgPool,
    company_id: Uuid,
    attachment_id: Uuid,
) -> Result<Attachment, LedgerError> {
    Ok(load_row(pool, company_id, attachment_id).await?.into())
}

async fn find_duplicate(
    pool: &PgPool,
    company_id: Uuid,
    kind: &str,
    source_id: Uuid,
    checksum: &str,
) -> Result<Option<Attachment>, LedgerError> {
    let row = sqlx::query_as::<_, AttachmentRow>(SELECT_DUPLICATE)
        .bind(company_id)
        .bind(kind)
        .bind(source_id)
        .bind(checksum)
        .fetch_optional(pool)
        .await
        .map_err(ledger::database)?;
    Ok(row.map(Attachment::from))
}

#[allow(clippy::too_many_arguments)]
async fn insert_file(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    kind: &str,
    source_id: Uuid,
    id: Uuid,
    checked: &CheckedFile,
    category: &str,
    description: Option<&str>,
    review_status: &str,
    supersedes: Option<Uuid>,
) -> Result<(), LedgerError> {
    let key = format!("{company_id}/{id}");
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    if let Some(previous) = supersedes {
        let updated = sqlx::query(
            "UPDATE document_attachments
             SET availability = 'superseded', replaced_by = $1
             WHERE id = $2 AND company_id = $3 AND source_kind = $4 AND source_id = $5
               AND availability = 'available'",
        )
        .bind(id)
        .bind(previous)
        .bind(company_id)
        .bind(kind)
        .bind(source_id)
        .execute(&mut *tx)
        .await
        .map_err(ledger::database)?;
        if updated.rows_affected() != 1 {
            return Err(LedgerError::Conflict(
                "attachment_replaced",
                "That attachment is no longer active.",
            ));
        }
    }
    sqlx::query(
        "INSERT INTO document_attachments (
            id, company_id, source_kind, source_id, file_name, content_type, byte_size,
            content, created_by, storage_key, checksum_sha256, category, description,
            review_status, availability, storage_mode
         ) VALUES (
            $1, $2, $3, $4, $5, $6, $7,
            NULL, $8, $9, $10, $11, $12,
            $13, 'available', 'filesystem'
         )",
    )
    .bind(id)
    .bind(company_id)
    .bind(kind)
    .bind(source_id)
    .bind(&checked.file_name)
    .bind(checked.content_type)
    .bind(checked.size)
    .bind(actor)
    .bind(&key)
    .bind(&checked.checksum)
    .bind(category)
    .bind(description)
    .bind(review_status)
    .execute(&mut *tx)
    .await
    .map_err(map_insert)?;
    let event = if supersedes.is_some() {
        "attachment_replaced"
    } else {
        "attachment_uploaded"
    };
    audit(&mut tx, event, actor, company_id, &format!("{event} {id}")).await?;
    tx.commit().await.map_err(ledger::database)?;
    Ok(())
}

async fn idempotent_receipt(
    pool: &PgPool,
    company_id: Uuid,
    key: &str,
) -> Result<Option<Uuid>, LedgerError> {
    sqlx::query_scalar(
        "SELECT document_id FROM sales_idempotency_keys
         WHERE company_id = $1 AND action = 'post_receipt' AND idempotency_key = $2",
    )
    .bind(company_id)
    .bind(key)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)
}

async fn audit(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    event_type: &str,
    actor: Uuid,
    company_id: Uuid,
    detail: &str,
) -> Result<(), LedgerError> {
    let detail = if detail.chars().count() > 200 {
        "attachment"
    } else {
        detail
    };
    sqlx::query(
        "INSERT INTO security_audit_events
            (event_type, outcome, actor_user_id, company_id, detail)
         VALUES ($1, 'success', $2, $3, $4)",
    )
    .bind(event_type)
    .bind(actor)
    .bind(company_id)
    .bind(detail)
    .execute(&mut **tx)
    .await
    .map_err(ledger::database)?;
    Ok(())
}

fn hash_final(
    files: &dyn AttachmentStore,
    company_id: Uuid,
    id: Uuid,
    expected_size: u64,
) -> Result<String, LedgerError> {
    let mut file = files.open_final(company_id, id).map_err(store_error)?;
    hash_reader(&mut file, expected_size)
}

fn hash_path(path: &Path, expected_size: u64) -> Result<String, LedgerError> {
    let mut file = File::open(path).map_err(|_| LedgerError::NotFound)?;
    hash_reader(&mut file, expected_size)
}

fn hash_reader(file: &mut File, expected_size: u64) -> Result<String, LedgerError> {
    let mut hasher = Sha256::new();
    let mut total = 0u64;
    let mut buffer = [0u8; 64 * 1024];
    loop {
        let read = file
            .read(&mut buffer)
            .map_err(|_| LedgerError::Unavailable)?;
        if read == 0 {
            break;
        }
        total += read as u64;
        if total > expected_size || total > MAX_ATTACHMENT_BYTES as u64 {
            return Err(size_error());
        }
        hasher.update(&buffer[..read]);
    }
    if total != expected_size {
        return Err(LedgerError::Validation(
            "attachment_checksum",
            "The stored file does not match its checksum.",
        ));
    }
    Ok(hex(&hasher.finalize()))
}

fn read_limited(path: &Path, max_bytes: u64) -> Result<Vec<u8>, LedgerError> {
    let metadata = fs::metadata(path)
        .map_err(|_| LedgerError::Validation("attachment_missing", "The upload was not stored."))?;
    if !metadata.is_file() || metadata.len() == 0 || metadata.len() > max_bytes {
        return Err(size_error());
    }
    let bytes = fs::read(path).map_err(|_| LedgerError::Unavailable)?;
    if bytes.len() as u64 != metadata.len() {
        return Err(LedgerError::Unavailable);
    }
    Ok(bytes)
}

fn agreed_type(file_name: &str, declared_type: &str) -> Result<&'static str, LedgerError> {
    let extension = file_name
        .rsplit_once('.')
        .map(|(_, extension)| extension.to_ascii_lowercase())
        .unwrap_or_default();
    let declared = declared_type.trim().to_ascii_lowercase();
    let expected = match extension.as_str() {
        "pdf" => "application/pdf",
        "jpg" | "jpeg" => "image/jpeg",
        "png" => "image/png",
        "csv" => "text/csv",
        "txt" => "text/plain",
        "xlsx" => "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        "docx" => "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
        _ => "application/octet-stream",
    };
    if declared != expected {
        return Err(LedgerError::Validation(
            "attachment_type",
            "The file name and the file type do not agree. A program is not stored.",
        ));
    }
    Ok(expected)
}

fn magic_matches(content_type: &str, bytes: &[u8]) -> bool {
    if bytes.starts_with(b"MZ") || bytes.starts_with(b"#!") || bytes.starts_with(b"\x7fELF") {
        return false;
    }
    match content_type {
        "application/pdf" => bytes.windows(5).take(1024).any(|window| window == b"%PDF-"),
        "image/jpeg" => bytes.starts_with(&[0xFF, 0xD8, 0xFF]),
        "image/png" => bytes.starts_with(&[0x89, b'P', b'N', b'G', b'\r', b'\n', 0x1A, b'\n']),
        "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
        | "application/vnd.openxmlformats-officedocument.wordprocessingml.document" => {
            bytes.starts_with(b"PK")
        }
        "text/csv" | "text/plain" => looks_like_text_attachment(bytes),
        "application/octet-stream" => true,
        _ => false,
    }
}

fn looks_like_text_attachment(bytes: &[u8]) -> bool {
    let sample = &bytes[..bytes.len().min(4_096)];
    !sample.is_empty()
        && !sample.contains(&0)
        && !sample.starts_with(b"PK")
        && !sample.starts_with(b"%PDF")
}

fn parsed(content_type: &str, bytes: &[u8]) -> bool {
    match content_type {
        "application/pdf" => {
            let tail = bytes.len().saturating_sub(2048);
            bytes[tail..].windows(5).any(|window| window == b"%%EOF")
                && bytes.windows(3).any(|window| window == b"obj")
        }
        "image/jpeg" => decode_image(ImageFormat::Jpeg, bytes),
        "image/png" => decode_image(ImageFormat::Png, bytes),
        "text/csv"
        | "text/plain"
        | "application/octet-stream"
        | "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
        | "application/vnd.openxmlformats-officedocument.wordprocessingml.document" => true,
        _ => false,
    }
}

fn decode_image(format: ImageFormat, bytes: &[u8]) -> bool {
    let mut reader = ImageReader::new(std::io::Cursor::new(bytes));
    reader.set_format(format);
    let mut limits = Limits::default();
    limits.max_alloc = Some(IMAGE_DECODE_LIMIT);
    limits.max_image_width = Some(10_000);
    limits.max_image_height = Some(10_000);
    reader.limits(limits);
    reader.decode().is_ok()
}

fn canonical_category<'a>(kind: &str, category: &'a str) -> Result<&'a str, LedgerError> {
    match (kind, category) {
        ("customer_invoice", "payment_proof") => Ok("payment_proof"),
        ("supplier_bill" | "direct_expense" | "supplier_payment", "supplier_receipt") => {
            Ok("supplier_receipt")
        }
        (_, "supporting") => Ok("supporting"),
        (_, "other") => Ok("other"),
        ("asset" | "asset_document" | "asset_maintenance", "photo") => Ok("photo"),
        (_, "payment_proof") => Err(LedgerError::Validation(
            "attachment_category",
            "Payment proof belongs on a customer invoice.",
        )),
        (_, "supplier_receipt") => Err(LedgerError::Validation(
            "attachment_category",
            "A supplier receipt belongs on a bill, expense, or supplier payment.",
        )),
        _ => Err(LedgerError::Validation(
            "attachment_category",
            "Choose payment proof, supplier receipt, supporting document, or other.",
        )),
    }
}

fn clean_note(value: Option<&str>) -> Result<Option<String>, LedgerError> {
    let Some(value) = value.map(str::trim).filter(|value| !value.is_empty()) else {
        return Ok(None);
    };
    if value.chars().count() > 200 {
        return Err(LedgerError::Validation(
            "attachment_note",
            "Keep the description or review note to 200 characters.",
        ));
    }
    Ok(Some(value.to_owned()))
}

fn size_error() -> LedgerError {
    LedgerError::Validation(
        "attachment_size",
        "An attachment must be between 1 byte and 20 MB. A program is not stored.",
    )
}

fn store_error(error: StoreError) -> LedgerError {
    match error {
        StoreError::Missing => LedgerError::NotFound,
        StoreError::Io(_) => {
            tracing::warn!(error = %error, "attachment storage failed");
            LedgerError::Unavailable
        }
        StoreError::InvalidName | StoreError::Escape | StoreError::Exists => {
            LedgerError::Validation("attachment_storage", "The attachment could not be stored.")
        }
    }
}

fn map_insert(error: sqlx::Error) -> LedgerError {
    if let Some(database) = error.as_database_error()
        && database.code().as_deref() == Some("23505")
        && database.constraint().unwrap_or("").contains("checksum")
    {
        return LedgerError::Conflict(
            "attachment_duplicate",
            "This file is already attached to this document.",
        );
    }
    ledger::database(error)
}

fn hex(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut encoded = String::with_capacity(bytes.len() * 2);
    for byte in bytes {
        encoded.push(HEX[(byte >> 4) as usize] as char);
        encoded.push(HEX[(byte & 0x0f) as usize] as char);
    }
    encoded
}

#[cfg(test)]
mod tests {
    use super::*;
    use image::ImageEncoder;

    fn temp_store() -> (PathBuf, LocalAttachmentStore) {
        let directory = std::env::temp_dir().join(format!("zoom-attachments-{}", Uuid::new_v4()));
        let store = LocalAttachmentStore::open(&directory).unwrap();
        (directory, store)
    }

    fn png() -> Vec<u8> {
        let mut bytes = Vec::new();
        image::codecs::png::PngEncoder::new(&mut bytes)
            .write_image(&[255, 0, 0, 255], 1, 1, image::ExtendedColorType::Rgba8)
            .unwrap();
        bytes
    }

    fn jpeg() -> Vec<u8> {
        let mut bytes = Vec::new();
        image::codecs::jpeg::JpegEncoder::new(&mut bytes)
            .write_image(&[255, 0, 0], 1, 1, image::ExtendedColorType::Rgb8)
            .unwrap();
        bytes
    }

    #[test]
    fn names_and_keys_reject_traversal_and_streams() {
        assert!(display_name("proof.pdf").is_ok());
        assert!(display_name(r"..\proof.pdf").is_err());
        assert!(display_name("proof.pdf:zone").is_err());
        assert!(display_name("proof.pdf::$DATA").is_err());
        assert!(display_name("C:\\Users\\a\\proof.pdf").is_err());
        assert!(parse_storage_key("../windows/system32").is_err());
        assert!(parse_storage_key(r"company\file").is_err());
        let company = Uuid::nil();
        let id = Uuid::from_u128(1);
        assert_eq!(
            parse_storage_key(&format!("{company}/{id}")).unwrap(),
            (company, id)
        );
    }

    #[test]
    fn pdf_jpeg_and_png_pass_and_disguised_files_fail() {
        let png = png();
        let jpeg = jpeg();
        let pdf = b"%PDF-1.4\n1 0 obj<</Type/Catalog>>endobj\ntrailer<</Root 1 0 R>>\n%%EOF";
        assert!(inspect_bytes("proof.png", "image/png", &png).is_ok());
        assert!(inspect_bytes("proof.jpg", "image/jpeg", &jpeg).is_ok());
        assert!(inspect_bytes("proof.pdf", "application/pdf", pdf).is_ok());
        assert!(inspect_bytes("proof.pdf", "image/png", &png).is_err());
        assert!(inspect_bytes("proof.pdf", "application/pdf", b"MZ fake").is_err());
        assert!(inspect_bytes("proof.pdf", "application/pdf", b"%PDF-1.4\nno trailer").is_err());
        assert!(inspect_bytes("proof.pdf", "application/pdf", b"").is_err());
        assert!(inspect_bytes("proof.exe", "application/pdf", pdf).is_err());
    }

    #[test]
    fn vehicle_files_accept_a_cv_and_reject_a_program() {
        let docx = "application/vnd.openxmlformats-officedocument.wordprocessingml.document";
        let xlsx = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet";
        let pdf = b"%PDF-1.4\n1 0 obj<</Type/Catalog>>endobj\ntrailer<</Root 1 0 R>>\n%%EOF";
        let word = b"PK\x03\x04[Content_Types].xml word/document.xml";
        assert!(inspect_bytes("Amina CV.docx", docx, word).is_ok());
        assert!(inspect_bytes("registration.pdf", "application/pdf", pdf).is_ok());
        assert!(inspect_bytes("insurance.jpg", "image/jpeg", &jpeg()).is_ok());
        assert!(inspect_bytes("card.png", "image/png", &png()).is_ok());
        assert!(inspect_bytes("notes.txt", "text/plain", b"Driver, 8 years.").is_ok());
        assert!(inspect_bytes("fleet.csv", "text/csv", b"plate,vin\n1,2\n").is_ok());
        assert!(inspect_bytes("schedule.xlsx", xlsx, b"PK\x03\x04xl/workbook.xml").is_ok());
        assert!(
            inspect_bytes(
                "old-cv.doc",
                "application/octet-stream",
                b"\xD0\xCF\x11\xE0cv"
            )
            .is_ok()
        );
        assert!(inspect_bytes("papers.zip", "application/octet-stream", b"PK\x03\x04").is_ok());
        assert!(inspect_bytes("cv.exe", "application/octet-stream", b"MZ\x90\x00").is_err());
        assert!(inspect_bytes("cv.docx", docx, b"MZ\x90\x00").is_err());
        assert!(inspect_bytes("run.sh", "application/octet-stream", b"#!/bin/sh\n").is_err());
        assert!(inspect_bytes("cv.docx", docx, b"this is not a word file").is_err());
        assert!(inspect_bytes("cv.docx", "application/pdf", word).is_err());
        assert!(inspect_bytes("notes.txt", "text/plain", b"has\0null").is_err());
        assert_eq!(
            canonical_category("asset", "supporting").unwrap(),
            "supporting"
        );
        assert!(canonical_category("asset", "supplier_receipt").is_err());
    }

    #[test]
    fn only_a_vehicle_licence_passes_the_vehicle_file_gate() {
        let licence = crate::document_read::dummy_vehicle_licence_pdf();
        assert!(require_vehicle_licence("application/pdf", &licence).is_ok());
        let receipt = crate::document_read::dummy_registration_receipt_pdf();
        assert!(require_vehicle_licence("application/pdf", &receipt).is_ok());
        let insurance = crate::document_read::dummy_motor_insurance_pdf();
        assert!(
            require_vehicle_document(
                "application/pdf",
                &insurance,
                "vehicle_insurance",
                "type",
                "read",
                "reject",
            )
            .is_ok()
        );
        assert!(
            require_vehicle_document(
                "application/pdf",
                &insurance,
                "vehicle_registration",
                "type",
                "read",
                "reject",
            )
            .is_err()
        );
        assert!(require_vehicle_licence("application/pdf", &insurance).is_err());
        let inspection = crate::document_read::dummy_inspection_pdf();
        assert!(
            require_vehicle_document(
                "application/pdf",
                &inspection,
                "vehicle_inspection",
                "type",
                "read",
                "reject",
            )
            .is_ok()
        );
        assert!(require_vehicle_licence("application/pdf", &inspection).is_err());
        let combined = crate::document_read::dummy_registration_and_insurance_pdf();
        assert!(require_vehicle_licence("application/pdf", &combined).is_ok());
        assert!(
            require_vehicle_document(
                "application/pdf",
                &combined,
                "vehicle_insurance",
                "type",
                "read",
                "reject",
            )
            .is_ok()
        );
        let cv = crate::document_read::dummy_cv_pdf();
        assert!(require_vehicle_licence("application/pdf", &cv).is_err());
        assert!(require_vehicle_maintenance("application/pdf", &cv).is_err());
        let sale = crate::document_read::dummy_sales_invoice_pdf();
        assert!(require_vehicle_maintenance("application/pdf", &sale).is_err());
        assert!(require_vehicle_licence("application/pdf", &sale).is_err());
        let garage = crate::document_read::dummy_garage_invoice_pdf();
        assert!(require_vehicle_maintenance("application/pdf", &garage).is_ok());
        assert!(require_vehicle_licence("application/pdf", &garage).is_err());
        let cv = b"%PDF-1.4\n1 0 obj<< /Type /Page >>endobj\nstream\n(Curriculum Vitae) Tj\n(Name: Sara Ali) Tj\n(Work experience) Tj\nendstream\n%%EOF";
        assert!(require_vehicle_licence("application/pdf", cv).is_err());
        assert!(
            require_vehicle_licence(
                "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
                b"PK\x03\x04cv.docx",
            )
            .is_err()
        );
        assert!(
            require_vehicle_licence(
                "application/pdf",
                b"%PDF-1.4\n1 0 obj<</Type/Catalog>>endobj\ntrailer<</Root 1 0 R>>\n%%EOF"
            )
            .is_err()
        );
    }

    #[test]
    fn staging_is_not_a_final_file_and_sweep_leaves_other_files() {
        let (directory, store) = temp_store();
        let company = Uuid::new_v4();
        let id = Uuid::new_v4();
        let staging = store.staging_file(id).unwrap();
        assert!(staging.ends_with(format!("{id}.part")));
        assert!(store.open_final(company, id).is_err());
        let old = Uuid::new_v4();
        let old_path = store.staging_file(old).unwrap();
        let file = File::options().write(true).open(&old_path).unwrap();
        file.set_modified(SystemTime::now() - Duration::from_secs(48 * 60 * 60))
            .unwrap();
        drop(file);
        let kept = store.staging_file(id).unwrap_err();
        assert!(matches!(kept, StoreError::Exists) || matches!(kept, StoreError::Io(_)));
        assert!(store.sweep_staging(Duration::from_secs(24 * 60 * 60)) >= 1);
        assert!(!old_path.exists());
        assert!(staging.exists());
        store.promote(company, id).unwrap();
        assert!(!staging.exists());
        assert!(store.open_final(company, id).is_ok());
        store.remove_final(company, id).unwrap();
        assert!(store.open_final(company, id).is_err());
        let _ = fs::remove_dir_all(directory);
    }

    #[test]
    fn restore_check_reports_a_missing_file_and_a_bad_checksum() {
        let (directory, store) = temp_store();
        let company = Uuid::new_v4();
        let id = Uuid::new_v4();
        let staging = store.staging_file(id).unwrap();
        fs::write(&staging, b"%PDF-1.4\n1 0 obj<<>>endobj\n%%EOF").unwrap();
        store.promote(company, id).unwrap();
        let key = format!("{company}/{id}");
        let path = directory
            .join("files")
            .join(company.to_string())
            .join(id.to_string());
        let bytes = fs::read(&path).unwrap();
        let checksum = {
            let mut hasher = Sha256::new();
            hasher.update(&bytes);
            hex(&hasher.finalize())
        };
        let entry = ManifestEntry {
            id,
            company_id: company,
            checksum_sha256: checksum,
            byte_size: bytes.len() as u64,
            storage_key: key,
        };
        let copy = std::env::temp_dir().join(format!("zoom-restore-{}", Uuid::new_v4()));
        fs::create_dir_all(copy.join("files").join(company.to_string())).unwrap();
        fs::copy(
            &path,
            copy.join("files")
                .join(company.to_string())
                .join(id.to_string()),
        )
        .unwrap();
        assert!(verify_restored_files(&copy, std::slice::from_ref(&entry)).is_empty());
        let missing_id = Uuid::new_v4();
        let missing = ManifestEntry {
            id: missing_id,
            company_id: company,
            checksum_sha256: entry.checksum_sha256.clone(),
            byte_size: 1,
            storage_key: format!("{company}/{missing_id}"),
        };
        let problems = verify_restored_files(&copy, &[missing]);
        assert!(
            problems
                .iter()
                .any(|problem| problem.starts_with("missing"))
        );
        let mut broken = entry.clone();
        broken.checksum_sha256 = "a".repeat(64);
        assert!(
            verify_restored_files(&copy, &[broken])
                .iter()
                .any(|problem| problem.starts_with("checksum"))
        );
        let _ = fs::remove_dir_all(&directory);
        let _ = fs::remove_dir_all(copy);
    }
}
