import React, { useState } from 'react';
import {
  Button, Input, Select, Table, Tag, Typography,
} from 'antd';
import { formatTime, getArray, queryString } from './api.js';
import { useLanguage } from './App.jsx';
import { ContentCard, DataState, Icon, PageHeader, useEndpoint } from './ui.jsx';

const { Text } = Typography;

// 与 http::audit::result 的固定标签一一对应；未知标签按普通 Tag 展示。
const RESULT_META = {
  success: { color: 'success', zh: '成功', en: 'Success' },
  denied: { color: 'error', zh: '拒绝', en: 'Denied' },
  failed: { color: 'error', zh: '失败', en: 'Failed' },
  throttled: { color: 'gold', zh: '限流', en: 'Throttled' },
};
const LIMIT_OPTIONS = [50, 100, 200];

const EMPTY_FILTERS = { result: '', route: '', limit: 50 };

function resultTag(value, language) {
  const meta = RESULT_META[value] || {
    color: 'default',
    zh: value || '—',
    en: value || '—',
  };
  return <Tag color={meta.color}>{language === 'zh' ? meta.zh : meta.en}</Tag>;
}

function cellOrDash(value) {
  return value ? <Text code>{value}</Text> : <Text type="secondary">—</Text>;
}

export function WebAuditPage() {
  const { text, language } = useLanguage();
  const [draft, setDraft] = useState(EMPTY_FILTERS);
  const [applied, setApplied] = useState(EMPTY_FILTERS);
  const [cursors, setCursors] = useState([]);

  const query = queryString({
    limit: applied.limit,
    cursor_id: cursors.at(-1),
    result: applied.result,
    route_name: applied.route,
  });
  const audit = useEndpoint(`/api/web-audit?${query}`);
  const items = getArray(audit.data, 'items');
  const nextCursor = audit.data?.next_cursor;
  const busy = audit.loading;

  const apply = () => {
    setApplied({ ...draft, route: draft.route.trim() });
    setCursors([]);
  };

  const columns = [
    {
      title: text('时间', 'Time'),
      dataIndex: 'ts',
      width: 168,
      render: (value) => <Text type="secondary">{formatTime(value, language)}</Text>,
    },
    {
      title: text('用户', 'User'),
      dataIndex: 'web_user_id',
      width: 150,
      render: (value) => cellOrDash(value),
    },
    {
      title: text('会话', 'Session'),
      dataIndex: 'session_hash',
      width: 150,
      render: (value) => cellOrDash(value),
    },
    {
      title: text('来源 IP', 'Source IP'),
      dataIndex: 'source_ip',
      width: 120,
      render: (value) => (value ? <Text type="secondary">{value}</Text> : <Text type="secondary">—</Text>),
    },
    {
      title: text('方法', 'Method'),
      dataIndex: 'method',
      width: 88,
      render: (value) => <Text code>{value || '—'}</Text>,
    },
    {
      title: text('路由', 'Route'),
      dataIndex: 'route_name',
      render: (value) => <Text code>{value || '—'}</Text>,
    },
    {
      title: text('能力', 'Capability'),
      dataIndex: 'capability',
      width: 150,
      render: (value) => (value ? <Tag>{value}</Tag> : <Text type="secondary">—</Text>),
    },
    {
      title: text('对象', 'Target'),
      dataIndex: 'target',
      width: 110,
      render: (value) => value || '—',
    },
    {
      title: text('结果', 'Result'),
      dataIndex: 'result',
      width: 96,
      render: (value) => resultTag(value, language),
    },
  ];

  return (
    <>
      <PageHeader
        title={text('安全审计', 'Security audit')}
        description={text('Web 自身安全审计：登录、MFA、Token 与 Web 用户管理等固定事件；只展示脱敏字段，会话哈希仅保留前缀。', 'Web security audit for fixed events such as sign-in, MFA, API tokens and web-user management. Only redacted fields are shown; session hashes keep just their prefix.')}
        actions={<Button icon={<Icon name="refresh" />} disabled={busy} onClick={audit.refresh}>{text('刷新', 'Refresh')}</Button>}
      />
      <ContentCard title={text('筛选条件', 'Filters')}>
        <div className="filter-row">
          <Select
            value={draft.result || undefined}
            onChange={(value) => setDraft((current) => ({ ...current, result: value || '' }))}
            allowClear
            placeholder={text('全部结果', 'Any result')}
            aria-label={text('按结果筛选', 'Filter by result')}
            options={[
              { value: 'success', label: text('成功', 'Success') },
              { value: 'denied', label: text('拒绝', 'Denied') },
              { value: 'failed', label: text('失败', 'Failed') },
              { value: 'throttled', label: text('限流', 'Throttled') },
            ]}
          />
          <Input
            value={draft.route}
            onChange={(event) => setDraft((current) => ({ ...current, route: event.target.value }))}
            onPressEnter={apply}
            allowClear
            maxLength={128}
            placeholder={text('按路由精确筛选，如 POST /api/auth/login', 'Exact route, e.g. POST /api/auth/login')}
            aria-label={text('按路由精确筛选', 'Filter by exact route')}
          />
          <Select
            value={draft.limit}
            onChange={(value) => setDraft((current) => ({ ...current, limit: value }))}
            aria-label={text('每页条数', 'Rows per page')}
            options={LIMIT_OPTIONS.map((value) => ({ value, label: text(`${value} 条/页`, `${value} per page`) }))}
          />
          <Button type="primary" onClick={apply}>{text('应用筛选', 'Apply filters')}</Button>
        </div>
      </ContentCard>
      <ContentCard title={text('审计记录', 'Audit events')}>
        <DataState
          loading={audit.loading}
          error={audit.error}
          onRetry={audit.refresh}
          empty={!audit.loading && !audit.error && items.length === 0}
          emptyTitle={text('暂无审计记录', 'No audit events')}
        >
          <Table
            className="data-table"
            columns={columns}
            dataSource={items.map((item) => ({ ...item, key: item.id }))}
            rowKey="key"
            size="middle"
            pagination={false}
            scroll={{ x: 'max-content' }}
          />
        </DataState>
        <div className="table-pager">
          <Button disabled={!cursors.length || busy} onClick={() => setCursors((current) => current.slice(0, -1))}>{text('上一页', 'Previous')}</Button>
          <Text type="secondary" aria-live="polite" aria-atomic="true">{text('第 ', 'Page ')}{cursors.length + 1}{text(' 页', '')}</Text>
          <Button disabled={nextCursor == null || busy || Boolean(audit.error)} onClick={() => setCursors((current) => [...current, nextCursor])}>{text('下一页', 'Next')}</Button>
        </div>
      </ContentCard>
    </>
  );
}
