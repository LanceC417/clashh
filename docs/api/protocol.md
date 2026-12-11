# ClashH API 文档

## 1. NAPI 接口（libflclash.so）

Go 内核经 NAPI 暴露给 ArkTS 的接口（`proxy_core/src/main/cpp/types/libflclash/Index.d.ts`）：

| 函数 | 参数 | 返回 | 说明 |
| --- | --- | --- | --- |
| `initClash` | homeDir, version | number | 初始化内核（0 成功） |
| `startTun` | fd | number | 启动 TUN 隧道 |
| `stopTun` | - | void | 停止 TUN |
| `forceGc` | - | void | 强制 GC |
| `getVpnOptions` | - | string | VPN 配置 JSON |
| `validateConfig` | params | string | 校验配置 |
| `updateConfig` | params | string | 更新配置 |
| `getProxies` | - | string | 代理列表 JSON |
| `getTraffic` | - | string | 实时流量 JSON |
| `getTotalTraffic` | - | string | 总流量 JSON |
| `resetTraffic` | - | void | 重置流量 |
| `changeProxy` | params | string | 切换节点 |
| `asyncTestDelay` | params | string | 延迟测试 |
| `getConnections` | - | string | 连接列表 JSON |
| `closeConnections` | - | void | 关闭全部连接 |
| `closeConnection` | id | void | 关闭指定连接 |
| `getExternalProviders` | - | string | 供应商列表 |
| `startLog` | callback | void | 注册日志回调 |
| `stopLog` | - | void | 停止日志 |
| `startIpc` | path | void | 启动 IPC 服务 |

## 2. RPC 协议（UI <-> VPN 服务）

传输：LocalSocket（Unix domain socket），路径：`{filesDir}/ClashH.sock`。
分帧：**NDJSON**——UTF-8 编码的 JSON 文本 + 单个 LF（`0x0A`）。ArkTS 双端与 Go 侧
`proxy_core/src/flclash/ipc.go` 必须使用同一契约。

### 2.1 帧格式

```text
{"key":1,"method":5,"params":["Group1","Node1"]}\n
```

- 编码：`RpcFraming.encodeFrame(obj)`，等价于 `JSON.stringify(obj) + '\n'` 的 UTF-8 字节。
- 解码：按**字节**累积，遇到 `0x0A` 才把该帧整段做 UTF-8 解码，再 `JSON.parse`。
  - 半包：一个 LocalSocket message 可能只含一帧的一部分，剩余字节留在该连接缓冲；
  - 粘包：一个 message 可能含多帧，全部依次解出；
  - 多字节字符：切帧只看 `0x0A`，中文/emoji 被拆到两个 message 也不会乱码
    （UTF-8 续字节范围为 0x80–0xBF，不可能出现 0x0A）；
  - 空帧（连续分隔符）忽略。
- 为什么不用裸 `EOF`：`EOF` 是普通文本，`params`/`result` 里出现 "EOF" 会把一帧截断或误解；
  JSON 字符串里的换行会被 `JSON.stringify` 转义成 `\n` 两个字符，正常帧内不会出现裸 `0x0A`。
- **旧协议已废弃**：`RPC_EOF = 'EOF'` 已从 `RpcProtocol.ets` 移除，两端不得再发送或按
  `EOF` 文本分隔解析。帧实现见 `proxy_core/src/main/ets/core/RpcFraming.ets`。

### 2.2 限长、并发与错误关闭策略（两端一致）

| 限制 | 值 | 超限行为 |
| --- | --- | --- |
| 单帧上限 | 1 MiB = 1,048,576 字节 | 协议错误：断开该连接，记录错误码/字节数（不记录载荷） |
| 单连接未分帧缓冲上限 | 2 MiB = 2,097,152 字节 | 同上，防止对端不发分隔符时无限缓冲 |
| 客户端并发挂起请求 | 256 | 新请求立即 reject，不注册等待 |
| 服务端单连接并发帧 | 64 | 该帧回 `{"key":<key>,"method":<method>,"error":"服务端繁忙，请稍后重试"}`，连接保留 |

- 分帧超限后**无法安全重新同步**（后续 `0x0A` 可能只是超长 payload 的一部分），
  两端都必须断开连接、清空半包、让该连接挂起请求失败。
- 连接关闭、重连、`disconnect()` 时清空连接缓冲：旧连接的半包不能拼进新连接。
- 帧边界完好但内容非法（非法 JSON / 缺少 `key` / `method` 非整数）：
  - 客户端：丢弃该帧，不打印载荷；
  - 服务端：回 `{"key":0,"method":1,"error":"RPC 请求格式错误"}`（method 固定为
    QueryTunnelState），连接保留。
- 日志脱敏：分帧错误只记录错误码与字节数；解析失败只记录帧长度；任何日志不得打印
  凭据或完整响应/请求载荷。
- 发送方向同样受限：客户端请求帧、服务端响应帧超过 1 MiB 都拒绝发送
  （服务端改为回错误帧），避免对端按协议错误断开。

### 2.3 并发与响应匹配

- 同一连接可连续发送多个请求（pipelining）；服务端并发处理，响应**可以乱序**返回。
- 响应用 `key` 匹配请求：客户端递增生成 `key`（> 0）并登记挂起请求，收到响应按 `key`
  完成/失败；超时或断连后到达的响应直接忽略。
- `key = 0` 是服务端主动推送（如 `SetLogObserver` 日志流），客户端分发给 `onMessage`
  回调，不匹配挂起请求。
- 每条连接独立缓冲，服务端在连接关闭时释放该连接的 framing 状态，避免半包随
  `clientId` 复用串帧。

### 2.4 Go 侧对齐要求（`proxy_core/src/flclash/ipc.go`）

- 读：按累积字节找第一个 `\n`；单帧 > 1 MiB 或缓冲 > 2 MiB 时记录并关闭连接；
  不要用 `conn.Read` 的单次返回值直接 `json.Unmarshal`（一次 Read 可能是半包或多帧）。
- 写：每帧 JSON 后追加单个 `\n`（`json.NewEncoder(conn).Encode(v)` 自带换行），
  不要再用 `append(res, []byte("EOF")...)`。
- 并发：同一连接的多请求可并发处理、乱序写回，用 `key` 匹配；写操作需串行化
  （单连接加写锁），避免多帧字节交错。

### 2.5 请求

```json
{ "key": 1, "method": 5, "params": ["Group1", "Node1"] }
```

### 2.6 响应

```json
{ "key": 1, "method": 5, "result": "{\"status\":\"ok\"}", "error": "" }
```

### 方法枚举（RpcMethod / ClashRpcType）

| 值 | 方法 | 参数 | 说明 |
| --- | --- | --- | --- |
| 0 | QueryTrafficNow | - | 实时流量 |
| 1 | QueryTunnelState | - | 隧道状态 |
| 2 | QueryTrafficTotal | - | 总流量 |
| 3 | QueryProxyGroup | - | 代理列表 |
| 4 | QueryProviders | - | 供应商 |
| 5 | ChangeProxy | [group, proxy] | 切换节点 |
| 6 | HealthCheck | [name] | 单节点测速 |
| 7 | UpdateProvider | [name] | 更新供应商 |
| 8 | UploadProvider | [name, data] | 上传供应商 |
| 9 | QueryConnections | - | 连接列表 |
| 10 | CloseConnection | [id] | 关闭连接 |
| 11 | ClearConnections | - | 清空连接 |
| 12 | Load | [profileId] | 加载配置 |
| 13 | StartClash | - | 启动内核 |
| 14 | StopClash | - | 停止内核 |
| 15 | ValidConfig | [yaml] | 校验配置 |
| 16 | Reset | - | 重置 |
| 17 | GetCountryCode | [ip] | 国家代码 |
| 18 | UpdateGeoData | [type, name] | 更新 Geo |
| 19 | RegisterOnMessage | - | 消息订阅 |
| 20 | GetRequestList | - | 请求记录 |
| 21 | ClearRequestList | - | 清空记录 |
| 22 | SetLogObserver | - | 日志订阅 |
| 23 | StopLogObserver | - | 停止日志 |
| 24 | VpnOptions | - | VPN 选项 |
| 25 | SetOptionState | [json] | 设置状态 |
| 26 | GetVpnRunTime | - | VPN 运行时间 |
| 27 | VpnConfigInited | - | VPN 就绪 |
| 28 | SetNetInterfaces | [json] | 网络接口 |
| 29 | DownloadConfig | [url, ua] | 下载配置 |
| 30 | SetSystemDns | [dns] | 系统 DNS |
| 31 | HealthCheckAll | - | 全部测速 |
| 32 | HealthCheckBatch | [names] | 批量测速 |
| 33 | GetVersion | - | 内核版本 |
| 34 | GetMemory | - | 内存占用 |

## 3. 数据模型

详见 `docs/api/types.md`（完整 TS 模型定义）。

## 4. VPN 生命周期

```
用户点击连接
  -> HomePage.startVpn()
  -> vpnExtension.startVpnExtensionAbility(want)
  -> 系统拉起 ClashVpnAbility
  -> onCreate: 启动 SocketProxyService（RPC 服务端）
  -> UI 的 ClashClient 连接 LocalSocket
  -> 用户授权后 createVpnConnection -> TUN fd
  -> startTun(fd) -> sing_tun 接管流量
```
