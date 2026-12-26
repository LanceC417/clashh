/**
 * 订阅只能决定代理与规则，不能决定宿主机的监听面。
 * 入站端口、隧道、认证与监听器字段全部清空；Go 侧 handleUpdateConfig 会做同样的兜底。
 */
export function sanitizeSubscriptionConfig(
  rawConfig: Record<string, Object | undefined>,
  mixedPort: number
): void {
  rawConfig['allow-lan'] = false;
  rawConfig['bind-address'] = '127.0.0.1';
  rawConfig['lan-allowed-ips'] = ['127.0.0.0/8', '::1/128'];
  rawConfig['lan-disallowed-ips'] = [];
  rawConfig['port'] = 0;
  rawConfig['socks-port'] = 0;
  rawConfig['redir-port'] = 0;
  rawConfig['tproxy-port'] = 0;
  rawConfig['listeners'] = undefined;
  rawConfig['tunnels'] = undefined;
  rawConfig['ss-config'] = '';
  rawConfig['vmess-config'] = '';
  rawConfig['tuic-server'] = undefined;
  rawConfig['authentication'] = [];
  rawConfig['skip-auth-prefixes'] = [];
  rawConfig['mixed-port'] = mixedPort >= 1024 && mixedPort <= 65535 ? mixedPort : 7890;
}
