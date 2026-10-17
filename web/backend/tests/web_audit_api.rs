//! `GET /api/web-audit` 只读查询 API 集成测试。
//!
//! 覆盖：capability 默认拒绝、固定分页（id DESC + next_cursor）、result/route_name 过滤、
//! 参数校验，以及「session_hash 只下发前 12 位、绝不泄露完整哈希/密码」的脱敏红线。

use axum::body::Body;
use axum::http::{header, HeaderMap, Method, Request, StatusCode};
use rusqlite::Connection;
use serde_json::Value;
use tower::ServiceExt;

use umweb::auth::password;
use umweb::config::Config;
use umweb::http::build_router;
use umweb::state::AppState;
use umweb::store::user;

const ADMIN_PASSWORD: &str = "adminpass";
const VIEWER_PASSWORD: &str = "viewpass";
/// 一个完整的 64 位十六进制会话哈希：API 只能返回其前 12 位。
const FULL_SESSION_HASH: &str =
    "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
const SEED_ROUTE: &str = "TEST /seed";
const SEED_ROUTE_QUERY: &str = "TEST%20/seed";

async fn make_app_with_db() -> (axum::Router, std::path::PathBuf) {
    let uniq = uuid::Uuid::new_v4();
    let snap = std::env::temp_dir().join(format!("umweb-web-audit-api-snap-{uniq}"));
    std::fs::create_dir_all(&snap).unwrap();
    let db = std::env::temp_dir().join(format!("umweb-web-audit-api-{uniq}.db"));
    let config = Config::for_tests(db.clone(), snap);
    let state = AppState::init(config).await.expect("state");
    {
        let conn = state.db.lock().unwrap();
        user::insert_user(
            &conn,
            "u-admin",
            "admin_user",
            "web_admin",
            &password::hash_password(ADMIN_PASSWORD).unwrap(),
        )
        .unwrap();
        user::insert_user(
            &conn,
            "u-view",
            "view_user",
            "viewer",
            &password::hash_password(VIEWER_PASSWORD).unwrap(),
        )
        .unwrap();
    }
    (build_router(state), db)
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

fn get(app: &axum::Router, uri: &str, cookie: &str) -> impl std::future::Future<Output = (StatusCode, String)> {
    let app = app.clone();
    let cookie = cookie.to_string();
    let uri = uri.to_string();
    async move {
        let (status, body, _headers) = send(app, Method::GET, &uri, None, Some(&cookie)).await;
        (status, body)
    }
}

/// 直接向测试 DB 写入固定审计行；`id` 自增，先插入的行更旧。
fn seed_rows(db: &std::path::Path) {
    let conn = Connection::open(db).unwrap();
    let rows = [
        ("POST /api/auth/login", "success", None),
        (SEED_ROUTE, "denied", None),
        (SEED_ROUTE, "success", Some("short-hash")),
        (SEED_ROUTE, "failed", None),
        (SEED_ROUTE, "throttled", Some(FULL_SESSION_HASH)),
    ];
    for (route, result, hash) in rows {
        conn.execute(
            "INSERT INTO web_audit (request_id, ts, web_user_id, session_hash, source_ip, method, route_name, capability, target, result)
             VALUES (?1, ?2, ?3, ?4, 'unknown', 'POST', ?5, 'settings.manage', 'web-user', ?6)",
            rusqlite::params![
                "11111111-2222-3333-4444-555555555555",
                1_700_000_000_i64,
                "u-admin",
                hash,
                route,
                result,
            ],
        )
        .unwrap();
    }
}

fn items(body: &str) -> Vec<Value> {
    let value: Value = serde_json::from_str(body).unwrap();
    assert_eq!(value["ok"], true);
    value["data"]["items"].as_array().cloned().unwrap_or_default()
}

#[tokio::test]
async fn requires_settings_manage_and_authentication() {
    let (app, db) = make_app_with_db().await;
    seed_rows(&db);

    // 无会话 → 401。
    let (status, _body, _headers) = send(
        app.clone(),
        Method::GET,
        "/api/web-audit",
        None,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);

    // viewer 无 settings.manage → 403。
    let viewer = login(&app, "view_user", VIEWER_PASSWORD).await;
    let (status, _body) = get(&app, "/api/web-audit", &viewer).await;
    assert_eq!(status, StatusCode::FORBIDDEN);
}

#[tokio::test]
async fn paginates_newest_first_and_masks_the_session_hash() {
    let (app, db) = make_app_with_db().await;
    seed_rows(&db);
    let cookie = login(&app, "admin_user", ADMIN_PASSWORD).await;

    // 只看种子行，避免登录本身写入的审计行干扰计数。
    let (status, body) = get(
        &app,
        &format!("/api/web-audit?route_name={SEED_ROUTE_QUERY}&limit=2"),
        &cookie,
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let page1 = items(&body);
    assert_eq!(page1.len(), 2);
    // id DESC：最新插入的 throttled 行在前。
    assert_eq!(page1[0]["result"], "throttled");
    assert_eq!(page1[1]["result"], "failed");
    let next_cursor = serde_json::from_str::<Value>(&body).unwrap()["data"]["next_cursor"]
        .as_i64()
        .expect("next_cursor present");
    assert!(next_cursor > 0);

    // 完整 64 位 hash 绝不出现；只返回前 12 位。
    assert!(!body.contains(FULL_SESSION_HASH));
    assert_eq!(
        page1[0]["session_hash"].as_str().unwrap_or_default(),
        &FULL_SESSION_HASH[..12]
    );
    assert_eq!(page1[0]["session_hash"].as_str().unwrap().len(), 12);
    // 短 hash 原样保留（≤12）且没有别的敏感字段。
    assert_eq!(page1[1]["session_hash"], serde_json::json!(null));
    let mut keys: Vec<&str> = page1[0].as_object().unwrap().keys().map(String::as_str).collect();
    keys.sort_unstable();
    assert_eq!(
        keys,
        [
            "capability",
            "id",
            "method",
            "request_id",
            "result",
            "route_name",
            "session_hash",
            "source_ip",
            "target",
            "ts",
            "web_user_id",
        ]
    );

    // 第二页：cursor_id 之后（更旧）的行。
    let (status, body2) = get(
        &app,
        &format!("/api/web-audit?route_name={SEED_ROUTE_QUERY}&limit=2&cursor_id={next_cursor}"),
        &cookie,
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body2}");
    let page2 = items(&body2);
    assert_eq!(page2.len(), 2);
    assert_eq!(page2[0]["result"], "success");
    assert_eq!(page2[1]["result"], "denied");
}

#[tokio::test]
async fn filters_by_result_and_route_name() {
    let (app, db) = make_app_with_db().await;
    seed_rows(&db);
    let cookie = login(&app, "admin_user", ADMIN_PASSWORD).await;

    let (status, body) = get(
        &app,
        &format!("/api/web-audit?route_name={SEED_ROUTE_QUERY}&result=denied"),
        &cookie,
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let denied = items(&body);
    assert_eq!(denied.len(), 1);
    assert_eq!(denied[0]["result"], "denied");
    assert_eq!(denied[0]["route_name"], SEED_ROUTE);

    // 登录成功会写一条 route_name=POST /api/auth/login 的审计行。
    let (status, body) = get(
        &app,
        "/api/web-audit?route_name=POST%20/api/auth/login&result=success",
        &cookie,
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let login_rows = items(&body);
    assert!(!login_rows.is_empty(), "login success must be audited");
    assert!(login_rows
        .iter()
        .all(|row| row["route_name"] == "POST /api/auth/login"));
}

#[tokio::test]
async fn rejects_invalid_query_parameters() {
    let (app, db) = make_app_with_db().await;
    seed_rows(&db);
    let cookie = login(&app, "admin_user", ADMIN_PASSWORD).await;

    for uri in [
        "/api/web-audit?limit=0",
        "/api/web-audit?limit=201",
        "/api/web-audit?cursor_id=-1",
        "/api/web-audit?result=bogus",
        "/api/web-audit?unknown=1",
    ] {
        let (status, body) = get(&app, uri, &cookie).await;
        assert_eq!(status, StatusCode::BAD_REQUEST, "{uri}: {body}");
        assert!(!body.contains("adminpass"));
    }

    let too_long = "x".repeat(129);
    let (status, _body) = get(&app, &format!("/api/web-audit?route_name={too_long}"), &cookie).await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
}

#[tokio::test]
async fn empty_filters_are_treated_as_absent() {
    let (app, db) = make_app_with_db().await;
    seed_rows(&db);
    let cookie = login(&app, "admin_user", ADMIN_PASSWORD).await;

    let (status, body) = get(
        &app,
        &format!("/api/web-audit?route_name={SEED_ROUTE_QUERY}&result=&limit=50"),
        &cookie,
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(items(&body).len(), 4);
}
