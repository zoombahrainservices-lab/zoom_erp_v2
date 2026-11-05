use std::future::Future;
use std::pin::Pin;
use std::time::Duration;

use sqlx::PgPool;
use sqlx::postgres::{PgConnectOptions, PgPoolOptions, PgSslMode};

use crate::config::{Config, redact_secret};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DatabaseStatus {
    Reachable,
    Unavailable,
}

pub trait DatabaseProbe: Send + Sync {
    fn probe(&self) -> Pin<Box<dyn Future<Output = DatabaseStatus> + Send + '_>>;
}

#[derive(Clone)]
pub struct PgProbe {
    pool: PgPool,
    query_timeout: Duration,
    password: String,
}

impl PgProbe {
    pub fn new(pool: PgPool, query_timeout: Duration, password: String) -> Self {
        Self {
            pool,
            query_timeout,
            password,
        }
    }

    pub async fn check(&self) -> DatabaseStatus {
        let query = sqlx::query("SELECT 1").fetch_one(&self.pool);
        match tokio::time::timeout(self.query_timeout, query).await {
            Ok(Ok(_)) => DatabaseStatus::Reachable,
            Ok(Err(error)) => {
                tracing::warn!(
                    error = %redact_secret(&error.to_string(), &self.password),
                    "database health check failed"
                );
                DatabaseStatus::Unavailable
            }
            Err(_) => {
                tracing::warn!(
                    timeout_secs = self.query_timeout.as_secs(),
                    "database health check timed out"
                );
                DatabaseStatus::Unavailable
            }
        }
    }
}

impl DatabaseProbe for PgProbe {
    fn probe(&self) -> Pin<Box<dyn Future<Output = DatabaseStatus> + Send + '_>> {
        Box::pin(self.check())
    }
}

pub fn lazy_pool(config: &Config) -> PgPool {
    let options = PgConnectOptions::new()
        .host(&config.database.host)
        .port(config.database.port)
        .username(&config.database.user)
        .password(config.database.password())
        .database(&config.database.name)
        .ssl_mode(PgSslMode::Disable);
    PgPoolOptions::new()
        .max_connections(5)
        .min_connections(0)
        .acquire_timeout(config.connect_timeout)
        .connect_lazy_with(options)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn closed_local_port_is_unavailable_within_the_timeout() {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        drop(listener);

        let vars = std::collections::HashMap::from([
            ("DATABASE_HOST".to_owned(), "127.0.0.1".to_owned()),
            ("DATABASE_PORT".to_owned(), port.to_string()),
            ("DATABASE_NAME".to_owned(), "zoom_accounting".to_owned()),
            ("DATABASE_USER".to_owned(), "zoom_app".to_owned()),
            ("DATABASE_PASSWORD".to_owned(), "app-secret".to_owned()),
            (
                "SESSION_MAC_KEY".to_owned(),
                "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff".to_owned(),
            ),
            ("DATABASE_CONNECT_TIMEOUT_SECS".to_owned(), "1".to_owned()),
            ("DATABASE_QUERY_TIMEOUT_SECS".to_owned(), "2".to_owned()),
        ]);
        let config = Config::from_map(&vars).unwrap();
        let started = std::time::Instant::now();
        let status = PgProbe::new(
            lazy_pool(&config),
            config.query_timeout,
            config.database.password().to_owned(),
        )
        .check()
        .await;
        assert_eq!(status, DatabaseStatus::Unavailable);
        assert!(started.elapsed() < config.query_timeout + Duration::from_secs(1));
    }
}
