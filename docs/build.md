# 从源码构建与运行

本指南适用于 `feat/desktop-adaptation` 鸿蒙电脑开发者预览（v0.2.1 / 1000013，API 26 PC / 2in1）。手机/平板主线指南见 [main](https://github.com/LanceC417/clashh/blob/main/docs/build.md)。

本指南介绍如何初始化锁定版本的 mihomo 内核、编译 `libflclash.so`，使用 DevEco Studio 构建并安装 ClashH。

> 项目只发布源码，不提供预编译 HAP 或内核文件。请按[内核版本与补丁](../kernel/README.md)中的说明构建，不使用来源不明的旧二进制文件。
>
> 需要命令行构建、复用已配置签名、安装与真机校验时，见[从 0 到真机自动安装](guide/zero-to-device-install.md)。

## 1. 环境要求

| 依赖 | 要求 | 说明 |
| --- | --- | --- |
| 操作系统 | macOS（Apple Silicon 或 Intel）或 Linux x86_64 | 本文命令以 POSIX shell 为例 |
| [DevEco Studio](https://developer.huawei.com/consumer/cn/deveco-studio/) | 支持 API 26 的版本 | 提供 HarmonyOS SDK、NDK 与 hvigor |
| HarmonyOS SDK | `compatibleSdkVersion 6.1.0(23)`、`targetSdkVersion 26.0.0` | 见 `build-profile.example.json5` |
| HarmonyOS NDK | 随 DevEco 提供 | 提供 OHOS clang、sysroot 与 libc |
| go-ohos | OpenHarmony SIG Go 工具链（Go 1.24.5，见内核 README 固定提交） | 需能以 `go-ohos` 命令调用；支持 arm64 |
| Git | 任意较新版本 | 初始化内核时需要访问 GitHub |
| Python | Python 3 | 生成鸿蒙 TUN 编译时的依赖 overlay |
| 测试设备 | HarmonyOS 7 API 26 ARM64 PC / 2in1（模拟器可用于界面及本地代理） | 物理设备验收仍必需；模拟器不证明真实 TUN 路由 |

go-ohos 的获取与安装以 OpenHarmony SIG Go 发布说明为准。遇到工具链兼容问题，请与构建脚本要求核对。

## 2. 获取源码并初始化内核

```bash
git clone --branch feat/desktop-adaptation https://github.com/LanceC417/clashh.git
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

以下命令在上一节的 `clashh/proxy_core/src/flclash` 目录中执行。

```bash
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
- 构建成功后请按下一节核对实际内核产物。

从仓库根目录运行（仅对当前源码重新构建的产物记录）：

```bash
python3 scripts/check-desktop-native-artifact.py --record
python3 scripts/check-desktop-native-artifact.py
```

桌面桥使用新的 NAPI 日志轮询和 Provider 更新方法，禁止复用旧预编译库。

## 4. 校验产物

从 `clashh/proxy_core/src/flclash` 目录执行：

```bash
SO=../../libs/arm64-v8a/libflclash.so

file "$SO"                          # 应为 ELF 64-bit LSB shared object, ARM aarch64
go version -m "$SO"                 # 查看 Go 构建元数据
nm -D --defined-only "$SO" | grep InitializeModule
```

`go version -m` 中应能核对：主模块为 `clashh/core`、`GOOS=linux`、`GOARCH=arm64`、
`-buildmode=c-shared`、构建标签包含 `ohos` 与 `with_gvisor`，以及 mihomo 相关依赖的版本。
`InitializeModule` 是 Go 侧注册给 ArkTS 的入口；`startListener`、`stopListener`、
`startTun` 等方法名在 JS 入口注册，通常不是 ELF 动态符号，不要仅凭 `nm` 判断契约是否齐全。

如需校验最终 HAP 中的内核，从仓库根目录取出其中的文件：

```bash
unzip -l entry/build/development/outputs/default/entry-default-signed.hap | grep libflclash.so
unzip -p entry/build/development/outputs/default/entry-default-signed.hap \
  libs/arm64-v8a/libflclash.so > /tmp/hap-libflclash.so
go version -m /tmp/hap-libflclash.so
```

打包工具可能 strip 产物，sha256 与本地产物不同不代表是不同构建；应以 BuildID、`go version -m`
的构建元数据与模块信息判断。

## 5. 用 DevEco Studio 构建并运行

1. 用 DevEco Studio 打开仓库根目录 `clashh/`；
2. 仅当 `build-profile.json5` 不存在时从 `build-profile.example.json5` 复制（已被 `.gitignore` 忽略），不要覆盖原有签名配置；
3. 在 **File → Project Structure → Signing Configs** 配置自动签名或导入本地调试证书，
   本机签名配置可由 DevEco 保存到忽略的 `.sign/sign-config.json5` 或 `build-profile.json5`。真机必须选择 `development + debug` 并绑定调试 Profile；市场包使用 `default + release` 并绑定独立发布 Profile；
4. 等待依赖同步完成，选择 `entry`，点击 **Run**；
5. 选择 API 26 PC / 2in1 目标设备。首次同意隐私政策后，在「配置」导入测试配置并设为当前；在「概览」选择 TUN 或本地代理。TUN 需系统 VPN 授权，本地代理需要目标应用主动使用回环端口。

**注意版本冲突**：本分支仍为 v0.2.1 / 1000013，共用 com.clashh.app；手机主线 v0.3.1 / 1000014，不能强行降级。独立测试环境优先，不卸载个人数据。

签名材料只保留在本机，不要提交。提交前可运行只读检查：

```bash
./scripts/check-no-secrets.sh
```

## 6. 开发者检查

```bash
# 从仓库根目录，使用 Node.js 24
node --test tools/*.test.mjs scripts/privacy-policy.test.mjs
python3 scripts/check-privacy-policy.py
python3 scripts/check-desktop-native-artifact.py
bash scripts/check-no-secrets.sh
```

脚本回归和 HAP 构建不代替真机网络验证。实际使用前应在自己的设备上完成系统 VPN 授权与连接测试。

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

## GitHub Release 安装包与签名

GitHub 提供未签名 HAP（开发者调试构建）和 APP（发布构建容器）以及 SHA-256、对应内核源码。未签名 HAP 不能直接在 HarmonyOS 商用真机安装；开发者应使用自己的证书及包含目标设备 UDID 的调试 Profile 重新签名，或从对应标签源码通过 DevEco Studio 自动签名、Run 安装。不要分享私钥、证书配置、Profile 或账号令牌；不同签名的同包名应用不能直接覆盖，切换前备份。正式市场 APP 签名仅供上传与审核，不作为通用侧载文件。

## 分发与许可证

- 公开源码内核为 mihomo（GPL-3.0）+ 本项目补丁；分发由公开源码构建的 HAP 时，需在同一 Release
  提供对应源码：

  ```bash
  ./scripts/package-kernel-source.sh <版本号>
  ```

  该脚本的产物范围、边界与待确认事项见 [NOTICE.md](../NOTICE.md) 与
  [kernel/README.md](../kernel/README.md)。
- 旧的第三方预编译内核不在本源码包范围内，不应重新分发。
- 只使用自己的本地调试签名，不提交证书、密钥库或签名配置。历史签名配置风险及来源声明见 [NOTICE.md](../NOTICE.md)。
