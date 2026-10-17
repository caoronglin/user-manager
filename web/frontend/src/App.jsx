import React, { createContext, useCallback, useContext, useEffect, useMemo, useState } from 'react';
import {
  Avatar, Button, ConfigProvider, Drawer, Dropdown, Layout, Menu, Spin, Tooltip, Typography, theme,
} from 'antd';
import {
  apiRequest, unwrap,
} from './api.js';
import {
  AuditPage, DashboardPage, HostsPage, LogsPage, ReportsPage, ResourcesPage, SmbPage, SystemPage, UsersPage, WeComSettingsPage,
} from './pages.jsx';
import { ApiTokensPage, MfaPage, NotificationsPage } from './access.jsx';
import { HealthCheckPage } from './health.jsx';
import { SessionsPage, WebUsersPage } from './identity-admin.jsx';
import { WebAuditPage } from './web-audit.jsx';
import { EmptyState, Icon, LoginPage, SnapshotStatus } from './ui.jsx';

const { Header, Sider, Content } = Layout;
const LanguageContext = createContext(null);
const FreshnessContext = createContext(null);
export const useLanguage = () => useContext(LanguageContext);
export const useFreshness = () => useContext(FreshnessContext);

const NAV_ITEMS = [
  { key: 'dashboard', zh: '概览', en: 'Dashboard', capability: 'dashboard.read', icon: 'dashboard' },
  { key: 'users', zh: '用户与配额', en: 'Users & quota', capability: 'users.read', icon: 'users' },
  { key: 'resources', zh: '资源用量', en: 'Resources', capability: 'resource.read', icon: 'resources' },
  { key: 'smb', zh: 'SMB', en: 'SMB', capability: 'smb.read', icon: 'share' },
  { key: 'hosts', zh: '主机与 GPU', en: 'Hosts & GPU', capability: 'hosts.read', icon: 'hosts' },
  { key: 'logs', zh: '运行日志', en: 'Logs', capability: 'logs.read', icon: 'logs' },
  { key: 'reports', zh: '报告', en: 'Reports', capability: 'reports.read', icon: 'reports' },
  { key: 'audit', zh: '审计记录', en: 'Audit', capability: 'audit.read', icon: 'audit' },
  { key: 'notifications', zh: '通知中心', en: 'Notifications', capability: 'notifications.read', icon: 'bell' },
  { key: 'system-group', zh: '系统与设置', en: 'System & settings', icon: 'system', children: [
    { key: 'system', zh: '系统状态', en: 'System status', capability: 'dashboard.read', icon: 'system' },
    { key: 'wecom', zh: '企业微信设置', en: 'WeCom settings', capability: 'wecom.manage', icon: 'settings' },
    { key: 'tokens', zh: 'API Token', en: 'API tokens', capability: 'tokens.manage', icon: 'resources' },
    // Web 自身身份库的两个管理页：仍然只操作 Web 的数据库，绝不触碰 Linux 账户。
    { key: 'web-users', zh: 'Web 用户', en: 'Web users', capability: 'web_users.manage', icon: 'users' },
    { key: 'sessions', zh: '会话管理', en: 'Sessions', capability: 'sessions.manage', icon: 'clock' },
    // Web 自身安全审计（登录/MFA/Token/Web 用户管理固定事件），只读、脱敏。
    { key: 'web-audit', zh: '安全审计', en: 'Security audit', capability: 'settings.manage', icon: 'audit' },
    // MFA 是已登录用户的自助操作，没有 capability 门控；过滤逻辑放行无 capability 的项。
    { key: 'mfa', zh: '双重验证', en: 'Two-factor', icon: 'audit' },
    // 管理体检同样是自助项：任何已登录用户都能跑，具体检查项在页面内按 capability 过滤。
    { key: 'health', zh: '管理体检', en: 'Health check', icon: 'audit' },
  ] },
];

const PAGE_COMPONENTS = {
  dashboard: DashboardPage,
  users: UsersPage,
  resources: ResourcesPage,
  smb: SmbPage,
  hosts: HostsPage,
  system: SystemPage,
  logs: LogsPage,
  reports: ReportsPage,
  audit: AuditPage,
  notifications: NotificationsPage,
  tokens: ApiTokensPage,
  'web-users': WebUsersPage,
  sessions: SessionsPage,
  'web-audit': WebAuditPage,
  mfa: MfaPage,
  health: HealthCheckPage,
  wecom: WeComSettingsPage,
};

function readPage() {
  const key = window.location.hash.replace(/^#\/?/, '').split('/')[0];
  return PAGE_COMPONENTS[key] ? key : 'dashboard';
}

function AppContent({ dark, setDark }) {
  const { token } = theme.useToken();
  const [identity, setIdentity] = useState(null);
  const [authState, setAuthState] = useState('checking');
  const [mfaPending, setMfaPending] = useState(false);
  const [language, setLanguage] = useState(localStorage.getItem('um.language') || 'zh');
  const [page, setPage] = useState(readPage);
  const [collapsed, setCollapsed] = useState(false);
  const [mobileOpen, setMobileOpen] = useState(false);
  const [userMenuOpen, setUserMenuOpen] = useState(false);
  const [freshnessBySource, setFreshnessBySource] = useState({});
  const [loginNotice, setLoginNotice] = useState('');
  // 折叠菜单的展开项改为受控：直接以 #/health、#/mfa、#/tokens 等 hash 进入时，
  // 「系统与设置」分组也要自动展开，否则当前页在侧边栏里不可见。
  const [openKeys, setOpenKeys] = useState(() => {
    const parent = NAV_ITEMS.find((item) => item.children?.some((child) => child.key === readPage()));
    return parent ? [parent.key] : [];
  });

  const capabilities = useMemo(() => new Set(identity?.capabilities || []), [identity]);
  // 稳定引用：loadIdentity 通过 [text] 依赖它取最新语言，否则闭包会冻结在首次渲染的
  // 语言上（切到 English 后「服务不可用」提示仍显示中文）。useCallback 化后 text 只在
  // language 变化时换身份，loadIdentity 随之重建，回调链不会每帧重建。
  const text = useCallback((zh, en) => language === 'zh' ? zh : en, [language]);
  const availableItems = useMemo(() => NAV_ITEMS.map((item) => item.children
    ? { ...item, children: item.children.filter((child) => !child.capability || capabilities.has(child.capability)) }
    : item).filter((item) => item.children ? item.children.length > 0 : (!item.capability || capabilities.has(item.capability))), [capabilities]);
  const availablePages = useMemo(() => availableItems.flatMap((item) => item.children || [item]), [availableItems]);
  const registerFreshness = useCallback((source, freshness) => {
    if (!freshness) return;
    setFreshnessBySource((current) => ({ ...current, [source]: freshness }));
  }, []);
  const freshnessSummary = useMemo(() => {
    const entries = Object.values(freshnessBySource);
    if (!entries.length) return null;
    return entries.find((item) => item?.stale) || entries.find((item) => item?.present) || entries[0];
  }, [freshnessBySource]);

  const loadIdentity = useCallback(async () => {
    try {
      const response = await apiRequest('/api/auth/me');
      const me = unwrap(response);
      if (!me?.username || !Array.isArray(me.capabilities)) throw new Error('identity response is incomplete');
      setIdentity(me);
      setMfaPending(false);
      setAuthState('ready');
      setLoginNotice('');
    } catch (error) {
      if (error.status === 401) {
        setIdentity(null);
        setAuthState('signed-out');
      } else {
        setIdentity(null);
        setAuthState('unavailable');
        setLoginNotice(error.message || text('无法连接到服务。', 'The service is unavailable.'));
      }
    }
  }, [text]);

  useEffect(() => {
    loadIdentity();
    const onUnauthorized = () => {
      setIdentity(null);
      setMfaPending(false);
      setAuthState('signed-out');
    };
    const onHashChange = () => setPage(readPage());
    window.addEventListener('um:unauthorized', onUnauthorized);
    window.addEventListener('hashchange', onHashChange);
    return () => {
      window.removeEventListener('um:unauthorized', onUnauthorized);
      window.removeEventListener('hashchange', onHashChange);
    };
  }, [loadIdentity]);

  useEffect(() => {
    if (!availablePages.some((item) => item.key === page)) {
      const fallback = availablePages[0]?.key || '';
      if (fallback && page !== fallback) window.location.hash = `/${fallback}`;
    }
  }, [availableItems, availablePages, page]);

  // 当前页属于某个折叠分组时，保证该分组处于展开状态（用户手动收起后，切页再展开）。
  useEffect(() => {
    const parent = NAV_ITEMS.find((item) => item.children?.some((child) => child.key === page));
    if (!parent) return;
    setOpenKeys((current) => (current.includes(parent.key) ? current : [...current, parent.key]));
  }, [page]);

  const handleLogin = async (credentials) => {
    setLoginNotice('');
    try {
      const response = await apiRequest('/api/auth/login', {
        method: 'POST', body: credentials, unauthorizedOn401: false,
      });
      const result = unwrap(response);
      if (result?.mfa_required) {
        setMfaPending(true);
        return;
      }
      await loadIdentity();
    } catch (error) {
      setLoginNotice(error.status === 401
        ? text('用户名或密码不正确。', 'The username or password is incorrect.')
        : error.message);
    }
  };

  const handleMfa = async (code) => {
    setLoginNotice('');
    try {
      await apiRequest('/api/auth/mfa/challenge', {
        method: 'POST', body: { code }, unauthorizedOn401: false,
      });
      await loadIdentity();
    } catch (error) {
      setLoginNotice(error.status === 401 || error.status === 400
        ? text('验证码无效，请重试。', 'That code was not accepted. Try again.')
        : error.message);
    }
  };

  const handleLogout = async () => {
    try {
      await apiRequest('/api/auth/logout', { method: 'POST' });
    } finally {
      setIdentity(null);
      setAuthState('signed-out');
      setMfaPending(false);
      setFreshnessBySource({});
      window.location.hash = '';
    }
  };

  const choosePage = (key) => {
    window.location.hash = `/${key}`;
    setPage(key);
    setMobileOpen(false);
  };

  if (authState === 'checking') {
    return <div className="boot-screen"><Spin size="large" /><Typography.Text>{text('正在检查登录状态…', 'Checking session…')}</Typography.Text></div>;
  }
  if (authState !== 'ready') {
    return <LoginPage
      language={language}
      setLanguage={(value) => { localStorage.setItem('um.language', value); setLanguage(value); }}
      onSubmit={mfaPending ? handleMfa : handleLogin}
      mfaPending={mfaPending}
      notice={loginNotice}
      unavailable={authState === 'unavailable'}
      onRetry={loadIdentity}
    />;
  }

  const active = availablePages.find((item) => item.key === page) || availablePages[0];
  const Page = PAGE_COMPONENTS[active?.key];
  const userMenu = [
    { key: 'account', label: <span className="account-summary">{identity.username}<small>{identity.role}</small></span>, disabled: true },
    { type: 'divider' },
    { key: 'logout', label: text('退出登录', 'Sign out'), icon: <Icon name="logout" /> },
  ];
  const navMenu = (
    <Menu
      mode="inline"
      selectedKeys={active ? [active.key] : []}
      openKeys={openKeys}
      onOpenChange={(keys) => setOpenKeys(keys)}
      items={availableItems.map((item) => ({
        key: item.key,
        icon: <Icon name={item.icon} />,
        label: text(item.zh, item.en),
        ...(item.children ? { children: item.children.map((child) => ({
          key: child.key,
          icon: <Icon name={child.icon} />,
          label: text(child.zh, child.en),
        })) } : {}),
      }))}
      onClick={({ key }) => choosePage(key)}
    />
  );

  return (
    <FreshnessContext.Provider value={{ registerFreshness, freshnessBySource }}>
      <LanguageContext.Provider value={{ language, text }}>
        <Layout className={`app-layout ${dark ? 'app-dark' : ''}`} style={{ background: token.colorBgLayout }}>
          <button className="skip-link" type="button" onClick={() => document.getElementById('main-content')?.focus()}>{text('跳到主要内容', 'Skip to main content')}</button>
          <Sider
            className="desktop-sider"
            width={240}
            collapsedWidth={64}
            collapsed={collapsed}
            breakpoint="lg"
            onCollapse={(value) => setCollapsed(value)}
            theme={dark ? 'dark' : 'light'}
          >
            <div className={`brand ${collapsed ? 'brand-collapsed' : ''}`}>
              <div className="brand-mark" aria-hidden="true"><span>U</span></div>
              {!collapsed && <div className="brand-copy"><strong>User Manager</strong><small>{text('系统观测控制台', 'Operations console')}</small></div>}
            </div>
            <div className="sider-menu">{navMenu}</div>
            {!collapsed && <div className="sider-foot"><span className="sider-foot-mark" />{text('只读系统快照', 'Read-only snapshots')}</div>}
          </Sider>

          <Layout className="main-layout">
            <Header className="app-header">
              <div className="header-left">
                <Button className="mobile-menu-trigger" type="text" icon={<Icon name="menu" />} aria-label={text('打开导航', 'Open navigation')} aria-expanded={mobileOpen} aria-controls="mobile-nav-drawer" onClick={() => setMobileOpen(true)} />
                {collapsed && <div className="header-brand"><span className="brand-mark"><span>U</span></span><strong>User Manager</strong></div>}
                <div className="header-current">{active ? text(active.zh, active.en) : text('控制台', 'Console')}</div>
              </div>
              <div className="header-actions">
                <SnapshotStatus freshness={freshnessSummary} language={language} compact />
                <Tooltip title={text('切换语言', 'Switch language')}><Button type="text" className="header-control" onClick={() => { const next = language === 'zh' ? 'en' : 'zh'; localStorage.setItem('um.language', next); setLanguage(next); }} aria-label={text('切换到 English', 'Switch to Chinese')}>{language === 'zh' ? '中' : 'EN'}</Button></Tooltip>
                <Tooltip title={text(dark ? '切换到浅色主题' : '切换到深色主题', dark ? 'Use light theme' : 'Use dark theme')}><Button type="text" className="header-control theme-control" icon={<Icon name={dark ? 'sun' : 'moon'} />} onClick={() => { const next = !dark; localStorage.setItem('um.theme', next ? 'dark' : 'light'); setDark(next); }} aria-label={text('切换主题', 'Toggle theme')} /></Tooltip>
                <Dropdown open={userMenuOpen} onOpenChange={setUserMenuOpen} menu={{ items: userMenu, onClick: ({ key }) => key === 'logout' && handleLogout() }} trigger={['click']} placement="bottomRight">
                  <button className="profile-button" type="button" aria-label={text(`打开 ${identity.username} 的账户菜单`, `Open ${identity.username}'s account menu`)} aria-haspopup="menu" aria-expanded={userMenuOpen}>
                    <Avatar size={32} className="profile-avatar">{identity.username.slice(0, 1).toUpperCase()}</Avatar>
                    <span className="profile-name">{identity.username}</span>
                    <Icon name="chevron" />
                  </button>
                </Dropdown>
              </div>
            </Header>

            <Content id="main-content" className="content-area" role="main" tabIndex={-1}>
              {active && Page ? <Page capabilities={capabilities} identity={identity} onIdentityChanged={loadIdentity} /> : (
                <EmptyState title={text('暂无可查看的页面', 'No pages available')} description={text('当前账号尚未获得只读查看权限。', 'This account has no read access capabilities.')}/>
              )}
            </Content>
          </Layout>

          <Drawer
            title={<div className="drawer-brand"><span className="brand-mark"><span>U</span></span><strong>User Manager</strong></div>}
            placement="left"
            size={280}
            open={mobileOpen}
            onClose={() => setMobileOpen(false)}
            id="mobile-nav-drawer"
            className="mobile-nav-drawer"
            styles={{ body: { padding: '12px 8px' } }}
          >
            {navMenu}
            <div className="sider-foot"><span className="sider-foot-mark" />{text('只读系统快照', 'Read-only snapshots')}</div>
          </Drawer>
        </Layout>
      </LanguageContext.Provider>
    </FreshnessContext.Provider>
  );
}

export default function App() {
  const [dark, setDark] = useState(localStorage.getItem('um.theme') === 'dark');
  useEffect(() => {
    const onStorage = () => setDark(localStorage.getItem('um.theme') === 'dark');
    window.addEventListener('storage', onStorage);
    return () => window.removeEventListener('storage', onStorage);
  }, []);
  return (
    <ConfigProvider
      theme={{
        algorithm: dark ? theme.darkAlgorithm : theme.defaultAlgorithm,
        token: {
          colorPrimary: '#315ee8',
          colorInfo: '#315ee8',
          borderRadius: 8,
          fontFamily: 'Inter, "PingFang SC", "Microsoft YaHei", system-ui, sans-serif',
          controlHeight: 36,
        },
        // headerBg / siderBg 只在浅色下固定为白底；深色下留空交给 darkAlgorithm 派生，
        // 否则 token 声明白底、styles.css:218 再用 !important 强行改深色，两处互相打架。
        // CSS 的 .app-dark 覆盖仍保留，因此本改动不改变任何现有视觉表现。
        components: {
          Layout: { headerBg: dark ? undefined : '#ffffff', siderBg: dark ? undefined : '#ffffff' },
          Menu: { itemBorderRadius: 8 },
        },
      }}
    >
      <AppContent dark={dark} setDark={setDark} />
    </ConfigProvider>
  );
}
