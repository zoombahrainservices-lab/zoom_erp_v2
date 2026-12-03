use axum::body::Body;
use axum::extract::{Path, Query, State};
use axum::http::{HeaderValue, StatusCode, header};
use axum::response::IntoResponse;
use axum::routing::{get, post};
use axum::{Json, Router};
use serde::Deserialize;
use serde_json::{Value, json};
use uuid::Uuid;

use crate::access::{Scope, View};
use crate::banking::{self, AmountMode, ColumnMap};
use crate::extract::CurrentAccount;
use crate::ledger::LedgerError;
use crate::state::ApiState;

pub fn routes() -> Router<ApiState> {
    Router::new()
        .route(
            "/companies/{company_id}/bank-accounts",
            get(list_accounts).post(save_account),
        )
        .route(
            "/companies/{company_id}/bank-accounts/{account_id}",
            get(get_account),
        )
        .route(
            "/companies/{company_id}/bank-accounts/{account_id}/deactivate",
            post(deactivate_account),
        )
        .route(
            "/companies/{company_id}/bank-accounts/{account_id}/book",
            get(bank_book),
        )
        .route(
            "/companies/{company_id}/bank-accounts/{account_id}/statement-lines",
            get(statement_lines),
        )
        .route(
            "/companies/{company_id}/banking/eligible-accounts",
            get(eligible_accounts),
        )
        .route(
            "/companies/{company_id}/bank-transfers",
            get(list_transfers).post(post_transfer),
        )
        .route(
            "/companies/{company_id}/bank-transfers/draft",
            post(save_draft),
        )
        .route(
            "/companies/{company_id}/bank-transfers/{transfer_id}/post",
            post(post_saved),
        )
        .route(
            "/companies/{company_id}/bank-transfers/{transfer_id}/clear",
            post(clear_transfer),
        )
        .route(
            "/companies/{company_id}/bank-transfers/{transfer_id}/reverse",
            post(reverse_transfer),
        )
        .route(
            "/companies/{company_id}/banking/transfers-in-transit",
            get(transfers_in_transit),
        )
        .route("/companies/{company_id}/bank-charges", post(post_charge))
        .route("/companies/{company_id}/bank-interest", post(post_interest))
        .route(
            "/companies/{company_id}/bank-statements/preview",
            post(preview_statement),
        )
        .route(
            "/companies/{company_id}/bank-statements",
            post(import_statement),
        )
        .route(
            "/companies/{company_id}/bank-statement-lines/{line_id}/review",
            post(review_line),
        )
        .route(
            "/companies/{company_id}/bank-reconciliations",
            post(save_reconciliation),
        )
        .route(
            "/companies/{company_id}/bank-reconciliations/{session_id}",
            get(get_reconciliation),
        )
        .route(
            "/companies/{company_id}/bank-reconciliations/{session_id}/matches",
            post(match_lines),
        )
        .route(
            "/companies/{company_id}/bank-matches/{match_id}/remove",
            post(remove_match),
        )
        .route(
            "/companies/{company_id}/bank-reconciliations/{session_id}/finalize",
            post(finalize),
        )
        .route(
            "/companies/{company_id}/bank-reconciliations/{session_id}/reopen",
            post(reopen),
        )
        .route(
            "/companies/{company_id}/cheques",
            get(list_cheques).post(save_cheque),
        )
        .route(
            "/companies/{company_id}/cheques/{cheque_id}/status",
            post(cheque_status),
        )
        .route(
            "/companies/{company_id}/banking/operations/{action}/{key}",
            get(operation),
        )
        .route(
            "/companies/{company_id}/banking/reports/{report}",
            get(report),
        )
}

async fn authorize(
    state: &ApiState,
    account: &crate::session::Account,
    company_id: Uuid,
    permission: &str,
) -> Result<Scope, HttpError> {
    Ok(crate::access::scope(&state.pool, account.id, company_id, permission).await?)
}

#[derive(Deserialize)]
struct AsOfQuery {
    as_of: Option<String>,
    #[serde(default)]
    reveal: bool,
}

async fn list_accounts(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<AsOfQuery>,
) -> Result<Json<Value>, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let as_of = as_of(&state, &query.as_of).await?;
    let rows = banking::list_accounts(
        &state.pool,
        company_id,
        &as_of,
        query.reveal && scope.all_verticals,
    )
    .await?;
    Ok(Json(json!({
        "accounts": rows,
        "complete": scope.all_verticals,
        "note": if scope.all_verticals {
            "Bank registers for the whole company."
        } else {
            "Account names are visible. Statement totals and a complete reconciliation need every vertical."
        }
    })))
}

async fn get_account(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, account_id)): Path<(Uuid, Uuid)>,
    Query(query): Query<AsOfQuery>,
) -> Result<Json<banking::BankAccount>, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    banking::require_company_wide(&scope).await?;
    let as_of = as_of(&state, &query.as_of).await?;
    Ok(Json(
        banking::get_account(&state.pool, company_id, account_id, &as_of).await?,
    ))
}

#[derive(Deserialize)]
struct SaveAccountBody {
    id: Option<Uuid>,
    display_name: String,
    bank_name: String,
    account_holder: String,
    account_number: String,
    iban: Option<String>,
    ledger_account_id: Uuid,
    notes: Option<String>,
}

async fn save_account(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Json(body): Json<SaveAccountBody>,
) -> Result<Json<banking::BankAccount>, HttpError> {
    authorize(&state, &account, company_id, "manage_accounting").await?;
    Ok(Json(
        banking::save_account(
            &state.pool,
            company_id,
            &account.token_hash,
            body.id,
            &body.display_name,
            &body.bank_name,
            &body.account_holder,
            &body.account_number,
            body.iban.as_deref(),
            body.ledger_account_id,
            body.notes.as_deref(),
        )
        .await?,
    ))
}

async fn deactivate_account(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, account_id)): Path<(Uuid, Uuid)>,
) -> Result<StatusCode, HttpError> {
    authorize(&state, &account, company_id, "manage_accounting").await?;
    banking::deactivate_account(&state.pool, company_id, &account.token_hash, account_id).await?;
    Ok(StatusCode::NO_CONTENT)
}

#[derive(Deserialize)]
struct TransferBody {
    idempotency_key: String,
    mode: String,
    source_bank_account_id: Option<Uuid>,
    destination_bank_account_id: Option<Uuid>,
    source_ledger_account_id: Uuid,
    destination_ledger_account_id: Uuid,
    amount: String,
    accounting_date: String,
    reference: Option<String>,
    notes: Option<String>,
    #[serde(default = "confirmed_transfer")]
    confirm_new: bool,
}

fn confirmed_transfer() -> bool {
    true
}

async fn eligible_accounts(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<Value>, HttpError> {
    authorize(&state, &account, company_id, "read_ledger").await?;
    Ok(Json(json!({
        "accounts": banking::eligible_accounts(&state.pool, company_id).await?
    })))
}

async fn statement_lines(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, account_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<Value>, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    banking::require_company_wide(&scope).await?;
    Ok(Json(json!({
        "lines": banking::statement_lines(&state.pool, company_id, account_id).await?,
        "complete": true,
        "note": "Imported statement rows only. Import does not post a journal."
    })))
}

async fn post_transfer(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Json(body): Json<TransferBody>,
) -> Result<Json<banking::Transfer>, HttpError> {
    authorize(&state, &account, company_id, "write_journals").await?;
    if !body.confirm_new
        && banking::open_transfer_exists(
            &state.pool,
            company_id,
            body.source_bank_account_id,
            body.destination_bank_account_id,
            &body.amount,
        )
        .await?
    {
        return Err(LedgerError::Conflict(
            "transfer_candidate",
            "An open transfer already has this amount on one of these accounts. Match that transfer, or confirm this is a separate movement.",
        )
        .into());
    }
    let fingerprint = transfer_fingerprint(&body);
    Ok(Json(
        banking::post_transfer(
            &state.pool,
            company_id,
            &account.token_hash,
            &body.idempotency_key,
            &fingerprint,
            &body.mode,
            body.source_bank_account_id,
            body.destination_bank_account_id,
            body.source_ledger_account_id,
            body.destination_ledger_account_id,
            &body.amount,
            &body.accounting_date,
            body.reference.as_deref(),
            body.notes.as_deref(),
        )
        .await?,
    ))
}

async fn save_draft(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Json(body): Json<TransferBody>,
) -> Result<Json<banking::Transfer>, HttpError> {
    authorize(&state, &account, company_id, "write_journals").await?;
    let fingerprint = transfer_fingerprint(&body);
    Ok(Json(
        banking::save_draft(
            &state.pool,
            company_id,
            &account.token_hash,
            &body.idempotency_key,
            &fingerprint,
            &body.mode,
            body.source_bank_account_id,
            body.destination_bank_account_id,
            body.source_ledger_account_id,
            body.destination_ledger_account_id,
            &body.amount,
            &body.accounting_date,
            body.reference.as_deref(),
            body.notes.as_deref(),
        )
        .await?,
    ))
}

#[derive(Deserialize)]
struct PostSavedBody {
    idempotency_key: String,
    mode: String,
    source_bank_account_id: Option<Uuid>,
    destination_bank_account_id: Option<Uuid>,
    source_ledger_account_id: Uuid,
    destination_ledger_account_id: Uuid,
    amount: String,
    accounting_date: String,
    reference: Option<String>,
    notes: Option<String>,
}

async fn post_saved(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, transfer_id)): Path<(Uuid, Uuid)>,
    Json(body): Json<PostSavedBody>,
) -> Result<Json<banking::Transfer>, HttpError> {
    authorize(&state, &account, company_id, "write_journals").await?;
    let fingerprint = format!(
        "{transfer_id}|{}|{}|{}|{}",
        body.mode,
        body.amount,
        body.accounting_date,
        body.reference.as_deref().unwrap_or("")
    );
    Ok(Json(
        banking::post_saved(
            &state.pool,
            company_id,
            &account.token_hash,
            &body.idempotency_key,
            &fingerprint,
            transfer_id,
            &body.mode,
            body.source_bank_account_id,
            body.destination_bank_account_id,
            body.source_ledger_account_id,
            body.destination_ledger_account_id,
            &body.amount,
            &body.accounting_date,
            body.reference.as_deref(),
            body.notes.as_deref(),
        )
        .await?,
    ))
}

fn transfer_fingerprint(body: &TransferBody) -> String {
    format!(
        "{}|{}|{}|{}|{}|{}|{}|{}",
        body.mode,
        body.source_bank_account_id.unwrap_or(Uuid::nil()),
        body.destination_bank_account_id.unwrap_or(Uuid::nil()),
        body.source_ledger_account_id,
        body.destination_ledger_account_id,
        body.amount,
        body.accounting_date,
        body.reference.as_deref().unwrap_or("")
    )
}

async fn list_transfers(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<Value>, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    banking::require_company_wide(&scope).await?;
    Ok(Json(json!({
        "transfers": banking::list_transfers(&state.pool, company_id, false).await?,
        "complete": true
    })))
}

async fn transfers_in_transit(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<Value>, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    banking::require_company_wide(&scope).await?;
    Ok(Json(json!({
        "transfers": banking::list_transfers(&state.pool, company_id, true).await?,
        "label": "Unresolved transfers in transit. Each side is matched separately when it appears on a statement."
    })))
}

#[derive(Deserialize)]
struct ClearBody {
    idempotency_key: String,
    clearance_date: String,
}

async fn clear_transfer(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, transfer_id)): Path<(Uuid, Uuid)>,
    Json(body): Json<ClearBody>,
) -> Result<Json<banking::Transfer>, HttpError> {
    authorize(&state, &account, company_id, "write_journals").await?;
    let fingerprint = format!("{transfer_id}|{}", body.clearance_date);
    Ok(Json(
        banking::clear_transfer(
            &state.pool,
            company_id,
            &account.token_hash,
            &body.idempotency_key,
            &fingerprint,
            transfer_id,
            &body.clearance_date,
        )
        .await?,
    ))
}

#[derive(Deserialize)]
struct ReverseBody {
    idempotency_key: String,
    reversal_date: String,
    reason: String,
}

async fn reverse_transfer(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, transfer_id)): Path<(Uuid, Uuid)>,
    Json(body): Json<ReverseBody>,
) -> Result<Json<banking::Transfer>, HttpError> {
    authorize(&state, &account, company_id, "write_journals").await?;
    let fingerprint = format!("{transfer_id}|{}|{}", body.reversal_date, body.reason);
    Ok(Json(
        banking::reverse_transfer(
            &state.pool,
            company_id,
            &account.token_hash,
            &body.idempotency_key,
            &fingerprint,
            transfer_id,
            &body.reversal_date,
            &body.reason,
        )
        .await?,
    ))
}

#[derive(Deserialize)]
struct AdjustmentBody {
    idempotency_key: String,
    bank_account_id: Uuid,
    amount: String,
    accounting_date: String,
    notes: Option<String>,
}

async fn post_charge(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Json(body): Json<AdjustmentBody>,
) -> Result<Json<Value>, HttpError> {
    adjustment(&state, &account, company_id, "charge", body).await
}

async fn post_interest(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Json(body): Json<AdjustmentBody>,
) -> Result<Json<Value>, HttpError> {
    adjustment(&state, &account, company_id, "interest", body).await
}

async fn adjustment(
    state: &ApiState,
    account: &crate::session::Account,
    company_id: Uuid,
    kind: &str,
    body: AdjustmentBody,
) -> Result<Json<Value>, HttpError> {
    authorize(state, account, company_id, "write_journals").await?;
    let fingerprint = format!(
        "{kind}|{}|{}|{}",
        body.bank_account_id, body.amount, body.accounting_date
    );
    let id = banking::post_adjustment(
        &state.pool,
        company_id,
        &account.token_hash,
        kind,
        &body.idempotency_key,
        &fingerprint,
        body.bank_account_id,
        &body.amount,
        &body.accounting_date,
        body.notes.as_deref(),
    )
    .await?;
    Ok(Json(json!({ "id": id, "kind": kind })))
}

#[derive(Deserialize)]
struct StatementBody {
    idempotency_key: Option<String>,
    bank_account_id: Uuid,
    file_name: String,
    csv: String,
    date_format: String,
    amount_mode: String,
    debit_meaning: String,
    columns: ColumnsBody,
}

#[derive(Deserialize)]
struct ColumnsBody {
    booking_date: String,
    value_date: Option<String>,
    description: String,
    bank_reference: Option<String>,
    amount: Option<String>,
    debit: Option<String>,
    credit: Option<String>,
    balance: Option<String>,
}

async fn preview_statement(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Json(body): Json<StatementBody>,
) -> Result<Json<banking::StatementPreview>, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    banking::require_company_wide(&scope).await?;
    let mut preview = build_preview(&body)?;
    preview.duplicate_file = banking::duplicate_file(
        &state.pool,
        company_id,
        body.bank_account_id,
        &preview.file_sha256,
    )
    .await?;
    Ok(Json(preview))
}

async fn import_statement(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Json(body): Json<StatementBody>,
) -> Result<Json<Value>, HttpError> {
    authorize(&state, &account, company_id, "write_journals").await?;
    let key = body
        .idempotency_key
        .clone()
        .ok_or(HttpError::InvalidRequest)?;
    let preview = build_preview(&body)?;
    let fingerprint = format!("{}|{}", body.bank_account_id, preview.file_sha256);
    let metadata = json!({
        "date_format": body.date_format,
        "amount_mode": body.amount_mode,
        "debit_meaning": body.debit_meaning,
        "file_name": body.file_name,
    });
    let id = banking::import_statement(
        &state.pool,
        company_id,
        &account.token_hash,
        &key,
        &fingerprint,
        body.bank_account_id,
        &body.file_name,
        &preview.file_sha256,
        metadata,
        &preview.rows,
    )
    .await?;
    let summary = banking::import_summary(&state.pool, company_id, id).await?;
    Ok(Json(json!({
        "import_id": summary.import_id,
        "accepted": summary.accepted,
        "rejected": summary.rejected,
        "suspected": summary.suspected,
        "rows": preview.rows
    })))
}

fn build_preview(body: &StatementBody) -> Result<banking::StatementPreview, HttpError> {
    let date_format = banking::parse_date_format(&body.date_format)?;
    let amount_mode = banking::parse_amount_mode(&body.amount_mode)?;
    let debit_meaning = banking::parse_debit_meaning(&body.debit_meaning)?;
    validate_columns(amount_mode, &body.columns)?;
    Ok(banking::preview_csv(
        body.csv.as_bytes(),
        date_format,
        amount_mode,
        debit_meaning,
        &columns_from(body),
    )?)
}

fn columns_from(body: &StatementBody) -> ColumnMap {
    ColumnMap {
        booking_date: body.columns.booking_date.clone(),
        value_date: body.columns.value_date.clone(),
        description: body.columns.description.clone(),
        bank_reference: body.columns.bank_reference.clone(),
        amount: body.columns.amount.clone(),
        debit: body.columns.debit.clone(),
        credit: body.columns.credit.clone(),
        balance: body.columns.balance.clone(),
    }
}

fn validate_columns(mode: AmountMode, columns: &ColumnsBody) -> Result<(), LedgerError> {
    match mode {
        AmountMode::Signed if columns.amount.as_deref().unwrap_or("").is_empty() => Err(
            LedgerError::Validation("column_mapping", "Map the signed amount column."),
        ),
        AmountMode::DebitCredit
            if columns.debit.as_deref().unwrap_or("").is_empty()
                || columns.credit.as_deref().unwrap_or("").is_empty() =>
        {
            Err(LedgerError::Validation(
                "column_mapping",
                "Map both the debit and credit columns.",
            ))
        }
        _ => Ok(()),
    }
}

#[derive(Deserialize)]
struct ReviewBody {
    decision: String,
    note: String,
}

async fn review_line(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, line_id)): Path<(Uuid, Uuid)>,
    Json(body): Json<ReviewBody>,
) -> Result<StatusCode, HttpError> {
    authorize(&state, &account, company_id, "write_journals").await?;
    banking::review_line(
        &state.pool,
        company_id,
        &account.token_hash,
        line_id,
        &body.decision,
        &body.note,
    )
    .await?;
    Ok(StatusCode::NO_CONTENT)
}

#[derive(Deserialize)]
struct ReconciliationBody {
    id: Option<Uuid>,
    bank_account_id: Uuid,
    period_start: String,
    period_end: String,
    opening_balance: String,
    closing_balance: String,
}

async fn save_reconciliation(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Json(body): Json<ReconciliationBody>,
) -> Result<Json<banking::ReconciliationView>, HttpError> {
    authorize(&state, &account, company_id, "write_journals").await?;
    let id = banking::save_reconciliation(
        &state.pool,
        company_id,
        &account.token_hash,
        body.id,
        body.bank_account_id,
        &body.period_start,
        &body.period_end,
        &body.opening_balance,
        &body.closing_balance,
    )
    .await?;
    Ok(Json(
        banking::reconciliation(&state.pool, company_id, id).await?,
    ))
}

async fn get_reconciliation(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, session_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<Value>, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    banking::require_company_wide(&scope).await?;
    let view = banking::reconciliation(&state.pool, company_id, session_id).await?;
    let matches = banking::session_matches(&state.pool, company_id, session_id).await?;
    let mut value = serde_json::to_value(view).map_err(|_| HttpError::Unavailable)?;
    if let Some(object) = value.as_object_mut() {
        object.insert("matches".to_owned(), matches);
    }
    Ok(Json(value))
}

#[derive(Deserialize)]
struct MatchBody {
    links: Vec<MatchLink>,
}

#[derive(Deserialize, serde::Serialize)]
struct MatchLink {
    statement_line_id: Uuid,
    journal_line_id: Uuid,
    amount: String,
}

async fn match_lines(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, session_id)): Path<(Uuid, Uuid)>,
    Json(body): Json<MatchBody>,
) -> Result<Json<banking::ReconciliationView>, HttpError> {
    authorize(&state, &account, company_id, "write_journals").await?;
    let links = serde_json::to_value(&body.links).map_err(|_| HttpError::InvalidRequest)?;
    banking::match_lines(
        &state.pool,
        company_id,
        &account.token_hash,
        session_id,
        links,
    )
    .await?;
    Ok(Json(
        banking::reconciliation(&state.pool, company_id, session_id).await?,
    ))
}

async fn remove_match(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, match_id)): Path<(Uuid, Uuid)>,
) -> Result<StatusCode, HttpError> {
    authorize(&state, &account, company_id, "write_journals").await?;
    banking::unmatch(&state.pool, company_id, &account.token_hash, match_id).await?;
    Ok(StatusCode::NO_CONTENT)
}

#[derive(Deserialize)]
struct FinalizeBody {
    idempotency_key: String,
}

async fn finalize(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, session_id)): Path<(Uuid, Uuid)>,
    Json(body): Json<FinalizeBody>,
) -> Result<Json<banking::ReconciliationView>, HttpError> {
    authorize(&state, &account, company_id, "write_journals").await?;
    let fingerprint = session_id.to_string();
    let id = banking::finalize(
        &state.pool,
        company_id,
        &account.token_hash,
        &body.idempotency_key,
        &fingerprint,
        session_id,
    )
    .await?;
    Ok(Json(
        banking::reconciliation(&state.pool, company_id, id).await?,
    ))
}

#[derive(Deserialize)]
struct ReopenBody {
    idempotency_key: String,
    reason: String,
}

async fn reopen(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, session_id)): Path<(Uuid, Uuid)>,
    Json(body): Json<ReopenBody>,
) -> Result<Json<banking::ReconciliationView>, HttpError> {
    authorize(&state, &account, company_id, "manage_accounting").await?;
    let fingerprint = format!("{session_id}|{}", body.reason);
    let id = banking::reopen(
        &state.pool,
        company_id,
        &account.token_hash,
        &body.idempotency_key,
        &fingerprint,
        session_id,
        &body.reason,
    )
    .await?;
    Ok(Json(
        banking::reconciliation(&state.pool, company_id, id).await?,
    ))
}

#[derive(Deserialize)]
struct BookQuery {
    from: String,
    to: String,
    vertical: Option<String>,
}

async fn bank_book(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, account_id)): Path<(Uuid, Uuid)>,
    Query(query): Query<BookQuery>,
) -> Result<Json<Value>, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let view = View::parse(query.vertical.as_deref()).map_err(HttpError::from)?;
    let (filter, report) = banking::book_scope(&scope, view)?;
    let lines = banking::bank_book(
        &state.pool,
        company_id,
        account_id,
        &query.from,
        &query.to,
        &filter,
    )
    .await?;
    Ok(Json(json!({
        "lines": lines,
        "scope": report,
        "label": "Bank book from posted ledger entries. This is not a statement balance."
    })))
}

#[derive(Deserialize)]
struct ChequeBody {
    idempotency_key: String,
    id: Option<Uuid>,
    direction: String,
    cheque_number: String,
    bank_account_id: Option<Uuid>,
    organization_id: Option<Uuid>,
    amount: String,
    issue_date: Option<String>,
    due_date: Option<String>,
    source_kind: Option<String>,
    source_id: Option<Uuid>,
    notes: Option<String>,
}

async fn save_cheque(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Json(body): Json<ChequeBody>,
) -> Result<Json<Value>, HttpError> {
    authorize(&state, &account, company_id, "write_journals").await?;
    let fingerprint = format!(
        "{}|{}|{}|{}",
        body.direction,
        body.cheque_number,
        body.amount,
        body.bank_account_id.unwrap_or(Uuid::nil())
    );
    let id = banking::save_cheque(
        &state.pool,
        company_id,
        &account.token_hash,
        &body.idempotency_key,
        &fingerprint,
        body.id,
        &body.direction,
        &body.cheque_number,
        body.bank_account_id,
        body.organization_id,
        &body.amount,
        body.issue_date.as_deref(),
        body.due_date.as_deref(),
        body.source_kind.as_deref(),
        body.source_id,
        body.notes.as_deref(),
    )
    .await?;
    Ok(Json(json!({
        "id": id,
        "posts_to_ledger": false,
        "policy": "Cheque recognition is not decided. This register does not post a journal and does not mark an invoice paid."
    })))
}

async fn list_cheques(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<Value>, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    banking::require_company_wide(&scope).await?;
    Ok(Json(json!({
        "cheques": banking::list_cheques(&state.pool, company_id).await?,
        "posts_to_ledger": false,
        "policy": "No cheque accounting policy is approved. Status changes are audited and do not affect the ledger."
    })))
}

#[derive(Deserialize)]
struct ChequeStatusBody {
    status: String,
    clearance_date: Option<String>,
    reason: String,
}

async fn cheque_status(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, cheque_id)): Path<(Uuid, Uuid)>,
    Json(body): Json<ChequeStatusBody>,
) -> Result<Json<Value>, HttpError> {
    authorize(&state, &account, company_id, "write_journals").await?;
    banking::set_cheque_status(
        &state.pool,
        company_id,
        &account.token_hash,
        cheque_id,
        &body.status,
        body.clearance_date.as_deref(),
        &body.reason,
    )
    .await?;
    Ok(Json(json!({ "posts_to_ledger": false })))
}

async fn operation(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, action, key)): Path<(Uuid, String, String)>,
) -> Result<Json<banking::Recovered>, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    banking::require_company_wide(&scope).await?;
    Ok(Json(
        banking::operation(&state.pool, company_id, &action, &key).await?,
    ))
}

#[derive(Deserialize)]
struct ReportQuery {
    bank_account_id: Option<Uuid>,
    from: Option<String>,
    to: Option<String>,
    format: Option<String>,
    vertical: Option<String>,
    session_id: Option<Uuid>,
}

async fn report(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, report)): Path<(Uuid, String)>,
    Query(query): Query<ReportQuery>,
) -> Result<axum::response::Response, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let view = View::parse(query.vertical.as_deref()).map_err(HttpError::from)?;
    let (filter, report_scope) = banking::book_scope(&scope, view)?;
    if report != "bank-book" && report != "cash-book" {
        banking::require_company_wide(&scope).await?;
    }
    let from = query
        .from
        .clone()
        .unwrap_or_else(|| "1900-01-01".to_owned());
    let to = query.to.clone().unwrap_or_else(|| "2200-12-31".to_owned());
    let mut lines = vec![report_scope.note.to_owned()];
    match report.as_str() {
        "bank-book" => {
            let bank_id = query.bank_account_id.ok_or(HttpError::InvalidRequest)?;
            let book =
                banking::bank_book(&state.pool, company_id, bank_id, &from, &to, &filter).await?;
            lines.extend(book.into_iter().map(|line| {
                format!(
                    "{} {} {} {} {} {}",
                    line.accounting_date,
                    line.movement_label,
                    line.source_number.unwrap_or_default(),
                    line.description,
                    line.debit,
                    line.credit
                )
            }));
        }
        "transfers" | "transfers-in-transit" => {
            let rows =
                banking::list_transfers(&state.pool, company_id, report == "transfers-in-transit")
                    .await?;
            lines.extend(rows.into_iter().map(|row| {
                format!(
                    "{} {} {} {} {} {} {} source {} destination {}",
                    row.accounting_date,
                    row.business_reference.unwrap_or_default(),
                    row.state,
                    row.settlement,
                    row.amount,
                    row.source_name,
                    row.destination_name,
                    row.source_match,
                    row.destination_match
                )
            }));
        }
        "cheques" => {
            let rows = banking::list_cheques(&state.pool, company_id).await?;
            lines.push("Cheque status does not post to the ledger.".to_owned());
            lines.extend(rows.into_iter().map(|row| {
                format!(
                    "{} {} {} {}",
                    row.cheque_number, row.direction, row.amount, row.status
                )
            }));
        }
        "reconciliation" => {
            let session = query.session_id.ok_or(HttpError::InvalidRequest)?;
            let view = banking::reconciliation(&state.pool, company_id, session).await?;
            lines.push(format!(
                "Opening {} closing {} book {} difference {}",
                view.opening_balance, view.closing_balance, view.book_balance, view.difference
            ));
            lines.push(format!(
                "Outstanding deposits {} outstanding payments {}",
                view.outstanding_deposits, view.outstanding_payments
            ));
        }
        "unmatched" | "outstanding" | "cash-book" => {
            lines.push(format!("{report} for {from} to {to}"));
            if let Some(bank_id) = query.bank_account_id {
                let book =
                    banking::bank_book(&state.pool, company_id, bank_id, &from, &to, &filter)
                        .await?;
                lines.extend(
                    book.into_iter()
                        .filter(|line| line.open_amount != "0.000")
                        .map(|line| {
                            format!(
                                "{} {} open {}",
                                line.accounting_date, line.description, line.open_amount
                            )
                        }),
                );
            }
        }
        _ => return Err(HttpError::NotFound),
    }
    let format = query.format.as_deref().unwrap_or("json");
    if format == "csv" {
        let csv = banking::csv_document(
            &["line"],
            &lines.into_iter().map(|line| vec![line]).collect::<Vec<_>>(),
        );
        return Ok(download(
            "text/csv; charset=utf-8",
            "banking.csv",
            csv.into_bytes(),
        ));
    }
    if format == "pdf" {
        let shown: Vec<String> = lines.iter().map(|line| group_pdf_amounts(line)).collect();
        let pdf = banking::simple_pdf(&report, &shown);
        return Ok(download("application/pdf", "banking.pdf", pdf));
    }
    Ok(Json(json!({ "title": report, "lines": lines, "scope": report_scope })).into_response())
}

fn group_pdf_amounts(line: &str) -> String {
    line.split_whitespace()
        .map(crate::money::group_amount)
        .collect::<Vec<_>>()
        .join(" ")
}

fn download(
    content_type: &'static str,
    filename: &str,
    bytes: Vec<u8>,
) -> axum::response::Response {
    let disposition = HeaderValue::from_str(&format!("attachment; filename=\"{filename}\""))
        .unwrap_or_else(|_| HeaderValue::from_static("attachment"));
    (
        [
            (header::CONTENT_TYPE, HeaderValue::from_static(content_type)),
            (header::CONTENT_DISPOSITION, disposition),
        ],
        Body::from(bytes),
    )
        .into_response()
}

async fn as_of(state: &ApiState, value: &Option<String>) -> Result<String, HttpError> {
    if let Some(value) = value {
        return Ok(crate::ledger::parse_date(value)?);
    }
    Ok(sqlx::query_scalar::<_, String>("SELECT CURRENT_DATE::text")
        .fetch_one(&state.pool)
        .await
        .map_err(crate::ledger::database)?)
}

enum HttpError {
    InvalidRequest,
    NotFound,
    Unavailable,
    Validation {
        code: &'static str,
        message: &'static str,
        field: Option<String>,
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

impl From<LedgerError> for HttpError {
    fn from(error: LedgerError) -> Self {
        match error {
            LedgerError::NotFound => Self::NotFound,
            LedgerError::Unavailable => Self::Unavailable,
            LedgerError::Validation(code, message) if code == "company_wide_required" => {
                Self::Denied { code, message }
            }
            LedgerError::Validation(code, message) => Self::Validation {
                field: field_for(code).map(str::to_owned),
                code,
                message,
            },
            LedgerError::Conflict(code, message) => Self::Conflict { code, message },
            LedgerError::Field {
                conflict,
                code,
                message,
                field,
            } => {
                if conflict {
                    Self::Conflict { code, message }
                } else {
                    Self::Validation {
                        code,
                        message,
                        field: Some(field),
                    }
                }
            }
        }
    }
}

fn field_for(code: &str) -> Option<&'static str> {
    match code {
        "same_account" => Some("destination_bank_account_id"),
        "amount_invalid" | "amount" | "debit" | "credit" | "debit_credit" => Some("amount"),
        "clearance_date" => Some("clearance_date"),
        "bank_ledger" | "duplicate_bank_mapping" => Some("ledger_account_id"),
        "bank_account_fields" | "bank_iban" => Some("account_number"),
        "period_not_open" | "accounting_date_required" | "booking_date" => Some("accounting_date"),
        "date_format" => Some("date_format"),
        "amount_mode" | "debit_meaning" | "column_mapping" => Some("amount_mode"),
        "reconciliation_period" => Some("opening_balance"),
        "cheque_fields" => Some("cheque_number"),
        _ => None,
    }
}

impl From<crate::access::AccessError> for HttpError {
    fn from(error: crate::access::AccessError) -> Self {
        match error {
            crate::access::AccessError::NotFound => Self::NotFound,
            crate::access::AccessError::Unavailable => Self::Unavailable,
            _ => Self::Denied {
                code: error.code(),
                message: error.message(),
            },
        }
    }
}

impl IntoResponse for HttpError {
    fn into_response(self) -> axum::response::Response {
        let (status, body) = match self {
            Self::InvalidRequest => (StatusCode::BAD_REQUEST, json!({"error": "invalid_request"})),
            Self::NotFound => (StatusCode::NOT_FOUND, json!({"error": "not_found"})),
            Self::Unavailable => (
                StatusCode::SERVICE_UNAVAILABLE,
                json!({"error": "database_unavailable"}),
            ),
            Self::Validation {
                code,
                message,
                field,
            } => (
                StatusCode::UNPROCESSABLE_ENTITY,
                match field {
                    Some(field) => json!({"error": code, "message": message, "field": field}),
                    None => json!({"error": code, "message": message}),
                },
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
