import test from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import vm from 'node:vm';
import { transformWithOxc } from 'vite';
import * as api from '../src/api.js';

// Execute the real health page with UI/network boundaries stubbed. These are
// component-contract tests, not browser/layout or backend integration tests.
async function harness() {
  const requests = [];
  const states = [];
  let index = 0;
  const fresh = () => ({ data: {}, meta: { freshness: { present: true, stale: false, age_seconds: 5, generated_at: '2026-10-18T00:00:00Z' } } });
  let respond = async (url) => (url === '/api/health' ? { data: { status: 'up' }, meta: {} } : fresh());
  const element = (type, props, ...children) => ({ type, props: { ...props, children } });
  const hooks = {
    createElement: element, Fragment: 'Fragment', createContext: () => ({ Provider: 'Provider' }),
    useContext: () => ({}), useEffect() {}, useCallback: (fn) => fn, useMemo: (fn) => fn(),
    useState(initial) {
      const slot = index++;
      if (!(slot in states)) states[slot] = typeof initial === 'function' ? initial() : initial;
      return [states[slot], (value) => { states[slot] = typeof value === 'function' ? value(states[slot]) : value; }];
    },
  };
  const antd = Object.fromEntries(['Button', 'Progress', 'Skeleton', 'Space', 'Table', 'Tag', 'Tooltip'].map((name) => [name, name]));
  antd.Typography = { Text: 'Text', Paragraph: 'Paragraph', Title: 'Title' };
  const ui = Object.fromEntries(['ContentCard', 'DataState', 'EmptyState', 'PageHeader', 'Icon', 'SnapshotStatus'].map((name) => [name, name]));
  const context = vm.createContext({ console, TextEncoder, Date, URLSearchParams });
  const stubs = {
    react: { default: hooks, ...hooks },
    antd,
    './api.js': { ...api, apiRequest: async (...args) => { requests.push(args[0]); return respond(...args); } },
    './App.jsx': { useLanguage: () => ({ text: (zh) => zh, language: 'zh' }) },
    './ui.jsx': ui,
  };
  const source = await readFile(new URL('../src/health.jsx', import.meta.url), 'utf8');
  const { code } = await transformWithOxc(source, 'health.jsx', { jsx: { runtime: 'classic' } });
  const mod = new vm.SourceTextModule(code, { context });
  await mod.link((specifier) => {
    const exports = stubs[specifier];
    assert.ok(exports, 'Unexpected dependency: ' + specifier);
    return new vm.SyntheticModule(Object.keys(exports), function () {
      for (const [key, value] of Object.entries(exports)) this.setExport(key, value);
    }, { context });
  });
  await mod.evaluate();
  return {
    pages: mod.namespace,
    requests,
    render(props) { index = 0; return mod.namespace.HealthCheckPage(props); },
    setRespond(fn) { respond = fn; },
  };
}

function nodes(tree, predicate) {
  const found = [];
  function walk(value) {
    if (Array.isArray(value)) return value.forEach(walk);
    if (!value || typeof value !== 'object') return;
    if (value.type && predicate(value)) found.push(value);
    if (value.props) Object.values(value.props).forEach(walk);
  }
  walk(tree);
  return found;
}
function node(tree, type) { return nodes(tree, (n) => n.type === type)[0]; }
function row(tree, key) { return node(tree, 'Table').props.dataSource.find((item) => item.key === key); }
function summary(tree) {
  return {
    percent: node(tree, 'Progress').props.percent,
    tags: nodes(tree, (n) => n.type === 'Tag').map((tag) => tag.props.children).join(' '),
  };
}
// 渲染 → 点击「开始体检」→ 再次渲染取最新 state。测试 harness 的 useState 只是普通槽位，
// 只有重新渲染才能看到 start() 写入的结果。
async function runCheck(h, props) {
  const tree = h.render(props);
  await node(tree, 'Button').props.onClick();
  return h.render(props);
}

const ALL_CAPABILITIES = ['dashboard.read', 'users.read', 'resource.read', 'smb.read', 'hosts.read', 'gpu.read', 'reports.read', 'notifications.read', 'wecom.manage', 'tokens.manage'];
const IDENTITY = { username: 'admin', role: 'admin', capabilities: ALL_CAPABILITIES, mfa_enabled: true };

test('every enabled check passes when all endpoints respond with a fresh snapshot', async () => {
  const h = await harness();
  const tree = await runCheck(h, { identity: IDENTITY, capabilities: new Set(ALL_CAPABILITIES) });

  const rows = node(tree, 'Table').props.dataSource;
  assert.equal(rows.length, 13);
  assert.equal(rows.filter((item) => item.state === 'pass').length, 13);
  assert.equal(rows.filter((item) => item.state === 'fail').length, 0);
  assert.ok(h.requests.includes('/api/health'), 'service reachability must probe /api/health');
  assert.ok(h.requests.includes('/api/hosts/local/gpu'));
  assert.equal(h.requests.every((url) => !url.includes('?')), true, 'health check only issues plain GETs');

  const total = summary(tree);
  assert.equal(total.percent, 100);
  assert.match(total.tags, /通过 13/);
  assert.match(total.tags, /失败 0/);
  assert.match(total.tags, /跳过 0/);
  assert.equal(node(tree, 'Button').props.children.join(''), '重新体检', 'the button becomes a re-run action once results exist');
});

test('the page header states the read-only boundary', async () => {
  const h = await harness();
  const tree = h.render({ identity: IDENTITY, capabilities: new Set(ALL_CAPABILITIES) });
  assert.equal(node(tree, 'Button').props.children.join(''), '开始体检');
  assert.equal(node(tree, 'PageHeader').props.title, '管理体检');
  const description = node(tree, 'PageHeader').props.description;
  assert.match(description, /只读自检/);
  assert.match(description, /不执行任何系统命令/);
  assert.match(description, /不会修改任何配置/);
});

test('a failing endpoint fails only its own check and still renders the rest', async () => {
  const h = await harness();
  h.setRespond(async (url) => {
    if (url === '/api/resources/summary') throw new api.ApiError('无法连接到服务，请检查网络或服务状态。', 0);
    return url === '/api/health'
      ? { data: { status: 'up' }, meta: {} }
      : { data: {}, meta: { freshness: { present: true, stale: false, age_seconds: 5, generated_at: '2026-10-18T00:00:00Z' } } };
  });
  const tree = await runCheck(h, { identity: IDENTITY, capabilities: new Set(ALL_CAPABILITIES) });

  const rows = node(tree, 'Table').props.dataSource;
  const failed = row(tree, 'resources');
  assert.equal(failed.state, 'fail');
  assert.match(failed.detail, /无法连接到服务/);
  assert.equal(row(tree, 'users').state, 'pass');
  assert.equal(row(tree, 'system').state, 'pass');
  assert.equal(row(tree, 'service').state, 'pass');

  const total = summary(tree);
  assert.equal(rows.filter((item) => item.state === 'fail').length, 1);
  assert.equal(total.percent, Math.round((12 / 13) * 100));
  assert.match(total.tags, /失败 1/);
});

test('missing capabilities skip their checks without issuing a request', async () => {
  const h = await harness();
  const tree = await runCheck(h, { identity: { username: 'viewer', role: 'viewer', capabilities: [], mfa_enabled: false }, capabilities: new Set() });

  const rows = node(tree, 'Table').props.dataSource;
  assert.equal(rows.filter((item) => item.state === 'skipped').length, 10);
  assert.deepEqual(h.requests, ['/api/health']);
  assert.equal(row(tree, 'system').state, 'skipped');
  assert.equal(row(tree, 'tokens').state, 'skipped');
  assert.equal(row(tree, 'service').state, 'pass');
  assert.equal(row(tree, 'session').state, 'pass');
  assert.equal(row(tree, 'mfa').state, 'warn');

  const total = summary(tree);
  assert.equal(total.percent, Math.round((2 / 3) * 100));
  assert.match(total.tags, /跳过 10/);
});

test('stale or missing snapshots warn instead of failing', async () => {
  const h = await harness();
  h.setRespond(async (url) => {
    if (url === '/api/health') return { data: { status: 'up' }, meta: {} };
    return url === '/api/users'
      ? { data: {}, meta: { freshness: { present: false, stale: false } } }
      : { data: {}, meta: { freshness: { present: true, stale: true, generated_at: '2026-10-17T00:00:00Z' } } };
  });
  const tree = await runCheck(h, { identity: IDENTITY, capabilities: new Set(ALL_CAPABILITIES) });

  assert.equal(row(tree, 'users').state, 'warn');
  assert.match(row(tree, 'users').detail, /尚未生成该快照/);
  assert.equal(row(tree, 'hosts').state, 'warn');
  assert.match(row(tree, 'hosts').detail, /数据已过期/);
  assert.equal(row(tree, 'service').state, 'pass');
  // 13 项全部执行：6 项通过（服务/会话/双重验证 + 3 项不依赖快照的配置类接口），
  // 7 项因快照缺失或过期记警告，0 项失败。
  assert.equal(summary(tree).percent, 46);
});

test('a 403 explains the missing permission instead of leaking a raw failure', async () => {
  const h = await harness();
  h.setRespond(async (url) => {
    if (url === '/api/settings/wecom') throw new api.ApiError('当前账号没有查看此数据的权限。', 403);
    return url === '/api/health' ? { data: { status: 'up' }, meta: {} } : { data: {}, meta: { freshness: { present: true, stale: false, generated_at: '2026-10-18T00:00:00Z' } } };
  });
  const tree = await runCheck(h, { identity: IDENTITY, capabilities: new Set(ALL_CAPABILITIES) });

  assert.equal(row(tree, 'wecom').state, 'fail');
  assert.match(row(tree, 'wecom').detail, /当前账号无权限/);
  assert.equal(row(tree, 'tokens').state, 'pass');
});

test('configuration endpoints pass without snapshot freshness metadata', async () => {
  // /api/notifications/unread-count、/api/settings/wecom、/api/api-tokens 读的是 Web
  // 自身数据库，响应里没有 meta.freshness；它们不能被误判成「快照未生成」。
  const h = await harness();
  h.setRespond(async (url) => {
    if (url === '/api/notifications/unread-count') return { data: { unread: 3 } };
    if (url === '/api/settings/wecom') return { data: { webhook_configured: true } };
    if (url === '/api/api-tokens') return { data: { tokens: [{ id: 'a' }, { id: 'b' }] } };
    return { data: {}, meta: { freshness: { present: true, stale: false, generated_at: '2026-10-18T00:00:00Z' } } };
  });
  const tree = await runCheck(h, { identity: IDENTITY, capabilities: new Set(ALL_CAPABILITIES) });

  assert.equal(row(tree, 'notifications').state, 'pass');
  assert.match(row(tree, 'notifications').detail, /3/);
  assert.equal(row(tree, 'wecom').state, 'pass');
  assert.match(row(tree, 'wecom').detail, /已配置/);
  assert.equal(row(tree, 'tokens').state, 'pass');
  assert.match(row(tree, 'tokens').detail, /2/);
});
