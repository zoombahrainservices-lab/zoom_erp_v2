//! Internal notes, follow-up activities, and history for one record.
//!
//! Every request first finds the record in the member's company and checks
//! its vertical the same way the document screens and attachments do, so a
//! record the member cannot see answers 404. Notes are append-only;
//! activities can only move from open to done or cancelled. Every write is
//! audited. History lists the audit events linked to the record or to its
//! posting and reversal journals and is limited to members with `view_audit`.

use axum::extract::{Path, Query, State};
use axum::routing::{get, post};
use axum::{Json, Router};
use serde::Deserialize;
use serde_json::{Value, json};
use sqlx::{AssertSqlSafe, PgPool, Postgres, Transaction};
use uuid::Uuid;

use crate::access::{self, Scope};
use crate::api_error::{ApiError, optional_date};
use crate::extract::CurrentAccount;
use crate::state::ApiState;

pub fn routes() -> Router<ApiState> {
    Router::new()
        .route(
            "/companies/{company_id}/records/{kind}/{record_id}/notes",
            get(list_notes).post(add_note),
        )
        .route(
            "/companies/{company_id}/records/{kind}/{record_id}/activities",
            get(list_activities).post(add_activity),
        )
        .route(
            "/companies/{company_id}/records/{kind}/{record_id}/history",
            get(history),
        )
        .route("/companies/{company_id}/activities", get(my_activities))
        .route(
            "/companies/{company_id}/activities/{activity_id}/done",
            post(finish_done),
        )
        .route(
            "/companies/{company_id}/activities/{activity_id}/cancel",
            post(finish_cancel),
        )
        .layer(axum::extract::DefaultBodyLimit::max(16 * 1024))
}

/// Statements below are built only from these fixed table names.
fn record_sql(kind: &str) -> Option<&'static str> {
    Some(match kind {
        "sales_quotation" => {
            "SELECT vertical_id, ARRAY[]::uuid[], NULL::text, document_number::text
             FROM sales_quotations WHERE company_id = $1 AND id = $2"
        }
        "sales_invoice" => {
            "SELECT vertical_id, array_remove(ARRAY[journal_id], NULL), 'sales_invoice', document_number::text
             FROM sales_invoices WHERE company_id = $1 AND id = $2"
        }
        "customer_receipt" => {
            "SELECT vertical_id, array_remove(ARRAY[journal_id, reversal_journal_id], NULL), 'customer_receipt', document_number::text
             FROM customer_receipts WHERE company_id = $1 AND id = $2"
        }
        "customer_correction" => {
            "SELECT vertical_id, array_remove(ARRAY[journal_id, reversal_journal_id], NULL),
                    CASE kind WHEN 'credit' THEN 'customer_credit' ELSE 'customer_charge' END, document_number::text
             FROM customer_corrections WHERE company_id = $1 AND id = $2"
        }
        "supplier_bill" => {
            "SELECT vertical_id, array_remove(ARRAY[journal_id], NULL), 'supplier_bill', document_number::text
             FROM supplier_bills WHERE company_id = $1 AND id = $2"
        }
        "direct_expense" => {
            "SELECT vertical_id, array_remove(ARRAY[journal_id], NULL), 'direct_expense', document_number::text
             FROM direct_expenses WHERE company_id = $1 AND id = $2"
        }
        "supplier_payment" => {
            "SELECT vertical_id, array_remove(ARRAY[journal_id, reversal_journal_id], NULL), 'supplier_payment', document_number::text
             FROM supplier_payments WHERE company_id = $1 AND id = $2"
        }
        "supplier_correction" => {
            "SELECT vertical_id, array_remove(ARRAY[journal_id, reversal_journal_id], NULL),
                    CASE kind WHEN 'credit' THEN 'supplier_credit' ELSE 'supplier_charge' END, document_number::text
             FROM supplier_corrections WHERE company_id = $1 AND id = $2"
        }
        "organization" => {
            "SELECT NULL::uuid, ARRAY[]::uuid[], NULL::text, name
             FROM organizations WHERE company_id = $1 AND id = $2"
        }
        "job" => {
            "SELECT vertical_id, ARRAY[]::uuid[], 'job', code
             FROM jobs WHERE company_id = $1 AND id = $2"
        }
        "journal" => {
            "SELECT vertical_id, ARRAY[id], NULL::text,
                    COALESCE(NULLIF(business_reference, ''), posted_number::text, 'Draft journal')
             FROM journals WHERE company_id = $1 AND id = $2"
        }
        "staff_member" => {
            "SELECT vertical_id, ARRAY[]::uuid[], 'staff_member', staff_number
             FROM staff_members WHERE company_id = $1 AND id = $2"
        }
        "asset" => {
            "SELECT vertical_id, ARRAY[]::uuid[], 'asset', reference
             FROM assets WHERE company_id = $1 AND id = $2"
        }
        "asset_document" => {
            "SELECT d.vertical_id, ARRAY[]::uuid[], 'asset_document', t.name
             FROM asset_documents d
             JOIN asset_document_types t ON t.id = d.document_type_id
             WHERE d.company_id = $1 AND d.id = $2"
        }
        "asset_assignment" => {
            "SELECT a.vertical_id, ARRAY[]::uuid[], 'asset_assignment', a.reference
             FROM asset_assignments g
             JOIN assets a ON a.id = g.asset_id
             WHERE g.company_id = $1 AND g.id = $2"
        }
        "asset_maintenance" => {
            "SELECT a.vertical_id, ARRAY[]::uuid[], 'asset_maintenance', a.reference
             FROM asset_maintenance m
             JOIN assets a ON a.id = m.asset_id
             WHERE m.company_id = $1 AND m.id = $2"
        }
        _ => return None,
    })
}

struct Record {
    company: Uuid,
    kind: String,
    id: Uuid,
    vertical: Option<Uuid>,
    journals: Vec<Uuid>,
    audit_kind: Option<String>,
    label: String,
}

impl Record {
    fn company_level(&self) -> bool {
        self.kind == "organization"
    }
}

async fn locate(
    pool: &PgPool,
    scope: &Scope,
    kind: &str,
    id: Uuid,
    actor: Uuid,
) -> Result<Record, ApiError> {
    let sql = record_sql(kind).ok_or(ApiError::NotFound)?;
    let row = sqlx::query_as::<_, (Option<Uuid>, Vec<Uuid>, Option<String>, Option<String>)>(sql)
        .bind(scope.company_id)
        .bind(id)
        .fetch_optional(pool)
        .await?
        .ok_or(ApiError::NotFound)?;
    let mut record = Record {
        company: scope.company_id,
        kind: kind.to_owned(),
        id,
        vertical: row.0,
        journals: row.1,
        audit_kind: row.2,
        label: row.3.unwrap_or_default(),
    };
    if kind == "asset_document" {
        let material = crate::document_access::load(pool, scope.company_id, id)
            .await?
            .ok_or(ApiError::NotFound)?;
        if !crate::document_access::allows_action(
            scope,
            actor,
            &material,
            crate::document_access::DocumentAction::Remind,
        ) {
            return Err(ApiError::NotFound);
        }
        record.label = crate::document_access::activity_label(
            material.personal || material.salary_related,
            &record.label,
        );
        return Ok(record);
    }
    if !record.company_level() {
        scope.require_visible(record.vertical)?;
    }
    Ok(record)
}

async fn audit(
    tx: &mut Transaction<'_, Postgres>,
    event_type: &str,
    actor: Uuid,
    record: &Record,
    detail: &str,
) -> Result<(), ApiError> {
    let journal = if record.kind == "journal" {
        Some(record.id)
    } else {
        None
    };
    let document = record
        .audit_kind
        .as_ref()
        .map(|kind| (kind.clone(), record.id));
    let detail = if record.company_level() {
        format!("{} {}: {detail}", record.kind, record.id)
    } else {
        detail.to_owned()
    };
    sqlx::query(
        "INSERT INTO security_audit_events
            (event_type, outcome, actor_user_id, company_id, journal_id, document_kind, document_id, detail)
         SELECT $1, 'success', $2, $3, $4, $5, $6, left($7, 200)",
    )
    .bind(event_type)
    .bind(actor)
    .bind(record.company)
    .bind(journal)
    .bind(document.as_ref().map(|(kind, _)| kind.as_str()))
    .bind(document.map(|(_, id)| id))
    .bind(detail)
    .execute(&mut **tx)
    .await?;
    Ok(())
}

#[derive(Deserialize)]
struct RecordPath {
    company_id: Uuid,
    kind: String,
    record_id: Uuid,
}

fn person(id: Option<Uuid>, username: Option<String>) -> Value {
    match (id, username) {
        (Some(id), Some(username)) => json!({"id": id, "username": username}),
        _ => Value::Null,
    }
}

async fn list_notes(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(path): Path<RecordPath>,
) -> Result<Json<Value>, ApiError> {
    let scope = access::scope(&state.pool, account.id, path.company_id, "view_company").await?;
    let record = locate(&state.pool, &scope, &path.kind, path.record_id, account.id).await?;
    let rows = sqlx::query_as::<_, (Uuid, String, Option<Uuid>, Option<String>, String)>(
        "SELECT n.id, n.body, n.author_id, u.username, n.created_at::text
         FROM record_notes n
         LEFT JOIN users u ON u.id = n.author_id
         WHERE n.company_id = $1 AND n.record_kind = $2 AND n.record_id = $3
         ORDER BY n.created_at DESC, n.id DESC
         LIMIT 500",
    )
    .bind(scope.company_id)
    .bind(&record.kind)
    .bind(record.id)
    .fetch_all(&state.pool)
    .await?;
    let notes: Vec<Value> = rows
        .into_iter()
        .map(|(id, body, author, username, created_at)| {
            json!({"id": id, "body": body, "author": person(author, username), "created_at": created_at})
        })
        .collect();
    Ok(Json(json!({"notes": notes})))
}

#[derive(Deserialize)]
struct NoteBody {
    body: String,
}

async fn add_note(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(path): Path<RecordPath>,
    Json(body): Json<NoteBody>,
) -> Result<Json<Value>, ApiError> {
    let scope = access::scope(&state.pool, account.id, path.company_id, "write_journals").await?;
    let record = locate(&state.pool, &scope, &path.kind, path.record_id, account.id).await?;
    let text = body.body.trim();
    if text.is_empty() || text.chars().count() > 4000 {
        return Err(ApiError::validation(
            "invalid_note",
            "Write a note of up to 4,000 characters.",
        ));
    }
    let mut tx = state.pool.begin().await?;
    let (id, created_at) = sqlx::query_as::<_, (Uuid, String)>(
        "INSERT INTO record_notes (company_id, record_kind, record_id, body, author_id)
         VALUES ($1, $2, $3, $4, $5)
         RETURNING id, created_at::text",
    )
    .bind(scope.company_id)
    .bind(&record.kind)
    .bind(record.id)
    .bind(text)
    .bind(account.id)
    .fetch_one(&mut *tx)
    .await?;
    audit(
        &mut tx,
        "record_note_added",
        account.id,
        &record,
        &format!("note on {}", record.label),
    )
    .await?;
    tx.commit().await?;
    Ok(Json(json!({
        "note": {
            "id": id,
            "body": text,
            "author": {"id": account.id, "username": account.username},
            "created_at": created_at
        }
    })))
}

const ACTIVITY_COLUMNS: &str =
    "a.id, a.record_kind, a.record_id, a.summary, a.note, a.due_date::text,
    a.state, a.assigned_to, assignee.username, a.created_by, creator.username,
    a.created_at::text, a.finished_by, finisher.username, a.finished_at::text";

const ACTIVITY_JOINS: &str = "FROM record_activities a
    LEFT JOIN users assignee ON assignee.id = a.assigned_to
    LEFT JOIN users creator ON creator.id = a.created_by
    LEFT JOIN users finisher ON finisher.id = a.finished_by";

#[derive(sqlx::FromRow)]
struct ActivityRow {
    id: Uuid,
    record_kind: String,
    record_id: Uuid,
    summary: String,
    note: String,
    due_date: String,
    state: String,
    assigned_to: Option<Uuid>,
    assigned_name: Option<String>,
    created_by: Option<Uuid>,
    created_name: Option<String>,
    created_at: String,
    finished_by: Option<Uuid>,
    finished_name: Option<String>,
    finished_at: Option<String>,
}

fn activity_sql(condition: &str) -> String {
    format!(
        "SELECT id, record_kind, record_id, summary, note, due_date, state,
                assigned_to, assigned_name, created_by, created_name, created_at,
                finished_by, finished_name, finished_at
         FROM (SELECT {ACTIVITY_COLUMNS} {ACTIVITY_JOINS} WHERE {condition}) AS x
             (id, record_kind, record_id, summary, note, due_date, state,
              assigned_to, assigned_name, created_by, created_name, created_at,
              finished_by, finished_name, finished_at)
         ORDER BY (state = 'open') DESC, due_date, created_at
         LIMIT 500"
    )
}

impl ActivityRow {
    fn json(self, label: Option<&str>) -> Value {
        let mut value = json!({
            "id": self.id,
            "record_kind": self.record_kind,
            "record_id": self.record_id,
            "summary": self.summary,
            "note": self.note,
            "due_date": self.due_date,
            "state": self.state,
            "assigned_to": person(self.assigned_to, self.assigned_name),
            "created_by": person(self.created_by, self.created_name),
            "created_at": self.created_at,
            "finished_by": person(self.finished_by, self.finished_name),
            "finished_at": self.finished_at,
        });
        if let Some(label) = label {
            value["record_label"] = json!(label);
        }
        value
    }
}

async fn list_activities(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(path): Path<RecordPath>,
) -> Result<Json<Value>, ApiError> {
    let scope = access::scope(&state.pool, account.id, path.company_id, "view_company").await?;
    let record = locate(&state.pool, &scope, &path.kind, path.record_id, account.id).await?;
    let rows = sqlx::query_as::<_, ActivityRow>(AssertSqlSafe(activity_sql(
        "a.company_id = $1 AND a.record_kind = $2 AND a.record_id = $3",
    )))
    .bind(scope.company_id)
    .bind(&record.kind)
    .bind(record.id)
    .fetch_all(&state.pool)
    .await?;
    Ok(Json(json!({
        "activities": rows.into_iter().map(|row| row.json(None)).collect::<Vec<_>>()
    })))
}

#[derive(Deserialize)]
struct ActivityBody {
    summary: String,
    due_date: String,
    #[serde(default)]
    note: String,
    assigned_to: Option<Uuid>,
}

async fn add_activity(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(path): Path<RecordPath>,
    Json(body): Json<ActivityBody>,
) -> Result<Json<Value>, ApiError> {
    let scope = access::scope(&state.pool, account.id, path.company_id, "write_journals").await?;
    let record = locate(&state.pool, &scope, &path.kind, path.record_id, account.id).await?;
    let summary = body.summary.trim();
    if summary.is_empty() || summary.chars().count() > 200 {
        return Err(ApiError::validation(
            "invalid_summary",
            "Write a summary of up to 200 characters.",
        ));
    }
    if body.note.chars().count() > 2000 {
        return Err(ApiError::validation(
            "invalid_note",
            "Keep the note to 2,000 characters.",
        ));
    }
    let due = optional_date(Some(&body.due_date))?.ok_or(ApiError::validation(
        "due_date_required",
        "Choose a due date.",
    ))?;
    if let Some(user) = body.assigned_to {
        let member: bool = sqlx::query_scalar(
            "SELECT EXISTS (
                SELECT 1 FROM company_memberships m JOIN users u ON u.id = m.user_id
                WHERE m.company_id = $1 AND m.user_id = $2 AND u.disabled_at IS NULL
             )",
        )
        .bind(scope.company_id)
        .bind(user)
        .fetch_one(&state.pool)
        .await?;
        if !member {
            return Err(ApiError::validation(
                "assignee_not_member",
                "Assign the activity to an active member of this company.",
            ));
        }
    }
    let mut tx = state.pool.begin().await?;
    let id: Uuid = sqlx::query_scalar(
        "INSERT INTO record_activities
            (company_id, record_kind, record_id, summary, note, due_date, assigned_to, created_by)
         VALUES ($1, $2, $3, $4, $5, $6::date, $7, $8)
         RETURNING id",
    )
    .bind(scope.company_id)
    .bind(&record.kind)
    .bind(record.id)
    .bind(summary)
    .bind(body.note.trim())
    .bind(&due)
    .bind(body.assigned_to)
    .bind(account.id)
    .fetch_one(&mut *tx)
    .await?;
    audit(
        &mut tx,
        "record_activity_added",
        account.id,
        &record,
        &format!("activity due {due} on {}", record.label),
    )
    .await?;
    let row = sqlx::query_as::<_, ActivityRow>(AssertSqlSafe(activity_sql("a.id = $1")))
        .bind(id)
        .fetch_one(&mut *tx)
        .await?;
    tx.commit().await?;
    Ok(Json(json!({"activity": row.json(None)})))
}

#[derive(Deserialize)]
struct ActivityPath {
    company_id: Uuid,
    activity_id: Uuid,
}

async fn finish_done(
    state: State<ApiState>,
    account: CurrentAccount,
    path: Path<ActivityPath>,
) -> Result<Json<Value>, ApiError> {
    finish(state, account, path, "done").await
}

async fn finish_cancel(
    state: State<ApiState>,
    account: CurrentAccount,
    path: Path<ActivityPath>,
) -> Result<Json<Value>, ApiError> {
    finish(state, account, path, "cancelled").await
}

async fn finish(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(path): Path<ActivityPath>,
    outcome: &'static str,
) -> Result<Json<Value>, ApiError> {
    let scope = access::scope(&state.pool, account.id, path.company_id, "write_journals").await?;
    let mut tx = state.pool.begin().await?;
    let found = sqlx::query_as::<_, (String, Uuid, String)>(
        "SELECT record_kind, record_id, state FROM record_activities
         WHERE company_id = $1 AND id = $2 FOR UPDATE",
    )
    .bind(scope.company_id)
    .bind(path.activity_id)
    .fetch_optional(&mut *tx)
    .await?
    .ok_or(ApiError::NotFound)?;
    let record = locate(&state.pool, &scope, &found.0, found.1, account.id).await?;
    if found.2 != "open" {
        return Err(ApiError::conflict(
            "activity_finished",
            "This activity is already done or cancelled.",
        ));
    }
    sqlx::query(
        "UPDATE record_activities SET state = $2, finished_by = $3, finished_at = now()
         WHERE id = $1",
    )
    .bind(path.activity_id)
    .bind(outcome)
    .bind(account.id)
    .execute(&mut *tx)
    .await?;
    let event = if outcome == "done" {
        "record_activity_done"
    } else {
        "record_activity_cancelled"
    };
    audit(
        &mut tx,
        event,
        account.id,
        &record,
        &format!("activity on {}", record.label),
    )
    .await?;
    let row = sqlx::query_as::<_, ActivityRow>(AssertSqlSafe(activity_sql("a.id = $1")))
        .bind(path.activity_id)
        .fetch_one(&mut *tx)
        .await?;
    tx.commit().await?;
    Ok(Json(json!({"activity": row.json(Some(&record.label))})))
}

#[derive(Deserialize)]
struct MyQuery {
    assigned: Option<String>,
    state: Option<String>,
}

async fn my_activities(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(company_id): Path<Uuid>,
    Query(query): Query<MyQuery>,
) -> Result<Json<Value>, ApiError> {
    let scope = access::scope(&state.pool, account.id, company_id, "view_company").await?;
    let mine = match query.assigned.as_deref() {
        None | Some("me") => true,
        Some("all") => false,
        Some(_) => {
            return Err(ApiError::validation(
                "invalid_assigned",
                "Choose activities assigned to you or all activities.",
            ));
        }
    };
    let wanted = match query.state.as_deref() {
        None | Some("open") => Some("open"),
        Some("done") => Some("done"),
        Some("cancelled") => Some("cancelled"),
        Some("all") => None,
        Some(_) => {
            return Err(ApiError::validation(
                "invalid_state",
                "Choose a known state.",
            ));
        }
    };
    let rows = sqlx::query_as::<_, ActivityRow>(AssertSqlSafe(activity_sql(
        "a.company_id = $1 AND (NOT $2 OR a.assigned_to = $3) AND ($4::text IS NULL OR a.state = $4)",
    )))
    .bind(company_id)
    .bind(mine)
    .bind(account.id)
    .bind(wanted)
    .fetch_all(&state.pool)
    .await?;
    let mut activities = Vec::new();
    for row in rows {
        match locate(
            &state.pool,
            &scope,
            &row.record_kind,
            row.record_id,
            account.id,
        )
        .await
        {
            Ok(record) => activities.push(row.json(Some(&record.label))),
            Err(ApiError::NotFound) => {}
            Err(error) => return Err(error),
        }
    }
    Ok(Json(json!({"activities": activities})))
}

async fn history(
    State(state): State<ApiState>,
    CurrentAccount(account): CurrentAccount,
    Path(path): Path<RecordPath>,
) -> Result<Json<Value>, ApiError> {
    let scope = access::scope(&state.pool, account.id, path.company_id, "view_company").await?;
    let record = locate(&state.pool, &scope, &path.kind, path.record_id, account.id).await?;
    access::scope(&state.pool, account.id, path.company_id, "view_audit").await?;
    let tagged = if record.company_level() {
        Some(format!("{} {}: %", record.kind, record.id))
    } else {
        None
    };
    let rows = sqlx::query_as::<_, (Uuid, String, String, String, Option<String>, String)>(
        "SELECT e.id, e.occurred_at::text, e.event_type, e.outcome, u.username, COALESCE(e.detail, '')
         FROM security_audit_events e
         LEFT JOIN users u ON u.id = e.actor_user_id
         WHERE e.company_id = $1 AND (
             ($2::text IS NOT NULL AND e.document_kind = $2 AND e.document_id = $3)
             OR e.journal_id = ANY($4::uuid[])
             OR ($5::text IS NOT NULL AND e.document_kind IS NULL AND e.detail LIKE $5)
         )
         ORDER BY e.occurred_at DESC, e.id DESC
         LIMIT 300",
    )
    .bind(scope.company_id)
    .bind(record.audit_kind.as_deref())
    .bind(record.id)
    .bind(&record.journals)
    .bind(tagged)
    .fetch_all(&state.pool)
    .await?;
    let events: Vec<Value> = rows
        .into_iter()
        .map(|(id, occurred_at, event_type, outcome, actor, detail)| {
            json!({
                "id": id,
                "occurred_at": occurred_at,
                "event_type": event_type,
                "outcome": outcome,
                "actor": actor.map(|username| json!({"username": username})),
                "detail": detail,
            })
        })
        .collect();
    Ok(Json(json!({"events": events, "label": record.label})))
}
