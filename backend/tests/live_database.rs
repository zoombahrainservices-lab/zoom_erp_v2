use std::sync::Arc;

use tower::ServiceExt;
use zoom_accounting_backend::{Config, DatabaseStatus, PgProbe, lazy_pool, router};

#[tokio::test]
#[ignore = "requires the local Zoom Accounting PostgreSQL service and application environment variables"]
async fn select_one_succeeds_against_local_postgres() {
    let config = Config::from_env().expect("application database environment is required");
    let probe = PgProbe::new(
        lazy_pool(&config),
        config.query_timeout,
        config.database.password().to_owned(),
    );
    assert_eq!(probe.check().await, DatabaseStatus::Reachable);

    let response = router(Arc::new(probe))
        .oneshot(
            axum::http::Request::builder()
                .uri("/db-health")
                .body(axum::body::Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(response.status(), axum::http::StatusCode::OK);
}
