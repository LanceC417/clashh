// DiagSanitize：诊断/日志/配置来源展示共用的脱敏工具。
// 约束（v0.2.0）：日志、截图说明、fixture、诊断输出里不出现私密端点
// （订阅地址、节点服务器地址/IP）。所有对外文本只保留形状信息：
// 协议类型、地址类型、数量、状态，不保留可定位到具体端点的值。
// 纯函数、无系统依赖，可进单元测试；只用合成 fixture 数据验证。

// 脱敏是“降精度”而非加密，目的是避免端点在日志/诊断文本里明文流转。
// 完整地址仍只保存在应用私有目录的配置文件中，不经过本模块输出。

const IPV4_CORE = '(?:\\d{1,3}\\.){3}\\d{1,3}';
const URL_CORE = 'https?://[^\\s,;\"\'<>]+';
const IPV6_SHORT_CORE = '(?<![0-9a-fA-F:])[0-9a-fA-F:.]*::[0-9a-fA-F:.]*(?![0-9a-fA-F:])';
const IPV6_FULL_CORE = '(?<![0-9a-fA-F:])(?:(?:[0-9a-fA-F]{1,4}:){3,}[0-9a-fA-F:.]+|(?=[0-9a-fA-F:]*[a-fA-F])(?:[0-9a-fA-F]{1,4}:){2,}[0-9a-fA-F:.]+)(?![0-9a-fA-F:])';

export function maskSubscriptionUrl(url: string): string {
  const trimmed = url.trim();
  const schemeEnd = trimmed.indexOf('://');
  if (schemeEnd <= 0) {
    return maskHost(trimmed);
  }
  const scheme = trimmed.substring(0, schemeEnd).toLowerCase();
  let rest = trimmed.substring(schemeEnd + 3);
  const cut = rest.search(/[/ ?#]/);
  if (cut >= 0) {
    rest = rest.substring(0, cut);
  }
  const at = rest.lastIndexOf('@');
  if (at >= 0) {
    rest = rest.substring(at + 1);
  }
  return scheme + '://' + maskHostPort(rest);
}

function maskHostPort(hostPort: string): string {
  if (hostPort.length === 0) {
    return '--';
  }
  if (hostPort.startsWith('[')) {
    const close = hostPort.indexOf(']');
    if (close > 0) {
      return '[ipv6]' + hostPort.substring(close + 1);
    }
    return '[ipv6]';
  }
  const lastColon = hostPort.lastIndexOf(':');
  if (lastColon > 0 && hostPort.indexOf(':') === lastColon) {
    return maskHost(hostPort.substring(0, lastColon)) + hostPort.substring(lastColon);
  }
  return maskHost(hostPort);
}

export function maskHost(host: string): string {
  const value = host.trim();
  if (value.length === 0) {
    return '--';
  }
  if (new RegExp('^' + IPV4_CORE + '$').test(value)) {
    return '[ipv4]';
  }
  if (value.indexOf(':') >= 0) {
    return '[ipv6]';
  }
  const labels = value.split('.');
  const head = labels[0];
  const first = head.length > 0 ? head.charAt(0) : '*';
  if (labels.length === 1) {
    return first + '***';
  }
  return first + '***.' + labels[labels.length - 1];
}

export function sanitizeLogPayload(payload: string): string {
  if (payload.length === 0) {
    return payload;
  }
  let out = payload.replace(new RegExp(URL_CORE, 'g'), '[url]');
  out = out.replace(new RegExp(IPV6_SHORT_CORE, 'g'), '[ipv6]');
  out = out.replace(new RegExp(IPV6_FULL_CORE, 'g'), '[ipv6]');
  out = out.replace(new RegExp(IPV4_CORE, 'g'), '[ipv4]');
  return out;
}
