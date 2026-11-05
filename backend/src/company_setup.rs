use std::str::FromStr;

use rust_decimal::Decimal;
use sqlx::PgPool;
use uuid::Uuid;

use crate::ledger::{self, LedgerError};
use crate::money::{self, format_bhd};

const CONTROL_ROLES: &[&str] = &[
    "accounts_receivable",
    "accounts_payable",
    "opening_balance_equity",
    "sales_revenue",
    "vat_output",
    "vat_input",
    "default_cash",
    "default_bank",
    "employee_reimbursements",
    "transfer_clearing",
    "bank_charges",
    "bank_interest",
];

const DOCUMENT_KINDS: &[&str] = &[
    "quotation",
    "invoice",
    "customer_credit",
    "customer_charge",
    "customer_refund",
    "receipt",
    "bill",
    "supplier_credit",
    "supplier_charge",
    "supplier_refund",
    "payment",
    "expense",
    "receivable_opening",
    "payable_opening",
];

#[derive(Debug, Clone)]
pub struct Profile {
    pub legal_name: String,
    pub address: String,
    pub tax_identifier: String,
    pub phone: String,
    pub email: String,
}

#[derive(Debug, Clone)]
pub struct ControlAccount {
    pub role: String,
    pub account_id: Uuid,
    pub code: String,
    pub name: String,
}

#[derive(Debug, Clone)]
pub struct DocumentSequence {
    pub document_kind: String,
    pub prefix: String,
    pub next_number: i64,
}

#[derive(Debug, Clone)]
pub struct Organization {
    pub id: Uuid,
    pub name: String,
    pub is_customer: bool,
    pub is_supplier: bool,
    pub billing_address: String,
    pub tax_identifier: String,
    pub phone: String,
    pub email: String,
    pub active: bool,
}

#[derive(Debug, Clone)]
pub struct Contact {
    pub id: Uuid,
    pub organization_id: Uuid,
    pub name: String,
    pub email: String,
    pub phone: String,
    pub job_title: String,
}

pub async fn profile(pool: &PgPool, company_id: Uuid) -> Result<Profile, LedgerError> {
    let row = sqlx::query_as::<_, (String, String, String, String, String)>(
        "SELECT legal_name, address, tax_identifier, phone, email
         FROM accounting_settings
         WHERE company_id = $1",
    )
    .bind(company_id)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?;
    row.map(
        |(legal_name, address, tax_identifier, phone, email)| Profile {
            legal_name,
            address,
            tax_identifier,
            phone,
            email,
        },
    )
    .ok_or(LedgerError::Validation(
        "settings_required",
        "Configure BHD settings before saving company document details.",
    ))
}

pub struct ProfileDraft<'a> {
    pub legal_name: &'a str,
    pub address: &'a str,
    pub tax_identifier: &'a str,
    pub phone: &'a str,
    pub email: &'a str,
}

pub async fn save_profile(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    draft: ProfileDraft<'_>,
) -> Result<Profile, LedgerError> {
    let legal_name = limited(draft.legal_name, 160, "legal_name")?;
    let address = limited(draft.address, 400, "address")?;
    let tax_identifier = limited(draft.tax_identifier, 40, "tax_identifier")?;
    let phone = limited(draft.phone, 40, "phone")?;
    let email = limited(draft.email, 120, "email")?;
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    let updated = sqlx::query(
        "UPDATE accounting_settings
         SET legal_name = $2, address = $3, tax_identifier = $4, phone = $5, email = $6
         WHERE company_id = $1",
    )
    .bind(company_id)
    .bind(&legal_name)
    .bind(&address)
    .bind(&tax_identifier)
    .bind(&phone)
    .bind(&email)
    .execute(&mut *tx)
    .await
    .map_err(ledger::database)?;
    if updated.rows_affected() == 0 {
        return Err(LedgerError::Validation(
            "settings_required",
            "Configure BHD settings before saving company document details.",
        ));
    }
    audit(
        &mut tx,
        "accounting_profile_saved",
        actor,
        company_id,
        "document details saved",
    )
    .await?;
    tx.commit().await.map_err(ledger::database)?;
    Ok(Profile {
        legal_name,
        address,
        tax_identifier,
        phone,
        email,
    })
}

pub async fn control_accounts(
    pool: &PgPool,
    company_id: Uuid,
) -> Result<Vec<ControlAccount>, LedgerError> {
    let rows = sqlx::query_as::<_, (String, Uuid, String, String)>(
        "SELECT c.role, c.account_id, a.code, a.name
         FROM control_accounts c
         INNER JOIN accounting_accounts a ON a.id = c.account_id
         WHERE c.company_id = $1
         ORDER BY c.role",
    )
    .bind(company_id)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    Ok(rows
        .into_iter()
        .map(|(role, account_id, code, name)| ControlAccount {
            role,
            account_id,
            code,
            name,
        })
        .collect())
}

pub async fn set_control_account(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    role: &str,
    account_id: Uuid,
) -> Result<ControlAccount, LedgerError> {
    if !CONTROL_ROLES.contains(&role) {
        return Err(LedgerError::Validation(
            "control_role",
            "Choose a supported control-account role.",
        ));
    }
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    sqlx::query(
        "INSERT INTO control_accounts (company_id, role, account_id)
         VALUES ($1, $2, $3)
         ON CONFLICT (company_id, role) DO UPDATE SET account_id = EXCLUDED.account_id",
    )
    .bind(company_id)
    .bind(role)
    .bind(account_id)
    .execute(&mut *tx)
    .await
    .map_err(ledger::database)?;
    let row = sqlx::query_as::<_, (String, Uuid, String, String)>(
        "SELECT c.role, c.account_id, a.code, a.name
         FROM control_accounts c
         INNER JOIN accounting_accounts a ON a.id = c.account_id
         WHERE c.company_id = $1 AND c.role = $2",
    )
    .bind(company_id)
    .bind(role)
    .fetch_one(&mut *tx)
    .await
    .map_err(ledger::database)?;
    audit(&mut tx, "control_account_saved", actor, company_id, role).await?;
    tx.commit().await.map_err(ledger::database)?;
    Ok(ControlAccount {
        role: row.0,
        account_id: row.1,
        code: row.2,
        name: row.3,
    })
}

pub async fn sequences(
    pool: &PgPool,
    company_id: Uuid,
) -> Result<Vec<DocumentSequence>, LedgerError> {
    let rows = sqlx::query_as::<_, (String, String, i64)>(
        "SELECT document_kind, prefix, next_number
         FROM document_sequences
         WHERE company_id = $1
         ORDER BY document_kind",
    )
    .bind(company_id)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    Ok(rows
        .into_iter()
        .map(|(document_kind, prefix, next_number)| DocumentSequence {
            document_kind,
            prefix,
            next_number,
        })
        .collect())
}

pub async fn save_sequence(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    session: &[u8],
    document_kind: &str,
    prefix: &str,
    next_number: i64,
) -> Result<DocumentSequence, LedgerError> {
    if !DOCUMENT_KINDS.contains(&document_kind) {
        return Err(LedgerError::Validation(
            "document_kind",
            "Choose a supported document type.",
        ));
    }
    let prefix = prefix.trim();
    if prefix.is_empty() || prefix.chars().count() > 12 || prefix.chars().any(char::is_whitespace) {
        return Err(LedgerError::Validation(
            "document_prefix",
            "A document prefix is 1-12 characters without spaces.",
        ));
    }
    if next_number < 1 {
        return Err(LedgerError::Validation(
            "document_number",
            "The next document number must be at least 1.",
        ));
    }
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    let current = sqlx::query_as::<_, (i64,)>(
        "SELECT next_number FROM document_sequences
         WHERE company_id = $1 AND document_kind = $2
         FOR UPDATE",
    )
    .bind(company_id)
    .bind(document_kind)
    .fetch_optional(&mut *tx)
    .await
    .map_err(ledger::database)?;
    if let Some((current_number,)) = current
        && next_number < current_number
    {
        return Err(LedgerError::Conflict(
            "document_number_used",
            "The next document number cannot move backward.",
        ));
    }
    sqlx::query("SELECT sync_legacy_document_sequence_as_session($1, $2, $3, $4, $5)")
        .bind(company_id)
        .bind(session)
        .bind(document_kind)
        .bind(prefix)
        .bind(next_number)
        .execute(&mut *tx)
        .await
        .map_err(ledger::database)?;
    audit(
        &mut tx,
        "document_sequence_saved",
        actor,
        company_id,
        document_kind,
    )
    .await?;
    tx.commit().await.map_err(ledger::database)?;
    Ok(DocumentSequence {
        document_kind: document_kind.to_owned(),
        prefix: prefix.to_owned(),
        next_number,
    })
}

pub struct OpeningDraft<'a> {
    pub account_id: Uuid,
    pub accounting_date: &'a str,
    pub debit: &'a str,
    pub credit: &'a str,
    pub idempotency_key: &'a str,
    pub vertical_id: Option<Uuid>,
}

pub async fn post_opening_balance(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    draft: OpeningDraft<'_>,
) -> Result<Uuid, LedgerError> {
    let accounting_date = ledger::parse_date(draft.accounting_date)?;
    let debit = canonical_amount(draft.debit)?;
    let credit = canonical_amount(draft.credit)?;
    let debit_value = Decimal::from_str(&debit).map_err(|_| LedgerError::Unavailable)?;
    let credit_value = Decimal::from_str(&credit).map_err(|_| LedgerError::Unavailable)?;
    let one_side = (debit_value.is_zero() && credit_value.is_sign_positive())
        || (credit_value.is_zero() && debit_value.is_sign_positive());
    if !one_side {
        return Err(LedgerError::Validation(
            "opening_one_side",
            "An opening balance needs an amount on one side only.",
        ));
    }
    sqlx::query_scalar(
        "SELECT journal_id FROM post_opening_balance_in_vertical_as_session($1, $2, $3, $4::date, $5::numeric, $6::numeric, $7, $8)",
    )
    .bind(company_id)
    .bind(actor)
    .bind(draft.account_id)
    .bind(accounting_date)
    .bind(debit)
    .bind(credit)
    .bind(draft.idempotency_key)
    .bind(draft.vertical_id)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)
}

pub async fn organizations(
    pool: &PgPool,
    company_id: Uuid,
) -> Result<Vec<Organization>, LedgerError> {
    let rows = sqlx::query_as::<_, (Uuid, String, bool, bool, String, String, String, String, bool)>(
        "SELECT id, name, is_customer, is_supplier, billing_address, tax_identifier, phone, email, active
         FROM organizations
         WHERE company_id = $1
         ORDER BY lower(name), id",
    )
    .bind(company_id)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    Ok(rows.into_iter().map(organization_from_row).collect())
}

pub async fn create_organization(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    session: &[u8],
    input: OrganizationInput<'_>,
) -> Result<(Organization, Option<String>), LedgerError> {
    let chosen = input.group_context
        || input.vertical_id.is_some()
        || input
            .vertical_code
            .as_deref()
            .is_some_and(|code| !code.trim().is_empty());
    let (vertical_id, group_context) = if chosen {
        crate::numbering::apply_company(
            pool,
            company_id,
            session,
            input.group_context,
            input.vertical_id,
            input.vertical_code.as_deref(),
        )
        .await?
    } else {
        (None, false)
    };
    if group_context || vertical_id.is_some() {
        crate::numbering::ensure_series_if_absent(
            pool,
            company_id,
            session,
            vertical_id,
            group_context,
            &["PTY"],
        )
        .await?;
    }
    let prepared = prepare_organization(input)?;
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    let row = sqlx::query_as::<_, (Uuid, String, bool, bool, String, String, String, String, bool)>(
        "INSERT INTO organizations
            (company_id, name, is_customer, is_supplier, billing_address, tax_identifier, phone, email)
         VALUES ($1, $2, $3, $4, $5, $6, $7, $8)
         RETURNING id, name, is_customer, is_supplier, billing_address, tax_identifier, phone, email, active",
    )
    .bind(company_id)
    .bind(&prepared.name)
    .bind(prepared.is_customer)
    .bind(prepared.is_supplier)
    .bind(&prepared.billing_address)
    .bind(&prepared.tax_identifier)
    .bind(&prepared.phone)
    .bind(&prepared.email)
    .fetch_one(&mut *tx)
    .await
    .map_err(ledger::database)?;
    audit(
        &mut tx,
        "organization_created",
        actor,
        company_id,
        &prepared.name,
    )
    .await?;
    let reference = if group_context || vertical_id.is_some() {
        Some(
            sqlx::query_scalar::<_, String>(
                "SELECT allocate_party_reference_as_session($1, $2, $3, $4, $5)",
            )
            .bind(company_id)
            .bind(session)
            .bind(row.0)
            .bind(vertical_id)
            .bind(group_context)
            .fetch_one(&mut *tx)
            .await
            .map_err(ledger::database)?,
        )
    } else {
        None
    };
    tx.commit().await.map_err(ledger::database)?;
    Ok((organization_from_row(row), reference))
}

pub async fn update_organization(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    organization_id: Uuid,
    input: OrganizationInput<'_>,
    active: bool,
) -> Result<Organization, LedgerError> {
    let prepared = prepare_organization(input)?;
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    let row = sqlx::query_as::<_, (Uuid, String, bool, bool, String, String, String, String, bool)>(
        "UPDATE organizations
         SET name = $3, is_customer = $4, is_supplier = $5, billing_address = $6,
             tax_identifier = $7, phone = $8, email = $9, active = $10
         WHERE id = $1 AND company_id = $2
         RETURNING id, name, is_customer, is_supplier, billing_address, tax_identifier, phone, email, active",
    )
    .bind(organization_id)
    .bind(company_id)
    .bind(&prepared.name)
    .bind(prepared.is_customer)
    .bind(prepared.is_supplier)
    .bind(&prepared.billing_address)
    .bind(&prepared.tax_identifier)
    .bind(&prepared.phone)
    .bind(&prepared.email)
    .bind(active)
    .fetch_optional(&mut *tx)
    .await
    .map_err(ledger::database)?;
    let Some(row) = row else {
        return Err(LedgerError::NotFound);
    };
    audit(
        &mut tx,
        "organization_updated",
        actor,
        company_id,
        &prepared.name,
    )
    .await?;
    tx.commit().await.map_err(ledger::database)?;
    Ok(organization_from_row(row))
}

pub async fn contacts(
    pool: &PgPool,
    company_id: Uuid,
    organization_id: Uuid,
) -> Result<Vec<Contact>, LedgerError> {
    let rows = sqlx::query_as::<_, (Uuid, Uuid, String, String, String, String)>(
        "SELECT c.id, c.organization_id, c.name, c.email, c.phone, c.job_title
         FROM organization_contacts c
         INNER JOIN organizations o ON o.id = c.organization_id
         WHERE o.company_id = $1 AND c.organization_id = $2
         ORDER BY lower(c.name), c.id",
    )
    .bind(company_id)
    .bind(organization_id)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    if rows.is_empty() {
        let exists = sqlx::query_scalar::<_, i64>(
            "SELECT COUNT(*)::bigint FROM organizations WHERE id = $1 AND company_id = $2",
        )
        .bind(organization_id)
        .bind(company_id)
        .fetch_one(pool)
        .await
        .map_err(ledger::database)?;
        if exists != 1 {
            return Err(LedgerError::NotFound);
        }
    }
    Ok(rows.into_iter().map(contact_from_row).collect())
}

pub struct ContactDraft<'a> {
    pub name: &'a str,
    pub email: &'a str,
    pub phone: &'a str,
    pub job_title: &'a str,
    pub vertical_id: Option<Uuid>,
    pub group_context: bool,
}

pub async fn create_contact(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    session: &[u8],
    organization_id: Uuid,
    draft: ContactDraft<'_>,
) -> Result<(Contact, Option<String>), LedgerError> {
    let name = required(draft.name, 120, "contact_name")?;
    let email = limited(draft.email, 120, "email")?;
    let phone = limited(draft.phone, 40, "phone")?;
    let job_title = limited(draft.job_title, 80, "job_title")?;
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    let owned = sqlx::query_scalar::<_, i64>(
        "SELECT COUNT(*)::bigint FROM organizations WHERE id = $1 AND company_id = $2",
    )
    .bind(organization_id)
    .bind(company_id)
    .fetch_one(&mut *tx)
    .await
    .map_err(ledger::database)?;
    if owned != 1 {
        return Err(LedgerError::NotFound);
    }
    let row = sqlx::query_as::<_, (Uuid, Uuid, String, String, String, String)>(
        "INSERT INTO organization_contacts (organization_id, name, email, phone, job_title)
         VALUES ($1, $2, $3, $4, $5)
         RETURNING id, organization_id, name, email, phone, job_title",
    )
    .bind(organization_id)
    .bind(&name)
    .bind(&email)
    .bind(&phone)
    .bind(&job_title)
    .fetch_one(&mut *tx)
    .await
    .map_err(ledger::database)?;
    audit(&mut tx, "contact_created", actor, company_id, &name).await?;
    let reference = if draft.group_context || draft.vertical_id.is_some() {
        Some(
            sqlx::query_scalar::<_, String>(
                "SELECT allocate_contact_reference_as_session($1, $2, $3, $4, $5)",
            )
            .bind(company_id)
            .bind(session)
            .bind(row.0)
            .bind(draft.vertical_id)
            .bind(draft.group_context)
            .fetch_one(&mut *tx)
            .await
            .map_err(ledger::database)?,
        )
    } else {
        None
    };
    tx.commit().await.map_err(ledger::database)?;
    Ok((contact_from_row(row), reference))
}

pub struct OrganizationInput<'a> {
    pub name: &'a str,
    pub is_customer: bool,
    pub is_supplier: bool,
    pub billing_address: &'a str,
    pub tax_identifier: &'a str,
    pub phone: &'a str,
    pub email: &'a str,
    pub vertical_id: Option<Uuid>,
    pub group_context: bool,
    pub vertical_code: Option<String>,
}

struct PreparedOrganization {
    name: String,
    is_customer: bool,
    is_supplier: bool,
    billing_address: String,
    tax_identifier: String,
    phone: String,
    email: String,
}

fn prepare_organization(input: OrganizationInput<'_>) -> Result<PreparedOrganization, LedgerError> {
    if !input.is_customer && !input.is_supplier {
        return Err(LedgerError::Validation(
            "party_role",
            "A party must be a customer, a supplier, or both.",
        ));
    }
    Ok(PreparedOrganization {
        name: required(input.name, 160, "party_name")?,
        is_customer: input.is_customer,
        is_supplier: input.is_supplier,
        billing_address: limited(input.billing_address, 400, "address")?,
        tax_identifier: limited(input.tax_identifier, 40, "tax_identifier")?,
        phone: limited(input.phone, 40, "phone")?,
        email: limited(input.email, 120, "email")?,
    })
}

fn organization_from_row(
    row: (
        Uuid,
        String,
        bool,
        bool,
        String,
        String,
        String,
        String,
        bool,
    ),
) -> Organization {
    Organization {
        id: row.0,
        name: row.1,
        is_customer: row.2,
        is_supplier: row.3,
        billing_address: row.4,
        tax_identifier: row.5,
        phone: row.6,
        email: row.7,
        active: row.8,
    }
}

fn contact_from_row(row: (Uuid, Uuid, String, String, String, String)) -> Contact {
    Contact {
        id: row.0,
        organization_id: row.1,
        name: row.2,
        email: row.3,
        phone: row.4,
        job_title: row.5,
    }
}

fn canonical_amount(input: &str) -> Result<String, LedgerError> {
    money::parse_amount(input)
        .map(format_bhd)
        .map_err(|error| match error {
            money::AmountError::Scale => LedgerError::Validation(
                "amount_scale",
                "BHD amounts cannot use more than three decimal places.",
            ),
            money::AmountError::Range => LedgerError::Validation(
                "amount_range",
                "The amount is outside the supported range.",
            ),
            money::AmountError::Invalid => LedgerError::Validation(
                "amount_invalid",
                "Enter a non-negative decimal amount such as 100.000.",
            ),
        })
}

fn required(input: &str, max: usize, code: &'static str) -> Result<String, LedgerError> {
    let value = input.trim();
    if value.is_empty() || value.chars().count() > max {
        return Err(LedgerError::Validation(
            code,
            "A text field is missing or too long.",
        ));
    }
    Ok(value.to_owned())
}

fn limited(input: &str, max: usize, code: &'static str) -> Result<String, LedgerError> {
    let value = input.trim();
    if value.chars().count() > max {
        return Err(LedgerError::Validation(
            code,
            "A text field is missing or too long.",
        ));
    }
    Ok(value.to_owned())
}

async fn audit(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    event_type: &str,
    actor: Uuid,
    company_id: Uuid,
    detail: &str,
) -> Result<(), LedgerError> {
    let detail = if detail.chars().count() > 200 {
        "record saved"
    } else {
        detail
    };
    sqlx::query(
        "INSERT INTO security_audit_events
            (event_type, outcome, actor_user_id, company_id, detail)
         VALUES ($1, 'success', $2, $3, $4)",
    )
    .bind(event_type)
    .bind(actor)
    .bind(company_id)
    .bind(detail)
    .execute(&mut **tx)
    .await
    .map_err(ledger::database)?;
    Ok(())
}
