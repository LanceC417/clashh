// RPC 协议：UI 模块 <-> VpnAbility（LocalSocket）<-> Go 内核（Unix Socket）
//
// 两条链路：
//   UI (entry)  --LocalSocket-->  VpnAbility (proxy_core)  --LocalSocket-->  Go flclash
//   客户端（ClashClient）                服务端（SocketProxyService）        内核
//
// 分帧（ArkTS 双端与 Go ipc.go 一致）：NDJSON。
//   帧 = UTF-8 编码的 JSON 文本 + 单个 LF（0x0A），例如：
//     {"key":1,"method":5,"params":["香港 01"]}\n
//   * 不用 "EOF" 文本分隔：payload 里出现 EOF 会截断/误解一帧；
//   * JSON.stringify 会把字符串内换行转义，正常帧内不会出现裸 0x0A；
//   * 单帧上限 1 MiB、单连接未分帧缓冲上限 2 MiB，超限断开连接；
//   * 同一连接可并发多请求，响应按 key 匹配、允许乱序；key=0 为服务端推送。
// 编解码实现见 RpcFraming.ets（encodeFrame / RpcFrameDecoder）。

/** RPC 方法枚举（与 Go 侧 ClashRpcType 一致） */
export enum RpcMethod {
  /** 查询实时流量 */
  QueryTrafficNow = 0,
  /** 查询隧道状态 */
  QueryTunnelState = 1,
  /** 查询总流量 */
  QueryTrafficTotal = 2,
  /** 查询代理组 */
  QueryProxyGroup = 3,
  /** 查询节点供应商 */
  QueryProviders = 4,
  /** 切换代理节点 */
  ChangeProxy = 5,
  /** 健康检查（单节点） */
  HealthCheck = 6,
  /** 更新供应商 */
  UpdateProvider = 7,
  /** 上传供应商 */
  UploadProvider = 8,
  /** 查询连接 */
  QueryConnections = 9,
  /** 关闭连接 */
  CloseConnection = 10,
  /** 清空连接 */
  ClearConnections = 11,
  /** 加载配置 */
  Load = 12,
  /** 启动内核 */
  StartClash = 13,
  /** 停止内核 */
  StopClash = 14,
  /** 校验配置 */
  ValidConfig = 15,
  /** 重置 */
  Reset = 16,
  /** 查询国家代码 */
  GetCountryCode = 17,
  /** 更新 Geo 数据 */
  UpdateGeoData = 18,
  /** 注册消息回调 */
  RegisterOnMessage = 19,
  /** 查询请求列表 */
  GetRequestList = 20,
  /** 清空请求列表 */
  ClearRequestList = 21,
  /** 设置日志监听 */
  SetLogObserver = 22,
  /** 停止日志监听 */
  StopLogObserver = 23,
  /** 查询 VPN 选项 */
  VpnOptions = 24,
  /** 设置状态 */
  SetOptionState = 25,
  /** 查询 VPN 运行时间 */
  GetVpnRunTime = 26,
  /** VPN 配置初始化完成 */
  VpnConfigInited = 27,
  /** 设置网络接口 */
  SetNetInterfaces = 28,
  /** 下载配置 */
  DownloadConfig = 29,
  /** 设置系统 DNS */
  SetSystemDns = 30,
  /** 全部健康检查 */
  HealthCheckAll = 31,
  /** 批量健康检查 */
  HealthCheckBatch = 32,
  /** 查询版本 */
  GetVersion = 33,
  /** 查询内存 */
  GetMemory = 34,
  /** 电脑端：启动本机回环 HTTP/SOCKS 入口并做协议握手自检，不创建虚拟网卡（由桌面宿主分发） */
  StartLocalProxy = 35,
  /** 电脑端：仅停止本机代理监听器，不销毁内核进程 */
  StopLocalProxy = 36,
  /** 只构造最终下发请求，不加载、不启用连接；电脑端配置预览。 */
  PreviewProfile = 37,
  /** 最近一次成功加载的请求快照，不代表 Go 内核内部规范化后的配置。 */
  QueryAppliedProfile = 38
}

/** RPC 请求 */
export interface RpcRequest {
  /** 请求序列号（用于匹配响应） */
  key: number;
  /** 方法 */
  method: RpcMethod;
  /** 参数 */
  params: (string | number | boolean)[];
}

/** RPC 响应 */
export interface RpcResult {
  /** 请求序列号 */
  key: number;
  /** 方法 */
  method: RpcMethod;
  /** 结果（JSON 字符串） */
  result?: string;
  /** 错误信息 */
  error?: string;
}

// 说明：旧版的 RPC_EOF = 'EOF' 文本分隔符已移除（payload 里出现 EOF 会截断/误解帧），
// 统一改用 RpcFraming.ets 的 NDJSON 帧（UTF-8 JSON + 单个 LF）。不要再新增任何文本分隔符。
