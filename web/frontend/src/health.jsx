import React, { useCallback, useEffect, useMemo, useState } from 'react';
import { Button, Progress, Skeleton, Space, Table, Tag, Typography } from 'antd';
import { apiRequest, freshnessLabel, formatTime, unwrap } from './api.js';
import { useLanguage } from './App.jsx';
import { ContentCard, EmptyState, Icon, PageHeader } from './ui.jsx';

const { Text } = Typography;

// 检查项清单：capability 为 null 的项对所有已登录用户可见（与「双重验证」一样是自助项），
// 其余项没有对应 capability 时标记为 skipped 并且根本不发请求——体检结果因此只反映
// 当前账号真正能看见的东西，不会把「无权限」误报成「故障」。
const CHECKS = [
  { key: 'service', kind: 'health', path: '/api/health', capability: null, zh: '服务连通性', en: 'Service reachability' },
  { key: 'session', kind: 'session', path: null, capability: null, zh: '当前会话', en: 'Current session' },
  { key: 'system', kind: 'snapshot', path: '/api/system-summary', capability: 'dashboard.read', zh: '系统快照', en: 'System snapshot' },
  { key: 'users', kind: 'snapshot', path: '/api/users', capability: 'users.read', zh: '用户快照', en: 'User snapshot' },
  { key: 'resources', kind: 'snapshot', path: '/api/resources/summary', capability: 'resource.read', zh: '资源快照', en: 'Resource snapshot' },
  { key: 'smb', kind: 'snapshot', path: '/api/smb/status', capability: 'smb.read', zh: 'SMB 快照', en: 'SMB snapshot' },
  { key: 'hosts', kind: 'snapshot', path: '/api/hosts', capability: 'hosts.read', zh: '主机快照', en: 'Host snapshot' },
  { key: 'gpu', kind: 'snapshot', path: '/api/hosts/local/gpu', capability: 'gpu.read', zh: 'GPU 快照', en: 'GPU snapshot' },
  { key: 'reports', kind: 'snapshot', path: '/api/reports', capability: 'reports.read', zh: '报告索引', en: 'Report index' },
  // 这三项读的是 Web 自身数据库配置，不是采集器快照，响应里没有 meta.freshness；
  // 用 kind: 'api' 表示「接口可访问即健康」，避免把正常响应误判成「快照未生成」。
  { key: 'notifications', kind: 'api', path: '/api/notifications/unread-count', capability: 'notifications.read', zh: '通知收件箱', en: 'Notification inbox', describe: (data, text) => `${text('未读通知', 'Unread notifications')} ${Number(data?.unread ?? 0)}` },
  { key: 'wecom', kind: 'api', path: '/api/settings/wecom', capability: 'wecom.manage', zh: '企业微信配置', en: 'WeCom settings', describe: (data, text) => (data?.webhook_configured ? text('Webhook 已配置', 'Webhook configured') : text('Webhook 未配置', 'Webhook not configured')) },
  { key: 'tokens', kind: 'api', path: '/api/api-tokens', capability: 'tokens.manage', zh: 'API Token', en: 'API tokens', describe: (data, text) => `${text('已签发 Token', 'Issued tokens')} ${Array.isArray(data?.tokens) ? data.tokens.length : 0}` },
  { key: 'mfa', kind: 'mfa', path: null, capability: null, zh: '双重验证', en: 'Two-factor' },
];

const STATE_META = {
  pass: { color: 'success', zh: '通过', en: 'Pass' },
  warn: { color: 'gold', zh: '警告', en: 'Warning' },
  fail: { color: 'error', zh: '失败', en: 'Failed' },
  skipped: { color: 'default', zh: '跳过', en: 'Skipped' },
};

const EMPTY_RUN = { running: false, results: [], startedAt: null, finishedAt: null };

function summarize(results) {
  const count = (state) => results.filter((item) => item.state === state).length;
  const pass = count('pass');
  const warn = count('warn');
  const fail = count('fail');
  const skipped = count('skipped');
  // skipped 不计入分母：它不代表「不健康」，只是当前账号没有这一项的查看权限。
  const scored = pass + warn + fail;
  return { pass, warn, fail, skipped, percent: scored ? Math.round((pass / scored) * 100) : 0 };
}

// 单项检查。每个检查各自 try/catch：一个接口挂掉只让这一项变成 fail，
// 其余检查照常返回，页面也照常渲染。
async function executeCheck(check, { allowed, identity, text, language }) {
  const name = text(check.zh, check.en);
  const base = { key: check.key, name, path: check.path || '', capability: check.capability || '' };
  if (check.capability && !allowed.has(check.capability)) {
    return { ...base, state: 'skipped', detail: text('当前账号没有该区域的查看权限', 'This account cannot view this area'), ms: 0 };
  }

  if (check.kind === 'session') {
    if (identity?.username && identity?.role) {
      return { ...base, state: 'pass', detail: text(`已登录：${identity.username}（${identity.role}）`, `Signed in as ${identity.username} (${identity.role})`), ms: 0 };
    }
    return { ...base, state: 'fail', detail: text('未能确认当前登录身份', 'The current identity could not be confirmed'), ms: 0 };
  }

  if (check.kind === 'mfa') {
    if (identity?.mfa_enabled === true) {
      return { ...base, state: 'pass', detail: text('双重验证已启用', 'Two-factor is enabled'), ms: 0 };
    }
    return {
      ...base,
      state: 'warn',
      detail: identity?.mfa_enabled === false
        ? text('尚未启用双重验证，建议开启', 'Two-factor is not enabled yet; enabling it is recommended')
        : text('双重验证状态未知', 'The two-factor state is unknown'),
      ms: 0,
    };
  }

  const startedAt = Date.now();
  try {
    const response = await apiRequest(check.path);
    const ms = Date.now() - startedAt;
    if (check.kind === 'health') {
      const status = unwrap(response)?.status;
      if (status === 'up') return { ...base, state: 'pass', detail: `${text('服务响应正常', 'Responded normally')} · status=${status}`, ms };
      if (status === undefined || status === null) {
        return { ...base, state: 'warn', detail: text('服务响应中没有 status 字段', 'The response carried no status field'), ms };
      }
      // 请求本身成功但服务自报非 up：属于「能连上但不健康」，记警告而不是失败。
      return { ...base, state: 'warn', detail: `${text('服务返回非正常状态', 'The service reported a non-normal status')} · status=${status}`, ms };
    }
    if (check.kind === 'api') {
      // Web 自身配置类接口：能拿到合法响应即视为通过；细节由 describe 渲染。
      const payload = unwrap(response);
      return { ...base, state: 'pass', detail: check.describe ? check.describe(payload, text) : text('接口响应正常', 'The endpoint responded normally'), ms };
    }
    const freshness = response?.meta?.freshness;
    if (freshness?.present && !freshness.stale) {
      return { ...base, state: 'pass', detail: `${freshnessLabel(freshness, language)} · ${formatTime(freshness.generated_at, language)}`, ms };
    }
    if (!freshness?.present) {
      return { ...base, state: 'warn', detail: text('接口可访问，但采集器尚未生成该快照', 'The endpoint responds, but the collector has not produced this snapshot yet'), ms };
    }
    return { ...base, state: 'warn', detail: `${freshnessLabel(freshness, language)} · ${formatTime(freshness.generated_at, language)}`, ms };
  } catch (error) {
    const denied = error?.status === 401 || error?.status === 403;
    return {
      ...base,
      state: 'fail',
      detail: denied
        ? `${text('当前账号无权限', 'This account has no permission')} · ${error.message || ''}`.trim()
        : error?.message || text('请求失败', 'The request failed'),
      ms: Date.now() - startedAt,
    };
  }
}

export function HealthCheckPage({ identity, capabilities }) {
  const { text, language } = useLanguage();
  // App 传入的是 Set；这里也接受数组。用 duck typing 而不是 instanceof Set，
  // 因为跨 realm（vm 测试上下文等）的 Set 会让 instanceof 静默失效。
  const allowed = useMemo(() => {
    if (capabilities && typeof capabilities.has === 'function') return capabilities;
    return new Set(Array.isArray(capabilities) ? capabilities : []);
  }, [capabilities]);
  const [run, setRun] = useState(EMPTY_RUN);

  const start = useCallback(async () => {
    setRun((current) => ({ ...current, running: true }));
    const startedAt = Date.now();
    const results = await Promise.all(CHECKS.map((check) => executeCheck(check, { allowed, identity, text, language })));
    const finishedRun = { running: false, results, startedAt, finishedAt: Date.now() };
    setRun(finishedRun);
    return finishedRun;
  }, [allowed, identity, text, language]);

  // 首次挂载自动体检一次；依赖都是稳定引用，不会每次渲染都重跑。
  useEffect(() => { start(); }, [start]);

  const { pass, warn, fail, skipped, percent } = summarize(run.results);
  const verdict = fail > 0
    ? text('存在需要处理的问题', 'Some checks need attention')
    : warn > 0
      ? text('基本正常，有建议项', 'Mostly healthy, with suggestions')
      : text('全部正常', 'All checks pass');

  const stateCell = (value) => {
    const meta = STATE_META[value] || STATE_META.skipped;
    return <Tag color={meta.color}>{text(meta.zh, meta.en)}</Tag>;
  };

  const columns = [
    {
      title: text('检查项', 'Check'),
      dataIndex: 'name',
      key: 'name',
      render: (value, row) => (
        <Space orientation="vertical" size={0}>
          <Text strong>{value}</Text>
          <Text type="secondary" className="health-check-target">{row.path || (row.capability ? row.capability : text('本地身份', 'local identity'))}</Text>
        </Space>
      ),
    },
    { title: text('状态', 'Status'), dataIndex: 'state', key: 'state', width: 110, render: stateCell },
    {
      title: text('详情', 'Detail'),
      dataIndex: 'detail',
      key: 'detail',
      render: (value) => (value ? <Text>{value}</Text> : <Text type="secondary">—</Text>),
    },
    {
      title: text('耗时', 'Duration'),
      dataIndex: 'ms',
      key: 'ms',
      width: 96,
      align: 'right',
      render: (value, row) => (row.state === 'skipped' ? <Text type="secondary">—</Text> : <Text type="secondary">{`${value ?? 0} ms`}</Text>),
    },
  ];

  return <>
    <PageHeader
      title={text('管理体检', 'Health check')}
      description={text('只读自检：只调用 GET 接口读取快照与配置状态，不执行任何系统命令，也不会修改任何配置。', 'Read-only self check: it only calls GET endpoints to read snapshots and configuration state. It never runs system commands and never changes any configuration.')}
      actions={<Button type="primary" icon={<Icon name="refresh" />} loading={run.running} onClick={() => start()}>{run.results.length ? text('重新体检', 'Run again') : text('开始体检', 'Run health check')}</Button>}
    />
    <ContentCard title={text('体检汇总', 'Summary')} className="health-check-summary">
      <div className="health-check-summary-row">
        <Progress type="circle" percent={percent} size={96} status={fail > 0 ? 'exception' : warn > 0 ? 'active' : 'success'} />
        <div className="health-check-summary-body">
          <div className="health-check-summary-tags">
            <Tag color="success">{text(`通过 ${pass}`, `${pass} passed`)}</Tag>
            <Tag color="gold">{text(`警告 ${warn}`, `${warn} warnings`)}</Tag>
            <Tag color="error">{text(`失败 ${fail}`, `${fail} failed`)}</Tag>
            <Tag>{text(`跳过 ${skipped}`, `${skipped} skipped`)}</Tag>
          </div>
          <Text type={fail > 0 ? 'danger' : warn > 0 ? 'warning' : 'secondary'}>{verdict}</Text>
          <Text type="secondary" className="health-check-summary-time">
            {run.finishedAt
              ? text(`本次体检完成于 ${formatTime(run.finishedAt, language)}`, `Finished at ${formatTime(run.finishedAt, language)}`)
              : text('尚未开始体检', 'No health check has run yet')}
          </Text>
        </div>
      </div>
    </ContentCard>
    <ContentCard title={text('检查结果', 'Checks')} className="health-check-results">
      {run.running && !run.results.length
        ? <Skeleton active paragraph={{ rows: 5 }} />
        : run.results.length === 0
          ? <EmptyState title={text('还没有体检结果', 'No results yet')} description={text('点击「开始体检」运行一次只读自检。', 'Run a read-only self check with the button above.')} />
          : <Table className="data-table health-check-table" columns={columns} dataSource={run.results} rowKey="key" size="small" pagination={false} scroll={{ x: 'max-content' }} />}
    </ContentCard>
  </>;
}
