# 从 0 到真机安装：自动构建、签名与安装指南（开发者命令行参考）

> 面向需要在本机完成「克隆源码 → 准备工具链 → 编译内核 → 构建 HAP → 自动签名 → 安装到 HarmonyOS 真机」的模型与自动化脚本。
> 本文记录已实际验证的流程与踩坑点；命令以 macOS + DevEco Studio 26.0.1（SDK 26.0.1 / hvigor 6.26.22）为基准，其他版本按实际路径调整。
> 不要把任何签名材料、口令、华为账号 token、订阅链接写入 Git 或日志。

本分支面向 HarmonyOS 7 API 26 ARM64 PC / 2in1 的开发者预览，先检出：

```bash
git clone --branch feat/desktop-adaptation https://github.com/LanceC417/clashh.git
cd clashh
```

本分支实际版本 v0.2.1 / 1000013；勿覆盖更高版本或卸载存有真实数据的同包名应用。多设备时对每个 hdc 操作显式指定 `hdc -t <serial>`，并先核对目标是 PC 测试设备。模拟器仅用于部分功能与 UI 验证。

## 0. 快速决策

1. **优先复用现有的有效证书和 Profile**：在 DevEco Studio 的 **File → Project Structure → Signing Configs** 检查本机配置；仅在确有需要时由开发者通过官方界面申请调试签名。
2. **无人值守构建**：仅使用用户已配置的本地签名方案；若缺失或过期，停止签名步骤，请开发者在官方界面完成登录及配置。
3. **签名是必须的**：HarmonyOS 商用真机会拒绝未签名 HAP（`code:9568320 error: no signature file`）。
   本地自签名 / OpenHarmony 自带测试证书不能直接替代华为自动签名。
4. **最终产物**：`entry/build/development/outputs/default/entry-default-signed.hap`，用 `hdc install -r` 安装。

## 1. 环境探测（先查再做，避免装重复工具）

先进入本地 ClashH 仓库根目录运行 `export CLASHH_ROOT="$PWD"`。

```bash
# 机器与设备
uname -m
hdc version
hdc list targets -v                 # 看到设备回显且为 Connected 才继续
hdc shell param get const.product.model
hdc shell param get const.ohos.apiversion

# DevEco / SDK / 工具
ls -d /Applications/DevEco-Studio*.app
DEVECO=/Applications/DevEco-Studio.app/Contents
ls "$DEVECO/sdk/default/openharmony/native/llvm/bin/clang" \
   "$DEVECO/sdk/default/openharmony/native/sysroot/usr/lib/aarch64-linux-ohos/libc.so"
"$DEVECO/sdk/default/openharmony/toolchains/hdc" version
"$DEVECO/tools/node/bin/node" --version           # 构建必须用 Node 24（DevEco 自带即可）
"$DEVECO/tools/hvigor/bin/hvigorw" --version      # 期望 6.26.x
"$DEVECO/tools/ohpm/bin/ohpm" --version
"$DEVECO/jbr/Contents/Home/bin/keytool" -help | head -2
```

常见情况：

- `hdc` 已在 PATH（来自 DevEco toolchains）；多设备时需要 `-t <serial>`。
- 系统自带 Go 可能是旧版本（如 `go1.21`），**不能**用来引导 Go 1.24 工具链；不要直接拿它编译。
- `go-ohos` 通常不在 PATH 中，需要按第 2 节准备并显式设置 `GO_OHOS`。
- 仓库根目录必须是 **ASCII 路径**，含中文路径时 hvigor 会报 `00306003 INVALID_PROJECT_PATH`。

## 2. 准备 go-ohos 工具链（若本机没有）

`docs/build.md` 要求 go-ohos（Go 1.24.5，含 `openharmony/arm64` 支持，且以 `GOOS=linux`
交叉编译 `c-shared`）。下面是一种已验证可用的从源码构建方式：

```bash
# 2.1 获取 Go 1.24.5 官方工具链作为 bootstrap（Go 1.24 要求 bootstrap >= Go 1.22.6）
mkdir -p /tmp/ohos-bootstrap && cd /tmp/ohos-bootstrap
curl -fSL -o go1.24.5.darwin-arm64.tar.gz \
  https://dl.google.com/go/go1.24.5.darwin-arm64.tar.gz
tar -xzf go1.24.5.darwin-arm64.tar.gz
./go/bin/go version                            # go1.24.5 darwin/arm64

# 2.2 获取支持 openharmony/arm64 的 Go 1.24.5 fork 并引导构建
# （也可以按 docs/build.md 使用 OpenHarmony SIG 发布说明中的工具链；关键是含 openharmony/arm64）
if [ ! -d /tmp/ohos-go-src ]; then
  git clone https://github.com/star4277/ohos-go.git /tmp/ohos-go-src
  git -C /tmp/ohos-go-src checkout 4cc311343032838945172eb0611f2abaf776aea0
fi
# 已存在时先确认来源、版本与状态，不能删除或覆盖已有工具链。
cd /tmp/ohos-go-src/src
GOROOT_BOOTSTRAP=/tmp/ohos-bootstrap/go bash ./make.bash

# 2.3 校验
/tmp/ohos-go-src/bin/go version
/tmp/ohos-go-src/bin/go tool dist list | grep openharmony   # 应出现 openharmony/arm64
```

要点：

- `make.bash` 可能没有可执行位，使用 `bash ./make.bash`，并确保当前目录是 `src/`。
- 后续 `GO_OHOS=/tmp/ohos-go-src/bin/go`；`/tmp` 重启可能清理，需要长期复用时把整棵树（不要只拷
  `bin/go`）移到持久目录。
- 工具链版本/构建元数据将进入最终 `libflclash.so` 的 `go version -m`，应显示 `go1.24.5`。

## 3. 初始化并编译 mihomo 内核

```bash
cd "$CLASHH_ROOT/proxy_core/src/flclash"

# 3.1 拉取锁定提交 + 应用 kernel/patches 补丁（core/ 已就绪会自动跳过）
./init_core.sh
# 校验
grep -q DefaultRequestNotify core/tunnel/statistic/request_notify.go && echo core-ok

# 3.2 预先下载 Go 模块（重要陷阱，见下）
export GOTOOLCHAIN=local
export GOPROXY=https://goproxy.cn,https://proxy.golang.org,direct
/tmp/ohos-go-src/bin/go mod download

# 3.3 编译 libflclash.so
export OHOS_NATIVE_HOME=/Applications/DevEco-Studio.app/Contents/sdk/default/openharmony/native
export GO_OHOS=/tmp/ohos-go-src/bin/go
./build.sh arm64
```

**踩坑：必须先 `go mod download`。** `build.sh` 会用 `go list -m -f '{{.Dir}}'` 找
`gvisor` / `sing-tun` / `mihomo` 源码目录；模块未下载时返回空路径，Python overlay 会报：

```text
ValueError: dependency source not found: pkg/tcpip/link/fdbased/endpoint.go
```

校验产物：

```bash
SO=../../libs/arm64-v8a/libflclash.so
file "$SO"                               # ELF 64-bit LSB shared object, ARM aarch64
/tmp/ohos-go-src/bin/go version -m "$SO" | head -20
# 应看到：go1.24.5、path clashh/core、-buildmode=c-shared、-tags=ohos,with_gvisor、GOOS=linux、GOARCH=arm64
nm -D --defined-only "$SO" | grep InitializeModule
```

回到仓库根目录，在确认内核从当前源码构建后运行：
```bash
cd "$CLASHH_ROOT"
python3 scripts/check-desktop-native-artifact.py --record
python3 scripts/check-desktop-native-artifact.py
```

## 4. 准备 HAP 工程配置与依赖

仓库只提交模板；以下本地文件均被 `.gitignore` 忽略：

```bash
cd "$CLASHH_ROOT"

# 4.1 创建 hvigor 配置（缺失会报 Hvigor config file .../hvigor/hvigor-config.json5 does not exist）
mkdir -p hvigor
test -f hvigor/hvigor-config.json5 || cat > hvigor/hvigor-config.json5 <<'EOF'
{
  "modelVersion": "5.1.0",
  "dependencies": {
  }
}
EOF

# 4.2 复制本地构建模板（签名配置稍后写入）
test -f build-profile.json5 || cp build-profile.example.json5 build-profile.json5

# 4.3 安装 ArkTS 依赖（使用 DevEco 自带 Node 24 / ohpm）
export PATH="/Applications/DevEco-Studio.app/Contents/tools/node/bin:/Applications/DevEco-Studio.app/Contents/tools/ohpm/bin:$PATH"
ohpm install --all
```

`hvigor-config.json5` 的 `modelVersion` 应与根 `oh-package.json5` 一致（当前为 `5.1.0`）；
如 hvigor 提示 API 26 要求升级 modelVersion，再按错误提示同步调整。
`core/`、`proxy_core/libs/`、`hvigor/`、`build-profile.json5` 已配置忽略，不要提交。

## 5. 先构建一次确认工程可编译

```bash
export DEVECO_SDK_HOME=/Applications/DevEco-Studio.app/Contents/sdk
export PATH="/Applications/DevEco-Studio.app/Contents/tools/node/bin:/Applications/DevEco-Studio.app/Contents/tools/hvigor/bin:$PATH"
hvigorw --no-daemon --mode module -p product=default -p buildMode=release assembleHap
```

- 成功时生成 `entry/build/default/outputs/default/entry-default-unsigned.hap`，日志有
  `WARN: No signingConfig found for product default`；这是正常现象，说明工程编译/打包已通过。
- 未签名包直接 `hdc install` 会失败：`code:9568320 error: no signature file`。
- `-p buildMode=release` 编译出的 `module.json` 中 `debug` 为 `false`（Release 构建模式）。
- 如果此前已配置签名，重建会直接生成 `entry-default-signed.hap`。

## 6. 签名：使用官方流程，优先复用已有材料

### 6.1 配置与签名隔离

- 用 DevEco Studio 打开项目，进入 **File → Project Structure → Signing Configs**。
- 优先选择本人有权使用的已有有效调试证书和适用 Profile；绑定 `development` 产品，用于真机调试。
- 若确实缺少签名材料，由开发者通过 DevEco Studio 官方自动签名或 HarmonyOS 开发者中心手动申请。
- 市场发布使用独立的正式发布证书及 Release Profile，绑定 `default` 产品；不要将调试 Profile 用于市场上传。
- DevEco 保存的本机工程配置、签名材料及加密材料目录必须保持完整，仅保留在本机，禁止提交到 Git。

### 6.2 无人值守构建的边界

已有配置有效时，可以直接运行第 7 节构建命令。若缺失、过期、签名不一致或设备未绑定，暂停并请开发者通过官方界面处理。

不得提取或复用开发者账号登录令牌，不调用未公开的签名接口，不自行生成或修改 DevEco 口令加密材料，不未经确认删除、吊销、覆盖现有证书或 Profile。不得在日志、仓库或文档中写入明文口令和凭据。提交前运行 `bash scripts/check-no-secrets.sh`。

### 6.3 有效期与续期

通过开发者中心或官方 SDK 验签工具确认实际证书和 Profile 有效期，而非假定固定期限。调试 Profile 应匹配应用包名和目标设备；发布 Profile 应为 release 类型。应用的编译模式不等于签名类型。

续期优先复用原签名身份，先确认旧材料是否仍被其他项目使用。签名不同可能无法覆盖安装；不要直接卸载。先备份用户数据，在用户明确同意后才执行必要的卸载重装。

## 7. 构建签名 HAP 并安装到真机

```bash
cd "$CLASHH_ROOT"
export DEVECO_SDK_HOME=/Applications/DevEco-Studio.app/Contents/sdk
export PATH="/Applications/DevEco-Studio.app/Contents/tools/node/bin:/Applications/DevEco-Studio.app/Contents/tools/hvigor/bin:$PATH"

# 重建（有签名配置时应输出 entry-default-signed.hap）
hvigorw --no-daemon --mode module -p product=development -p buildMode=debug assembleHap
ls -l entry/build/development/outputs/default/entry-default-signed.hap

# 校验包内内核与构建模式
unzip -l entry/build/development/outputs/default/entry-default-signed.hap | grep libflclash.so
unzip -p entry/build/development/outputs/default/entry-default-signed.hap \
  libs/arm64-v8a/libflclash.so > /tmp/hap-libflclash.so
/tmp/ohos-go-src/bin/go version -m /tmp/hap-libflclash.so | grep -E "go1\.|path|buildmode|tags"
unzip -p entry/build/development/outputs/default/entry-default-signed.hap module.json | python3 -c \
  'import sys,json; a=json.load(sys.stdin).get("app",{}); print(a.get("bundleName"),a.get("versionName"),a.get("versionCode"),"debug=",a.get("debug"))'
# 期望包名 com.clashh.app、debug=True；版本与 AppScope/app.json5 一致

# 安装（多设备时加 -t <serial>）
hdc list targets
hdc install -r entry/build/development/outputs/default/entry-default-signed.hap
# 期望输出：msg:install bundle successfully.

# 真机校验与启动
hdc shell bm dump -n com.clashh.app | head -30    # 查看 versionName / appProvisionType 等
hdc shell aa start -a EntryAbility -b com.clashh.app
hdc shell "ps -ef | grep clashh"                   # 能看到 com.clashh.app 进程
```

若安装仍报 `no signature file`：检查 hvigor 日志里 `SignHap` 是否成功、`build-profile.json5`
是否包含 `signingConfig`、是否拿到 `entry-default-signed.hap`。
若报设备不在 Profile：确认 Profile 的 `debug-info.device-ids` 包含当前 UDID 且未过期。

## 8. 开发迭代与收尾

源码变更后按需重复：

```bash
# 仅修改 ArkTS/资源：直接重建并覆盖安装
export DEVECO_SDK_HOME=/Applications/DevEco-Studio.app/Contents/sdk
export PATH="/Applications/DevEco-Studio.app/Contents/tools/node/bin:/Applications/DevEco-Studio.app/Contents/tools/hvigor/bin:$PATH"
hvigorw --no-daemon --mode module -p product=development -p buildMode=debug assembleHap
hdc install -r entry/build/development/outputs/default/entry-default-signed.hap
hdc shell aa start -a EntryAbility -b com.clashh.app

# 仅修改 Go 内核：回到 proxy_core/src/flclash 重新 ./build.sh arm64 后再做上面两步
# 回归检查（Node.js 24）
node --test tools/*.test.mjs
bash scripts/check-no-secrets.sh
```

收尾检查：

- `git status --short` 只包含有意修改的源码/文档；忽略目录（`build-profile.json5`、`hvigor/`、
  `proxy_core/libs/`、`proxy_core/src/flclash/core/`、`entry/build/`）不入库。
- 不要在日志中输出订阅地址 token、节点密码、JWT、accessToken。

## 9. 常见失败与定位

| 现象 | 原因与处理 |
| --- | --- |
| `go: command ...` 找不到或版本过旧 | 使用第 2 节构建的 `GO_OHOS=/tmp/ohos-go-src/bin/go`，不要用系统旧 Go |
| `dependency source not found: pkg/tcpip/link/fdbased/endpoint.go` | 未执行 `go mod download`，或 `go list -m` 模块缓存为空；先下载模块再 `./build.sh` |
| `init_core.sh` 拉取失败 | 网络访问 GitHub 失败；重试或准备本地 `mihomo/` 后 `./init_core.sh local` |
| `Hvigor config file .../hvigor-config.json5 does not exist` | 手动创建第 4 节 `hvigor/hvigor-config.json5` |
| `00306003 INVALID_PROJECT_PATH` | 工程路径含中文/非 ASCII，移到 ASCII 路径 |
| `WARN: No signingConfig found` 且只生成 unsigned HAP | 未配置签名；完成第 6 节并确保 product 指定 `signingConfig` |
| `hdc install` 报 `9568320 no signature file` | 安装的是 unsigned HAP 或签名失败；检查 `entry-default-signed.hap` 与 hvigor `SignHap` 日志 |
| 安装成功但启动立即退出/后台被杀 | 属应用问题，不是安装问题；先看 `hdc shell hilog` 与构建日志 |

## 10. 模型执行清单（Checklist）

- [ ] 复用有效调试证书与 Profile，核对有效期及设备绑定；如需续期，交由开发者在官方界面操作。

- [ ] `hdc list targets` 有设备；设备已解锁、信任调试
- [ ] DevEco SDK/NDK、Node 24、hvigor、ohpm、keytool 路径确认
- [ ] go-ohos 可执行，`go tool dist list | grep openharmony` 通过
- [ ] `./init_core.sh` 且 `DefaultRequestNotify` 存在
- [ ] `go mod download` 后再 `./build.sh arm64`，产物 `libflclash.so` 校验通过
- [ ] `hvigor/hvigor-config.json5`、`build-profile.json5`、`ohpm install --all` 完成
- [ ] 未签名构建通过（可选，定位编译问题）
- [ ] Debug 构建产出 `entry-default-signed.hap`（`debug=true`），包内 `libflclash.so` 正确
- [ ] `hdc install -r` 成功，`aa start` 成功，进程存在
- [ ] `git status` 干净，无签名材料/口令/token 泄露；`check-no-secrets.sh` 与测试通过
