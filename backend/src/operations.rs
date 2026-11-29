//! Staff, attendance, company document links, and configurable reminders.
//!
//! A staff member is not a login. A reminder does not post a journal.
//! Document expiry, a payment due date, and a recurring schedule stay separate.
//! No statutory date or fee is invented here.

use axum::extract::{Path, Query, State};
use axum::routing::{get, post, put};
use axum::{Json, Router};
use serde::Deserialize;
use serde_json::{Map, Value, json};
use sqlx::PgPool;
use uuid::Uuid;

use crate::access::Scope;
use crate::api_error::{self, ApiError};
use crate::assets_rules::{
    CivilDate, HeldDocument, RenewalDoc, ShiftWindow, StaffProfile, StaffRequirement,
    derived_attendance, mask_identifier, next_recurrence, next_scheduled_due, obligation_task_key,
    profile_document_status, staff_checklist, superseded_ids,
};
use crate::extract::CurrentAccount;
use crate::session::Account;
use crate::state::ApiState;

pub fn routes() -> Router<ApiState> {
    Router::new()
        .route(
            "/companies/{company_id}/staff",
            get(list_staff).post(create_staff),
        )
        .route(
            "/companies/{company_id}/staff/{staff_id}",
            get(get_staff).put(update_staff),
        )
        .route(
            "/companies/{company_id}/staff/{staff_id}/confirm-identity",
            post(confirm_identity),
        )
        .route(
            "/companies/{company_id}/attendance",
            get(list_attendance).post(save_attendance),
        )
        .route(
            "/companies/{company_id}/staff/{staff_id}/schedule",
            post(save_schedule),
        )
        .route(
            "/companies/{company_id}/obligations",
            get(list_obligations).post(create_obligation),
        )
        .route(
            "/companies/{company_id}/obligations/{obligation_id}",
            post(update_obligation),
        )
        .route(
            "/companies/{company_id}/obligations/{obligation_id}/link-bill",
            post(link_obligation_bill),
        )
        .route(
            "/companies/{company_id}/recurring-accounts",
            get(list_recurring_accounts).post(create_recurring_account),
        )
        .route(
            "/companies/{company_id}/recurring-accounts/link",
            post(link_recurring_document),
        )
        .route(
            "/companies/{company_id}/recurring-accounts/refresh",
            post(refresh_recurring_accounts),
        )
        .route(
            "/companies/{company_id}/recurring-questions/{question_id}/confirm",
            post(confirm_recurring_question),
        )
        .route(
            "/companies/{company_id}/document-links",
            get(list_links).post(create_link),
        )
        .route(
            "/companies/{company_id}/invoice-copies",
            post(record_invoice_copy),
        )
        .route(
            "/companies/{company_id}/invoice-copies/{invoice_id}",
            get(invoice_copy_source),
        )
        .route(
            "/companies/{company_id}/registrations",
            get(list_registrations).post(create_registration),
        )
        .route(
            "/companies/{company_id}/registrations/{registration_id}",
            put(update_registration),
        )
        .route(
            "/companies/{company_id}/branches",
            get(list_branches).post(create_branch),
        )
        .route(
            "/companies/{company_id}/premises",
            get(list_premises).post(create_premises),
        )
        .route(
            "/companies/{company_id}/record-documents",
            get(list_record_documents),
        )
        .route(
            "/companies/{company_id}/document-exports",
            post(export_documents),
        )
        .route(
            "/companies/{company_id}/retention-policies",
            get(list_retention),
        )
}

pub fn google_sheets_status() -> Value {
    json!({
        "available": false,
        "verified": false,
        "uploads_records": false,
        "requires_public_sheet": false,
        "detail": "Paste copied rows from Excel or Google Sheets, or import a CSV or XLSX download. Both use the same staging, mapping, validation, and source IDs as a file import. This server has no Google credential and no Sheets API client, so a private sheet cannot be read directly. Do not make the sheet public. Books are not uploaded to Google. Live access has not been verified."
    })
}

/// A sheet row index is not an identity. The same source id stays stable when the row moves.
#[allow(dead_code)]
pub fn sheet_source_key(
    spreadsheet_id: &str,
    tab: &str,
    source_id: &str,
) -> Result<String, &'static str> {
    let source = source_id.trim();
    if source.is_empty() {
        return Err(
            "A Google Sheet row number is not an identity. Map a stable source ID before a repeat import.",
        );
    }
    if spreadsheet_id.trim().is_empty() {
        return Err("The Google spreadsheet id is missing.");
    }
    Ok(format!(
        "{}|{}|{}",
        spreadsheet_id.trim(),
        tab.trim(),
        source
    ))
}

pub async fn process_due_obligations(pool: &PgPool) -> Result<i64, ApiError> {
    crate::recurring_bills::ensure_current_checks(pool).await?;
    let today = company_today(pool).await?;
    let companies: Vec<Uuid> = sqlx::query_scalar("SELECT id FROM companies")
        .fetch_all(pool)
        .await?;
    let mut created = 0_i64;
    for company_id in companies {
        created += remind_company(pool, company_id, today).await?;
    }
    Ok(created)
}

async fn company_today(pool: &PgPool) -> Result<CivilDate, ApiError> {
    let text: String = sqlx::query_scalar(
        "SELECT (now() AT TIME ZONE business_timezone)::date::text FROM reference_settings",
    )
    .fetch_one(pool)
    .await?;
    CivilDate::parse(&text).ok_or(ApiError::Unavailable)
}

async fn remind_company(
    pool: &PgPool,
    company_id: Uuid,
    today: CivilDate,
) -> Result<i64, ApiError> {
    let rows: Vec<(
        Uuid,
        String,
        String,
        Option<Uuid>,
        Option<Uuid>,
        i32,
        String,
        String,
        String,
    )> = sqlx::query_as(
        "SELECT id, title, next_due::text, responsible_user_id, escalation_user_id,
                unnest(reminder_offsets), status, kind, reminder_role
         FROM company_obligations
         WHERE company_id = $1 AND status IN ('active', 'snoozed')",
    )
    .bind(company_id)
    .fetch_all(pool)
    .await?;
    let mut created = 0_i64;
    for (id, title, due_text, responsible, escalation, offset, status, kind, role) in rows {
        // Rent collection stores days relative to the due date: -3, 0, +3.
        // The notification table only allows -1 through 366, and its positive
        // offsets mean days before the date. Home shows this one reminder.
        if kind == "rent" && role == "payment" {
            continue;
        }
        if !(-1..=366).contains(&offset) {
            continue;
        }
        if status == "snoozed" {
            let snooze: Option<String> = sqlx::query_scalar(
                "SELECT snooze_until::text FROM company_obligations WHERE id = $1",
            )
            .bind(id)
            .fetch_optional(pool)
            .await?
            .flatten();
            if snooze
                .as_deref()
                .is_some_and(|day| CivilDate::parse(day).is_some_and(|day| day > today))
            {
                continue;
            }
        }
        let Some(due) = CivilDate::parse(&due_text) else {
            continue;
        };
        let due_now = if offset >= 0 {
            today >= due.add_days(-offset)
        } else {
            today > due
        };
        if !due_now {
            continue;
        }
        for user in [responsible, escalation] {
            let key = format!(
                "obligation:{id}:{due_text}:{offset}:{}",
                user.map(|id| id.to_string())
                    .unwrap_or_else(|| "none".into())
            );
            let task_key = obligation_task_key(id);
            let mut tx = pool.begin().await?;
            let claimed: Option<Uuid> = sqlx::query_scalar(
                "INSERT INTO asset_notifications (
                    company_id, user_id, kind, offset_days, anchor_date, dedupe_key
                 ) VALUES ($1, $2, 'obligation', $3, $4::date, $5)
                 ON CONFLICT (company_id, dedupe_key) DO NOTHING
                 RETURNING id",
            )
            .bind(company_id)
            .bind(user)
            .bind(offset)
            .bind(due.iso())
            .bind(&key)
            .fetch_optional(&mut *tx)
            .await?;
            if claimed.is_none() {
                tx.rollback().await?;
                continue;
            }
            let summary = format!("Reminder: {title}");
            let summary: String = summary.chars().take(200).collect();
            let existing_task: Option<Uuid> = sqlx::query_scalar(
                "SELECT id FROM record_activities
                 WHERE company_id = $1 AND source_key = $2 AND state = 'open' LIMIT 1",
            )
            .bind(company_id)
            .bind(&task_key)
            .fetch_optional(&mut *tx)
            .await?;
            if let Some(task) = existing_task {
                sqlx::query("UPDATE record_activities SET due_date = $2::date WHERE id = $1")
                    .bind(task)
                    .bind(due.iso())
                    .execute(&mut *tx)
                    .await?;
            } else {
                sqlx::query(
                    "INSERT INTO record_activities (
                        company_id, record_kind, record_id, summary, due_date, assigned_to, source_key
                     ) VALUES ($1, 'company_obligation', $2, $3, $4::date, $5, $6)",
                )
                .bind(company_id)
                .bind(id)
                .bind(summary)
                .bind(due.iso())
                .bind(user)
                .bind(&task_key)
                .execute(&mut *tx)
                .await?;
            }
            tx.commit().await?;
            created += 1;
        }
    }
    Ok(created)
}

#[derive(Deserialize)]
struct StaffBody {
    staff_number: String,
    name: String,
    #[serde(default)]
    status: Option<String>,
    vertical_id: Option<Uuid>,
    #[serde(default)]
    department: Option<String>,
    #[serde(default)]
    job_title: Option<String>,
    #[serde(default)]
    work_location: Option<String>,
    #[serde(default)]
    phone: Option<String>,
    #[serde(default)]
    email: Option<String>,
    hired_on: Option<String>,
    left_on: Option<String>,
    user_id: Option<Uuid>,
    organization_id: Option<Uuid>,
    contact_id: Option<Uuid>,
    #[serde(default)]
    contract_reference: Option<String>,
    contract_start: Option<String>,
    contract_end: Option<String>,
    version: Option<i64>,
    #[serde(default)]
    nationality: Option<String>,
    date_of_birth: Option<String>,
    #[serde(default)]
    residence_class: Option<String>,
    #[serde(default)]
    residence_basis: Option<String>,
    #[serde(default)]
    residential_address: Option<String>,
    #[serde(default)]
    emergency_name: Option<String>,
    #[serde(default)]
    emergency_phone: Option<String>,
    registration_id: Option<Uuid>,
    branch_id: Option<Uuid>,
}

async fn list_staff(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<StaffQuery>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "view_staff").await?;
    let page = staff_page(&state.pool, &scope, account.id, &query).await?;
    Ok(Json(page))
}

async fn get_staff(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, staff_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "view_staff").await?;
    let row = load_staff(&state.pool, &scope, account.id, staff_id).await?;
    Ok(Json(row))
}

async fn confirm_identity(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, staff_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "manage_documents").await?;
    let eligible: bool = sqlx::query_scalar(
        "SELECT EXISTS (
            SELECT 1 FROM asset_documents d
            JOIN asset_document_types t ON t.id = d.document_type_id
            WHERE d.company_id = $1 AND d.staff_id = $2 AND d.archived_at IS NULL
              AND d.revoked_at IS NULL AND lower(t.code) IN ('cpr', 'passport')
         )",
    )
    .bind(company_id)
    .bind(staff_id)
    .fetch_one(&state.pool)
    .await?;
    if !eligible {
        return Err(ApiError::validation(
            "identity_document",
            "Confirm identity only from a saved CPR card or passport. A CV does not confirm identity and does not activate the staff record.",
        ));
    }
    sqlx::query(
        "UPDATE staff_members SET identity_confirmed = true
         WHERE id = $1 AND company_id = $2",
    )
    .bind(staff_id)
    .bind(company_id)
    .execute(&state.pool)
    .await?;
    Ok(Json(
        load_staff(&state.pool, &scope, account.id, staff_id).await?,
    ))
}

async fn create_staff(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Json(body): Json<StaffBody>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "manage_staff").await?;
    let id = save_staff(&state.pool, &scope, account.id, None, &body).await?;
    Ok(Json(load_staff(&state.pool, &scope, account.id, id).await?))
}

async fn update_staff(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, staff_id)): Path<(Uuid, Uuid)>,
    Json(body): Json<StaffBody>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "manage_staff").await?;
    save_staff(&state.pool, &scope, account.id, Some(staff_id), &body).await?;
    Ok(Json(
        load_staff(&state.pool, &scope, account.id, staff_id).await?,
    ))
}

async fn save_staff(
    pool: &PgPool,
    scope: &Scope,
    actor: Uuid,
    existing: Option<Uuid>,
    body: &StaffBody,
) -> Result<Uuid, ApiError> {
    let number = required(
        &body.staff_number,
        40,
        "staff_number",
        "Enter a staff number.",
    )?;
    let name = required(&body.name, 160, "name", "Enter the staff name.")?;
    let status = body.status.clone().unwrap_or_else(|| "active".to_owned());
    if !matches!(status.as_str(), "active" | "left" | "suspended") {
        return Err(ApiError::validation(
            "status",
            "Choose active, left, or suspended.",
        ));
    }
    let hired = optional_date(body.hired_on.as_deref())?;
    let left = optional_date(body.left_on.as_deref())?;
    let contract_start = optional_date(body.contract_start.as_deref())?;
    let contract_end = optional_date(body.contract_end.as_deref())?;
    let department = optional_text(body.department.as_deref(), 80)?;
    let title = optional_text(body.job_title.as_deref(), 80)?;
    let location = optional_text(body.work_location.as_deref(), 120)?;
    let phone = optional_text(body.phone.as_deref(), 40)?;
    let email = optional_text(body.email.as_deref(), 120)?;
    let contract = optional_text(body.contract_reference.as_deref(), 80)?;
    let nationality = optional_text(body.nationality.as_deref(), 80)?;
    let address = optional_text(body.residential_address.as_deref(), 400)?;
    let emergency_name = optional_text(body.emergency_name.as_deref(), 120)?;
    let emergency_phone = optional_text(body.emergency_phone.as_deref(), 40)?;
    let residence_class = body.residence_class.clone().unwrap_or_default();
    let residence_basis = body.residence_basis.clone().unwrap_or_default();
    if !matches!(residence_class.as_str(), "" | "bahraini" | "gcc" | "other") {
        return Err(ApiError::validation(
            "residence_class",
            "Choose Bahraini, GCC, other, or leave it blank.",
        ));
    }
    if !matches!(
        residence_basis.as_str(),
        "" | "citizen" | "gcc_national" | "sponsored" | "investor" | "other"
    ) {
        return Err(ApiError::validation(
            "residence_basis",
            "Choose a residence basis or leave it blank.",
        ));
    }
    let birth = optional_date(body.date_of_birth.as_deref())?;
    if let Some(user_id) = body.user_id {
        let member: Option<Uuid> = sqlx::query_scalar(
            "SELECT user_id FROM company_memberships WHERE user_id = $1 AND company_id = $2",
        )
        .bind(user_id)
        .bind(scope.company_id)
        .fetch_optional(pool)
        .await?;
        if member.is_none() {
            return Err(ApiError::validation(
                "user_id",
                "Choose a person who already belongs to this company. Saving staff does not create a login.",
            ));
        }
    }
    let mut tx = pool.begin().await?;
    let id = if let Some(id) = existing {
        let version = body.version.ok_or(ApiError::validation(
            "version",
            "Reload the staff record before saving it.",
        ))?;
        let saved: Option<Uuid> = sqlx::query_scalar(
            "UPDATE staff_members SET
                staff_number = $3, name = $4, status = $5, vertical_id = $6,
                department = $7, job_title = $8, work_location = $9, phone = $10, email = $11,
                hired_on = $12::date, left_on = $13::date, user_id = $14, organization_id = $15,
                contact_id = $16, contract_reference = $17, contract_start = $18::date,
                contract_end = $19::date, version = version + 1, updated_at = now(),
                nationality = $21, date_of_birth = $22::date, residence_class = $23,
                residence_basis = $24, residential_address = $25, emergency_name = $26,
                emergency_phone = $27, registration_id = $28, branch_id = $29
             WHERE id = $1 AND company_id = $2 AND version = $20
             RETURNING id",
        )
        .bind(id)
        .bind(scope.company_id)
        .bind(&number)
        .bind(&name)
        .bind(&status)
        .bind(body.vertical_id)
        .bind(&department)
        .bind(&title)
        .bind(&location)
        .bind(&phone)
        .bind(&email)
        .bind(&hired)
        .bind(&left)
        .bind(body.user_id)
        .bind(body.organization_id)
        .bind(body.contact_id)
        .bind(&contract)
        .bind(&contract_start)
        .bind(&contract_end)
        .bind(version)
        .bind(&nationality)
        .bind(&birth)
        .bind(&residence_class)
        .bind(&residence_basis)
        .bind(&address)
        .bind(&emergency_name)
        .bind(&emergency_phone)
        .bind(body.registration_id)
        .bind(body.branch_id)
        .fetch_optional(&mut *tx)
        .await?;
        saved.ok_or(ApiError::conflict(
            "version",
            "This staff record was saved by someone else. Reload it and try again.",
        ))?
    } else {
        sqlx::query_scalar(
            "INSERT INTO staff_members (
                company_id, vertical_id, staff_number, name, status, department, job_title,
                work_location, phone, email, hired_on, left_on, user_id, organization_id,
                contact_id, contract_reference, contract_start, contract_end, created_by,
                nationality, date_of_birth, residence_class, residence_basis, residential_address,
                emergency_name, emergency_phone, registration_id, branch_id
             ) VALUES (
                $1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11::date, $12::date, $13, $14, $15, $16,
                $17::date, $18::date, $19, $20, $21::date, $22, $23, $24, $25, $26, $27, $28
             ) RETURNING id",
        )
        .bind(scope.company_id)
        .bind(body.vertical_id)
        .bind(&number)
        .bind(&name)
        .bind(&status)
        .bind(&department)
        .bind(&title)
        .bind(&location)
        .bind(&phone)
        .bind(&email)
        .bind(&hired)
        .bind(&left)
        .bind(body.user_id)
        .bind(body.organization_id)
        .bind(body.contact_id)
        .bind(&contract)
        .bind(&contract_start)
        .bind(&contract_end)
        .bind(actor)
        .bind(&nationality)
        .bind(&birth)
        .bind(&residence_class)
        .bind(&residence_basis)
        .bind(&address)
        .bind(&emergency_name)
        .bind(&emergency_phone)
        .bind(body.registration_id)
        .bind(body.branch_id)
        .fetch_one(&mut *tx)
        .await?
    };
    api_error::audit(
        &mut tx,
        "staff_saved",
        actor,
        scope.company_id,
        ("staff_member", id),
        "Staff record saved. This does not create a login.",
    )
    .await?;
    tx.commit().await?;
    Ok(id)
}

async fn load_staff(
    pool: &PgPool,
    scope: &Scope,
    account: Uuid,
    staff_id: Uuid,
) -> Result<Value, ApiError> {
    let mut rows = fetch_staff(pool, scope, Some(staff_id)).await?;
    let Some(row) = rows.pop() else {
        return Err(ApiError::NotFound);
    };
    let owner =
        row.user_id == Some(account) && crate::password::allows(&scope.role, "view_own_staff");
    if !scope.can_see(row.vertical_id) && !owner {
        return Err(ApiError::NotFound);
    }
    let today = company_today(pool).await?;
    let rules = fetch_staff_rules(pool, scope.company_id).await?;
    let documents = fetch_held(pool, scope.company_id).await?;
    Ok(staff_json(
        scope, account, &row, &rules, &documents, today, true,
    ))
}

#[derive(Deserialize)]
struct StaffQuery {
    status: Option<String>,
    search: Option<String>,
    vertical: Option<String>,
    registration_id: Option<Uuid>,
    document_status: Option<String>,
    limit: Option<i64>,
    offset: Option<i64>,
}

#[derive(Deserialize)]
struct AttendanceQuery {
    from: Option<String>,
    to: Option<String>,
    staff_id: Option<Uuid>,
    status: Option<String>,
}

#[derive(Deserialize)]
struct AttendanceBody {
    staff_id: Uuid,
    work_date: String,
    status: String,
    check_in: Option<i16>,
    check_out: Option<i16>,
    #[serde(default)]
    overnight: bool,
    #[serde(default)]
    notes: String,
    #[serde(default)]
    source: Option<String>,
    #[serde(default)]
    reason: Option<String>,
    version: Option<i64>,
}

async fn list_attendance(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<AttendanceQuery>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let from = optional_date(query.from.as_deref())?;
    let to = optional_date(query.to.as_deref())?;
    let rows = sqlx::query_as::<_, (Uuid, Uuid, String, String, String, Option<i16>, Option<i16>, bool, String, String, i64, Option<i32>, Option<i32>, bool)>(
        "SELECT a.id, a.staff_id, s.name, s.staff_number, a.work_date::text, a.check_in, a.check_out,
                a.overnight, a.status, a.notes, a.version,
                sh.start_minute, sh.end_minute, COALESCE(sh.overnight, false)
         FROM staff_attendance a
         JOIN staff_members s ON s.id = a.staff_id AND s.company_id = a.company_id
         LEFT JOIN staff_schedules sh
           ON sh.company_id = a.company_id AND sh.staff_id = a.staff_id
          AND sh.weekday = EXTRACT(DOW FROM a.work_date)::smallint
         WHERE a.company_id = $1
           AND ($2::date IS NULL OR a.work_date >= $2::date)
           AND ($3::date IS NULL OR a.work_date <= $3::date)
           AND ($4::uuid IS NULL OR a.staff_id = $4)
           AND ($5::text IS NULL OR a.status = $5)
         ORDER BY a.work_date DESC, lower(s.name)
         LIMIT 500",
    )
    .bind(scope.company_id)
    .bind(&from)
    .bind(&to)
    .bind(query.staff_id)
    .bind(query.status.as_deref())
    .fetch_all(&state.pool)
    .await?;
    let attendance = rows
        .into_iter()
        .map(|row| {
            let shift = row.11.zip(row.12).map(|(start, end)| ShiftWindow {
                start_minute: start,
                end_minute: end,
                overnight: row.13,
            });
            let mark = derived_attendance(shift, &row.8, row.5.map(i32::from));
            json!({
                "id": row.0,
                "staff_id": row.1,
                "staff_name": row.2,
                "staff_number": row.3,
                "work_date": row.4,
                "check_in": row.5,
                "check_out": row.6,
                "overnight": row.7,
                "status": row.8,
                "notes": row.9,
                "version": row.10,
                "schedule": shift.is_some(),
                "mark": mark,
                "worked_minutes": worked_minutes(row.5, row.6, row.7)
            })
        })
        .collect::<Vec<_>>();
    Ok(Json(json!({
        "attendance": attendance,
        "note": "Lateness is shown only when that person has a shift. A missing shift is not absence and is not a salary deduction."
    })))
}

async fn save_attendance(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Json(body): Json<AttendanceBody>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    if !matches!(
        body.status.as_str(),
        "present" | "absent" | "leave" | "day_off"
    ) {
        return Err(ApiError::validation(
            "status",
            "Choose present, absent, leave, or a scheduled day off.",
        ));
    }
    let source = body.source.as_deref().unwrap_or("manual");
    if !matches!(source, "check" | "manual") {
        return Err(ApiError::validation(
            "source",
            "Choose check-in or a manual entry.",
        ));
    }
    let work_date = optional_date(Some(body.work_date.as_str()))?.ok_or(ApiError::validation(
        "work_date",
        "Enter the attendance date.",
    ))?;
    let mut tx = pool_begin(&state).await?;
    let previous = sqlx::query_as::<_, (Uuid, String, i64)>(
        "SELECT id, status, version FROM staff_attendance
         WHERE company_id = $1 AND staff_id = $2 AND work_date = $3::date",
    )
    .bind(scope.company_id)
    .bind(body.staff_id)
    .bind(&work_date)
    .fetch_optional(&mut *tx)
    .await?;
    if let Some((_, _, version)) = previous {
        if body.version != Some(version) {
            return Err(ApiError::conflict(
                "version",
                "Reload this attendance day before changing it.",
            ));
        }
        let reason = required(
            body.reason.as_deref().unwrap_or(""),
            400,
            "reason",
            "A correction needs a reason of at least 8 characters.",
        )?;
        if reason.chars().count() < 8 {
            return Err(ApiError::validation(
                "reason",
                "A correction needs a reason of at least 8 characters.",
            ));
        }
    }
    let id: Uuid = sqlx::query_scalar(
        "INSERT INTO staff_attendance (
            company_id, staff_id, work_date, status, check_in, check_out, overnight, notes, source, updated_by
         ) VALUES ($1, $2, $3::date, $4, $5, $6, $7, $8, $9, $10)
         ON CONFLICT (company_id, staff_id, work_date) DO UPDATE SET
            status = EXCLUDED.status,
            check_in = EXCLUDED.check_in,
            check_out = EXCLUDED.check_out,
            overnight = EXCLUDED.overnight,
            notes = EXCLUDED.notes,
            source = EXCLUDED.source,
            version = staff_attendance.version + 1,
            updated_by = EXCLUDED.updated_by,
            updated_at = now()
         RETURNING id",
    )
    .bind(scope.company_id)
    .bind(body.staff_id)
    .bind(&work_date)
    .bind(&body.status)
    .bind(body.check_in)
    .bind(body.check_out)
    .bind(body.overnight)
    .bind(optional_text(Some(&body.notes), 1000)?)
    .bind(source)
    .bind(account.id)
    .fetch_one(&mut *tx)
    .await?;
    if let Some((attendance_id, previous_status, _)) = previous {
        sqlx::query(
            "INSERT INTO staff_attendance_corrections (
                company_id, attendance_id, reason, previous_status, next_status, actor_id
             ) VALUES ($1, $2, $3, $4, $5, $6)",
        )
        .bind(scope.company_id)
        .bind(attendance_id)
        .bind(body.reason.as_deref().unwrap_or("").trim())
        .bind(previous_status)
        .bind(&body.status)
        .bind(account.id)
        .execute(&mut *tx)
        .await?;
    }
    api_error::audit(
        &mut tx,
        "attendance_saved",
        account.id,
        scope.company_id,
        ("staff_member", body.staff_id),
        "Attendance saved. This does not calculate pay.",
    )
    .await?;
    tx.commit().await?;
    let _ = id;
    Ok(Json(json!({"id": id, "saved": true})))
}

#[derive(Deserialize)]
struct ScheduleBody {
    weekday: i16,
    start_minute: i32,
    end_minute: i32,
    #[serde(default)]
    overnight: bool,
}

async fn save_schedule(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, staff_id)): Path<(Uuid, Uuid)>,
    Json(body): Json<ScheduleBody>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    if !(0..=6).contains(&body.weekday) {
        return Err(ApiError::validation(
            "weekday",
            "Choose a weekday from 0 (Sunday) to 6.",
        ));
    }
    sqlx::query(
        "INSERT INTO staff_schedules (company_id, staff_id, weekday, start_minute, end_minute, overnight)
         VALUES ($1, $2, $3, $4, $5, $6)
         ON CONFLICT (company_id, staff_id, weekday) DO UPDATE SET
            start_minute = EXCLUDED.start_minute,
            end_minute = EXCLUDED.end_minute,
            overnight = EXCLUDED.overnight",
    )
    .bind(scope.company_id)
    .bind(staff_id)
    .bind(body.weekday)
    .bind(body.start_minute)
    .bind(body.end_minute)
    .bind(body.overnight)
    .execute(&state.pool)
    .await?;
    Ok(Json(json!({
        "saved": true,
        "note": "This shift is used only to describe lateness. It does not deduct salary."
    })))
}

fn worked_minutes(check_in: Option<i16>, check_out: Option<i16>, overnight: bool) -> Option<i32> {
    let (start, end) = (i32::from(check_in?), i32::from(check_out?));
    if overnight && end < start {
        Some(end + 24 * 60 - start)
    } else if end >= start {
        Some(end - start)
    } else {
        None
    }
}

#[derive(Deserialize)]
struct ObligationBody {
    kind: String,
    title: String,
    organization_id: Option<Uuid>,
    staff_id: Option<Uuid>,
    asset_id: Option<Uuid>,
    #[serde(default)]
    account_reference: String,
    responsible_user_id: Option<Uuid>,
    escalation_user_id: Option<Uuid>,
    #[serde(default = "none_recurrence")]
    recurrence: String,
    interval_months: Option<i32>,
    #[serde(default)]
    month_end: bool,
    next_due: String,
    #[serde(default)]
    reminder_offsets: Vec<i32>,
    #[serde(default)]
    source_note: String,
    #[serde(default)]
    action: Option<String>,
    snooze_until: Option<String>,
    document_id: Option<Uuid>,
    linked_bill_id: Option<Uuid>,
    linked_receipt_id: Option<Uuid>,
    version: Option<i64>,
}

fn none_recurrence() -> String {
    "none".to_owned()
}

async fn list_obligations(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let today = company_today(&state.pool).await?;
    let mut rows: Vec<Value> = sqlx::query_scalar(
        "SELECT jsonb_build_object(
            'id', id, 'kind', kind, 'title', title, 'recurrence', recurrence,
            'next_due', next_due::text, 'status', status, 'snooze_until', snooze_until::text,
            'responsible_user_id', responsible_user_id, 'staff_id', staff_id,
            'source_note', source_note, 'version', version, 'month_end', month_end,
            'overdue', status = 'active' AND next_due < $2::date,
            'reminder_role', reminder_role, 'linked_bill_id', linked_bill_id,
            'linked_expense_id', linked_expense_id, 'billing_period', billing_period::text,
            'check_date', check_date::text, 'payment_due', payment_due::text,
            'payment_due_state', payment_due_state,
            'outstanding_amount', outstanding_amount::text,
            'recurring_account_id', recurring_account_id, 'account_reference', account_reference,
            'linked_invoice_id', linked_invoice_id, 'job_id', job_id,
            'reminder_offsets', reminder_offsets
         )
         FROM company_obligations
         WHERE company_id = $1
         ORDER BY next_due, title",
    )
    .bind(scope.company_id)
    .bind(today.iso())
    .fetch_all(&state.pool)
    .await?;
    rows.extend(crate::recurring_bills::choice_rows(&state.pool, scope.company_id).await?);
    rows.extend(crate::assets::expiry_reminder_rows(&state.pool, &scope, account.id, today).await?);
    Ok(Json(json!({
        "obligations": rows,
        "note": "These dates are the ones saved for the company. Zoom does not invent a statutory due date, fee, or interval. A due date does not create or post a bill."
    })))
}

async fn list_recurring_accounts(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    Ok(Json(
        crate::recurring_bills::list_accounts(&state.pool, scope.company_id).await?,
    ))
}

async fn create_recurring_account(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Json(body): Json<crate::recurring_bills::AccountBody>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    Ok(Json(
        crate::recurring_bills::create_account(&state.pool, scope.company_id, account.id, body)
            .await?,
    ))
}

async fn link_recurring_document(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Json(body): Json<crate::recurring_bills::LinkDocumentBody>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    Ok(Json(
        crate::recurring_bills::link_document(&state.pool, scope.company_id, account.id, body)
            .await?,
    ))
}

async fn refresh_recurring_accounts(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    crate::recurring_bills::ensure_company_checks(&state.pool, scope.company_id).await?;
    Ok(Json(json!({ "posted": false })))
}

async fn confirm_recurring_question(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, question_id)): Path<(Uuid, Uuid)>,
    Json(body): Json<crate::recurring_bills::ConfirmBody>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    Ok(Json(
        crate::recurring_bills::confirm_question(
            &state.pool,
            scope.company_id,
            account.id,
            question_id,
            body,
        )
        .await?,
    ))
}

async fn link_obligation_bill(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, obligation_id)): Path<(Uuid, Uuid)>,
    Json(body): Json<crate::recurring_bills::ObligationBillBody>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    Ok(Json(
        crate::recurring_bills::link_obligation_bill(
            &state.pool,
            scope.company_id,
            account.id,
            obligation_id,
            body,
        )
        .await?,
    ))
}

async fn create_obligation(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Json(body): Json<ObligationBody>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let id = insert_obligation(&state.pool, &scope, account.id, &body).await?;
    Ok(Json(json!({"id": id})))
}

async fn update_obligation(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, obligation_id)): Path<(Uuid, Uuid)>,
    Json(body): Json<ObligationBody>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let action = body.action.as_deref().unwrap_or("save");
    let mut tx = pool_begin(&state).await?;
    let current = sqlx::query_as::<_, (String, String, i64, bool, String, String)>(
        "SELECT recurrence, next_due::text, version, month_end, kind, title
         FROM company_obligations WHERE company_id = $1 AND id = $2",
    )
    .bind(scope.company_id)
    .bind(obligation_id)
    .fetch_optional(&mut *tx)
    .await?
    .ok_or(ApiError::NotFound)?;
    if body.version != Some(current.2) {
        return Err(ApiError::conflict(
            "version",
            "Reload this reminder before changing it.",
        ));
    }
    match action {
        "acknowledge" => {
            sqlx::query(
                "UPDATE record_activities SET state = 'done', finished_at = now(), finished_by = $3
                 WHERE company_id = $1 AND record_kind = 'company_obligation' AND record_id = $2 AND state = 'open'",
            )
            .bind(scope.company_id)
            .bind(obligation_id)
            .bind(account.id)
            .execute(&mut *tx)
            .await?;
        }
        "snooze" => {
            let until = optional_date(body.snooze_until.as_deref())?.ok_or(
                ApiError::validation("snooze_until", "Choose the date to snooze until."),
            )?;
            sqlx::query(
                "UPDATE company_obligations
                 SET status = 'snoozed', snooze_until = $3::date, version = version + 1, updated_at = now()
                 WHERE id = $1 AND company_id = $2",
            )
            .bind(obligation_id)
            .bind(scope.company_id)
            .bind(until)
            .execute(&mut *tx)
            .await?;
        }
        "assign" => {
            sqlx::query(
                "UPDATE company_obligations
                 SET responsible_user_id = $3, version = version + 1, updated_at = now()
                 WHERE id = $1 AND company_id = $2",
            )
            .bind(obligation_id)
            .bind(scope.company_id)
            .bind(body.responsible_user_id)
            .execute(&mut *tx)
            .await?;
        }
        "complete" => {
            let due = CivilDate::parse(&current.1).ok_or(ApiError::Unavailable)?;
            let following = if current.0 == "monthly" {
                next_scheduled_due(due, &current.4, &current.5)
            } else {
                None
            }
            .or_else(|| {
                next_recurrence(
                    due,
                    &current.0,
                    body.interval_months.unwrap_or(1),
                    current.3,
                )
            });
            if let Some(next) = following {
                sqlx::query(
                    "UPDATE company_obligations
                     SET status = 'active', snooze_until = NULL, next_due = $3::date,
                         linked_bill_id = COALESCE($4, linked_bill_id),
                         linked_receipt_id = COALESCE($5, linked_receipt_id),
                         document_id = COALESCE($6, document_id),
                         version = version + 1, updated_at = now()
                     WHERE id = $1 AND company_id = $2",
                )
                .bind(obligation_id)
                .bind(scope.company_id)
                .bind(next.iso())
                .bind(body.linked_bill_id)
                .bind(body.linked_receipt_id)
                .bind(body.document_id)
                .execute(&mut *tx)
                .await?;
            } else {
                sqlx::query(
                    "UPDATE company_obligations
                     SET status = 'completed',
                         linked_bill_id = COALESCE($3, linked_bill_id),
                         linked_receipt_id = COALESCE($4, linked_receipt_id),
                         document_id = COALESCE($5, document_id),
                         version = version + 1, updated_at = now()
                     WHERE id = $1 AND company_id = $2",
                )
                .bind(obligation_id)
                .bind(scope.company_id)
                .bind(body.linked_bill_id)
                .bind(body.linked_receipt_id)
                .bind(body.document_id)
                .execute(&mut *tx)
                .await?;
            }
        }
        _ => {
            return Err(ApiError::validation(
                "action",
                "Choose acknowledge, snooze, assign, or complete.",
            ));
        }
    }
    api_error::audit(
        &mut tx,
        "obligation_updated",
        account.id,
        scope.company_id,
        ("company_obligation", obligation_id),
        action,
    )
    .await?;
    tx.commit().await?;
    Ok(Json(json!({
        "id": obligation_id,
        "action": action,
        "posted": false
    })))
}

async fn insert_obligation(
    pool: &PgPool,
    scope: &Scope,
    actor: Uuid,
    body: &ObligationBody,
) -> Result<Uuid, ApiError> {
    if !matches!(
        body.kind.as_str(),
        "ewa"
            | "cpr"
            | "passport"
            | "rp"
            | "visa"
            | "insurance"
            | "lmra"
            | "gosi"
            | "echannel"
            | "staff_contract"
            | "expense"
            | "other"
    ) {
        return Err(ApiError::validation(
            "kind",
            "Choose one of the reminder kinds.",
        ));
    }
    if !matches!(
        body.recurrence.as_str(),
        "none" | "monthly" | "yearly" | "custom"
    ) {
        return Err(ApiError::validation(
            "recurrence",
            "Choose none, monthly, yearly, or a custom number of months.",
        ));
    }
    let title = required(
        &body.title,
        160,
        "title",
        "Enter a title for this reminder.",
    )?;
    let due = optional_date(Some(body.next_due.as_str()))?.ok_or(ApiError::validation(
        "next_due",
        "Enter the due date. Zoom does not invent one.",
    ))?;
    let offsets = if body.reminder_offsets.is_empty() {
        vec![14, 7, 0, -1]
    } else {
        body.reminder_offsets.clone()
    };
    if offsets.len() > 8 || offsets.iter().any(|offset| !(-1..=366).contains(offset)) {
        return Err(ApiError::validation(
            "reminder_offsets",
            "Use one to eight offsets: days before the date, 0 on the date, or -1 when overdue.",
        ));
    }
    let mut tx = pool.begin().await?;
    let id: Uuid = sqlx::query_scalar(
        "INSERT INTO company_obligations (
            company_id, kind, title, organization_id, staff_id, asset_id, account_reference,
            responsible_user_id, escalation_user_id, recurrence, interval_months, month_end,
            next_due, reminder_offsets, source_note, document_id, created_by
         ) VALUES (
            $1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13::date, $14, $15, $16, $17
         ) RETURNING id",
    )
    .bind(scope.company_id)
    .bind(&body.kind)
    .bind(&title)
    .bind(body.organization_id)
    .bind(body.staff_id)
    .bind(body.asset_id)
    .bind(optional_text(Some(&body.account_reference), 80)?)
    .bind(body.responsible_user_id)
    .bind(body.escalation_user_id)
    .bind(&body.recurrence)
    .bind(body.interval_months)
    .bind(body.month_end)
    .bind(&due)
    .bind(&offsets)
    .bind(optional_text(Some(&body.source_note), 2000)?)
    .bind(body.document_id)
    .bind(actor)
    .fetch_one(&mut *tx)
    .await?;
    api_error::audit(
        &mut tx,
        "obligation_saved",
        actor,
        scope.company_id,
        ("company_obligation", id),
        "Reminder saved. No bill or receipt was created.",
    )
    .await?;
    tx.commit().await?;
    Ok(id)
}

#[derive(Deserialize)]
struct LinkBody {
    document_id: Uuid,
    record_kind: String,
    record_id: Uuid,
}

#[derive(Deserialize)]
struct LinkQuery {
    record_kind: Option<String>,
    record_id: Option<Uuid>,
    document_id: Option<Uuid>,
}

async fn list_links(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<LinkQuery>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let personal_reader = scope.all_verticals
        && matches!(scope.role.as_str(), "company_administrator" | "accountant");
    let rows = sqlx::query_as::<_, (Uuid, Uuid, String, Uuid, String, bool)>(
        "SELECT l.id, l.document_id, l.record_kind, l.record_id, t.name, d.personal
         FROM asset_document_links l
         JOIN asset_documents d ON d.id = l.document_id AND d.company_id = l.company_id
         JOIN asset_document_types t ON t.id = d.document_type_id
         WHERE l.company_id = $1
           AND ($2::text IS NULL OR l.record_kind = $2)
           AND ($3::uuid IS NULL OR l.record_id = $3)
           AND ($4::uuid IS NULL OR l.document_id = $4)
           AND (NOT d.personal OR d.subject_user_id = $5 OR $6)",
    )
    .bind(scope.company_id)
    .bind(query.record_kind.as_deref())
    .bind(query.record_id)
    .bind(query.document_id)
    .bind(account.id)
    .bind(personal_reader)
    .fetch_all(&state.pool)
    .await?;
    Ok(Json(json!({
        "links": rows.into_iter().map(|row| json!({
            "id": row.0, "document_id": row.1, "record_kind": row.2, "record_id": row.3,
            "type_name": row.4, "personal": row.5
        })).collect::<Vec<_>>()
    })))
}

async fn create_link(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Json(body): Json<LinkBody>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    if !matches!(
        body.record_kind.as_str(),
        "organization"
            | "staff_member"
            | "asset"
            | "job"
            | "sales_invoice"
            | "supplier_bill"
            | "direct_expense"
            | "customer_receipt"
            | "supplier_payment"
    ) {
        return Err(ApiError::validation(
            "record_kind",
            "Link the document to a party, staff member, asset, job, or financial record.",
        ));
    }
    let id: Uuid = sqlx::query_scalar(
        "INSERT INTO asset_document_links (company_id, document_id, record_kind, record_id, created_by)
         VALUES ($1, $2, $3, $4, $5)
         ON CONFLICT (company_id, document_id, record_kind, record_id) DO UPDATE
            SET created_at = asset_document_links.created_at
         RETURNING id",
    )
    .bind(scope.company_id)
    .bind(body.document_id)
    .bind(&body.record_kind)
    .bind(body.record_id)
    .bind(account.id)
    .fetch_one(&state.pool)
    .await?;
    Ok(Json(json!({
        "id": id,
        "note": "The file stays on the original document. Linking it does not upload another copy or confirm it."
    })))
}

#[derive(Deserialize)]
struct CopyBody {
    invoice_id: Uuid,
    copied_from_id: Uuid,
}

async fn record_invoice_copy(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Json(body): Json<CopyBody>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    if body.invoice_id == body.copied_from_id {
        return Err(ApiError::validation(
            "copied_from",
            "A draft cannot be copied from itself.",
        ));
    }
    let mut tx = pool_begin(&state).await?;
    let states = sqlx::query_as::<_, (Option<String>, Option<String>)>(
        "SELECT
            (SELECT state FROM sales_invoices WHERE company_id = $1 AND id = $2),
            (SELECT state FROM sales_invoices WHERE company_id = $1 AND id = $3)",
    )
    .bind(scope.company_id)
    .bind(body.invoice_id)
    .bind(body.copied_from_id)
    .fetch_one(&mut *tx)
    .await?;
    if states.0.is_none() || states.1.is_none() {
        return Err(ApiError::NotFound);
    }
    if states.0.as_deref() != Some("draft") {
        return Err(ApiError::validation(
            "copied_from",
            "Only a new draft keeps a copied-from link. Posted status is not copied.",
        ));
    }
    sqlx::query(
        "INSERT INTO sales_invoice_copies (company_id, invoice_id, copied_from_id, created_by)
         VALUES ($1, $2, $3, $4)
         ON CONFLICT (company_id, invoice_id) DO NOTHING",
    )
    .bind(scope.company_id)
    .bind(body.invoice_id)
    .bind(body.copied_from_id)
    .bind(account.id)
    .execute(&mut *tx)
    .await?;
    api_error::audit(
        &mut tx,
        "invoice_duplicated",
        account.id,
        scope.company_id,
        ("sales_invoice", body.invoice_id),
        "Draft copied. Payments, journals, and import identities were not copied.",
    )
    .await?;
    tx.commit().await?;
    Ok(Json(
        json!({"invoice_id": body.invoice_id, "copied_from_id": body.copied_from_id}),
    ))
}

async fn invoice_copy_source(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, invoice_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let row = sqlx::query_as::<_, (Uuid, Option<String>)>(
        "SELECT c.copied_from_id, i.document_number
         FROM sales_invoice_copies c
         JOIN sales_invoices i ON i.id = c.copied_from_id AND i.company_id = c.company_id
         WHERE c.company_id = $1 AND c.invoice_id = $2",
    )
    .bind(scope.company_id)
    .bind(invoice_id)
    .fetch_optional(&state.pool)
    .await?;
    Ok(Json(match row {
        Some((id, number)) => json!({"copied_from_id": id, "copied_from_number": number}),
        None => json!({"copied_from_id": null}),
    }))
}

pub async fn commit_company_document(
    pool: &PgPool,
    scope: &Scope,
    actor: Uuid,
    fields: &Map<String, Value>,
) -> Result<Uuid, ApiError> {
    let reference = {
        let named = json_text(fields, "reference");
        if named.is_empty() {
            json_text(fields, "external_id")
        } else {
            named
        }
    };
    if reference.is_empty() {
        return Err(ApiError::validation(
            "reference",
            "A document import needs a reference. A row number is not a document, and the file is not confirmed.",
        ));
    }
    let type_id: Option<Uuid> = sqlx::query_scalar(
        "SELECT id FROM asset_document_types
         WHERE company_id = $1 AND lower(code) = 'company_other' AND active",
    )
    .bind(scope.company_id)
    .fetch_optional(pool)
    .await?;
    let Some(type_id) = type_id else {
        return Err(ApiError::validation(
            "document_type",
            "The company document category is not available yet. Apply the latest migration, then try again.",
        ));
    };
    let id: Uuid = sqlx::query_scalar(
        "INSERT INTO asset_documents (
            company_id, document_type_id, reference_number, issuer_name, company_scope,
            review_state, personal, created_by
         ) VALUES ($1, $2, $3, $4, true, 'needs_review', false, $5)
         RETURNING id",
    )
    .bind(scope.company_id)
    .bind(type_id)
    .bind(reference)
    .bind(json_text(fields, "issuer"))
    .bind(actor)
    .fetch_one(pool)
    .await?;
    Ok(id)
}

pub async fn review_staff_import(fields: &Map<String, Value>) -> Vec<Value> {
    let mut issues = Vec::new();
    if json_text(fields, "name").is_empty() && json_text(fields, "party_name").is_empty() {
        issues.push(json!({
            "severity": "error",
            "code": "name",
            "message": "Enter the staff name.",
            "suggestion": "Map the name column.",
            "field": "name"
        }));
    }
    if json_text(fields, "staff_number").is_empty() && json_text(fields, "external_id").is_empty() {
        issues.push(json!({
            "severity": "review",
            "code": "staff_number",
            "message": "This row has no staff number. A spreadsheet row number is not the staff identity.",
            "suggestion": "Map a stable staff number before saving.",
            "field": "staff_number"
        }));
    }
    issues
}

pub async fn commit_staff_import(
    pool: &PgPool,
    scope: &Scope,
    actor: Uuid,
    fields: &Map<String, Value>,
) -> Result<(Uuid, i64), ApiError> {
    let name = {
        let named = json_text(fields, "name");
        if named.is_empty() {
            json_text(fields, "party_name")
        } else {
            named
        }
    };
    let number = {
        let numbered = json_text(fields, "staff_number");
        if numbered.is_empty() {
            json_text(fields, "external_id")
        } else {
            numbered
        }
    };
    let body = StaffBody {
        staff_number: number,
        name,
        status: Some(if json_text(fields, "status").is_empty() {
            "active".to_owned()
        } else {
            json_text(fields, "status")
        }),
        vertical_id: None,
        department: Some(json_text(fields, "department")),
        job_title: Some(json_text(fields, "job_title")),
        work_location: Some(json_text(fields, "work_location")),
        phone: Some(json_text(fields, "phone")),
        email: Some(json_text(fields, "email")),
        hired_on: empty_none(&json_text(fields, "hired_on")),
        left_on: None,
        user_id: None,
        organization_id: None,
        contact_id: None,
        contract_reference: Some(json_text(fields, "contract_reference")),
        contract_start: None,
        contract_end: None,
        version: None,
        nationality: empty_none(&json_text(fields, "nationality")),
        date_of_birth: empty_none(&json_text(fields, "date_of_birth")),
        residence_class: empty_none(&json_text(fields, "residence_class")),
        residence_basis: empty_none(&json_text(fields, "residence_basis")),
        residential_address: empty_none(&json_text(fields, "residential_address")),
        emergency_name: None,
        emergency_phone: None,
        registration_id: None,
        branch_id: None,
    };
    let existing: Option<(Uuid, i64)> = sqlx::query_as(
        "SELECT id, version FROM staff_members WHERE company_id = $1 AND lower(staff_number) = lower($2)",
    )
    .bind(scope.company_id)
    .bind(body.staff_number.trim())
    .fetch_optional(pool)
    .await?;
    if let Some((id, version)) = existing {
        return Ok((id, version));
    }
    let id = save_staff(pool, scope, actor, None, &body).await?;
    Ok((id, 1))
}

fn json_text(fields: &Map<String, Value>, key: &str) -> String {
    fields
        .get(key)
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim()
        .to_owned()
}

fn empty_none(value: &str) -> Option<String> {
    let text = value.trim();
    if text.is_empty() {
        None
    } else {
        Some(text.to_owned())
    }
}

async fn pool_begin(state: &ApiState) -> Result<sqlx::Transaction<'_, sqlx::Postgres>, ApiError> {
    Ok(state.pool.begin().await?)
}

async fn authorize(
    state: &ApiState,
    account: &Account,
    company_id: Uuid,
    permission: &str,
) -> Result<Scope, ApiError> {
    Ok(crate::access::scope(&state.pool, account.id, company_id, permission).await?)
}

fn required(
    value: &str,
    max: usize,
    code: &'static str,
    message: &'static str,
) -> Result<String, ApiError> {
    let text = value.trim();
    if text.is_empty() || text.chars().count() > max {
        Err(ApiError::validation(code, message))
    } else {
        Ok(text.to_owned())
    }
}

fn optional_text(value: Option<&str>, max: usize) -> Result<String, ApiError> {
    let text = value.unwrap_or("").trim();
    if text.chars().count() > max {
        Err(ApiError::validation("text", "That text is too long."))
    } else {
        Ok(text.to_owned())
    }
}

fn optional_date(value: Option<&str>) -> Result<Option<String>, ApiError> {
    let Some(value) = value.map(str::trim).filter(|text| !text.is_empty()) else {
        return Ok(None);
    };
    if CivilDate::parse(value).is_none() {
        return Err(ApiError::validation(
            "date",
            "Enter the date as YYYY-MM-DD.",
        ));
    }
    Ok(Some(value.to_owned()))
}

#[derive(sqlx::FromRow)]
struct StaffRow {
    id: Uuid,
    staff_number: String,
    name: String,
    status: String,
    department: String,
    job_title: String,
    work_location: String,
    phone: String,
    email: String,
    hired_on: Option<String>,
    left_on: Option<String>,
    user_id: Option<Uuid>,
    organization_id: Option<Uuid>,
    contact_id: Option<Uuid>,
    contract_reference: String,
    contract_start: Option<String>,
    contract_end: Option<String>,
    version: i64,
    nationality: String,
    date_of_birth: Option<String>,
    residence_class: String,
    residence_basis: String,
    residential_address: String,
    emergency_name: String,
    emergency_phone: String,
    registration_id: Option<Uuid>,
    branch_id: Option<Uuid>,
    vertical_id: Option<Uuid>,
    identity_confirmed: bool,
}

#[derive(sqlx::FromRow)]
struct HeldRow {
    id: Uuid,
    staff_id: Uuid,
    code: String,
    review_state: String,
    revoked: bool,
    expiry_state: String,
    expiry_date: Option<String>,
    valid_from: Option<String>,
    predecessor_id: Option<Uuid>,
    sensitivity: String,
}

fn sees_personal(scope: &Scope, staff_user: Option<Uuid>, account: Uuid) -> bool {
    crate::password::allows(&scope.role, "view_personal_documents")
        || (crate::password::allows(&scope.role, "view_own_staff") && staff_user == Some(account))
}

fn sees_salary(scope: &Scope, staff_user: Option<Uuid>, account: Uuid) -> bool {
    crate::password::allows(&scope.role, "view_salary_documents")
        || (crate::password::allows(&scope.role, "view_own_staff") && staff_user == Some(account))
}

async fn fetch_staff(
    pool: &PgPool,
    scope: &Scope,
    only: Option<Uuid>,
) -> Result<Vec<StaffRow>, ApiError> {
    sqlx::query_as(
        "SELECT id, staff_number, name, status, department, job_title, work_location, phone, email,
                hired_on::text AS hired_on, left_on::text AS left_on, user_id, organization_id,
                contact_id, contract_reference, contract_start::text AS contract_start,
                contract_end::text AS contract_end, version, nationality,
                date_of_birth::text AS date_of_birth, residence_class, residence_basis,
                residential_address, emergency_name, emergency_phone, registration_id, branch_id,
                vertical_id, identity_confirmed
         FROM staff_members
         WHERE company_id = $1 AND ($2::uuid IS NULL OR id = $2)
         ORDER BY lower(name), staff_number",
    )
    .bind(scope.company_id)
    .bind(only)
    .fetch_all(pool)
    .await
    .map_err(ApiError::from)
}

async fn fetch_staff_rules(
    pool: &PgPool,
    company_id: Uuid,
) -> Result<Vec<StaffRequirement>, ApiError> {
    let rows = sqlx::query_as::<
        _,
        (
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
        "SELECT r.code, t.code, t.name, r.nationality_class, r.residence_basis, r.role_match,
                r.when_status, t.sensitivity
         FROM asset_requirement_rules r
         JOIN asset_document_types t ON t.id = r.document_type_id
         WHERE r.company_id = $1 AND r.active AND r.applies_to = 'staff' AND t.active",
    )
    .bind(company_id)
    .fetch_all(pool)
    .await?;
    Ok(rows
        .into_iter()
        .map(|row| StaffRequirement {
            code: row.0,
            type_code: row.1,
            type_name: row.2,
            nationality_class: row.3,
            residence_basis: row.4,
            role_match: row.5,
            when_status: row.6,
            sensitivity: row.7,
        })
        .collect())
}

async fn fetch_held(pool: &PgPool, company_id: Uuid) -> Result<Vec<HeldRow>, ApiError> {
    sqlx::query_as(
        "SELECT d.id, d.staff_id, t.code, d.review_state, (d.revoked_at IS NOT NULL) AS revoked,
                d.expiry_state, d.expiry_date::text AS expiry_date, d.valid_from::text AS valid_from,
                d.predecessor_id, t.sensitivity
         FROM asset_documents d
         JOIN asset_document_types t ON t.id = d.document_type_id
         WHERE d.company_id = $1 AND d.staff_id IS NOT NULL AND d.archived_at IS NULL",
    )
    .bind(company_id)
    .fetch_all(pool)
    .await
    .map_err(ApiError::from)
}

fn held_for(
    rows: &[HeldRow],
    staff_id: Uuid,
    today: CivilDate,
    salary: bool,
    personal: bool,
) -> Vec<HeldDocument> {
    let mine: Vec<&HeldRow> = rows
        .iter()
        .filter(|row| {
            row.staff_id == staff_id
                && (salary || row.sensitivity != "salary")
                && (personal || row.sensitivity != "personal")
        })
        .collect();
    let renewals: Vec<RenewalDoc> = mine
        .iter()
        .map(|row| RenewalDoc {
            id: row.id,
            predecessor_id: row.predecessor_id,
            review: row.review_state.clone(),
            revoked: row.revoked,
            valid_from: row.valid_from.as_deref().and_then(CivilDate::parse),
        })
        .collect();
    let superseded = superseded_ids(&renewals, today);
    mine.into_iter()
        .map(|row| HeldDocument {
            type_code: row.code.clone(),
            review: row.review_state.clone(),
            revoked: row.revoked,
            expiry_state: row.expiry_state.clone(),
            expiry: row.expiry_date.as_deref().and_then(CivilDate::parse),
            valid_from: row.valid_from.as_deref().and_then(CivilDate::parse),
            superseded: superseded.contains(&row.id),
        })
        .collect()
}

fn staff_json(
    scope: &Scope,
    account: Uuid,
    row: &StaffRow,
    rules: &[StaffRequirement],
    documents: &[HeldRow],
    today: CivilDate,
    detail: bool,
) -> Value {
    let personal = sees_personal(scope, row.user_id, account);
    let salary = sees_salary(scope, row.user_id, account);
    let rules: Vec<StaffRequirement> = rules
        .iter()
        .filter(|rule| match rule.sensitivity.as_str() {
            "salary" => salary,
            "personal" => personal,
            _ => true,
        })
        .cloned()
        .collect();
    let checklist = staff_checklist(
        &StaffProfile {
            residence_class: row.residence_class.clone(),
            residence_basis: row.residence_basis.clone(),
            job_title: row.job_title.clone(),
            status: row.status.clone(),
        },
        &rules,
        &held_for(documents, row.id, today, salary, personal),
        today,
    );
    let mut item = json!({
        "id": row.id,
        "staff_number": row.staff_number,
        "name": row.name,
        "status": row.status,
        "department": row.department,
        "job_title": row.job_title,
        "work_location": row.work_location,
        "vertical_id": row.vertical_id,
        "hired_on": row.hired_on,
        "left_on": row.left_on,
        "login_user": row.user_id.is_some(),
        "user_id": row.user_id,
        "document_status": profile_document_status(&checklist),
        "version": row.version,
        "identity_confirmed": row.identity_confirmed,
        "creates_login": false
    });
    if detail {
        item["organization_id"] = json!(row.organization_id);
        item["contact_id"] = json!(row.contact_id);
        item["contract_reference"] = json!(row.contract_reference);
        item["contract_start"] = json!(row.contract_start);
        item["contract_end"] = json!(row.contract_end);
        item["registration_id"] = json!(row.registration_id);
        item["branch_id"] = json!(row.branch_id);
        item["residence_class"] = json!(row.residence_class);
        item["residence_basis"] = json!(row.residence_basis);
        item["checklist"] = json!(
            checklist
                .iter()
                .map(|entry| json!({
                    "rule_code": entry.rule_code,
                    "document_type": entry.type_code,
                    "name": entry.type_name,
                    "state": entry.state,
                    "days_remaining": entry.days_remaining
                }))
                .collect::<Vec<_>>()
        );
        item["retention_note"] = json!(
            "Leaving keeps the file. The worker-file minimum is two years after the contract ends and is not the VAT period. Expiry does not delete documents."
        );
        if personal {
            item["phone"] = json!(row.phone);
            item["email"] = json!(row.email);
            item["nationality"] = json!(row.nationality);
            item["date_of_birth"] = json!(row.date_of_birth);
            item["residential_address"] = json!(row.residential_address);
            item["emergency_name"] = json!(row.emergency_name);
            item["emergency_phone"] = json!(row.emergency_phone);
        } else {
            item["personal_details"] = json!("hidden");
        }
    }
    item
}

async fn staff_page(
    pool: &PgPool,
    scope: &Scope,
    account: Uuid,
    query: &StaffQuery,
) -> Result<Value, ApiError> {
    let today = company_today(pool).await?;
    let rules = fetch_staff_rules(pool, scope.company_id).await?;
    let documents = fetch_held(pool, scope.company_id).await?;
    let search = query
        .search
        .clone()
        .unwrap_or_default()
        .to_ascii_lowercase();
    let rows = fetch_staff(pool, scope, None).await?;
    let mut matched = Vec::new();
    for row in rows {
        if !scope.can_see(row.vertical_id) && row.user_id != Some(account) {
            continue;
        }
        if query
            .status
            .as_deref()
            .is_some_and(|status| status != row.status)
        {
            continue;
        }
        if query
            .registration_id
            .is_some_and(|id| row.registration_id != Some(id))
        {
            continue;
        }
        if query
            .vertical
            .as_deref()
            .is_some_and(|value| value != "all")
        {
            let wanted = query.vertical.as_deref().unwrap_or("");
            let same = row.vertical_id.map(|id| id.to_string()) == Some(wanted.to_owned());
            if !same {
                continue;
            }
        }
        if !search.is_empty()
            && !row.name.to_ascii_lowercase().contains(&search)
            && !row.staff_number.to_ascii_lowercase().contains(&search)
        {
            continue;
        }
        let item = staff_json(scope, account, &row, &rules, &documents, today, false);
        if query
            .document_status
            .as_deref()
            .is_some_and(|status| item["document_status"] != status)
        {
            continue;
        }
        matched.push(item);
    }
    let total = matched.len();
    let limit = query.limit.unwrap_or(50).clamp(1, 100) as usize;
    let offset = query.offset.unwrap_or(0).max(0) as usize;
    let page = matched
        .into_iter()
        .skip(offset)
        .take(limit)
        .collect::<Vec<_>>();
    Ok(json!({
        "staff": page,
        "total": total,
        "limit": limit,
        "offset": offset
    }))
}

const LEGAL_FORMS: &[&str] = &[
    "wll",
    "spc",
    "bsc",
    "bsc_closed",
    "general_partnership",
    "limited_partnership",
    "individual",
    "foreign_branch",
    "sijili",
    "holding",
];

const REGISTRATION_STATUSES: &[&str] = &[
    "active",
    "inactive",
    "expired",
    "suspended",
    "cancelled",
    "under_liquidation",
];

#[derive(Deserialize)]
struct RegistrationBody {
    cr_number: String,
    base_number: Option<String>,
    branch_code: Option<String>,
    legal_name: String,
    name_ar: Option<String>,
    legal_form: Option<String>,
    activity: Option<String>,
    status: Option<String>,
    issue_date: Option<String>,
    expiry_date: Option<String>,
    legal_representative: Option<String>,
    representative_nationality: Option<String>,
    company_nationality: Option<String>,
    capital_bhd: Option<String>,
    commercial_address: Option<String>,
    po_box: Option<String>,
    phone: Option<String>,
    email: Option<String>,
    vat_account_number: Option<String>,
    authorized_signatory: Option<String>,
}

struct RegistrationDraft {
    cr_number: String,
    base_number: String,
    branch_code: String,
    legal_name: String,
    name_ar: String,
    legal_form: String,
    activity: String,
    status: String,
    issue_date: String,
    expiry_date: String,
    legal_representative: String,
    representative_nationality: String,
    company_nationality: String,
    capital_bhd: Option<String>,
    commercial_address: String,
    po_box: String,
    phone: String,
    email: String,
    vat_account_number: String,
    authorized_signatory: String,
}

#[derive(sqlx::FromRow)]
struct RegistrationRow {
    id: Uuid,
    cr_number: String,
    base_number: String,
    branch_code: String,
    legal_name: String,
    name_ar: String,
    legal_form: String,
    activity: String,
    status: String,
    issue_date: Option<String>,
    expiry_date: Option<String>,
    legal_representative: String,
    representative_nationality: String,
    company_nationality: String,
    capital_bhd: Option<String>,
    commercial_address: String,
    po_box: String,
    phone: String,
    email: String,
    vat_account_number: String,
    authorized_signatory: String,
}

fn registration_json(id: Uuid, draft: &RegistrationDraft) -> Value {
    json!({
        "id": id,
        "cr_number": draft.cr_number,
        "base_number": draft.base_number,
        "branch_code": draft.branch_code,
        "legal_name": draft.legal_name,
        "name_ar": draft.name_ar,
        "legal_form": draft.legal_form,
        "activity": draft.activity,
        "status": draft.status,
        "issue_date": draft.issue_date,
        "expiry_date": draft.expiry_date,
        "legal_representative": draft.legal_representative,
        "representative_nationality": draft.representative_nationality,
        "company_nationality": draft.company_nationality,
        "capital_bhd": draft.capital_bhd,
        "commercial_address": draft.commercial_address,
        "po_box": draft.po_box,
        "phone": draft.phone,
        "email": draft.email,
        "vat_account_number": draft.vat_account_number,
        "authorized_signatory": draft.authorized_signatory,
    })
}

fn row_json(row: RegistrationRow) -> Value {
    json!({
        "id": row.id,
        "cr_number": row.cr_number,
        "base_number": row.base_number,
        "branch_code": row.branch_code,
        "legal_name": row.legal_name,
        "name_ar": row.name_ar,
        "legal_form": row.legal_form,
        "activity": row.activity,
        "status": row.status,
        "issue_date": row.issue_date,
        "expiry_date": row.expiry_date,
        "legal_representative": row.legal_representative,
        "representative_nationality": row.representative_nationality,
        "company_nationality": row.company_nationality,
        "capital_bhd": row.capital_bhd,
        "commercial_address": row.commercial_address,
        "po_box": row.po_box,
        "phone": row.phone,
        "email": row.email,
        "vat_account_number": row.vat_account_number,
        "authorized_signatory": row.authorized_signatory,
    })
}

fn clipped(value: Option<&str>, max: usize, code: &'static str) -> Result<String, ApiError> {
    let text = value.unwrap_or("").trim();
    if text.chars().count() > max {
        return Err(ApiError::validation(code, "That entry is too long."));
    }
    Ok(text.to_owned())
}

fn required_date(
    value: Option<&str>,
    code: &'static str,
    message: &'static str,
) -> Result<String, ApiError> {
    let text = value.unwrap_or("").trim();
    if text.is_empty() || CivilDate::parse(text).is_none() {
        return Err(ApiError::validation(code, message));
    }
    Ok(text.to_owned())
}

fn optional_capital(value: Option<&str>) -> Result<Option<String>, ApiError> {
    let Some(text) = value.map(str::trim).filter(|text| !text.is_empty()) else {
        return Ok(None);
    };
    let mut parts = text.split('.');
    let whole = parts.next().unwrap_or("");
    let fraction = parts.next();
    let fraction_ok = match fraction {
        None => true,
        Some(part) => {
            !part.is_empty() && part.len() <= 3 && part.chars().all(|c| c.is_ascii_digit())
        }
    };
    if parts.next().is_some()
        || whole.is_empty()
        || whole.len() > 15
        || !whole.chars().all(|c| c.is_ascii_digit())
        || !fraction_ok
    {
        return Err(ApiError::validation(
            "capital_bhd",
            "Enter capital in Bahraini dinars, with up to three decimal places.",
        ));
    }
    Ok(Some(text.to_owned()))
}

fn optional_email(value: Option<&str>) -> Result<String, ApiError> {
    let text = clipped(value, 120, "email")?;
    if text.is_empty() {
        return Ok(text);
    }
    let Some(at) = text.find('@') else {
        return Err(ApiError::validation(
            "email",
            "Enter a valid email, or leave it blank.",
        ));
    };
    if at == 0
        || text.rfind('@') != Some(at)
        || at + 1 == text.len()
        || text.chars().any(char::is_whitespace)
    {
        return Err(ApiError::validation(
            "email",
            "Enter a valid email, or leave it blank.",
        ));
    }
    Ok(text)
}

fn optional_vat(value: Option<&str>) -> Result<String, ApiError> {
    let text = value.unwrap_or("").trim();
    if text.is_empty() {
        return Ok(String::new());
    }
    if text.len() != 15 || !text.chars().all(|character| character.is_ascii_digit()) {
        return Err(ApiError::validation(
            "vat_account_number",
            "A Bahrain VAT account number is 15 digits. Leave it blank when the company is not registered for VAT.",
        ));
    }
    Ok(text.to_owned())
}

fn split_registration(
    number: &str,
    base: &str,
    branch: &str,
) -> Result<(String, String), ApiError> {
    if !base.is_empty() || !number.contains('-') {
        return Ok((base.to_owned(), branch.to_owned()));
    }
    let Some((head, tail)) = number.split_once('-') else {
        return Ok((base.to_owned(), branch.to_owned()));
    };
    if head.is_empty() || tail.is_empty() {
        return Ok((String::new(), branch.to_owned()));
    }
    if head.chars().count() > 40 || tail.chars().count() > 20 {
        return Err(ApiError::validation(
            "cr_number",
            "Enter the base number and the branch number separately. The branch number is at most 20 characters.",
        ));
    }
    let branch = if branch.is_empty() {
        tail.to_owned()
    } else {
        branch.to_owned()
    };
    Ok((head.to_owned(), branch))
}

fn checked_registration(body: &RegistrationBody) -> Result<RegistrationDraft, ApiError> {
    let number = required(
        &body.cr_number,
        40,
        "cr_number",
        "Enter the commercial registration exactly, including any branch suffix.",
    )?;
    if number.chars().any(char::is_whitespace) {
        return Err(ApiError::validation(
            "cr_number",
            "Keep the registration text without spaces so leading zeros stay intact.",
        ));
    }
    let name = required(
        &body.legal_name,
        200,
        "legal_name",
        "Enter the registered name.",
    )?;
    let legal_form = required(
        body.legal_form.as_deref().unwrap_or(""),
        40,
        "legal_form",
        "Choose the legal form on the commercial registration.",
    )?;
    if !LEGAL_FORMS.contains(&legal_form.as_str()) {
        return Err(ApiError::validation(
            "legal_form",
            "Choose a Bahrain legal form.",
        ));
    }
    let issue = required_date(
        body.issue_date.as_deref(),
        "issue_date",
        "Enter the issue date on the commercial registration.",
    )?;
    let expiry = required_date(
        body.expiry_date.as_deref(),
        "expiry_date",
        "Enter the expiry date on the commercial registration.",
    )?;
    if expiry < issue {
        return Err(ApiError::validation(
            "expiry_date",
            "The expiry date is before the issue date.",
        ));
    }
    let representative = required(
        body.legal_representative.as_deref().unwrap_or(""),
        160,
        "legal_representative",
        "Enter the legal representative named on the commercial registration.",
    )?;
    let status_text = body.status.as_deref().unwrap_or("").trim();
    let status = if status_text.is_empty() {
        "active"
    } else {
        status_text
    };
    if !REGISTRATION_STATUSES.contains(&status) {
        return Err(ApiError::validation(
            "status",
            "Choose the registration status.",
        ));
    }
    let (base_number, branch_code) = split_registration(
        &number,
        &clipped(body.base_number.as_deref(), 40, "base_number")?,
        &clipped(body.branch_code.as_deref(), 20, "branch_code")?,
    )?;
    Ok(RegistrationDraft {
        cr_number: number,
        base_number,
        branch_code,
        legal_name: name,
        name_ar: clipped(body.name_ar.as_deref(), 200, "name_ar")?,
        legal_form,
        activity: clipped(body.activity.as_deref(), 200, "activity")?,
        status: status.to_owned(),
        issue_date: issue,
        expiry_date: expiry,
        legal_representative: representative,
        representative_nationality: clipped(
            body.representative_nationality.as_deref(),
            80,
            "representative_nationality",
        )?,
        company_nationality: clipped(
            body.company_nationality.as_deref(),
            80,
            "company_nationality",
        )?,
        capital_bhd: optional_capital(body.capital_bhd.as_deref())?,
        commercial_address: clipped(
            body.commercial_address.as_deref(),
            400,
            "commercial_address",
        )?,
        po_box: clipped(body.po_box.as_deref(), 20, "po_box")?,
        phone: clipped(body.phone.as_deref(), 40, "phone")?,
        email: optional_email(body.email.as_deref())?,
        vat_account_number: optional_vat(body.vat_account_number.as_deref())?,
        authorized_signatory: clipped(
            body.authorized_signatory.as_deref(),
            160,
            "authorized_signatory",
        )?,
    })
}

async fn list_registrations(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "view_company_documents").await?;
    let rows = sqlx::query_as::<_, RegistrationRow>(
        "SELECT id, cr_number, base_number, branch_code, legal_name, name_ar, legal_form, activity, status,
                issue_date::text AS issue_date, expiry_date::text AS expiry_date,
                legal_representative, representative_nationality, company_nationality,
                capital_bhd::text AS capital_bhd, commercial_address, po_box, phone, email,
                vat_account_number, authorized_signatory
         FROM company_registrations WHERE company_id = $1 ORDER BY cr_number",
    )
    .bind(scope.company_id)
    .fetch_all(&state.pool)
    .await?;
    Ok(Json(json!({
        "registrations": rows.into_iter().map(row_json).collect::<Vec<_>>(),
        "note": "A commercial registration is not permission to carry out a licensed activity. The issue date and expiry date are the dates on the certificate. Saving them does not renew the registration."
    })))
}

async fn create_registration(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Json(body): Json<RegistrationBody>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "manage_documents").await?;
    let draft = checked_registration(&body)?;
    let id = store_registration(&state.pool, scope.company_id, None, &draft).await?;
    Ok(Json(registration_json(id, &draft)))
}

async fn update_registration(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, registration_id)): Path<(Uuid, Uuid)>,
    Json(body): Json<RegistrationBody>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "manage_documents").await?;
    let draft = checked_registration(&body)?;
    let id =
        store_registration(&state.pool, scope.company_id, Some(registration_id), &draft).await?;
    Ok(Json(registration_json(id, &draft)))
}

async fn store_registration(
    pool: &PgPool,
    company_id: Uuid,
    registration_id: Option<Uuid>,
    draft: &RegistrationDraft,
) -> Result<Uuid, ApiError> {
    let capital = draft.capital_bhd.as_deref();
    if let Some(registration_id) = registration_id {
        let updated: Option<Uuid> = sqlx::query_scalar(
            "UPDATE company_registrations SET
                cr_number = $2, base_number = $3, branch_code = $4, legal_name = $5, name_ar = $6,
                legal_form = $7, activity = $8, status = $9, issue_date = $10::date,
                expiry_date = $11::date, legal_representative = $12, representative_nationality = $13,
                company_nationality = $14, capital_bhd = $15::numeric, commercial_address = $16,
                po_box = $17, phone = $18, email = $19, vat_account_number = $20,
                authorized_signatory = $21
             WHERE company_id = $1 AND id = $22
             RETURNING id",
        )
        .bind(company_id)
        .bind(&draft.cr_number)
        .bind(&draft.base_number)
        .bind(&draft.branch_code)
        .bind(&draft.legal_name)
        .bind(&draft.name_ar)
        .bind(&draft.legal_form)
        .bind(&draft.activity)
        .bind(&draft.status)
        .bind(&draft.issue_date)
        .bind(&draft.expiry_date)
        .bind(&draft.legal_representative)
        .bind(&draft.representative_nationality)
        .bind(&draft.company_nationality)
        .bind(capital)
        .bind(&draft.commercial_address)
        .bind(&draft.po_box)
        .bind(&draft.phone)
        .bind(&draft.email)
        .bind(&draft.vat_account_number)
        .bind(&draft.authorized_signatory)
        .bind(registration_id)
        .fetch_optional(pool)
        .await?;
        return updated.ok_or(ApiError::NotFound);
    }
    let id: Uuid = sqlx::query_scalar(
        "INSERT INTO company_registrations (
            company_id, cr_number, base_number, branch_code, legal_name, name_ar, legal_form,
            activity, status, issue_date, expiry_date, legal_representative,
            representative_nationality, company_nationality, capital_bhd, commercial_address,
            po_box, phone, email, vat_account_number, authorized_signatory
        ) VALUES (
            $1, $2, $3, $4, $5, $6, $7,
            $8, $9, $10::date, $11::date, $12,
            $13, $14, $15::numeric, $16,
            $17, $18, $19, $20, $21
        ) RETURNING id",
    )
    .bind(company_id)
    .bind(&draft.cr_number)
    .bind(&draft.base_number)
    .bind(&draft.branch_code)
    .bind(&draft.legal_name)
    .bind(&draft.name_ar)
    .bind(&draft.legal_form)
    .bind(&draft.activity)
    .bind(&draft.status)
    .bind(&draft.issue_date)
    .bind(&draft.expiry_date)
    .bind(&draft.legal_representative)
    .bind(&draft.representative_nationality)
    .bind(&draft.company_nationality)
    .bind(capital)
    .bind(&draft.commercial_address)
    .bind(&draft.po_box)
    .bind(&draft.phone)
    .bind(&draft.email)
    .bind(&draft.vat_account_number)
    .bind(&draft.authorized_signatory)
    .fetch_one(pool)
    .await?;
    Ok(id)
}

async fn list_branches(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "view_company_documents").await?;
    let rows = sqlx::query_as::<_, (Uuid, Uuid, String, String)>(
        "SELECT id, registration_id, branch_code, name FROM company_branches
         WHERE company_id = $1 ORDER BY branch_code",
    )
    .bind(scope.company_id)
    .fetch_all(&state.pool)
    .await?;
    Ok(Json(json!({"branches": rows.into_iter().map(|row| json!({
        "id": row.0, "registration_id": row.1, "branch_code": row.2, "name": row.3
    })).collect::<Vec<_>>()})))
}

#[derive(Deserialize)]
struct BranchBody {
    registration_id: Uuid,
    branch_code: String,
    name: Option<String>,
}

async fn create_branch(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Json(body): Json<BranchBody>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "manage_documents").await?;
    let code = required(
        &body.branch_code,
        20,
        "branch_code",
        "Enter the branch code exactly.",
    )?;
    let id: Uuid = sqlx::query_scalar(
        "INSERT INTO company_branches (company_id, registration_id, branch_code, name)
         VALUES ($1, $2, $3, $4) RETURNING id",
    )
    .bind(scope.company_id)
    .bind(body.registration_id)
    .bind(&code)
    .bind(body.name.unwrap_or_default().trim())
    .fetch_one(&state.pool)
    .await?;
    Ok(Json(json!({"id": id})))
}

async fn list_premises(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "view_company_documents").await?;
    let rows = sqlx::query_as::<_, (Uuid, Option<Uuid>, String, String)>(
        "SELECT id, branch_id, name, address FROM company_premises WHERE company_id = $1 ORDER BY name",
    )
    .bind(scope.company_id)
    .fetch_all(&state.pool)
    .await?;
    Ok(Json(json!({"premises": rows.into_iter().map(|row| json!({
        "id": row.0, "branch_id": row.1, "name": row.2, "address": row.3
    })).collect::<Vec<_>>()})))
}

#[derive(Deserialize)]
struct PremisesBody {
    branch_id: Option<Uuid>,
    name: String,
    address: Option<String>,
}

async fn create_premises(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Json(body): Json<PremisesBody>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "manage_documents").await?;
    let name = required(&body.name, 160, "name", "Enter the premises name.")?;
    let id: Uuid = sqlx::query_scalar(
        "INSERT INTO company_premises (company_id, branch_id, name, address) VALUES ($1, $2, $3, $4) RETURNING id",
    )
    .bind(scope.company_id)
    .bind(body.branch_id)
    .bind(&name)
    .bind(body.address.unwrap_or_default().trim())
    .fetch_one(&state.pool)
    .await?;
    Ok(Json(json!({"id": id})))
}

#[derive(Deserialize)]
struct RecordQuery {
    view: Option<String>,
    search: Option<String>,
    staff_id: Option<Uuid>,
    document_type: Option<String>,
    limit: Option<i64>,
    offset: Option<i64>,
}

#[derive(sqlx::FromRow)]
struct ListedDocument {
    id: Uuid,
    type_name: String,
    document_type: String,
    expiry_state: String,
    expiry_date: Option<String>,
    valid_from: Option<String>,
    review_state: String,
    personal: bool,
    salary_related: bool,
    staff_id: Option<Uuid>,
    staff_name: Option<String>,
    reference_number: String,
    staff_vertical_id: Option<Uuid>,
    staff_user_id: Option<Uuid>,
    asset_vertical_id: Option<Uuid>,
    stored_vertical_id: Option<Uuid>,
    company_scope: bool,
    subject_user_id: Option<Uuid>,
    asset_id: Option<Uuid>,
}

async fn list_record_documents(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<RecordQuery>,
) -> Result<Json<Value>, ApiError> {
    let view = query.view.as_deref().unwrap_or("staff");
    let permission = match view {
        "company" => "view_company_documents",
        "fleet" => "view_company",
        _ => "view_staff",
    };
    let scope = authorize(&state, &account, company_id, permission).await?;
    let today = company_today(&state.pool).await?;
    let rows = sqlx::query_as::<_, ListedDocument>(
        "SELECT d.id, t.name AS type_name, t.code AS document_type, d.expiry_state,
                d.expiry_date::text AS expiry_date, d.valid_from::text AS valid_from,
                d.review_state, d.personal, d.salary_related, d.staff_id, s.name AS staff_name,
                COALESCE(d.reference_number, '') AS reference_number,
                s.vertical_id AS staff_vertical_id, s.user_id AS staff_user_id,
                a.vertical_id AS asset_vertical_id, d.vertical_id AS stored_vertical_id,
                d.company_scope, d.subject_user_id, d.asset_id
         FROM asset_documents d
         JOIN asset_document_types t ON t.id = d.document_type_id
         LEFT JOIN staff_members s ON s.id = d.staff_id AND s.company_id = d.company_id
         LEFT JOIN assets a ON a.id = d.asset_id AND a.company_id = d.company_id
         WHERE d.company_id = $1 AND d.archived_at IS NULL
           AND (
                ($2 = 'staff' AND d.staff_id IS NOT NULL)
                OR ($2 = 'company' AND d.company_scope)
                OR ($2 = 'fleet' AND d.asset_id IS NOT NULL)
           )
           AND ($3::uuid IS NULL OR d.staff_id = $3)
         ORDER BY t.name, d.created_at DESC",
    )
    .bind(scope.company_id)
    .bind(view)
    .bind(query.staff_id)
    .fetch_all(&state.pool)
    .await?;
    let ids: Vec<Uuid> = rows.iter().map(|row| row.id).collect();
    let mut filing = std::collections::HashMap::<
        Uuid,
        (String, String, String, Option<String>, Option<Uuid>),
    >::new();
    if !ids.is_empty() {
        let extras =
            sqlx::query_as::<_, (Uuid, String, String, String, Option<String>, Option<Uuid>)>(
                "SELECT d.id, COALESCE(d.title, ''), COALESCE(d.issuer_name, ''),
                    COALESCE(r.cr_number || ' ' || r.legal_name, ''),
                    d.notice_deadline::text, d.registration_id
             FROM asset_documents d
             LEFT JOIN company_registrations r
               ON r.id = d.registration_id AND r.company_id = d.company_id
             WHERE d.company_id = $1 AND d.id = ANY($2)",
            )
            .bind(scope.company_id)
            .bind(&ids)
            .fetch_all(&state.pool)
            .await?;
        for extra in extras {
            filing.insert(extra.0, (extra.1, extra.2, extra.3, extra.4, extra.5));
        }
    }
    let search = query.search.unwrap_or_default().to_ascii_lowercase();
    let mut items = Vec::new();
    for row in rows {
        let material = crate::document_access::DocumentMaterial {
            company_id: scope.company_id,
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
        };
        if !crate::document_access::can_see(&scope, account.id, &material) {
            continue;
        }
        if query
            .document_type
            .as_deref()
            .is_some_and(|code| code != row.document_type)
        {
            continue;
        }
        let file = filing.get(&row.id);
        let title = file.map(|item| item.0.as_str()).unwrap_or("");
        let counterparty = file.map(|item| item.1.as_str()).unwrap_or("");
        if !search.is_empty()
            && !row.type_name.to_ascii_lowercase().contains(&search)
            && !row
                .staff_name
                .clone()
                .unwrap_or_default()
                .to_ascii_lowercase()
                .contains(&search)
            && !row.reference_number.to_ascii_lowercase().contains(&search)
            && !title.to_ascii_lowercase().contains(&search)
            && !counterparty.to_ascii_lowercase().contains(&search)
        {
            continue;
        }
        let days = if row.expiry_state == "dated" {
            row.expiry_date
                .as_deref()
                .and_then(CivilDate::parse)
                .map(|date| today.days_until(date))
        } else {
            None
        };
        items.push(json!({
            "id": row.id,
            "type_name": row.type_name,
            "document_type": row.document_type,
            "expiry_state": row.expiry_state,
            "expiry_date": row.expiry_date,
            "valid_from": row.valid_from,
            "review_state": row.review_state,
            "staff_id": row.staff_id,
            "staff_name": row.staff_name,
            "reference_number": if row.personal { json!(mask_identifier(&row.reference_number)) } else { json!(row.reference_number) },
            "days_remaining": days,
            "title": title,
            "issuer_name": counterparty,
            "registration_label": file.map(|item| item.2.clone()).unwrap_or_default(),
            "notice_deadline": file.and_then(|item| item.3.clone()),
            "registration_id": file.and_then(|item| item.4),
            "authenticity": "Shown dates are the ones saved on the record. They are not a government result."
        }));
    }
    let total = items.len();
    let limit = query.limit.unwrap_or(50).clamp(1, 100) as usize;
    let offset = query.offset.unwrap_or(0).max(0) as usize;
    let page = items
        .into_iter()
        .skip(offset)
        .take(limit)
        .collect::<Vec<_>>();
    Ok(Json(
        json!({"documents": page, "total": total, "view": view}),
    ))
}

#[derive(Deserialize)]
struct ExportBody {
    document_ids: Vec<Uuid>,
}

async fn export_documents(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Json(body): Json<ExportBody>,
) -> Result<axum::response::Response, ApiError> {
    let scope = authorize(&state, &account, company_id, "export_documents").await?;
    if body.document_ids.len() > 100 {
        return Err(ApiError::validation(
            "document_ids",
            "Export up to 100 documents at a time.",
        ));
    }
    let mut archive = zip::ZipWriter::new(std::io::Cursor::new(Vec::new()));
    let options =
        zip::write::SimpleFileOptions::default().compression_method(zip::CompressionMethod::Stored);
    let mut manifest = Vec::new();
    for document_id in body.document_ids {
        let material =
            match crate::document_access::load(&state.pool, scope.company_id, document_id).await {
                Ok(material) => material,
                Err(_) => {
                    manifest.push(json!({"document_id": document_id, "status": "missing"}));
                    continue;
                }
            };
        let Some(material) = material else {
            manifest.push(json!({"document_id": document_id, "status": "missing"}));
            continue;
        };
        if !crate::document_access::allows_action(
            &scope,
            account.id,
            &material,
            crate::document_access::DocumentAction::Export,
        ) {
            manifest.push(json!({"document_id": document_id, "status": "missing"}));
            continue;
        }
        let files = sqlx::query_as::<_, (Uuid, String)>(
            "SELECT id, file_name FROM document_attachments
             WHERE company_id = $1 AND source_kind = 'asset_document' AND source_id = $2 AND availability = 'available'",
        )
        .bind(scope.company_id)
        .bind(document_id)
        .fetch_all(&state.pool)
        .await?;
        if files.is_empty() {
            manifest.push(json!({"document_id": document_id, "status": "no_file"}));
            continue;
        }
        for (file_id, file_name) in files {
            match crate::attachments::download(
                &state.pool,
                state.files.as_ref(),
                scope.company_id,
                file_id,
            )
            .await
            {
                Ok(download) => {
                    let bytes = if let Some(bytes) = download.bytes {
                        bytes
                    } else if let Some(mut file) = download.file {
                        let mut bytes = Vec::new();
                        std::io::Read::read_to_end(&mut file, &mut bytes)
                            .map_err(|_| ApiError::Unavailable)?;
                        bytes
                    } else {
                        manifest.push(json!({"document_id": document_id, "file_id": file_id, "status": "unreadable"}));
                        continue;
                    };
                    let path = format!("{document_id}/{file_name}");
                    archive
                        .start_file(&path, options)
                        .map_err(|_| ApiError::Unavailable)?;
                    std::io::Write::write_all(&mut archive, &bytes)
                        .map_err(|_| ApiError::Unavailable)?;
                    manifest.push(json!({"document_id": document_id, "file_id": file_id, "name": file_name, "status": "included"}));
                }
                Err(_) => manifest.push(
                    json!({"document_id": document_id, "file_id": file_id, "status": "failed"}),
                ),
            }
        }
    }
    let manifest_bytes = serde_json::to_vec_pretty(&json!({
        "files": manifest,
        "note": "A file omitted above was not included. This archive is not a government verification."
    }))
    .unwrap_or_default();
    archive
        .start_file("manifest.json", options)
        .map_err(|_| ApiError::Unavailable)?;
    std::io::Write::write_all(&mut archive, &manifest_bytes).map_err(|_| ApiError::Unavailable)?;
    let cursor = archive.finish().map_err(|_| ApiError::Unavailable)?;
    Ok(axum::response::Response::builder()
        .header(axum::http::header::CONTENT_TYPE, "application/zip")
        .header(
            axum::http::header::CONTENT_DISPOSITION,
            "attachment; filename=\"documents.zip\"",
        )
        .body(axum::body::Body::from(cursor.into_inner()))
        .map_err(|_| ApiError::Unavailable)?)
}

async fn list_retention(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "view_company").await?;
    let rows = sqlx::query_as::<
        _,
        (
            String,
            String,
            Option<i32>,
            String,
            String,
            String,
            Option<String>,
            String,
        ),
    >(
        "SELECT code, name, years, count_from, source_title, source_url, verified_on::text, note
         FROM document_retention_policies WHERE company_id = $1 ORDER BY code",
    )
    .bind(scope.company_id)
    .fetch_all(&state.pool)
    .await?;
    Ok(Json(json!({
        "policies": rows.into_iter().map(|row| json!({
            "code": row.0, "name": row.1, "years": row.2, "count_from": row.3,
            "source_title": row.4, "source_url": row.5, "verified_on": row.6, "note": row.7
        })).collect::<Vec<_>>(),
        "note": "These periods are not the same. Expiry of a permit does not dispose of the file. A legal hold blocks disposal."
    })))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn google_sheets_is_not_reported_as_working() {
        let status = google_sheets_status();
        assert_eq!(status["available"], false);
        assert_eq!(status["verified"], false);
        assert_eq!(status["uploads_records"], false);
        assert_eq!(status["requires_public_sheet"], false);
        let detail = status["detail"].as_str().unwrap();
        assert!(detail.contains("has not been verified"));
        assert!(detail.contains("not uploaded to Google"));
    }

    fn full_registration() -> RegistrationBody {
        RegistrationBody {
            cr_number: "68542-01".to_owned(),
            base_number: None,
            branch_code: None,
            legal_name: "Example Company W.L.L.".to_owned(),
            name_ar: Some("مثال".to_owned()),
            legal_form: Some("wll".to_owned()),
            activity: Some("Real estate".to_owned()),
            status: Some("active".to_owned()),
            issue_date: Some("2020-03-01".to_owned()),
            expiry_date: Some("2026-03-01".to_owned()),
            legal_representative: Some("Legal Representative".to_owned()),
            representative_nationality: Some("Bahraini".to_owned()),
            company_nationality: Some("Bahraini".to_owned()),
            capital_bhd: Some("1000.000".to_owned()),
            commercial_address: Some(
                "Office 12, Building 656, Road 3625, Block 336, Adliya".to_owned(),
            ),
            po_box: Some("1234".to_owned()),
            phone: Some("+97338814222".to_owned()),
            email: Some("info@example.com".to_owned()),
            vat_account_number: Some("123456789012345".to_owned()),
            authorized_signatory: Some("Authorized Signatory".to_owned()),
        }
    }

    #[test]
    fn a_bahrain_registration_keeps_the_issue_and_expiry_dates() {
        let draft = checked_registration(&full_registration()).unwrap();
        assert_eq!(draft.base_number, "68542");
        assert_eq!(draft.branch_code, "01");
        assert_eq!(draft.issue_date, "2020-03-01");
        assert_eq!(draft.expiry_date, "2026-03-01");
        assert_eq!(draft.legal_form, "wll");
        assert_eq!(draft.vat_account_number, "123456789012345");
    }

    #[test]
    fn company_details_reject_a_missing_expiry_and_a_short_vat_number() {
        let mut body = full_registration();
        body.expiry_date = None;
        assert!(matches!(
            checked_registration(&body),
            Err(ApiError::Validation {
                code: "expiry_date",
                ..
            })
        ));

        body = full_registration();
        body.expiry_date = Some("2019-01-01".to_owned());
        assert!(matches!(
            checked_registration(&body),
            Err(ApiError::Validation {
                code: "expiry_date",
                ..
            })
        ));

        body = full_registration();
        body.issue_date = None;
        assert!(matches!(
            checked_registration(&body),
            Err(ApiError::Validation {
                code: "issue_date",
                ..
            })
        ));

        body = full_registration();
        body.vat_account_number = Some("12345".to_owned());
        assert!(matches!(
            checked_registration(&body),
            Err(ApiError::Validation {
                code: "vat_account_number",
                ..
            })
        ));

        body = full_registration();
        body.legal_form = Some("llc".to_owned());
        assert!(matches!(
            checked_registration(&body),
            Err(ApiError::Validation {
                code: "legal_form",
                ..
            })
        ));
    }

    #[test]
    fn a_sheet_row_number_is_not_a_source_identity() {
        assert!(sheet_source_key("sheet", "Bills", "").is_err());
        let first = sheet_source_key("sheet-1", "Bills", "SUP-100").unwrap();
        let moved = sheet_source_key("sheet-1", "Bills", "SUP-100").unwrap();
        assert_eq!(first, moved);
        assert_ne!(
            sheet_source_key("sheet-1", "Bills", "SUP-100").unwrap(),
            sheet_source_key("sheet-1", "Bills", "SUP-101").unwrap()
        );
    }
}
