use std::str::FromStr;

use rust_decimal::Decimal;
use sqlx::PgPool;
use uuid::Uuid;

use crate::access::RowFilter;
use crate::ledger::{self, LedgerError};
use crate::money::format_bhd;
use crate::sales::{
    AgingReport, AgingRow, ON_ACCOUNT_POLICY, OPENING_NOTE, OutstandingInvoice, Reconciliation,
    Statement, StatementLine,
};

struct Activity {
    line_date: String,
    kind: &'static str,
    document_id: Uuid,
    document_number: String,
    description: String,
    debit: Decimal,
    credit: Decimal,
    journal_id: Option<Uuid>,
}

#[allow(clippy::too_many_arguments)]
pub async fn statement(
    pool: &PgPool,
    company_id: Uuid,
    organization_id: Uuid,
    from: &str,
    to: &str,
    cursor: Option<&str>,
    limit: i64,
    filter: &RowFilter,
) -> Result<Statement, LedgerError> {
    let (from, to) = required_range(from, to)?;
    let customer_name = customer_name(pool, company_id, organization_id).await?;
    let (opening, activity, outstanding) =
        load_activity(pool, company_id, Some(organization_id), &from, &to, filter).await?;
    let built = build_lines(opening, &activity);
    let start = statement_start(&built, cursor)?;
    let limit = limit.clamp(1, 100);
    let end = (start + limit as usize).min(built.len());
    let next_cursor = (end < built.len()).then(|| line_cursor(built[end - 1].0));
    Ok(Statement {
        organization_id,
        customer_name,
        from,
        to,
        policy: ON_ACCOUNT_POLICY.to_owned(),
        opening_subledger_note: OPENING_NOTE.to_owned(),
        opening_balance: format_bhd(opening),
        closing_balance: format_bhd(built.last().map(|line| line.1).unwrap_or(opening)),
        debit_total: format_bhd(activity.iter().map(|line| line.debit).sum()),
        credit_total: format_bhd(activity.iter().map(|line| line.credit).sum()),
        line_count: activity.len() as i64,
        lines: built[start..end]
            .iter()
            .map(|(line, balance)| to_statement_line(line, *balance))
            .collect(),
        next_cursor,
        outstanding_total: format_bhd(outstanding.iter().map(|row| row.1).sum()),
        outstanding: outstanding
            .into_iter()
            .map(|(row, amount)| OutstandingInvoice {
                invoice_id: row.0,
                document_number: row.1,
                invoice_date: row.2,
                due_date: row.3,
                total: money_text(&row.4),
                outstanding: format_bhd(amount),
            })
            .collect(),
        scope: None,
    })
}

pub async fn statement_csv(
    pool: &PgPool,
    company_id: Uuid,
    organization_id: Uuid,
    from: &str,
    to: &str,
    filter: &RowFilter,
) -> Result<String, LedgerError> {
    let (from, to) = required_range(from, to)?;
    let (opening, activity, outstanding) =
        load_activity(pool, company_id, Some(organization_id), &from, &to, filter).await?;
    if activity.len() > 10_000 {
        return Err(LedgerError::Validation(
            "export_too_large",
            "Narrow the date range before exporting more than 10000 lines.",
        ));
    }
    let built = build_lines(opening, &activity);
    let mut csv =
        String::from("date,kind,number,description,debit,credit,running_balance,journal_id\n");
    csv.push_str(&format!(
        "opening,,,,,{},{}\n",
        format_bhd(opening),
        format_bhd(opening)
    ));
    for (line, balance) in &built {
        let line = to_statement_line(line, *balance);
        csv.push_str(&format!(
            "{},{},{},{},{},{},{},{}\n",
            line.line_date,
            line.kind,
            super::csv_cell(&line.document_number),
            super::csv_cell(&line.description),
            line.debit,
            line.credit,
            line.running_balance,
            line.journal_id.map(|id| id.to_string()).unwrap_or_default()
        ));
    }
    for (row, amount) in &outstanding {
        csv.push_str(&format!(
            "outstanding,{},{},{},{},{},{}\n",
            super::csv_cell(&row.1),
            row.2,
            row.3,
            money_text(&row.4),
            format_bhd(*amount),
            row.0
        ));
    }
    let closing = built.last().map(|line| line.1).unwrap_or(opening);
    csv.push_str(&format!(
        "closing,{},{},{},{}\n",
        format_bhd(closing),
        format_bhd(activity.iter().map(|line| line.debit).sum()),
        format_bhd(activity.iter().map(|line| line.credit).sum()),
        format_bhd(outstanding.iter().map(|row| row.1).sum())
    ));
    Ok(csv)
}

pub async fn aging_report(
    pool: &PgPool,
    company_id: Uuid,
    organization_id: Option<Uuid>,
    as_of: &str,
    cursor: Option<&str>,
    limit: i64,
    filter: &RowFilter,
) -> Result<AgingReport, LedgerError> {
    let as_of = ledger::parse_date(as_of)?;
    let rows = aging_rows(pool, company_id, organization_id, &as_of, filter).await?;
    let totals = bucket_totals(&rows);
    let start = aging_start(&rows, cursor)?;
    let limit = limit.clamp(1, 100);
    let end = (start + limit as usize).min(rows.len());
    let next_cursor = (end < rows.len())
        .then(|| format!("{}|{}", rows[end - 1].due_date, rows[end - 1].invoice_id));
    Ok(AgingReport {
        as_of: as_of.clone(),
        invoice_count: rows.len() as i64,
        current: format_bhd(totals.0),
        days_1_30: format_bhd(totals.1),
        days_31_60: format_bhd(totals.2),
        days_61_90: format_bhd(totals.3),
        days_over_90: format_bhd(totals.4),
        outstanding_total: format_bhd(totals.5),
        unallocated_receipts: format_bhd(
            unallocated(pool, company_id, organization_id, &as_of, filter).await?,
        ),
        opening_subledger_note: OPENING_NOTE.to_owned(),
        next_cursor,
        rows: rows[start..end].to_vec(),
        scope: None,
    })
}

pub async fn aging_csv(
    pool: &PgPool,
    company_id: Uuid,
    organization_id: Option<Uuid>,
    as_of: &str,
    filter: &RowFilter,
) -> Result<String, LedgerError> {
    let as_of = ledger::parse_date(as_of)?;
    let rows = aging_rows(pool, company_id, organization_id, &as_of, filter).await?;
    if rows.len() > 10_000 {
        return Err(LedgerError::Validation(
            "export_too_large",
            "Narrow the report before exporting more than 10000 lines.",
        ));
    }
    let totals = bucket_totals(&rows);
    let mut csv =
        String::from("customer,number,invoice_date,due_date,total,outstanding,bucket,invoice_id\n");
    for row in &rows {
        csv.push_str(&format!(
            "{},{},{},{},{},{},{},{}\n",
            super::csv_cell(&row.customer_name),
            super::csv_cell(&row.document_number),
            row.invoice_date,
            row.due_date,
            row.total,
            row.outstanding,
            row.bucket,
            row.invoice_id
        ));
    }
    csv.push_str(&format!(
        "totals,{},{},{},{},{},{}\n",
        format_bhd(totals.0),
        format_bhd(totals.1),
        format_bhd(totals.2),
        format_bhd(totals.3),
        format_bhd(totals.4),
        format_bhd(totals.5)
    ));
    csv.push_str(&format!(
        "unallocated_receipts,{}\n",
        format_bhd(unallocated(pool, company_id, organization_id, &as_of, filter).await?)
    ));
    Ok(csv)
}

pub async fn reconciliation(
    pool: &PgPool,
    company_id: Uuid,
    as_of: &str,
    filter: &RowFilter,
) -> Result<Reconciliation, LedgerError> {
    let as_of = ledger::parse_date(as_of)?;
    let control = sqlx::query_scalar::<_, Uuid>(
        "SELECT account_id FROM control_accounts WHERE company_id = $1 AND role = 'accounts_receivable'",
    )
    .bind(company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?
    .ok_or(LedgerError::Validation(
        "receivable_required",
        "Map an accounts receivable control account before issuing an invoice or posting a receipt.",
    ))?;
    let control_balance = sqlx::query_scalar::<_, String>(
        "SELECT COALESCE(SUM(l.debit - l.credit), 0)::text
         FROM journal_lines l
         INNER JOIN journals j ON j.id = l.journal_id
         WHERE j.company_id = $1 AND j.state = 'posted' AND j.accounting_date <= $2::date
           AND l.account_id = $3
           AND ($4::uuid[] IS NULL OR j.vertical_id = ANY($4::uuid[]) OR ($5::boolean AND j.vertical_id IS NULL))",
    )
    .bind(company_id)
    .bind(&as_of)
    .bind(control)
    .bind(filter.ids.clone())
    .bind(filter.unassigned)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    let invoices = money_query(
        pool,
        "SELECT COALESCE(SUM(total), 0)::text FROM sales_invoices
         WHERE company_id = $1 AND state = 'issued' AND invoice_date <= $2::date
           AND ($3::uuid[] IS NULL OR vertical_id = ANY($3::uuid[]) OR ($4::boolean AND vertical_id IS NULL))",
        company_id,
        &as_of,
        filter,
    )
    .await?;
    let receipts = money_query(
        pool,
        "SELECT COALESCE(SUM(amount), 0)::text FROM customer_receipts
         WHERE company_id = $1 AND receipt_date <= $2::date
           AND (reversal_date IS NULL OR reversal_date > $2::date)
           AND ($3::uuid[] IS NULL OR vertical_id = ANY($3::uuid[]) OR ($4::boolean AND vertical_id IS NULL))",
        company_id,
        &as_of,
        filter,
    )
    .await?;
    let openings = money_query(
        pool,
        "SELECT COALESCE(SUM(amount), 0)::text FROM party_openings
         WHERE company_id = $1 AND kind = 'receivable' AND document_date <= $2::date
           AND (reversal_date IS NULL OR reversal_date > $2::date)
           AND ($3::uuid[] IS NULL OR vertical_id = ANY($3::uuid[]) OR ($4::boolean AND vertical_id IS NULL))",
        company_id,
        &as_of,
        filter,
    )
    .await?;
    let control_amount = parse_money(&control_balance);
    let credits = money_query(
        pool,
        "SELECT COALESCE(SUM(total), 0)::text FROM customer_corrections
         WHERE company_id = $1 AND kind = 'credit' AND correction_date <= $2::date
           AND (reversal_date IS NULL OR reversal_date > $2::date)
           AND ($3::uuid[] IS NULL OR vertical_id = ANY($3::uuid[]) OR ($4::boolean AND vertical_id IS NULL))",
        company_id,
        &as_of,
        filter,
    )
    .await?;
    let charges = money_query(
        pool,
        "SELECT COALESCE(SUM(total), 0)::text FROM customer_corrections
         WHERE company_id = $1 AND kind = 'additional_charge' AND correction_date <= $2::date
           AND (reversal_date IS NULL OR reversal_date > $2::date)
           AND ($3::uuid[] IS NULL OR vertical_id = ANY($3::uuid[]) OR ($4::boolean AND vertical_id IS NULL))",
        company_id,
        &as_of,
        filter,
    )
    .await?;
    let refunds = money_query(
        pool,
        "SELECT COALESCE(SUM(amount), 0)::text FROM customer_refunds
         WHERE company_id = $1 AND refund_date <= $2::date
           AND (reversal_date IS NULL OR reversal_date > $2::date)
           AND ($3::uuid[] IS NULL OR vertical_id = ANY($3::uuid[]) OR ($4::boolean AND vertical_id IS NULL))",
        company_id,
        &as_of,
        filter,
    )
    .await?;
    let subledger = invoices + openings + charges + refunds - receipts - credits;
    Ok(Reconciliation {
        as_of,
        control_account_id: control,
        control_balance: format_bhd(control_amount),
        customer_subledger_total: format_bhd(subledger),
        unassigned_balance: format_bhd(control_amount - subledger),
        note: "The unassigned difference is receivables activity that is not a customer invoice, credit note, additional charge, refund, party opening, or customer receipt. An account-level opening has no customer and stays in this difference.".to_owned(),
        scope: None,
    })
}

async fn load_activity(
    pool: &PgPool,
    company_id: Uuid,
    organization_id: Option<Uuid>,
    from: &str,
    to: &str,
    filter: &RowFilter,
) -> Result<
    (
        Decimal,
        Vec<Activity>,
        Vec<((Uuid, String, String, String, String), Decimal)>,
    ),
    LedgerError,
> {
    let opening_invoices = filtered_sum(
        pool,
        company_id,
        organization_id,
        from,
        filter,
        "SELECT COALESCE(SUM(total), 0)::text FROM sales_invoices
         WHERE company_id = $1 AND ($3::uuid IS NULL OR organization_id = $3)
           AND state = 'issued' AND invoice_date < $2::date
           AND ($4::uuid[] IS NULL OR vertical_id = ANY($4::uuid[]) OR ($5::boolean AND vertical_id IS NULL))",
    )
    .await?;
    let opening_party = filtered_sum(
        pool,
        company_id,
        organization_id,
        from,
        filter,
        "SELECT COALESCE(SUM(amount), 0)::text FROM party_openings
         WHERE company_id = $1 AND ($3::uuid IS NULL OR organization_id = $3)
           AND kind = 'receivable' AND state = 'posted' AND document_date < $2::date
           AND (reversal_date IS NULL OR reversal_date >= $2::date)
           AND ($4::uuid[] IS NULL OR vertical_id = ANY($4::uuid[]) OR ($5::boolean AND vertical_id IS NULL))",
    )
    .await?;
    let opening_receipts = filtered_sum(
        pool,
        company_id,
        organization_id,
        from,
        filter,
        "SELECT COALESCE(SUM(amount), 0)::text FROM customer_receipts
         WHERE company_id = $1 AND ($3::uuid IS NULL OR organization_id = $3)
           AND receipt_date < $2::date
           AND (reversal_date IS NULL OR reversal_date >= $2::date)
           AND ($4::uuid[] IS NULL OR vertical_id = ANY($4::uuid[]) OR ($5::boolean AND vertical_id IS NULL))",
    )
    .await?;
    let opening_credits = filtered_sum(
        pool,
        company_id,
        organization_id,
        from,
        filter,
        "SELECT COALESCE(SUM(total), 0)::text FROM customer_corrections
         WHERE company_id = $1 AND ($3::uuid IS NULL OR organization_id = $3)
           AND kind = 'credit' AND correction_date < $2::date
           AND (reversal_date IS NULL OR reversal_date >= $2::date)
           AND ($4::uuid[] IS NULL OR vertical_id = ANY($4::uuid[]) OR ($5::boolean AND vertical_id IS NULL))",
    )
    .await?;
    let opening_charges = filtered_sum(
        pool,
        company_id,
        organization_id,
        from,
        filter,
        "SELECT COALESCE(SUM(total), 0)::text FROM customer_corrections
         WHERE company_id = $1 AND ($3::uuid IS NULL OR organization_id = $3)
           AND kind = 'additional_charge' AND correction_date < $2::date
           AND (reversal_date IS NULL OR reversal_date >= $2::date)
           AND ($4::uuid[] IS NULL OR vertical_id = ANY($4::uuid[]) OR ($5::boolean AND vertical_id IS NULL))",
    )
    .await?;
    let opening_refunds = filtered_sum(
        pool,
        company_id,
        organization_id,
        from,
        filter,
        "SELECT COALESCE(SUM(amount), 0)::text FROM customer_refunds
         WHERE company_id = $1 AND ($3::uuid IS NULL OR organization_id = $3)
           AND refund_date < $2::date
           AND (reversal_date IS NULL OR reversal_date >= $2::date)
           AND ($4::uuid[] IS NULL OR vertical_id = ANY($4::uuid[]) OR ($5::boolean AND vertical_id IS NULL))",
    )
    .await?;
    let mut activity = Vec::new();
    let invoices = sqlx::query_as::<_, (Uuid, String, String, String, Option<Uuid>)>(
        "SELECT id, COALESCE(document_number, ''), invoice_date::text, total::text, journal_id
         FROM sales_invoices
         WHERE company_id = $1 AND ($4::uuid IS NULL OR organization_id = $4)
           AND state = 'issued' AND invoice_date BETWEEN $2::date AND $3::date
           AND ($5::uuid[] IS NULL OR vertical_id = ANY($5::uuid[]) OR ($6::boolean AND vertical_id IS NULL))",
    )
    .bind(company_id)
    .bind(from)
    .bind(to)
    .bind(organization_id)
    .bind(filter.ids.clone())
    .bind(filter.unassigned)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    for (id, number, date, total, journal_id) in invoices {
        activity.push(Activity {
            line_date: date,
            kind: "invoice",
            document_id: id,
            document_number: number,
            description: "Customer invoice".to_owned(),
            debit: parse_money(&total),
            credit: Decimal::ZERO,
            journal_id,
        });
    }
    let receipts = sqlx::query_as::<_, (Uuid, String, String, String, Uuid)>(
        "SELECT id, document_number, receipt_date::text, amount::text, journal_id
         FROM customer_receipts
         WHERE company_id = $1 AND ($4::uuid IS NULL OR organization_id = $4)
           AND receipt_date BETWEEN $2::date AND $3::date
           AND ($5::uuid[] IS NULL OR vertical_id = ANY($5::uuid[]) OR ($6::boolean AND vertical_id IS NULL))",
    )
    .bind(company_id)
    .bind(from)
    .bind(to)
    .bind(organization_id)
    .bind(filter.ids.clone())
    .bind(filter.unassigned)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    for (id, number, date, amount, journal_id) in receipts {
        activity.push(Activity {
            line_date: date,
            kind: "receipt",
            document_id: id,
            document_number: number,
            description: "Customer receipt".to_owned(),
            debit: Decimal::ZERO,
            credit: parse_money(&amount),
            journal_id: Some(journal_id),
        });
    }
    let reversals = sqlx::query_as::<_, (Uuid, String, String, String, Uuid)>(
        "SELECT id, document_number, reversal_date::text, amount::text, reversal_journal_id
         FROM customer_receipts
         WHERE company_id = $1 AND ($4::uuid IS NULL OR organization_id = $4)
           AND reversal_date BETWEEN $2::date AND $3::date
           AND ($5::uuid[] IS NULL OR vertical_id = ANY($5::uuid[]) OR ($6::boolean AND vertical_id IS NULL))",
    )
    .bind(company_id)
    .bind(from)
    .bind(to)
    .bind(organization_id)
    .bind(filter.ids.clone())
    .bind(filter.unassigned)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    for (id, number, date, amount, journal_id) in reversals {
        activity.push(Activity {
            line_date: date,
            kind: "receipt_reversal",
            document_id: id,
            document_number: number,
            description: "Customer receipt reversal".to_owned(),
            debit: parse_money(&amount),
            credit: Decimal::ZERO,
            journal_id: Some(journal_id),
        });
    }
    activity.sort_by(|left, right| {
        (
            left.line_date.as_str(),
            kind_rank(left.kind),
            left.document_id,
        )
            .cmp(&(
                right.line_date.as_str(),
                kind_rank(right.kind),
                right.document_id,
            ))
    });
    let party_openings = sqlx::query_as::<_, (Uuid, String, String, String, Uuid)>(
        "SELECT id, document_number, document_date::text, amount::text, journal_id
         FROM party_openings
         WHERE company_id = $1 AND ($4::uuid IS NULL OR organization_id = $4)
           AND kind = 'receivable' AND document_date BETWEEN $2::date AND $3::date
           AND ($5::uuid[] IS NULL OR vertical_id = ANY($5::uuid[]) OR ($6::boolean AND vertical_id IS NULL))",
    )
    .bind(company_id)
    .bind(from)
    .bind(to)
    .bind(organization_id)
    .bind(filter.ids.clone())
    .bind(filter.unassigned)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    for (id, number, date, amount, journal_id) in party_openings {
        activity.push(Activity {
            line_date: date,
            kind: "opening",
            document_id: id,
            document_number: number,
            description: "Opening receivable".to_owned(),
            debit: parse_money(&amount),
            credit: Decimal::ZERO,
            journal_id: Some(journal_id),
        });
    }
    let opening_reversals = sqlx::query_as::<_, (Uuid, String, String, String, Uuid)>(
        "SELECT id, document_number, reversal_date::text, amount::text, reversal_journal_id
         FROM party_openings
         WHERE company_id = $1 AND ($4::uuid IS NULL OR organization_id = $4)
           AND kind = 'receivable' AND reversal_date BETWEEN $2::date AND $3::date
           AND ($5::uuid[] IS NULL OR vertical_id = ANY($5::uuid[]) OR ($6::boolean AND vertical_id IS NULL))",
    )
    .bind(company_id)
    .bind(from)
    .bind(to)
    .bind(organization_id)
    .bind(filter.ids.clone())
    .bind(filter.unassigned)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    for (id, number, date, amount, journal_id) in opening_reversals {
        activity.push(Activity {
            line_date: date,
            kind: "opening_reversal",
            document_id: id,
            document_number: number,
            description: "Opening receivable reversal".to_owned(),
            debit: Decimal::ZERO,
            credit: parse_money(&amount),
            journal_id: Some(journal_id),
        });
    }
    activity.sort_by(|left, right| {
        (
            left.line_date.as_str(),
            kind_rank(left.kind),
            left.document_id,
        )
            .cmp(&(
                right.line_date.as_str(),
                kind_rank(right.kind),
                right.document_id,
            ))
    });
    let outstanding = outstanding_rows(pool, company_id, organization_id, to, filter).await?;
    let credits = sqlx::query_as::<_, (Uuid, String, String, String, Uuid, String)>(
        "SELECT id, document_number, correction_date::text, total::text, journal_id, kind
         FROM customer_corrections
         WHERE company_id = $1 AND ($4::uuid IS NULL OR organization_id = $4)
           AND correction_date BETWEEN $2::date AND $3::date
           AND ($5::uuid[] IS NULL OR vertical_id = ANY($5::uuid[]) OR ($6::boolean AND vertical_id IS NULL))",
    )
    .bind(company_id)
    .bind(from)
    .bind(to)
    .bind(organization_id)
    .bind(filter.ids.clone())
    .bind(filter.unassigned)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    for (id, number, date, total, journal_id, kind) in credits {
        let credit = kind == "credit";
        activity.push(Activity {
            line_date: date,
            kind: if credit {
                "credit_note"
            } else {
                "additional_charge"
            },
            document_id: id,
            document_number: number,
            description: if credit {
                "Customer credit note".to_owned()
            } else {
                "Customer additional charge".to_owned()
            },
            debit: if credit {
                Decimal::ZERO
            } else {
                parse_money(&total)
            },
            credit: if credit {
                parse_money(&total)
            } else {
                Decimal::ZERO
            },
            journal_id: Some(journal_id),
        });
    }
    let credit_reversals = sqlx::query_as::<_, (Uuid, String, String, String, Uuid, String)>(
        "SELECT id, document_number, reversal_date::text, total::text, reversal_journal_id, kind
         FROM customer_corrections
         WHERE company_id = $1 AND ($4::uuid IS NULL OR organization_id = $4)
           AND reversal_date BETWEEN $2::date AND $3::date
           AND ($5::uuid[] IS NULL OR vertical_id = ANY($5::uuid[]) OR ($6::boolean AND vertical_id IS NULL))",
    )
    .bind(company_id)
    .bind(from)
    .bind(to)
    .bind(organization_id)
    .bind(filter.ids.clone())
    .bind(filter.unassigned)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    for (id, number, date, total, journal_id, kind) in credit_reversals {
        let credit = kind == "credit";
        activity.push(Activity {
            line_date: date,
            kind: if credit {
                "credit_note_reversal"
            } else {
                "additional_charge_reversal"
            },
            document_id: id,
            document_number: number,
            description: if credit {
                "Customer credit note reversed".to_owned()
            } else {
                "Customer additional charge reversed".to_owned()
            },
            debit: if credit {
                parse_money(&total)
            } else {
                Decimal::ZERO
            },
            credit: if credit {
                Decimal::ZERO
            } else {
                parse_money(&total)
            },
            journal_id: Some(journal_id),
        });
    }
    let refunds = sqlx::query_as::<_, (Uuid, String, String, String, Uuid)>(
        "SELECT id, document_number, refund_date::text, amount::text, journal_id
         FROM customer_refunds
         WHERE company_id = $1 AND ($4::uuid IS NULL OR organization_id = $4)
           AND refund_date BETWEEN $2::date AND $3::date
           AND ($5::uuid[] IS NULL OR vertical_id = ANY($5::uuid[]) OR ($6::boolean AND vertical_id IS NULL))",
    )
    .bind(company_id)
    .bind(from)
    .bind(to)
    .bind(organization_id)
    .bind(filter.ids.clone())
    .bind(filter.unassigned)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    for (id, number, date, amount, journal_id) in refunds {
        activity.push(Activity {
            line_date: date,
            kind: "refund",
            document_id: id,
            document_number: number,
            description: "Customer refund".to_owned(),
            debit: parse_money(&amount),
            credit: Decimal::ZERO,
            journal_id: Some(journal_id),
        });
    }
    activity.sort_by(|left, right| {
        (
            left.line_date.as_str(),
            kind_rank(left.kind),
            left.document_id,
        )
            .cmp(&(
                right.line_date.as_str(),
                kind_rank(right.kind),
                right.document_id,
            ))
    });
    Ok((
        opening_invoices + opening_party + opening_charges + opening_refunds
            - opening_receipts
            - opening_credits,
        activity,
        outstanding,
    ))
}

async fn outstanding_rows(
    pool: &PgPool,
    company_id: Uuid,
    organization_id: Option<Uuid>,
    as_of: &str,
    filter: &RowFilter,
) -> Result<Vec<((Uuid, String, String, String, String), Decimal)>, LedgerError> {
    let rows = sqlx::query_as::<_, (Uuid, String, String, String, String, String)>(
        "SELECT i.id, COALESCE(i.document_number, ''), i.invoice_date::text, i.due_date::text, i.total::text,
                invoice_open_as_of(i.id, $2::date)::text
         FROM sales_invoices i
         WHERE i.company_id = $1 AND ($3::uuid IS NULL OR i.organization_id = $3)
           AND i.state = 'issued' AND i.invoice_date <= $2::date
           AND ($4::uuid[] IS NULL OR i.vertical_id = ANY($4::uuid[]) OR ($5::boolean AND i.vertical_id IS NULL))
         ORDER BY i.due_date, i.id",
    )
    .bind(company_id)
    .bind(as_of)
    .bind(organization_id)
    .bind(filter.ids.clone())
    .bind(filter.unassigned)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    let mut outstanding = rows
        .into_iter()
        .filter_map(|(id, number, invoice_date, due_date, total, outstanding)| {
            let amount = parse_money(&outstanding);
            if amount > Decimal::ZERO {
                Some(((id, number, invoice_date, due_date, total), amount))
            } else {
                None
            }
        })
        .collect::<Vec<_>>();
    let openings = sqlx::query_as::<_, (Uuid, String, String, String, String, String)>(
        "SELECT id, document_number, document_date::text, due_date::text, amount::text,
                (amount - COALESCE((
                    SELECT SUM(a.amount) FROM receipt_allocations a
                    WHERE a.opening_id = party_openings.id AND a.allocation_date <= $2::date
                      AND (a.release_date IS NULL OR a.release_date > $2::date)
                ), 0))::text
         FROM party_openings
         WHERE company_id = $1 AND ($3::uuid IS NULL OR organization_id = $3)
           AND kind = 'receivable' AND document_date <= $2::date
           AND (reversal_date IS NULL OR reversal_date > $2::date)
           AND ($4::uuid[] IS NULL OR vertical_id = ANY($4::uuid[]) OR ($5::boolean AND vertical_id IS NULL))",
    )
    .bind(company_id)
    .bind(as_of)
    .bind(organization_id)
    .bind(filter.ids.clone())
    .bind(filter.unassigned)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    outstanding.extend(openings.into_iter().filter_map(
        |(id, number, document_date, due_date, total, balance)| {
            let amount = parse_money(&balance);
            (amount > Decimal::ZERO)
                .then_some(((id, number, document_date, due_date, total), amount))
        },
    ));
    Ok(outstanding)
}

async fn aging_rows(
    pool: &PgPool,
    company_id: Uuid,
    organization_id: Option<Uuid>,
    as_of: &str,
    filter: &RowFilter,
) -> Result<Vec<AgingRow>, LedgerError> {
    let rows = sqlx::query_as::<_, (Uuid, String, Uuid, String, String, String, String, String)>(
        "SELECT i.organization_id,
                CASE WHEN i.customer_name = '' THEN o.name ELSE i.customer_name END,
                i.id, COALESCE(i.document_number, ''), i.invoice_date::text, i.due_date::text, i.total::text,
                invoice_open_as_of(i.id, $2::date)::text
         FROM sales_invoices i
         INNER JOIN organizations o ON o.id = i.organization_id
         WHERE i.company_id = $1 AND ($3::uuid IS NULL OR i.organization_id = $3)
           AND i.state = 'issued' AND i.invoice_date <= $2::date
           AND ($4::uuid[] IS NULL OR i.vertical_id = ANY($4::uuid[]) OR ($5::boolean AND i.vertical_id IS NULL))
         ORDER BY i.due_date, i.id",
    )
    .bind(company_id)
    .bind(as_of)
    .bind(organization_id)
    .bind(filter.ids.clone())
    .bind(filter.unassigned)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    let mut aged = rows
        .into_iter()
        .filter_map(
            |(
                organization_id,
                customer_name,
                invoice_id,
                document_number,
                invoice_date,
                due_date,
                total,
                outstanding,
            )| {
                let amount = parse_money(&outstanding);
                if amount <= Decimal::ZERO {
                    return None;
                }
                Some(AgingRow {
                    organization_id,
                    customer_name,
                    invoice_id,
                    document_number,
                    invoice_date,
                    due_date: due_date.clone(),
                    total: money_text(&total),
                    outstanding: format_bhd(amount),
                    bucket: bucket(as_of, &due_date).to_owned(),
                })
            },
        )
        .collect::<Vec<_>>();
    let openings = sqlx::query_as::<_, (Uuid, String, Uuid, String, String, String, String, String)>(
        "SELECT p.organization_id, o.name, p.id, p.document_number, p.document_date::text, p.due_date::text,
                p.amount::text,
                (p.amount - COALESCE((
                    SELECT SUM(a.amount) FROM receipt_allocations a
                    WHERE a.opening_id = p.id AND a.allocation_date <= $2::date
                      AND (a.release_date IS NULL OR a.release_date > $2::date)
                ), 0))::text
         FROM party_openings p
         INNER JOIN organizations o ON o.id = p.organization_id
         WHERE p.company_id = $1 AND ($3::uuid IS NULL OR p.organization_id = $3)
           AND p.kind = 'receivable' AND p.document_date <= $2::date
           AND (p.reversal_date IS NULL OR p.reversal_date > $2::date)
           AND ($4::uuid[] IS NULL OR p.vertical_id = ANY($4::uuid[]) OR ($5::boolean AND p.vertical_id IS NULL))
         ORDER BY p.due_date, p.id",
    )
    .bind(company_id)
    .bind(as_of)
    .bind(organization_id)
    .bind(filter.ids.clone())
    .bind(filter.unassigned)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    aged.extend(openings.into_iter().filter_map(
        |(
            organization_id,
            customer_name,
            invoice_id,
            document_number,
            invoice_date,
            due_date,
            total,
            outstanding,
        )| {
            let amount = parse_money(&outstanding);
            if amount <= Decimal::ZERO {
                return None;
            }
            Some(AgingRow {
                organization_id,
                customer_name,
                invoice_id,
                document_number,
                invoice_date,
                due_date: due_date.clone(),
                total: money_text(&total),
                outstanding: format_bhd(amount),
                bucket: bucket(as_of, &due_date).to_owned(),
            })
        },
    ));
    aged.sort_by(|left, right| {
        left.due_date
            .cmp(&right.due_date)
            .then(left.invoice_id.cmp(&right.invoice_id))
    });
    Ok(aged)
}

async fn unallocated(
    pool: &PgPool,
    company_id: Uuid,
    organization_id: Option<Uuid>,
    as_of: &str,
    filter: &RowFilter,
) -> Result<Decimal, LedgerError> {
    let value = sqlx::query_scalar::<_, String>(
        "SELECT COALESCE(SUM(r.amount - COALESCE((
                SELECT SUM(a.amount) FROM receipt_allocations a
                WHERE a.receipt_id = r.id AND a.allocation_date <= $2::date
                  AND (a.release_date IS NULL OR a.release_date > $2::date)
            ), 0) - COALESCE((
                SELECT SUM(a.amount) FROM customer_refund_applications a
                JOIN customer_refunds f ON f.id = a.refund_id
                WHERE a.receipt_id = r.id AND f.refund_date <= $2::date
                  AND (f.reversal_date IS NULL OR f.reversal_date > $2::date)
                  AND (a.release_date IS NULL OR a.release_date > $2::date)
            ), 0)), 0)::text
         FROM customer_receipts r
         WHERE r.company_id = $1 AND ($3::uuid IS NULL OR r.organization_id = $3)
           AND r.receipt_date <= $2::date
           AND (r.reversal_date IS NULL OR r.reversal_date > $2::date)
           AND ($4::uuid[] IS NULL OR r.vertical_id = ANY($4::uuid[]) OR ($5::boolean AND r.vertical_id IS NULL))",
    )
    .bind(company_id)
    .bind(as_of)
    .bind(organization_id)
    .bind(filter.ids.clone())
    .bind(filter.unassigned)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    Ok(parse_money(&value))
}

async fn customer_name(
    pool: &PgPool,
    company_id: Uuid,
    organization_id: Uuid,
) -> Result<String, LedgerError> {
    let row = sqlx::query_as::<_, (String, bool)>(
        "SELECT name, is_customer FROM organizations WHERE id = $1 AND company_id = $2",
    )
    .bind(organization_id)
    .bind(company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?;
    match row {
        Some((name, true)) => Ok(name),
        Some(_) => Err(LedgerError::Validation(
            "not_customer",
            "Choose an active customer.",
        )),
        None => Err(LedgerError::NotFound),
    }
}

async fn filtered_sum(
    pool: &PgPool,
    company_id: Uuid,
    organization_id: Option<Uuid>,
    date: &str,
    filter: &RowFilter,
    sql: &'static str,
) -> Result<Decimal, LedgerError> {
    let value = sqlx::query_scalar::<_, String>(sql)
        .bind(company_id)
        .bind(date)
        .bind(organization_id)
        .bind(filter.ids.clone())
        .bind(filter.unassigned)
        .fetch_one(pool)
        .await
        .map_err(ledger::database)?;
    Ok(parse_money(&value))
}

async fn money_query(
    pool: &PgPool,
    sql: &'static str,
    company_id: Uuid,
    date: &str,
    filter: &RowFilter,
) -> Result<Decimal, LedgerError> {
    let value = sqlx::query_scalar::<_, String>(sql)
        .bind(company_id)
        .bind(date)
        .bind(filter.ids.clone())
        .bind(filter.unassigned)
        .fetch_one(pool)
        .await
        .map_err(ledger::database)?;
    Ok(parse_money(&value))
}

fn build_lines(opening: Decimal, activity: &[Activity]) -> Vec<(&Activity, Decimal)> {
    let mut balance = opening;
    activity
        .iter()
        .map(|line| {
            balance += line.debit - line.credit;
            (line, balance)
        })
        .collect()
}

fn to_statement_line(line: &Activity, balance: Decimal) -> StatementLine {
    StatementLine {
        line_date: line.line_date.clone(),
        kind: line.kind.to_owned(),
        document_id: line.document_id,
        document_number: line.document_number.clone(),
        description: line.description.clone(),
        debit: format_bhd(line.debit),
        credit: format_bhd(line.credit),
        running_balance: format_bhd(balance),
        journal_id: line.journal_id,
    }
}

fn statement_start(
    lines: &[(&Activity, Decimal)],
    cursor: Option<&str>,
) -> Result<usize, LedgerError> {
    let Some(cursor) = cursor else {
        return Ok(0);
    };
    let Some(position) = lines
        .iter()
        .position(|(line, _)| line_cursor(line) == cursor)
    else {
        return Err(LedgerError::Validation(
            "invalid_cursor",
            "The page cursor is not valid.",
        ));
    };
    Ok(position + 1)
}

fn line_cursor(line: &Activity) -> String {
    format!("{}|{}|{}", line.line_date, line.kind, line.document_id)
}

fn aging_start(rows: &[AgingRow], cursor: Option<&str>) -> Result<usize, LedgerError> {
    let Some(cursor) = cursor else {
        return Ok(0);
    };
    let Some(position) = rows
        .iter()
        .position(|row| format!("{}|{}", row.due_date, row.invoice_id) == cursor)
    else {
        return Err(LedgerError::Validation(
            "invalid_cursor",
            "The page cursor is not valid.",
        ));
    };
    Ok(position + 1)
}

fn bucket_totals(rows: &[AgingRow]) -> (Decimal, Decimal, Decimal, Decimal, Decimal, Decimal) {
    let mut totals = (
        Decimal::ZERO,
        Decimal::ZERO,
        Decimal::ZERO,
        Decimal::ZERO,
        Decimal::ZERO,
        Decimal::ZERO,
    );
    for row in rows {
        let amount = parse_money(&row.outstanding);
        totals.5 += amount;
        match row.bucket.as_str() {
            "current" => totals.0 += amount,
            "days_1_30" => totals.1 += amount,
            "days_31_60" => totals.2 += amount,
            "days_61_90" => totals.3 += amount,
            _ => totals.4 += amount,
        }
    }
    totals
}

fn bucket(as_of: &str, due: &str) -> &'static str {
    let days = civil_days(as_of) - civil_days(due);
    if days <= 0 {
        "current"
    } else if days <= 30 {
        "days_1_30"
    } else if days <= 60 {
        "days_31_60"
    } else if days <= 90 {
        "days_61_90"
    } else {
        "days_over_90"
    }
}

fn civil_days(value: &str) -> i64 {
    let year: i32 = value
        .get(0..4)
        .and_then(|text| text.parse().ok())
        .unwrap_or(1970);
    let month: u32 = value
        .get(5..7)
        .and_then(|text| text.parse().ok())
        .unwrap_or(1);
    let day: u32 = value
        .get(8..10)
        .and_then(|text| text.parse().ok())
        .unwrap_or(1);
    let year = if month <= 2 { year - 1 } else { year };
    let era = year.div_euclid(400);
    let year_of_era = (year - era * 400) as u32;
    let month_prime = if month > 2 { month - 3 } else { month + 9 };
    let day_of_year = (153 * month_prime + 2) / 5 + day - 1;
    let day_of_era = year_of_era * 365 + year_of_era / 4 - year_of_era / 100 + day_of_year;
    era as i64 * 146097 + day_of_era as i64 - 719468
}

fn required_range(from: &str, to: &str) -> Result<(String, String), LedgerError> {
    let from = ledger::parse_date(from)?;
    let to = ledger::parse_date(to)?;
    if from > to {
        return Err(LedgerError::Validation(
            "date_range",
            "The start date cannot be after the end date.",
        ));
    }
    Ok((from, to))
}

fn parse_money(value: &str) -> Decimal {
    Decimal::from_str(value.trim()).unwrap_or(Decimal::ZERO)
}

fn money_text(value: &str) -> String {
    format_bhd(parse_money(value))
}

fn kind_rank(kind: &str) -> u8 {
    match kind {
        "opening" => 0,
        "invoice" => 1,
        "additional_charge" => 2,
        "credit_note" => 3,
        "receipt" => 4,
        "refund" => 5,
        "receipt_reversal" => 6,
        "credit_note_reversal" => 7,
        "additional_charge_reversal" => 8,
        "opening_reversal" => 9,
        _ => 10,
    }
}

#[cfg(test)]
mod tests {
    use super::{bucket, civil_days};

    #[test]
    fn aging_buckets_follow_calendar_days() {
        assert_eq!(civil_days("2026-01-31") - civil_days("2026-01-01"), 30);
        assert_eq!(bucket("2026-01-31", "2026-01-31"), "current");
        assert_eq!(bucket("2026-02-01", "2026-01-31"), "days_1_30");
        assert_eq!(bucket("2026-03-02", "2026-01-01"), "days_31_60");
        assert_eq!(bucket("2026-04-01", "2026-01-01"), "days_61_90");
        assert_eq!(bucket("2026-05-01", "2026-01-01"), "days_over_90");
    }
}
