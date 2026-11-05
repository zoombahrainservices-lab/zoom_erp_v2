mod access;
mod admin_http;
mod api;
mod attachments;
mod attachments_http;
mod banking;
mod banking_http;
mod company_setup;
mod config;
mod corrections;
mod corrections_http;
mod db;
mod extract;
mod ledger;
mod ledger_http;
mod money;
mod numbering;
mod party_reconciliation;
mod password;
mod provision;
mod purchases;
mod purchases_http;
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

use std::sync::Arc;
use std::time::Duration;

use axum::http::{HeaderValue, Method, header};
use tokio::net::TcpListener;
use tower_http::cors::CorsLayer;

pub use api::router as api_router;
pub use attachments::{ManifestEntry, verify_restored_files};
pub use config::{Config, ConfigError, DatabaseConfig};
pub use db::{DatabaseProbe, DatabaseStatus, PgProbe, lazy_pool};
pub use provision::{
    ProvisionError, VerticalGrant, create_company, create_group, create_user, create_vertical,
    disable_user, grant_membership, link_company, migrate, revoke_membership,
};
pub use routes::router;
pub use state::{ApiState, isolated_api_state};
pub use token::hash_token;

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
    let app = browser_cors(api::router(state), &config.cors_origins);
    if !config.cors_origins.is_empty() {
        tracing::info!(
            origins = ?config.cors_origins,
            "browser cross-origin access is limited to the configured origins"
        );
    }
    let listener = TcpListener::bind(config.bind).await?;
    tracing::info!(%config.bind, database = %config.database.name, "backend listening");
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
