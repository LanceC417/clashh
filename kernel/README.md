# kernel

本目录记录**公开源码构建**所用的内核版本锁定、补丁与源码打包方式。内核源码不直接提交到仓库。

## 先分清两种内核

| 来源 | 说明 | 是否在本仓库构建 |
| --- | --- | --- |
| 公开源码内核 | [mihomo](https://github.com/MetaCubeX/mihomo) 锁定提交 + 本项目补丁，与 `proxy_core/src/flclash` 封装一起编译为 `libflclash.so` | 是，`./build.sh arm64` |
| 历史测试包内核（versionCode 1000009） | 预编译的 ClashBox core（Go module `core`，commit `a32f039`），本仓库无其源码，也无法复现 | 否 |

公开源码构建**不能**复现历史测试包里的 `libflclash.so`，两者行为不保证一致。来源证据、BuildID
与 `go version -m` 记录见 [docs/notes/kernel-provenance.md](../docs/notes/kernel-provenance.md)。
本仓库只发布源码，不分发上述任何一种编译产物。

## 目录与生成物

| 路径 | 说明 |
| --- | --- |
| `proxy_core/src/flclash/core/` | `./init_core.sh` 生成的构建用源码（锁定提交 + 补丁），不提交 |
| `mihomo/` | 本地 mihomo `Alpha` 参考源码（不跟踪）；`./init_core.sh local` 会把 `core/` 链接到它 |
| `upstream.sh` | 内核版本锁定（仓库、分支、提交） |
| `patches/` | 本项目对 mihomo 的补丁 |

`libflclash.so` 由 mihomo 内核与 `proxy_core/src/flclash` 封装一起编译。mihomo 以 GPL-3.0 发布，
本目录同时用于保证“对应源码”可复现并可供分发。

## 版本锁定

| 项 | 值 |
| --- | --- |
| 上游仓库 | <https://github.com/MetaCubeX/mihomo> |
| 分支 | `Alpha` |
| 提交 | `f295ba6da4928af24f6f4c15f732e728b045db0a` |
| 补丁 | `patches/0001-request-notify.patch` |

补丁内容：在 `tunnel/statistic` 增加 `RequestNotify` 回调，供没有 HTTP Controller 的原生客户端
记录“请求记录”页面数据（9 行，2 个文件）。

## 初始化源码

```bash
cd proxy_core/src/flclash
./init_core.sh          # 克隆锁定提交并应用 kernel/patches/ 下的补丁
```

`./init_core.sh` 需要访问 GitHub（`git fetch` 锁定提交，失败时回退到 `Alpha` 分支再 checkout）。
成功后会在 `core/tunnel/statistic/request_notify.go` 中检查 `DefaultRequestNotify` 是否存在。

`./init_core.sh local` 不联网，改为把 `core/` 链接到仓库根的 `mihomo/`，用于本地开发调试；
需要自行保证该源码已包含补丁。

## 构建

前置条件：DevEco Studio（API 26 / 26.0.0 SDK 与 NDK）、go-ohos 工具链。完整环境与排错见
[docs/build.md](../docs/build.md)。

```bash
cd proxy_core/src/flclash
export OHOS_NATIVE_HOME=/path/to/DevEco-Studio/sdk/default/openharmony/native
export GO_OHOS=/path/to/go-ohos
./build.sh arm64
# 产物：proxy_core/libs/arm64-v8a/libflclash.so
```

本轮采用的构建配方（`build.sh` 以仓库实际内容为准）：

| 参数 | 值 |
| --- | --- |
| GOOS / GOARCH | `linux` / `arm64` |
| CGO | `CGO_ENABLED=1`，CC 为 OHOS clang（`--target=aarch64-linux-ohos` + sysroot） |
| 构建模式 | `-buildmode=c-shared` |
| 构建标签 | `-tags "ohos with_gvisor"` |
| 调试信息 | `-gcflags="all=-N -l"`，不 strip |

该配方本轮已**实际执行**：构建退出码 0；产物大小/sha256、BuildID、`go version -m` 与 HAP
打包引用核对见 [docs/build.md](../docs/build.md) 的“本轮验证结果”。真机安装、VPN/TUN 与 IPv6
仍未验证。

## 验证产物

```bash
file proxy_core/libs/arm64-v8a/libflclash.so
go version -m proxy_core/libs/arm64-v8a/libflclash.so
nm -D --defined-only proxy_core/libs/arm64-v8a/libflclash.so | grep InitializeModule
```

NAPI 方法名（如 `startListener`、`stopListener`、`setFdMap`、`startTun`）通过 JS 入口注册，
通常不体现为 ELF 动态符号，因此以 `InitializeModule` 与 `go version -m` 的构建元数据为准。
如需确认 HAP 内实际引用的内核，用 `unzip -l` 检查 `libs/arm64-v8a/libflclash.so`，并用
`unzip -p` 取出后比较 BuildID / `go version -m`；hvigor 可能 strip 产物，sha256 与本地未 strip
文件不同不代表是不同构建。

## 升级内核

1. 在本地 mihomo 仓库把补丁 rebase 到新版本；
2. 修改 `upstream.sh` 中的 `MIHOMO_COMMIT`；
3. 重新导出补丁：`git format-patch -1 <新提交> --stdout > kernel/patches/0001-request-notify.patch`；
4. 初始化、完整构建一次，并验证请求记录、VPN/TUN 等受影响功能（真机验证范围见
   [验证状态](../docs/guide/verification-status.md)）。

## 发布源码包

GPL-3.0 要求分发编译产物时提供对应源码。若分发**公开源码构建**的 HAP，发版时执行：

```bash
./scripts/package-kernel-source.sh <版本号>
```

生成 `dist/clashh-kernel-src-<版本号>.tar.gz`（含锁定提交的 mihomo 源码、补丁、`proxy_core`
封装与构建脚本），与 HAP 上传到同一个 Release。

**边界**：该源码包不包含、也不适用于历史测试包（1000009）中的预编译 ClashBox core；详见
[NOTICE.md](../NOTICE.md) 与 [内核来源说明](../docs/notes/kernel-provenance.md)。

## 许可证状态

mihomo 采用 GPL-3.0，其源码与补丁随本仓库/源码包提供。ClashBox 及其后端 core、部分 UI 资源的
许可证证据尚未确认，不能作为已满足义务的依据；待确认清单见 [NOTICE.md](../NOTICE.md)。
