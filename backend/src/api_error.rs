use axum::Json;
use axum::http::StatusCode;
use axum::response::IntoResponse;
use serde_json::json;
use sqlx::{Postgres, Transaction};
use uuid::Uuid;

use crate::access::AccessError;
use crate::ledger::LedgerError;

/// Errors of the job, receivables, transaction register, and record panel
/// endpoints. Messages are written for the person using the screen.
#[derive(Debug)]
pub(crate) enum ApiError {
    InvalidRequest,
    NotFound,
    Unavailable,
    Validation {
        code: &'static str,
        message: &'static str,
    },
    Conflict {
        code: &'static str,
        message: &'static str,
    },
    Denied {
        code: &'static str,
        message: &'static str,
    },
}

impl ApiError {
    pub(crate) fn validation(code: &'static str, message: &'static str) -> Self {
        Self::Validation { code, message }
    }

    pub(crate) fn conflict(code: &'static str, message: &'static str) -> Self {
        Self::Conflict { code, message }
    }
}

impl From<LedgerError> for ApiError {
    fn from(error: LedgerError) -> Self {
        match error {
            LedgerError::NotFound => Self::NotFound,
            LedgerError::Unavailable => Self::Unavailable,
            LedgerError::Validation(code, message) => Self::Validation { code, message },
            LedgerError::Conflict(code, message) => Self::Conflict { code, message },
            LedgerError::Field { code, message, .. } => Self::Validation { code, message },
        }
    }
}

impl From<AccessError> for ApiError {
    fn from(error: AccessError) -> Self {
        match error {
            AccessError::NotFound => Self::NotFound,
            AccessError::Unavailable => Self::Unavailable,
            _ => Self::Denied {
                code: error.code(),
                message: error.message(),
            },
        }
    }
}

impl From<sqlx::Error> for ApiError {
    fn from(error: sqlx::Error) -> Self {
        let Some(database) = error.as_database_error() else {
            tracing::warn!(error = %error, "database request failed");
            return Self::Unavailable;
        };
        let constraint = database.constraint().unwrap_or("");
        let message = database.message();
        match database.code().as_deref() {
            Some("23505") if constraint == "assets_reference_key" => Self::conflict(
                "asset_reference_taken",
                "Another asset already uses that reference.",
            ),
            Some("23505") if constraint == "assets_serial_key" => Self::conflict(
                "serial_taken",
                "Another asset already uses that serial number.",
            ),
            Some("23505") if constraint == "asset_vehicles_vin_key" => Self::conflict(
                "vin_taken",
                "Another vehicle in this company already uses that VIN. A plate number is not used as the identity.",
            ),
            Some("23505") if constraint == "jobs_code_key" => Self::conflict(
                "job_code_taken",
                "Another job already uses that code. Choose a different code.",
            ),
            Some("23505") if constraint == "job_allocations_active_key" => Self::conflict(
                "allocation_exists",
                "This line is already allocated to that job. Change the existing share instead.",
            ),
            Some("23505")
                if constraint == "activity_allocations_active_key"
                    || constraint == "customer_attributions_active_key" =>
            {
                Self::conflict(
                    "allocation_exists",
                    "That line is already shared to this record. Release it before sharing it again.",
                )
            }
            Some("23505")
                if constraint == "business_activities_name_key"
                    || constraint == "business_activities_code_key" =>
            {
                Self::conflict(
                    "activity_name",
                    "An activity with that name already exists.",
                )
            }
            Some("23505") if constraint == "reporting_groups_name_key" => Self::conflict(
                "group_exists",
                "That group already exists. Nothing was created.",
            ),
            Some("23505") if constraint == "company_registrations_number_key" => Self::conflict(
                "cr_number_taken",
                "This company already has that commercial registration number.",
            ),
            Some("23514") if message.contains("classification_locked") => Self::conflict(
                "classification_locked",
                "The activity and customer attribution are fixed once the document is posted. Allocate its lines instead.",
            ),
            Some("23514") if message.contains("allocation_over_line") => Self::validation(
                "allocation_over_line",
                "The shares of one line cannot add up to more than 100 percent.",
            ),
            Some("23514") if message.contains("series_required") => Self::validation(
                "series_required",
                "Initialize the document series for this vertical and type before continuing.",
            ),
            Some("23514") if message.contains("reference_series_exhausted") => Self::conflict(
                "reference_series_exhausted",
                "This document series has reached its maximum number.",
            ),
            Some("23514") if message.contains("reference_type_not_implemented") => {
                Self::validation(
                    "reference_type_not_implemented",
                    "This document series is not available.",
                )
            }
            Some("23514") if message.contains("vertical_unmapped") => Self::validation(
                "vertical_unmapped",
                "Choose a business vertical with a registered code, or an explicit group reference.",
            ),
            Some("23514") if message.contains("numbering_context_conflict") => Self::validation(
                "numbering_context_conflict",
                "A reference belongs to one vertical or to the group, not both.",
            ),
            Some("23514") if message.contains("numbering_context_required") => Self::validation(
                "numbering_context_required",
                "Choose a business vertical with a registered code, or an explicit group reference. A missing vertical is not numbered as the group.",
            ),
            Some("23514") if message.contains("one_customer_invoice") => Self::conflict(
                "one_customer_invoice",
                "A logistics shipment has one customer invoice. This project already has one.",
            ),
            Some("23514") if message.contains("one_invoice_per_period") => Self::conflict(
                "one_invoice_per_period",
                "This recurring project already has an invoice for that billing date.",
            ),
            Some("23514") if message.contains("job_locked") => Self::conflict(
                "job_locked",
                "The job, salesperson, and service date are fixed once the document is posted. Allocate its lines to a job instead.",
            ),
            Some("23514") if message.contains("asset_company_immutable") => Self::conflict(
                "asset_company_immutable",
                "An assignment or edit cannot move an asset to another company.",
            ),
            Some("23514") if message.contains("assignment_overlap") => Self::conflict(
                "assignment_overlap",
                "This asset is already assigned for that period. Return it first, or use a category that allows shared use.",
            ),
            Some("23514") if message.contains("asset_not_assignable") => Self::validation(
                "asset_not_assignable",
                "A retired or disposed asset cannot be assigned.",
            ),
            Some("23514")
                if message.contains("allocation_over_cost")
                    || message.contains("cost_line_not_posted") =>
            {
                Self::validation(
                    "allocation_over_cost",
                    "That share is more than the posted line, or the line is not posted. The ledger was not changed.",
                )
            }
            Some("23514") if message.contains("allocation_immutable") => Self::conflict(
                "allocation_immutable",
                "An allocation cannot be edited in place. Release it and add a new one.",
            ),
            Some("23514") => Self::validation(
                "invalid_value",
                "One of the values is not allowed. Check the entries and try again.",
            ),
            Some("23503") => Self::validation(
                "invalid_reference",
                "A chosen record no longer exists in this company.",
            ),
            Some("22P02") | Some("22007") | Some("22008") | Some("22003") => {
                Self::validation("invalid_value", "One of the values could not be read.")
            }
            _ => {
                tracing::warn!(error = %error, "database request failed");
                Self::Unavailable
            }
        }
    }
}

impl IntoResponse for ApiError {
    fn into_response(self) -> axum::response::Response {
        let (status, body) = match self {
            Self::InvalidRequest => (StatusCode::BAD_REQUEST, json!({"error": "invalid_request"})),
            Self::NotFound => (StatusCode::NOT_FOUND, json!({"error": "not_found"})),
            Self::Unavailable => (
                StatusCode::SERVICE_UNAVAILABLE,
                json!({"error": "database_unavailable"}),
            ),
            Self::Validation { code, message } => (
                StatusCode::UNPROCESSABLE_ENTITY,
                json!({"error": code, "message": message}),
            ),
            Self::Conflict { code, message } => (
                StatusCode::CONFLICT,
                json!({"error": code, "message": message}),
            ),
            Self::Denied { code, message } => (
                StatusCode::FORBIDDEN,
                json!({"error": code, "message": message}),
            ),
        };
        (status, Json(body)).into_response()
    }
}

/// Appends one success event to the audit history. The detail is cut to the
/// 200 characters the table allows.
pub(crate) async fn audit(
    tx: &mut Transaction<'_, Postgres>,
    event_type: &str,
    actor: Uuid,
    company_id: Uuid,
    document: (&str, Uuid),
    detail: &str,
) -> Result<(), ApiError> {
    let detail: String = detail.chars().take(200).collect();
    sqlx::query(
        "INSERT INTO security_audit_events
            (event_type, outcome, actor_user_id, company_id, document_kind, document_id, detail)
         VALUES ($1, 'success', $2, $3, $4, $5, $6)",
    )
    .bind(event_type)
    .bind(actor)
    .bind(company_id)
    .bind(document.0)
    .bind(document.1)
    .bind(detail)
    .execute(&mut **tx)
    .await?;
    Ok(())
}

pub(crate) fn optional_date(value: Option<&str>) -> Result<Option<String>, ApiError> {
    match value.map(str::trim) {
        None | Some("") => Ok(None),
        Some(text) => Ok(Some(crate::ledger::parse_date(text).map_err(|_| {
            ApiError::validation("invalid_date", "Dates must use YYYY-MM-DD.")
        })?)),
    }
}

pub(crate) fn like_pattern(value: Option<&str>) -> Option<String> {
    let text = value.map(str::trim).filter(|text| !text.is_empty())?;
    let text: String = text.chars().take(80).collect();
    Some(format!(
        "%{}%",
        text.replace('\\', "\\\\")
            .replace('%', "\\%")
            .replace('_', "\\_")
    ))
}
