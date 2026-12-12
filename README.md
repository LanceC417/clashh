# ClashH

[![License: GPL-3.0](https://img.shields.io/badge/License-GPL--3.0-blue.svg)](LICENSE)

> 鸿蒙原生 Clash 客户端 —— 公开源码以 [mihomo](https://github.com/MetaCubeX/mihomo) 为内核源码，
> UI 参考 [clash-verge-rev](https://github.com/clash-verge-rev/clash-verge-rev) 与 [ClashBox](https://github.com/xiaobaigroup/ClashBox)。

ClashH 是用 ArkTS / ArkUI 开发的 HarmonyOS 代理客户端。应用通过系统 VPN 接管流量，由本机内核处理代理。仓库**只发布源码**，不提供官网安装入口、应用商店下载或预编译 HAP。

当前 main：**v0.2.0（构建 1000009）**。12 月 11 日基线通过维护者真机验收；12 月 12 日增量改动的验证范围见更新说明。现有 `v0.2.0` 标签仍指向较早的 1000004，不会移动。

**内核构建：改为从源码构建。** 真机验收使用仓库锁定的 mihomo 源码（`f295ba6`）和鸿蒙适配补丁自行编译的 `libflclash.so`，不再沿用旧测试包中的 ClashBox 预编译内核。开发者可按[构建指南](docs/build.md)自行编译。

- [功能与操作指南](docs/guide/user-guide.md)
- [更新说明](docs/release-notes/v0.2.0-build-1000009.md) · [验收范围](docs/guide/verification-status.md)
- [从源码自行构建与签名](docs/build.md)

## 页面与功能

| 页&#8288;面&nbsp;&nbsp;&nbsp;&nbsp; | 能做什么 |
| --- | --- |
| 首&#8288;页 | 连接与断开；查看当前节点、实时上下行速率、本次连接流量、本机每份配置的当月累计；切换规则 / 全局 / 直连、选择代理组和节点、测延迟 |
| 配&#8288;置 | 从订阅地址、节点分享链接、文件或二维码导入；详情右上角保存名称、备注等修改，删除留在配置列表 |
| 工&#8288;具 | 查看连接详情、请求记录、内核日志和 Geo 资源；在「设置」中调整 DNS、混合端口和外观 |

首页、配置与工具使用原生叠放顶栏和紧凑悬浮胶囊；列表滚动到底时，在避开胶囊后再留 20vp。HarmonyOS 7（API 26）上按条件式使用原生沉浸光感：代码层与模拟器检查为条件适配，真机材质效果未在本轮验证，不支持材质时交由系统自适应。

### 流量统计口径

- **本次连接**与**本月累计**分别显示。当月按设备本地时间在每月 1 日切换；本月用量按配置分别统计，未产生流量的配置为 0。
- 只统计本机从此版本开始记录的代理流量，不是订阅提供方的配额或跨设备账单。异常退出可能漏掉最后尚未采样的流量。
- 本版本不显示按应用、出口节点或路由规则拆分的统计。

## 界面预览

以下是开发/调试构建（构建 1000009）的界面截图，配置、订阅、节点、文件名和时间已脱敏，月用量为示例。截图仅用于展示界面布局，**不代表真机连通性、VPN 行为、IPv6 或性能结论**。

<p align="center">
  <img src="docs/screenshots/01-home.png" width="45%" alt="首页：连接、流量和代理操作">
  <img src="docs/screenshots/03-config.png" width="45%" alt="配置：链接、文件和扫码导入">
</p>
<p align="center">
  <img src="docs/screenshots/04-tools.png" width="45%" alt="工具：诊断和设置">
  <img src="docs/screenshots/05-config-detail.png" width="45%" alt="配置详情：编辑配置并通过右上角勾选保存">
</p>

<details>
<summary>冷启动画面</summary>

<img src="docs/screenshots/06-startup.png" width="45%" alt="ClashH 冷启动：蓝猫标志">
</details>


## 从源码运行

需要 DevEco Studio（API 26 / 26.0.0 SDK 与 NDK）、go-ohos 工具链和一台 ARM64 HarmonyOS 设备。真机测试 VPN 需要自行配置调试签名并完成系统授权；仓库不含任何签名材料。

1. 克隆仓库，初始化锁定版本的内核源码：
   ```bash
   git clone https://github.com/LanceC417/clashh.git
   cd clashh/proxy_core/src/flclash
   ./init_core.sh
   ```
2. 构建内核（输出 <code>proxy_core/libs/arm64-v8a/libflclash.so</code>）：
   ```bash
   export OHOS_NATIVE_HOME=/path/to/DevEco-Studio/sdk/default/openharmony/native
   export GO_OHOS=/path/to/go-ohos
   ./build.sh arm64
   ```
   完整编译参数及历史构建记录见[构建指南](docs/build.md)。
3. 校验产物：用 <code>go version -m</code> 查看构建元数据，用 <code>nm -D --defined-only</code> 确认 <code>InitializeModule</code> 导出；NAPI 方法名通过 JS 入口注册，不体现为 ELF 符号。验证方式见构建指南。
4. 在 DevEco Studio 打开项目根目录，将 <code>build-profile.example.json5</code> 复制为 <code>build-profile.json5</code>（已被 .gitignore 忽略），配置本机签名并同步依赖。不要提交真实签名配置。
5. 连接测试设备，选择 <code>entry</code> 并点击 **Run**；在「配置」导入配置并启用，回到「首页」点击连接并完成系统 VPN 授权。真机验证范围见[验证状态](docs/guide/verification-status.md)。

请遵守所在地区的法律法规。

## 技术架构

```mermaid
flowchart LR
  subgraph UI["entry（UI 模块，ArkTS）"]
    A["Index / HomePage / ConfigurationPage / MorePage"]
  end
  subgraph CORE["proxy_core（原生核心，HAR）"]
    B["ClashClient"]
    S["SocketProxyService"]
    V["ClashVpnAbility（VpnExtensionAbility）"]
    N["Go NAPI 封装"]
  end
  K["libflclash.so（公开源码构建：mihomo core）"]
  A -->|"LocalSocket + RPC"| B
  B --> S
  B -->|NAPI| N
  N --> K
  S --> V
  V -->|"TUN fd"| K
```

- **UI → VPN 服务**：LocalSocket（Unix domain socket）+ RPC 协议。
- **VPN 服务 → 内核**：NAPI 直调 <code>libflclash.so</code>；VPN 服务把 TUN fd 交给内核。

架构与接口细节见 [架构概览](docs/architecture/overview.md) 与 [docs/api/](docs/api/)。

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
│   └── src/flclash/          # Go 内核封装、init_core.sh、build.sh
├── kernel/                   # 内核版本锁定、补丁与源码包说明
├── docs/                     # 架构 / API / 构建 / 验证 / 安全 / 发布说明
│   ├── notes/                # 内核来源、发布标签等专题记录
│   └── security/             # 签名材料风险与轮换清单
├── scripts/                  # 内核源码打包、凭据检查、发布一致性检查
├── .github/workflows/        # 只读静态检查（不构建、不签名）
└── config/                   # 示例配置
```

## 内核版本与历史测试包

| 对比项 | 本次真机验收构建（1000009） | 旧测试包（也曾使用 1000009） |
| --- | --- | --- |
| 内核源码 | mihomo <code>f295ba6</code> + <code>kernel/patches</code> | ClashBox core 预编译产物（commit <code>a32f039</code>，Go module <code>core</code>） |
| Go module | <code>clashh/core</code> | <code>core</code> |
| 构建方式 | go-ohos + 本仓库 <code>proxy_core/src/flclash/build.sh</code> | 由上游预编译，本仓库不构建 |
| 能否从本仓库源码构建 | 可以按构建指南自行编译 | 不能复现旧测试包中的预编译二进制 |
| 本仓库是否分发 | 分发源码；编译产物由使用者自行生成 | 不分发该预编译 .so |

历史测试包的内核来源、BuildID、<code>go version -m</code> 字段与 HAP 打包引用证据见 [内核来源与可复现构建证据](docs/notes/kernel-provenance.md)。

**公开源码内核**：版本固定在 [kernel/upstream.sh](kernel/upstream.sh)（mihomo <code>Alpha</code> @ <code>f295ba6</code>），本项目的修改以补丁形式放在 [kernel/patches/](kernel/patches)。初始化、构建、升级与源码包说明见 [kernel/README.md](kernel/README.md) 与[构建指南](docs/build.md)。

## 参考项目

| 项目 | 说明 | 许可证 |
| --- | --- | --- |
| [mihomo](https://github.com/MetaCubeX/mihomo) | Clash Meta 内核（Go，<code>Alpha</code> 分支），公开源码构建的内核来源 | GPL-3.0 |
| [Clash.Meta](https://github.com/xfz347/Clash.Meta) | 鸿蒙内核适配参考（<code>ohos</code> 分支） | GPL-3.0 |
| [clash-verge-rev](https://github.com/clash-verge-rev/clash-verge-rev) | 桌面客户端 UI 参考 | GPL-3.0 |
| [ClashBox](https://github.com/xiaobaigroup/ClashBox) | 鸿蒙原生客户端；内核封装与部分资源的参考来源，其许可证证据**待确认** | 待确认（见 NOTICE） |

## 开源许可

ClashH 以 **GNU General Public License v3.0**（SPDX：<code>GPL-3.0-only</code>）开源，Copyright (C) 2026 ClashH contributors。完整协议见 [LICENSE](LICENSE)，版权、第三方组件与待确认事项见 [NOTICE.md](NOTICE.md)。

你可以自由地使用、复制、修改和分发本项目，包括商业用途。分发修改版或编译产物时，需要：

- 以 GPL-3.0 公开完整的对应源代码（含你对 <code>entry</code>、<code>proxy_core</code> 的修改，以及所使用的内核源码与修改）；
- 保留版权声明、<code>LICENSE</code> 与 <code>NOTICE.md</code>；
- 在修改过的文件中注明修改事实与日期（GPL-3.0 第 5 条）。

本软件不提供任何担保，作者不对使用本项目产生的后果承担责任。

### 为什么是 GPL-3.0

- **内核**：mihomo 以 Go 静态编译为 <code>libflclash.so</code>，通过 NAPI 与应用同进程运行，属于 GPL 意义上的组合作品；这是采用 GPL-3.0 的主要依据。
- **封装与资源**：<code>proxy_core</code> 的 Go 内核封装参考了 ClashBox，部分图标资源也参考/来自该项目。**ClashBox 及其后端 core 的许可证证据尚未确认**，因此不能把“ClashBox 是 GPL-3.0”当作已满足义务的依据；相关待确认事项见 [NOTICE.md](NOTICE.md)。
- **上游一致性**：mihomo、clash-verge-rev 为 GPL-3.0；ClashBox 的许可证以确认结果为准。

因此 MIT、Apache-2.0 等宽松协议不适用于当前代码结构；若希望改用宽松协议，需要先移除并替换 GPL 内核与相关代码。若 ClashBox 许可证证据最终显示不兼容，需要重写或替换相关封装与资源。

### 发布与标签

| 对象 | 版本 | 说明 |
| --- | --- | --- |
| 标签 <code>v0.2.0</code> | 构建 1000004 | annotated tag，指向提交 <code>4ca679d</code>；标签提交内 versionName 0.2.0 |
| main 当前源码 | 构建 1000009 | 晚于现有标签；没有对应的发布标签 |

历史标签保持原样，不移动、不重打。未来发布规则与只读核查方法见 [发布标签与源码版本对应](docs/notes/release-tags.md)；<code>scripts/check-release-consistency.sh</code> 与 <code>.github/workflows/release-tag-check.yml</code> 只校验未来标签。

### 安全与凭据

仓库不跟踪签名材料：<code>build-profile.json5</code>、<code>*.p12</code>、<code>*.pfx</code>、<code>*.p7b</code>、<code>*.cer</code>、<code>*.keystore</code> 均被忽略，<code>build-profile.example.json5</code> 仅保留空 signingConfigs。提交前可在本地运行只读检查：

```bash
./scripts/check-no-secrets.sh
```

该脚本只按路径与模式检查，不读取、不输出任何凭据值；CI 中的 <code>repo-checks</code> 也只运行静态检查。历史调试签名材料可能的风险与轮换步骤见 [签名材料风险与轮换清单](docs/security/signing-credential-rotation.md)。当前没有任何证据表明私钥已泄露，也没有执行过轮换；文档不应作相反表述。
