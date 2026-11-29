//! One decision for who may see a document.
//!
//! Company, vertical, personal, salary, and own-staff are decided here.
//! Each caller adds the permission for the action it performs.

use sqlx::PgPool;
use uuid::Uuid;

use crate::access::{AccessError, Scope};
use crate::password::allows;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DocumentAction {
    View,
    Download,
    ReadText,
    Remind,
    Review,
    Export,
    Report,
    ImportOriginal,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FileClass {
    Unknown,
    Ordinary,
    Personal,
    Salary,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DocumentMaterial {
    pub company_id: Uuid,
    pub stored_vertical_id: Option<Uuid>,
    pub staff_id: Option<Uuid>,
    pub staff_vertical_id: Option<Uuid>,
    pub staff_user_id: Option<Uuid>,
    pub asset_id: Option<Uuid>,
    pub asset_vertical_id: Option<Uuid>,
    pub subject_user_id: Option<Uuid>,
    pub personal: bool,
    pub salary_related: bool,
    pub company_scope: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Placement {
    CompanyWide,
    Vertical(Option<Uuid>),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ReadTextError {
    NotFound,
    DownloadDenied,
    Unavailable,
}

pub fn file_class(kind: &str) -> FileClass {
    match kind.trim() {
        "" | "unknown" => FileClass::Unknown,
        "wps_evidence" | "wps_submission" => FileClass::Salary,
        "cpr"
        | "passport"
        | "residence_permit"
        | "visa"
        | "lmra_work_permit"
        | "staff_contract"
        | "contract_amendment"
        | "sio_registration"
        | "cv"
        | "qualification"
        | "professional_licence"
        | "staff_insurance"
        | "eligibility_certificate"
        | "leave_document"
        | "termination_document"
        | "staff_other" => FileClass::Personal,
        _ => FileClass::Ordinary,
    }
}

/// A confirmed or detected class wins. An unknown kind does not become personal
/// because a file name or an expected label looks sensitive.
pub fn resolved_class(corrected: Option<&str>, detected: &str) -> FileClass {
    if let Some(corrected) = corrected.map(str::trim).filter(|value| !value.is_empty()) {
        let class = file_class(corrected);
        if class != FileClass::Unknown {
            return class;
        }
    }
    file_class(detected.trim())
}

pub fn placement(material: &DocumentMaterial) -> Placement {
    if material.staff_id.is_some() {
        return Placement::Vertical(material.stored_vertical_id.or(material.staff_vertical_id));
    }
    if material.asset_id.is_some() {
        return Placement::Vertical(material.stored_vertical_id.or(material.asset_vertical_id));
    }
    if material.company_scope && material.stored_vertical_id.is_none() {
        return Placement::CompanyWide;
    }
    match material.stored_vertical_id {
        Some(id) => Placement::Vertical(Some(id)),
        None => Placement::CompanyWide,
    }
}

pub fn owns(scope: &Scope, actor: Uuid, material: &DocumentMaterial) -> bool {
    allows(&scope.role, "view_own_staff")
        && (material.subject_user_id == Some(actor) || material.staff_user_id == Some(actor))
}

pub fn can_see(scope: &Scope, actor: Uuid, material: &DocumentMaterial) -> bool {
    if material.company_id != scope.company_id {
        return false;
    }
    let owner = owns(scope, actor, material);
    let own_sensitive = owner && (material.personal || material.salary_related);
    match placement(material) {
        Placement::CompanyWide => {
            if !scope.all_verticals && !own_sensitive {
                return false;
            }
        }
        Placement::Vertical(vertical) => {
            let own_file = own_sensitive || (owner && material.staff_id.is_some());
            if !own_file && !scope.can_see(vertical) {
                return false;
            }
        }
    }
    if material.salary_related {
        return owner || allows(&scope.role, "view_salary_documents");
    }
    if material.personal {
        return owner || allows(&scope.role, "view_personal_documents");
    }
    if material.company_scope {
        return allows(&scope.role, "view_company_documents");
    }
    true
}

fn action_permitted(
    scope: &Scope,
    actor: Uuid,
    material: &DocumentMaterial,
    action: DocumentAction,
) -> bool {
    match action {
        DocumentAction::View
        | DocumentAction::Remind
        | DocumentAction::Review
        | DocumentAction::Report => true,
        DocumentAction::Download => {
            allows(&scope.role, "download_documents") || owns(scope, actor, material)
        }
        DocumentAction::ReadText => {
            allows(&scope.role, "download_documents")
                || allows(&scope.role, "view_personal_documents")
                || owns(scope, actor, material)
        }
        DocumentAction::Export => allows(&scope.role, "export_documents"),
        DocumentAction::ImportOriginal => allows(&scope.role, "import_records"),
    }
}

pub fn allows_action(
    scope: &Scope,
    actor: Uuid,
    material: &DocumentMaterial,
    action: DocumentAction,
) -> bool {
    can_see(scope, actor, material) && action_permitted(scope, actor, material, action)
}

pub fn activity_summary(sensitive: bool, type_name: &str, subject: &str, label: &str) -> String {
    if sensitive {
        return format!("Document renewal: {label}")
            .chars()
            .take(200)
            .collect();
    }
    let name = subject.trim();
    let head = if name.is_empty() {
        type_name.to_owned()
    } else {
        format!("{type_name} – {name}")
    };
    format!("{head}: {label}").chars().take(200).collect()
}

pub fn activity_label(sensitive: bool, type_name: &str) -> String {
    if sensitive {
        "Document".to_owned()
    } else {
        type_name.to_owned()
    }
}

#[derive(sqlx::FromRow)]
struct MaterialRow {
    company_id: Uuid,
    stored_vertical_id: Option<Uuid>,
    staff_id: Option<Uuid>,
    staff_vertical_id: Option<Uuid>,
    staff_user_id: Option<Uuid>,
    asset_id: Option<Uuid>,
    asset_vertical_id: Option<Uuid>,
    subject_user_id: Option<Uuid>,
    personal: bool,
    salary_related: bool,
    company_scope: bool,
}

impl From<MaterialRow> for DocumentMaterial {
    fn from(row: MaterialRow) -> Self {
        Self {
            company_id: row.company_id,
            stored_vertical_id: row.stored_vertical_id,
            staff_id: row.staff_id,
            staff_vertical_id: row.staff_vertical_id,
            staff_user_id: row.staff_user_id,
            asset_id: row.asset_id,
            asset_vertical_id: row.asset_vertical_id,
            subject_user_id: row.subject_user_id,
            personal: row.personal,
            salary_related: row.salary_related,
            company_scope: row.company_scope,
        }
    }
}

const MATERIAL_SQL: &str = "
    SELECT d.company_id, d.vertical_id AS stored_vertical_id, d.staff_id,
           s.vertical_id AS staff_vertical_id, s.user_id AS staff_user_id,
           d.asset_id, a.vertical_id AS asset_vertical_id, d.subject_user_id,
           d.personal, d.salary_related, d.company_scope
    FROM asset_documents d
    LEFT JOIN staff_members s ON s.id = d.staff_id AND s.company_id = d.company_id
    LEFT JOIN assets a ON a.id = d.asset_id AND a.company_id = d.company_id
    WHERE d.company_id = $1 AND d.id = $2
";

pub async fn load(
    pool: &PgPool,
    company_id: Uuid,
    document_id: Uuid,
) -> Result<Option<DocumentMaterial>, AccessError> {
    sqlx::query_as::<_, MaterialRow>(MATERIAL_SQL)
        .bind(company_id)
        .bind(document_id)
        .fetch_optional(pool)
        .await
        .map(|row| row.map(DocumentMaterial::from))
        .map_err(|_| AccessError::Unavailable)
}

pub async fn require(
    pool: &PgPool,
    scope: &Scope,
    actor: Uuid,
    document_id: Uuid,
    action: DocumentAction,
) -> Result<(), AccessError> {
    let Some(material) = load(pool, scope.company_id, document_id).await? else {
        return Err(AccessError::NotFound);
    };
    if !can_see(scope, actor, &material) {
        return Err(AccessError::NotFound);
    }
    if !action_permitted(scope, actor, &material, action) {
        return Err(AccessError::Forbidden);
    }
    Ok(())
}

pub fn class_material(
    company_id: Uuid,
    vertical_id: Option<Uuid>,
    class: FileClass,
    created_by: Option<Uuid>,
) -> DocumentMaterial {
    DocumentMaterial {
        company_id,
        stored_vertical_id: vertical_id,
        staff_id: None,
        staff_vertical_id: None,
        staff_user_id: None,
        asset_id: None,
        asset_vertical_id: None,
        subject_user_id: created_by,
        personal: matches!(class, FileClass::Personal | FileClass::Salary),
        salary_related: class == FileClass::Salary,
        company_scope: false,
    }
}

pub async fn require_reading(
    pool: &PgPool,
    scope: &Scope,
    actor: Uuid,
    document_id: Option<Uuid>,
    detected_kind: &str,
    corrected_kind: Option<&str>,
    created_by: Option<Uuid>,
) -> Result<(), ReadTextError> {
    if let Some(document_id) = document_id {
        return match require(pool, scope, actor, document_id, DocumentAction::ReadText).await {
            Ok(()) => Ok(()),
            Err(AccessError::Unavailable) => Err(ReadTextError::Unavailable),
            Err(AccessError::Forbidden) => Err(ReadTextError::DownloadDenied),
            Err(_) => Err(ReadTextError::NotFound),
        };
    }
    let class = resolved_class(corrected_kind, detected_kind);
    let old_gate =
        allows(&scope.role, "download_documents") || allows(&scope.role, "view_personal_documents");
    match class {
        FileClass::Unknown | FileClass::Ordinary => {
            if old_gate {
                Ok(())
            } else {
                Err(ReadTextError::DownloadDenied)
            }
        }
        FileClass::Personal | FileClass::Salary => {
            let material = class_material(scope.company_id, None, class, created_by);
            if allows_action(scope, actor, &material, DocumentAction::ReadText) {
                Ok(())
            } else if !old_gate {
                Err(ReadTextError::DownloadDenied)
            } else {
                Err(ReadTextError::NotFound)
            }
        }
    }
}

pub async fn authorize_import_original(
    pool: &PgPool,
    scope: &Scope,
    actor: Uuid,
    session_id: Uuid,
) -> Result<(), AccessError> {
    if !allows(&scope.role, "import_records") {
        return Err(AccessError::Forbidden);
    }
    let file = sqlx::query_as::<_, (String, Option<Uuid>)>(
        "SELECT f.sha256, s.vertical_id
         FROM import_files f
         JOIN import_sessions s
           ON s.company_id = f.company_id AND s.id = f.session_id
         WHERE f.company_id = $1 AND f.session_id = $2",
    )
    .bind(scope.company_id)
    .bind(session_id)
    .fetch_optional(pool)
    .await
    .map_err(|_| AccessError::Unavailable)?
    .ok_or(AccessError::NotFound)?;
    let reading = sqlx::query_as::<_, (String, Option<String>, Option<Uuid>, Option<Uuid>)>(
        "SELECT detected_kind, corrected_kind, document_id, created_by
         FROM document_readings
         WHERE company_id = $1 AND checksum_sha256 = $2
         ORDER BY created_at DESC
         LIMIT 1",
    )
    .bind(scope.company_id)
    .bind(&file.0)
    .fetch_optional(pool)
    .await
    .map_err(|_| AccessError::Unavailable)?;
    let Some((detected, corrected, document_id, created_by)) = reading else {
        return Ok(());
    };
    match resolved_class(corrected.as_deref(), &detected) {
        FileClass::Unknown | FileClass::Ordinary => Ok(()),
        class @ (FileClass::Personal | FileClass::Salary) => {
            if let Some(document_id) = document_id {
                return require(
                    pool,
                    scope,
                    actor,
                    document_id,
                    DocumentAction::ImportOriginal,
                )
                .await;
            }
            let material = class_material(scope.company_id, file.1, class, created_by);
            if allows_action(scope, actor, &material, DocumentAction::ImportOriginal) {
                Ok(())
            } else {
                Err(AccessError::NotFound)
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::access::Scope;

    fn scope(role: &str, all: bool, verticals: Vec<Uuid>) -> Scope {
        Scope {
            company_id: company(),
            role: role.to_owned(),
            all_verticals: all,
            verticals,
        }
    }

    fn company() -> Uuid {
        Uuid::from_u128(1)
    }

    fn north() -> Uuid {
        Uuid::from_u128(2)
    }

    fn south() -> Uuid {
        Uuid::from_u128(3)
    }

    fn owner() -> Uuid {
        Uuid::from_u128(4)
    }

    fn south_personal() -> DocumentMaterial {
        DocumentMaterial {
            company_id: company(),
            stored_vertical_id: None,
            staff_id: Some(Uuid::from_u128(8)),
            staff_vertical_id: Some(south()),
            staff_user_id: Some(owner()),
            asset_id: None,
            asset_vertical_id: None,
            subject_user_id: None,
            personal: true,
            salary_related: false,
            company_scope: false,
        }
    }

    fn north_vehicle() -> DocumentMaterial {
        DocumentMaterial {
            company_id: company(),
            stored_vertical_id: None,
            staff_id: None,
            staff_vertical_id: None,
            staff_user_id: None,
            asset_id: Some(Uuid::from_u128(9)),
            asset_vertical_id: Some(north()),
            subject_user_id: None,
            personal: false,
            salary_related: false,
            company_scope: false,
        }
    }

    #[test]
    fn null_vertical_follows_the_owner_or_the_asset() {
        let personal = south_personal();
        assert_eq!(placement(&personal), Placement::Vertical(Some(south())));
        let vehicle = north_vehicle();
        assert_eq!(placement(&vehicle), Placement::Vertical(Some(north())));
        let company_doc = DocumentMaterial {
            company_id: company(),
            stored_vertical_id: None,
            staff_id: None,
            staff_vertical_id: None,
            staff_user_id: None,
            asset_id: None,
            asset_vertical_id: None,
            subject_user_id: None,
            personal: false,
            salary_related: false,
            company_scope: true,
        };
        assert_eq!(placement(&company_doc), Placement::CompanyWide);
        let admin = scope("company_administrator", true, vec![]);
        let north_accountant = scope("accountant", false, vec![north()]);
        let viewer = scope("viewer", true, vec![]);
        let staff = scope("accountant", false, vec![south()]);
        assert!(can_see(&admin, Uuid::from_u128(5), &personal));
        assert!(can_see(&staff, owner(), &personal));
        assert!(!can_see(&north_accountant, Uuid::from_u128(6), &personal));
        assert!(!can_see(&viewer, Uuid::from_u128(7), &personal));
        assert!(can_see(&north_accountant, Uuid::from_u128(6), &vehicle));
        assert!(!can_see(
            &north_accountant,
            Uuid::from_u128(6),
            &company_doc
        ));
        assert!(can_see(&admin, Uuid::from_u128(5), &company_doc));
        assert!(!allows_action(
            &north_accountant,
            Uuid::from_u128(6),
            &personal,
            DocumentAction::Export
        ));
        let restricted_admin = scope("company_administrator", false, vec![north()]);
        assert!(!allows_action(
            &restricted_admin,
            Uuid::from_u128(5),
            &personal,
            DocumentAction::Review
        ));
        assert!(!allows_action(
            &restricted_admin,
            Uuid::from_u128(5),
            &personal,
            DocumentAction::Export
        ));
    }

    #[test]
    fn personal_activity_text_does_not_name_the_person_or_the_document() {
        let summary = activity_summary(true, "Passport", "Sara South", "7 days remaining");
        assert_eq!(summary, "Document renewal: 7 days remaining");
        assert!(!summary.contains("Sara"));
        assert!(!summary.contains("Passport"));
        assert_eq!(activity_label(true, "Passport"), "Document");
        let vehicle = activity_summary(false, "Motor insurance", "North Van", "7 days remaining");
        assert!(vehicle.contains("North Van"));
    }

    #[test]
    fn unknown_import_kind_is_not_treated_as_personal() {
        assert_eq!(resolved_class(None, "unknown"), FileClass::Unknown);
        assert_eq!(resolved_class(None, "invoice"), FileClass::Ordinary);
        assert_eq!(resolved_class(None, "passport"), FileClass::Personal);
        assert_eq!(
            resolved_class(Some("passport"), "unknown"),
            FileClass::Personal
        );
        assert_eq!(file_class("wps_evidence"), FileClass::Salary);
    }
}
