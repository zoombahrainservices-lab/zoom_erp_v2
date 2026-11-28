use std::io::Cursor;

use image::{ImageFormat, ImageReader, Limits};
use serde::Serialize;
use sha2::{Digest, Sha256};
use sqlx::PgPool;
use uuid::Uuid;

use crate::attachments::{AttachmentStore, StoreError};
use crate::ledger::{self, LedgerError};

pub const MAX_MARK_BYTES: usize = 2 * 1024 * 1024;
const IMAGE_DECODE_LIMIT: u64 = 32 * 1024 * 1024;

pub const OFFICIAL_GROUP_LOGO: &str = "assets/logos/logo-zoom-group-of-companies.svg";

const LOGO_ASSETS: &[(&str, &str)] = &[
    ("group", OFFICIAL_GROUP_LOGO),
    ("real-estate", "assets/logos/logo-realty.svg"),
    ("events", "assets/logos/logo-events.svg"),
    ("advertising", "assets/logos/logo-advertising.svg"),
    ("professional-services", "assets/logos/logo-services.svg"),
    ("business-consultancy", "assets/logos/logo-consulting.svg"),
    ("e-commerce", "assets/logos/logo-e-commerce.svg"),
    ("software-solutions", "assets/logos/logo-software.svg"),
    ("technology-solutions", "assets/logos/logo-technology.svg"),
    ("sports", "assets/logos/logo-sports.svg"),
    ("education-training", "assets/logos/logo-education.svg"),
    ("logistics", "assets/logos/logo-logistics.svg"),
    ("warehousing", "assets/logos/logo-warehousing.svg"),
];

#[derive(Debug, Clone, Serialize)]
pub struct DocumentMark {
    pub id: Uuid,
    pub kind: String,
    pub name: String,
    pub archived: bool,
    pub current_version_id: Option<Uuid>,
    pub content_type: Option<String>,
    pub byte_size: Option<i64>,
}

#[derive(Debug, Clone, Serialize)]
pub struct DocumentAppearance {
    pub logo_key: String,
    pub logo_asset: String,
    pub default_stamp_mark_id: Option<Uuid>,
    pub default_signature_mark_id: Option<Uuid>,
    pub default_stamp_version_id: Option<Uuid>,
    pub default_signature_version_id: Option<Uuid>,
}

#[derive(Debug, Clone, Serialize)]
pub struct DocumentMarkUse {
    pub recorded: bool,
    pub source_kind: String,
    pub source_id: Uuid,
    pub stamp_version_id: Option<Uuid>,
    pub signature_version_id: Option<Uuid>,
    pub stamp_name: Option<String>,
    pub signature_name: Option<String>,
}

#[derive(Debug)]
pub struct MarkFile {
    pub content_type: String,
    pub byte_size: i64,
    pub file: std::fs::File,
}

struct CheckedImage {
    content_type: &'static str,
    checksum: String,
    size: i64,
}

pub fn normalize_logo_key(value: &str) -> Result<&'static str, LedgerError> {
    let trimmed = value.trim();
    LOGO_ASSETS
        .iter()
        .find(|(key, _)| *key == trimmed)
        .map(|(key, _)| *key)
        .ok_or(LedgerError::Validation(
            "logo_key",
            "Choose one of the logos already stored for this company.",
        ))
}

pub fn logo_asset(key: &str) -> &'static str {
    LOGO_ASSETS
        .iter()
        .find(|(candidate, _)| *candidate == key)
        .map(|(_, asset)| *asset)
        .unwrap_or(OFFICIAL_GROUP_LOGO)
}

pub fn source_kind(value: &str) -> Result<&'static str, LedgerError> {
    match value {
        "customer-invoices" | "customer_invoice" => Ok("customer_invoice"),
        "quotations" | "sales_quotation" => Ok("sales_quotation"),
        "bills" | "supplier_bill" => Ok("supplier_bill"),
        _ => Err(LedgerError::Validation(
            "source_kind",
            "Choose an invoice, quotation, or supplier bill.",
        )),
    }
}

pub async fn list_marks(
    pool: &PgPool,
    company_id: Uuid,
    include_archived: bool,
) -> Result<Vec<DocumentMark>, LedgerError> {
    let rows = sqlx::query_as::<
        _,
        (
            Uuid,
            String,
            String,
            bool,
            Option<Uuid>,
            Option<String>,
            Option<i64>,
        ),
    >(
        "SELECT m.id, m.kind, m.name, m.archived_at IS NOT NULL, m.current_version_id,
                v.content_type, v.byte_size
         FROM document_marks m
         LEFT JOIN document_mark_versions v ON v.id = m.current_version_id
         WHERE m.company_id = $1
           AND ($2::bool OR m.archived_at IS NULL)
         ORDER BY m.kind, lower(m.name), m.id",
    )
    .bind(company_id)
    .bind(include_archived)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    Ok(rows
        .into_iter()
        .map(
            |(id, kind, name, archived, current_version_id, content_type, byte_size)| {
                DocumentMark {
                    id,
                    kind,
                    name,
                    archived,
                    current_version_id,
                    content_type,
                    byte_size,
                }
            },
        )
        .collect())
}

pub async fn appearance(
    pool: &PgPool,
    company_id: Uuid,
) -> Result<DocumentAppearance, LedgerError> {
    let row = sqlx::query_as::<
        _,
        (
            String,
            Option<Uuid>,
            Option<Uuid>,
            Option<Uuid>,
            Option<Uuid>,
        ),
    >(
        "SELECT s.logo_key,
                CASE WHEN stamp.archived_at IS NULL THEN s.default_stamp_mark_id END,
                CASE WHEN signature.archived_at IS NULL THEN s.default_signature_mark_id END,
                CASE WHEN stamp.archived_at IS NULL THEN stamp.current_version_id END,
                CASE WHEN signature.archived_at IS NULL THEN signature.current_version_id END
         FROM accounting_settings s
         LEFT JOIN document_marks stamp
           ON stamp.id = s.default_stamp_mark_id AND stamp.company_id = s.company_id
         LEFT JOIN document_marks signature
           ON signature.id = s.default_signature_mark_id AND signature.company_id = s.company_id
         WHERE s.company_id = $1",
    )
    .bind(company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?;
    let (
        logo_key,
        default_stamp_mark_id,
        default_signature_mark_id,
        default_stamp_version_id,
        default_signature_version_id,
    ) = row.unwrap_or_else(|| ("group".to_owned(), None, None, None, None));
    let logo_key = if normalize_logo_key(&logo_key).is_ok() {
        logo_key
    } else {
        "group".to_owned()
    };
    Ok(DocumentAppearance {
        logo_asset: logo_asset(&logo_key).to_owned(),
        logo_key,
        default_stamp_mark_id,
        default_signature_mark_id,
        default_stamp_version_id,
        default_signature_version_id,
    })
}

pub async fn save_appearance(
    pool: &PgPool,
    company_id: Uuid,
    logo_key: &str,
    default_stamp_mark_id: Option<Uuid>,
    default_signature_mark_id: Option<Uuid>,
) -> Result<DocumentAppearance, LedgerError> {
    let logo_key = normalize_logo_key(logo_key)?;
    if let Some(id) = default_stamp_mark_id {
        require_active_mark(pool, company_id, id, "stamp").await?;
    }
    if let Some(id) = default_signature_mark_id {
        require_active_mark(pool, company_id, id, "signature").await?;
    }
    let updated = sqlx::query(
        "UPDATE accounting_settings
         SET default_stamp_mark_id = $2, default_signature_mark_id = $3, logo_key = $4
         WHERE company_id = $1",
    )
    .bind(company_id)
    .bind(default_stamp_mark_id)
    .bind(default_signature_mark_id)
    .bind(logo_key)
    .execute(pool)
    .await
    .map_err(ledger::database)?;
    if updated.rows_affected() == 0 {
        return Err(LedgerError::Validation(
            "accounting_settings",
            "Open the business year before choosing a default logo, stamp, or signature.",
        ));
    }
    appearance(pool, company_id).await
}

#[allow(clippy::too_many_arguments)]
pub async fn create_mark(
    pool: &PgPool,
    files: &dyn AttachmentStore,
    company_id: Uuid,
    actor: Uuid,
    kind: &str,
    name: &str,
    version_id: Uuid,
    file_name: &str,
    declared_type: &str,
) -> Result<DocumentMark, LedgerError> {
    let kind = mark_kind(kind)?;
    let name = clean_name(name)?;
    let checked = checked_staged(files, version_id, file_name, declared_type)?;
    let mark_id = Uuid::new_v4();
    files.promote(company_id, version_id).map_err(store_error)?;
    let stored = insert_mark(
        pool, company_id, actor, mark_id, version_id, kind, &name, &checked,
    )
    .await;
    if let Err(error) = stored {
        files.remove_final(company_id, version_id).ok();
        return Err(error);
    }
    load_mark(pool, company_id, mark_id).await
}

#[allow(clippy::too_many_arguments)]
pub async fn replace_mark(
    pool: &PgPool,
    files: &dyn AttachmentStore,
    company_id: Uuid,
    actor: Uuid,
    mark_id: Uuid,
    version_id: Uuid,
    file_name: &str,
    declared_type: &str,
) -> Result<DocumentMark, LedgerError> {
    let existing = load_mark(pool, company_id, mark_id).await?;
    if existing.archived {
        return Err(LedgerError::Validation(
            "mark_archived",
            "Restore is not available. Add the image again under a name.",
        ));
    }
    let checked = checked_staged(files, version_id, file_name, declared_type)?;
    files.promote(company_id, version_id).map_err(store_error)?;
    let stored = insert_version(pool, company_id, actor, mark_id, version_id, &checked, true).await;
    if let Err(error) = stored {
        files.remove_final(company_id, version_id).ok();
        return Err(error);
    }
    load_mark(pool, company_id, mark_id).await
}

pub async fn rename_mark(
    pool: &PgPool,
    company_id: Uuid,
    mark_id: Uuid,
    name: &str,
) -> Result<DocumentMark, LedgerError> {
    let name = clean_name(name)?;
    let existing = load_mark(pool, company_id, mark_id).await?;
    if existing.archived {
        return Err(LedgerError::Validation(
            "mark_archived",
            "An archived image cannot be renamed.",
        ));
    }
    sqlx::query(
        "UPDATE document_marks
         SET name = $3, updated_at = now()
         WHERE id = $1 AND company_id = $2 AND archived_at IS NULL",
    )
    .bind(mark_id)
    .bind(company_id)
    .bind(&name)
    .execute(pool)
    .await
    .map_err(mark_database)?;
    load_mark(pool, company_id, mark_id).await
}

pub async fn archive_mark(
    pool: &PgPool,
    company_id: Uuid,
    mark_id: Uuid,
) -> Result<DocumentMark, LedgerError> {
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    let updated = sqlx::query(
        "UPDATE document_marks
         SET archived_at = COALESCE(archived_at, now()), updated_at = now()
         WHERE id = $1 AND company_id = $2",
    )
    .bind(mark_id)
    .bind(company_id)
    .execute(&mut *tx)
    .await
    .map_err(ledger::database)?;
    if updated.rows_affected() == 0 {
        return Err(LedgerError::NotFound);
    }
    sqlx::query(
        "UPDATE accounting_settings
         SET default_stamp_mark_id = CASE WHEN default_stamp_mark_id = $2 THEN NULL ELSE default_stamp_mark_id END,
             default_signature_mark_id = CASE WHEN default_signature_mark_id = $2 THEN NULL ELSE default_signature_mark_id END
         WHERE company_id = $1",
    )
    .bind(company_id)
    .bind(mark_id)
    .execute(&mut *tx)
    .await
    .map_err(ledger::database)?;
    tx.commit().await.map_err(ledger::database)?;
    load_mark(pool, company_id, mark_id).await
}

pub async fn open_version(
    pool: &PgPool,
    files: &dyn AttachmentStore,
    company_id: Uuid,
    version_id: Uuid,
) -> Result<MarkFile, LedgerError> {
    let row = sqlx::query_as::<_, (String, i64)>(
        "SELECT content_type, byte_size
         FROM document_mark_versions
         WHERE id = $1 AND company_id = $2",
    )
    .bind(version_id)
    .bind(company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?
    .ok_or(LedgerError::NotFound)?;
    let file = files
        .open_final(company_id, version_id)
        .map_err(store_error)?;
    Ok(MarkFile {
        content_type: row.0,
        byte_size: row.1,
        file,
    })
}

pub async fn mark_use(
    pool: &PgPool,
    company_id: Uuid,
    kind: &str,
    source_id: Uuid,
) -> Result<DocumentMarkUse, LedgerError> {
    let kind = source_kind(kind)?;
    let row = sqlx::query_as::<
        _,
        (
            Option<Uuid>,
            Option<Uuid>,
            Option<String>,
            Option<String>,
        ),
    >(
        "SELECT u.stamp_version_id, u.signature_version_id, stamp_mark.name, signature_mark.name
         FROM document_mark_uses u
         LEFT JOIN document_mark_versions stamp_version ON stamp_version.id = u.stamp_version_id
         LEFT JOIN document_marks stamp_mark ON stamp_mark.id = stamp_version.mark_id
         LEFT JOIN document_mark_versions signature_version ON signature_version.id = u.signature_version_id
         LEFT JOIN document_marks signature_mark ON signature_mark.id = signature_version.mark_id
         WHERE u.company_id = $1 AND u.source_kind = $2 AND u.source_id = $3",
    )
    .bind(company_id)
    .bind(kind)
    .bind(source_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?;
    let Some((stamp_version_id, signature_version_id, stamp_name, signature_name)) = row else {
        return Ok(DocumentMarkUse {
            recorded: false,
            source_kind: kind.to_owned(),
            source_id,
            stamp_version_id: None,
            signature_version_id: None,
            stamp_name: None,
            signature_name: None,
        });
    };
    Ok(DocumentMarkUse {
        recorded: true,
        source_kind: kind.to_owned(),
        source_id,
        stamp_version_id,
        signature_version_id,
        stamp_name,
        signature_name,
    })
}

pub async fn save_mark_use(
    pool: &PgPool,
    company_id: Uuid,
    kind: &str,
    source_id: Uuid,
    stamp_version_id: Option<Uuid>,
    signature_version_id: Option<Uuid>,
) -> Result<DocumentMarkUse, LedgerError> {
    let kind = source_kind(kind)?;
    let locked = document_locked(pool, company_id, kind, source_id).await?;
    if let Some(id) = stamp_version_id {
        require_version(pool, company_id, id, "stamp").await?;
    }
    if let Some(id) = signature_version_id {
        require_version(pool, company_id, id, "signature").await?;
    }
    let existing = mark_use(pool, company_id, kind, source_id).await?;
    if existing.recorded && locked {
        let same = existing.stamp_version_id == stamp_version_id
            && existing.signature_version_id == signature_version_id;
        if !same {
            return Err(LedgerError::Conflict(
                "document_issued",
                "This document already keeps its stamp and signature. They are not changed after it is issued.",
            ));
        }
        return Ok(existing);
    }
    sqlx::query(
        "INSERT INTO document_mark_uses
            (company_id, source_kind, source_id, stamp_version_id, signature_version_id)
         VALUES ($1, $2, $3, $4, $5)
         ON CONFLICT (company_id, source_kind, source_id) DO UPDATE
         SET stamp_version_id = EXCLUDED.stamp_version_id,
             signature_version_id = EXCLUDED.signature_version_id,
             updated_at = now()",
    )
    .bind(company_id)
    .bind(kind)
    .bind(source_id)
    .bind(stamp_version_id)
    .bind(signature_version_id)
    .execute(pool)
    .await
    .map_err(ledger::database)?;
    mark_use(pool, company_id, kind, source_id).await
}

fn mark_kind(value: &str) -> Result<&'static str, LedgerError> {
    match value.trim() {
        "stamp" => Ok("stamp"),
        "signature" => Ok("signature"),
        _ => Err(LedgerError::Validation(
            "mark_kind",
            "Choose a stamp or a signature.",
        )),
    }
}

fn clean_name(value: &str) -> Result<String, LedgerError> {
    let name = value.split_whitespace().collect::<Vec<_>>().join(" ");
    if name.chars().count() < 1 || name.chars().count() > 80 {
        return Err(LedgerError::Validation(
            "mark_name",
            "Enter a name of up to 80 characters, such as Company Stamp or Manager Signature.",
        ));
    }
    Ok(name)
}

fn checked_staged(
    files: &dyn AttachmentStore,
    version_id: Uuid,
    file_name: &str,
    declared_type: &str,
) -> Result<CheckedImage, LedgerError> {
    let path = files.staged_path(version_id).map_err(store_error)?;
    let bytes = read_limited(&path)?;
    inspect_mark(file_name, declared_type, &bytes)
}

fn inspect_mark(
    file_name: &str,
    declared_type: &str,
    bytes: &[u8],
) -> Result<CheckedImage, LedgerError> {
    if bytes.is_empty() || bytes.len() > MAX_MARK_BYTES {
        return Err(size_error());
    }
    let content_type = agreed_image(file_name, declared_type)?;
    if !image_bytes(content_type, bytes) {
        return Err(LedgerError::Validation(
            "mark_content",
            "A stamp or signature must be a PNG or JPEG no larger than 2 MB.",
        ));
    }
    let mut hasher = Sha256::new();
    hasher.update(bytes);
    Ok(CheckedImage {
        content_type,
        checksum: hex(&hasher.finalize()),
        size: i64::try_from(bytes.len()).map_err(|_| size_error())?,
    })
}

fn agreed_image(file_name: &str, declared_type: &str) -> Result<&'static str, LedgerError> {
    let lower = file_name.trim().to_ascii_lowercase();
    if lower.contains('/') || lower.contains('\\') || lower.contains(':') {
        return Err(type_error());
    }
    let from_name = if lower.ends_with(".png") {
        Some("image/png")
    } else if lower.ends_with(".jpg") || lower.ends_with(".jpeg") {
        Some("image/jpeg")
    } else {
        None
    };
    let declared = match declared_type.trim() {
        "image/png" => Some("image/png"),
        "image/jpeg" | "image/jpg" => Some("image/jpeg"),
        _ => None,
    };
    match (from_name, declared) {
        (Some(name), Some(declared)) if name == declared => Ok(name),
        _ => Err(type_error()),
    }
}

fn image_bytes(content_type: &str, bytes: &[u8]) -> bool {
    if bytes.starts_with(b"MZ") || bytes.starts_with(b"#!") || bytes.starts_with(b"\x7fELF") {
        return false;
    }
    let format = match content_type {
        "image/png" if bytes.starts_with(&[0x89, b'P', b'N', b'G', b'\r', b'\n', 0x1A, b'\n']) => {
            ImageFormat::Png
        }
        "image/jpeg" if bytes.starts_with(&[0xFF, 0xD8, 0xFF]) => ImageFormat::Jpeg,
        _ => return false,
    };
    let mut reader = ImageReader::new(Cursor::new(bytes));
    reader.set_format(format);
    let mut limits = Limits::default();
    limits.max_alloc = Some(IMAGE_DECODE_LIMIT);
    limits.max_image_width = Some(8_000);
    limits.max_image_height = Some(8_000);
    reader.limits(limits);
    reader.decode().is_ok()
}

fn read_limited(path: &std::path::Path) -> Result<Vec<u8>, LedgerError> {
    let file = std::fs::File::open(path).map_err(|_| LedgerError::Unavailable)?;
    let metadata = file.metadata().map_err(|_| LedgerError::Unavailable)?;
    if metadata.len() > MAX_MARK_BYTES as u64 {
        return Err(size_error());
    }
    let mut bytes = Vec::new();
    std::io::Read::read_to_end(&mut std::io::BufReader::new(file), &mut bytes)
        .map_err(|_| LedgerError::Unavailable)?;
    if bytes.len() > MAX_MARK_BYTES {
        return Err(size_error());
    }
    Ok(bytes)
}

#[allow(clippy::too_many_arguments)]
async fn insert_mark(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    mark_id: Uuid,
    version_id: Uuid,
    kind: &str,
    name: &str,
    checked: &CheckedImage,
) -> Result<(), LedgerError> {
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    sqlx::query(
        "INSERT INTO document_marks (id, company_id, kind, name, created_by)
         VALUES ($1, $2, $3, $4, $5)",
    )
    .bind(mark_id)
    .bind(company_id)
    .bind(kind)
    .bind(name)
    .bind(actor)
    .execute(&mut *tx)
    .await
    .map_err(mark_database)?;
    insert_version_tx(
        &mut tx, company_id, actor, mark_id, version_id, checked, true,
    )
    .await?;
    tx.commit().await.map_err(ledger::database)?;
    Ok(())
}

async fn insert_version(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    mark_id: Uuid,
    version_id: Uuid,
    checked: &CheckedImage,
    current: bool,
) -> Result<(), LedgerError> {
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    insert_version_tx(
        &mut tx, company_id, actor, mark_id, version_id, checked, current,
    )
    .await?;
    tx.commit().await.map_err(ledger::database)?;
    Ok(())
}

async fn insert_version_tx(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    actor: Uuid,
    mark_id: Uuid,
    version_id: Uuid,
    checked: &CheckedImage,
    current: bool,
) -> Result<(), LedgerError> {
    let key = format!("{company_id}/{version_id}");
    sqlx::query(
        "INSERT INTO document_mark_versions
            (id, mark_id, company_id, storage_key, checksum_sha256, content_type, byte_size, created_by)
         VALUES ($1, $2, $3, $4, $5, $6, $7, $8)",
    )
    .bind(version_id)
    .bind(mark_id)
    .bind(company_id)
    .bind(&key)
    .bind(&checked.checksum)
    .bind(checked.content_type)
    .bind(checked.size)
    .bind(actor)
    .execute(&mut **tx)
    .await
    .map_err(ledger::database)?;
    if current {
        sqlx::query(
            "UPDATE document_marks
             SET current_version_id = $3, updated_at = now()
             WHERE id = $1 AND company_id = $2",
        )
        .bind(mark_id)
        .bind(company_id)
        .bind(version_id)
        .execute(&mut **tx)
        .await
        .map_err(ledger::database)?;
    }
    Ok(())
}

async fn load_mark(
    pool: &PgPool,
    company_id: Uuid,
    mark_id: Uuid,
) -> Result<DocumentMark, LedgerError> {
    let row = sqlx::query_as::<
        _,
        (
            Uuid,
            String,
            String,
            bool,
            Option<Uuid>,
            Option<String>,
            Option<i64>,
        ),
    >(
        "SELECT m.id, m.kind, m.name, m.archived_at IS NOT NULL, m.current_version_id,
                v.content_type, v.byte_size
         FROM document_marks m
         LEFT JOIN document_mark_versions v ON v.id = m.current_version_id
         WHERE m.id = $1 AND m.company_id = $2",
    )
    .bind(mark_id)
    .bind(company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?
    .ok_or(LedgerError::NotFound)?;
    Ok(DocumentMark {
        id: row.0,
        kind: row.1,
        name: row.2,
        archived: row.3,
        current_version_id: row.4,
        content_type: row.5,
        byte_size: row.6,
    })
}

async fn require_active_mark(
    pool: &PgPool,
    company_id: Uuid,
    mark_id: Uuid,
    kind: &str,
) -> Result<(), LedgerError> {
    let mark = load_mark(pool, company_id, mark_id).await?;
    if mark.kind != kind || mark.archived || mark.current_version_id.is_none() {
        return Err(LedgerError::Validation(
            "mark_default",
            "Choose a current stamp or signature from this company.",
        ));
    }
    Ok(())
}

async fn require_version(
    pool: &PgPool,
    company_id: Uuid,
    version_id: Uuid,
    kind: &str,
) -> Result<(), LedgerError> {
    let found = sqlx::query_scalar::<_, bool>(
        "SELECT EXISTS (
            SELECT 1
            FROM document_mark_versions v
            JOIN document_marks m ON m.id = v.mark_id
            WHERE v.id = $1 AND v.company_id = $2 AND m.company_id = $2 AND m.kind = $3
         )",
    )
    .bind(version_id)
    .bind(company_id)
    .bind(kind)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    if found {
        Ok(())
    } else {
        Err(LedgerError::Validation(
            "mark_version",
            "Choose a stamp or signature saved for this company.",
        ))
    }
}

async fn document_locked(
    pool: &PgPool,
    company_id: Uuid,
    kind: &str,
    source_id: Uuid,
) -> Result<bool, LedgerError> {
    let state = match kind {
        "customer_invoice" => sqlx::query_scalar::<_, String>(
            "SELECT state FROM sales_invoices WHERE id = $1 AND company_id = $2",
        ),
        "sales_quotation" => sqlx::query_scalar::<_, String>(
            "SELECT state FROM sales_quotations WHERE id = $1 AND company_id = $2",
        ),
        "supplier_bill" => sqlx::query_scalar::<_, String>(
            "SELECT state FROM supplier_bills WHERE id = $1 AND company_id = $2",
        ),
        _ => return Err(LedgerError::NotFound),
    }
    .bind(source_id)
    .bind(company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?
    .ok_or(LedgerError::NotFound)?;
    Ok(matches!(
        state.as_str(),
        "issued" | "posted" | "accepted" | "cancelled" | "converted"
    ))
}

fn store_error(error: StoreError) -> LedgerError {
    match error {
        StoreError::Missing => LedgerError::NotFound,
        _ => LedgerError::Unavailable,
    }
}

fn mark_database(error: sqlx::Error) -> LedgerError {
    if let Some(database) = error.as_database_error()
        && database.code().as_deref() == Some("23505")
        && database
            .constraint()
            .unwrap_or("")
            .contains("document_marks_active_name")
    {
        return LedgerError::Validation(
            "mark_name",
            "That name is already used. Choose another name or rename the saved image.",
        );
    }
    ledger::database(error)
}

fn size_error() -> LedgerError {
    LedgerError::Validation(
        "mark_size",
        "A stamp or signature must be a PNG or JPEG no larger than 2 MB.",
    )
}

fn type_error() -> LedgerError {
    LedgerError::Validation(
        "mark_type",
        "A stamp or signature must be a PNG or JPEG no larger than 2 MB.",
    )
}

fn hex(bytes: &[u8]) -> String {
    const DIGITS: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for byte in bytes {
        out.push(DIGITS[(byte >> 4) as usize] as char);
        out.push(DIGITS[(byte & 0x0f) as usize] as char);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use image::{DynamicImage, RgbaImage};

    fn png_with_alpha() -> Vec<u8> {
        let image = RgbaImage::from_fn(2, 2, |_, _| image::Rgba([10, 20, 30, 128]));
        let mut bytes = Vec::new();
        DynamicImage::ImageRgba8(image)
            .write_to(&mut std::io::Cursor::new(&mut bytes), ImageFormat::Png)
            .unwrap();
        bytes
    }

    #[test]
    fn a_transparent_png_is_accepted_without_being_reencoded() {
        let bytes = png_with_alpha();
        let checked = inspect_mark("Company Stamp.png", "image/png", &bytes).unwrap();
        assert_eq!(checked.content_type, "image/png");
        assert_eq!(checked.size as usize, bytes.len());
        let decoded = image::load_from_memory(&bytes).unwrap().to_rgba8();
        assert_eq!(decoded.get_pixel(0, 0)[3], 128);
    }

    #[test]
    fn a_text_file_or_mismatched_type_is_rejected() {
        assert!(inspect_mark("stamp.png", "image/png", b"not an image").is_err());
        let bytes = png_with_alpha();
        assert!(inspect_mark("stamp.jpg", "image/jpeg", &bytes).is_err());
        assert!(inspect_mark("../stamp.png", "image/png", &bytes).is_err());
        assert!(inspect_mark("stamp.png", "image/png", &vec![0; MAX_MARK_BYTES + 1]).is_err());
    }

    #[test]
    fn the_group_logo_is_the_default_and_unknown_keys_are_refused() {
        assert_eq!(logo_asset("group"), OFFICIAL_GROUP_LOGO);
        assert_eq!(logo_asset("missing"), OFFICIAL_GROUP_LOGO);
        assert_eq!(normalize_logo_key(" real-estate ").unwrap(), "real-estate");
        assert!(normalize_logo_key("generated").is_err());
    }
}
