import { queryString } from './api.js';

// type 为空/未选时不写入查询串，未筛选的 URL 保持与之前完全一致。
export function notificationsUrl(unreadOnly, cursor, type) {
  return '/api/notifications?' + queryString({
    unread: unreadOnly ? 1 : undefined,
    limit: 100,
    type: type || undefined,
    cursor_ts: cursor?.created_at,
    cursor_id: cursor?.id,
  });
}

export function tokenStatus(token, now = Date.now()) {
  if (token.revoked) return 'revoked';
  const expires = Number(token.expires_at);
  if (token.expires_at == null || !Number.isFinite(expires)) return 'unknown';
  return expires * 1000 <= now ? 'expired' : 'active';
}

export function validTokenName(value) {
  const name = typeof value === 'string' ? value.trim() : '';
  return name.length > 0 && new TextEncoder().encode(name).length <= 64;
}
