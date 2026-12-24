// libflclash.so 的 ArkTS 类型声明
// 对应 flclash/main_cgo.go 通过 ohos-napi 直接注册的 NAPI 函数

/** 初始化内核 */
export const initClash: (homeDir: string) => boolean;

/** 启动 TUN 隧道 */
export const startTun: (fd: number) => boolean;

/**
 * 启动/停止 mihomo 监听器。
 * startListener 新内核返回 JSON 状态字符串（{"ok":true/false,"reason":"...","mixedPort":7890}）；
 * 旧预编译内核返回 boolean。调用方两种都要兼容。
 */
export const startListener: () => boolean | string;
export const stopListener: () => void;

/** Register the per-socket protection callback in the VPN extension process. */
export const installSocketProtection: (callback: (id: number, fd: number) => void) => boolean;
export const pauseSocketProtection: (vpnGone: boolean) => void;
export const completeSocketProtection: (id: number, confirmed: boolean) => void;

/** 停止 TUN 隧道 */
export const getTunStartupStatus: () => string;
export const getTunDiagnostics: () => string;
export const stopTun: () => void;

/** 强制回收 Go 侧内存 */
export const forceGc: () => void;

/** 获取 VPN 选项 JSON */
export const getVpnOptions: () => string;

/** 获取 Go 内存占用 JSON */
export const getMemory: () => Promise<string>;
export const getVersion: () => string;

/** 获取内核记录的最近连接请求 */
export const getRequestList: () => string;

/** 清空请求记录 */
export const clearRequestList: () => void;

/** 校验配置，返回结果 JSON */
export const validateConfig: (params: string) => Promise<string>;

/** 更新配置，返回结果 JSON */
export const updateConfig: (params: string) => Promise<string>;

/** 获取代理列表 JSON */
export const getProxies: () => string;

/** 获取实时流量 JSON */
export const getTraffic: () => string;

/** 获取总流量 JSON */
export const getTotalTraffic: () => string;

/** 重置流量统计 */
export const resetTraffic: () => void;

/** 切换代理节点，返回结果 JSON */
export const changeProxy: (params: string) => Promise<string>;

/** 延迟测试，返回结果 JSON */
export const asyncTestDelay: (params: string) => Promise<string>;

/** 获取连接列表 JSON */
export const getConnections: () => string;

/** 关闭全部连接 */
export const closeConnections: () => boolean;

/** 关闭指定连接 */
export const closeConnection: (connectionId: string) => boolean;

/** 获取外部供应商列表 JSON */
export const getExternalProviders: () => string;

/** 更新系统 DNS */
export const updateDns: (dnsList: string) => Promise<void>;

/** 订阅内核日志；消息进入原生有界环形缓冲，由 drainLogs 主动拉取（不再跨线程回调 JS）。 */
export const startLog: () => void;

/** 停止日志订阅并清空原生缓冲 */
export const stopLog: () => void;

/** 同步取走当前缓冲中的日志条目，返回 JSON 数组字符串（元素为内核日志 Message）。 */
export const drainLogs: (maxItems?: number, maxBytes?: number) => string;

/** 通过内核真实的 provider 更新流程刷新订阅资源；Promise 仅在更新成功后完成。 */
export const updateProvider: (name: string) => Promise<void>;

/** 启动 Unix socket IPC 服务 */
export const startIpc: (path: string) => void;
