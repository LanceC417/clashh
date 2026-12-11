# NOTICE

ClashH — 鸿蒙原生 Clash 客户端
Copyright (C) 2026 ClashH contributors

本程序是自由软件：你可以根据自由软件基金会发布的 GNU 通用公共许可证第 3 版
（GPL-3.0-only，SPDX 标识符 `GPL-3.0-only`）的条款重新发布和/或修改它。

本程序分发时希望它有用，但不提供任何担保，甚至不提供适销性或特定用途适用性的
默示担保。详见 GNU 通用公共许可证（见 [LICENSE](LICENSE)）。

## 修改说明

依照 GPL-3.0 第 5 条，说明本仓库对上游作品的修改：

- **内核**：公开源码构建使用 [mihomo](https://github.com/MetaCubeX/mihomo) `Alpha` 分支提交
  `f295ba6da4928af24f6f4c15f732e728b045db0a`（GPL-3.0），并在其上应用
  [kernel/patches/0001-request-notify.patch](kernel/patches/0001-request-notify.patch)：
  在 `tunnel/statistic` 增加 `RequestNotify` 回调，供没有 HTTP Controller 的原生客户端记录
  “请求记录”页面数据（2 个文件、9 行）。版本锁定见 [kernel/upstream.sh](kernel/upstream.sh)，
  补丁与对应源码包说明见 [kernel/README.md](kernel/README.md)。
- **Go 内核封装**：`proxy_core/src/flclash/` 下的 cgo/NAPI 入口与 IPC 实现参考了
  [ClashBox](https://github.com/xiaobaigroup/ClashBox) 的接口与实现思路，自 2026-08 起修改。
  **ClashBox 及其后端 core 的许可证证据尚未确认**（详见下文“待确认清单”），因此本文件
  不把“ClashBox 采用 GPL-3.0”作为已确认事实或已履行的义务；本仓库整体仍按 GPL-3.0 发布。
- **资源**：部分应用图标、占位图与 UI 资源参考或来自 ClashBox，来源与许可证待确认；
  如确认不兼容，将替换为可确认来源的素材。
- **UI**：交互布局与前端类型设计参考 [clash-verge-rev](https://github.com/clash-verge-rev/clash-verge-rev)
  （GPL-3.0）。复用程度与具体文件需在发布前按上游许可证核对；本文件不声称“未复制”。

## 第三方组件

| 组件 | 用途 | 在本项目中的形态 | 许可证状态 |
| --- | --- | --- | --- |
| [mihomo](https://github.com/MetaCubeX/mihomo)（`Alpha` @ `f295ba6`） | 代理内核 | 源码 + 本项目补丁，构建进 `libflclash.so` | GPL-3.0（已确认，上游仓库声明） |
| [ClashBox](https://github.com/xiaobaigroup/ClashBox) | 内核封装参考；部分图标与 UI 资源；历史测试包内核来源 | 参考/复用，未随仓库分发其二进制 | **待确认**（上游许可证与后端 core 条款未核实） |
| [clash-verge-rev](https://github.com/clash-verge-rev/clash-verge-rev) | UI 交互与类型设计参考 | 参考，未逐文件复制 | GPL-3.0（上游声明） |
| [ohos-napi](https://github.com/likuai2010/ohos-napi) | Go → ArkTS NAPI 绑定 | Go 依赖（`v1.0.3`） | MIT（以上游声明为准） |
| [yaml](https://github.com/eemeli/yaml) | 配置解析 | 前端 npm 依赖 | ISC（以上游声明为准） |
| gvisor | 网络栈（`with_gvisor` 构建标记） | 经 mihomo 引入的 Go 依赖 | Apache-2.0（以上游声明为准，本项目未单独核实） |

> 表中“以上游声明为准”的条目，其许可证文本以对应依赖的发布版本为准；本项目未逐一核对
> 全部传递依赖，发布前应以上游仓库与依赖清单为准。

## 对应源码的提供方式

本仓库当前**只发布源码**，不发布 HAP、商店安装包或预编译 `libflclash.so`：

- 公开源码本身即为对应源码，包含 GPL-3.0 全文（[LICENSE](LICENSE)）与本文件；
- 内核版本、补丁与可复现构建步骤见 [kernel/README.md](kernel/README.md) 与
  [docs/build.md](docs/build.md)。

若将来分发**由公开源码构建**的 HAP，则必须同时提供完整对应源码。发版时执行：

```bash
./scripts/package-kernel-source.sh <版本号>
```

生成的 `dist/clashh-kernel-src-<版本号>.tar.gz` 包含锁定提交的 mihomo 源码、本项目补丁、
`proxy_core` 封装与构建脚本；该源码包需与 HAP 上传到同一个 Release，并保留
`LICENSE`、`NOTICE.md` 与版权声明。

**边界说明**：该脚本只覆盖公开源码（mihomo `f295ba6` + 本项目封装）。历史测试构建
（versionCode 1000009）中的内核是**预编译的 ClashBox core**，不由本仓库构建，也不包含在
该源码包内；详见 [内核来源与可复现构建证据](docs/notes/kernel-provenance.md)。在任何情况下
都不应声称 `package-kernel-source.sh` 的产物对应那个预编译二进制。

## 待确认清单

以下事项尚未确认，不能作为“许可义务已满足”的依据；确认结果应更新本文件与 README。

| 事项 | 现状/风险 | 处理计划 |
| --- | --- | --- |
| ClashBox 仓库的 LICENSE/COPYING | 本地参考快照中未发现许可证文件，上游条款未核实；不能断言其采用 GPL-3.0 | 获取并核对上游许可证原文与版本；在确认前不把“GPL-3.0 已兼容”写为事实 |
| ClashBox 后端 core（历史测试包内核）的许可证与对应源码获取方式 | 该二进制为预编译产物，本仓库无其源码，无法提供对应源码 | 仅作本地记录，不再分发该 .so；如未来需要分发，先取得明确许可与源码 |
| 部分图标/占位图/UI 资源来源 | 来源与授权未逐项记录 | 逐项确认来源；无法确认的替换为自绘或可确认许可素材 |
| 传递依赖许可证 | 仅核对了主要依赖，未覆盖全部 Go/npm 传递依赖 | 发布前按依赖清单复核；本文件按“以上游声明为准”处理 |
| 公开源码构建产物与历史测试包的差异 | 两者是不同构建，行为与字节均不保证一致 | 由构建验证记录补充（见 docs/build.md 验证节） |
| 发布标签与源码版本 | `v0.2.0` 标签对应构建 1000004，main 源码为 1000009，无 1000009 标签 | 历史标签保持不动，仅记录并加未来检查，见 [发布标签说明](docs/notes/release-tags.md) |

## 安全与签名材料

本仓库不跟踪签名证书、密钥库或口令，也不在 CI 中保存任何签名凭据；模板
`build-profile.example.json5` 的 `signingConfigs` 为空。历史调试签名材料可能存在的风险与
轮换步骤见 [签名材料风险与轮换清单](docs/security/signing-credential-rotation.md)。当前没有
证据表明私钥已泄露，文档不应作相反表述。提交前可运行只读检查：

```bash
./scripts/check-no-secrets.sh
```

本文件随源码更新；如发现许可证或来源证据，请通过仓库 issue 说明，以便更正。
