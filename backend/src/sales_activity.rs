use std::str::FromStr;

use rust_decimal::Decimal;
use sqlx::PgPool;
use uuid::Uuid;

use crate::ledger::{self, LedgerError};
use crate::money::format_bhd;
use crate::sales::{ActivityFilter, ActivityPage, ActivityRow, ActivitySummary};

const SUMMARY_NOTE: &str = "Open invoice amount is the unpaid portion of issued invoices. It is not the receivables control balance. Net customer receivable adds open additional charges and customer opening balances, then subtracts unapplied receipts and available credits. A credit is not a cash receipt.";

pub async fn activity_page(
    pool: &PgPool,
    company_id: Uuid,
    filter: ActivityFilter<'_>,
) -> Result<ActivityPage, LedgerError> {
    let as_of = if filter.as_of.is_empty() {
        super::current_date(pool).await?
    } else {
        ledger::parse_date(filter.as_of)?
    };
    let (from, to) = super::optional_range(filter.from, filter.to)?;
    let view = match filter.view {
        "recent" | "outstanding" => filter.view,
        _ => {
            return Err(LedgerError::Validation(
                "activity_view",
                "Choose recent activity or outstanding.",
            ));
        }
    };
    let document_type = allowed(
        filter.document_type,
        &[
            "invoice", "receipt", "credit", "charge", "refund", "opening",
        ],
        "document_type",
        "Choose a document type from the list.",
    )?;
    let document_status = allowed(
        filter.document_status,
        &["draft", "issued", "cancelled", "posted", "reversed"],
        "document_status",
        "Choose a document status from the list.",
    )?;
    let settlement = allowed(
        filter.settlement,
        &[
            "unpaid",
            "part_paid",
            "paid",
            "part_credited",
            "credited",
            "part_settled",
            "settled",
            "on_account",
            "part_allocated",
            "allocated",
            "available",
            "applied",
            "draft",
            "cancelled",
            "posted",
            "reversed",
        ],
        "settlement",
        "Choose a settlement status from the list.",
    )?;
    let query = clean_query(filter.query)?;
    let (cursor_date, cursor_time, cursor_id) = decode_cursor(filter.cursor)?;
    let limit = filter.limit.clamp(1, 10_000);
    let rows = sqlx::query_as::<_, ActivitySql>(ACTIVITY_SQL)
        .bind(company_id)
        .bind(filter.organization_id)
        .bind(filter.vertical.ids.clone())
        .bind(filter.vertical.unassigned)
        .bind(&as_of)
        .bind(from)
        .bind(to)
        .bind(document_type)
        .bind(document_status)
        .bind(settlement)
        .bind(filter.overdue)
        .bind(view)
        .bind(query)
        .bind(cursor_date)
        .bind(cursor_time)
        .bind(cursor_id)
        .bind(limit)
        .fetch_all(pool)
        .await
        .map_err(ledger::database)?;
    let next_cursor = if rows.len() as i64 == limit {
        rows.last()
            .map(|row| format!("{}|{}|{}", row.document_date, row.created_at, row.id))
    } else {
        None
    };
    let summary = summary(
        pool,
        company_id,
        filter.organization_id,
        &as_of,
        filter.vertical,
    )
    .await?;
    let reconciliation =
        match super::reports::reconciliation(pool, company_id, &as_of, filter.vertical).await {
            Ok(report) => Some(report),
            Err(LedgerError::Validation("receivable_required", _)) => None,
            Err(error) => return Err(error),
        };
    Ok(ActivityPage {
        rows: rows.into_iter().map(ActivitySql::into_row).collect(),
        next_cursor,
        summary,
        reconciliation,
        scope: None,
    })
}

pub fn activity_csv(page: &ActivityPage) -> String {
    let mut csv = String::from(
        "date,type,number,reference,customer,total,allocated_receipts,credits,outstanding,status,settlement,overdue\n",
    );
    for row in &page.rows {
        csv.push_str(&format!(
            "{},{},{},{},{},{},{},{},{},{},{},{}\n",
            row.document_date,
            row.document_type,
            super::csv_cell(&row.document_number),
            super::csv_cell(&row.reference),
            super::csv_cell(&row.customer_name),
            row.total,
            row.allocated_receipts,
            row.credits,
            row.outstanding,
            row.state,
            row.settlement,
            row.overdue
        ));
    }
    let summary = &page.summary;
    csv.push_str(&format!(
        "\nas_of,{}\nopen_invoice_amount,{}\noverdue_invoice_amount,{}\nunapplied_customer_receipts,{}\navailable_customer_credits,{}\nopen_additional_charges,{}\nopen_party_openings,{}\nnet_customer_receivable,{}\n",
        summary.as_of,
        summary.open_invoice_amount,
        summary.overdue_invoice_amount,
        summary.unapplied_customer_receipts,
        summary.available_customer_credits,
        summary.open_additional_charges,
        summary.open_party_openings,
        summary.net_customer_receivable
    ));
    csv
}

#[derive(sqlx::FromRow)]
struct ActivitySql {
    id: Uuid,
    document_type: String,
    document_date: String,
    created_at: String,
    document_number: String,
    reference: String,
    customer_name: String,
    organization_id: Uuid,
    total: String,
    allocated_receipts: String,
    credits: String,
    outstanding: String,
    state: String,
    settlement: String,
    overdue: bool,
    due_date: Option<String>,
}

impl ActivitySql {
    fn into_row(self) -> ActivityRow {
        ActivityRow {
            id: self.id,
            document_type: self.document_type,
            document_date: self.document_date,
            document_number: self.document_number,
            reference: self.reference,
            customer_name: self.customer_name,
            organization_id: self.organization_id,
            total: money(&self.total),
            allocated_receipts: money(&self.allocated_receipts),
            credits: money(&self.credits),
            outstanding: money(&self.outstanding),
            state: self.state,
            settlement: self.settlement,
            overdue: self.overdue,
            due_date: self.due_date,
        }
    }
}

async fn summary(
    pool: &PgPool,
    company_id: Uuid,
    organization_id: Option<Uuid>,
    as_of: &str,
    vertical: &crate::access::RowFilter,
) -> Result<ActivitySummary, LedgerError> {
    let row = sqlx::query_as::<_, (String, String, String, String, String, String)>(SUMMARY_SQL)
        .bind(company_id)
        .bind(as_of)
        .bind(organization_id)
        .bind(vertical.ids.clone())
        .bind(vertical.unassigned)
        .fetch_one(pool)
        .await
        .map_err(ledger::database)?;
    let open_invoices = parse(&row.0);
    let overdue = parse(&row.1);
    let receipts = parse(&row.2);
    let credits = parse(&row.3);
    let charges = parse(&row.4);
    let openings = parse(&row.5);
    let net = open_invoices + charges + openings - receipts - credits;
    Ok(ActivitySummary {
        as_of: as_of.to_owned(),
        open_invoice_amount: format_bhd(open_invoices),
        overdue_invoice_amount: format_bhd(overdue),
        unapplied_customer_receipts: format_bhd(receipts),
        available_customer_credits: format_bhd(credits),
        open_additional_charges: format_bhd(charges),
        open_party_openings: format_bhd(openings),
        net_customer_receivable: format_bhd(net),
        note: SUMMARY_NOTE.to_owned(),
    })
}

fn money(value: &str) -> String {
    format_bhd(parse(value))
}

fn parse(value: &str) -> Decimal {
    Decimal::from_str(value.trim()).unwrap_or(Decimal::ZERO)
}

fn allowed(
    value: Option<&str>,
    choices: &[&str],
    code: &'static str,
    message: &'static str,
) -> Result<Option<String>, LedgerError> {
    let Some(value) = value.map(str::trim).filter(|value| !value.is_empty()) else {
        return Ok(None);
    };
    if choices.contains(&value) {
        Ok(Some(value.to_owned()))
    } else {
        Err(LedgerError::Validation(code, message))
    }
}

fn clean_query(value: Option<&str>) -> Result<Option<String>, LedgerError> {
    let Some(value) = value.map(str::trim).filter(|value| !value.is_empty()) else {
        return Ok(None);
    };
    if value.chars().count() > 80 {
        return Err(LedgerError::Validation(
            "search",
            "Search text can be at most 80 characters.",
        ));
    }
    Ok(Some(value.to_owned()))
}

type CursorParts = (Option<String>, Option<String>, Option<Uuid>);

fn decode_cursor(cursor: Option<&str>) -> Result<CursorParts, LedgerError> {
    let Some(cursor) = cursor else {
        return Ok((None, None, None));
    };
    let Some((rest, id)) = cursor.rsplit_once('|') else {
        return Err(invalid_cursor());
    };
    let Some((date, time)) = rest.split_once('|') else {
        return Err(invalid_cursor());
    };
    let id = Uuid::parse_str(id).map_err(|_| invalid_cursor())?;
    ledger::parse_date(date)?;
    Ok((Some(date.to_owned()), Some(time.to_owned()), Some(id)))
}

fn invalid_cursor() -> LedgerError {
    LedgerError::Validation("invalid_cursor", "The page cursor is not valid.")
}

const ACTIVITY_SQL: &str = "
SELECT id, document_type, document_date::text AS document_date, created_at::text AS created_at,
       document_number, reference, customer_name, organization_id,
       total::text AS total, allocated_receipts::text AS allocated_receipts,
       credits::text AS credits, outstanding::text AS outstanding, state, settlement, overdue,
       due_date::text AS due_date
FROM (
    SELECT id, document_type, document_date, created_at, document_number, reference, customer_name,
           organization_id, total, allocated_receipts, credits, outstanding, state, due_date,
           CASE
             WHEN document_type = 'invoice' AND state <> 'issued' THEN state
             WHEN document_type = 'invoice' AND outstanding = 0 AND credits > 0 AND allocated_receipts = 0 THEN 'credited'
             WHEN document_type = 'invoice' AND outstanding = 0 AND credits > 0 THEN 'settled'
             WHEN document_type = 'invoice' AND outstanding = 0 THEN 'paid'
             WHEN document_type = 'invoice' AND outstanding < total AND credits > 0 AND allocated_receipts = 0 THEN 'part_credited'
             WHEN document_type = 'invoice' AND outstanding < total AND credits > 0 THEN 'part_settled'
             WHEN document_type = 'invoice' AND outstanding < total THEN 'part_paid'
             WHEN document_type = 'invoice' THEN 'unpaid'
             WHEN document_type = 'receipt' AND state <> 'posted' THEN state
             WHEN document_type = 'receipt' AND outstanding = total THEN 'on_account'
             WHEN document_type = 'receipt' AND outstanding = 0 THEN 'allocated'
             WHEN document_type = 'receipt' THEN 'part_allocated'
             WHEN document_type = 'credit' AND state <> 'posted' THEN state
             WHEN document_type = 'credit' AND outstanding = 0 THEN 'applied'
             WHEN document_type = 'credit' THEN 'available'
             WHEN document_type IN ('charge', 'opening') AND state <> 'posted' THEN state
             WHEN document_type IN ('charge', 'opening') AND outstanding = 0 THEN 'paid'
             WHEN document_type IN ('charge', 'opening') AND outstanding < total THEN 'part_paid'
             WHEN document_type IN ('charge', 'opening') THEN 'unpaid'
             ELSE state
           END AS settlement,
           CASE
             WHEN document_type IN ('invoice', 'charge', 'opening')
              AND outstanding > 0 AND due_date IS NOT NULL AND due_date < $5::date
              AND state IN ('issued', 'posted') THEN true
             ELSE false
           END AS overdue
    FROM (
        SELECT i.id, 'invoice'::text AS document_type, i.invoice_date AS document_date, i.created_at,
               COALESCE(i.document_number, '') AS document_number,
               COALESCE(NULLIF(i.reference, ''), i.operation_reference) AS reference,
               CASE WHEN i.state = 'draft' OR i.customer_name = '' THEN o.name ELSE i.customer_name END AS customer_name,
               i.organization_id, i.total,
               CASE WHEN i.state = 'issued' AND i.invoice_date <= $5::date THEN COALESCE((
                   SELECT SUM(amount) FROM receipt_allocations
                   WHERE invoice_id = i.id AND allocation_date <= $5::date
                     AND (release_date IS NULL OR release_date > $5::date)
               ), 0) ELSE 0 END AS allocated_receipts,
               CASE WHEN i.state = 'issued' AND i.invoice_date <= $5::date THEN COALESCE((
                   SELECT SUM(amount) FROM customer_credit_allocations
                   WHERE invoice_id = i.id AND allocation_date <= $5::date
                     AND (release_date IS NULL OR release_date > $5::date)
               ), 0) ELSE 0 END AS credits,
               CASE WHEN i.state = 'issued' AND i.invoice_date <= $5::date
                    THEN COALESCE(invoice_open_as_of(i.id, $5::date), 0) ELSE 0 END AS outstanding,
               i.state, i.due_date
        FROM sales_invoices i
        INNER JOIN organizations o ON o.id = i.organization_id
        WHERE i.company_id = $1
          AND ($2::uuid IS NULL OR i.organization_id = $2)
          AND ($3::uuid[] IS NULL OR i.vertical_id = ANY($3::uuid[]) OR ($4::boolean AND i.vertical_id IS NULL))
        UNION ALL
        SELECT r.id, 'receipt', r.receipt_date, r.created_at, r.document_number, r.reference, r.customer_name,
               r.organization_id, r.amount,
               CASE WHEN r.state = 'posted' AND (r.reversal_date IS NULL OR r.reversal_date > $5::date) AND r.receipt_date <= $5::date
                    THEN r.amount - (
                        r.amount
                        - COALESCE((SELECT SUM(amount) FROM receipt_allocations a
                                    WHERE a.receipt_id = r.id AND a.allocation_date <= $5::date
                                      AND (a.release_date IS NULL OR a.release_date > $5::date)), 0)
                        - COALESCE((SELECT SUM(app.amount) FROM customer_refund_applications app
                                    INNER JOIN customer_refunds refund ON refund.id = app.refund_id
                                    WHERE app.receipt_id = r.id AND refund.refund_date <= $5::date
                                      AND (refund.reversal_date IS NULL OR refund.reversal_date > $5::date)
                                      AND (app.release_date IS NULL OR app.release_date > $5::date)), 0)
                    ) ELSE 0 END,
               0,
               CASE WHEN r.state = 'posted' AND (r.reversal_date IS NULL OR r.reversal_date > $5::date) AND r.receipt_date <= $5::date
                    THEN r.amount
                        - COALESCE((SELECT SUM(amount) FROM receipt_allocations a
                                    WHERE a.receipt_id = r.id AND a.allocation_date <= $5::date
                                      AND (a.release_date IS NULL OR a.release_date > $5::date)), 0)
                        - COALESCE((SELECT SUM(app.amount) FROM customer_refund_applications app
                                    INNER JOIN customer_refunds refund ON refund.id = app.refund_id
                                    WHERE app.receipt_id = r.id AND refund.refund_date <= $5::date
                                      AND (refund.reversal_date IS NULL OR refund.reversal_date > $5::date)
                                      AND (app.release_date IS NULL OR app.release_date > $5::date)), 0)
                    ELSE 0 END,
               r.state, NULL::date
        FROM customer_receipts r
        WHERE r.company_id = $1
          AND ($2::uuid IS NULL OR r.organization_id = $2)
          AND ($3::uuid[] IS NULL OR r.vertical_id = ANY($3::uuid[]) OR ($4::boolean AND r.vertical_id IS NULL))
        UNION ALL
        SELECT c.id, CASE WHEN c.kind = 'credit' THEN 'credit' ELSE 'charge' END,
               c.correction_date, c.created_at, c.document_number, c.reference,
               CASE WHEN c.customer_name = '' THEN o.name ELSE c.customer_name END,
               c.organization_id, c.total,
               CASE WHEN c.kind = 'additional_charge' AND c.correction_date <= $5::date
                         AND (c.reversal_date IS NULL OR c.reversal_date > $5::date)
                    THEN COALESCE((SELECT SUM(amount) FROM receipt_allocations
                                    WHERE correction_id = c.id AND allocation_date <= $5::date
                                      AND (release_date IS NULL OR release_date > $5::date)), 0)
                    ELSE 0 END,
               CASE WHEN c.kind = 'credit' AND c.correction_date <= $5::date
                         AND (c.reversal_date IS NULL OR c.reversal_date > $5::date)
                    THEN c.total - (
                        c.total
                        - COALESCE((SELECT SUM(amount) FROM customer_credit_allocations
                                    WHERE correction_id = c.id AND allocation_date <= $5::date
                                      AND (release_date IS NULL OR release_date > $5::date)), 0)
                        - COALESCE((SELECT SUM(app.amount) FROM customer_refund_applications app
                                    INNER JOIN customer_refunds refund ON refund.id = app.refund_id
                                    WHERE app.correction_id = c.id AND refund.refund_date <= $5::date
                                      AND (refund.reversal_date IS NULL OR refund.reversal_date > $5::date)
                                      AND (app.release_date IS NULL OR app.release_date > $5::date)), 0)
                    ) ELSE 0 END,
               CASE
                 WHEN c.correction_date > $5::date OR (c.reversal_date IS NOT NULL AND c.reversal_date <= $5::date) THEN 0
                 WHEN c.kind = 'credit' THEN c.total
                    - COALESCE((SELECT SUM(amount) FROM customer_credit_allocations
                                WHERE correction_id = c.id AND allocation_date <= $5::date
                                  AND (release_date IS NULL OR release_date > $5::date)), 0)
                    - COALESCE((SELECT SUM(app.amount) FROM customer_refund_applications app
                                INNER JOIN customer_refunds refund ON refund.id = app.refund_id
                                WHERE app.correction_id = c.id AND refund.refund_date <= $5::date
                                  AND (refund.reversal_date IS NULL OR refund.reversal_date > $5::date)
                                  AND (app.release_date IS NULL OR app.release_date > $5::date)), 0)
                 ELSE c.total - COALESCE((SELECT SUM(amount) FROM receipt_allocations
                                          WHERE correction_id = c.id AND allocation_date <= $5::date
                                            AND (release_date IS NULL OR release_date > $5::date)), 0)
               END,
               c.state, NULL::date
        FROM customer_corrections c
        INNER JOIN organizations o ON o.id = c.organization_id
        WHERE c.company_id = $1
          AND ($2::uuid IS NULL OR c.organization_id = $2)
          AND ($3::uuid[] IS NULL OR c.vertical_id = ANY($3::uuid[]) OR ($4::boolean AND c.vertical_id IS NULL))
        UNION ALL
        SELECT r.id, 'refund', r.refund_date, r.created_at, r.document_number, r.reference, r.customer_name,
               r.organization_id, r.amount, 0, 0, 0, r.state, NULL::date
        FROM customer_refunds r
        WHERE r.company_id = $1
          AND ($2::uuid IS NULL OR r.organization_id = $2)
          AND ($3::uuid[] IS NULL OR r.vertical_id = ANY($3::uuid[]) OR ($4::boolean AND r.vertical_id IS NULL))
        UNION ALL
        SELECT p.id, 'opening', p.document_date, p.created_at, p.document_number, p.reference, o.name,
               p.organization_id, p.amount,
               CASE WHEN p.document_date <= $5::date AND (p.reversal_date IS NULL OR p.reversal_date > $5::date)
                    THEN COALESCE((SELECT SUM(amount) FROM receipt_allocations
                                    WHERE opening_id = p.id AND allocation_date <= $5::date
                                      AND (release_date IS NULL OR release_date > $5::date)), 0)
                    ELSE 0 END,
               0,
               CASE WHEN p.document_date <= $5::date AND (p.reversal_date IS NULL OR p.reversal_date > $5::date)
                    THEN p.amount - COALESCE((SELECT SUM(amount) FROM receipt_allocations
                                              WHERE opening_id = p.id AND allocation_date <= $5::date
                                                AND (release_date IS NULL OR release_date > $5::date)), 0)
                    ELSE 0 END,
               p.state, p.due_date
        FROM party_openings p
        INNER JOIN organizations o ON o.id = p.organization_id
        WHERE p.company_id = $1 AND p.kind = 'receivable'
          AND ($2::uuid IS NULL OR p.organization_id = $2)
          AND ($3::uuid[] IS NULL OR p.vertical_id = ANY($3::uuid[]) OR ($4::boolean AND p.vertical_id IS NULL))
    ) documents
) activity
WHERE ($8::text IS NULL OR document_type = $8)
  AND ($9::text IS NULL OR state = $9)
  AND ($10::text IS NULL OR settlement = $10)
  AND ($11::boolean IS NOT TRUE OR overdue)
  AND ($12 <> 'outstanding' OR (outstanding > 0 AND document_type IN ('invoice', 'charge', 'opening')))
  AND ($12 = 'outstanding' OR (($6::date IS NULL OR document_date >= $6::date) AND ($7::date IS NULL OR document_date <= $7::date)))
  AND ($13::text IS NULL OR strpos(lower(customer_name), lower($13)) > 0
       OR strpos(lower(document_number), lower($13)) > 0
       OR strpos(lower(reference), lower($13)) > 0)
  AND ($14::date IS NULL OR (document_date, created_at, id) < ($14::date, $15::timestamptz, $16::uuid))
ORDER BY document_date DESC, created_at DESC, id DESC
LIMIT $17";

const SUMMARY_SQL: &str = "
SELECT
    COALESCE((
        SELECT SUM(invoice_open_as_of(i.id, $2::date))
        FROM sales_invoices i
        WHERE i.company_id = $1 AND i.state = 'issued' AND i.invoice_date <= $2::date
          AND ($3::uuid IS NULL OR i.organization_id = $3)
          AND ($4::uuid[] IS NULL OR i.vertical_id = ANY($4::uuid[]) OR ($5::boolean AND i.vertical_id IS NULL))
    ), 0)::text,
    COALESCE((
        SELECT SUM(invoice_open_as_of(i.id, $2::date))
        FROM sales_invoices i
        WHERE i.company_id = $1 AND i.state = 'issued' AND i.invoice_date <= $2::date
          AND i.due_date < $2::date AND invoice_open_as_of(i.id, $2::date) > 0
          AND ($3::uuid IS NULL OR i.organization_id = $3)
          AND ($4::uuid[] IS NULL OR i.vertical_id = ANY($4::uuid[]) OR ($5::boolean AND i.vertical_id IS NULL))
    ), 0)::text,
    COALESCE((
        SELECT SUM(
            r.amount
            - COALESCE((SELECT SUM(amount) FROM receipt_allocations a
                        WHERE a.receipt_id = r.id AND a.allocation_date <= $2::date
                          AND (a.release_date IS NULL OR a.release_date > $2::date)), 0)
            - COALESCE((SELECT SUM(app.amount) FROM customer_refund_applications app
                        INNER JOIN customer_refunds refund ON refund.id = app.refund_id
                        WHERE app.receipt_id = r.id AND refund.refund_date <= $2::date
                          AND (refund.reversal_date IS NULL OR refund.reversal_date > $2::date)
                          AND (app.release_date IS NULL OR app.release_date > $2::date)), 0)
        )
        FROM customer_receipts r
        WHERE r.company_id = $1 AND r.state = 'posted' AND r.receipt_date <= $2::date
          AND (r.reversal_date IS NULL OR r.reversal_date > $2::date)
          AND ($3::uuid IS NULL OR r.organization_id = $3)
          AND ($4::uuid[] IS NULL OR r.vertical_id = ANY($4::uuid[]) OR ($5::boolean AND r.vertical_id IS NULL))
    ), 0)::text,
    COALESCE((
        SELECT SUM(
            c.total
            - COALESCE((SELECT SUM(amount) FROM customer_credit_allocations
                        WHERE correction_id = c.id AND allocation_date <= $2::date
                          AND (release_date IS NULL OR release_date > $2::date)), 0)
            - COALESCE((SELECT SUM(app.amount) FROM customer_refund_applications app
                        INNER JOIN customer_refunds refund ON refund.id = app.refund_id
                        WHERE app.correction_id = c.id AND refund.refund_date <= $2::date
                          AND (refund.reversal_date IS NULL OR refund.reversal_date > $2::date)
                          AND (app.release_date IS NULL OR app.release_date > $2::date)), 0)
        )
        FROM customer_corrections c
        WHERE c.company_id = $1 AND c.kind = 'credit' AND c.state = 'posted'
          AND c.correction_date <= $2::date
          AND (c.reversal_date IS NULL OR c.reversal_date > $2::date)
          AND ($3::uuid IS NULL OR c.organization_id = $3)
          AND ($4::uuid[] IS NULL OR c.vertical_id = ANY($4::uuid[]) OR ($5::boolean AND c.vertical_id IS NULL))
    ), 0)::text,
    COALESCE((
        SELECT SUM(
            c.total - COALESCE((SELECT SUM(amount) FROM receipt_allocations
                                WHERE correction_id = c.id AND allocation_date <= $2::date
                                  AND (release_date IS NULL OR release_date > $2::date)), 0)
        )
        FROM customer_corrections c
        WHERE c.company_id = $1 AND c.kind = 'additional_charge' AND c.state = 'posted'
          AND c.correction_date <= $2::date
          AND (c.reversal_date IS NULL OR c.reversal_date > $2::date)
          AND ($3::uuid IS NULL OR c.organization_id = $3)
          AND ($4::uuid[] IS NULL OR c.vertical_id = ANY($4::uuid[]) OR ($5::boolean AND c.vertical_id IS NULL))
    ), 0)::text,
    COALESCE((
        SELECT SUM(
            p.amount - COALESCE((SELECT SUM(amount) FROM receipt_allocations
                                 WHERE opening_id = p.id AND allocation_date <= $2::date
                                   AND (release_date IS NULL OR release_date > $2::date)), 0)
        )
        FROM party_openings p
        WHERE p.company_id = $1 AND p.kind = 'receivable' AND p.document_date <= $2::date
          AND (p.reversal_date IS NULL OR p.reversal_date > $2::date)
          AND ($3::uuid IS NULL OR p.organization_id = $3)
          AND ($4::uuid[] IS NULL OR p.vertical_id = ANY($4::uuid[]) OR ($5::boolean AND p.vertical_id IS NULL))
    ), 0)::text
";
