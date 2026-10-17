import test from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import vm from 'node:vm';
import { transformWithOxc } from 'vite';
import * as api from '../src/api.js';

// Execute the real page code with UI/network boundaries stubbed. These are
// component-contract tests, not browser/layout or backend integration tests.
async function harness() {
  const calls = [], states = [];
  let index = 0;
  let endpoint = { data: { items: [], next_cursor: null }, loading: false, error: null, refresh() {} };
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
  const antd = Object.fromEntries(['Button', 'Input', 'Select', 'Table', 'Tag'].map((name) => [name, name]));
  antd.Typography = { Text: 'Text', Paragraph: 'Paragraph' };
  const ui = Object.fromEntries(['ContentCard', 'DataState', 'EmptyState', 'PageHeader', 'Icon'].map((name) => [name, name]));
  ui.useEndpoint = (url) => { calls.push(['endpoint', url]); return endpoint; };
  const context = vm.createContext({ console, Date, URLSearchParams, localStorage: { getItem: () => null } });
  const stubs = {
    react: { default: hooks, ...hooks },
    antd,
    './api.js': api,
    './App.jsx': { useLanguage: () => ({ text: (zh) => zh, language: 'zh' }) },
    './ui.jsx': ui,
  };
  const source = await readFile(new URL('../src/web-audit.jsx', import.meta.url), 'utf8');
  const { code } = await transformWithOxc(source, 'web-audit.jsx', { jsx: { runtime: 'classic' } });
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
    calls,
    render(props = {}) { index = 0; return mod.namespace.WebAuditPage(props); },
    setEndpoint(value) { endpoint = value; },
    lastUrl() { return this.calls.filter((call) => call[0] === 'endpoint').at(-1)[1]; },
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
function table(tree) {
  return nodes(tree, (node) => node.type === 'Table')[0];
}
function column(tableNode, key) {
  return tableNode.props.columns.find((item) => item.key === key || (!item.key && item.dataIndex === key));
}
function button(tree, label) {
  return nodes(tree, (node) => node.type === 'Button' && node.props.children.includes(label))[0];
}
function selects(tree) {
  return nodes(tree, (node) => node.type === 'Select');
}
function input(tree) {
  return nodes(tree, (node) => node.type === 'Input')[0];
}

const ITEMS = [
  {
    id: 2, ts: 1_700_000_100, request_id: 'r-2', web_user_id: 'u-admin',
    session_hash: 'abcdef123456', source_ip: 'unknown', method: 'POST',
    route_name: 'POST /api/auth/login', capability: null, target: 'login', result: 'success',
  },
  {
    id: 1, ts: 1_700_000_000, request_id: null, web_user_id: null,
    session_hash: null, source_ip: 'unknown', method: 'POST',
    route_name: 'POST /api/auth/login', capability: null, target: 'login', result: 'denied',
  },
];

test('renders audit rows and maps result labels to tags', async () => {
  const h = await harness();
  h.setEndpoint({ data: { items: ITEMS, next_cursor: null }, loading: false, error: null, refresh() {} });
  const tree = h.render();

  const view = table(tree);
  assert.equal(view.props.dataSource.length, 2);
  assert.equal(column(view, 'id'), undefined, 'id is only the row key, not a visible column');
  const success = column(view, 'result').render('success');
  const denied = column(view, 'result').render('denied');
  assert.equal(success.type, 'Tag');
  assert.equal(success.props.color, 'success');
  assert.deepEqual(success.props.children, ['成功']);
  assert.equal(denied.props.color, 'error');
  assert.deepEqual(denied.props.children, ['拒绝']);
  // 会话列只渲染后端已脱敏的 12 位前缀。
  assert.equal(column(view, 'session_hash').render('abcdef123456').props.children[0], 'abcdef123456');
  assert.equal(column(view, 'route_name').render('POST /api/auth/login').props.children[0], 'POST /api/auth/login');
});

test('default request is a plain limit=50 with no empty filters', async () => {
  const h = await harness();
  h.render();
  assert.equal(h.lastUrl(), '/api/web-audit?limit=50');
});

test('apply filters rebuilds the URL and resets the cursor stack', async () => {
  const h = await harness();
  h.setEndpoint({ data: { items: ITEMS, next_cursor: 7 }, loading: false, error: null, refresh() {} });
  let tree = h.render();
  button(tree, '下一页').props.onClick();
  tree = h.render();
  assert.match(h.lastUrl(), /cursor_id=7/);

  // Select 顺序：结果筛选、每页条数。
  const filters = selects(tree);
  filters[0].props.onChange('denied');
  input(tree).props.onChange({ target: { value: 'POST /api/auth/login' } });
  filters[1].props.onChange(100);
  // 与真实 React 一样，draft 变更先重渲染，apply 闭包才能读到新值。
  tree = h.render();
  button(tree, '应用筛选').props.onClick();
  tree = h.render();
  assert.equal(
    h.lastUrl(),
    '/api/web-audit?limit=100&result=denied&route_name=POST+%2Fapi%2Fauth%2Flogin',
  );
});

test('cursor paging moves forward and back', async () => {
  const h = await harness();
  h.setEndpoint({ data: { items: ITEMS, next_cursor: 7 }, loading: false, error: null, refresh() {} });
  let tree = h.render();
  button(tree, '下一页').props.onClick();
  tree = h.render();
  assert.match(h.lastUrl(), /cursor_id=7/);

  const previous = button(tree, '上一页');
  assert.equal(previous.props.disabled, false);
  previous.props.onClick();
  h.render();
  assert.equal(h.lastUrl(), '/api/web-audit?limit=50');
});

test('empty results show the empty state and disable Next', async () => {
  const h = await harness();
  h.setEndpoint({ data: { items: [], next_cursor: null }, loading: false, error: null, refresh() {} });
  const tree = h.render();
  const dataState = nodes(tree, (node) => node.type === 'DataState')[0];
  assert.equal(dataState.props.empty, true, 'DataState must be told the list is empty');
  assert.equal(button(tree, '下一页').props.disabled, true);
  assert.equal(button(tree, '上一页').props.disabled, true);
});
