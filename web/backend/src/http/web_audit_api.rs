//! Web 自身安全审计查询 API（`GET /api/web-audit`，plan.md §13）。
//!
//! 安全边界：
//! - capability `settings.manage`（默认拒绝；Bearer Token 不具备该能力，因此实际仅会话可用）；
//! - 只读：单条参数化 SQL，无写路径、无任意文件/路径参数；
//! - 输出最小化：`session_hash` 只下发前 12 位，绝不返回完整会话哈希；
//! - 过滤值必须命中固定集合或长度上限，其余一律 400。

use axum::extract::{Query, State};
use axum::http::HeaderMap;
use axum::response::{IntoResponse, Response};
use axum::routing::get;
use axum::Json;
use serde::Deserialize;
use serde_json::{json, Value};

use crate::auth::guard::authenticate;
use crate::error::ApiError;
use crate::state::SharedState;

const DEFAULT_LIMIT: usize = 50;
const MAX_LIMIT: usize = 200;
const MAX_ROUTE_NAME_BYTES: usize = 128;
/// 允许的审计结果标签（与 `http::audit::result` 常量保持一致）。
const ALLOWED_RESULTS: &[&str] = &["success", "denied", "failed", "throttled"];
/// 审计行里会话哈希对外只暴露前缀：足够关联一次操作，又不构成可复用的会话凭据。
const SESSION_HASH_PREFIX: usize = 12;

fn bad(message: &str) -> ApiError {
    ApiError::BadRequest(message.to_string())
}

fn internal() -> ApiError {
    ApiError::Internal("internal".to_string())
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct AuditQuery {
    limit: Option<usize>,
    cursor_id: Option<i64>,
    result: Option<String>,
    route_name: Option<String>,
}

fn session_hash_prefix(hash: Option<&str>) -> Option<String> {
    hash.map(|value| value.chars().take(SESSION_HASH_PREFIX).collect())
}

fn row_json(row: &crate::store::web_audit::Row) -> Value {
    json!({
        "id": row.id,
        "ts": row.ts,
        "request_id": row.request_id,
        "web_user_id": row.web_user_id,
        "session_hash": session_hash_prefix(row.session_hash.as_deref()),
        "source_ip": row.source_ip,
        "method": row.method,
        "route_name": row.route_name,
        "capability": row.capability,
        "target": row.target,
        "result": row.result,
    })
}

/// GET /api/web-audit?limit=&cursor_id=&result=&route_name=
async fn list_audit(
    State(state): State<SharedState>,
    headers: HeaderMap,
    Query(query): Query<AuditQuery>,
) -> Result<Response, ApiError> {
    let auth = authenticate(&state, &headers)?;
    auth.require("settings.manage")?;

    let limit = query.limit.unwrap_or(DEFAULT_LIMIT);
    if !(1..=MAX_LIMIT).contains(&limit) {
        return Err(bad("limit must be between 1 and 200"));
    }
    if query.cursor_id.is_some_and(|cursor| cursor < 0) {
        return Err(bad("cursor_id must be a non-negative integer"));
    }
    let result = query.result.as_deref().filter(|value| !value.is_empty());
    if let Some(value) = result {
        if !ALLOWED_RESULTS.contains(&value) {
            return Err(bad(
                "result must be one of success, denied, failed, throttled",
            ));
        }
    }
    let route_name = query
        .route_name
        .as_deref()
        .filter(|value| !value.is_empty());
    if let Some(value) = route_name {
        if value.len() > MAX_ROUTE_NAME_BYTES {
            return Err(bad("route_name must be at most 128 bytes"));
        }
    }

    let filter = crate::store::web_audit::ListFilter {
        limit,
        cursor_id: query.cursor_id,
        result,
        route_name,
    };
    let mut rows = {
        let conn = state.db.lock().map_err(|_| internal())?;
        crate::store::web_audit::list(&conn, &filter).map_err(|_| internal())?
    };
    let has_more = rows.len() > limit;
    if has_more {
        rows.truncate(limit);
    }
    let next_cursor = if has_more {
        rows.last().map(|row| row.id)
    } else {
        None
    };
    let items: Vec<Value> = rows.iter().map(row_json).collect();

    Ok(Json(json!({
        "ok": true,
        "data": { "items": items, "next_cursor": next_cursor, "limit": limit }
    }))
    .into_response())
}

pub fn router() -> axum::Router<SharedState> {
    axum::Router::new().route("/api/web-audit", get(list_audit))
}
