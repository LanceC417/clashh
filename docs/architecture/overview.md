# ClashH 架构设计

> 适用：feat/desktop-adaptation，鸿蒙电脑开发者预览；下文通用架构与手机 VPN 路径仍保留。

本文描述公开源码构建的架构，内核源码来源及锁定版本见 [kernel/README.md](../../kernel/README.md)。

## 1. 总体架构

ClashH 采用四层架构，交互与封装结构参考 ClashBox 的成熟方案：

```mermaid
flowchart TB
  A["① entry（UI 模块 HAP）<br/>ArkTS + ArkUI，Navigation/Tabs 自适应<br/>HomePage / ConfigurationPage / MorePage"]
  B["② proxy_core（原生核心 HAR）<br/>ClashClient（RPC 客户端）<br/>SocketProxyService（RPC 服务端）<br/>ClashVpnAbility（VPN 抽象）"]
  C["③ libflclash.so（Go 交叉编译产物）<br/>mihomo 内核封装：initClash / startTun / updateConfig ..."]
  D["④ 系统 VPN（VpnExtensionAbility）<br/>vpnExtension.createVpnConnection → 虚拟网卡 fd"]
  A -->|"LocalSocket（Unix Domain Socket，RPC）"| B
  B -->|"NAPI（进程内直调）"| C
  C -->|"TUN fd"| D
```

### 鸿蒙电脑入口与宿主

`EntryAbility` 依据 `deviceInfo.deviceType === '2in1'` 进入 `pages/DesktopShell`，其余设备保持移动端 Index。桌面壳六页均通过同一套真实服务：`DesktopCoreService` 管理连接、配置和状态；`DesktopLocalHost` 在 UI 进程建立 LocalSocket RPC 宿主供本地代理、离线预览/测速，而 TUN 走系统 VPN 扩展。两者通过串行宿主租约安全切换，重启 UI 时先核对实际 VPN 状态再接管已有连接，不重复创建核心。仅启动本地代理不创建虚拟网卡或修改系统全局代理。

- `DesktopConfigDraftStore` 持久化本地新建、原文和规则草稿，独立于运行配置；`ProfileRepository` 管理配置来源、安全副本及删除/更新保护。
- `CoreSession` 通过真实加载构建器提供待应用、差异与最近成功下发检查，不将准备请求称为内核规范化结果。
- 日志由 NAPI 有界缓冲取出，再由 RPC 推送；Provider 更新通过真实内核 API。
- `DesktopTrafficLedger` 在 Ability 启动业务后采样，`DesktopTrafficStore` 用 ArkData relationalStore 事务保存小时/日聚合和配置、真实出口明细；不可靠归因保留未知。
- `DesktopPlatformService` 管理状态栏、快捷键、开机自启能力查询。系统不授权的能力明确提示，物理 PC 验收仍必需。

## 2. 为什么用 NAPI + 进程内内核

HarmonyOS NEXT 沙箱**禁止普通应用 fork/exec 自带 ELF 二进制**，
因此 mihomo 必须以动态库形式嵌入应用进程：

1. 使用 go-ohos（OpenHarmony SIG Go 移植版）交叉编译到鸿蒙（目标按 Linux ABI 运行）；
2. 本轮实际采用并验证的构建配方：`GOOS=linux GOARCH=arm64 CGO_ENABLED=1`、OHOS clang（`--target=aarch64-linux-ohos`
   + sysroot）、`-buildmode=c-shared`、`-tags "ohos with_gvisor"`、`-gcflags="all=-N -l"`；
3. 产出 `libflclash.so`，放入 `proxy_core/libs/arm64-v8a/`；
4. 通过 ohos-napi 由 Go 动态库直接导出 NAPI 给 ArkTS。

构建配方以[构建指南](../build.md)与 `proxy_core/src/flclash/build.sh` 为准。

### NAPI 接口契约

Go 侧通过 `InitializeModule` 向 ArkTS 注册方法。当前与实现对齐的契约点如下（以
`proxy_core/src/main/cpp/types/` 的 `.d.ts` 声明与 Go 实现为准）：

| 方法 | 说明 |
| --- | --- |
| `startListener()` | 启动监听并探测 mixed 端口；新内核返回 JSON 状态，旧预编译内核返回 boolean |
| `stopListener()` | 停止监听（新增） |
| `installSocketProtection(callback)` / `completeSocketProtection(id, confirmed)` | 启用逐连接出站保护并确认结果；失败或超时不继续拨号 |
| `pauseSocketProtection(vpnGone)` | 停止保护回调，确认系统 VPN 已移除后才解开保护门 |
| `startTun(fd)` | 接管系统已创建的 TUN 文件描述符 |
| `getMemory()` | 返回 `Promise<string>`（实现修正，与 `.d.ts` 原有声明一致，不是新增导出） |
| `updateDns(...)` | 保留“显式重载 + 清缓存”语义 |

方法名通过 JS 入口注册，通常不体现为 ELF 动态符号。

## 3. TUN 数据通路

```mermaid
sequenceDiagram
  participant U as 用户
  participant A as ArkTS / VpnControlService
  participant S as ClashVpnAbility
  participant G as libflclash.so（Go）
  U->>A: 点击连接
  A->>S: startVpnExtensionAbility(want)
  S->>S: vpnConnection.create(VpnConfig) → TUN fd
  S->>G: installSocketProtection(callback)
  S->>G: startTun(fd)
  G-->>S: callback(id, fd)（socket protect 时机）
  G->>G: sing_tun.New({FileDescriptor: fd, AutoRoute: false})
  Note over G: 流量经 TUN fd 进入 mihomo 隧道
```

关键点：`AutoRoute: false` —— 路由由鸿蒙系统 VPN 框架管理，
内核只负责收发 TUN fd 上的 IP 包，避免与系统路由冲突。

## 4. RPC 协议

UI 与 VPN 服务通过 LocalSocket 通信，协议见 `RpcProtocol.ets`：

- 请求：`{key, method, params[]}`（NDJSON：UTF-8 JSON + 单个 LF `0x0A` 分帧）
- 响应：`{key, method, result?, error?}`（成功只有 `result`，失败只有 `error`）
- key=0 表示服务端主动推送（日志、事件）

方法枚举（RpcMethod）与 Go 侧 `ClashRpcType` 一一对应。

## 5. 断点系统（屏幕适配）

二维断点（宽度 × 高度）：

| 宽度断点 | 范围 | 典型设备 |
| --- | --- | --- |
| xs | <320vp | 小屏手机 |
| sm | 320~600vp | MatePad mini 竖屏（480vp） |
| md | 600~840vp | 手机横屏 / 小平板 |
| lg | 840~1000vp | 平板竖屏 |
| xl | >=1000vp | MatePad 12.2 横屏（~1100vp） |

- 窄屏（xs/sm）：底部 Tab 栏
- 宽屏（lg/xl）：左侧 Tab 栏
- 内容宽度：窄屏 100%，宽屏限宽居中（720/840vp）

## 6. 文件结构约定

- 单文件不超过 1000 行（gold file 红线）
- 中文注释，中英文双语资源（`zh_CN` / `en_US`）
- 深浅色主题：`base/element/color.json`（浅色）+ `dark/element/color.json`（深色）

## 7. 配置加载与 DNS 策略

配置加载链路（`ClashVpnAbility.loadProfile`）：

```
profiles/{uid}.yaml → parseYaml → sanitizeSubscriptionConfig → 补默认值 → updateConfig(NAPI) → executor.ApplyConfig
```

补默认值的原则：**能影响连通性的字段不能盲信订阅**。

| 字段 | 策略 |
| --- | --- |
| `geox-url` / `geodata-loader` | 一律使用内置 HTTPS 源；`geodata-loader` 缺失时补 `memconservative`，否则 GEOIP/GEOSITE 规则会触发资源下载或加载器为空 |
| `tun` | 每次都完整下发 `enable/stack/dns-hijack/auto-route/auto-detect-interface`，内核会无条件覆盖这几个字段 |
| `dns` | 只有 `enable === true` 且 `nameserver` 非空才算可用，否则整段替换为内置 DNS；`dns.listen` 置空 |
| `sniffer` | 缺失时补默认值 |
| 入站字段 | `allow-lan`、`bind-address`、`lan-*-ips`、`port`/`socks-port`/`redir-port`/`tproxy-port`、`listeners`、`tunnels`、`ss-config`、`vmess-config`、`tuic-server`、`authentication`、`skip-auth-prefixes` 全部清空；`mixed-port` 只接受本机设置值，否则回落 `7890` |

订阅清洗在两层执行：ArkTS 的 `sanitizeSubscriptionConfig`（`utils/ConfigSanitizer.ts`）与 Go 侧 `handleUpdateConfig` 里的 `sanitizeRuntimeRawConfig`。前者给正常加载路径补默认值，后者兜底其他 RPC/NAPI 入口。

DNS 判定为什么这么严：机场订阅常见两种坑，而节点 server 往往全是域名，DNS 一挂就是整页节点超时。

1. `dns.enable: false` —— 内核退回系统解析器，而 VPN 扩展进程里的系统解析不可靠，TUN 又把 53 端口劫持给被禁用的 DNS。
2. `dns.fallback` 指向境外 DoH —— 境外 IP 必然命中 `fallback-filter`，国内直连不可达时解析要等十几秒。

因此内置 DNS 固定使用 fake-ip + 国内 DoH，并显式配置 `proxy-server-nameserver`：节点域名必须走直连 DNS 解析，否则解析请求会绕回隧道自身形成环回。

`dns.listen` 固定置空：TUN 的 53 端口由内核在进程内劫持（`dns-hijack: any:53`），不需要额外监听端口；留空同时避免订阅在本机或 Wi-Fi 上开出一个无鉴权的解析器。

分享链接（`ShareLinkParser`）另有一条独立约束：机场常用「借用域名做 SNI + 自签证书」，链接里的 `allowInsecure=1` 必须落成 `skip-cert-verify: true`，否则内核严格校验证书会让整组节点握手失败。

## 8. 桌面服务卡片（API 26）

卡片引入了第五个进程边界：卡片 UI 运行在系统 FRS 渲染进程，与 App / FormExtensionAbility 内存隔离，
不能 import 应用模块、不能读 AppStorage、不能直接调 `ClashClient`。

```
ClashCard.ets（FRS 进程）
  │ postCardAction(call, method=toggleVpnFromCard)
  ▼
EntryAbility.callee.on（后台拉起，不建窗口）
  │ VpnControlService.toggle ── 与首页按钮共用同一套 start/stop
  ▼
ClashVpnAbility + mihomo
  │ 状态变化
  ▼
CardStateStore.refreshAllCards
  │ getPublishedRunningFormInfos() 动态枚举 formId
  │ updateForm(formId, FormBindingData)
  ▼
ClashCard 的 @LocalStorageProp 更新
```

- **尺寸**：`supportDimensions: ["1*2"]`，默认 `1*2`（1 行 2 列宽条）。官方没有 `"2*1"` 取值，`FormDimension.Dimension_2_1` 自 API 20 废弃。
- **必须是动态卡片**：`isDynamic: true`。静态卡片仅支持 UI/布局与 FormLink 跳转，不支持 `onClick`，点击开关会失效。
- **formId**：`onAddForm` 读 `formInfo.FormParam.IDENTITY_KEY`；`FormExtensionAbility` 10 秒无操作即被回收，所以不持久化 formId 清单，每次动态枚举。
- **状态判定**：以系统 VPN 网卡（`isOwnVpnActive()`）为准，不用内核 `running` 标志。卡片只接收 primitive 数据，文案由卡片侧 `$r` 资源渲染，以适配深浅色与多语言。
- **API 26 新接口**：`vpnExtension.createVpnObserver().onAuthorizationResult()` 监听首次 VPN 授权结果；用户拒绝时撤销连接意图并回刷卡片，避免自动恢复逻辑反复重连。
- **兜底与尺寸变化**：FMS 枚举失败时用 `formProvider.reloadAllForms()`（since 22）触发 `onUpdateForm` 重建；`onSizeChanged` / `onFormLocationChanged`（since 20）响应桌面调整。
- **卡片内容**：仅保留宽条。大字为当前配置名称、小字为当前连接节点名，右侧火箭反映连接状态。连接中由内核查询当前出口，未连接时解析配置 YAML 及已保存选择；递归解析嵌套代理组，无法确认时显示「暂无节点」。无配置时火箭点击进入应用。
- **刷新**：配置切换或回滚结束后及返回桌面时重新读取真实索引，完整回刷同进程串行，读到过时配置则重新收集。
- **桌面卡片材质**：系统侧 `form_config.json` 的 `enableBlurBackground` + `metadata.materialBackground` 对三方应用**不保证生效**；卡片侧只用 `linearGradient` + `border` + 半透明底色做光感，避免退回纯色板。`isEnableMaterial` 由 `onAddForm` / `onUpdateForm` 下发，经 `CardMaterialStore` 落盘跨进程共享。
  - 限制：`enableBlurBackground` 自 API 23 起仅旗舰机型生效；`materialBackground` 出自「仅系统应用」文档；`hdsMaterial` / `uiMaterial.systemMaterial` 是系统应用签名专属。
  - 更正：`backgroundBlurStyle` 自 API 9 起**支持** ArkTS 卡片（早期误判为不支持）。
  - 正解：AGC 申请「背板透明卡片」开放能力 + 手动签名重签 Profile → `transparencyEnabled: true` → 卡片根 `Color.Transparent` + `backgroundBlurStyle(BlurStyle.*)` 模糊壁纸 → 文字色取 `formInfo.FormParam.HOST_BG_INVERSE_COLOR_KEY`。约束：非透明区域 ≥ 10%。
- **点击分区**：内容与火箭为 `Stack` 兄弟节点，内容 `router` 进入应用、火箭 `call` 切 VPN，不让全卡热区覆盖火箭。节点切换和测速在 App 内完成。
- **router 与 singleton**：`launchType: singleton` 下，卡片的 `call` 常把 App 留在后台，再次点 `router` 会走 `EntryAbility.onNewWant` 而非 `onCreate`。两者都要处理；`onNewWant` 置位 `ClashH.openHomeEpoch`，`Index` 用 `@StorageLink + @Watch` 回首页 Tab。

## 9. 配置、订阅与备份的运行边界

- `ProfileRepository` 统一管理本地配置索引与 YAML；前台 `SubscriptionAutoCheck` 只对已启用且到期的 HTTPS 远程订阅检查，不调度后台常驻任务。检查结果和实际更新时间分开。
- `ProfileOperationLease` 将连接启动、配置变更与预览、救援恢复和相关内核操作置于共享互斥边界。内核预热、列表预览和自动检查以被动租约占用；连接请求只在门前等待其交接到手（最长 12 秒，超时撤销等待，不强制释放进行中的写入），手动更新、切换与恢复仍立即互斥。实际启动在租约内核验当前配置并重新加载，自动启动在等待交接后复核连接意图与系统 VPN 状态，冲突时返回忙而不是并行修改。RPC 使用连接代际隔离旧 socket 回调。
- 更新写入保留经回读核验的旧正文，失败时尝试恢复；已提交但旧副本清理失败与未确认的救援状态分开，防止误回滚成功更新。恢复失败仍保留可用副本。
- `BackupService` / `BackupCrypto` 本地导出配置、置顶、选中节点和受支持设置，使用系统 AES-256-GCM 与 PBKDF2-SHA256；解密预览与实际恢复分开，恢复前确认 VPN 离线。合并保留当前配置，替换需要明确确认；不恢复连接意图或流量账本。
- `DiagnosticSnapshot` 生成固定字段的版本、连接状态和汇总计数报告；复制与分享只采用用户预览后的摘要，不导出原始日志/订阅地址。语言偏好使用系统原生偏好与运行时应用级语言更新，本地化名称按语言自称显示。
