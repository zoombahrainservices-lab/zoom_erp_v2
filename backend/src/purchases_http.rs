use axum::extract::{Path, Query, State};
use axum::routing::{get, post, put};
use axum::{Json, Router};
use base64::Engine;
use serde::Deserialize;
use serde_json::{Value, json};
use uuid::Uuid;

use crate::access::{self, AccessError, Scope, View};
use crate::extract::CurrentAccount;
use crate::ledger::LedgerError;
use crate::purchases::{
    self, AllocationInput, BillInput, ExpenseInput, PaymentInput, PurchaseLineInput,
};
use crate::state::ApiState;

pub fn routes() -> Router<ApiState> {
    Router::new()
        .route(
            "/companies/{company_id}/bills",
            get(list_bills).post(create_bill),
        )
        .route(
            "/companies/{company_id}/bill-selection",
            get(bill_selection),
        )
        .route(
            "/companies/{company_id}/bills/{bill_id}",
            get(get_bill).put(update_bill),
        )
        .route(
            "/companies/{company_id}/bills/{bill_id}/post",
            post(post_bill),
        )
        .route(
            "/companies/{company_id}/bills/{bill_id}/cancel",
            post(cancel_bill),
        )
        .route(
            "/companies/{company_id}/expenses",
            get(list_expenses).post(create_expense),
        )
        .route(
            "/companies/{company_id}/expenses/{expense_id}",
            get(get_expense).put(update_expense),
        )
        .route(
            "/companies/{company_id}/expense-categories",
            get(list_expense_categories).post(create_expense_category),
        )
        .route(
            "/companies/{company_id}/expense-categories/{category_id}",
            put(update_expense_category),
        )
        .route(
            "/companies/{company_id}/operations/{action}/{key}",
            get(operation_status),
        )
        .route(
            "/companies/{company_id}/expenses/{expense_id}/post",
            post(post_expense),
        )
        .route(
            "/companies/{company_id}/expenses/{expense_id}/cancel",
            post(cancel_expense),
        )
        .route(
            "/companies/{company_id}/supplier-payments",
            post(post_payment),
        )
        .route(
            "/companies/{company_id}/supplier-payments/{payment_id}",
            get(get_payment),
        )
        .route(
            "/companies/{company_id}/supplier-payments/{payment_id}/allocations",
            post(allocate_payment),
        )
        .route(
            "/companies/{company_id}/supplier-payments/{payment_id}/reverse",
            post(reverse_payment),
        )
        .route("/companies/{company_id}/party-openings", post(post_opening))
        .route(
            "/companies/{company_id}/suppliers/{organization_id}/statement",
            get(statement),
        )
        .route(
            "/companies/{company_id}/reports/payables-aging",
            get(payables_aging),
        )
        .route(
            "/companies/{company_id}/reports/payables-control",
            get(payables_control),
        )
        .route("/companies/{company_id}/attachments", post(save_attachment))
}

#[derive(Deserialize)]
struct BillSelectionQuery {
    vertical: Option<String>,
    status: Option<String>,
    q: Option<String>,
}

async fn bill_selection(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<BillSelectionQuery>,
) -> Result<Json<serde_json::Value>, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let filter = scope.list_filter(View::parse(query.vertical.as_deref())?)?;
    Ok(Json(
        purchases::bill_selection(
            &state.pool,
            company_id,
            &filter,
            query.status.as_deref(),
            query.q.as_deref(),
        )
        .await?,
    ))
}

async fn list_expenses(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<ExpenseListQuery>,
) -> Result<Json<purchases::ExpensePage>, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let vertical = scope.list_filter(View::parse(query.vertical.as_deref())?)?;
    Ok(Json(
        purchases::list_expenses(
            &state.pool,
            company_id,
            purchases::ExpenseListFilter {
                state: query.state,
                search: crate::api_error::like_pattern(query.search.as_deref()),
                cursor: query.cursor,
                limit: query.limit.unwrap_or(50),
                vertical,
                category_id: if query.uncategorised {
                    None
                } else {
                    query.category_id
                },
                uncategorised: query.uncategorised,
                from: query.from,
                to: query.to,
                sort: query.sort,
            },
        )
        .await?,
    ))
}

async fn list_bills(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<VerticalQuery>,
) -> Result<Json<purchases::BillPage>, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let filter = scope.list_filter(View::parse(query.vertical.as_deref())?)?;
    Ok(Json(
        purchases::list_bills(&state.pool, company_id, &filter).await?,
    ))
}

async fn create_bill(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<BillBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<purchases::Bill>, HttpError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    let mut input = body.into_bill()?;
    purchases::apply_bill_company(&state.pool, company_id, &account.token_hash, &mut input).await?;
    scope
        .require_writable(&state.pool, input.vertical_id)
        .await?;
    Ok(Json(
        purchases::create_bill(
            &state.pool,
            company_id,
            account.id,
            &account.token_hash,
            input,
        )
        .await?,
    ))
}

async fn update_bill(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, bill_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<BillUpdate>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<purchases::Bill>, HttpError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    let vertical = purchases::document_vertical(&state.pool, company_id, "bill", bill_id).await?;
    scope.require_visible(vertical)?;
    scope
        .require_writable(&state.pool, body.bill.vertical_id.or(vertical))
        .await?;
    Ok(Json(
        purchases::update_bill(
            &state.pool,
            company_id,
            account.id,
            &account.token_hash,
            bill_id,
            body.version,
            body.bill.into_bill()?,
        )
        .await?,
    ))
}

async fn get_bill(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, bill_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<purchases::Bill>, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let bill = purchases::bill(&state.pool, company_id, bill_id).await?;
    scope.require_visible(bill.vertical_id)?;
    Ok(Json(bill))
}

async fn post_bill(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, bill_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<PostBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<purchases::Bill>, HttpError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    let vertical = purchases::document_vertical(&state.pool, company_id, "bill", bill_id).await?;
    scope.require_visible(vertical)?;
    scope.require_writable(&state.pool, vertical).await?;
    Ok(Json(
        purchases::post_bill(
            &state.pool,
            company_id,
            &account.token_hash,
            bill_id,
            body.version,
            &body.idempotency_key,
        )
        .await?,
    ))
}

async fn cancel_expense(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, expense_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<VersionBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<purchases::Expense>, HttpError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    let vertical =
        purchases::document_vertical(&state.pool, company_id, "expense", expense_id).await?;
    scope.require_visible(vertical)?;
    scope.require_writable(&state.pool, vertical).await?;
    Ok(Json(
        purchases::cancel_expense(
            &state.pool,
            company_id,
            account.id,
            expense_id,
            body.version,
        )
        .await?,
    ))
}

async fn cancel_bill(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, bill_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<VersionBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<purchases::Bill>, HttpError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    let vertical = purchases::document_vertical(&state.pool, company_id, "bill", bill_id).await?;
    scope.require_visible(vertical)?;
    scope.require_writable(&state.pool, vertical).await?;
    Ok(Json(
        purchases::cancel_bill(&state.pool, company_id, account.id, bill_id, body.version).await?,
    ))
}

async fn operation_status(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, action, key)): Path<(Uuid, String, String)>,
) -> Result<Json<purchases::RecoveredOperation>, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let recovered = purchases::recover_operation(&state.pool, company_id, &action, &key).await?;
    if recovered.recorded {
        scope.require_visible(recovered.vertical_id)?;
    }
    Ok(Json(recovered))
}

async fn list_expense_categories(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<Value>, HttpError> {
    authorize(&state, &account, company_id, "read_ledger").await?;
    let categories = purchases::list_expense_categories(&state.pool, company_id).await?;
    Ok(Json(json!(categories)))
}

#[derive(Deserialize)]
struct ExpenseCategoryBody {
    name: String,
    #[serde(default)]
    default_account_id: Option<Uuid>,
}

async fn create_expense_category(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<ExpenseCategoryBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<purchases::ExpenseCategory>, HttpError> {
    authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    if body.default_account_id.is_some() {
        authorize(&state, &account, company_id, "manage_accounting").await?;
    }
    Ok(Json(
        purchases::create_expense_category(
            &state.pool,
            company_id,
            &body.name,
            body.default_account_id,
        )
        .await?,
    ))
}

#[derive(Deserialize)]
struct ExpenseCategoryUpdate {
    name: String,
    active: bool,
    /// Absent keeps the account, null clears it, an id sets it.
    #[serde(default, deserialize_with = "present")]
    default_account_id: Option<Option<Uuid>>,
}

fn present<'de, D>(value: D) -> Result<Option<Option<Uuid>>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    Option::<Uuid>::deserialize(value).map(Some)
}

async fn update_expense_category(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, category_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<ExpenseCategoryUpdate>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<purchases::ExpenseCategory>, HttpError> {
    authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    // The account decides where the category's expenses post in the profit and
    // loss, so changing it is an accounting-settings change.
    if let Some(wanted) = body.default_account_id
        && purchases::expense_category_account(&state.pool, company_id, category_id).await?
            != wanted
    {
        authorize(&state, &account, company_id, "manage_accounting").await?;
    }
    Ok(Json(
        purchases::update_expense_category(
            &state.pool,
            company_id,
            category_id,
            &body.name,
            body.active,
            body.default_account_id,
        )
        .await?,
    ))
}

async fn create_expense(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<ExpenseBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<purchases::Expense>, HttpError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    let mut input = body.into_expense()?;
    purchases::apply_expense_company(&state.pool, company_id, &account.token_hash, &mut input)
        .await?;
    scope
        .require_writable(&state.pool, input.vertical_id)
        .await?;
    Ok(Json(
        purchases::create_expense(
            &state.pool,
            company_id,
            account.id,
            &account.token_hash,
            input,
        )
        .await?,
    ))
}

async fn get_expense(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, expense_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<purchases::Expense>, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let expense = purchases::expense(&state.pool, company_id, expense_id).await?;
    scope.require_visible(expense.vertical_id)?;
    Ok(Json(expense))
}

async fn update_expense(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, expense_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<ExpenseUpdate>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<purchases::Expense>, HttpError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    let vertical =
        purchases::document_vertical(&state.pool, company_id, "expense", expense_id).await?;
    scope.require_visible(vertical)?;
    let mut input = body.expense.into_expense()?;
    purchases::apply_expense_company(&state.pool, company_id, &account.token_hash, &mut input)
        .await?;
    scope
        .require_writable(&state.pool, input.vertical_id.or(vertical))
        .await?;
    Ok(Json(
        purchases::update_expense(
            &state.pool,
            company_id,
            account.id,
            expense_id,
            body.version,
            input,
        )
        .await?,
    ))
}

async fn post_expense(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, expense_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<PostBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<purchases::Expense>, HttpError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    let vertical =
        purchases::document_vertical(&state.pool, company_id, "expense", expense_id).await?;
    scope.require_visible(vertical)?;
    scope.require_writable(&state.pool, vertical).await?;
    Ok(Json(
        purchases::post_expense(
            &state.pool,
            company_id,
            &account.token_hash,
            expense_id,
            body.version,
            &body.idempotency_key,
        )
        .await?,
    ))
}

async fn post_payment(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<PaymentBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<purchases::Payment>, HttpError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    scope
        .require_writable(&state.pool, body.vertical_id)
        .await?;
    let key = body.idempotency_key.clone();
    Ok(Json(
        purchases::post_payment(
            &state.pool,
            company_id,
            &account.token_hash,
            &key,
            body.into_payment()?,
        )
        .await?,
    ))
}

async fn get_payment(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, payment_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<purchases::Payment>, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let payment = purchases::payment(&state.pool, company_id, payment_id).await?;
    scope.require_visible(payment.vertical_id)?;
    Ok(Json(payment))
}

async fn allocate_payment(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, payment_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<AllocateBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<purchases::Payment>, HttpError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    let vertical =
        purchases::document_vertical(&state.pool, company_id, "payment", payment_id).await?;
    scope.require_visible(vertical)?;
    scope.require_writable(&state.pool, vertical).await?;
    Ok(Json(
        purchases::allocate_payment(
            &state.pool,
            company_id,
            &account.token_hash,
            payment_id,
            &body.idempotency_key,
            &body.allocation_date,
            body.allocations
                .into_iter()
                .map(AllocationBody::into_input)
                .collect(),
        )
        .await?,
    ))
}

async fn reverse_payment(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, payment_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<ReverseBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<purchases::Payment>, HttpError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    let vertical =
        purchases::document_vertical(&state.pool, company_id, "payment", payment_id).await?;
    scope.require_visible(vertical)?;
    scope.require_writable(&state.pool, vertical).await?;
    Ok(Json(
        purchases::reverse_payment(
            &state.pool,
            company_id,
            &account.token_hash,
            payment_id,
            &body.idempotency_key,
            &body.reversal_date,
            &body.reason,
        )
        .await?,
    ))
}

async fn post_opening(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<OpeningBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<Value>, HttpError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    scope
        .require_writable(&state.pool, body.vertical_id)
        .await?;
    Ok(Json(
        purchases::post_party_opening(
            &state.pool,
            company_id,
            &account.token_hash,
            &body.idempotency_key,
            body.organization_id,
            &body.kind,
            &body.document_date,
            &body.due_date,
            &body.amount,
            &body.reference.unwrap_or_default(),
            &body.description.unwrap_or_default(),
            body.vertical_id,
        )
        .await?,
    ))
}

async fn statement(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, organization_id)): Path<(Uuid, Uuid)>,
    Query(query): Query<StatementQuery>,
) -> Result<Json<purchases::SupplierStatement>, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let (filter, label) = scope.report_filter(View::parse(query.vertical.as_deref())?)?;
    let mut statement = purchases::supplier_statement(
        &state.pool,
        company_id,
        organization_id,
        query.from.as_deref().unwrap_or(""),
        query.to.as_deref().unwrap_or(""),
        &filter,
    )
    .await?;
    statement.scope = Some(label);
    Ok(Json(statement))
}

async fn payables_aging(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<AgingQuery>,
) -> Result<Json<purchases::PayableAging>, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let (filter, label) = scope.report_filter(View::parse(query.vertical.as_deref())?)?;
    let mut aging = purchases::payable_aging(
        &state.pool,
        company_id,
        query.organization_id,
        query.as_of.as_deref().unwrap_or(""),
        &filter,
    )
    .await?;
    aging.scope = Some(label);
    Ok(Json(aging))
}

async fn payables_control(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<AgingQuery>,
) -> Result<Json<crate::party_reconciliation::ControlReconciliation>, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let (filter, label) = scope.report_filter(View::parse(query.vertical.as_deref())?)?;
    let mut report = crate::party_reconciliation::reconcile(
        &state.pool,
        company_id,
        crate::party_reconciliation::Ledger::Payables,
        query.as_of.as_deref().unwrap_or(""),
        &filter,
    )
    .await?;
    report.scope = Some(label);
    Ok(Json(report))
}

async fn save_attachment(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<AttachmentBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<Value>, HttpError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    let kind = match body.source_kind.as_str() {
        "supplier_bill" => "bill",
        "direct_expense" => "expense",
        "supplier_payment" => "payment",
        _ => return Err(HttpError::InvalidRequest),
    };
    let vertical =
        purchases::document_vertical(&state.pool, company_id, kind, body.source_id).await?;
    scope.require_visible(vertical)?;
    scope.require_writable(&state.pool, vertical).await?;
    let bytes = base64::engine::general_purpose::STANDARD
        .decode(body.content_base64.trim())
        .map_err(|_| HttpError::InvalidRequest)?;
    let saved = crate::attachments::publish_bytes(
        &state.pool,
        state.files.as_ref(),
        state.max_attachment_bytes as u64,
        company_id,
        account.id,
        &body.source_kind,
        body.source_id,
        &body.file_name,
        &body.content_type,
        "supporting",
        None,
        &bytes,
    )
    .await?;
    Ok(Json(
        json!({ "id": saved.attachment.id, "duplicate": saved.duplicate }),
    ))
}

async fn authorize(
    state: &ApiState,
    account: &crate::session::Account,
    company_id: Uuid,
    permission: &str,
) -> Result<Scope, HttpError> {
    Ok(access::scope(&state.pool, account.id, company_id, permission).await?)
}

#[derive(Deserialize)]
struct ExpenseListQuery {
    state: Option<String>,
    search: Option<String>,
    cursor: Option<String>,
    limit: Option<i64>,
    vertical: Option<String>,
    category_id: Option<Uuid>,
    #[serde(default)]
    uncategorised: bool,
    from: Option<String>,
    to: Option<String>,
    sort: Option<String>,
}

#[derive(Deserialize)]
struct VerticalQuery {
    vertical: Option<String>,
}

#[derive(Deserialize)]
struct StatementQuery {
    from: Option<String>,
    to: Option<String>,
    vertical: Option<String>,
}

#[derive(Deserialize)]
struct AgingQuery {
    as_of: Option<String>,
    organization_id: Option<Uuid>,
    vertical: Option<String>,
}

#[derive(Deserialize)]
struct BillBody {
    vertical_id: Option<Uuid>,
    #[serde(default)]
    group_numbering: bool,
    #[serde(default)]
    vertical_code: Option<String>,
    organization_id: Uuid,
    contact_id: Option<Uuid>,
    bill_date: String,
    supply_date: Option<String>,
    due_date: String,
    supplier_document_number: Option<String>,
    reference: Option<String>,
    description: Option<String>,
    lines: Vec<LineBody>,
    #[serde(default)]
    idempotency_key: Option<String>,
    #[serde(default)]
    currency_code: Option<String>,
    #[serde(default)]
    accounting_rate: Option<String>,
    #[serde(default)]
    vat_rate: Option<String>,
    #[serde(default)]
    rate_date: Option<String>,
    #[serde(default)]
    rate_source: Option<String>,
    #[serde(default)]
    rate_note: Option<String>,
    #[serde(default)]
    tax_point_date: Option<String>,
    #[serde(default)]
    category_id: Option<Uuid>,
}

#[derive(Deserialize)]
struct BillUpdate {
    version: i64,
    #[serde(flatten)]
    bill: BillBody,
}

impl BillBody {
    fn into_bill(self) -> Result<BillInput, HttpError> {
        let currency = currency_input(
            self.currency_code.clone(),
            self.accounting_rate.clone(),
            self.vat_rate.clone(),
            self.rate_date.clone(),
            self.rate_source.clone(),
            self.rate_note.clone(),
            self.supply_date.clone(),
            self.tax_point_date.clone(),
        );
        Ok(BillInput {
            vertical_id: self.vertical_id,
            group_numbering: self.group_numbering,
            vertical_code: self.vertical_code,
            organization_id: self.organization_id,
            contact_id: self.contact_id,
            bill_date: self.bill_date,
            supply_date: self.supply_date,
            due_date: self.due_date,
            supplier_document_number: self.supplier_document_number.unwrap_or_default(),
            reference: self.reference.unwrap_or_default(),
            description: self.description.unwrap_or_default(),
            lines: self.lines.into_iter().map(LineBody::into_line).collect(),
            idempotency_key: self.idempotency_key,
            category_id: self.category_id,
            currency,
        })
    }
}

#[derive(Deserialize)]
struct LineBody {
    description: String,
    quantity: String,
    unit_price: String,
    discount_kind: String,
    discount_value: String,
    tax_code_id: Uuid,
    #[serde(default)]
    account_id: Option<Uuid>,
    classification: String,
    recoverable: bool,
}

impl LineBody {
    fn into_line(self) -> PurchaseLineInput {
        PurchaseLineInput {
            description: self.description,
            quantity: self.quantity,
            unit_price: self.unit_price,
            discount_kind: self.discount_kind,
            discount_value: self.discount_value,
            tax_code_id: self.tax_code_id,
            account_id: self.account_id,
            classification: self.classification,
            recoverable: self.recoverable,
        }
    }
}

#[derive(Deserialize)]
struct ExpenseBody {
    vertical_id: Option<Uuid>,
    #[serde(default)]
    vertical_code: Option<String>,
    #[serde(default)]
    group_numbering: bool,
    organization_id: Option<Uuid>,
    settlement: String,
    expense_date: String,
    cash_account_id: Option<Uuid>,
    reference: Option<String>,
    description: Option<String>,
    supplier_document_number: Option<String>,
    lines: Vec<LineBody>,
    #[serde(default)]
    idempotency_key: Option<String>,
    #[serde(default)]
    category_id: Option<Uuid>,
    #[serde(default)]
    customer_organization_id: Option<Uuid>,
    #[serde(default)]
    currency_code: Option<String>,
    #[serde(default)]
    accounting_rate: Option<String>,
    #[serde(default)]
    vat_rate: Option<String>,
    #[serde(default)]
    rate_date: Option<String>,
    #[serde(default)]
    rate_source: Option<String>,
    #[serde(default)]
    rate_note: Option<String>,
    #[serde(default)]
    supply_date: Option<String>,
    #[serde(default)]
    tax_point_date: Option<String>,
    #[serde(default)]
    settlement_rate: Option<String>,
    #[serde(default)]
    settlement_rate_date: Option<String>,
    #[serde(default)]
    settlement_rate_source: Option<String>,
    #[serde(default)]
    settlement_rate_note: Option<String>,
}

#[derive(Deserialize)]
struct ExpenseUpdate {
    version: i64,
    #[serde(flatten)]
    expense: ExpenseBody,
}

impl ExpenseBody {
    fn into_expense(self) -> Result<ExpenseInput, HttpError> {
        Ok(ExpenseInput {
            vertical_id: self.vertical_id,
            vertical_code: self.vertical_code,
            group_numbering: self.group_numbering,
            organization_id: self.organization_id,
            settlement: self.settlement,
            expense_date: self.expense_date,
            cash_account_id: self.cash_account_id,
            reference: self.reference.unwrap_or_default(),
            description: self.description.unwrap_or_default(),
            supplier_document_number: self.supplier_document_number.unwrap_or_default(),
            lines: self.lines.into_iter().map(LineBody::into_line).collect(),
            idempotency_key: self.idempotency_key,
            category_id: self.category_id,
            customer_organization_id: self.customer_organization_id,
            currency: {
                let mut currency = currency_input(
                    self.currency_code,
                    self.accounting_rate,
                    self.vat_rate,
                    self.rate_date,
                    self.rate_source,
                    self.rate_note,
                    self.supply_date,
                    self.tax_point_date,
                );
                currency.settlement_rate = self.settlement_rate;
                currency.settlement_rate_date = self.settlement_rate_date;
                currency.settlement_rate_source = self.settlement_rate_source;
                currency.settlement_rate_note = self.settlement_rate_note;
                currency
            },
        })
    }
}

#[derive(Deserialize)]
struct PaymentBody {
    vertical_id: Option<Uuid>,
    organization_id: Uuid,
    payment_date: String,
    cash_account_id: Uuid,
    amount: String,
    reference: Option<String>,
    description: Option<String>,
    liability_role: String,
    idempotency_key: String,
    allocations: Vec<AllocationBody>,
    #[serde(default)]
    settlement_rate: Option<String>,
    #[serde(default)]
    settlement_rate_date: Option<String>,
    #[serde(default)]
    settlement_rate_source: Option<String>,
    #[serde(default)]
    settlement_rate_note: Option<String>,
    #[serde(default)]
    bank_fee: Option<String>,
}

impl PaymentBody {
    fn into_payment(self) -> Result<PaymentInput, HttpError> {
        Ok(PaymentInput {
            vertical_id: self.vertical_id,
            organization_id: self.organization_id,
            payment_date: self.payment_date,
            cash_account_id: self.cash_account_id,
            amount: self.amount,
            reference: self.reference.unwrap_or_default(),
            description: self.description.unwrap_or_default(),
            liability_role: self.liability_role,
            allocations: self
                .allocations
                .into_iter()
                .map(AllocationBody::into_input)
                .collect(),
            settlement_rate: self.settlement_rate,
            settlement_rate_date: self.settlement_rate_date,
            settlement_rate_source: self.settlement_rate_source,
            settlement_rate_note: self.settlement_rate_note,
            bank_fee: self.bank_fee,
        })
    }
}

fn currency_input(
    code: Option<String>,
    accounting_rate: Option<String>,
    vat_rate: Option<String>,
    rate_date: Option<String>,
    rate_source: Option<String>,
    rate_note: Option<String>,
    supply_date: Option<String>,
    tax_point_date: Option<String>,
) -> crate::currencies::CurrencyInput {
    crate::currencies::CurrencyInput {
        code: code.unwrap_or_else(|| "BHD".to_owned()),
        accounting_rate,
        vat_rate,
        rate_date,
        rate_source,
        rate_note,
        supply_date,
        tax_point_date,
        settlement_rate: None,
        settlement_rate_date: None,
        settlement_rate_source: None,
        settlement_rate_note: None,
    }
}

#[derive(Deserialize)]
struct AllocationBody {
    target_id: Uuid,
    amount: String,
    #[serde(default)]
    foreign_amount: Option<String>,
    #[serde(default)]
    target_kind: Option<String>,
}

impl AllocationBody {
    fn into_input(self) -> AllocationInput {
        AllocationInput {
            target_id: self.target_id,
            amount: self.amount,
            foreign_amount: self.foreign_amount,
            target_kind: self.target_kind,
        }
    }
}

#[derive(Deserialize)]
struct PostBody {
    version: i64,
    idempotency_key: String,
}

#[derive(Deserialize)]
struct VersionBody {
    version: i64,
}

#[derive(Deserialize)]
struct AllocateBody {
    idempotency_key: String,
    allocation_date: String,
    allocations: Vec<AllocationBody>,
}

#[derive(Deserialize)]
struct ReverseBody {
    idempotency_key: String,
    reversal_date: String,
    reason: String,
}

#[derive(Deserialize)]
struct OpeningBody {
    vertical_id: Option<Uuid>,
    organization_id: Uuid,
    kind: String,
    document_date: String,
    due_date: String,
    amount: String,
    reference: Option<String>,
    description: Option<String>,
    idempotency_key: String,
}

#[derive(Deserialize)]
struct AttachmentBody {
    source_kind: String,
    source_id: Uuid,
    file_name: String,
    content_type: String,
    content_base64: String,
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

impl axum::response::IntoResponse for HttpError {
    fn into_response(self) -> axum::response::Response {
        let (status, body) = match self {
            Self::InvalidRequest => (
                axum::http::StatusCode::BAD_REQUEST,
                json!({"error": "invalid_request"}),
            ),
            Self::NotFound => (
                axum::http::StatusCode::NOT_FOUND,
                json!({"error": "not_found"}),
            ),
            Self::Unavailable => (
                axum::http::StatusCode::SERVICE_UNAVAILABLE,
                json!({"error": "database_unavailable"}),
            ),
            Self::Validation { code, message } => (
                axum::http::StatusCode::UNPROCESSABLE_ENTITY,
                json!({"error": code, "message": message}),
            ),
            Self::Field {
                conflict,
                code,
                message,
                field,
            } => (
                if conflict {
                    axum::http::StatusCode::CONFLICT
                } else {
                    axum::http::StatusCode::UNPROCESSABLE_ENTITY
                },
                json!({"error": code, "message": message, "field": field}),
            ),
            Self::Conflict { code, message } => (
                axum::http::StatusCode::CONFLICT,
                json!({"error": code, "message": message}),
            ),
            Self::Denied { code, message } => (
                axum::http::StatusCode::FORBIDDEN,
                json!({"error": code, "message": message}),
            ),
        };
        (status, Json(body)).into_response()
    }
}
