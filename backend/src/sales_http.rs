use std::str::FromStr;

use axum::extract::{Path, Query, State};
use axum::http::{HeaderValue, StatusCode, header};
use axum::response::IntoResponse;
use axum::routing::{get, post};
use axum::{Json, Router};
use serde::Deserialize;
use uuid::Uuid;

use crate::access::{self, AccessError, RowFilter, Scope, View};
use crate::extract::CurrentAccount;
use crate::ledger::LedgerError;
use crate::sales::{
    self, AllocationInput, DocumentInput, DocumentKind, LineInput, PageFilter, ReceiptInput,
};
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
        .route("/companies/{company_id}/currencies", get(list_currencies))
        .route(
            "/companies/{company_id}/exchange-rates",
            get(suggest_exchange_rate).post(save_exchange_rate),
        )
        .route(
            "/companies/{company_id}/fx-accounts",
            axum::routing::put(save_fx_accounts),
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
            "/companies/{company_id}/invoice-rows",
            get(list_invoice_rows),
        )
        .route(
            "/companies/{company_id}/payable-invoices",
            get(list_payable_invoices),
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
            "/companies/{company_id}/invoices/{invoice_id}/record-payment",
            post(record_invoice_payment),
        )
        .route(
            "/companies/{company_id}/invoices/{invoice_id}/pdf",
            get(invoice_pdf),
        )
        .route("/companies/{company_id}/invoices.csv", get(invoices_csv))
        .route(
            "/companies/{company_id}/invoices.pdfs.zip",
            get(invoices_pdfs_zip),
        )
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
        .route(
            "/companies/{company_id}/reports/receivables-control",
            get(receivables_control),
        )
        .route(
            "/companies/{company_id}/reports/receivables-activity",
            get(activity),
        )
        .route(
            "/companies/{company_id}/reports/receivables-activity.csv",
            get(activity_csv),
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
            body.input_account_id,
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
            body.input_account_id,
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
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let filter = query.into_filter(&scope)?;
    Ok(Json(
        sales::list_quotations(&state.pool, company_id, filter).await?,
    ))
}

async fn create_quotation(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<DocumentBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<sales::Quotation>, HttpError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    scope
        .require_writable(&state.pool, body.vertical_id)
        .await?;
    Ok(Json(
        sales::create_quotation(
            &state.pool,
            company_id,
            account.id,
            &account.token_hash,
            body.into_input()?,
        )
        .await?,
    ))
}

async fn get_quotation(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, quotation_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<sales::Quotation>, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let document = sales::quotation(&state.pool, company_id, quotation_id).await?;
    scope.require_visible(document.vertical_id)?;
    Ok(Json(document))
}

async fn update_quotation(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, quotation_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<DocumentUpdate>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<sales::Quotation>, HttpError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(mut body) = body.map_err(|_| HttpError::InvalidRequest)?;
    let current = visible(&state, &scope, DocumentKind::Quotation, quotation_id).await?;
    body.document.vertical_id = body.document.vertical_id.or(current);
    scope
        .require_writable(&state.pool, body.document.vertical_id)
        .await?;
    Ok(Json(
        sales::update_quotation(
            &state.pool,
            company_id,
            account.id,
            &account.token_hash,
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
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    writable(&state, &scope, DocumentKind::Quotation, quotation_id).await?;
    Ok(Json(
        sales::issue_quotation(
            &state.pool,
            company_id,
            &account.token_hash,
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
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    visible(&state, &scope, DocumentKind::Quotation, quotation_id).await?;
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
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    visible(&state, &scope, DocumentKind::Quotation, quotation_id).await?;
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
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    writable(&state, &scope, DocumentKind::Quotation, quotation_id).await?;
    let ordered: bool = sqlx::query_scalar(
        "SELECT EXISTS (
            SELECT 1 FROM sales_orders
            WHERE company_id = $1 AND quotation_id = $2 AND state <> 'cancelled'
         )",
    )
    .bind(company_id)
    .bind(quotation_id)
    .fetch_one(&state.pool)
    .await
    .map_err(crate::ledger::database)?;
    if ordered {
        return Err(LedgerError::Validation(
            "quotation_has_order",
            "This quotation already has a sales order. Create the invoice from that order so the quantities stay linked.",
        )
        .into());
    }
    Ok(Json(
        sales::convert_quotation(
            &state.pool,
            company_id,
            &account.token_hash,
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
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let document = sales::quotation(&state.pool, company_id, quotation_id).await?;
    scope.require_visible(document.vertical_id)?;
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
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let mut filter = query.into_filter(&scope)?;
    filter.limit = 10_000;
    let page = sales::list_quotations(&state.pool, company_id, filter).await?;
    if page.next_cursor.is_some() {
        return Err(export_too_large());
    }
    Ok(csv_response(sales::quotations_csv(&page), "quotations.csv"))
}

async fn list_invoices(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<ListQuery>,
) -> Result<Json<sales::InvoicePage>, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let filter = query.into_filter(&scope)?;
    Ok(Json(
        sales::list_invoices(&state.pool, company_id, filter).await?,
    ))
}

async fn list_invoice_rows(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<ListQuery>,
) -> Result<axum::response::Response, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let filter = query.into_filter(&scope)?;
    let page = sales::list_invoice_rows(&state.pool, company_id, filter).await?;
    Ok((
        [(
            header::CACHE_CONTROL,
            HeaderValue::from_static("private, no-store"),
        )],
        Json(page),
    )
        .into_response())
}

async fn create_invoice(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<DocumentBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<sales::Invoice>, HttpError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    scope
        .require_writable(&state.pool, body.vertical_id)
        .await?;
    Ok(Json(
        sales::create_invoice(
            &state.pool,
            company_id,
            account.id,
            &account.token_hash,
            body.into_input()?,
        )
        .await?,
    ))
}

async fn get_invoice(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, invoice_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<sales::Invoice>, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let document = sales::invoice(&state.pool, company_id, invoice_id).await?;
    scope.require_visible(document.vertical_id)?;
    Ok(Json(document))
}

async fn update_invoice(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, invoice_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<DocumentUpdate>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<sales::Invoice>, HttpError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(mut body) = body.map_err(|_| HttpError::InvalidRequest)?;
    let current = visible(&state, &scope, DocumentKind::Invoice, invoice_id).await?;
    body.document.vertical_id = body.document.vertical_id.or(current);
    scope
        .require_writable(&state.pool, body.document.vertical_id)
        .await?;
    Ok(Json(
        sales::update_invoice(
            &state.pool,
            company_id,
            account.id,
            &account.token_hash,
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
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    writable(&state, &scope, DocumentKind::Invoice, invoice_id).await?;
    let invoice = sales::issue_invoice(
        &state.pool,
        company_id,
        &account.token_hash,
        invoice_id,
        body.version,
        &body.idempotency_key,
    )
    .await?;
    if let Err(error) = crate::recurring_projects::sync_company(&state.pool, company_id).await {
        tracing::warn!(?error, "rent reminder sync failed");
    }
    Ok(Json(invoice))
}

async fn cancel_invoice(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, invoice_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<VersionBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<sales::Invoice>, HttpError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    visible(&state, &scope, DocumentKind::Invoice, invoice_id).await?;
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

async fn record_invoice_payment(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, invoice_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<InvoicePaymentBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<sales::Receipt>, HttpError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    writable(&state, &scope, DocumentKind::Invoice, invoice_id).await?;
    Ok(Json(
        sales::record_invoice_payment(
            &state.pool,
            company_id,
            &account.token_hash,
            invoice_id,
            &body.idempotency_key,
            &body.receipt_date,
            body.cash_account_id,
            &body.amount,
            body.reference.as_deref().unwrap_or(""),
            body.description.as_deref().unwrap_or(""),
            body.organization_id,
            body.allocations
                .into_iter()
                .map(AllocationBody::into_input)
                .collect(),
            body.settlement_rate,
            body.settlement_rate_date,
            body.settlement_rate_source,
            body.settlement_rate_note,
            body.bank_fee,
        )
        .await?,
    ))
}

async fn invoice_pdf(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, invoice_id)): Path<(Uuid, Uuid)>,
) -> Result<axum::response::Response, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let document = sales::invoice(&state.pool, company_id, invoice_id).await?;
    scope.require_visible(document.vertical_id)?;
    Ok(pdf_response(sales::invoice_pdf(&document), "invoice.pdf"))
}

async fn invoices_csv(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<ListQuery>,
) -> Result<axum::response::Response, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let mut filter = query.into_filter(&scope)?;
    filter.limit = 10_000;
    let page = sales::list_invoices(&state.pool, company_id, filter).await?;
    if page.next_cursor.is_some() {
        return Err(export_too_large());
    }
    Ok(csv_response(sales::invoices_csv(&page), "invoices.csv"))
}

/// One zip of invoice PDFs for the current list filters. Built on the server so
/// the browser does not fetch and render each branded PDF one by one.
async fn invoices_pdfs_zip(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<ListQuery>,
) -> Result<axum::response::Response, HttpError> {
    use std::collections::HashSet;
    use std::io::Write;

    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let mut filter = query.into_filter(&scope)?;
    filter.limit = 10_000;
    let page = sales::list_invoices(&state.pool, company_id, filter).await?;
    if page.next_cursor.is_some() {
        return Err(export_too_large());
    }
    if page.invoices.is_empty() {
        return Err(
            LedgerError::Validation("no_invoices", "There are no invoices to download.").into(),
        );
    }

    let mut archive = zip::ZipWriter::new(std::io::Cursor::new(Vec::new()));
    let options =
        zip::write::SimpleFileOptions::default().compression_method(zip::CompressionMethod::Stored);
    let mut used_names = HashSet::new();
    for row in &page.invoices {
        let document = sales::invoice(&state.pool, company_id, row.id).await?;
        scope.require_visible(document.vertical_id)?;
        let pdf = sales::invoice_pdf(&document);
        let name = unique_invoice_pdf_name(row.document_number.as_deref(), row.id, &mut used_names);
        archive
            .start_file(&name, options)
            .map_err(|_| HttpError::Unavailable)?;
        archive
            .write_all(&pdf)
            .map_err(|_| HttpError::Unavailable)?;
    }
    let cursor = archive.finish().map_err(|_| HttpError::Unavailable)?;
    Ok(axum::response::Response::builder()
        .header(header::CONTENT_TYPE, "application/zip")
        .header(
            header::CONTENT_DISPOSITION,
            "attachment; filename=\"sales-invoices.zip\"",
        )
        .body(axum::body::Body::from(cursor.into_inner()))
        .map_err(|_| HttpError::Unavailable)?)
}

fn unique_invoice_pdf_name(
    document_number: Option<&str>,
    id: Uuid,
    used: &mut std::collections::HashSet<String>,
) -> String {
    let raw = document_number
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .unwrap_or("");
    let stem = if raw.is_empty() {
        id.to_string()
    } else {
        raw.chars()
            .map(|ch| match ch {
                '/' | '\\' | ':' | '*' | '?' | '"' | '<' | '>' | '|' => '_',
                _ => ch,
            })
            .collect::<String>()
    };
    let mut name = format!("{stem}.pdf");
    let mut suffix = 2;
    while !used.insert(name.clone()) {
        name = format!("{stem}-{suffix}.pdf");
        suffix += 1;
    }
    name
}

async fn list_payable_invoices(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<ListQuery>,
) -> Result<Json<sales::PayableInvoicePage>, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let filter = query.into_filter(&scope)?;
    Ok(Json(
        sales::list_payable_invoices(&state.pool, company_id, filter).await?,
    ))
}

async fn list_receipts(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<ListQuery>,
) -> Result<Json<sales::ReceiptPage>, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let filter = query.into_filter(&scope)?;
    Ok(Json(
        sales::list_receipts(&state.pool, company_id, filter).await?,
    ))
}

async fn post_receipt(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<ReceiptBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<sales::Receipt>, HttpError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    let key = body.idempotency_key.clone();
    let mut input = body.into_input();
    if input.vertical_id.is_none() && !input.group_numbering && !input.allocations.is_empty() {
        let invoice_ids: Vec<Uuid> = input
            .allocations
            .iter()
            .map(|allocation| allocation.invoice_id)
            .collect();
        input.vertical_id =
            sales::vertical_shared_by_invoices(&state.pool, company_id, &invoice_ids).await?;
    }
    scope
        .require_writable(&state.pool, input.vertical_id)
        .await?;
    let receipt =
        sales::post_receipt(&state.pool, company_id, &account.token_hash, &key, input).await?;
    if let Err(error) = crate::recurring_projects::sync_company(&state.pool, company_id).await {
        tracing::warn!(?error, "rent reminder sync failed");
    }
    Ok(Json(receipt))
}

async fn get_receipt(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, receipt_id)): Path<(Uuid, Uuid)>,
) -> Result<Json<sales::Receipt>, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let document = sales::receipt(&state.pool, company_id, receipt_id).await?;
    scope.require_visible(document.vertical_id)?;
    Ok(Json(document))
}

async fn allocate_receipt(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, receipt_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<AllocateBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<sales::Receipt>, HttpError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    writable(&state, &scope, DocumentKind::Receipt, receipt_id).await?;
    let receipt = sales::allocate_receipt(
        &state.pool,
        company_id,
        &account.token_hash,
        receipt_id,
        &body.idempotency_key,
        &body.allocation_date,
        body.allocations
            .into_iter()
            .map(AllocationBody::into_input)
            .collect(),
    )
    .await?;
    if let Err(error) = crate::recurring_projects::sync_company(&state.pool, company_id).await {
        tracing::warn!(?error, "rent reminder sync failed");
    }
    Ok(Json(receipt))
}

async fn reverse_receipt(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, receipt_id)): Path<(Uuid, Uuid)>,
    body: Result<Json<ReverseBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<sales::Receipt>, HttpError> {
    let scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    visible(&state, &scope, DocumentKind::Receipt, receipt_id).await?;
    Ok(Json(
        sales::reverse_receipt(
            &state.pool,
            company_id,
            &account.token_hash,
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
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let document = sales::receipt(&state.pool, company_id, receipt_id).await?;
    scope.require_visible(document.vertical_id)?;
    Ok(pdf_response(sales::receipt_pdf(&document), "receipt.pdf"))
}

async fn receipts_csv(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<ListQuery>,
) -> Result<axum::response::Response, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let mut filter = query.into_filter(&scope)?;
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
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let (filter, label) = scope.report_filter(View::parse(query.vertical.as_deref())?)?;
    let (from, to) = query.required_range()?;
    let mut report = sales::statement(
        &state.pool,
        company_id,
        organization_id,
        &from,
        &to,
        query.cursor.as_deref(),
        query.limit.unwrap_or(25),
        &filter,
    )
    .await?;
    report.scope = Some(label);
    Ok(Json(report))
}

async fn statement_csv(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path((company_id, organization_id)): Path<(Uuid, Uuid)>,
    Query(query): Query<RangeQuery>,
) -> Result<axum::response::Response, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let (filter, label) = scope.report_filter(View::parse(query.vertical.as_deref())?)?;
    let (from, to) = query.required_range()?;
    let csv = sales::statement_csv(
        &state.pool,
        company_id,
        organization_id,
        &from,
        &to,
        &filter,
    )
    .await?;
    Ok(csv_response(scoped_csv(&label, csv), "statement.csv"))
}

async fn aging(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<AsOfQuery>,
) -> Result<Json<sales::AgingReport>, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let (filter, label) = scope.report_filter(View::parse(query.vertical.as_deref())?)?;
    let as_of = query.as_of.as_deref().unwrap_or("");
    let mut report = sales::aging_report(
        &state.pool,
        company_id,
        query.organization_id,
        as_of,
        query.cursor.as_deref(),
        query.limit.unwrap_or(25),
        &filter,
    )
    .await?;
    report.scope = Some(label);
    Ok(Json(report))
}

async fn aging_csv(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<AsOfQuery>,
) -> Result<axum::response::Response, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let (filter, label) = scope.report_filter(View::parse(query.vertical.as_deref())?)?;
    let as_of = query.as_of.as_deref().unwrap_or("");
    let csv = sales::aging_csv(
        &state.pool,
        company_id,
        query.organization_id,
        as_of,
        &filter,
    )
    .await?;
    Ok(csv_response(
        scoped_csv(&label, csv),
        "receivables-aging.csv",
    ))
}

async fn reconciliation(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<AsOfQuery>,
) -> Result<Json<sales::Reconciliation>, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let (filter, label) = scope.report_filter(View::parse(query.vertical.as_deref())?)?;
    let as_of = query.as_of.as_deref().unwrap_or("");
    let mut report = sales::reconciliation(&state.pool, company_id, as_of, &filter).await?;
    report.scope = Some(label);
    Ok(Json(report))
}

async fn receivables_control(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<AsOfQuery>,
) -> Result<Json<crate::party_reconciliation::ControlReconciliation>, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let (filter, label) = scope.report_filter(View::parse(query.vertical.as_deref())?)?;
    let mut report = crate::party_reconciliation::reconcile(
        &state.pool,
        company_id,
        crate::party_reconciliation::Ledger::Receivables,
        query.as_of.as_deref().unwrap_or(""),
        &filter,
    )
    .await?;
    report.scope = Some(label);
    Ok(Json(report))
}

async fn activity(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<ActivityQuery>,
) -> Result<axum::response::Response, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let (filter, label) = scope.report_filter(View::parse(query.vertical.as_deref())?)?;
    let mut page = sales::activity_page(
        &state.pool,
        company_id,
        sales::ActivityFilter {
            organization_id: query.organization_id,
            document_type: query.document_type.as_deref(),
            document_status: query.document_status.as_deref(),
            settlement: query.settlement.as_deref(),
            overdue: query.overdue,
            from: query.from.as_deref(),
            to: query.to.as_deref(),
            view: query.view.as_deref().unwrap_or("recent"),
            as_of: query.as_of.as_deref().unwrap_or(""),
            query: query.q.as_deref(),
            cursor: query.cursor.as_deref(),
            limit: query.limit.unwrap_or(25),
            vertical: &filter,
        },
    )
    .await?;
    page.scope = Some(label);
    Ok(private_json(Json(page)))
}

async fn activity_csv(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<ActivityQuery>,
) -> Result<axum::response::Response, HttpError> {
    let scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let (filter, label) = scope.report_filter(View::parse(query.vertical.as_deref())?)?;
    let mut page = sales::activity_page(
        &state.pool,
        company_id,
        sales::ActivityFilter {
            organization_id: query.organization_id,
            document_type: query.document_type.as_deref(),
            document_status: query.document_status.as_deref(),
            settlement: query.settlement.as_deref(),
            overdue: query.overdue,
            from: query.from.as_deref(),
            to: query.to.as_deref(),
            view: query.view.as_deref().unwrap_or("recent"),
            as_of: query.as_of.as_deref().unwrap_or(""),
            query: query.q.as_deref(),
            cursor: None,
            limit: 10_000,
            vertical: &filter,
        },
    )
    .await?;
    if page.next_cursor.is_some() {
        return Err(export_too_large());
    }
    page.scope = Some(label.clone());
    Ok(csv_response(
        scoped_csv(&label, sales::activity_csv(&page)),
        "receivables-activity.csv",
    ))
}

fn private_json<T: serde::Serialize>(body: Json<T>) -> axum::response::Response {
    (
        [
            (
                header::CACHE_CONTROL,
                HeaderValue::from_static("private, no-store"),
            ),
            (
                header::HeaderName::from_static("cdn-cache-control"),
                HeaderValue::from_static("no-store"),
            ),
        ],
        body,
    )
        .into_response()
}

#[derive(Deserialize)]
struct RateQuery {
    code: String,
    date: String,
}

#[derive(Deserialize)]
struct RateBody {
    currency_code: String,
    rate_date: String,
    source_name: String,
    bhd_per_unit: String,
    source_note: String,
    coverage_note: String,
}

#[derive(Deserialize)]
struct FxAccountsBody {
    gain_account_id: Uuid,
    loss_account_id: Uuid,
}

async fn list_currencies(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
) -> Result<Json<serde_json::Value>, HttpError> {
    let _scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let currencies = crate::currencies::catalogue()
        .into_iter()
        .map(|item| {
            serde_json::json!({
                "code": item.code,
                "numeric": item.numeric,
                "name": item.name,
                "minor_units": item.minor_units,
                "kind": item.kind,
                "selectable": item.selectable,
                "detail": item.detail
            })
        })
        .collect::<Vec<_>>();
    Ok(Json(serde_json::json!({
        "accounting_currency": "BHD",
        "list_one_published": crate::iso4217::LIST_ONE_PUBLISHED,
        "list_three_published": crate::iso4217::LIST_THREE_PUBLISHED,
        "bhd": crate::currencies::describe("BHD"),
        "currencies": currencies
    })))
}

async fn suggest_exchange_rate(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<RateQuery>,
) -> Result<Json<serde_json::Value>, HttpError> {
    let _scope = authorize(&state, &account, company_id, "read_ledger").await?;
    let code = query.code.trim().to_ascii_uppercase();
    let row = sqlx::query_as::<_, (String, String, String, String)>(
        "SELECT bhd_per_unit::text, source_name, source_note, coverage_note
         FROM exchange_rate_quotes
         WHERE company_id = $1 AND currency_code = $2 AND rate_date = $3::date
         ORDER BY created_at DESC LIMIT 1",
    )
    .bind(company_id)
    .bind(&code)
    .bind(&query.date)
    .fetch_optional(&state.pool)
    .await
    .map_err(crate::ledger::database)?;
    let Some((rate, source, note, coverage)) = row else {
        return Ok(Json(serde_json::json!({
            "currency_code": code,
            "rate_date": query.date,
            "rate": null,
            "origin": "unavailable",
            "automatic_source": null,
            "distinction": "A saved quote is a rate stored for this company and date. A rate typed on a document is a manual entry. No automatic rate source is connected.",
            "coverage": crate::fx::quote_coverage()
        })));
    };
    let parsed =
        rust_decimal::Decimal::from_str(&rate).map_err(|_| crate::fx::invalid("exchange_rate"))?;
    Ok(Json(serde_json::json!({
        "currency_code": code,
        "rate_date": query.date,
        "rate": crate::currencies::format_rate(parsed),
        "direction": crate::currencies::direction(&code, parsed),
        "source_name": source,
        "source_note": note,
        "origin": "saved_quote",
        "automatic_source": null,
        "distinction": "A saved quote is a rate stored for this company and date. A rate typed on a document is a manual entry. No automatic rate source is connected.",
        "coverage": coverage
    })))
}

async fn save_exchange_rate(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<RateBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<serde_json::Value>, HttpError> {
    let _scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    let code = body.currency_code.trim().to_ascii_uppercase();
    let entry =
        crate::currencies::find(&code).ok_or_else(|| crate::fx::invalid("unknown_currency"))?;
    if entry.kind != crate::iso4217::Kind::Ordinary || code == "BHD" {
        return Err(crate::fx::invalid("not_a_currency").into());
    }
    let rate = crate::currencies::parse_rate(&body.bhd_per_unit).map_err(crate::fx::invalid)?;
    sqlx::query(
        "INSERT INTO exchange_rate_quotes (
            company_id, currency_code, rate_date, source_name, bhd_per_unit, source_note, coverage_note
         ) VALUES ($1, $2, $3::date, $4, $5::numeric, $6, $7)
         ON CONFLICT (company_id, currency_code, rate_date, source_name)
         DO UPDATE SET bhd_per_unit = EXCLUDED.bhd_per_unit,
                       source_note = EXCLUDED.source_note,
                       coverage_note = EXCLUDED.coverage_note",
    )
    .bind(company_id)
    .bind(&code)
    .bind(body.rate_date.trim())
    .bind(body.source_name.trim())
    .bind(crate::currencies::format_rate(rate))
    .bind(body.source_note.trim())
    .bind(body.coverage_note.trim())
    .execute(&state.pool)
    .await
    .map_err(crate::ledger::database)?;
    Ok(Json(serde_json::json!({
        "currency_code": code,
        "rate": crate::currencies::format_rate(rate),
        "direction": crate::currencies::direction(&code, rate),
        "origin": "manual_quote",
        "automatic_source": null,
        "saved": true
    })))
}

async fn save_fx_accounts(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    body: Result<Json<FxAccountsBody>, axum::extract::rejection::JsonRejection>,
) -> Result<Json<serde_json::Value>, HttpError> {
    let _scope = authorize(&state, &account, company_id, "write_journals").await?;
    let Json(body) = body.map_err(|_| HttpError::InvalidRequest)?;
    sqlx::query(
        "INSERT INTO company_fx_accounts (company_id, gain_account_id, loss_account_id)
         VALUES ($1, $2, $3)
         ON CONFLICT (company_id) DO UPDATE
         SET gain_account_id = EXCLUDED.gain_account_id,
             loss_account_id = EXCLUDED.loss_account_id",
    )
    .bind(company_id)
    .bind(body.gain_account_id)
    .bind(body.loss_account_id)
    .execute(&state.pool)
    .await
    .map_err(crate::ledger::database)?;
    Ok(Json(serde_json::json!({ "saved": true })))
}

async fn authorize(
    state: &ApiState,
    account: &crate::session::Account,
    company_id: Uuid,
    permission: &str,
) -> Result<Scope, HttpError> {
    Ok(access::scope(&state.pool, account.id, company_id, permission).await?)
}

async fn visible(
    state: &ApiState,
    scope: &Scope,
    kind: DocumentKind,
    document_id: Uuid,
) -> Result<Option<Uuid>, HttpError> {
    let vertical =
        sales::document_vertical(&state.pool, scope.company_id, kind, document_id).await?;
    scope.require_visible(vertical)?;
    Ok(vertical)
}

async fn writable(
    state: &ApiState,
    scope: &Scope,
    kind: DocumentKind,
    document_id: Uuid,
) -> Result<(), HttpError> {
    let vertical =
        sales::document_vertical(&state.pool, scope.company_id, kind, document_id).await?;
    scope.require_visible(vertical)?;
    Ok(scope.require_writable(&state.pool, vertical).await?)
}

fn scoped_csv(label: &access::ReportScope, csv: String) -> String {
    format!("scope,{},complete,{}\n{}", label.kind, label.complete, csv)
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
    #[serde(default)]
    input_account_id: Option<Uuid>,
}

#[derive(Deserialize)]
struct TaxCodeUpdate {
    name: String,
    active: bool,
    /// Adds the missing input VAT account to a standard code. An account that
    /// is already set is not replaced.
    #[serde(default)]
    input_account_id: Option<Uuid>,
}

#[derive(Deserialize)]
struct ListQuery {
    state: Option<String>,
    organization_id: Option<Uuid>,
    from: Option<String>,
    to: Option<String>,
    cursor: Option<String>,
    limit: Option<i64>,
    vertical: Option<String>,
    search: Option<String>,
    sort: Option<String>,
}

impl ListQuery {
    fn into_filter(self, scope: &Scope) -> Result<PageFilter<'static>, HttpError> {
        let vertical: RowFilter = scope.list_filter(View::parse(self.vertical.as_deref())?)?;
        Ok(PageFilter {
            state: self.state.map(|value| value.leak() as &str),
            organization_id: self.organization_id,
            from: self.from.map(|value| value.leak() as &str),
            to: self.to.map(|value| value.leak() as &str),
            cursor: self.cursor.map(|value| value.leak() as &str),
            limit: self.limit.unwrap_or(25),
            vertical,
            search: crate::api_error::like_pattern(self.search.as_deref()),
            sort: self.sort.map(|value| value.leak() as &str),
        })
    }
}

#[derive(Deserialize)]
struct DocumentBody {
    vertical_id: Option<Uuid>,
    #[serde(default)]
    group_numbering: bool,
    #[serde(default)]
    vertical_code: Option<String>,
    organization_id: Uuid,
    contact_id: Option<Uuid>,
    document_date: String,
    secondary_date: Option<String>,
    reference: Option<String>,
    description: Option<String>,
    operation_reference: Option<String>,
    lines: Vec<LineBody>,
    idempotency_key: Option<String>,
    #[serde(default)]
    bank_account_id: Option<Uuid>,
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
    /// Saves the invoice project in the same request. Absent leaves the stored project.
    #[serde(default)]
    link_job: bool,
    #[serde(default)]
    job_id: Option<Uuid>,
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
    #[serde(default)]
    unit: String,
    unit_price: String,
    discount_kind: String,
    discount_value: String,
    tax_code_id: Uuid,
    revenue_account_id: Option<Uuid>,
}

impl DocumentBody {
    fn into_input(self) -> Result<DocumentInput, HttpError> {
        Ok(DocumentInput {
            vertical_id: self.vertical_id,
            group_numbering: self.group_numbering,
            vertical_code: self.vertical_code,
            organization_id: self.organization_id,
            contact_id: self.contact_id,
            document_date: self.document_date,
            secondary_date: self.secondary_date,
            reference: self.reference.unwrap_or_default(),
            description: self.description.unwrap_or_default(),
            operation_reference: self.operation_reference.unwrap_or_default(),
            idempotency_key: self.idempotency_key,
            bank_account_id: self.bank_account_id,
            currency: crate::currencies::CurrencyInput {
                code: self.currency_code.unwrap_or_else(|| "BHD".to_owned()),
                accounting_rate: self.accounting_rate,
                vat_rate: self.vat_rate,
                rate_date: self.rate_date,
                rate_source: self.rate_source,
                rate_note: self.rate_note,
                supply_date: self.supply_date,
                tax_point_date: self.tax_point_date,
                settlement_rate: None,
                settlement_rate_date: None,
                settlement_rate_source: None,
                settlement_rate_note: None,
            },
            link_job: self.link_job,
            job_id: self.job_id,
            lines: self
                .lines
                .into_iter()
                .map(|line| LineInput {
                    description: line.description,
                    quantity: line.quantity,
                    unit: line.unit,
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
struct InvoicePaymentBody {
    idempotency_key: String,
    receipt_date: String,
    cash_account_id: Uuid,
    amount: String,
    reference: Option<String>,
    description: Option<String>,
    organization_id: Option<Uuid>,
    #[serde(default)]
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

#[derive(Deserialize)]
struct ReceiptBody {
    idempotency_key: String,
    vertical_id: Option<Uuid>,
    #[serde(default)]
    group_numbering: bool,
    organization_id: Uuid,
    receipt_date: String,
    cash_account_id: Uuid,
    amount: String,
    reference: Option<String>,
    description: Option<String>,
    allocations: Option<Vec<AllocationBody>>,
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

#[derive(Deserialize)]
struct AllocationBody {
    invoice_id: Uuid,
    amount: String,
    #[serde(default)]
    foreign_amount: Option<String>,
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
    vertical: Option<String>,
}

#[derive(Deserialize)]
struct ActivityQuery {
    organization_id: Option<Uuid>,
    document_type: Option<String>,
    document_status: Option<String>,
    settlement: Option<String>,
    overdue: Option<bool>,
    from: Option<String>,
    to: Option<String>,
    view: Option<String>,
    as_of: Option<String>,
    q: Option<String>,
    cursor: Option<String>,
    limit: Option<i64>,
    vertical: Option<String>,
}

#[derive(Deserialize)]
struct AsOfQuery {
    as_of: Option<String>,
    organization_id: Option<Uuid>,
    cursor: Option<String>,
    limit: Option<i64>,
    vertical: Option<String>,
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
            vertical_id: self.vertical_id,
            group_numbering: self.group_numbering,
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
            settlement_rate: self.settlement_rate,
            settlement_rate_date: self.settlement_rate_date,
            settlement_rate_source: self.settlement_rate_source,
            settlement_rate_note: self.settlement_rate_note,
            bank_fee: self.bank_fee,
        }
    }
}

impl AllocationBody {
    fn into_input(self) -> AllocationInput {
        AllocationInput {
            invoice_id: self.invoice_id,
            amount: self.amount,
            foreign_amount: self.foreign_amount,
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

impl IntoResponse for HttpError {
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
