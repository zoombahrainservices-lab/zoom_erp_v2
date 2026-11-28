use serde::Serialize;
use sqlx::PgPool;
use uuid::Uuid;

use crate::ledger::{self, LedgerError};

#[derive(Debug, Serialize)]
pub struct ReferenceCode {
    pub code: String,
    pub name: String,
    pub is_group: bool,
}

#[derive(Debug, Serialize)]
pub struct ReferenceType {
    pub legacy_kind: String,
    pub code: String,
    pub name: String,
    pub allocation_event: String,
    pub financial: bool,
    pub implemented: bool,
    pub direction: Option<String>,
}

#[derive(Debug, Serialize)]
pub struct ReferenceBinding {
    pub vertical_id: Uuid,
    pub vertical_code: String,
    pub vertical_name: String,
    pub official_code: String,
    pub explicit: bool,
}

#[derive(Debug, Serialize)]
pub struct ReferenceRegistry {
    pub codes: Vec<ReferenceCode>,
    pub document_types: Vec<ReferenceType>,
    pub bindings: Vec<ReferenceBinding>,
    pub year_policy: &'static str,
    pub format_version: i32,
    pub group_example: &'static str,
    pub vertical_example: &'static str,
}

#[derive(Debug, Serialize)]
pub struct SeriesStatus {
    pub vertical_code: String,
    pub document_type: String,
    pub document_name: String,
    pub allocation_event: String,
    pub next_number: i64,
    pub exhausted: bool,
    pub last_allocated_number: Option<i64>,
    pub last_allocated_reference: Option<String>,
    pub last_allocated_year: Option<i32>,
    pub format_version: i32,
    pub example: String,
    pub informational_only: bool,
    pub year_policy: &'static str,
}

#[derive(Debug, Serialize)]
pub struct LegacyCounter {
    pub document_kind: String,
    pub prefix: String,
    pub next_number: i64,
}

#[derive(Debug, Serialize)]
pub struct CutoverGap {
    pub vertical_id: Option<Uuid>,
    pub document_kind: Option<String>,
    pub reason: String,
    pub detail: String,
}

#[derive(Debug, Serialize)]
pub struct ReferenceStatus {
    pub series: Vec<SeriesStatus>,
    pub legacy_counters: Vec<LegacyCounter>,
    pub gaps: Vec<CutoverGap>,
    pub maximum_number: i64,
    pub year_policy: &'static str,
}

const YEAR_POLICY: &str = "continuous, the displayed year does not reset the counter";
const MAXIMUM: i64 = i64::MAX;

pub async fn registry(pool: &PgPool, company_id: Uuid) -> Result<ReferenceRegistry, LedgerError> {
    let codes = sqlx::query_as::<_, (String, String, bool)>(
        "SELECT code, name, is_group FROM reference_vertical_codes ORDER BY is_group, code",
    )
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?
    .into_iter()
    .map(|(code, name, is_group)| ReferenceCode {
        code,
        name,
        is_group,
    })
    .collect();
    let document_types =
        sqlx::query_as::<_, (String, String, String, String, bool, bool, Option<String>)>(
            "SELECT legacy_kind, code, name, allocation_event, financial, implemented, direction
         FROM reference_document_types
         ORDER BY implemented DESC, code, legacy_kind",
        )
        .fetch_all(pool)
        .await
        .map_err(ledger::database)?
        .into_iter()
        .map(
            |(legacy_kind, code, name, allocation_event, financial, implemented, direction)| {
                ReferenceType {
                    legacy_kind,
                    code,
                    name,
                    allocation_event,
                    financial,
                    implemented,
                    direction,
                }
            },
        )
        .collect();
    let bindings = sqlx::query_as::<_, (Uuid, String, String, String, bool)>(
        "SELECT bindings.vertical_id, verticals.code, verticals.name, bindings.official_code, bindings.explicit
         FROM reference_vertical_bindings bindings
         JOIN business_verticals verticals ON verticals.id = bindings.vertical_id
         WHERE bindings.company_id = $1
         ORDER BY bindings.official_code",
    )
    .bind(company_id)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?
    .into_iter()
    .map(
        |(vertical_id, vertical_code, vertical_name, official_code, explicit)| ReferenceBinding {
            vertical_id,
            vertical_code,
            vertical_name,
            official_code,
            explicit,
        },
    )
    .collect();
    Ok(ReferenceRegistry {
        codes,
        document_types,
        bindings,
        year_policy: YEAR_POLICY,
        format_version: 1,
        group_example: "ZGC-INV-2026-000001",
        vertical_example: "ZGC-EVN-INV-2026-000001",
    })
}

pub async fn status(pool: &PgPool, company_id: Uuid) -> Result<ReferenceStatus, LedgerError> {
    let series = sqlx::query_as::<
        _,
        (
            String,
            String,
            String,
            String,
            i64,
            bool,
            Option<i64>,
            Option<String>,
            Option<i32>,
            i32,
        ),
    >(
        "SELECT series.vertical_code, series.document_type, types.name, types.allocation_event,
                series.next_number, series.exhausted, series.last_allocated_number,
                series.last_allocated_reference, series.last_allocated_year, series.format_version
         FROM reference_series series
         JOIN companies ON COALESCE(companies.business_group_id, companies.id) = series.workspace_id
         JOIN reference_document_types types ON types.code = series.document_type
         WHERE companies.id = $1
         ORDER BY series.vertical_code, series.document_type, types.legacy_kind",
    )
    .bind(company_id)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?;
    let mut seen = std::collections::BTreeSet::new();
    let mut rows = Vec::new();
    for (
        vertical_code,
        document_type,
        document_name,
        allocation_event,
        next_number,
        exhausted,
        last_allocated_number,
        last_allocated_reference,
        last_allocated_year,
        format_version,
    ) in series
    {
        let key = (vertical_code.clone(), document_type.clone());
        if !seen.insert(key) {
            continue;
        }
        let example_year = last_allocated_year.unwrap_or(2026);
        rows.push(SeriesStatus {
            example: example_reference(&vertical_code, &document_type, example_year, next_number),
            vertical_code,
            document_type,
            document_name,
            allocation_event,
            next_number,
            exhausted,
            last_allocated_number,
            last_allocated_reference,
            last_allocated_year,
            format_version,
            informational_only: true,
            year_policy: YEAR_POLICY,
        });
    }
    let legacy_counters = sqlx::query_as::<_, (String, String, i64)>(
        "SELECT document_kind, prefix, next_number
         FROM reference_legacy_counters
         WHERE company_id = $1
         ORDER BY document_kind",
    )
    .bind(company_id)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?
    .into_iter()
    .map(|(document_kind, prefix, next_number)| LegacyCounter {
        document_kind,
        prefix,
        next_number,
    })
    .collect();
    let gaps = sqlx::query_as::<_, (Option<Uuid>, Option<String>, String, String)>(
        "SELECT vertical_id, document_kind, reason, detail
         FROM reference_cutover_gaps
         WHERE company_id = $1
         ORDER BY noted_at, id",
    )
    .bind(company_id)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)?
    .into_iter()
    .map(|(vertical_id, document_kind, reason, detail)| CutoverGap {
        vertical_id,
        document_kind,
        reason,
        detail,
    })
    .collect();
    Ok(ReferenceStatus {
        series: rows,
        legacy_counters,
        gaps,
        maximum_number: MAXIMUM,
        year_policy: YEAR_POLICY,
    })
}

pub struct SeriesRequest<'a> {
    pub vertical_id: Option<Uuid>,
    pub group_context: bool,
    pub document_type: &'a str,
    pub next_number: i64,
    pub reason: &'a str,
}

pub async fn apply_company(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    group_numbering: bool,
    vertical_id: Option<Uuid>,
    vertical_code: Option<&str>,
) -> Result<(Option<Uuid>, bool), LedgerError> {
    if group_numbering {
        return Ok((None, true));
    }
    if let Some(code) = vertical_code.map(str::trim).filter(|code| !code.is_empty()) {
        if code.eq_ignore_ascii_case("ZGC") {
            return Ok((None, true));
        }
        let id = ensure_trading_vertical(pool, company_id, actor, code).await?;
        return Ok((Some(id), false));
    }
    if vertical_id.is_some() {
        return Ok((vertical_id, false));
    }
    Err(LedgerError::Field {
        conflict: false,
        code: "numbering_context_required",
        message: "Choose a company.",
        field: "vertical_id".to_owned(),
    })
}

async fn ensure_trading_vertical(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    code: &str,
) -> Result<Uuid, LedgerError> {
    let code = code.trim().to_ascii_uppercase();
    let name = sqlx::query_scalar::<_, String>(
        "SELECT name FROM reference_vertical_codes WHERE code = $1 AND NOT is_group",
    )
    .bind(&code)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?;
    let Some(name) = name else {
        return Err(LedgerError::Field {
            conflict: false,
            code: "vertical_unmapped",
            message: "Choose a company.",
            field: "vertical_id".to_owned(),
        });
    };
    if let Some(id) = sqlx::query_scalar::<_, Uuid>(
        "SELECT id FROM business_verticals WHERE company_id = $1 AND upper(code) = $2",
    )
    .bind(company_id)
    .bind(&code)
    .fetch_optional(pool)
    .await
    .map_err(ledger::database)?
    {
        return Ok(id);
    }
    sqlx::query_scalar::<_, Uuid>(
        "SELECT admin_save_vertical_as_session($1, $2, NULL, $3, $4, true)",
    )
    .bind(actor)
    .bind(company_id)
    .bind(&code)
    .bind(name)
    .fetch_one(pool)
    .await
    .map_err(ledger::database)
}

pub async fn ensure_series_if_absent(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    vertical_id: Option<Uuid>,
    group_numbering: bool,
    document_types: &[&str],
) -> Result<(), LedgerError> {
    let workspace: Option<Uuid> =
        sqlx::query_scalar("SELECT COALESCE(business_group_id, id) FROM companies WHERE id = $1")
            .bind(company_id)
            .fetch_optional(pool)
            .await
            .map_err(ledger::database)?;
    let Some(workspace) = workspace else {
        return Err(LedgerError::NotFound);
    };
    let vertical_code = if group_numbering {
        String::new()
    } else {
        let Some(vertical_id) = vertical_id else {
            return Err(LedgerError::Field {
                conflict: false,
                code: "numbering_context_required",
                message: "Choose a company.",
                field: "vertical_id".to_owned(),
            });
        };
        let code = sqlx::query_scalar::<_, String>(
            "SELECT official_code FROM reference_vertical_bindings
             WHERE company_id = $1 AND vertical_id = $2",
        )
        .bind(company_id)
        .bind(vertical_id)
        .fetch_optional(pool)
        .await
        .map_err(ledger::database)?;
        let Some(code) = code else {
            return Err(LedgerError::Field {
                conflict: false,
                code: "vertical_unmapped",
                message: "Choose a company.",
                field: "vertical_id".to_owned(),
            });
        };
        code
    };
    for document_type in document_types {
        let ready: bool = sqlx::query_scalar(
            "SELECT EXISTS (
                SELECT 1 FROM reference_series
                WHERE workspace_id = $1 AND vertical_code = $2 AND document_type = $3
            )",
        )
        .bind(workspace)
        .bind(&vertical_code)
        .bind(document_type)
        .fetch_one(pool)
        .await
        .map_err(ledger::database)?;
        if ready {
            continue;
        }
        // Only a company administrator may start a series. Anyone else continues with the
        // series that already exist, and posting reports a missing required series itself.
        match initialize_series(
            pool,
            company_id,
            actor,
            SeriesRequest {
                vertical_id: if group_numbering { None } else { vertical_id },
                group_context: group_numbering,
                document_type,
                next_number: 1,
                reason: "Started when this company was selected.",
            },
        )
        .await
        {
            Ok(()) | Err(LedgerError::Validation("forbidden", _)) => {}
            Err(error) => return Err(error),
        }
    }
    Ok(())
}

pub async fn initialize_series(
    pool: &PgPool,
    company_id: Uuid,
    actor: &[u8],
    request: SeriesRequest<'_>,
) -> Result<(), LedgerError> {
    sqlx::query("SELECT initialize_reference_series_as_session($1, $2, $3, $4, $5, $6, $7)")
        .bind(company_id)
        .bind(actor)
        .bind(request.vertical_id)
        .bind(request.group_context)
        .bind(request.document_type)
        .bind(request.next_number)
        .bind(request.reason)
        .execute(pool)
        .await
        .map_err(ledger::database)?;
    Ok(())
}

pub async fn bind_vertical(
    pool: &PgPool,
    company_id: Uuid,
    actor: Uuid,
    vertical_id: Uuid,
    official_code: &str,
) -> Result<(), LedgerError> {
    let code = official_code.trim().to_ascii_uppercase();
    if code == "ZGC" {
        return Err(LedgerError::Validation(
            "numbering_context_conflict",
            "ZGC is the group context. It is not bound as a company vertical.",
        ));
    }
    let inserted = sqlx::query(
        "INSERT INTO reference_vertical_bindings
            (company_id, vertical_id, official_code, bound_by, explicit)
         SELECT $1, verticals.id, codes.code, $4, true
         FROM business_verticals verticals
         JOIN reference_vertical_codes codes ON codes.code = $3 AND NOT codes.is_group
         WHERE verticals.company_id = $1 AND verticals.id = $2",
    )
    .bind(company_id)
    .bind(vertical_id)
    .bind(&code)
    .bind(actor)
    .execute(pool)
    .await
    .map_err(ledger::database)?;
    if inserted.rows_affected() != 1 {
        return Err(LedgerError::Validation(
            "vertical_unmapped",
            "Choose an active vertical of this company and an official reference code.",
        ));
    }
    Ok(())
}

pub async fn party_references(
    pool: &PgPool,
    company_id: Uuid,
) -> Result<Vec<(Uuid, String)>, LedgerError> {
    sqlx::query_as::<_, (Uuid, String)>(
        "SELECT DISTINCT ON (organization_id) organization_id, reference_text
         FROM party_references
         WHERE company_id = $1
         ORDER BY organization_id, canonical DESC, group_context DESC, created_at, id",
    )
    .bind(company_id)
    .fetch_all(pool)
    .await
    .map_err(ledger::database)
}

fn example_reference(vertical: &str, document_type: &str, year: i32, number: i64) -> String {
    let padded = if number < 1_000_000 {
        format!("{number:06}")
    } else {
        number.to_string()
    };
    if vertical.is_empty() {
        format!("ZGC-{document_type}-{year}-{padded}")
    } else {
        format!("ZGC-{vertical}-{document_type}-{year}-{padded}")
    }
}
