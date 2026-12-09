# 从源码构建与运行

ClashH 只发布源码。下面的流程由 DevEco Studio 把本机构建的应用直接安装到连接的测试设备；仓库不提供已签名安装包、签名材料或预编译内核。

## 环境要求

- DevEco Studio，配备 HarmonyOS SDK **26.0.0（API 26）**和 OHOS NDK。工程目标 API 为 26.0.0，最低兼容 API 为 23；沉浸光感还取决于设备是否支持材质。
- Git 和 Bash，以及 OpenHarmony SIG 的 Go 1.22（`go-ohos`）工具链；当前项目内核构建脚本支持 `openharmony/arm64`。
- ARM64 HarmonyOS 测试设备。模拟器可检查界面，但不能代替真机上的系统 VPN 授权和连通性测试。

## 1. 克隆并初始化内核源码

```bash
git clone https://github.com/LanceC417/ClashH.git
cd ClashH/proxy_core/src/flclash
./init_core.sh
```

初始化脚本会检出 [`kernel/upstream.sh`](../kernel/upstream.sh) 锁定的 mihomo 提交并应用 [`kernel/patches/`](../kernel/patches) 下的补丁。开发时也可用 `./init_core.sh local` 链接仓库根的本地 `mihomo/`，但需自行保证该源码包含对应补丁。

## 2. 交叉编译内核

在 `proxy_core/src/flclash` 中执行（下面是 macOS 的默认 NDK 路径；如不同，请换成自己的路径）：

```bash
export OHOS_NATIVE_HOME=/Applications/DevEco-Studio.app/Contents/sdk/default/openharmony/native
export GO_OHOS=/path/to/go-ohos/bin/go
./build.sh
```

输出为项目根目录下的 `proxy_core/libs/arm64-v8a/libflclash.so`。标准 Go 的 `linux/arm64` 目标不能代替鸿蒙工具链。

## 3. 配置本机签名并运行

1. 从 `ClashH/` 根目录复制模板：`cp build-profile.example.json5 build-profile.json5`。
2. 用 DevEco Studio 打开根目录，同步工程及依赖。
3. 在 **File → Project Structure → Signing Configs** 中配置本机调试签名。不要提交本机 `build-profile.json5`、证书或口令。
4. 连接并启用设备调试，在 DevEco Studio 选中测试设备与 `entry`，点击 **Run**。首次连接代理时，在手机上接受 HarmonyOS 系统 VPN 授权。

如果找不到 `napi/native_api.h`，请核对 OHOS NDK 与 `OHOS_NATIVE_HOME`。如果运行时找不到 `libflclash.so`，请检查上面的产物路径并重新执行 **Run**。

## 自行分发编译产物

分发编译产物时，需按 [GPL-3.0](../LICENSE) 提供完整对应源码，保留 [NOTICE.md](../NOTICE.md)。如需整理内核部分，可从仓库根目录运行：

```bash
./scripts/package-kernel-source.sh v0.2.0
```

生成的内核归档包含锁定的上游源码、补丁、封装与构建脚本，不替代 ClashH 应用本身的对应源码。
