//! Web 自身安全审计写入便捷层（plan.md §13.1）。
//!
//! 唯一入口 `record()`：调用方只需给出身份 + 固定标签，其余（source_ip / request_id）由本层
//! 统一采集，写入失败只 `tracing::warn`——**审计失败绝不能让主流程返回 5xx**。
//!
//! 安全边界：`route_name` / `capability` / `target` / `result` 必须是常量标签（见下方
//! `route` / `cap` / `target` / `result` 模块），**绝不**传入用户名、路径参数或任何请求值；
//! 本层也不会记录 password / Authorization / Cookie / CSRF / TOTP / webhook / API token 明文。
//!
//! 锁序约束：调用方必须**先释放** `state.db` 的互斥锁再调用本函数，否则会自死锁。

use axum::http::HeaderMap;

use crate::http::routes::client_ip;
use crate::state::SharedState;

/// 路由固定标签（与 `build_router` 注册的路径一一对应；含路径参数处只写模板）。
pub mod route {
    pub const LOGIN: &str = "POST /api/auth/login";
    pub const LOGOUT: &str = "POST /api/auth/logout";
    pub const MFA_SETUP: &str = "POST /api/auth/mfa/setup";
    pub const MFA_VERIFY: &str = "POST /api/auth/mfa/verify";
    pub const MFA_CHALLENGE: &str = "POST /api/auth/mfa/challenge";
    pub const MFA_DISABLE: &str = "POST /api/auth/mfa/disable";
    pub const WEB_USERS_CREATE: &str = "POST /api/web-users";
    pub const WEB_USERS_UPDATE: &str = "PATCH /api/web-users/:id";
    pub const WEB_USERS_DELETE: &str = "DELETE /api/web-users/:id";
    pub const TOKENS_CREATE: &str = "POST /api/api-tokens";
    pub const TOKENS_REVOKE: &str = "DELETE /api/api-tokens/:id";
}

/// capability 固定标签；未认证事件用空串（写 NULL）。
pub mod cap {
    pub const NONE: &str = "";
    pub const WEB_USERS_MANAGE: &str = "web_users.manage";
    pub const TOKENS_MANAGE: &str = "tokens.manage";
}

/// 受影响对象的固定标签。
pub mod target {
    pub const LOGIN: &str = "login";
    pub const MFA: &str = "mfa";
    pub const API_TOKEN: &str = "api-token";
    pub const WEB_USER: &str = "web-user";
}

/// 结果固定标签。
pub mod result {
    pub const SUCCESS: &str = "success";
    pub const DENIED: &str = "denied";
    pub const FAILED: &str = "failed";
    pub const THROTTLED: &str = "throttled";
}

/// 写入一条 Web 审计事件。
///
/// `source_ip` 取 `routes::client_ip`（仅在配置 trusted_proxies 时才读 X-Forwarded-For，
/// 否则为占位 "unknown"），`request_id` 取 request_id 中间件注入的请求头。
/// 数据库不可用（锁中毒）只记 warn，不影响调用方流程。
#[allow(clippy::too_many_arguments)] // 固定审计签名：身份 + 请求头 + 五个固定标签，无请求值。
pub fn record(
    state: &SharedState,
    user_id: Option<&str>,
    session_hash: Option<&str>,
    headers: &HeaderMap,
    method: &str,
    route: &str,
    capability: &str,
    target: &str,
    result: &str,
) {
    let source_ip = client_ip(state, headers);
    let request_id = headers
        .get(crate::http::middleware::REQUEST_ID_HEADER)
        .and_then(|value| value.to_str().ok());
    let entry = crate::store::web_audit::Entry {
        request_id,
        web_user_id: user_id,
        session_hash,
        source_ip: Some(source_ip.as_str()),
        method,
        route_name: route,
        capability,
        target,
        result,
    };
    match state.db.lock() {
        Ok(conn) => {
            if let Err(error) = crate::store::web_audit::insert(&conn, &entry) {
                tracing::warn!(
                    event = "security.audit_write_failed",
                    %error,
                    route,
                    result,
                    "could not persist web audit event"
                );
            }
        }
        Err(_) => tracing::warn!(
            event = "security.audit_lock_unavailable",
            route,
            result,
            "could not lock database for web audit"
        ),
    }
}

/// 便捷包装：调用方已认证（`Auth`）时带上 user_id 与 session_hash。
#[allow(clippy::too_many_arguments)] // 与 record 保持同一组固定标签。
pub fn record_auth(
    state: &SharedState,
    auth: &crate::auth::guard::Auth,
    headers: &HeaderMap,
    method: &str,
    route: &str,
    capability: &str,
    target: &str,
    result: &str,
) {
    record(
        state,
        Some(auth.user_id.as_str()),
        Some(auth.session_hash.as_str()),
        headers,
        method,
        route,
        capability,
        target,
        result,
    );
}
