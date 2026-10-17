import test from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import vm from 'node:vm';
import { transformWithOxc } from 'vite';
import * as api from '../src/api.js';

// Execute the real page code with UI/network boundaries stubbed. These are
// component-contract tests, not browser/layout or backend integration tests.
async function harness(filename = 'identity-admin.jsx') {
  const calls = [], notices = [], states = [], forms = [];
  let index = 0, formIndex = 0;
  let validate = async () => ({});
  let request = async () => ({ data: { users: [], sessions: [] } });
  let endpoint = { data: { users: [], sessions: [] }, loading: false, refresh() {} };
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
  // 每个 Form.useForm() 调用拿到自己的表单对象，顺序与组件里的 hook 顺序一致，
  // 因此 render() 每次重置计数器后映射保持稳定。
  const useForm = () => {
    const slot = formIndex++;
    if (!forms[slot]) {
      forms[slot] = {
        validateFields: () => validate(),
        resetFields() { calls.push(['reset', slot]); },
        setFieldsValue(value) { calls.push(['setFields', slot, value]); },
        getFieldValue: () => 'viewer',
      };
    }
    return [forms[slot]];
  };
  const antd = Object.fromEntries(['Alert','Button','Input','InputNumber','Select','Space','Table','Tag'].map(name => [name, name]));
  antd.Form = Object.assign(() => {}, { Item: 'Form.Item', useForm });
  antd.Modal = Object.assign(() => {}, { useModal: () => [{ confirm: (options) => calls.push(['confirm', options]) }, 'modal-context'] });
  antd.Typography = { Text: 'Text', Paragraph: 'Paragraph' };
  antd.message = { useMessage: () => [{ success: (s) => notices.push(['success', s]), error: (s) => notices.push(['error', s]) }, 'toast-context'] };
  const ui = Object.fromEntries(['ContentCard','DataState','EmptyState','PageHeader','Icon'].map(name => [name, name]));
  ui.useEndpoint = (url) => { calls.push(['endpoint', url]); return endpoint; };
  const context = vm.createContext({ console, TextEncoder, Date, URLSearchParams,
    localStorage: { getItem: () => null }, window: { location: { hash: '#/web-users' } } });
  const stubs = {
    react: { default: hooks, ...hooks }, antd,
    './api.js': { ...api, apiRequest: async (...args) => { calls.push(['request', ...args]); return request(...args); } },
    './App.jsx': { useLanguage: () => ({ text: (zh) => zh, language: 'zh' }) },
    './ui.jsx': ui,
  };
  const source = await readFile(new URL('../src/' + filename, import.meta.url), 'utf8');
  const { code } = await transformWithOxc(source, filename, { jsx: { runtime: 'classic' } });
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
    pages: mod.namespace, calls, notices, states, modal: antd.Modal,
    render(component, props) { index = 0; formIndex = 0; return component(props); },
    setValidate(fn) { validate = fn; }, setRequest(fn) { request = fn; },
    setEndpoint(value) { endpoint = value; },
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
function button(tree, label) {
  return nodes(tree, (n) => n.type === 'Button' && n.props.children.includes(label))[0];
}
function table(tree) {
  return nodes(tree, (n) => n.type === 'Table')[0];
}
function column(tableNode, key) {
  // antd 允许 column 只写 dataIndex；测试同时接受 key 与 dataIndex 两种写法。
  return tableNode.props.columns.find((c) => c.key === key || (!c.key && c.dataIndex === key));
}
// antd 的 validateFields 失败会抛带 errorFields 的错误；复现它才能验证「不发请求」。
function validationError() {
  const error = new Error('validation failed');
  error.errorFields = [{ name: ['username'], errors: ['bad'] }];
  return error;
}

const ADMIN = { id: 'u-admin', username: 'admin', role: 'web_admin', mfa_enabled: true };
const VIEWER = { id: 'u-view', username: 'viewer', role: 'viewer', mfa_enabled: false };

test('WebUsersPage lists web users and never offers deleting the signed-in account', async () => {
  const h = await harness();
  h.setEndpoint({ data: { users: [ADMIN, VIEWER] }, loading: false, refresh() {} });
  const tree = h.render(h.pages.WebUsersPage, { identity: { id: 'u-admin', username: 'admin' } });
  const view = table(tree);
  assert.equal(view.props.dataSource.length, 2);
  assert.deepEqual(view.props.dataSource.map((row) => row.username), ['admin', 'viewer']);
  const actions = column(view, 'actions');
  const mine = actions.render(null, ADMIN);
  const myDelete = nodes(mine, (n) => n.type === 'Button' && n.props.children.includes('删除'))[0];
  assert.equal(myDelete.props.disabled, true);
  assert.match(myDelete.props.title, /不能删除当前登录用户/);
  const other = actions.render(null, VIEWER);
  const otherDelete = nodes(other, (n) => n.type === 'Button' && n.props.children.includes('删除'))[0];
  assert.equal(otherDelete.props.disabled, false);
  // 双重验证列按 mfa_enabled 渲染两个不同的 Tag。
  assert.match(column(view, 'mfa_enabled').render(true).props.children[0], /已启用/);
  assert.match(column(view, 'mfa_enabled').render(false).props.children[0], /未启用/);
});

test('creating a web user validates first and then POSTs /api/web-users', async () => {
  const h = await harness();
  h.setEndpoint({ data: { users: [ADMIN] }, loading: false, refresh() {} });
  h.setValidate(async () => { throw validationError(); });
  const tree = h.render(h.pages.WebUsersPage, { identity: { id: 'u-admin' } });
  const createModal = nodes(tree, (n) => n.type === h.modal && n.props.title === '新建用户')[0];
  assert.ok(createModal);
  await createModal.props.onOk();
  assert.equal(h.calls.filter((c) => c[0] === 'request').length, 0, 'validation failure must not reach the network');
  assert.equal(h.notices.length, 0, 'validation failure is shown by the form, not as an error toast');

  h.setValidate(async () => ({ username: 'ops_viewer', password: 'long-enough-pw', role: 'operator' }));
  await createModal.props.onOk();
  const [call] = h.calls.filter((c) => c[0] === 'request');
  assert.equal(call[1], '/api/web-users');
  assert.equal(call[2].method, 'POST');
  assert.equal(JSON.stringify(call[2].body), JSON.stringify({ username: 'ops_viewer', password: 'long-enough-pw', role: 'operator' }));
  assert.equal(h.notices[0][0], 'success');
});

test('role change and password reset PATCH the user and warn about session invalidation', async () => {
  const h = await harness();
  h.setEndpoint({ data: { users: [ADMIN, VIEWER] }, loading: false, refresh() {} });
  const props = { identity: { id: 'u-admin' } };
  const tree = h.render(h.pages.WebUsersPage, props);
  const actions = column(table(tree), 'actions');

  h.setValidate(async () => ({ role: 'operator' }));
  await nodes(actions.render(null, VIEWER), (n) => n.type === 'Button' && n.props.children.includes('改角色'))[0].props.onClick();
  // 打开 Modal 后重新渲染：onOk 闭包要拿到新的 roleTarget（stale tree 里还是 null）。
  const afterRole = h.render(h.pages.WebUsersPage, props);
  const roleModal = nodes(afterRole, (n) => n.type === h.modal && n.props.title === '修改角色')[0];
  await roleModal.props.onOk();
  const patch = h.calls.filter((c) => c[0] === 'request').at(-1);
  assert.equal(patch[1], '/api/web-users/u-view');
  assert.equal(patch[2].method, 'PATCH');
  assert.equal(JSON.stringify(patch[2].body), JSON.stringify({ role: 'operator' }));
  assert.match(h.notices.at(-1)[1], /会话已失效/);

  h.setValidate(async () => ({ password: 'another-long-pw' }));
  const actionsAgain = column(table(afterRole), 'actions');
  await nodes(actionsAgain.render(null, VIEWER), (n) => n.type === 'Button' && n.props.children.includes('重置密码'))[0].props.onClick();
  const afterPassword = h.render(h.pages.WebUsersPage, props);
  const passwordModal = nodes(afterPassword, (n) => n.type === h.modal && n.props.title === '重置密码')[0];
  await passwordModal.props.onOk();
  const reset = h.calls.filter((c) => c[0] === 'request').at(-1);
  assert.equal(reset[1], '/api/web-users/u-view');
  assert.equal(reset[2].method, 'PATCH');
  assert.equal(JSON.stringify(reset[2].body), JSON.stringify({ password: 'another-long-pw' }));
  assert.match(h.notices.at(-1)[1], /会话已失效/);
});

test('delete failures reject the confirmation promise for retry', async () => {
  const h = await harness();
  h.setEndpoint({ data: { users: [ADMIN, VIEWER] }, loading: false, refresh() {} });
  h.setRequest(async () => { throw new Error('failed'); });
  const tree = h.render(h.pages.WebUsersPage, { identity: { id: 'u-admin' } });
  const actions = column(table(tree), 'actions');
  nodes(actions.render(null, VIEWER), (n) => n.type === 'Button' && n.props.children.includes('删除'))[0].props.onClick();
  const options = h.calls.find((c) => c[0] === 'confirm')[1];
  await assert.rejects(options.onOk(), /failed/);
  assert.equal(h.notices.at(-1)[0], 'error');
  assert.equal(h.calls.filter((c) => c[0] === 'request').at(-1)[1], '/api/web-users/u-view');
});

test('SessionsPage sorts newest first and derives MFA and status labels', async () => {
  const h = await harness();
  const now = Math.floor(Date.now() / 1000);
  h.setEndpoint({
    data: { sessions: [
      { id: 'a'.repeat(64), user_id: 'u-old', role: 'viewer', created_at: now - 900, expires_at: now - 100, mfa_required: false, mfa_done: false, current: false },
      { id: 'b'.repeat(64), user_id: 'u-new', role: 'web_admin', created_at: now - 10, expires_at: now + 900, mfa_required: true, mfa_done: true, current: true },
      { id: 'c'.repeat(64), user_id: 'u-mid', role: 'operator', created_at: now - 300, expires_at: now + 300, mfa_required: true, mfa_done: false, current: false },
    ] },
    loading: false,
    refresh() {},
  });
  const tree = h.render(h.pages.SessionsPage, {});
  const view = table(tree);
  assert.deepEqual(view.props.dataSource.map((row) => row.id.slice(0, 1)), ['b', 'c', 'a']);
  assert.equal(h.calls.filter((c) => c[0] === 'endpoint').at(-1)[1], '/api/sessions');
  const byId = Object.fromEntries(view.props.dataSource.map((row) => [row.id.slice(0, 1), row]));
  assert.match(column(view, 'mfa').render(null, byId.b).props.children[0], /已通过/);
  assert.match(column(view, 'mfa').render(null, byId.c).props.children[0], /待验证/);
  assert.match(column(view, 'mfa').render(null, byId.a).props.children[0], /未要求/);
  assert.match(column(view, 'status').render(null, byId.b).props.children[0], /当前会话/);
  assert.match(column(view, 'status').render(null, byId.a).props.children[0], /已过期/);
  assert.match(column(view, 'status').render(null, byId.c).props.children[0], /正常/);
  // 会话哈希只显示前 12 位 + 省略号，避免把 64 位十六进制铺满表格。
  assert.equal(column(view, 'id').render('b'.repeat(64)).props.children[0], `${'b'.repeat(12)}…`);
});

test('SessionsPage withholds revoke on the current session and deletes the others', async () => {
  const h = await harness();
  const current = { id: 'a'.repeat(64), user_id: 'u-self', role: 'web_admin', created_at: 200, expires_at: 4102444800, mfa_required: false, mfa_done: false, current: true };
  const other = { id: 'b'.repeat(64), user_id: 'u-other', role: 'viewer', created_at: 100, expires_at: 4102444800, mfa_required: false, mfa_done: false, current: false };
  h.setEndpoint({ data: { sessions: [current, other] }, loading: false, refresh() {} });
  const tree = h.render(h.pages.SessionsPage, {});
  const actions = column(table(tree), 'actions');
  assert.equal(nodes(actions.render(null, current), (n) => n.type === 'Button').length, 0);
  assert.match(nodes(actions.render(null, current), (n) => n.type === 'Tag')[0].props.children[0], /当前会话/);

  nodes(actions.render(null, other), (n) => n.type === 'Button' && n.props.children.includes('撤销'))[0].props.onClick();
  const options = h.calls.find((c) => c[0] === 'confirm')[1];
  await options.onOk();
  const request = h.calls.filter((c) => c[0] === 'request').at(-1);
  assert.equal(request[1], `/api/sessions/${other.id}`);
  assert.equal(request[2].method, 'DELETE');
  assert.equal(h.notices.at(-1)[0], 'success');

  // 撤销失败时同样保持确认框打开，可以直接重试。
  h.setRequest(async () => { throw new Error('revoke failed'); });
  await assert.rejects(options.onOk(), /revoke failed/);
  assert.equal(h.notices.at(-1)[0], 'error');
});

test('revocation failures in the session table reject the confirmation promise', async () => {
  const h = await harness();
  const other = { id: 'c'.repeat(64), user_id: 'u-other', role: 'viewer', created_at: 100, expires_at: 4102444800, current: false };
  h.setEndpoint({ data: { sessions: [other] }, loading: false, refresh() {} });
  h.setRequest(async () => { throw new Error('nope'); });
  const tree = h.render(h.pages.SessionsPage, {});
  nodes(column(table(tree), 'actions').render(null, other), (n) => n.type === 'Button')[0].props.onClick();
  const options = h.calls.find((c) => c[0] === 'confirm')[1];
  await assert.rejects(options.onOk(), /nope/);
});

test('client-side validation mirrors the server byte limits', async () => {
  const h = await harness();
  const { validUsername, validPassword, isExpired } = h.pages;
  assert.equal(validUsername('ops_viewer-1.ok'), true);
  assert.equal(validUsername('Ops'), false, 'uppercase is rejected server-side too');
  assert.equal(validUsername('a b'), false);
  assert.equal(validUsername('x'.repeat(64)), true);
  assert.equal(validUsername('x'.repeat(65)), false);
  assert.equal(validPassword('12345678'), true);
  assert.equal(validPassword('1234567'), false);
  assert.equal(validPassword('中'.repeat(3)), true, '9 UTF-8 bytes pass');
  assert.equal(validPassword('中'.repeat(2)), false, '6 UTF-8 bytes fail');
  assert.equal(isExpired({ expires_at: 100 }, 100000), true);
  assert.equal(isExpired({ expires_at: 100 }, 99999), false);
  assert.equal(isExpired({}), false);
});
