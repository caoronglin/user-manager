//! `GET /api/checkup`（管理体检聚合）集成测试：
//! capability 默认拒绝、按 RBAC 过滤快照 kind、manifest 总状态、只返回元数据不泄露快照内容。

use axum::body::Body;
use axum::http::{header, HeaderMap, Method, Request, StatusCode};
use serde_json::Value;
use tower::ServiceExt;

use umweb::auth::password;
use umweb::config::Config;
use umweb::http::build_router;
use umweb::state::AppState;
use umweb::store::user;

async fn make_app(seed: bool) -> (axum::Router, String) {
    let uniq = uuid::Uuid::new_v4();
    let snap = std::env::temp_dir().join(format!("umweb-checkup-snap-{uniq}"));
    std::fs::create_dir_all(&snap).unwrap();
    let db = std::env::temp_dir().join(format!("umweb-checkup-{uniq}.db"));
    let config = Config::for_tests(db, snap.clone());
    let state = AppState::init(config).await.expect("state");
    if seed {
        let conn = state.db.lock().unwrap();
        user::insert_user(
            &conn,
            "u-view",
            "viewer_user",
            "viewer",
            &password::hash_password("viewerpass").unwrap(),
        )
        .unwrap();
        user::insert_user(
            &conn,
            "u-admin",
            "admin_user",
            "web_admin",
            &password::hash_password("adminpass").unwrap(),
        )
        .unwrap();
    }
    (build_router(state), snap.to_string_lossy().to_string())
}

async fn send(
    app: axum::Router,
    method: Method,
    uri: &str,
    json_body: Option<&str>,
    cookie: Option<&str>,
) -> (StatusCode, String, HeaderMap) {
    let mut builder = Request::builder().method(method).uri(uri);
    if json_body.is_some() {
        builder = builder.header(header::CONTENT_TYPE, "application/json");
    }
    if let Some(cookie) = cookie {
        builder = builder.header(header::COOKIE, cookie);
    }
    let request = builder
        .body(Body::from(json_body.unwrap_or("").to_string()))
        .unwrap();
    let response = app.oneshot(request).await.unwrap();
    let status = response.status();
    let headers = response.headers().clone();
    let body = axum::body::to_bytes(response.into_body(), usize::MAX)
        .await
        .unwrap();
    (status, String::from_utf8_lossy(&body).to_string(), headers)
}

fn session_cookie_from(headers: &HeaderMap) -> String {
    headers
        .get_all(header::SET_COOKIE)
        .iter()
        .filter_map(|value| value.to_str().ok())
        .find(|cookie| cookie.starts_with("umweb_session="))
        .map(|cookie| cookie.split(';').next().unwrap_or("").to_string())
        .unwrap_or_default()
}

async fn login(app: &axum::Router, username: &str, password_plain: &str) -> String {
    let body =
        serde_json::json!({ "username": username, "password": password_plain }).to_string();
    let (status, response, headers) = send(
        app.clone(),
        Method::POST,
        "/api/auth/login",
        Some(&body),
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{response}");
    session_cookie_from(&headers)
}

fn now_unix() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_secs() as i64
}

fn timestamp_rfc3339(unix_secs: i64) -> String {
    let dt = time::OffsetDateTime::from_unix_timestamp(unix_secs).unwrap();
    dt.format(&time::format_description::well_known::Rfc3339)
        .unwrap_or_else(|_| "1970-01-01T00:00:00Z".to_string())
}

/// 与 `store::snapshot::default_threshold` 对齐：信封里的 threshold 必须与 kind 默认值一致，
/// 否则 SnapshotStore 会按「元数据不一致」fail closed 拒绝读取。
fn threshold_for(kind: &str) -> u64 {
    match kind {
        "system" | "resources" => 60,
        "users" | "quota" | "smb" => 300,
        "hosts" | "gpu" | "manifest" => 120,
        "logs" => 60,
        "reports" => 300,
        "audit-summary" => 30,
        _ => 300,
    }
}

/// 写入一个合法信封快照；`data` 里可以埋用来验证「只返回元数据」的标记。
fn write_snapshot(dir: &str, kind: &str, generated_at: &str, data: Value) {
    let env = serde_json::json!({
        "schema_version": 1,
        "protocol": "user-manager-snapshot-v1",
        "kind": kind,
        "generator": "user-manager",
        "source": "local",
        "generated_at": generated_at,
        "threshold_seconds": threshold_for(kind),
        "data": data,
    });
    std::fs::write(
        format!("{dir}/{kind}.json"),
        serde_json::to_vec_pretty(&env).unwrap(),
    )
    .unwrap();
}

fn write_manifest(dir: &str, generated_at: &str, overall: &str) {
    let env = serde_json::json!({
        "schema_version": 1,
        "protocol": "user-manager-snapshot-v1",
        "kind": "manifest",
        "generator": "user-manager",
        "source": "manifest",
        "generated_at": generated_at,
        "overall": overall,
        "snapshots": [
            {"kind": "users", "present": true, "fresh": true, "stale": false},
        ],
    });
    std::fs::write(
        format!("{dir}/manifest.json"),
        serde_json::to_vec_pretty(&env).unwrap(),
    )
    .unwrap();
}

fn kind_names(body: &str) -> Vec<String> {
    let value: Value = serde_json::from_str(body).unwrap();
    value["data"]["snapshots"]
        .as_array()
        .unwrap()
        .iter()
        .map(|entry| entry["kind"].as_str().unwrap_or_default().to_string())
        .collect()
}

#[tokio::test]
async fn requires_authentication_and_dashboard_capability() {
    let (app, _snap) = make_app(true).await;
    let (status, _body, _headers) =
        send(app.clone(), Method::GET, "/api/checkup", None, None).await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);

    // viewer 有 dashboard.read，但没有 audit.read → 200 且不含 audit-summary。
    let viewer = login(&app, "viewer_user", "viewerpass").await;
    let (status, body, _headers) = send(
        app.clone(),
        Method::GET,
        "/api/checkup",
        None,
        Some(&viewer),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let kinds = kind_names(&body);
    assert!(kinds.contains(&"system".to_string()));
    assert!(!kinds.contains(&"audit-summary".to_string()));

    // web_admin 有 audit.read → 汇总里包含 audit-summary。
    let admin = login(&app, "admin_user", "adminpass").await;
    let (_status, admin_body, _headers) =
        send(app.clone(), Method::GET, "/api/checkup", None, Some(&admin)).await;
    assert!(kind_names(&admin_body).contains(&"audit-summary".to_string()));

    // 只允许 GET。
    let (status, _body, _headers) =
        send(app.clone(), Method::POST, "/api/checkup", Some("{}"), Some(&admin)).await;
    assert_ne!(status, StatusCode::OK);
}

#[tokio::test]
async fn reports_version_uptime_and_manifest_overall() {
    let (app, snap) = make_app(true).await;
    let now = now_unix();
    write_manifest(&snap, &timestamp_rfc3339(now), "partial");
    let viewer = login(&app, "viewer_user", "viewerpass").await;

    let (status, body, _headers) =
        send(app.clone(), Method::GET, "/api/checkup", None, Some(&viewer)).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let value: Value = serde_json::from_str(&body).unwrap();
    assert_eq!(value["ok"], true);
    assert!(value["data"]["version"].is_string());
    assert!(value["data"]["uptime_seconds"].is_number());
    assert!(value["data"]["checked_at"].is_number());
    assert_eq!(value["data"]["manifest"]["overall"], "partial");
    assert_eq!(value["data"]["manifest"]["freshness"]["present"], true);
}

#[tokio::test]
async fn exposes_freshness_states_but_never_snapshot_contents() {
    let (app, snap) = make_app(true).await;
    let now = now_unix();
    write_snapshot(
        &snap,
        "users",
        &timestamp_rfc3339(now),
        serde_json::json!({ "users": [{ "username": "secret-home-marker" }], "count": 1 }),
    );
    // 10 分钟前的 system 快照：阈值 60 秒 → stale。
    write_snapshot(
        &snap,
        "system",
        &timestamp_rfc3339(now - 600),
        serde_json::json!({ "hostname": "marker-host", "ops": {} }),
    );
    let viewer = login(&app, "viewer_user", "viewerpass").await;

    let (status, body, _headers) =
        send(app.clone(), Method::GET, "/api/checkup", None, Some(&viewer)).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let value: Value = serde_json::from_str(&body).unwrap();
    let snapshots = value["data"]["snapshots"].as_array().unwrap();

    let users = snapshots
        .iter()
        .find(|entry| entry["kind"] == "users")
        .expect("users entry");
    assert_eq!(users["freshness"]["present"], true);
    assert_eq!(users["freshness"]["fresh"], true);

    let system = snapshots
        .iter()
        .find(|entry| entry["kind"] == "system")
        .expect("system entry");
    assert_eq!(system["freshness"]["present"], true);
    assert_eq!(system["freshness"]["stale"], true);
    assert!(system["freshness"]["age_seconds"].as_i64().unwrap_or(0) >= 600);

    // 未写入的 kind 显式 present=false（不伪装成有数据）。
    if let Some(quota) = snapshots
        .iter()
        .find(|entry| entry["kind"] == "quota")
    {
        assert_eq!(quota["freshness"]["present"], false);
    }

    // 只返回元数据：快照 data 里的标记绝不出现。
    assert!(!body.contains("secret-home-marker"));
    assert!(!body.contains("marker-host"));
}
