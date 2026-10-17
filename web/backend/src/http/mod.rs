//! HTTP 层：路由组装、统一响应信封、中间件。

pub mod admin_api;
pub mod audit;
pub mod audit_api;
pub mod checkup_api;
pub mod logs_api;
pub mod middleware;
pub mod notifications_api;
pub mod read_api;
pub mod reports_api;
pub mod response;
pub mod routes;
pub mod tokens_api;
pub mod web_audit_api;
pub mod wecom_api;

pub use routes::build_router;
