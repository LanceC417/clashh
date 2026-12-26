/**
 * 配置加载时补齐的 TUN / DNS / 嗅探默认值。
 * 这些字段直接决定连通性，不能盲信订阅；Go 侧 sanitizeRuntimeRawConfig 还会兜底。
 */

/**
 * TUN 默认参数。
 * 内核的 overwriteConfig 会把 tun.stack / tun.dns-hijack 等字段无条件覆盖成这里传过去的值，
 * 不传就会退化成 Go 零值：stack=gVisor、dns-hijack 为空。
 * dns-hijack 为空时内核只兜底劫持 172.19.0.2:53，
 * 应用直连 8.8.8.8 一类硬编码 DNS 的查询不会被接管（X / YouTube 客户端就是这么做的）。
 */
export function defaultTunConfig(): Record<string, Object> {
  const tun: Record<string, Object> = {};
  tun['enable'] = true;
  tun['stack'] = 'gVisor';
  tun['dns-hijack'] = ['any:53', 'tcp://any:53'];
  // 路由与网卡由鸿蒙 VpnExtension 管理，内核不要再自己接管。
  tun['auto-route'] = false;
  tun['auto-detect-interface'] = false;
  // 与 ClashVpnService 的 VpnConfig.mtu 保持一致。
  tun['mtu'] = 1400;
  // 与 ClashBox 参考实现保持一致，减少与已验证配置的偏差。
  tun['endpoint-independent-nat'] = false;
  return tun;
}

/** DNS 默认参数。仅在配置自身没有 dns 段时使用。 */
export function defaultDnsConfig(): Record<string, Object> {
  const dns: Record<string, Object> = {};
  dns['enable'] = true;
  // TUN 的 53 端口由内核在进程内劫持，不需要额外的 DNS 监听端口。
  dns['listen'] = '';
  dns['ipv6'] = false;
  dns['enhanced-mode'] = 'fake-ip';
  dns['fake-ip-range'] = '198.18.0.1/16';
  dns['fake-ip-filter'] = ['*.lan', '*.local', '+.msftconnecttest.com', '+.msftncsi.com'];
  dns['default-nameserver'] = ['223.5.5.5', '119.29.29.29'];
  dns['nameserver'] = ['https://doh.pub/dns-query', 'https://dns.alidns.com/dns-query'];
  // 节点域名必须用直连 DNS 解析，否则解析请求会绕回隧道自身。
  dns['proxy-server-nameserver'] = ['https://doh.pub/dns-query', '223.5.5.5'];
  return dns;
}

/**
 * 嗅探默认参数。仅在配置自身没有 sniffer 段时使用。
 * 走 fake-ip 时很多流量（尤其 QUIC）只带 IP，不嗅探域名就无法命中域名规则。
 */
export function defaultSnifferConfig(): Record<string, Object> {
  // 预编译核心的 RawSniffingConfig.Ports 是 []string；数字会使整份配置加载失败。
  const tcp: Record<string, Object> = {};
  tcp['ports'] = ['443', '80', '8080', '8443'];
  const udp: Record<string, Object> = {};
  udp['ports'] = ['443'];
  const sniff: Record<string, Object> = {};
  sniff['HTTP'] = tcp;
  sniff['TLS'] = tcp;
  sniff['QUIC'] = udp;

  const sniffer: Record<string, Object> = {};
  sniffer['enable'] = true;
  sniffer['parse-pure-ip'] = true;
  sniffer['override-destination'] = false;
  sniffer['sniff'] = sniff;
  sniffer['skip-domain'] = ['Mijia Cloud', '+.push.apple.com'];
  return sniffer;
}

/** 兼容订阅把嗅探端口写成数字的常见格式；Go 核心只接受字符串数组。 */
export function normalizeSnifferConfig(base: Object | undefined): Record<string, Object> {
  if (base === undefined || base === null) {
    return defaultSnifferConfig();
  }
  if (typeof base !== 'object' || Array.isArray(base)) {
    const fallback = defaultSnifferConfig();
    if (typeof base === 'boolean' && !base) {
      fallback['enable'] = false;
    }
    return fallback;
  }
  const sniffer: Record<string, Object> = base as Record<string, Object>;
  const sniffValue = sniffer['sniff'];
  if (sniffValue === undefined || sniffValue === null || typeof sniffValue !== 'object' || Array.isArray(sniffValue)) {
    return sniffer;
  }
  const sniff = sniffValue as Record<string, Object>;
  const protocols = Object.keys(sniff);
  for (const protocol of protocols) {
    const protocolValue = sniff[protocol];
    if (protocolValue === undefined || protocolValue === null || typeof protocolValue !== 'object' || Array.isArray(protocolValue)) {
      continue;
    }
    const protocolConfig = protocolValue as Record<string, Object>;
    const ports = protocolConfig['ports'];
    if (!Array.isArray(ports)) {
      continue;
    }
    const sourcePorts = ports as Object[];
    const normalizedPorts: string[] = [];
    for (const port of sourcePorts) {
      normalizedPorts.push(String(port));
    }
    protocolConfig['ports'] = normalizedPorts;
  }
  return sniffer;
}

/** 以 base 为底、defaults 补齐缺失键。配置自己写了什么就以配置为准。 */
export function withDefaults(base: Object | undefined, defaults: Record<string, Object>): Record<string, Object> {
  const merged: Record<string, Object> = defaults;
  if (base === undefined || base === null || typeof base !== 'object' || Array.isArray(base)) {
    return merged;
  }
  const existing = base as Record<string, Object>;
  const keys = Object.keys(existing);
  for (const key of keys) {
    merged[key] = existing[key];
  }
  return merged;
}
