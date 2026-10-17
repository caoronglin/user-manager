# Changelog

## Unreleased

### Added

- Add a read-only **Health check** page to the Web console: it probes service health, the current session, snapshot freshness for every permitted read capability, and the Web configuration endpoints, then reports pass / warning / failed / skipped results with an overall score. No new endpoint, no privileged action and no write path is involved.
- Add client-side search, pagination, sorting and date-range filtering to the users, resources, reports, SMB, notifications and audit lists; notification lists can now filter by event type.
- Expose `version` and `uptime_seconds` on the public `/api/health` response (no host, path, account or configuration details are included).
- Add **Web users** and **Sessions** pages to the console, giving `web_users.manage` / `sessions.manage` holders a UI for the existing `/api/web-users` and `/api/sessions` endpoints: create users with role and password policy, change role, reset a password, delete a user (never the signed-in one), and revoke other active sessions while leaving the current session alone.
- Persist Web security audit rows in `web_audit` for login success/failure/throttling, logout, MFA setup/verify/challenge/disable, API token creation/revocation and Web user management. Only fixed route/capability/target/result labels, the Web user id, the session hash and the client-IP placeholder are stored — never passwords, TOTP codes, cookies, CSRF tokens or token plaintext.
- Add read-only `GET /api/web-audit` (`settings.manage`) with newest-first cursor pagination and `result` / `route_name` filters. `session_hash` is truncated to its first 12 characters before leaving the server.
- Add a **Security audit** console page (`#/web-audit`) that renders the same fixed, redacted audit events with result tags and cursor paging.
- Add read-only `GET /api/checkup` (`dashboard.read`): one aggregate request returns the version, uptime, per-capability snapshot freshness (filtered by the caller's RBAC) and the validated manifest overall status. The **Health check** page now derives all snapshot rows from this single response instead of probing every read endpoint.

### Fixed

- Derive the local host id from the validated `hosts` snapshot envelope in `GET /api/hosts/:id`; the previous check read a field that the snapshot data never contains, so every host id was reported as unmatched. `GET /api/hosts/:id/gpu` now returns 404 for unknown hosts instead of replying with the local GPU snapshot for any id.
- Rate-limit `POST /api/auth/mfa/challenge` with the same IP + user exponential backoff as login, so a pending session cannot be used to brute-force a 6-digit TOTP code.
- Return 404 when `PATCH /api/web-users/:id` targets an unknown web user instead of silently returning 200.
- Expand the "system and settings" submenu whenever a nested page (health, MFA, API tokens, WeCom settings) is opened directly by hash, and remove two dead variables in the dashboard and users pages.
- Pin the transitive `source-map-js` dependency to 1.2.2 via an npm `override`, clearing the three high-severity `npm audit` findings that would fail the CI frontend job.
- Run the frontend component tests with `--test-concurrency=1`; the parallel runner intermittently hits thread-spawn limits in constrained containers, which the repository already documents as an environment-level flake.

### Validation

- Backend: `cargo test --locked` passes (28 unit + 61 integration tests, 89 total, including the new `web_audit`, `web_audit_api` and `checkup_api` suites); `cargo clippy --locked --all-targets -- -D warnings` is clean. `cargo fmt --check` is inconclusive in this checkout because the installed rustfmt (1.99.1) reformats files that older releases left unchanged; only intentionally edited files were kept formatted.
- Frontend: `npm test` passes 29/29 (access 9, health 7, identity-admin 8, web-audit 5), `npm run build` succeeds, and `npm audit --audit-level=high` reports 0 vulnerabilities.
- Shell: full regression (`--level all`) passes 44 suites with 0 failures and 1 optional performance suite skipped; `shellcheck --severity=error` and `shfmt -d` (v3.12.0) both scan 137 tracked scripts with 0 findings.
- These checks ran locally with a self-installed Rust toolchain; no target-host deployment, live WeCom delivery or full WCAG audit was performed.

## 0.3.0 (unreleased — 已推送 main，未打 tag)

> 状态说明：本节记录的是**尚未发布**的候选版本。截至 2026-10-11，远端 tag 仍只有 `v0.1.0`、`v0.2.0` 两个，但本文件与其支撑代码**已进入 Git 历史并推送到 `origin/main`**。此前 2026-10-02 记录的「未进入 Git 历史」已随本次推送失效。
>
> 另需注意：`main` 曾于 `0f6bee5` (09-23) 处分叉，远端一条线自行发布了 `release: prepare v0.3.0`（`ef197a6`），另一条线在本地继续开发后合并回主线（`39d7002`）。比对证明远端内容已被本地全部覆盖（67/86 文件逐字节相同，仅远端存在的文件为 0），合并未改变任何文件内容，但远端那条线曾把本节标题写作 `0.3.0 — 2026-09-25`，**该日期从未真正发布**，不应据此认定 0.3.0 已发布。
> 下方 Validation 段落记录的是干净克隆环境下的验证结果，当前工作树的实测差异见 [`docs/STATUS.md`](docs/STATUS.md)。
> 打 tag 并通过 CI 后，请将本节标题改为 `## 0.3.0 — <发布日期>`。

- Add a separate WeCom outbox worker for fixed-template `security.login_failed`, `security.token_revoked`, and `snapshot.freshness_changed` alerts; payloads exclude personal and notification details.
- Improve keyboard access for navigation, account menus, audit/log filters, quota details, and narrow-screen data tables; add skip-to-main and loading/error/empty announcements.
- Add Rust formatting, Clippy, backend test, frontend production build, and high-severity npm audit jobs to GitHub Actions.
- Route locked frontend package downloads through the public npm registry so GitHub runners do not depend on a regional mirror.
- Fix ACL cache lookups with strict shell unset-variable checking and render usage-bar ANSI colors correctly.
- Emit a fixed, deduplicated inbox notification in the same database transaction as the first successful API token revocation.
- Emit a fixed `security.login_failed` inbox event only for verified bad passwords, globally deduplicated in five-minute buckets without retaining username, IP or password.
- Observe validated snapshot-manifest freshness transitions and notify only on fresh/stale changes; missing, invalid and indeterminate manifests do not alert.
- Limit WeCom event subscriptions to event types the delivery worker can actually send.
- Replace deprecated Ant Design `Alert.message` and `Card.bordered` props with their current equivalents.
- Replace deprecated Drawer `width` props and keep the Chinese sign-in button's accessible name aligned with its visible text.
- Fix the execution-plan regression fixture host keys; the full shell regression now passes (41 suites, one optional performance suite skipped).

### Validation

- Rust formatting, Clippy, and all 65 backend tests pass.
- All seven GitHub Actions jobs pass, including ShellCheck, shell regressions, Rust, frontend build and audit, security scanning, documentation, and shfmt.
- Security-hardening shell tests pass (24 passed; one optional SQLite/jq test skipped because those tools are absent locally).
- Temporary browser checks cover password plus TOTP sign-in, key flows, permissions, keyboard navigation, and narrow tables; full WCAG/screen-reader review remains outstanding.
- No target host or live WeCom credential was available, and no external message was sent. Validate host permissions/service behavior and live delivery before deployment.

## 0.2.0 — 2026-09-24

- Add the React/Vite Web console with MFA login, capability-aware pages, system snapshots, audit/log/report views, and WeCom settings/history.
- Add encrypted WeCom configuration, bounded retries and delivery history, plus a read-only root event spool for user creation/disable events with inbox deduplication and five-minute suppression.
- Extend system snapshots with Ubuntu, CPU/memory/pressure, filesystem/inode, systemd, APT/reboot and AppArmor summaries.
- Harden snapshot writes, secret storage, private-file ownership/modes, host inventory validation, and systemd isolation.
- Restore executable Git modes for CLI entrypoints and ignore frontend build artifacts.

### Validation

- Rust: fmt and Clippy pass; 51 tests pass.
- Frontend: offline dependency install and production build pass; npm reports no known dependency vulnerabilities.
- Focused shell security, snapshot, event-spool, and systemd-boundary suites pass.
- Full shell regression: 38 suites pass; three Host/SSH-related suites are blocked by this container's non-root-owned `/tmp`; one optional performance suite is skipped.
- Published on GitHub: https://github.com/caoronglin/user-manager/releases/tag/v0.2.0. Browser visual/accessibility checks and target-host deployment validation remain pending.
