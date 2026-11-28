use axum::extract::{Path, Query, State};
use axum::http::StatusCode;
use axum::response::IntoResponse;
use axum::routing::{get, post};
use axum::{Json, Router};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::access::{self, AccessError, ReportScope, Scope, View};
use crate::audit;
use crate::company_setup::{self, OrganizationInput};
use crate::extract::CurrentAccount;
use crate::ledger::{self, LedgerError};
use crate::numbering;
use crate::reports;
use crate::state::ApiState;
use crate::statements;

pub fn routes() -> Router<ApiState> {
    Router::new()
        .route(
            "/companies/{company_id}/accounting-settings",
            get(get_settings).post(create_settings),
        )
        .route(
            "/companies/{company_id}/fiscal-periods",
            get(list_periods).post(create_period),
        )
        .route(
            "/companies/{company_id}/fiscal-periods/{period_id}/close",
            post(close_period),
        )
        .route(
            "/companies/{company_id}/accounts",
            get(list_accounts).post(create_account),
        )
        .route(
            "/companies/{company_id}/accounts/starter",
            post(starter_chart),
        )
        .route(
            "/companies/{company_id}/accounts/{account_id}",
            axum::routing::patch(update_account),
        )
        .route(
            "/companies/{company_id}/journals",
            get(list_journals).post(create_journal),
        )
        .route(
            "/companies/{company_id}/journals/{journal_id}",
            get(get_journal).put(update_journal),
        )
        .route(
            "/companies/{company_id}/journals/{journal_id}/cancel",
            post(cancel_journal),
        )
        .route(
            "/companies/{company_id}/journals/{journal_id}/post",
            post(post_journal),
        )
        .route(
            "/companies/{company_id}/journals/{journal_id}/reverse",
            post(reverse_journal),
        )
        .route("/companies/{company_id}/reports/day-book", get(day_book))
        .route(
            "/companies/{company_id}/reports/general-ledger",
            get(general_ledger),
        )
        .route(
            "/companies/{company_id}/reports/trial-balance",
            get(trial_balance),
        )
        .route(
            "/companies/{company_id}/reports/profit-and-loss",
            get(profit_and_loss),
        )
        .route(
            "/companies/{company_id}/reports/balance-sheet",
            get(balance_sheet),
        )
        .route("/companies/{company_id}/reports/cash-flow", get(cash_flow))
        .route(
            "/companies/{company_id}/reports/changes-in-equity",
            get(changes_in_equity),
        )
        .route(
            "/companies/{company_id}/accounting-profile",
            get(get_profile).put(save_profile),
        )
        .route(
            "/companies/{company_id}/control-accounts",
            get(list_control_accounts).put(save_control_account),
        )
        .route(
            "/companies/{company_id}/document-sequences",
            get(list_sequences).put(save_sequence),
        )
        .route(
            "/companies/{company_id}/reference-registry",
            get(reference_registry),
        )
        .route(
            "/companies/{company_id}/reference-status",
            get(reference_status),
        )
        .route(
            "/companies/{company_id}/reference-series",
            post(initialize_reference_series),
        )
        .route(
            "/companies/{company_id}/reference-bindings",
            post(bind_reference_vertical),
        )
        .route(
            "/companies/{company_id}/opening-balances",
            post(post_opening_balance),
        )
        .route(
            "/companies/{company_id}/organizations",
            get(list_organizations).post(create_organization),
        )
        .route(
            "/companies/{company_id}/organization-duplicates",
            get(organization_duplicates),
        )
        .route(
            "/companies/{company_id}/party-reference-backfill",
            get(party_reference_backfill),
        )
        .route(
            "/companies/{company_id}/organization-balances",
            get(organization_balances),
        )
        .route(
            "/companies/{company_id}/organizations/{organization_id}",
            get(get_organization).patch(update_organization),
        )
        .route(
            "/companies/{company_id}/organizations/{organization_id}/deactivate",
            post(deactivate_organization),
        )
        .route(
            "/companies/{company_id}/organizations/{organization_id}/contacts",
            get(list_contacts).post(create_contact),
        )
        .route("/companies/{company_id}/audit-events", get(audit_events))
        .route(
            "/companies/{company_id}/audit-events.csv",
            get(audit_events_csv),
        )
}

async fn audit_events(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<AuditQuery>,
) -> Result<Json<audit::Page>, HttpError> {
    authorize_audit(&state, &account, company_id).await?;
    let limit = query.limit.unwrap_or(50).clamp(1, 100);
    Ok(Json(
        audit::list(&state.pool, company_id, query.into_filter(limit)).await?,
    ))
}

async fn audit_events_csv(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(mut query): Query<AuditQuery>,
) -> Result<axum::response::Response, HttpError> {
    authorize_audit(&state, &account, company_id).await?;
    query.cursor = None;
    let page = audit::list(
        &state.pool,
        company_id,
        query.into_filter(audit::EXPORT_LIMIT),
    )
    .await?;
    if page.next_cursor.is_some() {
        return Err(HttpError::Validation {
            code: "export_too_large",
            message: "Narrow the filters before exporting more than 10000 rows.",
        });
    }
    audit::record_export(&state.pool, account.id, company_id, page.events.len()).await?;
    Ok((
        [
            (axum::http::header::CONTENT_TYPE, "text/csv; charset=utf-8"),
            (
                axum::http::header::CONTENT_DISPOSITION,
                "attachment; filename=\"audit-history.csv\"",
            ),
        ],
        audit::csv(&page),
    )
        .into_response())
}

/// Audit history covers every vertical and company-level record, so it needs
/// access to all verticals as well as the permission.
async fn authorize_audit(
    state: &ApiState,
    account: &crate::session::Account,
    company_id: Uuid,
) -> Result<(), HttpError> {
    let scope = authorize(state, account, company_id, "view_audit").await?;
    if !scope.all_verticals {
        return Err(HttpError::Denied {
            code: "company_wide_required",
            message: "Audit history covers every vertical, so it needs access to all verticals.",
        });
    }
    Ok(())
}

async fn get_settings(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<SettingsBody>, HttpError> {
    authorize(&state, &account, company_id, "read_ledger").await?;
    Ok(Json(SettingsBody::from(
        ledger::settings(&state.pool, company_id).await?,
    )))
}

async fn create_settings(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<SettingsBody>, HttpError> {
    authorize(&state, &account, company_id, "manage_accounting").await?;
    Ok(Json(SettingsBody::from(
        ledger::configure_bhd(&state.pool, company_id, account.id).await?,
    )))
}

async fn list_periods(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<PeriodList>, HttpError> {
    authorize(&state, &account, company_id, "read_ledger").await?;
    let periods = ledger::periods(&state.pool, company_id).await?;
    Ok(Json(PeriodList {
        periods: periods.into_iter().map(PeriodBody::from).collect(),
    }))
}

async fn create_period(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<PeriodInput>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<PeriodBody>, HttpError> {
    authorize(&state, &account, company_id, "manage_accounting").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    Ok(Json(PeriodBody::from(
        ledger::create_period(
            &state.pool,
            company_id,
            account.id,
            &body.name,
            &body.starts_on,
            &body.ends_on,
        )
        .await?,
    )))
}

async fn close_period(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, period_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<PeriodBody>, HttpError> {
    authorize(&state, &account, company_id, "manage_accounting").await?;
    Ok(Json(PeriodBody::from(
        ledger::close_period(&state.pool, company_id, account.id, period_id).await?,
    )))
}

async fn list_accounts(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<AccountList>, HttpError> {
    authorize(&state, &account, company_id, "read_ledger").await?;
    let accounts = ledger::accounts(&state.pool, company_id).await?;
    Ok(Json(AccountList {
        accounts: accounts.into_iter().map(AccountBody::from).collect(),
    }))
}

async fn create_account(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<AccountInput>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<AccountBody>, HttpError> {
    authorize(&state, &account, company_id, "manage_accounts").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    Ok(Json(AccountBody::from(
        ledger::create_account(
            &state.pool,
            company_id,
            account.id,
            &body.code,
            &body.name,
            &body.account_type,
            &body.reporting_category,
        )
        .await?,
    )))
}

async fn starter_chart(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<AccountList>, HttpError> {
    authorize(&state, &account, company_id, "manage_accounts").await?;
    let accounts = ledger::create_starter_chart(&state.pool, company_id, account.id).await?;
    Ok(Json(AccountList {
        accounts: accounts.into_iter().map(AccountBody::from).collect(),
    }))
}

async fn update_account(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, account_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<AccountUpdate>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<AccountBody>, HttpError> {
    authorize(&state, &account, company_id, "manage_accounts").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    Ok(Json(AccountBody::from(
        ledger::update_account(
            &state.pool,
            company_id,
            account.id,
            account_id,
            &body.name,
            body.active,
        )
        .await?,
    )))
}

async fn list_journals(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<JournalQuery>,
) -> Result<Json<JournalPage>, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let filter = scope.list_filter(View::parse(query.vertical.as_deref())?)?;
    let (journals, next_cursor) = ledger::list_journals(
        &state.pool,
        company_id,
        query.state.as_deref(),
        query.from.as_deref(),
        query.to.as_deref(),
        query.cursor.as_deref(),
        query.limit.unwrap_or(25),
        &filter,
    )
    .await?;
    Ok(Json(JournalPage {
        journals: journals.into_iter().map(JournalSummaryBody::from).collect(),
        next_cursor,
    }))
}

async fn day_book(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<RangeQuery>,
) -> Result<Json<DayBookBody>, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let (filter, label) = scope.report_filter(View::parse(query.vertical.as_deref())?)?;
    let report = reports::day_book(
        &state.pool,
        company_id,
        query.from.as_deref().unwrap_or(""),
        query.to.as_deref().unwrap_or(""),
        &filter,
    )
    .await?;
    Ok(Json(DayBookBody::new(report, label)))
}

async fn general_ledger(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<RangeQuery>,
) -> Result<Json<GeneralLedgerBody>, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let (filter, label) = scope.report_filter(View::parse(query.vertical.as_deref())?)?;
    let report = reports::general_ledger(
        &state.pool,
        company_id,
        query.from.as_deref().unwrap_or(""),
        query.to.as_deref().unwrap_or(""),
        query.account_id,
        &filter,
    )
    .await?;
    Ok(Json(GeneralLedgerBody::new(report, label)))
}

async fn trial_balance(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<AsOfQuery>,
) -> Result<Json<TrialBalanceBody>, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let (filter, label) = scope.report_filter(View::parse(query.vertical.as_deref())?)?;
    let report = reports::trial_balance(
        &state.pool,
        company_id,
        query.to.as_deref().unwrap_or(""),
        &filter,
    )
    .await?;
    Ok(Json(TrialBalanceBody::new(report, label)))
}

async fn profit_and_loss(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<RangeQuery>,
) -> Result<Json<statements::ProfitAndLoss>, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let (filter, label) = scope.report_filter(View::parse(query.vertical.as_deref())?)?;
    let mut report = statements::profit_and_loss(
        &state.pool,
        company_id,
        query.from.as_deref().unwrap_or(""),
        query.to.as_deref().unwrap_or(""),
        &filter,
    )
    .await?;
    report.scope = Some(label);
    Ok(Json(report))
}

async fn balance_sheet(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<AsOfQuery>,
) -> Result<Json<statements::BalanceSheet>, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let (filter, label) = scope.report_filter(View::parse(query.vertical.as_deref())?)?;
    let mut report = statements::balance_sheet(
        &state.pool,
        company_id,
        query.to.as_deref().unwrap_or(""),
        &filter,
    )
    .await?;
    report.scope = Some(label);
    Ok(Json(report))
}

async fn cash_flow(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<RangeQuery>,
) -> Result<Json<statements::CashFlow>, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let (filter, label) = scope.report_filter(View::parse(query.vertical.as_deref())?)?;
    let mut report = statements::cash_flow(
        &state.pool,
        company_id,
        query.from.as_deref().unwrap_or(""),
        query.to.as_deref().unwrap_or(""),
        &filter,
    )
    .await?;
    if !label.complete {
        report.basis = statements::CASH_BASIS_PARTIAL;
    }
    report.scope = Some(label);
    Ok(Json(report))
}

async fn changes_in_equity(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<RangeQuery>,
) -> Result<Json<statements::EquityChange>, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let (filter, label) = scope.report_filter(View::parse(query.vertical.as_deref())?)?;
    let mut report = statements::equity_change(
        &state.pool,
        company_id,
        query.from.as_deref().unwrap_or(""),
        query.to.as_deref().unwrap_or(""),
        &filter,
    )
    .await?;
    report.scope = Some(label);
    Ok(Json(report))
}

async fn get_profile(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<ProfileBody>, HttpError> {
    authorize(&state, &account, company_id, "read_ledger").await?;
    Ok(Json(ProfileBody::from(
        company_setup::profile(&state.pool, company_id).await?,
    )))
}

async fn save_profile(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<ProfileInput>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<ProfileBody>, HttpError> {
    authorize(&state, &account, company_id, "manage_accounting").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    Ok(Json(ProfileBody::from(
        company_setup::save_profile(
            &state.pool,
            company_id,
            account.id,
            company_setup::ProfileDraft {
                legal_name: &body.legal_name,
                address: &body.address,
                tax_identifier: &body.tax_identifier,
                phone: &body.phone,
                email: &body.email,
            },
        )
        .await?,
    )))
}

async fn list_control_accounts(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<ControlAccountList>, HttpError> {
    authorize(&state, &account, company_id, "read_ledger").await?;
    Ok(Json(ControlAccountList {
        control_accounts: company_setup::control_accounts(&state.pool, company_id)
            .await?
            .into_iter()
            .map(ControlAccountBody::from)
            .collect(),
    }))
}

async fn save_control_account(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<ControlAccountInput>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<ControlAccountBody>, HttpError> {
    authorize(&state, &account, company_id, "manage_accounting").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    Ok(Json(ControlAccountBody::from(
        company_setup::set_control_account(
            &state.pool,
            company_id,
            account.id,
            &body.role,
            body.account_id,
        )
        .await?,
    )))
}

async fn list_sequences(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<SequenceList>, HttpError> {
    authorize(&state, &account, company_id, "read_ledger").await?;
    Ok(Json(SequenceList {
        sequences: company_setup::sequences(&state.pool, company_id)
            .await?
            .into_iter()
            .map(SequenceBody::from)
            .collect(),
    }))
}

async fn save_sequence(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<SequenceInput>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<SequenceBody>, HttpError> {
    authorize(&state, &account, company_id, "manage_accounting").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    Ok(Json(SequenceBody::from(
        company_setup::save_sequence(
            &state.pool,
            company_id,
            account.id,
            &account.token_hash,
            &body.document_kind,
            &body.prefix,
            body.next_number,
        )
        .await?,
    )))
}

async fn reference_registry(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<numbering::ReferenceRegistry>, HttpError> {
    authorize(&state, &account, company_id, "read_ledger").await?;
    Ok(Json(numbering::registry(&state.pool, company_id).await?))
}

async fn reference_status(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<numbering::ReferenceStatus>, HttpError> {
    authorize(&state, &account, company_id, "read_ledger").await?;
    Ok(Json(numbering::status(&state.pool, company_id).await?))
}

async fn initialize_reference_series(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<ReferenceSeriesInput>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<numbering::ReferenceStatus>, HttpError> {
    let scope = authorize(&state, &account, company_id, "manage_accounting").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    let vertical_id = if body.group_context {
        None
    } else {
        body.vertical_id
    };
    scope.require_writable(&state.pool, vertical_id).await?;
    numbering::initialize_series(
        &state.pool,
        company_id,
        &account.token_hash,
        numbering::SeriesRequest {
            vertical_id,
            group_context: body.group_context,
            document_type: &body.document_type,
            next_number: body.next_number,
            reason: &body.reason,
        },
    )
    .await?;
    Ok(Json(numbering::status(&state.pool, company_id).await?))
}

async fn bind_reference_vertical(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<ReferenceBindingInput>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<numbering::ReferenceRegistry>, HttpError> {
    let scope = authorize(&state, &account, company_id, "manage_accounting").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    scope
        .require_writable(&state.pool, Some(body.vertical_id))
        .await?;
    numbering::bind_vertical(
        &state.pool,
        company_id,
        account.id,
        body.vertical_id,
        &body.official_code,
    )
    .await?;
    Ok(Json(numbering::registry(&state.pool, company_id).await?))
}

async fn post_opening_balance(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<OpeningInput>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<JournalBody>, HttpError> {
    let scope = authorize(&state, &account, company_id, "manage_accounting").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    scope
        .require_writable(&state.pool, body.vertical_id)
        .await?;
    let journal_id = company_setup::post_opening_balance(
        &state.pool,
        company_id,
        &account.token_hash,
        company_setup::OpeningDraft {
            account_id: body.account_id,
            accounting_date: &body.accounting_date,
            debit: &body.debit,
            credit: &body.credit,
            idempotency_key: &body.idempotency_key,
            vertical_id: body.vertical_id,
        },
    )
    .await?;
    Ok(Json(JournalBody::from(
        ledger::journal(&state.pool, company_id, journal_id).await?,
    )))
}

async fn list_organizations(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<OrganizationQuery>,
) -> Result<Json<OrganizationList>, HttpError> {
    authorize(&state, &account, company_id, "read_ledger").await?;
    let page = company_setup::search_organizations(
        &state.pool,
        company_id,
        company_setup::OrganizationQuery {
            query: query.q.as_deref(),
            role: query.role.as_deref(),
            cursor: query.cursor.as_deref(),
            limit: query.limit,
            archived: query.archived.unwrap_or(false),
        },
    )
    .await?;
    let references = numbering::party_references(&state.pool, company_id).await?;
    let mut by_party: std::collections::HashMap<Uuid, Vec<String>> =
        std::collections::HashMap::new();
    for (organization_id, reference) in references {
        by_party.entry(organization_id).or_default().push(reference);
    }
    Ok(Json(OrganizationList {
        total: page.total,
        next_cursor: page.next_cursor,
        organizations: page
            .organizations
            .into_iter()
            .map(|organization| {
                let mut body = OrganizationBody::from(organization);
                let organization_id = body.id;
                attach_party_id(
                    &mut body,
                    by_party.remove(&organization_id).unwrap_or_default(),
                );
                body
            })
            .collect(),
    }))
}

async fn get_organization(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, organization_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<OrganizationBody>, HttpError> {
    authorize(&state, &account, company_id, "read_ledger").await?;
    let mut body = OrganizationBody::from(
        company_setup::organization(&state.pool, company_id, organization_id).await?,
    );
    let references = numbering::party_references(&state.pool, company_id)
        .await?
        .into_iter()
        .filter_map(|(id, reference)| (id == organization_id).then_some(reference))
        .collect();
    attach_party_id(&mut body, references);
    Ok(Json(body))
}

async fn organization_balances(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<BalanceQuery>,
) -> Result<Json<crate::party_reconciliation::BalancePage>, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let view = View::parse(query.vertical.as_deref())?;
    let filter = scope.list_filter(view)?;
    let label = scope.list_scope(view);
    let ids = parse_ids(&query.ids)?;
    Ok(Json(
        crate::party_reconciliation::balance_summaries(
            &state.pool,
            company_id,
            &query.as_of,
            &ids,
            &filter,
            label,
        )
        .await?,
    ))
}

fn parse_ids(value: &str) -> Result<Vec<Uuid>, HttpError> {
    let text = value.trim();
    if text.is_empty() {
        return Ok(Vec::new());
    }
    text.split(',')
        .map(str::trim)
        .filter(|part| !part.is_empty())
        .map(|part| Uuid::parse_str(part).map_err(|_| HttpError::InvalidRequest))
        .collect()
}

async fn create_organization(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<OrganizationInputBody>, axum::extract::rejection::JsonRejection>,
) -> Result<axum::response::Response, HttpError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    match company_setup::create_organization(
        &state.pool,
        company_id,
        account.id,
        &account.token_hash,
        &scope,
        body.as_input(),
    )
    .await?
    {
        company_setup::CreateParty::Created {
            organization,
            party_id,
            notice,
        } => {
            let mut response = OrganizationBody::from(*organization);
            attach_party_id(&mut response, vec![party_id]);
            response.ownership_notice = notice;
            Ok(Json(response).into_response())
        }
        company_setup::CreateParty::Matches(matches) => Ok((
            StatusCode::CONFLICT,
            Json(serde_json::json!({
                "error": "party_matches",
                "message": "A similar party already exists. Use that party, or confirm this is a different party.",
                "matches": matches,
            })),
        )
            .into_response()),
        company_setup::CreateParty::Blocked(blocked) => Ok(blocked_party(blocked)),
    }
}

async fn organization_duplicates(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<serde_json::Value>, HttpError> {
    authorize(&state, &account, company_id, "read_ledger").await?;
    let duplicates = company_setup::party_duplicates(&state.pool, company_id).await?;
    Ok(Json(serde_json::json!({ "duplicates": duplicates })))
}

async fn party_reference_backfill(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<company_setup::PartyReferencePreview>, HttpError> {
    authorize(&state, &account, company_id, "manage_accounting").await?;
    Ok(Json(
        company_setup::party_reference_preview(&state.pool, company_id).await?,
    ))
}

fn attach_party_id(body: &mut OrganizationBody, mut references: Vec<String>) {
    let party_id = references
        .drain(..)
        .next()
        .filter(|value| !value.is_empty());
    body.party_id.clone_from(&party_id);
    body.references = party_id.into_iter().collect();
}

async fn update_organization(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, organization_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<OrganizationUpdate>, axum::extract::rejection::JsonRejection>,
) -> Result<axum::response::Response, HttpError> {
    let scope = authorize(&state, &account, company_id, "manage_accounting").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    let updated = match company_setup::update_organization(
        &state.pool,
        company_id,
        &scope,
        account.id,
        organization_id,
        body.party.as_input(),
        body.active,
    )
    .await
    {
        Ok(organization) => organization,
        Err(company_setup::PartyWriteError::Ledger(error)) => return Err(error.into()),
        Err(company_setup::PartyWriteError::Blocked(blocked)) => return Ok(blocked_party(blocked)),
    };
    let mut response = OrganizationBody::from(updated);
    let references = numbering::party_references(&state.pool, company_id)
        .await?
        .into_iter()
        .filter_map(|(id, reference)| (id == organization_id).then_some(reference))
        .collect();
    attach_party_id(&mut response, references);
    Ok(Json(response).into_response())
}

fn blocked_party(blocked: crate::contacts::OwnershipBlock) -> axum::response::Response {
    let status = StatusCode::from_u16(blocked.http_status).unwrap_or(StatusCode::CONFLICT);
    let mut body = serde_json::json!({
        "error": blocked.code,
        "message": blocked.message,
    });
    if let Some(id) = blocked.organization_id {
        body["organization_id"] = serde_json::json!(id);
    }
    (status, Json(body)).into_response()
}

async fn deactivate_organization(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, organization_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<OrganizationBody>, HttpError> {
    authorize(&state, &account, company_id, "write_journals").await?;
    let mut response = OrganizationBody::from(
        company_setup::deactivate_organization(
            &state.pool,
            company_id,
            account.id,
            organization_id,
        )
        .await?,
    );
    let references = numbering::party_references(&state.pool, company_id)
        .await?
        .into_iter()
        .filter_map(|(id, reference)| (id == organization_id).then_some(reference))
        .collect();
    attach_party_id(&mut response, references);
    Ok(Json(response))
}

async fn list_contacts(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, organization_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<ContactList>, HttpError> {
    authorize(&state, &account, company_id, "read_ledger").await?;
    Ok(Json(ContactList {
        contacts: company_setup::contacts(&state.pool, company_id, organization_id)
            .await?
            .into_iter()
            .map(ContactBody::from)
            .collect(),
    }))
}

async fn create_contact(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, organization_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<ContactInput>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<ContactBody>, HttpError> {
    authorize(&state, &account, company_id, "manage_accounting").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    let (contact, reference) = company_setup::create_contact(
        &state.pool,
        company_id,
        account.id,
        &account.token_hash,
        organization_id,
        company_setup::ContactDraft {
            name: &body.name,
            email: &body.email,
            phone: &body.phone,
            job_title: &body.job_title,
            vertical_id: body.vertical_id,
            group_context: body.group_context,
        },
    )
    .await?;
    let mut response = ContactBody::from(contact);
    response.reference_text = reference;
    Ok(Json(response))
}

async fn create_journal(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<JournalInput>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<JournalBody>, HttpError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    scope
        .require_writable(&state.pool, body.vertical_id)
        .await?;
    Ok(Json(JournalBody::from(
        ledger::create_journal(&state.pool, company_id, account.id, &body.into_draft()?).await?,
    )))
}

async fn update_journal(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, journal_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<JournalUpdate>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<JournalBody>, HttpError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(mut body) = body.map_err(|_| HttpError::InvalidRequest)?;
    let current = visible_journal(&state, &scope, journal_id).await?;
    body.vertical_id = body.vertical_id.or(current);
    scope
        .require_writable(&state.pool, body.vertical_id)
        .await?;
    let version = body.version;
    Ok(Json(JournalBody::from(
        ledger::update_journal(
            &state.pool,
            company_id,
            account.id,
            journal_id,
            version,
            &body.into_draft()?,
        )
        .await?,
    )))
}

async fn get_journal(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, journal_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<JournalBody>, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let journal = ledger::journal(&state.pool, company_id, journal_id).await?;
    scope.require_visible(journal.vertical_id)?;
    Ok(Json(JournalBody::from(journal)))
}

async fn cancel_journal(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, journal_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<VersionBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<JournalBody>, HttpError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    visible_journal(&state, &scope, journal_id).await?;
    Ok(Json(JournalBody::from(
        ledger::cancel_journal(
            &state.pool,
            company_id,
            account.id,
            journal_id,
            body.version,
        )
        .await?,
    )))
}

async fn post_journal(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, journal_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<PostBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<JournalBody>, HttpError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    let vertical = visible_journal(&state, &scope, journal_id).await?;
    scope.require_writable(&state.pool, vertical).await?;
    Ok(Json(JournalBody::from(
        ledger::post_journal(
            &state.pool,
            company_id,
            &account.token_hash,
            journal_id,
            body.version,
            &body.idempotency_key,
        )
        .await?,
    )))
}

async fn reverse_journal(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, journal_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<ReverseBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<JournalBody>, HttpError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    visible_journal(&state, &scope, journal_id).await?;
    Ok(Json(JournalBody::from(
        ledger::reverse_journal(
            &state.pool,
            company_id,
            &account.token_hash,
            journal_id,
            &body.idempotency_key,
            &body.accounting_date,
            &body.reason,
        )
        .await?,
    )))
}

async fn authorize(
    state: &ApiState,
    account: &crate::session::Account,
    company_id: Uuid,
    permission: &str,
) -> Result<Scope, HttpError> {
    Ok(access::scope(&state.pool, account.id, company_id, permission).await?)
}

async fn visible_journal(
    state: &ApiState,
    scope: &Scope,
    journal_id: Uuid,
) -> Result<Option<Uuid>, HttpError> {
    let vertical = ledger::journal_vertical(&state.pool, scope.company_id, journal_id).await?;
    scope.require_visible(vertical)?;
    Ok(vertical)
}

impl From<AccessError> for HttpError {
    fn from(error: AccessError) -> Self {
        match error {
            AccessError::NotFound => Self::NotFound,
            AccessError::Unavailable => Self::Unavailable,
            AccessError::InvalidView => Self::Validation {
                code: error.code(),
                message: error.message(),
            },
            _ => Self::Denied {
                code: error.code(),
                message: error.message(),
            },
        }
    }
}

impl From<LedgerError> for HttpError {
    fn from(error: LedgerError) -> Self {
        match error {
            LedgerError::NotFound => Self::NotFound,
            LedgerError::Unavailable => Self::Unavailable,
            LedgerError::Validation(code, message) => Self::Validation { code, message },
            LedgerError::Conflict(code, message) => Self::Conflict { code, message },
            LedgerError::Field {
                conflict,
                code,
                message,
                field,
            } => Self::Field {
                conflict,
                code,
                message,
                field,
            },
        }
    }
}

enum HttpError {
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
    Field {
        conflict: bool,
        code: &'static str,
        message: &'static str,
        field: String,
    },
    Denied {
        code: &'static str,
        message: &'static str,
    },
}

impl axum::response::IntoResponse for HttpError {
    fn into_response(self) -> axum::response::Response {
        let (status, body) = match self {
            Self::InvalidRequest => (
                StatusCode::BAD_REQUEST,
                serde_json::json!({"error": "invalid_request"}),
            ),
            Self::NotFound => (
                StatusCode::NOT_FOUND,
                serde_json::json!({"error": "not_found"}),
            ),
            Self::Unavailable => (
                StatusCode::SERVICE_UNAVAILABLE,
                serde_json::json!({"error": "database_unavailable"}),
            ),
            Self::Validation { code, message } => (
                StatusCode::UNPROCESSABLE_ENTITY,
                serde_json::json!({"error": code, "message": message}),
            ),
            Self::Field {
                conflict,
                code,
                message,
                field,
            } => (
                if conflict {
                    StatusCode::CONFLICT
                } else {
                    StatusCode::UNPROCESSABLE_ENTITY
                },
                serde_json::json!({"error": code, "message": message, "field": field}),
            ),
            Self::Conflict { code, message } => (
                StatusCode::CONFLICT,
                serde_json::json!({"error": code, "message": message}),
            ),
            Self::Denied { code, message } => (
                StatusCode::FORBIDDEN,
                serde_json::json!({"error": code, "message": message}),
            ),
        };
        (status, Json(body)).into_response()
    }
}

#[derive(Serialize)]
struct SettingsBody {
    configured: bool,
    currency_code: String,
    decimal_places: i32,
}

impl From<ledger::Settings> for SettingsBody {
    fn from(settings: ledger::Settings) -> Self {
        Self {
            configured: settings.configured,
            currency_code: settings.currency_code,
            decimal_places: settings.decimal_places,
        }
    }
}

#[derive(Deserialize)]
struct PeriodInput {
    name: String,
    starts_on: String,
    ends_on: String,
}

#[derive(Serialize)]
struct PeriodList {
    periods: Vec<PeriodBody>,
}

#[derive(Serialize)]
struct PeriodBody {
    id: Uuid,
    name: String,
    starts_on: String,
    ends_on: String,
    state: String,
}

impl From<ledger::Period> for PeriodBody {
    fn from(period: ledger::Period) -> Self {
        Self {
            id: period.id,
            name: period.name,
            starts_on: period.starts_on,
            ends_on: period.ends_on,
            state: period.state,
        }
    }
}

#[derive(Deserialize)]
struct AccountInput {
    code: String,
    name: String,
    account_type: String,
    reporting_category: String,
}

#[derive(Deserialize)]
struct AccountUpdate {
    name: String,
    active: bool,
}

#[derive(Serialize)]
struct AccountList {
    accounts: Vec<AccountBody>,
}

#[derive(Serialize)]
struct AccountBody {
    id: Uuid,
    code: String,
    name: String,
    account_type: String,
    reporting_category: String,
    active: bool,
    is_cash_equivalent: bool,
    #[serde(default)]
    archived: bool,
}

impl From<ledger::Account> for AccountBody {
    fn from(account: ledger::Account) -> Self {
        Self {
            id: account.id,
            code: account.code,
            name: account.name,
            account_type: account.account_type,
            reporting_category: account.reporting_category,
            active: account.active,
            is_cash_equivalent: account.cash_equivalent,
            archived: account.archived,
        }
    }
}

#[derive(Deserialize)]
struct RangeQuery {
    from: Option<String>,
    to: Option<String>,
    account_id: Option<Uuid>,
    vertical: Option<String>,
}

#[derive(Deserialize)]
struct AsOfQuery {
    to: Option<String>,
    vertical: Option<String>,
}

macro_rules! scoped_report {
    ($body:ty, $report:ty) => {
        impl $body {
            fn new(report: $report, scope: ReportScope) -> Self {
                let mut body = Self::from(report);
                body.scope = Some(scope);
                body
            }
        }
    };
}

scoped_report!(DayBookBody, reports::DayBook);
scoped_report!(GeneralLedgerBody, reports::GeneralLedger);
scoped_report!(TrialBalanceBody, reports::TrialBalance);

#[derive(Serialize)]
struct DayBookBody {
    scope: Option<ReportScope>,
    from: String,
    to: String,
    basis: String,
    debit_total: String,
    credit_total: String,
    journals: Vec<DayBookJournalBody>,
}

#[derive(Serialize)]
struct DayBookJournalBody {
    id: Uuid,
    posted_number: i64,
    accounting_date: String,
    description: String,
    reference: Option<String>,
    party_name: String,
    lines: Vec<DayBookLineBody>,
}

#[derive(Serialize)]
struct DayBookLineBody {
    line_number: i32,
    account_code: String,
    account_name: String,
    description: String,
    debit: String,
    credit: String,
}

impl From<reports::DayBook> for DayBookBody {
    fn from(report: reports::DayBook) -> Self {
        Self {
            scope: None,
            from: report.from,
            to: report.to,
            basis: report.basis.to_owned(),
            debit_total: report.debit_total,
            credit_total: report.credit_total,
            journals: report
                .journals
                .into_iter()
                .map(|journal| DayBookJournalBody {
                    id: journal.id,
                    posted_number: journal.posted_number,
                    accounting_date: journal.accounting_date,
                    description: journal.description,
                    reference: journal.reference,
                    party_name: journal.party_name,
                    lines: journal
                        .lines
                        .into_iter()
                        .map(|line| DayBookLineBody {
                            line_number: line.line_number,
                            account_code: line.account_code,
                            account_name: line.account_name,
                            description: line.description,
                            debit: line.debit,
                            credit: line.credit,
                        })
                        .collect(),
                })
                .collect(),
        }
    }
}

#[derive(Serialize)]
struct GeneralLedgerBody {
    scope: Option<ReportScope>,
    from: String,
    to: String,
    basis: String,
    opening_total: String,
    movement_debit_total: String,
    movement_credit_total: String,
    closing_total: String,
    accounts: Vec<LedgerAccountBody>,
}

#[derive(Serialize)]
struct LedgerAccountBody {
    account_id: Uuid,
    code: String,
    name: String,
    account_type: String,
    opening: String,
    movement_debit: String,
    movement_credit: String,
    closing: String,
    lines: Vec<LedgerLineBody>,
}

#[derive(Serialize)]
struct LedgerLineBody {
    journal_id: Uuid,
    posted_number: i64,
    accounting_date: String,
    journal_description: String,
    line_number: i32,
    description: String,
    debit: String,
    credit: String,
    party_name: String,
}

impl From<reports::GeneralLedger> for GeneralLedgerBody {
    fn from(report: reports::GeneralLedger) -> Self {
        Self {
            scope: None,
            from: report.from,
            to: report.to,
            basis: report.basis.to_owned(),
            opening_total: report.opening_total,
            movement_debit_total: report.movement_debit_total,
            movement_credit_total: report.movement_credit_total,
            closing_total: report.closing_total,
            accounts: report
                .accounts
                .into_iter()
                .map(|account| LedgerAccountBody {
                    account_id: account.account_id,
                    code: account.code,
                    name: account.name,
                    account_type: account.account_type,
                    opening: account.opening,
                    movement_debit: account.movement_debit,
                    movement_credit: account.movement_credit,
                    closing: account.closing,
                    lines: account
                        .lines
                        .into_iter()
                        .map(|line| LedgerLineBody {
                            journal_id: line.journal_id,
                            posted_number: line.posted_number,
                            accounting_date: line.accounting_date,
                            journal_description: line.journal_description,
                            line_number: line.line_number,
                            description: line.description,
                            debit: line.debit,
                            credit: line.credit,
                            party_name: line.party_name,
                        })
                        .collect(),
                })
                .collect(),
        }
    }
}

#[derive(Serialize)]
struct TrialBalanceBody {
    scope: Option<ReportScope>,
    to: String,
    basis: String,
    debit_total: String,
    credit_total: String,
    accounts: Vec<TrialBalanceRowBody>,
}

#[derive(Serialize)]
struct TrialBalanceRowBody {
    account_id: Uuid,
    code: String,
    name: String,
    account_type: String,
    debit: String,
    credit: String,
}

impl From<reports::TrialBalance> for TrialBalanceBody {
    fn from(report: reports::TrialBalance) -> Self {
        Self {
            scope: None,
            to: report.to,
            basis: report.basis.to_owned(),
            debit_total: report.debit_total,
            credit_total: report.credit_total,
            accounts: report
                .accounts
                .into_iter()
                .map(|account| TrialBalanceRowBody {
                    account_id: account.account_id,
                    code: account.code,
                    name: account.name,
                    account_type: account.account_type,
                    debit: account.debit,
                    credit: account.credit,
                })
                .collect(),
        }
    }
}

#[derive(Deserialize)]
struct AuditQuery {
    from: Option<String>,
    to: Option<String>,
    category: Option<String>,
    actor: Option<String>,
    search: Option<String>,
    vertical: Option<String>,
    cursor: Option<String>,
    limit: Option<i64>,
}

impl AuditQuery {
    fn into_filter(self, limit: i64) -> audit::Filter {
        audit::Filter {
            from: self.from,
            to: self.to,
            category: self.category,
            actor: self.actor,
            search: self.search,
            vertical: self.vertical,
            cursor: self.cursor,
            limit,
        }
    }
}

#[derive(Deserialize)]
struct JournalQuery {
    state: Option<String>,
    from: Option<String>,
    to: Option<String>,
    cursor: Option<String>,
    limit: Option<i64>,
    vertical: Option<String>,
}

#[derive(Serialize)]
struct JournalPage {
    journals: Vec<JournalSummaryBody>,
    next_cursor: Option<String>,
}

#[derive(Serialize)]
struct JournalSummaryBody {
    id: Uuid,
    vertical_id: Option<Uuid>,
    accounting_date: Option<String>,
    description: String,
    state: String,
    posted_number: Option<i64>,
    business_reference: Option<String>,
}

impl From<ledger::JournalSummary> for JournalSummaryBody {
    fn from(journal: ledger::JournalSummary) -> Self {
        Self {
            id: journal.id,
            vertical_id: journal.vertical_id,
            accounting_date: journal.accounting_date,
            description: journal.description,
            state: journal.state,
            posted_number: journal.posted_number,
            business_reference: journal.business_reference,
        }
    }
}

#[derive(Deserialize)]
struct JournalInput {
    vertical_id: Option<Uuid>,
    #[serde(default)]
    group_numbering: bool,
    accounting_date: Option<String>,
    description: String,
    reference: Option<String>,
    lines: Vec<LineInput>,
}

#[derive(Deserialize)]
struct JournalUpdate {
    version: i64,
    vertical_id: Option<Uuid>,
    #[serde(default)]
    group_numbering: bool,
    accounting_date: Option<String>,
    description: String,
    reference: Option<String>,
    lines: Vec<LineInput>,
}

#[derive(Deserialize)]
struct LineInput {
    account_id: Uuid,
    description: String,
    debit: String,
    credit: String,
}

impl JournalInput {
    fn into_draft(self) -> Result<ledger::JournalDraft, HttpError> {
        draft(
            self.vertical_id,
            self.group_numbering,
            self.accounting_date,
            self.description,
            self.reference,
            self.lines,
        )
    }
}

impl JournalUpdate {
    fn into_draft(self) -> Result<ledger::JournalDraft, HttpError> {
        draft(
            self.vertical_id,
            self.group_numbering,
            self.accounting_date,
            self.description,
            self.reference,
            self.lines,
        )
    }
}

fn draft(
    vertical_id: Option<Uuid>,
    group_numbering: bool,
    accounting_date: Option<String>,
    description: String,
    reference: Option<String>,
    lines: Vec<LineInput>,
) -> Result<ledger::JournalDraft, HttpError> {
    Ok(ledger::JournalDraft {
        vertical_id,
        group_numbering,
        accounting_date,
        description,
        reference,
        lines: lines
            .into_iter()
            .map(|line| ledger::JournalLineInput {
                account_id: line.account_id,
                description: line.description,
                debit: line.debit,
                credit: line.credit,
            })
            .collect(),
    })
}

#[derive(Serialize)]
struct JournalBody {
    id: Uuid,
    vertical_id: Option<Uuid>,
    vertical_code: Option<String>,
    vertical_name: Option<String>,
    accounting_date: Option<String>,
    description: String,
    reference: Option<String>,
    state: String,
    version: i64,
    posted_number: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    business_reference: Option<String>,
    reversal_of_journal_id: Option<Uuid>,
    reversed_by_journal_id: Option<Uuid>,
    reversal_reason: Option<String>,
    debit_total: String,
    credit_total: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    settlement_document_kind: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    settlement_document_id: Option<Uuid>,
    lines: Vec<LineBody>,
}

#[derive(Serialize)]
struct LineBody {
    id: Uuid,
    account_id: Uuid,
    account_code: String,
    account_name: String,
    account_active: bool,
    description: String,
    debit: String,
    credit: String,
}

impl From<ledger::Journal> for JournalBody {
    fn from(journal: ledger::Journal) -> Self {
        Self {
            id: journal.id,
            vertical_id: journal.vertical_id,
            vertical_code: journal.vertical_code,
            vertical_name: journal.vertical_name,
            accounting_date: journal.accounting_date,
            description: journal.description,
            reference: journal.reference,
            state: journal.state,
            version: journal.version,
            posted_number: journal.posted_number,
            business_reference: journal.business_reference,
            reversal_of_journal_id: journal.reversal_of_journal_id,
            reversed_by_journal_id: journal.reversed_by_journal_id,
            reversal_reason: journal.reversal_reason,
            debit_total: journal.debit_total,
            credit_total: journal.credit_total,
            settlement_document_kind: journal.settlement_document_kind,
            settlement_document_id: journal.settlement_document_id,
            lines: journal
                .lines
                .into_iter()
                .map(|line| LineBody {
                    id: line.id,
                    account_id: line.account_id,
                    account_code: line.account_code,
                    account_name: line.account_name,
                    account_active: line.account_active,
                    description: line.description,
                    debit: line.debit,
                    credit: line.credit,
                })
                .collect(),
        }
    }
}

#[derive(Deserialize)]
struct VersionBody {
    version: i64,
}

#[derive(Deserialize)]
struct PostBody {
    version: i64,
    idempotency_key: String,
}

#[derive(Deserialize)]
struct ReverseBody {
    idempotency_key: String,
    accounting_date: String,
    reason: String,
}

#[derive(Serialize)]
struct ProfileBody {
    legal_name: String,
    address: String,
    tax_identifier: String,
    phone: String,
    email: String,
}

impl From<company_setup::Profile> for ProfileBody {
    fn from(profile: company_setup::Profile) -> Self {
        Self {
            legal_name: profile.legal_name,
            address: profile.address,
            tax_identifier: profile.tax_identifier,
            phone: profile.phone,
            email: profile.email,
        }
    }
}

#[derive(Deserialize)]
struct ProfileInput {
    legal_name: String,
    address: String,
    tax_identifier: String,
    phone: String,
    email: String,
}

#[derive(Serialize)]
struct ControlAccountList {
    control_accounts: Vec<ControlAccountBody>,
}

#[derive(Serialize)]
struct ControlAccountBody {
    role: String,
    account_id: Uuid,
    code: String,
    name: String,
}

impl From<company_setup::ControlAccount> for ControlAccountBody {
    fn from(account: company_setup::ControlAccount) -> Self {
        Self {
            role: account.role,
            account_id: account.account_id,
            code: account.code,
            name: account.name,
        }
    }
}

#[derive(Deserialize)]
struct ControlAccountInput {
    role: String,
    account_id: Uuid,
}

#[derive(Serialize)]
struct SequenceList {
    sequences: Vec<SequenceBody>,
}

#[derive(Serialize)]
struct SequenceBody {
    document_kind: String,
    prefix: String,
    next_number: i64,
}

impl From<company_setup::DocumentSequence> for SequenceBody {
    fn from(sequence: company_setup::DocumentSequence) -> Self {
        Self {
            document_kind: sequence.document_kind,
            prefix: sequence.prefix,
            next_number: sequence.next_number,
        }
    }
}

#[derive(Deserialize)]
struct SequenceInput {
    document_kind: String,
    prefix: String,
    next_number: i64,
}

#[derive(Deserialize)]
struct OpeningInput {
    vertical_id: Option<Uuid>,
    account_id: Uuid,
    accounting_date: String,
    debit: String,
    credit: String,
    idempotency_key: String,
}

#[derive(Deserialize)]
struct OrganizationQuery {
    q: Option<String>,
    role: Option<String>,
    cursor: Option<String>,
    limit: Option<i64>,
    archived: Option<bool>,
}

#[derive(Deserialize)]
struct BalanceQuery {
    as_of: String,
    #[serde(default)]
    ids: String,
    vertical: Option<String>,
}

#[derive(Serialize)]
struct OrganizationList {
    organizations: Vec<OrganizationBody>,
    total: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    next_cursor: Option<String>,
}

#[derive(Serialize)]
struct AddressBody {
    building: String,
    street: String,
    block: String,
    city: String,
    country: String,
    postal_code: String,
}

impl From<company_setup::PartyAddress> for AddressBody {
    fn from(address: company_setup::PartyAddress) -> Self {
        Self {
            building: address.building,
            street: address.street,
            block: address.block,
            city: address.city,
            country: address.country,
            postal_code: address.postal_code,
        }
    }
}

#[derive(Serialize)]
struct OrganizationBody {
    id: Uuid,
    name: String,
    is_customer: bool,
    is_supplier: bool,
    billing_address: String,
    billing: AddressBody,
    shipping_same_as_billing: bool,
    shipping: AddressBody,
    tax_identifier: String,
    phone: String,
    email: String,
    #[serde(default)]
    website: String,
    #[serde(default)]
    social_media: String,
    active: bool,
    #[serde(default)]
    archived: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    credit_limit: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    party_id: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    references: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    ownership_notice: Option<String>,
}

impl From<company_setup::Organization> for OrganizationBody {
    fn from(organization: company_setup::Organization) -> Self {
        Self {
            id: organization.id,
            name: organization.name,
            is_customer: organization.is_customer,
            is_supplier: organization.is_supplier,
            billing_address: organization.billing_address,
            billing: AddressBody::from(organization.billing),
            shipping_same_as_billing: organization.shipping_same_as_billing,
            shipping: AddressBody::from(organization.shipping),
            tax_identifier: organization.tax_identifier,
            phone: organization.phone,
            email: organization.email,
            website: organization.website,
            social_media: organization.social_media,
            active: organization.active,
            archived: organization.archived,
            credit_limit: organization.credit_limit,
            party_id: None,
            references: Vec::new(),
            ownership_notice: None,
        }
    }
}

#[derive(Deserialize)]
struct AddressInput {
    #[serde(default)]
    building: String,
    #[serde(default)]
    street: String,
    #[serde(default)]
    block: String,
    #[serde(default)]
    city: String,
    #[serde(default)]
    country: String,
    #[serde(default)]
    postal_code: String,
}

impl AddressInput {
    fn draft(&self) -> company_setup::AddressDraft {
        company_setup::AddressDraft {
            building: self.building.clone(),
            street: self.street.clone(),
            block: self.block.clone(),
            city: self.city.clone(),
            country: self.country.clone(),
            postal_code: self.postal_code.clone(),
        }
    }
}

#[derive(Deserialize)]
struct OrganizationInputBody {
    name: String,
    is_customer: bool,
    is_supplier: bool,
    #[serde(default)]
    billing_address: String,
    #[serde(default)]
    billing: Option<AddressInput>,
    #[serde(default)]
    shipping_same_as_billing: Option<bool>,
    #[serde(default)]
    shipping: Option<AddressInput>,
    tax_identifier: String,
    phone: String,
    email: String,
    #[serde(default)]
    website: String,
    #[serde(default)]
    social_media: String,
    #[serde(default)]
    credit_limit: Option<String>,
    #[serde(default)]
    vertical_id: Option<Uuid>,
    #[serde(default)]
    group_context: bool,
    #[serde(default)]
    vertical_code: Option<String>,
    #[serde(default)]
    idempotency_key: Option<String>,
    #[serde(default)]
    duplicate_confirmed: bool,
    #[serde(default)]
    owning_registration_id: Option<Uuid>,
    #[serde(default)]
    source_system: String,
    #[serde(default)]
    external_id: String,
}

impl OrganizationInputBody {
    fn as_input(&self) -> OrganizationInput<'_> {
        OrganizationInput {
            name: &self.name,
            is_customer: self.is_customer,
            is_supplier: self.is_supplier,
            billing_address: &self.billing_address,
            billing: self.billing.as_ref().map(AddressInput::draft),
            shipping_same_as_billing: self.shipping_same_as_billing,
            shipping: self.shipping.as_ref().map(AddressInput::draft),
            tax_identifier: &self.tax_identifier,
            phone: &self.phone,
            email: &self.email,
            website: &self.website,
            social_media: &self.social_media,
            credit_limit: self.credit_limit.as_deref(),
            vertical_id: self.vertical_id,
            group_context: self.group_context,
            vertical_code: self.vertical_code.clone(),
            idempotency_key: self.idempotency_key.as_deref(),
            duplicate_confirmed: self.duplicate_confirmed,
            owning_registration_id: self.owning_registration_id,
            source_system: &self.source_system,
            external_id: &self.external_id,
        }
    }
}

#[derive(Deserialize)]
struct OrganizationUpdate {
    #[serde(flatten)]
    party: OrganizationInputBody,
    active: bool,
}

#[derive(Serialize)]
struct ContactList {
    contacts: Vec<ContactBody>,
}

#[derive(Serialize)]
struct ContactBody {
    id: Uuid,
    organization_id: Uuid,
    name: String,
    email: String,
    phone: String,
    job_title: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    reference_text: Option<String>,
}

impl From<company_setup::Contact> for ContactBody {
    fn from(contact: company_setup::Contact) -> Self {
        Self {
            id: contact.id,
            organization_id: contact.organization_id,
            name: contact.name,
            email: contact.email,
            phone: contact.phone,
            job_title: contact.job_title,
            reference_text: None,
        }
    }
}

#[derive(Deserialize)]
struct ContactInput {
    name: String,
    #[serde(default)]
    email: String,
    #[serde(default)]
    phone: String,
    #[serde(default)]
    job_title: String,
    #[serde(default)]
    vertical_id: Option<Uuid>,
    #[serde(default)]
    group_context: bool,
}

#[derive(Deserialize)]
struct ReferenceSeriesInput {
    vertical_id: Option<Uuid>,
    #[serde(default)]
    group_context: bool,
    document_type: String,
    next_number: i64,
    reason: String,
}

#[derive(Deserialize)]
struct ReferenceBindingInput {
    vertical_id: Uuid,
    official_code: String,
}
