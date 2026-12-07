//! Decides whether a staged document is a sale or a purchase, and for which
//! Zoom company. A matching name is not permission to file it. Saving checks
//! the member again.

use serde_json::{Map, Value, json};
use sqlx::PgPool;
use uuid::Uuid;

use crate::access::Scope;
use crate::imports::ImportError;

#[derive(Debug, Clone)]
pub struct FilingIssue {
    pub severity: &'static str,
    pub code: &'static str,
    pub message: String,
    pub suggestion: String,
    pub field: &'static str,
}

#[derive(Debug, Clone)]
pub struct Decision {
    pub issues: Vec<FilingIssue>,
    pub kind: Option<String>,
    pub company_id: Option<Uuid>,
    pub company_name: String,
    pub party: String,
    pub blocked: bool,
    pub vertical_id: Option<Uuid>,
    pub vertical_evidence: String,
}

struct Identity {
    id: Uuid,
    name: String,
    labels: Vec<String>,
}

struct VerticalRow {
    id: Uuid,
    code: String,
    name: String,
}

pub async fn assess(
    pool: &PgPool,
    scope: &Scope,
    actor: Uuid,
    import_type: &str,
    session_vertical: Option<Uuid>,
    payload: &Value,
) -> Result<Decision, ImportError> {
    let fields = payload
        .get("fields")
        .and_then(Value::as_object)
        .cloned()
        .unwrap_or_default();
    let accept_offered = payload.get("accept_offered_company") == Some(&Value::Bool(true));
    let companies = load_identities(pool).await?;
    let memberships = load_memberships(pool, actor).await?;
    let active = companies
        .iter()
        .find(|company| company.id == scope.company_id);
    let active_name = active
        .map(|company| company.name.clone())
        .unwrap_or_else(|| "this company".to_owned());
    let issuer_text = text(&fields, "issuer");
    let recipient_text = text(&fields, "recipient");
    let mut decision = Decision {
        issues: Vec::new(),
        kind: None,
        company_id: Some(scope.company_id),
        company_name: active_name.clone(),
        party: String::new(),
        blocked: false,
        vertical_id: session_vertical,
        vertical_evidence: String::new(),
    };
    if text(&fields, "page_text").contains("[review]") {
        decision.issues.push(issue(
            "review",
            "ocr_uncertain",
            "Some words on the scan were hard to read and are marked. Compare them with the page before import.",
            "Correct a marked word if it is wrong. Unmarked values were kept.",
            "page_text",
        ));
    }
    if text(&fields, "page_boundary") == "uncertain" {
        decision.issues.push(issue(
            "error",
            "page_boundary",
            "The page break in this file is not clear, so the documents were not split.",
            "Split the file, or upload the bills separately. Nothing was saved.",
            "pages",
        ));
        decision.blocked = true;
    }
    let heading = text(&fields, "page_text")
        .lines()
        .next()
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase();
    let labelled_kind = text(&fields, "document_kind").trim().to_ascii_lowercase();
    if non_trading_heading(&heading) || non_trading_heading(&labelled_kind) {
        // A sales import is told about sales invoices, not supplier bills.
        decision.issues.push(if import_type == "customer_invoices" {
            issue(
                "error",
                "document_kind",
                "This looks like a quotation, proforma, or statement. It was not treated as a sales invoice.",
                "Import it only after it is issued as a sales invoice. Nothing was posted.",
                "document_kind",
            )
        } else {
            issue(
                "error",
                "not_a_bill",
                "This looks like a supplier statement, quotation, or proforma. It was not treated as a bill.",
                "Import it only after it is a supplier bill. Nothing was posted.",
                "document_kind",
            )
        });
        decision.blocked = true;
        decision.kind = None;
        return Ok(decision);
    }
    let issuer_company = find_company(&companies, &issuer_text);
    let recipient_company = find_company(&companies, &recipient_text);
    if issuer_text.is_empty() && recipient_text.is_empty() {
        if import_type == "detected_documents" {
            decision.issues.push(issue(
                "error",
                "identity_missing",
                format!("This file does not name the issuer or the recipient, so it was not filed. The selected company is {active_name}."),
                "Add the issuer and the recipient, or use Sales → Invoices or Purchases → Bills for a file that stays in that module.",
                "issuer",
            ));
            decision.blocked = true;
        } else {
            let module = module_label(import_type);
            if import_type != "expenses" {
                decision.issues.push(issue(
                    "warning",
                    "selected_scope",
                    format!("Using {active_name} · {module}. The file does not name the issuer or the recipient. Only mappings for this import are used."),
                    "Add the issuer and the recipient when the file should be checked against the selected module.",
                    "issuer",
                ));
            }
            if matches!(
                import_type,
                "customer_invoices" | "supplier_bills" | "expenses"
            ) {
                decision.kind = Some(import_type.to_owned());
            }
        }
    } else if issuer_company.is_some()
        && recipient_company.is_some()
        && issuer_company.unwrap().id != recipient_company.unwrap().id
    {
        let issuer = issuer_company.unwrap();
        decision.kind = Some("customer_invoices".to_owned());
        decision.company_id = Some(issuer.id);
        decision.company_name = issuer.name.clone();
        decision.issues.push(issue(
            "error",
            "intercompany",
            format!("{} issued this document to {}. Both are Zoom companies, so it was not filed as a sale and a purchase.", issuer.name, recipient_company.unwrap().name),
            "File one document in the issuing company. It was not posted.",
            "issuer",
        ));
        decision.blocked = true;
    } else if let Some(issuer) = issuer_company {
        decision.kind = Some("customer_invoices".to_owned());
        decision.company_id = Some(issuer.id);
        decision.company_name = issuer.name.clone();
        decision.party = if recipient_company.is_none() {
            recipient_text.clone()
        } else {
            String::new()
        };
        decision.issues.push(issue(
            "warning",
            "filing_evidence",
            format!(
                "Recognized as a sales invoice because {} issued it{}.",
                issuer.name,
                recipient_clause(&recipient_text)
            ),
            "The title Tax Invoice does not choose the module.",
            "issuer",
        ));
    } else if let Some(recipient) = recipient_company {
        if issuer_text.is_empty() {
            decision.issues.push(issue(
                "error",
                "party",
                format!(
                    "This document is addressed to {} but does not name the supplier.",
                    recipient.name
                ),
                "Add the issuer. A recipient alone was not saved as a bill.",
                "issuer",
            ));
            decision.blocked = true;
            decision.kind = Some("supplier_bills".to_owned());
            decision.company_id = Some(recipient.id);
            decision.company_name = recipient.name.clone();
        } else {
            decision.kind = Some("supplier_bills".to_owned());
            decision.company_id = Some(recipient.id);
            decision.company_name = recipient.name.clone();
            decision.party = issuer_text.clone();
            decision.issues.push(issue(
                "warning",
                "filing_evidence",
                format!(
                    "Recognized as a supplier bill because {issuer_text} addressed it to {}.",
                    recipient.name
                ),
                "The title Tax Invoice does not choose the module.",
                "recipient",
            ));
        }
    } else if import_type == "detected_documents" {
        decision.issues.push(issue(
            "error",
            "identity_unmatched",
            format!("The issuer is {issuer_text} and the recipient is {recipient_text}. Neither is a verified name of a Zoom company, so it was not filed."),
            "Use the legal name, tax number, or an approved registration name.",
            "issuer",
        ));
        decision.blocked = true;
    } else {
        decision.kind = Some(import_type.to_owned());
        decision.issues.push(issue(
            "warning",
            "selected_scope",
            format!("Using {active_name} · {}. The issuer and recipient do not match a Zoom company, so the selected module was kept.", module_label(import_type)),
            "Correct the names if this document belongs to another company.",
            "issuer",
        ));
    }
    if let (Some(kind), Some(company_id)) = (decision.kind.clone(), decision.company_id) {
        if matches!(import_type, "customer_invoices" | "supplier_bills")
            && kind != import_type
            && !decision.blocked
        {
            decision.issues.push(issue(
                "error",
                "wrong_module",
                format!(
                    "{} This was opened as {}. It was not saved.",
                    decision
                        .issues
                        .iter()
                        .find(|item| item.code == "filing_evidence")
                        .map(|item| item.message.clone())
                        .unwrap_or_else(
                            || "The issuer and recipient do not match this module.".to_owned()
                        ),
                    module_label(import_type)
                ),
                "Open the matching module, or use Auto-detect files.",
                "issuer",
            ));
            decision.blocked = true;
        }
        if company_id != scope.company_id {
            let allowed = memberships
                .iter()
                .any(|member| member.company_id == company_id);
            let offered = companies
                .iter()
                .find(|company| company.id == company_id)
                .map(|company| company.name.clone())
                .unwrap_or_else(|| "another company".to_owned());
            if allowed && accept_offered && !decision.blocked {
                decision.issues.push(issue(
                    "warning",
                    "offered_company",
                    format!("This will be filed in {offered} because you confirmed that destination. It is not filed under {active_name}."),
                    "Permissions are checked again when it is saved.",
                    "issuer",
                ));
            } else if allowed {
                decision.issues.push(issue(
                    "error",
                    "other_company",
                    format!("{offered} matches this document and you can access it. It was not filed under {active_name}."),
                    "Choose File in that company on this row. It is not saved by confirming this company.",
                    "issuer",
                ));
                decision.blocked = true;
            } else {
                decision.issues.push(issue(
                    "error",
                    "other_company",
                    format!("This document names {issuer_label}, which is not {active_name}. It was not filed here.", issuer_label = if !issuer_text.is_empty() { issuer_text.as_str() } else { recipient_text.as_str() }),
                    "It was not offered as a destination because you do not have access to that company.",
                    "issuer",
                ));
                decision.blocked = true;
            }
        }
    }
    if !decision.blocked {
        apply_vertical(
            pool,
            &memberships,
            &fields,
            payload,
            decision.company_id.unwrap_or(scope.company_id),
            session_vertical,
            decision.company_id == Some(scope.company_id),
            &mut decision,
        )
        .await?;
    }
    let _ = (issuer_company, recipient_company);
    Ok(decision)
}

async fn apply_vertical(
    pool: &PgPool,
    memberships: &[Membership],
    fields: &Map<String, Value>,
    payload: &Value,
    company_id: Uuid,
    session_vertical: Option<Uuid>,
    same_company: bool,
    decision: &mut Decision,
) -> Result<(), ImportError> {
    let member = memberships
        .iter()
        .find(|item| item.company_id == company_id);
    let verticals = load_verticals(pool, company_id).await?;
    let explicit = text(fields, "vertical");
    let mut chosen: Option<Uuid> = if same_company { session_vertical } else { None };
    let mut evidence = Vec::new();
    if same_company {
        if let Some(id) = session_vertical {
            if let Some(vertical) = verticals.iter().find(|vertical| vertical.id == id) {
                evidence.push(format!("Selected vertical {}.", vertical.name));
            }
        }
    }
    if !explicit.is_empty() {
        match verticals.iter().find(|vertical| {
            vertical.code.eq_ignore_ascii_case(&explicit)
                || vertical.name.eq_ignore_ascii_case(&explicit)
        }) {
            Some(vertical)
                if member.is_some_and(|item| {
                    item.all_verticals || item.verticals.contains(&vertical.id)
                }) =>
            {
                if chosen.is_some() && chosen != Some(vertical.id) {
                    decision.issues.push(issue(
                        "review",
                        "vertical_conflict",
                        format!("The selected vertical and the vertical named on the file ({}) are different.", vertical.name),
                        "The file's vertical is shown before saving. Confirm it only if that is the destination.",
                        "vertical",
                    ));
                }
                chosen = Some(vertical.id);
                evidence.push(format!("The file names {}.", vertical.name));
            }
            Some(vertical) => {
                decision.issues.push(issue(
                    "error",
                    "vertical_unavailable",
                    format!("{} is not a vertical you can use.", vertical.name),
                    "It was not saved in that vertical.",
                    "vertical",
                ));
                decision.blocked = true;
            }
            None => {
                decision.issues.push(issue(
                    "error",
                    "vertical",
                    format!("{explicit} is not an active vertical in this company."),
                    "Use the vertical code or name from the company.",
                    "vertical",
                ));
                decision.blocked = true;
            }
        }
    }
    let activity_names = activity_names(fields, payload);
    let activities = load_activities(pool, company_id).await?;
    let mut linked = Vec::new();
    for name in &activity_names {
        if let Some(activity) = activities.iter().find(|activity| {
            activity.name.eq_ignore_ascii_case(name) || activity.code.eq_ignore_ascii_case(name)
        }) {
            if let Some(vertical_id) = activity.linked_vertical {
                if let Some(vertical) = verticals.iter().find(|vertical| vertical.id == vertical_id)
                {
                    linked.push((activity.name.clone(), vertical.name.clone(), vertical.id));
                }
            }
        }
    }
    let project = text(fields, "project");
    let job_vertical = if project.is_empty() {
        None
    } else {
        let found = sqlx::query_as::<_, (Uuid, String)>(
            "SELECT jobs.vertical_id, verticals.name
             FROM jobs
             JOIN business_verticals verticals ON verticals.id = jobs.vertical_id
             WHERE jobs.company_id = $1 AND jobs.vertical_id IS NOT NULL
               AND (lower(jobs.code) = lower($2) OR lower(jobs.name) = lower($2))
             LIMIT 1",
        )
        .bind(company_id)
        .bind(&project)
        .fetch_optional(pool)
        .await
        .map_err(|_| database())?;
        found
    };
    let mut names = Vec::new();
    if let Some(id) = chosen {
        if let Some(vertical) = verticals.iter().find(|vertical| vertical.id == id) {
            names.push(vertical.name.clone());
        }
    }
    for (_, vertical_name, _) in &linked {
        if !names
            .iter()
            .any(|name| name.eq_ignore_ascii_case(vertical_name))
        {
            names.push(vertical_name.clone());
        }
    }
    if let Some((_, ref job_name)) = job_vertical {
        if !names.iter().any(|name| name.eq_ignore_ascii_case(job_name)) {
            names.push(job_name.clone());
        }
    }
    if names.len() > 1 {
        decision.issues.push(issue(
            "review",
            "vertical_conflict",
            format!(
                "The selected vertical, the activity, and the project do not agree: {}. The document was not given a vertical from the supplier.",
                names.join(", ")
            ),
            "Confirm the row only if the selected destination is still right. The project is not used as the document vertical.",
            "vertical",
        ));
    }
    if !linked.is_empty() {
        let shown = linked
            .iter()
            .map(|(activity, vertical, _)| format!("{activity} is linked to {vertical}"))
            .collect::<Vec<_>>()
            .join("; ");
        evidence.push(format!(
            "{shown}. That link does not grant access and does not by itself classify the document."
        ));
    }
    if let Some((_, ref job_name)) = job_vertical {
        evidence.push(format!("Project {project} belongs to {job_name}."));
    }
    let party = if decision.party.is_empty() {
        text(fields, "party_name")
    } else {
        decision.party.clone()
    };
    if explicit.is_empty()
        && !party.is_empty()
        && decision.kind.as_deref() != Some("customer_invoices")
    {
        let shared: i64 = sqlx::query_scalar(
            "SELECT COUNT(DISTINCT bills.vertical_id)
             FROM supplier_bills bills
             JOIN organizations parties ON parties.id = bills.organization_id
             WHERE bills.company_id = $1 AND bills.vertical_id IS NOT NULL
               AND lower(parties.name) = lower($2)",
        )
        .bind(company_id)
        .bind(&party)
        .fetch_one(pool)
        .await
        .map_err(|_| database())?;
        if shared >= 2 && activity_names.is_empty() && project.is_empty() && explicit.is_empty() {
            decision.issues.push(issue(
                "review",
                "vertical_unresolved",
                format!("{party} is used by more than one vertical. The supplier was not used to choose a vertical."),
                "Name the vertical, the activity, or the project on the file.",
                "vertical",
            ));
            if !same_company {
                chosen = None;
            }
        }
    }
    decision.vertical_id = chosen;
    decision.vertical_evidence = evidence.join(" ");
    Ok(())
}

fn activity_names(fields: &Map<String, Value>, payload: &Value) -> Vec<String> {
    let mut names = Vec::new();
    let header = text(fields, "activity");
    if !header.is_empty() {
        names.push(header);
    }
    if let Some(lines) = payload.get("lines").and_then(Value::as_array) {
        for line in lines {
            let value = line
                .get("activity")
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim()
                .to_owned();
            if !value.is_empty() && !names.iter().any(|name| name.eq_ignore_ascii_case(&value)) {
                names.push(value);
            }
        }
    }
    names
}

struct ActivityRow {
    name: String,
    code: String,
    linked_vertical: Option<Uuid>,
}

async fn load_activities(pool: &PgPool, company_id: Uuid) -> Result<Vec<ActivityRow>, ImportError> {
    let rows = sqlx::query_as::<_, (String, String, Option<Uuid>)>(
        "SELECT name, code, linked_vertical_id FROM business_activities
         WHERE company_id = $1 AND archived_at IS NULL",
    )
    .bind(company_id)
    .fetch_all(pool)
    .await
    .map_err(|_| database())?;
    Ok(rows
        .into_iter()
        .map(|row| ActivityRow {
            name: row.0,
            code: row.1,
            linked_vertical: row.2,
        })
        .collect())
}

async fn load_verticals(pool: &PgPool, company_id: Uuid) -> Result<Vec<VerticalRow>, ImportError> {
    let rows = sqlx::query_as::<_, (Uuid, String, String)>(
        "SELECT id, code, name FROM business_verticals
         WHERE company_id = $1 AND active",
    )
    .bind(company_id)
    .fetch_all(pool)
    .await
    .map_err(|_| database())?;
    Ok(rows
        .into_iter()
        .map(|row| VerticalRow {
            id: row.0,
            code: row.1,
            name: row.2,
        })
        .collect())
}

struct Membership {
    company_id: Uuid,
    all_verticals: bool,
    verticals: Vec<Uuid>,
}

async fn load_memberships(pool: &PgPool, actor: Uuid) -> Result<Vec<Membership>, ImportError> {
    let rows = sqlx::query_as::<_, (Uuid, bool, Vec<Uuid>)>(
        "SELECT memberships.company_id, memberships.all_verticals,
                ARRAY(
                    SELECT grants.vertical_id FROM membership_verticals grants
                    WHERE grants.user_id = memberships.user_id
                      AND grants.company_id = memberships.company_id
                )
         FROM company_memberships memberships
         WHERE memberships.user_id = $1",
    )
    .bind(actor)
    .fetch_all(pool)
    .await
    .map_err(|_| database())?;
    Ok(rows
        .into_iter()
        .map(|row| Membership {
            company_id: row.0,
            all_verticals: row.1,
            verticals: row.2,
        })
        .collect())
}

async fn load_identities(pool: &PgPool) -> Result<Vec<Identity>, ImportError> {
    let companies = sqlx::query_as::<_, (Uuid, String, String, String)>(
        "SELECT companies.id, companies.name,
                COALESCE(settings.legal_name, ''),
                COALESCE(settings.tax_identifier, '')
         FROM companies
         LEFT JOIN accounting_settings settings ON settings.company_id = companies.id",
    )
    .fetch_all(pool)
    .await
    .map_err(|_| database())?;
    let registrations = sqlx::query_as::<_, (Uuid, String, String)>(
        "SELECT company_id, legal_name, cr_number FROM company_registrations",
    )
    .fetch_all(pool)
    .await
    .map_err(|_| database())?;
    let mut identities = Vec::new();
    for (id, name, legal_name, tax) in companies {
        let mut labels = vec![norm(&name)];
        if !legal_name.trim().is_empty() {
            labels.push(norm(&legal_name));
        }
        if !tax.trim().is_empty() {
            labels.push(digits(&tax));
        }
        for (company_id, registered_name, cr_number) in &registrations {
            if *company_id == id {
                if !registered_name.trim().is_empty() {
                    labels.push(norm(registered_name));
                }
                if !cr_number.trim().is_empty() {
                    labels.push(digits(cr_number));
                }
            }
        }
        labels.retain(|label| label.len() >= 4);
        labels.sort();
        labels.dedup();
        identities.push(Identity { id, name, labels });
    }
    Ok(identities)
}

fn find_company<'a>(companies: &'a [Identity], text: &str) -> Option<&'a Identity> {
    let normalized = norm(text);
    let numeric = digits(text);
    if normalized.len() < 4 && numeric.len() < 4 {
        return None;
    }
    companies.iter().find(|company| {
        company.labels.iter().any(|label| {
            (!normalized.is_empty() && label == &normalized)
                || (numeric.len() >= 4 && label == &numeric)
        })
    })
}

fn text(fields: &Map<String, Value>, key: &str) -> String {
    fields
        .get(key)
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim()
        .to_owned()
}

fn norm(value: &str) -> String {
    let mut out = String::new();
    let mut spaced = false;
    for character in value.chars() {
        if character.is_alphanumeric() {
            for lower in character.to_lowercase() {
                out.push(lower);
            }
            spaced = false;
        } else if !spaced && !out.is_empty() {
            out.push(' ');
            spaced = true;
        }
    }
    out.trim().to_owned()
}

fn digits(value: &str) -> String {
    value
        .chars()
        .filter(|character| character.is_ascii_digit())
        .collect()
}

fn module_label(import_type: &str) -> &'static str {
    match import_type {
        "customer_invoices" => "sales invoices",
        "supplier_bills" => "supplier bills",
        "expenses" => "expenses",
        "detected_documents" => "auto-detect",
        _ => "this import",
    }
}

fn recipient_clause(recipient: &str) -> String {
    if recipient.is_empty() {
        String::new()
    } else {
        format!(" to {recipient}")
    }
}

fn non_trading_heading(value: &str) -> bool {
    if value.is_empty() {
        return false;
    }
    matches!(
        value,
        "quotation"
            | "quote"
            | "proforma"
            | "proforma invoice"
            | "pro-forma"
            | "pro forma"
            | "statement"
            | "supplier statement"
            | "curriculum vitae"
            | "resume"
            | "cv"
    )
}

fn issue(
    severity: &'static str,
    code: &'static str,
    message: impl Into<String>,
    suggestion: impl Into<String>,
    field: &'static str,
) -> FilingIssue {
    FilingIssue {
        severity,
        code,
        message: message.into(),
        suggestion: suggestion.into(),
        field,
    }
}

fn database() -> ImportError {
    ImportError::new(503, "database_unavailable", "The database is unavailable.")
}

pub fn calculated_from(decision: &Decision) -> Value {
    json!({
        "destination": decision.kind,
        "destination_company_id": decision.company_id,
        "destination_company_name": decision.company_name,
        "party": decision.party,
        "filing_vertical": decision.vertical_id,
        "vertical_evidence": decision.vertical_evidence,
        "blocked": decision.blocked
    })
}
