use axum::http::HeaderMap;
use serde::Serialize;
use sqlx::PgPool;

use crate::db::DatabaseStatus;
use crate::provision::MIGRATOR;
use crate::state::ApiState;

#[derive(Debug, Serialize)]
pub struct Diagnostics {
    pub api: Api,
    pub environment: &'static str,
    pub database: Database,
    pub access: Access,
    pub client_build: Option<String>,
}

#[derive(Debug, Serialize)]
pub struct Api {
    pub build: &'static str,
    pub built_at: &'static str,
    pub version: &'static str,
    pub uptime_seconds: u64,
}

#[derive(Debug, Serialize)]
pub struct Database {
    pub status: &'static str,
    pub name: String,
    pub schema: Schema,
}

#[derive(Debug, PartialEq, Eq, Serialize)]
pub struct Schema {
    /// `current`, `pending` (this build has migrations the database lacks), `api_older`
    /// (the database has migrations this build does not know), `mismatch`, `failed`, or
    /// `unreadable`.
    pub status: &'static str,
    pub applied_version: Option<i64>,
    pub applied_count: usize,
    pub expected_version: Option<i64>,
    pub expected_count: usize,
    pub pending: Vec<i64>,
    pub unknown: Vec<i64>,
    pub checksum_mismatch: Vec<i64>,
    pub failed: Vec<i64>,
}

#[derive(Debug, Serialize)]
pub struct Access {
    /// `loopback` when the API only accepts connections from this computer.
    pub listening: &'static str,
    /// Taken from request headers, which a local caller could also send.
    pub via_cloudflare: bool,
    pub forwarded: bool,
}

pub async fn collect(state: &ApiState, headers: &HeaderMap) -> Diagnostics {
    let reachable = matches!(state.probe.probe().await, DatabaseStatus::Reachable);
    let schema = if reachable {
        schema(&state.pool).await
    } else {
        compare(&expected(), None)
    };
    Diagnostics {
        api: Api {
            build: crate::BUILD_ID,
            built_at: crate::BUILT_AT,
            version: env!("CARGO_PKG_VERSION"),
            uptime_seconds: state.runtime.started.elapsed().as_secs(),
        },
        environment: if state.demonstration {
            "demonstration"
        } else {
            "business"
        },
        database: Database {
            status: if reachable { "ok" } else { "unavailable" },
            name: state.runtime.database_name.clone(),
            schema,
        },
        access: Access {
            listening: match state.runtime.bind {
                Some(address) if address.ip().is_loopback() => "loopback",
                Some(_) => "network",
                None => "unknown",
            },
            via_cloudflare: headers.contains_key("cf-ray"),
            forwarded: headers.contains_key("x-forwarded-for") || headers.contains_key("forwarded"),
        },
        client_build: client_build_header(headers),
    }
}

/// Remote means the trusted gateway said so, Cloudflare carried the request,
/// or some proxy added a forwarding header. A client-supplied `local` value
/// cannot cancel those signals. A direct loopback request with none of them
/// stays local. Publishing port 8080 would be an unknown path and is not a
/// supported remote login.
pub fn request_is_remote(headers: &HeaderMap) -> bool {
    let marked_remote = headers
        .get("x-zoom-access")
        .and_then(|value| value.to_str().ok())
        == Some("remote");
    let cloudflare = headers.contains_key("cf-connecting-ip") || headers.contains_key("cf-ray");
    let forwarded = headers.contains_key("x-forwarded-for") || headers.contains_key("forwarded");
    marked_remote || cloudflare || forwarded
}

pub fn client_build_header(headers: &HeaderMap) -> Option<String> {
    let value = headers.get("x-zoom-client")?.to_str().ok()?.trim();
    if value.is_empty() || value.len() > 80 {
        return None;
    }
    if !value.chars().all(|character| {
        character.is_ascii_alphanumeric() || matches!(character, '+' | '.' | '-' | '_')
    }) {
        return None;
    }
    Some(value.to_owned())
}

/// Why this build must not serve the database, if it must not. The code writes columns the
/// newest migrations add, so a database without them would fail ordinary saves. A database
/// this build does not know, or whose migration bytes differ, is refused the same way.
pub fn startup_problem(schema: &Schema) -> Option<String> {
    let expected = schema.expected_version.unwrap_or_default();
    let applied = schema.applied_version.unwrap_or_default();
    match schema.status {
        "current" => None,
        "pending" => Some(format!(
            "the database is at migration {applied}, and this build needs migration {expected}. \
             Back up, then run scripts/Apply-Migrations.ps1"
        )),
        "unreadable" => Some(format!(
            "the database schema version could not be read, and this build needs migration \
             {expected}. Back up, then run scripts/Apply-Migrations.ps1"
        )),
        "failed" => Some(format!(
            "migration {:?} did not finish. Restore the latest backup before starting",
            schema.failed
        )),
        "api_older" => Some(format!(
            "the database is at migration {applied}, and this build only knows migration {expected}. \
             This build is older than the database and will not serve it"
        )),
        "mismatch" => Some(format!(
            "migration {:?} does not match this build. This build will not serve the database",
            schema.checksum_mismatch
        )),
        other => Some(format!(
            "the database schema status is {other}. This build will not serve it"
        )),
    }
}

pub async fn startup_schema(pool: &PgPool) -> Schema {
    schema(pool).await
}

fn expected() -> Vec<(i64, Vec<u8>)> {
    MIGRATOR
        .iter()
        .filter(|migration| !migration.migration_type.is_down_migration())
        .map(|migration| (migration.version, migration.checksum.to_vec()))
        .collect()
}

async fn schema(pool: &PgPool) -> Schema {
    let applied = sqlx::query_as::<_, (i64, bool, Vec<u8>)>(
        "SELECT version, success, checksum FROM _sqlx_migrations ORDER BY version",
    )
    .fetch_all(pool)
    .await
    .ok();
    compare(&expected(), applied.as_deref())
}

fn compare(expected: &[(i64, Vec<u8>)], applied: Option<&[(i64, bool, Vec<u8>)]>) -> Schema {
    let expected_version = expected.iter().map(|(version, _)| *version).max();
    let Some(applied) = applied else {
        return Schema {
            status: "unreadable",
            applied_version: None,
            applied_count: 0,
            expected_version,
            expected_count: expected.len(),
            pending: Vec::new(),
            unknown: Vec::new(),
            checksum_mismatch: Vec::new(),
            failed: Vec::new(),
        };
    };
    let pending: Vec<i64> = expected
        .iter()
        .filter(|(version, _)| !applied.iter().any(|row| row.0 == *version))
        .map(|(version, _)| *version)
        .collect();
    let unknown: Vec<i64> = applied
        .iter()
        .filter(|row| !expected.iter().any(|(version, _)| *version == row.0))
        .map(|row| row.0)
        .collect();
    let checksum_mismatch: Vec<i64> = applied
        .iter()
        .filter(|row| {
            expected
                .iter()
                .any(|(version, checksum)| *version == row.0 && *checksum != row.2)
        })
        .map(|row| row.0)
        .collect();
    let failed: Vec<i64> = applied
        .iter()
        .filter(|row| !row.1)
        .map(|row| row.0)
        .collect();
    let status = if !failed.is_empty() {
        "failed"
    } else if !checksum_mismatch.is_empty() {
        "mismatch"
    } else if !unknown.is_empty() {
        "api_older"
    } else if !pending.is_empty() {
        "pending"
    } else {
        "current"
    };
    Schema {
        status,
        applied_version: applied.iter().map(|row| row.0).max(),
        applied_count: applied.len(),
        expected_version,
        expected_count: expected.len(),
        pending,
        unknown,
        checksum_mismatch,
        failed,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn expected() -> Vec<(i64, Vec<u8>)> {
        vec![(1, vec![1]), (2, vec![2]), (3, vec![3])]
    }

    #[test]
    fn schema_status_names_the_stale_side() {
        let current = [(1, true, vec![1]), (2, true, vec![2]), (3, true, vec![3])];
        assert_eq!(compare(&expected(), Some(&current)).status, "current");

        let behind = [(1, true, vec![1]), (2, true, vec![2])];
        let schema = compare(&expected(), Some(&behind));
        assert_eq!(schema.status, "pending");
        assert_eq!(schema.pending, [3]);
        assert_eq!(schema.applied_version, Some(2));

        let ahead = [
            (1, true, vec![1]),
            (2, true, vec![2]),
            (3, true, vec![3]),
            (4, true, vec![4]),
        ];
        let schema = compare(&expected(), Some(&ahead));
        assert_eq!(schema.status, "api_older");
        assert_eq!(schema.unknown, [4]);

        let changed = [(1, true, vec![1]), (2, true, vec![9]), (3, true, vec![3])];
        assert_eq!(compare(&expected(), Some(&changed)).checksum_mismatch, [2]);

        let broken = [(1, true, vec![1]), (2, false, vec![2])];
        assert_eq!(compare(&expected(), Some(&broken)).status, "failed");

        assert_eq!(compare(&expected(), None).status, "unreadable");
    }

    #[test]
    fn a_build_refuses_a_database_missing_its_migrations() {
        let behind = [(1, true, vec![1]), (2, true, vec![2])];
        let message = startup_problem(&compare(&expected(), Some(&behind))).unwrap();
        assert!(message.contains("at migration 2"), "{message}");
        assert!(message.contains("needs migration 3"), "{message}");
        assert!(startup_problem(&compare(&expected(), None)).is_some());

        let current = [(1, true, vec![1]), (2, true, vec![2]), (3, true, vec![3])];
        assert_eq!(startup_problem(&compare(&expected(), Some(&current))), None);
        let ahead = [
            (1, true, vec![1]),
            (2, true, vec![2]),
            (3, true, vec![3]),
            (4, true, vec![4]),
        ];
        let ahead_message = startup_problem(&compare(&expected(), Some(&ahead))).unwrap();
        assert!(
            ahead_message.contains("older than the database"),
            "{ahead_message}"
        );
        assert!(ahead_message.contains("migration 4"), "{ahead_message}");
        assert!(ahead_message.contains("migration 3"), "{ahead_message}");
        let changed = [(1, true, vec![1]), (2, true, vec![9]), (3, true, vec![3])];
        let mismatch = startup_problem(&compare(&expected(), Some(&changed))).unwrap();
        assert!(mismatch.contains("does not match"), "{mismatch}");
    }

    #[test]
    fn the_embedded_migrations_are_listed() {
        let embedded = super::expected();
        assert!(embedded.len() >= 26);
        assert_eq!(
            embedded.last().map(|(version, _)| *version),
            Some(embedded.len() as i64)
        );
    }

    #[test]
    fn remote_access_requires_an_explicit_signal() {
        let mut headers = axum::http::HeaderMap::new();
        assert!(!request_is_remote(&headers));
        headers.insert("x-zoom-access", "local".parse().unwrap());
        assert!(!request_is_remote(&headers));
        headers.insert("x-zoom-access", "remote".parse().unwrap());
        assert!(request_is_remote(&headers));
        headers.remove("x-zoom-access");
        headers.insert("cf-connecting-ip", "203.0.113.8".parse().unwrap());
        assert!(request_is_remote(&headers));
        headers.remove("cf-connecting-ip");
        headers.insert("x-zoom-access", "local".parse().unwrap());
        headers.insert("x-forwarded-for", "203.0.113.9".parse().unwrap());
        assert!(request_is_remote(&headers));
        headers.remove("x-forwarded-for");
        headers.insert("forwarded", "for=203.0.113.10".parse().unwrap());
        assert!(request_is_remote(&headers));
    }
}
