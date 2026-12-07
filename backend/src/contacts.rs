//! Contacts are the existing customer records. Each client has one Zoom
//! commercial registration. An enquiry can be saved before that handling
//! registration is known. Events does not choose the registration unless a
//! confirmed binding says so.

use axum::extract::{Path, Query, State};
use axum::http::StatusCode;
use axum::response::IntoResponse;
use axum::routing::{get, post};
use axum::{Json, Router};
use serde::Deserialize;
use serde_json::{Value, json};
use sqlx::{PgPool, Postgres, Transaction};
use uuid::Uuid;

use crate::access::{self, Scope};
use crate::api_error::ApiError;
use crate::extract::CurrentAccount;
use crate::ledger::LedgerError;
use crate::sales::{self, DocumentInput, LineInput};
use crate::state::ApiState;

const HIDDEN_CONFLICT: &str = "This client already belongs to another Zoom CR. That record was not opened and a second client was not created. Existing invoices were not changed.";
const AMBIGUOUS: &str = "More than one client shares this phone, email, or tax identifier. They were not merged and their invoices were not changed.";
const EVENTS_UNMAPPED: &str = "Zoom Events has no confirmed commercial registration. The client was not assigned to Events, and a different service was not used to move an existing client.";
const SERVICE_CONFLICT: &str = "The selected service belongs to a different Zoom CR from this client. The client was not moved and the invoices were left as recorded.";
/// Most clients the directory returns in one list. Search narrows it.
const CONTACT_LIST_LIMIT: i64 = 1000;

#[derive(Debug)]
pub struct OwnershipBlock {
    pub http_status: u16,
    pub code: &'static str,
    pub message: String,
    pub organization_id: Option<Uuid>,
}

pub struct NewClient<'a> {
    pub is_customer: bool,
    #[allow(dead_code)]
    pub name: &'a str,
    pub phone: &'a str,
    pub email: &'a str,
    pub tax_identifier: &'a str,
    pub vertical_id: Option<Uuid>,
    pub vertical_code: Option<&'a str>,
    pub owning_registration_id: Option<Uuid>,
    pub source_system: &'a str,
    pub external_id: &'a str,
}

pub enum ClientPrep {
    Create {
        registration_id: Option<Uuid>,
        notice: Option<String>,
    },
    Reuse {
        id: Uuid,
        notice: Option<String>,
    },
    Blocked(OwnershipBlock),
}

pub fn routes() -> Router<ApiState> {
    Router::new()
        .route("/companies/{company_id}/contacts", get(list_contacts))
        .route(
            "/companies/{company_id}/contacts/ownership",
            get(ownership_report),
        )
        .route(
            "/companies/{company_id}/contacts/{organization_id}",
            get(contact_detail),
        )
        .route(
            "/companies/{company_id}/contacts/{organization_id}/enquiries",
            post(create_enquiry),
        )
        .route(
            "/companies/{company_id}/enquiries/{enquiry_id}",
            get(get_enquiry),
        )
        .route(
            "/companies/{company_id}/enquiries/{enquiry_id}/invoice",
            post(convert_enquiry),
        )
}

pub async fn client_is_visible(
    pool: &PgPool,
    scope: &Scope,
    organization_id: Uuid,
) -> Result<bool, LedgerError> {
    visible(pool, scope, organization_id)
        .await
        .map_err(|_| LedgerError::Unavailable)
}

pub async fn prepare_client(
    tx: &mut Transaction<'_, Postgres>,
    scope: &Scope,
    client: NewClient<'_>,
) -> Result<ClientPrep, LedgerError> {
    let requested = match resolve_registration(tx, scope, &client, None).await? {
        Ok(value) => value,
        Err(block) => return Ok(ClientPrep::Blocked(block)),
    };
    let matches = strong_matches(tx, scope.company_id, &client, None).await?;
    if matches.len() > 1 {
        remember_ambiguous(tx, scope.company_id, &matches).await?;
        return Ok(ClientPrep::Blocked(block(
            409,
            "identity_ambiguous",
            AMBIGUOUS,
            None,
        )));
    }
    if let Some(existing) = matches.first().copied() {
        return reuse_client(tx, scope, existing, requested).await;
    }
    if client.is_customer {
        if let Some(problem) = requested.problem {
            return Ok(ClientPrep::Blocked(problem));
        }
    }
    Ok(ClientPrep::Create {
        registration_id: requested.registration_id,
        notice: requested.notice,
    })
}

pub async fn guard_update(
    tx: &mut Transaction<'_, Postgres>,
    scope: &Scope,
    organization_id: Uuid,
    client: NewClient<'_>,
) -> Result<Option<String>, OwnershipBlock> {
    let current = owning_registration(tx, scope.company_id, organization_id)
        .await
        .map_err(|_| {
            block(
                503,
                "database_unavailable",
                "The database is unavailable.",
                None,
            )
        })?;
    let requested = match resolve_registration(tx, scope, &client, Some(organization_id)).await {
        Ok(Ok(value)) => value,
        Ok(Err(blocked)) => return Err(blocked),
        Err(_) => {
            return Err(block(
                503,
                "database_unavailable",
                "The database is unavailable.",
                None,
            ));
        }
    };
    if let Some(registration_id) = requested.registration_id {
        if current.is_some() && current != Some(registration_id) {
            return Err(conflict_for(tx, scope, organization_id, current).await);
        }
        if current.is_none() && client.is_customer {
            if let Err(blocked) =
                ensure_can_set(tx, scope.company_id, organization_id, registration_id).await
            {
                return Err(blocked);
            }
            set_owning(tx, scope.company_id, organization_id, registration_id)
                .await
                .map_err(|_| {
                    block(
                        503,
                        "database_unavailable",
                        "The database is unavailable.",
                        None,
                    )
                })?;
        }
    }
    Ok(requested.notice)
}

struct ResolvedCr {
    registration_id: Option<Uuid>,
    notice: Option<String>,
    problem: Option<OwnershipBlock>,
}

async fn resolve_registration(
    tx: &mut Transaction<'_, Postgres>,
    scope: &Scope,
    client: &NewClient<'_>,
    except_id: Option<Uuid>,
) -> Result<Result<ResolvedCr, OwnershipBlock>, LedgerError> {
    let _ = except_id;
    let service = service_binding(
        tx,
        scope.company_id,
        client.vertical_id,
        client.vertical_code,
    )
    .await?;
    let explicit = client.owning_registration_id;
    if let Some(registration_id) = explicit {
        if !registration_exists(tx, scope.company_id, registration_id).await? {
            return Ok(Err(block(
                422,
                "owning_cr_unknown",
                "Choose a Zoom commercial registration from this company. The customer's own company was not used in its place.",
                None,
            )));
        }
        if !scope.all_verticals && !registration_visible(tx, scope, registration_id).await? {
            return Ok(Err(block(
                403,
                "owning_cr_unavailable",
                "That Zoom CR is not assigned to you. The client was not saved.",
                None,
            )));
        }
    }
    let has_registrations = company_has_registrations(tx, scope.company_id).await?;
    let resolved = match service {
        ServiceBinding::None => explicit,
        ServiceBinding::Mapped(registration_id) => {
            if let Some(explicit) = explicit {
                if explicit != registration_id {
                    return Ok(Err(block(
                        409,
                        "service_cr_conflict",
                        SERVICE_CONFLICT,
                        None,
                    )));
                }
                Some(explicit)
            } else {
                Some(registration_id)
            }
        }
        ServiceBinding::EventsUnmapped => {
            if explicit.is_none() && client.is_customer && has_registrations {
                return Ok(Err(block(422, "events_cr_unmapped", EVENTS_UNMAPPED, None)));
            }
            explicit
        }
        ServiceBinding::Unmapped => explicit,
    };
    if client.is_customer && has_registrations && resolved.is_none() {
        return Ok(Err(block(
            422,
            "owning_cr_required",
            "Choose the Zoom CR that owns this client. A service with no confirmed registration was not used instead.",
            None,
        )));
    }
    if let Some(registration_id) = resolved {
        if !registration_visible(tx, scope, registration_id).await? && !scope.all_verticals {
            return Ok(Err(block(
                403,
                "owning_cr_unavailable",
                "That Zoom CR is not assigned to you. The client was not saved.",
                None,
            )));
        }
    }
    let notice = match service {
        ServiceBinding::EventsUnmapped if resolved.is_some() => Some(EVENTS_UNMAPPED.to_owned()),
        _ => None,
    };
    Ok(Ok(ResolvedCr {
        registration_id: resolved,
        notice,
        problem: None,
    }))
}

enum ServiceBinding {
    None,
    Mapped(Uuid),
    EventsUnmapped,
    Unmapped,
}

async fn service_binding(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    vertical_id: Option<Uuid>,
    vertical_code: Option<&str>,
) -> Result<ServiceBinding, LedgerError> {
    let row = if let Some(vertical_id) = vertical_id {
        sqlx::query_as::<_, (Uuid, String, String)>(
            "SELECT id, code, name FROM business_verticals
             WHERE company_id = $1 AND id = $2",
        )
        .bind(company_id)
        .bind(vertical_id)
        .fetch_optional(&mut **tx)
        .await
        .map_err(|_| LedgerError::Unavailable)?
    } else if let Some(code) = vertical_code.map(str::trim).filter(|code| !code.is_empty()) {
        sqlx::query_as::<_, (Uuid, String, String)>(
            "SELECT id, code, name FROM business_verticals
             WHERE company_id = $1 AND upper(code) = upper($2)",
        )
        .bind(company_id)
        .bind(code)
        .fetch_optional(&mut **tx)
        .await
        .map_err(|_| LedgerError::Unavailable)?
    } else {
        return Ok(ServiceBinding::None);
    };
    let Some((id, code, name)) = row else {
        return Ok(ServiceBinding::None);
    };
    let bound = sqlx::query_scalar::<_, Uuid>(
        "SELECT registration_id FROM vertical_cr_bindings
         WHERE company_id = $1 AND vertical_id = $2 AND confirmed",
    )
    .bind(company_id)
    .bind(id)
    .fetch_optional(&mut **tx)
    .await
    .map_err(|_| LedgerError::Unavailable)?;
    if let Some(registration_id) = bound {
        return Ok(ServiceBinding::Mapped(registration_id));
    }
    if is_events(&code, &name) {
        Ok(ServiceBinding::EventsUnmapped)
    } else {
        Ok(ServiceBinding::Unmapped)
    }
}

fn is_events(code: &str, name: &str) -> bool {
    let code = code.trim().to_ascii_uppercase();
    let name = name.trim().to_ascii_lowercase();
    matches!(code.as_str(), "EVN" | "EVENTS") || matches!(name.as_str(), "events" | "zoom events")
}

async fn reuse_client(
    tx: &mut Transaction<'_, Postgres>,
    scope: &Scope,
    existing: Uuid,
    requested: ResolvedCr,
) -> Result<ClientPrep, LedgerError> {
    if let Some(problem) = requested.problem {
        return Ok(ClientPrep::Blocked(problem));
    }
    let current = owning_registration(tx, scope.company_id, existing).await?;
    let visible = visible_tx(tx, scope, existing).await?;
    if let Some(registration_id) = requested.registration_id {
        if let Some(current) = current {
            if current != registration_id {
                return Ok(ClientPrep::Blocked(
                    described_conflict(tx, scope, existing, visible).await?,
                ));
            }
        } else if let Err(blocked) =
            ensure_can_set(tx, scope.company_id, existing, registration_id).await
        {
            if !visible {
                return Ok(ClientPrep::Blocked(block(
                    409,
                    "owning_cr_conflict",
                    HIDDEN_CONFLICT,
                    None,
                )));
            }
            return Ok(ClientPrep::Blocked(blocked));
        } else {
            set_owning(tx, scope.company_id, existing, registration_id).await?;
        }
    }
    if !visible {
        return Ok(ClientPrep::Blocked(block(
            409,
            "owning_cr_conflict",
            HIDDEN_CONFLICT,
            None,
        )));
    }
    Ok(ClientPrep::Reuse {
        id: existing,
        notice: requested.notice,
    })
}

async fn described_conflict(
    tx: &mut Transaction<'_, Postgres>,
    scope: &Scope,
    organization_id: Uuid,
    visible: bool,
) -> Result<OwnershipBlock, LedgerError> {
    if !visible {
        return Ok(block(409, "owning_cr_conflict", HIDDEN_CONFLICT, None));
    }
    let label = registration_label_for_client(tx, scope.company_id, organization_id).await?;
    let message = match label {
        Some(label) => format!(
            "This client already belongs to {label}. Use that contact. A second client was not created and existing invoices were not changed."
        ),
        None => "This client already has an owning Zoom CR. Use that contact. A second client was not created and existing invoices were not changed.".to_owned(),
    };
    Ok(block(
        409,
        "owning_cr_conflict",
        message,
        Some(organization_id),
    ))
}

async fn conflict_for(
    tx: &mut Transaction<'_, Postgres>,
    scope: &Scope,
    organization_id: Uuid,
    _current: Option<Uuid>,
) -> OwnershipBlock {
    let visible = visible_tx(tx, scope, organization_id)
        .await
        .unwrap_or(false);
    described_conflict(tx, scope, organization_id, visible)
        .await
        .unwrap_or_else(|_| block(409, "owning_cr_conflict", HIDDEN_CONFLICT, None))
}

async fn ensure_can_set(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    organization_id: Uuid,
    registration_id: Uuid,
) -> Result<(), OwnershipBlock> {
    let (mapped, events_unmapped, other_unmapped) = invoice_facts(tx, company_id, organization_id)
        .await
        .map_err(|_| {
            block(
                503,
                "database_unavailable",
                "The database is unavailable.",
                None,
            )
        })?;
    if events_unmapped {
        remember_review(
            tx,
            company_id,
            Some(organization_id),
            None,
            "events_unmapped",
            EVENTS_UNMAPPED,
        )
        .await
        .ok();
        return Err(block(
            422,
            "events_cr_unmapped",
            EVENTS_UNMAPPED,
            Some(organization_id),
        ));
    }
    if mapped.iter().any(|existing| *existing != registration_id)
        || other_unmapped && !mapped.is_empty()
    {
        remember_review(
            tx,
            company_id,
            Some(organization_id),
            None,
            "cr_conflict",
            SERVICE_CONFLICT,
        )
        .await
        .ok();
        return Err(block(
            409,
            "service_cr_conflict",
            SERVICE_CONFLICT,
            Some(organization_id),
        ));
    }
    Ok(())
}

async fn invoice_facts(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    organization_id: Uuid,
) -> Result<(Vec<Uuid>, bool, bool), sqlx::Error> {
    let mapped = sqlx::query_scalar::<_, Uuid>(
        "SELECT DISTINCT bindings.registration_id
         FROM sales_invoices AS invoices
         JOIN vertical_cr_bindings AS bindings
           ON bindings.company_id = invoices.company_id
          AND bindings.vertical_id = invoices.vertical_id
          AND bindings.confirmed
         WHERE invoices.company_id = $1 AND invoices.organization_id = $2",
    )
    .bind(company_id)
    .bind(organization_id)
    .fetch_all(&mut **tx)
    .await?;
    let events_unmapped = sqlx::query_scalar::<_, bool>(
        "SELECT EXISTS (
            SELECT 1
            FROM sales_invoices AS invoices
            JOIN business_verticals AS verticals ON verticals.id = invoices.vertical_id
            WHERE invoices.company_id = $1 AND invoices.organization_id = $2
              AND NOT EXISTS (
                  SELECT 1 FROM vertical_cr_bindings AS bindings
                  WHERE bindings.company_id = invoices.company_id
                    AND bindings.vertical_id = invoices.vertical_id
                    AND bindings.confirmed
              )
              AND (
                  upper(verticals.code) IN ('EVN', 'EVENTS')
                  OR lower(verticals.name) IN ('events', 'zoom events')
              )
         )",
    )
    .bind(company_id)
    .bind(organization_id)
    .fetch_one(&mut **tx)
    .await?;
    let other_unmapped = sqlx::query_scalar::<_, bool>(
        "SELECT EXISTS (
            SELECT 1
            FROM sales_invoices AS invoices
            JOIN business_verticals AS verticals ON verticals.id = invoices.vertical_id
            WHERE invoices.company_id = $1 AND invoices.organization_id = $2
              AND NOT EXISTS (
                  SELECT 1 FROM vertical_cr_bindings AS bindings
                  WHERE bindings.company_id = invoices.company_id
                    AND bindings.vertical_id = invoices.vertical_id
                    AND bindings.confirmed
              )
              AND upper(verticals.code) NOT IN ('EVN', 'EVENTS')
              AND lower(verticals.name) NOT IN ('events', 'zoom events')
         )",
    )
    .bind(company_id)
    .bind(organization_id)
    .fetch_one(&mut **tx)
    .await?;
    Ok((mapped, events_unmapped, other_unmapped))
}

async fn strong_matches(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    client: &NewClient<'_>,
    except_id: Option<Uuid>,
) -> Result<Vec<Uuid>, LedgerError> {
    let mut ids = sqlx::query_scalar::<_, Uuid>(
        "SELECT id FROM organizations
         WHERE company_id = $1
           AND ($2::uuid IS NULL OR id <> $2)
           AND (
                (party_phone_key($3) IS NOT NULL AND party_phone_key(phone) = party_phone_key($3))
                OR (party_email_key($4) IS NOT NULL AND party_email_key(email) = party_email_key($4))
                OR (party_tax_key($5) IS NOT NULL AND party_tax_key(tax_identifier) = party_tax_key($5))
           )
         ORDER BY created_at, id
         LIMIT 8",
    )
    .bind(company_id)
    .bind(except_id)
    .bind(client.phone)
    .bind(client.email)
    .bind(client.tax_identifier)
    .fetch_all(&mut **tx)
    .await
    .map_err(|_| LedgerError::Unavailable)?;
    if !client.external_id.trim().is_empty() && !client.source_system.trim().is_empty() {
        let linked = sqlx::query_scalar::<_, Uuid>(
            "SELECT record_id FROM import_external_ids
             WHERE company_id = $1 AND source_system = $2 AND external_id = $3
               AND record_type IN ('customers', 'suppliers')
               AND ($4::uuid IS NULL OR record_id <> $4)
             LIMIT 2",
        )
        .bind(company_id)
        .bind(client.source_system.trim())
        .bind(client.external_id.trim())
        .bind(except_id)
        .fetch_all(&mut **tx)
        .await
        .map_err(|_| LedgerError::Unavailable)?;
        for id in linked {
            if !ids.contains(&id) {
                ids.push(id);
            }
        }
    }
    Ok(ids)
}

async fn remember_ambiguous(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    ids: &[Uuid],
) -> Result<(), LedgerError> {
    let mut ordered = ids.to_vec();
    ordered.sort();
    if ordered.len() < 2 {
        if let Some(id) = ordered.first() {
            remember_review(
                tx,
                company_id,
                Some(*id),
                None,
                "ambiguous_identity",
                AMBIGUOUS,
            )
            .await?;
        }
        return Ok(());
    }
    for pair in ordered.windows(2) {
        remember_review(
            tx,
            company_id,
            Some(pair[0]),
            Some(pair[1]),
            "ambiguous_identity",
            AMBIGUOUS,
        )
        .await?;
    }
    Ok(())
}

async fn remember_review(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    organization_id: Option<Uuid>,
    other_id: Option<Uuid>,
    kind: &str,
    detail: &str,
) -> Result<(), LedgerError> {
    sqlx::query(
        "INSERT INTO client_ownership_reviews (
            company_id, organization_id, other_organization_id, kind, detail
         ) VALUES ($1, $2, $3, $4, $5)
         ON CONFLICT DO NOTHING",
    )
    .bind(company_id)
    .bind(organization_id)
    .bind(other_id)
    .bind(kind)
    .bind(detail)
    .execute(&mut **tx)
    .await
    .map_err(|_| LedgerError::Unavailable)?;
    Ok(())
}

pub async fn set_owning_registration(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    organization_id: Uuid,
    registration_id: Option<Uuid>,
) -> Result<(), LedgerError> {
    let Some(registration_id) = registration_id else {
        return Ok(());
    };
    set_owning(tx, company_id, organization_id, registration_id).await
}

async fn set_owning(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    organization_id: Uuid,
    registration_id: Uuid,
) -> Result<(), LedgerError> {
    sqlx::query(
        "UPDATE organizations
         SET owning_registration_id = $3,
             owning_registration_origin = 'manual'
         WHERE id = $1 AND company_id = $2
           AND (owning_registration_id IS NULL OR owning_registration_id = $3)",
    )
    .bind(organization_id)
    .bind(company_id)
    .bind(registration_id)
    .execute(&mut **tx)
    .await
    .map_err(|_| LedgerError::Unavailable)?;
    Ok(())
}

async fn owning_registration(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    organization_id: Uuid,
) -> Result<Option<Uuid>, LedgerError> {
    let found = sqlx::query_as::<_, (Option<Uuid>,)>(
        "SELECT owning_registration_id FROM organizations WHERE id = $1 AND company_id = $2",
    )
    .bind(organization_id)
    .bind(company_id)
    .fetch_optional(&mut **tx)
    .await
    .map_err(|_| LedgerError::Unavailable)?;
    Ok(found.and_then(|row| row.0))
}

async fn registration_label_for_client(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    organization_id: Uuid,
) -> Result<Option<String>, LedgerError> {
    let label = sqlx::query_scalar::<_, String>(
        "SELECT registrations.legal_name || ' (' || registrations.cr_number || ')'
         FROM organizations
         JOIN company_registrations AS registrations
           ON registrations.id = organizations.owning_registration_id
          AND registrations.company_id = organizations.company_id
         WHERE organizations.id = $1 AND organizations.company_id = $2",
    )
    .bind(organization_id)
    .bind(company_id)
    .fetch_optional(&mut **tx)
    .await
    .map_err(|_| LedgerError::Unavailable)?;
    Ok(label)
}

async fn company_has_registrations(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
) -> Result<bool, LedgerError> {
    sqlx::query_scalar("SELECT EXISTS (SELECT 1 FROM company_registrations WHERE company_id = $1)")
        .bind(company_id)
        .fetch_one(&mut **tx)
        .await
        .map_err(|_| LedgerError::Unavailable)
}

async fn registration_exists(
    tx: &mut Transaction<'_, Postgres>,
    company_id: Uuid,
    registration_id: Uuid,
) -> Result<bool, LedgerError> {
    sqlx::query_scalar(
        "SELECT EXISTS (
            SELECT 1 FROM company_registrations WHERE company_id = $1 AND id = $2
         )",
    )
    .bind(company_id)
    .bind(registration_id)
    .fetch_one(&mut **tx)
    .await
    .map_err(|_| LedgerError::Unavailable)
}

async fn registration_visible(
    tx: &mut Transaction<'_, Postgres>,
    scope: &Scope,
    registration_id: Uuid,
) -> Result<bool, LedgerError> {
    if scope.all_verticals {
        return Ok(true);
    }
    sqlx::query_scalar(
        "SELECT EXISTS (
            SELECT 1 FROM vertical_cr_bindings
            WHERE company_id = $1 AND registration_id = $2 AND confirmed
              AND vertical_id = ANY($3)
         )",
    )
    .bind(scope.company_id)
    .bind(registration_id)
    .bind(&scope.verticals)
    .fetch_one(&mut **tx)
    .await
    .map_err(|_| LedgerError::Unavailable)
}

async fn visible(pool: &PgPool, scope: &Scope, organization_id: Uuid) -> Result<bool, sqlx::Error> {
    if scope.all_verticals {
        return sqlx::query_scalar(
            "SELECT EXISTS (SELECT 1 FROM organizations WHERE id = $1 AND company_id = $2)",
        )
        .bind(organization_id)
        .bind(scope.company_id)
        .fetch_one(pool)
        .await;
    }
    sqlx::query_scalar(
        "SELECT EXISTS (
            SELECT 1 FROM organizations
            WHERE id = $1 AND company_id = $2
              AND owning_registration_id IS NOT NULL
              AND EXISTS (
                  SELECT 1 FROM vertical_cr_bindings
                  WHERE company_id = organizations.company_id
                    AND registration_id = organizations.owning_registration_id
                    AND confirmed
                    AND vertical_id = ANY($3)
              )
         )",
    )
    .bind(organization_id)
    .bind(scope.company_id)
    .bind(&scope.verticals)
    .fetch_one(pool)
    .await
}

pub(crate) async fn visible_tx(
    tx: &mut Transaction<'_, Postgres>,
    scope: &Scope,
    organization_id: Uuid,
) -> Result<bool, LedgerError> {
    if scope.all_verticals {
        return sqlx::query_scalar(
            "SELECT EXISTS (SELECT 1 FROM organizations WHERE id = $1 AND company_id = $2)",
        )
        .bind(organization_id)
        .bind(scope.company_id)
        .fetch_one(&mut **tx)
        .await
        .map_err(|_| LedgerError::Unavailable);
    }
    sqlx::query_scalar(
        "SELECT EXISTS (
            SELECT 1 FROM organizations
            WHERE id = $1 AND company_id = $2
              AND owning_registration_id IS NOT NULL
              AND EXISTS (
                  SELECT 1 FROM vertical_cr_bindings
                  WHERE company_id = organizations.company_id
                    AND registration_id = organizations.owning_registration_id
                    AND confirmed
                    AND vertical_id = ANY($3)
              )
         )",
    )
    .bind(organization_id)
    .bind(scope.company_id)
    .bind(&scope.verticals)
    .fetch_one(&mut **tx)
    .await
    .map_err(|_| LedgerError::Unavailable)
}

fn block(
    http_status: u16,
    code: &'static str,
    message: impl Into<String>,
    organization_id: Option<Uuid>,
) -> OwnershipBlock {
    OwnershipBlock {
        http_status,
        code,
        message: message.into(),
        organization_id,
    }
}

fn blocked_response(blocked: OwnershipBlock) -> axum::response::Response {
    let status = StatusCode::from_u16(blocked.http_status).unwrap_or(StatusCode::CONFLICT);
    let mut body = json!({
        "error": blocked.code,
        "message": blocked.message,
    });
    if let Some(id) = blocked.organization_id {
        body["organization_id"] = json!(id);
    }
    (status, Json(body)).into_response()
}

#[derive(Deserialize)]
struct ContactQuery {
    q: Option<String>,
    registration_id: Option<Uuid>,
    vertical_id: Option<Uuid>,
    archived: Option<bool>,
}

async fn list_contacts(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<ContactQuery>,
) -> Result<Json<Value>, ApiError> {
    let scope = access::scope(&state.pool, account.id, company_id, "read_ledger").await?;
    let pattern = query
        .q
        .as_deref()
        .map(str::trim)
        .filter(|text| !text.is_empty())
        .map(|text| {
            let mut escaped = String::new();
            for ch in text.chars() {
                if matches!(ch, '\\' | '%' | '_') {
                    escaped.push('\\');
                }
                escaped.push(ch);
            }
            format!("%{escaped}%")
        });
    let archived = query.archived.unwrap_or(false);
    let rows = sqlx::query_as::<_, (Uuid, String, Option<String>, Option<String>, Option<String>, bool)>(
        "SELECT clients.id, clients.name,
                registrations.cr_number,
                registrations.legal_name,
                (
                    SELECT string_agg(DISTINCT labels.label, ', ' ORDER BY labels.label)
                    FROM (
                        SELECT verticals.name AS label
                        FROM sales_invoices AS invoices
                        JOIN business_verticals AS verticals ON verticals.id = invoices.vertical_id
                        WHERE invoices.organization_id = clients.id
                          AND (
                              $4::bool
                              OR invoices.vertical_id = ANY($5)
                          )
                        UNION
                        SELECT verticals.name
                        FROM enquiries
                        JOIN business_verticals AS verticals ON verticals.id = enquiries.vertical_id
                        WHERE enquiries.organization_id = clients.id
                          AND (
                              $4::bool
                              OR (
                                  enquiries.handling_registration_id IS NOT NULL
                                  AND EXISTS (
                                      SELECT 1 FROM vertical_cr_bindings AS bindings
                                      WHERE bindings.registration_id = enquiries.handling_registration_id
                                        AND bindings.confirmed
                                        AND bindings.vertical_id = ANY($5)
                                  )
                              )
                          )
                    ) AS labels
                ) AS activity,
                (clients.archived_at IS NOT NULL) AS archived
         FROM organizations AS clients
         LEFT JOIN company_registrations AS registrations
           ON registrations.id = clients.owning_registration_id
          AND registrations.company_id = clients.company_id
         WHERE clients.company_id = $1
           AND clients.is_customer
           AND clients.active
           AND (
                ($7::bool AND clients.archived_at IS NOT NULL)
                OR (NOT $7::bool AND clients.archived_at IS NULL)
           )
           AND (
                $4::bool
                OR (
                    clients.owning_registration_id IS NOT NULL
                    AND EXISTS (
                        SELECT 1 FROM vertical_cr_bindings AS bindings
                        WHERE bindings.company_id = clients.company_id
                          AND bindings.registration_id = clients.owning_registration_id
                          AND bindings.confirmed
                          AND bindings.vertical_id = ANY($5)
                    )
                )
           )
           AND ($2::text IS NULL OR clients.name ILIKE $2 ESCAPE '\\'
                OR clients.phone ILIKE $2 ESCAPE '\\'
                OR clients.email ILIKE $2 ESCAPE '\\')
           AND ($3::uuid IS NULL OR clients.owning_registration_id = $3)
           AND (
                $6::uuid IS NULL
                OR EXISTS (
                    SELECT 1 FROM sales_invoices AS invoices
                    WHERE invoices.organization_id = clients.id
                      AND invoices.vertical_id = $6
                      AND ($4::bool OR invoices.vertical_id = ANY($5))
                )
                OR EXISTS (
                    SELECT 1 FROM enquiries
                    WHERE enquiries.organization_id = clients.id
                      AND enquiries.vertical_id = $6
                      AND (
                          $4::bool
                          OR (
                              enquiries.handling_registration_id IS NOT NULL
                              AND EXISTS (
                                  SELECT 1 FROM vertical_cr_bindings AS bindings
                                  WHERE bindings.registration_id = enquiries.handling_registration_id
                                    AND bindings.confirmed
                                    AND bindings.vertical_id = ANY($5)
                              )
                          )
                      )
                )
           )
         ORDER BY lower(clients.name), clients.id
         LIMIT $8",
    )
    .bind(company_id)
    .bind(pattern)
    .bind(query.registration_id)
    .bind(scope.all_verticals)
    .bind(&scope.verticals)
    .bind(query.vertical_id)
    .bind(archived)
    .bind(CONTACT_LIST_LIMIT + 1)
    .fetch_all(&state.pool)
    .await
    .map_err(|_| ApiError::Unavailable)?;
    // One extra row tells the screen the list was cut, so clients past the
    // limit are never silently missing.
    let truncated = rows.len() > CONTACT_LIST_LIMIT as usize;
    let contacts = rows
        .into_iter()
        .take(CONTACT_LIST_LIMIT as usize)
        .map(|(id, name, cr_number, legal_name, activity, archived)| {
            json!({
                "id": id,
                "name": name,
                "owning_cr_number": cr_number,
                "owning_cr_name": legal_name,
                "activity": activity,
                "archived": archived,
            })
        })
        .collect::<Vec<_>>();
    let registrations = sqlx::query_as::<_, (Uuid, String, String)>(
        "SELECT id, cr_number, legal_name FROM company_registrations
         WHERE company_id = $1
           AND (
                $2::bool
                OR EXISTS (
                    SELECT 1 FROM vertical_cr_bindings AS bindings
                    WHERE bindings.registration_id = company_registrations.id
                      AND bindings.confirmed
                      AND bindings.vertical_id = ANY($3)
                )
           )
         ORDER BY cr_number",
    )
    .bind(company_id)
    .bind(scope.all_verticals)
    .bind(&scope.verticals)
    .fetch_all(&state.pool)
    .await
    .map_err(|_| ApiError::Unavailable)?;
    let verticals = access::visible_verticals(&state.pool, &scope)
        .await
        .map_err(|_| ApiError::Unavailable)?;
    Ok(Json(json!({
        "contacts": contacts,
        "truncated": truncated,
        "registrations": registrations.into_iter().map(|(id, number, name)| json!({
            "id": id,
            "cr_number": number,
            "legal_name": name,
        })).collect::<Vec<_>>(),
        "verticals": verticals.into_iter().map(|vertical| json!({
            "id": vertical.id,
            "code": vertical.code,
            "name": vertical.name,
        })).collect::<Vec<_>>(),
    })))
}

async fn contact_detail(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, organization_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<Value>, ApiError> {
    let scope = access::scope(&state.pool, account.id, company_id, "read_ledger").await?;
    if !client_is_visible(&state.pool, &scope, organization_id)
        .await
        .map_err(|_| ApiError::Unavailable)?
    {
        return Err(ApiError::NotFound);
    }
    let client = sqlx::query_as::<
        _,
        (
            String,
            String,
            String,
            String,
            Option<Uuid>,
            Option<String>,
            Option<String>,
        ),
    >(
        "SELECT clients.name, clients.phone, clients.email, clients.tax_identifier,
                clients.owning_registration_id, registrations.cr_number, registrations.legal_name
         FROM organizations AS clients
         LEFT JOIN company_registrations AS registrations
           ON registrations.id = clients.owning_registration_id
          AND registrations.company_id = clients.company_id
         WHERE clients.id = $1 AND clients.company_id = $2",
    )
    .bind(organization_id)
    .bind(company_id)
    .fetch_optional(&state.pool)
    .await
    .map_err(|_| ApiError::Unavailable)?
    .ok_or(ApiError::NotFound)?;
    let invoices = sqlx::query_as::<_, (Uuid, Option<String>, String, String)>(
        "SELECT invoices.id, invoices.document_number, invoices.state, invoices.invoice_date::text
         FROM sales_invoices AS invoices
         WHERE invoices.company_id = $1 AND invoices.organization_id = $2
           AND (
                $3::bool
                OR invoices.vertical_id = ANY($4)
                OR ($3::bool AND invoices.vertical_id IS NULL)
           )
         ORDER BY invoices.invoice_date, invoices.id",
    )
    .bind(company_id)
    .bind(organization_id)
    .bind(scope.all_verticals)
    .bind(&scope.verticals)
    .fetch_all(&state.pool)
    .await
    .map_err(|_| ApiError::Unavailable)?;
    let enquiries = visible_enquiries(&state.pool, &scope, organization_id).await?;
    Ok(Json(json!({
        "id": organization_id,
        "name": client.0,
        "phone": client.1,
        "email": client.2,
        "tax_identifier": client.3,
        "owning_registration_id": client.4,
        "owning_cr_number": client.5,
        "owning_cr_name": client.6,
        "invoices": invoices.into_iter().map(|(id, number, state_name, date)| json!({
            "id": id,
            "document_number": number,
            "state": state_name,
            "invoice_date": date,
        })).collect::<Vec<_>>(),
        "enquiries": enquiries,
    })))
}

async fn visible_enquiries(
    pool: &PgPool,
    scope: &Scope,
    organization_id: Uuid,
) -> Result<Vec<Value>, ApiError> {
    let rows = sqlx::query_as::<
        _,
        (
            Uuid,
            String,
            Option<Uuid>,
            Option<String>,
            Option<String>,
            String,
        ),
    >(
        "SELECT enquiries.id, enquiries.subject, enquiries.handling_registration_id,
                registrations.cr_number, verticals.name, enquiries.state
         FROM enquiries
         LEFT JOIN company_registrations AS registrations
           ON registrations.id = enquiries.handling_registration_id
         LEFT JOIN business_verticals AS verticals ON verticals.id = enquiries.vertical_id
         WHERE enquiries.company_id = $1 AND enquiries.organization_id = $2
           AND (
                $3::bool
                OR (
                    enquiries.handling_registration_id IS NOT NULL
                    AND EXISTS (
                        SELECT 1 FROM vertical_cr_bindings AS bindings
                        WHERE bindings.registration_id = enquiries.handling_registration_id
                          AND bindings.confirmed
                          AND bindings.vertical_id = ANY($4)
                    )
                )
           )
         ORDER BY enquiries.created_at, enquiries.id",
    )
    .bind(scope.company_id)
    .bind(organization_id)
    .bind(scope.all_verticals)
    .bind(&scope.verticals)
    .fetch_all(pool)
    .await
    .map_err(|_| ApiError::Unavailable)?;
    Ok(rows
        .into_iter()
        .map(|(id, subject, handling, number, vertical, state_name)| {
            json!({
                "id": id,
                "subject": subject,
                "handling_registration_id": handling,
                "handling_cr_label": number.unwrap_or_else(|| "Unassigned".to_owned()),
                "vertical_name": vertical,
                "state": state_name,
            })
        })
        .collect())
}

#[derive(Deserialize)]
struct EnquiryBody {
    subject: String,
    #[serde(default)]
    detail: String,
    #[serde(default)]
    handling_registration_id: Option<Uuid>,
    #[serde(default)]
    vertical_id: Option<Uuid>,
}

async fn create_enquiry(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, organization_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<EnquiryBody>, axum::extract::rejection::JsonRejection>,
) -> Result<axum::response::Response, ApiError> {
    let scope = access::scope(&state.pool, account.id, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| ApiError::InvalidRequest)?;
    if !client_is_visible(&state.pool, &scope, organization_id)
        .await
        .map_err(|_| ApiError::Unavailable)?
    {
        return Err(ApiError::NotFound);
    }
    let subject = body.subject.trim();
    if subject.is_empty() || subject.len() > 160 {
        return Err(ApiError::validation(
            "subject",
            "Enter a subject for the enquiry.",
        ));
    }
    if body.detail.len() > 2000 {
        return Err(ApiError::validation(
            "detail",
            "The enquiry detail is too long.",
        ));
    }
    if body.handling_registration_id.is_none() {
        scope.require_writable(&state.pool, None).await?;
    } else if let Some(registration_id) = body.handling_registration_id {
        let allowed = registration_allowed(&state.pool, &scope, registration_id).await?;
        if !allowed {
            return Err(ApiError::NotFound);
        }
    }
    if let Some(vertical_id) = body.vertical_id {
        scope
            .require_writable(&state.pool, Some(vertical_id))
            .await?;
    }
    let id = sqlx::query_scalar::<_, Uuid>(
        "INSERT INTO enquiries (
            company_id, organization_id, handling_registration_id, vertical_id, subject, detail, created_by
         ) VALUES ($1, $2, $3, $4, $5, $6, $7)
         RETURNING id",
    )
    .bind(company_id)
    .bind(organization_id)
    .bind(body.handling_registration_id)
    .bind(body.vertical_id)
    .bind(subject)
    .bind(body.detail.trim())
    .bind(account.id)
    .fetch_one(&state.pool)
    .await
    .map_err(|_| ApiError::Unavailable)?;
    let enquiry = load_enquiry(&state.pool, &scope, id).await?;
    Ok(Json(enquiry).into_response())
}

async fn get_enquiry(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, enquiry_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<Value>, ApiError> {
    let scope = access::scope(&state.pool, account.id, company_id, "read_ledger").await?;
    Ok(Json(load_enquiry(&state.pool, &scope, enquiry_id).await?))
}

async fn load_enquiry(pool: &PgPool, scope: &Scope, enquiry_id: Uuid) -> Result<Value, ApiError> {
    let row = sqlx::query_as::<_, EnquiryRow>(
        "SELECT enquiries.id, enquiries.organization_id, enquiries.subject, enquiries.detail,
                enquiries.handling_registration_id, enquiries.vertical_id, enquiries.state,
                enquiries.invoice_id, clients.owning_registration_id,
                handling.cr_number AS handling_number, handling.legal_name AS handling_name,
                owned.cr_number AS owning_number, owned.legal_name AS owning_name,
                verticals.code AS vertical_code, verticals.name AS vertical_name
         FROM enquiries
         JOIN organizations AS clients
           ON clients.id = enquiries.organization_id AND clients.company_id = enquiries.company_id
         LEFT JOIN company_registrations AS handling
           ON handling.id = enquiries.handling_registration_id
         LEFT JOIN company_registrations AS owned
           ON owned.id = clients.owning_registration_id
         LEFT JOIN business_verticals AS verticals ON verticals.id = enquiries.vertical_id
         WHERE enquiries.id = $1 AND enquiries.company_id = $2",
    )
    .bind(enquiry_id)
    .bind(scope.company_id)
    .fetch_optional(pool)
    .await
    .map_err(|_| ApiError::Unavailable)?
    .ok_or(ApiError::NotFound)?;
    if !enquiry_visible(pool, scope, row.handling_registration_id).await? {
        return Err(ApiError::NotFound);
    }
    let service_issue = service_issue(
        pool,
        scope.company_id,
        row.vertical_id,
        row.owning_registration_id,
    )
    .await?;
    let verticals = owning_verticals(pool, scope.company_id, row.owning_registration_id).await?;
    Ok(json!({
        "id": row.id,
        "organization_id": row.organization_id,
        "subject": row.subject,
        "detail": row.detail,
        "handling_registration_id": row.handling_registration_id,
        "handling_cr_label": row.handling_number.as_deref().unwrap_or("Unassigned"),
        "vertical_id": row.vertical_id,
        "vertical_code": row.vertical_code,
        "vertical_name": row.vertical_name,
        "state": row.state,
        "invoice_id": row.invoice_id,
        "owning_registration_id": row.owning_registration_id,
        "owning_cr_number": row.owning_number,
        "owning_cr_name": row.owning_name,
        "service_issue": service_issue,
        "owning_verticals": verticals,
    }))
}

#[derive(sqlx::FromRow)]
struct EnquiryRow {
    id: Uuid,
    organization_id: Uuid,
    subject: String,
    detail: String,
    handling_registration_id: Option<Uuid>,
    vertical_id: Option<Uuid>,
    state: String,
    invoice_id: Option<Uuid>,
    owning_registration_id: Option<Uuid>,
    handling_number: Option<String>,
    #[allow(dead_code)]
    handling_name: Option<String>,
    owning_number: Option<String>,
    owning_name: Option<String>,
    vertical_code: Option<String>,
    vertical_name: Option<String>,
}

async fn enquiry_visible(
    pool: &PgPool,
    scope: &Scope,
    handling_registration_id: Option<Uuid>,
) -> Result<bool, ApiError> {
    if scope.all_verticals {
        return Ok(true);
    }
    let Some(registration_id) = handling_registration_id else {
        return Ok(false);
    };
    registration_allowed(pool, scope, registration_id).await
}

async fn registration_allowed(
    pool: &PgPool,
    scope: &Scope,
    registration_id: Uuid,
) -> Result<bool, ApiError> {
    if scope.all_verticals {
        return sqlx::query_scalar(
            "SELECT EXISTS (
                SELECT 1 FROM company_registrations WHERE company_id = $1 AND id = $2
             )",
        )
        .bind(scope.company_id)
        .bind(registration_id)
        .fetch_one(pool)
        .await
        .map_err(|_| ApiError::Unavailable);
    }
    sqlx::query_scalar(
        "SELECT EXISTS (
            SELECT 1 FROM vertical_cr_bindings
            WHERE company_id = $1 AND registration_id = $2 AND confirmed
              AND vertical_id = ANY($3)
         )",
    )
    .bind(scope.company_id)
    .bind(registration_id)
    .bind(&scope.verticals)
    .fetch_one(pool)
    .await
    .map_err(|_| ApiError::Unavailable)
}

async fn service_issue(
    pool: &PgPool,
    company_id: Uuid,
    vertical_id: Option<Uuid>,
    owning_registration_id: Option<Uuid>,
) -> Result<Option<String>, ApiError> {
    let Some(vertical_id) = vertical_id else {
        return Ok(None);
    };
    let row = sqlx::query_as::<_, (String, String, Option<Uuid>)>(
        "SELECT verticals.code, verticals.name, bindings.registration_id
         FROM business_verticals AS verticals
         LEFT JOIN vertical_cr_bindings AS bindings
           ON bindings.company_id = verticals.company_id
          AND bindings.vertical_id = verticals.id
          AND bindings.confirmed
         WHERE verticals.company_id = $1 AND verticals.id = $2",
    )
    .bind(company_id)
    .bind(vertical_id)
    .fetch_optional(pool)
    .await
    .map_err(|_| ApiError::Unavailable)?;
    let Some((code, name, bound)) = row else {
        return Ok(None);
    };
    if bound.is_none() && is_events(&code, &name) {
        return Ok(Some(EVENTS_UNMAPPED.to_owned()));
    }
    if let (Some(bound), Some(owning)) = (bound, owning_registration_id) {
        if bound != owning {
            return Ok(Some(SERVICE_CONFLICT.to_owned()));
        }
    }
    Ok(None)
}

async fn owning_verticals(
    pool: &PgPool,
    company_id: Uuid,
    registration_id: Option<Uuid>,
) -> Result<Vec<Value>, ApiError> {
    let Some(registration_id) = registration_id else {
        return Ok(Vec::new());
    };
    let rows = sqlx::query_as::<_, (Uuid, String, String)>(
        "SELECT verticals.id, verticals.code, verticals.name
         FROM vertical_cr_bindings AS bindings
         JOIN business_verticals AS verticals ON verticals.id = bindings.vertical_id
         WHERE bindings.company_id = $1 AND bindings.registration_id = $2 AND bindings.confirmed
         ORDER BY verticals.code",
    )
    .bind(company_id)
    .bind(registration_id)
    .fetch_all(pool)
    .await
    .map_err(|_| ApiError::Unavailable)?;
    Ok(rows
        .into_iter()
        .map(|(id, code, name)| json!({ "id": id, "code": code, "name": name }))
        .collect())
}

#[derive(Deserialize)]
struct ConvertBody {
    confirm_registration_id: Uuid,
    document_date: String,
    due_date: String,
    #[serde(default)]
    description: String,
    idempotency_key: String,
    #[serde(default)]
    vertical_id: Option<Uuid>,
    lines: Vec<ConvertLine>,
}

#[derive(Deserialize)]
struct ConvertLine {
    description: String,
    quantity: String,
    unit_price: String,
    tax_code_id: Uuid,
    #[serde(default)]
    revenue_account_id: Option<Uuid>,
}

async fn convert_enquiry(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, enquiry_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<ConvertBody>, axum::extract::rejection::JsonRejection>,
) -> Result<axum::response::Response, ApiError> {
    let scope = access::scope(&state.pool, account.id, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| ApiError::InvalidRequest)?;
    let enquiry = load_enquiry(&state.pool, &scope, enquiry_id).await?;
    let owning = enquiry
        .get("owning_registration_id")
        .and_then(|value| value.as_str())
        .and_then(|value| Uuid::parse_str(value).ok());
    let Some(owning) = owning else {
        return Ok(blocked_response(block(
            422,
            "owning_cr_required",
            "This client has no owning Zoom CR. The draft invoice was not created.",
            None,
        )));
    };
    if body.confirm_registration_id != owning {
        return Ok(blocked_response(block(
            422,
            "owning_cr_mismatch",
            "Confirm the client's owning Zoom CR before the draft invoice is created. The client was not moved.",
            None,
        )));
    }
    let organization_id = enquiry["organization_id"]
        .as_str()
        .and_then(|value| Uuid::parse_str(value).ok())
        .ok_or(ApiError::NotFound)?;
    let vertical_id = match body.vertical_id {
        Some(vertical_id) => {
            let bound = binding_for_vertical(&state.pool, company_id, vertical_id).await?;
            match bound {
                None if vertical_is_events(&state.pool, company_id, vertical_id).await? => {
                    return Ok(blocked_response(block(
                        422,
                        "events_cr_unmapped",
                        EVENTS_UNMAPPED,
                        None,
                    )));
                }
                Some(registration_id) if registration_id == owning => vertical_id,
                Some(_) => {
                    return Ok(blocked_response(block(
                        409,
                        "service_cr_conflict",
                        SERVICE_CONFLICT,
                        None,
                    )));
                }
                None => {
                    return Ok(blocked_response(block(
                        422,
                        "owning_cr_required",
                        "That service has no confirmed Zoom CR. The draft was not created and the client was not moved.",
                        None,
                    )));
                }
            }
        }
        None => {
            let choices = owning_verticals(&state.pool, company_id, Some(owning)).await?;
            if choices.len() != 1 {
                return Ok(blocked_response(block(
                    422,
                    "owning_cr_vertical",
                    "Choose a vertical that belongs to the client's Zoom CR. The draft was not created.",
                    None,
                )));
            }
            Uuid::parse_str(choices[0]["id"].as_str().unwrap_or(""))
                .map_err(|_| ApiError::InvalidRequest)?
        }
    };
    scope
        .require_writable(&state.pool, Some(vertical_id))
        .await?;
    if enquiry["state"] == "converted" {
        if let Some(invoice_id) = enquiry["invoice_id"].as_str() {
            return Ok(Json(json!({
                "organization_id": organization_id,
                "invoice_id": invoice_id,
                "owning_registration_id": owning,
                "vertical_id": vertical_id,
            }))
            .into_response());
        }
    }
    let invoice = sales::create_invoice(
        &state.pool,
        company_id,
        account.id,
        &account.token_hash,
        DocumentInput {
            vertical_id: Some(vertical_id),
            group_numbering: false,
            vertical_code: None,
            organization_id,
            contact_id: None,
            document_date: body.document_date,
            secondary_date: Some(body.due_date),
            reference: String::new(),
            description: body.description,
            operation_reference: String::new(),
            lines: body
                .lines
                .into_iter()
                .map(|line| LineInput {
                    description: line.description,
                    quantity: line.quantity,
                    unit: String::new(),
                    unit_price: line.unit_price,
                    discount_kind: "amount".to_owned(),
                    discount_value: "0.000".to_owned(),
                    tax_code_id: line.tax_code_id,
                    revenue_account_id: line.revenue_account_id,
                })
                .collect(),
            idempotency_key: Some(body.idempotency_key),
            bank_account_id: None,
            currency: crate::currencies::CurrencyInput::bhd(),
            link_job: false,
            job_id: None,
        },
    )
    .await?;
    sqlx::query(
        "UPDATE enquiries
         SET state = 'converted', invoice_id = $3
         WHERE id = $1 AND company_id = $2 AND state = 'open'",
    )
    .bind(enquiry_id)
    .bind(company_id)
    .bind(invoice.id)
    .execute(&state.pool)
    .await
    .map_err(|_| ApiError::Unavailable)?;
    Ok(Json(json!({
        "organization_id": organization_id,
        "invoice_id": invoice.id,
        "owning_registration_id": owning,
        "vertical_id": invoice.vertical_id,
        "owning_cr_number": enquiry["owning_cr_number"],
        "owning_cr_name": enquiry["owning_cr_name"],
    }))
    .into_response())
}

async fn binding_for_vertical(
    pool: &PgPool,
    company_id: Uuid,
    vertical_id: Uuid,
) -> Result<Option<Uuid>, ApiError> {
    sqlx::query_scalar(
        "SELECT registration_id FROM vertical_cr_bindings
         WHERE company_id = $1 AND vertical_id = $2 AND confirmed",
    )
    .bind(company_id)
    .bind(vertical_id)
    .fetch_optional(pool)
    .await
    .map_err(|_| ApiError::Unavailable)
}

async fn vertical_is_events(
    pool: &PgPool,
    company_id: Uuid,
    vertical_id: Uuid,
) -> Result<bool, ApiError> {
    let row = sqlx::query_as::<_, (String, String)>(
        "SELECT code, name FROM business_verticals WHERE company_id = $1 AND id = $2",
    )
    .bind(company_id)
    .bind(vertical_id)
    .fetch_optional(pool)
    .await
    .map_err(|_| ApiError::Unavailable)?;
    Ok(row.is_some_and(|(code, name)| is_events(&code, &name)))
}

async fn ownership_report(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<Value>, ApiError> {
    let scope = access::scope(&state.pool, account.id, company_id, "read_ledger").await?;
    if !scope.all_verticals {
        return Err(ApiError::NotFound);
    }
    let events = sqlx::query_as::<_, (String, String, Option<String>, Option<String>)>(
        "SELECT verticals.code, verticals.name, registrations.cr_number, bindings.source
         FROM business_verticals AS verticals
         LEFT JOIN vertical_cr_bindings AS bindings
           ON bindings.company_id = verticals.company_id
          AND bindings.vertical_id = verticals.id
          AND bindings.confirmed
         LEFT JOIN company_registrations AS registrations
           ON registrations.id = bindings.registration_id
         WHERE verticals.company_id = $1
           AND (
                upper(verticals.code) IN ('EVN', 'EVENTS')
                OR lower(verticals.name) IN ('events', 'zoom events')
           )
         ORDER BY verticals.code",
    )
    .bind(company_id)
    .fetch_all(&state.pool)
    .await
    .map_err(|_| ApiError::Unavailable)?;
    let reviews = sqlx::query_as::<_, (String, i64)>(
        "SELECT kind, COUNT(*) FROM client_ownership_reviews
         WHERE company_id = $1 GROUP BY kind ORDER BY kind",
    )
    .bind(company_id)
    .fetch_all(&state.pool)
    .await
    .map_err(|_| ApiError::Unavailable)?;
    let ambiguous = sqlx::query_scalar::<_, i64>(
        "SELECT COUNT(*) FROM organizations AS a
         JOIN organizations AS b ON b.company_id = a.company_id AND a.id < b.id
         WHERE a.company_id = $1
           AND (
                (party_phone_key(a.phone) IS NOT NULL AND party_phone_key(a.phone) = party_phone_key(b.phone))
                OR (party_email_key(a.email) IS NOT NULL AND party_email_key(a.email) = party_email_key(b.email))
                OR (party_tax_key(a.tax_identifier) IS NOT NULL AND party_tax_key(a.tax_identifier) = party_tax_key(b.tax_identifier))
           )",
    )
    .bind(company_id)
    .fetch_one(&state.pool)
    .await
    .map_err(|_| ApiError::Unavailable)?;
    Ok(Json(json!({
        "events_mappings": events.into_iter().map(|(code, name, cr_number, source)| json!({
            "vertical_code": code,
            "vertical_name": name,
            "cr_number": cr_number,
            "source": source,
        })).collect::<Vec<_>>(),
        "reviews": reviews.into_iter().map(|(kind, count)| json!({
            "kind": kind,
            "count": count,
        })).collect::<Vec<_>>(),
        "ambiguous_identity_pairs": ambiguous,
    })))
}
