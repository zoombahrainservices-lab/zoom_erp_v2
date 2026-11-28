use serde::Serialize;
use sqlx::{PgPool, Postgres, Transaction};
use uuid::Uuid;

use crate::ledger::{self, LedgerError};

pub const EXPORT_LIMIT: i64 = 10_000;

/// Event type prefixes per category. Anything else is company setup.
const CATEGORIES: &[(&str, &[&str])] = &[
    ("sales", &["quotation\\_%", "sales\\_%", "customer\\_%"]),
    ("purchases", &["supplier\\_%", "direct\\_expense\\_%"]),
    ("banking", &["bank\\_%", "cheque\\_%"]),
    (
        "journals",
        &[
            "journal\\_%",
            "fiscal\\_period\\_%",
            "opening\\_%",
            "party\\_opening\\_%",
        ],
    ),
    ("jobs", &["job\\_%", "record\\_%"]),
    ("assets", &["asset\\_%"]),
    ("attachments", &["attachment\\_%"]),
    (
        "access",
        &["membership\\_%", "platform\\_%", "user\\_%", "audit\\_%"],
    ),
];

#[derive(Debug, Default)]
pub struct Filter {
    pub from: Option<String>,
    pub to: Option<String>,
    pub category: Option<String>,
    pub actor: Option<String>,
    pub search: Option<String>,
    pub vertical: Option<String>,
    pub cursor: Option<String>,
    pub limit: i64,
}

#[derive(Debug, Serialize)]
pub struct Page {
    pub events: Vec<Event>,
    pub next_cursor: Option<String>,
}

#[derive(Debug, Serialize)]
pub struct Event {
    pub id: Uuid,
    /// UTC, RFC 3339 with microseconds.
    pub occurred_at: String,
    pub event_type: String,
    pub category: &'static str,
    pub outcome: String,
    pub actor: Option<String>,
    pub target_user: Option<String>,
    pub detail: Option<String>,
    pub reason: Option<String>,
    pub vertical: Option<VerticalRef>,
    pub document: Option<DocumentRef>,
    pub journal: Option<JournalRef>,
    /// The document or journal this one corrects or reverses.
    pub original: Option<DocumentRef>,
    pub reversed_by: Option<JournalRef>,
}

#[derive(Debug, Serialize)]
pub struct VerticalRef {
    pub id: Uuid,
    pub code: String,
    pub name: String,
}

#[derive(Debug, Serialize)]
pub struct DocumentRef {
    pub kind: String,
    pub id: Option<Uuid>,
    pub number: Option<String>,
}

#[derive(Debug, Serialize)]
pub struct JournalRef {
    pub id: Uuid,
    pub posted_number: Option<i64>,
    pub number: Option<String>,
    pub reference: String,
}

pub(crate) async fn record_document(
    tx: &mut Transaction<'_, Postgres>,
    event_type: &str,
    actor: Uuid,
    company_id: Uuid,
    document: (&'static str, Uuid),
    detail: &str,
) -> Result<(), LedgerError> {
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
    .await
    .map_err(ledger::database)?;
    Ok(())
}

/// The stored total of a document before a draft update, locked for the update.
pub(crate) async fn draft_total(
    tx: &mut Transaction<'_, Postgres>,
    table: &'static str,
    company_id: Uuid,
    document_id: Uuid,
) -> Result<Option<String>, LedgerError> {
    let sql = match table {
        "sales_quotations" => {
            "SELECT total::text FROM sales_quotations WHERE id = $1 AND company_id = $2 FOR UPDATE"
        }
        "sales_invoices" => {
            "SELECT total::text FROM sales_invoices WHERE id = $1 AND company_id = $2 FOR UPDATE"
        }
        "supplier_bills" => {
            "SELECT total::text FROM supplier_bills WHERE id = $1 AND company_id = $2 FOR UPDATE"
        }
        _ => unreachable!("draft_total is only called with document tables"),
    };
    sqlx::query_scalar::<_, String>(sql)
        .bind(document_id)
        .bind(company_id)
        .fetch_optional(&mut **tx)
        .await
        .map_err(ledger::database)
}

pub(crate) fn draft_change(version: i64, previous: Option<&str>, total: &str) -> String {
    match previous {
        Some(previous) if previous != total => {
            format!("draft version {version} saved; total {previous} -> {total} BHD")
        }
        _ => format!("draft version {version} saved; total {total} BHD"),
    }
}

pub async fn record_export(
    pool: &PgPool,
    actor: Uuid,
    company_id: Uuid,
    rows: usize,
) -> Result<(), LedgerError> {
    sqlx::query(
        "INSERT INTO security_audit_events (event_type, outcome, actor_user_id, company_id, detail)
         VALUES ('audit_history_exported', 'success', $1, $2, $3)",
    )
    .bind(actor)
    .bind(company_id)
    .bind(format!("{rows} events exported"))
    .execute(pool)
    .await
    .map_err(ledger::database)?;
    Ok(())
}

pub fn category_of(event_type: &str) -> &'static str {
    for (name, prefixes) in CATEGORIES {
        if prefixes
            .iter()
            .any(|prefix| event_type.starts_with(&prefix.trim_end_matches('%').replace('\\', "")))
        {
            return name;
        }
    }
    "setup"
}

#[derive(sqlx::FromRow)]
struct Row {
    id: Uuid,
    cursor_time: String,
    occurred_at: String,
    event_type: String,
    outcome: String,
    actor: Option<String>,
    target_user: Option<String>,
    detail: Option<String>,
    reason: Option<String>,
    vertical_id: Option<Uuid>,
    vertical_code: Option<String>,
    vertical_name: Option<String>,
    document_kind: Option<String>,
    document_id: Option<Uuid>,
    document_number: Option<String>,
    journal_id: Option<Uuid>,
    journal_posted_number: Option<i64>,
    journal_number: Option<String>,
    journal_reference: Option<String>,
    original_kind: Option<String>,
    original_id: Option<Uuid>,
    original_number: Option<String>,
    reversal_id: Option<Uuid>,
    reversal_posted_number: Option<i64>,
    reversal_number: Option<String>,
    reversal_reference: Option<String>,
}

// Events written before migration 0026 have no document columns, so the document is
// derived from the linked journal (or the journal it reverses) or, for attachment
// events, from the attachment id the event recorded.
const LIST_SQL: &str = r#"
SELECT e.id,
       e.occurred_at::text AS cursor_time,
       to_char(e.occurred_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"') AS occurred_at,
       e.event_type,
       e.outcome,
       actor.username AS actor,
       target.username AS target_user,
       e.detail,
       COALESCE(j.reversal_reason, doc.reason) AS reason,
       v.id AS vertical_id,
       v.code AS vertical_code,
       v.name AS vertical_name,
       link.kind AS document_kind,
       link.id AS document_id,
       COALESCE(doc.number, NULLIF(oj.reference, ''), NULLIF(j.reference, '')) AS document_number,
       j.id AS journal_id,
       j.posted_number AS journal_posted_number,
       j.business_reference AS journal_number,
       j.reference AS journal_reference,
       COALESCE(doc.original_kind, CASE WHEN oj.id IS NOT NULL THEN 'journal' END) AS original_kind,
       COALESCE(doc.original_id, oj.id) AS original_id,
       COALESCE(doc.original_number, oj.business_reference, oj.posted_number::text) AS original_number,
       rev.id AS reversal_id,
       rev.posted_number AS reversal_posted_number,
       rev.business_reference AS reversal_number,
       rev.reference AS reversal_reference
FROM security_audit_events e
LEFT JOIN users actor ON actor.id = e.actor_user_id
LEFT JOIN users target ON target.id = e.target_user_id
LEFT JOIN journals j ON j.id = e.journal_id AND j.company_id = e.company_id
LEFT JOIN journals oj ON oj.id = j.reversal_of_journal_id
LEFT JOIN document_attachments att
       ON e.document_id IS NULL
      AND e.journal_id IS NULL
      AND e.event_type LIKE 'attachment\_%'
      AND att.company_id = e.company_id
      AND att.id = substring(e.detail FROM '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}')::uuid
CROSS JOIN LATERAL (
    SELECT COALESCE(
               e.document_kind,
               j.source_kind,
               oj.source_kind,
               CASE att.source_kind WHEN 'customer_invoice' THEN 'sales_invoice' ELSE att.source_kind END
           ) AS kind,
           COALESCE(e.document_id, j.source_id, oj.source_id, att.source_id) AS id
) link
LEFT JOIN LATERAL (
    SELECT q.document_number AS number, q.vertical_id, NULL::text AS reason,
           NULL::text AS original_kind, NULL::uuid AS original_id, NULL::text AS original_number
    FROM sales_quotations q
    WHERE link.kind = 'sales_quotation' AND q.id = link.id AND q.company_id = e.company_id
    UNION ALL
    SELECT i.document_number, i.vertical_id, NULL, NULL, NULL, NULL
    FROM sales_invoices i
    WHERE link.kind = 'sales_invoice' AND i.id = link.id AND i.company_id = e.company_id
    UNION ALL
    SELECT r.document_number, r.vertical_id, r.reversal_reason, NULL, NULL, NULL
    FROM customer_receipts r
    WHERE link.kind = 'customer_receipt' AND r.id = link.id AND r.company_id = e.company_id
    UNION ALL
    SELECT c.document_number, c.vertical_id, c.reversal_reason, 'sales_invoice', i.id, i.document_number
    FROM customer_corrections c
    JOIN sales_invoices i ON i.id = c.source_invoice_id
    WHERE link.kind IN ('customer_credit', 'customer_charge') AND c.id = link.id
      AND c.company_id = e.company_id
    UNION ALL
    SELECT f.document_number, f.vertical_id, f.reversal_reason, NULL, NULL, NULL
    FROM customer_refunds f
    WHERE link.kind = 'customer_refund' AND f.id = link.id AND f.company_id = e.company_id
    UNION ALL
    SELECT b.document_number, b.vertical_id, NULL, NULL, NULL, NULL
    FROM supplier_bills b
    WHERE link.kind = 'supplier_bill' AND b.id = link.id AND b.company_id = e.company_id
    UNION ALL
    SELECT p.document_number, p.vertical_id, p.reversal_reason, NULL, NULL, NULL
    FROM supplier_payments p
    WHERE link.kind = 'supplier_payment' AND p.id = link.id AND p.company_id = e.company_id
    UNION ALL
    SELECT c.document_number, c.vertical_id, c.reversal_reason, 'supplier_bill', b.id, b.document_number
    FROM supplier_corrections c
    JOIN supplier_bills b ON b.id = c.source_bill_id
    WHERE link.kind IN ('supplier_credit', 'supplier_charge') AND c.id = link.id
      AND c.company_id = e.company_id
    UNION ALL
    SELECT f.document_number, f.vertical_id, f.reversal_reason, NULL, NULL, NULL
    FROM supplier_refunds f
    WHERE link.kind = 'supplier_refund' AND f.id = link.id AND f.company_id = e.company_id
    UNION ALL
    SELECT x.document_number, x.vertical_id, NULL, NULL, NULL, NULL
    FROM direct_expenses x
    WHERE link.kind = 'direct_expense' AND x.id = link.id AND x.company_id = e.company_id
    UNION ALL
    SELECT o.document_number, o.vertical_id, NULL, NULL, NULL, NULL
    FROM party_openings o
    WHERE link.kind = 'party_opening' AND o.id = link.id AND o.company_id = e.company_id
    UNION ALL
    SELECT t.business_reference, NULL, NULL, NULL, NULL, NULL
    FROM bank_transfers t
    WHERE link.kind = 'bank_transfer' AND t.id = link.id AND t.company_id = e.company_id
    UNION ALL
    SELECT jb.code, jb.vertical_id, NULL, NULL, NULL, NULL
    FROM jobs jb
    WHERE link.kind = 'job' AND jb.id = link.id AND jb.company_id = e.company_id
    LIMIT 1
) doc ON true
LEFT JOIN LATERAL (
    SELECT r.id, r.posted_number, r.business_reference, r.reference
    FROM journals r
    WHERE j.id IS NOT NULL AND r.reversal_of_journal_id = j.id AND r.state = 'posted'
    LIMIT 1
) rev ON true
LEFT JOIN business_verticals v
       ON v.company_id = e.company_id
      AND v.id = COALESCE(doc.vertical_id, j.vertical_id, oj.vertical_id)
WHERE e.company_id = $1
  AND ($2::timestamptz IS NULL OR e.occurred_at >= $2::timestamptz)
  AND ($3::timestamptz IS NULL OR e.occurred_at < $3::timestamptz)
  AND ($4::text[] IS NULL OR (e.event_type LIKE ANY ($4::text[])) = $5)
  AND ($6::text IS NULL OR lower(actor.username) = lower($6))
  AND (
      $7::text IS NULL
      OR doc.number ILIKE $7 OR doc.original_number ILIKE $7
      OR j.reference ILIKE $7 OR j.business_reference ILIKE $7
      OR oj.reference ILIKE $7 OR e.detail ILIKE $7 OR e.event_type ILIKE $7
  )
  AND (
      $8::text IS NULL
      OR ($8 = 'unassigned' AND v.id IS NULL)
      OR v.id::text = $8
  )
  AND ($9::timestamptz IS NULL OR (e.occurred_at, e.id) < ($9::timestamptz, $10::uuid))
ORDER BY e.occurred_at DESC, e.id DESC
LIMIT $11
"#;

pub async fn list(pool: &PgPool, company_id: Uuid, filter: Filter) -> Result<Page, LedgerError> {
    let from = optional_instant(filter.from.as_deref())?;
    let to = optional_instant(filter.to.as_deref())?;
    let (patterns, matching) = match filter.category.as_deref().map(str::trim) {
        None | Some("") => (None, true),
        Some("setup") => (
            Some(
                CATEGORIES
                    .iter()
                    .flat_map(|(_, prefixes)| prefixes.iter().map(|prefix| (*prefix).to_owned()))
                    .collect::<Vec<_>>(),
            ),
            false,
        ),
        Some(name) => match CATEGORIES.iter().find(|(category, _)| *category == name) {
            Some((_, prefixes)) => (
                Some(prefixes.iter().map(|prefix| (*prefix).to_owned()).collect()),
                true,
            ),
            None => {
                return Err(LedgerError::Validation(
                    "audit_category",
                    "Choose a category from the list.",
                ));
            }
        },
    };
    let actor = bounded(filter.actor.as_deref(), 64, "audit_actor")?;
    let search = bounded(filter.search.as_deref(), 80, "audit_search")?.map(|text| {
        format!(
            "%{}%",
            text.replace('\\', "\\\\")
                .replace('%', "\\%")
                .replace('_', "\\_")
        )
    });
    let vertical = match filter.vertical.as_deref().map(str::trim) {
        None | Some("") | Some("all") => None,
        Some("unassigned") => Some("unassigned".to_owned()),
        Some(text) => Some(
            Uuid::parse_str(text)
                .map_err(|_| {
                    LedgerError::Validation(
                        "invalid_vertical",
                        "Choose a vertical from the list, or unassigned.",
                    )
                })?
                .to_string(),
        ),
    };
    let (cursor_time, cursor_id) = match filter.cursor.as_deref() {
        Some(cursor) => decode_cursor(cursor)?,
        None => (None, None),
    };
    let rows = sqlx::query_as::<_, Row>(LIST_SQL)
        .bind(company_id)
        .bind(from)
        .bind(to)
        .bind(patterns)
        .bind(matching)
        .bind(actor)
        .bind(search)
        .bind(vertical)
        .bind(cursor_time)
        .bind(cursor_id)
        .bind(filter.limit)
        .fetch_all(pool)
        .await
        .map_err(ledger::database)?;
    let next_cursor = if rows.len() as i64 == filter.limit {
        rows.last()
            .map(|row| format!("{}|{}", row.cursor_time, row.id))
    } else {
        None
    };
    Ok(Page {
        events: rows.into_iter().map(event_from_row).collect(),
        next_cursor,
    })
}

fn event_from_row(row: Row) -> Event {
    let vertical = match (row.vertical_id, row.vertical_code, row.vertical_name) {
        (Some(id), Some(code), Some(name)) => Some(VerticalRef { id, code, name }),
        _ => None,
    };
    let document = row.document_kind.map(|kind| DocumentRef {
        kind,
        id: row.document_id,
        number: row.document_number,
    });
    let journal = row.journal_id.map(|id| JournalRef {
        id,
        posted_number: row.journal_posted_number,
        number: row.journal_number,
        reference: row.journal_reference.unwrap_or_default(),
    });
    let original = row.original_kind.map(|kind| DocumentRef {
        kind,
        id: row.original_id,
        number: row.original_number,
    });
    let reversed_by = row.reversal_id.map(|id| JournalRef {
        id,
        posted_number: row.reversal_posted_number,
        number: row.reversal_number,
        reference: row.reversal_reference.unwrap_or_default(),
    });
    Event {
        id: row.id,
        occurred_at: row.occurred_at,
        category: category_of(&row.event_type),
        event_type: row.event_type,
        outcome: row.outcome,
        actor: row.actor,
        target_user: row.target_user,
        detail: row.detail,
        reason: row.reason,
        vertical,
        document,
        journal,
        original,
        reversed_by,
    }
}

pub fn csv(page: &Page) -> String {
    let mut output = String::from(
        "occurred_at_utc,category,event,outcome,actor,target_user,vertical,document_kind,document_number,journal_number,original_kind,original_number,reversed_by_journal,reason,detail\n",
    );
    for event in &page.events {
        let journal_number = |journal: &Option<JournalRef>| {
            journal
                .as_ref()
                .map(|journal| {
                    journal
                        .number
                        .clone()
                        .or(journal.posted_number.map(|number| number.to_string()))
                        .unwrap_or_default()
                })
                .unwrap_or_default()
        };
        let cells = [
            event.occurred_at.clone(),
            event.category.to_owned(),
            event.event_type.clone(),
            event.outcome.clone(),
            event.actor.clone().unwrap_or_default(),
            event.target_user.clone().unwrap_or_default(),
            event
                .vertical
                .as_ref()
                .map(|vertical| vertical.code.clone())
                .unwrap_or_default(),
            event
                .document
                .as_ref()
                .map(|document| document.kind.clone())
                .unwrap_or_default(),
            event
                .document
                .as_ref()
                .and_then(|document| document.number.clone())
                .unwrap_or_default(),
            journal_number(&event.journal),
            event
                .original
                .as_ref()
                .map(|original| original.kind.clone())
                .unwrap_or_default(),
            event
                .original
                .as_ref()
                .and_then(|original| original.number.clone())
                .unwrap_or_default(),
            journal_number(&event.reversed_by),
            event.reason.clone().unwrap_or_default(),
            event.detail.clone().unwrap_or_default(),
        ];
        output.push_str(
            &cells
                .iter()
                .map(|cell| csv_cell(cell))
                .collect::<Vec<_>>()
                .join(","),
        );
        output.push('\n');
    }
    output
}

fn csv_cell(value: &str) -> String {
    let protected = if value.starts_with(['=', '+', '-', '@', '\t', '\r']) {
        format!("'{value}")
    } else {
        value.to_owned()
    };
    if protected.contains([',', '"', '\n', '\r']) {
        format!("\"{}\"", protected.replace('"', "\"\""))
    } else {
        protected
    }
}

fn bounded(
    value: Option<&str>,
    max: usize,
    code: &'static str,
) -> Result<Option<String>, LedgerError> {
    match value.map(str::trim) {
        None | Some("") => Ok(None),
        Some(text) if text.chars().count() <= max => Ok(Some(text.to_owned())),
        Some(_) => Err(LedgerError::Validation(code, "That filter is too long.")),
    }
}

fn optional_instant(value: Option<&str>) -> Result<Option<String>, LedgerError> {
    match value.map(str::trim) {
        None | Some("") => Ok(None),
        Some(text) if valid_instant(text) => Ok(Some(text.to_owned())),
        Some(_) => Err(LedgerError::Validation(
            "audit_time",
            "Times must be RFC 3339, such as 2026-11-05T00:00:00+03:00.",
        )),
    }
}

/// `YYYY-MM-DDTHH:MM:SS[.ffffff](Z|±HH:MM)`, with a real calendar date.
fn valid_instant(text: &str) -> bool {
    let bytes = text.as_bytes();
    if bytes.len() < 20 || bytes[10] != b'T' || bytes[13] != b':' || bytes[16] != b':' {
        return false;
    }
    if ledger::parse_date(&text[..10]).is_err() {
        return false;
    }
    let number = |range: std::ops::Range<usize>, max: u32| {
        text.get(range)
            .filter(|part| part.bytes().all(|byte| byte.is_ascii_digit()))
            .and_then(|part| part.parse::<u32>().ok())
            .is_some_and(|value| value <= max)
    };
    if !(number(11..13, 23) && number(14..16, 59) && number(17..19, 59)) {
        return false;
    }
    let mut rest = &text[19..];
    if let Some(fraction) = rest.strip_prefix('.') {
        let digits = fraction.bytes().take_while(u8::is_ascii_digit).count();
        if !(1..=6).contains(&digits) {
            return false;
        }
        rest = &fraction[digits..];
    }
    match rest.as_bytes() {
        [b'Z'] => true,
        [b'+' | b'-', ..] if rest.len() == 6 && rest.as_bytes()[3] == b':' => {
            number(text.len() - 5..text.len() - 3, 14) && number(text.len() - 2..text.len(), 59)
        }
        _ => false,
    }
}

fn decode_cursor(cursor: &str) -> Result<(Option<String>, Option<Uuid>), LedgerError> {
    let invalid = || LedgerError::Validation("invalid_cursor", "The page cursor is not valid.");
    let (time, id) = cursor.split_once('|').ok_or_else(invalid)?;
    let id = Uuid::parse_str(id).map_err(|_| invalid())?;
    // The cursor is the database's own timestamptz text, e.g. 2026-11-05 10:00:00.123456+00.
    let plausible = (22..=40).contains(&time.len())
        && time
            .bytes()
            .all(|byte| byte.is_ascii_digit() || b"-:. +".contains(&byte))
        && ledger::parse_date(time.get(..10).unwrap_or("")).is_ok();
    if !plausible {
        return Err(invalid());
    }
    Ok((Some(time.to_owned()), Some(id)))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn categories_follow_event_prefixes() {
        assert_eq!(category_of("sales_invoice_issued"), "sales");
        assert_eq!(category_of("quotation_saved"), "sales");
        assert_eq!(category_of("supplier_bill_cancelled"), "purchases");
        assert_eq!(category_of("direct_expense_posted"), "purchases");
        assert_eq!(category_of("bank_transfer_posted"), "banking");
        assert_eq!(category_of("journal_reversed"), "journals");
        assert_eq!(category_of("party_opening_posted"), "journals");
        assert_eq!(category_of("attachment_uploaded"), "attachments");
        assert_eq!(category_of("platform_company_access"), "access");
        assert_eq!(category_of("audit_history_exported"), "access");
        assert_eq!(category_of("tax_code_saved"), "setup");
    }

    #[test]
    fn instants_must_be_complete_rfc3339() {
        assert!(valid_instant("2026-11-05T00:00:00+03:00"));
        assert!(valid_instant("2026-11-05T23:59:59.123456Z"));
        assert!(!valid_instant("2026-11-05"));
        assert!(!valid_instant("2026-02-30T00:00:00Z"));
        assert!(!valid_instant("2026-11-05T24:00:00Z"));
        assert!(!valid_instant("2026-11-05T00:00:00+15:00"));
        assert!(!valid_instant("2026-11-05T00:00:00.1234567Z"));
        assert!(!valid_instant("2026-11-05T00:00:00"));
        assert!(!valid_instant("2026-11-05T00:00:00Z; DROP"));
    }

    #[test]
    fn cursors_only_accept_database_timestamps() {
        let id = Uuid::nil();
        assert!(decode_cursor(&format!("2026-11-05 10:00:00.123456+00|{id}")).is_ok());
        assert!(decode_cursor(&format!("2026-11-05 10:00:00+03|{id}")).is_ok());
        assert!(decode_cursor(&format!("yesterday|{id}")).is_err());
        assert!(decode_cursor("2026-11-05 10:00:00+00|not-a-uuid").is_err());
    }

    #[test]
    fn csv_cells_cannot_start_formulas() {
        assert_eq!(csv_cell("=SUM(A1)"), "'=SUM(A1)");
        assert_eq!(csv_cell("-1+2"), "'-1+2");
        assert_eq!(csv_cell("a,b"), "\"a,b\"");
        assert_eq!(csv_cell("plain"), "plain");
    }
}
