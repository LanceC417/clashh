# 内核来源与可复现构建证据

本文记录 ClashH 仓库中**两个不同来源的内核产物**，以及公开源码为什么不能复现历史测试包中的 libflclash.so。所有结论都来自本仓库公开源码、本地构建产物与二进制元数据的只读检查；文中不含签名材料、口令或真实订阅信息。

相关文档：docs/build.md（公开源码构建步骤）、NOTICE.md（许可与待确认事项）、docs/notes/release-tags.md（标签与版本对应）、docs/guide/verification-status.md（验证状态）。

## 摘要

1. 历史测试 HAP（versionCode 1000009）内的 libflclash.so 是 **ClashBox 的 Go module core 预编译产物**（commit a32f039937268d14ffc9a77829b75124da6e369b，构建标记 dirty），不是本仓库公开源码构建出来的。
2. 同一构建还有一份未 strip 的本地副本 proxy_core/libs/arm64-v8a/libflclash.so；两者 BuildID 相同，只是 strip 与未 strip 的区别。
3. 本仓库公开源码的内核 recipe 是 **mihomo f295ba6 + kernel/patches**，Go module 为 clashh/core，与 ClashBox core 的 module path、mihomo 提交、构建标签都不同，**无法复现上述二进制**。
4. 公开源码应独立构建自己的内核；构建产物不保证与历史测试包字节一致或行为完全一致，需自行测试。
5. ClashBox 后端与本地参考快照的许可证证据**尚未确认**。NOTICE 中此前单方面写作 GPL-3.0 的表述已改为待确认，不能当作已满足 GPL 义务的依据。

## 1. 两个内核产物的元数据

| 项目 | 历史测试 HAP 内的 libflclash.so | 本地 proxy_core/libs/arm64-v8a/libflclash.so |
| --- | --- | --- |
| 大小 | 59,612,976 字节 | 104,724,480 字节 |
| SHA-256（前 8 位） | 6ea789b2 | 651f88c6 |
| ELF 状态 | stripped | with debug_info, not stripped |
| Go BuildID | wSJNJK-dZQcXwZQr6Mf5/xI0J8flBq1nKy_3l2AIb/KXk9-gqveSRUiPQfs0cn/_JR5AVnn1rqLHL0CcPh7 | 同左 |
| 来源 | 由 ClashBox core 预编译产物打包进 HAP | 同一构建的未 strip 副本 |

BuildID 相同说明两者是同一构建；大小差异来自 strip，而不是不同版本。

> 说明：2026-12-10 审计构建后，工作区 `proxy_core/libs/arm64-v8a/libflclash.so` 已替换为本仓库
> 公开源码构建的新产物；上表第二列的历史未 strip 副本（104,724,480 字节）已备份到
> `/tmp/clashh-prebuilt-libflclash.so`，仅作本地对照，不进入仓库、不参与分发。

## 2. go version -m 证据

对上述 libflclash.so 执行 go version -m（只读），关键字段如下：

| 字段 | 值 |
| --- | --- |
| main module path | core |
| mod | core v0.0.0-20260705151905-a32f03993726+dirty |
| go version | devel go1.24-3fd06624ca |
| GOOS / GOARCH | linux / arm64 |
| buildmode | c-shared |
| gcflags | all=-N -l |
| build tags | ohos,with_gvisor |
| CGO_ENABLED | 1 |
| vcs.revision | a32f039937268d14ffc9a77829b75124da6e369b |
| vcs.modified | true |

说明：

- module path 是 core，commit a32f039 与 ClashBox 仓库的 core 模块对应。ClashBox 的 README 明确说明“改版的后端部分暂不开源”，本地 ClashBox 参考快照也不包含该后端的完整源码。
- GOOS=linux、tags 含 with_gvisor、gcflags 全禁用优化（-N -l）是“预编译 + 便于排查”的构建特征（推断），与仓库公开源码当前记录的历史构建脚本参数不同。
- go1.24 devel 推测由 go-ohos 工具链的某个开发版构建（仅依据 go version 字段，未进一步验证），构建元数据无法由公开源码直接复刻。

## 3. HAP 打包引用证据

检查对象是本地历史构建产物（只读）：

- entry/build/default/outputs/default/entry-default-signed.hap，107,755,065 字节，构建时间 2026-12-10 01:51；
- 未签名包 107,213,164 字节；
- HAP 内 module.json：versionName 0.2.0、versionCode 1000009、bundleName com.clashh.app；
- pack.info：compatible 23、target 26、deviceType phone/tablet/2in1，ClashCard 尺寸 1*2 与 2*2。

打包引用路径与哈希：

| 检查项 | 结果 |
| --- | --- |
| HAP 内路径 | libs/arm64-v8a/libflclash.so |
| 长度 | 59,612,976 字节，与历史测试包中的 lib 相同 |
| SHA-256 | 6ea789b22d4aec97ca2ab3f35a481075eff0e4d1a89dc26de82c4ded45ab3dc5 |
| 与 /tmp 下 stripped 副本比较 | 完全一致 |

因此可以确认：历史 HAP 打包引用的就是 libs/arm64-v8a/libflclash.so，并且其内容就是 ClashBox core 预编译产物，而不是“公开源码 + mihomo f295ba6”构建出来的内核。

注意：构建系统可能在打包阶段对原生库做 strip，校验时不能只看文件大小或 SHA-256；应以 BuildID 或 go version -m 判断是否为同一构建。公开源码重新构建后，HAP 内的库也应满足“构建元数据与本地产物一致”。

## 4. 公开源码与历史二进制的关系

| 对比项 | 历史测试包内核 | 本仓库公开源码构建 |
| --- | --- | --- |
| Go module | core（ClashBox） | clashh/core |
| 内核源码 | ClashBox core（后端未开源） | mihomo f295ba6da4928af24f6f4c15f732e728b045db0a + kernel/patches |
| 构建系统 | 预编译产物（go1.24 devel 工具链） | 本仓库 build.sh + go-ohos |
| 构建标签 | ohos,with_gvisor | ohos,with_gvisor（已按该配方构建验证；源码与 module 不同） |
| 能否复现历史二进制 | — | 不能；公开源码是独立实现/独立构建 |

公开源码的 Go 封装层与 ClashBox 的 NAPI 契约曾经不一致：公开封装缺少 startListener、stopListener、setFdMap 导出，startTun 未使用回调；git log -S 显示这些实现从未出现在本仓库历史中。2026-12-10 已按公开源码独立补齐并完成构建（见 docs/architecture/overview.md 的“NAPI 契约”与 docs/build.md 的验证表）。补齐后构建出的内核仍与历史预编译二进制不是同一构建，行为与细节需自行测试。

### 4.1 2026-12-10 公开源码独立构建记录

| 项目 | 工作树构建 | ASCII 路径干净副本构建（用于 HAP） |
| --- | --- | --- |
| 产物 | `proxy_core/libs/arm64-v8a/libflclash.so` | 干净副本同名路径 |
| 大小 | 110,072,528 字节 | 109,994,544 字节 |
| SHA-256 | `1f3aff5f369ed306f5e1311a84230ba7ce3acc440e6231b92c040dda80a5e7e6` | `74a4ca8663cf2f3ceeed1d9c8a0761d58f0187810f930062b56bdfd4255debb2` |
| Go BuildID | `m94m0Bp77DzdT7g4ugsK/9-aPqBmM-sfHC5spoiO5/Rk8Cm4OTrV4e2GBz_5GP/XziBg7EPPPRrDwA1rQDH` | `9Ui8Upg1imqTA4vyGb2k/-5EqsJEeYVatsSuiXCMX/dPF_glYfRUOXeJi-z8e9/bFoUYglbaRRqnwbPOsNJ` |
| 用途 | 工作树本地产物 | 打包进 HAP：HAP 内 strip 副本 62,725,968 字节、sha256 `c053de5b...`，BuildID 与上一列一致 |

两列源码与构建参数相同，但未使用 `-trimpath`，绝对路径进入调试信息，因此不同目录构建的字节
不同；这不代表源码不同，也不能据此复现历史预编译二进制。hvigor 拒绝中文工程路径
（`00306003 INVALID_PROJECT_PATH`），所以 HAP 验证在 ASCII 路径副本完成，项目未搬家。

### 4.2 从零初始化复现（2026-12-10）

在 `/tmp/clashh-initcheck` 中只放 `proxy_core/src/flclash` 源码与 `kernel/`，**不含**
`mihomo/`、`core/`，按 docs/build.md 的公开步骤执行：

1. `./init_core.sh` 退出码 0：从 GitHub 拉取锁定提交 `f295ba6da4928af24f6f4c15f732e728b045db0a`，
   应用 `0001-request-notify.patch`，校验 `DefaultRequestNotify`，`core` HEAD 为 `f295ba6`；
2. `./build.sh arm64` 退出码 0，产物 109,996,320 字节、sha256
   `183016d370fc1f0b6ef93c59dc32f519a76fc98b123fabba34a864b82ad65c84`、Go BuildID
   `6wwMHjmh9JesX9sc41pe/6BGB0st8AF4ITO9vpfA9/LT7VtvPKrIpGId_0AGRE/jPWoVHBynEr2nZ7CxKGe`。

这证明公开源码 + 锁定上游 + 补丁可以在没有本地参考源码的情况下独立构建。期间发现并修复了
`build.sh` 的前置检查缺陷：旧脚本错误地要求仓库根存在 `mihomo/`，现已改为检查 `core/`，
fresh clone 按文档即可构建。

## 5. 许可证证据状态

- 本地 ClashBox 参考快照中没有 LICENSE 或 COPYING 文件。
- ClashBox 上游 README 声明后端暂不开源，因此即使前端/封装部分采用某许可证，也不能据此推断 core 二进制的许可状态。
- 历史 HAP 中的 libflclash.so 来源于该未开源后端，其对应源码获取方式、许可证与再分发条件**均未确认**。
- 本仓库不分发该预编译 .so，也不把它作为公开构建的可选输入。如果未来要分发历史测试包或其内核，必须先确认后端许可证并取得对应源码，否则不要发布。
- NOTICE.md 已把相关表述降级为“许可证证据待确认”，并列入待确认清单。

## 6. 对文档与发布的约束

- 不得宣称“本仓库发布的安装包基于 mihomo 内核”——历史测试包内核来自 ClashBox core，公开源码构建的内核来自 mihomo。
- 不得宣称历史测试包的内核可由公开源码复现，也不得提供“对应源码包”来覆盖它；scripts/package-kernel-source.sh 只适用于用公开源码自行构建的产物。
- 不得宣称已满足 ClashBox 相关的 GPL 义务；待许可证证据确认后再补充。
- 对外说明时统一使用“历史测试构建（预编译内核）”与“公开源码独立构建”两个概念，见 docs/build.md。

## 7. 复核命令（只读、无网络）

```bash
# 1) 对比历史 HAP 内核与历史未 strip 副本（两文件均已不在工作树，需先准备）
shasum -a 256 /tmp/hap-libflclash.so /tmp/clashh-prebuilt-libflclash.so

# 2) 查看历史内核构建元数据（main module、go version、tags、gcflags、vcs.revision）
go version -m /tmp/hap-libflclash.so
go version -m /tmp/clashh-prebuilt-libflclash.so

# 3) 查看历史内核 ELF 状态与 BuildID（file 输出中的 BuildID=）
file /tmp/hap-libflclash.so /tmp/clashh-prebuilt-libflclash.so

# 4) 确认新构建的 NAPI 注册入口导出（具体方法名通过 JS 入口注册，不是 ELF 符号）
nm -D --defined-only proxy_core/libs/arm64-v8a/libflclash.so | grep InitializeModule

# 5) 检查历史 HAP 的打包引用与内容（只读解包到管道）
unzip -l entry/build/default/outputs/default/entry-default-signed.hap | grep libs/arm64-v8a/libflclash.so
unzip -p entry/build/default/outputs/default/entry-default-signed.hap libs/arm64-v8a/libflclash.so | shasum -a 256
```

## 8. 待确认清单

| 事项 | 当前状态 | 说明 |
| --- | --- | --- |
| ClashBox core 的许可证 | 待确认 | 本地快照无 LICENSE/COPYING；后端未开源声明 |
| ClashBox core 对应源码获取方式 | 待确认 | 未联系上游、未取得授权，不得对外分发 |
| 历史测试包内的 libflclash.so 再分发条件 | 待确认 | 仓库不分发；发布前必须解决 |
| 后端代码复用边界 | 待确认 | 公开封装与 ClashBox 封装的继承关系需在取得许可证据后再界定 |
| 公开源码独立构建产物 | 已在本轮构建并核对 HAP 引用（2026-12-10） | 另在无 `mihomo/`/`core/` 的隔离目录经 `init_core.sh` 从锁定上游初始化后独立构建成功；见 docs/build.md“本轮验证结果”与本文 §4.2。真机行为仍未验证 |
