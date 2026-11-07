use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};

use axum::body::Body;
use axum::http::{Request, StatusCode};
use http_body_util::BodyExt;
use serde_json::Value;
use tower::ServiceExt;
use zoom_accounting_backend::{
    Config, PgProbe, api_router, base32_decode, create_user, lazy_pool, totp_sha256,
};

const PASSWORD: &str = "Test-Mfa-user-pass-1";

#[tokio::test]
#[ignore]
async fn remote_sign_in_requires_a_confirmed_authenticator() {
    let config = Config::from_env().expect("runtime configuration");
    assert_eq!(
        config.database.name, "zoom_accounting_test",
        "MFA tests refuse every database except zoom_accounting_test"
    );
    let migrator = {
        let migrator = Config::migrator_from_env().expect("migrator configuration");
        assert_eq!(migrator.database.name, "zoom_accounting_test");
        lazy_pool(&migrator)
    };
    sqlx::query("DELETE FROM users WHERE username = 'test.mfa'")
        .execute(&migrator)
        .await
        .unwrap();
    create_user(&migrator, "test.mfa", PASSWORD, false)
        .await
        .unwrap();

    let pool = lazy_pool(&config);
    let app = api_router(zoom_accounting_backend::isolated_api_state(
        pool.clone(),
        config.auth,
        Arc::new(PgProbe::new(
            pool,
            config.query_timeout,
            config.database.password().to_owned(),
        )),
    ));

    let (status, body) = login(&app, "test.mfa", PASSWORD, false).await;
    assert_eq!(status, StatusCode::OK);
    let local: Value = serde_json::from_str(&body).unwrap();
    assert!(local["token"].as_str().unwrap().len() > 20);
    assert!(local.get("mfa_required").is_none());
    assert!(!body.contains(PASSWORD));

    let (status, body) = login(&app, "test.mfa", "not-the-password", true).await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);
    assert_eq!(body, r#"{"error":"invalid_credentials"}"#);

    let (status, body) = login(&app, "test.mfa", PASSWORD, true).await;
    assert_eq!(status, StatusCode::FORBIDDEN);
    assert_eq!(body, r#"{"error":"mfa_enrollment_required"}"#);
    assert!(!body.contains("token"));

    let (status, local_body) = login(&app, "test.mfa", PASSWORD, false).await;
    assert_eq!(status, StatusCode::OK);
    let token = serde_json::from_str::<Value>(&local_body).unwrap()["token"]
        .as_str()
        .unwrap()
        .to_owned();

    let (status, body) = send(
        &app,
        Request::builder()
            .method("POST")
            .uri("/session/mfa")
            .header("authorization", format!("Bearer {token}"))
            .header("x-zoom-access", "remote")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(status, StatusCode::UNAUTHORIZED, "{body}");
    assert_eq!(body, r#"{"error":"remote_sign_in_required"}"#);

    let (status, body) = send(
        &app,
        Request::builder()
            .method("POST")
            .uri("/session/mfa")
            .header("authorization", format!("Bearer {token}"))
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    let enrollment: Value = serde_json::from_str(&body).unwrap();
    let secret = base32_decode(enrollment["secret"].as_str().unwrap()).unwrap();
    assert!(body.contains("otpauth://totp/"));
    assert!(!body.contains(PASSWORD));

    let code = format!(
        "{:06}",
        totp_sha256(
            &secret,
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_secs()
        )
    );
    let (status, body) = send(
        &app,
        Request::builder()
            .method("POST")
            .uri("/session/mfa/confirm")
            .header("authorization", format!("Bearer {token}"))
            .header("content-type", "application/json")
            .body(Body::from(format!(r#"{{"code":"{code}"}}"#)))
            .unwrap(),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let confirmed: Value = serde_json::from_str(&body).unwrap();
    let recovery = confirmed["recovery_codes"][0].as_str().unwrap().to_owned();
    assert_eq!(confirmed["recovery_codes"].as_array().unwrap().len(), 8);

    let (status, body) = login(&app, "test.mfa", PASSWORD, true).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let challenge_body: Value = serde_json::from_str(&body).unwrap();
    assert_eq!(challenge_body["mfa_required"], true);
    assert!(challenge_body.get("token").is_none());
    let challenge = challenge_body["challenge"].as_str().unwrap();

    let (status, body) = finish(&app, challenge, "000000").await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);
    assert_eq!(body, r#"{"error":"invalid_code"}"#);

    let code = format!(
        "{:06}",
        totp_sha256(
            &secret,
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_secs()
        )
    );
    let (status, body) = finish(&app, challenge, &code).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let session: Value = serde_json::from_str(&body).unwrap();
    let remote_token = session["token"].as_str().unwrap();
    let companies = send(
        &app,
        Request::builder()
            .method("GET")
            .uri("/companies")
            .header("authorization", format!("Bearer {remote_token}"))
            .header("x-zoom-access", "remote")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(companies.0, StatusCode::OK);

    let local_remote = send(
        &app,
        Request::builder()
            .method("GET")
            .uri("/companies")
            .header("authorization", format!("Bearer {token}"))
            .header("x-zoom-access", "remote")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(
        local_remote.0,
        StatusCode::UNAUTHORIZED,
        "{}",
        local_remote.1
    );
    assert!(local_remote.1.contains("remote_sign_in_required"));

    let forged = send(
        &app,
        Request::builder()
            .method("GET")
            .uri("/companies")
            .header("authorization", format!("Bearer {token}"))
            .header("x-zoom-access", "local")
            .header("x-forwarded-for", "203.0.113.9")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(forged.0, StatusCode::UNAUTHORIZED, "{}", forged.1);
    assert!(forged.1.contains("remote_sign_in_required"));

    let cloudflare = send(
        &app,
        Request::builder()
            .method("GET")
            .uri("/companies")
            .header("authorization", format!("Bearer {token}"))
            .header("x-zoom-access", "local")
            .header("cf-ray", "forged")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(cloudflare.0, StatusCode::UNAUTHORIZED, "{}", cloudflare.1);

    let still_local = send(
        &app,
        Request::builder()
            .method("GET")
            .uri("/companies")
            .header("authorization", format!("Bearer {token}"))
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(still_local.0, StatusCode::OK, "{}", still_local.1);

    sqlx::query(
        "UPDATE sessions SET revoked_at = now()
         WHERE user_id = (SELECT id FROM users WHERE username = 'test.mfa')
           AND token_hash <> $1",
    )
    .bind(zoom_accounting_backend::hash_token(remote_token).as_slice())
    .execute(&migrator)
    .await
    .unwrap();
    let revoked_remote = send(
        &app,
        Request::builder()
            .method("GET")
            .uri("/companies")
            .header("authorization", format!("Bearer {remote_token}"))
            .header("x-zoom-access", "remote")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(revoked_remote.0, StatusCode::OK, "{}", revoked_remote.1);
    sqlx::query("UPDATE sessions SET revoked_at = now() WHERE user_id = (SELECT id FROM users WHERE username = 'test.mfa')")
        .execute(&migrator)
        .await
        .unwrap();
    let revoked = send(
        &app,
        Request::builder()
            .method("GET")
            .uri("/companies")
            .header("authorization", format!("Bearer {remote_token}"))
            .header("x-zoom-access", "remote")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(revoked.0, StatusCode::UNAUTHORIZED, "{}", revoked.1);

    let (status, body) = login(&app, "test.mfa", PASSWORD, true).await;
    let challenge = serde_json::from_str::<Value>(&body).unwrap()["challenge"]
        .as_str()
        .unwrap()
        .to_owned();
    assert_eq!(status, StatusCode::OK);
    let (status, body) = finish(&app, &challenge, &recovery).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let (status, body) = login(&app, "test.mfa", PASSWORD, false).await;
    let challenge = serde_json::from_str::<Value>(&body).unwrap()["challenge"]
        .as_str()
        .unwrap()
        .to_owned();
    assert_eq!(status, StatusCode::OK);
    let (status, body) = finish(&app, &challenge, &recovery).await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);
    assert_eq!(body, r#"{"error":"invalid_code"}"#);

    sqlx::query("DELETE FROM users WHERE username = 'test.mfa'")
        .execute(&migrator)
        .await
        .unwrap();
}

async fn login(
    app: &axum::Router,
    username: &str,
    password: &str,
    remote: bool,
) -> (StatusCode, String) {
    let mut builder = Request::builder()
        .method("POST")
        .uri("/login")
        .header("content-type", "application/json");
    if remote {
        builder = builder.header("x-zoom-access", "remote");
    }
    let body = serde_json::json!({ "username": username, "password": password }).to_string();
    send(app, builder.body(Body::from(body)).unwrap()).await
}

async fn finish(app: &axum::Router, challenge: &str, code: &str) -> (StatusCode, String) {
    let body = serde_json::json!({ "challenge": challenge, "code": code }).to_string();
    send(
        app,
        Request::builder()
            .method("POST")
            .uri("/login/mfa")
            .header("content-type", "application/json")
            .body(Body::from(body))
            .unwrap(),
    )
    .await
}

async fn send(app: &axum::Router, request: Request<Body>) -> (StatusCode, String) {
    let response = app.clone().oneshot(request).await.unwrap();
    let status = response.status();
    let bytes = response.into_body().collect().await.unwrap().to_bytes();
    (status, String::from_utf8(bytes.to_vec()).unwrap())
}
