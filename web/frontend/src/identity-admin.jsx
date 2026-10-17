import React, { useState } from 'react';
import {
  Button, Form, Input, Modal, Select, Space, Table, Tag, Typography, message,
} from 'antd';
import { apiRequest, formatTime, getArray } from './api.js';
import { useLanguage } from './App.jsx';
import { ContentCard, DataState, Icon, PageHeader, useEndpoint } from './ui.jsx';

const { Text, Paragraph } = Typography;

// 服务端 admin_api.rs 的 VALID_ROLES 镜像。前端先挡一道只是为了少一次往返，
// 服务端仍然是唯一的权威校验方（名字重复、非法角色都会在 400 里回来说明）。
const ROLES = ['viewer', 'operator', 'web_admin'];
const ROLE_COLOR = { viewer: 'default', operator: 'blue', web_admin: 'gold' };

// is_valid_username 的镜像：1–64 字节，只允许小写字母、数字、_ - .。
// 这些字符都是 ASCII，所以「字节数 == 字符数」，不必再单独算 UTF-8 长度。
export function validUsername(value) {
  return typeof value === 'string' && /^[a-z0-9_.-]{1,64}$/.test(value);
}

// 后端判的是 pw.len() < 8，即字节数而不是字符数；中文密码因此仍然够长。
export function validPassword(value) {
  return typeof value === 'string' && new TextEncoder().encode(value).length >= 8;
}

// 撤销自己的会话会同时清掉 Cookie，前端随即收到 401；这里干脆不给入口。
export function isExpired(session, now = Date.now()) {
  const expiresAt = Number(session?.expires_at);
  return Number.isFinite(expiresAt) && expiresAt * 1000 <= now;
}

export function WebUsersPage({ identity }) {
  const { text } = useLanguage();
  const [toast, toastContext] = message.useMessage();
  const [modal, modalContext] = Modal.useModal();
  const [createOpen, setCreateOpen] = useState(false);
  const [roleTarget, setRoleTarget] = useState(null);
  const [passwordTarget, setPasswordTarget] = useState(null);
  const [saving, setSaving] = useState(false);
  const [createForm] = Form.useForm();
  const [roleForm] = Form.useForm();
  const [passwordForm] = Form.useForm();
  const users = useEndpoint('/api/web-users');
  const rows = getArray(users.data, 'users');
  const selfId = identity?.id || '';
  const roleOptions = ROLES.map((role) => ({ value: role, label: role }));

  const create = async () => {
    setSaving(true);
    try {
      const values = await createForm.validateFields();
      await apiRequest('/api/web-users', {
        method: 'POST',
        body: {
          username: String(values.username || '').trim(),
          password: String(values.password || ''),
          role: values.role,
        },
      });
      setCreateOpen(false);
      createForm.resetFields();
      await users.refresh();
      toast.success(text('已创建该 Web 用户。', 'Web user created.'));
    } catch (error) {
      // errorFields 是 antd 的表单校验结果：请求根本没发出去，表单自己会显示原因。
      if (error?.errorFields) return;
      toast.error(error.message || text('创建失败。', 'Could not create the user.'));
    } finally {
      setSaving(false);
    }
  };

  const changeRole = async () => {
    if (!roleTarget) return;
    setSaving(true);
    try {
      const values = await roleForm.validateFields();
      // 角色没变就不发 PATCH：服务端每次 PATCH 都会撤销该用户的全部会话，
      // 一次无意义的保存不该把人踢下线。
      if (values.role !== roleTarget.role) {
        await apiRequest(`/api/web-users/${roleTarget.id}`, { method: 'PATCH', body: { role: values.role } });
        await users.refresh();
        toast.success(text('角色已更新，该用户的所有会话已失效。', 'Role updated. Every session of that user was invalidated.'));
      }
      setRoleTarget(null);
      roleForm.resetFields();
    } catch (error) {
      if (error?.errorFields) return;
      toast.error(error.message || text('更新角色失败。', 'Could not update the role.'));
    } finally {
      setSaving(false);
    }
  };

  const resetPassword = async () => {
    if (!passwordTarget) return;
    setSaving(true);
    try {
      const values = await passwordForm.validateFields();
      await apiRequest(`/api/web-users/${passwordTarget.id}`, {
        method: 'PATCH',
        body: { password: String(values.password || '') },
      });
      passwordForm.resetFields();
      setPasswordTarget(null);
      await users.refresh();
      toast.success(text('密码已重置，该用户的所有会话已失效。', 'Password reset. Every session of that user was invalidated.'));
    } catch (error) {
      if (error?.errorFields) return;
      toast.error(error.message || text('重置密码失败。', 'Could not reset the password.'));
    } finally {
      setSaving(false);
    }
  };

  const remove = (row) => {
    modal.confirm({
      title: text('删除这个 Web 用户？', 'Delete this web user?'),
      content: text('只删除 Web 身份库里的记录，不会创建、修改或删除任何 Linux 账户。', 'Only the web identity record is removed. No Linux account is created, changed or deleted.'),
      okText: text('删除', 'Delete'),
      okButtonProps: { danger: true },
      cancelText: text('取消', 'Cancel'),
      onOk: async () => {
        try {
          await apiRequest(`/api/web-users/${row.id}`, { method: 'DELETE' });
          await users.refresh();
          toast.success(text('已删除。', 'Deleted.'));
        } catch (error) {
          toast.error(error.message || text('删除失败。', 'Could not delete the user.'));
          throw error; // 让确认框停在原地，操作者可以直接重试。
        }
      },
    });
  };

  const columns = [
    { title: text('用户名', 'Username'), dataIndex: 'username', render: (value) => <Text strong>{value}</Text> },
    {
      title: text('角色', 'Role'),
      dataIndex: 'role',
      width: 120,
      render: (value) => <Tag color={ROLE_COLOR[value] || 'default'}>{value}</Tag>,
    },
    {
      title: text('双重验证', 'Two-factor'),
      dataIndex: 'mfa_enabled',
      width: 120,
      render: (value) => (value === true
        ? <Tag color="success">{text('已启用', 'Enabled')}</Tag>
        : <Tag>{text('未启用', 'Not enabled')}</Tag>),
    },
    {
      title: text('操作', 'Actions'),
      key: 'actions',
      width: 248,
      render: (_, row) => {
        const isSelf = Boolean(selfId) && row.id === selfId;
        return (
          <Space size={8}>
            <Button size="small" onClick={() => { roleForm.setFieldsValue({ role: row.role }); setRoleTarget(row); }}>{text('改角色', 'Change role')}</Button>
            <Button size="small" onClick={() => { passwordForm.resetFields(); setPasswordTarget(row); }}>{text('重置密码', 'Reset password')}</Button>
            {/* 后端也拒绝删自己（400 cannot delete yourself），但按钮直接灰掉更早、更清楚。 */}
            <Button
              size="small"
              danger
              disabled={isSelf}
              title={isSelf ? text('不能删除当前登录用户', 'You cannot delete the account you are signed in with') : undefined}
              onClick={() => remove(row)}
            >
              {text('删除', 'Delete')}
            </Button>
          </Space>
        );
      },
    },
  ];

  return (
    <>
      <PageHeader
        title={text('Web 用户', 'Web users')}
        description={text('只管理 Web 身份库，不触碰 Linux 账户；角色决定控制台 capability。', 'Web identities only — no Linux account is touched. The role decides which console capabilities apply.')}
        actions={<Button type="primary" onClick={() => { createForm.resetFields(); setCreateOpen(true); }}>{text('新建用户', 'New user')}</Button>}
      />
      <ContentCard>
        <DataState
          loading={users.loading}
          error={users.error}
          onRetry={users.refresh}
          empty={!rows.length}
          emptyTitle={text('还没有 Web 用户', 'No web users yet')}
        >
          <Table
            className="data-table"
            columns={columns}
            dataSource={rows.map((row) => ({ ...row, key: row.id }))}
            rowKey="key"
            size="middle"
            pagination={false}
          />
        </DataState>
        <Text type="secondary" style={{ display: 'block', marginTop: 12, fontSize: 12 }}>
          {text('不能删除当前登录用户；改角色或重置密码会让该用户的所有会话立即失效，需要重新登录。', 'You cannot delete the account you are signed in with. Changing a role or a password invalidates every session of that user at once, so they must sign in again.')}
        </Text>
      </ContentCard>

      <Modal
        title={text('新建用户', 'New web user')}
        open={createOpen}
        onCancel={() => setCreateOpen(false)}
        onOk={create}
        okText={text('创建', 'Create')}
        cancelText={text('取消', 'Cancel')}
        confirmLoading={saving}
        destroyOnHidden
      >
        <Form form={createForm} layout="vertical" requiredMark={false} initialValues={{ role: 'viewer' }}>
          <Form.Item
            name="username"
            label={text('用户名', 'Username')}
            rules={[{ validator: (_, value) => (validUsername(String(value ?? '').trim())
              ? Promise.resolve()
              : Promise.reject(new Error(text('用户名需为 1–64 个小写字母、数字或 _ - .', 'Use 1–64 lowercase letters, digits or _ - .')))) }]}
          >
            <Input maxLength={64} autoComplete="off" placeholder={text('例如：ops_viewer', 'e.g. ops_viewer')} />
          </Form.Item>
          <Form.Item
            name="password"
            label={text('密码', 'Password')}
            rules={[{ validator: (_, value) => (validPassword(String(value ?? ''))
              ? Promise.resolve()
              : Promise.reject(new Error(text('密码至少 8 字节', 'The password needs at least 8 bytes')))) }]}
          >
            <Input.Password maxLength={256} autoComplete="new-password" placeholder={text('至少 8 字节，创建后不会再次显示', 'At least 8 bytes; it is never shown again')} />
          </Form.Item>
          <Form.Item name="role" label={text('角色', 'Role')} rules={[{ required: true, message: text('请选择角色', 'Pick a role') }]}>
            <Select options={roleOptions} />
          </Form.Item>
          <Paragraph type="secondary" style={{ marginBottom: 0, fontSize: 12 }}>
            {text('web_admin 才能进入本页；operator 与 viewer 的差异体现在各自能看到的 capability 上。', 'Only web_admin can reach this page; the difference between operator and viewer shows up in the capabilities each role gets.')}
          </Paragraph>
        </Form>
      </Modal>

      <Modal
        title={text('修改角色', 'Change role')}
        open={Boolean(roleTarget)}
        onCancel={() => { setRoleTarget(null); roleForm.resetFields(); }}
        onOk={changeRole}
        okText={text('保存', 'Save')}
        cancelText={text('取消', 'Cancel')}
        confirmLoading={saving}
        destroyOnHidden
      >
        <Paragraph type="secondary">{text('目标用户：', 'Target user: ')}{roleTarget?.username}</Paragraph>
        <Form form={roleForm} layout="vertical" requiredMark={false}>
          <Form.Item name="role" label={text('角色', 'Role')} rules={[{ required: true, message: text('请选择角色', 'Pick a role') }]}>
            <Select options={roleOptions} />
          </Form.Item>
        </Form>
        <Paragraph type="secondary" style={{ marginBottom: 0, fontSize: 12 }}>
          {text('保存后该用户的所有会话立即失效，需要用新角色重新登录。', 'Every session of that user is invalidated at once and they must sign in again with the new role.')}
        </Paragraph>
      </Modal>

      <Modal
        title={text('重置密码', 'Reset password')}
        open={Boolean(passwordTarget)}
        onCancel={() => { setPasswordTarget(null); passwordForm.resetFields(); }}
        onOk={resetPassword}
        okText={text('重置', 'Reset')}
        cancelText={text('取消', 'Cancel')}
        confirmLoading={saving}
        destroyOnHidden
      >
        <Paragraph type="secondary">{text('目标用户：', 'Target user: ')}{passwordTarget?.username}</Paragraph>
        <Form form={passwordForm} layout="vertical" requiredMark={false}>
          <Form.Item
            name="password"
            label={text('新密码', 'New password')}
            rules={[{ validator: (_, value) => (validPassword(String(value ?? ''))
              ? Promise.resolve()
              : Promise.reject(new Error(text('密码至少 8 字节', 'The password needs at least 8 bytes')))) }]}
          >
            <Input.Password maxLength={256} autoComplete="new-password" />
          </Form.Item>
        </Form>
        <Paragraph type="secondary" style={{ marginBottom: 0, fontSize: 12 }}>
          {text('密码不会在任何地方回显；重置后该用户的所有会话立即失效。', 'The password is never echoed back; every session of that user is invalidated at once.')}
        </Paragraph>
      </Modal>

      {modalContext}
      {toastContext}
    </>
  );
}

export function SessionsPage() {
  const { text, language } = useLanguage();
  const [toast, toastContext] = message.useMessage();
  const [modal, modalContext] = Modal.useModal();
  const sessions = useEndpoint('/api/sessions');
  // 默认按创建时间新→旧排列；sessions 表本身没有排序保证。
  const rows = getArray(sessions.data, 'sessions')
    .slice()
    .sort((a, b) => Number(b?.created_at || 0) - Number(a?.created_at || 0));

  const revoke = (row) => {
    modal.confirm({
      title: text('撤销这个会话？', 'Revoke this session?'),
      content: text('撤销后该会话立即失效，持有人需要重新登录。', 'The session stops working immediately and its owner has to sign in again.'),
      okText: text('撤销', 'Revoke'),
      okButtonProps: { danger: true },
      cancelText: text('取消', 'Cancel'),
      onOk: async () => {
        try {
          await apiRequest(`/api/sessions/${row.id}`, { method: 'DELETE' });
          await sessions.refresh();
          toast.success(text('已撤销。', 'Revoked.'));
        } catch (error) {
          toast.error(error.message || text('撤销失败。', 'Could not revoke the session.'));
          throw error; // 保持确认框打开，可以直接重试。
        }
      },
    });
  };

  const mfaCell = (_, row) => {
    if (!row.mfa_required) return <Tag>{text('未要求', 'Not required')}</Tag>;
    return row.mfa_done
      ? <Tag color="success">{text('已通过', 'Verified')}</Tag>
      : <Tag color="gold">{text('待验证', 'Pending')}</Tag>;
  };

  const statusCell = (_, row) => {
    if (row.current) return <Tag color="processing">{text('当前会话', 'Current')}</Tag>;
    if (isExpired(row)) return <Tag>{text('已过期', 'Expired')}</Tag>;
    return <Tag color="success">{text('正常', 'Active')}</Tag>;
  };

  const columns = [
    {
      title: text('会话', 'Session'),
      dataIndex: 'id',
      // id 是 64 位十六进制的会话哈希，全量显示会把表格挤爆，只留前缀。
      render: (value) => <Text code>{`${String(value || '').slice(0, 12)}…`}</Text>,
    },
    {
      title: text('用户 id', 'User id'),
      dataIndex: 'user_id',
      width: 220,
      render: (value) => <Text type="secondary">{value || '—'}</Text>,
    },
    {
      title: text('角色', 'Role'),
      dataIndex: 'role',
      width: 120,
      render: (value) => <Tag color={ROLE_COLOR[value] || 'default'}>{value}</Tag>,
    },
    {
      title: text('创建时间', 'Created'),
      dataIndex: 'created_at',
      width: 168,
      render: (value) => <Text type="secondary">{formatTime(value, language)}</Text>,
    },
    {
      title: text('过期时间', 'Expires'),
      dataIndex: 'expires_at',
      width: 168,
      render: (value) => <Text type="secondary">{formatTime(value, language)}</Text>,
    },
    { title: text('双重验证', 'MFA'), key: 'mfa', width: 112, render: mfaCell },
    { title: text('状态', 'Status'), key: 'status', width: 112, render: statusCell },
    {
      title: text('操作', 'Actions'),
      key: 'actions',
      width: 128,
      // 当前会话不给撤销按钮：点掉自己正在用的会话只会把自己踢出去，
      // 真要退出登录用右上角的「退出登录」更清楚。
      render: (_, row) => (row.current
        ? <Tag>{text('当前会话', 'Current session')}</Tag>
        : <Button size="small" danger onClick={() => revoke(row)}>{text('撤销', 'Revoke')}</Button>),
    },
  ];

  return (
    <>
      <PageHeader
        title={text('会话管理', 'Sessions')}
        description={text('列出 Web 控制台的活动会话，可撤销他人会话。当前会话不出现在这里的可撤销列表中；退出登录请用右上角菜单。', 'Lists the console’s active sessions and lets you revoke someone else’s. Your own session is not revocable from here; use the sign-out menu instead.')}
        actions={<Button icon={<Icon name="refresh" />} disabled={sessions.loading} onClick={sessions.refresh}>{text('刷新', 'Refresh')}</Button>}
      />
      <ContentCard>
        <DataState
          loading={sessions.loading}
          error={sessions.error}
          onRetry={sessions.refresh}
          empty={!rows.length}
          emptyTitle={text('没有活动会话', 'No active sessions')}
          emptyDescription={text('登录 Web 控制台后会话就会出现在这里。', 'Sessions appear here as soon as somebody signs in to the console.')}
        >
          <Table
            className="data-table"
            columns={columns}
            dataSource={rows.map((row) => ({ ...row, key: row.id }))}
            rowKey="key"
            size="middle"
            pagination={false}
          />
        </DataState>
      </ContentCard>
      {modalContext}
      {toastContext}
    </>
  );
}
