use std::sync::Arc;

use tokio::sync::Semaphore;

use crate::config::AuthSettings;
use crate::db::DatabaseProbe;

#[derive(Clone)]
pub struct ApiState {
    pub pool: sqlx::PgPool,
    pub auth: AuthSettings,
    pub hashes: Arc<Semaphore>,
    pub probe: Arc<dyn DatabaseProbe>,
}
