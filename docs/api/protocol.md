# ClashH API 协议

适用：桌面适配分支。ClashH 的接口分为两层（桌面本地宿主与 VPN 扩展共用 RPC 契约）：

- **NAPI**：VPN 扩展进程内的 ArkTS 代码直接调用 `libflclash.so`（mihomo 内核 + Go 适配层）。
  声明文件为 `proxy_core/src/main/cpp/types/libflclash/Index.d.ts`，导出注册在
  `proxy_core/src/flclash/main_cgo.go`。
- **RPC**：UI 进程通过 LocalSocket 调用 VPN 扩展进程。协议实现位于
  `proxy_core/src/main/ets/core/`（`RpcProtocol.ets`、`RpcFraming.ets`、`ClashClient.ets`、
  `SocketProxyService.ets`、`ClashVpnService.ets`）。

载荷数据模型见 [types.md](types.md)。

## 1. NAPI 接口

### 1.1 内核与隧道

| 函数 | 签名 | 说明 |
| --- | --- | --- |
| `initClash` | `(homeDir: string) => boolean` | 初始化内核，`homeDir` 通常为应用 `filesDir` |
| `startListener` | `() => boolean \| string` | 启动 mihomo 代理监听器；新内核返回 JSON 状态，旧预编译内核返回 boolean |
| `startTun` | `(fd: number) => boolean` | 用系统 VPN 提供的 TUN fd 启动隧道 |
| `stopTun` | `() => void` | 停止 TUN 隧道 |
| `stopListener` | `() => void` | 停止代理监听器 |
| `getTunStartupStatus` | `() => string` | 隧道启动状态：`ready`、`idle`、`failed` 或 `failed:<CODE>` |
| `getTunDiagnostics` | `() => string` | TUN 诊断快照 JSON；空串表示暂无诊断 |
| `forceGc` | `() => void` | 强制回收 Go 侧内存（当前无 ArkTS 调用点） |

启动顺序固定为 `initClash` → `startListener` → `startTun`；隧道启动后轮询
`getTunStartupStatus()` 直到 `ready`，`idle` 或 `failed:*` 视为连接失败。

### 1.2 出站保护

| 函数 | 签名 | 说明 |
| --- | --- | --- |
| `installSocketProtection` | `(callback: (id, fd) => void) => boolean` | 注册逐 socket 保护回调；返回 `false` 表示 TUN-PROTECT 不可用 |
| `pauseSocketProtection` | `(vpnGone: boolean) => void` | 暂停保护门闩；`vpnGone` 表示系统 VPN 已消失 |
| `completeSocketProtection` | `(id: number, confirmed: boolean) => void` | 回报某个 socket 的保护结果 |

内核每次拨号都会回调 `callback(id, fd)`，ArkTS 必须对 fd 调用系统 `protect()`，再用
`completeSocketProtection(id, confirmed)` 回报；未确认的 socket 会被内核拒绝拨号。

### 1.3 配置

| 函数 | 签名 | 说明 |
| --- | --- | --- |
| `validateConfig` | `(params: string) => Promise<string>` | 校验 YAML 配置内容，返回 `{"status":"valid"}` 或 `{"status":"invalid","error":...}` |
| `updateConfig` | `(params: string) => Promise<string>` | 应用配置；`params` 为 JSON 字符串，结构见 [types.md](types.md) 的 `UpdateConfigRequest` |
| `updateDns` | `(dnsList: string) => Promise<void>` | 更新系统 DNS 列表 |
| `getVpnOptions` | `() => string` | VPN 参数 JSON：`enable`、`ipv4Address`、`dnsServer`、`ipv6`、`mtu`、`routes` |

`updateConfig` 成功时当前实现返回空串；应用同时兼容 `{"status":"valid"}`。失败返回
`{"status":"invalid","error":...}`。`validateConfig` 成功固定返回 `{"status":"valid"}`。

### 1.4 查询与操作

| 函数 | 签名 | 说明 |
| --- | --- | --- |
| `getVersion` | `() => string` | 内核版本 JSON：`{"version":"..."}` |
| `getMemory` | `() => Promise<string>` | Go 内存占用 JSON：`MemoryInfo` |
| `getProxies` | `() => string` | 代理表 JSON：`{ "proxies": { ... } }` |
| `getTraffic` | `() => string` | 实时流量 JSON：`TrafficInfo` |
| `getTotalTraffic` | `() => string` | 累计流量 JSON：`TotalTrafficInfo` |
| `resetTraffic` | `() => void` | 重置累计流量计数 |
| `changeProxy` | `(params: string) => Promise<string>` | 切换节点；`params` 为 `ChangeProxyRequest` JSON。成功返回空串，失败返回错误文本 |
| `asyncTestDelay` | `(params: string) => Promise<string>` | 单节点测速；`params` 为 `DelayRequest` JSON，返回 `{"delay":<ms>}`，超时为 `{"delay":-1}` |
| `getConnections` | `() => string` | 连接列表 JSON：`ConnectionsResponse` |
| `closeConnections` | `() => boolean` | 关闭全部连接 |
| `closeConnection` | `(connectionId: string) => boolean` | 关闭指定连接 |
| `getExternalProviders` | `() => string` | 外部 provider 列表 JSON |
| `getRequestList` | `() => string` | 内核记录的连接请求列表 JSON（含已关闭连接的终值） |
| `clearRequestList` | `() => void` | 清空请求记录 |

### 1.5 日志与 IPC

| 函数 | 签名 | 说明 |
| --- | --- | --- |
| `startLog` | `() => void` | 启用原生有界日志缓冲 |
| `drainLogs` | `(maxItems?: number, maxBytes?: number) => string` | 同步拉取并移除日志条目，返回 JSON 数组字符串 |
| `updateProvider` | `(name: string) => Promise<void>` | 调用内核真实资源更新，仅成功时完成 |
| `stopLog` | `() => void` | 停止订阅并清空原生缓冲 |
| `startIpc` | `(path: string) => void` | 启动 Go 侧 Unix socket IPC 服务（旧路径，当前无 ArkTS 调用点） |

### 1.6 未声明的 Go 导出

`main_cgo.go` 还注册了 5 个未写入 `Index.d.ts`、也没有 ArkTS 调用点的符号：
`shutdownClash`、`loadConfig`、`setState`、`setMode`、`setMixedPort`。它们属于内核内部
或历史接口，**不属于** ArkTS 可见的 NAPI 契约；对接时以 `Index.d.ts` 为准。当前 RPC 服务由
ArkTS `SocketProxyService` 提供，Go 侧 `startIpc` 未启用。

## 2. RPC 协议

### 2.1 传输与分帧

传输为 LocalSocket（Unix domain socket），路径 `{filesDir}/ClashH.sock`。VPN 扩展在
`ClashVpnAbility.onCreate` 中启动 `SocketProxyService`，UI 侧 `ClashClient` 连接同一路径。

分帧为 **NDJSON**：UTF-8 JSON 文本 + 单个 LF（`0x0A`）。两端必须使用同一契约。

```text
{"key":1,"method":5,"params":["Group1","Node1"]}\n
```

- 编码：`JSON.stringify(obj) + '\n'` 的 UTF-8 字节。
- 解码：按字节累积，遇到 `0x0A` 才把该帧整段做 UTF-8 解码，再 `JSON.parse`。
  - 半包：一个 LocalSocket message 可能只含一帧的一部分，剩余字节留在连接缓冲；
  - 粘包：一个 message 可能含多帧，依次解出；
  - 多字节字符：切帧只看 `0x0A`，UTF-8 续字节不会出现 `0x0A`，中文/emoji 跨 message 不会乱码；
  - 空帧（连续分隔符）忽略。
- 不使用文本 `EOF` 作为分隔符：帧内 JSON 字符串可能包含 `"EOF"`，按文本切分会误截断。
- 帧实现见 `proxy_core/src/main/ets/core/RpcFraming.ets`。

### 2.2 限长与并发

| 限制 | 值 | 超限行为 |
| --- | --- | --- |
| 单帧上限 | 8 MiB（8,388,608 字节） | 协议错误：断开连接，记录错误码与字节数（不记录载荷） |
| 单连接未分帧缓冲上限 | 16 MiB（16,777,216 字节） | 同上，防止对端不发分隔符时无限缓冲 |
| 客户端并发挂起请求 | 256 | 新请求立即失败，不注册等待 |
| 服务端单连接并发帧 | 64 | 该帧返回 `{"key":<key>,"method":<method>,"error":"服务端繁忙，请稍后重试"}`，连接保留 |

分帧超限后无法安全重新同步（后续 `0x0A` 可能只是超长 payload 的一部分），两端都必须断开
连接、清空半包，并让该连接的挂起请求失败。连接关闭、重连或 `disconnect()` 时也清空缓冲，
避免旧连接的半包拼进新连接。

发送方向同样受限：客户端请求帧、服务端响应帧超过 8 MiB 都拒绝发送（服务端改为回错误帧）。

### 2.3 请求、响应与推送

请求：

```json
{ "key": 1, "method": 5, "params": ["Group1", "Node1"] }
```

- `key`：正整数，客户端递增生成，用于匹配响应。
- `method`：方法枚举，见 2.5。
- `params`：数组，类型为 `(string | number | boolean)[]`；当前实现中多为字符串或布尔值。

响应：

```json
{ "key": 1, "method": 5, "result": "{\"status\":\"ok\"}" }
```

失败响应：

```json
{ "key": 1, "method": 5, "error": "代理组不能为空" }
```

`RpcResult` 为 `{ key: number, method: number, result?: string, error?: string }`，成功时只有
`result`，失败时只有 `error`，不会同时出现。`result` 通常是内层 JSON 的字符串形式，调用方
需要再解析一次。

同一连接可连续发送多个请求（pipelining），服务端并发处理，响应**可以乱序**返回。客户端按
`key` 完成或失败挂起请求；超时或断连后到达的响应直接忽略。

`key = 0` 是服务端主动推送（当前仅日志流），客户端分发给 `onMessage` 回调，不匹配挂起请求：

```json
{ "key": 0, "method": 22, "result": "{\"level\":\"info\",\"time\":\"...\",\"type\":\"...\",\"payload\":\"...\"}" }
```

### 2.4 错误处理

- 帧边界完好但内容非法（非法 JSON、缺少 `key`、`method` 非整数）：服务端返回
  `{"key":0,"method":1,"error":"RPC 请求格式错误"}`（method 固定为 `QueryTunnelState`），连接保留。
- 单连接并发超限：返回 `服务端繁忙，请稍后重试`，连接保留。
- 方法未实现：返回 `暂不支持的 RPC 方法: <method>`。
- 参数非法：返回具体错误文本，例如 `代理组不能为空`、`连接 ID不能为空`。
- 分帧错误只记录错误码与字节数；解析失败只记录帧长度；日志不得打印凭据或完整请求/响应载荷。

### 2.5 方法枚举

枚举定义见 `proxy_core/src/main/ets/core/RpcProtocol.ets` 的 `RpcMethod`（Go 侧对应
`ClashRpcType`）。"实现"列为当前 `ClashVpnAbility.dispatch` 的实际状态。

| 值 | 方法 | 参数 | 结果 | 状态 |
| --- | --- | --- | --- | --- |
| 0 | QueryTrafficNow | `[]` | `TrafficInfo` JSON | 实现 |
| 1 | QueryTunnelState | `[]` 或 `['core-only']` | `TunnelStateResponse`；`core-only` 时返回 `{running,localRunning}` | 实现 |
| 2 | QueryTrafficTotal | `[]` | `TotalTrafficInfo` JSON | 实现 |
| 3 | QueryProxyGroup | `[]` | `ProxiesEnvelope`（`{proxies, mode}`） | 实现 |
| 4 | QueryProviders | `[]` | 外部 provider 列表 JSON | 实现 |
| 5 | ChangeProxy | `[group, proxy]` | `{"status":"ok"}` | 实现（串行） |
| 6 | HealthCheck | `[name]` | 单节点延迟结果 JSON | 实现 |
| 7 | UpdateProvider | `[name]` | `{"status":"ok"}`；失败 RPC error | 实现 |
| 8 | UploadProvider | - | - | 未实现 |
| 9 | QueryConnections | `[]` 或 `['with-monthly']` | `ConnectionsResponse`；`with-monthly` 时返回 `TrafficAccountingSample` | 实现 |
| 10 | CloseConnection | `[id]` | `{"status":"ok"}` | 实现 |
| 11 | ClearConnections | `[]` | `{"status":"ok"}` | 实现 |
| 12 | Load | `[profileId, ruleEnvelope?]` | `updateConfig` 的成功结果 | 实现（串行） |
| 13 | StartClash | `[]` | `{"status":"ok","running":true}` | 实现（串行） |
| 14 | StopClash | `[]` | `{"status":"ok"}` | 实现（串行） |
| 15 | ValidConfig | `[yaml]` | 校验结果 JSON | 实现 |
| 16 | Reset | `[]` | `{"status":"ok"}` | 实现 |
| 17 | GetCountryCode | - | - | 未实现 |
| 18 | UpdateGeoData | - | - | 未实现 |
| 19 | RegisterOnMessage | `[]` | `{"status":"ok"}` | 占位（空操作） |
| 20 | GetRequestList | `[]` | 请求记录 JSON | 实现 |
| 21 | ClearRequestList | `[]` | `{"status":"ok"}` | 实现 |
| 22 | SetLogObserver | `[]` | 先回 `{"status":"ok"}`，随后 `key=0` 推送日志 | 实现 |
| 23 | StopLogObserver | `[]` | `{"status":"ok"}` | 实现 |
| 24 | VpnOptions | `[]` | VPN 参数 JSON | 实现 |
| 25 | SetOptionState | `[optionsJson, skipReload?]` | `{"status":"ok"}` | 实现（串行） |
| 26 | GetVpnRunTime | `[]` | `{"milliseconds":<number>}` | 实现 |
| 27 | VpnConfigInited | `[]` | `{"status":"ok"}` | 占位（空操作） |
| 28 | SetNetInterfaces | - | - | 未实现 |
| 29 | DownloadConfig | - | - | 未实现 |
| 30 | SetSystemDns | `[dns]` | `{"status":"ok"}` | 实现（串行） |
| 31 | HealthCheckAll | - | - | 未实现 |
| 32 | HealthCheckBatch | `[namesJson]` | 延迟结果数组 JSON | 实现 |
| 33 | GetVersion | `[]` | `{"version":"..."}` | 实现 |
| 34 | GetMemory | `[]` | `MemoryInfo` JSON | 实现 |
| 35 | StartLocalProxy | `[]` | 本地监听器状态 JSON（含 running、profileId、startedAt、mixedPort、listenAddress） | 桌面宿主；真实协议握手自检 |
| 36 | StopLocalProxy | `[]` | 本地监听器状态 JSON | 桌面宿主；停止监听而不销毁内核 |
| 37 | PreviewProfile | `[profileId, ruleEnvelope, optionsJson]` | DesktopConfigPreview JSON | 仅 2in1，只准备请求不加载 |
| 38 | QueryAppliedProfile | `[]` | DesktopConfigPreview JSON | 仅 2in1，最近成功下发请求 |

`Load`、`StartClash`、`StopClash`、`SetOptionState`、`SetSystemDns`、`ChangeProxy` 会修改
内核或配置状态，由 `ClashVpnAbility` 的串行队列处理；其余方法与它们并发执行。

### 2.6 方法细节

- `QueryTunnelState`：默认返回
  `{"running":bool,"profileId":string,"optionsSig":string}`，`running` 要求内核标记为运行，
  且系统 VPN 网卡未被明确判定为不存在；完整响应另含 configRevision、localRunning、localStartedAt、localMixedPort；`params[0] === 'core-only'` 时返回
  `{"running":bool,"localRunning":bool}`，供状态轮询。
- `QueryProxyGroup`：内核返回裸代理表时包装为 `{"proxies":{...},"mode":"rule|global|direct"}`。
- `QueryConnections` 不带参数时返回 `ConnectionsResponse`。内核空闲时可能返回 `"connections": null` 或 `"connections": []`。两者都表示当前没有活动连接，累计上传和下载字节仍取自同一份响应。字段缺失或值为其他类型时，连接列表应报告读取失败。
- `QueryConnections` 带 `with-monthly` 时返回
  `{"connections":"<ConnectionsResponse JSON>","monthly":MonthlyTrafficSnapshot,"anchor":SessionAnchor|null}`；
  其中 `connections` 是嵌套的 JSON 字符串。
- `ChangeProxy`：NAPI `changeProxy` 成功返回空串，RPC 层转换为 `{"status":"ok"}`；非空返回值
  作为错误抛出，避免 UI 误判切换成功。
- `Load`：返回 `updateConfig` 的结果；空串或 `{"status":"valid"}` 表示成功，
  `{"status":"invalid",...}` 会被转换为 RPC 错误。
- `SetOptionState`：`optionsJson` 为 `OptionState`；第二个参数为 `true` 时调用方会自行 `Load`，
  服务端不再重载配置，避免一次连接流程解析两遍配置。
- `SetSystemDns`：只接受字符串。
- `SetLogObserver`：注册后服务端定期 drainLogs 读取有界原生缓冲，每条日志以 `key=0`、`method=22` 推送，`result` 为 `LogInfo` JSON。
- `HealthCheck`：手机/平板及桌面界面采用独立单节点 RPC、共享最多 6 个同时在途的请求；
  只有取得执行名额后才开始计算 8 秒 RPC 时限（内核仍为 5 秒），完成一个即显示一个，
  不测试 REJECT/REJECT-DROP，配置切换或离开页面作废旧结果与待执行任务。默认 URL 是
  `https://www.gstatic.com/generate_204`（同一测试服务，HTTPS 避免部分 HTTP 拦截与重复 HEAD 问题）。
  返回字段保留 `delay`，新增 `failure`、`elapsedMs` 和 `phase`；成功以实测正毫秒数返回，真正超时与 DNS、TLS、拨号、EOF、其他错误分别分类。
  兼容旧内核的 -1；RPC/格式异常独立显示测试失败，不伪造节点超时。日志只记录分类、阶段和耗时，不包含节点、目标地址或凭据。
  未连接 VPN 时，显式测速会按需加载当前配置的预览内核，不建立 TUN；测速期间延后自动释放，结束后仍允许空闲清理。
- `HealthCheckBatch`：兼容保留的整批 RPC，`namesJson` 是节点名数组的 JSON 字符串；服务端每批 8 个节点并发测速，
  返回各节点 `asyncTestDelay` 结果的 JSON 数组；当前界面不再依赖单个长时限批量请求。
- 未实现的方法（8、17、18、28、29、31）统一返回 `暂不支持的 RPC 方法: <method>`。

### 2.7 Go 侧 IPC 说明

Go 侧 `proxy_core/src/flclash/ipc.go` 保留了同协议的 Unix socket 实现（由 `startIpc` 启动），
但当前 ArkTS 入口没有调用它，发布路径上的 RPC 服务端是 `SocketProxyService`。`ipc.go` 的
`handleRemoteRequest` 只实现方法表的一个子集，其余返回 `不支持的方法: <method>`。若重新启用
Go IPC，必须与本章的分帧、限长、错误码和 `key` 语义保持一致。

## 3. VPN 生命周期

```text
用户点击连接
  -> UI 启动 VpnExtensionAbility
  -> 系统创建 ClashVpnAbility
  -> onCreate: SocketProxyService.startService()，监听 {filesDir}/ClashH.sock
  -> UI 的 ClashClient 连接 LocalSocket
  -> RPC StartClash
  -> startCore:
       initClash(filesDir)
       installSocketProtection(callback)
       系统 createVpnConnection 取得 TUN fd
       protectProcess()（保护扩展进程自身出站流量）
       startListener()
       startTun(tunFd)
       轮询 getTunStartupStatus() 直到 ready（5 秒超时）
  -> 返回 {"status":"ok","running":true}
```

停止时依次执行 `stopLog` → `pauseSocketProtection` → `stopTun` → `stopListener` → 系统
`stopVpn`；扩展销毁时 `SocketProxyService.destroy()` 关闭 socket 并释放连接状态。
