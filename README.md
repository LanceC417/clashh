<p align="center">
  <img src="AppScope/resources/base/media/clashh_icon.png" width="128" alt="ClashH">
</p>

<h1 align="center">ClashH</h1>

<p align="center"><strong>鸿蒙原生 · 简洁易用 · 开源自由</strong></p>

<p align="center">
  基于 mihomo 的 HarmonyOS 原生网络代理客户端。
</p>

<p align="center">
  <img src="https://img.shields.io/badge/HarmonyOS-6.1%2B-2673FA" alt="HarmonyOS 6.1+">
  <img src="https://img.shields.io/badge/ArkTS-ArkUI-2673FA" alt="ArkTS / ArkUI">
  <img src="https://img.shields.io/badge/mihomo-源码构建-blue" alt="mihomo 源码构建">
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-GPL--3.0-blue" alt="GPL-3.0"></a>
  <a href="https://github.com/LanceC417/clashh"><img src="https://img.shields.io/github/stars/LanceC417/clashh" alt="GitHub Stars"></a>
</p>

<p align="center">
  <a href="https://github.com/LanceC417/clashh/tree/feat/desktop-adaptation">鸿蒙电脑预览</a> ·
  <a href="docs/guide/user-guide.md">使用指南</a> ·
  <a href="docs/build.md">安装与构建</a> ·
  <a href="docs/release-notes/">更新记录</a> ·
  <a href="https://github.com/LanceC417/clashh/releases">版本下载（开发者）</a> ·
  <a href="https://github.com/LanceC417/clashh/issues">反馈建议</a>
</p>

> [!NOTE]
> **鸿蒙电脑端开放开发者预览！**
>
> 面向 HarmonyOS 7（API 26）ARM64 电脑 / 2in1，独立适配六个原生桌面模块，支持 TUN / 本地代理、配置编辑、监控、流量账本及桌面增强功能。欢迎拥有鸿蒙电脑真机的开发者参与测试。
>
> [查看桌面适配分支、窗口截图和构建指南](https://github.com/LanceC417/clashh/tree/feat/desktop-adaptation) · [提交测试反馈](https://github.com/LanceC417/clashh/issues)
>
> 电脑端目前仍在独立分支验证，尚未合并 main；手机和平板使用方式不变。桌面预览下载：[v0.2.1](https://github.com/LanceC417/clashh/releases/tag/v0.2.1)。

## 关于 ClashH

ClashH 是一款独立开发和维护的 HarmonyOS 原生网络代理应用，基于 **mihomo 内核**，旨在让鸿蒙设备上的网络代理更加简单、易用，同时保留进阶用户所需的配置灵活性。

应用与内核封装源码开放，内核版本、适配补丁和构建流程均可查阅，支持开发者自行编译。ClashH 将安全、可靠与数据自主掌握作为设计原则，注重原生体验和长期维护，持续适配鸿蒙的新特性，为日常使用提供简洁而完整的体验。

## 界面预览

<p align="center">
  <img src="docs/screenshots/01-home.png" width="45%" alt="首页：连接、流量、分流与节点">
  <img src="docs/screenshots/03-config.png" width="45%" alt="配置：导入与切换">
</p>
<p align="center">
  <img src="docs/screenshots/04-tools.png" width="45%" alt="工具：连接诊断、资源与设置">
  <img src="docs/screenshots/05-config-detail.png" width="45%" alt="配置详情：名称、备注与保存">
</p>

<details>
<summary>更多界面：配置左滑操作、启动页</summary>

<p align="center">
  <img src="docs/screenshots/07-config-swipe.png" width="45%" alt="配置左滑：编辑、更新、删除">
  <img src="docs/screenshots/06-startup.png" width="45%" alt="ClashH 启动画面">
</p>
</details>

<sub>界面为脱敏预览，部分采用历史截图更新标识；具体功能与布局以当前源码为准。</sub>

## 功能与体验

### 原生体验，轻松上手

- **HarmonyOS 原生设计**：原生导航、沉浸光感、系统材质的悬浮胶囊与弹窗，支持深浅色和中英文切换，并随窗口尺寸调整布局。
- **一站式首页**：连接与断开、规则／全局／直连模式切换、代理组与节点选择集中呈现，常用操作触手可及。只有节点、没有规则代理组时，可在首页展开 `GLOBAL` 选好节点，再点「全局」。
- **灵活测速**：支持单节点测速和整组延迟测试，清晰区分加载、测速中、超时与历史结果。
- **桌面服务卡片**：提供 2×1 宽条卡片，显示当前配置、节点及连接状态，并支持快捷连接和断开，具体效果取决于设备与系统能力。

### 配置、订阅与流量管理

- **多种导入方式**：支持 HTTP(S) 订阅、可识别的节点分享链接、本地 Clash/mihomo YAML 文件，以及相机和相册二维码导入。
- **多配置管理**：点击卡片切换配置，左滑编辑／更新／删除，右滑置顶／取消置顶。各配置独立保存，排序不影响当前选择。
- **自动检查与订阅更新**：每份 HTTPS 订阅可独立开启前台自动检查，分别记录最近检查时间与配置更新时间，清楚呈现更新状态。
- **配置保护与恢复**：订阅更新前保留可恢复副本，出现异常时尝试回退；无法确认恢复成功时保留救援入口，避免再次更新覆盖可用配置。
- **独立流量统计**：区分实时上下行、本次连接累计、每份配置的本机月度用量，以及订阅方提供的套餐余额和到期信息。
- **进阶网络设置**：支持 DNS、混合代理端口及规则模式下的国内直连设置。

### 数据保护与诊断

- **本地加密备份**：无需注册账号，使用密码加密导出配置、节点选择、置顶顺序和受支持的设置，自主选择文件保存位置。
- **可控的数据恢复**：先解密预览，再选择合并或替换。恢复在 VPN 断开时进行，不会自行发起连接。
- **连接详情与请求记录**：查看活跃连接、代理链、匹配规则及流量，支持关闭单条或全部活跃连接。内核已连接时，空列表也可以点「刷新」。
- **日志与诊断**：提供分级日志、运行检查与 Geo 资源状态。诊断报告可预览、复制和分享，摘要不包含原始日志、订阅地址、节点或目标地址。

详细功能、操作步骤及使用范围见 [使用指南](docs/guide/user-guide.md)。

## 后台保活与断线恢复

ClashH 当前不包含独立常驻守护进程，而是在 VPN 已运行时向 HarmonyOS 申请长时任务，尽量延后应用退到后台后被系统挂起。保活能否生效取决于设备、系统版本、用户授权与调度策略，无法保证所有场景下持续在线。

- **申请时机**：应用正在前台使用时，连接成功后暂不申请长时任务，避免亮屏使用也出现后台通知；退到后台且系统 VPN 仍在线时再申请。桌面卡片在后台发起连接时，会在连接流程中提前申请。主动断开或连接失败时，停止并释放长时任务。
- **申请方式**：在支持的设备上先尝试特殊场景长时任务（`specialScenarioProcessing`）；未获支持或授权时回退到数据传输长时任务（`dataTransfer`），并尝试将系统通知替换为自定义实况窗样式，失败则保留系统默认通知。数据传输任务运行期间每 8 分钟尝试刷新一次通知模板，降低因长时间无进度更新被系统取消的风险。自定义通知是连接状态模板，不显示实时速率或真实传输进度。
- **不要划掉任务通知**：长时任务通知由系统显示、应用不能隐藏，是后台任务仍在运行的声明。划掉或清除该通知会被系统视为取消长时任务，后台保护随即失效；此时 VPN 可能仍在线，界面未必立即显示断线。此后应用在后台可能被挂起，并在一段时间后断线，已在线时不会为了“恢复保活”而主动重连 VPN。
- **自动恢复的条件**：应用会结合系统 VPN 状态与连接意图复核，只有系统 VPN 确实已断开（等待约 850 毫秒后复查仍断开）、用户仍希望连接且当前配置可用于连接时，才尝试自动恢复。系统 VPN 在线、状态查询失败或正在切换时不重复重连；用户主动断开后不会自动重连。恢复失败会保留连接意图，等待后续有效触发再尝试，不会无间隔地循环重连。
- **能力边界**：长时任务未获批准、通知被取消、应用进程被系统挂起或回收、系统待机策略限制等情况，都可能使保活或自动恢复失效。重新打开应用、应用回到前台或系统再次提供执行机会时会重新核对状态并按条件尝试恢复，但不保证成功，也不保证及时断线提醒。

> 排查说明：应用只在本机缓存中保留最近一次长时任务取消的时间与数字原因码。任务取消与 VPN 实际断开可能发生在不同时间，单条记录不能直接证明断线原因。相关实现见 [BackgroundKeeper.ets](entry/src/main/ets/service/BackgroundKeeper.ets)、[EntryAbility.ets](entry/src/main/ets/entryability/EntryAbility.ets) 与 [VpnRecovery.ets](entry/src/main/ets/service/VpnRecovery.ets)。

## 技术实现

ClashH 采用鸿蒙原生应用架构，界面与 VPN 扩展分离，使用本地通信与 mihomo 内核交互。

```mermaid
flowchart LR
  UI["ArkTS / ArkUI"] -->|"LocalSocket + RPC"| VPN["VPN 扩展"]
  SYS["HarmonyOS 系统 VPN"] -->|"TUN fd"| VPN
  VPN -->|"NAPI"| CORE["mihomo · libflclash.so"]
```

### 核心架构

| 模块 | 实现 |
| --- | --- |
| 应用层 | ArkTS · ArkUI，原生 HAP |
| 网络层 | HarmonyOS VPN 扩展、mihomo、gVisor 网络栈 |
| 内核构建 | mihomo `Alpha` @ `f295ba6`，锁定上游提交，通过 go-ohos 与 OHOS NDK 构建 |
| 进程通信 | LocalSocket + RPC，NAPI 连接 ArkTS 与 Go 内核 |
| 数据存储 | 本地配置文件与应用偏好，独立流量账本 |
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

开发者可深入阅读：[架构概览](docs/architecture/overview.md) · [RPC 协议](docs/api/protocol.md) · [数据模型](docs/api/types.md) · [内核版本与补丁](kernel/README.md)。

## 安装与使用

**目前以源码方式发布**，暂不提供官方预编译 HAP 或应用市场安装包。

| 项目 | 要求 |
| --- | --- |
| 系统 | HarmonyOS 6.1（API 23）及以上，目标 SDK 26 |
| 设备 | ARM64 鸿蒙设备 |
| 构建 | DevEco Studio、本地签名、go-ohos 工具链 |
| 配置 | 自备有权使用的代理订阅、节点链接或 Clash/mihomo YAML |

### 支持的配置与导入格式

| 格式 | 支持范围 |
| --- | --- |
| 远程订阅 | HTTP / HTTPS 地址；支持 Clash / mihomo YAML、分享链接列表及普通或 URL-safe Base64 编码的列表。 |
| 节点分享链接 | Shadowsocks（SS）、ShadowsocksR（SSR）、VMess、VLESS、Trojan、Hysteria、Hysteria2（含 hy2）、TUIC、AnyTLS；单条或多行链接可在本地转换为配置。 |
| 本地配置 | Clash / mihomo YAML 文件，由内核校验及加载。 |
| 导入方式 | 粘贴链接、相机 / 相册二维码识别、系统文件选择器。 |

远程订阅需要访问订阅服务；单节点分享链接直接在本地解析，不需要下载订阅。HTTPS 为推荐方式，HTTP 在明确确认明文传输风险后允许手动导入，前台自动检查仅支持 HTTPS。协议字段和传输方式最终以当前内核与解析器支持范围为准；Xray 完整 JSON、专有加密订阅和未识别的分享链接并非通用 Clash 格式，不承诺直接兼容。

### 快速开始

1. 按 [构建指南](docs/build.md) 编译并安装。
2. 在「配置」导入已有订阅、链接或文件，点击所需配置。
3. 回到首页，按需选择分流模式，点击连接并完成系统 VPN 授权。

首次使用可从规则模式开始。不需要额外注册 ClashH 账号。

沉浸光感和桌面卡片等功能取决于系统及设备能力。实际 VPN 连通性需在真机上验证。

## 从源码构建

准备支持 API 26 的 DevEco Studio（SDK 与 NDK）、go-ohos、Git 和 Python 3。

```bash
git clone https://github.com/LanceC417/clashh.git
cd clashh/proxy_core/src/flclash
./init_core.sh

export OHOS_NATIVE_HOME=/path/to/DevEco-Studio/sdk/default/openharmony/native
export GO_OHOS=/path/to/go-ohos
./build.sh arm64
```

内核产物为 `proxy_core/libs/arm64-v8a/libflclash.so`。返回项目根目录，用 DevEco Studio 打开项目，将 `build-profile.example.json5` 复制为 `build-profile.json5`，配置本机签名并同步依赖，选择所连接设备与 `entry` 模块，点击 Run。

完整环境配置、内核构建与排错说明见 [构建指南](docs/build.md)。请勿提交真实签名材料。

### 开发与测试

从项目根目录运行（Node.js 24）：

```bash
node --test tools/*.test.mjs scripts/privacy-policy.test.mjs
python3 scripts/check-privacy-policy.py
bash scripts/check-no-secrets.sh
```

项目提供配置、订阅、备份及连接生命周期的自动化回归测试。当前手机/平板版本为 `v0.3.1 (1000014)`，桌面开发者预览为 `v0.2.1 (1000013)`，独立标签与 Release。GitHub 构建产物未签名，需要自行调试签名，不代表应用市场已上线。历史标签 v0.3.0、v0.2.0 保持不变。详细变更见 [版本记录](docs/release-notes/README.md) 与 [v0.3.1 更新说明](docs/release-notes/v0.3.1.md)。

## 参与项目

如果 ClashH 对你有帮助，欢迎点个 **Star** ⭐。也欢迎你一起改进它：

- 分享实际使用体验，在 [Issues](https://github.com/LanceC417/clashh/issues) 提出建议或报告问题。
- 提交 Pull Request，参与功能完善、鸿蒙适配、内核维护或文档改进。

报告问题时，请附设备型号、系统版本、应用版本、复现步骤及脱敏诊断摘要。请勿公开订阅链接、节点凭据、IP 或原始日志。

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

首启显示完整本地隐私政策，明确同意当前版本后才进入业务页面；不同意不进入、不删除已有数据。设置/关于可再次离线阅读。官网政策源文件见 [隐私政策](website/public/privacy.html)。

隐私政策以官网 HTML 为文案来源；涉及处理方式变化时同时同步各语言本地资源、递增 FirstLaunchPrivacy 中的政策版本，并运行 `python3 scripts/check-privacy-policy.py` 和 `node --test scripts/privacy-policy.test.mjs`。
