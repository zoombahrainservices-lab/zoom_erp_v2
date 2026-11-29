//! Preview and apply record removal. Posted invoices and bills are credited.
//! Posted expenses, receipts, and payments are reversed. Masters with history
//! are archived. The check runs again inside the write, so a draft that was
//! posted after the confirmation is not deleted.

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sqlx::{AssertSqlSafe, PgPool};
use uuid::Uuid;

use crate::access::Scope;
use crate::corrections::{self, LineInput};
use crate::ledger::{self, LedgerError};

const MAX_IDS: usize = 200;

#[derive(Debug, Clone, Serialize)]
pub struct Plan {
    pub id: Uuid,
    pub reference: String,
    pub action: String,
    pub label: String,
    pub allowed: bool,
    pub requires_reason: bool,
    pub requires_date: bool,
    pub explanation: String,
    pub dependencies: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Outcome {
    pub id: Uuid,
    pub status: String,
    pub action: String,
    pub reference: String,
    pub message: String,
}

pub async fn preview(
    pool: &PgPool,
    scope: &Scope,
    kind: &str,
    ids: &[Uuid],
) -> Result<Vec<Plan>, LedgerError> {
    check_batch(kind, ids)?;
    let mut plans = Vec::with_capacity(ids.len());
    for id in ids {
        plans.push(preview_one(pool, scope, kind, *id).await?);
    }
    Ok(plans)
}

pub async fn apply(
    pool: &PgPool,
    scope: &Scope,
    actor: Uuid,
    token: &[u8],
    kind: &str,
    ids: &[Uuid],
    action: &str,
    reason: &str,
    accounting_date: &str,
    key: &str,
) -> Result<Vec<Outcome>, LedgerError> {
    check_batch(kind, ids)?;
    ledger::validate_key(key)?;
    let reason = reason.trim();
    if reason.chars().count() > 200 {
        return Err(LedgerError::Validation(
            "reason",
            "Shorten the reason to 200 characters.",
        ));
    }
    let mut ordered = ids.to_vec();
    ordered.sort();
    let fingerprint = format!(
        "{kind}|{action}|{accounting_date}|{reason}|{}",
        ordered
            .iter()
            .map(|id| id.to_string())
            .collect::<Vec<_>>()
            .join(",")
    );
    if let Some(stored) = stored_result(pool, scope.company_id, key, &fingerprint).await? {
        return Ok(stored);
    }
    let mut outcomes = Vec::with_capacity(ordered.len());
    for id in &ordered {
        outcomes.push(
            apply_one(
                pool,
                scope,
                actor,
                token,
                kind,
                *id,
                action,
                reason,
                accounting_date,
            )
            .await,
        );
    }
    store_result(pool, scope.company_id, key, &fingerprint, &outcomes).await?;
    Ok(outcomes)
}

async fn apply_one(
    pool: &PgPool,
    scope: &Scope,
    actor: Uuid,
    token: &[u8],
    kind: &str,
    id: Uuid,
    action: &str,
    reason: &str,
    accounting_date: &str,
) -> Outcome {
    let plan = match preview_one(pool, scope, kind, id).await {
        Ok(plan) => plan,
        Err(error) => {
            return Outcome {
                id,
                status: "blocked".to_owned(),
                action: action.to_owned(),
                reference: String::new(),
                message: explain(&error),
            };
        }
    };
    if plan.action == "hidden" {
        return Outcome {
            id,
            status: "denied".to_owned(),
            action: action.to_owned(),
            reference: String::new(),
            message: plan.explanation,
        };
    }
    if plan.action == "unchanged" {
        return done_outcome(&plan, "unchanged");
    }
    if action != plan.action {
        return Outcome {
            id,
            status: "blocked".to_owned(),
            action: action.to_owned(),
            reference: plan.reference,
            message: plan.explanation,
        };
    }
    if !plan.allowed {
        return Outcome {
            id,
            status: "blocked".to_owned(),
            action: action.to_owned(),
            reference: plan.reference,
            message: plan.explanation,
        };
    }
    if plan.requires_reason && reason.is_empty() {
        return Outcome {
            id,
            status: "blocked".to_owned(),
            action: action.to_owned(),
            reference: plan.reference,
            message: "Enter a reason. It is stored with the audit record.".to_owned(),
        };
    }
    if plan.requires_date && accounting_date.trim().is_empty() {
        return Outcome {
            id,
            status: "blocked".to_owned(),
            action: action.to_owned(),
            reference: plan.reference,
            message: "Enter a reversal or credit date inside an open period.".to_owned(),
        };
    }
    match execute(
        pool,
        scope,
        actor,
        token,
        kind,
        id,
        action,
        reason,
        accounting_date,
    )
    .await
    {
        Ok(message) => Outcome {
            id,
            status: "done".to_owned(),
            action: action.to_owned(),
            reference: plan.reference,
            message,
        },
        Err(error) => Outcome {
            id,
            status: "blocked".to_owned(),
            action: action.to_owned(),
            reference: plan.reference,
            message: explain(&error),
        },
    }
}

fn done_outcome(plan: &Plan, status: &str) -> Outcome {
    Outcome {
        id: plan.id,
        status: status.to_owned(),
        action: plan.action.clone(),
        reference: plan.reference.clone(),
        message: plan.explanation.clone(),
    }
}

async fn execute(
    pool: &PgPool,
    scope: &Scope,
    actor: Uuid,
    token: &[u8],
    kind: &str,
    id: Uuid,
    action: &str,
    reason: &str,
    accounting_date: &str,
) -> Result<String, LedgerError> {
    let company = scope.company_id;
    let item_key = item_key(action, id);
    match (kind, action) {
        ("organization", "delete") => {
            let name: String = sqlx::query_scalar("SELECT delete_unused_organization($1, $2, $3)")
                .bind(company)
                .bind(id)
                .bind(actor)
                .fetch_one(pool)
                .await
                .map_err(ledger::database)?;
            Ok(format!("{name} was deleted. Its number will not be reused."))
        }
        ("organization", "archive") => archive_row(
            pool,
            "UPDATE organizations SET archived_at = now() WHERE id = $1 AND company_id = $2 AND archived_at IS NULL",
            company,
            id,
            actor,
            "organization",
            "organization_archived",
            "Contact archived. Historical invoices keep this name.",
        )
        .await,
        ("organization", "restore") => restore_row(
            pool,
            "UPDATE organizations SET archived_at = NULL WHERE id = $1 AND company_id = $2 AND archived_at IS NOT NULL",
            company,
            id,
            actor,
            "organization",
            "organization_restored",
            "Contact restored. It can be chosen on new entries again.",
        )
        .await,
        ("sales_invoice", "cancel") => {
            let version = version_of(pool, "sales_invoices", company, id).await?;
            suppress_import(pool, company, id).await?;
            crate::sales::cancel_invoice(pool, company, actor, id, version).await?;
            Ok("Draft invoice cancelled. Its number will not be reused.".to_owned())
        }
        ("sales_invoice", "credit") => {
            credit_invoice(pool, company, token, id, &item_key, accounting_date, reason).await
        }
        ("sales_quotation", "cancel") => {
            let version = version_of(pool, "sales_quotations", company, id).await?;
            crate::sales::cancel_quotation(pool, company, actor, id, version).await?;
            Ok("Quotation cancelled.".to_owned())
        }
        ("supplier_bill", "cancel") => {
            let version = version_of(pool, "supplier_bills", company, id).await?;
            suppress_import(pool, company, id).await?;
            crate::purchases::cancel_bill(pool, company, actor, id, version).await?;
            Ok("Draft bill cancelled. Its number will not be reused.".to_owned())
        }
        ("supplier_bill", "credit") => {
            credit_bill(pool, company, token, id, &item_key, accounting_date, reason).await
        }
        ("direct_expense", "cancel") => {
            let version = version_of(pool, "direct_expenses", company, id).await?;
            suppress_import(pool, company, id).await?;
            crate::purchases::cancel_expense(pool, company, actor, id, version).await?;
            Ok("Draft expense cancelled. Its number will not be reused.".to_owned())
        }
        ("direct_expense", "reverse") => {
            sqlx::query_scalar::<_, Uuid>(
                "SELECT reverse_direct_expense_as_session($1, $2, $3, $4, $5::date, $6)",
            )
            .bind(company)
            .bind(id)
            .bind(token)
            .bind(&item_key)
            .bind(accounting_date)
            .bind(reason)
            .fetch_one(pool)
            .await
            .map_err(ledger::database)?;
            Ok("Posted expense reversed. The original expense and its exchange difference stay in the history.".to_owned())
        }
        ("customer_receipt", "reverse") => {
            crate::sales::reverse_receipt(pool, company, token, id, &item_key, accounting_date, reason)
                .await?;
            Ok("Receipt reversed. Allocations were released and the original receipt was kept.".to_owned())
        }
        ("supplier_payment", "reverse") => {
            crate::purchases::reverse_payment(pool, company, token, id, &item_key, accounting_date, reason)
                .await?;
            Ok("Payment reversed. Allocations, outstanding balances, and any exchange difference were updated. The original payment was kept.".to_owned())
        }
        ("journal", "cancel") => {
            let version = version_of(pool, "journals", company, id).await?;
            ledger::cancel_journal(pool, company, actor, id, version).await?;
            Ok("Draft journal cancelled.".to_owned())
        }
        ("journal", "reverse") => {
            ledger::reverse_journal(pool, company, token, id, &item_key, accounting_date, reason).await?;
            Ok("Journal reversed. The original journal was kept.".to_owned())
        }
        ("customer_correction", "reverse") => {
            corrections::reverse_customer(pool, company, token, id, &item_key, accounting_date, reason)
                .await?;
            Ok("Credit note reversed.".to_owned())
        }
        ("supplier_correction", "reverse") => {
            corrections::reverse_supplier(pool, company, token, id, &item_key, accounting_date, reason)
                .await?;
            Ok("Supplier credit reversed.".to_owned())
        }
        ("bank_transfer", "reverse") => {
            let fingerprint = format!("{id}|{accounting_date}|{reason}");
            crate::banking::reverse_transfer(
                pool,
                company,
                token,
                &item_key,
                &fingerprint,
                id,
                accounting_date,
                reason,
            )
            .await?;
            Ok("Transfer reversed.".to_owned())
        }
        ("accounting_account", "delete") => {
            let name: String = sqlx::query_scalar("SELECT delete_unused_account($1, $2, $3)")
                .bind(company)
                .bind(id)
                .bind(actor)
                .fetch_one(pool)
                .await
                .map_err(ledger::database)?;
            Ok(format!("{name} was deleted."))
        }
        ("accounting_account", "archive") => {
            sqlx::query(
                "UPDATE accounting_accounts SET archived_at = now(), active = false
                 WHERE id = $1 AND company_id = $2 AND archived_at IS NULL",
            )
            .bind(id)
            .bind(company)
            .execute(pool)
            .await
            .map_err(ledger::database)?;
            audit(pool, actor, company, "account_archived", "accounting_account", id, "account archived").await?;
            Ok("Account archived. Posted journals keep this name. It is hidden from new entries.".to_owned())
        }
        ("accounting_account", "restore") => {
            sqlx::query(
                "UPDATE accounting_accounts SET archived_at = NULL, active = true
                 WHERE id = $1 AND company_id = $2 AND archived_at IS NOT NULL",
            )
            .bind(id)
            .bind(company)
            .execute(pool)
            .await
            .map_err(ledger::database)?;
            Ok("Account restored.".to_owned())
        }
        ("expense_category", "delete") => {
            let name: String = sqlx::query_scalar("SELECT delete_unused_category($1, $2, $3)")
                .bind(company)
                .bind(id)
                .bind(actor)
                .fetch_one(pool)
                .await
                .map_err(ledger::database)?;
            Ok(format!("Category {name} was deleted."))
        }
        ("expense_category", "archive") => {
            sqlx::query(
                "UPDATE expense_categories SET archived_at = now(), active = false, updated_at = now()
                 WHERE id = $1 AND company_id = $2 AND archived_at IS NULL",
            )
            .bind(id)
            .bind(company)
            .execute(pool)
            .await
            .map_err(ledger::database)?;
            Ok("Category archived. Expenses already filed under it keep the name.".to_owned())
        }
        ("expense_category", "restore") => {
            sqlx::query(
                "UPDATE expense_categories SET archived_at = NULL, active = true, updated_at = now()
                 WHERE id = $1 AND company_id = $2 AND archived_at IS NOT NULL",
            )
            .bind(id)
            .bind(company)
            .execute(pool)
            .await
            .map_err(ledger::database)?;
            Ok("Category restored.".to_owned())
        }
        ("staff_member", "delete") => {
            let name: String = sqlx::query_scalar("SELECT delete_unused_staff($1, $2, $3)")
                .bind(company)
                .bind(id)
                .bind(actor)
                .fetch_one(pool)
                .await
                .map_err(ledger::database)?;
            Ok(format!("{name} was deleted."))
        }
        ("staff_member", "archive") => archive_row(
            pool,
            "UPDATE staff_members SET archived_at = now(), updated_at = now() WHERE id = $1 AND company_id = $2 AND archived_at IS NULL",
            company,
            id,
            actor,
            "staff_member",
            "staff_archived",
            "Staff record archived. Attendance and documents keep this name.",
        )
        .await,
        ("staff_member", "restore") => restore_row(
            pool,
            "UPDATE staff_members SET archived_at = NULL, updated_at = now() WHERE id = $1 AND company_id = $2 AND archived_at IS NOT NULL",
            company,
            id,
            actor,
            "staff_member",
            "staff_restored",
            "Staff record restored.",
        )
        .await,
        ("asset", "delete") => {
            let name: String = sqlx::query_scalar("SELECT delete_unused_asset($1, $2, $3)")
                .bind(company)
                .bind(id)
                .bind(actor)
                .fetch_one(pool)
                .await
                .map_err(ledger::database)?;
            Ok(format!("{name} was deleted."))
        }
        ("asset", "archive") => archive_row(
            pool,
            "UPDATE assets SET archived_at = now(), updated_at = now() WHERE id = $1 AND company_id = $2 AND archived_at IS NULL",
            company,
            id,
            actor,
            "asset",
            "asset_archived",
            "Asset archived. Assignments, renewals, and cost links keep this name.",
        )
        .await,
        ("asset", "restore") => restore_row(
            pool,
            "UPDATE assets SET archived_at = NULL, updated_at = now() WHERE id = $1 AND company_id = $2 AND archived_at IS NOT NULL",
            company,
            id,
            actor,
            "asset",
            "asset_restored",
            "Asset restored.",
        )
        .await,
        ("document_link", "unlink") => {
            let document: Uuid = sqlx::query_scalar("SELECT remove_document_link($1, $2, $3)")
                .bind(company)
                .bind(id)
                .bind(actor)
                .fetch_one(pool)
                .await
                .map_err(ledger::database)?;
            let _ = crate::assets::process_due_reminders(pool).await;
            Ok(format!(
                "The link was removed. The stored file {document} and any other links were kept."
            ))
        }
        ("import_session", "remove") => remove_import_session(pool, company, actor, id).await,
        ("import_identity", "recover") => {
            if reason.is_empty() {
                return Err(LedgerError::Validation(
                    "reason",
                    "Enter why this import identity should be imported again.",
                ));
            }
            let updated = sqlx::query(
                "UPDATE import_external_ids
                 SET suppressed = false, suppressed_reason = $3
                 WHERE company_id = $1 AND record_id = $2 AND suppressed",
            )
            .bind(company)
            .bind(id)
            .bind(reason)
            .execute(pool)
            .await
            .map_err(ledger::database)?;
            if updated.rows_affected() == 0 {
                return Err(LedgerError::NotFound);
            }
            audit(pool, actor, company, "import_identity_recovered", "import_session", id, reason).await?;
            Ok("Import identity recovered. A new import may create the draft again.".to_owned())
        }
        ("enquiry", "delete") => {
            let removed: bool = sqlx::query_scalar("SELECT delete_open_enquiry($1, $2, $3)")
                .bind(company)
                .bind(id)
                .bind(actor)
                .fetch_one(pool)
                .await
                .map_err(ledger::database)?;
            if !removed {
                return Err(LedgerError::Conflict(
                    "enquiry_kept",
                    "This enquiry was converted or changed. The invoice it created is kept.",
                ));
            }
            Ok("Open enquiry removed.".to_owned())
        }
        ("job", "cancel") => {
            let updated = sqlx::query(
                "UPDATE jobs SET stage = 'cancelled', updated_at = now(), version = version + 1
                 WHERE id = $1 AND company_id = $2 AND stage IN ('pending', 'planned', 'in_progress')",
            )
            .bind(id)
            .bind(company)
            .execute(pool)
            .await
            .map_err(ledger::database)?;
            if updated.rows_affected() == 0 {
                return Err(LedgerError::Conflict(
                    "job_kept",
                    "This job is already finished or cancelled. Linked invoices and bills stay.",
                ));
            }
            audit(pool, actor, company, "job_cancelled", "job", id, "job cancelled").await?;
            Ok("Job cancelled. Its code will not be reused, and linked documents stay.".to_owned())
        }
        ("activity", "cancel") => {
            let updated = sqlx::query(
                "UPDATE record_activities
                 SET state = 'cancelled', finished_by = $3, finished_at = now()
                 WHERE id = $1 AND company_id = $2 AND state = 'open'",
            )
            .bind(id)
            .bind(company)
            .bind(actor)
            .execute(pool)
            .await
            .map_err(ledger::database)?;
            if updated.rows_affected() == 0 {
                return Err(LedgerError::Conflict(
                    "activity_finished",
                    "This activity is already done or cancelled.",
                ));
            }
            Ok("Activity cancelled.".to_owned())
        }
        ("asset_document", "archive") => {
            let updated = sqlx::query(
                "UPDATE asset_documents
                 SET archived_at = now(), version = version + 1
                 WHERE id = $1 AND company_id = $2 AND archived_at IS NULL
                   AND legal_hold = false AND disposed_at IS NULL",
            )
            .bind(id)
            .bind(company)
            .execute(pool)
            .await
            .map_err(ledger::database)?;
            if updated.rows_affected() == 0 {
                return Err(LedgerError::Conflict(
                    "document_kept",
                    "This document was not archived. It may already be archived, on a legal hold, or marked for disposal. The file was not deleted.",
                ));
            }
            let _ = crate::assets::process_due_reminders(pool).await;
            Ok("Document archived. The stored file, renewal history, and other links stay.".to_owned())
        }
        _ => Err(LedgerError::Validation(
            "action",
            "That action is not available for this record.",
        )),
    }
}

async fn preview_one(
    pool: &PgPool,
    scope: &Scope,
    kind: &str,
    id: Uuid,
) -> Result<Plan, LedgerError> {
    match kind {
        "organization" => preview_organization(pool, scope, id).await,
        "sales_invoice" => preview_invoice(pool, scope, id).await,
        "sales_quotation" => preview_quotation(pool, scope, id).await,
        "supplier_bill" => preview_bill(pool, scope, id).await,
        "direct_expense" => preview_expense(pool, scope, id).await,
        "customer_receipt" => preview_receipt(pool, scope, id).await,
        "supplier_payment" => preview_payment(pool, scope, id).await,
        "journal" => preview_journal(pool, scope, id).await,
        "customer_correction" | "supplier_correction" => {
            preview_correction(pool, scope, kind, id).await
        }
        "bank_transfer" => preview_transfer(pool, scope, id).await,
        "accounting_account" => preview_account(pool, scope, id).await,
        "expense_category" => preview_category(pool, scope, id).await,
        "staff_member" => preview_staff(pool, scope, id).await,
        "asset" => preview_asset(pool, scope, id).await,
        "document_link" => preview_link(pool, scope, id).await,
        "asset_document" => preview_document(pool, scope, id).await,
        "import_session" => preview_import(pool, scope, id).await,
        "import_identity" => Ok(plan(
            id,
            "Import identity",
            "recover",
            "Recover import",
            true,
            true,
            false,
            "Allow a later import to create this draft again. The earlier financial records stay.",
            "",
        )),
        "enquiry" => preview_enquiry(pool, scope, id).await,
        "job" => preview_job(pool, scope, id).await,
        "activity" => preview_activity(pool, scope, id).await,
        _ => Err(LedgerError::Validation(
            "kind",
            "That record type cannot be removed from here.",
        )),
    }
}

async fn preview_organization(pool: &PgPool, scope: &Scope, id: Uuid) -> Result<Plan, LedgerError> {
    let row = sqlx::query_as::<_, (String, Option<String>)>(
        "SELECT name, archived_at::text FROM organizations WHERE id = $1 AND company_id = $2",
    )
    .bind(id)
    .bind(scope.company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?
    .ok_or(LedgerError::NotFound)?;
    if row.1.is_some() {
        return Ok(plan(
            id,
            &row.0,
            "restore",
            "Restore contact",
            true,
            false,
            false,
            "This contact is archived. Restoring it shows it on new entries again. Historical invoices already use this name.",
            "",
        ));
    }
    let usage: i32 = sqlx::query_scalar("SELECT organization_usage($1, $2)")
        .bind(scope.company_id)
        .bind(id)
        .fetch_one(pool)
        .await
        .map_err(ledger::database)?;
    if usage == 0 {
        return Ok(plan(
            id,
            &row.0,
            "delete",
            "Delete contact",
            true,
            false,
            false,
            &format!(
                "Delete {0}. It has no invoices, bills, payments, or other history. Its contact people are removed with it.",
                row.0
            ),
            "No linked records.",
        ));
    }
    let details = if scope.all_verticals {
        party_details(pool, scope.company_id, id).await?
    } else {
        format!(
            "{usage} linked records. Document numbers are hidden because this membership does not cover every vertical."
        )
    };
    Ok(plan(
        id,
        &row.0,
        "archive",
        "Archive contact",
        true,
        false,
        false,
        &format!(
            "{0} has history, so it will be archived instead of deleted. New entries will not offer it. Existing invoices keep the name and the owning CR.",
            row.0
        ),
        &details,
    ))
}

async fn party_details(pool: &PgPool, company: Uuid, id: Uuid) -> Result<String, LedgerError> {
    let invoices: Vec<String> = sqlx::query_scalar(
        "SELECT COALESCE(document_number, 'draft') FROM sales_invoices
         WHERE company_id = $1 AND organization_id = $2 ORDER BY created_at DESC LIMIT 5",
    )
    .bind(company)
    .bind(id)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    let bills: Vec<String> = sqlx::query_scalar(
        "SELECT COALESCE(document_number, 'draft') FROM supplier_bills
         WHERE company_id = $1 AND organization_id = $2 ORDER BY created_at DESC LIMIT 5",
    )
    .bind(company)
    .bind(id)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    let mut parts = Vec::new();
    if !invoices.is_empty() {
        parts.push(format!("Invoices: {}", invoices.join(", ")));
    }
    if !bills.is_empty() {
        parts.push(format!("Bills: {}", bills.join(", ")));
    }
    if parts.is_empty() {
        parts.push("Linked records exist, such as a payment, opening, enquiry, or job.".to_owned());
    }
    Ok(parts.join(". "))
}

async fn preview_invoice(pool: &PgPool, scope: &Scope, id: Uuid) -> Result<Plan, LedgerError> {
    let row = sqlx::query_as::<_, (String, Option<String>, Option<Uuid>, String)>(
        "SELECT state, document_number, vertical_id, customer_name FROM sales_invoices
         WHERE id = $1 AND company_id = $2",
    )
    .bind(id)
    .bind(scope.company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?
    .ok_or(LedgerError::NotFound)?;
    if !scope.can_see(row.2) {
        return Ok(hidden(id));
    }
    let reference = row
        .1
        .clone()
        .unwrap_or_else(|| format!("Draft for {}", row.3));
    match row.0.as_str() {
        "draft" => Ok(plan(
            id,
            &reference,
            "cancel",
            "Delete draft",
            true,
            false,
            false,
            &format!(
                "Cancel draft {reference}. Lines are kept for the audit trail and the number is not reused."
            ),
            "",
        )),
        "cancelled" => Ok(unchanged(
            id,
            &reference,
            "This draft is already cancelled.",
        )),
        "issued" => {
            let settled = invoice_settled(pool, id).await?;
            if settled {
                Ok(plan(
                    id,
                    &reference,
                    "credit",
                    "Credit invoice",
                    false,
                    true,
                    true,
                    "Part of this invoice is already settled. Open Credit notes and credit only what remains. The invoice stays in the books.",
                    "Receipts or earlier credits are allocated.",
                ))
            } else {
                Ok(plan(
                    id,
                    &reference,
                    "credit",
                    "Credit invoice",
                    true,
                    true,
                    true,
                    &format!(
                        "Credit the full remaining amount of {reference}. The original invoice stays. This does not delete it."
                    ),
                    "",
                ))
            }
        }
        _ => Ok(plan(
            id,
            &reference,
            "credit",
            "Credit invoice",
            false,
            true,
            true,
            "This invoice cannot be deleted.",
            "",
        )),
    }
}

async fn preview_quotation(pool: &PgPool, scope: &Scope, id: Uuid) -> Result<Plan, LedgerError> {
    let row = sqlx::query_as::<_, (String, Option<String>, Option<Uuid>, String)>(
        "SELECT state, document_number, vertical_id, customer_name FROM sales_quotations
         WHERE id = $1 AND company_id = $2",
    )
    .bind(id)
    .bind(scope.company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?
    .ok_or(LedgerError::NotFound)?;
    if !scope.can_see(row.2) {
        return Ok(hidden(id));
    }
    let reference = row
        .1
        .clone()
        .unwrap_or_else(|| format!("Quotation for {}", row.3));
    match row.0.as_str() {
        "draft" | "issued" | "accepted" => Ok(plan(
            id,
            &reference,
            "cancel",
            "Cancel quotation",
            true,
            false,
            false,
            &format!(
                "Cancel {reference}. It cannot be converted after this. The number is not reused."
            ),
            "",
        )),
        "cancelled" => Ok(unchanged(
            id,
            &reference,
            "This quotation is already cancelled.",
        )),
        "converted" => Ok(plan(
            id,
            &reference,
            "cancel",
            "Cancel quotation",
            false,
            false,
            false,
            "This quotation was converted. Cancel or credit the invoice it created.",
            "",
        )),
        _ => Ok(plan(
            id,
            &reference,
            "cancel",
            "Cancel quotation",
            false,
            false,
            false,
            "This quotation cannot be cancelled.",
            "",
        )),
    }
}

async fn preview_bill(pool: &PgPool, scope: &Scope, id: Uuid) -> Result<Plan, LedgerError> {
    let row = sqlx::query_as::<_, (String, Option<String>, Option<Uuid>, String)>(
        "SELECT state, document_number, vertical_id, supplier_name FROM supplier_bills
         WHERE id = $1 AND company_id = $2",
    )
    .bind(id)
    .bind(scope.company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?
    .ok_or(LedgerError::NotFound)?;
    if !scope.can_see(row.2) {
        return Ok(hidden(id));
    }
    let reference = row
        .1
        .clone()
        .unwrap_or_else(|| format!("Draft for {}", row.3));
    match row.0.as_str() {
        "draft" => Ok(plan(
            id,
            &reference,
            "cancel",
            "Delete draft",
            true,
            false,
            false,
            &format!("Cancel draft bill {reference}. The number is not reused."),
            "",
        )),
        "cancelled" => Ok(unchanged(
            id,
            &reference,
            "This draft is already cancelled.",
        )),
        "posted" => {
            let settled: bool = sqlx::query_scalar(
                "SELECT EXISTS (SELECT 1 FROM supplier_payment_allocations WHERE bill_id = $1 AND release_date IS NULL)
                 OR EXISTS (SELECT 1 FROM supplier_credit_allocations WHERE bill_id = $1 AND release_date IS NULL)",
            )
            .bind(id)
            .fetch_one(pool)
            .await
            .map_err(ledger::database)?;
            if settled {
                Ok(plan(
                    id,
                    &reference,
                    "credit",
                    "Credit bill",
                    false,
                    true,
                    true,
                    "Part of this bill is already settled. Open Supplier credits and credit only what remains.",
                    "Payments or earlier credits are allocated.",
                ))
            } else {
                Ok(plan(
                    id,
                    &reference,
                    "credit",
                    "Credit bill",
                    true,
                    true,
                    true,
                    &format!(
                        "Credit the full remaining amount of {reference}. The original bill stays."
                    ),
                    "",
                ))
            }
        }
        _ => Ok(plan(
            id,
            &reference,
            "credit",
            "Credit bill",
            false,
            true,
            true,
            "This bill cannot be deleted.",
            "",
        )),
    }
}

async fn preview_expense(pool: &PgPool, scope: &Scope, id: Uuid) -> Result<Plan, LedgerError> {
    let row = sqlx::query_as::<_, (String, Option<String>, Option<Uuid>, String)>(
        "SELECT state, document_number, vertical_id, COALESCE(NULLIF(description, ''), payee_name)
         FROM direct_expenses WHERE id = $1 AND company_id = $2",
    )
    .bind(id)
    .bind(scope.company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?
    .ok_or(LedgerError::NotFound)?;
    if !scope.can_see(row.2) {
        return Ok(hidden(id));
    }
    let reference = row.1.clone().unwrap_or_else(|| row.3.clone());
    match row.0.as_str() {
        "draft" => Ok(plan(
            id,
            &reference,
            "cancel",
            "Delete draft",
            true,
            false,
            false,
            &format!("Cancel draft expense {reference}. The number is not reused."),
            "",
        )),
        "cancelled" => Ok(unchanged(
            id,
            &reference,
            "This draft is already cancelled.",
        )),
        "reversed" => Ok(unchanged(
            id,
            &reference,
            "This expense is already reversed. The original was kept.",
        )),
        "posted" => {
            let matched = expense_matched(pool, id).await?;
            if matched {
                Ok(plan(
                    id,
                    &reference,
                    "reverse",
                    "Reverse expense",
                    false,
                    true,
                    true,
                    "This expense is matched on a bank statement. Remove the match before reversing it.",
                    "Bank reconciliation",
                ))
            } else {
                Ok(plan(
                    id,
                    &reference,
                    "reverse",
                    "Reverse expense",
                    true,
                    true,
                    true,
                    &format!(
                        "Reverse posted expense {reference}. Cash, tax, and any exchange difference are reversed. The original expense stays."
                    ),
                    "Allocations on this expense are released. Outstanding balances follow the reversal.",
                ))
            }
        }
        _ => Ok(plan(
            id,
            &reference,
            "reverse",
            "Reverse expense",
            false,
            true,
            true,
            "This expense cannot be deleted.",
            "",
        )),
    }
}

async fn preview_receipt(pool: &PgPool, scope: &Scope, id: Uuid) -> Result<Plan, LedgerError> {
    preview_money(
        pool,
        scope,
        id,
        "customer_receipts",
        "customer_name",
        "document_number",
        "Reverse receipt",
    )
    .await
}

async fn preview_payment(pool: &PgPool, scope: &Scope, id: Uuid) -> Result<Plan, LedgerError> {
    preview_money(
        pool,
        scope,
        id,
        "supplier_payments",
        "supplier_name",
        "document_number",
        "Reverse payment",
    )
    .await
}

async fn preview_money(
    pool: &PgPool,
    scope: &Scope,
    id: Uuid,
    table: &str,
    name_column: &str,
    number_column: &str,
    label: &str,
) -> Result<Plan, LedgerError> {
    let sql = format!(
        "SELECT state, {number_column}, vertical_id, {name_column}, journal_id, fx_journal_id
         FROM {table} WHERE id = $1 AND company_id = $2"
    );
    let row = sqlx::query_as::<_, (String, String, Option<Uuid>, String, Uuid, Option<Uuid>)>(
        AssertSqlSafe(sql),
    )
    .bind(id)
    .bind(scope.company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?
    .ok_or(LedgerError::NotFound)?;
    if !scope.can_see(row.2) {
        return Ok(hidden(id));
    }
    let reference = format!("{} {}", row.1, row.3);
    match row.0.as_str() {
        "reversed" => Ok(unchanged(
            id,
            &reference,
            "This is already reversed. The original was kept.",
        )),
        "posted" => {
            let matched = journal_matched(pool, row.4).await?
                || match row.5 {
                    Some(fx) => journal_matched(pool, fx).await?,
                    None => false,
                };
            if matched {
                Ok(plan(
                    id,
                    &reference,
                    "reverse",
                    label,
                    false,
                    true,
                    true,
                    "This is matched on a bank statement. Remove the match before reversing it.",
                    "Bank reconciliation",
                ))
            } else {
                Ok(plan(
                    id,
                    &reference,
                    "reverse",
                    label,
                    true,
                    true,
                    true,
                    &format!(
                        "Reverse {reference}. Allocations are released, outstanding balances move back, and any exchange difference is reversed. The original stays."
                    ),
                    "",
                ))
            }
        }
        _ => Ok(plan(
            id,
            &reference,
            "reverse",
            label,
            false,
            true,
            true,
            "Only a posted document can be reversed.",
            "",
        )),
    }
}

async fn preview_journal(pool: &PgPool, scope: &Scope, id: Uuid) -> Result<Plan, LedgerError> {
    let row = sqlx::query_as::<_, (String, Option<String>, Option<Uuid>, Option<i64>)>(
        "SELECT state, source_kind, vertical_id, posted_number FROM journals WHERE id = $1 AND company_id = $2",
    )
    .bind(id)
    .bind(scope.company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?
    .ok_or(LedgerError::NotFound)?;
    if !scope.can_see(row.2) {
        return Ok(hidden(id));
    }
    let reference = row
        .3
        .map(|n| format!("Journal {n}"))
        .unwrap_or_else(|| "Draft journal".to_owned());
    match (row.0.as_str(), row.1.as_deref()) {
        ("draft", _) => Ok(plan(
            id,
            &reference,
            "cancel",
            "Delete draft",
            true,
            false,
            false,
            "Cancel this draft journal.",
            "",
        )),
        ("cancelled", _) => Ok(unchanged(
            id,
            &reference,
            "This draft is already cancelled.",
        )),
        ("posted", Some("sales_invoice")) => Ok(blocked_source(
            id,
            &reference,
            "Credit the invoice. The journal itself is not reversed.",
        )),
        ("posted", Some("supplier_bill")) => Ok(blocked_source(
            id,
            &reference,
            "Credit the bill. The journal itself is not reversed.",
        )),
        ("posted", Some("direct_expense")) => Ok(blocked_source(
            id,
            &reference,
            "Reverse the expense. That also reverses its exchange difference.",
        )),
        ("posted", Some("customer_receipt")) => {
            Ok(blocked_source(id, &reference, "Reverse the receipt."))
        }
        ("posted", Some("supplier_payment")) => {
            Ok(blocked_source(id, &reference, "Reverse the payment."))
        }
        ("posted", _) => Ok(plan(
            id,
            &reference,
            "reverse",
            "Reverse journal",
            true,
            true,
            true,
            &format!(
                "Reverse {reference}. The original journal stays and its number is not reused."
            ),
            "",
        )),
        _ => Ok(plan(
            id,
            &reference,
            "reverse",
            "Reverse journal",
            false,
            true,
            true,
            "This journal cannot be removed.",
            "",
        )),
    }
}

async fn preview_correction(
    pool: &PgPool,
    scope: &Scope,
    kind: &str,
    id: Uuid,
) -> Result<Plan, LedgerError> {
    let table = if kind == "customer_correction" {
        "customer_corrections"
    } else {
        "supplier_corrections"
    };
    let name = if kind == "customer_correction" {
        "customer_name"
    } else {
        "supplier_name"
    };
    let sql = format!(
        "SELECT state, document_number, vertical_id, {name} FROM {table} WHERE id = $1 AND company_id = $2"
    );
    let row = sqlx::query_as::<_, (String, String, Option<Uuid>, String)>(AssertSqlSafe(sql))
        .bind(id)
        .bind(scope.company_id)
        .fetch_optional(pool)
        .await
        .map_err(ledger::database)?
        .ok_or(LedgerError::NotFound)?;
    if !scope.can_see(row.2) {
        return Ok(hidden(id));
    }
    let reference = format!("{} {}", row.1, row.3);
    if row.0 == "reversed" {
        return Ok(unchanged(
            id,
            &reference,
            "This credit is already reversed.",
        ));
    }
    Ok(plan(
        id,
        &reference,
        "reverse",
        "Reverse credit",
        true,
        true,
        true,
        &format!("Reverse {reference}. The original credit stays."),
        "",
    ))
}

async fn preview_transfer(pool: &PgPool, scope: &Scope, id: Uuid) -> Result<Plan, LedgerError> {
    let row = sqlx::query_as::<_, (String, String, Option<Uuid>)>(
        "SELECT state, COALESCE(NULLIF(business_reference, ''), NULLIF(reference, ''), 'Transfer'),
                NULL::uuid
         FROM bank_transfers WHERE id = $1 AND company_id = $2",
    )
    .bind(id)
    .bind(scope.company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?
    .ok_or(LedgerError::NotFound)?;
    if !scope.can_see(row.2) {
        return Ok(hidden(id));
    }
    if row.0 == "reversed" {
        return Ok(unchanged(id, &row.1, "This transfer is already reversed."));
    }
    Ok(plan(
        id,
        &row.1,
        "reverse",
        "Reverse transfer",
        row.0 == "posted",
        true,
        true,
        &format!("Reverse transfer {}. The original transfer stays.", row.1),
        "",
    ))
}

async fn preview_account(pool: &PgPool, scope: &Scope, id: Uuid) -> Result<Plan, LedgerError> {
    let row = sqlx::query_as::<_, (String, String, Option<String>, bool)>(
        "SELECT code, name, archived_at::text, classification_locked
         FROM accounting_accounts WHERE id = $1 AND company_id = $2",
    )
    .bind(id)
    .bind(scope.company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?
    .ok_or(LedgerError::NotFound)?;
    let reference = format!("{} {}", row.0, row.1);
    if row.2.is_some() {
        return Ok(plan(
            id,
            &reference,
            "restore",
            "Restore account",
            true,
            false,
            false,
            "Restore this account so it can be used on new entries. Posted journals already show its name.",
            "",
        ));
    }
    let used: bool = sqlx::query_scalar(
        "SELECT EXISTS (SELECT 1 FROM journal_lines WHERE account_id = $1)
         OR EXISTS (SELECT 1 FROM control_accounts WHERE account_id = $1)
         OR $2",
    )
    .bind(id)
    .bind(row.3)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    if used {
        let detail = if scope.all_verticals {
            "Posted journals or a control-account mapping use this account."
        } else {
            "This account has history. The journal lines are not listed for this membership."
        };
        return Ok(plan(
            id,
            &reference,
            "archive",
            "Archive account",
            true,
            false,
            false,
            "Archive this account. Historical journals keep the name. New entries will not offer it.",
            detail,
        ));
    }
    Ok(plan(
        id,
        &reference,
        "delete",
        "Delete account",
        true,
        false,
        false,
        &format!("Delete unused account {reference}."),
        "No journal lines.",
    ))
}

async fn preview_category(pool: &PgPool, scope: &Scope, id: Uuid) -> Result<Plan, LedgerError> {
    let row = sqlx::query_as::<_, (String, Option<String>)>(
        "SELECT name, archived_at::text FROM expense_categories WHERE id = $1 AND company_id = $2",
    )
    .bind(id)
    .bind(scope.company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?
    .ok_or(LedgerError::NotFound)?;
    if row.1.is_some() {
        return Ok(plan(
            id,
            &row.0,
            "restore",
            "Restore category",
            true,
            false,
            false,
            "Restore this category so new expenses can use it.",
            "",
        ));
    }
    let used: bool = sqlx::query_scalar(
        "SELECT EXISTS (SELECT 1 FROM direct_expenses WHERE company_id = $1 AND category_id = $2)",
    )
    .bind(scope.company_id)
    .bind(id)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    if used {
        Ok(plan(
            id,
            &row.0,
            "archive",
            "Archive category",
            true,
            false,
            false,
            "Archive this category. Expenses already filed under it keep the name.",
            "",
        ))
    } else {
        Ok(plan(
            id,
            &row.0,
            "delete",
            "Delete category",
            true,
            false,
            false,
            &format!("Delete unused category {}.", row.0),
            "",
        ))
    }
}

async fn preview_staff(pool: &PgPool, scope: &Scope, id: Uuid) -> Result<Plan, LedgerError> {
    let row = sqlx::query_as::<_, (String, Option<String>, Option<Uuid>)>(
        "SELECT name, archived_at::text, vertical_id FROM staff_members WHERE id = $1 AND company_id = $2",
    )
    .bind(id)
    .bind(scope.company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?
    .ok_or(LedgerError::NotFound)?;
    if !scope.can_see(row.2) && !scope.all_verticals {
        return Ok(hidden(id));
    }
    if row.1.is_some() {
        return Ok(plan(
            id,
            &row.0,
            "restore",
            "Restore staff",
            true,
            false,
            false,
            "Restore this staff record.",
            "",
        ));
    }
    let used: bool = sqlx::query_scalar(
        "SELECT EXISTS (SELECT 1 FROM staff_attendance WHERE company_id = $1 AND staff_id = $2)
         OR EXISTS (SELECT 1 FROM asset_document_links WHERE company_id = $1 AND record_kind = 'staff_member' AND record_id = $2)",
    )
    .bind(scope.company_id)
    .bind(id)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    if used {
        Ok(plan(
            id,
            &row.0,
            "archive",
            "Archive staff",
            true,
            false,
            false,
            "Archive this staff record. Attendance and documents keep the name.",
            "",
        ))
    } else {
        Ok(plan(
            id,
            &row.0,
            "delete",
            "Delete staff",
            true,
            false,
            false,
            &format!("Delete unused staff record {}.", row.0),
            "",
        ))
    }
}

async fn preview_asset(pool: &PgPool, scope: &Scope, id: Uuid) -> Result<Plan, LedgerError> {
    let row = sqlx::query_as::<_, (String, String, Option<String>, Option<Uuid>)>(
        "SELECT reference, name, archived_at::text, vertical_id FROM assets WHERE id = $1 AND company_id = $2",
    )
    .bind(id)
    .bind(scope.company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?
    .ok_or(LedgerError::NotFound)?;
    if !scope.can_see(row.3) {
        return Ok(hidden(id));
    }
    let reference = format!("{} {}", row.0, row.1);
    if row.2.is_some() {
        return Ok(plan(
            id,
            &reference,
            "restore",
            "Restore asset",
            true,
            false,
            false,
            "Restore this asset or vehicle.",
            "",
        ));
    }
    let used: bool = sqlx::query_scalar(
        "SELECT EXISTS (SELECT 1 FROM asset_assignments WHERE company_id = $1 AND asset_id = $2)
         OR EXISTS (SELECT 1 FROM asset_documents WHERE company_id = $1 AND asset_id = $2)
         OR EXISTS (SELECT 1 FROM asset_maintenance WHERE company_id = $1 AND asset_id = $2)
         OR EXISTS (SELECT 1 FROM asset_cost_allocations WHERE company_id = $1 AND asset_id = $2)",
    )
    .bind(scope.company_id)
    .bind(id)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    if used {
        Ok(plan(
            id,
            &reference,
            "archive",
            "Archive asset",
            true,
            false,
            false,
            "Archive this asset. Assignments, renewals, and cost links keep the name.",
            "",
        ))
    } else {
        Ok(plan(
            id,
            &reference,
            "delete",
            "Delete asset",
            true,
            false,
            false,
            &format!(
                "Delete unused asset {reference}. Its vehicle profile, if any, is removed with it."
            ),
            "",
        ))
    }
}

async fn preview_link(pool: &PgPool, scope: &Scope, id: Uuid) -> Result<Plan, LedgerError> {
    let row = sqlx::query_as::<_, (Uuid, String)>(
        "SELECT document_id, record_kind FROM asset_document_links WHERE id = $1 AND company_id = $2",
    )
    .bind(id)
    .bind(scope.company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?
    .ok_or(LedgerError::NotFound)?;
    let others: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM asset_document_links WHERE company_id = $1 AND document_id = $2 AND id <> $3",
    )
    .bind(scope.company_id)
    .bind(row.0)
    .bind(id)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    let shared = if others > 0 {
        format!("The stored file stays. {others} other link(s) keep it.")
    } else {
        "The stored file stays even though this is the only link. Archive the document itself to hide it. Renewal history is kept.".to_owned()
    };
    Ok(plan(
        id,
        &format!("Link to {}", row.1),
        "unlink",
        "Remove link",
        true,
        false,
        false,
        "Remove this link only. The stored file is not deleted.",
        &shared,
    ))
}

async fn preview_document(pool: &PgPool, scope: &Scope, id: Uuid) -> Result<Plan, LedgerError> {
    let row = sqlx::query_as::<_, (String, Option<String>, bool)>(
        "SELECT COALESCE(NULLIF(title, ''), NULLIF(reference_number, ''), 'Document'),
                archived_at::text, legal_hold
         FROM asset_documents WHERE id = $1 AND company_id = $2",
    )
    .bind(id)
    .bind(scope.company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?
    .ok_or(LedgerError::NotFound)?;
    if row.1.is_some() {
        return Ok(unchanged(
            id,
            &row.0,
            "This document is already archived. The file was kept.",
        ));
    }
    if row.2 {
        return Ok(plan(
            id,
            &row.0,
            "archive",
            "Archive document",
            false,
            false,
            false,
            "This document is on a legal hold. The file cannot be archived or deleted.",
            "Legal hold",
        ));
    }
    Ok(plan(
        id,
        &row.0,
        "archive",
        "Archive document",
        true,
        false,
        false,
        "Archive this document. The stored file and renewal history stay. Reminders follow the existing schedule.",
        "",
    ))
}

async fn preview_import(pool: &PgPool, scope: &Scope, id: Uuid) -> Result<Plan, LedgerError> {
    let row = sqlx::query_as::<_, (String, String, Option<Uuid>)>(
        "SELECT status, import_type, vertical_id FROM import_sessions WHERE id = $1 AND company_id = $2",
    )
    .bind(id)
    .bind(scope.company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?
    .ok_or(LedgerError::NotFound)?;
    if !scope.can_see(row.2) && row.2.is_some() {
        return Ok(hidden(id));
    }
    let reference = format!("{} import", row.1);
    if row.0 == "removed" {
        return Ok(unchanged(
            id,
            &reference,
            "This import session is already removed. Created records and their source identities were kept.",
        ));
    }
    if row.0 == "committing" {
        return Ok(plan(
            id,
            &reference,
            "remove",
            "Remove import",
            false,
            false,
            false,
            "This import is still committing. Wait until it finishes.",
            "",
        ));
    }
    let created: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM import_outcomes WHERE company_id = $1 AND session_id = $2 AND undone_at IS NULL",
    )
    .bind(scope.company_id)
    .bind(id)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    Ok(plan(
        id,
        &reference,
        "remove",
        "Remove import",
        true,
        false,
        false,
        "Remove the staging files for this import. Invoices, bills, and other records it created stay, and their source identities stay so an ordinary retry cannot recreate a removed draft.",
        &format!("{created} created financial record(s) will be kept."),
    ))
}

async fn preview_enquiry(pool: &PgPool, scope: &Scope, id: Uuid) -> Result<Plan, LedgerError> {
    let row = sqlx::query_as::<_, (String, String, Option<Uuid>, Option<Uuid>)>(
        "SELECT state, subject, vertical_id, invoice_id FROM enquiries WHERE id = $1 AND company_id = $2",
    )
    .bind(id)
    .bind(scope.company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?
    .ok_or(LedgerError::NotFound)?;
    if !scope.can_see(row.2) {
        return Ok(hidden(id));
    }
    if row.0 == "converted" || row.3.is_some() {
        return Ok(plan(
            id,
            &row.1,
            "delete",
            "Delete enquiry",
            false,
            false,
            false,
            "This enquiry became an invoice. Remove or credit the invoice. The enquiry stays as the source.",
            "",
        ));
    }
    Ok(plan(
        id,
        &row.1,
        "delete",
        "Delete enquiry",
        true,
        false,
        false,
        &format!("Remove open enquiry {}.", row.1),
        "",
    ))
}

async fn preview_job(pool: &PgPool, scope: &Scope, id: Uuid) -> Result<Plan, LedgerError> {
    let row = sqlx::query_as::<_, (String, String, String, Option<Uuid>)>(
        "SELECT code, name, stage, vertical_id FROM jobs WHERE id = $1 AND company_id = $2",
    )
    .bind(id)
    .bind(scope.company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?
    .ok_or(LedgerError::NotFound)?;
    if !scope.can_see(row.3) {
        return Ok(hidden(id));
    }
    let reference = format!("{} {}", row.0, row.1);
    if row.2 == "cancelled" || row.2 == "done" {
        return Ok(plan(
            id,
            &reference,
            "cancel",
            "Cancel job",
            false,
            false,
            false,
            "This job is finished or already cancelled. Linked invoices and bills stay.",
            "",
        ));
    }
    Ok(plan(
        id,
        &reference,
        "cancel",
        "Cancel job",
        true,
        false,
        false,
        &format!("Cancel {reference}. The code is kept and linked documents stay."),
        "",
    ))
}

async fn preview_activity(pool: &PgPool, scope: &Scope, id: Uuid) -> Result<Plan, LedgerError> {
    let row = sqlx::query_as::<_, (String, String)>(
        "SELECT state, summary FROM record_activities WHERE id = $1 AND company_id = $2",
    )
    .bind(id)
    .bind(scope.company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?
    .ok_or(LedgerError::NotFound)?;
    if row.0 != "open" {
        return Ok(unchanged(
            id,
            &row.1,
            "This activity is already done or cancelled.",
        ));
    }
    Ok(plan(
        id,
        &row.1,
        "cancel",
        "Cancel activity",
        true,
        false,
        false,
        &format!("Cancel activity {}.", row.1),
        "",
    ))
}

async fn credit_invoice(
    pool: &PgPool,
    company: Uuid,
    token: &[u8],
    id: Uuid,
    key: &str,
    date: &str,
    reason: &str,
) -> Result<String, LedgerError> {
    if invoice_settled(pool, id).await? {
        return Err(LedgerError::Conflict(
            "credit_partial",
            "Part of this invoice is already settled. Open Credit notes and credit only what remains.",
        ));
    }
    let lines = load_lines(pool, "sales_invoice_lines", "invoice_id", id).await?;
    let credit = corrections::post_customer(
        pool, company, token, key, id, "credit", date, reason, reason, &lines,
    )
    .await?;
    Ok(format!(
        "Credit note {} was posted. The original invoice was kept.",
        credit.document_number
    ))
}

async fn credit_bill(
    pool: &PgPool,
    company: Uuid,
    token: &[u8],
    id: Uuid,
    key: &str,
    date: &str,
    reason: &str,
) -> Result<String, LedgerError> {
    let settled: bool = sqlx::query_scalar(
        "SELECT EXISTS (SELECT 1 FROM supplier_payment_allocations WHERE bill_id = $1 AND release_date IS NULL)
         OR EXISTS (SELECT 1 FROM supplier_credit_allocations WHERE bill_id = $1 AND release_date IS NULL)",
    )
    .bind(id)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)?;
    if settled {
        return Err(LedgerError::Conflict(
            "credit_partial",
            "Part of this bill is already settled. Open Supplier credits and credit only what remains.",
        ));
    }
    let lines = load_lines(pool, "supplier_bill_lines", "bill_id", id).await?;
    let credit = corrections::post_supplier(
        pool, company, token, key, id, "credit", date, reason, reason, &lines,
    )
    .await?;
    Ok(format!(
        "Supplier credit {} was posted. The original bill was kept.",
        credit.document_number
    ))
}

async fn load_lines(
    pool: &PgPool,
    table: &str,
    column: &str,
    id: Uuid,
) -> Result<Vec<LineInput>, LedgerError> {
    let sql = format!(
        "SELECT line_number, quantity::text FROM {table} WHERE {column} = $1 ORDER BY line_number"
    );
    let rows = sqlx::query_as::<_, (i32, String)>(AssertSqlSafe(sql))
        .bind(id)
        .fetch_all(pool)
        .await
        .map_err(ledger::database)?;
    Ok(rows
        .into_iter()
        .map(|(line_number, quantity)| LineInput {
            line_number,
            basis: "quantity".to_owned(),
            quantity,
            net_amount: "0".to_owned(),
        })
        .collect())
}

async fn remove_import_session(
    pool: &PgPool,
    company: Uuid,
    actor: Uuid,
    id: Uuid,
) -> Result<String, LedgerError> {
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    let status: Option<String> = sqlx::query_scalar(
        "SELECT status FROM import_sessions WHERE id = $1 AND company_id = $2 FOR UPDATE",
    )
    .bind(id)
    .bind(company)
    .fetch_optional(&mut *tx)
    .await
    .map_err(ledger::database)?;
    let Some(status) = status else {
        return Err(LedgerError::NotFound);
    };
    if status == "removed" {
        return Ok("This import session is already removed. Created records were kept.".to_owned());
    }
    if status == "committing" {
        return Err(LedgerError::Conflict(
            "import_busy",
            "This import is still committing. Wait until it finishes.",
        ));
    }
    sqlx::query("DELETE FROM import_issues WHERE company_id = $1 AND session_id = $2")
        .bind(company)
        .bind(id)
        .execute(&mut *tx)
        .await
        .map_err(ledger::database)?;
    sqlx::query("DELETE FROM import_documents WHERE company_id = $1 AND session_id = $2")
        .bind(company)
        .bind(id)
        .execute(&mut *tx)
        .await
        .map_err(ledger::database)?;
    sqlx::query("DELETE FROM import_sheets WHERE company_id = $1 AND session_id = $2")
        .bind(company)
        .bind(id)
        .execute(&mut *tx)
        .await
        .map_err(ledger::database)?;
    sqlx::query("DELETE FROM import_files WHERE company_id = $1 AND session_id = $2")
        .bind(company)
        .bind(id)
        .execute(&mut *tx)
        .await
        .map_err(ledger::database)?;
    sqlx::query(
        "UPDATE import_sessions SET status = 'removed', updated_at = now(), version = version + 1
         WHERE id = $1 AND company_id = $2",
    )
    .bind(id)
    .bind(company)
    .execute(&mut *tx)
    .await
    .map_err(ledger::database)?;
    crate::audit::record_document(
        &mut tx,
        "import_session_removed",
        actor,
        company,
        ("import_session", id),
        "import staging removed; created records and source identities kept",
    )
    .await?;
    tx.commit().await.map_err(ledger::database)?;
    Ok(
        "Import staging removed. Created financial records and their source identities were kept."
            .to_owned(),
    )
}

async fn archive_row(
    pool: &PgPool,
    sql: &'static str,
    company: Uuid,
    id: Uuid,
    actor: Uuid,
    kind: &'static str,
    event: &str,
    message: &str,
) -> Result<String, LedgerError> {
    let updated = sqlx::query(sql)
        .bind(id)
        .bind(company)
        .execute(pool)
        .await
        .map_err(ledger::database)?;
    if updated.rows_affected() == 0 {
        return Ok(message.to_owned());
    }
    audit(pool, actor, company, event, kind, id, message).await?;
    Ok(message.to_owned())
}

async fn restore_row(
    pool: &PgPool,
    sql: &'static str,
    company: Uuid,
    id: Uuid,
    actor: Uuid,
    kind: &'static str,
    event: &str,
    message: &str,
) -> Result<String, LedgerError> {
    let updated = sqlx::query(sql)
        .bind(id)
        .bind(company)
        .execute(pool)
        .await
        .map_err(ledger::database)?;
    if updated.rows_affected() == 0 {
        return Err(LedgerError::NotFound);
    }
    audit(pool, actor, company, event, kind, id, message).await?;
    Ok(message.to_owned())
}

async fn suppress_import(pool: &PgPool, company: Uuid, id: Uuid) -> Result<(), LedgerError> {
    sqlx::query(
        "UPDATE import_external_ids
         SET suppressed = true, suppressed_reason = 'draft_removed'
         WHERE company_id = $1 AND record_id = $2",
    )
    .bind(company)
    .bind(id)
    .execute(pool)
    .await
    .map_err(ledger::database)?;
    Ok(())
}

async fn audit(
    pool: &PgPool,
    actor: Uuid,
    company: Uuid,
    event: &str,
    kind: &'static str,
    id: Uuid,
    detail: &str,
) -> Result<(), LedgerError> {
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    crate::audit::record_document(&mut tx, event, actor, company, (kind, id), detail).await?;
    tx.commit().await.map_err(ledger::database)?;
    Ok(())
}

async fn version_of(
    pool: &PgPool,
    table: &str,
    company: Uuid,
    id: Uuid,
) -> Result<i64, LedgerError> {
    let sql = format!("SELECT version FROM {table} WHERE id = $1 AND company_id = $2");
    sqlx::query_scalar(AssertSqlSafe(sql))
        .bind(id)
        .bind(company)
        .fetch_optional(pool)
        .await
        .map_err(ledger::database)?
        .ok_or(LedgerError::NotFound)
}

async fn invoice_settled(pool: &PgPool, id: Uuid) -> Result<bool, LedgerError> {
    sqlx::query_scalar(
        "SELECT EXISTS (SELECT 1 FROM receipt_allocations WHERE invoice_id = $1 AND release_date IS NULL)
         OR EXISTS (SELECT 1 FROM customer_credit_allocations WHERE invoice_id = $1 AND release_date IS NULL)",
    )
    .bind(id)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)
}

async fn expense_matched(pool: &PgPool, id: Uuid) -> Result<bool, LedgerError> {
    sqlx::query_scalar(
        "SELECT journal_is_bank_matched(journal_id)
            OR (fx_journal_id IS NOT NULL AND journal_is_bank_matched(fx_journal_id))
         FROM direct_expenses WHERE id = $1",
    )
    .bind(id)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)
}

async fn journal_matched(pool: &PgPool, id: Uuid) -> Result<bool, LedgerError> {
    sqlx::query_scalar("SELECT journal_is_bank_matched($1)")
        .bind(id)
        .fetch_one(pool)
        .await
        .map_err(ledger::database)
}

async fn stored_result(
    pool: &PgPool,
    company: Uuid,
    key: &str,
    fingerprint: &str,
) -> Result<Option<Vec<Outcome>>, LedgerError> {
    let row = sqlx::query_as::<_, (String, Value)>(
        "SELECT request_fingerprint, result FROM record_action_keys
         WHERE company_id = $1 AND idempotency_key = $2",
    )
    .bind(company)
    .bind(key)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?;
    let Some((stored, result)) = row else {
        return Ok(None);
    };
    if stored != fingerprint {
        return Err(LedgerError::Conflict(
            "idempotency_conflict",
            "This idempotency key was already used for a different removal.",
        ));
    }
    let outcomes = serde_json::from_value(result).map_err(|_| LedgerError::Unavailable)?;
    Ok(Some(outcomes))
}

async fn store_result(
    pool: &PgPool,
    company: Uuid,
    key: &str,
    fingerprint: &str,
    outcomes: &[Outcome],
) -> Result<(), LedgerError> {
    let inserted = sqlx::query(
        "INSERT INTO record_action_keys (company_id, idempotency_key, request_fingerprint, result)
         VALUES ($1, $2, $3, $4)
         ON CONFLICT (company_id, idempotency_key) DO NOTHING",
    )
    .bind(company)
    .bind(key)
    .bind(fingerprint)
    .bind(json!(outcomes))
    .execute(pool)
    .await
    .map_err(ledger::database)?;
    if inserted.rows_affected() == 0 {
        let _ = stored_result(pool, company, key, fingerprint).await?;
    }
    Ok(())
}

fn item_key(action: &str, id: Uuid) -> String {
    let prefix = match action {
        "reverse" => "rv",
        "credit" => "cr",
        "cancel" => "cn",
        _ => "rm",
    };
    format!("{prefix}{}", id.simple())
}

fn check_batch(kind: &str, ids: &[Uuid]) -> Result<(), LedgerError> {
    if kind.trim().is_empty() || ids.is_empty() || ids.len() > MAX_IDS {
        return Err(LedgerError::Validation(
            "selection",
            "Choose between 1 and 200 records.",
        ));
    }
    Ok(())
}

fn plan(
    id: Uuid,
    reference: &str,
    action: &str,
    label: &str,
    allowed: bool,
    requires_reason: bool,
    requires_date: bool,
    explanation: &str,
    dependencies: &str,
) -> Plan {
    Plan {
        id,
        reference: reference.to_owned(),
        action: action.to_owned(),
        label: label.to_owned(),
        allowed,
        requires_reason,
        requires_date,
        explanation: explanation.to_owned(),
        dependencies: dependencies.to_owned(),
    }
}

fn hidden(id: Uuid) -> Plan {
    plan(
        id,
        "",
        "hidden",
        "",
        false,
        false,
        false,
        "That record is not available to you.",
        "",
    )
}

fn unchanged(id: Uuid, reference: &str, explanation: &str) -> Plan {
    plan(
        id,
        reference,
        "unchanged",
        "",
        false,
        false,
        false,
        explanation,
        "",
    )
}

fn blocked_source(id: Uuid, reference: &str, explanation: &str) -> Plan {
    plan(
        id,
        reference,
        "reverse",
        "Reverse journal",
        false,
        true,
        true,
        explanation,
        "",
    )
}

fn explain(error: &LedgerError) -> String {
    match error {
        LedgerError::NotFound => "That record is no longer available.".to_owned(),
        LedgerError::Unavailable => {
            "The accounting database could not complete this action.".to_owned()
        }
        LedgerError::Validation(_, message) | LedgerError::Conflict(_, message) => {
            (*message).to_owned()
        }
        LedgerError::Field { message, .. } => (*message).to_owned(),
    }
}

pub fn summary(plans: &[Plan]) -> Value {
    let eligible = plans.iter().filter(|plan| plan.allowed).count();
    let blocked = plans.len() - eligible;
    json!({
        "eligible": eligible,
        "blocked": blocked,
        "items": plans,
    })
}
