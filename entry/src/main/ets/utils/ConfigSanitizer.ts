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
  // 空数组不是“不限制”：mihomo 的入站白名单在显式清空时会拒绝所有来源，
  // 连同一台设备上的本地客户端也会在握手前被断开。宿主只监听回环地址，
  // 这里显式仅放行 IPv4/IPv6 回环，不继承订阅的白名单，也不开放局域网来源。
  rawConfig['lan-allowed-ips'] = ['127.0.0.1/32', '::1/128'];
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
  // 订阅不能启用额外的控制面或触发 external-ui 自动下载；这些键在运行时配置中必须不存在。
  // 仅作为 ArkTS 入口的补充防线；预编译内核是否启用这些字段不由本函数证明。
  const controlPlaneKeys: string[] = [
    'external-controller', 'external-controller-tls', 'external-controller-unix',
    'external-controller-pipe', 'external-controller-cors', 'external-controller-routing-mark',
    'external-controller-code', 'secret', 'external-ui', 'external-ui-url', 'external-ui-name'
  ];
  for (const key of controlPlaneKeys) {
    rawConfig[key] = undefined;
  }
  rawConfig['mixed-port'] = mixedPort >= 1024 && mixedPort <= 65535 ? mixedPort : 7890;
}
