//! `GET /api/checkup`：控制台「管理体检」的后端聚合只读接口（P2/P5）。
//!
//! 设计目的：把前端逐接口探测快照新鲜度收敛为一次请求，并给出与后端一致的
//! manifest 总体状态，减少「体检页一次发 13 个 GET」的噪音。
//!
//! 安全边界：
//! - capability `dashboard.read`（默认拒绝），且逐 kind 再次按 RBAC 白名单过滤：
//!   调用者没有某快照的读取能力时，该 kind 根本不出现在响应里；
//! - 只读 Snapshot 元数据（present/fresh/stale/age/generated_at/threshold），
//!   不返回快照内容，不读任意路径，不 fork 任何进程；
//! - 只暴露 `version` / `uptime_seconds` 与快照新鲜度，不含主机、账号或配置。

use axum::extract::State;
use axum::http::HeaderMap;
use axum::Json;
use serde_json::{json, Value};

use crate::auth::guard::authenticate;
use crate::auth::rbac;
use crate::error::ApiError;
use crate::state::SharedState;
use crate::store::snapshot::SNAPSHOT_KINDS;

fn now_unix() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|duration| duration.as_secs() as i64)
        .unwrap_or(0)
}

/// GET /api/checkup —— 后端聚合体检：版本、运行时长、按能力过滤的快照新鲜度与 manifest 总状态。
async fn checkup(
    State(state): State<SharedState>,
    headers: HeaderMap,
) -> Result<Json<Value>, ApiError> {
    let auth = authenticate(&state, &headers)?;
    auth.require("dashboard.read")?;

    let now = now_unix();
    let mut snapshots: Vec<Value> = Vec::new();
    for kind in SNAPSHOT_KINDS {
        // manifest 有独立语义（它描述其它快照的总体状态），不当作普通 kind 返回。
        if *kind == "manifest" {
            continue;
        }
        let Some(capability) = rbac::capability_for_snapshot(kind) else {
            continue;
        };
        if !auth.capabilities.allows(capability) {
            continue;
        }
        let freshness = state.snapshots.freshness(kind, now);
        snapshots.push(json!({
            "kind": kind,
            "capability": capability,
            "freshness": serde_json::to_value(&freshness).unwrap_or(Value::Null),
        }));
    }

    let manifest_freshness = state.snapshots.freshness("manifest", now);
    // `overall` 由可信采集器写入并已通过 SnapshotStore 校验（fresh/partial/stale/unavailable）。
    let manifest_overall = state
        .snapshots
        .read("manifest")
        .and_then(|envelope| envelope.data.get("overall").cloned())
        .and_then(|value| value.as_str().map(str::to_string));

    Ok(Json(json!({
        "ok": true,
        "data": {
            "version": env!("CARGO_PKG_VERSION"),
            "uptime_seconds": crate::http::routes::uptime_seconds(),
            "checked_at": now,
            "snapshots": snapshots,
            "manifest": {
                "freshness": serde_json::to_value(&manifest_freshness).unwrap_or(Value::Null),
                "overall": manifest_overall,
            },
        }
    })))
}

pub fn router() -> axum::Router<SharedState> {
    axum::Router::new().route("/api/checkup", axum::routing::get(checkup))
}
