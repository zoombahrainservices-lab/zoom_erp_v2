use std::sync::Arc;

use axum::body::Body;
use axum::http::{Request, StatusCode};
use http_body_util::BodyExt;
use serde_json::{Value, json};
use sqlx::PgPool;
use tower::ServiceExt;
use uuid::Uuid;
use zoom_accounting_backend::{
    Config, PgProbe, VerticalGrant, api_router, create_company, create_user, grant_membership,
    lazy_pool,
};

#[tokio::test]
#[ignore = "requires the migrated zoom_accounting_test database"]
async fn notes_activities_and_history_follow_record_access() {
    let migrator = migrator_pool();
    reset(&migrator).await;
    create_company(&migrator, "Test Records Trading")
        .await
        .unwrap();
    let company = company_id(&migrator, "Test Records Trading").await;
    let mut verticals = Vec::new();
    for (code, name) in [("EVN", "Zoom Events"), ("RLE", "Zoom Real Estate")] {
        let id: Uuid = sqlx::query_scalar(
            "INSERT INTO business_verticals (company_id, code, name) VALUES ($1, $2, $3) RETURNING id",
        )
        .bind(company)
        .bind(code)
        .bind(name)
        .fetch_one(&migrator)
        .await
        .unwrap();
        verticals.push(id);
    }
    for (user, role, grant) in [
        ("records.admin", "company_administrator", VerticalGrant::All),
        (
            "records.accountant",
            "accountant",
            VerticalGrant::Selected(vec!["RLE".to_owned()]),
        ),
        ("records.viewer", "viewer", VerticalGrant::All),
    ] {
        create_user(&migrator, user, &format!("{user}-pass"), false)
            .await
            .unwrap();
        grant_membership(&migrator, user, "Test Records Trading", role, &grant)
            .await
            .unwrap();
    }
    create_user(
        &migrator,
        "records.outsider",
        "records.outsider-pass",
        false,
    )
    .await
    .unwrap();
    let outsider_id: Uuid =
        sqlx::query_scalar("SELECT id FROM users WHERE username = 'records.outsider'")
            .fetch_one(&migrator)
            .await
            .unwrap();
    let app = app(test_config());
    let admin = sign_in(&app, "records.admin", "records.admin-pass").await;
    let accountant = sign_in(&app, "records.accountant", "records.accountant-pass").await;
    let viewer = sign_in(&app, "records.viewer", "records.viewer-pass").await;
    let accountant_id: Uuid =
        sqlx::query_scalar("SELECT id FROM users WHERE username = 'records.accountant'")
            .fetch_one(&migrator)
            .await
            .unwrap();

    let job = ok(
        &app,
        "POST",
        &format!("/companies/{company}/jobs"),
        &admin,
        Some(
            &json!({"code": "REC-1", "name": "Events job", "vertical_id": verticals[0]})
                .to_string(),
        ),
    )
    .await;
    let job_id = job["job"]["id"].as_str().unwrap().to_owned();
    let organization = ok(
        &app,
        "POST",
        &format!("/companies/{company}/organizations"),
        &admin,
        Some(
            &json!({
                "name": "Records Customer",
                "is_customer": true,
                "is_supplier": false,
                "billing_address": "Manama",
                "tax_identifier": "200000001",
                "phone": "",
                "email": "",
                "duplicate_confirmed": true
            })
            .to_string(),
        ),
    )
    .await;
    let organization_id = organization["id"].as_str().unwrap().to_owned();
    let job_record = format!("/companies/{company}/records/job/{job_id}");
    let party_record = format!("/companies/{company}/records/organization/{organization_id}");

    // Notes: written by members who can write, read by anyone who sees the record.
    let note = ok(
        &app,
        "POST",
        &format!("{job_record}/notes"),
        &admin,
        Some(&json!({"body": "  Call the venue  "}).to_string()),
    )
    .await;
    assert_eq!(note["note"]["body"], "Call the venue");
    let notes = ok(&app, "GET", &format!("{job_record}/notes"), &viewer, None).await;
    assert_eq!(notes["notes"][0]["author"]["username"], "records.admin");
    let refused = call(
        &app,
        "POST",
        &format!("{job_record}/notes"),
        &viewer,
        Some(&json!({"body": "No"}).to_string()),
    )
    .await;
    assert_eq!(refused.0, StatusCode::FORBIDDEN, "{}", refused.1);
    let hidden = call(
        &app,
        "GET",
        &format!("{job_record}/notes"),
        &accountant,
        None,
    )
    .await;
    assert_eq!(hidden.0, StatusCode::NOT_FOUND, "{}", hidden.1);
    let hidden_write = call(
        &app,
        "POST",
        &format!("{job_record}/notes"),
        &accountant,
        Some(&json!({"body": "Hidden"}).to_string()),
    )
    .await;
    assert_eq!(hidden_write.0, StatusCode::NOT_FOUND);
    let empty = call(
        &app,
        "POST",
        &format!("{job_record}/notes"),
        &admin,
        Some(&json!({"body": "   "}).to_string()),
    )
    .await;
    assert_eq!(empty.0, StatusCode::UNPROCESSABLE_ENTITY);
    let unknown_kind = call(
        &app,
        "GET",
        &format!("/companies/{company}/records/warehouse/{job_id}/notes"),
        &admin,
        None,
    )
    .await;
    assert_eq!(unknown_kind.0, StatusCode::NOT_FOUND);
    let missing = call(
        &app,
        "GET",
        &format!("/companies/{company}/records/job/{}/notes", Uuid::new_v4()),
        &admin,
        None,
    )
    .await;
    assert_eq!(missing.0, StatusCode::NOT_FOUND);
    let party_notes = call(
        &app,
        "GET",
        &format!("{party_record}/notes"),
        &accountant,
        None,
    )
    .await;
    assert_eq!(party_notes.0, StatusCode::OK, "{}", party_notes.1);

    // Activities.
    let no_due = call(
        &app,
        "POST",
        &format!("{party_record}/activities"),
        &admin,
        Some(
            &json!({"summary": "Chase payment", "due_date": "", "assigned_to": accountant_id})
                .to_string(),
        ),
    )
    .await;
    assert_eq!(no_due.0, StatusCode::UNPROCESSABLE_ENTITY);
    let stranger = call(
        &app,
        "POST",
        &format!("{party_record}/activities"),
        &admin,
        Some(&json!({"summary": "Chase payment", "due_date": "2026-01-05", "assigned_to": outsider_id}).to_string()),
    )
    .await;
    assert_eq!(stranger.0, StatusCode::UNPROCESSABLE_ENTITY);
    assert!(stranger.1.contains("assignee_not_member"));
    let activity = ok(
        &app,
        "POST",
        &format!("{party_record}/activities"),
        &admin,
        Some(&json!({"summary": "Chase payment", "due_date": "2026-01-05", "note": "Twice overdue", "assigned_to": accountant_id}).to_string()),
    )
    .await;
    assert_eq!(activity["activity"]["state"], "open");
    assert_eq!(
        activity["activity"]["assigned_to"]["username"],
        "records.accountant"
    );
    let job_activity = ok(
        &app,
        "POST",
        &format!("{job_record}/activities"),
        &admin,
        Some(&json!({"summary": "Book crew", "due_date": "2026-01-06", "assigned_to": accountant_id}).to_string()),
    )
    .await;
    let mine = ok(
        &app,
        "GET",
        &format!("/companies/{company}/activities?assigned=me&state=open"),
        &accountant,
        None,
    )
    .await;
    let mine = mine["activities"].as_array().unwrap();
    assert_eq!(mine.len(), 1, "a hidden record's activity is not listed");
    assert_eq!(mine[0]["record_label"], "Records Customer");
    assert_eq!(mine[0]["record_kind"], "organization");
    let listed = ok(
        &app,
        "GET",
        &format!("{party_record}/activities"),
        &viewer,
        None,
    )
    .await;
    assert_eq!(listed["activities"].as_array().unwrap().len(), 1);

    let activity_id = activity["activity"]["id"].as_str().unwrap();
    let done = ok(
        &app,
        "POST",
        &format!("/companies/{company}/activities/{activity_id}/done"),
        &accountant,
        Some("{}"),
    )
    .await;
    assert_eq!(done["activity"]["state"], "done");
    assert_eq!(
        done["activity"]["finished_by"]["username"],
        "records.accountant"
    );
    let again = call(
        &app,
        "POST",
        &format!("/companies/{company}/activities/{activity_id}/cancel"),
        &accountant,
        Some("{}"),
    )
    .await;
    assert_eq!(again.0, StatusCode::CONFLICT);
    let hidden_cancel = call(
        &app,
        "POST",
        &format!(
            "/companies/{company}/activities/{}/cancel",
            job_activity["activity"]["id"].as_str().unwrap()
        ),
        &accountant,
        Some("{}"),
    )
    .await;
    assert_eq!(hidden_cancel.0, StatusCode::NOT_FOUND);
    let cancelled = ok(
        &app,
        "POST",
        &format!(
            "/companies/{company}/activities/{}/cancel",
            job_activity["activity"]["id"].as_str().unwrap()
        ),
        &admin,
        Some("{}"),
    )
    .await;
    assert_eq!(cancelled["activity"]["state"], "cancelled");
    let open = ok(
        &app,
        "GET",
        &format!("/companies/{company}/activities?assigned=me&state=open"),
        &accountant,
        None,
    )
    .await;
    assert!(open["activities"].as_array().unwrap().is_empty());
    let direct = sqlx::query("DELETE FROM record_notes")
        .execute(&lazy_pool(&test_config()))
        .await;
    assert!(direct.is_err(), "the runtime role cannot delete notes");

    // History: administrators and accountants who can see the record.
    let job_history = ok(&app, "GET", &format!("{job_record}/history"), &admin, None).await;
    let job_events: Vec<&str> = job_history["events"]
        .as_array()
        .unwrap()
        .iter()
        .map(|event| event["event_type"].as_str().unwrap())
        .collect();
    for expected in [
        "job_created",
        "record_note_added",
        "record_activity_added",
        "record_activity_cancelled",
    ] {
        assert!(
            job_events.contains(&expected),
            "{expected} missing from {job_events:?}"
        );
    }
    assert_eq!(
        job_history["events"][0]["actor"]["username"],
        "records.admin"
    );
    let party_history = ok(
        &app,
        "GET",
        &format!("{party_record}/history"),
        &accountant,
        None,
    )
    .await;
    let party_events: Vec<&str> = party_history["events"]
        .as_array()
        .unwrap()
        .iter()
        .map(|event| event["event_type"].as_str().unwrap())
        .collect();
    assert!(party_events.contains(&"record_activity_added"));
    assert!(party_events.contains(&"record_activity_done"));
    assert!(!party_events.contains(&"record_note_added"));
    let viewer_history = call(&app, "GET", &format!("{job_record}/history"), &viewer, None).await;
    assert_eq!(viewer_history.0, StatusCode::FORBIDDEN);
    let hidden_history = call(
        &app,
        "GET",
        &format!("{job_record}/history"),
        &accountant,
        None,
    )
    .await;
    assert_eq!(hidden_history.0, StatusCode::NOT_FOUND);
}

fn test_config() -> Config {
    let config = Config::from_env().expect("runtime configuration");
    assert_eq!(config.database.name, "zoom_accounting_test");
    config
}

fn migrator_pool() -> PgPool {
    let config = Config::migrator_from_env().expect("migrator configuration");
    assert_eq!(config.database.name, "zoom_accounting_test");
    lazy_pool(&config)
}

fn app(config: Config) -> axum::Router {
    let pool = lazy_pool(&config);
    api_router(zoom_accounting_backend::isolated_api_state(
        pool.clone(),
        config.auth,
        Arc::new(PgProbe::new(
            pool,
            config.query_timeout,
            config.database.password().to_owned(),
        )),
    ))
}

async fn reset(pool: &PgPool) {
    let companies = "(SELECT id FROM companies WHERE name LIKE 'Test Records %')";
    for table in ["record_notes", "record_activities", "jobs"] {
        sqlx::query(sqlx::AssertSqlSafe(format!(
            "DELETE FROM {table} WHERE company_id IN {companies}"
        )))
        .execute(pool)
        .await
        .unwrap();
    }
    sqlx::query("DELETE FROM companies WHERE name LIKE 'Test Records %'")
        .execute(pool)
        .await
        .unwrap();
    sqlx::query("DELETE FROM users WHERE username LIKE 'records.%'")
        .execute(pool)
        .await
        .unwrap();
}

async fn sign_in(app: &axum::Router, username: &str, password: &str) -> String {
    let (status, body) = call(
        app,
        "POST",
        "/login",
        "",
        Some(&json!({"username": username, "password": password}).to_string()),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    serde_json::from_str::<Value>(&body).unwrap()["token"]
        .as_str()
        .unwrap()
        .to_owned()
}

async fn company_id(pool: &PgPool, name: &str) -> Uuid {
    sqlx::query_scalar("SELECT id FROM companies WHERE name = $1")
        .bind(name)
        .fetch_one(pool)
        .await
        .unwrap()
}

async fn ok(app: &axum::Router, method: &str, uri: &str, token: &str, body: Option<&str>) -> Value {
    let (status, body) = call(app, method, uri, token, body).await;
    assert_eq!(status, StatusCode::OK, "{uri} {body}");
    serde_json::from_str(&body).unwrap()
}

async fn call(
    app: &axum::Router,
    method: &str,
    uri: &str,
    token: &str,
    body: Option<&str>,
) -> (StatusCode, String) {
    let mut request = Request::builder()
        .method(method)
        .uri(uri)
        .header("content-type", "application/json");
    if !token.is_empty() {
        request = request.header("authorization", format!("Bearer {token}"));
    }
    let response = app
        .clone()
        .oneshot(
            request
                .body(Body::from(body.unwrap_or("").to_owned()))
                .unwrap(),
        )
        .await
        .unwrap();
    let status = response.status();
    let bytes = response.into_body().collect().await.unwrap().to_bytes();
    (status, String::from_utf8_lossy(&bytes).into_owned())
}
