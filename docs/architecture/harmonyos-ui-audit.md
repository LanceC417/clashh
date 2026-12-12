# ClashH HarmonyOS 原生界面与验收

适用于 v0.2.0 界面迭代。目标 SDK 26.0.0，最低兼容 6.1 / API 23。升级目标不等于提高最低版本；API 26 专有材质走 API 和设备能力判断，不支持时仍使用系统控件。

## 页面和浮层覆盖

| 区域 | 实现及检查项 |
| --- | --- |
| 首页、配置、工具 | 一级内容和原生 HDS 胶囊分层：透明宿主铺满视口，避免固定小宿主裁切材质阴影；支持光感时明确选原生最高档，其他设备走系统自适应。系统状态栏与手势区保持透明，正文滚动到系统栏背后；不加固定遮罩或硬截线。首尾留距放入滚动内容，第一项与最后一项静止时避开系统栏、挖孔和胶囊。静止、滚动中和到底都要看。 |
| 配置导入 | 页首仅保留从文件导入和扫一扫两枚有无障碍名称的 ArkUI Navigation 原生菜单项；API 26 支持时由原生标题栏材质绘制，而不是给普通透明图标按钮模拟材质。链接输入常驻，旁边只保留一个导入按钮。 |
| 首页代理分组 | 所有分组（包括 GLOBAL）初次加载默认收起；后台刷新不改变手动展开项。 |
| 配置详情 | 原生 `NavDestination` 返回和标题，右上角采用原生菜单勾选项保存，支持时沿用标题栏沉浸光感，保存中禁用。正文移除大色块保存、重复删除按钮；删除保留在配置列表及其原生二次确认中，无一级胶囊或残留占位。 |
| 首页大节点列表 | 仪表、模式、分组和节点共用一个原生 `List` / `LazyForEach`，不在 `Scroll > Column` 内全量创建节点。折叠不生成成员行；测速更新只通知发生变化的行，避免整张延迟表复制和逐行扫描测速名单。 |
| 六个工具入口 | 连接详情、请求记录、日志、资源、设置、关于，统一原生标题栏及二级路线。诊断页右上角不显示空按钮，资源页标题不加时间，实际操作放在正文。 |
| 预留页面 | 独立代理页和流量页本版不出现在一级导航；如再次开放，仍采用同一原生返回和提示标准。 |
| 轻提示 | 全工程统一 `ClashPopup`。基于当前窗口可用区域给 `UIContext PromptAction` 定位上方 1/3；API 26 支持时用超薄原生材质，不支持时不改变位置。覆盖主页、主页代理、配置、设置、连接、请求、旧代理页。 |
| 应用内模态 | 配置删除、语言、外观、关于用统一居中原生对话框；DNS / 端口编辑继续用系统托管自定义内容，使用完整、清晰的主题底板，避免正文透出后方列表；标题、可滚动正文、取消/保存三段分开，检查浅深色、窄窗和键盘。协议相关的系统权限与文件选择器不接管。 |
| 系统入口 | 已有 Form 桌面卡片和系统管理的后台通知；不把通知算作独立锁屏卡片。没有跨设备接续或需新增快捷方式的本轮场景，暂不强加。 |

## 底部胶囊材质

设备支持沉浸光感时，底部 HDS 胶囊明确请求 `IMMERSIVE / EXQUISITE`（最高档）；不支持或查询失败时由系统自适应，应用不主动指定较低档。现有 ArkUI 光感标题栏、返回、菜单、提示和弹窗统一请求 `ULTRA_THIN`（折射更明显的厚度样式，不是算力档位），保留独立的弹窗遮罩和编辑内容底板。真机浅色、深色及滚动时重点核对折射和矩形采样边界。参见 [HDS 材质说明](https://developer.huawei.com/consumer/cn/doc/harmonyOS-references/ui-design-hdsmaterial/) 和 [ArkUI 光感说明](https://developer.huawei.com/consumer/cn/doc/harmonyOS-guides/arkts-immersive-light-sense-faq/)。

## 一级顶栏与胶囊验收

- 首页品牌行、配置、工具共用固定的原生 Navigation 叠放顶栏。正文可滚过渐变模糊层，不加不透明挡板；配置的原生文件和扫码操作保留。二级页不显示一级胶囊。
- 胶囊采用 HMTrans 的垂直参数：可见高 52vp，距窗口底边对齐的宿主 24vp，透明宿主和遮罩高 88vp。三个短标签用 228vp 紧凑宽度，极窄窗口适当收窄并保留 44vp 目标点击宽。滚动末项额外留 20vp。宿主只扩展底部布局，不改全应用窗口策略；滚动尾距按实际避让差值扣除，安全区只计一次。首页不再显示内核版本占位，在「关于」查版本。首次读取代理分组与手动延迟测试使用不同提示；读取等待结束后保留重试入口，不一直转圈。

## 连接状态与桌面卡片一致性

状态机只把可用证据用于判断，任何「未知/请求中」都不得显示成已连接或已断开：

- 运行期状态来源：系统 VPN 网卡（自有 TUN 地址）为 true 是已连接的强证据；连续两次无法判定（查询失败或 RPC 未回）才进入「状态核对中」，文案统一用「状态核对中」（首页状态行与桌面卡片共用同一语义）；连接按钮在「连接中」和「自动恢复/核对中」都禁用，避免重复触发。
- 桌面卡片由 `CardStateStore` 单独采集系统网卡、会话意图和内核 RPC，首帧在拿到证据前显示「状态核对中」而不是默认断开；查询失败时照常推送 checking，不跳过更新导致卡片停留在旧状态。
- 手动连接：连接开始置 busy，成功或失败后都必须以一次刷新收尾（失败也立刻刷新），不允许停在「连接中/核对中」。
- 超时释放：授权结果可能晚于截止时间。截止后先给系统网卡一个宽限期，网卡已建立则继续完成连接；释放路径与连接互斥，重复释放返回幂等结果，且只在真正 stop 成功后才清预热状态，避免把正在启动的合法扩展拆掉。
- 自动恢复与卡片 busy 不得互相覆盖：恢复流程仅在当前没有手动连接时才清理卡片的临时 busy 标记。

## API 26 观察者与兼容策略

构建目标 SDK 26.0.0、最低兼容 API 23（compileSdk 26 / compatibleSdk 23）。专有能力一律运行时判断（`deviceInfo.sdkApiVersion` + `deviceInfo.apiAvailable`），不支持时降级到系统默认路径，不因缺少符号或授权失败而崩溃：

| 能力 | 首次可用版本 | 落地策略 |
| --- | --- | --- |
| 沉浸材质 / 光感标题栏、弹窗 | API 26 | 已有统一守卫；不支持时用 `root_navigation_tint` 与普通弹窗，位置不变 |
| VPN 授权结果观察者 `createVpnObserver` | API 26.0.0 | `EntryAbility` 内 `supportsApi26()` 判断；低于 26 不注册，降级为无授权回调；`onDestroy` 仅在已注册时注销，重复调用幂等 |
| 长时任务特殊场景 | API 22 | `BackgroundKeeper` 判断低于 22 直接回退 `dataTransfer`；特殊场景探测失败同样回退，不阻塞连接 |
| 长时任务取消回调 `detailedReason` | API 26 可选字段 | 低版本不存在该字段，按可选字段处理，不据此改变取消处置 |

以上为代码内兼容策略与构建目标说明，尚未在 API 26 真机上验证观察者回调时序；发布前需按「发布前核对」补充真机验证记录。

## 小字对比度修正（不改色板）

只替换现有 token（`text_tertiary` → `text_secondary`），不整体改版，布局、间距、圆角与材质不变。按 WCAG 2.1 相对亮度计算（含透明度合成）：

| 场景 | 修正前 | 修正后 |
| --- | --- | --- |
| 浅色页面底上的 9–13fp 小字（首页状态行、代理分组提示、工具/设置分组标题与说明、日志时间与条数、空态） | `text_tertiary` ≈ 2.80:1 | `text_secondary` ≈ 5.58:1 |
| 浅色卡片/容器底上的同类小字（卡片状态行、卡片占位、代理列表延迟占位） | ≈ 2.85:1 | ≈ 5.74:1 |
| 深色页面底上的同类小字 | ≈ 3.60:1 | ≈ 7.28:1 |
| 深色容器底上的同类小字 | ≈ 3.78:1 | ≈ 6.82:1 |

说明：品牌色上的白字（浅色品牌底约 3.69:1、深色品牌底约 2.70:1）属于色板 token 问题，不在本次「只换现有 token」的修复范围，需在色板层面另行评估。

## 发布前核对

- 长数据：保存与真实配置隔离的合成检查，至少覆盖顶部、滚动中、到底、末项点击和返回原列表；不要用短内容证明不存在遮挡。
- 核对浅色、深色、大字、横竖屏、分屏/浮窗、键盘、返回手势。设备材质等级可有不同效果，构建通过不代表真机光感。
- 连接中、核对中、已断开、已连接四种状态在首页与桌面卡片上要一致：查不到系统网卡或内核 RPC 时显示「状态核对中」，不得显示成已连接或已断开；连接/恢复失败后状态必须收尾，不能停在「连接中」。
- API 23（最低兼容）设备上不注册 API 26 观察者：验证不崩溃、材质与弹窗按降级路径显示、后台长时任务回退 `dataTransfer`；释放路径重复调用保持幂等。
- IPv6 未纳入本版本支持矩阵，界面与文案不得宣称「已支持/已验证 IPv6」；准确的限制说明以 [验证状态](../guide/verification-status.md) 为准。
- 物理设备的 VPN 持续连接、按配置累计流量、API 26 观察者回调与材质光感需另验，不能由合成屏幕记录替代。

[华为沉浸光感适配说明](https://developer.huawei.com/consumer/cn/doc/HarmonyOS-Guides/arkts-immersive-light-sense-enable/) · [PromptAction](https://developer.huawei.com/consumer/cn/doc/harmonyOS-references/arkts-apis-uicontext-promptaction/) · [HDS 底部浮栏](https://developer.huawei.com/consumer/cn/doc/HarmonyOS-Guides/ui-design-hds-tabs-bar-floating/)


## 2026-12-12 增量复核：配置详情与大节点列表

基于现有页面覆盖表反查全工程 Navigation / NavDestination、配置操作和首页更新入口，本轮仅调整配置详情动作位置及首页列表渲染，不扩展到其他工具页、VPN 或签名改造。

| 页面或场景 | 代码与原生选型 | 版本和降级 | 验收证据 |
| --- | --- | --- | --- |
| 本地/远程配置详情、保存中 | ConfigurationPage.ProfileDestination：NavDestination.menus + NavigationMenuItem.symbolIcon / isEnabled；取消详情页重复删除 | 菜单图标与禁用 API 12，最低 API 23 可用；材质使用原有 API 26/设备能力守卫，不支持仍显示原生菜单 | 源码构建通过；保存、删除取消和返回交互待真机 |
| 首页大订阅展开/收起与切换 | HomeProxyListDataSource：整个滚动视口使用单个 List/LazyForEach，缓存 3 行，保留原有安全区和胶囊尾距 | V1 懒加载，最低 API 23 可用；不引入要求 V2 的 Repeat.virtualScroll | 5000 个唯一合成节点、两个分组共 10000 行的模型回归通过；模拟器仅检查过 2000 节点展开，不能等同于真机帧率 |
| 测速进行中、结果和节点选择变化 | 每个共享节点的延迟每轮只解析一次；按行差异通知，保留其他键与滚动位置 | 不新增动画或渲染专有 API | 未变化快照通知 0 行；单个结果通知两个分组中的对应 2 行；选择只更新组头和前后 2 个节点；24 项脚本测试通过 |
| 构建 | SDK 26.0.1.130，target 26.0.0，compatible 6.1.0(23)，com.clashh.app 0.2.0(1000009) | 用户工程的版本、签名、权限与数据未变更 | assembleHap 退出码 0；存在既有 API 26/废弃 API/其他页面私有回调初始化告警；新增数据源和菜单未产生 API 兼容告警 |
| 模拟器与真机分账 | 使用独立包名 com.clashh.uiaudit 和合成配置，不使用用户订阅或 VPN 流量 | QA 模拟器 HarmonyOS 7.0.0.107 / API 26 | 用户要求停止本地测试后已关闭本轮启动的 ClashHQA；深浅色、大字体、保存与取消、长列表到底的交互及真机材质/掉帧率仍待真机验收，不宣称全局通过 |

官方与本机 SDK 对照：[LazyForEach 支持的容器](https://developer.huawei.com/consumer/cn/doc/doccenter-capabilities/arkts-rendering-control-lazyforeach/)、[原生标题栏沉浸光感范围](https://developer.huawei.com/consumer/cn/doc/HarmonyOS-Guides/arkts-immersive-light-sense-component-adaptation/)；本机 navigation.d.ts、nav_destination.d.ts、list_item_group.d.ts。回归位置：tools/clash-home-list.test.mjs。

知识回收（已归档可复用结论；以下保留项目内验证记录）：

`2026-12-12｜V1 长列表真实懒加载与差量通知｜API 23–26；本轮仅模拟器 API 26｜Scroll/Column 内全量 ForEach 在展开大分组时创建所有节点，测速名单 includes 和整表替换放大更新成本｜让单个原生 List/LazyForEach 覆盖整个滚动视口，按实际显示差异通知行；V1 不直接套用要求 V2 的 Repeat.virtualScroll｜官方容器约束、本机 SDK、5000 节点差量回归；真机帧率未测｜本节及 tools/clash-home-list.test.mjs`


## 2026-12-12 原生启动页截图停留

沿既有启动入口和卡片入口增量复核，只在 EntryAbility 的新 WindowStage 加载首页完成后保留原生启动页约 1000ms。module.json5 在该 Ability 的 metadata 中启用 `enable.remove.starting.window`，定时调用 `WindowStage.removeStartingWindow()`；原 Logo 与浅深色启动背景资源不变，首页照常在下方加载。普通 onNewWant / 回前台不重播；无窗口卡片 call 不等待定时器。窗口销毁清理定时器并使旧回调失效；加载失败立即尝试移除，API 异常保留系统超时保护。

- API：removeStartingWindow 从 API 14 提供，低于项目最低兼容 API 23，无新增权限；SDK 26.0.1.130 构建退出码 0，现有签名不变。
- 验收分账：本轮按用户要求不启动模拟器或做本地界面测试；生成签名 HAP 并通过 USB 覆盖安装，真实停留时长及截图由真机验收，不以构建通过代替。
- 官方依据：[WindowStage.removeStartingWindow](https://developer.huawei.com/consumer/cn/doc/harmonyos-references/arkts-apis-window-windowstage/)。官方说明 metadata 必须配合启用；若应用 5 秒内不移除，系统自动移除启动页。已同时核对本机 @ohos.window.d.ts。

知识回收（已归档可复用结论；以下保留项目内验证记录）：

`2026-12-12｜原生启动页消失时机｜Stage 模型 API 14+；项目最低 API 23｜默认首帧渲染后启动页立即消失，难以截图｜在 Ability metadata 启用 enable.remove.starting.window，并在首页正常加载后异步调用 WindowStage.removeStartingWindow；销毁清理定时器，系统有 5 秒保护；普通回前台不重播｜官方参考、本机 SDK、HAP 构建；实际时长待真机｜本节与 EntryAbility.ets`
