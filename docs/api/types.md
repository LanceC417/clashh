# 数据模型

本文记录 ClashH 实际使用的 ArkTS 数据模型与 RPC 载荷。内核返回的结构尽量沿用 mihomo 的
JSON 字段名；配置、月流量等客户端模型为本地定义。模型以
`proxy_core/src/main/ets/models/` 下的源码为准，NAPI 与 RPC 的接口行为见
[protocol.md](protocol.md)。

## 1. 代理

来源：[`models/Proxy.ets`](../../proxy_core/src/main/ets/models/Proxy.ets)

### ProxyType

```typescript
enum ProxyType {
  Direct, Reject, RejectDrop, Compatible, Pass, Dns,
  Shadowsocks, ShadowsocksR, Snell, Socks5, Http,
  Vmess, Vless, Trojan, Hysteria, Hysteria2, WireGuard,
  Tuic, Ssh, Mieru, Masque, AnyTLS, Relay, Sudoku,
  TrustTunnel, OpenVPN, Tailscale, GostRelay,
  Selector, Fallback, URLTest, LoadBalance,
  Unknown
}
```

枚举值为对应字符串（如 `ProxyType.Selector === 'Selector'`）。`Proxy.type` 声明为 `string`，
以便兼容内核新增、尚未进入枚举的类型。

### DelayHistory

```typescript
interface DelayHistory {
  time: number;   // unix 毫秒
  delay: number;  // 毫秒；-1 表示超时
}
```

### Proxy

```typescript
interface Proxy {
  name: string;
  type: string;
  alive: boolean;
  udp: boolean;
  uot: boolean;              // UDP over TCP
  xudp: boolean;
  tfo: boolean;              // TCP Fast Open
  mptcp: boolean;
  smux: boolean;
  interface: string;
  dialerProxy: string;
  routingMark: number;
  providerName: string;
  history: DelayHistory[];

  // 代理组字段
  all?: string[];            // 子成员名称
  now?: string;              // 当前选中成员
  fixed?: string;            // 固定节点
  hidden?: boolean;
  icon?: string;
  testUrl?: string;
  expectedStatus?: string;

  id?: string;
  extra: Record<string, string>;  // 协议附加字段
}
```

### ProxyGroup / ProxiesResponse

```typescript
interface ProxyGroup extends Proxy {
  type: string;
  all: string[];
  now?: string;
  hidden?: boolean;
}

interface ProxiesResponse {
  proxies: Record<string, Proxy>;
}
```

`isProxyGroup(type)` 判断 `Selector`、`URLTest`、`Fallback`、`LoadBalance`、`Relay`。代理表中的
条目既可能是节点也可能是组，使用前应按 `type` 判断。

## 2. 配置

来源：[`models/Profile.ets`](../../proxy_core/src/main/ets/models/Profile.ets)

```typescript
enum ProfileType {
  Local = 'local',
  Remote = 'remote',
  Merge = 'merge',
  Script = 'script'
}

interface SubscriptionInfo {
  upload: number;    // 已用上传字节
  download: number;  // 已用下载字节
  total: number;     // 总流量字节
  expire: number;    // 到期时间戳（秒）
}

interface Profile {
  uid: string;
  type: ProfileType;
  name: string;
  desc?: string;
  file?: string;
  url?: string;             // 订阅 URL
  updated?: number;         // 更新时间戳
  extra?: SubscriptionInfo; // 订阅流量信息
  proxySelected?: Record<string, string>;  // 组名 -> 选中节点，重载后恢复
}
```

## 3. 连接

来源：[`models/Connection.ets`](../../proxy_core/src/main/ets/models/Connection.ets)

```typescript
interface ConnectionMetaData {
  network: string;            // tcp / udp
  type: string;               // HTTP / HTTPS 等
  sourceIP: string;
  destinationIP: string;
  sourcePort: string;
  destinationPort: string;
  inboundName: string;
  inboundUser: string;
  host: string;
  dnsMode: string;
  process: string;
  processPath: string;
  specialProxy: string;
  remoteDestination: string;
  sniffHost: string;          // 嗅探出的域名
}

interface ConnectionInfo {
  id: string;                 // 内核 Tracker UUID，重连会更换
  metadata: ConnectionMetaData;
  upload: number;             // 上行字节
  download: number;           // 下行字节
  start: string;              // RFC3339
  chains: string[];           // 节点链，链尾为实际出口
  providerChains?: string[];
  rule: string;
  rulePayload: string;
  curUpload?: number;         // UI 计算的瞬时上行速率
  curDownload?: number;       // UI 计算的瞬时下行速率
}

interface ConnectionsResponse {
  downloadTotal: number;
  uploadTotal: number;
  connections: ConnectionInfo[]; // 客户端归一化后的列表
}
```

内核原始响应中的 `connections` 类型为 `ConnectionInfo[] | null`。显式的 `null` 在解析后变为 `[]`，不影响 `uploadTotal` 和 `downloadTotal`。缺少该字段的对象不能当作空列表。

## 4. 流量、日志、内存

来源：[`models/Common.ets`](../../proxy_core/src/main/ets/models/Common.ets)

```typescript
interface TrafficInfo {
  up: number;      // 上行字节/秒
  down: number;    // 下行字节/秒
}

interface TotalTrafficInfo {
  upTotal: number;
  downTotal: number;
}

interface MemoryInfo {
  inuse: number;    // 已用（MB）
  oslimit?: number; // 系统限制（MB）
}

enum LogLevel {
  Debug = 'debug',
  Info = 'info',
  Warning = 'warning',
  Error = 'error',
  Silent = 'silent'
}

interface LogInfo {
  level: LogLevel;
  time: string;    // RFC3339
  type: string;    // 模块
  payload: string;
}

interface IpInfo {
  ip: string;
  countryCode: string;
  country: string;
  city?: string;
}
```

## 5. 运行时配置

来源：[`models/ClashConfig.ets`](../../proxy_core/src/main/ets/models/ClashConfig.ets)

```typescript
enum ProxyMode {
  Rule = 'rule',
  Global = 'global',
  Direct = 'direct'
}

enum TunStack {
  System = 'system',
  Gvisor = 'gvisor',
  Mixed = 'mixed'
}

enum DnsEnhancedMode {
  FakeIp = 'fake-ip',
  RedirHost = 'redir-host'
}

interface TunConfig {
  enable: boolean;
  device: string;
  stack: TunStack;
  autoRoute: boolean;
  dnsHijack: string[];
  mtu: number;
  strictRoute: boolean;
}

interface DnsConfig {
  enable: boolean;
  listen: string;
  enhancedMode: DnsEnhancedMode;
  fakeIpRange: string;
  nameserver: string[];
  fallback: string[];
  defaultNameserver: string[];
}

interface ClashConfig {
  port: number;
  socksPort: number;
  mixedPort: number;
  allowLan: boolean;
  mode: ProxyMode;
  ipv6: boolean;
  logLevel: string;
  tun: TunConfig;
  dns: DnsConfig;
}

interface TunnelState {
  running: boolean;
  address?: string;
  startedAt?: string;
}
```

## 6. RPC 载荷

以下接口在 `entry/src/main/ets/entryability/ClashVpnAbility.ets` 中定义或使用，是 RPC 层的
实际线上结构；它们不属于 `proxy_core` 的公共模型。

```typescript
interface TunnelStateResponse {
  running: boolean;
  profileId: string;   // 内核已应用的配置 ID，空串表示尚未加载
  optionsSig: string;  // mode + mixedPort + domesticDirect 的签名
}

interface ProxiesEnvelope {
  proxies: Record<string, Proxy>;
  mode: string;
}

interface CoreVersionResponse {
  version: string;
}

interface RuntimeResponse {
  milliseconds: number;
}

interface OptionState {
  mode?: string;
  mixedPort?: number;
  dns?: string;
  domesticDirect?: boolean;  // undefined 视为开启
}

interface ChangeProxyRequest {
  'group-name': string;
  'proxy-name': string;
}

interface DelayRequest {
  'proxy-name': string;
  timeout: number;
  'test-url': string;
}

interface ConfigExtendedParams {
  'is-patch': boolean;
  'is-compatible': boolean;
  'selected-map': Record<string, string>;
  'override-dns': boolean;
  'test-url': string;
}

interface UpdateConfigRequest {
  'profile-id': string;
  config: Record<string, Object | undefined>;
  params: ConfigExtendedParams;
}
```

`UpdateConfigRequest` 即 NAPI `updateConfig(params: string)` 的参数字符串结构。
`ChangeProxyRequest`、`DelayRequest` 同理，分别用于 `changeProxy` 与 `asyncTestDelay`。

### 月流量与会话锚点

`QueryConnections` 带 `with-monthly` 参数时返回：

```typescript
interface TrafficAccountingSample {
  connections: string;          // ConnectionsResponse 的 JSON 字符串
  monthly: MonthlyTrafficSnapshot;
  anchor: SessionAnchor | null;
}
```

月账本结构见 `entry/src/main/ets/service/MonthlyTrafficRecorder.ets`：

```typescript
interface MonthlyProfileTraffic {
  profileId: string;
  upload: number;
  download: number;
}

interface MonthlyTrafficGap {
  profileId: string;
  fromMonth: string;
  toMonth: string;
  upload: number;
  download: number;
  reason: string;
}

interface MonthlyTrafficSnapshot {
  month: string;                   // YYYY-MM
  rows: MonthlyProfileTraffic[];
  gaps: MonthlyTrafficGap[];
}
```

会话锚点在 VPN 启动成功时写入 `{filesDir}/traffic_session_anchor.json`：

```typescript
interface SessionAnchor {
  v: number;              // 锚点版本，当前为 1
  sessionId: string;      // profileId@vpnStartEpoch
  profileId: string;
  startedAtMs: number;
  startUp: number;        // 启动时内核累计上行
  startDown: number;      // 启动时内核累计下行
}
```

## 7. 流量账本

来源：[`models/Common.ets`](../../proxy_core/src/main/ets/models/Common.ets)

流量页在连接快照之上维护会话级账本，核心结构如下：

```typescript
interface FlowSample {
  id: string;
  chains: string[];
  rule: string;
  upload: number;
  download: number;
  hasAppAttribution: boolean;
}

interface TrafficGroupBytes {
  upload: number;
  download: number;
  flows: number;
}

interface TrafficBreakdown {
  byEgress: Record<string, TrafficGroupBytes>;
  byRule: Record<string, TrafficGroupBytes>;
  appAttributed: TrafficGroupBytes;
  unattributed: TrafficGroupBytes;
  totalFlows: number;
}
```

相关常量：`TRAFFIC_UNKNOWN_EGRESS`、`TRAFFIC_UNKNOWN_RULE`、`TRAFFIC_OVERFLOW_GROUP`、
`TRAFFIC_MAX_CLOSED_GROUPS`、`TRAFFIC_MAX_FROZEN_IDS`、`SESSION_ANCHOR_VERSION`。
月账本按设备本地月份、配置 ID 统计，由 VPN 扩展维护；跨月无法明确归属的增量记为缺口，不强行计入某个月。当前界面不展示按 App、规则或出口的明细。本机统计与订阅配额、服务商计费不同。

## 8. 未建模的数据

- mihomo 规则列表（`/rules`）当前没有 ArkTS 模型；连接条目只保留 `rule` 与 `rulePayload` 字符串。
- 应用设置不在 `proxy_core` 的 models 中，由 UI 层自行维护。

## 桌面本地模型（feat/desktop-adaptation）

这些模型属于应用层，不是对外网络 API；字段以链接源码为准。

| 模型 | 关键语义与来源 |
| --- | --- |
| DesktopCoreSnapshot | [DesktopCoreService.ets](../../entry/src/main/ets/desktop/DesktopCoreService.ets)：phase（unconfigured/disconnected/checking/connecting/connected/disconnecting/error）、kind（tun/local）、profileId、mode、port、up/down、sessionUp/sessionDown、activeConnections、connectionsFailed；connectionsFailed 为 true 时，列表可能保留同一会话的上次结果，不能用于判断当前出口；selectedRoute 为内核所选策略，currentNode 仅归纳活动连接叶子出口，无证据为空 |
| DesktopConfigDraft | [DesktopConfigDraft.ets](../../entry/src/main/ets/desktop/DesktopConfigDraft.ets)：schema、uid、name、body、baseline、savedAt；本机持久草稿，与已保存配置分开 |
| DesktopConfigPreview | [CoreSession.ets](../../entry/src/main/ets/service/CoreSession.ets)：通过 PreviewProfile / QueryAppliedProfile 返回真实构建的准备请求或最近成功下发，不是内核内部归一化结果 |
| DesktopTrafficDocument / DesktopTrafficExportEnvelope | [DesktopTrafficLedger.ets](../../entry/src/main/ets/desktop/DesktopTrafficLedger.ets)：本地小时/日聚合及 profileNames，按配置 ID 和实际出口归因；未归因字节不猜测，导入仅替换本地账本聚合 |
| ProbeOutcome / MonitorLogEntry | [DesktopMonitorService.ets](../../entry/src/main/ets/desktop/DesktopMonitorService.ets)：真实网站探测的状态、耗时和失败分类；日志分级与脱敏 |
| DesktopPlatformFlags | [DesktopPlatformShared.ets](../../entry/src/main/ets/desktop/DesktopPlatformShared.ets)：状态栏与快捷键的用户请求偏好，不等于平台注册成功 |

账本存储见 [DesktopTrafficStore.ets](../../entry/src/main/ets/desktop/DesktopTrafficStore.ets)，使用事务保存聚合与最近 7 天审计样本；长期聚合不按月重置。所有统计仅覆盖本应用实际接管流量。
