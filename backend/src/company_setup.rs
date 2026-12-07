use std::str::FromStr;

use rust_decimal::Decimal;
use serde::Serialize;
use sha2::{Digest, Sha256};
use sqlx::PgPool;
use uuid::Uuid;

use crate::access::Scope;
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
pub struct PartyAddress {
    pub building: String,
    pub street: String,
    pub block: String,
    pub city: String,
    pub country: String,
    pub postal_code: String,
}

#[derive(Debug, Clone)]
pub struct AddressDraft {
    pub building: String,
    pub street: String,
    pub block: String,
    pub city: String,
    pub country: String,
    pub postal_code: String,
}

impl AddressDraft {
    fn blank() -> Self {
        Self {
            building: String::new(),
            street: String::new(),
            block: String::new(),
            city: String::new(),
            country: String::new(),
            postal_code: String::new(),
        }
    }
}

#[derive(Debug, Clone)]
pub struct Organization {
    pub id: Uuid,
    pub name: String,
    pub is_customer: bool,
    pub is_supplier: bool,
    pub billing_address: String,
    pub billing: PartyAddress,
    pub shipping_same_as_billing: bool,
    pub shipping: PartyAddress,
    pub tax_identifier: String,
    pub phone: String,
    pub email: String,
    pub website: String,
    pub social_media: String,
    pub active: bool,
    pub archived: bool,
    pub credit_limit: Option<String>,
}

#[derive(Debug, Clone, sqlx::FromRow)]
struct OrganizationRow {
    id: Uuid,
    name: String,
    is_customer: bool,
    is_supplier: bool,
    billing_address: String,
    tax_identifier: String,
    phone: String,
    email: String,
    website: String,
    social_media: String,
    active: bool,
    billing_building: String,
    billing_street: String,
    billing_block: String,
    billing_city: String,
    billing_country: String,
    billing_postal_code: String,
    shipping_same_as_billing: bool,
    shipping_building: String,
    shipping_street: String,
    shipping_block: String,
    shipping_city: String,
    shipping_country: String,
    shipping_postal_code: String,
    credit_limit: Option<String>,
    archived: bool,
}

macro_rules! organization_columns {
    () => {
        "id, name, is_customer, is_supplier, billing_address, tax_identifier, phone, email, website, social_media, active, billing_building, billing_street, billing_block, billing_city, billing_country, billing_postal_code, shipping_same_as_billing, shipping_building, shipping_street, shipping_block, shipping_city, shipping_country, shipping_postal_code, credit_limit::text, (archived_at IS NOT NULL) AS archived"
    };
}

macro_rules! organization_match {
    () => {
        "
           AND (
                $2::text IS NULL
                OR o.name ILIKE $2 ESCAPE '\\'
                OR o.email ILIKE $2 ESCAPE '\\'
                OR o.phone ILIKE $2 ESCAPE '\\'
                OR o.tax_identifier ILIKE $2 ESCAPE '\\'
                OR EXISTS (
                    SELECT 1 FROM party_references r
                    WHERE r.organization_id = o.id
                      AND r.company_id = o.company_id
                      AND (
                        r.reference_text ILIKE $2 ESCAPE '\\'
                        OR (
                          btrim($2::text, '%') ~ '^[0-9]{1,18}$'
                          AND btrim($2::text, '%')::numeric <= 9223372036854775807
                          AND r.series_number = btrim($2::text, '%')::bigint
                        )
                      )
                )
           )
           AND (
                (NOT $3 AND NOT $4 AND NOT $5)
                OR ($3 AND o.is_customer)
                OR ($4 AND o.is_supplier)
                OR ($5 AND o.is_customer AND o.is_supplier)
           )
           AND (
                ($6::text = 'archived' AND o.archived_at IS NOT NULL)
                OR ($6::text IS DISTINCT FROM 'archived' AND o.archived_at IS NULL)
           )"
    };
}

const SEARCH_ORGANIZATIONS: &str = concat!(
    "SELECT ",
    organization_columns!(),
    " FROM organizations o
         WHERE o.company_id = $1",
    organization_match!(),
    "
           AND (
                $7::text IS NULL
                OR (lower(o.name), o.id) > ($7, $8::uuid)
           )
         ORDER BY lower(o.name), o.id
         LIMIT $9"
);

const COUNT_ORGANIZATIONS: &str = concat!(
    "SELECT COUNT(*)::bigint FROM organizations o WHERE o.company_id = $1",
    organization_match!()
);

const GET_ORGANIZATION: &str = concat!(
    "SELECT ",
    organization_columns!(),
    " FROM organizations WHERE id = $1 AND company_id = $2"
);

const LOCK_ORGANIZATION: &str = concat!(
    "SELECT ",
    organization_columns!(),
    " FROM organizations WHERE id = $1 AND company_id = $2 FOR UPDATE"
);

const INSERT_ORGANIZATION: &str = concat!(
    "INSERT INTO organizations
        (company_id, name, is_customer, is_supplier, billing_address, tax_identifier, phone, email,
         website, social_media,
         billing_building, billing_street, billing_block, billing_city, billing_country, billing_postal_code,
         shipping_same_as_billing, shipping_building, shipping_street, shipping_block, shipping_city,
         shipping_country, shipping_postal_code, credit_limit)
     VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14, $15, $16, $17, $18, $19, $20, $21, $22, $23, $24::numeric)
     RETURNING ",
    organization_columns!()
);

const DEACTIVATE_ORGANIZATION: &str = concat!(
    "UPDATE organizations SET active = false WHERE id = $1 AND company_id = $2 RETURNING ",
    organization_columns!()
);

const UPDATE_ORGANIZATION: &str = concat!(
    "UPDATE organizations
     SET name = $3, is_customer = $4, is_supplier = $5, billing_address = $6,
         tax_identifier = $7, phone = $8, email = $9, website = $10, social_media = $11, active = $12,
         billing_building = $13, billing_street = $14, billing_block = $15,
         billing_city = $16, billing_country = $17, billing_postal_code = $18,
         shipping_same_as_billing = $19, shipping_building = $20, shipping_street = $21,
         shipping_block = $22, shipping_city = $23, shipping_country = $24,
         shipping_postal_code = $25, credit_limit = $26::numeric
     WHERE id = $1 AND company_id = $2
     RETURNING ",
    organization_columns!()
);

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

pub struct OrganizationQuery<'a> {
    pub query: Option<&'a str>,
    pub role: Option<&'a str>,
    pub cursor: Option<&'a str>,
    pub limit: Option<i64>,
    pub archived: bool,
}

pub struct OrganizationPage {
    pub organizations: Vec<Organization>,
    pub next_cursor: Option<String>,
    pub total: i64,
}

pub async fn search_organizations(
    pool: &PgPool,
    company_id: Uuid,
    query: OrganizationQuery<'_>,
) -> Result<OrganizationPage, LedgerError> {
    let pattern = match query.query.map(str::trim).filter(|value| !value.is_empty()) {
        Some(value) if value.chars().count() > 80 => {
            return Err(LedgerError::Validation("search", "Enter a shorter search."));
        }
        Some(value) => Some(like_pattern(value)),
        None => None,
    };
    let (customers, suppliers, both) = party_role_filter(query.role)?;
    let (cursor_name, cursor_id) = match query.cursor {
        Some(cursor) => {
            let (name, id) = decode_cursor(cursor)?;
            (Some(name), Some(id))
        }
        None => (None, None),
    };
    let limit = query.limit.map(|value| value.clamp(1, 100));
    let fetch_limit = limit.map(|value| value + 1);
    let archive_filter = if query.archived { "archived" } else { "active" };
    let total: i64 = sqlx::query_scalar(COUNT_ORGANIZATIONS)
        .bind(company_id)
        .bind(&pattern)
        .bind(customers)
        .bind(suppliers)
        .bind(both)
        .bind(archive_filter)
        .fetch_one(pool)
        .await
        .map_err(ledger::database)?;
    let mut rows = sqlx::query_as::<_, OrganizationRow>(SEARCH_ORGANIZATIONS)
        .bind(company_id)
        .bind(pattern)
        .bind(customers)
        .bind(suppliers)
        .bind(both)
        .bind(archive_filter)
        .bind(cursor_name)
        .bind(cursor_id)
        .bind(fetch_limit)
        .fetch_all(pool)
        .await
        .map_err(ledger::database)?;
    let next_cursor = limit.and_then(|limit| {
        if rows.len() > limit as usize {
            rows.pop();
            rows.last().map(|row| encode_cursor(&row.name, row.id))
        } else {
            None
        }
    });
    Ok(OrganizationPage {
        organizations: rows.into_iter().map(organization_from_row).collect(),
        next_cursor,
        total,
    })
}

pub async fn organization(
    pool: &PgPool,
    company_id: Uuid,
    organization_id: Uuid,
) -> Result<Organization, LedgerError> {
    sqlx::query_as::<_, OrganizationRow>(GET_ORGANIZATION)
        .bind(organization_id)
        .bind(company_id)
        .fetch_optional(pool)
        .await
        .map_err(ledger::database)?
        .map(organization_from_row)
        .ok_or(LedgerError::NotFound)
}

pub enum CreateParty {
    Created {
        organization: Box<Organization>,
        party_id: String,
        notice: Option<String>,
    },
    Matches(Vec<PartyMatch>),
    Blocked(crate::contacts::OwnershipBlock),
}

pub enum PartyWriteError {
    Ledger(LedgerError),
    Blocked(crate::contacts::OwnershipBlock),
}

impl From<LedgerError> for PartyWriteError {
    fn from(error: LedgerError) -> Self {
        Self::Ledger(error)
    }
}

#[derive(Debug, Clone, Serialize)]
pub struct PartyMatch {
    pub id: Uuid,
    pub party_id: String,
    pub name: String,
    pub is_customer: bool,
    pub is_supplier: bool,
    pub phone: String,
    pub email: String,
    pub active: bool,
}

#[derive(Debug, Clone, Serialize)]
pub struct PartyDuplicate {
    pub left: PartyMatch,
    pub right: PartyMatch,
    pub reasons: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct PartyReferencePreviewRow {
    pub organization_id: Uuid,
    pub name: String,
    pub created_at: String,
    pub reference_date: String,
    pub reference_year: i32,
}

#[derive(Debug, Clone, Serialize)]
pub struct PartyReferencePreview {
    pub policy: &'static str,
    pub missing: i64,
    pub assigned: i64,
    pub rows: Vec<PartyReferencePreviewRow>,
}

pub const PARTY_BACKFILL_POLICY: &str = "A Party ID is allocated only for a party that has none. The visible ID is ZGC-ORG-{NUMBER}, numbered in creation order. The number does not include a year and does not restart. Existing reference text, names, balances, and document links stay as they are. This preview does not allocate a number.";

pub async fn create_organization(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    session: &[u8],
    scope: &Scope,
    input: OrganizationInput<'_>,
) -> Result<CreateParty, LedgerError> {
    let chosen = input.group_context
        || input.vertical_id.is_some()
        || input
            .vertical_code
            .as_deref()
            .is_some_and(|code| !code.trim().is_empty());
    let (vertical_id, _) = if chosen {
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
    // The Party ID is the workspace group series. A selected vertical is not a second counter.
    crate::numbering::ensure_series_if_absent(pool, company_id, session, None, true, &["ORG"])
        .await?;
    let idempotency_key = input.idempotency_key;
    let duplicate_confirmed = input.duplicate_confirmed;
    let owning_text = input
        .owning_registration_id
        .map(|id| id.to_string())
        .unwrap_or_default();
    let requested_registration = input.owning_registration_id;
    let requested_code = input.vertical_code.clone();
    let source_system = input.source_system;
    let external_id = input.external_id;
    let prepared = prepare_organization(input)?;
    let (billing_address, billing) = stored_billing(&prepared, None)?;
    let (shipping_same, shipping) = stored_shipping(&prepared, None)?;
    let credit_limit = stored_credit_limit(&prepared, None)?;
    if let Some(key) = idempotency_key {
        ledger::validate_key(key)?;
    }
    let permission_group = vertical_id.is_none();
    let fingerprint = party_fingerprint(
        &prepared,
        &billing_address,
        &billing,
        shipping_same,
        &shipping,
        credit_limit.as_deref(),
        duplicate_confirmed,
        &owning_text,
    );
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended('party-create:' || $1::text, 42))")
        .bind(company_id)
        .execute(&mut *tx)
        .await
        .map_err(ledger::database)?;
    if let Some(key) = idempotency_key {
        let existing = sqlx::query_scalar::<_, Option<Uuid>>(
            "SELECT reserve_party_creation_as_session($1, $2, $3, $4, $5, $6)",
        )
        .bind(company_id)
        .bind(session)
        .bind(key)
        .bind(&fingerprint)
        .bind(vertical_id)
        .bind(permission_group)
        .fetch_one(&mut *tx)
        .await
        .map_err(ledger::database)?;
        if let Some(organization_id) = existing {
            let organization = organization_in_tx(&mut tx, company_id, organization_id).await?;
            let party_id = party_id_in_tx(&mut tx, company_id, organization_id).await?;
            tx.commit().await.map_err(ledger::database)?;
            return Ok(CreateParty::Created {
                organization: Box::new(organization),
                party_id,
                notice: None,
            });
        }
    }
    let prepared_client = crate::contacts::prepare_client(
        &mut tx,
        scope,
        crate::contacts::NewClient {
            is_customer: prepared.is_customer,
            name: &prepared.name,
            phone: &prepared.phone,
            email: &prepared.email,
            tax_identifier: &prepared.tax_identifier,
            vertical_id,
            vertical_code: requested_code.as_deref(),
            owning_registration_id: requested_registration,
            source_system,
            external_id,
        },
    )
    .await?;
    let (owning_registration_id, notice) = match prepared_client {
        crate::contacts::ClientPrep::Blocked(blocked) => {
            return Ok(CreateParty::Blocked(blocked));
        }
        crate::contacts::ClientPrep::Reuse { id, notice } => {
            let organization = organization_in_tx(&mut tx, company_id, id).await?;
            let party_id = party_id_in_tx(&mut tx, company_id, id).await?;
            tx.commit().await.map_err(ledger::database)?;
            return Ok(CreateParty::Created {
                organization: Box::new(organization),
                party_id,
                notice,
            });
        }
        crate::contacts::ClientPrep::Create {
            registration_id,
            notice,
        } => (registration_id, notice),
    };
    let matches = party_matches_in_tx(
        &mut tx,
        company_id,
        &prepared.name,
        &prepared.phone,
        &prepared.email,
        &prepared.tax_identifier,
    )
    .await?;
    let mut visible_matches = Vec::new();
    for party in matches {
        if crate::contacts::visible_tx(&mut tx, scope, party.id).await? {
            visible_matches.push(party);
        }
    }
    if !visible_matches.is_empty() && !duplicate_confirmed {
        return Ok(CreateParty::Matches(visible_matches));
    }
    let ready: bool = sqlx::query_scalar(
        "SELECT EXISTS (
            SELECT 1 FROM reference_series
            WHERE workspace_id = reference_workspace($1)
              AND vertical_code = ''
              AND document_type = 'ORG'
        )",
    )
    .bind(company_id)
    .fetch_one(&mut *tx)
    .await
    .map_err(ledger::database)?;
    if !ready {
        return Err(LedgerError::Validation(
            "party_series_required",
            "The Party ID series is not initialized. A company administrator starts the group series ORG in Records. The party was not saved.",
        ));
    }
    let row = sqlx::query_as::<_, OrganizationRow>(INSERT_ORGANIZATION)
        .bind(company_id)
        .bind(&prepared.name)
        .bind(prepared.is_customer)
        .bind(prepared.is_supplier)
        .bind(&billing_address)
        .bind(&prepared.tax_identifier)
        .bind(&prepared.phone)
        .bind(&prepared.email)
        .bind(&prepared.website)
        .bind(&prepared.social_media)
        .bind(&billing.building)
        .bind(&billing.street)
        .bind(&billing.block)
        .bind(&billing.city)
        .bind(&billing.country)
        .bind(&billing.postal_code)
        .bind(shipping_same)
        .bind(&shipping.building)
        .bind(&shipping.street)
        .bind(&shipping.block)
        .bind(&shipping.city)
        .bind(&shipping.country)
        .bind(&shipping.postal_code)
        .bind(credit_limit)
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
    if duplicate_confirmed && !visible_matches.is_empty() {
        let mut detail = String::from("distinct party confirmed");
        for party in &visible_matches {
            let item = format!(" {}", party.id);
            if detail.len() + item.len() > 200 {
                break;
            }
            detail.push_str(&item);
        }
        audit(
            &mut tx,
            "party_duplicate_confirmed",
            actor,
            company_id,
            &detail,
        )
        .await?;
    }
    let party_id = sqlx::query_scalar::<_, String>(
        "SELECT allocate_party_reference_as_session($1, $2, $3, $4, $5)",
    )
    .bind(company_id)
    .bind(session)
    .bind(row.id)
    .bind(vertical_id)
    .bind(permission_group)
    .fetch_one(&mut *tx)
    .await
    .map_err(ledger::database)?;
    if let Some(key) = idempotency_key {
        sqlx::query_scalar::<_, Uuid>(
            "SELECT store_party_creation_as_session($1, $2, $3, $4, $5, $6, $7)",
        )
        .bind(company_id)
        .bind(session)
        .bind(key)
        .bind(&fingerprint)
        .bind(row.id)
        .bind(vertical_id)
        .bind(permission_group)
        .fetch_one(&mut *tx)
        .await
        .map_err(ledger::database)?;
    }
    crate::contacts::set_owning_registration(&mut tx, company_id, row.id, owning_registration_id)
        .await?;
    tx.commit().await.map_err(ledger::database)?;
    Ok(CreateParty::Created {
        organization: Box::new(organization_from_row(row)),
        party_id,
        notice,
    })
}

async fn organization_in_tx(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    organization_id: Uuid,
) -> Result<Organization, LedgerError> {
    sqlx::query_as::<_, OrganizationRow>(GET_ORGANIZATION)
        .bind(organization_id)
        .bind(company_id)
        .fetch_optional(&mut **tx)
        .await
        .map_err(ledger::database)?
        .map(organization_from_row)
        .ok_or(LedgerError::NotFound)
}

async fn party_id_in_tx(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    organization_id: Uuid,
) -> Result<String, LedgerError> {
    sqlx::query_scalar::<_, String>(
        "SELECT reference_text FROM party_references
         WHERE company_id = $1 AND organization_id = $2 AND canonical",
    )
    .bind(company_id)
    .bind(organization_id)
    .fetch_optional(&mut **tx)
    .await
    .map_err(ledger::database)?
    .ok_or(LedgerError::NotFound)
}

async fn party_matches_in_tx(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    name: &str,
    phone: &str,
    email: &str,
    tax_identifier: &str,
) -> Result<Vec<PartyMatch>, LedgerError> {
    let rows = sqlx::query_as::<_, (Uuid, String, bool, bool, String, String, bool, String)>(
        "SELECT o.id, o.name, o.is_customer, o.is_supplier, o.phone, o.email, o.active,
                COALESCE(r.reference_text, '')
         FROM organizations o
         LEFT JOIN LATERAL (
            SELECT reference_text FROM party_references
            WHERE organization_id = o.id AND company_id = o.company_id AND canonical
            LIMIT 1
         ) r ON true
         WHERE o.company_id = $1
           AND (
                (party_name_key($2) <> '' AND party_name_key(o.name) = party_name_key($2))
                OR (
                    party_phone_key($3) IS NOT NULL
                    AND party_phone_key(o.phone) = party_phone_key($3)
                )
                OR (
                    party_email_key($4) IS NOT NULL
                    AND party_email_key(o.email) = party_email_key($4)
                )
                OR (
                    party_tax_key($5) IS NOT NULL
                    AND party_tax_key(o.tax_identifier) = party_tax_key($5)
                )
           )
         ORDER BY o.created_at, o.id
         LIMIT 8",
    )
    .bind(company_id)
    .bind(name)
    .bind(phone)
    .bind(email)
    .bind(tax_identifier)
    .fetch_all(&mut **tx)
    .await
    .map_err(ledger::database)?;
    Ok(rows.into_iter().map(party_match_from_row).collect())
}

fn party_match_from_row(
    row: (Uuid, String, bool, bool, String, String, bool, String),
) -> PartyMatch {
    PartyMatch {
        id: row.0,
        name: row.1,
        is_customer: row.2,
        is_supplier: row.3,
        phone: row.4,
        email: row.5,
        active: row.6,
        party_id: row.7,
    }
}

#[derive(sqlx::FromRow)]
struct DuplicateRow {
    left_id: Uuid,
    left_name: String,
    left_customer: bool,
    left_supplier: bool,
    left_phone: String,
    left_email: String,
    left_active: bool,
    left_party_id: String,
    right_id: Uuid,
    right_name: String,
    right_customer: bool,
    right_supplier: bool,
    right_phone: String,
    right_email: String,
    right_active: bool,
    right_party_id: String,
    reasons: String,
}

pub async fn party_duplicates(
    pool: &PgPool,
    company_id: Uuid,
) -> Result<Vec<PartyDuplicate>, LedgerError> {
    let rows = sqlx::query_as::<_, DuplicateRow>(
        "SELECT a.id AS left_id, a.name AS left_name, a.is_customer AS left_customer,
                a.is_supplier AS left_supplier, a.phone AS left_phone, a.email AS left_email,
                a.active AS left_active, COALESCE(ar.reference_text, '') AS left_party_id,
                b.id AS right_id, b.name AS right_name, b.is_customer AS right_customer,
                b.is_supplier AS right_supplier, b.phone AS right_phone, b.email AS right_email,
                b.active AS right_active, COALESCE(br.reference_text, '') AS right_party_id,
                concat_ws(
                    ', ',
                    CASE WHEN party_name_key(a.name) = party_name_key(b.name) THEN 'name' END,
                    CASE
                        WHEN party_phone_key(a.phone) IS NOT NULL
                         AND party_phone_key(a.phone) = party_phone_key(b.phone)
                        THEN 'phone'
                    END,
                    CASE
                        WHEN party_email_key(a.email) IS NOT NULL
                         AND party_email_key(a.email) = party_email_key(b.email)
                        THEN 'email'
                    END,
                    CASE
                        WHEN party_tax_key(a.tax_identifier) IS NOT NULL
                         AND party_tax_key(a.tax_identifier) = party_tax_key(b.tax_identifier)
                        THEN 'tax identifier'
                    END
                ) AS reasons
         FROM organizations a
         JOIN organizations b
           ON b.company_id = a.company_id AND a.id < b.id
         LEFT JOIN party_references ar
           ON ar.organization_id = a.id AND ar.company_id = a.company_id AND ar.canonical
         LEFT JOIN party_references br
           ON br.organization_id = b.id AND br.company_id = b.company_id AND br.canonical
         WHERE a.company_id = $1
           AND (
                party_name_key(a.name) = party_name_key(b.name)
                OR (
                    party_phone_key(a.phone) IS NOT NULL
                    AND party_phone_key(a.phone) = party_phone_key(b.phone)
                )
                OR (
                    party_email_key(a.email) IS NOT NULL
                    AND party_email_key(a.email) = party_email_key(b.email)
                )
                OR (
                    party_tax_key(a.tax_identifier) IS NOT NULL
                    AND party_tax_key(a.tax_identifier) = party_tax_key(b.tax_identifier)
                )
           )
         ORDER BY a.created_at, a.id, b.created_at, b.id
         LIMIT 100",
    )
    .bind(company_id)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    Ok(rows
        .into_iter()
        .map(|row| PartyDuplicate {
            left: PartyMatch {
                id: row.left_id,
                name: row.left_name,
                is_customer: row.left_customer,
                is_supplier: row.left_supplier,
                phone: row.left_phone,
                email: row.left_email,
                active: row.left_active,
                party_id: row.left_party_id,
            },
            right: PartyMatch {
                id: row.right_id,
                name: row.right_name,
                is_customer: row.right_customer,
                is_supplier: row.right_supplier,
                phone: row.right_phone,
                email: row.right_email,
                active: row.right_active,
                party_id: row.right_party_id,
            },
            reasons: row.reasons,
        })
        .collect())
}

pub async fn party_reference_preview(
    pool: &PgPool,
    company_id: Uuid,
) -> Result<PartyReferencePreview, LedgerError> {
    let rows = sqlx::query_as::<_, (Uuid, String, String, String, i32, Option<String>)>(
        "SELECT organization_id, party_name, created_at::text, reference_date::text, reference_year, party_id
         FROM preview_party_reference_backfill($1)",
    )
    .bind(company_id)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    let assigned = rows.iter().filter(|row| row.5.is_some()).count() as i64;
    let missing_rows = rows
        .into_iter()
        .filter(|row| row.5.is_none())
        .map(|row| PartyReferencePreviewRow {
            organization_id: row.0,
            name: row.1,
            created_at: row.2,
            reference_date: row.3,
            reference_year: row.4,
        })
        .collect::<Vec<_>>();
    let missing = missing_rows.len() as i64;
    Ok(PartyReferencePreview {
        policy: PARTY_BACKFILL_POLICY,
        missing,
        assigned,
        rows: missing_rows,
    })
}

fn party_fingerprint(
    prepared: &PreparedOrganization,
    billing_address: &str,
    billing: &AddressDraft,
    shipping_same: bool,
    shipping: &AddressDraft,
    credit_limit: Option<&str>,
    duplicate_confirmed: bool,
    owning_registration_id: &str,
) -> String {
    let mut hasher = Sha256::new();
    for part in [
        prepared.name.as_str(),
        if prepared.is_customer { "customer" } else { "" },
        if prepared.is_supplier { "supplier" } else { "" },
        prepared.phone.as_str(),
        prepared.email.as_str(),
        prepared.website.as_str(),
        prepared.social_media.as_str(),
        prepared.tax_identifier.as_str(),
        billing_address,
        billing.building.as_str(),
        billing.street.as_str(),
        billing.block.as_str(),
        billing.city.as_str(),
        billing.country.as_str(),
        billing.postal_code.as_str(),
        if shipping_same { "same" } else { "separate" },
        shipping.building.as_str(),
        shipping.street.as_str(),
        shipping.block.as_str(),
        shipping.city.as_str(),
        shipping.country.as_str(),
        shipping.postal_code.as_str(),
        credit_limit.unwrap_or(""),
        if duplicate_confirmed {
            "confirmed"
        } else {
            "unchecked"
        },
        owning_registration_id,
    ] {
        hasher.update(part.as_bytes());
        hasher.update([0]);
    }
    let digest = hasher.finalize();
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut encoded = String::with_capacity(digest.len() * 2);
    for byte in digest {
        encoded.push(HEX[(byte >> 4) as usize] as char);
        encoded.push(HEX[(byte & 0x0f) as usize] as char);
    }
    encoded
}

pub async fn update_organization(
    pool: &PgPool,
    company_id: Uuid,
    scope: &Scope,
    actor: Uuid,
    organization_id: Uuid,
    input: OrganizationInput<'_>,
    active: bool,
) -> Result<Organization, PartyWriteError> {
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    let organization = update_organization_in(
        &mut tx,
        company_id,
        scope,
        actor,
        organization_id,
        input,
        active,
    )
    .await?;
    tx.commit().await.map_err(ledger::database)?;
    Ok(organization)
}

/// The same update, inside the caller's transaction: the change is kept only
/// if the caller commits. The Contacts rules apply unchanged.
pub(crate) async fn update_organization_in(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    company_id: Uuid,
    scope: &Scope,
    actor: Uuid,
    organization_id: Uuid,
    input: OrganizationInput<'_>,
    active: bool,
) -> Result<Organization, PartyWriteError> {
    let vertical_id = input.vertical_id;
    let requested_code = input.vertical_code.clone();
    let requested_registration = input.owning_registration_id;
    let source_system = input.source_system;
    let external_id = input.external_id;
    let prepared = prepare_organization(input)?;
    if let Err(blocked) = crate::contacts::guard_update(
        tx,
        scope,
        organization_id,
        crate::contacts::NewClient {
            is_customer: prepared.is_customer,
            name: &prepared.name,
            phone: &prepared.phone,
            email: &prepared.email,
            tax_identifier: &prepared.tax_identifier,
            vertical_id,
            vertical_code: requested_code.as_deref(),
            owning_registration_id: requested_registration,
            source_system,
            external_id,
        },
    )
    .await
    {
        return Err(PartyWriteError::Blocked(blocked));
    }
    let current = sqlx::query_as::<_, OrganizationRow>(LOCK_ORGANIZATION)
        .bind(organization_id)
        .bind(company_id)
        .fetch_optional(&mut **tx)
        .await
        .map_err(ledger::database)?;
    let Some(current) = current else {
        return Err(LedgerError::NotFound.into());
    };
    let (billing_address, billing) = stored_billing(&prepared, Some(&current))?;
    let (shipping_same, shipping) = stored_shipping(&prepared, Some(&current))?;
    let credit_limit = stored_credit_limit(&prepared, Some(&current))?;
    // Issued invoices and bills keep the address copied onto the document.
    // This update changes the party master only.
    let row = sqlx::query_as::<_, OrganizationRow>(UPDATE_ORGANIZATION)
        .bind(organization_id)
        .bind(company_id)
        .bind(&prepared.name)
        .bind(prepared.is_customer)
        .bind(prepared.is_supplier)
        .bind(&billing_address)
        .bind(&prepared.tax_identifier)
        .bind(&prepared.phone)
        .bind(&prepared.email)
        .bind(&prepared.website)
        .bind(&prepared.social_media)
        .bind(active)
        .bind(&billing.building)
        .bind(&billing.street)
        .bind(&billing.block)
        .bind(&billing.city)
        .bind(&billing.country)
        .bind(&billing.postal_code)
        .bind(shipping_same)
        .bind(&shipping.building)
        .bind(&shipping.street)
        .bind(&shipping.block)
        .bind(&shipping.city)
        .bind(&shipping.country)
        .bind(&shipping.postal_code)
        .bind(credit_limit)
        .fetch_optional(&mut **tx)
        .await
        .map_err(ledger::database)?;
    let Some(row) = row else {
        return Err(LedgerError::NotFound.into());
    };
    audit(
        tx,
        "organization_updated",
        actor,
        company_id,
        &prepared.name,
    )
    .await?;
    Ok(organization_from_row(row))
}

pub async fn deactivate_organization(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    organization_id: Uuid,
) -> Result<Organization, LedgerError> {
    let mut tx = pool.begin().await.map_err(ledger::database)?;
    let current = sqlx::query_as::<_, OrganizationRow>(LOCK_ORGANIZATION)
        .bind(organization_id)
        .bind(company_id)
        .fetch_optional(&mut *tx)
        .await
        .map_err(ledger::database)?;
    let Some(current) = current else {
        return Err(LedgerError::NotFound);
    };
    if !current.active {
        return Ok(organization_from_row(current));
    }
    let row = sqlx::query_as::<_, OrganizationRow>(DEACTIVATE_ORGANIZATION)
        .bind(organization_id)
        .bind(company_id)
        .fetch_optional(&mut *tx)
        .await
        .map_err(ledger::database)?;
    let Some(row) = row else {
        return Err(LedgerError::NotFound);
    };
    audit(
        &mut tx,
        "organization_deactivated",
        actor,
        company_id,
        &row.name,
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
    pub billing: Option<AddressDraft>,
    pub shipping_same_as_billing: Option<bool>,
    pub shipping: Option<AddressDraft>,
    pub tax_identifier: &'a str,
    pub phone: &'a str,
    pub email: &'a str,
    pub website: &'a str,
    pub social_media: &'a str,
    /// None leaves an existing limit unchanged and stores none for a new party.
    /// Some empty text clears the limit. Some amount sets it.
    pub credit_limit: Option<&'a str>,
    pub vertical_id: Option<Uuid>,
    pub group_context: bool,
    pub vertical_code: Option<String>,
    pub idempotency_key: Option<&'a str>,
    pub duplicate_confirmed: bool,
    pub owning_registration_id: Option<Uuid>,
    pub source_system: &'a str,
    pub external_id: &'a str,
}

struct PreparedOrganization {
    name: String,
    is_customer: bool,
    is_supplier: bool,
    billing_address: String,
    billing: Option<AddressDraft>,
    shipping_same_as_billing: Option<bool>,
    shipping: Option<AddressDraft>,
    tax_identifier: String,
    phone: String,
    email: String,
    website: String,
    social_media: String,
    credit_limit: Option<Option<String>>,
}

fn prepare_organization(input: OrganizationInput<'_>) -> Result<PreparedOrganization, LedgerError> {
    if !input.is_customer && !input.is_supplier {
        return Err(field_error(
            "party_role",
            "A party must be a customer, a supplier, or both.",
            "party_role",
        ));
    }
    Ok(PreparedOrganization {
        name: required_field(input.name, 160, "party_name", "Enter the party name.")?,
        is_customer: input.is_customer,
        is_supplier: input.is_supplier,
        billing_address: limited_field(input.billing_address, 400, "billing_address")?,
        billing: input.billing,
        shipping_same_as_billing: input.shipping_same_as_billing,
        shipping: input.shipping,
        tax_identifier: limited_field(input.tax_identifier, 40, "tax_identifier")?,
        phone: limited_field(input.phone, 40, "phone")?,
        email: optional_email(input.email)?,
        website: limited_field(input.website, 200, "website")?,
        social_media: limited_field(input.social_media, 200, "social_media")?,
        credit_limit: optional_credit_limit(input.credit_limit)?,
    })
}

fn stored_credit_limit(
    prepared: &PreparedOrganization,
    current: Option<&OrganizationRow>,
) -> Result<Option<String>, LedgerError> {
    if !prepared.is_customer {
        if matches!(prepared.credit_limit, Some(Some(_))) {
            return Err(field_error(
                "credit_limit",
                "A credit limit can be added for a customer.",
                "credit_limit",
            ));
        }
        return Ok(None);
    }
    match &prepared.credit_limit {
        None => Ok(current.and_then(|row| row.credit_limit.clone())),
        Some(amount) => Ok(amount.clone()),
    }
}

fn optional_credit_limit(value: Option<&str>) -> Result<Option<Option<String>>, LedgerError> {
    let Some(value) = value else {
        return Ok(None);
    };
    let text = value.trim();
    if text.is_empty() {
        return Ok(Some(None));
    }
    let amount = crate::money::parse_amount(text).map_err(|_| {
        field_error(
            "credit_limit",
            "Enter a credit limit in BHD, such as 100.000, or leave it blank.",
            "credit_limit",
        )
    })?;
    Ok(Some(Some(crate::money::format_bhd(amount))))
}

fn stored_billing(
    prepared: &PreparedOrganization,
    current: Option<&OrganizationRow>,
) -> Result<(String, AddressDraft), LedgerError> {
    let Some(draft) = &prepared.billing else {
        let text = limited_field(prepared.billing_address.trim(), 400, "billing_address")?;
        if current.is_none() && text.is_empty() {
            return Err(billing_required());
        }
        return Ok((text, AddressDraft::blank()));
    };
    let draft = normalize_address(draft, "billing")?;
    if has_location(&draft) {
        return Ok((compose_address(&draft)?, draft));
    }
    if let Some(current) = current {
        if !has_location(&billing_draft(current)) {
            return Ok((current.billing_address.clone(), AddressDraft::blank()));
        }
    } else if !prepared.billing_address.trim().is_empty() {
        return Ok((
            limited_field(prepared.billing_address.trim(), 400, "billing_address")?,
            AddressDraft::blank(),
        ));
    }
    Err(billing_required())
}

fn stored_shipping(
    prepared: &PreparedOrganization,
    current: Option<&OrganizationRow>,
) -> Result<(bool, AddressDraft), LedgerError> {
    let touched = prepared.shipping.is_some() || prepared.shipping_same_as_billing.is_some();
    if !touched {
        return Ok(match current {
            Some(current) => (current.shipping_same_as_billing, shipping_draft(current)),
            None => (false, AddressDraft::blank()),
        });
    }
    if prepared.shipping_same_as_billing == Some(true) {
        return Ok((true, AddressDraft::blank()));
    }
    let Some(draft) = &prepared.shipping else {
        return Ok((false, AddressDraft::blank()));
    };
    let draft = normalize_address(draft, "shipping")?;
    if has_location(&draft) {
        return Ok((false, draft));
    }
    if draft.country.is_empty() && draft.postal_code.is_empty() {
        return Ok((false, AddressDraft::blank()));
    }
    Err(field_error(
        "shipping",
        "Enter a building, street, block, or city for the shipping address. A postal code is optional.",
        "shipping_city",
    ))
}

fn billing_required() -> LedgerError {
    field_error(
        "billing",
        "Enter a billing address. A building, street, block, or city is enough. A postal code is optional.",
        "billing_city",
    )
}

fn normalize_address(draft: &AddressDraft, prefix: &str) -> Result<AddressDraft, LedgerError> {
    Ok(AddressDraft {
        building: limited_field(&draft.building, 80, &field_name(prefix, "building"))?,
        street: limited_field(&draft.street, 120, &field_name(prefix, "street"))?,
        block: limited_field(&draft.block, 80, &field_name(prefix, "block"))?,
        city: limited_field(&draft.city, 80, &field_name(prefix, "city"))?,
        country: limited_field(&draft.country, 80, &field_name(prefix, "country"))?,
        postal_code: limited_field(&draft.postal_code, 16, &field_name(prefix, "postal_code"))?,
    })
}

fn field_name(prefix: &str, part: &str) -> String {
    format!("{prefix}_{part}")
}

fn has_location(draft: &AddressDraft) -> bool {
    [&draft.building, &draft.street, &draft.block, &draft.city]
        .iter()
        .any(|part| !part.trim().is_empty())
}

fn compose_address(draft: &AddressDraft) -> Result<String, LedgerError> {
    let text = [
        draft.building.as_str(),
        draft.street.as_str(),
        draft.block.as_str(),
        draft.city.as_str(),
        draft.country.as_str(),
        draft.postal_code.as_str(),
    ]
    .into_iter()
    .map(str::trim)
    .filter(|part| !part.is_empty())
    .collect::<Vec<_>>()
    .join(", ");
    limited_field(&text, 400, "billing_address")
}

fn optional_email(input: &str) -> Result<String, LedgerError> {
    let value = limited_field(input, 120, "email")?;
    if value.is_empty() || plausible_email(&value) {
        return Ok(value);
    }
    Err(field_error(
        "email",
        "Enter an email address such as name@example.com.",
        "email",
    ))
}

fn plausible_email(value: &str) -> bool {
    let Some((local, domain)) = value.split_once('@') else {
        return false;
    };
    if value.matches('@').count() != 1 || local.is_empty() || domain.is_empty() {
        return false;
    }
    if value.chars().any(char::is_whitespace) {
        return false;
    }
    let Some((host, suffix)) = domain.rsplit_once('.') else {
        return false;
    };
    !host.is_empty()
        && !suffix.is_empty()
        && suffix.chars().all(|ch| ch.is_ascii_alphabetic())
        && local
            .chars()
            .all(|ch| ch.is_ascii_alphanumeric() || matches!(ch, '.' | '_' | '%' | '+' | '-'))
        && domain
            .chars()
            .all(|ch| ch.is_ascii_alphanumeric() || matches!(ch, '.' | '-'))
        && !local.starts_with('.')
        && !local.ends_with('.')
        && !domain.contains("..")
}

fn organization_from_row(row: OrganizationRow) -> Organization {
    Organization {
        id: row.id,
        name: row.name.clone(),
        is_customer: row.is_customer,
        is_supplier: row.is_supplier,
        billing_address: row.billing_address.clone(),
        billing: PartyAddress {
            building: row.billing_building.clone(),
            street: row.billing_street.clone(),
            block: row.billing_block.clone(),
            city: row.billing_city.clone(),
            country: row.billing_country.clone(),
            postal_code: row.billing_postal_code.clone(),
        },
        shipping_same_as_billing: row.shipping_same_as_billing,
        shipping: PartyAddress {
            building: row.shipping_building.clone(),
            street: row.shipping_street.clone(),
            block: row.shipping_block.clone(),
            city: row.shipping_city.clone(),
            country: row.shipping_country.clone(),
            postal_code: row.shipping_postal_code.clone(),
        },
        tax_identifier: row.tax_identifier,
        phone: row.phone,
        email: row.email,
        website: row.website,
        social_media: row.social_media,
        active: row.active,
        archived: row.archived,
        credit_limit: row.credit_limit,
    }
}

fn billing_draft(row: &OrganizationRow) -> AddressDraft {
    AddressDraft {
        building: row.billing_building.clone(),
        street: row.billing_street.clone(),
        block: row.billing_block.clone(),
        city: row.billing_city.clone(),
        country: row.billing_country.clone(),
        postal_code: row.billing_postal_code.clone(),
    }
}

fn shipping_draft(row: &OrganizationRow) -> AddressDraft {
    AddressDraft {
        building: row.shipping_building.clone(),
        street: row.shipping_street.clone(),
        block: row.shipping_block.clone(),
        city: row.shipping_city.clone(),
        country: row.shipping_country.clone(),
        postal_code: row.shipping_postal_code.clone(),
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

fn party_role_filter(role: Option<&str>) -> Result<(bool, bool, bool), LedgerError> {
    match role.map(str::trim).filter(|value| !value.is_empty()) {
        None | Some("all") => Ok((false, false, false)),
        Some("customer") => Ok((true, false, false)),
        Some("supplier") => Ok((false, true, false)),
        Some("both") => Ok((false, false, true)),
        Some(_) => Err(LedgerError::Validation(
            "party_role",
            "Choose customers, suppliers, or both.",
        )),
    }
}

fn like_pattern(query: &str) -> String {
    let mut escaped = String::new();
    for ch in query.chars() {
        if matches!(ch, '\\' | '%' | '_') {
            escaped.push('\\');
        }
        escaped.push(ch);
    }
    format!("%{escaped}%")
}

fn encode_cursor(name: &str, id: Uuid) -> String {
    format!("{id}\n{}", name.to_lowercase())
}

fn decode_cursor(cursor: &str) -> Result<(String, Uuid), LedgerError> {
    let Some((id, name)) = cursor.split_once('\n') else {
        return Err(invalid_cursor());
    };
    let id = Uuid::parse_str(id).map_err(|_| invalid_cursor())?;
    if name.is_empty() {
        return Err(invalid_cursor());
    }
    Ok((name.to_owned(), id))
}

fn invalid_cursor() -> LedgerError {
    LedgerError::Validation("invalid_cursor", "The page cursor is not valid.")
}

fn field_error(code: &'static str, message: &'static str, field: &'static str) -> LedgerError {
    LedgerError::Field {
        conflict: false,
        code,
        message,
        field: field.to_owned(),
    }
}

fn required_field(
    input: &str,
    max: usize,
    field: &'static str,
    message: &'static str,
) -> Result<String, LedgerError> {
    let value = input.trim();
    if value.is_empty() || value.chars().count() > max {
        return Err(field_error(field, message, field));
    }
    Ok(value.to_owned())
}

fn limited_field(input: &str, max: usize, field: &str) -> Result<String, LedgerError> {
    let value = input.trim();
    if value.chars().count() > max {
        return Err(LedgerError::Field {
            conflict: false,
            code: "too_long",
            message: "This is too long.",
            field: field.to_owned(),
        });
    }
    Ok(value.to_owned())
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

#[cfg(test)]
mod tests {
    use super::*;

    fn draft(city: &str, postal: &str) -> AddressDraft {
        AddressDraft {
            building: String::new(),
            street: String::new(),
            block: String::new(),
            city: city.to_owned(),
            country: String::new(),
            postal_code: postal.to_owned(),
        }
    }

    #[test]
    fn email_stays_optional_and_rejects_a_malformed_address() {
        assert_eq!(optional_email("").unwrap(), "");
        assert_eq!(
            optional_email(" accounts@example.com ").unwrap(),
            "accounts@example.com"
        );
        assert!(optional_email("not-an-email").is_err());
        assert!(optional_email("name@example").is_err());
    }

    #[test]
    fn credit_limit_stays_blank_until_an_amount_is_entered() {
        assert_eq!(optional_credit_limit(None).unwrap(), None);
        assert_eq!(optional_credit_limit(Some("  ")).unwrap(), Some(None));
        assert_eq!(
            optional_credit_limit(Some("250")).unwrap(),
            Some(Some("250.000".to_owned()))
        );
        match optional_credit_limit(Some("-1.000")) {
            Err(LedgerError::Field { field, .. }) => assert_eq!(field, "credit_limit"),
            other => panic!("expected a credit limit field error, got {other:?}"),
        }
    }

    #[test]
    fn billing_address_does_not_require_a_postal_code() {
        assert_eq!(compose_address(&draft("Manama", "")).unwrap(), "Manama");
        assert!(!has_location(&draft("", "12345")));
    }

    #[test]
    fn new_party_without_an_address_is_rejected() {
        let prepared = prepare_organization(OrganizationInput {
            name: "Harbor",
            is_customer: true,
            is_supplier: false,
            billing_address: "",
            billing: None,
            shipping_same_as_billing: None,
            shipping: None,
            tax_identifier: "",
            phone: "",
            email: "",
            website: "",
            social_media: "",
            credit_limit: None,
            vertical_id: None,
            group_context: false,
            vertical_code: None,
            idempotency_key: None,
            duplicate_confirmed: false,
            owning_registration_id: None,
            source_system: "",
            external_id: "",
        })
        .unwrap();
        let error = stored_billing(&prepared, None).unwrap_err();
        match error {
            LedgerError::Field { field, .. } => assert_eq!(field, "billing_city"),
            other => panic!("expected a field error, got {other:?}"),
        }
    }

    #[test]
    fn cursor_round_trip_keeps_the_sort_name() {
        let id = Uuid::nil();
        let cursor = encode_cursor("Harbor Trading", id);
        let (name, decoded) = decode_cursor(&cursor).unwrap();
        assert_eq!(name, "harbor trading");
        assert_eq!(decoded, id);
        assert!(decode_cursor("not-a-cursor").is_err());
    }
}
