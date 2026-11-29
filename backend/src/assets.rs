//! Company asset register, vehicles, documents, assignments, and reminders.
//!
//! Saving an asset does not post a journal. Depreciation and disposal
//! journals are not calculated here. Uploading a file does not confirm a
//! certificate, pass an inspection, or make an asset fit for use.

use std::collections::{BTreeMap, BTreeSet};

use sha2::{Digest, Sha256};

use axum::extract::{Multipart, Path, Query, State};
use axum::routing::{get, post};
use axum::{Json, Router};
use rust_decimal::Decimal;
use serde::Deserialize;
use serde_json::{Map, Value, json};
use sqlx::{PgPool, Postgres, Transaction};
use uuid::Uuid;

use crate::access::{self, RowFilter, Scope, View};
use crate::api_error::{self, ApiError, like_pattern, optional_date};
use crate::assets_rules::{
    Applicability, CivilDate, DocumentState, InspectionView, RenewalDoc, RequirementGap, RuleFacts,
    VehicleFacts, allocation_fits, bahrain_local_date, expiry_presentation,
    failed_inspection_active, identity_match, insurance_cover, lifecycle, normalize_identifier,
    notice_offset, offsets_due, renewal_gap, renewal_task_key, requirement_gap, rule_applies,
    schedule_due, suggest_from_text, suggest_personnel_text, summary_badge, superseded_ids,
};
use crate::extract::CurrentAccount;
use crate::session::Account;
use crate::state::ApiState;

pub fn routes() -> Router<ApiState> {
    Router::new()
        .route(
            "/companies/{company_id}/assets",
            get(list_assets).post(create_asset),
        )
        .route(
            "/companies/{company_id}/assets/{asset_id}",
            get(get_asset).put(update_asset),
        )
        .route(
            "/companies/{company_id}/assets/{asset_id}/readings",
            post(add_reading),
        )
        .route(
            "/companies/{company_id}/assets/{asset_id}/costs",
            get(asset_costs),
        )
        .route(
            "/companies/{company_id}/asset-categories",
            get(list_categories).post(save_category),
        )
        .route(
            "/companies/{company_id}/asset-categories/{category_id}",
            axum::routing::put(update_category),
        )
        .route(
            "/companies/{company_id}/asset-assignments",
            get(list_assignments).post(create_assignment),
        )
        .route(
            "/companies/{company_id}/asset-assignments/{assignment_id}/return",
            post(return_assignment),
        )
        .route(
            "/companies/{company_id}/asset-maintenance",
            get(list_maintenance).post(create_maintenance),
        )
        .route(
            "/companies/{company_id}/asset-maintenance/{maintenance_id}",
            axum::routing::put(update_maintenance),
        )
        .route(
            "/companies/{company_id}/asset-document-types",
            get(list_types).post(create_type),
        )
        .route(
            "/companies/{company_id}/asset-document-types/{type_id}",
            axum::routing::put(update_type),
        )
        .route(
            "/companies/{company_id}/asset-requirement-rules",
            get(list_rules).post(create_rule),
        )
        .route(
            "/companies/{company_id}/asset-settings",
            get(get_settings).put(save_settings),
        )
        .route(
            "/companies/{company_id}/asset-documents",
            get(list_documents).post(create_document),
        )
        .route(
            "/companies/{company_id}/asset-documents/{document_id}",
            get(get_document).put(update_document),
        )
        .route(
            "/companies/{company_id}/asset-documents/{document_id}/review",
            post(review_document),
        )
        .route(
            "/companies/{company_id}/asset-documents/{document_id}/archive",
            post(archive_document),
        )
        .route(
            "/companies/{company_id}/asset-documents/{document_id}/hold",
            post(hold_document),
        )
        .route(
            "/companies/{company_id}/asset-documents/suggest",
            post(suggest_document),
        )
        .route(
            "/companies/{company_id}/asset-documents/suggest-file",
            post(suggest_file),
        )
        .route(
            "/companies/{company_id}/asset-documents/suggest-vehicle-files",
            post(suggest_vehicle_files),
        )
        .route(
            "/companies/{company_id}/asset-documents/local-model",
            get(local_model_status),
        )
        .route(
            "/companies/{company_id}/document-readings/{reading_id}",
            get(reading_text).post(reclassify_reading),
        )
        .route("/companies/{company_id}/asset-renewals", get(renewal_list))
        .route("/companies/{company_id}/asset-dashboard", get(dashboard))
        .route("/companies/{company_id}/asset-reports", get(reports))
        .route(
            "/companies/{company_id}/asset-cost-allocations",
            post(add_allocation),
        )
        .route(
            "/companies/{company_id}/asset-cost-allocations/{allocation_id}/release",
            post(release_allocation),
        )
        .route("/companies/{company_id}/asset-waivers", post(add_waiver))
        .route(
            "/companies/{company_id}/asset-reminders/run",
            post(run_reminders),
        )
}

#[derive(Deserialize)]
struct ListQuery {
    search: Option<String>,
    status: Option<String>,
    category_id: Option<Uuid>,
    vertical: Option<String>,
    vehicles: Option<String>,
    bucket: Option<String>,
}

#[derive(Deserialize)]
struct AssetBody {
    reference: String,
    name: String,
    category_id: Uuid,
    description: Option<String>,
    vertical_id: Option<Uuid>,
    ownership_class: Option<String>,
    manufacturer: Option<String>,
    model: Option<String>,
    serial_number: Option<String>,
    location: Option<String>,
    responsible_user_id: Option<Uuid>,
    acquisition_date: Option<String>,
    supplier_organization_id: Option<Uuid>,
    purchase_bill_id: Option<Uuid>,
    purchase_line_id: Option<Uuid>,
    warranty_until: Option<String>,
    warranty_no_expiry: Option<bool>,
    warranty_notes: Option<String>,
    status: Option<String>,
    version: Option<i64>,
    ownership_reason: Option<String>,
    vehicle: Option<VehicleBody>,
}

#[derive(Deserialize)]
struct VehicleBody {
    plate_number: Option<String>,
    registration_category: Option<String>,
    chassis_vin: Option<String>,
    make: Option<String>,
    model: Option<String>,
    manufacture_year: Option<i32>,
    manufacture_date: Option<String>,
    fuel_type: Option<String>,
    odometer: Option<String>,
    odometer_unit: Option<String>,
    lease_contract_reference: Option<String>,
    finance_contract_reference: Option<String>,
    reading_note: Option<String>,
}

async fn list_assets(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<ListQuery>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "view_company").await?;
    let filter = scope.list_filter(View::parse(query.vertical.as_deref())?)?;
    let vehicles = query.vehicles.as_deref() == Some("yes");
    let rows = fetch_assets(
        &state.pool,
        &scope,
        &filter,
        like_pattern(query.search.as_deref()),
        blank_none(query.status.as_deref()),
        query.category_id,
        vehicles,
    )
    .await?;
    Ok(Json(json!({
        "assets": rows,
        "scope": access_scope(&scope, &filter)
    })))
}

async fn create_asset(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Json(body): Json<AssetBody>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let id = write_asset(&state.pool, &scope, account.id, None, body).await?;
    schedule_reminders(&state.pool);
    Ok(Json(load_asset(&state.pool, &scope, account.id, id).await?))
}

async fn update_asset(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, asset_id)): Path<(Uuid, Uuid)>,
    Json(body): Json<AssetBody>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    write_asset(&state.pool, &scope, account.id, Some(asset_id), body).await?;
    schedule_reminders(&state.pool);
    Ok(Json(
        load_asset(&state.pool, &scope, account.id, asset_id).await?,
    ))
}

async fn get_asset(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, asset_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "view_company").await?;
    Ok(Json(
        load_asset(&state.pool, &scope, account.id, asset_id).await?,
    ))
}

async fn write_asset(
    pool: &PgPool,
    scope: &Scope,
    actor: Uuid,
    existing: Option<Uuid>,
    body: AssetBody,
) -> Result<Uuid, ApiError> {
    let reference = required(
        &body.reference,
        80,
        "asset_reference",
        "Enter an asset reference of up to 80 characters.",
    )?;
    let name = required(
        &body.name,
        200,
        "asset_name",
        "Enter an asset name of up to 200 characters.",
    )?;
    let description = optional_text(
        body.description.as_deref(),
        4000,
        "asset_description",
        "The description is too long.",
    )?;
    let ownership = one_of(
        body.ownership_class.as_deref().unwrap_or("owned"),
        &["owned", "leased", "rented"],
        "ownership_class",
        "Choose owned, leased, or rented.",
    )?;
    let status = one_of(
        body.status.as_deref().unwrap_or("available"),
        &[
            "available",
            "assigned",
            "under_maintenance",
            "retired",
            "disposed",
        ],
        "asset_status",
        "Choose a status from the list.",
    )?;
    let manufacturer = optional_text(
        body.manufacturer.as_deref(),
        120,
        "manufacturer",
        "The manufacturer name is too long.",
    )?;
    let model = optional_text(
        body.model.as_deref(),
        120,
        "model",
        "The model name is too long.",
    )?;
    let serial = optional_text(
        body.serial_number.as_deref(),
        80,
        "serial_number",
        "The serial number is too long.",
    )?;
    let location = optional_text(
        body.location.as_deref(),
        200,
        "location",
        "The location is too long.",
    )?;
    let warranty_notes = optional_text(
        body.warranty_notes.as_deref(),
        2000,
        "warranty_notes",
        "The warranty note is too long.",
    )?;
    let acquisition = optional_date(body.acquisition_date.as_deref())?;
    let warranty_until = optional_date(body.warranty_until.as_deref())?;
    let warranty_no_expiry = body.warranty_no_expiry.unwrap_or(false);
    if warranty_no_expiry && warranty_until.is_some() {
        return Err(ApiError::validation(
            "warranty_date",
            "A warranty with no expiry does not also have an expiry date.",
        ));
    }
    scope.require_writable(pool, body.vertical_id).await?;
    let kind = category_kind(pool, scope.company_id, body.category_id).await?;
    if let Some(user) = body.responsible_user_id {
        require_member(pool, scope.company_id, user).await?;
    }
    if let Some(supplier) = body.supplier_organization_id {
        require_party(pool, scope.company_id, supplier).await?;
    }
    require_posted_line(
        pool,
        scope.company_id,
        body.purchase_bill_id,
        body.purchase_line_id,
    )
    .await?;
    if kind != "vehicle" && body.vehicle.is_some() {
        return Err(ApiError::validation(
            "vehicle_details",
            "Vehicle details belong on an asset in a vehicle category.",
        ));
    }
    let mut tx = pool.begin().await?;
    let id = if let Some(id) = existing {
        let current = sqlx::query_as::<_, (String, i64, Option<Uuid>)>(
            "SELECT ownership_class, version, vertical_id FROM assets WHERE id = $1 AND company_id = $2 FOR UPDATE",
        )
        .bind(id)
        .bind(scope.company_id)
        .fetch_optional(&mut *tx)
        .await?
        .ok_or(ApiError::NotFound)?;
        scope.require_visible(current.2)?;
        let version = body.version.ok_or(ApiError::validation(
            "asset_version",
            "Save this asset again. It was opened without its current version.",
        ))?;
        if version != current.1 {
            return Err(ApiError::conflict(
                "asset_version",
                "This asset was saved by someone else. Reload it and try again.",
            ));
        }
        if current.0 != ownership {
            let reason = required(
                body.ownership_reason.as_deref().unwrap_or(""),
                400,
                "ownership_reason",
                "Changing owned, leased, or rented needs a reason of at least 8 characters. An assignment does not change ownership.",
            )?;
            if reason.chars().count() < 8 {
                return Err(ApiError::validation(
                    "ownership_reason",
                    "Changing owned, leased, or rented needs a reason of at least 8 characters.",
                ));
            }
            sqlx::query(
                "INSERT INTO asset_ownership_events
                    (company_id, asset_id, from_class, to_class, reason, actor_user_id)
                 VALUES ($1, $2, $3, $4, $5, $6)",
            )
            .bind(scope.company_id)
            .bind(id)
            .bind(&current.0)
            .bind(&ownership)
            .bind(&reason)
            .bind(actor)
            .execute(&mut *tx)
            .await?;
        }
        let saved = sqlx::query_scalar::<_, Uuid>(
            "UPDATE assets SET
                vertical_id = $3, category_id = $4, reference = $5, name = $6, description = $7,
                ownership_class = $8, manufacturer = $9, model = $10, serial_number = $11,
                location = $12, responsible_user_id = $13, acquisition_date = $14::date,
                supplier_organization_id = $15, purchase_bill_id = $16, purchase_line_id = $17,
                warranty_until = $18::date, warranty_no_expiry = $19, warranty_notes = $20,
                status = $21, version = version + 1, updated_at = now()
             WHERE id = $1 AND company_id = $2 AND version = $22
             RETURNING id",
        )
        .bind(id)
        .bind(scope.company_id)
        .bind(body.vertical_id)
        .bind(body.category_id)
        .bind(&reference)
        .bind(&name)
        .bind(&description)
        .bind(&ownership)
        .bind(&manufacturer)
        .bind(&model)
        .bind(&serial)
        .bind(&location)
        .bind(body.responsible_user_id)
        .bind(&acquisition)
        .bind(body.supplier_organization_id)
        .bind(body.purchase_bill_id)
        .bind(body.purchase_line_id)
        .bind(&warranty_until)
        .bind(warranty_no_expiry)
        .bind(&warranty_notes)
        .bind(&status)
        .bind(version)
        .fetch_optional(&mut *tx)
        .await?
        .ok_or(ApiError::conflict(
            "asset_version",
            "This asset was saved by someone else. Reload it and try again.",
        ))?;
        api_error::audit(
            &mut tx,
            "asset_updated",
            actor,
            scope.company_id,
            ("asset", saved),
            &format!("{reference} updated"),
        )
        .await?;
        saved
    } else {
        let saved = sqlx::query_scalar::<_, Uuid>(
            "INSERT INTO assets (
                company_id, vertical_id, category_id, reference, name, description,
                ownership_class, manufacturer, model, serial_number, location,
                responsible_user_id, acquisition_date, supplier_organization_id,
                purchase_bill_id, purchase_line_id, warranty_until, warranty_no_expiry,
                warranty_notes, status, created_by
             ) VALUES (
                $1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13::date, $14, $15, $16,
                $17::date, $18, $19, $20, $21
             ) RETURNING id",
        )
        .bind(scope.company_id)
        .bind(body.vertical_id)
        .bind(body.category_id)
        .bind(&reference)
        .bind(&name)
        .bind(&description)
        .bind(&ownership)
        .bind(&manufacturer)
        .bind(&model)
        .bind(&serial)
        .bind(&location)
        .bind(body.responsible_user_id)
        .bind(&acquisition)
        .bind(body.supplier_organization_id)
        .bind(body.purchase_bill_id)
        .bind(body.purchase_line_id)
        .bind(&warranty_until)
        .bind(warranty_no_expiry)
        .bind(&warranty_notes)
        .bind(&status)
        .bind(actor)
        .fetch_one(&mut *tx)
        .await?;
        api_error::audit(
            &mut tx,
            "asset_created",
            actor,
            scope.company_id,
            ("asset", saved),
            &format!("{reference} created without a journal"),
        )
        .await?;
        saved
    };
    if kind == "vehicle" {
        save_vehicle(&mut tx, scope.company_id, actor, id, body.vehicle.as_ref()).await?;
    }
    tx.commit().await?;
    Ok(id)
}

async fn save_vehicle(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    actor: Uuid,
    asset_id: Uuid,
    body: Option<&VehicleBody>,
) -> Result<(), ApiError> {
    let mut body = body.cloned_fields();
    if body.plate.is_empty() {
        return Err(ApiError::validation(
            "plate_number",
            "Enter the plate number.",
        ));
    }
    if body.vin.is_empty() {
        return Err(ApiError::validation(
            "chassis_vin",
            "Enter the chassis or VIN.",
        ));
    }
    let previous = sqlx::query_as::<_, (String, String)>(
        "SELECT odometer_unit, odometer::text FROM asset_vehicles WHERE asset_id = $1",
    )
    .bind(asset_id)
    .fetch_optional(&mut **tx)
    .await?;
    if !body.reading_supplied
        && let Some((unit, reading)) = &previous
    {
        body.unit = unit.clone();
        body.odometer = reading.clone();
    }
    if !matches!(body.unit.as_str(), "km" | "mi" | "hours") {
        return Err(ApiError::validation(
            "odometer_unit",
            "Choose km, miles, or hours.",
        ));
    }
    sqlx::query(
        "INSERT INTO asset_vehicles (
            asset_id, company_id, plate_number, registration_category, chassis_vin, make, model,
            manufacture_year, manufacture_date, fuel_type, odometer, odometer_unit,
            lease_contract_reference, finance_contract_reference
         ) VALUES (
            $1, $2, $3, $4, $5, $6, $7, $8, $9::date, $10, $11::numeric, $12, $13, $14
         )
         ON CONFLICT (asset_id) DO UPDATE SET
            plate_number = EXCLUDED.plate_number,
            registration_category = EXCLUDED.registration_category,
            chassis_vin = EXCLUDED.chassis_vin,
            make = EXCLUDED.make,
            model = EXCLUDED.model,
            manufacture_year = EXCLUDED.manufacture_year,
            manufacture_date = EXCLUDED.manufacture_date,
            fuel_type = EXCLUDED.fuel_type,
            odometer = EXCLUDED.odometer,
            odometer_unit = EXCLUDED.odometer_unit,
            lease_contract_reference = EXCLUDED.lease_contract_reference,
            finance_contract_reference = EXCLUDED.finance_contract_reference",
    )
    .bind(asset_id)
    .bind(company_id)
    .bind(&body.plate)
    .bind(&body.category)
    .bind(&body.vin)
    .bind(&body.make)
    .bind(&body.model)
    .bind(body.year)
    .bind(&body.manufactured)
    .bind(&body.fuel)
    .bind(&body.odometer)
    .bind(&body.unit)
    .bind(&body.lease)
    .bind(&body.finance)
    .execute(&mut **tx)
    .await?;
    if body.reading_supplied
        && let Some((unit, previous_reading)) = previous
    {
        let next: Decimal = body.odometer.parse().unwrap_or(Decimal::ZERO);
        let previous_reading: Decimal = previous_reading.parse().unwrap_or(Decimal::ZERO);
        if unit != body.unit || next != previous_reading {
            if next < previous_reading && body.note.chars().count() < 8 {
                return Err(ApiError::validation(
                    "reading_note",
                    "A lower odometer or hours reading needs a note of at least 8 characters.",
                ));
            }
            let today = company_today_tx(tx).await?;
            sqlx::query(
                "INSERT INTO asset_readings
                    (company_id, asset_id, reading, unit, read_on, source, note, created_by)
                 VALUES ($1, $2, $3::numeric, $4, $5::date, 'manual', $6, $7)",
            )
            .bind(company_id)
            .bind(asset_id)
            .bind(&body.odometer)
            .bind(&body.unit)
            .bind(today.iso())
            .bind(&body.note)
            .bind(actor)
            .execute(&mut **tx)
            .await?;
        }
    }
    Ok(())
}

struct VehicleFields {
    plate: String,
    category: String,
    vin: String,
    make: String,
    model: String,
    year: Option<i32>,
    manufactured: Option<String>,
    fuel: String,
    odometer: String,
    unit: String,
    lease: String,
    finance: String,
    note: String,
    reading_supplied: bool,
}

trait VehicleInput {
    fn cloned_fields(&self) -> VehicleFields;
}

impl VehicleInput for Option<&VehicleBody> {
    fn cloned_fields(&self) -> VehicleFields {
        let empty = VehicleFields {
            plate: String::new(),
            category: String::new(),
            vin: String::new(),
            make: String::new(),
            model: String::new(),
            year: None,
            manufactured: None,
            fuel: String::new(),
            odometer: "0".to_owned(),
            unit: "km".to_owned(),
            lease: String::new(),
            finance: String::new(),
            note: String::new(),
            reading_supplied: false,
        };
        let Some(body) = self else {
            return empty;
        };
        VehicleFields {
            plate: body
                .plate_number
                .clone()
                .unwrap_or_default()
                .trim()
                .to_owned(),
            category: body
                .registration_category
                .clone()
                .unwrap_or_default()
                .trim()
                .to_owned(),
            vin: body
                .chassis_vin
                .clone()
                .unwrap_or_default()
                .trim()
                .to_owned(),
            make: body.make.clone().unwrap_or_default().trim().to_owned(),
            model: body.model.clone().unwrap_or_default().trim().to_owned(),
            year: body.manufacture_year,
            manufactured: body
                .manufacture_date
                .clone()
                .filter(|value| !value.trim().is_empty()),
            fuel: body.fuel_type.clone().unwrap_or_default().trim().to_owned(),
            reading_supplied: body
                .odometer
                .as_ref()
                .is_some_and(|value| !value.trim().is_empty()),
            odometer: body.odometer.clone().unwrap_or_else(|| "0".to_owned()),
            unit: {
                let unit = body
                    .odometer_unit
                    .clone()
                    .unwrap_or_else(|| "km".to_owned());
                let unit = unit.trim().to_ascii_lowercase();
                if unit.is_empty() {
                    "km".to_owned()
                } else {
                    unit
                }
            },
            lease: body
                .lease_contract_reference
                .clone()
                .unwrap_or_default()
                .trim()
                .to_owned(),
            finance: body
                .finance_contract_reference
                .clone()
                .unwrap_or_default()
                .trim()
                .to_owned(),
            note: body.reading_note.clone().unwrap_or_default(),
        }
    }
}

#[derive(Deserialize)]
struct ReadingBody {
    reading: String,
    unit: String,
    read_on: String,
    note: Option<String>,
}

async fn add_reading(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, asset_id)): Path<(Uuid, Uuid)>,
    Json(body): Json<ReadingBody>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let asset = visible_asset(&state.pool, &scope, asset_id).await?;
    let _ = asset;
    let unit = one_of(
        &body.unit,
        &["km", "mi", "hours"],
        "reading_unit",
        "Choose km, miles, or hours.",
    )?;
    let read_on = optional_date(Some(body.read_on.as_str()))?.ok_or(ApiError::validation(
        "reading_date",
        "Enter the date of the reading.",
    ))?;
    let note = optional_text(
        body.note.as_deref(),
        400,
        "reading_note",
        "The reading note is too long.",
    )?;
    let mut tx = state.pool.begin().await?;
    sqlx::query(
        "INSERT INTO asset_readings
            (company_id, asset_id, reading, unit, read_on, source, note, created_by)
         VALUES ($1, $2, $3::numeric, $4, $5::date, 'manual', $6, $7)",
    )
    .bind(scope.company_id)
    .bind(asset_id)
    .bind(body.reading.trim())
    .bind(&unit)
    .bind(read_on)
    .bind(&note)
    .bind(account.id)
    .execute(&mut *tx)
    .await?;
    sqlx::query(
        "UPDATE asset_vehicles SET odometer = $3::numeric, odometer_unit = $4
         WHERE asset_id = $1 AND company_id = $2",
    )
    .bind(asset_id)
    .bind(scope.company_id)
    .bind(body.reading.trim())
    .bind(&unit)
    .execute(&mut *tx)
    .await?;
    tx.commit().await?;
    schedule_reminders(&state.pool);
    Ok(Json(json!({"saved": true})))
}

async fn visible_asset(
    pool: &PgPool,
    scope: &Scope,
    asset_id: Uuid,
) -> Result<Option<Uuid>, ApiError> {
    let vertical = sqlx::query_scalar::<_, Option<Uuid>>(
        "SELECT vertical_id FROM assets WHERE id = $1 AND company_id = $2",
    )
    .bind(asset_id)
    .bind(scope.company_id)
    .fetch_optional(pool)
    .await?
    .ok_or(ApiError::NotFound)?;
    scope.require_visible(vertical)?;
    Ok(vertical)
}

fn access_scope(scope: &Scope, filter: &RowFilter) -> Value {
    json!({
        "all_verticals": scope.all_verticals,
        "restricted": filter.ids.is_some(),
        "role": scope.role
    })
}

async fn fetch_assets(
    pool: &PgPool,
    scope: &Scope,
    filter: &RowFilter,
    search: Option<String>,
    status: Option<String>,
    category_id: Option<Uuid>,
    vehicles_only: bool,
) -> Result<Vec<Value>, ApiError> {
    let restrict = filter.ids.is_some();
    let ids = filter.ids.clone().unwrap_or_default();
    let rows = sqlx::query_as::<_, AssetList>(
        "SELECT a.id, a.reference, a.name, a.status, a.ownership_class, a.location,
                a.serial_number, a.version, c.name AS category_name, c.kind AS category_kind,
                u.username AS responsible_username, v.plate_number, v.chassis_vin,
                v.registration_category, v.odometer::text AS odometer, v.odometer_unit
         FROM assets a
         JOIN asset_categories c ON c.id = a.category_id
         LEFT JOIN users u ON u.id = a.responsible_user_id
         LEFT JOIN asset_vehicles v ON v.asset_id = a.id
         WHERE a.company_id = $1
           AND (NOT $2 OR ($3 AND a.vertical_id IS NULL) OR a.vertical_id = ANY($4))
           AND ($5::text IS NULL OR a.reference ILIKE $5 OR a.name ILIKE $5
                OR COALESCE(v.plate_number, '') ILIKE $5 OR COALESCE(v.chassis_vin, '') ILIKE $5
                OR a.serial_number ILIKE $5)
           AND ($6::text IS NULL OR a.status = $6)
           AND ($7::uuid IS NULL OR a.category_id = $7)
           AND (NOT $8 OR c.kind = 'vehicle')
         ORDER BY lower(a.reference)
         LIMIT 500",
    )
    .bind(scope.company_id)
    .bind(restrict)
    .bind(filter.unassigned)
    .bind(&ids)
    .bind(&search)
    .bind(&status)
    .bind(category_id)
    .bind(vehicles_only)
    .fetch_all(pool)
    .await?;
    Ok(rows.into_iter().map(|row| row.json()).collect())
}

#[derive(sqlx::FromRow)]
struct AssetList {
    id: Uuid,
    reference: String,
    name: String,
    status: String,
    ownership_class: String,
    location: String,
    serial_number: String,
    version: i64,
    category_name: String,
    category_kind: String,
    responsible_username: Option<String>,
    plate_number: Option<String>,
    chassis_vin: Option<String>,
    registration_category: Option<String>,
    odometer: Option<String>,
    odometer_unit: Option<String>,
}

impl AssetList {
    fn json(self) -> Value {
        json!({
            "id": self.id,
            "reference": self.reference,
            "name": self.name,
            "status": self.status,
            "ownership_class": self.ownership_class,
            "location": self.location,
            "serial_number": self.serial_number,
            "version": self.version,
            "category_name": self.category_name,
            "category_kind": self.category_kind,
            "responsible_username": self.responsible_username,
            "plate_number": self.plate_number,
            "chassis_vin": self.chassis_vin,
            "registration_category": self.registration_category,
            "odometer": self.odometer,
            "odometer_unit": self.odometer_unit
        })
    }
}

async fn load_asset(
    pool: &PgPool,
    scope: &Scope,
    user_id: Uuid,
    asset_id: Uuid,
) -> Result<Value, ApiError> {
    let filter = scope.list_filter(View::Company)?;
    let mut rows = fetch_assets(pool, scope, &filter, None, None, None, false).await?;
    let Some(index) = rows.iter().position(|row| row["id"] == json!(asset_id)) else {
        return Err(ApiError::NotFound);
    };
    let mut asset = rows.swap_remove(index);
    let detail = sqlx::query_as::<_, AssetDetail>(
        "SELECT a.description, a.manufacturer, a.model, a.vertical_id, a.category_id,
                a.responsible_user_id, a.acquisition_date::text AS acquisition_date,
                a.supplier_organization_id, s.name AS supplier_name, a.purchase_bill_id,
                a.purchase_line_id, a.warranty_until::text AS warranty_until,
                a.warranty_no_expiry, a.warranty_notes, a.created_at::text AS created_at,
                a.updated_at::text AS updated_at, creator.username AS created_by_username,
                v.make AS vehicle_make, v.model AS vehicle_model, v.manufacture_year,
                v.manufacture_date::text AS manufacture_date, v.fuel_type,
                v.lease_contract_reference, v.finance_contract_reference
         FROM assets a
         LEFT JOIN organizations s ON s.id = a.supplier_organization_id
         LEFT JOIN users creator ON creator.id = a.created_by
         LEFT JOIN asset_vehicles v ON v.asset_id = a.id
         WHERE a.id = $1 AND a.company_id = $2",
    )
    .bind(asset_id)
    .bind(scope.company_id)
    .fetch_one(pool)
    .await?;
    if let Some(object) = asset.as_object_mut() {
        detail.merge(object);
    }
    let warnings = asset_warning_rows(pool, scope, user_id, asset_id).await?;
    asset["warnings"] = json!(warnings);
    asset["depreciation"] = depreciation_gap();
    Ok(asset)
}

#[derive(sqlx::FromRow)]
struct AssetDetail {
    description: String,
    manufacturer: String,
    model: String,
    vertical_id: Option<Uuid>,
    category_id: Uuid,
    responsible_user_id: Option<Uuid>,
    acquisition_date: Option<String>,
    supplier_organization_id: Option<Uuid>,
    supplier_name: Option<String>,
    purchase_bill_id: Option<Uuid>,
    purchase_line_id: Option<Uuid>,
    warranty_until: Option<String>,
    warranty_no_expiry: bool,
    warranty_notes: String,
    created_at: String,
    updated_at: String,
    created_by_username: Option<String>,
    vehicle_make: Option<String>,
    vehicle_model: Option<String>,
    manufacture_year: Option<i32>,
    manufacture_date: Option<String>,
    fuel_type: Option<String>,
    lease_contract_reference: Option<String>,
    finance_contract_reference: Option<String>,
}

impl AssetDetail {
    fn merge(self, object: &mut Map<String, Value>) {
        object.insert("description".to_owned(), json!(self.description));
        object.insert("manufacturer".to_owned(), json!(self.manufacturer));
        object.insert("model".to_owned(), json!(self.model));
        object.insert("vertical_id".to_owned(), json!(self.vertical_id));
        object.insert("category_id".to_owned(), json!(self.category_id));
        object.insert(
            "responsible_user_id".to_owned(),
            json!(self.responsible_user_id),
        );
        object.insert("acquisition_date".to_owned(), json!(self.acquisition_date));
        object.insert(
            "supplier_organization_id".to_owned(),
            json!(self.supplier_organization_id),
        );
        object.insert("supplier_name".to_owned(), json!(self.supplier_name));
        object.insert("purchase_bill_id".to_owned(), json!(self.purchase_bill_id));
        object.insert("purchase_line_id".to_owned(), json!(self.purchase_line_id));
        object.insert("warranty_until".to_owned(), json!(self.warranty_until));
        object.insert(
            "warranty_no_expiry".to_owned(),
            json!(self.warranty_no_expiry),
        );
        object.insert("warranty_notes".to_owned(), json!(self.warranty_notes));
        object.insert("created_at".to_owned(), json!(self.created_at));
        object.insert("updated_at".to_owned(), json!(self.updated_at));
        object.insert(
            "created_by_username".to_owned(),
            json!(self.created_by_username),
        );
        object.insert(
            "vehicle".to_owned(),
            if self.vehicle_make.is_none()
                && self.fuel_type.is_none()
                && self.manufacture_date.is_none()
            {
                Value::Null
            } else {
                json!({
                    "make": self.vehicle_make,
                    "model": self.vehicle_model,
                    "manufacture_year": self.manufacture_year,
                    "manufacture_date": self.manufacture_date,
                    "fuel_type": self.fuel_type,
                    "lease_contract_reference": self.lease_contract_reference,
                    "finance_contract_reference": self.finance_contract_reference
                })
            },
        );
    }
}

fn depreciation_gap() -> Value {
    json!({
        "available": false,
        "note": "Book value, depreciation, and disposal journals are not calculated. Retiring or disposing of an asset does not post to the ledger. Capitalization remains the bill line's account."
    })
}

async fn asset_warning_rows(
    pool: &PgPool,
    scope: &Scope,
    user_id: Uuid,
    asset_id: Uuid,
) -> Result<Vec<Value>, ApiError> {
    let today = company_today(pool).await?;
    let bundle = load_bundle(pool, scope, user_id).await?;
    Ok(warnings_for(&bundle, asset_id, today))
}

struct Bundle {
    documents: Vec<StoredDocument>,
    rules: Vec<StoredRule>,
    vehicles: BTreeMap<Uuid, StoredVehicle>,
    waivers: BTreeSet<(Uuid, Uuid)>,
}

struct StoredDocument {
    id: Uuid,
    asset_id: Option<Uuid>,
    subject_user_id: Option<Uuid>,
    type_code: String,
    type_id: Uuid,
    review: String,
    revoked: bool,
    no_expiry: bool,
    expiry: Option<CivilDate>,
    valid_from: Option<CivilDate>,
    issue: Option<CivilDate>,
    inspection: Option<CivilDate>,
    next_inspection: Option<CivilDate>,
    retest: Option<CivilDate>,
    result: Option<String>,
    predecessor_id: Option<Uuid>,
    reference_number: String,
    personal: bool,
    requires_inspection: bool,
    expiry_state: String,
    salary_related: bool,
    company_scope: bool,
    staff_id: Option<Uuid>,
    staff_user_id: Option<Uuid>,
    type_name: String,
    subject_name: String,
    stored_vertical_id: Option<Uuid>,
    staff_vertical_id: Option<Uuid>,
    asset_vertical_id: Option<Uuid>,
}

impl StoredDocument {
    fn access_material(&self, company_id: Uuid) -> crate::document_access::DocumentMaterial {
        crate::document_access::DocumentMaterial {
            company_id,
            stored_vertical_id: self.stored_vertical_id,
            staff_id: self.staff_id,
            staff_vertical_id: self.staff_vertical_id,
            staff_user_id: self.staff_user_id,
            asset_id: self.asset_id,
            asset_vertical_id: self.asset_vertical_id,
            subject_user_id: self.subject_user_id,
            personal: self.personal,
            salary_related: self.salary_related,
            company_scope: self.company_scope,
        }
    }
}

struct StoredRule {
    id: Uuid,
    code: String,
    type_code: String,
    applies_to: String,
    category_match: String,
    registration_category: String,
    min_age_years: Option<i32>,
}

struct StoredVehicle {
    kind: String,
    registration_category: String,
    manufacture_date: Option<CivilDate>,
    manufacture_year: Option<i32>,
    responsible_user_id: Option<Uuid>,
}

async fn load_bundle(pool: &PgPool, scope: &Scope, user_id: Uuid) -> Result<Bundle, ApiError> {
    let personal_access = crate::password::allows(&scope.role, "view_personal_documents");
    let salary_access = crate::password::allows(&scope.role, "view_salary_documents");
    let own_access = crate::password::allows(&scope.role, "view_own_staff");
    let company_docs = crate::password::allows(&scope.role, "view_company_documents");
    let filter = scope.list_filter(View::Company)?;
    let restrict = filter.ids.is_some();
    let ids = filter.ids.clone().unwrap_or_default();
    let documents = sqlx::query_as::<_, DocRow>(
        "SELECT d.id, d.asset_id, d.subject_user_id, t.code, t.id AS type_id, d.review_state,
                (d.revoked_at IS NOT NULL) AS revoked, d.no_expiry,
                d.expiry_date::text AS expiry_date, d.valid_from::text AS valid_from,
                d.issue_date::text AS issue_date, d.inspection_date::text AS inspection_date,
                d.next_inspection_due::text AS next_inspection_due,
                d.retest_deadline::text AS retest_deadline, d.inspection_result, d.predecessor_id,
                d.reference_number, d.personal, t.requires_inspection, d.expiry_state,
                d.salary_related, d.company_scope, d.staff_id,
                (SELECT s.user_id FROM staff_members s
                  WHERE s.company_id = d.company_id AND s.id = d.staff_id) AS staff_user_id,
                t.name AS type_name,
                COALESCE(
                    (SELECT s.name FROM staff_members s
                      WHERE s.company_id = d.company_id AND s.id = d.staff_id),
                    (SELECT a.name FROM assets a
                      WHERE a.company_id = d.company_id AND a.id = d.asset_id),
                    ''
                ) AS subject_name,
                d.vertical_id AS stored_vertical_id,
                (SELECT s.vertical_id FROM staff_members s
                  WHERE s.company_id = d.company_id AND s.id = d.staff_id) AS staff_vertical_id,
                (SELECT a.vertical_id FROM assets a
                  WHERE a.company_id = d.company_id AND a.id = d.asset_id) AS asset_vertical_id
         FROM asset_documents d
         JOIN asset_document_types t ON t.id = d.document_type_id
         WHERE d.company_id = $1
           AND d.archived_at IS NULL
           AND (
                (NOT d.personal AND NOT d.salary_related AND (NOT d.company_scope OR $3))
                OR (d.salary_related AND $4)
                OR (d.personal AND NOT d.salary_related AND $5)
                OR ($6 AND (d.subject_user_id = $2 OR EXISTS (
                    SELECT 1 FROM staff_members s
                    WHERE s.company_id = d.company_id AND s.id = d.staff_id AND s.user_id = $2
                )))
           )
           AND (
                NOT $7
                OR d.vertical_id = ANY($8)
                OR (d.vertical_id IS NULL AND d.staff_id IS NOT NULL AND EXISTS (
                    SELECT 1 FROM staff_members s
                    WHERE s.company_id = d.company_id AND s.id = d.staff_id
                      AND s.vertical_id = ANY($8)
                ))
                OR (d.vertical_id IS NULL AND d.asset_id IS NOT NULL AND EXISTS (
                    SELECT 1 FROM assets a
                    WHERE a.company_id = d.company_id AND a.id = d.asset_id
                      AND (a.vertical_id = ANY($8) OR ($9 AND a.vertical_id IS NULL))
                ))
                OR ($6 AND (d.subject_user_id = $2 OR EXISTS (
                    SELECT 1 FROM staff_members s
                    WHERE s.company_id = d.company_id AND s.id = d.staff_id AND s.user_id = $2
                )))
           )",
    )
    .bind(scope.company_id)
    .bind(user_id)
    .bind(company_docs)
    .bind(salary_access)
    .bind(personal_access)
    .bind(own_access)
    .bind(restrict)
    .bind(&ids)
    .bind(filter.unassigned)
    .fetch_all(pool)
    .await?;
    let rules = sqlx::query_as::<_, RuleRow>(
        "SELECT r.id, r.code, t.code AS type_code, r.applies_to, r.category_match,
                r.registration_category, r.min_age_years
         FROM asset_requirement_rules r
         JOIN asset_document_types t ON t.id = r.document_type_id
         WHERE r.company_id = $1 AND r.active AND t.active",
    )
    .bind(scope.company_id)
    .fetch_all(pool)
    .await?;
    let vehicles = sqlx::query_as::<_, VehicleRow>(
        "SELECT a.id, c.kind, COALESCE(v.registration_category, '') AS registration_category,
                v.manufacture_date::text AS manufacture_date, v.manufacture_year,
                a.responsible_user_id
         FROM assets a
         JOIN asset_categories c ON c.id = a.category_id
         LEFT JOIN asset_vehicles v ON v.asset_id = a.id
         WHERE a.company_id = $1
           AND (NOT $2 OR ($3 AND a.vertical_id IS NULL) OR a.vertical_id = ANY($4))",
    )
    .bind(scope.company_id)
    .bind(restrict)
    .bind(filter.unassigned)
    .bind(&ids)
    .fetch_all(pool)
    .await?;
    let waiver_rows = sqlx::query_as::<_, (Uuid, Uuid)>(
        "SELECT asset_id, rule_id FROM asset_requirement_waivers
         WHERE company_id = $1 AND (until_date IS NULL OR until_date >= (now() AT TIME ZONE 'Asia/Bahrain')::date)",
    )
    .bind(scope.company_id)
    .fetch_all(pool)
    .await?;
    Ok(Bundle {
        documents: documents
            .into_iter()
            .map(DocRow::stored)
            .filter(|document| {
                crate::document_access::allows_action(
                    scope,
                    user_id,
                    &document.access_material(scope.company_id),
                    crate::document_access::DocumentAction::Report,
                )
            })
            .collect(),
        rules: rules.into_iter().map(RuleRow::stored).collect(),
        vehicles: vehicles
            .into_iter()
            .map(|row| (row.id, row.stored()))
            .collect(),
        waivers: waiver_rows.into_iter().collect(),
    })
}

#[derive(sqlx::FromRow)]
struct DocRow {
    id: Uuid,
    asset_id: Option<Uuid>,
    subject_user_id: Option<Uuid>,
    code: String,
    type_id: Uuid,
    review_state: String,
    revoked: bool,
    no_expiry: bool,
    expiry_date: Option<String>,
    valid_from: Option<String>,
    issue_date: Option<String>,
    inspection_date: Option<String>,
    next_inspection_due: Option<String>,
    retest_deadline: Option<String>,
    inspection_result: Option<String>,
    predecessor_id: Option<Uuid>,
    reference_number: String,
    personal: bool,
    requires_inspection: bool,
    expiry_state: String,
    salary_related: bool,
    company_scope: bool,
    staff_id: Option<Uuid>,
    staff_user_id: Option<Uuid>,
    type_name: String,
    subject_name: String,
    stored_vertical_id: Option<Uuid>,
    staff_vertical_id: Option<Uuid>,
    asset_vertical_id: Option<Uuid>,
}

impl DocRow {
    fn stored(self) -> StoredDocument {
        StoredDocument {
            id: self.id,
            asset_id: self.asset_id,
            subject_user_id: self.subject_user_id,
            type_code: self.code,
            type_id: self.type_id,
            review: self.review_state,
            revoked: self.revoked,
            no_expiry: self.no_expiry,
            expiry: self.expiry_date.as_deref().and_then(CivilDate::parse),
            valid_from: self.valid_from.as_deref().and_then(CivilDate::parse),
            issue: self.issue_date.as_deref().and_then(CivilDate::parse),
            inspection: self.inspection_date.as_deref().and_then(CivilDate::parse),
            next_inspection: self
                .next_inspection_due
                .as_deref()
                .and_then(CivilDate::parse),
            retest: self.retest_deadline.as_deref().and_then(CivilDate::parse),
            result: self.inspection_result,
            predecessor_id: self.predecessor_id,
            reference_number: self.reference_number,
            personal: self.personal,
            requires_inspection: self.requires_inspection,
            expiry_state: self.expiry_state,
            salary_related: self.salary_related,
            company_scope: self.company_scope,
            staff_id: self.staff_id,
            staff_user_id: self.staff_user_id,
            type_name: self.type_name,
            subject_name: self.subject_name,
            stored_vertical_id: self.stored_vertical_id,
            staff_vertical_id: self.staff_vertical_id,
            asset_vertical_id: self.asset_vertical_id,
        }
    }
}

#[derive(sqlx::FromRow)]
struct RuleRow {
    id: Uuid,
    code: String,
    type_code: String,
    applies_to: String,
    category_match: String,
    registration_category: String,
    min_age_years: Option<i32>,
}

impl RuleRow {
    fn stored(self) -> StoredRule {
        StoredRule {
            id: self.id,
            code: self.code,
            type_code: self.type_code,
            applies_to: self.applies_to,
            category_match: self.category_match,
            registration_category: self.registration_category,
            min_age_years: self.min_age_years,
        }
    }
}

#[derive(sqlx::FromRow)]
struct VehicleRow {
    id: Uuid,
    kind: String,
    registration_category: String,
    manufacture_date: Option<String>,
    manufacture_year: Option<i32>,
    responsible_user_id: Option<Uuid>,
}

impl VehicleRow {
    fn stored(self) -> StoredVehicle {
        StoredVehicle {
            kind: self.kind,
            registration_category: self.registration_category,
            manufacture_date: self.manufacture_date.as_deref().and_then(CivilDate::parse),
            manufacture_year: self.manufacture_year,
            responsible_user_id: self.responsible_user_id,
        }
    }
}

fn document_views(
    bundle: &Bundle,
    today: CivilDate,
) -> BTreeMap<Uuid, (&StoredDocument, &'static str, bool)> {
    let renewals: Vec<RenewalDoc> = bundle
        .documents
        .iter()
        .map(|document| RenewalDoc {
            id: document.id,
            predecessor_id: document.predecessor_id,
            review: document.review.clone(),
            revoked: document.revoked,
            valid_from: document.valid_from,
        })
        .collect();
    let superseded: BTreeSet<Uuid> = superseded_ids(&renewals, today).into_iter().collect();
    bundle
        .documents
        .iter()
        .map(|document| {
            let is_superseded = superseded.contains(&document.id);
            let state = lifecycle(
                DocumentState {
                    review: document_review(&document.review),
                    revoked: document.revoked,
                    no_expiry: document.no_expiry,
                    expiry_state: match document.expiry_state.as_str() {
                        "dated" => "dated",
                        "no_expiry" => "no_expiry",
                        "not_applicable" => "not_applicable",
                        _ => "unknown",
                    },
                    expiry: document.expiry,
                    valid_from: document.valid_from,
                    superseded: is_superseded,
                },
                today,
            );
            (document.id, (document, state, is_superseded))
        })
        .collect()
}

fn document_review(review: &str) -> &'static str {
    match review {
        "confirmed" => "confirmed",
        "rejected" => "rejected",
        "extracted" => "extracted",
        _ => "needs_review",
    }
}

fn warnings_for(bundle: &Bundle, asset_id: Uuid, today: CivilDate) -> Vec<Value> {
    let views = document_views(bundle, today);
    let mut warnings = Vec::new();
    let inspections: Vec<InspectionView> = views
        .values()
        .filter(|(document, _, _)| {
            document.asset_id == Some(asset_id) && document.requires_inspection
        })
        .map(|(document, _, superseded)| InspectionView {
            result: document.result.clone(),
            review: document.review.clone(),
            revoked: document.revoked,
            superseded: *superseded,
        })
        .collect();
    if failed_inspection_active(&inspections) {
        warnings.push(json!({"kind": "failed_inspection", "message": "A failed inspection is still on this asset. An older unexpired certificate does not clear it."}));
    }
    let Some(vehicle) = bundle.vehicles.get(&asset_id) else {
        return warnings;
    };
    let facts = VehicleFacts {
        category_kind: vehicle.kind.clone(),
        registration_category: vehicle.registration_category.clone(),
        manufacture_date: vehicle.manufacture_date,
        manufacture_year: vehicle.manufacture_year,
    };
    for rule in &bundle.rules {
        let applies = rule_applies(
            &facts,
            &RuleFacts {
                applies_to: rule.applies_to.clone(),
                category_match: rule.category_match.clone(),
                registration_category: rule.registration_category.clone(),
                min_age_years: rule.min_age_years,
            },
            today,
        );
        let has_current = views.values().any(|(document, state, _)| {
            document.asset_id == Some(asset_id)
                && document.type_code == rule.type_code
                && *state == "current"
        });
        let waived = bundle.waivers.contains(&(asset_id, rule.id));
        if let Some(gap) = requirement_gap(applies, has_current, waived) {
            let kind = match gap {
                RequirementGap::Missing => "missing_required",
                RequirementGap::Unresolved => "unresolved_requirement",
            };
            warnings.push(json!({
                "kind": kind,
                "rule": rule.code,
                "document_type": rule.type_code,
                "message": if gap == RequirementGap::Missing {
                    "A required document has no current confirmed record."
                } else {
                    "A requirement cannot be decided until the category or manufacture date is known."
                }
            }));
        }
        let expired = views.values().any(|(document, state, _)| {
            document.asset_id == Some(asset_id)
                && document.type_code == rule.type_code
                && *state == "expired"
                && applies == Applicability::Applies
        });
        if expired {
            warnings.push(json!({
                "kind": "expired_required",
                "rule": rule.code,
                "document_type": rule.type_code,
                "message": "A required document is past its expiry date."
            }));
        }
    }
    let registration_start = views.values().find_map(|(document, state, _)| {
        if document.asset_id == Some(asset_id)
            && document.type_code == "vehicle_registration"
            && *state == "current"
        {
            document.valid_from
        } else {
            None
        }
    });
    if let Some((document, _, _)) = views.values().find(|(document, _, _)| {
        document.asset_id == Some(asset_id) && document.type_code == "vehicle_insurance"
    }) {
        if insurance_cover(registration_start, document.expiry, document.no_expiry) == "short" {
            warnings.push(json!({
                "kind": "insurance_short",
                "message": "This policy does not cover one year from the registration start. Its expiry was not changed."
            }));
        }
    }
    warnings
}

fn successor_gap(documents: &[StoredDocument], document: &StoredDocument) -> Option<CivilDate> {
    documents.iter().find_map(|row| {
        if row.predecessor_id == Some(document.id)
            && row.review == "confirmed"
            && !row.revoked
            && renewal_gap(document.expiry, row.valid_from)
        {
            row.valid_from
        } else {
            None
        }
    })
}

fn reminder_title(document: &StoredDocument, label: &str) -> String {
    crate::document_access::activity_summary(
        document.personal || document.salary_related,
        &document.type_name,
        &document.subject_name,
        label,
    )
}

fn document_json(document: &StoredDocument, state: &str, today: CivilDate) -> Value {
    let badge = summary_badge(
        state,
        document_review(&document.review),
        document.result.as_deref(),
    );
    let days = document
        .expiry
        .filter(|_| document.expiry_state == "dated")
        .map(|date| today.days_until(date));
    let (expiry_tone, expiry_label) =
        expiry_presentation(document.review == "confirmed", &document.expiry_state, days);
    json!({
        "id": document.id,
        "asset_id": document.asset_id,
        "subject_user_id": document.subject_user_id,
        "document_type": document.type_code,
        "document_type_id": document.type_id,
        "reference_number": if document.personal { Value::Null } else { json!(document.reference_number) },
        "review_state": document.review,
        "lifecycle": state,
        "inspection_result": document.result,
        "summary": badge,
        "no_expiry": document.no_expiry,
        "issue_date": document.issue.map(|date| date.iso()),
        "valid_from": document.valid_from.map(|date| date.iso()),
        "expiry_date": document.expiry.map(|date| date.iso()),
        "inspection_date": document.inspection.map(|date| date.iso()),
        "next_inspection_due": document.next_inspection.map(|date| date.iso()),
        "retest_deadline": document.retest.map(|date| date.iso()),
        "schedule_due": schedule_due(document.inspection, document.next_inspection, None).map(|date| date.iso()),
        "predecessor_id": document.predecessor_id,
        "personal": document.personal,
        "salary_related": document.salary_related,
        "company_scope": document.company_scope,
        "staff_id": document.staff_id,
        "expiry_state": document.expiry_state,
        "days_remaining": days,
        "expiry_tone": expiry_tone,
        "expiry_label": expiry_label,
        "company_date": today.iso(),
        "authenticity": "A file or a confirmed review is not a government result and does not by itself make the asset fit for use."
    })
}

async fn dashboard(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "view_company").await?;
    let today = company_today(&state.pool).await?;
    let counts = bucket_counts(&state.pool, &scope, account.id, today).await?;
    Ok(Json(json!({
        "company_date": today.iso(),
        "counts": counts,
        "depreciation": depreciation_gap(),
        "channels": {"in_app": true, "email": false, "whatsapp": false},
        "note": "Reminders stay inside Zoom while the server is running. Nothing is emailed or sent by WhatsApp."
    })))
}

async fn renewal_list(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<ListQuery>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "view_company").await?;
    let today = company_today(&state.pool).await?;
    let bucket = query.bucket.unwrap_or_else(|| "due_soon".to_owned());
    let rows = buckets(&state.pool, &scope, account.id, today).await?;
    let items = rows.get(&bucket).cloned().unwrap_or_default();
    Ok(Json(
        json!({"bucket": bucket, "company_date": today.iso(), "items": items}),
    ))
}

async fn bucket_counts(
    pool: &PgPool,
    scope: &Scope,
    user_id: Uuid,
    today: CivilDate,
) -> Result<Value, ApiError> {
    let rows = buckets(pool, scope, user_id, today).await?;
    Ok(json!({
        "due_today": rows.get("due_today").map(Vec::len).unwrap_or(0),
        "due_soon": rows.get("due_soon").map(Vec::len).unwrap_or(0),
        "overdue": rows.get("overdue").map(Vec::len).unwrap_or(0),
        "failed": rows.get("failed").map(Vec::len).unwrap_or(0),
        "missing": rows.get("missing").map(Vec::len).unwrap_or(0),
        "unresolved": rows.get("unresolved").map(Vec::len).unwrap_or(0)
    }))
}

async fn buckets(
    pool: &PgPool,
    scope: &Scope,
    user_id: Uuid,
    today: CivilDate,
) -> Result<BTreeMap<String, Vec<Value>>, ApiError> {
    let bundle = load_bundle(pool, scope, user_id).await?;
    let settings = reminder_offsets(pool, scope.company_id).await?;
    let lead = settings
        .iter()
        .copied()
        .filter(|offset| *offset > 0)
        .max()
        .unwrap_or(60);
    let views = document_views(&bundle, today);
    let mut rows: BTreeMap<String, Vec<Value>> = BTreeMap::new();
    for (document, state, _) in views.values() {
        let mut anchors = Vec::new();
        if !document.no_expiry
            && let Some(expiry) = document.expiry
        {
            anchors.push(expiry);
        }
        if let Some(due) = document.next_inspection {
            anchors.push(due);
        }
        if document.result.as_deref() == Some("failed")
            && let Some(retest) = document.retest
        {
            anchors.push(retest);
        }
        let item = document_json(document, state, today);
        for anchor in anchors {
            let bucket = if anchor == today {
                "due_today"
            } else if anchor < today {
                "overdue"
            } else if anchor <= today.add_days(lead) {
                "due_soon"
            } else {
                continue;
            };
            if matches!(
                *state,
                "superseded" | "revoked" | "upcoming" | "unconfirmed"
            ) {
                continue;
            }
            rows.entry(bucket.to_owned())
                .or_default()
                .push(item.clone());
        }
        if document.result.as_deref() == Some("failed")
            && failed_inspection_active(&[InspectionView {
                result: document.result.clone(),
                review: document.review.clone(),
                revoked: document.revoked,
                superseded: views.get(&document.id).is_some_and(|(_, _, flag)| *flag),
            }])
        {
            rows.entry("failed".to_owned()).or_default().push(item);
        }
    }
    for (asset_id, vehicle) in &bundle.vehicles {
        let facts = VehicleFacts {
            category_kind: vehicle.kind.clone(),
            registration_category: vehicle.registration_category.clone(),
            manufacture_date: vehicle.manufacture_date,
            manufacture_year: vehicle.manufacture_year,
        };
        for rule in &bundle.rules {
            let applies = rule_applies(
                &facts,
                &RuleFacts {
                    applies_to: rule.applies_to.clone(),
                    category_match: rule.category_match.clone(),
                    registration_category: rule.registration_category.clone(),
                    min_age_years: rule.min_age_years,
                },
                today,
            );
            let has_current = views.values().any(|(document, state, _)| {
                document.asset_id == Some(*asset_id)
                    && document.type_code == rule.type_code
                    && *state == "current"
            });
            if let Some(gap) = requirement_gap(
                applies,
                has_current,
                bundle.waivers.contains(&(*asset_id, rule.id)),
            ) {
                let key = match gap {
                    RequirementGap::Missing => "missing",
                    RequirementGap::Unresolved => "unresolved",
                };
                rows.entry(key.to_owned()).or_default().push(json!({
                    "asset_id": asset_id,
                    "rule": rule.code,
                    "document_type": rule.type_code,
                    "summary": key
                }));
            }
        }
        let _ = lead;
    }
    Ok(rows)
}

async fn reports(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let counts = bucket_counts(
        &state.pool,
        &scope,
        account.id,
        company_today(&state.pool).await?,
    )
    .await?;
    let filter = scope.list_filter(View::Company)?;
    let restrict = filter.ids.is_some();
    let ids = filter.ids.clone().unwrap_or_default();
    let by_status = sqlx::query_as::<_, (String, i64)>(
        "SELECT status, COUNT(*) FROM assets
         WHERE company_id = $1
           AND (NOT $2 OR vertical_id = ANY($3) OR ($4 AND vertical_id IS NULL))
         GROUP BY status ORDER BY status",
    )
    .bind(scope.company_id)
    .bind(restrict)
    .bind(&ids)
    .bind(filter.unassigned)
    .fetch_all(&state.pool)
    .await?;
    let costs = sqlx::query_as::<_, (Uuid, String, String)>(
        "SELECT c.asset_id, c.purpose, SUM(c.amount)::text
         FROM asset_cost_allocations c
         JOIN assets a ON a.id = c.asset_id AND a.company_id = c.company_id
         WHERE c.company_id = $1 AND c.released_at IS NULL
           AND (NOT $2 OR a.vertical_id = ANY($3) OR ($4 AND a.vertical_id IS NULL))
         GROUP BY c.asset_id, c.purpose
         ORDER BY c.asset_id, c.purpose",
    )
    .bind(scope.company_id)
    .bind(restrict)
    .bind(&ids)
    .bind(filter.unassigned)
    .fetch_all(&state.pool)
    .await?;
    Ok(Json(json!({
        "by_status": by_status.into_iter().map(|(status, count)| json!({"status": status, "count": count})).collect::<Vec<_>>(),
        "renewals": counts,
        "costs": costs.into_iter().map(|(asset, purpose, amount)| json!({"asset_id": asset, "purpose": purpose, "amount": three_places(&amount)})).collect::<Vec<_>>(),
        "cost_note": "These amounts are shares of posted bill and expense lines. They are not posted again, and the same line can also appear on a job without being added into the ledger a second time.",
        "depreciation": depreciation_gap()
    })))
}

async fn list_documents(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<ListQuery>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "view_company").await?;
    let today = company_today(&state.pool).await?;
    let bundle = load_bundle(&state.pool, &scope, account.id).await?;
    let views = document_views(&bundle, today);
    let search = query.search.unwrap_or_default().to_ascii_lowercase();
    let mut items = Vec::new();
    for (document, state_name, _) in views.values() {
        if !search.is_empty()
            && !document
                .reference_number
                .to_ascii_lowercase()
                .contains(&search)
            && !document.type_code.contains(&search)
        {
            continue;
        }
        let mut item = document_json(document, state_name, today);
        if document.personal {
            item["reference_number"] = json!(document.reference_number);
        }
        items.push(item);
    }
    Ok(Json(
        json!({"documents": items, "company_date": today.iso()}),
    ))
}

#[derive(Deserialize)]
struct DocumentBody {
    asset_id: Option<Uuid>,
    subject_user_id: Option<Uuid>,
    subject_contact_id: Option<Uuid>,
    document_type_id: Uuid,
    reference_number: Option<String>,
    issuer_name: Option<String>,
    issuer_organization_id: Option<Uuid>,
    issue_date: Option<String>,
    valid_from: Option<String>,
    expiry_date: Option<String>,
    no_expiry: Option<bool>,
    inspection_date: Option<String>,
    next_inspection_due: Option<String>,
    inspection_result: Option<String>,
    defects: Option<String>,
    retest_deadline: Option<String>,
    responsible_user_id: Option<Uuid>,
    predecessor_id: Option<Uuid>,
    exception_reason: Option<String>,
    version: Option<i64>,
    staff_id: Option<Uuid>,
    registration_id: Option<Uuid>,
    branch_id: Option<Uuid>,
    premises_id: Option<Uuid>,
    title: Option<String>,
    issuing_country: Option<String>,
    expiry_state: Option<String>,
    review_on: Option<String>,
    notice_deadline: Option<String>,
    notes: Option<String>,
    reporting_period: Option<String>,
    linked_bill_id: Option<Uuid>,
    linked_payment_id: Option<Uuid>,
}

async fn create_document(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Json(body): Json<DocumentBody>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let id = save_document(&state.pool, &scope, account.id, None, &body, "needs_review").await?;
    Ok(Json(
        json!({"id": id, "review_state": "needs_review", "inspection_result": body.inspection_result, "note": "Saving this document does not confirm it, pass an inspection, or post a cost."}),
    ))
}

async fn update_document(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, document_id)): Path<(Uuid, Uuid)>,
    Json(body): Json<DocumentBody>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    save_document(
        &state.pool,
        &scope,
        account.id,
        Some(document_id),
        &body,
        "needs_review",
    )
    .await?;
    schedule_reminders(&state.pool);
    Ok(Json(json!({"id": document_id})))
}

async fn get_document(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, document_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "view_company").await?;
    let today = company_today(&state.pool).await?;
    let bundle = load_bundle(&state.pool, &scope, account.id).await?;
    let views = document_views(&bundle, today);
    let Some((document, state_name, _)) = views.get(&document_id) else {
        return Err(ApiError::NotFound);
    };
    let mut item = document_json(document, state_name, today);
    if let Some(start) = successor_gap(&bundle.documents, document) {
        item["renewal_gap"] = json!(start.iso());
    }
    if document.personal {
        item["reference_number"] = json!(document.reference_number);
    }
    let mut chain = std::collections::BTreeSet::from([document.id]);
    let mut cursor = document.predecessor_id;
    while let Some(id) = cursor {
        if !chain.insert(id) {
            break;
        }
        cursor = bundle
            .documents
            .iter()
            .find(|row| row.id == id)
            .and_then(|row| row.predecessor_id);
    }
    let mut frontier = vec![document.id];
    while let Some(id) = frontier.pop() {
        for row in bundle
            .documents
            .iter()
            .filter(|row| row.predecessor_id == Some(id))
        {
            if chain.insert(row.id) {
                frontier.push(row.id);
            }
        }
    }
    let history: Vec<Value> = bundle
        .documents
        .iter()
        .filter(|row| chain.contains(&row.id))
        .filter_map(|row| {
            views.get(&row.id).map(|(doc, state_name, _)| {
                let mut item = document_json(doc, state_name, today);
                if let Some(start) = successor_gap(&bundle.documents, doc) {
                    item["renewal_gap"] = json!(start.iso());
                }
                item
            })
        })
        .collect();
    item["history"] = json!(history);
    if let Some(detail) = sqlx::query_as::<_, (i64, String, String, String, String, Option<String>, Option<String>, String, Option<Uuid>, Option<Uuid>)>(
        "SELECT version, COALESCE(title, ''), COALESCE(issuer_name, ''), COALESCE(issuing_country, ''),
                COALESCE(notes, ''), review_on::text, notice_deadline::text, COALESCE(reporting_period, ''),
                responsible_user_id, registration_id
         FROM asset_documents WHERE id = $1 AND company_id = $2",
    )
    .bind(document_id)
    .bind(scope.company_id)
    .fetch_optional(&state.pool)
    .await?
    {
        item["version"] = json!(detail.0);
        item["title"] = json!(detail.1);
        item["issuer_name"] = json!(detail.2);
        item["issuing_country"] = json!(detail.3);
        item["notes"] = json!(detail.4);
        item["review_on"] = json!(detail.5);
        item["notice_deadline"] = json!(detail.6);
        item["reporting_period"] = json!(detail.7);
        item["responsible_user_id"] = json!(detail.8);
        item["registration_id"] = json!(detail.9);
    }
    item["authenticity"] = json!(
        "Saving or confirming these dates records a review inside Zoom. It is not a government check and does not prove the file is authentic."
    );
    Ok(Json(item))
}

#[derive(Deserialize)]
struct HoldBody {
    legal_hold: bool,
}

async fn archive_document(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, document_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "manage_documents").await?;
    crate::document_access::require(
        &state.pool,
        &scope,
        account.id,
        document_id,
        crate::document_access::DocumentAction::Review,
    )
    .await?;
    let updated = sqlx::query(
        "UPDATE asset_documents
         SET archived_at = now(), version = version + 1
         WHERE id = $1 AND company_id = $2 AND archived_at IS NULL
           AND legal_hold = false AND disposed_at IS NULL",
    )
    .bind(document_id)
    .bind(scope.company_id)
    .execute(&state.pool)
    .await?;
    if updated.rows_affected() == 0 {
        return Err(ApiError::validation(
            "archive",
            "This document was not archived. It may already be archived, on a legal hold, or marked for disposal.",
        ));
    }
    Ok(Json(json!({
        "id": document_id,
        "archived": true,
        "files_kept": true,
        "note": "Archiving hides the record from current lists. The files stay in storage."
    })))
}

async fn hold_document(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, document_id)): Path<(Uuid, Uuid)>,
    Json(body): Json<HoldBody>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "manage_retention").await?;
    crate::document_access::require(
        &state.pool,
        &scope,
        account.id,
        document_id,
        crate::document_access::DocumentAction::Review,
    )
    .await?;
    let updated = sqlx::query(
        "UPDATE asset_documents SET legal_hold = $3, version = version + 1
         WHERE id = $1 AND company_id = $2 AND disposed_at IS NULL",
    )
    .bind(document_id)
    .bind(scope.company_id)
    .bind(body.legal_hold)
    .execute(&state.pool)
    .await?;
    if updated.rows_affected() == 0 {
        return Err(ApiError::NotFound);
    }
    Ok(Json(json!({
        "id": document_id,
        "legal_hold": body.legal_hold,
        "note": "A legal hold blocks archive and disposal. Expiry does not delete the file."
    })))
}

#[derive(Deserialize)]
struct ReviewBody {
    decision: String,
    inspection_result: Option<String>,
    version: i64,
}

async fn review_document(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, document_id)): Path<(Uuid, Uuid)>,
    Json(body): Json<ReviewBody>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    crate::document_access::require(
        &state.pool,
        &scope,
        account.id,
        document_id,
        crate::document_access::DocumentAction::Review,
    )
    .await?;
    let decision = one_of(
        &body.decision,
        &["confirm", "reject", "revoke"],
        "review_decision",
        "Choose confirm, reject, or revoke.",
    )?;
    let mut tx = state.pool.begin().await?;
    let current = sqlx::query_as::<_, (i64, Option<String>)>(
        "SELECT version, inspection_result FROM asset_documents WHERE id = $1 AND company_id = $2 FOR UPDATE",
    )
    .bind(document_id)
    .bind(scope.company_id)
    .fetch_optional(&mut *tx)
    .await?
    .ok_or(ApiError::NotFound)?;
    if current.0 != body.version {
        return Err(ApiError::conflict(
            "document_version",
            "This document was saved by someone else. Reload it and try again.",
        ));
    }
    let result = body.inspection_result.as_deref().or(current.1.as_deref());
    if let Some(result) = result {
        one_of(
            result,
            &["pending", "passed", "failed", "conditional"],
            "inspection_result",
            "Choose pending, passed, failed, or conditional.",
        )?;
    }
    let review = match decision.as_str() {
        "confirm" => "confirmed",
        "reject" => "rejected",
        _ => "confirmed",
    };
    if decision == "revoke" {
        sqlx::query(
            "UPDATE asset_documents
             SET revoked_at = now(), revoked_by = $3, version = version + 1, updated_at = now()
             WHERE id = $1 AND company_id = $2",
        )
        .bind(document_id)
        .bind(scope.company_id)
        .bind(account.id)
        .execute(&mut *tx)
        .await?;
    } else {
        sqlx::query(
            "UPDATE asset_documents
             SET review_state = $3, reviewed_by = $4, reviewed_at = now(),
                 inspection_result = COALESCE($5, inspection_result),
                 version = version + 1, updated_at = now()
             WHERE id = $1 AND company_id = $2",
        )
        .bind(document_id)
        .bind(scope.company_id)
        .bind(review)
        .bind(account.id)
        .bind(body.inspection_result.as_deref())
        .execute(&mut *tx)
        .await?;
    }
    api_error::audit(
        &mut tx,
        "asset_document_reviewed",
        account.id,
        scope.company_id,
        ("asset_document", document_id),
        &format!("review {decision}"),
    )
    .await?;
    tx.commit().await?;
    schedule_reminders(&state.pool);
    Ok(Json(json!({
        "id": document_id,
        "decision": decision,
        "note": "Confirmation is a review inside Zoom. It is not proof the certificate is authentic or that an inspection passed unless that result was entered."
    })))
}

async fn save_document(
    pool: &PgPool,
    scope: &Scope,
    actor: Uuid,
    existing: Option<Uuid>,
    body: &DocumentBody,
    review: &str,
) -> Result<Uuid, ApiError> {
    let kind = sqlx::query_as::<_, (String, bool, bool, String)>(
        "SELECT applies_to, requires_expiry, personal, sensitivity FROM asset_document_types
         WHERE id = $1 AND company_id = $2 AND active",
    )
    .bind(body.document_type_id)
    .bind(scope.company_id)
    .fetch_optional(pool)
    .await?
    .ok_or(ApiError::validation(
        "document_type",
        "Choose a document type from configuration.",
    ))?;
    let requested_state = body.expiry_state.as_deref().unwrap_or("").trim();
    let mut no_expiry = body.no_expiry.unwrap_or(false);
    let mut expiry = optional_date(body.expiry_date.as_deref())?;
    let expiry_state = match requested_state {
        "dated" | "no_expiry" | "not_applicable" | "unknown" => requested_state.to_owned(),
        _ if no_expiry => "no_expiry".to_owned(),
        _ if expiry.is_some() => "dated".to_owned(),
        _ => "unknown".to_owned(),
    };
    no_expiry = expiry_state == "no_expiry";
    if expiry_state != "dated" {
        expiry = None;
    }
    if expiry_state == "dated" && expiry.is_none() {
        return Err(ApiError::validation(
            "expiry_date",
            "Enter the expiry date, or choose no expiry, not applicable, or unknown.",
        ));
    }
    if no_expiry && expiry.is_some() {
        return Err(ApiError::validation(
            "expiry_date",
            "No expiry is explicit. Clear the expiry date or turn no expiry off.",
        ));
    }
    if kind.1 && matches!(expiry_state.as_str(), "no_expiry" | "not_applicable") {
        required(
            body.exception_reason.as_deref().unwrap_or(""),
            400,
            "exception_reason",
            "This document type expects an expiry. No expiry needs an audited reason of at least 8 characters.",
        )?;
        if body
            .exception_reason
            .as_deref()
            .unwrap_or("")
            .trim()
            .chars()
            .count()
            < 8
        {
            return Err(ApiError::validation(
                "exception_reason",
                "This document type expects an expiry. No expiry needs an audited reason of at least 8 characters.",
            ));
        }
    }
    if let Some(result) = body.inspection_result.as_deref() {
        one_of(
            result,
            &["pending", "passed", "failed", "conditional"],
            "inspection_result",
            "Choose pending, passed, failed, or conditional.",
        )?;
        if !kind.2 && result != "pending" && !kind.1 && false {
            let _ = result;
        }
    }
    let vertical = if let Some(asset_id) = body.asset_id {
        visible_asset(pool, scope, asset_id).await?
    } else if let Some(staff_id) = body.staff_id {
        let staff_vertical = sqlx::query_scalar::<_, Option<Uuid>>(
            "SELECT vertical_id FROM staff_members WHERE id = $1 AND company_id = $2",
        )
        .bind(staff_id)
        .bind(scope.company_id)
        .fetch_optional(pool)
        .await?
        .ok_or(ApiError::validation(
            "staff_id",
            "Choose the staff member this document belongs to.",
        ))?;
        scope.require_visible(staff_vertical)?;
        staff_vertical
    } else {
        None
    };
    let personal_subject = matches!(kind.0.as_str(), "person" | "staff");
    let company_scope = matches!(kind.0.as_str(), "company" | "party" | "financial");
    if personal_subject || company_scope || matches!(kind.3.as_str(), "personal" | "salary") {
        if !crate::password::allows(&scope.role, "manage_documents") {
            return Err(crate::access::AccessError::Forbidden.into());
        }
    }
    if kind.0 == "staff" && body.staff_id.is_none() {
        return Err(ApiError::validation(
            "staff_id",
            "Choose the staff member this document belongs to.",
        ));
    }
    if body.staff_id.is_some() && kind.0 != "staff" {
        return Err(ApiError::validation(
            "document_subject",
            "A staff document uses a staff document type. It is not stored on a vehicle or asset.",
        ));
    }
    if personal_subject && body.asset_id.is_some() {
        return Err(ApiError::validation(
            "document_subject",
            "A personal document is linked to a person, not saved as the asset's own certificate.",
        ));
    }
    if !personal_subject && !company_scope && body.asset_id.is_none() {
        return Err(ApiError::validation(
            "document_asset",
            "Choose the asset this document belongs to.",
        ));
    }
    if company_scope
        && (body.asset_id.is_some()
            || body.subject_user_id.is_some()
            || body.subject_contact_id.is_some())
    {
        return Err(ApiError::validation(
            "document_subject",
            "A company document is saved for the company. Link it to a party, staff member, asset, job, or financial record afterwards.",
        ));
    }
    if let Some(user) = body.subject_user_id.or(body.responsible_user_id) {
        require_member(pool, scope.company_id, user).await?;
    }
    let reference = optional_text(
        body.reference_number.as_deref(),
        80,
        "reference_number",
        "The reference is too long.",
    )?;
    let issuer = optional_text(
        body.issuer_name.as_deref(),
        160,
        "issuer_name",
        "The issuer name is too long.",
    )?;
    let defects = optional_text(
        body.defects.as_deref(),
        4000,
        "defects",
        "The defects note is too long.",
    )?;
    let exception = optional_text(
        body.exception_reason.as_deref(),
        400,
        "exception_reason",
        "The exception reason is too long.",
    )?;
    let issue = optional_date(body.issue_date.as_deref())?;
    let valid_from = optional_date(body.valid_from.as_deref())?;
    let inspection = optional_date(body.inspection_date.as_deref())?;
    let next_due = optional_date(body.next_inspection_due.as_deref())?;
    let retest = optional_date(body.retest_deadline.as_deref())?;
    let personal = kind.2 || matches!(kind.3.as_str(), "personal" | "salary");
    let salary_related = kind.3 == "salary";
    let title = optional_text(
        body.title.as_deref(),
        160,
        "title",
        "The document title is too long.",
    )?;
    let country = optional_text(
        body.issuing_country.as_deref(),
        80,
        "issuing_country",
        "The issuing country is too long.",
    )?;
    let notes = optional_text(
        body.notes.as_deref(),
        2000,
        "notes",
        "The notes are too long.",
    )?;
    if crate::assets_rules::looks_like_credential(&notes)
        || crate::assets_rules::looks_like_credential(&title)
    {
        return Err(ApiError::validation(
            "notes",
            "Portal passwords, eKey secrets, and one-time codes are not stored on a document.",
        ));
    }
    let period = body
        .reporting_period
        .as_deref()
        .unwrap_or("")
        .trim()
        .to_owned();
    let period_ok = period.is_empty()
        || (period.len() == 7
            && period.as_bytes()[4] == b'-'
            && period.as_bytes()[..4].iter().all(u8::is_ascii_digit)
            && period.as_bytes()[5..].iter().all(u8::is_ascii_digit));
    if !period_ok {
        return Err(ApiError::validation(
            "reporting_period",
            "Enter the reporting period as YYYY-MM. It is not an expiry date.",
        ));
    }
    let review_on = optional_date(body.review_on.as_deref())?;
    let notice_deadline = optional_date(body.notice_deadline.as_deref())?;
    if let Some(bill_id) = body.linked_bill_id {
        let found: Option<Uuid> =
            sqlx::query_scalar("SELECT id FROM supplier_bills WHERE id = $1 AND company_id = $2")
                .bind(bill_id)
                .bind(scope.company_id)
                .fetch_optional(pool)
                .await?;
        if found.is_none() {
            return Err(ApiError::validation(
                "linked_bill_id",
                "That bill is not in this company. Linking a bill does not post it again.",
            ));
        }
    }
    if let Some(payment_id) = body.linked_payment_id {
        let found: Option<Uuid> = sqlx::query_scalar(
            "SELECT id FROM supplier_payments WHERE id = $1 AND company_id = $2",
        )
        .bind(payment_id)
        .bind(scope.company_id)
        .fetch_optional(pool)
        .await?;
        if found.is_none() {
            return Err(ApiError::validation(
                "linked_payment_id",
                "That payment is not in this company. Linking it does not post another payment.",
            ));
        }
    }
    let mut tx = pool.begin().await?;
    let id = if let Some(id) = existing {
        let version = body.version.ok_or(ApiError::validation(
            "document_version",
            "Reload the document before saving it.",
        ))?;
        sqlx::query_scalar::<_, Uuid>(
            "UPDATE asset_documents SET
                asset_id = $3, subject_user_id = $4, subject_contact_id = $5, document_type_id = $6,
                reference_number = $7, issuer_name = $8, issuer_organization_id = $9,
                issue_date = $10::date, valid_from = $11::date, expiry_date = $12::date,
                no_expiry = $13, inspection_date = $14::date, next_inspection_due = $15::date,
                inspection_result = $16, defects = $17, retest_deadline = $18::date,
                responsible_user_id = $19, predecessor_id = $20, exception_reason = $21,
                personal = $22, vertical_id = $23, company_scope = $25, review_state = 'needs_review',
                reviewed_by = NULL, reviewed_at = NULL, version = version + 1, updated_at = now(),
                staff_id = $26, registration_id = $27, branch_id = $28, premises_id = $29,
                title = $30, issuing_country = $31, expiry_state = $32, review_on = $33::date,
                notice_deadline = $34::date, notes = $35, reporting_period = $36,
                linked_bill_id = $37, linked_payment_id = $38, salary_related = $39
             WHERE id = $1 AND company_id = $2 AND version = $24
             RETURNING id",
        )
        .bind(id)
        .bind(scope.company_id)
        .bind(body.asset_id)
        .bind(body.subject_user_id)
        .bind(body.subject_contact_id)
        .bind(body.document_type_id)
        .bind(&reference)
        .bind(&issuer)
        .bind(body.issuer_organization_id)
        .bind(&issue)
        .bind(&valid_from)
        .bind(&expiry)
        .bind(no_expiry)
        .bind(&inspection)
        .bind(&next_due)
        .bind(body.inspection_result.as_deref())
        .bind(&defects)
        .bind(&retest)
        .bind(body.responsible_user_id)
        .bind(body.predecessor_id)
        .bind(&exception)
        .bind(personal)
        .bind(vertical)
        .bind(version)
        .bind(company_scope)
        .bind(body.staff_id)
        .bind(body.registration_id)
        .bind(body.branch_id)
        .bind(body.premises_id)
        .bind(&title)
        .bind(&country)
        .bind(&expiry_state)
        .bind(&review_on)
        .bind(&notice_deadline)
        .bind(&notes)
        .bind(&period)
        .bind(body.linked_bill_id)
        .bind(body.linked_payment_id)
        .bind(salary_related)
        .fetch_optional(&mut *tx)
        .await?
        .ok_or(ApiError::conflict(
            "document_version",
            "This document was saved by someone else. Reload it and try again.",
        ))?
    } else {
        sqlx::query_scalar::<_, Uuid>(
            "INSERT INTO asset_documents (
                company_id, vertical_id, asset_id, subject_user_id, subject_contact_id,
                document_type_id, reference_number, issuer_name, issuer_organization_id,
                issue_date, valid_from, expiry_date, no_expiry, inspection_date,
                next_inspection_due, inspection_result, defects, retest_deadline,
                responsible_user_id, predecessor_id, exception_reason, personal,
                review_state, created_by, company_scope, staff_id, registration_id, branch_id,
                premises_id, title, issuing_country, expiry_state, review_on, notice_deadline,
                notes, reporting_period, linked_bill_id, linked_payment_id, salary_related
             ) VALUES (
                $1, $2, $3, $4, $5, $6, $7, $8, $9, $10::date, $11::date, $12::date, $13,
                $14::date, $15::date, $16, $17, $18::date, $19, $20, $21, $22, $23, $24, $25,
                $26, $27, $28, $29, $30, $31, $32, $33::date, $34::date, $35, $36, $37, $38, $39
             ) RETURNING id",
        )
        .bind(scope.company_id)
        .bind(vertical)
        .bind(body.asset_id)
        .bind(body.subject_user_id)
        .bind(body.subject_contact_id)
        .bind(body.document_type_id)
        .bind(&reference)
        .bind(&issuer)
        .bind(body.issuer_organization_id)
        .bind(&issue)
        .bind(&valid_from)
        .bind(&expiry)
        .bind(no_expiry)
        .bind(&inspection)
        .bind(&next_due)
        .bind(body.inspection_result.as_deref())
        .bind(&defects)
        .bind(&retest)
        .bind(body.responsible_user_id)
        .bind(body.predecessor_id)
        .bind(&exception)
        .bind(personal)
        .bind(review)
        .bind(actor)
        .bind(company_scope)
        .bind(body.staff_id)
        .bind(body.registration_id)
        .bind(body.branch_id)
        .bind(body.premises_id)
        .bind(&title)
        .bind(&country)
        .bind(&expiry_state)
        .bind(&review_on)
        .bind(&notice_deadline)
        .bind(&notes)
        .bind(&period)
        .bind(body.linked_bill_id)
        .bind(body.linked_payment_id)
        .bind(salary_related)
        .fetch_one(&mut *tx)
        .await?
    };
    if let Some(staff_id) = body.staff_id {
        sqlx::query(
            "INSERT INTO asset_document_links (company_id, document_id, record_kind, record_id, created_by)
             VALUES ($1, $2, 'staff_member', $3, $4)
             ON CONFLICT ON CONSTRAINT asset_document_links_once DO NOTHING",
        )
        .bind(scope.company_id)
        .bind(id)
        .bind(staff_id)
        .bind(actor)
        .execute(&mut *tx)
        .await?;
    }
    for (kind_name, record_id) in [
        ("registration", body.registration_id),
        ("branch", body.branch_id),
        ("premises", body.premises_id),
    ] {
        let Some(record_id) = record_id else { continue };
        sqlx::query(
            "INSERT INTO asset_document_links (company_id, document_id, record_kind, record_id, created_by)
             VALUES ($1, $2, $3, $4, $5)
             ON CONFLICT ON CONSTRAINT asset_document_links_once DO NOTHING",
        )
        .bind(scope.company_id)
        .bind(id)
        .bind(kind_name)
        .bind(record_id)
        .bind(actor)
        .execute(&mut *tx)
        .await?;
    }
    api_error::audit(
        &mut tx,
        "asset_document_saved",
        actor,
        scope.company_id,
        ("asset_document", id),
        "document saved for review",
    )
    .await?;
    tx.commit().await?;
    Ok(id)
}

#[derive(Deserialize)]
struct SuggestBody {
    text: String,
}

async fn suggest_document(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Json(body): Json<SuggestBody>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    Ok(Json(suggest_value(&state.pool, &scope, &body.text).await?))
}

async fn suggest_file(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    mut multipart: Multipart,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let mut text_pages = None;
    let mut file_name = "document.pdf".to_owned();
    let mut expected = String::new();
    while let Some(field) = multipart
        .next_field()
        .await
        .map_err(|_| ApiError::InvalidRequest)?
    {
        match field.name() {
            Some("expected_kind") => {
                expected = field.text().await.unwrap_or_default();
            }
            Some("file") => {
                file_name = field.file_name().unwrap_or("document.pdf").to_owned();
                let content_type = field.content_type().unwrap_or("application/pdf").to_owned();
                let bytes = field.bytes().await.map_err(|_| ApiError::InvalidRequest)?;
                if bytes.len() > state.max_attachment_bytes {
                    return Err(ApiError::validation(
                        "attachment_size",
                        "The file is larger than the upload limit. It was not read.",
                    ));
                }
                crate::attachments::inspect_bytes(&file_name, &content_type, &bytes)?;
                text_pages = Some((
                    crate::import_parse::document_pages(&bytes, &content_type)
                        .map_err(read_failure)?,
                    sha256_hex(&bytes),
                ));
            }
            _ => {}
        }
    }
    let (pages, checksum) = text_pages.ok_or(ApiError::validation(
        "file",
        "Choose a PDF, JPEG, or PNG. The file stays on this computer.",
    ))?;
    let joined = pages
        .iter()
        .map(|(_, text)| text.as_str())
        .collect::<Vec<_>>()
        .join("\n");
    let mut value = suggest_value(&state.pool, &scope, &joined).await?;
    let reading = stored_reading(
        &state.pool,
        &scope,
        account.id,
        &file_name,
        &expected,
        &checksum,
        &pages,
    )
    .await?;
    if let Some(object) = value.as_object_mut() {
        object.insert("reading".to_owned(), reading);
    }
    Ok(Json(value))
}

async fn local_model_status(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<Value>, ApiError> {
    authorize(&state, &account, company_id, "write_journals").await?;
    let probe = tokio::task::spawn_blocking(crate::import_analyze::local_model_presence)
        .await
        .map_err(|_| ApiError::Unavailable)?;
    Ok(Json(json!({
        "state": probe.state,
        "model": probe.model,
        "inference": probe.inference,
        "detail": model_detail(&probe)
    })))
}

async fn suggest_vehicle_files(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    mut multipart: Multipart,
) -> Result<Json<Value>, ApiError> {
    authorize(&state, &account, company_id, "write_journals").await?;
    let mut files = Vec::new();
    while let Some(field) = multipart
        .next_field()
        .await
        .map_err(|_| ApiError::InvalidRequest)?
    {
        if field.name() != Some("file") {
            continue;
        }
        let file_name = field.file_name().unwrap_or("document.pdf").to_owned();
        let content_type = field.content_type().unwrap_or("application/pdf").to_owned();
        let bytes = field.bytes().await.map_err(|_| ApiError::InvalidRequest)?;
        if bytes.len() > state.max_attachment_bytes {
            return Err(ApiError::validation(
                "attachment_size",
                "The file is larger than the upload limit. It was not read.",
            ));
        }
        crate::attachments::inspect_bytes(&file_name, &content_type, &bytes)?;
        files.push((file_name, content_type, bytes.to_vec()));
    }
    if files.is_empty() {
        return Err(ApiError::validation(
            "file",
            "Choose a PDF, JPEG, or PNG. The file stays on this computer.",
        ));
    }
    if files.len() > 8 {
        return Err(ApiError::validation(
            "file",
            "Upload up to 8 vehicle documents at a time.",
        ));
    }
    let review = tokio::task::spawn_blocking(move || review_uploaded_vehicle_files(files))
        .await
        .map_err(|_| ApiError::Unavailable)?;
    Ok(Json(review))
}

fn model_detail(probe: &crate::import_analyze::ModelProbe) -> String {
    match probe.state {
        "ready" if probe.inference => {
            format!("Local AI ready. Model {} answered a check.", probe.model)
        }
        "ready" => format!(
            "Local AI ready. Model {} is available on this computer.",
            probe.model
        ),
        "timed_out" => format!(
            "Local AI timed out. Model {} did not answer in time.",
            probe.model
        ),
        _ => "Local AI unavailable. No model answered a check on this computer.".to_owned(),
    }
}

fn review_uploaded_vehicle_files(files: Vec<(String, String, Vec<u8>)>) -> Value {
    let mut batch = Vec::new();
    let mut failed = Vec::new();
    for (name, content_type, bytes) in files {
        match crate::import_parse::document_pages(&bytes, &content_type) {
            Ok(pages) => {
                let typed = pages
                    .into_iter()
                    .map(|(number, text)| crate::document_read::Page { number, text })
                    .collect::<Vec<_>>();
                let scanned = content_type == "application/pdf"
                    && crate::import_parse::pdf_needs_rasterizer(&bytes);
                batch.push(crate::vehicle_batch::BatchFile {
                    name,
                    pages: typed,
                    ocr: content_type.starts_with("image/") || scanned,
                });
            }
            Err(message) => failed.push((name, message)),
        }
    }
    let probe = crate::import_analyze::local_model_presence();
    let mut review = crate::vehicle_batch::review_vehicle_files(
        &batch,
        &crate::vehicle_batch::ModelAssist {
            state: probe.state,
            model: probe.model.clone(),
            json: None,
            document: "not_needed",
        },
    );
    if let Some(service) = review.get_mut("service").and_then(Value::as_object_mut) {
        service.insert("inference".to_owned(), json!(false));
        service.insert("document_inference".to_owned(), json!(false));
        service.insert("detail".to_owned(), json!(model_detail(&probe)));
    }
    if let Some(documents) = review.get_mut("documents").and_then(Value::as_array_mut) {
        for (name, message) in failed {
            documents.push(json!({
                "file_name": name,
                "pages": [],
                "kind": "unknown",
                "role": "rejected",
                "message": message,
                "status": crate::vehicle_batch::failed_read_status(&message),
                "accepted": false,
                "fields": [],
                "choices": []
            }));
        }
    }
    review
}

fn sha256_hex(bytes: &[u8]) -> String {
    let digest = Sha256::digest(bytes);
    digest.iter().map(|byte| format!("{byte:02x}")).collect()
}

fn reader_kind(code: &str) -> String {
    match code.trim().to_ascii_lowercase().as_str() {
        "" => String::new(),
        "rp" | "residence" => "residence_permit".to_owned(),
        "cr" | "commercial_registration" => "cr_certificate".to_owned(),
        other => other.to_owned(),
    }
}

async fn stored_reading(
    pool: &PgPool,
    scope: &Scope,
    actor: Uuid,
    file_name: &str,
    expected: &str,
    checksum: &str,
    pages: &[(i32, String)],
) -> Result<Value, ApiError> {
    let expected = reader_kind(expected);
    let typed: Vec<crate::document_read::Page> = pages
        .iter()
        .map(|(number, text)| crate::document_read::Page {
            number: *number,
            text: text.clone(),
        })
        .collect();
    let mut reading = crate::document_read::read_pages(
        &typed,
        if expected.is_empty() {
            None
        } else {
            Some(expected.as_str())
        },
    );
    let excerpt: String = pages
        .iter()
        .map(|(_, text)| text.as_str())
        .collect::<Vec<_>>()
        .join("\n");
    let excerpt = excerpt.chars().take(4000).collect::<String>();
    if let Some(model) = crate::import_analyze::local_document_json(&excerpt) {
        crate::document_read::apply_model(&mut reading, &typed, &model);
    }
    let previous: Option<String> = sqlx::query_scalar(
        "SELECT file_name FROM document_readings
         WHERE company_id = $1 AND checksum_sha256 = $2
         ORDER BY created_at DESC LIMIT 1",
    )
    .bind(scope.company_id)
    .bind(checksum)
    .fetch_optional(pool)
    .await
    .unwrap_or(None);
    if let Some(name) = previous {
        reading.accepted = false;
        reading.message = crate::document_read::duplicate_message(&name);
        reading.flags.push(crate::document_read::Flag {
            code: "duplicate_upload",
            message: reading.message.clone(),
        });
    }
    reading.activates_staff = false;
    let may_confirm = reading.accepted && reading.confirms_identity;
    reading.confirms_identity = false;
    let draft = json!({
        "kind": reading.kind,
        "kind_name": reading.kind_name,
        "fields": reading.fields.iter().map(|field| json!({
            "field": field.field,
            "value": field.value,
            "source_page": field.source_page,
            "needs_attention": field.needs_attention,
            "evidence": field.evidence
        })).collect::<Vec<_>>(),
        "flags": reading.flags.iter().map(|flag| json!({"code": flag.code, "message": flag.message})).collect::<Vec<_>>()
    });
    let id: Option<Uuid> = sqlx::query_scalar(
        "INSERT INTO document_readings (
            company_id, checksum_sha256, detected_kind, expected_kind, file_name,
            extracted_text, draft, message, accepted, created_by
         ) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10)
         RETURNING id",
    )
    .bind(scope.company_id)
    .bind(checksum)
    .bind(reading.kind)
    .bind(&reading.expected_kind)
    .bind(file_name)
    .bind(&excerpt)
    .bind(&draft)
    .bind(&reading.message)
    .bind(reading.accepted)
    .bind(actor)
    .fetch_optional(pool)
    .await
    .ok()
    .flatten();
    Ok(json!({
        "id": id,
        "kind": reading.kind,
        "kind_name": reading.kind_name,
        "expected_kind": reading.expected_kind,
        "accepted": reading.accepted,
        "message": reading.message,
        "activates_staff": false,
        "confirms_identity": false,
        "may_confirm_identity": may_confirm,
        "model_status": reading.model_status,
        "fields": draft["fields"],
        "flags": draft["flags"],
        "sent_externally": false
    }))
}

async fn reading_text(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, reading_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let row = sqlx::query_as::<
        _,
        (
            String,
            String,
            String,
            Option<String>,
            Option<Uuid>,
            Option<Uuid>,
        ),
    >(
        "SELECT detected_kind, file_name, extracted_text, corrected_kind, document_id, created_by
         FROM document_readings WHERE id = $1 AND company_id = $2",
    )
    .bind(reading_id)
    .bind(company_id)
    .fetch_optional(&state.pool)
    .await?
    .ok_or(ApiError::NotFound)?;
    match crate::document_access::require_reading(
        &state.pool,
        &scope,
        account.id,
        row.4,
        &row.0,
        row.3.as_deref(),
        row.5,
    )
    .await
    {
        Ok(()) => {}
        Err(crate::document_access::ReadTextError::NotFound) => return Err(ApiError::NotFound),
        Err(crate::document_access::ReadTextError::Unavailable) => {
            return Err(ApiError::Unavailable);
        }
        Err(crate::document_access::ReadTextError::DownloadDenied) => {
            return Err(ApiError::Denied {
                code: "download_denied",
                message: "You can view this record, but you cannot download the file or its extracted text.",
            });
        }
    }
    Ok(Json(json!({
        "kind": row.0,
        "file_name": row.1,
        "text": row.2
    })))
}

#[derive(Deserialize)]
struct ReclassifyBody {
    kind: String,
}

async fn reclassify_reading(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, reading_id)): Path<(Uuid, Uuid)>,
    Json(body): Json<ReclassifyBody>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "manage_documents").await?;
    let kind = reader_kind(&body.kind);
    if crate::document_read::kind_name(&kind) == "Unknown" && kind != "unknown" {
        return Err(ApiError::validation(
            "document_kind",
            "Choose a document type Zoom recognises, or Unknown.",
        ));
    }
    let updated = sqlx::query(
        "UPDATE document_readings
         SET corrected_kind = $3, corrected_by = $4
         WHERE id = $1 AND company_id = $2",
    )
    .bind(reading_id)
    .bind(company_id)
    .bind(&kind)
    .bind(account.id)
    .execute(&state.pool)
    .await?;
    if updated.rows_affected() == 0 {
        return Err(ApiError::NotFound);
    }
    let _ = scope;
    Ok(Json(json!({ "corrected_kind": kind })))
}

fn read_failure(message: String) -> ApiError {
    if message == crate::import_parse::OCR_SETUP || message.contains("Tesseract") {
        ApiError::validation("ocr_unavailable", crate::import_parse::OCR_SETUP)
    } else {
        ApiError::validation(
            "text_not_read",
            "This file has no text Zoom can read on this computer. Nothing was guessed and it was not sent out.",
        )
    }
}

async fn suggest_value(pool: &PgPool, scope: &Scope, text: &str) -> Result<Value, ApiError> {
    let mut suggestions: Vec<Value> = suggest_from_text(text)
        .into_iter()
        .map(|item| {
            json!({
                "field": item.field,
                "value": item.value,
                "confidence": item.confidence,
                "uncertain": item.uncertain,
                "evidence": item.evidence
            })
        })
        .collect();
    if let Some(vin) = suggestions
        .iter()
        .find(|item| item["field"] == "chassis_vin")
    {
        let value = vin["value"].as_str().unwrap_or("");
        let vin_matches: i64 = sqlx::query_scalar(
            "SELECT COUNT(*) FROM asset_vehicles WHERE company_id = $1 AND lower(btrim(chassis_vin)) = lower(btrim($2))",
        )
        .bind(scope.company_id)
        .bind(value)
        .fetch_one(pool)
        .await?;
        let plate = suggestions
            .iter()
            .find(|item| item["field"] == "plate_number")
            .and_then(|item| item["value"].as_str())
            .unwrap_or("");
        let plate_matches: i64 = if plate.is_empty() {
            0
        } else {
            sqlx::query_scalar(
                "SELECT COUNT(*) FROM asset_vehicles WHERE company_id = $1 AND lower(plate_number) = lower($2)",
            )
            .bind(scope.company_id)
            .bind(plate)
            .fetch_one(pool)
            .await?
        };
        if let Some((by, uncertain)) = identity_match(vin_matches as usize, plate_matches as usize)
        {
            suggestions.push(json!({
                "field": "identity_match",
                "value": by,
                "uncertain": uncertain,
                "evidence": "A plate match is not the vehicle's identity."
            }));
        }
    }
    let (personnel, mut flags) = suggest_personnel_text(text);
    for item in personnel {
        if item.field == "document_type"
            && suggestions
                .iter()
                .any(|row| row["field"] == "document_type")
        {
            flags.push(crate::assets_rules::TextFlag {
                code: "type_conflict",
                message: "The file mentions more than one document kind. Choose the type yourself.",
            });
            continue;
        }
        suggestions.push(json!({
            "field": item.field,
            "value": item.value,
            "confidence": if item.uncertain { "low" } else { "low" },
            "uncertain": true,
            "evidence": item.evidence,
            "confirmed": false
        }));
    }
    if let Some(number) = suggestions
        .iter()
        .find(|item| item["field"] == "cr_number")
        .and_then(|item| item["value"].as_str())
        .map(str::to_owned)
    {
        let known = sqlx::query_as::<_, (String, Uuid)>(
            "SELECT cr_number, id FROM company_registrations WHERE company_id = $1",
        )
        .bind(scope.company_id)
        .fetch_all(pool)
        .await?;
        let pairs: Vec<(String, String)> = known
            .into_iter()
            .map(|(number, id)| (number, id.to_string()))
            .collect();
        let view: Vec<(&str, &str)> = pairs
            .iter()
            .map(|(number, id)| (number.as_str(), id.as_str()))
            .collect();
        if let Some(id) = crate::assets_rules::exact_registration(&number, &view) {
            suggestions.push(json!({
                "field": "registration_id",
                "value": id,
                "uncertain": true,
                "confirmed": false,
                "evidence": "exact commercial registration text"
            }));
        } else {
            flags.push(crate::assets_rules::TextFlag {
                code: "company_mismatch",
                message: "The registration number in the file does not exactly match a company registration. It was not linked.",
            });
        }
    }
    Ok(json!({
        "suggestions": suggestions,
        "flags": flags.into_iter().map(|flag| json!({"code": flag.code, "message": flag.message})).collect::<Vec<_>>(),
        "requires_confirmation": true,
        "sent_externally": false,
        "authenticity": "A reading of the file is not a government check and does not confirm that the document is authentic.",
        "note": "Suggestions stay unconfirmed until you save them. A similar name is not used to choose a person."
    }))
}

#[derive(Deserialize)]
struct AssignmentBody {
    asset_id: Uuid,
    assignee_user_id: Option<Uuid>,
    assignee_contact_id: Option<Uuid>,
    job_id: Option<Uuid>,
    location: Option<String>,
    handed_over_at: String,
    condition_out: Option<String>,
    reading_out: Option<String>,
    reading_unit: Option<String>,
    notes: Option<String>,
    override_reason: Option<String>,
}

async fn list_assignments(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<ListQuery>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "view_company").await?;
    let filter = scope.list_filter(View::parse(query.vertical.as_deref())?)?;
    let restrict = filter.ids.is_some();
    let ids = filter.ids.clone().unwrap_or_default();
    let rows = sqlx::query_as::<_, AssignmentRow>(
        "SELECT g.id, g.asset_id, a.reference, a.name, g.assignee_user_id, u.username,
                g.location, g.handed_over_at::text, g.returned_at::text, g.condition_out,
                g.condition_in, g.notes, g.override_reason
         FROM asset_assignments g
         JOIN assets a ON a.id = g.asset_id
         LEFT JOIN users u ON u.id = g.assignee_user_id
         WHERE g.company_id = $1
           AND (NOT $2 OR ($3 AND a.vertical_id IS NULL) OR a.vertical_id = ANY($4))
         ORDER BY g.handed_over_at DESC
         LIMIT 500",
    )
    .bind(scope.company_id)
    .bind(restrict)
    .bind(filter.unassigned)
    .bind(&ids)
    .fetch_all(&state.pool)
    .await?;
    Ok(Json(json!({
        "assignments": rows.into_iter().map(|row| json!({
            "id": row.id,
            "asset_id": row.asset_id,
            "asset_reference": row.reference,
            "asset_name": row.name,
            "assignee_user_id": row.assignee_user_id,
            "assignee_username": row.username,
            "location": row.location,
            "handed_over_at": row.handed_over_at,
            "returned_at": row.returned_at,
            "condition_out": row.condition_out,
            "condition_in": row.condition_in,
            "notes": row.notes,
            "override_reason": row.override_reason
        })).collect::<Vec<_>>()
    })))
}

#[derive(sqlx::FromRow)]
struct AssignmentRow {
    id: Uuid,
    asset_id: Uuid,
    reference: String,
    name: String,
    assignee_user_id: Option<Uuid>,
    username: Option<String>,
    location: String,
    handed_over_at: String,
    returned_at: Option<String>,
    condition_out: String,
    condition_in: String,
    notes: String,
    override_reason: String,
}

async fn create_assignment(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Json(body): Json<AssignmentBody>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    visible_asset(&state.pool, &scope, body.asset_id).await?;
    if body.assignee_user_id.is_some() == body.assignee_contact_id.is_some() {
        return Err(ApiError::validation(
            "assignee",
            "Choose either a company member or an existing contact.",
        ));
    }
    if let Some(user) = body.assignee_user_id {
        require_member(&state.pool, scope.company_id, user).await?;
    }
    if let Some(contact) = body.assignee_contact_id {
        require_contact(&state.pool, scope.company_id, contact).await?;
    }
    let warnings = asset_warning_rows(&state.pool, &scope, account.id, body.asset_id).await?;
    let settings = sqlx::query_as::<_, (bool, bool, bool)>(
        "SELECT block_failed, block_expired, block_missing FROM asset_company_settings WHERE company_id = $1",
    )
    .bind(scope.company_id)
    .fetch_optional(&state.pool)
    .await?
    .unwrap_or((false, false, false));
    let blocked = warnings.iter().any(|warning| {
        let kind = warning["kind"].as_str().unwrap_or("");
        (settings.0 && kind == "failed_inspection")
            || (settings.1 && kind == "expired_required")
            || (settings.2 && (kind == "missing_required" || kind == "unresolved_requirement"))
    });
    let reason = body.override_reason.clone().unwrap_or_default();
    if blocked && reason.trim().chars().count() < 8 {
        return Err(ApiError::validation(
            "assignment_blocked",
            "This asset has a blocking document or inspection warning. An authorised override needs a reason of at least 8 characters.",
        ));
    }
    let location = optional_text(
        body.location.as_deref(),
        200,
        "location",
        "The location is too long.",
    )?;
    let notes = optional_text(
        body.notes.as_deref(),
        2000,
        "notes",
        "The notes are too long.",
    )?;
    let condition = optional_text(
        body.condition_out.as_deref(),
        400,
        "condition",
        "The condition note is too long.",
    )?;
    let mut tx = state.pool.begin().await?;
    let id = sqlx::query_scalar::<_, Uuid>(
        "INSERT INTO asset_assignments (
            company_id, asset_id, assignee_user_id, assignee_contact_id, job_id, location,
            handed_over_at, condition_out, reading_out, reading_unit, notes, override_reason, created_by
         ) VALUES (
            $1, $2, $3, $4, $5, $6, $7::timestamptz, $8, $9::numeric, $10, $11, $12, $13
         ) RETURNING id",
    )
    .bind(scope.company_id)
    .bind(body.asset_id)
    .bind(body.assignee_user_id)
    .bind(body.assignee_contact_id)
    .bind(body.job_id)
    .bind(&location)
    .bind(body.handed_over_at.trim())
    .bind(&condition)
    .bind(body.reading_out.as_deref())
    .bind(body.reading_unit.as_deref())
    .bind(&notes)
    .bind(reason.trim())
    .bind(account.id)
    .fetch_one(&mut *tx)
    .await?;
    sqlx::query(
        "UPDATE assets SET status = 'assigned', updated_at = now(), version = version + 1
         WHERE id = $1 AND company_id = $2 AND status = 'available'",
    )
    .bind(body.asset_id)
    .bind(scope.company_id)
    .execute(&mut *tx)
    .await?;
    api_error::audit(
        &mut tx,
        if blocked {
            "asset_assignment_override"
        } else {
            "asset_assigned"
        },
        account.id,
        scope.company_id,
        ("asset_assignment", id),
        if blocked {
            reason.trim()
        } else {
            "handed over"
        },
    )
    .await?;
    tx.commit().await?;
    Ok(Json(json!({"id": id, "warnings": warnings})))
}

#[derive(Deserialize)]
struct ReturnBody {
    returned_at: String,
    condition_in: Option<String>,
    reading_in: Option<String>,
    notes: Option<String>,
}

async fn return_assignment(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, assignment_id)): Path<(Uuid, Uuid)>,
    Json(body): Json<ReturnBody>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let condition = optional_text(
        body.condition_in.as_deref(),
        400,
        "condition",
        "The return condition is too long.",
    )?;
    let notes = optional_text(
        body.notes.as_deref(),
        2000,
        "notes",
        "The notes are too long.",
    )?;
    let mut tx = state.pool.begin().await?;
    let asset_id = sqlx::query_scalar::<_, Uuid>(
        "UPDATE asset_assignments
         SET returned_at = $3::timestamptz, condition_in = $4, reading_in = $5::numeric,
             notes = CASE WHEN $6 = '' THEN notes ELSE $6 END
         WHERE id = $1 AND company_id = $2 AND returned_at IS NULL
         RETURNING asset_id",
    )
    .bind(assignment_id)
    .bind(scope.company_id)
    .bind(body.returned_at.trim())
    .bind(&condition)
    .bind(body.reading_in.as_deref())
    .bind(&notes)
    .fetch_optional(&mut *tx)
    .await?
    .ok_or(ApiError::validation(
        "assignment_returned",
        "This assignment was already returned, or it is not in this company.",
    ))?;
    sqlx::query(
        "UPDATE assets SET status = 'available', updated_at = now(), version = version + 1
         WHERE id = $1 AND company_id = $2 AND status = 'assigned'
           AND NOT EXISTS (
                SELECT 1 FROM asset_assignments
                WHERE asset_id = $1 AND returned_at IS NULL
           )",
    )
    .bind(asset_id)
    .bind(scope.company_id)
    .execute(&mut *tx)
    .await?;
    api_error::audit(
        &mut tx,
        "asset_returned",
        account.id,
        scope.company_id,
        ("asset_assignment", assignment_id),
        "returned",
    )
    .await?;
    tx.commit().await?;
    Ok(Json(json!({"id": assignment_id, "returned": true})))
}

#[derive(Deserialize)]
struct MaintenanceBody {
    asset_id: Uuid,
    provider_organization_id: Option<Uuid>,
    provider_name: Option<String>,
    planned_on: Option<String>,
    completed_on: Option<String>,
    work_performed: Option<String>,
    defects: Option<String>,
    reading: Option<String>,
    reading_unit: Option<String>,
    result: Option<String>,
    next_due: Option<String>,
    next_reading: Option<String>,
    estimate_amount: Option<String>,
    notes: Option<String>,
    version: Option<i64>,
}

async fn list_maintenance(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "view_company").await?;
    let rows = sqlx::query_as::<_, (Uuid, Uuid, String, String, Option<String>, Option<String>, String, Option<String>)>(
        "SELECT m.id, m.asset_id, a.reference, m.provider_name, m.planned_on::text, m.completed_on::text,
                m.result, m.estimate_amount::text
         FROM asset_maintenance m
         JOIN assets a ON a.id = m.asset_id
         WHERE m.company_id = $1
         ORDER BY COALESCE(m.planned_on, m.completed_on) DESC NULLS LAST
         LIMIT 500",
    )
    .bind(scope.company_id)
    .fetch_all(&state.pool)
    .await?;
    Ok(Json(json!({
        "maintenance": rows.into_iter().map(|row| json!({
            "id": row.0, "asset_id": row.1, "asset_reference": row.2, "provider_name": row.3,
            "planned_on": row.4, "completed_on": row.5, "result": row.6,
            "estimate_amount": row.7.map(|amount| three_places(&amount))
        })).collect::<Vec<_>>(),
        "cost_note": "The estimate is not a posted cost. Posted cost is an allocation of a bill or expense line."
    })))
}

async fn create_maintenance(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Json(body): Json<MaintenanceBody>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let id = write_maintenance(&state.pool, &scope, account.id, None, body).await?;
    Ok(Json(json!({"id": id})))
}

async fn update_maintenance(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, maintenance_id)): Path<(Uuid, Uuid)>,
    Json(body): Json<MaintenanceBody>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    write_maintenance(&state.pool, &scope, account.id, Some(maintenance_id), body).await?;
    schedule_reminders(&state.pool);
    Ok(Json(json!({"id": maintenance_id})))
}

async fn write_maintenance(
    pool: &PgPool,
    scope: &Scope,
    actor: Uuid,
    existing: Option<Uuid>,
    body: MaintenanceBody,
) -> Result<Uuid, ApiError> {
    visible_asset(pool, scope, body.asset_id).await?;
    let result = one_of(
        body.result.as_deref().unwrap_or("pending"),
        &["pending", "passed", "failed", "conditional"],
        "maintenance_result",
        "Choose pending, passed, failed, or conditional.",
    )?;
    let provider = optional_text(
        body.provider_name.as_deref(),
        160,
        "provider_name",
        "The provider name is too long.",
    )?;
    let work = optional_text(
        body.work_performed.as_deref(),
        4000,
        "work_performed",
        "The work note is too long.",
    )?;
    let defects = optional_text(
        body.defects.as_deref(),
        4000,
        "defects",
        "The defects note is too long.",
    )?;
    let notes = optional_text(
        body.notes.as_deref(),
        2000,
        "notes",
        "The notes are too long.",
    )?;
    let planned = optional_date(body.planned_on.as_deref())?;
    let completed = optional_date(body.completed_on.as_deref())?;
    let next_due = optional_date(body.next_due.as_deref())?;
    let estimate = match body.estimate_amount.as_deref().map(str::trim) {
        None | Some("") => None,
        Some(value) => Some(money(value)?),
    };
    let mut tx = pool.begin().await?;
    let id = if let Some(id) = existing {
        let version = body.version.ok_or(ApiError::validation(
            "maintenance_version",
            "Reload the maintenance record before saving it.",
        ))?;
        sqlx::query_scalar::<_, Uuid>(
            "UPDATE asset_maintenance SET
                provider_organization_id = $3, provider_name = $4, planned_on = $5::date,
                completed_on = $6::date, work_performed = $7, defects = $8, reading = $9::numeric,
                reading_unit = $10, result = $11, next_due = $12::date, next_reading = $13::numeric,
                estimate_amount = $14::numeric, notes = $15, version = version + 1, updated_at = now()
             WHERE id = $1 AND company_id = $2 AND version = $16
             RETURNING id",
        )
        .bind(id)
        .bind(scope.company_id)
        .bind(body.provider_organization_id)
        .bind(&provider)
        .bind(&planned)
        .bind(&completed)
        .bind(&work)
        .bind(&defects)
        .bind(body.reading.as_deref())
        .bind(body.reading_unit.as_deref())
        .bind(&result)
        .bind(&next_due)
        .bind(body.next_reading.as_deref())
        .bind(estimate.as_ref().map(ToString::to_string))
        .bind(&notes)
        .bind(version)
        .fetch_optional(&mut *tx)
        .await?
        .ok_or(ApiError::conflict(
            "maintenance_version",
            "This maintenance record was saved by someone else. Reload it and try again.",
        ))?
    } else {
        sqlx::query_scalar::<_, Uuid>(
            "INSERT INTO asset_maintenance (
                company_id, asset_id, provider_organization_id, provider_name, planned_on,
                completed_on, work_performed, defects, reading, reading_unit, result, next_due,
                next_reading, estimate_amount, notes, created_by
             ) VALUES (
                $1, $2, $3, $4, $5::date, $6::date, $7, $8, $9::numeric, $10, $11, $12::date,
                $13::numeric, $14::numeric, $15, $16
             ) RETURNING id",
        )
        .bind(scope.company_id)
        .bind(body.asset_id)
        .bind(body.provider_organization_id)
        .bind(&provider)
        .bind(&planned)
        .bind(&completed)
        .bind(&work)
        .bind(&defects)
        .bind(body.reading.as_deref())
        .bind(body.reading_unit.as_deref())
        .bind(&result)
        .bind(&next_due)
        .bind(body.next_reading.as_deref())
        .bind(estimate.as_ref().map(ToString::to_string))
        .bind(&notes)
        .bind(actor)
        .fetch_one(&mut *tx)
        .await?
    };
    api_error::audit(
        &mut tx,
        "asset_maintenance_saved",
        actor,
        scope.company_id,
        ("asset_maintenance", id),
        "maintenance saved; estimate is not a posted cost",
    )
    .await?;
    tx.commit().await?;
    Ok(id)
}

#[derive(Deserialize)]
struct AllocationBody {
    asset_id: Uuid,
    source_kind: String,
    source_line_id: Uuid,
    document_id: Uuid,
    purpose: String,
    amount: String,
    note: Option<String>,
}

async fn add_allocation(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Json(body): Json<AllocationBody>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    visible_asset(&state.pool, &scope, body.asset_id).await?;
    let kind = one_of(
        &body.source_kind,
        &["bill_line", "expense_line"],
        "cost_source",
        "Allocate a posted bill line or a posted expense line. A payment is not an asset cost.",
    )?;
    let purpose = one_of(
        &body.purpose,
        &[
            "acquisition",
            "insurance",
            "registration",
            "servicing",
            "repair",
            "fuel",
            "other",
        ],
        "cost_purpose",
        "Choose the cost purpose from the list.",
    )?;
    let amount = money(&body.amount)?;
    let note = optional_text(body.note.as_deref(), 200, "note", "The note is too long.")?;
    let line_cost: Option<String> =
        sqlx::query_scalar("SELECT asset_cost_line_amount($1, $2, $3)::text")
            .bind(scope.company_id)
            .bind(&kind)
            .bind(body.source_line_id)
            .fetch_one(&state.pool)
            .await?;
    let Some(line_cost) = line_cost else {
        return Err(ApiError::validation(
            "cost_line_not_posted",
            "Only a posted bill or expense line can be allocated. The posted document was not changed.",
        ));
    };
    let existing: Vec<String> = sqlx::query_scalar(
        "SELECT amount::text FROM asset_cost_allocations
         WHERE source_kind = $1 AND source_line_id = $2 AND released_at IS NULL",
    )
    .bind(&kind)
    .bind(body.source_line_id)
    .fetch_all(&state.pool)
    .await?;
    let existing: Vec<Decimal> = existing
        .iter()
        .filter_map(|value| value.parse().ok())
        .collect();
    let line = line_cost.parse().unwrap_or(Decimal::ZERO);
    if !allocation_fits(&existing, amount, line) {
        return Err(ApiError::validation(
            "allocation_over_cost",
            "The allocated amounts would exceed the posted line. The ledger was not changed.",
        ));
    }
    let mut tx = state.pool.begin().await?;
    let id = sqlx::query_scalar::<_, Uuid>(
        "INSERT INTO asset_cost_allocations (
            company_id, asset_id, source_kind, source_line_id, document_id, purpose, amount, note, created_by
         ) VALUES ($1, $2, $3, $4, $5, $6, $7::numeric, $8, $9) RETURNING id",
    )
    .bind(scope.company_id)
    .bind(body.asset_id)
    .bind(&kind)
    .bind(body.source_line_id)
    .bind(body.document_id)
    .bind(&purpose)
    .bind(amount.to_string())
    .bind(&note)
    .bind(account.id)
    .fetch_one(&mut *tx)
    .await?;
    api_error::audit(
        &mut tx,
        "asset_cost_allocated",
        account.id,
        scope.company_id,
        ("asset_allocation", id),
        "posted line attributed; no new journal",
    )
    .await?;
    tx.commit().await?;
    Ok(Json(
        json!({"id": id, "amount": three_places(&amount.to_string())}),
    ))
}

async fn release_allocation(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, allocation_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let mut tx = state.pool.begin().await?;
    let updated = sqlx::query(
        "UPDATE asset_cost_allocations
         SET released_at = now(), released_by = $3
         WHERE id = $1 AND company_id = $2 AND released_at IS NULL",
    )
    .bind(allocation_id)
    .bind(scope.company_id)
    .bind(account.id)
    .execute(&mut *tx)
    .await?;
    if updated.rows_affected() != 1 {
        return Err(ApiError::NotFound);
    }
    api_error::audit(
        &mut tx,
        "asset_cost_released",
        account.id,
        scope.company_id,
        ("asset_allocation", allocation_id),
        "allocation released",
    )
    .await?;
    tx.commit().await?;
    Ok(Json(json!({"released": true})))
}

async fn asset_costs(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, asset_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    visible_asset(&state.pool, &scope, asset_id).await?;
    let rows = sqlx::query_as::<_, (Uuid, String, String, String, bool)>(
        "SELECT id, purpose, amount::text, source_kind, released_at IS NULL
         FROM asset_cost_allocations
         WHERE company_id = $1 AND asset_id = $2
         ORDER BY created_at",
    )
    .bind(scope.company_id)
    .bind(asset_id)
    .fetch_all(&state.pool)
    .await?;
    let active: Decimal = rows
        .iter()
        .filter(|row| row.4)
        .filter_map(|row| row.2.parse::<Decimal>().ok())
        .sum();
    Ok(Json(json!({
        "allocations": rows.into_iter().map(|row| json!({
            "id": row.0, "purpose": row.1, "amount": three_places(&row.2),
            "source_kind": row.3, "active": row.4
        })).collect::<Vec<_>>(),
        "active_total": three_places(&active.to_string()),
        "note": "This total is the active share of posted lines. It is not a second ledger posting and it does not include the estimate on a maintenance record."
    })))
}

#[derive(Deserialize)]
struct CategoryBody {
    code: String,
    name: String,
    kind: String,
    shared_use: Option<bool>,
    active: Option<bool>,
}

async fn list_categories(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "view_company").await?;
    let rows = sqlx::query_as::<_, (Uuid, String, String, String, bool, bool)>(
        "SELECT id, code, name, kind, shared_use, active FROM asset_categories
         WHERE company_id = $1 ORDER BY lower(name)",
    )
    .bind(scope.company_id)
    .fetch_all(&state.pool)
    .await?;
    Ok(Json(json!({
        "categories": rows.into_iter().map(|row| json!({
            "id": row.0, "code": row.1, "name": row.2, "kind": row.3,
            "shared_use": row.4, "active": row.5
        })).collect::<Vec<_>>()
    })))
}

async fn save_category(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Json(body): Json<CategoryBody>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "manage_accounts").await?;
    let id = upsert_category(&state.pool, &scope, None, body).await?;
    Ok(Json(json!({"id": id})))
}

async fn update_category(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, category_id)): Path<(Uuid, Uuid)>,
    Json(body): Json<CategoryBody>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "manage_accounts").await?;
    upsert_category(&state.pool, &scope, Some(category_id), body).await?;
    Ok(Json(json!({"id": category_id})))
}

async fn upsert_category(
    pool: &PgPool,
    scope: &Scope,
    existing: Option<Uuid>,
    body: CategoryBody,
) -> Result<Uuid, ApiError> {
    let code = required(&body.code, 40, "category_code", "Enter a category code.")?;
    let name = required(&body.name, 120, "category_name", "Enter a category name.")?;
    let kind = one_of(
        &body.kind,
        &[
            "vehicle",
            "computer",
            "furniture",
            "tool",
            "machinery",
            "equipment",
            "other",
        ],
        "category_kind",
        "Choose a category kind from the list.",
    )?;
    if let Some(id) = existing {
        sqlx::query(
            "UPDATE asset_categories SET code = $3, name = $4, kind = $5, shared_use = $6, active = $7
             WHERE id = $1 AND company_id = $2",
        )
        .bind(id)
        .bind(scope.company_id)
        .bind(&code)
        .bind(&name)
        .bind(&kind)
        .bind(body.shared_use.unwrap_or(false))
        .bind(body.active.unwrap_or(true))
        .execute(pool)
        .await?;
        Ok(id)
    } else {
        Ok(sqlx::query_scalar(
            "INSERT INTO asset_categories (company_id, code, name, kind, shared_use, active)
             VALUES ($1, $2, $3, $4, $5, $6) RETURNING id",
        )
        .bind(scope.company_id)
        .bind(&code)
        .bind(&name)
        .bind(&kind)
        .bind(body.shared_use.unwrap_or(false))
        .bind(body.active.unwrap_or(true))
        .fetch_one(pool)
        .await?)
    }
}

#[derive(Deserialize)]
struct TypeBody {
    code: String,
    name: String,
    applies_to: String,
    requires_expiry: Option<bool>,
    requires_inspection: Option<bool>,
    personal: Option<bool>,
    active: Option<bool>,
    #[serde(default)]
    cadence: Option<String>,
    #[serde(default)]
    sensitivity: Option<String>,
}

async fn list_types(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "view_company").await?;
    let rows = sqlx::query_as::<
        _,
        (
            Uuid,
            String,
            String,
            String,
            bool,
            bool,
            bool,
            bool,
            String,
            String,
        ),
    >(
        "SELECT id, code, name, applies_to, requires_expiry, requires_inspection, personal, active,
                cadence, sensitivity
         FROM asset_document_types WHERE company_id = $1 ORDER BY lower(name)",
    )
    .bind(scope.company_id)
    .fetch_all(&state.pool)
    .await?;
    Ok(Json(json!({
        "types": rows.into_iter().map(|row| json!({
            "id": row.0, "code": row.1, "name": row.2, "applies_to": row.3,
            "requires_expiry": row.4, "requires_inspection": row.5,
            "personal": row.6, "active": row.7, "cadence": row.8, "sensitivity": row.9
        })).collect::<Vec<_>>()
    })))
}

async fn create_type(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Json(body): Json<TypeBody>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "manage_accounts").await?;
    let id = upsert_type(&state.pool, &scope, None, body).await?;
    Ok(Json(json!({"id": id})))
}

async fn update_type(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, type_id)): Path<(Uuid, Uuid)>,
    Json(body): Json<TypeBody>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "manage_accounts").await?;
    upsert_type(&state.pool, &scope, Some(type_id), body).await?;
    Ok(Json(json!({"id": type_id})))
}

async fn upsert_type(
    pool: &PgPool,
    scope: &Scope,
    existing: Option<Uuid>,
    body: TypeBody,
) -> Result<Uuid, ApiError> {
    let code = required(&body.code, 40, "type_code", "Enter a document type code.")?;
    let name = required(&body.name, 120, "type_name", "Enter a document type name.")?;
    let applies = one_of(
        &body.applies_to,
        &[
            "asset",
            "vehicle",
            "equipment",
            "person",
            "staff",
            "company",
            "financial",
        ],
        "applies_to",
        "Choose what this document type applies to.",
    )?;
    let cadence = one_of(
        body.cadence.as_deref().unwrap_or("expiry"),
        &["expiry", "recurring", "reference"],
        "cadence",
        "Choose expiry, recurring, or reference.",
    )?;
    let sensitivity = one_of(
        body.sensitivity.as_deref().unwrap_or("ordinary"),
        &["ordinary", "personal", "salary"],
        "sensitivity",
        "Choose ordinary, personal, or salary.",
    )?;
    if let Some(id) = existing {
        sqlx::query(
            "UPDATE asset_document_types
             SET code = $3, name = $4, applies_to = $5, requires_expiry = $6,
                 requires_inspection = $7, personal = $8, active = $9,
                 cadence = $10, sensitivity = $11
             WHERE id = $1 AND company_id = $2",
        )
        .bind(id)
        .bind(scope.company_id)
        .bind(&code)
        .bind(&name)
        .bind(&applies)
        .bind(body.requires_expiry.unwrap_or(false))
        .bind(body.requires_inspection.unwrap_or(false))
        .bind(body.personal.unwrap_or(false))
        .bind(body.active.unwrap_or(true))
        .bind(&cadence)
        .bind(&sensitivity)
        .execute(pool)
        .await?;
        Ok(id)
    } else {
        Ok(sqlx::query_scalar(
            "INSERT INTO asset_document_types (
                company_id, code, name, applies_to, requires_expiry, requires_inspection, personal, active,
                cadence, sensitivity
             ) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10) RETURNING id",
        )
        .bind(scope.company_id)
        .bind(&code)
        .bind(&name)
        .bind(&applies)
        .bind(body.requires_expiry.unwrap_or(false))
        .bind(body.requires_inspection.unwrap_or(false))
        .bind(body.personal.unwrap_or(false))
        .bind(body.active.unwrap_or(true))
        .bind(&cadence)
        .bind(&sensitivity)
        .fetch_one(pool)
        .await?)
    }
}

#[derive(Deserialize)]
struct RuleBody {
    code: String,
    document_type_id: Uuid,
    applies_to: String,
    category_match: Option<String>,
    registration_category: Option<String>,
    min_age_years: Option<i32>,
    inspection_interval_months: Option<i32>,
    renewal_eligible_months: Option<i32>,
    coverage_months: Option<i32>,
    source_note: Option<String>,
    #[serde(default)]
    nationality_class: Option<String>,
    #[serde(default)]
    residence_basis: Option<String>,
    #[serde(default)]
    role_match: Option<String>,
    #[serde(default)]
    when_status: Option<String>,
}

async fn list_rules(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "view_company").await?;
    let guidance = sqlx::query_as::<_, (String, String, String, String, String)>(
        "SELECT title, body, source_url, verified_on::text, fetch_note
         FROM asset_guidance_notes WHERE company_id = $1",
    )
    .bind(scope.company_id)
    .fetch_all(&state.pool)
    .await?;
    let rules = sqlx::query_as::<
        _,
        (
            Uuid,
            String,
            String,
            i32,
            Option<i32>,
            Option<i32>,
            Option<i32>,
            String,
        ),
    >(
        "SELECT r.id, r.code, t.code, COALESCE(r.min_age_years, -1), r.inspection_interval_months,
                r.renewal_eligible_months, r.coverage_months, r.source_note
         FROM asset_requirement_rules r
         JOIN asset_document_types t ON t.id = r.document_type_id
         WHERE r.company_id = $1 AND r.active
         ORDER BY r.code",
    )
    .bind(scope.company_id)
    .fetch_all(&state.pool)
    .await?;
    Ok(Json(json!({
        "rules": rules.into_iter().map(|row| json!({
            "id": row.0,
            "code": row.1,
            "document_type": row.2,
            "min_age_years": if row.3 < 0 { Value::Null } else { json!(row.3) },
            "inspection_interval_months": row.4,
            "renewal_eligible_months": row.5,
            "coverage_months": row.6,
            "source_note": row.7
        })).collect::<Vec<_>>(),
        "guidance": guidance.into_iter().map(|row| json!({
            "title": row.0, "body": row.1, "source_url": row.2,
            "verified_on": row.3, "fetch_note": row.4
        })).collect::<Vec<_>>()
    })))
}

async fn create_rule(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Json(body): Json<RuleBody>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "manage_accounts").await?;
    let code = required(&body.code, 60, "rule_code", "Enter a rule code.")?;
    let applies = one_of(
        &body.applies_to,
        &[
            "asset",
            "vehicle",
            "equipment",
            "person",
            "staff",
            "company",
        ],
        "applies_to",
        "Choose what the rule applies to.",
    )?;
    let category_match = one_of(
        body.category_match.as_deref().unwrap_or("any"),
        &["any", "equals", "not_equals"],
        "category_match",
        "Choose how the registration category is matched.",
    )?;
    let note = optional_text(
        body.source_note.as_deref(),
        2000,
        "source_note",
        "The source note is too long.",
    )?;
    let id = sqlx::query_scalar::<_, Uuid>(
        "INSERT INTO asset_requirement_rules (
            company_id, code, document_type_id, applies_to, category_match, registration_category,
            min_age_years, inspection_interval_months, renewal_eligible_months, coverage_months, source_note,
            nationality_class, residence_basis, role_match, when_status
         ) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14, $15) RETURNING id",
    )
    .bind(scope.company_id)
    .bind(&code)
    .bind(body.document_type_id)
    .bind(&applies)
    .bind(&category_match)
    .bind(body.registration_category.unwrap_or_default())
    .bind(body.min_age_years)
    .bind(body.inspection_interval_months)
    .bind(body.renewal_eligible_months)
    .bind(body.coverage_months)
    .bind(&note)
    .bind(body.nationality_class.unwrap_or_default())
    .bind(body.residence_basis.unwrap_or_default())
    .bind(body.role_match.unwrap_or_default())
    .bind(body.when_status.unwrap_or_default())
    .fetch_one(&state.pool)
    .await?;
    Ok(Json(json!({"id": id})))
}

#[derive(Deserialize)]
struct SettingsBody {
    block_failed: bool,
    block_expired: bool,
    block_missing: bool,
    reminder_offsets: Vec<i32>,
    escalation_user_id: Option<Uuid>,
}

async fn get_settings(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "view_company").await?;
    let offsets = reminder_offsets(&state.pool, scope.company_id).await?;
    let flags = sqlx::query_as::<_, (bool, bool, bool, Option<Uuid>)>(
        "SELECT block_failed, block_expired, block_missing, escalation_user_id
         FROM asset_company_settings WHERE company_id = $1",
    )
    .bind(scope.company_id)
    .fetch_optional(&state.pool)
    .await?
    .unwrap_or((false, false, false, None));
    Ok(Json(json!({
        "block_failed": flags.0,
        "block_expired": flags.1,
        "block_missing": flags.2,
        "reminder_offsets": offsets,
        "escalation_user_id": flags.3,
        "channels": {"in_app": true, "email": false, "whatsapp": false}
    })))
}

async fn save_settings(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Json(body): Json<SettingsBody>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "manage_accounts").await?;
    if body.reminder_offsets.is_empty() || body.reminder_offsets.len() > 8 {
        return Err(ApiError::validation(
            "reminder_offsets",
            "Choose between one and eight reminder offsets.",
        ));
    }
    if body
        .reminder_offsets
        .iter()
        .any(|offset| !(-1..=366).contains(offset))
    {
        return Err(ApiError::validation(
            "reminder_offsets",
            "A reminder offset is a number of days before the date, 0 on the date, or -1 when overdue.",
        ));
    }
    if let Some(user) = body.escalation_user_id {
        require_member(&state.pool, scope.company_id, user).await?;
    }
    sqlx::query(
        "INSERT INTO asset_company_settings (
            company_id, block_failed, block_expired, block_missing, reminder_offsets, escalation_user_id
         ) VALUES ($1, $2, $3, $4, $5, $6)
         ON CONFLICT (company_id) DO UPDATE SET
            block_failed = EXCLUDED.block_failed,
            block_expired = EXCLUDED.block_expired,
            block_missing = EXCLUDED.block_missing,
            reminder_offsets = EXCLUDED.reminder_offsets,
            escalation_user_id = EXCLUDED.escalation_user_id",
    )
    .bind(scope.company_id)
    .bind(body.block_failed)
    .bind(body.block_expired)
    .bind(body.block_missing)
    .bind(&body.reminder_offsets)
    .bind(body.escalation_user_id)
    .execute(&state.pool)
    .await?;
    schedule_reminders(&state.pool);
    Ok(Json(json!({"saved": true})))
}

#[derive(Deserialize)]
struct WaiverBody {
    asset_id: Uuid,
    rule_id: Uuid,
    reason: String,
    until_date: Option<String>,
}

async fn add_waiver(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Json(body): Json<WaiverBody>,
) -> Result<Json<Value>, ApiError> {
    let scope = authorize(&state, &account, company_id, "manage_accounts").await?;
    visible_asset(&state.pool, &scope, body.asset_id).await?;
    let reason = required(
        &body.reason,
        400,
        "waiver_reason",
        "A waiver needs a reason of at least 8 characters.",
    )?;
    if reason.chars().count() < 8 {
        return Err(ApiError::validation(
            "waiver_reason",
            "A waiver needs a reason of at least 8 characters.",
        ));
    }
    let until = optional_date(body.until_date.as_deref())?;
    let mut tx = state.pool.begin().await?;
    let id = sqlx::query_scalar::<_, Uuid>(
        "INSERT INTO asset_requirement_waivers (company_id, asset_id, rule_id, reason, until_date, actor_user_id)
         VALUES ($1, $2, $3, $4, $5::date, $6) RETURNING id",
    )
    .bind(scope.company_id)
    .bind(body.asset_id)
    .bind(body.rule_id)
    .bind(&reason)
    .bind(&until)
    .bind(account.id)
    .fetch_one(&mut *tx)
    .await?;
    api_error::audit(
        &mut tx,
        "asset_requirement_waived",
        account.id,
        scope.company_id,
        ("asset", body.asset_id),
        &reason,
    )
    .await?;
    tx.commit().await?;
    Ok(Json(json!({"id": id})))
}

async fn run_reminders(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<Value>, ApiError> {
    let _scope = authorize(&state, &account, company_id, "manage_accounts").await?;
    let created = process_due_reminders(&state.pool).await?;
    Ok(Json(json!({"created": created})))
}

/// The vehicle is already saved. Reminder rows are created by the same scan
/// the server runs on a timer, so the save response does not wait for it.
fn schedule_reminders(pool: &PgPool) {
    let pool = pool.clone();
    tokio::spawn(async move {
        if let Err(error) = process_due_reminders(&pool).await {
            tracing::warn!(?error, "asset reminder run failed");
        }
    });
}

pub async fn process_due_reminders(pool: &PgPool) -> Result<i64, ApiError> {
    process_due_reminders_on(pool, company_today(pool).await?).await
}

pub(crate) async fn process_due_reminders_on(
    pool: &PgPool,
    today: CivilDate,
) -> Result<i64, ApiError> {
    let companies: Vec<Uuid> = sqlx::query_scalar("SELECT id FROM companies")
        .fetch_all(pool)
        .await?;
    let mut created = 0_i64;
    for company_id in companies {
        created += remind_company(pool, company_id, today).await?;
    }
    sqlx::query(
        "INSERT INTO asset_scheduler_runs (finished_at, company_date, created_count)
         VALUES (now(), $1::date, $2)",
    )
    .bind(today.iso())
    .bind(created)
    .execute(pool)
    .await?;
    Ok(created)
}

async fn remind_company(
    pool: &PgPool,
    company_id: Uuid,
    today: CivilDate,
) -> Result<i64, ApiError> {
    let offsets = reminder_offsets(pool, company_id).await?;
    let escalation: Option<Uuid> = sqlx::query_scalar(
        "SELECT escalation_user_id FROM asset_company_settings WHERE company_id = $1",
    )
    .bind(company_id)
    .fetch_optional(pool)
    .await?
    .flatten();
    let scope = Scope {
        company_id,
        role: "company_administrator".to_owned(),
        all_verticals: true,
        verticals: Vec::new(),
    };
    let bundle = load_bundle(pool, &scope, Uuid::nil()).await?;
    let views = document_views(&bundle, today);
    let mut task_keys: BTreeSet<String> = BTreeSet::new();
    let mut plans = Vec::new();
    for (document, state, _) in views.values() {
        if matches!(
            *state,
            "superseded" | "revoked" | "upcoming" | "unconfirmed"
        ) {
            continue;
        }
        let mut anchors = Vec::new();
        if !document.no_expiry
            && let Some(expiry) = document.expiry
        {
            anchors.push(("expiry", expiry));
        }
        if let Some(due) = document.next_inspection {
            anchors.push(("inspection", due));
        }
        if document.result.as_deref() == Some("failed")
            && let Some(retest) = document.retest
        {
            anchors.push(("retest", retest));
        }
        let assignee = document
            .subject_user_id
            .or(document.staff_user_id)
            .or_else(|| {
                document
                    .asset_id
                    .and_then(|asset| bundle.vehicles.get(&asset))
                    .and_then(|vehicle| vehicle.responsible_user_id)
            });
        for (kind, anchor) in anchors {
            let due_offsets = offsets_due(today, anchor, &offsets, &[]);
            if due_offsets.is_empty() {
                continue;
            }
            let already: Vec<i32> = sqlx::query_scalar(
                "SELECT offset_days FROM asset_notifications
                 WHERE company_id = $1 AND document_id = $2 AND kind = $3 AND anchor_date = $4::date",
            )
            .bind(company_id)
            .bind(document.id)
            .bind(kind)
            .bind(anchor.iso())
            .fetch_all(pool)
            .await?;
            let task_key = renewal_task_key(document.id, kind);
            task_keys.insert(task_key.clone());
            let days = today.days_until(anchor);
            let (_, label) = expiry_presentation(true, "dated", Some(days));
            let summary = reminder_title(document, &label);
            sqlx::query(
                "UPDATE record_activities
                 SET summary = $3, due_date = $4::date
                 WHERE company_id = $1 AND source_key = $2 AND state = 'open'",
            )
            .bind(company_id)
            .bind(&task_key)
            .bind(&summary)
            .bind(anchor.iso())
            .execute(pool)
            .await?;
            let Some(offset) = notice_offset(today, anchor, &offsets, &already) else {
                continue;
            };
            for user in [assignee, escalation] {
                let key = format!(
                    "{}:{kind}:{}:{offset}:{}",
                    document.id,
                    anchor.iso(),
                    user.map(|id| id.to_string())
                        .unwrap_or_else(|| "none".to_owned())
                );
                plans.push((
                    key,
                    task_key.clone(),
                    document.id,
                    document.asset_id,
                    user,
                    kind,
                    offset,
                    anchor,
                    summary.clone(),
                ));
            }
        }
    }
    let open: Vec<(Uuid, String)> = sqlx::query_as(
        "SELECT id, source_key FROM record_activities
         WHERE company_id = $1 AND state = 'open' AND source_key IS NOT NULL
           AND record_kind = 'asset_document'",
    )
    .bind(company_id)
    .fetch_all(pool)
    .await?;
    for (id, key) in &open {
        if task_keys.contains(key) {
            continue;
        }
        sqlx::query(
            "UPDATE record_activities
             SET state = 'cancelled', finished_at = now(),
                 note = left(note || ' Closed because the date or the active document changed.', 2000)
             WHERE id = $1 AND state = 'open'",
        )
        .bind(id)
        .execute(pool)
        .await?;
    }
    let mut created = 0_i64;
    let mut tasked: BTreeSet<String> = BTreeSet::new();
    for (key, task_key, document_id, asset_id, user, kind, offset, anchor, summary) in plans {
        let mut tx = pool.begin().await?;
        let claimed: Option<Uuid> = sqlx::query_scalar(
            "INSERT INTO asset_notifications (
                company_id, user_id, asset_id, document_id, kind, offset_days, anchor_date, dedupe_key
             ) VALUES ($1, $2, $3, $4, $5, $6, $7::date, $8)
             ON CONFLICT (company_id, dedupe_key) DO NOTHING
             RETURNING id",
        )
        .bind(company_id)
        .bind(user)
        .bind(asset_id)
        .bind(document_id)
        .bind(kind)
        .bind(offset)
        .bind(anchor.iso())
        .bind(&key)
        .fetch_optional(&mut *tx)
        .await?;
        let existing: Option<Uuid> = sqlx::query_scalar(
            "SELECT id FROM record_activities
             WHERE company_id = $1 AND source_key = $2 AND state = 'open'
             ORDER BY created_at LIMIT 1",
        )
        .bind(company_id)
        .bind(&task_key)
        .fetch_optional(&mut *tx)
        .await?;
        let activity = if let Some(activity) = existing {
            sqlx::query(
                "UPDATE record_activities
                 SET due_date = $2::date, summary = $3, assigned_to = COALESCE(assigned_to, $4)
                 WHERE id = $1",
            )
            .bind(activity)
            .bind(anchor.iso())
            .bind(&summary)
            .bind(user)
            .execute(&mut *tx)
            .await?;
            activity
        } else if tasked.insert(task_key.clone()) {
            sqlx::query_scalar(
                "INSERT INTO record_activities (
                    company_id, record_kind, record_id, summary, due_date, assigned_to, source_key
                 ) VALUES ($1, 'asset_document', $2, $3, $4::date, $5, $6)
                 RETURNING id",
            )
            .bind(company_id)
            .bind(document_id)
            .bind(summary)
            .bind(anchor.iso())
            .bind(user)
            .bind(&task_key)
            .fetch_one(&mut *tx)
            .await?
        } else {
            sqlx::query_scalar(
                "SELECT id FROM record_activities WHERE company_id = $1 AND source_key = $2 AND state = 'open' LIMIT 1",
            )
            .bind(company_id)
            .bind(&task_key)
            .fetch_one(&mut *tx)
            .await?
        };
        if let Some(notification) = claimed {
            sqlx::query("UPDATE asset_notifications SET activity_id = $2 WHERE id = $1")
                .bind(notification)
                .bind(activity)
                .execute(&mut *tx)
                .await?;
            created += 1;
        }
        tx.commit().await?;
    }
    let readings = sqlx::query_as::<_, (Uuid, Uuid, String)>(
        "SELECT m.id, m.asset_id, m.next_reading::text
         FROM asset_maintenance m
         WHERE m.company_id = $1 AND m.next_reading IS NOT NULL AND m.reading_unit IS NOT NULL
           AND m.next_reading <= (
                SELECT COALESCE(MAX(r.reading), 0) FROM asset_readings r
                WHERE r.asset_id = m.asset_id AND r.unit = m.reading_unit
           )",
    )
    .bind(company_id)
    .fetch_all(pool)
    .await?;
    for (maintenance_id, asset_id, reading) in readings {
        let key = format!("reading:{maintenance_id}:{reading}");
        let claimed: Option<Uuid> = sqlx::query_scalar(
            "INSERT INTO asset_notifications (
                company_id, asset_id, kind, offset_days, anchor_date, dedupe_key
             ) VALUES ($1, $2, 'reading', 0, $3::date, $4)
             ON CONFLICT (company_id, dedupe_key) DO NOTHING
             RETURNING id",
        )
        .bind(company_id)
        .bind(asset_id)
        .bind(today.iso())
        .bind(&key)
        .fetch_optional(pool)
        .await?;
        if claimed.is_none() {
            continue;
        }
        sqlx::query(
            "INSERT INTO record_activities (
                company_id, record_kind, record_id, summary, due_date, source_key
             ) VALUES ($1, 'asset_maintenance', $2, 'Reading reached the maintenance point', $3::date, $4)",
        )
        .bind(company_id)
        .bind(maintenance_id)
        .bind(today.iso())
        .bind(&key)
        .execute(pool)
        .await?;
        created += 1;
    }
    Ok(created)
}

pub async fn expiry_reminder_rows(
    pool: &PgPool,
    scope: &Scope,
    user_id: Uuid,
    today: CivilDate,
) -> Result<Vec<Value>, ApiError> {
    let offsets = reminder_offsets(pool, scope.company_id).await?;
    let lead = offsets
        .iter()
        .copied()
        .filter(|offset| *offset > 0)
        .max()
        .unwrap_or(60);
    let bundle = load_bundle(pool, scope, user_id).await?;
    let views = document_views(&bundle, today);
    let mut rows = Vec::new();
    for (document, state, _) in views.values() {
        if matches!(
            *state,
            "superseded" | "revoked" | "upcoming" | "unconfirmed"
        ) {
            continue;
        }
        if document.expiry_state == "no_expiry" || document.expiry_state == "not_applicable" {
            continue;
        }
        let days = document
            .expiry
            .filter(|_| document.expiry_state == "dated")
            .map(|date| today.days_until(date));
        let (tone, label) =
            expiry_presentation(document.review == "confirmed", &document.expiry_state, days);
        let show = if label == "Expiry needs review" {
            document.review == "confirmed"
        } else {
            days.is_some_and(|count| count <= lead)
        };
        if !show {
            continue;
        }
        let area = if document.company_scope {
            "company"
        } else if document.staff_id.is_some() {
            "staff"
        } else {
            "fleet"
        };
        rows.push(json!({
            "id": document.id,
            "kind": document.type_code,
            "title": reminder_title(document, &label),
            "reminder_role": "expiry",
            "status": "active",
            "recurrence": "none",
            "next_due": document.expiry.map(|date| date.iso()).unwrap_or_default(),
            "expiry_label": label,
            "expiry_tone": tone,
            "days_remaining": days,
            "document_id": document.id,
            "asset_id": document.asset_id,
            "staff_id": document.staff_id,
            "area": area,
            "source_note": "Document expiry. This does not create a bill or a payment."
        }));
    }
    let ids: Vec<Uuid> = bundle
        .documents
        .iter()
        .map(|document| document.id)
        .collect();
    if !ids.is_empty() {
        let notices = sqlx::query_as::<_, (Uuid, String, String, String)>(
            "SELECT d.id, COALESCE(NULLIF(btrim(d.title), ''), t.name),
                    d.notice_deadline::text, d.review_state
             FROM asset_documents d
             JOIN asset_document_types t ON t.id = d.document_type_id
             WHERE d.company_id = $1
               AND d.id = ANY($2)
               AND d.notice_deadline IS NOT NULL
               AND d.revoked_at IS NULL
               AND d.archived_at IS NULL",
        )
        .bind(scope.company_id)
        .bind(&ids)
        .fetch_all(pool)
        .await?;
        for (id, title, deadline, review) in notices {
            if review != "confirmed" {
                continue;
            }
            let Some(date) = CivilDate::parse(&deadline) else {
                continue;
            };
            let days = today.days_until(date);
            if days > lead {
                continue;
            }
            let Some(document) = bundle.documents.iter().find(|row| row.id == id) else {
                continue;
            };
            let (tone, label) = expiry_presentation(true, "dated", Some(days));
            let area = if document.company_scope {
                "company"
            } else if document.staff_id.is_some() {
                "staff"
            } else {
                "fleet"
            };
            rows.push(json!({
                "id": format!("notice-{id}"),
                "kind": document.type_code,
                "title": format!("{title}: notice {label}"),
                "reminder_role": "notice",
                "status": "active",
                "recurrence": "none",
                "next_due": deadline,
                "expiry_label": label,
                "expiry_tone": tone,
                "days_remaining": days,
                "document_id": id,
                "asset_id": document.asset_id,
                "staff_id": document.staff_id,
                "area": area,
                "source_note": "Notice deadline. This is separate from the agreement end date and does not replace the expiry reminder."
            }));
        }
    }
    Ok(rows)
}

async fn reminder_offsets(pool: &PgPool, company_id: Uuid) -> Result<Vec<i32>, ApiError> {
    let offsets: Option<Vec<i32>> = sqlx::query_scalar(
        "SELECT reminder_offsets FROM asset_company_settings WHERE company_id = $1",
    )
    .bind(company_id)
    .fetch_optional(pool)
    .await?;
    Ok(offsets.unwrap_or_else(|| vec![60, 30, 14, 7, 0, -1]))
}

pub struct AssetImportIssue {
    pub severity: &'static str,
    pub code: &'static str,
    pub message: String,
    pub suggestion: &'static str,
    pub field: &'static str,
    pub value: String,
}

pub struct ImportedAsset {
    pub id: Uuid,
    pub version: i64,
    pub action: &'static str,
}

pub async fn review_asset_import(
    pool: &PgPool,
    company_id: Uuid,
    fields: &Map<String, Value>,
    action: &str,
) -> Result<Vec<AssetImportIssue>, ApiError> {
    let mut issues = Vec::new();
    let reference = json_text(fields, "asset_reference");
    let name = json_text(fields, "name");
    if reference.is_empty() {
        issues.push(issue(
            "error",
            "asset_reference",
            "Enter the asset reference.",
            "asset_reference",
            &reference,
        ));
    }
    if name.is_empty() {
        issues.push(issue(
            "error",
            "name",
            "Enter the asset name.",
            "name",
            &name,
        ));
    }
    let category = json_text(fields, "category_code");
    if category.is_empty() {
        issues.push(issue(
            "error",
            "category_code",
            "Enter a category code that already exists, such as vehicles.",
            "category_code",
            &category,
        ));
    } else {
        let found: bool = sqlx::query_scalar(
            "SELECT EXISTS (SELECT 1 FROM asset_categories WHERE company_id = $1 AND lower(code) = lower($2))",
        )
        .bind(company_id)
        .bind(&category)
        .fetch_one(pool)
        .await?;
        if !found {
            issues.push(issue(
                "error",
                "category_code",
                "That category is not in this company. It was not created from the spreadsheet.",
                "category_code",
                &category,
            ));
        }
    }
    let vin = json_text(fields, "chassis_vin");
    if !vin.is_empty() {
        let owner: Option<String> = sqlx::query_scalar(
            "SELECT a.reference FROM asset_vehicles v
             JOIN assets a ON a.id = v.asset_id
             WHERE v.company_id = $1 AND lower(btrim(v.chassis_vin)) = lower(btrim($2))",
        )
        .bind(company_id)
        .bind(&vin)
        .fetch_optional(pool)
        .await?;
        if let Some(owner) = owner
            && !normalize_identifier(&owner).eq(&normalize_identifier(&reference))
        {
            issues.push(issue(
                "error",
                "chassis_vin",
                &format!("VIN {vin} already belongs to asset {owner}. The row was not merged by plate or by a similar name."),
                "chassis_vin",
                &vin,
            ));
        }
    }
    if action == "create" && !reference.is_empty() {
        let exists: bool = sqlx::query_scalar(
            "SELECT EXISTS (SELECT 1 FROM assets WHERE company_id = $1 AND lower(reference) = lower($2))",
        )
        .bind(company_id)
        .bind(&reference)
        .fetch_one(pool)
        .await?;
        if exists {
            issues.push(issue(
                "review",
                "asset_exists",
                "This reference is already in the register. Confirming keeps that asset and does not overwrite it.",
                "asset_reference",
                &reference,
            ));
        }
    }
    for field in ["acquisition_date", "manufacture_date"] {
        let value = json_text(fields, field);
        if !value.is_empty() && CivilDate::parse(&value).is_none() {
            issues.push(issue(
                "error",
                field,
                "This date is not YYYY-MM-DD. It was not guessed.",
                field,
                &value,
            ));
        }
    }
    Ok(issues)
}

pub async fn commit_asset_import(
    pool: &PgPool,
    scope: &Scope,
    actor: Uuid,
    vertical_id: Option<Uuid>,
    fields: &Map<String, Value>,
    action: &str,
) -> Result<ImportedAsset, ApiError> {
    let reference = json_text(fields, "asset_reference");
    let existing: Option<(Uuid, i64)> = sqlx::query_as(
        "SELECT id, version FROM assets WHERE company_id = $1 AND lower(reference) = lower($2)",
    )
    .bind(scope.company_id)
    .bind(&reference)
    .fetch_optional(pool)
    .await?;
    if action != "update"
        && let Some((id, version)) = existing
    {
        return Ok(ImportedAsset {
            id,
            version,
            action: "updated",
        });
    }
    let category: (Uuid, String) = sqlx::query_as(
        "SELECT id, kind FROM asset_categories WHERE company_id = $1 AND lower(code) = lower($2)",
    )
    .bind(scope.company_id)
    .bind(json_text(fields, "category_code"))
    .fetch_optional(pool)
    .await?
    .ok_or(ApiError::validation(
        "category_code",
        "That category is not in this company.",
    ))?;
    let vehicle = if category.1 == "vehicle" {
        Some(VehicleBody {
            plate_number: Some(json_text(fields, "plate_number")),
            registration_category: Some(json_text(fields, "registration_category")),
            chassis_vin: Some(json_text(fields, "chassis_vin")),
            make: Some(json_text(fields, "make")),
            model: Some(json_text(fields, "vehicle_model")),
            manufacture_year: json_text(fields, "manufacture_year").parse().ok(),
            manufacture_date: nonempty(json_text(fields, "manufacture_date")),
            fuel_type: Some(json_text(fields, "fuel_type")),
            odometer: nonempty(json_text(fields, "odometer")),
            odometer_unit: nonempty(json_text(fields, "odometer_unit")),
            lease_contract_reference: Some(json_text(fields, "lease_contract_reference")),
            finance_contract_reference: Some(json_text(fields, "finance_contract_reference")),
            reading_note: None,
        })
    } else {
        None
    };
    let body = AssetBody {
        reference,
        name: json_text(fields, "name"),
        category_id: category.0,
        description: Some(json_text(fields, "description")),
        vertical_id,
        ownership_class: nonempty(json_text(fields, "ownership_class")),
        manufacturer: Some(json_text(fields, "manufacturer")),
        model: Some(json_text(fields, "model")),
        serial_number: Some(json_text(fields, "serial_number")),
        location: Some(json_text(fields, "location")),
        responsible_user_id: None,
        acquisition_date: nonempty(json_text(fields, "acquisition_date")),
        supplier_organization_id: None,
        purchase_bill_id: None,
        purchase_line_id: None,
        warranty_until: None,
        warranty_no_expiry: None,
        warranty_notes: None,
        status: Some("available".to_owned()),
        version: existing.map(|(_, version)| version),
        ownership_reason: None,
        vehicle,
    };
    let id = write_asset(pool, scope, actor, existing.map(|(id, _)| id), body).await?;
    let version: i64 = sqlx::query_scalar("SELECT version FROM assets WHERE id = $1")
        .bind(id)
        .fetch_one(pool)
        .await?;
    Ok(ImportedAsset {
        id,
        version,
        action: if existing.is_some() {
            "updated"
        } else {
            "created"
        },
    })
}

fn issue(
    severity: &'static str,
    code: &'static str,
    message: &str,
    field: &'static str,
    value: &str,
) -> AssetImportIssue {
    AssetImportIssue {
        severity,
        code,
        message: message.to_owned(),
        suggestion: "Correct the row or skip it. Zoom will not invent the missing value.",
        field,
        value: value.to_owned(),
    }
}

fn json_text(fields: &Map<String, Value>, key: &str) -> String {
    fields
        .get(key)
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim()
        .trim_start_matches("[number]")
        .to_owned()
}

fn nonempty(value: String) -> Option<String> {
    if value.is_empty() { None } else { Some(value) }
}

async fn company_today(pool: &PgPool) -> Result<CivilDate, ApiError> {
    let text: String = sqlx::query_scalar(
        "SELECT (now() AT TIME ZONE business_timezone)::date::text FROM reference_settings",
    )
    .fetch_one(pool)
    .await?;
    let _ = bahrain_local_date;
    CivilDate::parse(&text).ok_or(ApiError::Unavailable)
}

async fn company_today_tx(tx: &mut Transaction<'_, Postgres>) -> Result<CivilDate, ApiError> {
    let text: String = sqlx::query_scalar(
        "SELECT (now() AT TIME ZONE business_timezone)::date::text FROM reference_settings",
    )
    .fetch_one(&mut **tx)
    .await?;
    CivilDate::parse(&text).ok_or(ApiError::Unavailable)
}

async fn category_kind(
    pool: &PgPool,
    company_id: Uuid,
    category_id: Uuid,
) -> Result<String, ApiError> {
    sqlx::query_scalar(
        "SELECT kind FROM asset_categories WHERE id = $1 AND company_id = $2 AND active",
    )
    .bind(category_id)
    .bind(company_id)
    .fetch_optional(pool)
    .await?
    .ok_or(ApiError::validation(
        "category",
        "Choose an active asset category.",
    ))
}

async fn require_member(pool: &PgPool, company_id: Uuid, user_id: Uuid) -> Result<(), ApiError> {
    let found: bool = sqlx::query_scalar(
        "SELECT EXISTS (
            SELECT 1 FROM company_memberships m JOIN users u ON u.id = m.user_id
            WHERE m.company_id = $1 AND m.user_id = $2 AND u.disabled_at IS NULL
         )",
    )
    .bind(company_id)
    .bind(user_id)
    .fetch_one(pool)
    .await?;
    if found {
        Ok(())
    } else {
        Err(ApiError::validation(
            "person",
            "Choose a person who is a member of this company.",
        ))
    }
}

async fn require_party(
    pool: &PgPool,
    company_id: Uuid,
    organization_id: Uuid,
) -> Result<(), ApiError> {
    let found: bool = sqlx::query_scalar(
        "SELECT EXISTS (SELECT 1 FROM organizations WHERE id = $1 AND company_id = $2)",
    )
    .bind(organization_id)
    .bind(company_id)
    .fetch_one(pool)
    .await?;
    if found {
        Ok(())
    } else {
        Err(ApiError::validation(
            "supplier",
            "Choose a supplier that belongs to this company.",
        ))
    }
}

async fn require_contact(
    pool: &PgPool,
    company_id: Uuid,
    contact_id: Uuid,
) -> Result<(), ApiError> {
    let found: bool = sqlx::query_scalar(
        "SELECT EXISTS (
            SELECT 1 FROM organization_contacts contacts
            JOIN organizations parties ON parties.id = contacts.organization_id
            WHERE contacts.id = $1 AND parties.company_id = $2
         )",
    )
    .bind(contact_id)
    .bind(company_id)
    .fetch_one(pool)
    .await?;
    if found {
        Ok(())
    } else {
        Err(ApiError::validation(
            "contact",
            "Choose a contact that already belongs to this company.",
        ))
    }
}

async fn require_posted_line(
    pool: &PgPool,
    company_id: Uuid,
    bill_id: Option<Uuid>,
    line_id: Option<Uuid>,
) -> Result<(), ApiError> {
    if bill_id.is_none() && line_id.is_none() {
        return Ok(());
    }
    let Some(bill_id) = bill_id else {
        return Err(ApiError::validation(
            "purchase_bill",
            "A purchase line needs its posted bill. Linking it does not post a journal.",
        ));
    };
    let found: bool = sqlx::query_scalar(
        "SELECT EXISTS (
            SELECT 1 FROM supplier_bills bills
            LEFT JOIN supplier_bill_lines lines ON lines.bill_id = bills.id AND lines.id = $3
            WHERE bills.id = $2 AND bills.company_id = $1 AND bills.state = 'posted'
              AND ($3::uuid IS NULL OR lines.id IS NOT NULL)
         )",
    )
    .bind(company_id)
    .bind(bill_id)
    .bind(line_id)
    .fetch_one(pool)
    .await?;
    if found {
        Ok(())
    } else {
        Err(ApiError::validation(
            "purchase_bill",
            "Choose a posted bill in this company. Creating the asset does not post that bill again.",
        ))
    }
}

async fn authorize(
    state: &ApiState,
    account: &Account,
    company_id: Uuid,
    permission: &str,
) -> Result<Scope, ApiError> {
    Ok(access::scope(&state.pool, account.id, company_id, permission).await?)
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

fn optional_text(
    value: Option<&str>,
    max: usize,
    code: &'static str,
    message: &'static str,
) -> Result<String, ApiError> {
    let text = value.unwrap_or("").trim();
    if text.chars().count() > max {
        Err(ApiError::validation(code, message))
    } else {
        Ok(text.to_owned())
    }
}

fn one_of(
    value: &str,
    allowed: &[&str],
    code: &'static str,
    message: &'static str,
) -> Result<String, ApiError> {
    let text = value.trim();
    if allowed.contains(&text) {
        Ok(text.to_owned())
    } else {
        Err(ApiError::validation(code, message))
    }
}

fn blank_none(value: Option<&str>) -> Option<String> {
    value
        .map(str::trim)
        .filter(|text| !text.is_empty() && *text != "all")
        .map(str::to_owned)
}

fn money(value: &str) -> Result<Decimal, ApiError> {
    let amount: Decimal = value.trim().parse().map_err(|_| {
        ApiError::validation(
            "amount_invalid",
            "Enter the amount in dinars with at most three decimal places.",
        )
    })?;
    let limit = Decimal::from(100_000_000_000_000_000_i64);
    if amount <= Decimal::ZERO || amount.scale() > 3 || amount > limit {
        return Err(ApiError::validation(
            "amount_invalid",
            "Enter an amount greater than zero, with at most three decimal places.",
        ));
    }
    Ok(amount)
}

fn three_places(value: &str) -> String {
    let Ok(amount) = value.parse::<Decimal>() else {
        return value.to_owned();
    };
    let rounded = amount.round_dp(3);
    let raw = rounded.to_string();
    if let Some((_, fraction)) = raw.split_once('.') {
        let mut owned = raw.clone();
        for _ in fraction.len()..3 {
            owned.push('0');
        }
        owned
    } else {
        format!("{raw}.000")
    }
}
