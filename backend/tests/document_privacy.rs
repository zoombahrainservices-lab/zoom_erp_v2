use std::sync::Arc;

use axum::body::Body;
use axum::http::{Request, StatusCode};
use http_body_util::BodyExt;
use serde_json::{Value, json};
use sqlx::PgPool;
use tower::ServiceExt;
use uuid::Uuid;
use zoom_accounting_backend::{
    ApiState, CivilDate, Config, PgProbe, VerticalGrant, api_router, create_company, create_user,
    create_vertical, grant_membership, lazy_pool, migrate, run_due_reminders_on,
};

const PASSWORD: &str = "privacy-pass-1";
const SECRET_TITLE: &str = "PASSPORT-SECRET-SOUTH";
const SECRET_TEXT: &str = "OCR-SECRET-SOUTH";
const SECRET_BYTES: &str = "FILE-SECRET-SOUTH";
const STAFF_NAME: &str = "Sara South";

#[tokio::test]
#[ignore = "requires zoom_privacy_test on 127.0.0.1:5433"]
async fn personal_document_visibility_is_one_decision() {
    let config = privacy_config(Config::from_env().expect("runtime configuration"));
    let migrator_config =
        privacy_config(Config::migrator_from_env().expect("migrator configuration"));
    let pool = lazy_pool(&migrator_config);
    let (cluster, port, database): (String, i32, String) = sqlx::query_as(
        "SELECT current_setting('cluster_name'), inet_server_port()::int, current_database()",
    )
    .fetch_one(&pool)
    .await
    .unwrap();
    assert_eq!(cluster, "zoom-erp-remediation");
    assert_eq!(port, 5433);
    assert_eq!(database, "zoom_privacy_test");
    migrate(&pool).await.unwrap();
    reset(&pool).await;

    create_company(&pool, "Privacy ACC02").await.unwrap();
    for username in users() {
        create_user(&pool, username, PASSWORD, false).await.unwrap();
    }
    create_vertical(&pool, "Privacy ACC02", "NORTH", "North")
        .await
        .unwrap();
    create_vertical(&pool, "Privacy ACC02", "SOUTH", "South")
        .await
        .unwrap();
    grant_membership(
        &pool,
        "privacy.admin",
        "Privacy ACC02",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    grant_membership(
        &pool,
        "privacy.north",
        "Privacy ACC02",
        "accountant",
        &VerticalGrant::Selected(vec!["NORTH".to_owned()]),
    )
    .await
    .unwrap();
    grant_membership(
        &pool,
        "privacy.viewer",
        "Privacy ACC02",
        "viewer",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    grant_membership(
        &pool,
        "privacy.owner",
        "Privacy ACC02",
        "accountant",
        &VerticalGrant::Selected(vec!["SOUTH".to_owned()]),
    )
    .await
    .unwrap();

    let company = company_id(&pool, "Privacy ACC02").await;
    let admin_id = user_id(&pool, "privacy.admin").await;
    let owner_id = user_id(&pool, "privacy.owner").await;
    let south = vertical_id(&pool, company, "SOUTH").await;
    let north = vertical_id(&pool, company, "NORTH").await;
    let today_text: String = sqlx::query_scalar(
        "SELECT (now() AT TIME ZONE business_timezone)::date::text FROM reference_settings",
    )
    .fetch_one(&pool)
    .await
    .unwrap();
    let today = CivilDate::parse(&today_text).unwrap();
    let expiry = today.add_days(7).iso();
    let valid_from = today.add_days(-30).iso();
    let staff = insert_staff(&pool, company, south, owner_id).await;
    let north_asset = insert_asset(&pool, company, north, "NORTH-VAN", "North Van").await;
    let _south_asset = insert_asset(&pool, company, south, "SOUTH-STORE", "South Store").await;
    let passport = insert_document(
        &pool,
        company,
        admin_id,
        "passport",
        None,
        Some(staff),
        true,
        SECRET_TITLE,
        "REF-SECRET-SOUTH",
        &expiry,
        &valid_from,
    )
    .await;
    let vehicle = insert_document(
        &pool,
        company,
        admin_id,
        "vehicle_insurance",
        Some(north_asset),
        None,
        false,
        "North cover",
        "NORTH-VAN-REG",
        &expiry,
        &valid_from,
    )
    .await;
    let attachment = insert_bytes(&pool, company, admin_id, passport).await;
    insert_reading(&pool, company, admin_id, passport).await;
    let ordinary = insert_import(
        &pool,
        company,
        admin_id,
        north,
        "expenses.xlsx",
        "xlsx",
        "a",
    )
    .await;
    let unknown = insert_import(
        &pool,
        company,
        admin_id,
        north,
        "scan-unknown.pdf",
        "pdf",
        "b",
    )
    .await;
    let sensitive = insert_import(&pool, company, admin_id, north, "scan-id.pdf", "pdf", "c").await;
    link_reading(&pool, company, "c", Some(passport), "passport").await;
    link_reading(&pool, company, "b", None, "unknown").await;
    write_import(
        &config.attachments.directory,
        company,
        ordinary.0,
        b"expenses-sheet",
    );
    write_import(
        &config.attachments.directory,
        company,
        unknown.0,
        b"unknown-sheet",
    );
    write_import(
        &config.attachments.directory,
        company,
        sensitive.0,
        b"passport-bytes",
    );
    sqlx::query(
        "INSERT INTO asset_requirement_rules (
            company_id, code, document_type_id, applies_to, nationality_class, source_note
         )
         SELECT $1, 'privacy_passport_other', id, 'staff', 'other',
                'Passport stays on the personal checklist.'
         FROM asset_document_types WHERE company_id = $1 AND code = 'passport'",
    )
    .bind(company)
    .execute(&pool)
    .await
    .unwrap();
    run_due_reminders_on(&pool, today).await.unwrap();

    let app = app(config.clone(), lazy_pool(&config));
    let admin = sign_in(&app, "privacy.admin").await;
    let north_user = sign_in(&app, "privacy.north").await;
    let viewer = sign_in(&app, "privacy.viewer").await;
    let owner = sign_in(&app, "privacy.owner").await;

    let admin_staff = call(
        &app,
        "GET",
        &format!("/companies/{company}/staff/{staff}"),
        &admin,
        None,
    )
    .await;
    assert_eq!(admin_staff.0, StatusCode::OK, "{}", admin_staff.1);
    assert!(
        checklist_has(&admin_staff.1, "passport"),
        "admin checklist: {}",
        admin_staff.1
    );
    let owner_staff = call(
        &app,
        "GET",
        &format!("/companies/{company}/staff/{staff}"),
        &owner,
        None,
    )
    .await;
    assert_eq!(owner_staff.0, StatusCode::OK, "{}", owner_staff.1);
    assert!(
        checklist_has(&owner_staff.1, "passport"),
        "owner checklist: {}",
        owner_staff.1
    );
    let north_staff = call(
        &app,
        "GET",
        &format!("/companies/{company}/staff/{staff}"),
        &north_user,
        None,
    )
    .await;
    assert_eq!(north_staff.0, StatusCode::NOT_FOUND, "{}", north_staff.1);
    assert!(!north_staff.1.contains(STAFF_NAME));
    assert!(!north_staff.1.contains(SECRET_TITLE));
    let viewer_staff = call(
        &app,
        "GET",
        &format!("/companies/{company}/staff/{staff}"),
        &viewer,
        None,
    )
    .await;
    assert_eq!(viewer_staff.0, StatusCode::OK, "{}", viewer_staff.1);
    assert!(
        !checklist_has(&viewer_staff.1, "passport"),
        "viewer checklist: {}",
        viewer_staff.1
    );
    assert!(!viewer_staff.1.contains(SECRET_TITLE));

    let admin_doc = call(
        &app,
        "GET",
        &format!("/companies/{company}/asset-documents/{passport}"),
        &admin,
        None,
    )
    .await;
    assert_eq!(admin_doc.0, StatusCode::OK, "{}", admin_doc.1);
    assert!(admin_doc.1.contains(SECRET_TITLE));
    let owner_doc = call(
        &app,
        "GET",
        &format!("/companies/{company}/asset-documents/{passport}"),
        &owner,
        None,
    )
    .await;
    assert_eq!(owner_doc.0, StatusCode::OK, "{}", owner_doc.1);
    let north_doc = call(
        &app,
        "GET",
        &format!("/companies/{company}/asset-documents/{passport}"),
        &north_user,
        None,
    )
    .await;
    assert_eq!(north_doc.0, StatusCode::NOT_FOUND, "{}", north_doc.1);
    assert!(!north_doc.1.contains(SECRET_TITLE));
    let viewer_doc = call(
        &app,
        "GET",
        &format!("/companies/{company}/asset-documents/{passport}"),
        &viewer,
        None,
    )
    .await;
    assert_eq!(viewer_doc.0, StatusCode::NOT_FOUND, "{}", viewer_doc.1);

    let north_list = call(
        &app,
        "GET",
        &format!("/companies/{company}/asset-documents?search=ref-secret"),
        &north_user,
        None,
    )
    .await;
    assert_eq!(north_list.0, StatusCode::OK, "{}", north_list.1);
    assert!(!north_list.1.contains("REF-SECRET-SOUTH"));
    assert!(!north_list.1.contains(SECRET_TITLE));
    let north_vehicle = call(
        &app,
        "GET",
        &format!("/companies/{company}/asset-documents/{vehicle}"),
        &north_user,
        None,
    )
    .await;
    assert_eq!(north_vehicle.0, StatusCode::OK, "{}", north_vehicle.1);
    assert!(north_vehicle.1.contains("NORTH-VAN-REG"));

    let north_records = call(
        &app,
        "GET",
        &format!("/companies/{company}/record-documents?view=staff&search=PASSPORT-SECRET"),
        &north_user,
        None,
    )
    .await;
    assert_eq!(north_records.0, StatusCode::OK, "{}", north_records.1);
    assert!(!north_records.1.contains(SECRET_TITLE));
    assert!(!north_records.1.contains(STAFF_NAME));
    let owner_records = call(
        &app,
        "GET",
        &format!("/companies/{company}/record-documents?view=staff&search=PASSPORT-SECRET"),
        &owner,
        None,
    )
    .await;
    assert_eq!(owner_records.0, StatusCode::OK, "{}", owner_records.1);
    assert!(
        owner_records.1.contains(SECRET_TITLE),
        "{}",
        owner_records.1
    );

    let reading = reading_id(&pool, company).await;
    let north_ocr = call(
        &app,
        "GET",
        &format!("/companies/{company}/document-readings/{reading}"),
        &north_user,
        None,
    )
    .await;
    assert_eq!(north_ocr.0, StatusCode::NOT_FOUND, "{}", north_ocr.1);
    assert!(!north_ocr.1.contains(SECRET_TEXT));
    let viewer_ocr = call(
        &app,
        "GET",
        &format!("/companies/{company}/document-readings/{reading}"),
        &viewer,
        None,
    )
    .await;
    assert_ne!(viewer_ocr.0, StatusCode::OK, "{}", viewer_ocr.1);
    assert!(!viewer_ocr.1.contains(SECRET_TEXT));
    let admin_ocr = call(
        &app,
        "GET",
        &format!("/companies/{company}/document-readings/{reading}"),
        &admin,
        None,
    )
    .await;
    assert_eq!(admin_ocr.0, StatusCode::OK, "{}", admin_ocr.1);
    assert!(admin_ocr.1.contains(SECRET_TEXT));
    let owner_ocr = call(
        &app,
        "GET",
        &format!("/companies/{company}/document-readings/{reading}"),
        &owner,
        None,
    )
    .await;
    assert_eq!(owner_ocr.0, StatusCode::OK, "{}", owner_ocr.1);
    assert!(owner_ocr.1.contains(SECRET_TEXT));

    let north_file = call(
        &app,
        "GET",
        &format!("/companies/{company}/attachments/{attachment}/content"),
        &north_user,
        None,
    )
    .await;
    assert_eq!(north_file.0, StatusCode::NOT_FOUND, "{}", north_file.1);
    assert!(!north_file.1.contains(SECRET_BYTES));
    let viewer_file = call(
        &app,
        "GET",
        &format!("/companies/{company}/attachments/{attachment}/content"),
        &viewer,
        None,
    )
    .await;
    assert_ne!(viewer_file.0, StatusCode::OK, "{}", viewer_file.1);
    assert!(!viewer_file.1.contains(SECRET_BYTES));
    let owner_file = call(
        &app,
        "GET",
        &format!("/companies/{company}/attachments/{attachment}/content"),
        &owner,
        None,
    )
    .await;
    assert_eq!(owner_file.0, StatusCode::OK, "{}", owner_file.1);
    assert!(owner_file.1.contains(SECRET_BYTES));
    let admin_file = call(
        &app,
        "GET",
        &format!("/companies/{company}/attachments/{attachment}/content"),
        &admin,
        None,
    )
    .await;
    assert_eq!(admin_file.0, StatusCode::OK, "{}", admin_file.1);
    assert!(admin_file.1.contains(SECRET_BYTES));

    let north_activities = call(
        &app,
        "GET",
        &format!("/companies/{company}/activities?assigned=all"),
        &north_user,
        None,
    )
    .await;
    assert_eq!(north_activities.0, StatusCode::OK, "{}", north_activities.1);
    assert!(
        north_activities.1.contains("North Van"),
        "{}",
        north_activities.1
    );
    assert!(
        !north_activities.1.contains(SECRET_TITLE),
        "{}",
        north_activities.1
    );
    assert!(
        !north_activities.1.contains(STAFF_NAME),
        "{}",
        north_activities.1
    );
    assert!(
        !north_activities.1.contains("Passport"),
        "{}",
        north_activities.1
    );
    let viewer_activities = call(
        &app,
        "GET",
        &format!("/companies/{company}/activities?assigned=all"),
        &viewer,
        None,
    )
    .await;
    assert_eq!(
        viewer_activities.0,
        StatusCode::OK,
        "{}",
        viewer_activities.1
    );
    assert!(!viewer_activities.1.contains(SECRET_TITLE));
    assert!(!viewer_activities.1.contains("Passport"));

    let version_before: i64 =
        sqlx::query_scalar("SELECT version FROM asset_documents WHERE id = $1")
            .bind(passport)
            .fetch_one(&pool)
            .await
            .unwrap();
    let north_review = call(
        &app,
        "POST",
        &format!("/companies/{company}/asset-documents/{passport}/review"),
        &north_user,
        Some(&json!({"decision": "confirm", "version": version_before}).to_string()),
    )
    .await;
    assert_eq!(north_review.0, StatusCode::NOT_FOUND, "{}", north_review.1);
    let version_after: i64 =
        sqlx::query_scalar("SELECT version FROM asset_documents WHERE id = $1")
            .bind(passport)
            .fetch_one(&pool)
            .await
            .unwrap();
    assert_eq!(version_before, version_after);
    let owner_review = call(
        &app,
        "POST",
        &format!("/companies/{company}/asset-documents/{passport}/review"),
        &owner,
        Some(&json!({"decision": "confirm", "version": version_before}).to_string()),
    )
    .await;
    assert_eq!(owner_review.0, StatusCode::OK, "{}", owner_review.1);
    let north_archive = call(
        &app,
        "POST",
        &format!("/companies/{company}/asset-documents/{passport}/archive"),
        &north_user,
        Some("{}"),
    )
    .await;
    assert_ne!(north_archive.0, StatusCode::OK, "{}", north_archive.1);
    let north_hold = call(
        &app,
        "POST",
        &format!("/companies/{company}/asset-documents/{passport}/hold"),
        &north_user,
        Some(&json!({"legal_hold": true}).to_string()),
    )
    .await;
    assert_ne!(north_hold.0, StatusCode::OK, "{}", north_hold.1);
    let still_open: bool = sqlx::query_scalar(
        "SELECT archived_at IS NULL AND legal_hold = false FROM asset_documents WHERE id = $1",
    )
    .bind(passport)
    .fetch_one(&pool)
    .await
    .unwrap();
    assert!(still_open);

    let north_export = call(
        &app,
        "POST",
        &format!("/companies/{company}/document-exports"),
        &north_user,
        Some(&json!({"document_ids": [passport]}).to_string()),
    )
    .await;
    assert_ne!(north_export.0, StatusCode::OK, "{}", north_export.1);
    assert!(!north_export.1.contains(SECRET_BYTES));
    let viewer_export = call(
        &app,
        "POST",
        &format!("/companies/{company}/document-exports"),
        &viewer,
        Some(&json!({"document_ids": [passport]}).to_string()),
    )
    .await;
    assert_ne!(viewer_export.0, StatusCode::OK);
    assert!(!viewer_export.1.contains(SECRET_BYTES));
    let admin_export = call(
        &app,
        "POST",
        &format!("/companies/{company}/document-exports"),
        &admin,
        Some(&json!({"document_ids": [passport]}).to_string()),
    )
    .await;
    assert_eq!(admin_export.0, StatusCode::OK, "{}", admin_export.1);
    assert!(admin_export.1.contains(SECRET_BYTES));
    assert!(!admin_export.1.contains(SECRET_TITLE));

    let admin_report = json_body(
        &call(
            &app,
            "GET",
            &format!("/companies/{company}/asset-reports"),
            &admin,
            None,
        )
        .await,
    );
    let north_report = json_body(
        &call(
            &app,
            "GET",
            &format!("/companies/{company}/asset-reports"),
            &north_user,
            None,
        )
        .await,
    );
    let viewer_report = json_body(
        &call(
            &app,
            "GET",
            &format!("/companies/{company}/asset-reports"),
            &viewer,
            None,
        )
        .await,
    );
    assert_eq!(due_soon(&admin_report), 2, "{admin_report}");
    assert_eq!(due_soon(&north_report), 1, "{north_report}");
    assert_eq!(due_soon(&viewer_report), 1, "{viewer_report}");
    assert_eq!(status_total(&admin_report), 2, "{admin_report}");
    assert_eq!(status_total(&north_report), 1, "{north_report}");
    let north_renewals = call(
        &app,
        "GET",
        &format!("/companies/{company}/asset-renewals?bucket=due_soon"),
        &north_user,
        None,
    )
    .await;
    assert_eq!(north_renewals.0, StatusCode::OK, "{}", north_renewals.1);
    assert!(!north_renewals.1.contains("passport"));
    assert!(!north_renewals.1.contains(SECRET_TITLE));
    assert!(north_renewals.1.contains("vehicle_insurance"));

    let ordinary_north = call(
        &app,
        "GET",
        &format!("/companies/{company}/imports/{}/original", ordinary.1),
        &north_user,
        None,
    )
    .await;
    assert_eq!(ordinary_north.0, StatusCode::OK, "{}", ordinary_north.1);
    assert!(ordinary_north.1.contains("expenses-sheet"));
    let unknown_north = call(
        &app,
        "GET",
        &format!("/companies/{company}/imports/{}/original", unknown.1),
        &north_user,
        None,
    )
    .await;
    assert_eq!(unknown_north.0, StatusCode::OK, "{}", unknown_north.1);
    let sensitive_north = call(
        &app,
        "GET",
        &format!("/companies/{company}/imports/{}/original", sensitive.1),
        &north_user,
        None,
    )
    .await;
    assert_eq!(
        sensitive_north.0,
        StatusCode::NOT_FOUND,
        "{}",
        sensitive_north.1
    );
    assert!(!sensitive_north.1.contains("passport-bytes"));
    let sensitive_admin = call(
        &app,
        "GET",
        &format!("/companies/{company}/imports/{}/original", sensitive.1),
        &admin,
        None,
    )
    .await;
    assert_eq!(sensitive_admin.0, StatusCode::OK, "{}", sensitive_admin.1);
    assert!(sensitive_admin.1.contains("passport-bytes"));
    let sensitive_owner = call(
        &app,
        "GET",
        &format!("/companies/{company}/imports/{}/original", sensitive.1),
        &owner,
        None,
    )
    .await;
    assert_eq!(sensitive_owner.0, StatusCode::OK, "{}", sensitive_owner.1);

    let type_id: Uuid = sqlx::query_scalar(
        "SELECT id FROM asset_document_types WHERE company_id = $1 AND code = 'passport'",
    )
    .bind(company)
    .fetch_one(&pool)
    .await
    .unwrap();
    let created = call(
        &app,
        "POST",
        &format!("/companies/{company}/asset-documents"),
        &admin,
        Some(
            &json!({
                "document_type_id": type_id,
                "staff_id": staff,
                "reference_number": "NEW-PASS",
                "expiry_date": today.add_days(400).iso(),
                "title": "Later passport"
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(created.0, StatusCode::OK, "{}", created.1);
    let created_id = serde_json::from_str::<Value>(&created.1).unwrap()["id"]
        .as_str()
        .unwrap()
        .parse::<Uuid>()
        .unwrap();
    let stored_vertical: Option<Uuid> =
        sqlx::query_scalar("SELECT vertical_id FROM asset_documents WHERE id = $1")
            .bind(created_id)
            .fetch_one(&pool)
            .await
            .unwrap();
    assert_eq!(stored_vertical, Some(south));

    reset(&pool).await;
}

fn users() -> [&'static str; 4] {
    [
        "privacy.admin",
        "privacy.north",
        "privacy.viewer",
        "privacy.owner",
    ]
}

fn privacy_config(config: Config) -> Config {
    assert_eq!(config.database.host, "127.0.0.1");
    assert_eq!(
        config.database.port, 5433,
        "refusing a database that is not on port 5433"
    );
    assert_eq!(
        config.database.name, "zoom_privacy_test",
        "refusing a database other than zoom_privacy_test"
    );
    let directory = config
        .attachments
        .directory
        .to_string_lossy()
        .to_lowercase();
    assert!(directory.contains("attachments-privacy"), "{directory}");
    assert!(!directory.contains("zoomaccounting"), "{directory}");
    config
}

fn app(config: Config, pool: PgPool) -> axum::Router {
    let probe = PgProbe::new(
        pool.clone(),
        config.query_timeout,
        config.database.password().to_owned(),
    );
    let state = ApiState::open(
        pool,
        config.auth,
        Arc::new(probe),
        &config.attachments.directory,
        config.attachments.max_bytes,
        config.attachments.upload_concurrency,
    )
    .expect("privacy attachment directory");
    api_router(state)
}

async fn reset(pool: &PgPool) {
    sqlx::query("DELETE FROM companies WHERE name = 'Privacy ACC02'")
        .execute(pool)
        .await
        .unwrap();
    sqlx::query("DELETE FROM users WHERE username LIKE 'privacy.%'")
        .execute(pool)
        .await
        .unwrap();
}

async fn sign_in(app: &axum::Router, username: &str) -> String {
    let (status, body) = call(
        app,
        "POST",
        "/login",
        "",
        Some(&json!({"username": username, "password": PASSWORD}).to_string()),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    serde_json::from_str::<Value>(&body).unwrap()["token"]
        .as_str()
        .unwrap()
        .to_owned()
}

async fn company_id(pool: &PgPool, name: &str) -> Uuid {
    sqlx::query_scalar("SELECT id FROM companies WHERE name = $1")
        .bind(name)
        .fetch_one(pool)
        .await
        .unwrap()
}

async fn user_id(pool: &PgPool, username: &str) -> Uuid {
    sqlx::query_scalar("SELECT id FROM users WHERE username = $1")
        .bind(username)
        .fetch_one(pool)
        .await
        .unwrap()
}

async fn vertical_id(pool: &PgPool, company: Uuid, code: &str) -> Uuid {
    sqlx::query_scalar("SELECT id FROM business_verticals WHERE company_id = $1 AND code = $2")
        .bind(company)
        .bind(code)
        .fetch_one(pool)
        .await
        .unwrap()
}

async fn insert_staff(pool: &PgPool, company: Uuid, vertical: Uuid, user: Uuid) -> Uuid {
    sqlx::query_scalar(
        "INSERT INTO staff_members (
            company_id, staff_number, name, status, residence_class, vertical_id, user_id
         ) VALUES ($1, 'S-SOUTH', 'Sara South', 'active', 'other', $2, $3)
         RETURNING id",
    )
    .bind(company)
    .bind(vertical)
    .bind(user)
    .fetch_one(pool)
    .await
    .unwrap()
}

async fn insert_asset(
    pool: &PgPool,
    company: Uuid,
    vertical: Uuid,
    reference: &str,
    name: &str,
) -> Uuid {
    sqlx::query_scalar(
        "INSERT INTO assets (company_id, vertical_id, category_id, reference, name)
         SELECT $1, $2, id, $3, $4
         FROM asset_categories WHERE company_id = $1 AND code = 'vehicles'
         RETURNING id",
    )
    .bind(company)
    .bind(vertical)
    .bind(reference)
    .bind(name)
    .fetch_one(pool)
    .await
    .unwrap()
}

async fn insert_document(
    pool: &PgPool,
    company: Uuid,
    reviewer: Uuid,
    code: &str,
    asset: Option<Uuid>,
    staff: Option<Uuid>,
    personal: bool,
    title: &str,
    reference: &str,
    expiry: &str,
    valid_from: &str,
) -> Uuid {
    sqlx::query_scalar(
        "INSERT INTO asset_documents (
            company_id, asset_id, staff_id, document_type_id, reference_number, title,
            personal, company_scope, vertical_id, expiry_state, expiry_date, valid_from,
            review_state, reviewed_by, reviewed_at
         )
         SELECT $1, $2, $3, id, $4, $5, $6, false, NULL, 'dated', $7::date, $8::date,
                'confirmed', $9, now()
         FROM asset_document_types WHERE company_id = $1 AND code = $10
         RETURNING asset_documents.id",
    )
    .bind(company)
    .bind(asset)
    .bind(staff)
    .bind(reference)
    .bind(title)
    .bind(personal)
    .bind(expiry)
    .bind(valid_from)
    .bind(reviewer)
    .bind(code)
    .fetch_one(pool)
    .await
    .unwrap()
}

async fn insert_bytes(pool: &PgPool, company: Uuid, actor: Uuid, document: Uuid) -> Uuid {
    let id = Uuid::new_v4();
    let bytes = SECRET_BYTES.as_bytes();
    sqlx::query(
        "INSERT INTO document_attachments (
            id, company_id, source_kind, source_id, file_name, content_type, byte_size,
            content, created_by, category, review_status, availability, storage_mode
         ) VALUES (
            $1, $2, 'asset_document', $3, 'scan.pdf', 'application/pdf', $4,
            $5, $6, 'supporting', 'not_required', 'available', 'database'
         )",
    )
    .bind(id)
    .bind(company)
    .bind(document)
    .bind(bytes.len() as i64)
    .bind(bytes)
    .bind(actor)
    .execute(pool)
    .await
    .unwrap();
    id
}

async fn insert_reading(pool: &PgPool, company: Uuid, actor: Uuid, document: Uuid) {
    sqlx::query(
        "INSERT INTO document_readings (
            company_id, checksum_sha256, detected_kind, expected_kind, file_name,
            extracted_text, draft, message, accepted, document_id, created_by
         ) VALUES (
            $1, $2, 'passport', '', 'scan.pdf', $3, '{}'::jsonb, 'draft', true, $4, $5
         )",
    )
    .bind(company)
    .bind("d".repeat(64))
    .bind(SECRET_TEXT)
    .bind(document)
    .bind(actor)
    .execute(pool)
    .await
    .unwrap();
}

async fn reading_id(pool: &PgPool, company: Uuid) -> Uuid {
    sqlx::query_scalar(
        "SELECT id FROM document_readings
         WHERE company_id = $1 AND extracted_text = $2",
    )
    .bind(company)
    .bind(SECRET_TEXT)
    .fetch_one(pool)
    .await
    .unwrap()
}

async fn insert_import(
    pool: &PgPool,
    company: Uuid,
    actor: Uuid,
    vertical: Uuid,
    name: &str,
    format: &str,
    mark: &str,
) -> (Uuid, Uuid) {
    let session: Uuid = sqlx::query_scalar(
        "INSERT INTO import_sessions (company_id, vertical_id, import_type, status, created_by)
         VALUES ($1, $2, 'expenses', 'uploaded', $3)
         RETURNING id",
    )
    .bind(company)
    .bind(vertical)
    .bind(actor)
    .fetch_one(pool)
    .await
    .unwrap();
    let file = Uuid::new_v4();
    sqlx::query(
        "INSERT INTO import_files (
            id, company_id, session_id, original_name, format, sha256, byte_size, uploaded_by
         ) VALUES ($1, $2, $3, $4, $5, $6, $7, $8)",
    )
    .bind(file)
    .bind(company)
    .bind(session)
    .bind(name)
    .bind(format)
    .bind(mark.repeat(64))
    .bind(if mark == "a" {
        14
    } else if mark == "b" {
        13
    } else {
        14
    })
    .bind(actor)
    .execute(pool)
    .await
    .unwrap();
    (file, session)
}

async fn link_reading(
    pool: &PgPool,
    company: Uuid,
    checksum_mark: &str,
    document: Option<Uuid>,
    kind: &str,
) {
    sqlx::query(
        "INSERT INTO document_readings (
            company_id, checksum_sha256, detected_kind, expected_kind, file_name,
            extracted_text, draft, message, accepted, document_id
         ) VALUES ($1, $2, $3, '', 'import.bin', '', '{}'::jsonb, 'draft', false, $4)",
    )
    .bind(company)
    .bind(checksum_mark.repeat(64))
    .bind(kind)
    .bind(document)
    .execute(pool)
    .await
    .unwrap();
}

fn write_import(root: &std::path::Path, company: Uuid, file: Uuid, bytes: &[u8]) {
    let path = root
        .join("imports")
        .join(company.to_string())
        .join(file.to_string());
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(&path, bytes).unwrap();
    assert!(
        path.to_string_lossy()
            .to_lowercase()
            .contains("attachments-privacy"),
        "{}",
        path.display()
    );
}

fn checklist_has(body: &str, document_type: &str) -> bool {
    let value: Value = serde_json::from_str(body).unwrap_or(json!({}));
    value["checklist"]
        .as_array()
        .is_some_and(|rows| rows.iter().any(|row| row["document_type"] == document_type))
}

fn json_body(response: &(StatusCode, String)) -> Value {
    assert_eq!(response.0, StatusCode::OK, "{}", response.1);
    serde_json::from_str(&response.1).unwrap()
}

fn due_soon(report: &Value) -> i64 {
    report["renewals"]["due_soon"].as_i64().unwrap_or(-1)
}

fn status_total(report: &Value) -> i64 {
    report["by_status"]
        .as_array()
        .unwrap()
        .iter()
        .map(|row| row["count"].as_i64().unwrap_or(0))
        .sum()
}

async fn call(
    app: &axum::Router,
    method: &str,
    path: &str,
    token: &str,
    body: Option<&str>,
) -> (StatusCode, String) {
    let mut request = Request::builder()
        .method(method)
        .uri(path)
        .header("content-type", "application/json");
    if !token.is_empty() {
        request = request.header("authorization", format!("Bearer {token}"));
    }
    let response = app
        .clone()
        .oneshot(
            request
                .body(Body::from(body.unwrap_or("").to_owned()))
                .unwrap(),
        )
        .await
        .unwrap();
    let status = response.status();
    let bytes = response.into_body().collect().await.unwrap().to_bytes();
    (status, String::from_utf8_lossy(&bytes).into_owned())
}
