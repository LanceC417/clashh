// 分享链接解析的模型层：JSON/YAML 片段构造、base64、链接拆分与重名登记。
// 供 ShareLinkParser 与后续按协议拆分时复用，避免所有协议解析都挤在同一个文件里。

import { util } from '@kit.ArkTS';
import { I18n } from 'proxy_core';

const BASE64_TABLE = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';

/** 旧版本生成配置使用的固定组名，仅用于兼容显示已导入的配置。 */
export const LEGACY_GROUP_NAME = '节点选择';

/** 生成配置中的代理组名，rules 与代理页都引用它；按当前语言生成。 */
export function shareGroupName(): string {
  return I18n.t('share_group_name');
}

/** 已导入配置中的旧组名按当前语言展示。 */
export function groupDisplayName(name: string): string {
  return name === LEGACY_GROUP_NAME ? shareGroupName() : name;
}

/** 支持的分享链接协议头。 */
export const SHARE_SCHEMES: string[] = [
  'ss', 'ssr', 'vmess', 'vless', 'trojan', 'hysteria', 'hysteria2', 'hy2', 'tuic', 'anytls'
];

// ---------------------------------------------------------------------------
// JSON 片段构造器
// YAML 是 JSON 的超集，节点直接以 JSON 流式映射写入，可以完全绕开 YAML 转义问题。
// ---------------------------------------------------------------------------

export class JsonNode {
  private parts: string[] = [];
  /** 节点名。写入 name 字段时自动记录，供代理组引用。 */
  label: string = '';

  /** 写入字符串字段，空值自动跳过。 */
  str(key: string, value: string): JsonNode {
    if (value.length > 0) {
      if (key === 'name') {
        this.label = value;
      }
      this.parts.push(`${quote(key)}:${quote(value)}`);
    }
    return this;
  }

  /** 写入字符串字段，允许空值。 */
  strAlways(key: string, value: string): JsonNode {
    this.parts.push(`${quote(key)}:${quote(value)}`);
    return this;
  }

  num(key: string, value: number): JsonNode {
    this.parts.push(`${quote(key)}:${value}`);
    return this;
  }

  bool(key: string, value: boolean): JsonNode {
    this.parts.push(`${quote(key)}:${value ? 'true' : 'false'}`);
    return this;
  }

  /** 写入字符串数组字段，空数组自动跳过。 */
  list(key: string, values: string[]): JsonNode {
    if (values.length > 0) {
      this.parts.push(`${quote(key)}:[${values.map((item: string) => quote(item)).join(',')}]`);
    }
    return this;
  }

  /** 写入嵌套对象字段，空对象自动跳过。 */
  child(key: string, value: JsonNode): JsonNode {
    if (!value.isEmpty()) {
      this.parts.push(`${quote(key)}:${value.toText()}`);
    }
    return this;
  }

  isEmpty(): boolean {
    return this.parts.length === 0;
  }

  toText(): string {
    return `{${this.parts.join(',')}}`;
  }
}

/** 按 JSON 规则给字符串加引号，YAML 双引号标量的转义规则与 JSON 一致。 */
export function quote(value: string): string {
  let out = '"';
  for (let i = 0; i < value.length; i++) {
    const ch = value.charAt(i);
    const code = value.charCodeAt(i);
    if (ch === '"') {
      out += '\\"';
    } else if (ch === '\\') {
      out += '\\\\';
    } else if (code < 0x20) {
      out += '\\u' + code.toString(16).padStart(4, '0');
    } else {
      out += ch;
    }
  }
  return out + '"';
}

// ---------------------------------------------------------------------------
// base64 / 百分号编码
// ---------------------------------------------------------------------------

/** 解码 base64（同时兼容标准与 URL-safe 字母表、有无补位），失败返回 undefined。 */
function base64ToBytes(input: string): Uint8Array | undefined {
  const cleaned = input.replace(/[\r\n\t ]/g, '').replace(/-/g, '+').replace(/_/g, '/')
    .replace(/=+$/, '');
  if (cleaned.length === 0 || cleaned.length % 4 === 1) {
    return undefined;
  }
  const bytes: number[] = [];
  let buffer = 0;
  let bits = 0;
  for (let i = 0; i < cleaned.length; i++) {
    const index = BASE64_TABLE.indexOf(cleaned.charAt(i));
    if (index < 0) {
      return undefined;
    }
    buffer = (buffer << 6) | index;
    bits += 6;
    if (bits >= 8) {
      bits -= 8;
      bytes.push((buffer >> bits) & 0xff);
    }
  }
  return new Uint8Array(bytes);
}

/** 解码 base64 文本，失败返回 undefined。 */
export function decodeBase64Text(input: string): string | undefined {
  const bytes = base64ToBytes(input);
  if (!bytes) {
    return undefined;
  }
  try {
    return util.TextDecoder.create('utf-8').decodeToString(bytes);
  } catch (error) {
    return undefined;
  }
}

/** 百分号解码，遇到非法编码时原样返回。 */
export function safeDecode(value: string): string {
  try {
    return decodeURIComponent(value);
  } catch (error) {
    return value;
  }
}

// ---------------------------------------------------------------------------
// 分享链接结构解析
// ---------------------------------------------------------------------------

export class ShareLink {
  scheme: string = '';
  /** 原始 userinfo（未解码），ss 需要它做 base64 还原 */
  rawUserInfo: string = '';
  username: string = '';
  password: string = '';
  hasPassword: boolean = false;
  host: string = '';
  port: string = '';
  path: string = '';
  fragment: string = '';
  query: Map<string, string> = new Map<string, string>();

  /** 取查询参数，缺失时返回空串。 */
  get(key: string): string {
    return this.query.get(key) ?? '';
  }
}

export function parseQuery(raw: string): Map<string, string> {
  const result: Map<string, string> = new Map<string, string>();
  if (raw.length === 0) {
    return result;
  }
  const pairs = raw.split('&');
  for (let i = 0; i < pairs.length; i++) {
    const pair = pairs[i];
    if (pair.length === 0) {
      continue;
    }
    const index = pair.indexOf('=');
    const key = index >= 0 ? pair.substring(0, index) : pair;
    const value = index >= 0 ? pair.substring(index + 1) : '';
    result.set(safeDecode(key), safeDecode(value));
  }
  return result;
}

/** 解析 scheme://[userinfo@]host[:port][/path][?query][#fragment] */
export function parseShareLink(line: string): ShareLink | undefined {
  const separator = line.indexOf('://');
  if (separator <= 0) {
    return undefined;
  }
  const link = new ShareLink();
  link.scheme = line.substring(0, separator).toLowerCase();
  let rest = line.substring(separator + 3);

  const hash = rest.indexOf('#');
  if (hash >= 0) {
    link.fragment = safeDecode(rest.substring(hash + 1));
    rest = rest.substring(0, hash);
  }
  const mark = rest.indexOf('?');
  if (mark >= 0) {
    link.query = parseQuery(rest.substring(mark + 1));
    rest = rest.substring(0, mark);
  }
  // 先拆 path 再拆 userinfo，避免 path 含 '@' 时误切 authority；
  // 兼容 SIP002 ss://base64(method:pass)@host:port 中 base64 可能包含 '/' 的情形。
  let authority = rest;
  const firstSlash = rest.indexOf('/');
  if (firstSlash >= 0) {
    const atAfterSlash = rest.indexOf('@', firstSlash);
    const hasAuthoritySlash = link.scheme === 'ss' && atAfterSlash >= 0;
    if (!hasAuthoritySlash) {
      link.path = rest.substring(firstSlash);
      authority = rest.substring(0, firstSlash);
    } else {
      const pathSlash = rest.indexOf('/', atAfterSlash);
      if (pathSlash >= 0) {
        link.path = rest.substring(pathSlash);
        authority = rest.substring(0, pathSlash);
      }
    }
  }
  rest = authority;
  const at = rest.lastIndexOf('@');
  if (at >= 0) {
    link.rawUserInfo = rest.substring(0, at);
    rest = rest.substring(at + 1);
    const colon = link.rawUserInfo.indexOf(':');
    if (colon >= 0) {
      link.username = safeDecode(link.rawUserInfo.substring(0, colon));
      link.password = safeDecode(link.rawUserInfo.substring(colon + 1));
      link.hasPassword = true;
    } else {
      link.username = safeDecode(link.rawUserInfo);
    }
  }
  if (rest.startsWith('[')) {
    // IPv6 字面量：[::1]:443
    const close = rest.indexOf(']');
    if (close < 0) {
      return undefined;
    }
    link.host = rest.substring(1, close);
    const tail = rest.substring(close + 1);
    if (tail.startsWith(':')) {
      link.port = tail.substring(1);
    }
  } else {
    const colon = rest.lastIndexOf(':');
    if (colon >= 0) {
      link.host = rest.substring(0, colon);
      link.port = rest.substring(colon + 1);
    } else {
      link.host = rest;
    }
  }
  return link;
}

// ---------------------------------------------------------------------------
// 工具
// ---------------------------------------------------------------------------

export function toPort(value: string): number {
  const port = Number.parseInt(value, 10);
  return Number.isNaN(port) ? 0 : port;
}

export function splitAlpn(value: string): string[] {
  if (value.length === 0) {
    return [];
  }
  return value.split(',').map((item: string) => item.trim())
    .filter((item: string) => item.length > 0);
}

export function isTruthy(value: string): boolean {
  const normalized = value.toLowerCase();
  return normalized === '1' || normalized === 'true';
}

/** 与 mihomo uniqueName 一致：重名时追加 -01、-02；生成名也必须登记，避免与后续名称撞车。 */
export class NameRegistry {
  private used: Map<string, number> = new Map<string, number>();

  constructor() {
    // 内核内置名与生成的策略组名不能被节点占用，否则 mihomo 会拒绝整份配置。
    const reserved: string[] = ['DIRECT', 'REJECT', 'REJECT-DROP', 'PASS', 'COMPATIBLE', 'GLOBAL', shareGroupName(), LEGACY_GROUP_NAME];
    for (let i = 0; i < reserved.length; i++) {
      this.used.set(reserved[i], 0);
    }
  }

  unique(name: string, fallback: string): string {
    const base = name.trim().length > 0 ? name.trim() : fallback;
    const index = this.used.get(base);
    if (index === undefined) {
      this.used.set(base, 0);
      return base;
    }
    let next = index + 1;
    let candidate = this.format(base, next);
    while (this.used.has(candidate)) {
      next++;
      candidate = this.format(base, next);
    }
    this.used.set(base, next);
    this.used.set(candidate, 0);
    return candidate;
  }

  private format(base: string, index: number): string {
    return `${base}-${index < 10 ? '0' : ''}${index}`;
  }
}
