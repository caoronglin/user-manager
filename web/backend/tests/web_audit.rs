//! Web 自身审计（`web_audit`）集成测试。
//!
//! 覆盖：登录成功/失败、注销、MFA、API Token、Web 用户管理的固定事件写入，
//! 以及「审计表里绝不出现密码 / TOTP code / API Token 明文 / CSRF token」的红线断言。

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

/// 测试用凭据：足够随机，保证在审计整行文本里不可能巧合出现。
const ADMIN_PASSWORD: &str = "adminpass";
const VIEWER_PASSWORD: &str = "viewpass";
const NEW_USER_PASSWORD: &str = "audit-Only-Passw0rd!";

async fn make_app_with_db() -> (axum::Router, std::path::PathBuf) {
    let uniq = uuid::Uuid::new_v4();
    let snap = std::env::temp_dir().join(format!("umweb-audit-snap-{uniq}"));
    std::fs::create_dir_all(&snap).unwrap();
    let db = std::env::temp_dir().join(format!("umweb-audit-{uniq}.db"));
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
    csrf: Option<&str>,
) -> (StatusCode, String, HeaderMap) {
    let mut b = Request::builder().method(method).uri(uri);
    if json_body.is_some() {
        b = b.header(header::CONTENT_TYPE, "application/json");
    }
    if let Some(c) = cookie {
        b = b.header(header::COOKIE, c);
    }
    if let Some(t) = csrf {
        b = b.header("x-csrf-token", t);
    }
    let req = b
        .body(Body::from(json_body.unwrap_or("").to_string()))
        .unwrap();
    let resp = app.oneshot(req).await.unwrap();
    let status = resp.status();
    let headers = resp.headers().clone();
    let body = axum::body::to_bytes(resp.into_body(), usize::MAX)
        .await
        .unwrap();
    (status, String::from_utf8_lossy(&body).to_string(), headers)
}

fn session_cookie_from(headers: &HeaderMap) -> String {
    headers
        .get_all(header::SET_COOKIE)
        .iter()
        .filter_map(|v| v.to_str().ok())
        .find(|c| c.starts_with("umweb_session="))
        .map(|c| c.split(';').next().unwrap_or("").to_string())
        .unwrap_or_default()
}

fn csrf_cookie_from(headers: &HeaderMap) -> String {
    headers
        .get_all(header::SET_COOKIE)
        .iter()
        .filter_map(|v| v.to_str().ok())
        .find(|c| c.starts_with("umweb_csrf="))
        .map(|c| {
            c["umweb_csrf=".len()..]
                .split(';')
                .next()
                .unwrap_or("")
                .to_string()
        })
        .unwrap_or_default()
}

/// 登录并返回 (session cookie, csrf token)。
async fn login(app: &axum::Router, username: &str, password_plain: &str) -> (String, String) {
    let body = serde_json::json!({ "username": username, "password": password_plain }).to_string();
    let (status, response, headers) = send(
        app.clone(),
        Method::POST,
        "/api/auth/login",
        Some(&body),
        None,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{response}");
    (session_cookie_from(&headers), csrf_cookie_from(&headers))
}

/// 单行审计记录（可空字段为 None）。
#[derive(Debug)]
struct AuditRow {
    web_user_id: Option<String>,
    session_hash: Option<String>,
    method: Option<String>,
    route_name: Option<String>,
    capability: Option<String>,
    target: Option<String>,
    result: Option<String>,
    request_id: Option<String>,
}

fn audit_rows(db: &std::path::Path, filter: (&str, &str)) -> Vec<AuditRow> {
    let conn = Connection::open(db).unwrap();
    // 列名只能来自固定白名单，避免把任意字符串拼进 SQL。
    let column = match filter.0 {
        "web_user_id" | "session_hash" | "method" | "route_name" | "capability" | "target"
        | "result" => filter.0,
        other => panic!("unsupported audit filter column: {other}"),
    };
    let sql = format!(
        "SELECT web_user_id, session_hash, method, route_name, capability, target, result, request_id
         FROM web_audit WHERE {column} = ?1 AND {column} IS NOT NULL ORDER BY id ASC"
    );
    let mut stmt = conn.prepare(&sql).unwrap();
    let rows = stmt
        .query_map(rusqlite::params![filter.1], |row| {
            Ok(AuditRow {
                web_user_id: row.get(0)?,
                session_hash: row.get(1)?,
                method: row.get(2)?,
                route_name: row.get(3)?,
                capability: row.get(4)?,
                target: row.get(5)?,
                result: row.get(6)?,
                request_id: row.get(7)?,
            })
        })
        .unwrap();
    rows.map(|row| row.unwrap()).collect()
}

/// 审计表全表拼接文本，用于「绝不出现敏感明文」的红线断言。
fn audit_dump(db: &std::path::Path) -> String {
    let conn = Connection::open(db).unwrap();
    let mut stmt = conn
        .prepare(
            "SELECT COALESCE(request_id,''), ts, COALESCE(web_user_id,''), COALESCE(session_hash,''),
                    COALESCE(source_ip,''), COALESCE(method,''), COALESCE(route_name,''),
                    COALESCE(capability,''), COALESCE(target,''), COALESCE(result,'')
             FROM web_audit",
        )
        .unwrap();
    let rows = stmt
        .query_map([], |row| {
            Ok(format!(
                "{}|{}|{}|{}|{}|{}|{}|{}|{}|{}",
                row.get::<_, String>(0)?,
                row.get::<_, i64>(1)?,
                row.get::<_, String>(2)?,
                row.get::<_, String>(3)?,
                row.get::<_, String>(4)?,
                row.get::<_, String>(5)?,
                row.get::<_, String>(6)?,
                row.get::<_, String>(7)?,
                row.get::<_, String>(8)?,
                row.get::<_, String>(9)?,
            ))
        })
        .unwrap();
    rows.map(|row| row.unwrap()).collect::<Vec<_>>().join("\n")
}

#[tokio::test]
async fn login_success_and_failure_are_audited() {
    let (app, db) = make_app_with_db().await;

    let (_cookie, _csrf) = login(&app, "admin_user", ADMIN_PASSWORD).await;
    let good = audit_rows(&db, ("route_name", "POST /api/auth/login"));
    assert_eq!(good.len(), 1, "one success row: {good:?}");
    assert_eq!(good[0].result.as_deref(), Some("success"));
    assert_eq!(good[0].target.as_deref(), Some("login"));
    assert_eq!(good[0].web_user_id.as_deref(), Some("u-admin"));
    assert_eq!(good[0].method.as_deref(), Some("POST"));
    assert!(
        good[0].capability.is_none(),
        "a pre-auth event has no capability"
    );
    assert!(
        good[0].request_id.is_some(),
        "request-id middleware correlation"
    );
    // session id 只以 hash 形式出现：64 hex chars，不是 cookie 明文。
    let hash = good[0].session_hash.clone().unwrap_or_default();
    assert_eq!(hash.len(), 64, "{hash}");
    assert!(hash.bytes().all(|b| b.is_ascii_hexdigit()));

    // 密码错误 → denied；用户不存在 → 同样 denied，且不泄露账号是否存在。
    let bad = serde_json::json!({ "username": "admin_user", "password": "wrong-password-x" }).to_string();
    let (status, _body, _h) = send(
        app.clone(),
        Method::POST,
        "/api/auth/login",
        Some(&bad),
        None,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);
    let unknown = serde_json::json!({ "username": "ghost_user", "password": "wrong-password-x" })
        .to_string();
    let (status, _body, _h) = send(
        app.clone(),
        Method::POST,
        "/api/auth/login",
        Some(&unknown),
        None,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::UNAUTHORIZED);

    let denied = audit_rows(&db, ("result", "denied"));
    assert_eq!(denied.len(), 2, "{denied:?}");
    for row in &denied {
        assert_eq!(row.target.as_deref(), Some("login"));
        assert_eq!(row.route_name.as_deref(), Some("POST /api/auth/login"));
        assert_eq!(
            row.web_user_id, None,
            "a failed login must not disclose whether the account exists"
        );
        assert_eq!(row.session_hash, None);
    }
}

#[tokio::test]
async fn logout_is_audited() {
    let (app, db) = make_app_with_db().await;
    let (cookie, csrf) = login(&app, "view_user", VIEWER_PASSWORD).await;
    let (status, _body, _h) = send(
        app.clone(),
        Method::POST,
        "/api/auth/logout",
        None,
        Some(&cookie),
        Some(&csrf),
    )
    .await;
    assert_eq!(status, StatusCode::NO_CONTENT);

    let rows = audit_rows(&db, ("route_name", "POST /api/auth/logout"));
    assert_eq!(rows.len(), 1, "{rows:?}");
    assert_eq!(rows[0].result.as_deref(), Some("success"));
    assert_eq!(rows[0].web_user_id.as_deref(), Some("u-view"));
    assert!(rows[0].session_hash.is_some());
}

#[tokio::test]
async fn api_token_create_and_revoke_are_audited() {
    let (app, db) = make_app_with_db().await;
    let (cookie, csrf) = login(&app, "admin_user", ADMIN_PASSWORD).await;

    let create = serde_json::json!({
        "name": "audit-token",
        "expire_days": 30,
        "capabilities": ["users.read"],
    })
    .to_string();
    let (status, body, _h) = send(
        app.clone(),
        Method::POST,
        "/api/api-tokens",
        Some(&create),
        Some(&cookie),
        Some(&csrf),
    )
    .await;
    assert_eq!(status, StatusCode::CREATED, "{body}");
    let parsed: Value = serde_json::from_str(&body).unwrap();
    let token_id = parsed["data"]["id"].as_str().unwrap().to_string();
    let plaintext = parsed["data"]["token"].as_str().unwrap().to_string();
    assert!(plaintext.len() >= 40, "one-shot plaintext token");

    // 非法 capability → denied 审计。
    let invalid = serde_json::json!({ "name": "bad", "capabilities": ["users.write"] }).to_string();
    let (status, _b, _h) = send(
        app.clone(),
        Method::POST,
        "/api/api-tokens",
        Some(&invalid),
        Some(&cookie),
        Some(&csrf),
    )
    .await;
    assert_eq!(status, StatusCode::BAD_REQUEST);

    let (status, _b, _h) = send(
        app.clone(),
        Method::DELETE,
        &format!("/api/api-tokens/{token_id}"),
        None,
        Some(&cookie),
        Some(&csrf),
    )
    .await;
    assert_eq!(status, StatusCode::NO_CONTENT);

    let rows = audit_rows(&db, ("capability", "tokens.manage"));
    assert_eq!(rows.len(), 3, "create + denied create + revoke: {rows:?}");
    let created = rows
        .iter()
        .find(|row| row.route_name.as_deref() == Some("POST /api/api-tokens"))
        .expect("create row");
    assert_eq!(created.result.as_deref(), Some("success"));
    assert_eq!(created.target.as_deref(), Some("api-token"));
    assert_eq!(created.web_user_id.as_deref(), Some("u-admin"));
    let revoked = rows
        .iter()
        .find(|row| row.route_name.as_deref() == Some("DELETE /api/api-tokens/:id"))
        .expect("revoke row");
    assert_eq!(revoked.result.as_deref(), Some("success"));
    let denied = rows
        .iter()
        .find(|row| row.result.as_deref() == Some("denied"))
        .expect("denied create row");
    assert_eq!(denied.target.as_deref(), Some("api-token"));

    let dump = audit_dump(&db);
    assert!(!dump.contains(&plaintext), "API token plaintext must be absent");
}

#[tokio::test]
async fn mfa_setup_and_verify_are_audited() {
    let (app, db) = make_app_with_db().await;
    let (cookie, csrf) = login(&app, "view_user", VIEWER_PASSWORD).await;

    let (status, setup_body, _h) = send(
        app.clone(),
        Method::POST,
        "/api/auth/mfa/setup",
        None,
        Some(&cookie),
        Some(&csrf),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{setup_body}");
    let setup: Value = serde_json::from_str(&setup_body).unwrap();
    let url = setup["data"]["otpauth_url"].as_str().unwrap().to_string();
    let secret_b32 = url
        .split("secret=")
        .nth(1)
        .unwrap()
        .split('&')
        .next()
        .unwrap();
    let totp = umweb::auth::mfa::totp_from_b32(secret_b32, "view_user").expect("totp");
    let code = totp.generate_current().to_string();

    // 错误 code → denied 审计。
    let (status, _b, _h) = send(
        app.clone(),
        Method::POST,
        "/api/auth/mfa/verify",
        Some(r#"{"code":"000000x"}"#),
        Some(&cookie),
        Some(&csrf),
    )
    .await;
    assert_eq!(status, StatusCode::BAD_REQUEST);

    let (status, body, _h) = send(
        app.clone(),
        Method::POST,
        "/api/auth/mfa/verify",
        Some(&format!(r#"{{"code":"{code}"}}"#)),
        Some(&cookie),
        Some(&csrf),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "{body}");

    let rows = audit_rows(&db, ("target", "mfa"));
    assert_eq!(rows.len(), 3, "setup + denied verify + verify: {rows:?}");
    assert_eq!(rows[0].route_name.as_deref(), Some("POST /api/auth/mfa/setup"));
    assert_eq!(rows[0].result.as_deref(), Some("success"));
    assert_eq!(rows[1].result.as_deref(), Some("denied"));
    assert_eq!(rows[2].route_name.as_deref(), Some("POST /api/auth/mfa/verify"));
    assert_eq!(rows[2].result.as_deref(), Some("success"));
    for row in &rows {
        assert_eq!(row.web_user_id.as_deref(), Some("u-view"));
    }

    let dump = audit_dump(&db);
    assert!(!dump.contains(&code), "TOTP code must not be audited");
    assert!(!dump.contains(secret_b32), "TOTP secret must not be audited");
}

#[tokio::test]
async fn web_user_management_is_audited_without_secrets() {
    let (app, db) = make_app_with_db().await;
    let (cookie, csrf) = login(&app, "admin_user", ADMIN_PASSWORD).await;

    let create = serde_json::json!({
        "username": "audited_user",
        "password": NEW_USER_PASSWORD,
        "role": "viewer",
    })
    .to_string();
    let (status, body, _h) = send(
        app.clone(),
        Method::POST,
        "/api/web-users",
        Some(&create),
        Some(&cookie),
        Some(&csrf),
    )
    .await;
    assert_eq!(status, StatusCode::CREATED, "{body}");
    let parsed: Value = serde_json::from_str(&body).unwrap();
    let new_id = parsed["data"]["id"].as_str().unwrap().to_string();

    // 404 与 400 也留痕，便于追踪探测行为。
    let missing = uuid::Uuid::new_v4().to_string();
    let (status, _b, _h) = send(
        app.clone(),
        Method::PATCH,
        &format!("/api/web-users/{missing}"),
        Some(r#"{"role":"operator"}"#),
        Some(&cookie),
        Some(&csrf),
    )
    .await;
    assert_eq!(status, StatusCode::NOT_FOUND);
    let (status, _b, _h) = send(
        app.clone(),
        Method::PATCH,
        &format!("/api/web-users/{new_id}"),
        Some(r#"{"role":"root"}"#),
        Some(&cookie),
        Some(&csrf),
    )
    .await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
    // 删自己 → denied。
    let (status, _b, _h) = send(
        app.clone(),
        Method::DELETE,
        "/api/web-users/u-admin",
        None,
        Some(&cookie),
        Some(&csrf),
    )
    .await;
    assert_eq!(status, StatusCode::BAD_REQUEST);

    let (status, _b, _h) = send(
        app.clone(),
        Method::PATCH,
        &format!("/api/web-users/{new_id}"),
        Some(r#"{"role":"operator"}"#),
        Some(&cookie),
        Some(&csrf),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    let (status, _b, _h) = send(
        app.clone(),
        Method::DELETE,
        &format!("/api/web-users/{new_id}"),
        None,
        Some(&cookie),
        Some(&csrf),
    )
    .await;
    assert_eq!(status, StatusCode::NO_CONTENT);

    let rows = audit_rows(&db, ("target", "web-user"));
    assert_eq!(rows.len(), 6, "create + 404 + bad role + self delete + update + delete: {rows:?}");
    assert!(rows.iter().all(|row| row
        .capability
        .as_deref()
        .map(|cap| cap == "web_users.manage")
        .unwrap_or(false)));
    assert!(rows.iter().all(|row| row.web_user_id.as_deref() == Some("u-admin")));
    assert_eq!(rows[0].result.as_deref(), Some("success"));
    assert_eq!(rows[0].route_name.as_deref(), Some("POST /api/web-users"));
    let denied = rows
        .iter()
        .filter(|row| row.result.as_deref() == Some("denied"))
        .count();
    assert_eq!(denied, 3, "{rows:?}");
    assert!(rows
        .iter()
        .any(|row| row.route_name.as_deref() == Some("PATCH /api/web-users/:id")
            && row.result.as_deref() == Some("success")));
    assert!(rows
        .iter()
        .any(|row| row.route_name.as_deref() == Some("DELETE /api/web-users/:id")
            && row.result.as_deref() == Some("success")));

    let dump = audit_dump(&db);
    assert!(!dump.contains(NEW_USER_PASSWORD), "password plaintext");
    assert!(!dump.contains(ADMIN_PASSWORD), "login password plaintext");
    assert!(!dump.contains("audited_user"), "usernames are not audited");
    assert!(!dump.contains(&csrf), "CSRF token must not be audited");
}

#[tokio::test]
async fn audit_failure_never_fails_the_request() {
    // 审计表被删掉时，登录与受保护写接口仍必须按既有响应返回（审计失败不得 500）。
    let (app, db) = make_app_with_db().await;
    {
        let conn = Connection::open(&db).unwrap();
        conn.execute("DROP TABLE web_audit", []).unwrap();
    }
    let (cookie, csrf) = login(&app, "view_user", VIEWER_PASSWORD).await;
    let (status, body, _h) = send(
        app.clone(),
        Method::POST,
        "/api/auth/mfa/setup",
        None,
        Some(&cookie),
        Some(&csrf),
    )
    .await;
    assert_eq!(
        status,
        StatusCode::OK,
        "audit write failure must not fail the request: {body}"
    );
}
