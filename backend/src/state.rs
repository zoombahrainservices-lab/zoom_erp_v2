use std::path::Path;
use std::sync::Arc;

use tokio::sync::Semaphore;
use uuid::Uuid;

use crate::attachments::{self, LocalAttachmentStore};
use crate::config::AuthSettings;
use crate::db::DatabaseProbe;

#[derive(Clone)]
pub struct ApiState {
    pub pool: sqlx::PgPool,
    pub auth: AuthSettings,
    pub hashes: Arc<Semaphore>,
    pub probe: Arc<dyn DatabaseProbe>,
    pub files: Arc<dyn attachments::AttachmentStore>,
    pub uploads: Arc<Semaphore>,
    pub previews: Arc<Semaphore>,
    pub max_attachment_bytes: usize,
    pub demonstration: bool,
}

impl ApiState {
    pub fn open(
        pool: sqlx::PgPool,
        auth: AuthSettings,
        probe: Arc<dyn DatabaseProbe>,
        directory: &Path,
        max_attachment_bytes: usize,
        upload_concurrency: usize,
    ) -> Result<Self, attachments::StoreError> {
        let files = LocalAttachmentStore::open(directory)?;
        let removed = crate::attachments::sweep_old_staging(&files);
        if removed > 0 {
            tracing::info!(removed, "old staging uploads removed");
        }
        let hash_concurrency = auth.hash_concurrency;
        Ok(Self {
            pool,
            auth,
            hashes: Arc::new(Semaphore::new(hash_concurrency)),
            probe,
            files: Arc::new(files),
            uploads: Arc::new(Semaphore::new(upload_concurrency.max(1))),
            previews: Arc::new(Semaphore::new(4)),
            max_attachment_bytes,
            demonstration: false,
        })
    }
}

pub fn isolated_api_state(
    pool: sqlx::PgPool,
    auth: AuthSettings,
    probe: Arc<dyn DatabaseProbe>,
) -> ApiState {
    let directory = std::env::temp_dir().join(format!("zoom-attachments-{}", Uuid::new_v4()));
    ApiState::open(
        pool,
        auth,
        probe,
        &directory,
        attachments::MAX_ATTACHMENT_BYTES,
        2,
    )
    .expect("isolated attachment directory")
}
