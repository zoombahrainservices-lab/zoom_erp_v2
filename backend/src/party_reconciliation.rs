use std::collections::BTreeMap;
use std::str::FromStr;

use rust_decimal::Decimal;
use serde::Serialize;
use sqlx::PgPool;
use uuid::Uuid;

use crate::access::{ReportScope, RowFilter};
use crate::ledger::{self, LedgerError};
use crate::money::format_bhd;

const BASIS: &str = "The control balance is the posted general-ledger balance of the mapped control account on the as-of date. The subledger is rebuilt from customer or supplier documents dated on or before that date and not reversed by then. Every difference names the journal or document that causes it. Nothing is posted to remove a difference.";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Ledger {
    Receivables,
    Payables,
}

impl Ledger {
    fn name(self) -> &'static str {
        match self {
            Self::Receivables => "receivables",
            Self::Payables => "payables",
        }
    }

    fn role(self) -> &'static str {
        match self {
            Self::Receivables => "accounts_receivable",
            Self::Payables => "accounts_payable",
        }
    }

    // Receivables read debit minus credit. Payables read credit minus debit.
    fn sign(self) -> i32 {
        match self {
            Self::Receivables => 1,
            Self::Payables => -1,
        }
    }

    fn label(self, kind: &str) -> &'static str {
        match (self, kind) {
            (Self::Receivables, "invoice") => "Customer invoices",
            (Self::Receivables, "receipt") => "Customer receipts",
            (Self::Receivables, "credit") => "Credit notes",
            (Self::Receivables, "charge") => "Customer additional charges",
            (Self::Receivables, "refund") => "Customer refunds",
            (Self::Receivables, "opening") => "Customer opening balances",
            (Self::Payables, "bill") => "Supplier bills",
            (Self::Payables, "payment") => "Supplier payments",
            (Self::Payables, "credit") => "Supplier credits",
            (Self::Payables, "charge") => "Supplier additional charges",
            (Self::Payables, "refund") => "Supplier refunds",
            (Self::Payables, "opening") => "Supplier opening balances",
            _ => "Other documents",
        }
    }
}

#[derive(Debug, Serialize)]
pub struct ControlReconciliation {
    pub ledger: &'static str,
    pub as_of: String,
    pub control_account_id: Uuid,
    pub control_account_code: String,
    pub control_account_name: String,
    pub control_balance: String,
    pub subledger_balance: String,
    pub difference: String,
    pub explained_difference: String,
    pub unexplained_difference: String,
    pub open_documents: String,
    pub available_credits: String,
    pub unapplied_payments: String,
    pub breakdown_difference: String,
    pub components: Vec<Component>,
    pub differences: Vec<Difference>,
    pub parties: Vec<PartyBalance>,
    pub basis: &'static str,
    pub scope: Option<ReportScope>,
}

#[derive(Debug, Serialize)]
pub struct Component {
    pub kind: String,
    pub label: &'static str,
    pub count: i64,
    pub subledger: String,
    pub ledger: String,
}

#[derive(Debug, Serialize)]
pub struct Difference {
    pub category: &'static str,
    pub explanation: &'static str,
    pub amount: String,
    pub journal_id: Option<Uuid>,
    pub journal_number: Option<i64>,
    pub accounting_date: Option<String>,
    pub description: String,
    pub reference: String,
    pub vertical_code: Option<String>,
    pub document_kind: Option<String>,
    pub document_id: Option<Uuid>,
    pub document_number: Option<String>,
    pub organization_name: Option<String>,
}

#[derive(Debug, Serialize)]
pub struct PartyBalance {
    pub organization_id: Uuid,
    pub name: String,
    pub party_id: String,
    pub open_documents: String,
    pub available_credits: String,
    pub unapplied_payments: String,
    pub net_balance: String,
    pub ledger_balance: String,
}

// Each document row carries its natural-sign effect, the open or unapplied amount as of $2,
// and its own journal plus its reversal journal.
macro_rules! receivable_documents {
    () => {
        "WITH docs AS (
            SELECT 'invoice'::text AS kind, i.id, i.organization_id, i.vertical_id, i.invoice_date AS doc_date,
                   i.document_number, i.total AS amount, 1 AS sign, i.journal_id,
                   NULL::uuid AS reversal_journal_id, NULL::date AS reversal_date,
                   invoice_open_as_of(i.id, $2::date) AS open_amount
            FROM sales_invoices i
            WHERE i.company_id = $1 AND i.journal_id IS NOT NULL
            UNION ALL
            SELECT 'receipt', r.id, r.organization_id, r.vertical_id, r.receipt_date, r.document_number, r.amount, -1,
                   r.journal_id, r.reversal_journal_id, r.reversal_date,
                   r.amount
                   - COALESCE((SELECT SUM(a.amount) FROM receipt_allocations a
                               WHERE a.receipt_id = r.id AND a.allocation_date <= $2::date
                                 AND (a.release_date IS NULL OR a.release_date > $2::date)), 0)
                   - COALESCE((SELECT SUM(a.amount) FROM customer_refund_applications a
                               JOIN customer_refunds f ON f.id = a.refund_id
                               WHERE a.receipt_id = r.id AND f.refund_date <= $2::date
                                 AND (f.reversal_date IS NULL OR f.reversal_date > $2::date)
                                 AND (a.release_date IS NULL OR a.release_date > $2::date)), 0)
            FROM customer_receipts r
            WHERE r.company_id = $1 AND r.journal_id IS NOT NULL
            UNION ALL
            SELECT CASE WHEN c.kind = 'credit' THEN 'credit' ELSE 'charge' END, c.id, c.organization_id, c.vertical_id,
                   c.correction_date, c.document_number, c.total, CASE WHEN c.kind = 'credit' THEN -1 ELSE 1 END,
                   c.journal_id, c.reversal_journal_id, c.reversal_date,
                   CASE WHEN c.kind = 'credit' THEN
                       c.total
                       - COALESCE((SELECT SUM(a.amount) FROM customer_credit_allocations a
                                   WHERE a.correction_id = c.id AND a.allocation_date <= $2::date
                                     AND (a.release_date IS NULL OR a.release_date > $2::date)), 0)
                       - COALESCE((SELECT SUM(a.amount) FROM customer_refund_applications a
                                   JOIN customer_refunds f ON f.id = a.refund_id
                                   WHERE a.correction_id = c.id AND f.refund_date <= $2::date
                                     AND (f.reversal_date IS NULL OR f.reversal_date > $2::date)
                                     AND (a.release_date IS NULL OR a.release_date > $2::date)), 0)
                   ELSE
                       c.total
                       - COALESCE((SELECT SUM(a.amount) FROM receipt_allocations a
                                   WHERE a.correction_id = c.id AND a.allocation_date <= $2::date
                                     AND (a.release_date IS NULL OR a.release_date > $2::date)), 0)
                   END
            FROM customer_corrections c
            WHERE c.company_id = $1 AND c.journal_id IS NOT NULL
            UNION ALL
            SELECT 'refund', f.id, f.organization_id, f.vertical_id, f.refund_date, f.document_number, f.amount, 1,
                   f.journal_id, f.reversal_journal_id, f.reversal_date, 0
            FROM customer_refunds f
            WHERE f.company_id = $1 AND f.journal_id IS NOT NULL
            UNION ALL
            SELECT 'opening', p.id, p.organization_id, p.vertical_id, p.document_date, p.document_number, p.amount, 1,
                   p.journal_id, p.reversal_journal_id, p.reversal_date,
                   p.amount
                   - COALESCE((SELECT SUM(a.amount) FROM receipt_allocations a
                               WHERE a.opening_id = p.id AND a.allocation_date <= $2::date
                                 AND (a.release_date IS NULL OR a.release_date > $2::date)), 0)
            FROM party_openings p
            WHERE p.company_id = $1 AND p.kind = 'receivable' AND p.journal_id IS NOT NULL
        ), doc_journals AS (
            SELECT journal_id AS id FROM docs
            UNION SELECT reversal_journal_id FROM docs WHERE reversal_journal_id IS NOT NULL
        ) "
    };
}

macro_rules! payable_documents {
    () => {
        "WITH docs AS (
            SELECT 'bill'::text AS kind, b.id, b.organization_id, b.vertical_id, b.bill_date AS doc_date,
                   b.document_number, b.total AS amount, 1 AS sign, b.journal_id,
                   NULL::uuid AS reversal_journal_id, NULL::date AS reversal_date,
                   bill_open_as_of(b.id, $2::date) AS open_amount
            FROM supplier_bills b
            WHERE b.company_id = $1 AND b.journal_id IS NOT NULL
            UNION ALL
            SELECT 'payment', p.id, p.organization_id, p.vertical_id, p.payment_date, p.document_number, p.amount, -1,
                   p.journal_id, p.reversal_journal_id, p.reversal_date,
                   p.amount
                   - COALESCE((SELECT SUM(a.amount) FROM supplier_payment_allocations a
                               WHERE a.payment_id = p.id AND a.allocation_date <= $2::date
                                 AND (a.release_date IS NULL OR a.release_date > $2::date)), 0)
                   - COALESCE((SELECT SUM(a.amount) FROM supplier_refund_applications a
                               JOIN supplier_refunds f ON f.id = a.refund_id
                               WHERE a.payment_id = p.id AND f.refund_date <= $2::date
                                 AND (f.reversal_date IS NULL OR f.reversal_date > $2::date)
                                 AND (a.release_date IS NULL OR a.release_date > $2::date)), 0)
            FROM supplier_payments p
            WHERE p.company_id = $1 AND p.liability_role = 'accounts_payable' AND p.journal_id IS NOT NULL
            UNION ALL
            SELECT CASE WHEN c.kind = 'credit' THEN 'credit' ELSE 'charge' END, c.id, c.organization_id, c.vertical_id,
                   c.correction_date, c.document_number, c.total, CASE WHEN c.kind = 'credit' THEN -1 ELSE 1 END,
                   c.journal_id, c.reversal_journal_id, c.reversal_date,
                   CASE WHEN c.kind = 'credit' THEN
                       c.total
                       - COALESCE((SELECT SUM(a.amount) FROM supplier_credit_allocations a
                                   WHERE a.correction_id = c.id AND a.allocation_date <= $2::date
                                     AND (a.release_date IS NULL OR a.release_date > $2::date)), 0)
                       - COALESCE((SELECT SUM(a.amount) FROM supplier_refund_applications a
                                   JOIN supplier_refunds f ON f.id = a.refund_id
                                   WHERE a.correction_id = c.id AND f.refund_date <= $2::date
                                     AND (f.reversal_date IS NULL OR f.reversal_date > $2::date)
                                     AND (a.release_date IS NULL OR a.release_date > $2::date)), 0)
                   ELSE
                       c.total
                       - COALESCE((SELECT SUM(a.amount) FROM supplier_payment_allocations a
                                   WHERE a.correction_id = c.id AND a.allocation_date <= $2::date
                                     AND (a.release_date IS NULL OR a.release_date > $2::date)), 0)
                   END
            FROM supplier_corrections c
            WHERE c.company_id = $1 AND c.journal_id IS NOT NULL
            UNION ALL
            SELECT 'refund', f.id, f.organization_id, f.vertical_id, f.refund_date, f.document_number, f.amount, 1,
                   f.journal_id, f.reversal_journal_id, f.reversal_date, 0
            FROM supplier_refunds f
            WHERE f.company_id = $1 AND f.journal_id IS NOT NULL
            UNION ALL
            SELECT 'opening', p.id, p.organization_id, p.vertical_id, p.document_date, p.document_number, p.amount, 1,
                   p.journal_id, p.reversal_journal_id, p.reversal_date,
                   p.amount
                   - COALESCE((SELECT SUM(a.amount) FROM supplier_payment_allocations a
                               WHERE a.opening_id = p.id AND a.allocation_date <= $2::date
                                 AND (a.release_date IS NULL OR a.release_date > $2::date)), 0)
            FROM party_openings p
            WHERE p.company_id = $1 AND p.kind = 'payable' AND p.journal_id IS NOT NULL
        ), doc_journals AS (
            SELECT journal_id AS id FROM docs
            UNION SELECT reversal_journal_id FROM docs WHERE reversal_journal_id IS NOT NULL
        ) "
    };
}

// $3 natural sign, $4 control account, $5/$6 vertical filter.
macro_rules! document_rows {
    () => {
        "SELECT d.kind, d.id, d.organization_id, o.name, v.code, d.doc_date::text,
                COALESCE(d.document_number, ''),
                (CASE WHEN d.doc_date <= $2::date AND (d.reversal_date IS NULL OR d.reversal_date > $2::date)
                      THEN d.sign * d.amount ELSE 0 END)::text,
                (CASE WHEN d.doc_date <= $2::date AND (d.reversal_date IS NULL OR d.reversal_date > $2::date)
                      THEN d.open_amount ELSE 0 END)::text,
                (COALESCE((
                    SELECT SUM(l.debit - l.credit)
                    FROM journal_lines l
                    JOIN journals j ON j.id = l.journal_id
                    WHERE j.id IN (d.journal_id, d.reversal_journal_id) AND j.state = 'posted'
                      AND j.accounting_date <= $2::date AND l.account_id = $4
                ), 0) * $3::int)::text
         FROM docs d
         JOIN organizations o ON o.id = d.organization_id
         LEFT JOIN business_verticals v ON v.id = d.vertical_id
         WHERE ($5::uuid[] IS NULL OR d.vertical_id = ANY($5::uuid[]) OR ($6::boolean AND d.vertical_id IS NULL))
         ORDER BY o.name, d.doc_date, d.id"
    };
}

macro_rules! unattributed_rows {
    () => {
        "SELECT j.id, j.posted_number, j.accounting_date::text, j.description,
                COALESCE(NULLIF(j.business_reference, ''), j.reference, ''),
                COALESCE(j.source_kind, ''), j.reversal_of_journal_id IS NOT NULL,
                COALESCE(o.id IN (SELECT id FROM doc_journals), false),
                v.code,
                (SUM(l.debit - l.credit) * $3::int)::text
         FROM journal_lines l
         JOIN journals j ON j.id = l.journal_id
         LEFT JOIN journals o ON o.id = j.reversal_of_journal_id
         LEFT JOIN business_verticals v ON v.id = j.vertical_id
         WHERE j.company_id = $1 AND j.state = 'posted' AND j.accounting_date <= $2::date
           AND l.account_id = $4
           AND j.id NOT IN (SELECT id FROM doc_journals)
           AND ($5::uuid[] IS NULL OR j.vertical_id = ANY($5::uuid[]) OR ($6::boolean AND j.vertical_id IS NULL))
         GROUP BY j.id, o.id, v.code
         ORDER BY j.accounting_date, j.posted_number"
    };
}

const RECEIVABLE_DOCUMENTS: &str = concat!(receivable_documents!(), document_rows!());
const RECEIVABLE_UNATTRIBUTED: &str = concat!(receivable_documents!(), unattributed_rows!());
const PAYABLE_DOCUMENTS: &str = concat!(payable_documents!(), document_rows!());
const PAYABLE_UNATTRIBUTED: &str = concat!(payable_documents!(), unattributed_rows!());

type DocumentRow = (
    String,
    Uuid,
    Uuid,
    String,
    Option<String>,
    String,
    String,
    String,
    String,
    String,
);

type UnattributedRow = (
    Uuid,
    Option<i64>,
    String,
    String,
    String,
    String,
    bool,
    bool,
    Option<String>,
    String,
);

#[derive(Default)]
struct PartyTotals {
    name: String,
    open_documents: Decimal,
    available_credits: Decimal,
    unapplied_payments: Decimal,
    net_balance: Decimal,
    ledger_balance: Decimal,
}

pub async fn reconcile(
    pool: &PgPool,
    company_id: Uuid,
    ledger: Ledger,
    as_of: &str,
    filter: &RowFilter,
) -> Result<ControlReconciliation, LedgerError> {
    let as_of = ledger::parse_date(as_of)?;
    let control = sqlx::query_as::<_, (Uuid, String, String)>(
        "SELECT a.id, a.code, a.name
         FROM control_accounts c
         JOIN accounting_accounts a ON a.id = c.account_id
         WHERE c.company_id = $1 AND c.role = $2",
    )
    .bind(company_id)
    .bind(ledger.role())
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?
    .ok_or(match ledger {
        Ledger::Receivables => LedgerError::Validation(
            "receivable_required",
            "Map an accounts receivable control account before reconciling receivables.",
        ),
        Ledger::Payables => LedgerError::Validation(
            "payable_required",
            "Map an accounts payable control account before reconciling payables.",
        ),
    })?;
    let control_balance = sqlx::query_scalar::<_, String>(
        "SELECT (COALESCE(SUM(l.debit - l.credit), 0) * $3::int)::text
         FROM journal_lines l
         JOIN journals j ON j.id = l.journal_id
         WHERE j.company_id = $1 AND j.state = 'posted' AND j.accounting_date <= $2::date
           AND l.account_id = $4
           AND ($5::uuid[] IS NULL OR j.vertical_id = ANY($5::uuid[]) OR ($6::boolean AND j.vertical_id IS NULL))",
    )
    .bind(company_id)
    .bind(&as_of)
    .bind(ledger.sign())
    .bind(control.0)
    .bind(filter.ids.clone())
    .bind(filter.unassigned)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    let control_balance = amount(&control_balance)?;

    let (documents_sql, unattributed_sql) = match ledger {
        Ledger::Receivables => (RECEIVABLE_DOCUMENTS, RECEIVABLE_UNATTRIBUTED),
        Ledger::Payables => (PAYABLE_DOCUMENTS, PAYABLE_UNATTRIBUTED),
    };
    let documents = sqlx::query_as::<_, DocumentRow>(documents_sql)
        .bind(company_id)
        .bind(&as_of)
        .bind(ledger.sign())
        .bind(control.0)
        .bind(filter.ids.clone())
        .bind(filter.unassigned)
        .fetch_all(pool)
        .await
        .map_err(ledger::database)?;
    let unattributed = sqlx::query_as::<_, UnattributedRow>(unattributed_sql)
        .bind(company_id)
        .bind(&as_of)
        .bind(ledger.sign())
        .bind(control.0)
        .bind(filter.ids.clone())
        .bind(filter.unassigned)
        .fetch_all(pool)
        .await
        .map_err(ledger::database)?;

    let mut components: BTreeMap<String, (i64, Decimal, Decimal)> = BTreeMap::new();
    let mut parties: BTreeMap<Uuid, PartyTotals> = BTreeMap::new();
    let mut differences = Vec::new();
    let mut subledger = Decimal::ZERO;
    let mut open_documents = Decimal::ZERO;
    let mut available_credits = Decimal::ZERO;
    let mut unapplied_payments = Decimal::ZERO;

    for row in documents {
        let (
            kind,
            id,
            organization_id,
            name,
            vertical_code,
            doc_date,
            number,
            expected,
            open,
            posted,
        ) = row;
        let expected = amount(&expected)?;
        let open = amount(&open)?;
        let posted = amount(&posted)?;
        if expected.is_zero() && open.is_zero() && posted.is_zero() {
            continue;
        }
        let party = parties.entry(organization_id).or_default();
        party.name.clone_from(&name);
        party.net_balance += expected;
        party.ledger_balance += posted;
        match kind.as_str() {
            "receipt" | "payment" => {
                party.unapplied_payments += open;
                unapplied_payments += open;
            }
            "credit" => {
                party.available_credits += open;
                available_credits += open;
            }
            "refund" => {}
            _ => {
                party.open_documents += open;
                open_documents += open;
            }
        }
        subledger += expected;
        let entry = components.entry(kind.clone()).or_default();
        if !expected.is_zero() {
            entry.0 += 1;
        }
        entry.1 += expected;
        entry.2 += posted;
        if posted != expected {
            let (category, explanation) = if posted.is_zero() {
                (
                    "document_not_on_control",
                    "The document's journal has no line on the current control account for this date. The control mapping may have changed after the document was posted.",
                )
            } else if expected.is_zero() {
                (
                    "control_moved_outside_document_dates",
                    "The control account moved for this document on a date when the document was not yet active or was already reversed.",
                )
            } else {
                (
                    "document_amount_differs",
                    "The amount on the control account differs from the document amount for this date.",
                )
            };
            differences.push(Difference {
                category,
                explanation,
                amount: format_bhd(posted - expected),
                journal_id: None,
                journal_number: None,
                accounting_date: Some(doc_date),
                description: ledger.label(&kind).to_owned(),
                reference: String::new(),
                vertical_code,
                document_kind: Some(kind),
                document_id: Some(id),
                document_number: Some(number),
                organization_name: Some(name),
            });
        }
    }

    for row in unattributed {
        let (
            journal_id,
            journal_number,
            accounting_date,
            description,
            reference,
            source_kind,
            is_reversal,
            reverses_document,
            vertical_code,
            value,
        ) = row;
        let (category, explanation) = match (source_kind.as_str(), is_reversal, reverses_document) {
            ("opening" | "opening_reversed", _, _) => (
                "account_opening_without_party",
                "Account-level opening balance on the control account. It names no customer or supplier, so no party balance includes it.",
            ),
            ("", true, true) => (
                "reversal_outside_document",
                "A journal reversal of a customer or supplier document that was not made through that document. The document still counts in the subledger.",
            ),
            ("", true, false) => (
                "manual_reversal",
                "Reversal of a manual journal on the control account. It names no customer or supplier.",
            ),
            ("", false, _) => (
                "manual_journal",
                "Manual journal on the control account. It names no customer or supplier.",
            ),
            _ => (
                "other_workflow",
                "Posted by a workflow that is not a document in this subledger.",
            ),
        };
        differences.push(Difference {
            category,
            explanation,
            amount: format_bhd(amount(&value)?),
            journal_id: Some(journal_id),
            journal_number,
            accounting_date: Some(accounting_date),
            description,
            reference,
            vertical_code,
            document_kind: None,
            document_id: None,
            document_number: None,
            organization_name: None,
        });
    }

    let difference = control_balance - subledger;
    let mut explained = Decimal::ZERO;
    for item in &differences {
        explained += amount(&item.amount)?;
    }
    let mut parties = parties
        .into_iter()
        .map(|(organization_id, totals)| PartyBalance {
            organization_id,
            name: totals.name,
            party_id: String::new(),
            open_documents: format_bhd(totals.open_documents),
            available_credits: format_bhd(totals.available_credits),
            unapplied_payments: format_bhd(totals.unapplied_payments),
            net_balance: format_bhd(totals.net_balance),
            ledger_balance: format_bhd(totals.ledger_balance),
        })
        .collect::<Vec<_>>();
    if !parties.is_empty() {
        let ids: Vec<Uuid> = parties.iter().map(|party| party.organization_id).collect();
        let references = sqlx::query_as::<_, (Uuid, String)>(
            "SELECT DISTINCT ON (organization_id) organization_id, reference_text
             FROM party_references
             WHERE company_id = $1 AND organization_id = ANY($2)
             ORDER BY organization_id, canonical DESC, group_context DESC, created_at, id",
        )
        .bind(company_id)
        .bind(&ids)
        .fetch_all(pool)
        .await
        .map_err(ledger::database)?;
        let mut by_party = BTreeMap::new();
        for (organization_id, reference) in references {
            by_party.insert(organization_id, reference);
        }
        for party in &mut parties {
            if let Some(reference) = by_party.remove(&party.organization_id) {
                party.party_id = reference;
            }
        }
    }
    parties.sort_by(|left, right| {
        left.name
            .cmp(&right.name)
            .then(left.organization_id.cmp(&right.organization_id))
    });
    Ok(ControlReconciliation {
        ledger: ledger.name(),
        as_of,
        control_account_id: control.0,
        control_account_code: control.1,
        control_account_name: control.2,
        control_balance: format_bhd(control_balance),
        subledger_balance: format_bhd(subledger),
        difference: format_bhd(difference),
        explained_difference: format_bhd(explained),
        unexplained_difference: format_bhd(difference - explained),
        open_documents: format_bhd(open_documents),
        available_credits: format_bhd(available_credits),
        unapplied_payments: format_bhd(unapplied_payments),
        breakdown_difference: format_bhd(
            subledger - (open_documents - available_credits - unapplied_payments),
        ),
        components: components
            .into_iter()
            .map(|(kind, (count, subledger, ledger_amount))| Component {
                label: ledger.label(&kind),
                kind,
                count,
                subledger: format_bhd(subledger),
                ledger: format_bhd(ledger_amount),
            })
            .collect(),
        differences,
        parties,
        basis: BASIS,
        scope: None,
    })
}

pub const BALANCE_BASIS: &str = "Posted documents on or before the as-of date. Customer receivable is open invoices, additional charges, and receivable openings. Supplier payable is open bills, additional charges, and payable openings. An advance is an unapplied receipt or payment. Available posted credit is an unapplied credit note. Receivables are not offset against payables. This is not a credit limit.";

#[derive(Debug, Clone, Serialize)]
pub struct PartyBalanceSummary {
    pub organization_id: Uuid,
    pub customer_receivable: String,
    pub customer_advances: String,
    pub customer_credits: String,
    pub supplier_payable: String,
    pub supplier_advances: String,
    pub supplier_credits: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct BalancePage {
    pub as_of: String,
    pub basis: &'static str,
    pub scope: ReportScope,
    pub balances: Vec<PartyBalanceSummary>,
}

const RECEIVABLE_SUMMARY: &str = "
SELECT organization_id,
       COALESCE(SUM(open_amount) FILTER (WHERE kind IN ('invoice', 'charge', 'opening')), 0)::text,
       COALESCE(SUM(open_amount) FILTER (WHERE kind = 'credit'), 0)::text,
       COALESCE(SUM(open_amount) FILTER (WHERE kind = 'receipt'), 0)::text
FROM (
    SELECT 'invoice'::text AS kind, i.organization_id, i.vertical_id, i.invoice_date AS doc_date,
           NULL::date AS reversal_date, invoice_open_as_of(i.id, $2::date) AS open_amount
    FROM sales_invoices i
    WHERE i.company_id = $1 AND i.journal_id IS NOT NULL AND i.organization_id = ANY($3::uuid[])
    UNION ALL
    SELECT 'receipt', r.organization_id, r.vertical_id, r.receipt_date, r.reversal_date,
           r.amount
           - COALESCE((SELECT SUM(a.amount) FROM receipt_allocations a
                       WHERE a.receipt_id = r.id AND a.allocation_date <= $2::date
                         AND (a.release_date IS NULL OR a.release_date > $2::date)), 0)
           - COALESCE((SELECT SUM(a.amount) FROM customer_refund_applications a
                       JOIN customer_refunds f ON f.id = a.refund_id
                       WHERE a.receipt_id = r.id AND f.refund_date <= $2::date
                         AND (f.reversal_date IS NULL OR f.reversal_date > $2::date)
                         AND (a.release_date IS NULL OR a.release_date > $2::date)), 0)
    FROM customer_receipts r
    WHERE r.company_id = $1 AND r.journal_id IS NOT NULL AND r.organization_id = ANY($3::uuid[])
    UNION ALL
    SELECT CASE WHEN c.kind = 'credit' THEN 'credit' ELSE 'charge' END, c.organization_id, c.vertical_id,
           c.correction_date, c.reversal_date,
           CASE WHEN c.kind = 'credit' THEN
               c.total
               - COALESCE((SELECT SUM(a.amount) FROM customer_credit_allocations a
                           WHERE a.correction_id = c.id AND a.allocation_date <= $2::date
                             AND (a.release_date IS NULL OR a.release_date > $2::date)), 0)
               - COALESCE((SELECT SUM(a.amount) FROM customer_refund_applications a
                           JOIN customer_refunds f ON f.id = a.refund_id
                           WHERE a.correction_id = c.id AND f.refund_date <= $2::date
                             AND (f.reversal_date IS NULL OR f.reversal_date > $2::date)
                             AND (a.release_date IS NULL OR a.release_date > $2::date)), 0)
           ELSE
               c.total
               - COALESCE((SELECT SUM(a.amount) FROM receipt_allocations a
                           WHERE a.correction_id = c.id AND a.allocation_date <= $2::date
                             AND (a.release_date IS NULL OR a.release_date > $2::date)), 0)
           END
    FROM customer_corrections c
    WHERE c.company_id = $1 AND c.journal_id IS NOT NULL AND c.organization_id = ANY($3::uuid[])
    UNION ALL
    SELECT 'opening', p.organization_id, p.vertical_id, p.document_date, p.reversal_date,
           p.amount
           - COALESCE((SELECT SUM(a.amount) FROM receipt_allocations a
                       WHERE a.opening_id = p.id AND a.allocation_date <= $2::date
                         AND (a.release_date IS NULL OR a.release_date > $2::date)), 0)
    FROM party_openings p
    WHERE p.company_id = $1 AND p.kind = 'receivable' AND p.journal_id IS NOT NULL
      AND p.organization_id = ANY($3::uuid[])
) docs
WHERE doc_date <= $2::date
  AND (reversal_date IS NULL OR reversal_date > $2::date)
  AND ($4::uuid[] IS NULL OR vertical_id = ANY($4::uuid[]) OR ($5::boolean AND vertical_id IS NULL))
GROUP BY organization_id";

const PAYABLE_SUMMARY: &str = "
SELECT organization_id,
       COALESCE(SUM(open_amount) FILTER (WHERE kind IN ('bill', 'charge', 'opening')), 0)::text,
       COALESCE(SUM(open_amount) FILTER (WHERE kind = 'credit'), 0)::text,
       COALESCE(SUM(open_amount) FILTER (WHERE kind = 'payment'), 0)::text
FROM (
    SELECT 'bill'::text AS kind, b.organization_id, b.vertical_id, b.bill_date AS doc_date,
           NULL::date AS reversal_date, bill_open_as_of(b.id, $2::date) AS open_amount
    FROM supplier_bills b
    WHERE b.company_id = $1 AND b.journal_id IS NOT NULL AND b.organization_id = ANY($3::uuid[])
    UNION ALL
    SELECT 'payment', p.organization_id, p.vertical_id, p.payment_date, p.reversal_date,
           p.amount
           - COALESCE((SELECT SUM(a.amount) FROM supplier_payment_allocations a
                       WHERE a.payment_id = p.id AND a.allocation_date <= $2::date
                         AND (a.release_date IS NULL OR a.release_date > $2::date)), 0)
           - COALESCE((SELECT SUM(a.amount) FROM supplier_refund_applications a
                       JOIN supplier_refunds f ON f.id = a.refund_id
                       WHERE a.payment_id = p.id AND f.refund_date <= $2::date
                         AND (f.reversal_date IS NULL OR f.reversal_date > $2::date)
                         AND (a.release_date IS NULL OR a.release_date > $2::date)), 0)
    FROM supplier_payments p
    WHERE p.company_id = $1 AND p.liability_role = 'accounts_payable' AND p.journal_id IS NOT NULL
      AND p.organization_id = ANY($3::uuid[])
    UNION ALL
    SELECT CASE WHEN c.kind = 'credit' THEN 'credit' ELSE 'charge' END, c.organization_id, c.vertical_id,
           c.correction_date, c.reversal_date,
           CASE WHEN c.kind = 'credit' THEN
               c.total
               - COALESCE((SELECT SUM(a.amount) FROM supplier_credit_allocations a
                           WHERE a.correction_id = c.id AND a.allocation_date <= $2::date
                             AND (a.release_date IS NULL OR a.release_date > $2::date)), 0)
               - COALESCE((SELECT SUM(a.amount) FROM supplier_refund_applications a
                           JOIN supplier_refunds f ON f.id = a.refund_id
                           WHERE a.correction_id = c.id AND f.refund_date <= $2::date
                             AND (f.reversal_date IS NULL OR f.reversal_date > $2::date)
                             AND (a.release_date IS NULL OR a.release_date > $2::date)), 0)
           ELSE
               c.total
               - COALESCE((SELECT SUM(a.amount) FROM supplier_payment_allocations a
                           WHERE a.correction_id = c.id AND a.allocation_date <= $2::date
                             AND (a.release_date IS NULL OR a.release_date > $2::date)), 0)
           END
    FROM supplier_corrections c
    WHERE c.company_id = $1 AND c.journal_id IS NOT NULL AND c.organization_id = ANY($3::uuid[])
    UNION ALL
    SELECT 'opening', p.organization_id, p.vertical_id, p.document_date, p.reversal_date,
           p.amount
           - COALESCE((SELECT SUM(a.amount) FROM supplier_payment_allocations a
                       WHERE a.opening_id = p.id AND a.allocation_date <= $2::date
                         AND (a.release_date IS NULL OR a.release_date > $2::date)), 0)
    FROM party_openings p
    WHERE p.company_id = $1 AND p.kind = 'payable' AND p.journal_id IS NOT NULL
      AND p.organization_id = ANY($3::uuid[])
) docs
WHERE doc_date <= $2::date
  AND (reversal_date IS NULL OR reversal_date > $2::date)
  AND ($4::uuid[] IS NULL OR vertical_id = ANY($4::uuid[]) OR ($5::boolean AND vertical_id IS NULL))
GROUP BY organization_id";

#[derive(Default)]
struct PartySides {
    customer_open: Decimal,
    customer_credits: Decimal,
    customer_advances: Decimal,
    supplier_open: Decimal,
    supplier_credits: Decimal,
    supplier_advances: Decimal,
}

pub async fn balance_summaries(
    pool: &PgPool,
    company_id: Uuid,
    as_of: &str,
    organization_ids: &[Uuid],
    filter: &RowFilter,
    scope: ReportScope,
) -> Result<BalancePage, LedgerError> {
    let as_of = ledger::parse_date(as_of)?;
    let mut ids = Vec::new();
    for id in organization_ids {
        if !ids.contains(id) {
            ids.push(*id);
        }
    }
    if ids.len() > 100 {
        return Err(LedgerError::Validation(
            "party_page",
            "Ask for balances for at most 100 parties at a time.",
        ));
    }
    if !ids.is_empty() {
        let found = sqlx::query_scalar::<_, i64>(
            "SELECT COUNT(*)::bigint FROM organizations WHERE company_id = $1 AND id = ANY($2::uuid[])",
        )
        .bind(company_id)
        .bind(&ids)
        .fetch_one(pool)
        .await
        .map_err(ledger::database)?;
        if found != ids.len() as i64 {
            return Err(LedgerError::NotFound);
        }
    }
    let mut rows: BTreeMap<Uuid, PartySides> = BTreeMap::new();
    for id in &ids {
        rows.insert(*id, PartySides::default());
    }
    load_side(
        pool,
        company_id,
        &as_of,
        &ids,
        filter,
        SummaryQuery {
            sql: RECEIVABLE_SUMMARY,
            customer: true,
        },
        &mut rows,
    )
    .await?;
    load_side(
        pool,
        company_id,
        &as_of,
        &ids,
        filter,
        SummaryQuery {
            sql: PAYABLE_SUMMARY,
            customer: false,
        },
        &mut rows,
    )
    .await?;
    Ok(BalancePage {
        as_of,
        basis: BALANCE_BASIS,
        scope,
        balances: ids
            .into_iter()
            .map(|id| {
                let totals = rows.remove(&id).unwrap_or_default();
                PartyBalanceSummary {
                    organization_id: id,
                    customer_receivable: format_bhd(totals.customer_open),
                    customer_advances: format_bhd(totals.customer_advances),
                    customer_credits: format_bhd(totals.customer_credits),
                    supplier_payable: format_bhd(totals.supplier_open),
                    supplier_advances: format_bhd(totals.supplier_advances),
                    supplier_credits: format_bhd(totals.supplier_credits),
                }
            })
            .collect(),
    })
}

struct SummaryQuery {
    sql: &'static str,
    customer: bool,
}

async fn load_side(
    pool: &PgPool,
    company_id: Uuid,
    as_of: &str,
    ids: &[Uuid],
    filter: &RowFilter,
    query: SummaryQuery,
    rows: &mut BTreeMap<Uuid, PartySides>,
) -> Result<(), LedgerError> {
    if ids.is_empty() {
        return Ok(());
    }
    let loaded = sqlx::query_as::<_, (Uuid, String, String, String)>(query.sql)
        .bind(company_id)
        .bind(as_of)
        .bind(ids)
        .bind(filter.ids.clone())
        .bind(filter.unassigned)
        .fetch_all(pool)
        .await
        .map_err(ledger::database)?;
    for (id, open, credits, advances) in loaded {
        let Some(party) = rows.get_mut(&id) else {
            continue;
        };
        if query.customer {
            party.customer_open = amount(&open)?;
            party.customer_credits = amount(&credits)?;
            party.customer_advances = amount(&advances)?;
        } else {
            party.supplier_open = amount(&open)?;
            party.supplier_credits = amount(&credits)?;
            party.supplier_advances = amount(&advances)?;
        }
    }
    Ok(())
}

fn amount(value: &str) -> Result<Decimal, LedgerError> {
    Decimal::from_str(value.trim()).map_err(|_| LedgerError::Unavailable)
}
