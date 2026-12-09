# Live View（锁屏实况窗）调研结论（v0.2.0）

> 范围限定：只核验“当前 HarmonyOS SDK + 本应用 entitlements/权限”是否支持
> 更丰富的交互式锁屏 Live View（VPN 场景）。不编造 API，不放宽权限。

## 1. 结论（先说）

**不支持**。三方应用不能直接创建富交互锁屏 Live View，
本应用 entitlements/权限现状也不满足特殊场景长时任务的授权前置条件。

- 唯一官方支持的三方路径是“系统代建 + 同 ID 更新”（长时任务通知的实况窗替换），
  本应用已在用（见第 4 节），继续保留，不新增入口。
- 锁屏侧只保留现有两项：长时任务实况窗（“ClashH 代理已连接 / 后台运行中”）与
  断线说明通知（“VPN 连接已中断，点此恢复”）。两者文案均不含节点名与目的地。
- 不申请 `ohos.permission.KEEP_BACKGROUND_RUNNING_SYSTEM`（ACL 权限），
  不放宽任何权限；拿不到授权就静默回退 dataTransfer，保活行为不变。
- 不新增“最小状态/详情入口”：官方不支持的效果不做，用现有通知承载即可。

## 2. SDK 证据

本机 SDK：DevEco 自带 openharmony ets，
工程 `build-profile.json5`：`compileSdkVersion / targetSdkVersion / compatibleSdkVersion = 26.0.1`。

### 2.1 三方不能直接创建系统实况窗

文件：`sdk/default/openharmony/ets/api/@ohos.notificationManager.d.ts`

- `NOTIFICATION_CONTENT_SYSTEM_LIVE_VIEW`：
  > "A third-party application cannot directly create a notification of this type.
  > After the system proxy creates a system live view, the third-party application
  > publishes a notification with the same ID to update the specified content."
  即：三方只能在“系统代建之后”，用相同 ID 发布更新。直接创建此路不通。
- `NOTIFICATION_CONTENT_LIVE_VIEW`（Common live view）：
  > "Available only to system applications."
  普通三方应用连通用实况窗也建不了。
- `SlotType.LIVE_VIEW = 4` 存在，但受上述两条内容类型限制约束，
  有渠道、无可直接创建的内容类型。

### 2.2 特殊场景长时任务需要 ACL 权限 + 用户授权

文件：`sdk/default/openharmony/ets/api/@ohos.resourceschedule.backgroundTaskManager.d.ts`

- `MODE_SPECIAL_SCENARIO_PROCESSING` 自 API 22 起支持，必须独立使用、通知不可合并。
- 非 PC/2in1 设备上，该类型长时任务需先申请 ACL 权限
  `ohos.permission.KEEP_BACKGROUND_RUNNING_SYSTEM`（受限权限，
  见 `api/permissions.d.ts`，`@since 20`），再经 `checkSpecialScenarioAuth` 用户授权。
- 无授权时的行为未定义可用退路：只能回退到普通类型（如 dataTransfer）。

## 3. 本应用 entitlements / 权限现状

- 仓库内无 `*.entitlements` 文件（glob 确认），无特殊能力配置。
- `entry/src/main/module.json5`：
  - `backgroundModes`：`["dataTransfer", "specialScenarioProcessing"]`（声明≠授权）。
  - `requestPermissions` 仅 4 项：`INTERNET`、`GET_NETWORK_INFO`、`KEEP_BACKGROUND_RUNNING`、
    `CAMERA`（扫码用）。**没有** `KEEP_BACKGROUND_RUNNING_SYSTEM`。
- 结论：即使代码调用特殊场景接口，也必然走“无授权 → 回退”分支，
  不可能在锁屏上变出新的交互式实况窗。不为此申请 ACL 权限。

## 4. 已有实现（保留，不动行为）

文件：`entry/src/main/ets/service/BackgroundKeeper.ets`

- `trySpecialScenario()`：探测 `isModeSupported()` + `checkSpecialScenarioAuth()`，
  非 GRANTED_ALWAYS/GRANTED_ONCE 即回退 `dataTransfer`（实测拿不到授权）。
- `tryCustomNotice()`：用 `startBackgroundRunning` 返回的 `notificationId`，
  以 `NOTIFICATION_CONTENT_SYSTEM_LIVE_VIEW` + `SlotType.LIVE_VIEW` +
  `downloadTemplate` 做 `updateOnly` 更新——这正是 2.1 节允许的唯一三方路径
  （系统代建 + 同 ID 更新）。失败（常见 202 系统 API 权限校验失败）则保留
  系统默认通知，保活不受影响。
- dataTransfer 类型超过 10 分钟无进度更新会被系统取消长时任务，
  已有 8 分钟定期刷新兜底（`NOTICE_REFRESH_INTERVAL_MS`）。
- `VpnDropNotice`：仅恢复失败时发一条可点通知（点此恢复），成功不打扰；
  文案只说明“后台被系统停止”，不带节点名与目的地。
- 桌面卡片（2*1 / 2*2）由 `CardStateStore` 回刷，载体是桌面（非锁屏），
  不在本结论限制范围内，保持现有行为。

## 5. 精确限制（给后续版本）

1. 不要尝试直接发布 `NOTIFICATION_CONTENT_SYSTEM_LIVE_VIEW` 新通知：
   三方直建必失败，只有用长时任务返回的 `notificationId` 做更新才合法。
2. 不要引入 `NOTIFICATION_CONTENT_LIVE_VIEW`：仅系统应用可用。
3. 不要为实况窗申请 `KEEP_BACKGROUND_RUNNING_SYSTEM`：ACL 受限权限，
   三方产品形态下获批路径不明确；且现有回退已保证保活不断。
4. 锁屏可见文案（实况窗标题/副标题、断线通知）永久禁止出现节点名、订阅 host、
   IP、规则匹配值：诊断信息以脱敏聚合形式只进应用内“连接详情·网络诊断”。
5. 若将来 SDK 放开三方创建入口，需同时满足才可做最小状态/详情入口：
   d.ts 明确标注三方可创建 + 无需 ACL + 文案过审（仍不泄露目的地）。
   在此之前，本节即最终结论。
