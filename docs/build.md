# 从源码构建与运行

本文档给出**公开源码**的可复现构建步骤：初始化锁定版本的内核、编译 `libflclash.so`、校验产物、
用 DevEco Studio 构建并安装 HAP。文末的[本轮验证结果](#历史构建验证2026-12-10)记录 2026-12-10 实际执行的命令与结果；
未执行或未确认的项目在表中明确标注。

> 仓库只发布源码，不提供预编译 HAP 或 `libflclash.so`。历史测试包（versionCode 1000009）中的
> 内核是预编译的 ClashBox core，与本流程构建出的内核是不同构建；详见
> [内核来源与可复现构建证据](notes/kernel-provenance.md)。

## 1. 环境要求

| 依赖 | 要求 | 说明 |
| --- | --- | --- |
| 操作系统 | macOS（Apple Silicon 或 Intel）或 Linux x86_64 | 本文命令以 POSIX shell 为例 |
| [DevEco Studio](https://developer.huawei.com/consumer/cn/deveco-studio/) | 支持 API 26 的版本 | 提供 HarmonyOS SDK、NDK 与 hvigor |
| HarmonyOS SDK | `compatibleSdkVersion 6.1.0(23)`、`targetSdkVersion 26.0.0` | 见 `build-profile.example.json5` |
| HarmonyOS NDK | 随 DevEco 提供 | 提供 OHOS clang、sysroot 与 libc |
| go-ohos | OpenHarmony SIG Go 工具链（Go 1.22 或项目实际使用版本） | 需能以 `go-ohos` 命令调用；支持 arm64 |
| Git | 任意较新版本 | 初始化内核时需要访问 GitHub |
| Python | Python 3 | 生成鸿蒙 TUN 编译时的依赖 overlay |
| 测试设备 | HarmonyOS ARM64 真机（可选） | VPN/TUN 只能在真机验证；模拟器不足以验证 VPN |

go-ohos 的获取与安装以 OpenHarmony SIG Go 发布说明为准。版本不一致时以本项目实际构建使用的
工具链版本为准，并在[验证结果](#历史构建验证2026-12-10)中记录。

## 2. 获取源码并初始化内核

```bash
git clone https://github.com/LanceC417/clashh.git
cd clashh/proxy_core/src/flclash
./init_core.sh
```

`init_core.sh` 会：

1. 读取 `kernel/upstream.sh` 中的锁定提交；
2. 在 `core/` 执行 `git init`，从 GitHub 拉取 mihomo `Alpha` @ `f295ba6`，必要时回退到分支后
   checkout 锁定提交；
3. 依次应用 `kernel/patches/*.patch`；
4. 校验 `core/tunnel/statistic/request_notify.go` 中存在 `DefaultRequestNotify`。

`core/` 已存在（包括软链）时脚本跳过。无网络或想用本地参考源码时可改用：

```bash
# 需要仓库根的 mihomo/ 已有锁定版本且已包含补丁
./init_core.sh local
```

## 3. 编译内核

```bash
cd proxy_core/src/flclash
export OHOS_NATIVE_HOME=/path/to/DevEco-Studio/sdk/default/openharmony/native
export GO_OHOS=/path/to/go-ohos        # 或已加入 PATH 的 go-ohos
./build.sh arm64
```

默认参数即 arm64，可省略。环境变量说明：

| 变量 | 默认值/说明 |
| --- | --- |
| `OHOS_NATIVE_HOME` | `/Applications/DevEco-Studio.app/Contents/sdk/default/openharmony/native`；指向 NDK 目录，内含 `llvm/` 与 `sysroot/` |
| `GO_OHOS` | `go-ohos`；go-ohos 可执行文件路径 |

输出为 `proxy_core/libs/arm64-v8a/libflclash.so`。`build.sh` 实际使用的构建配方如下：

| 参数 | 值 |
| --- | --- |
| `GOOS` / `GOARCH` | `linux` / `arm64` |
| `CGO_ENABLED` | `1` |
| CC | OHOS clang，`--target=aarch64-linux-ohos`，sysroot 指向 NDK |
| 构建模式 | `-buildmode=c-shared` |
| 构建标签 | `-tags "ohos with_gvisor"` |
| 调试信息 | `-gcflags="all=-N -l"`，不 strip |
| 输出 | `proxy_core/libs/arm64-v8a/libflclash.so` |

说明：

- 这里使用 `GOOS=linux` 交叉编译到鸿蒙（内核以 Linux ABI 运行），由 go-ohos 工具链与 OHOS NDK
  提供目标平台的 C 运行时；标准 Go 的 `linux/arm64` 配置不能直接替代。
- `with_gvisor` 启用 gvisor 网络栈，`ohos` 启用应用侧鸿蒙适配；二者需同时存在。
- 构建脚本用临时 Go overlay 适配鸿蒙 VPN API 返回的已知虚拟网卡描述符：gVisor 不再对这类已知类型的描述符执行额外的套接字类型探测。其他描述符仍走原来的检测；运行时权限和读写校验不变。标准缓存与依赖文件不被修改。
- 该配方是本轮**计划并执行**的构建方式，构建记录见文末验证结果；最新验收范围见[验证状态](guide/verification-status.md)。

## 4. 校验产物

```bash
cd proxy_core/src/flclash
SO=../../libs/arm64-v8a/libflclash.so

file "$SO"                          # 应为 ELF 64-bit LSB shared object, ARM aarch64
go version -m "$SO"                 # 查看 Go 构建元数据
nm -D --defined-only "$SO" | grep InitializeModule
```

`go version -m` 中应能核对：主模块为 `clashh/core`、`GOOS=linux`、`GOARCH=arm64`、
`-buildmode=c-shared`、构建标签包含 `ohos` 与 `with_gvisor`，以及 mihomo 相关依赖的版本。
`InitializeModule` 是 Go 侧注册给 ArkTS 的入口；`startListener`、`stopListener`、
`startTun` 等方法名在 JS 入口注册，通常不是 ELF 动态符号，不要仅凭 `nm` 判断契约是否齐全。

如需与历史测试包中的 `libflclash.so` 对比，先取出 HAP 内文件：

```bash
unzip -l entry/build/default/outputs/default/entry-default-signed.hap | grep libflclash.so
unzip -p entry/build/default/outputs/default/entry-default-signed.hap \
  libs/arm64-v8a/libflclash.so > /tmp/hap-libflclash.so
go version -m /tmp/hap-libflclash.so
```

打包工具可能 strip 产物，sha256 与本地产物不同不代表是不同构建；应以 BuildID、`go version -m`
的构建元数据与模块信息判断。历史 HAP 的证据记录见
[内核来源与可复现构建证据](notes/kernel-provenance.md)。

## 5. 用 DevEco Studio 构建并运行

1. 用 DevEco Studio 打开仓库根目录 `clashh/`；
2. 将 `build-profile.example.json5` 复制为 `build-profile.json5`（已被 `.gitignore` 忽略）；
3. 在 **File → Project Structure → Signing Configs** 配置自动签名或导入本地调试证书，
   DevEco 会把 `signingConfigs` 写回 `build-profile.json5`；
4. 等待依赖同步完成，选择 `entry`，点击 **Run**；
5. 首次打开配置页导入配置并启用，回到首页点击连接，按系统提示授予 VPN 权限。

签名材料只保留在本机，不要提交。提交前可运行只读检查：

```bash
./scripts/check-no-secrets.sh
```

## 6. 本地验证范围

| 项目 | 本轮状态 |
| --- | --- |
| 公开源码内核构建 | 已执行（2026-12-10，见下节） |
| HAP 构建与打包引用 | 已执行（ASCII 路径干净副本，见下节） |
| 真机安装与启动 | 未验证 |
| VPN 授权与连接、TUN/系统代理 | 未验证 |
| IPv6 | 未纳入；是否直连未证实 |
| 桌面卡片、API 26 材质/沉浸光感 | 代码层/模拟器检查，未做真机验证 |

完整状态与后续建议见 [验证状态与已知边界](guide/verification-status.md)。

## 历史构建验证（2026-12-10）

> 下表只记录实际执行过的命令与结果。**未执行或未确认的项明确写“未验证/未执行”**，不把“预期”
> “应当”当作结果。HAP 构建因 hvigor 拒绝中文工程路径，使用 ASCII 路径的干净副本；项目本身没有
> 搬家。完整状态见 [验证状态](guide/verification-status.md)。

| 项目 | 记录 |
| --- | --- |
| 构建日期/操作者 | 2026-12-10，本地审计会话（macOS Apple Silicon） |
| go-ohos 版本 / DevEco Studio 版本 | go-ohos：go1.24.5 darwin/arm64（`/tmp/go-ohos/go`，由 Go 1.24.5 引导，dist 含 openharmony/arm64）；DevEco Studio 26.0.1（hvigor 6.26.22，Node v24.14.1） |
| 初始化命令与结果 | **已执行隔离验证**（`/tmp/clashh-initcheck`，只复制 `proxy_core/src/flclash` 源码与 `kernel/`，不含 `mihomo/`、`core/`）：`./init_core.sh` 退出码 0，联网拉取锁定提交 `f295ba6da4928af24f6f4c15f732e728b045db0a`，应用 `0001-request-notify.patch`，`core` HEAD 为 `f295ba6`，`DefaultRequestNotify` 校验通过；随后 `./build.sh arm64` 退出码 0，产物 109,996,320 字节、sha256 `183016d370fc1f0b6ef93c59dc32f519a76fc98b123fabba34a864b82ad65c84`、Go BuildID `6wwMHjmh9JesX9sc41pe/6BGB0st8AF4ITO9vpfA9/LT7VtvPKrIpGId_0AGRE/jPWoVHBynEr2nZ7CxKGe`。同时修复了 `build.sh` 旧的前置检查（原先错误地要求仓库根 `mihomo/`，现改为检查 `core/`），fresh clone 按本文步骤可构建。工作树另有本地 `mihomo`（HEAD `e0577bb`，父提交 `f295ba6`，含同一补丁）。 |
| 构建命令 | `cd proxy_core/src/flclash && HOME=/tmp/clashh-home GOCACHE=/tmp/clashh-gocache GOMODCACHE=/tmp/clashh-modcache GO_OHOS=/tmp/go-ohos/go/bin/go OHOS_NATIVE_HOME=/Applications/DevEco-Studio.app/Contents/sdk/default/openharmony/native ./build.sh arm64` |
| 构建退出码 | 0 |
| 产物路径 | `proxy_core/libs/arm64-v8a/libflclash.so` |
| 产物大小 / sha256 | 110,072,528 字节；`1f3aff5f369ed306f5e1311a84230ba7ce3acc440e6231b92c040dda80a5e7e6` |
| `file` 结果 | `ELF 64-bit LSB shared object, ARM aarch64, version 1 (SYSV), dynamically linked, Go BuildID=m94m0Bp77DzdT7g4ugsK/9-aPqBmM-sfHC5spoiO5/Rk8Cm4OTrV4e2GBz_5GP/XziBg7EPPPRrDwA1rQDH, with debug_info, not stripped` |
| `go version -m` 关键字段 | go1.24.5；path `clashh/core`；mod `clashh/core v0.2.1-0.20261209182835-31a0e9473c10+dirty`；`-buildmode=c-shared`；`-tags=ohos,with_gvisor`；`-gcflags="all=-N -l"`；`-ldflags="-X main.Version=Prerelease-Alpha-1-ge0577bb"`；CGO_ENABLED=1；GOOS=linux；GOARCH=arm64；GOARM64=v8.0；vcs.revision=31a0e9473c10f4de90046763b867c826710cc4e7；vcs.modified=true |
| `nm -D --defined-only` 结果 | 112 个导出符号；`T InitializeModule` 与 `_cgoexp_..._InitializeModule` 存在（llvm-nm 检查） |
| NAPI 契约检查（startListener/stopListener/setFdMap/startTun） | Go `init()` 注册 33 个方法；产物字符串含 `startListener`、`stopListener`、`startTun`、`startLog` 等入口名，并已与 `proxy_core/src/main/cpp/types/libflclash/Index.d.ts` 对齐；方法名由 JS 入口注册，不是 ELF 动态符号 |
| HAP 构建命令与退出码 | 因 hvigor 拒绝含中文的工程路径（`00306003 INVALID_PROJECT_PATH`），在 ASCII 路径干净副本 `/tmp/clashh-hapbuild` 执行：`HOME=/tmp/clashh-home DEVECO_SDK_HOME=/Applications/DevEco-Studio.app/Contents/sdk hvigorw --no-daemon --mode module -p product=default assembleHap`；退出码 0，BUILD SUCCESSFUL，41 tasks |
| HAP 内 `libs/arm64-v8a/libflclash.so` 大小/sha256 | 62,725,968 字节；`c053de5bcb2642a1a2c241d12319440e4aa92ecb0b29654e94a6a1a9c01059da`（hvigor 打包时 strip）。**是本次自建内核**，不是历史预编译产物 |
| HAP 打包引用确认方式 | 解包 unsigned HAP 取出 `libs/arm64-v8a/libflclash.so`：`file` 的 Go BuildID `9Ui8Upg1imqTA4vyGb2k/-5EqsJEeYVatsSuiXCMX/dPF_glYfRUOXeJi-z8e9/bFoUYglbaRRqnwbPOsNJ` 与同一干净副本构建的未 strip 内核 BuildID 完全一致；`go version -m` 的 module/tags/GOOS/GOARCH 与源码构建一致；历史 HAP 内核 BuildID 为 `wSJNJK-...`，不同 |
| 安装/启动 | **未验证**（`hdc list targets` 无设备；未安装真机或模拟器） |
| 真机 VPN 连接 | **未验证** |
| 真机 TUN/系统代理 | **未验证** |
| 真机 IPv6 | **未验证**；IPv6 仍未纳入功能范围，是否直连未证实 |
| 备注/异常 | ① 干净副本内核（ASCII 路径）为 109,994,544 字节、sha256 `74a4ca8663cf2f3ceeed1d9c8a0761d58f0187810f930062b56bdfd4255debb2`；与工作树产物因绝对路径/调试信息不同而字节不同（未使用 `-trimpath`），但源码与构建参数相同。② HAP 签名包 111,149,548 字节、未签名包 110,584,873 字节；仅本地构建验证，未发布。③ 本轮 Go 单元测试 `go test .`、`go vet .`、`gofmt -l` 通过；ArkTS 单测 103/103 通过（宿主 mock 环境，非真机）。④ 构建参数与历史预编译内核的 `go version -m` 一致，但源码/module 不同，**不能**复现历史二进制，行为需自行测试。⑤ 隔离目录独立构建的 `go version -m`：`mod clashh/core (devel)`、`-buildmode=c-shared`、`-tags=ohos,with_gvisor`、`-gcflags="all=-N -l"`、`-ldflags="-X main.Version=f295ba6-dirty"`、CGO_ENABLED=1、GOOS=linux、GOARCH=arm64、GOARM64=v8.0；`llvm-nm` 导出 `InitializeModule`，产物字符串含 `startListener`/`stopListener`/`setFdMap`/`startTun`。 |


## 排错

| 现象 | 可能原因与处理 |
| --- | --- |
| `init_core.sh` 拉取失败 | 网络无法访问 GitHub；改用 `./init_core.sh local` 或手动准备 `core/`。确认 `kernel/upstream.sh` 的提交存在 |
| 补丁应用失败 | `core/` 不是锁定提交，或已有本地修改；删除 `core/` 后重新初始化 |
| 找不到 `go-ohos` | 未安装或未加入 PATH；设置 `GO_OHOS` 指向可执行文件 |
| 找不到 `clang` / NDK | `OHOS_NATIVE_HOME` 未指向 SDK 的 `native` 目录（应包含 `llvm`、`sysroot`） |
| 编译报 `napi/native_api.h` 缺失 | NDK 未正确安装，或 `CGO_CFLAGS` 的 sysroot 路径错误 |
| HAP 运行提示找不到 `libflclash.so` | 未先构建内核；确认产物在 `proxy_core/libs/arm64-v8a/` 且被模块引用 |
| 连接卡在“连接中” | 检查 VPN 授权是否完成、内核是否启动失败；参见架构文档与日志 |
| `go version -m` 显示的 GOOS/标签不符合预期 | build.sh 未按上文配方执行，或使用了陈旧的产物；清理后重新构建 |

## 分发与许可证

- 公开源码内核为 mihomo（GPL-3.0）+ 本项目补丁；分发由公开源码构建的 HAP 时，需在同一 Release
  提供对应源码：

  ```bash
  ./scripts/package-kernel-source.sh <版本号>
  ```

  该脚本的产物范围、边界与待确认事项见 [NOTICE.md](../NOTICE.md) 与
  [kernel/README.md](../kernel/README.md)。
- 历史测试包（1000009）中的预编译内核不包含在该源码包内，且本仓库不提供其对应源码；不要分发
  该预编译 `.so`。
- 签名材料与凭据风险见[签名材料风险与轮换清单](security/signing-credential-rotation.md)。
