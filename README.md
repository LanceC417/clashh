# ClashH

[![License: GPL-3.0](https://img.shields.io/badge/License-GPL--3.0-blue.svg)](LICENSE)

> 鸿蒙原生 Clash 客户端 —— 基于 [mihomo](https://github.com/MetaCubeX/mihomo) 内核，
> UI 参考 [clash-verge-rev](https://github.com/clash-verge-rev/clash-verge-rev) 与 [ClashBox](https://github.com/xiaobaigroup/ClashBox)。

ClashH 是用 ArkTS / ArkUI 开发的 HarmonyOS 代理客户端。应用通过系统 VPN 接管流量，由本机 mihomo 内核处理代理。当前源码对应 **v0.2.0（构建 1000009）**。查看[功能介绍与操作指南](docs/guide/user-guide.md)或[本次构建说明](docs/release-notes/v0.2.0-build-1000009.md)。

## 页面与功能

| 页&#8288;面&nbsp;&nbsp;&nbsp;&nbsp; | 能做什么 |
| --- | --- |
| 首&#8288;页 | 连接与断开；查看当前节点、实时上下行速率、本次连接流量、本机每份配置的当月累计；切换规则 / 全局 / 直连、选择代理组和节点、测延迟 |
| 配&#8288;置 | 从订阅地址、节点分享链接、文件或二维码导入；启用、更新、编辑或删除配置 |
| 工&#8288;具 | 查看连接详情、请求记录、内核日志和 Geo 资源；在「设置」中调整 DNS、混合端口和外观 |

首页、配置与工具使用原生叠放顶栏和紧凑悬浮胶囊；列表滚动到底时，在避开胶囊后再留 20vp。HarmonyOS 7（API 26）在设备支持时使用原生沉浸光感，不支持材质时交由系统自适应。

### 流量统计口径

- **本次连接**与**本月累计**分别显示。当月按设备本地时间在每月 1 日切换；本月用量按配置分别统计，未产生流量的配置为 0。
- 只统计本机从此版本开始记录的代理流量，不是订阅提供方的配额或跨设备账单。异常退出可能漏掉最后尚未采样的流量。
- 本版本不显示按应用、出口节点或路由规则拆分的统计。

## 界面预览

以下是 v0.2.0（构建 1000009）的带壳真机预览。配置、订阅、节点、文件名和时间已脱敏，截图中的月用量为示例。

<p align="center">
  <img src="docs/screenshots/01-home.png" width="45%" alt="首页：连接、流量和代理操作">
  <img src="docs/screenshots/03-config.png" width="45%" alt="配置：链接、文件和扫码导入">
</p>
<p align="center">
  <img src="docs/screenshots/04-tools.png" width="45%" alt="工具：诊断和设置">
  <img src="docs/screenshots/05-config-detail.png" width="45%" alt="配置详情：查看和编辑配置">
</p>

## 从源码运行

本项目只发布源码，不提供官网安装入口、应用商店下载或预编译 HAP。需要配有 API 26.0.0 SDK 的 DevEco Studio，以及一台受支持的 ARM64 HarmonyOS 设备；正式测试 VPN 请用真机并完成系统授权。

1. 克隆仓库，按[构建指南](docs/build.md)编译锁定版本的 mihomo 内核。
2. 在 DevEco Studio 打开项目根目录，同步依赖，按构建指南配置本机签名。
3. 连接测试设备，选择 `entry` 并点击 **Run**，由 DevEco Studio 安装和启动。
4. 在「配置」导入配置并启用；回到「首页」选择模式或节点，点「连接」并完成系统 VPN 授权。

请遵守所在地区的法律法规。

## 技术架构

```
+------------------------------------------------------------+
| entry（UI 模块，ArkTS）                                      |
|  Index -> HomePage / ConfigurationPage / MorePage            |
|       ^                                        |             |
|       | LocalSocket (RPC)                     | NAPI        |
+-------|----------------------------------------|-------------+
| proxy_core（原生核心，HAR）                     |             |
|  ClashClient <-> SocketProxyService <-> Go flclash 内核      |
|                    |                     |                  |
|             ClashVpnAbility        libflclash.so (mihomo)   |
|             (VpnExtensionAbility)   TUN fd 交给内核          |
+------------------------------------------------------------+
```

- **UI → VPN 服务**：LocalSocket（Unix domain socket）+ RPC 协议
- **VPN 服务 → 内核**：NAPI 直调 `libflclash.so`

架构与接口细节见 [docs/architecture/overview.md](docs/architecture/overview.md) 与 [docs/api/](docs/api/)。

## 目录结构

```
ClashH/
├── AppScope/                 # 应用级配置（图标/名称）
├── entry/                    # UI 主模块（HAP）
│   └── src/main/ets/
│       ├── entryability/     # EntryAbility / ClashVpnAbility / ClashFormAbility
│       ├── pages/            # 首页 / 配置 / 工具及子页面
│       ├── service/          # VPN 控制、会话、卡片状态等
│       ├── viewmodel/        # 页面数据模型
│       ├── widget/           # 桌面服务卡片
│       └── common/           # 断点系统（平板/手机自适应）
├── proxy_core/               # 原生核心模块（HAR）
│   ├── src/main/ets/         # RPC 协议 / ClashClient / VPN 服务
│   ├── src/main/cpp/types/   # Go NAPI 的 ArkTS 类型声明
│   └── src/flclash/          # Go 内核封装与编译脚本
├── kernel/                   # 内核版本锁定与 GPL 补丁
├── docs/                     # 架构 / API / 构建文档与截图
├── scripts/                  # 发布与内核源码打包脚本
└── config/                   # 示例配置
```

## 参考项目

| 项目 | 说明 | 许可证 |
| --- | --- | --- |
| [mihomo](https://github.com/MetaCubeX/mihomo) | Clash Meta 内核（Go，`Alpha` 分支） | GPL-3.0 |
| [Clash.Meta](https://github.com/xfz347/Clash.Meta) | 鸿蒙内核适配参考（`ohos` 分支） | GPL-3.0 |
| [clash-verge-rev](https://github.com/clash-verge-rev/clash-verge-rev) | 桌面客户端 UI 参考 | GPL-3.0 |
| [ClashBox](https://github.com/xiaobaigroup/ClashBox) | 鸿蒙原生 mihomo 客户端（内核封装与部分资源参考） | GPL-3.0 |

## 开源许可

ClashH 以 **GNU General Public License v3.0**（SPDX：`GPL-3.0-only`）开源，Copyright (C) 2026 ClashH contributors。完整协议见 [LICENSE](LICENSE)，版权与第三方组件说明见 [NOTICE.md](NOTICE.md)。

你可以自由地使用、复制、修改和分发本项目，包括商业用途。分发修改版或编译产物时，需要：

- 以 GPL-3.0 公开完整的对应源代码（含你对 `entry`、`proxy_core` 的修改，以及所使用的内核源码与修改）；
- 保留版权声明、`LICENSE` 与 `NOTICE.md`；
- 在修改过的文件中注明修改事实与日期（GPL-3.0 第 5 条）。

本软件不提供任何担保，作者不对使用本项目产生的后果承担责任。

### 为什么是 GPL-3.0

- **内核**：mihomo 内核以 Go 静态编译为 `libflclash.so`，通过 NAPI 与应用同进程运行，属于 GPL 意义上的组合作品；
- **封装与资源**：`proxy_core` 的 Go 内核封装改造自 GPL-3.0 的 ClashBox，部分图标资源也来自该项目；
- **上游一致性**：mihomo、ClashBox、clash-verge-rev 均为 GPL-3.0。

因此 MIT、Apache-2.0 等宽松协议不适用于当前代码结构；若希望改用宽松协议，需要先移除并替换 GPL 内核与相关代码。

### 源码与内核版本

当前版本仅分发源码。内核版本固定在 [kernel/upstream.sh](kernel/upstream.sh)（mihomo `Alpha` @ [`f295ba6`](https://github.com/MetaCubeX/mihomo/commit/f295ba6da4928af24f6f4c15f732e728b045db0a)），本项目的修改以补丁形式放在 [kernel/patches/](kernel/patches)。如需自行分发编译产物，请同时按 GPL-3.0 提供对应源码，详见 [LICENSE](LICENSE) 和[构建指南](docs/build.md)。
