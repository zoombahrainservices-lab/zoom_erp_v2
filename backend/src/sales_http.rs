use axum::extract::{Path, Query, State};
use axum::http::{HeaderValue, StatusCode, header};
use axum::response::IntoResponse;
use axum::routing::{get, post};
use axum::{Json, Router};
use serde::Deserialize;
use uuid::Uuid;

use crate::extract::CurrentAccount;
use crate::ledger::LedgerError;
use crate::password::allows;
use crate::sales::{self, AllocationInput, DocumentInput, LineInput, PageFilter, ReceiptInput};
use crate::session::{self, SessionError};
use crate::state::ApiState;

pub fn routes() -> Router<ApiState> {
    Router::new()
        .route(
            "/companies/{company_id}/tax-codes",
            get(list_tax_codes).post(create_tax_code),
        )
        .route(
            "/companies/{company_id}/tax-codes/{tax_code_id}",
            axum::routing::patch(update_tax_code),
        )
        .route(
            "/companies/{company_id}/quotations",
            get(list_quotations).post(create_quotation),
        )
        .route(
            "/companies/{company_id}/quotations/{quotation_id}",
            get(get_quotation).put(update_quotation),
        )
        .route(
            "/companies/{company_id}/quotations/{quotation_id}/issue",
            post(issue_quotation),
        )
        .route(
            "/companies/{company_id}/quotations/{quotation_id}/accept",
            post(accept_quotation),
        )
        .route(
            "/companies/{company_id}/quotations/{quotation_id}/cancel",
            post(cancel_quotation),
        )
        .route(
            "/companies/{company_id}/quotations/{quotation_id}/convert",
            post(convert_quotation),
        )
        .route(
            "/companies/{company_id}/quotations/{quotation_id}/pdf",
            get(quotation_pdf),
        )
        .route(
            "/companies/{company_id}/quotations.csv",
            get(quotations_csv),
        )
        .route(
            "/companies/{company_id}/invoices",
            get(list_invoices).post(create_invoice),
        )
        .route(
            "/companies/{company_id}/invoices/{invoice_id}",
            get(get_invoice).put(update_invoice),
        )
        .route(
            "/companies/{company_id}/invoices/{invoice_id}/issue",
            post(issue_invoice),
        )
        .route(
            "/companies/{company_id}/invoices/{invoice_id}/cancel",
            post(cancel_invoice),
        )
        .route(
            "/companies/{company_id}/invoices/{invoice_id}/pdf",
            get(invoice_pdf),
        )
        .route("/companies/{company_id}/invoices.csv", get(invoices_csv))
        .route(
            "/companies/{company_id}/receipts",
            get(list_receipts).post(post_receipt),
        )
        .route(
            "/companies/{company_id}/receipts/{receipt_id}",
            get(get_receipt),
        )
        .route(
            "/companies/{company_id}/receipts/{receipt_id}/allocations",
            post(allocate_receipt),
        )
        .route(
            "/companies/{company_id}/receipts/{receipt_id}/reverse",
            post(reverse_receipt),
        )
        .route(
            "/companies/{company_id}/receipts/{receipt_id}/pdf",
            get(receipt_pdf),
        )
        .route("/companies/{company_id}/receipts.csv", get(receipts_csv))
        .route(
            "/companies/{company_id}/customers/{organization_id}/statement",
            get(statement),
        )
        .route(
            "/companies/{company_id}/customers/{organization_id}/statement.csv",
            get(statement_csv),
        )
        .route(
            "/companies/{company_id}/reports/receivables-aging",
            get(aging),
        )
        .route(
            "/companies/{company_id}/reports/receivables-aging.csv",
            get(aging_csv),
        )
        .route(
            "/companies/{company_id}/reports/receivables-reconciliation",
            get(reconciliation),
        )
}

async fn list_tax_codes(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<serde_json::Value>, HttpError> {
    authorize(&state, &account, company_id, "read_ledger").await?;
    let tax_codes = sales::list_tax_codes(&state.pool, company_id).await?;
    Ok(Json(serde_json::json!({ "tax_codes": tax_codes })))
}

async fn create_tax_code(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<TaxCodeInput>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<sales::TaxCode>, HttpError> {
    authorize(&state, &account, company_id, "manage_accounting").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    Ok(Json(
        sales::create_tax_code(
            &state.pool,
            company_id,
            account.id,
            &body.code,
            &body.name,
            &body.treatment,
            &body.rate,
            body.output_account_id,
        )
        .await?,
    ))
}

async fn update_tax_code(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, tax_code_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<TaxCodeUpdate>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<sales::TaxCode>, HttpError> {
    authorize(&state, &account, company_id, "manage_accounting").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    Ok(Json(
        sales::update_tax_code(
            &state.pool,
            company_id,
            account.id,
            tax_code_id,
            &body.name,
            body.active,
        )
        .await?,
    ))
}

async fn list_quotations(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<ListQuery>,
) -> Result<Json<sales::QuotationPage>, HttpError> {
    authorize(&state, &account, company_id, "read_ledger").await?;
    Ok(Json(
        sales::list_quotations(&state.pool, company_id, query.into_filter()?).await?,
    ))
}

async fn create_quotation(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<DocumentBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<sales::Quotation>, HttpError> {
    authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    Ok(Json(
        sales::create_quotation(&state.pool, company_id, account.id, body.into_input()?).await?,
    ))
}

async fn get_quotation(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, quotation_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<sales::Quotation>, HttpError> {
    authorize(&state, &account, company_id, "read_ledger").await?;
    Ok(Json(
        sales::quotation(&state.pool, company_id, quotation_id).await?,
    ))
}

async fn update_quotation(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, quotation_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<DocumentUpdate>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<sales::Quotation>, HttpError> {
    authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    Ok(Json(
        sales::update_quotation(
            &state.pool,
            company_id,
            quotation_id,
            body.version,
            body.document.into_input()?,
        )
        .await?,
    ))
}

async fn issue_quotation(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, quotation_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<IssueBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<sales::Quotation>, HttpError> {
    authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    Ok(Json(
        sales::issue_quotation(
            &state.pool,
            company_id,
            account.id,
            quotation_id,
            body.version,
            &body.idempotency_key,
        )
        .await?,
    ))
}

async fn accept_quotation(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, quotation_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<sales::Quotation>, HttpError> {
    authorize(&state, &account, company_id, "write_journals").await?;
    Ok(Json(
        sales::accept_quotation(&state.pool, company_id, account.id, quotation_id).await?,
    ))
}

async fn cancel_quotation(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, quotation_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<VersionBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<sales::Quotation>, HttpError> {
    authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    Ok(Json(
        sales::cancel_quotation(
            &state.pool,
            company_id,
            account.id,
            quotation_id,
            body.version,
        )
        .await?,
    ))
}

async fn convert_quotation(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, quotation_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<ConvertBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<sales::Invoice>, HttpError> {
    authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    Ok(Json(
        sales::convert_quotation(
            &state.pool,
            company_id,
            account.id,
            quotation_id,
            &body.idempotency_key,
            &body.invoice_date,
            &body.due_date,
            body.revenue_account_id,
        )
        .await?,
    ))
}

async fn quotation_pdf(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, quotation_id)): Path<(Uuid, Uuid)>,
) -> Result<axum::response::Response, HttpError> {
    authorize(&state, &account, company_id, "read_ledger").await?;
    let document = sales::quotation(&state.pool, company_id, quotation_id).await?;
    Ok(pdf_response(
        sales::quotation_pdf(&document),
        "quotation.pdf",
    ))
}

async fn quotations_csv(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<ListQuery>,
) -> Result<axum::response::Response, HttpError> {
    authorize(&state, &account, company_id, "read_ledger").await?;
    let mut filter = query.into_filter()?;
    filter.limit = 10_000;
    let page = sales::list_quotations(&state.pool, company_id, filter).await?;
    if page.next_cursor.is_some() {
        return Err(HttpError::from(LedgerError::Validation(
            "export_too_large",
            "Narrow the filters before exporting more than 10000 rows.",
        )));
    }
    Ok(csv_response(sales::quotations_csv(&page), "quotations.csv"))
}

async fn list_invoices(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<ListQuery>,
) -> Result<Json<sales::InvoicePage>, HttpError> {
    authorize(&state, &account, company_id, "read_ledger").await?;
    Ok(Json(
        sales::list_invoices(&state.pool, company_id, query.into_filter()?).await?,
    ))
}

async fn create_invoice(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<DocumentBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<sales::Invoice>, HttpError> {
    authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    Ok(Json(
        sales::create_invoice(&state.pool, company_id, account.id, body.into_input()?).await?,
    ))
}

async fn get_invoice(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, invoice_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<sales::Invoice>, HttpError> {
    authorize(&state, &account, company_id, "read_ledger").await?;
    Ok(Json(
        sales::invoice(&state.pool, company_id, invoice_id).await?,
    ))
}

async fn update_invoice(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, invoice_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<DocumentUpdate>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<sales::Invoice>, HttpError> {
    authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    Ok(Json(
        sales::update_invoice(
            &state.pool,
            company_id,
            invoice_id,
            body.version,
            body.document.into_input()?,
        )
        .await?,
    ))
}

async fn issue_invoice(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, invoice_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<IssueBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<sales::Invoice>, HttpError> {
    authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    Ok(Json(
        sales::issue_invoice(
            &state.pool,
            company_id,
            account.id,
            invoice_id,
            body.version,
            &body.idempotency_key,
        )
        .await?,
    ))
}

async fn cancel_invoice(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, invoice_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<VersionBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<sales::Invoice>, HttpError> {
    authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    Ok(Json(
        sales::cancel_invoice(
            &state.pool,
            company_id,
            account.id,
            invoice_id,
            body.version,
        )
        .await?,
    ))
}

async fn invoice_pdf(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, invoice_id)): Path<(Uuid, Uuid)>,
) -> Result<axum::response::Response, HttpError> {
    authorize(&state, &account, company_id, "read_ledger").await?;
    let document = sales::invoice(&state.pool, company_id, invoice_id).await?;
    Ok(pdf_response(sales::invoice_pdf(&document), "invoice.pdf"))
}

async fn invoices_csv(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<ListQuery>,
) -> Result<axum::response::Response, HttpError> {
    authorize(&state, &account, company_id, "read_ledger").await?;
    let mut filter = query.into_filter()?;
    filter.limit = 10_000;
    let page = sales::list_invoices(&state.pool, company_id, filter).await?;
    if page.next_cursor.is_some() {
        return Err(export_too_large());
    }
    Ok(csv_response(sales::invoices_csv(&page), "invoices.csv"))
}

async fn list_receipts(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<ListQuery>,
) -> Result<Json<sales::ReceiptPage>, HttpError> {
    authorize(&state, &account, company_id, "read_ledger").await?;
    Ok(Json(
        sales::list_receipts(&state.pool, company_id, query.into_filter()?).await?,
    ))
}

async fn post_receipt(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<ReceiptBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<sales::Receipt>, HttpError> {
    authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    let key = body.idempotency_key.clone();
    Ok(Json(
        sales::post_receipt(&state.pool, company_id, account.id, &key, body.into_input()).await?,
    ))
}

async fn get_receipt(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, receipt_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<sales::Receipt>, HttpError> {
    authorize(&state, &account, company_id, "read_ledger").await?;
    Ok(Json(
        sales::receipt(&state.pool, company_id, receipt_id).await?,
    ))
}

async fn allocate_receipt(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, receipt_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<AllocateBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<sales::Receipt>, HttpError> {
    authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    Ok(Json(
        sales::allocate_receipt(
            &state.pool,
            company_id,
            account.id,
            receipt_id,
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

async fn reverse_receipt(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, receipt_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<ReverseBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<sales::Receipt>, HttpError> {
    authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    Ok(Json(
        sales::reverse_receipt(
            &state.pool,
            company_id,
            account.id,
            receipt_id,
            &body.idempotency_key,
            &body.reversal_date,
            &body.reason,
        )
        .await?,
    ))
}

async fn receipt_pdf(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, receipt_id)): Path<(Uuid, Uuid)>,
) -> Result<axum::response::Response, HttpError> {
    authorize(&state, &account, company_id, "read_ledger").await?;
    let document = sales::receipt(&state.pool, company_id, receipt_id).await?;
    Ok(pdf_response(sales::receipt_pdf(&document), "receipt.pdf"))
}

async fn receipts_csv(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<ListQuery>,
) -> Result<axum::response::Response, HttpError> {
    authorize(&state, &account, company_id, "read_ledger").await?;
    let mut filter = query.into_filter()?;
    filter.limit = 10_000;
    let page = sales::list_receipts(&state.pool, company_id, filter).await?;
    if page.next_cursor.is_some() {
        return Err(export_too_large());
    }
    Ok(csv_response(sales::receipts_csv(&page), "receipts.csv"))
}

async fn statement(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, organization_id)): Path<(Uuid, Uuid)>,
    Query(query): Query<RangeQuery>,
) -> Result<Json<sales::Statement>, HttpError> {
    authorize(&state, &account, company_id, "read_ledger").await?;
    let (from, to) = query.required_range()?;
    Ok(Json(
        sales::statement(
            &state.pool,
            company_id,
            organization_id,
            &from,
            &to,
            query.cursor.as_deref(),
            query.limit.unwrap_or(25),
        )
        .await?,
    ))
}

async fn statement_csv(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, organization_id)): Path<(Uuid, Uuid)>,
    Query(query): Query<RangeQuery>,
) -> Result<axum::response::Response, HttpError> {
    authorize(&state, &account, company_id, "read_ledger").await?;
    let (from, to) = query.required_range()?;
    let csv = sales::statement_csv(&state.pool, company_id, organization_id, &from, &to).await?;
    Ok(csv_response(csv, "statement.csv"))
}

async fn aging(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<AsOfQuery>,
) -> Result<Json<sales::AgingReport>, HttpError> {
    authorize(&state, &account, company_id, "read_ledger").await?;
    let as_of = query.as_of.as_deref().unwrap_or("");
    Ok(Json(
        sales::aging_report(
            &state.pool,
            company_id,
            query.organization_id,
            as_of,
            query.cursor.as_deref(),
            query.limit.unwrap_or(25),
        )
        .await?,
    ))
}

async fn aging_csv(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<AsOfQuery>,
) -> Result<axum::response::Response, HttpError> {
    authorize(&state, &account, company_id, "read_ledger").await?;
    let as_of = query.as_of.as_deref().unwrap_or("");
    let csv = sales::aging_csv(&state.pool, company_id, query.organization_id, as_of).await?;
    Ok(csv_response(csv, "receivables-aging.csv"))
}

async fn reconciliation(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<AsOfQuery>,
) -> Result<Json<sales::Reconciliation>, HttpError> {
    authorize(&state, &account, company_id, "read_ledger").await?;
    let as_of = query.as_of.as_deref().unwrap_or("");
    Ok(Json(
        sales::reconciliation(&state.pool, company_id, as_of).await?,
    ))
}

async fn authorize(
    state: &ApiState,
    account: &crate::session::Account,
    company_id: Uuid,
    permission: &str,
) -> Result<(), HttpError> {
    let company = session::company(&state.pool, account.id, company_id)
        .await
        .map_err(session_error)?;
    if allows(&company.role, permission) {
        Ok(())
    } else {
        Err(HttpError::Forbidden)
    }
}

fn session_error(error: SessionError) -> HttpError {
    match error {
        SessionError::NotFound => HttpError::NotFound,
        SessionError::Unavailable => HttpError::Unavailable,
        SessionError::Unauthenticated | SessionError::InvalidCredentials => {
            HttpError::AuthenticationRequired
        }
    }
}

fn export_too_large() -> HttpError {
    LedgerError::Validation(
        "export_too_large",
        "Narrow the filters before exporting more than 10000 rows.",
    )
    .into()
}

fn pdf_response(bytes: Vec<u8>, filename: &str) -> axum::response::Response {
    file_response(bytes, "application/pdf", filename)
}

fn csv_response(body: String, filename: &str) -> axum::response::Response {
    file_response(body.into_bytes(), "text/csv; charset=utf-8", filename)
}

fn file_response(bytes: Vec<u8>, content_type: &str, filename: &str) -> axum::response::Response {
    let disposition = format!("attachment; filename=\"{filename}\"");
    (
        [
            (
                header::CONTENT_TYPE,
                HeaderValue::from_str(content_type).unwrap(),
            ),
            (
                header::CONTENT_DISPOSITION,
                HeaderValue::from_str(&disposition).unwrap(),
            ),
        ],
        bytes,
    )
        .into_response()
}

#[derive(Deserialize)]
struct TaxCodeInput {
    code: String,
    name: String,
    treatment: String,
    rate: String,
    output_account_id: Option<Uuid>,
}

#[derive(Deserialize)]
struct TaxCodeUpdate {
    name: String,
    active: bool,
}

#[derive(Deserialize)]
struct ListQuery {
    state: Option<String>,
    organization_id: Option<Uuid>,
    from: Option<String>,
    to: Option<String>,
    cursor: Option<String>,
    limit: Option<i64>,
}

impl ListQuery {
    fn into_filter(self) -> Result<PageFilter<'static>, HttpError> {
        Ok(PageFilter {
            state: self.state.map(|value| value.leak() as &str),
            organization_id: self.organization_id,
            from: self.from.map(|value| value.leak() as &str),
            to: self.to.map(|value| value.leak() as &str),
            cursor: self.cursor.map(|value| value.leak() as &str),
            limit: self.limit.unwrap_or(25),
        })
    }
}

#[derive(Deserialize)]
struct DocumentBody {
    organization_id: Uuid,
    contact_id: Option<Uuid>,
    document_date: String,
    secondary_date: Option<String>,
    reference: Option<String>,
    description: Option<String>,
    operation_reference: Option<String>,
    lines: Vec<LineBody>,
}

#[derive(Deserialize)]
struct DocumentUpdate {
    version: i64,
    #[serde(flatten)]
    document: DocumentBody,
}

#[derive(Deserialize)]
struct LineBody {
    description: String,
    quantity: String,
    unit_price: String,
    discount_kind: String,
    discount_value: String,
    tax_code_id: Uuid,
    revenue_account_id: Option<Uuid>,
}

impl DocumentBody {
    fn into_input(self) -> Result<DocumentInput, HttpError> {
        Ok(DocumentInput {
            organization_id: self.organization_id,
            contact_id: self.contact_id,
            document_date: self.document_date,
            secondary_date: self.secondary_date,
            reference: self.reference.unwrap_or_default(),
            description: self.description.unwrap_or_default(),
            operation_reference: self.operation_reference.unwrap_or_default(),
            lines: self
                .lines
                .into_iter()
                .map(|line| LineInput {
                    description: line.description,
                    quantity: line.quantity,
                    unit_price: line.unit_price,
                    discount_kind: line.discount_kind,
                    discount_value: line.discount_value,
                    tax_code_id: line.tax_code_id,
                    revenue_account_id: line.revenue_account_id,
                })
                .collect(),
        })
    }
}

#[derive(Deserialize)]
struct IssueBody {
    version: i64,
    idempotency_key: String,
}

#[derive(Deserialize)]
struct VersionBody {
    version: i64,
}

#[derive(Deserialize)]
struct ConvertBody {
    idempotency_key: String,
    invoice_date: String,
    due_date: String,
    revenue_account_id: Option<Uuid>,
}

#[derive(Deserialize)]
struct ReceiptBody {
    idempotency_key: String,
    organization_id: Uuid,
    receipt_date: String,
    cash_account_id: Uuid,
    amount: String,
    reference: Option<String>,
    description: Option<String>,
    allocations: Option<Vec<AllocationBody>>,
}

#[derive(Deserialize)]
struct AllocationBody {
    invoice_id: Uuid,
    amount: String,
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
struct RangeQuery {
    from: Option<String>,
    to: Option<String>,
    cursor: Option<String>,
    limit: Option<i64>,
}

#[derive(Deserialize)]
struct AsOfQuery {
    as_of: Option<String>,
    organization_id: Option<Uuid>,
    cursor: Option<String>,
    limit: Option<i64>,
}

impl RangeQuery {
    fn required_range(&self) -> Result<(String, String), HttpError> {
        match (&self.from, &self.to) {
            (Some(from), Some(to)) => Ok((from.clone(), to.clone())),
            _ => Err(
                LedgerError::Validation("date_range", "Choose a start date and an end date.")
                    .into(),
            ),
        }
    }
}

impl ReceiptBody {
    fn into_input(self) -> ReceiptInput {
        ReceiptInput {
            organization_id: self.organization_id,
            receipt_date: self.receipt_date,
            cash_account_id: self.cash_account_id,
            amount: self.amount,
            reference: self.reference.unwrap_or_default(),
            description: self.description.unwrap_or_default(),
            allocations: self
                .allocations
                .unwrap_or_default()
                .into_iter()
                .map(AllocationBody::into_input)
                .collect(),
        }
    }
}

impl AllocationBody {
    fn into_input(self) -> AllocationInput {
        AllocationInput {
            invoice_id: self.invoice_id,
            amount: self.amount,
        }
    }
}

enum HttpError {
    InvalidRequest,
    AuthenticationRequired,
    Forbidden,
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
}

impl From<LedgerError> for HttpError {
    fn from(error: LedgerError) -> Self {
        match error {
            LedgerError::NotFound => Self::NotFound,
            LedgerError::Unavailable => Self::Unavailable,
            LedgerError::Validation(code, message) => Self::Validation { code, message },
            LedgerError::Conflict(code, message) => Self::Conflict { code, message },
        }
    }
}

impl IntoResponse for HttpError {
    fn into_response(self) -> axum::response::Response {
        let (status, body) = match self {
            Self::InvalidRequest => (
                StatusCode::BAD_REQUEST,
                serde_json::json!({"error": "invalid_request"}),
            ),
            Self::AuthenticationRequired => (
                StatusCode::UNAUTHORIZED,
                serde_json::json!({"error": "authentication_required"}),
            ),
            Self::Forbidden => (
                StatusCode::FORBIDDEN,
                serde_json::json!({"error": "forbidden"}),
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
            Self::Conflict { code, message } => (
                StatusCode::CONFLICT,
                serde_json::json!({"error": code, "message": message}),
            ),
        };
        (status, Json(body)).into_response()
    }
}
