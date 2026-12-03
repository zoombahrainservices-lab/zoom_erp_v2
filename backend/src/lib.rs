mod access;
mod admin_http;
mod api;
mod api_error;
mod assets;
mod assets_rules;
mod attachments;
mod attachments_http;
mod audit;
mod banking;
mod banking_http;
mod business_results;
mod commercial;
mod commercial_http;
mod company_setup;
mod config;
mod contacts;
mod corrections;
mod corrections_http;
mod currencies;
mod db;
mod diagnostics;
mod document_access;
mod document_marks;
mod document_marks_http;
mod document_read;
mod expense_import;
mod extract;
mod fx;
mod import_analyze;
mod import_filing;
mod import_parse;
mod imports;
mod imports_http;
mod iso4217;
mod jobs;
mod ledger;
mod ledger_http;
mod mfa;
mod money;
mod numbering;
mod operations;
mod party_reconciliation;
mod password;
mod project_allocation_import;
mod project_finance;
mod project_reports;
mod provision;
mod purchases;
mod purchases_http;
mod receivables;
mod record_notes;
mod recurring_bills;
mod recurring_projects;
mod removal;
mod removal_http;
mod rental_results;
mod reports;
mod routes;
mod sales;
mod sales_http;
mod sales_math;
mod sales_pdf;
mod session;
mod state;
mod statements;
mod token;
mod transactions_report;
mod vehicle_batch;

use std::sync::Arc;
use std::time::Duration;

use axum::http::{HeaderValue, Method, header};
use tokio::net::TcpListener;
use tower_http::cors::CorsLayer;

pub use api::router as api_router;
pub use assets_rules::CivilDate;
pub use attachments::{ManifestEntry, verify_restored_files};
pub use config::{Config, ConfigError, DatabaseConfig};
pub use db::{DatabaseProbe, DatabaseStatus, PgProbe, lazy_pool};
pub use diagnostics::request_is_remote;
pub use mfa::{base32_decode, totp_sha256};
pub use provision::{
    ProvisionError, VerticalGrant, create_company, create_group, create_user, create_vertical,
    disable_user, grant_membership, link_company, migrate, revoke_membership,
};
pub use routes::router;

/// Runs the reminder scheduler once. Safe to repeat after a restart.
pub async fn run_due_reminders_on(pool: &sqlx::PgPool, today: CivilDate) -> Result<i64, String> {
    assets::process_due_reminders_on(pool, today)
        .await
        .map_err(|error| format!("{error:?}"))
}

pub async fn run_due_obligations(pool: &sqlx::PgPool) -> Result<i64, String> {
    operations::process_due_obligations(pool)
        .await
        .map_err(|error| format!("{error:?}"))
}

/// Creates due recurring-project drafts and refreshes their reminders.
/// Safe to repeat after a restart. Uses the company's business date.
pub async fn run_recurring_billing(pool: &sqlx::PgPool) -> Result<i64, String> {
    recurring_projects::process_due(pool)
        .await
        .map_err(|error| format!("{error:?}"))
}

/// Same billing run on an explicit company date. Tests use this for catch-up.
pub async fn run_recurring_billing_on(
    pool: &sqlx::PgPool,
    today: CivilDate,
) -> Result<i64, String> {
    recurring_projects::process_on(pool, today)
        .await
        .map_err(|error| format!("{error:?}"))
}
pub use state::{ApiState, isolated_api_state};
pub use token::hash_token;

/// Identifies the compiled source: package version, git commit (with `-modified` for
/// uncommitted changes) and a fingerprint of the files the binary was built from.
pub const BUILD_ID: &str = env!("ZOOM_BUILD_ID");
pub const BUILT_AT: &str = env!("ZOOM_BUILT_AT");

pub fn version_line() -> String {
    format!("zoom-accounting-backend {BUILD_ID} (built {BUILT_AT})")
}

pub async fn run() -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
    init_tracing();
    let config = Config::from_env()?;
    serve(config).await
}

pub async fn serve(config: Config) -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
    let pool = lazy_pool(&config);
    if !session::mac_key_matches(&pool, &config.auth.session_mac_key)
        .await
        .map_err(|error| format!("session mac key check failed: {error:?}"))?
    {
        return Err(
            "the session mac key is not installed for this database. Run scripts/Apply-Migrations.ps1"
                .into(),
        );
    }
    let schema = diagnostics::startup_schema(&pool).await;
    if let Some(problem) = diagnostics::startup_problem(&schema) {
        return Err(problem.into());
    }
    if schema.status != "current" {
        return Err(format!(
            "the database schema status is {}. This build will not serve it",
            schema.status
        )
        .into());
    }
    let probe = Arc::new(PgProbe::new(
        pool.clone(),
        config.query_timeout,
        config.database.password().to_owned(),
    ));
    let mut state = ApiState::open(
        pool.clone(),
        config.auth,
        probe,
        &config.attachments.directory,
        config.attachments.max_bytes,
        config.attachments.upload_concurrency,
    )
    .map_err(|error| {
        format!(
            "attachment storage at {}: {error}",
            config.attachments.directory.display()
        )
    })?;
    state.demonstration = config.demonstration;
    state.invoice_list_pilot = config.invoice_list_pilot;
    state.runtime.database_name = config.database.name.clone();
    state.runtime.bind = Some(config.bind);
    let reminders = pool.clone();
    tokio::spawn(async move {
        loop {
            if let Err(error) = assets::process_due_reminders(&reminders).await {
                tracing::warn!(?error, "asset reminder run failed");
            }
            if let Err(error) = operations::process_due_obligations(&reminders).await {
                tracing::warn!(?error, "obligation reminder run failed");
            }
            if let Err(error) = recurring_projects::process_due(&reminders).await {
                tracing::warn!(?error, "recurring project billing run failed");
            }
            tokio::time::sleep(Duration::from_secs(15 * 60)).await;
        }
    });
    let app = browser_cors(api::router(state), &config.cors_origins);
    if !config.cors_origins.is_empty() {
        tracing::info!(
            origins = ?config.cors_origins,
            "browser cross-origin access is limited to the configured origins"
        );
    }
    let listener = match TcpListener::bind(config.bind).await {
        Ok(listener) => listener,
        Err(error) if error.kind() == std::io::ErrorKind::AddrInUse => {
            return Err(format!(
                "{} is already in use, usually by a backend that is still running. \
                 scripts/Start-Backend.ps1 names the process and its build; stop it before starting another",
                config.bind
            )
            .into());
        }
        Err(error) => return Err(format!("could not listen on {}: {error}", config.bind).into()),
    };
    tracing::info!(
        %config.bind,
        database = %config.database.name,
        build = BUILD_ID,
        built_at = BUILT_AT,
        mfa_required = config.auth.mfa_required,
        invoice_list_pilot = config.invoice_list_pilot,
        "backend listening"
    );
    axum::serve(listener, app)
        .with_graceful_shutdown(shutdown_signal())
        .await?;
    pool.close().await;
    tracing::info!("backend stopped");
    Ok(())
}

fn browser_cors(app: axum::Router, origins: &[String]) -> axum::Router {
    if origins.is_empty() {
        return app;
    }
    let values: Vec<HeaderValue> = origins
        .iter()
        .map(|origin| {
            HeaderValue::from_str(origin).expect("CORS origin was validated as an explicit URL")
        })
        .collect();
    let layer = CorsLayer::new()
        .allow_origin(values)
        .allow_methods([
            Method::GET,
            Method::POST,
            Method::PUT,
            Method::PATCH,
            Method::DELETE,
            Method::OPTIONS,
        ])
        .allow_headers([header::AUTHORIZATION, header::CONTENT_TYPE, header::ACCEPT])
        .max_age(Duration::from_secs(600));
    app.layer(layer)
}

fn init_tracing() {
    let filter = tracing_subscriber::EnvFilter::try_from_default_env()
        .unwrap_or_else(|_| tracing_subscriber::EnvFilter::new("info"));
    tracing_subscriber::fmt().with_env_filter(filter).init();
}

async fn shutdown_signal() {
    let ctrl_c = async {
        tokio::signal::ctrl_c()
            .await
            .expect("failed to install Ctrl+C handler");
    };

    #[cfg(windows)]
    let close_console = async {
        tokio::signal::windows::ctrl_close()
            .expect("failed to install console close handler")
            .recv()
            .await;
    };

    #[cfg(not(windows))]
    let close_console = std::future::pending::<()>();

    tokio::select! {
        () = ctrl_c => tracing::info!("shutdown requested"),
        () = close_console => tracing::info!("console close requested"),
    }
}
