<p align="center">
  <img src="AppScope/resources/base/media/clashh_icon.png" width="128" alt="ClashH">
</p>

<h1 align="center">ClashH</h1>

<p align="center"><strong>鸿蒙原生 · 简洁易用 · 开源自由</strong></p>

<p align="center">
  基于 mihomo 的 HarmonyOS 原生网络代理客户端 · 手机 / 平板 / 鸿蒙电脑适配。
</p>

<p align="center">
  <img src="https://img.shields.io/badge/HarmonyOS-6.1%2B-2673FA" alt="HarmonyOS 6.1+">
  <img src="https://img.shields.io/badge/HarmonyOS%207-PC%20Preview-2673FA" alt="HarmonyOS 7 PC Preview">
  <img src="https://img.shields.io/badge/ArkTS-ArkUI-2673FA" alt="ArkTS / ArkUI">
  <img src="https://img.shields.io/badge/mihomo-源码构建-blue" alt="mihomo 源码构建">
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-GPL--3.0-blue" alt="GPL-3.0"></a>
  <a href="https://github.com/LanceC417/clashh"><img src="https://img.shields.io/github/stars/LanceC417/clashh" alt="GitHub Stars"></a>
</p>

<p align="center">
  <a href="#界面预览">界面预览</a> ·
  <a href="#手机与平板端">手机与平板</a> ·
  <a href="#鸿蒙电脑端">鸿蒙电脑</a> ·
  <a href="docs/guide/user-guide.md">电脑使用指南</a> ·
  <a href="docs/build.md">安装与构建</a> ·
  <a href="docs/release-notes/">更新记录</a> ·
  <a href="https://github.com/LanceC417/clashh/releases/tag/v0.2.1">预览下载（开发者）</a> ·
  <a href="https://github.com/LanceC417/clashh/issues">反馈建议</a>
</p>

## 关于 ClashH

ClashH 是一款独立开发和维护的 HarmonyOS 原生网络代理应用，基于 **mihomo 内核**，旨在让鸿蒙设备上的网络代理更加简单、易用，同时保留进阶用户所需的配置灵活性。

应用与内核封装源码开放，内核版本、适配补丁和构建流程均可查阅，支持开发者自行编译。ClashH 将安全、可靠与数据自主掌握作为设计原则，注重原生体验和长期维护，持续适配鸿蒙的新特性，为日常使用提供简洁而完整的体验。

## 版本与平台

| 平台 | 分支 | 当前版本 | 状态 |
| --- | --- | --- | --- |
| 手机 / 平板 | [main](https://github.com/LanceC417/clashh/tree/main) | v0.3.1 / Build 1000014 | 主线补丁版本；开发者构建需自行签名 |
| 鸿蒙电脑 / 2in1 | [feat/desktop-adaptation](https://github.com/LanceC417/clashh/tree/feat/desktop-adaptation)（当前分支） | v0.2.1 / Build 1000013 | API 26 开发者预览；已实现桌面功能并通过模拟器部分验收，物理电脑待测试 |

本分支保留手机和平板兼容，并为 2in1 设备增加独立的电脑工作区；按设备类型选择界面。两端共享 mihomo 内核、配置仓库和网络服务基础。桌面版本不是主线 v0.3.1，也不是历史 v0.2.0 Git 标签；待社区真机验收通过后才合并主线。[桌面预发布 v0.2.1](https://github.com/LanceC417/clashh/releases/tag/v0.2.1) 提供未签名开发者构建与源码；需自行签名，非正式市场 PC 安装包。

## 界面预览

<table>
  <thead>
    <tr>
      <th width="50%">手机 / 平板 · 原生移动界面</th>
      <th width="50%">鸿蒙电脑 · 窗口化工作区</th>
    </tr>
  </thead>
  <tbody>
    <tr>
      <td align="center" valign="middle">
        <a href="docs/screenshots/01-home.png"><img src="https://raw.githubusercontent.com/LanceC417/clashh/1f99237a2eac6c3501b12717d99048a65fabb426/docs/screenshots/01-home.png" width="45%" alt="手机版首页：连接、流量、分流与节点"></a>
        <img src="docs/screenshots/03-config.png" width="45%" alt="手机版配置：导入与切换">
      </td>
      <td align="center" valign="middle">
        <img src="docs/screenshots/desktop/01-overview.jpeg" width="98%" alt="电脑概览：TUN、本地代理、实时流量、当前配置和网络状态">
      </td>
    </tr>
    <tr>
      <td align="center"><a href="#手机与平板端">移动端功能与更多截图</a></td>
      <td align="center"><a href="#鸿蒙电脑端">电脑端功能与更多截图</a></td>
    </tr>
  </tbody>
</table>

<sub>移动端为已脱敏的历史界面预览；电脑端为 HarmonyOS 7 / API 26 MateBook Pro 模拟器当前版本的实际普通窗口截图，概览显示本地代理已连接状态，其他页面为断开状态。非 HTML 设计稿，非电脑真机截图。若图片暂未加载，可直接查看 <a href="docs/screenshots/">移动端原图</a> 或 <a href="docs/screenshots/desktop/">电脑端原图</a>。</sub>

## 鸿蒙电脑端

面向 HarmonyOS 7（API 26）ARM64 电脑 / 2in1，从交互结构、排布、连接生命周期、内核资源和本机流量统计独立适配，而不是将手机布局直接放大。

- **原生桌面工作区**：概览、代理、配置、监控、流量、设置六个固定导航模块，适应普通窗口、最大化和窄窗；支持系统主题、深浅色、中英文、90% / 100% / 110% / 125% 字号。字号与窗口大小分别管理。
- **桌面连接状态**：左侧导航底部常驻状态灯，由真实核心快照更新；未连接或异常为红色，已连接为绿色，检查、连接和断开过程中为琥珀色，并提供文本状态提示。无互动、无装饰性动画。
- **原生交互**：数据表格、搜索与筛选、按需展开、鼠标悬浮提示、原生设置弹窗和快捷键；功能与说明就近展示，不需要滚到页面底部寻找编辑入口。

### 更多电脑界面

<p align="center">
  <img src="docs/screenshots/desktop/02-proxy.jpeg" width="48%" alt="代理：代理组、节点、测速与资源">
  <img src="docs/screenshots/desktop/03-config.jpeg" width="48%" alt="配置：本地 YAML、订阅、规则覆写与生效预览">
</p>
<p align="center">
  <img src="docs/screenshots/desktop/04-monitor.jpeg" width="48%" alt="监控：连接、日志、诊断、网站测试">
  <img src="docs/screenshots/desktop/05-traffic.jpeg" width="48%" alt="流量：历史统计与归因">
</p>
<p align="center">
  <img src="docs/screenshots/desktop/06-settings.jpeg" width="72%" alt="设置：外观、网络与内核、电脑端增强、备份与本地数据">
</p>

### 1. 概览：连接、配置、实时流量、网络状态

- **两种接入形态**：虚拟网卡 TUN 通过系统 VPN 扩展接管流量，需用户授权；本地代理仅在 127.0.0.1 提供 HTTP / SOCKS5 混合端口，不创建 TUN、不修改全局系统代理，需要其他应用主动设置代理。两种形态通过统一生命周期管理，避免重复绑定端口或创建内核。
- **连接管理**：明确区分未配置、未连接、检查中、连接中、已连接、断开中及异常；停止连接等候实际核心与系统结果，不提前显示成功。
- **当前配置与分流**：从概览进入配置管理；规则、全局、直连模式与接入方式分别选择。内核确认后显示真实选中策略，而不是界面猜测。
- **实时网络数据**：实时上传/下载、最近 36 次采样趋势、本次接管流量、活动连接数。
- **实际出口与 IP 检测**：选中策略、实际连接链的出口和检测站看到的 IP 是三个不同信息。没有活跃连接证据时说明未知；多出口明确汇总。IP 检测默认手动请求 ipwho.is，自动检测需显式开启，失败不会静默改用备用服务。

### 2. 代理：分组、节点、延迟测试与资源

- **代理组和节点**：读取真实内核分组及其当前策略；区分手动选择与自动策略；支持展开/收起、节点搜索、按名称/延迟排序、可用/超时筛选。
- **分组和节点切换**：规则、全局、直连与代理组选择相互区分，严格依据内核回执确认成功；不允许用户手动切换的策略由内核管理。只有节点、没有规则代理组时，可从概览点「选择全局出口」，在「代理」页的 `GLOBAL` 组选好节点，再点「全局」。
- **节点延迟测试**：单节点与整组测试使用 HTTPS 应用层探测而不是 ICMP Ping。滚动队列独立测试、逐节点显示，不等待最慢节点；失败分类和真实超时区分。被主动拒绝的策略不测试，切换配置或取消后旧结果不覆盖新列表。未连接也可按需启动预览内核，不建立 VPN。
- **实际出口**：只汇总活动连接的叶子出口；不会把 GLOBAL 或选中节点直接当作实际流量出口。
- **Provider 资源管理**：查看内核报告的提供者类型、节点计数和可用的更新时间/流量等元数据；可更新的资源调用真实内核更新接口，其他兼容项明确说明不可更新。

### 3. 配置：订阅、本地 YAML、独立覆写与生效预览

- **多种导入方式**：HTTP(S) 订阅、系统文件选择器、手动新建本地 YAML、单条或多行分享链接。支持统一的协议解析与校验，明文 HTTP 进入显式确认；本地分享链接无需下载订阅。
- **配置列表与元数据**：查看当前配置、名称、备注、来源、更新时间、订阅套餐信息；修改远程地址只保存元数据，不偷偷发起更新。置顶不改变当前配置选择。
- **订阅更新与自动检查**：手动更新、可选的 HTTPS 前台自动检查，默认关闭；区分最近检查与实际更新时间。下载失败或新配置不能应用时保留或恢复原配置，无法确认时保留救援副本。
- **本地 YAML 编辑与持久草稿**：本地原文可原地编辑、另存与校验；新建、本地原文和独立规则草稿保存于应用私有目录，可在重启后恢复，不在保存草稿时自动改变内核运行状态。
- **独立规则覆写**：常用规则类型可结构化编辑，高级规则可全文编辑；自定义规则与原始订阅分离，更新订阅不应覆盖用户覆写。日志级别、统一延迟等经验证的安全参数可按配置单独覆写。
- **生效预览与差异**：原始配置默认脱敏；待应用配置复用真实加载构建器，显示运行参数和安全约束的作用，支持与来源的顶层字段差异以及最近成功下发请求。后者不是内核内部归一化结果或当前执行证明。
- **配置保护**：写入、切换、删除、恢复操作使用租约协调；删除需确认，离线可删除当前/最后一项；有待处理救援副本时保护该条目，避免丢掉可恢复配置。

### 4. 监控：连接、日志、诊断、网站测试

- **活动连接**：按目标或规则搜索、查看本次会话连接的下载/上传、匹配规则、代理链；可关闭单条或全部活动连接，关闭连接并非断开 VPN。会话运行时可手动刷新空列表。读取失败时会标出可能过期的记录。
- **实时日志**：从原生内核有界缓冲拉取日志，支持级别筛选、默认脱敏、自动合批和 1 / 2 / 5 / 10 / 30 秒刷新、暂停、手动刷新与清空页面。清空不等于删除系统日志。
- **运行诊断**：按真实状态检查接入方式、核心、端口、代理模式、活动连接等；白名单摘要在本地生成，经用户预览后才复制/分享，不默认包含配置名、节点名、目标地址、原始错误、原始日志和凭据。
- **按需网站测试**：34 个分类的公开官网入口，支持选定目标测试；发出真实 HTTPS GET，不跟随重定向、不发送用户账号、令牌或 Cookie、不自动更改策略。显示 HTTP 响应与延迟及失败类别，系统提供的 DNS/TCP/TLS/HTTP 时间点可分段展示，无法细分的项目不编造结果。只验证被测入口，不代表登录后的业务功能。

### 5. 流量：本机历史账本与数据归因

- **独立长期统计**：自应用开始接管并获得可靠基线时起，聚合真实上传/下载字节，退出后保留历史；不是设备全局流量、跨端用量或订阅方套餐账单。仅最近七天审计样本按保留策略维护，历史聚合不按月删除。
- **趋势与时间范围**：今天、7 天、30 天、全部、自定义日期；按小时/日看累计下载、上传、合计及折线趋势。无记录范围展示空状态，而非模拟数据。
- **按配置/节点归因**：依稳定的配置 ID 和真实活动连接出口统计，支持从配置明细查询对应节点；删除配置后仍保留历史。短连接仅在有可靠时间与计数证据时归因，剩余字节保留未归因。
- **应用维度**：提供应用归因入口与明确限制；普通应用无法保证获得可靠的 UID→应用映射，不假造应用名，也不把所有字节算作当前节点。
- **导入、导出、清理**：使用本地 JSON 导入/导出账本；导入先校验后事务替换。支持清理指定日期或全部历史，均需显式确认，不调整核心累计或移动端月度账本。

### 6. 设置：外观、网络与内核、电脑端增强、备份数据

- **外观**：系统/浅色/深色，中英文，独立字号及恢复默认；桌面外观偏好即时生效并保存在本机，不随窗口缩放自动改变字号。
- **网络与内核**：代理模式、混合端口（默认 7890，有效范围 1024–65535）、DNS、国内直连、TUN MTU（1280–1500；修改前需断开 TUN）、按需 IP 检测开关。根据当前连接方式与核心结果确认是否已应用，不将单纯保存偏好当成正在运行。TUN 当前仅开放 IPv4，IPv6 与局域网共享未开放。
- **电脑端增强**：在系统能力及授权允许时注册状态栏、快捷键（Ctrl+Shift+H 显示窗口，Ctrl+Shift+1～6 切页）；显示真实注册、冲突和失败状态。开机自启只查询状态及打开系统设置，不承诺应用可直接控制。
- **密码加密备份**：本机导出 .chbk 文件，包含配置、受支持的通用网络设置和可选桌面 MTU。输入原密码后先解密预览，再合并或替换；需断开本地代理和 VPN，恢复不自动连接。桌面独立外观偏好与流量账本不在此备份恢复范围。
- **数据管理**：查看应用文件/缓存目录真实占用、配置数量；清理缓存、重置桌面偏好和逐项删除配置分别确认与处理，不提供一键清空全部配置，不把未知大小显示为零。
- **关于与隐私**：版本、内核、源码和开源信息；可从设置页离线查看完整隐私政策。

### 电脑平台能力与测试边界

本地代理已完成 PC 模拟器真实 HTTP/SOCKS5 握手及请求验证；桌面窗口化 UI、Provider 更新、日志、账本持久化、快捷键和状态栏注册/注销已在模拟器验证部分场景。系统级 TUN 授权、真实路由、休眠唤醒、网络切换、物理设备状态栏/快捷键及文件授权仍须真机逐项验收；普通应用无法设置系统全局代理或保证第三方应用准确归因。尚未开放的能力不以模拟实现代替。更多说明见 [电脑使用指南与真机测试清单](docs/guide/user-guide.md#真机验收清单)。

## 手机与平板端

HarmonyOS 6.1（API 23）及以上的 ARM64 设备，目标 SDK 26。以主线 [手机／平板使用指南](https://github.com/LanceC417/clashh/blob/main/docs/guide/user-guide.md) 和 [v0.3.1 更新说明](https://github.com/LanceC417/clashh/blob/main/docs/release-notes/v0.3.1.md) 为准。

### 更多手机界面

<details>
<summary>工具、配置详情、配置左滑操作和启动页</summary>

<p align="center">
  <img src="docs/screenshots/04-tools.png" width="45%" alt="工具：连接诊断、资源与设置">
  <img src="docs/screenshots/05-config-detail.png" width="45%" alt="配置详情：名称、备注与保存">
</p>
<p align="center">
  <img src="docs/screenshots/07-config-swipe.png" width="45%" alt="配置左滑：编辑、更新、删除">
  <img src="docs/screenshots/06-startup.png" width="45%" alt="ClashH 启动画面">
</p>

</details>

### 手机与平板功能

#### 原生体验，轻松上手

- **HarmonyOS 原生设计**：原生导航、沉浸光感、系统材质的悬浮胶囊与弹窗，支持深浅色和中英文切换，并随窗口尺寸调整布局。
- **一站式首页**：连接与断开、规则／全局／直连模式切换、代理组与节点选择集中呈现，常用操作触手可及。只有节点、没有规则代理组时，可在首页展开 `GLOBAL` 选好节点，再点「全局」。
- **灵活测速**：支持单节点测速和整组延迟测试，清晰区分加载、测速中、超时与历史结果。
- **桌面服务卡片**：提供 2×1 宽条卡片，显示当前配置、节点及连接状态，并支持快捷连接和断开，具体效果取决于设备与系统能力。

#### 配置、订阅与流量管理

- **多种导入方式**：支持 HTTP(S) 订阅、可识别的节点分享链接、本地 Clash/mihomo YAML 文件，以及相机和相册二维码导入。
- **多配置管理**：点击卡片切换配置，左滑编辑／更新／删除，右滑置顶／取消置顶。各配置独立保存，排序不影响当前选择。
- **自动检查与订阅更新**：每份 HTTPS 订阅可独立开启前台自动检查，分别记录最近检查时间与配置更新时间，清楚呈现更新状态。
- **配置保护与恢复**：订阅更新前保留可恢复副本，出现异常时尝试回退；无法确认恢复成功时保留救援入口，避免再次更新覆盖可用配置。
- **独立流量统计**：区分实时上下行、本次连接累计、每份配置的本机月度用量，以及订阅方提供的套餐余额和到期信息。
- **进阶网络设置**：支持 DNS、混合代理端口及规则模式下的国内直连设置。

#### 数据保护与诊断

- **本地加密备份**：无需注册账号，使用密码加密导出配置、节点选择、置顶顺序和受支持的设置，自主选择文件保存位置。
- **可控的数据恢复**：先解密预览，再选择合并或替换。恢复在 VPN 断开时进行，不会自行发起连接。
- **连接详情与请求记录**：查看活跃连接、代理链、匹配规则及流量，支持关闭单条或全部活跃连接。内核已连接时，空列表也可以点「刷新」。
- **日志与诊断**：提供分级日志、运行检查与 Geo 资源状态。诊断报告可预览、复制和分享，摘要不包含原始日志、订阅地址、节点或目标地址。

详细功能、操作步骤及使用范围见 [手机／平板使用指南](https://github.com/LanceC417/clashh/blob/main/docs/guide/user-guide.md)。

### 手机与平板的后台保活与断线恢复

移动端当前不包含独立常驻守护进程，而是在 VPN 已运行时向 HarmonyOS 申请长时任务，尽量延后应用退到后台后被系统挂起。保活能否生效取决于设备、系统版本、用户授权与调度策略，无法保证所有场景下持续在线。

- **申请时机**：应用正在前台使用时，连接成功后暂不申请长时任务，避免亮屏使用也出现后台通知；退到后台且系统 VPN 仍在线时再申请。桌面卡片在后台发起连接时，会在连接流程中提前申请。主动断开或连接失败时，停止并释放长时任务。
- **申请方式**：在支持的设备上先尝试特殊场景长时任务（`specialScenarioProcessing`）；未获支持或授权时回退到数据传输长时任务（`dataTransfer`），并尝试将系统通知替换为自定义实况窗样式，失败则保留系统默认通知。数据传输任务运行期间每 8 分钟尝试刷新一次通知模板，降低因长时间无进度更新被系统取消的风险。自定义通知是连接状态模板，不显示实时速率或真实传输进度。
- **不要划掉任务通知**：长时任务通知由系统显示、应用不能隐藏，是后台任务仍在运行的声明。划掉或清除该通知会被系统视为取消长时任务，后台保护随即失效；此时 VPN 可能仍在线，界面未必立即显示断线。此后应用在后台可能被挂起，并在一段时间后断线，已在线时不会为了“恢复保活”而主动重连 VPN。
- **自动恢复的条件**：应用会结合系统 VPN 状态与连接意图复核，只有系统 VPN 确实已断开（等待约 850 毫秒后复查仍断开）、用户仍希望连接且当前配置可用于连接时，才尝试自动恢复。系统 VPN 在线、状态查询失败或正在切换时不重复重连；用户主动断开后不会自动重连。恢复失败会保留连接意图，等待后续有效触发再尝试，不会无间隔地循环重连。
- **能力边界**：长时任务未获批准、通知被取消、应用进程被系统挂起或回收、系统待机策略限制等情况，都可能使保活或自动恢复失效。重新打开应用、应用回到前台或系统再次提供执行机会时会重新核对状态并按条件尝试恢复，但不保证成功，也不保证及时断线提醒。

> 排查说明：应用只在本机缓存中保留最近一次长时任务取消的时间与数字原因码。任务取消与 VPN 实际断开可能发生在不同时间，单条记录不能直接证明断线原因。相关实现见 [BackgroundKeeper.ets](entry/src/main/ets/service/BackgroundKeeper.ets)、[EntryAbility.ets](entry/src/main/ets/entryability/EntryAbility.ets) 与 [VpnRecovery.ets](entry/src/main/ets/service/VpnRecovery.ets)。

## 技术实现

ClashH 采用鸿蒙原生应用架构。手机/平板与电脑使用各自的 ArkUI 页面，共用配置和核心能力。电脑增加本地 RPC 宿主以及独立流量账本。

```mermaid
flowchart LR
  UI["ArkUI 桌面壳"]
  M["ArkUI 手机 / 平板"] -->|"LocalSocket RPC"| V --> S["DesktopCoreService"]
  S -->|"LocalSocket RPC"| H["本地宿主（本地代理/预览）"]
  S -->|"LocalSocket RPC"| V["VPN 扩展（TUN）"]
  H -->|"NAPI"| C["mihomo / libflclash.so"]
  V -->|"NAPI"| C
  SYS["系统 VPN"] -->|"TUN fd"| V
  S --> L["ArkData 本地流量账本"]
```

### 核心架构

| 模块 | 实现 |
| --- | --- |
| 应用层 | ArkTS · ArkUI，原生 HAP |
| 网络层 | HarmonyOS VPN 扩展、电脑本地回环代理宿主、mihomo、gVisor 网络栈 |
| 内核构建 | mihomo `Alpha` @ `f295ba6`，锁定上游提交，通过 go-ohos 与 OHOS NDK 构建 |
| 进程通信 | LocalSocket + RPC，NAPI 连接 ArkTS 与 Go 内核 |
| 数据存储 | 本地配置与偏好、移动端月度统计、电脑端 ArkData relationalStore 长期流量账本 |
| 密码学 | HarmonyOS CryptoArchitectureKit，AES-256-GCM 与 PBKDF2-SHA256 |

### 为可靠性和可维护性做了什么？

**公开、可自行构建的内核**

- 从 mihomo 上游源码构建 `libflclash.so`，公开内核版本、补丁、Go 封装与构建脚本，不再依赖早期测试包中的预编译内核。
- 适配鸿蒙系统 VPN / TUN 与 NAPI 接口，并为原生请求记录提供内核事件回调。开发者可以追踪从配置加载到内核调用的完整实现路径。

**连接生命周期与配置一致性**

- 将 VPN 启动、配置切换、订阅更新和救援恢复纳入统一操作租约，协调并发操作，避免加载与更新相互冲突。
- 增加 RPC 连接代际隔离、有界等待和系统 VPN 状态核对，处理旧回调延迟、超时、断开及重连等场景。
- 配置更新保留独立救援副本，核验写入结果与内核加载，再区分恢复和提交后清理状态，降低异常写盘造成配置损坏的风险。

**安全与隐私设计**

- 在 ArkTS 与 Go 两层校验运行配置，限制订阅带入额外监听与不受控的局域网入站设置。
- HTTPS 自动检查默认关闭；备份采用带认证的加密方式，恢复前验证文件格式、完整性和元数据。
- 诊断摘要采用固定字段白名单，分享前允许预览；日志、连接与请求记录不作为默认诊断报告原文发送。

**面向原生应用的性能与测试**

- 代理分组采用惰性列表渲染，收起分组不生成节点行，测速更新变化项，减少大量节点带来的界面渲染开销。
- 为订阅解析、更新回滚、文件故障、配置互斥、连接生命周期及备份恢复建立自动化回归测试，以便持续迭代和定位问题。

**电脑独立能力与通用服务**

- `EntryAbility` 按设备类型进入 DesktopShell 或移动 Index；`DesktopCoreService` 管理两种接入形态和真实状态；`DesktopLocalHost` 与 VPN 扩展互斥持有核心。已运行 TUN 时仅重新接入既有扩展，避免重复创建。该机制与手机后台自动恢复不同。
- 通过原生有界日志缓冲及 `drainLogs` 向 ArkTS 提供日志，以 `updateProvider` 完成真正的 Provider 更新。
- 桌面配置草稿和运行配置分别存储，原文保护与规则覆写、准备请求、已下发快照独立持久化/读取；流量账本由 Ability 启动业务后采样，使用关系数据库事务保存聚合与归因。
- 平台增强以能力探测和实际系统返回为准；安全门禁不因窗口或平台切换而放宽。

开发者可深入阅读：[架构概览](docs/architecture/overview.md) · [RPC 协议](docs/api/protocol.md) · [数据模型](docs/api/types.md) · [内核版本与补丁](kernel/README.md)。

## 安装与使用

此仓库以源码方式供开发者自行构建，电脑预览不提供正式预编译 HAP。

| 项目 | 要求 |
| --- | --- |
| 系统 | 手机 / 平板 HarmonyOS 6.1（API 23）及以上；电脑 HarmonyOS 7（API 26），目标 SDK 26 |
| 设备 | ARM64 鸿蒙设备；电脑分支需 PC / 2in1 |
| 构建 | DevEco Studio、本地签名、go-ohos 工具链 |
| 配置 | 自备有权使用的代理订阅、节点链接或 Clash/mihomo YAML |

### 支持的配置与导入格式

| 格式 | 支持范围 |
| --- | --- |
| 远程订阅 | HTTP / HTTPS 地址；支持 Clash / mihomo YAML、分享链接列表及普通或 URL-safe Base64 编码的列表。 |
| 节点分享链接 | Shadowsocks（SS）、ShadowsocksR（SSR）、VMess、VLESS、Trojan、Hysteria、Hysteria2（含 hy2）、TUIC、AnyTLS；单条或多行链接可在本地转换为配置。 |
| 本地配置 | Clash / mihomo YAML 文件，由内核校验及加载。 |
| 导入方式 | 粘贴链接、系统文件选择器；手机/平板支持相机 / 相册二维码识别，电脑支持手动新建本地 YAML。 |

远程订阅需要访问订阅服务；单节点分享链接直接在本地解析，不需要下载订阅。HTTPS 为推荐方式，HTTP 在明确确认明文传输风险后允许手动导入，前台自动检查仅支持 HTTPS。协议字段和传输方式最终以当前内核与解析器支持范围为准；Xray 完整 JSON、专有加密订阅和未识别的分享链接并非通用 Clash 格式，不承诺直接兼容。

### 快速开始

1. 选择对应分支，按 [电脑构建指南](docs/build.md) 或 [手机／平板构建指南](https://github.com/LanceC417/clashh/blob/main/docs/build.md) 编译并安装。
2. 在「配置」导入已有订阅、链接或文件，点击所需配置。
3. 手机回到首页选择分流模式并连接，完成系统 VPN 授权；电脑回到概览选择 TUN / 本地代理，再按需连接。

首次使用可从规则模式开始。不需要额外注册 ClashH 账号。

沉浸光感、移动端桌面卡片、电脑状态栏和全局快捷键等依赖系统能力。实际 TUN 路由和 VPN 连通性需真机验证。

## 从源码构建

手机及平板的构建请检出 main 并阅读 [主线构建指南](https://github.com/LanceC417/clashh/blob/main/docs/build.md)。下列为**电脑开发者预览**构建命令。

准备支持 API 26 的 DevEco Studio（SDK 与 NDK）、Node.js 24、Git、Python 3、go-ohos（锁定版本见 [内核说明](kernel/README.md)）。

```bash
git clone --branch feat/desktop-adaptation https://github.com/LanceC417/clashh.git
cd clashh/proxy_core/src/flclash
./init_core.sh
export OHOS_NATIVE_HOME=/path/to/sdk/default/openharmony/native
export GO_OHOS=/path/to/go-ohos
./build.sh arm64
cd ../../..
python3 scripts/check-desktop-native-artifact.py --record
python3 scripts/check-desktop-native-artifact.py
```

仅对由当前源码重新构建的内核使用 `--record`。用 DevEco Studio 打开项目根目录，按 [构建与签名指南](docs/build.md) 配置自己的 development/debug 签名，选择鸿蒙 PC / 2in1 设备与 entry 模块，点击 Run。命令行步骤见 [从零到设备安装](docs/guide/zero-to-device-install.md)。

> 预览包与手机版本共用 bundle ID `com.clashh.app`，但当前版本码较低；不得强行覆盖更高版本或卸载用户已有配置。建议使用独立测试设备或模拟器，保留个人数据备份。不要提交证书、口令、签名文件、真实订阅或节点。

## 参与真机测试

当前源码已通过宿主自动化回归和签名 Debug HAP 构建，模拟器验证了桌面 UI、本地 HTTP/SOCKS5 代理、内核资源更新、日志、流量账本等部分功能。真实 PC 的系统 VPN、IPv4 路由以及未开放的 IPv6 边界、窗口/状态栏/快捷键、后台与网络切换、文件授权及备份恢复仍需测试。除桌面真机外，合并前还需要手机/平板回归。完整验收清单见 [桌面使用与测试指南](docs/guide/user-guide.md#真机验收清单)。

```bash
# Node.js 24
node --test tools/*.test.mjs scripts/privacy-policy.test.mjs
python3 scripts/check-privacy-policy.py
python3 scripts/check-desktop-native-artifact.py
bash scripts/check-no-secrets.sh
```

欢迎提交 Issue 或 Pull Request。请注明 `feat/desktop-adaptation`、Git 提交 SHA、设备型号、系统/API 版本、应用构建号、接入方式、复现步骤、预期/实际结果及脱敏截图或诊断摘要。不要贴出订阅链接、节点凭据、IP、真实域名、用户配置或原始日志。

## 贡献者

感谢每一位参与 ClashH 改进的开发者。不论是一行修复、文档完善，还是完整功能，每一份贡献都值得被记录。

| 贡献者 | 贡献内容 |
| --- | --- |
| [ArchieFu](https://github.com/ArchieFu) | 订阅 UA 兼容、AnyTLS 支持与构建安装指南（[PR #1](https://github.com/LanceC417/clashh/pull/1)） |
| [KorionCN](https://github.com/KorionCN) | 主代理组、出口 IP 检测、后台通知、构建及 VPN/RPC 稳定性改进（[PR #2](https://github.com/LanceC417/clashh/pull/2)）；订阅解析缓存、首页代理组快照、VPN 恢复提速、连接失败清理与隐私政策完善（[PR #3](https://github.com/LanceC417/clashh/pull/3)） |

按首次 PR 合并顺序记录；感谢所有通过 Issue、测试与反馈帮助项目成长的朋友。

## 开源许可

ClashH 采用 **GPL-3.0-only** 开源许可。感谢 [mihomo](https://github.com/MetaCubeX/mihomo)、[ClashBox](https://github.com/xiaobaigroup/ClashBox) 及相关开源项目的贡献。

作者：[LanceC417](https://github.com/LanceC417) · [LICENSE](LICENSE) · [第三方声明](NOTICE.md)

> ClashH 是代理客户端，不提供代理服务或订阅。自动检查仅在应用前台进行，备份为本地文件；协议与网络支持范围详见 [使用指南](docs/guide/user-guide.md)。请依法使用，本软件不提供任何担保。

## 隐私政策

首启显示完整本地隐私政策，明确同意当前版本后才进入业务页面；不同意不进入、不删除已有数据。手机/平板及电脑均可在应用内再次离线阅读。官网政策源文件见 [隐私政策](website/public/privacy.html)。

隐私政策以官网 HTML 为文案来源；涉及处理方式变化时同时同步各语言本地资源、递增 FirstLaunchPrivacy 中的政策版本，并运行 `python3 scripts/check-privacy-policy.py` 和 `node --test scripts/privacy-policy.test.mjs`。
