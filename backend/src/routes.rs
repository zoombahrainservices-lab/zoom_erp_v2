use std::sync::Arc;

use axum::extract::State;
use axum::http::StatusCode;
use axum::routing::get;
use axum::{Json, Router};
use serde::Serialize;

use crate::db::{DatabaseProbe, DatabaseStatus};

#[derive(Clone)]
pub struct AppState {
    probe: Arc<dyn DatabaseProbe>,
}

#[derive(Serialize)]
struct StatusBody<'a> {
    status: &'a str,
}

pub fn router(probe: Arc<dyn DatabaseProbe>) -> Router {
    Router::new()
        .route("/health", get(health))
        .route("/db-health", get(db_health))
        .with_state(AppState { probe })
}

async fn health() -> Json<StatusBody<'static>> {
    Json(StatusBody { status: "ok" })
}

pub fn database_health_response(status: DatabaseStatus) -> (StatusCode, Json<serde_json::Value>) {
    match status {
        DatabaseStatus::Reachable => (StatusCode::OK, Json(serde_json::json!({ "status": "ok" }))),
        DatabaseStatus::Unavailable => (
            StatusCode::SERVICE_UNAVAILABLE,
            Json(serde_json::json!({ "error": "database_unavailable" })),
        ),
    }
}

async fn db_health(State(state): State<AppState>) -> (StatusCode, Json<serde_json::Value>) {
    database_health_response(state.probe.probe().await)
}

#[cfg(test)]
mod tests {
    use std::future::Future;
    use std::pin::Pin;
    use std::sync::Arc;
    use std::time::Duration;

    use axum::body::Body;
    use axum::http::{Request, StatusCode};
    use http_body_util::BodyExt;
    use tower::ServiceExt;

    use super::*;
    use crate::db::DatabaseStatus;

    #[derive(Clone, Copy)]
    struct FixedProbe(DatabaseStatus);

    impl DatabaseProbe for FixedProbe {
        fn probe(&self) -> Pin<Box<dyn Future<Output = DatabaseStatus> + Send + '_>> {
            let status = self.0;
            Box::pin(async move { status })
        }
    }

    async fn text(response: axum::response::Response) -> String {
        let bytes = response.into_body().collect().await.unwrap().to_bytes();
        String::from_utf8(bytes.to_vec()).unwrap()
    }

    #[tokio::test]
    async fn health_stays_available_when_the_database_probe_fails() {
        let app = router(Arc::new(FixedProbe(DatabaseStatus::Unavailable)));
        let response = app
            .oneshot(
                Request::builder()
                    .uri("/health")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::OK);
        assert!(
            !response
                .headers()
                .contains_key("access-control-allow-origin")
        );
        assert_eq!(text(response).await, r#"{"status":"ok"}"#);
    }

    #[tokio::test]
    async fn database_health_returns_ok_when_the_probe_succeeds() {
        let app = router(Arc::new(FixedProbe(DatabaseStatus::Reachable)));
        let response = app
            .oneshot(
                Request::builder()
                    .uri("/db-health")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::OK);
        assert_eq!(text(response).await, r#"{"status":"ok"}"#);
    }

    #[tokio::test]
    async fn database_health_returns_service_unavailable_when_the_probe_fails() {
        let app = router(Arc::new(FixedProbe(DatabaseStatus::Unavailable)));
        let response = app
            .oneshot(
                Request::builder()
                    .uri("/db-health")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::SERVICE_UNAVAILABLE);
        assert_eq!(text(response).await, r#"{"error":"database_unavailable"}"#);
    }

    #[tokio::test]
    async fn real_probe_failure_is_a_generic_service_unavailable_response() {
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
        let config = crate::config::Config::from_map(&vars).unwrap();
        let probe = crate::db::PgProbe::new(
            crate::db::lazy_pool(&config),
            config.query_timeout,
            config.database.password().to_owned(),
        );
        let started = std::time::Instant::now();
        let response = router(Arc::new(probe))
            .oneshot(
                Request::builder()
                    .uri("/db-health")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::SERVICE_UNAVAILABLE);
        let body = text(response).await;
        assert_eq!(body, r#"{"error":"database_unavailable"}"#);
        assert!(!body.contains("app-secret"));
        assert!(started.elapsed() < Duration::from_secs(3));
    }
}
