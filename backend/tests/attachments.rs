use std::path::{Path, PathBuf};
use std::sync::Arc;

use axum::body::Body;
use axum::http::{Request, StatusCode};
use http_body_util::BodyExt;
use image::ImageEncoder;
use serde_json::{Value, json};
use sqlx::PgPool;
use tokio::sync::Semaphore;
use tower::ServiceExt;
use uuid::Uuid;
use zoom_accounting_backend::{
    ApiState, Config, ManifestEntry, PgProbe, VerticalGrant, api_router, create_company,
    create_user, create_vertical, grant_membership, lazy_pool, verify_restored_files,
};

const ADMIN_PASSWORD: &str = "Test-Attach-Admin-1";
const ACCOUNTANT_PASSWORD: &str = "Test-Attach-Accountant-1";
const VIEWER_PASSWORD: &str = "Test-Attach-Viewer-1";
const SOUTH_PASSWORD: &str = "Test-Attach-South-1";

static GATE: Semaphore = Semaphore::const_new(1);

#[tokio::test]
#[ignore]
async fn document_files_do_not_post_and_restore_matches_checksums() {
    let _permit = GATE.acquire().await.unwrap();
    let runtime = test_config();
    let migrator = migrator_pool();
    reset(&migrator).await;
    create_user(&migrator, "att.user.admin", ADMIN_PASSWORD, false)
        .await
        .unwrap();
    create_user(&migrator, "att.user.accountant", ACCOUNTANT_PASSWORD, false)
        .await
        .unwrap();
    create_user(&migrator, "att.user.viewer", VIEWER_PASSWORD, false)
        .await
        .unwrap();
    create_user(&migrator, "att.user.south", SOUTH_PASSWORD, false)
        .await
        .unwrap();
    create_company(&migrator, "Test Attachments Primary")
        .await
        .unwrap();
    create_company(&migrator, "Test Attachments Other")
        .await
        .unwrap();
    create_vertical(&migrator, "Test Attachments Primary", "NORTH", "North")
        .await
        .unwrap();
    create_vertical(&migrator, "Test Attachments Primary", "SOUTH", "South")
        .await
        .unwrap();
    grant_membership(
        &migrator,
        "att.user.admin",
        "Test Attachments Primary",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    grant_membership(
        &migrator,
        "att.user.accountant",
        "Test Attachments Primary",
        "accountant",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    grant_membership(
        &migrator,
        "att.user.viewer",
        "Test Attachments Primary",
        "viewer",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    grant_membership(
        &migrator,
        "att.user.south",
        "Test Attachments Primary",
        "accountant",
        &VerticalGrant::Selected(vec!["SOUTH".to_owned()]),
    )
    .await
    .unwrap();
    grant_membership(
        &migrator,
        "att.user.admin",
        "Test Attachments Other",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();

    let directory = std::env::temp_dir().join(format!("zoom-attachments-{}", Uuid::new_v4()));
    let (app, state) = router(&runtime, &directory, 20 * 1024 * 1024, 1);
    let admin = token(&app, "att.user.admin", ADMIN_PASSWORD).await;
    let accountant = token(&app, "att.user.accountant", ACCOUNTANT_PASSWORD).await;
    let viewer = token(&app, "att.user.viewer", VIEWER_PASSWORD).await;
    let south = token(&app, "att.user.south", SOUTH_PASSWORD).await;
    let company = company_id(&migrator, "Test Attachments Primary").await;
    let other = company_id(&migrator, "Test Attachments Other").await;
    let north: Uuid = sqlx::query_scalar(
        "SELECT id FROM business_verticals WHERE company_id = $1 AND code = 'NORTH'",
    )
    .bind(company)
    .fetch_one(&migrator)
    .await
    .unwrap();
    let today: String = sqlx::query_scalar("SELECT CURRENT_DATE::text")
        .fetch_one(&migrator)
        .await
        .unwrap();

    ok(
        &app,
        "POST",
        &format!("/companies/{company}/accounting-settings"),
        &admin,
        None,
    )
    .await;
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/fiscal-periods"),
        &admin,
        Some(
            &json!({"name": "2026", "starts_on": "2026-01-01", "ends_on": "2026-12-31"})
                .to_string(),
        ),
    )
    .await;
    let cash = account(&app, &admin, company, "1000", "Cash", "asset", "asset").await;
    let receivable = account(
        &app,
        &admin,
        company,
        "1200",
        "Accounts receivable",
        "asset",
        "asset",
    )
    .await;
    let equity = account(
        &app,
        &admin,
        company,
        "3900",
        "Opening balance equity",
        "equity",
        "equity",
    )
    .await;
    let revenue = account(&app, &admin, company, "4000", "Sales", "income", "revenue").await;
    map_control(&app, &admin, company, "accounts_receivable", &receivable).await;
    map_control(&app, &admin, company, "default_cash", &cash).await;
    map_control(&app, &admin, company, "opening_balance_equity", &equity).await;
    ok(
        &app,
        "PUT",
        &format!("/companies/{company}/document-sequences"),
        &admin,
        Some(&json!({"document_kind": "invoice", "prefix": "INV", "next_number": 1}).to_string()),
    )
    .await;
    ok(
        &app,
        "PUT",
        &format!("/companies/{company}/document-sequences"),
        &admin,
        Some(&json!({"document_kind": "receipt", "prefix": "RCT", "next_number": 1}).to_string()),
    )
    .await;
    sqlx::query(
        "INSERT INTO reference_vertical_bindings (company_id, vertical_id, official_code, explicit)
         SELECT company_id, id, CASE code WHEN 'NORTH' THEN 'EVN' ELSE 'REA' END, true
         FROM business_verticals
         WHERE company_id = $1 AND code IN ('NORTH', 'SOUTH')
         ON CONFLICT DO NOTHING",
    )
    .bind(company)
    .execute(&migrator)
    .await
    .unwrap();
    sqlx::query(
        "SELECT initialize_reference_series(verticals.company_id, NULL, verticals.id, false, types.code, 1, 'Test series start')
         FROM business_verticals verticals
         JOIN reference_document_types types ON types.legacy_kind IN ('invoice', 'receipt')
         WHERE verticals.company_id = $1 AND verticals.code IN ('NORTH', 'SOUTH')",
    )
    .bind(company)
    .execute(&migrator)
    .await
    .unwrap();
    let customer = ok(
        &app,
        "POST",
        &format!("/companies/{company}/organizations"),
        &admin,
        Some(&party("North Customer")),
    )
    .await;
    let customer_id = customer["id"].as_str().unwrap();
    let other_customer = ok(
        &app,
        "POST",
        &format!("/companies/{company}/organizations"),
        &admin,
        Some(&party("Other Customer")),
    )
    .await;
    let other_customer_id = other_customer["id"].as_str().unwrap();
    let notax = ok(
        &app,
        "POST",
        &format!("/companies/{company}/tax-codes"),
        &admin,
        Some(
            &json!({
                "code": "NOTAX",
                "name": "Out of scope test supply",
                "treatment": "out_of_scope",
                "rate": "0.000"
            })
            .to_string(),
        ),
    )
    .await;
    let draft = ok(
        &app,
        "POST",
        &format!("/companies/{company}/invoices"),
        &accountant,
        Some(&invoice_body(
            customer_id,
            &north,
            &today,
            notax["id"].as_str().unwrap(),
            &revenue,
        )),
    )
    .await;
    let invoice_id = draft["id"].as_str().unwrap().to_owned();
    let issued = ok(
        &app,
        "POST",
        &format!("/companies/{company}/invoices/{invoice_id}/issue"),
        &accountant,
        Some(&json!({"version": draft["version"], "idempotency_key": "att-issue-001"}).to_string()),
    )
    .await;
    assert_eq!(issued["total"], "100.000");
    assert_eq!(issued["outstanding"], "100.000");
    let journals_after_issue = posted_journals(&migrator, company).await;
    assert_eq!(journals_after_issue, 1);

    let list = format!("/companies/{company}/documents/customer-invoices/{invoice_id}/attachments");
    for (name, kind, bytes) in [
        ("..\\proof.pdf", "application/pdf", pdf()),
        ("proof.pdf:zone", "application/pdf", pdf()),
        ("proof.pdf", "application/pdf", Vec::new()),
        (
            "proof.pdf",
            "application/pdf",
            b"%PDF-1.4\nno trailer".to_vec(),
        ),
        ("proof.pdf", "application/pdf", b"MZ fake pdf".to_vec()),
        ("proof.exe", "application/pdf", pdf()),
        ("proof.pdf", "image/png", pdf()),
    ] {
        let rejected = upload(
            &app,
            &accountant,
            &list,
            name,
            kind,
            "payment_proof",
            &bytes,
        )
        .await;
        assert_ne!(rejected.0, StatusCode::OK, "{name} {}", rejected.1);
    }
    assert_eq!(attachment_count(&migrator, company).await, 0);
    assert_eq!(part_count(&directory), 0);
    assert!(final_files(&directory).is_empty());

    let limited_dir = std::env::temp_dir().join(format!("zoom-attachments-{}", Uuid::new_v4()));
    let (limited, _) = router(&runtime, &limited_dir, 32, 1);
    let too_big = upload(
        &limited,
        &accountant,
        &list,
        "proof.pdf",
        "application/pdf",
        "payment_proof",
        &pdf(),
    )
    .await;
    assert_eq!(too_big.0, StatusCode::UNPROCESSABLE_ENTITY, "{}", too_big.1);
    assert!(too_big.1.contains("attachment_size"), "{}", too_big.1);
    assert_eq!(attachment_count(&migrator, company).await, 0);
    let _ = std::fs::remove_dir_all(&limited_dir);

    let png_bytes = png(&[255, 0, 0, 255]);
    let jpeg_bytes = jpeg();
    let pdf_bytes = pdf();
    let saved_pdf = upload_ok(
        &app,
        &accountant,
        &list,
        "proof.pdf",
        "application/pdf",
        "payment_proof",
        &pdf_bytes,
    )
    .await;
    assert_eq!(saved_pdf["duplicate"], false);
    assert!(!saved_pdf.to_string().contains("storage_key"));
    assert!(
        !saved_pdf
            .to_string()
            .contains(&directory.display().to_string())
    );
    let proof_id = saved_pdf["attachment"]["id"].as_str().unwrap().to_owned();
    let again = upload_ok(
        &app,
        &accountant,
        &list,
        "proof.pdf",
        "application/pdf",
        "payment_proof",
        &pdf_bytes,
    )
    .await;
    assert_eq!(again["duplicate"], true);
    assert_eq!(again["attachment"]["id"], proof_id);
    let saved_png = upload_ok(
        &app,
        &accountant,
        &list,
        "scan.png",
        "image/png",
        "supporting",
        &png_bytes,
    )
    .await;
    let png_id = saved_png["attachment"]["id"].as_str().unwrap().to_owned();
    upload_ok(
        &app,
        &accountant,
        &list,
        "scan.jpg",
        "image/jpeg",
        "other",
        &jpeg_bytes,
    )
    .await;
    assert_eq!(attachment_count(&migrator, company).await, 3);
    let downloaded = bytes(
        &app,
        "GET",
        &format!("/companies/{company}/attachments/{proof_id}/content"),
        &accountant,
    )
    .await;
    assert_eq!(downloaded.0, StatusCode::OK);
    assert_eq!(downloaded.1, pdf_bytes);
    let png_download = bytes(
        &app,
        "GET",
        &format!("/companies/{company}/attachments/{png_id}/content"),
        &viewer,
    )
    .await;
    assert_eq!(png_download.0, StatusCode::OK);
    assert_eq!(png_download.1, png_bytes);

    let viewer_upload = upload(
        &app,
        &viewer,
        &list,
        "proof.pdf",
        "application/pdf",
        "payment_proof",
        &pdf_bytes,
    )
    .await;
    assert_eq!(
        viewer_upload.0,
        StatusCode::FORBIDDEN,
        "{}",
        viewer_upload.1
    );
    let viewer_review = call(
        &app,
        "POST",
        &format!("/companies/{company}/attachments/{proof_id}/review"),
        Some(&viewer),
        Some(&json!({"decision": "reviewed", "note": "seen"}).to_string()),
    )
    .await;
    assert_eq!(
        viewer_review.0,
        StatusCode::FORBIDDEN,
        "{}",
        viewer_review.1
    );
    let viewer_archive = call(
        &app,
        "POST",
        &format!("/companies/{company}/attachments/{proof_id}/archive"),
        Some(&viewer),
        None,
    )
    .await;
    assert_eq!(
        viewer_archive.0,
        StatusCode::FORBIDDEN,
        "{}",
        viewer_archive.1
    );
    let outsider = bytes(
        &app,
        "GET",
        &format!("/companies/{other}/attachments/{proof_id}/content"),
        &admin,
    )
    .await;
    assert_eq!(outsider.0, StatusCode::NOT_FOUND);
    assert!(
        !outsider
            .1
            .windows(pdf_bytes.len())
            .any(|window| window == pdf_bytes)
    );
    let hidden = call(&app, "GET", &list, Some(&south), None).await;
    assert_eq!(hidden.0, StatusCode::NOT_FOUND, "{}", hidden.1);
    let hidden_upload = upload(
        &app,
        &south,
        &list,
        "proof.pdf",
        "application/pdf",
        "payment_proof",
        &pdf_bytes,
    )
    .await;
    assert_eq!(
        hidden_upload.0,
        StatusCode::NOT_FOUND,
        "{}",
        hidden_upload.1
    );

    let reviewed = ok(
        &app,
        "POST",
        &format!("/companies/{company}/attachments/{proof_id}/review"),
        &accountant,
        Some(&json!({"decision": "reviewed", "note": "Evidence checked."}).to_string()),
    )
    .await;
    assert_eq!(reviewed["review_status"], "reviewed");
    assert_eq!(
        posted_journals(&migrator, company).await,
        journals_after_issue
    );
    let unchanged = invoice(&app, &accountant, company, &invoice_id).await;
    assert_eq!(unchanged["total"], "100.000");
    assert_eq!(unchanged["outstanding"], "100.000");

    let wrong = ok(
        &app,
        "POST",
        &format!("/companies/{company}/receipts"),
        &accountant,
        Some(&receipt(
            other_customer_id,
            &north,
            &today,
            &cash,
            "10.000",
            "att-other-010",
            vec![],
        )),
    )
    .await;
    let wrong_link = call(
        &app,
        "POST",
        &format!("/companies/{company}/attachments/{proof_id}/link"),
        Some(&accountant),
        Some(&json!({"receipt_id": wrong["id"].as_str().unwrap()}).to_string()),
    )
    .await;
    assert_eq!(
        wrong_link.0,
        StatusCode::UNPROCESSABLE_ENTITY,
        "{}",
        wrong_link.1
    );
    assert_eq!(
        posted_journals(&migrator, company).await,
        journals_after_issue + 1
    );

    let posted = ok(
        &app,
        "POST",
        &format!("/companies/{company}/receipts"),
        &accountant,
        Some(&receipt(
            customer_id,
            &north,
            &today,
            &cash,
            "40.000",
            "att-receipt-040",
            vec![(&invoice_id, "40.000")],
        )),
    )
    .await;
    let journals_after_receipt = posted_journals(&migrator, company).await;
    assert_eq!(journals_after_receipt, journals_after_issue + 2);
    let linked = ok(
        &app,
        "POST",
        &format!("/companies/{company}/attachments/{proof_id}/link"),
        &accountant,
        Some(&json!({"receipt_id": posted["id"].as_str().unwrap()}).to_string()),
    )
    .await;
    assert_eq!(linked["linked_receipt_id"], posted["id"]);
    assert_eq!(
        posted_journals(&migrator, company).await,
        journals_after_receipt
    );
    assert_eq!(
        receipt_count(&migrator, company, "att-receipt-040").await,
        1
    );
    let after_link = invoice(&app, &accountant, company, &invoice_id).await;
    assert_eq!(after_link["outstanding"], "60.000");
    assert_eq!(after_link["total"], "100.000");
    let receipt_view = call(
        &app,
        "GET",
        &format!(
            "/companies/{company}/documents/customer-receipts/{}/attachments",
            posted["id"].as_str().unwrap()
        ),
        Some(&accountant),
        None,
    )
    .await;
    assert_eq!(receipt_view.0, StatusCode::OK, "{}", receipt_view.1);
    assert!(receipt_view.1.contains(&proof_id));
    assert_eq!(attachment_count(&migrator, company).await, 3);

    let blocked = call(
        &app,
        "POST",
        &format!("/companies/{company}/attachments/{proof_id}/record-payment"),
        Some(&accountant),
        Some(
            &json!({
                "idempotency_key": "att-proof-pay-060",
                "receipt_date": today,
                "cash_account_id": cash,
                "amount": "60.000",
                "reference": "att-proof-pay",
                "description": "Payment recorded from proof",
                "organization_id": customer_id,
                "allocations": [{"invoice_id": invoice_id, "amount": "60.000"}]
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(blocked.0, StatusCode::CONFLICT, "{}", blocked.1);
    assert_eq!(
        posted_journals(&migrator, company).await,
        journals_after_receipt
    );
    let still_open = invoice(&app, &accountant, company, &invoice_id).await;
    assert_eq!(still_open["outstanding"], "60.000");
    assert_eq!(still_open["total"], "100.000");

    let second_draft = ok(
        &app,
        "POST",
        &format!("/companies/{company}/invoices"),
        &accountant,
        Some(&invoice_body(
            customer_id,
            &north,
            &today,
            notax["id"].as_str().unwrap(),
            &revenue,
        )),
    )
    .await;
    let second_id = second_draft["id"].as_str().unwrap().to_owned();
    ok(
        &app,
        "POST",
        &format!("/companies/{company}/invoices/{second_id}/issue"),
        &accountant,
        Some(
            &json!({"version": second_draft["version"], "idempotency_key": "att-issue-002"})
                .to_string(),
        ),
    )
    .await;
    let second_list =
        format!("/companies/{company}/documents/customer-invoices/{second_id}/attachments");
    let second_proof = upload_ok(
        &app,
        &accountant,
        &second_list,
        "second.pdf",
        "application/pdf",
        "payment_proof",
        &pdf_bytes,
    )
    .await;
    let journals_before_payment = posted_journals(&migrator, company).await;
    let paid = ok(
        &app,
        "POST",
        &format!(
            "/companies/{company}/attachments/{}/record-payment",
            second_proof["attachment"]["id"].as_str().unwrap()
        ),
        &accountant,
        Some(
            &json!({
                "idempotency_key": "att-proof-pay-100",
                "receipt_date": today,
                "cash_account_id": cash,
                "amount": "100.000",
                "reference": "att-proof-pay",
                "description": "Payment recorded from proof",
                "organization_id": customer_id,
                "allocations": [{"invoice_id": second_id, "amount": "100.000"}]
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(
        posted_journals(&migrator, company).await,
        journals_before_payment + 1
    );
    let settled = invoice(&app, &accountant, company, &second_id).await;
    assert_eq!(settled["outstanding"], "0.000");
    assert_eq!(settled["total"], "100.000");
    assert_eq!(still_open["total"], "100.000");
    let repeat = ok(
        &app,
        "POST",
        &format!(
            "/companies/{company}/attachments/{}/record-payment",
            second_proof["attachment"]["id"].as_str().unwrap()
        ),
        &accountant,
        Some(
            &json!({
                "idempotency_key": "att-proof-pay-100",
                "receipt_date": today,
                "cash_account_id": cash,
                "amount": "100.000",
                "reference": "att-proof-pay",
                "description": "Payment recorded from proof",
                "organization_id": customer_id,
                "allocations": [{"invoice_id": second_id, "amount": "100.000"}]
            })
            .to_string(),
        ),
    )
    .await;
    assert_eq!(repeat["receipt"]["id"], paid["receipt"]["id"]);
    assert_eq!(
        posted_journals(&migrator, company).await,
        journals_before_payment + 1
    );
    assert_eq!(receipt_count(&migrator, company, "att-proof-pay").await, 1);

    let accountant_archive = call(
        &app,
        "POST",
        &format!("/companies/{company}/attachments/{png_id}/archive"),
        Some(&accountant),
        None,
    )
    .await;
    assert_eq!(
        accountant_archive.0,
        StatusCode::FORBIDDEN,
        "{}",
        accountant_archive.1
    );
    let replacement = png(&[0, 255, 0, 255]);
    let replaced = upload_ok(
        &app,
        &admin,
        &format!("/companies/{company}/attachments/{png_id}/replacement"),
        "replacement.png",
        "image/png",
        "supporting",
        &replacement,
    )
    .await;
    let replacement_id = replaced["attachment"]["id"].as_str().unwrap();
    let rows = ok(&app, "GET", &list, &admin, None).await;
    let old = rows["attachments"]
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["id"] == png_id)
        .unwrap();
    assert_eq!(old["availability"], "superseded");
    assert_eq!(old["replaced_by"], replacement_id);
    let old_bytes = bytes(
        &app,
        "GET",
        &format!("/companies/{company}/attachments/{png_id}/content"),
        &admin,
    )
    .await;
    assert_eq!(old_bytes.1, png_bytes);
    let archived = ok(
        &app,
        "POST",
        &format!("/companies/{company}/attachments/{replacement_id}/archive"),
        &admin,
        None,
    )
    .await;
    assert_eq!(archived["availability"], "archived");
    let archived_bytes = bytes(
        &app,
        "GET",
        &format!("/companies/{company}/attachments/{replacement_id}/content"),
        &viewer,
    )
    .await;
    assert_eq!(archived_bytes.0, StatusCode::OK);
    assert_eq!(archived_bytes.1, replacement);

    let second_rows = ok(&app, "GET", &second_list, &admin, None).await;
    let mut entries = manifest(&rows, company);
    entries.extend(manifest(&second_rows, company));
    let restored = std::env::temp_dir().join(format!("zoom-attachments-{}", Uuid::new_v4()));
    copy_dir(&directory, &restored);
    assert!(verify_restored_files(&restored, &entries).is_empty());
    let sample = restored
        .join("files")
        .join(company.to_string())
        .join(&proof_id);
    let mut tampered = std::fs::read(&sample).unwrap();
    tampered[0] ^= 0xff;
    std::fs::write(&sample, &tampered).unwrap();
    let checksum_problems = verify_restored_files(&restored, &entries);
    assert!(
        checksum_problems
            .iter()
            .any(|problem| problem.starts_with("checksum")),
        "{checksum_problems:?}"
    );
    std::fs::remove_file(&sample).unwrap();
    let missing = verify_restored_files(&restored, &entries);
    assert!(
        missing.iter().any(|problem| problem.starts_with("missing")),
        "{missing:?}"
    );
    assert!(
        directory
            .join("files")
            .join(company.to_string())
            .join(&proof_id)
            .is_file()
    );
    let _ = std::fs::remove_dir_all(&restored);

    let _upload_permit = state.uploads.clone().try_acquire_owned().unwrap();
    let busy = upload(
        &app,
        &accountant,
        &list,
        "proof.pdf",
        "application/pdf",
        "payment_proof",
        &pdf_bytes,
    )
    .await;
    assert_eq!(busy.0, StatusCode::TOO_MANY_REQUESTS, "{}", busy.1);
    drop(_upload_permit);
    let mut preview_permits = Vec::new();
    for _ in 0..4 {
        preview_permits.push(state.previews.clone().try_acquire_owned().unwrap());
    }
    let preview_busy = bytes(
        &app,
        "GET",
        &format!("/companies/{company}/attachments/{proof_id}/content"),
        &accountant,
    )
    .await;
    assert_eq!(preview_busy.0, StatusCode::TOO_MANY_REQUESTS);
    drop(preview_permits);
    let _ = std::fs::remove_dir_all(&directory);
}

fn manifest(rows: &Value, company: Uuid) -> Vec<ManifestEntry> {
    rows["attachments"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|row| row["storage_mode"] == "filesystem" && row["checksum_sha256"].is_string())
        .map(|row| {
            let id = Uuid::parse_str(row["id"].as_str().unwrap()).unwrap();
            ManifestEntry {
                id,
                company_id: company,
                checksum_sha256: row["checksum_sha256"].as_str().unwrap().to_owned(),
                byte_size: row["byte_size"].as_i64().unwrap() as u64,
                storage_key: format!("{company}/{id}"),
            }
        })
        .collect()
}

#[tokio::test]
#[ignore]
async fn local_reading_rejects_a_cv_as_cpr_and_reminds_on_a_permit() {
    let _permit = GATE.acquire().await.unwrap();
    let runtime = test_config();
    let migrator = migrator_pool();
    reset(&migrator).await;
    create_user(&migrator, "att.user.admin", ADMIN_PASSWORD, false)
        .await
        .unwrap();
    create_user(&migrator, "att.user.viewer", VIEWER_PASSWORD, false)
        .await
        .unwrap();
    create_company(&migrator, "Test Attachments Read")
        .await
        .unwrap();
    grant_membership(
        &migrator,
        "att.user.admin",
        "Test Attachments Read",
        "company_administrator",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    grant_membership(
        &migrator,
        "att.user.viewer",
        "Test Attachments Read",
        "viewer",
        &VerticalGrant::All,
    )
    .await
    .unwrap();
    let directory = std::env::temp_dir().join(format!("zoom-readings-{}", Uuid::new_v4()));
    let (app, _state) = router(&runtime, &directory, 20 * 1024 * 1024, 1);
    let admin = token(&app, "att.user.admin", ADMIN_PASSWORD).await;
    let viewer = token(&app, "att.user.viewer", VIEWER_PASSWORD).await;
    let company = company_id(&migrator, "Test Attachments Read").await;
    let journals_before: i64 = sqlx::query_scalar(
        "SELECT COUNT(*)::bigint FROM journals WHERE company_id = $1 AND state = 'posted'",
    )
    .bind(company)
    .fetch_one(&migrator)
    .await
    .unwrap();
    let staff = json_ok(
        &app,
        "POST",
        &format!("/companies/{company}/staff"),
        &admin,
        &json!({
            "staff_number": "E-14",
            "name": "Hassan Yusuf",
            "status": "active",
            "residence_class": "other",
            "residence_basis": "sponsored"
        })
        .to_string(),
    )
    .await;
    assert_eq!(staff["identity_confirmed"], false);
    let staff_id = staff["id"].as_str().unwrap();
    sqlx::query(
        "INSERT INTO asset_requirement_rules (
            company_id, code, document_type_id, applies_to, nationality_class, source_note
         )
         SELECT $1, 'staff_cpr_other', id, 'staff', 'other', 'CPR stays required until a CPR card is saved.'
         FROM asset_document_types
         WHERE company_id = $1 AND code = 'cpr'",
    )
    .bind(company)
    .execute(&migrator)
    .await
    .unwrap();
    let cv = text_pdf("Curriculum Vitae\nName: Sara Ali\nWork experience\nEducation\n");
    let wrong = read_upload(&app, &admin, company, "cv.pdf", "cpr", &cv).await;
    assert_eq!(wrong["reading"]["accepted"], false);
    assert_eq!(wrong["reading"]["kind"], "cv");
    assert_eq!(wrong["reading"]["activates_staff"], false);
    assert_eq!(wrong["reading"]["confirms_identity"], false);
    assert_eq!(
        wrong["reading"]["message"],
        "This looks like a CV. Save it under CV, or choose the employee’s CPR card."
    );
    let staff_after = json_ok(
        &app,
        "GET",
        &format!("/companies/{company}/staff/{staff_id}"),
        &admin,
        "",
    )
    .await;
    assert_eq!(staff_after["identity_confirmed"], false);
    assert_eq!(staff_after["status"], "active");
    let cpr = staff_after["checklist"]
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["document_type"] == "cpr")
        .unwrap();
    assert_eq!(cpr["state"], "missing");
    let denied_identity = call(
        &app,
        "POST",
        &format!("/companies/{company}/staff/{staff_id}/confirm-identity"),
        Some(&admin),
        Some("{}"),
    )
    .await;
    assert_eq!(
        denied_identity.0,
        StatusCode::UNPROCESSABLE_ENTITY,
        "{}",
        denied_identity.1
    );
    let reading_id = wrong["reading"]["id"].as_str().unwrap();
    let hidden = call(
        &app,
        "GET",
        &format!("/companies/{company}/document-readings/{reading_id}"),
        Some(&viewer),
        None,
    )
    .await;
    assert_eq!(hidden.0, StatusCode::FORBIDDEN, "{}", hidden.1);
    let visible = json_ok(
        &app,
        "GET",
        &format!("/companies/{company}/document-readings/{reading_id}"),
        &admin,
        "",
    )
    .await;
    assert!(
        visible["text"]
            .as_str()
            .unwrap()
            .contains("Curriculum Vitae")
    );
    let corrected = json_ok(
        &app,
        "POST",
        &format!("/companies/{company}/document-readings/{reading_id}"),
        &admin,
        &json!({"kind": "cv"}).to_string(),
    )
    .await;
    assert_eq!(corrected["corrected_kind"], "cv");
    let duplicate = read_upload(&app, &admin, company, "cv-again.pdf", "cpr", &cv).await;
    assert_eq!(duplicate["reading"]["accepted"], false);
    assert!(
        duplicate["reading"]["message"]
            .as_str()
            .unwrap()
            .contains("cv.pdf")
    );
    let expiry: String = sqlx::query_scalar("SELECT (CURRENT_DATE + 60)::text")
        .fetch_one(&migrator)
        .await
        .unwrap();
    let permit = text_pdf(&format!(
        "Residence Permit\nName: HASSAN YUSUF\nRP No: 001234567\nBranch: Manama\nDate of issue: 2024-01-14\nExpiry date: {expiry}\n"
    ));
    let read = read_upload(&app, &admin, company, "rp.pdf", "residence_permit", &permit).await;
    assert_eq!(read["reading"]["accepted"], true);
    assert_eq!(read["reading"]["kind"], "residence_permit");
    assert_eq!(read["reading"]["activates_staff"], false);
    let fields = read["reading"]["fields"].as_array().unwrap();
    let number = fields
        .iter()
        .find(|field| field["field"] == "document_number")
        .unwrap();
    assert_eq!(number["value"], "001234567");
    let expiry_field = fields
        .iter()
        .find(|field| field["field"] == "expiry_date")
        .unwrap();
    assert_eq!(expiry_field["value"], expiry);
    let type_id: Uuid = sqlx::query_scalar(
        "SELECT id FROM asset_document_types WHERE company_id = $1 AND code = 'residence_permit'",
    )
    .bind(company)
    .fetch_one(&migrator)
    .await
    .unwrap();
    let saved = json_ok(
        &app,
        "POST",
        &format!("/companies/{company}/asset-documents"),
        &admin,
        &json!({
            "staff_id": staff_id,
            "document_type_id": type_id,
            "reference_number": number["value"],
            "issuer_name": "Manama",
            "title": "HASSAN YUSUF",
            "issue_date": "2024-01-14",
            "expiry_date": expiry,
            "expiry_state": "dated"
        })
        .to_string(),
    )
    .await;
    let document_id = saved["id"].as_str().unwrap();
    json_ok(
        &app,
        "POST",
        &format!("/companies/{company}/asset-documents/{document_id}/review"),
        &admin,
        &json!({"decision": "confirm", "version": 1}).to_string(),
    )
    .await;
    json_ok(
        &app,
        "POST",
        &format!("/companies/{company}/asset-reminders/run"),
        &admin,
        "",
    )
    .await;
    let reminders: i64 = sqlx::query_scalar(
        "SELECT COUNT(*)::bigint FROM asset_notifications
         WHERE company_id = $1 AND document_id = $2 AND kind = 'expiry'",
    )
    .bind(company)
    .bind(Uuid::parse_str(document_id).unwrap())
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert!(reminders >= 1, "expiry reminder was not scheduled");
    let scan = read_image(
        &app,
        &admin,
        company,
        "rp-scan.png",
        "residence_permit",
        &scanned_permit(&expiry),
    )
    .await;
    assert_eq!(scan["reading"]["accepted"], true);
    assert_eq!(scan["reading"]["kind"], "residence_permit");
    assert!(
        scan["reading"]["model_status"]
            .as_str()
            .unwrap()
            .contains("local model was not used")
    );
    let scan_fields = scan["reading"]["fields"].as_array().unwrap();
    let scan_number = scan_fields
        .iter()
        .find(|field| field["field"] == "document_number")
        .unwrap();
    assert_eq!(scan_number["value"], "001234567");
    let scan_expiry = scan_fields
        .iter()
        .find(|field| field["field"] == "expiry_date")
        .unwrap();
    assert_eq!(scan_expiry["value"], expiry);
    let scanned = json_ok(
        &app,
        "POST",
        &format!("/companies/{company}/asset-documents"),
        &admin,
        &json!({
            "staff_id": staff_id,
            "document_type_id": type_id,
            "reference_number": scan_number["value"],
            "issuer_name": "Manama",
            "title": "HASSAN YUSUF",
            "issue_date": "2024-01-15",
            "expiry_date": expiry,
            "expiry_state": "dated"
        })
        .to_string(),
    )
    .await;
    let scanned_id = scanned["id"].as_str().unwrap();
    json_ok(
        &app,
        "POST",
        &format!("/companies/{company}/asset-documents/{scanned_id}/review"),
        &admin,
        &json!({"decision": "confirm", "version": 1}).to_string(),
    )
    .await;
    json_ok(
        &app,
        "POST",
        &format!("/companies/{company}/asset-reminders/run"),
        &admin,
        "",
    )
    .await;
    let scanned_reminders: i64 = sqlx::query_scalar(
        "SELECT COUNT(*)::bigint FROM asset_notifications
         WHERE company_id = $1 AND document_id = $2 AND kind = 'expiry'",
    )
    .bind(company)
    .bind(Uuid::parse_str(scanned_id).unwrap())
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert!(
        scanned_reminders >= 1,
        "scanned permit reminder was not scheduled"
    );
    let journals_after: i64 = sqlx::query_scalar(
        "SELECT COUNT(*)::bigint FROM journals WHERE company_id = $1 AND state = 'posted'",
    )
    .bind(company)
    .fetch_one(&migrator)
    .await
    .unwrap();
    assert_eq!(journals_after, journals_before);
}

fn scanned_permit(expiry_iso: &str) -> Vec<u8> {
    let png = std::env::temp_dir().join(format!("zoom-rp-{}.png", Uuid::new_v4()));
    let script = png.with_extension("ps1");
    let png_path = png.display().to_string().replace('\'', "''");
    let body = format!(
        "$ErrorActionPreference = 'Stop'\nAdd-Type -AssemblyName System.Drawing\n$bmp = New-Object System.Drawing.Bitmap 1600, 1000\n$g = [System.Drawing.Graphics]::FromImage($bmp)\n$g.Clear([System.Drawing.Color]::White)\n$g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAlias\n$font = New-Object System.Drawing.Font 'Arial', 48\n$text = @'\nResidence Permit\nName: HASSAN YUSUF\nRP No: 001234567\nBranch: Manama\nDate of issue: 2024-01-15\nExpiry date: {expiry_iso}\n'@\n$g.DrawString($text, $font, [System.Drawing.Brushes]::Black, 60, 50)\n$bmp.Save('{png_path}', [System.Drawing.Imaging.ImageFormat]::Png)\n$g.Dispose()\n$bmp.Dispose()\n"
    );
    std::fs::write(&script, &body).unwrap();
    let status = std::process::Command::new("powershell")
        .args(["-NoProfile", "-ExecutionPolicy", "Bypass", "-File"])
        .arg(&script)
        .status()
        .expect("PowerShell should render the scanned permit");
    assert!(status.success(), "the scanned permit image was not created");
    let bytes = std::fs::read(&png).unwrap();
    let _ = std::fs::remove_file(&png);
    let _ = std::fs::remove_file(&script);
    bytes
}

fn text_pdf(text: &str) -> Vec<u8> {
    let lines = text
        .lines()
        .map(|line| format!("({line}) Tj\n"))
        .collect::<String>();
    let stream = format!("BT\n{lines}ET\n");
    let page = format!(
        "%PDF-1.4\n1 0 obj<< /Type /Catalog /Pages 2 0 R >>endobj\n2 0 obj<< /Type /Pages /Kids [3 0 R] /Count 1 >>endobj\n3 0 obj<< /Type /Page /Parent 2 0 R /Contents 4 0 R >>endobj\n4 0 obj<< /Length {} >>stream\n{stream}endstream\nendobj\ntrailer<< /Root 1 0 R >>\n%%EOF",
        stream.len()
    );
    page.into_bytes()
}

async fn read_image(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    file_name: &str,
    expected_kind: &str,
    file: &[u8],
) -> Value {
    read_file(
        app,
        token,
        company,
        file_name,
        "image/png",
        expected_kind,
        file,
    )
    .await
}

async fn read_upload(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    file_name: &str,
    expected_kind: &str,
    file: &[u8],
) -> Value {
    read_file(
        app,
        token,
        company,
        file_name,
        "application/pdf",
        expected_kind,
        file,
    )
    .await
}

async fn read_file(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    file_name: &str,
    content_type: &str,
    expected_kind: &str,
    file: &[u8],
) -> Value {
    let boundary = "ZoomReadingBoundary7f3a";
    let mut body = format!(
        "--{boundary}\r\nContent-Disposition: form-data; name=\"expected_kind\"\r\n\r\n{expected_kind}\r\n--{boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"{file_name}\"\r\nContent-Type: {content_type}\r\n\r\n"
    )
    .into_bytes();
    body.extend(file);
    body.extend(format!("\r\n--{boundary}--\r\n").into_bytes());
    let response = app
        .clone()
        .oneshot(
            Request::builder()
                .method("POST")
                .uri(format!("/companies/{company}/asset-documents/suggest-file"))
                .header("authorization", format!("Bearer {token}"))
                .header(
                    "content-type",
                    format!("multipart/form-data; boundary={boundary}"),
                )
                .body(Body::from(body))
                .unwrap(),
        )
        .await
        .unwrap();
    let status = response.status();
    let bytes = response.into_body().collect().await.unwrap().to_bytes();
    let text = String::from_utf8_lossy(&bytes);
    assert_eq!(status, StatusCode::OK, "{text}");
    serde_json::from_str(&text).unwrap()
}

async fn json_ok(app: &axum::Router, method: &str, uri: &str, token: &str, body: &str) -> Value {
    let (status, response) = call(app, method, uri, Some(token), Some(body)).await;
    assert_eq!(status, StatusCode::OK, "{uri} {response}");
    serde_json::from_str(&response).unwrap()
}

fn pdf() -> Vec<u8> {
    b"%PDF-1.4\n1 0 obj<</Type/Catalog>>endobj\ntrailer<</Root 1 0 R>>\n%%EOF".to_vec()
}

fn png(pixel: &[u8]) -> Vec<u8> {
    let mut bytes = Vec::new();
    image::codecs::png::PngEncoder::new(&mut bytes)
        .write_image(pixel, 1, 1, image::ExtendedColorType::Rgba8)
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

fn form(file_name: &str, content_type: &str, category: &str, bytes: &[u8]) -> (String, Vec<u8>) {
    let boundary = "ZoomAttachmentBoundary7f3a";
    let mut body = format!(
        "--{boundary}\r\nContent-Disposition: form-data; name=\"category\"\r\n\r\n{category}\r\n--{boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"{file_name}\"\r\nContent-Type: {content_type}\r\n\r\n"
    )
    .into_bytes();
    body.extend(bytes);
    body.extend(format!("\r\n--{boundary}--\r\n").into_bytes());
    (format!("multipart/form-data; boundary={boundary}"), body)
}

async fn upload(
    app: &axum::Router,
    token: &str,
    uri: &str,
    file_name: &str,
    content_type: &str,
    category: &str,
    file: &[u8],
) -> (StatusCode, String) {
    let (kind, body) = form(file_name, content_type, category, file);
    let response = app
        .clone()
        .oneshot(
            Request::builder()
                .method("POST")
                .uri(uri)
                .header("authorization", format!("Bearer {token}"))
                .header("content-type", kind)
                .body(Body::from(body))
                .unwrap(),
        )
        .await
        .unwrap();
    let status = response.status();
    let bytes = response.into_body().collect().await.unwrap().to_bytes();
    (status, String::from_utf8_lossy(&bytes).into_owned())
}

async fn upload_ok(
    app: &axum::Router,
    token: &str,
    uri: &str,
    file_name: &str,
    content_type: &str,
    category: &str,
    file: &[u8],
) -> Value {
    let (status, body) = upload(app, token, uri, file_name, content_type, category, file).await;
    assert_eq!(status, StatusCode::OK, "{uri} {body}");
    serde_json::from_str(&body).unwrap()
}

fn part_count(directory: &Path) -> usize {
    let staging = directory.join("staging");
    if !staging.is_dir() {
        return 0;
    }
    std::fs::read_dir(staging)
        .unwrap()
        .filter(|entry| {
            entry
                .as_ref()
                .ok()
                .is_some_and(|entry| entry.path().extension().is_some_and(|ext| ext == "part"))
        })
        .count()
}

fn final_files(directory: &Path) -> Vec<PathBuf> {
    let root = directory.join("files");
    let mut found = Vec::new();
    if !root.is_dir() {
        return found;
    }
    for company in std::fs::read_dir(root).unwrap().flatten() {
        if company.path().is_dir() {
            for file in std::fs::read_dir(company.path()).unwrap().flatten() {
                found.push(file.path());
            }
        }
    }
    found
}

fn copy_dir(from: &Path, to: &Path) {
    std::fs::create_dir_all(to).unwrap();
    for entry in std::fs::read_dir(from).unwrap().flatten() {
        let dest = to.join(entry.file_name());
        if entry.file_type().unwrap().is_dir() {
            copy_dir(&entry.path(), &dest);
        } else {
            std::fs::copy(entry.path(), dest).unwrap();
        }
    }
}

fn invoice_body(
    customer_id: &str,
    vertical_id: &Uuid,
    date: &str,
    tax_code_id: &str,
    revenue_account_id: &str,
) -> String {
    json!({
        "organization_id": customer_id,
        "vertical_id": vertical_id,
        "document_date": date,
        "secondary_date": date,
        "reference": "ATT",
        "description": "Attachment test",
        "lines": [{
            "description": "Advisory services",
            "quantity": "1.0000",
            "unit_price": "100.000",
            "discount_kind": "amount",
            "discount_value": "0.000",
            "tax_code_id": tax_code_id,
            "revenue_account_id": revenue_account_id
        }]
    })
    .to_string()
}

fn party(name: &str) -> String {
    json!({
        "name": name,
        "is_customer": true,
        "is_supplier": false,
        "billing_address": "Manama",
        "tax_identifier": "200000001",
        "phone": "",
        "email": "",
        "duplicate_confirmed": true
    })
    .to_string()
}

fn receipt(
    organization_id: &str,
    vertical_id: &Uuid,
    date: &str,
    cash_account_id: &str,
    amount: &str,
    key: &str,
    allocations: Vec<(&str, &str)>,
) -> String {
    json!({
        "idempotency_key": key,
        "organization_id": organization_id,
        "vertical_id": vertical_id,
        "receipt_date": date,
        "cash_account_id": cash_account_id,
        "amount": amount,
        "reference": key,
        "description": key,
        "allocations": allocations.into_iter().map(|(invoice_id, amount)| json!({
            "invoice_id": invoice_id,
            "amount": amount
        })).collect::<Vec<_>>()
    })
    .to_string()
}

async fn invoice(app: &axum::Router, token: &str, company: Uuid, invoice_id: &str) -> Value {
    ok(
        app,
        "GET",
        &format!("/companies/{company}/invoices/{invoice_id}"),
        token,
        None,
    )
    .await
}

async fn account(
    app: &axum::Router,
    token: &str,
    company: Uuid,
    code: &str,
    name: &str,
    account_type: &str,
    category: &str,
) -> String {
    let created = ok(
        app,
        "POST",
        &format!("/companies/{company}/accounts"),
        token,
        Some(
            &json!({
                "code": code,
                "name": name,
                "account_type": account_type,
                "reporting_category": category
            })
            .to_string(),
        ),
    )
    .await;
    created["id"].as_str().unwrap().to_owned()
}

async fn map_control(app: &axum::Router, token: &str, company: Uuid, role: &str, account_id: &str) {
    ok(
        app,
        "PUT",
        &format!("/companies/{company}/control-accounts"),
        token,
        Some(&json!({"role": role, "account_id": account_id}).to_string()),
    )
    .await;
}

async fn posted_journals(pool: &PgPool, company: Uuid) -> i64 {
    sqlx::query_scalar(
        "SELECT COUNT(*)::bigint FROM journals WHERE company_id = $1 AND state = 'posted'",
    )
    .bind(company)
    .fetch_one(pool)
    .await
    .unwrap()
}

async fn attachment_count(pool: &PgPool, company: Uuid) -> i64 {
    sqlx::query_scalar("SELECT COUNT(*)::bigint FROM document_attachments WHERE company_id = $1")
        .bind(company)
        .fetch_one(pool)
        .await
        .unwrap()
}

async fn receipt_count(pool: &PgPool, company: Uuid, reference: &str) -> i64 {
    sqlx::query_scalar(
        "SELECT COUNT(*)::bigint FROM customer_receipts WHERE company_id = $1 AND reference = $2",
    )
    .bind(company)
    .bind(reference)
    .fetch_one(pool)
    .await
    .unwrap()
}

async fn ok(app: &axum::Router, method: &str, uri: &str, token: &str, body: Option<&str>) -> Value {
    let (status, body) = call(app, method, uri, Some(token), body).await;
    assert_eq!(status, StatusCode::OK, "{uri} {body}");
    serde_json::from_str(&body).unwrap()
}

fn test_config() -> Config {
    let config = Config::from_env().expect("runtime configuration");
    assert_eq!(config.database.name, "zoom_accounting_test");
    config
}

fn migrator_pool() -> PgPool {
    let config = Config::migrator_from_env().expect("migrator configuration");
    assert_eq!(config.database.name, "zoom_accounting_test");
    lazy_pool(&config)
}

fn router(
    config: &Config,
    directory: &Path,
    max_bytes: usize,
    upload_concurrency: usize,
) -> (axum::Router, ApiState) {
    let pool = lazy_pool(config);
    let state = ApiState::open(
        pool.clone(),
        config.auth,
        Arc::new(PgProbe::new(
            pool,
            config.query_timeout,
            config.database.password().to_owned(),
        )),
        directory,
        max_bytes,
        upload_concurrency,
    )
    .expect("isolated attachment directory");
    (api_router(state.clone()), state)
}

async fn reset(pool: &PgPool) {
    sqlx::query(
        "DELETE FROM receipt_allocations
         WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Attachments %')",
    )
    .execute(pool)
    .await
    .unwrap();
    sqlx::query(
        "DELETE FROM customer_receipts
         WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Attachments %')",
    )
    .execute(pool)
    .await
    .unwrap();
    sqlx::query(
        "DELETE FROM sales_invoices
         WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Attachments %')",
    )
    .execute(pool)
    .await
    .unwrap();
    sqlx::query(
        "DELETE FROM journals
         WHERE company_id IN (SELECT id FROM companies WHERE name LIKE 'Test Attachments %')",
    )
    .execute(pool)
    .await
    .unwrap();
    sqlx::query("DELETE FROM companies WHERE name LIKE 'Test Attachments %'")
        .execute(pool)
        .await
        .unwrap();
    sqlx::query("DELETE FROM users WHERE username LIKE 'att.user.%'")
        .execute(pool)
        .await
        .unwrap();
}

async fn company_id(pool: &PgPool, name: &str) -> Uuid {
    sqlx::query_scalar("SELECT id FROM companies WHERE name = $1")
        .bind(name)
        .fetch_one(pool)
        .await
        .unwrap()
}

async fn token(app: &axum::Router, username: &str, password: &str) -> String {
    let (status, body) = call(
        app,
        "POST",
        "/login",
        None,
        Some(&json!({"username": username, "password": password}).to_string()),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    serde_json::from_str::<Value>(&body).unwrap()["token"]
        .as_str()
        .unwrap()
        .to_owned()
}

async fn call(
    app: &axum::Router,
    method: &str,
    uri: &str,
    token: Option<&str>,
    body: Option<&str>,
) -> (StatusCode, String) {
    let response = bytes_request(
        app,
        method,
        uri,
        token,
        "application/json",
        body.unwrap_or("").as_bytes(),
    )
    .await;
    (
        response.0,
        String::from_utf8_lossy(&response.1).into_owned(),
    )
}

async fn bytes(app: &axum::Router, method: &str, uri: &str, token: &str) -> (StatusCode, Vec<u8>) {
    bytes_request(app, method, uri, Some(token), "application/json", b"").await
}

async fn bytes_request(
    app: &axum::Router,
    method: &str,
    uri: &str,
    token: Option<&str>,
    content_type: &str,
    body: &[u8],
) -> (StatusCode, Vec<u8>) {
    let mut builder = Request::builder().method(method).uri(uri);
    if let Some(token) = token {
        builder = builder.header("authorization", format!("Bearer {token}"));
    }
    let response = app
        .clone()
        .oneshot(
            builder
                .header("content-type", content_type)
                .body(Body::from(body.to_vec()))
                .unwrap(),
        )
        .await
        .unwrap();
    let status = response.status();
    let bytes = response.into_body().collect().await.unwrap().to_bytes();
    (status, bytes.to_vec())
}
