//! P4 MFA/TOTP API + Web 用户管理 API。
//!
//! - MFA（/api/auth/mfa/*）：用户自助启用/停用 TOTP；secret 加密存储，otpauth URL 只见一次。
//! - Web 用户管理（/api/web-users*）：仅操作 Web 身份库，**绝不触碰 Linux 账户**；
//!   capability web_users.manage（web_admin）。
//! - 登录两步流程：login 通过后若需 MFA → 返回 mfa_required + 挂起会话；
//!   /api/auth/mfa/challenge 用挂起会话 + TOTP code 完成登录（flip mfa_done）。

use axum::extract::{Path, State};
use axum::http::{HeaderMap, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::routing::{get, patch, post};
use axum::Json;
use serde_json::{json, Value};

use crate::auth::guard::{authenticate, parse_session_cookie, Auth};
use crate::auth::mfa;
use crate::auth::password;
use crate::http::audit::{cap, record, record_auth, result, route, target};
use crate::state::SharedState;

const VALID_ROLES: &[&str] = &["viewer", "operator", "web_admin"];

// ---------- MFA ----------

/// POST /api/auth/mfa/setup —— 生成并加密保存 TOTP secret，返回一次性 otpauth URL。
async fn mfa_setup(
    State(state): State<SharedState>,
    headers: HeaderMap,
) -> Result<Response, ApiErr> {
    let auth: Auth = authenticate(&state, &headers)?;
    let secret = mfa::generate_secret();
    let cipher =
        crate::crypto::encrypt(&state.master_key, &secret).ok_or_else(|| bad("encrypt failed"))?;
    // DB 互斥锁只在真正读写时持有；审计写入前必须先释放（否则审计会与自身争锁）。
    let existing = {
        let conn = state.db.lock().unwrap();
        crate::store::user::get_by_id(&conn, &auth.user_id)
    };
    let already_enabled = existing.as_ref().is_some_and(|user| user.mfa_enabled);
    if existing.is_none() {
        record_auth(
            &state,
            &auth,
            &headers,
            "POST",
            route::MFA_SETUP,
            cap::NONE,
            target::MFA,
            result::DENIED,
        );
        return Err(unauth());
    }
    if already_enabled {
        record_auth(
            &state,
            &auth,
            &headers,
            "POST",
            route::MFA_SETUP,
            cap::NONE,
            target::MFA,
            result::DENIED,
        );
        return Err(bad(
            "MFA already enabled; disable it with a valid code first",
        ));
    }
    let stored = {
        let conn = state.db.lock().unwrap();
        crate::store::user::set_mfa_secret(&conn, &auth.user_id, &cipher)
    };
    if stored.is_err() {
        record_auth(
            &state,
            &auth,
            &headers,
            "POST",
            route::MFA_SETUP,
            cap::NONE,
            target::MFA,
            result::FAILED,
        );
        return Err(internal());
    }
    let url =
        mfa::otpauth_url(&secret, &auth_user_name(&state, &auth.user_id)).map_err(|e| bad(&e))?;
    record_auth(
        &state,
        &auth,
        &headers,
        "POST",
        route::MFA_SETUP,
        cap::NONE,
        target::MFA,
        result::SUCCESS,
    );
    Ok(Json(json!({ "ok": true, "data": { "otpauth_url": url } })).into_response())
}

/// POST /api/auth/mfa/verify {code} —— 校验 code 并启用 MFA（对已登录用户自助启用）。
async fn mfa_verify_enable(
    State(state): State<SharedState>,
    headers: HeaderMap,
    Json(body): Json<Value>,
) -> Result<Response, ApiErr> {
    let auth = authenticate(&state, &headers)?;
    let code = body.get("code").and_then(Value::as_str).unwrap_or("");
    let (secret_state, name) = {
        let conn = state.db.lock().unwrap();
        (
            read_mfa_secret_locked(&state, &conn, &auth.user_id),
            auth_user_name_locked(&conn, &auth.user_id),
        )
    };
    let secret = match secret_state {
        MfaSecret::Missing => {
            record_auth(
                &state,
                &auth,
                &headers,
                "POST",
                route::MFA_VERIFY,
                cap::NONE,
                target::MFA,
                result::DENIED,
            );
            return Err(bad("MFA not set up"));
        }
        MfaSecret::Corrupt => {
            record_auth(
                &state,
                &auth,
                &headers,
                "POST",
                route::MFA_VERIFY,
                cap::NONE,
                target::MFA,
                result::FAILED,
            );
            return Err(internal());
        }
        MfaSecret::Ready(secret) => secret,
    };
    // TOTP code 本身绝不进入审计，只记固定标签。
    if !mfa::verify_code(&secret, &name, code) {
        record_auth(
            &state,
            &auth,
            &headers,
            "POST",
            route::MFA_VERIFY,
            cap::NONE,
            target::MFA,
            result::DENIED,
        );
        return Err(bad("invalid code"));
    }
    let enabled = {
        let conn = state.db.lock().unwrap();
        crate::store::user::enable_mfa(&conn, &auth.user_id)
    };
    if enabled.is_err() {
        record_auth(
            &state,
            &auth,
            &headers,
            "POST",
            route::MFA_VERIFY,
            cap::NONE,
            target::MFA,
            result::FAILED,
        );
        return Err(internal());
    }
    record_auth(
        &state,
        &auth,
        &headers,
        "POST",
        route::MFA_VERIFY,
        cap::NONE,
        target::MFA,
        result::SUCCESS,
    );
    Ok(Json(json!({ "ok": true, "data": { "mfa_enabled": true } })).into_response())
}

/// POST /api/auth/mfa/challenge {code} —— 使用**挂起的登录会话**完成 MFA，返回 Set-Cookie 不变。
async fn mfa_challenge(
    State(state): State<SharedState>,
    headers: HeaderMap,
    Json(body): Json<Value>,
) -> Result<Response, ApiErr> {
    let code = body.get("code").and_then(Value::as_str).unwrap_or("");
    let session_id = parse_session_cookie(&headers).ok_or_else(unauth)?;
    let id_hash = crate::auth::csrf::sha256_hex(&session_id);
    let session = state.sessions.get(&id_hash).ok_or_else(unauth)?;
    if !session.mfa_required || session.mfa_done {
        // 未处于 MFA 挂起态。
        return Err(unauth());
    }
    // 限流：TOTP 只有 6 位，挂起会话可被持续猜测，必须与登录同一套退避口径限流。
    let ip = crate::http::routes::client_ip(&state, &headers);
    let key = format!("mfa|{ip}|{}", session.user_id);
    if state.rate_limiter.hit(&key).is_err() {
        tracing::info!(
            event = "security.mfa_challenge_throttled",
            reason = "rate_limited",
            "mfa challenge throttled"
        );
        // 挂起会话已确认存在，但只记 user id（不记 session 明文/code）。
        record(
            &state,
            Some(session.user_id.as_str()),
            Some(id_hash.as_str()),
            &headers,
            "POST",
            route::MFA_CHALLENGE,
            cap::NONE,
            target::MFA,
            result::THROTTLED,
        );
        return Err(crate::error::ApiError::RateLimited);
    }
    let secret = {
        let conn = state.db.lock().unwrap();
        let secret_state = read_mfa_secret_locked(&state, &conn, &session.user_id);
        let name = auth_user_name_locked(&conn, &session.user_id);
        match secret_state {
            MfaSecret::Missing => None,
            MfaSecret::Corrupt => return Err(internal()),
            MfaSecret::Ready(secret) => Some((secret, name)),
        }
    };
    let (secret, name) = match secret {
        Some(pair) => pair,
        None => return Err(unauth()),
    };
    if !mfa::verify_code(&secret, &name, code) {
        record(
            &state,
            Some(session.user_id.as_str()),
            Some(id_hash.as_str()),
            &headers,
            "POST",
            route::MFA_CHALLENGE,
            cap::NONE,
            target::MFA,
            result::DENIED,
        );
        return Err(unauth());
    }
    state.sessions.set_mfa_done(&id_hash);
    record(
        &state,
        Some(session.user_id.as_str()),
        Some(id_hash.as_str()),
        &headers,
        "POST",
        route::MFA_CHALLENGE,
        cap::NONE,
        target::MFA,
        result::SUCCESS,
    );
    Ok(Json(json!({ "ok": true, "data": { "mfa_required": false } })).into_response())
}

/// POST /api/auth/mfa/disable —— 停用自己的 MFA（需当前 TOTP code）。
async fn mfa_disable(
    State(state): State<SharedState>,
    headers: HeaderMap,
    Json(body): Json<Value>,
) -> Result<Response, ApiErr> {
    let auth = authenticate(&state, &headers)?;
    let code = body.get("code").and_then(Value::as_str).unwrap_or("");
    // Missing/corrupt secrets must fail closed, never bypass TOTP verification.
    let (secret_state, name) = {
        let conn = state.db.lock().unwrap();
        (
            read_mfa_secret_locked(&state, &conn, &auth.user_id),
            auth_user_name_locked(&conn, &auth.user_id),
        )
    };
    let secret = match secret_state {
        MfaSecret::Missing => {
            record_auth(
                &state,
                &auth,
                &headers,
                "POST",
                route::MFA_DISABLE,
                cap::NONE,
                target::MFA,
                result::DENIED,
            );
            return Err(bad("MFA not set up"));
        }
        MfaSecret::Corrupt => {
            record_auth(
                &state,
                &auth,
                &headers,
                "POST",
                route::MFA_DISABLE,
                cap::NONE,
                target::MFA,
                result::FAILED,
            );
            return Err(internal());
        }
        MfaSecret::Ready(secret) => secret,
    };
    if !mfa::verify_code(&secret, &name, code) {
        record_auth(
            &state,
            &auth,
            &headers,
            "POST",
            route::MFA_DISABLE,
            cap::NONE,
            target::MFA,
            result::DENIED,
        );
        return Err(bad("invalid code"));
    }
    let disabled = {
        let conn = state.db.lock().unwrap();
        crate::store::user::disable_mfa(&conn, &auth.user_id)
    };
    if disabled.is_err() {
        record_auth(
            &state,
            &auth,
            &headers,
            "POST",
            route::MFA_DISABLE,
            cap::NONE,
            target::MFA,
            result::FAILED,
        );
        return Err(internal());
    }
    record_auth(
        &state,
        &auth,
        &headers,
        "POST",
        route::MFA_DISABLE,
        cap::NONE,
        target::MFA,
        result::SUCCESS,
    );
    Ok(Json(json!({ "ok": true, "data": { "mfa_enabled": false } })).into_response())
}

// ---------- Web 用户管理（web_users.manage） ----------

/// GET /api/web-users
async fn web_users_list(
    State(state): State<SharedState>,
    headers: HeaderMap,
) -> Result<Response, ApiErr> {
    let auth = authenticate(&state, &headers)?;
    auth.require("web_users.manage")?;
    let conn = state.db.lock().unwrap();
    let users = crate::store::user::list_users(&conn);
    let arr: Vec<Value> = users
        .iter()
        .map(|u| json!({ "id": u.id, "username": u.username, "role": u.role, "mfa_enabled": u.mfa_enabled }))
        .collect();
    drop(conn);
    Ok(Json(json!({ "ok": true, "data": { "users": arr } })).into_response())
}

/// POST /api/web-users {username, password, role}
async fn web_users_create(
    State(state): State<SharedState>,
    headers: HeaderMap,
    Json(body): Json<Value>,
) -> Result<Response, ApiErr> {
    let auth = authenticate(&state, &headers)?;
    auth.require("web_users.manage")?;
    let username = body
        .get("username")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();
    let role = body
        .get("role")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();
    let pw = body.get("password").and_then(Value::as_str).unwrap_or("");
    if !is_valid_username(&username) || !VALID_ROLES.contains(&role.as_str()) || pw.len() < 8 {
        record_auth(
            &state,
            &auth,
            &headers,
            "POST",
            route::WEB_USERS_CREATE,
            cap::WEB_USERS_MANAGE,
            target::WEB_USER,
            result::DENIED,
        );
        return Err(bad("invalid username/role/password"));
    }
    let hash = password::hash_password(pw).map_err(|_| internal())?;
    let id = uuid::Uuid::new_v4().to_string();
    // 唯一性检查与写入共用一次加锁；审计写入前锁已释放。用户名/密码永不入审计。
    let (exists, stored) = {
        let conn = state.db.lock().unwrap();
        let exists = crate::store::user::get_by_username(&conn, &username).is_some();
        let stored = if exists {
            false
        } else {
            crate::store::user::insert_user(&conn, &id, &username, &role, &hash).is_ok()
        };
        (exists, stored)
    };
    if exists {
        record_auth(
            &state,
            &auth,
            &headers,
            "POST",
            route::WEB_USERS_CREATE,
            cap::WEB_USERS_MANAGE,
            target::WEB_USER,
            result::DENIED,
        );
        return Err(bad("username exists"));
    }
    if !stored {
        record_auth(
            &state,
            &auth,
            &headers,
            "POST",
            route::WEB_USERS_CREATE,
            cap::WEB_USERS_MANAGE,
            target::WEB_USER,
            result::FAILED,
        );
        return Err(bad("create failed"));
    }
    record_auth(
        &state,
        &auth,
        &headers,
        "POST",
        route::WEB_USERS_CREATE,
        cap::WEB_USERS_MANAGE,
        target::WEB_USER,
        result::SUCCESS,
    );
    Ok((
        StatusCode::CREATED,
        Json(json!({ "ok": true, "data": { "id": id, "username": username, "role": role } })),
    )
        .into_response())
}

/// PATCH /api/web-users/:id {role?, password?}
async fn web_users_update(
    State(state): State<SharedState>,
    headers: HeaderMap,
    Path(id): Path<String>,
    Json(body): Json<Value>,
) -> Result<Response, ApiErr> {
    let auth = authenticate(&state, &headers)?;
    auth.require("web_users.manage")?;
    // 未知 id 必须 404：写接口对不存在用户静默 200 会让调用方误以为已生效。
    // 一次性加锁完成查找与两个可选更新（含原有的部分应用语义），审计写入前释放。
    let outcome = {
        let conn = state.db.lock().unwrap();
        if crate::store::user::get_by_id(&conn, &id).is_none() {
            UserUpdate::NotFound
        } else {
            let mut outcome = UserUpdate::Ok;
            if let Some(role) = body.get("role").and_then(Value::as_str) {
                if !VALID_ROLES.contains(&role) {
                    outcome = UserUpdate::InvalidRole;
                } else if crate::store::user::update_role(&conn, &id, role).is_err() {
                    outcome = UserUpdate::Failed;
                }
            }
            if matches!(outcome, UserUpdate::Ok) {
                if let Some(pw) = body.get("password").and_then(Value::as_str) {
                    if pw.len() < 8 {
                        outcome = UserUpdate::ShortPassword;
                    } else {
                        match password::hash_password(pw) {
                            Err(_) => outcome = UserUpdate::Failed,
                            Ok(hash) => {
                                if crate::store::user::update_password(&conn, &id, &hash).is_err()
                                {
                                    outcome = UserUpdate::Failed;
                                }
                            }
                        }
                    }
                }
            }
            outcome
        }
    };
    match outcome {
        UserUpdate::NotFound => {
            record_auth(
                &state,
                &auth,
                &headers,
                "PATCH",
                route::WEB_USERS_UPDATE,
                cap::WEB_USERS_MANAGE,
                target::WEB_USER,
                result::DENIED,
            );
            return Err(crate::error::ApiError::NotFound);
        }
        UserUpdate::InvalidRole => {
            record_auth(
                &state,
                &auth,
                &headers,
                "PATCH",
                route::WEB_USERS_UPDATE,
                cap::WEB_USERS_MANAGE,
                target::WEB_USER,
                result::DENIED,
            );
            return Err(bad("invalid role"));
        }
        UserUpdate::ShortPassword => {
            record_auth(
                &state,
                &auth,
                &headers,
                "PATCH",
                route::WEB_USERS_UPDATE,
                cap::WEB_USERS_MANAGE,
                target::WEB_USER,
                result::DENIED,
            );
            return Err(bad("password too short"));
        }
        UserUpdate::Failed => {
            record_auth(
                &state,
                &auth,
                &headers,
                "PATCH",
                route::WEB_USERS_UPDATE,
                cap::WEB_USERS_MANAGE,
                target::WEB_USER,
                result::FAILED,
            );
            return Err(internal());
        }
        UserUpdate::Ok => {}
    }
    // 角色/密码变化后撤销该用户全部会话，强制重新登录。
    state.sessions.revoke_user(&id);
    record_auth(
        &state,
        &auth,
        &headers,
        "PATCH",
        route::WEB_USERS_UPDATE,
        cap::WEB_USERS_MANAGE,
        target::WEB_USER,
        result::SUCCESS,
    );
    Ok(Json(json!({ "ok": true })).into_response())
}

/// PATCH /api/web-users/:id 的内部分类；顺序与既有 404/400 响应保持一致。
enum UserUpdate {
    Ok,
    NotFound,
    InvalidRole,
    ShortPassword,
    Failed,
}

/// DELETE /api/web-users/:id —— 只删 Web 身份库记录，绝不触碰 Linux 账户。
async fn web_users_delete(
    State(state): State<SharedState>,
    headers: HeaderMap,
    Path(id): Path<String>,
) -> Result<Response, ApiErr> {
    let auth = authenticate(&state, &headers)?;
    auth.require("web_users.manage")?;
    if id == auth.user_id {
        record_auth(
            &state,
            &auth,
            &headers,
            "DELETE",
            route::WEB_USERS_DELETE,
            cap::WEB_USERS_MANAGE,
            target::WEB_USER,
            result::DENIED,
        );
        return Err(bad("cannot delete yourself"));
    }
    let deleted = {
        let conn = state.db.lock().unwrap();
        crate::store::user::delete_user(&conn, &id).is_ok()
    };
    if !deleted {
        record_auth(
            &state,
            &auth,
            &headers,
            "DELETE",
            route::WEB_USERS_DELETE,
            cap::WEB_USERS_MANAGE,
            target::WEB_USER,
            result::FAILED,
        );
        return Err(internal());
    }
    state.sessions.revoke_user(&id);
    record_auth(
        &state,
        &auth,
        &headers,
        "DELETE",
        route::WEB_USERS_DELETE,
        cap::WEB_USERS_MANAGE,
        target::WEB_USER,
        result::SUCCESS,
    );
    Ok(StatusCode::NO_CONTENT.into_response())
}

fn is_valid_username(u: &str) -> bool {
    !u.is_empty()
        && u.len() <= 64
        && u.bytes().all(|b| {
            b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_' || b == b'-' || b == b'.'
        })
}

fn auth_user_name(state: &SharedState, id: &str) -> String {
    let conn = state.db.lock().unwrap();
    auth_user_name_locked(&conn, id)
}
fn auth_user_name_locked(conn: &rusqlite::Connection, id: &str) -> String {
    conn.query_row(
        "SELECT username FROM web_users WHERE id = ?1",
        rusqlite::params![id],
        |r| r.get::<_, String>(0),
    )
    .unwrap_or_default()
}

/// TOTP secret 的三态：未设置（400）/ 解密失败（500）/ 可用。
enum MfaSecret {
    Missing,
    Corrupt,
    Ready(Vec<u8>),
}

/// 在已持有的 DB 锁内读取解密后的 TOTP secret。
fn read_mfa_secret_locked(
    state: &SharedState,
    conn: &rusqlite::Connection,
    user_id: &str,
) -> MfaSecret {
    match crate::store::user::get_mfa_secret(conn, user_id) {
        None => MfaSecret::Missing,
        Some(cipher) => match crate::crypto::decrypt(&state.master_key, &cipher) {
            Some(secret) => MfaSecret::Ready(secret),
            None => MfaSecret::Corrupt,
        },
    }
}

// 错误构造助手。
use crate::error::ApiError;
type ApiErr = ApiError;
fn bad(m: &str) -> ApiError {
    ApiError::BadRequest(m.to_string())
}
fn unauth() -> ApiError {
    ApiError::Unauthorized
}
fn internal() -> ApiError {
    ApiError::Internal("internal".to_string())
}

pub fn mfa_router() -> axum::Router<SharedState> {
    axum::Router::new()
        .route("/api/auth/mfa/setup", post(mfa_setup))
        .route("/api/auth/mfa/verify", post(mfa_verify_enable))
        .route("/api/auth/mfa/challenge", post(mfa_challenge))
        .route("/api/auth/mfa/disable", post(mfa_disable))
}

pub fn web_users_router() -> axum::Router<SharedState> {
    axum::Router::new()
        .route("/api/web-users", get(web_users_list).post(web_users_create))
        .route(
            "/api/web-users/:id",
            patch(web_users_update).delete(web_users_delete),
        )
}
