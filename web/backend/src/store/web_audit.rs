//! Web 自身安全审计写入（`web_audit` 表，见 plan.md §13.1）。
//!
//! 安全边界：
//! - **只写固定标签 + 身份哈希 + 客户端 IP**：route_name / capability / target / result
//!   一律由调用方传常量字符串；SQL 全部参数化，**不拼接**任何请求值。
//! - **绝不**记录：password、Authorization header、Cookie、CSRF token、TOTP code/secret、
//!   webhook、API token 明文（plan.md §13.1「禁止记录」清单）。
//! - `web_user_id` 是 Web 身份库主键（非用户名）；`session_hash` 是 session id 的 SHA-256，
//!   不是会话 cookie 明文；`source_ip` 只在配置了 trusted_proxies 时才取 X-Forwarded-For。
//! - 审计写入**永不**影响主流程：失败由调用方降级为 `tracing::warn`。

use rusqlite::{params, Connection};

/// 一条待写入的审计事件。字段全部可选身份/固定标签，不接受任意请求数据。
#[derive(Clone, Debug)]
pub struct Entry<'a> {
    /// request-id（CSPRNG UUID，由 request_id 中间件注入），仅用于跨系统关联。
    pub request_id: Option<&'a str>,
    /// Web 身份库用户 id；未认证 / 用户不存在时为 None。
    pub web_user_id: Option<&'a str>,
    /// session id 的 SHA-256 hash（**非** cookie 明文）；无会话时为 None。
    pub session_hash: Option<&'a str>,
    pub source_ip: Option<&'a str>,
    /// HTTP 方法固定标签，如 "POST"。
    pub method: &'a str,
    /// 路由固定标签，如 "POST /api/auth/login"；不含路径参数。
    pub route_name: &'a str,
    /// 所需 capability 固定标签，如 "tokens.manage"；未认证事件为空（写 NULL）。
    pub capability: &'a str,
    /// 受影响对象的固定标签，如 "login" / "mfa" / "api-token" / "web-user"。
    pub target: &'a str,
    /// 结果固定标签，如 "success" / "denied" / "failed" / "throttled"。
    pub result: &'a str,
}

/// 写入一条审计事件。`ts` 由本函数取当前 Unix 秒；其余字段全部参数化绑定。
pub fn insert(conn: &Connection, entry: &Entry) -> Result<(), rusqlite::Error> {
    conn.execute(
        "INSERT INTO web_audit (request_id, ts, web_user_id, session_hash, source_ip, method, route_name, capability, target, result)\n         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)",
        params![
            entry.request_id,
            now_unix(),
            entry.web_user_id,
            entry.session_hash,
            entry.source_ip,
            entry.method,
            entry.route_name,
            empty_to_none(entry.capability),
            entry.target,
            entry.result,
        ],
    )?;
    Ok(())
}

/// 未认证事件没有 capability：空串统一写 NULL，避免查询里出现含义不明的 ""。
fn empty_to_none(value: &str) -> Option<&str> {
    if value.is_empty() {
        None
    } else {
        Some(value)
    }
}

fn now_unix() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|duration| duration.as_secs() as i64)
        .unwrap_or(0)
}

/// 一条从 `web_audit` 读出的审计记录（原始字段，脱敏在 HTTP 层做）。
#[derive(Clone, Debug)]
pub struct Row {
    pub id: i64,
    pub ts: i64,
    pub request_id: Option<String>,
    pub web_user_id: Option<String>,
    pub session_hash: Option<String>,
    pub source_ip: Option<String>,
    pub method: Option<String>,
    pub route_name: Option<String>,
    pub capability: Option<String>,
    pub target: Option<String>,
    pub result: Option<String>,
}

/// 审计查询过滤条件。空字符串由 HTTP 层归一为 None。
pub struct ListFilter<'a> {
    pub limit: usize,
    pub cursor_id: Option<i64>,
    pub result: Option<&'a str>,
    pub route_name: Option<&'a str>,
}

/// 按 `id DESC` 读取一页审计记录（最多 `limit + 1` 条，供调用方判断是否还有下一页）。
///
/// 过滤条件全部参数化；`?N IS NULL OR column = ?N` 让「不过滤」与「精确匹配」共用同一条 SQL。
pub fn list(conn: &Connection, filter: &ListFilter) -> Result<Vec<Row>, rusqlite::Error> {
    let fetch = filter.limit.saturating_add(1);
    let mut stmt = conn.prepare(
        "SELECT id, ts, request_id, web_user_id, session_hash, source_ip,
                method, route_name, capability, target, result
         FROM web_audit
         WHERE (?1 IS NULL OR id < ?1)
           AND (?2 IS NULL OR result = ?2)
           AND (?3 IS NULL OR route_name = ?3)
         ORDER BY id DESC
         LIMIT ?4",
    )?;
    let rows = stmt.query_map(
        params![filter.cursor_id, filter.result, filter.route_name, fetch as i64],
        |row| {
            Ok(Row {
                id: row.get(0)?,
                ts: row.get(1)?,
                request_id: row.get(2)?,
                web_user_id: row.get(3)?,
                session_hash: row.get(4)?,
                source_ip: row.get(5)?,
                method: row.get(6)?,
                route_name: row.get(7)?,
                capability: row.get(8)?,
                target: row.get(9)?,
                result: row.get(10)?,
            })
        },
    )?;
    rows.collect()
}
