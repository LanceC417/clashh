//go:build cgo && ohos

// main_cgo.go：Go 内核的 NAPI 入口
// 使用 ohos-napi 库直接把 Go 函数导出为 ArkTS 可调用的 NAPI 接口
//（参照 ClashBox 的 proxy_core/src/flclash/main_cgo.go 的导出契约，独立实现）

package main

import (
	"clashh/core/state"
	"clashh/core/tunprobe"
	"encoding/json"
	"fmt"
	"strings"
	"sync"

	napi "github.com/likuai2010/ohos-napi"
	"github.com/likuai2010/ohos-napi/entry"
	"github.com/likuai2010/ohos-napi/js"
	"github.com/metacubex/gvisor/pkg/tcpip/link/fdbased"
	"github.com/metacubex/mihomo/component/dialer"
	"github.com/metacubex/mihomo/listener"
	mlog "github.com/metacubex/mihomo/log"
	"github.com/metacubex/mihomo/tunnel"
)

// ThreadsafeFunction 的生命周期：App 在每次启动/停止时重复注册回调，
// 旧回调必须显式 release，否则每次重连都会泄漏一个 NAPI 回调。
var (
	napiTsLock sync.Mutex
	logTsFunc  *js.TsFunc
)

func releaseTsFunc(ts *js.TsFunc) {
	if ts == nil {
		return
	}
	if status := napi.ReleaseThreadsafeFunction(ts.Value); status != napi.StatusOK && status != napi.StatusClosing {
		mlog.Warnln("释放 NAPI 回调失败: status=%d", status)
	}
}

func installLogCallback(ts *js.TsFunc) {
	napiTsLock.Lock()
	old := logTsFunc
	logTsFunc = ts
	napiTsLock.Unlock()
	releaseTsFunc(old)
}

func clearLogCallback() {
	installLogCallback(nil)
}

// ---------------------------------------------------------------------------
// 内核生命周期
// ---------------------------------------------------------------------------

// initClash：初始化内核（设置 homeDir、版本）
func initClash(env js.Env, this js.Value, args []js.Value) any {
	if len(args) < 1 {
		return false
	}
	homeDirStr, _ := napi.GetValueStringUtf8(env.Env, args[0].Value)
	if len(homeDirStr) == 0 || len(homeDirStr) > MaxNativePathBytes {
		return false
	}
	return handleInitClash(homeDirStr)
}

// startTun runs after the extension installs its thread-safe socket protector
// and protects the process. Native startup itself does not wait on a JS callback.
func startTun(env js.Env, this js.Value, args []js.Value) any {
	if len(args) < 1 {
		mlog.Warnln("startTun 缺少 fd 参数")
		return false
	}
	tunFd, _ := napi.GetValueInt32(env.Env, args[0].Value)
	if !validTunFd(tunFd) {
		mlog.Warnln("startTun 收到无效 fd: %d", tunFd)
		return false
	}
	return StartTUN(int(tunFd))
}

func getTunStartupStatus(env js.Env, this js.Value, args []js.Value) any {
	return TunStartupStatus()
}

// stopTun：停止 TUN 隧道；出站保护由扩展在确认系统 VPN 消失后释放。
func stopTun(env js.Env, this js.Value, args []js.Value) any {
	StopTun()
	return nil
}

// startListener：按当前配置创建代理监听器（HTTP/SOCKS/混合端口等）。
// 必须在 TUN 启动前后由 App 显式调用，避免 updateConfig 阶段重建 TUN。
func startListener(env js.Env, this js.Value, args []js.Value) any {
	return handleStartListener()
}

// stopListener：关闭代理监听器（不关闭 TUN）。
func stopListener(env js.Env, this js.Value, args []js.Value) any {
	return handleStopListener()
}

// forceGc：强制 GC
func forceGc(env js.Env, this js.Value, args []js.Value) any {
	handleForceGc()
	return nil
}

// shutdownClash：关闭隧道并释放内核运行状态
func shutdownClash(env js.Env, this js.Value, args []js.Value) any {
	handleShutdown()
	clearLogCallback()
	return nil
}

// loadConfig：从应用 profiles 目录加载指定配置
func loadConfig(env js.Env, this js.Value, args []js.Value) any {
	if len(args) < 1 {
		return `{"status":"invalid","error":"缺少配置 id"}`
	}
	profileID, _ := napi.GetValueStringUtf8(env.Env, args[0].Value)
	if !validNativeID(profileID) {
		return `{"status":"invalid","error":"配置 id 无效"}`
	}
	raw := getRawConfigWithId(profileID)
	if raw == nil {
		return `{"status":"invalid","error":"配置不存在"}`
	}
	if err := applyConfig(raw); err != nil {
		return updateConfigResult(err)
	}
	state.CurrentState.CurrentProfileName = profileID
	return `{"status":"ok"}`
}

// validateConfig：校验配置
func validateConfig(env js.Env, this js.Value, args []js.Value) any {
	promise := env.NewPromise()
	if len(args) < 1 {
		promise.Resolve(validateConfigResult(fmt.Errorf("缺少配置参数")))
		return promise
	}
	paramsString, _ := napi.GetValueStringUtf8(env.Env, args[0].Value)
	bytes := []byte(paramsString)
	if nativeArgTooLarge(bytes) {
		promise.Resolve(validateConfigResult(fmt.Errorf("配置参数过大")))
		return promise
	}
	go func() {
		promise.Resolve(handleValidateConfig(bytes))
	}()
	return promise
}

// updateConfig：更新配置
func updateConfig(env js.Env, this js.Value, args []js.Value) any {
	promise := env.NewPromise()
	if len(args) < 1 {
		promise.Resolve(updateConfigResult(fmt.Errorf("缺少配置参数")))
		return promise
	}
	paramsString, _ := napi.GetValueStringUtf8(env.Env, args[0].Value)
	bytes := []byte(paramsString)
	if nativeArgTooLarge(bytes) {
		promise.Resolve(updateConfigResult(fmt.Errorf("配置参数过大")))
		return promise
	}
	go func() {
		promise.Resolve(handleUpdateConfig(bytes))
	}()
	return promise
}

// ---------------------------------------------------------------------------
// 数据查询
// ---------------------------------------------------------------------------

// getProxies：获取代理列表
func getProxies(env js.Env, this js.Value, args []js.Value) any {
	return handleGetProxies()
}

// getTraffic：获取实时流量
func getTraffic(env js.Env, this js.Value, args []js.Value) any {
	return handleGetTraffic(true)
}

// getTotalTraffic：获取总流量
func getTotalTraffic(env js.Env, this js.Value, args []js.Value) any {
	return handleGetTotalTraffic(true)
}

// resetTraffic：重置流量统计
func resetTraffic(env js.Env, this js.Value, args []js.Value) any {
	handleResetTraffic()
	return nil
}

// changeProxy：切换代理节点。成功 Resolve 空串，失败 Resolve 错误文本（与 App 契约一致）。
func changeProxy(env js.Env, this js.Value, args []js.Value) any {
	promise := env.NewPromise()
	if len(args) < 1 {
		promise.Resolve(changeProxyError("缺少切换参数"))
		return promise
	}
	paramsString, _ := napi.GetValueStringUtf8(env.Env, args[0].Value)
	if nativeArgTooLarge([]byte(paramsString)) {
		promise.Resolve(changeProxyError("切换参数过大"))
		return promise
	}
	handleChangeProxy(paramsString, func(value string) {
		promise.Resolve(value)
	})
	return promise
}

// asyncTestDelay：延迟测试
func asyncTestDelay(env js.Env, this js.Value, args []js.Value) any {
	promise := env.NewPromise()
	if len(args) < 1 {
		promise.Resolve(delayResult(-1))
		return promise
	}
	paramsString, _ := napi.GetValueStringUtf8(env.Env, args[0].Value)
	if nativeArgTooLarge([]byte(paramsString)) {
		promise.Resolve(delayResult(-1))
		return promise
	}
	handleAsyncTestDelay(paramsString, func(value string) {
		promise.Resolve(value)
	})
	return promise
}

// getConnections：获取连接列表
func getConnections(env js.Env, this js.Value, args []js.Value) any {
	return handleGetConnections()
}

// closeConnections：关闭全部连接
func closeConnections(env js.Env, this js.Value, args []js.Value) any {
	return handleCloseConnections()
}

// closeConnection：关闭指定连接
func closeConnection(env js.Env, this js.Value, args []js.Value) any {
	if len(args) < 1 {
		return false
	}
	connectionID, _ := napi.GetValueStringUtf8(env.Env, args[0].Value)
	if !validNativeID(connectionID) {
		return false
	}
	return handleCloseConnection(connectionID)
}

// getExternalProviders：获取外部供应商
func getExternalProviders(env js.Env, this js.Value, args []js.Value) any {
	return handleGetExternalProviders()
}

// getVpnOptions：获取 VPN 选项
func getVpnOptions(env js.Env, this js.Value, args []js.Value) any {
	return GetVpnOptions()
}

// getVersion：获取内核版本
func getVersion(env js.Env, this js.Value, args []js.Value) any {
	return fmt.Sprintf(`{"version":%q}`, Version)
}

// getMemory：获取 Go 内存占用（返回 Promise，与 d.ts 声明一致）
func getMemory(env js.Env, this js.Value, args []js.Value) any {
	promise := env.NewPromise()
	handleGetMemory(func(value string) {
		promise.Resolve(value)
	})
	return promise
}

func getRequestList(env js.Env, this js.Value, args []js.Value) any {
	return handleGetRequestList()
}

func clearRequestList(env js.Env, this js.Value, args []js.Value) any {
	handleClearRequestList()
	return nil
}

// setState：设置状态（TUN IP 等）。限制大小，避免异常 JSON 占用或污染状态。
func setState(env js.Env, this js.Value, args []js.Value) any {
	if len(args) < 1 {
		return nil
	}
	paramsString, _ := napi.GetValueStringUtf8(env.Env, args[0].Value)
	if len(paramsString) == 0 || len(paramsString) > MaxNativeJSONBytes {
		mlog.Warnln("setState 参数长度无效: %d", len(paramsString))
		return nil
	}
	if err := json.Unmarshal([]byte(paramsString), state.CurrentState); err != nil {
		mlog.Warnln("setState 解析失败: %v", err)
	}
	return nil
}

// setMode：切换 mihomo 的 rule/global/direct 运行模式
func setMode(env js.Env, this js.Value, args []js.Value) any {
	if len(args) < 1 {
		return false
	}
	modeString, _ := napi.GetValueStringUtf8(env.Env, args[0].Value)
	mode, ok := tunnel.ModeMapping[strings.ToLower(strings.TrimSpace(modeString))]
	if !ok {
		return false
	}
	tunnel.SetMode(mode)
	return true
}

// setMixedPort：更新 HTTP/SOCKS5 混合代理端口
func setMixedPort(env js.Env, this js.Value, args []js.Value) any {
	if len(args) < 1 {
		return false
	}
	port, _ := napi.GetValueInt32(env.Env, args[0].Value)
	if port < 1024 || port > 65535 {
		return false
	}
	listener.ReCreateMixed(int(port), tunnel.Tunnel)
	return true
}

// ---------------------------------------------------------------------------
// 日志
// ---------------------------------------------------------------------------

// startLog：注册日志回调（args[0] 为 (message, value) 回调）。
// 重新注册时先释放旧回调，避免 App 反复进入日志页时泄漏。
func startLog(env js.Env, this js.Value, args []js.Value) any {
	if len(args) < 1 {
		return nil
	}
	tsfn := env.CreateThreadsafeFunction(args[0], "startLog")
	if tsfn.Status != napi.StatusOK {
		mlog.Warnln("startLog 创建回调失败: status=%d", tsfn.Status)
		return nil
	}
	installLogCallback(&tsfn)
	handleStartLog(func(value string) {
		napiTsLock.Lock()
		cb := logTsFunc
		if cb != nil {
			cb.Call(env.ValueOf("startLog"), env.ValueOf(value))
		}
		napiTsLock.Unlock()
	})
	return nil
}

// stopLog：停止日志回调并释放 TSFN
func stopLog(env js.Env, this js.Value, args []js.Value) any {
	handleStopLog()
	clearLogCallback()
	return nil
}

// ---------------------------------------------------------------------------
// IPC
// ---------------------------------------------------------------------------

// startIpc：启动 Unix socket RPC 服务
func startIpc(env js.Env, this js.Value, args []js.Value) any {
	if len(args) < 1 {
		return nil
	}
	path, _ := napi.GetValueStringUtf8(env.Env, args[0].Value)
	if !validIpcPath(path) {
		mlog.Warnln("startIpc 收到无效路径")
		return nil
	}
	go startIpcProxy(path)
	return env.ValueOf("")
}

// updateDns：更新系统 DNS。只在值实际变化时重载当前配置，随后清缓存。
func updateDns(env js.Env, this js.Value, args []js.Value) any {
	promise := env.NewPromise()
	if len(args) < 1 {
		promise.Reject("缺少 DNS 参数")
		return promise
	}
	dnsList, _ := napi.GetValueStringUtf8(env.Env, args[0].Value)
	if len(dnsList) > MaxNativeJSONBytes {
		promise.Reject("DNS 列表过长")
		return promise
	}
	go func() {
		if err := updateSystemDns(dnsList); err != nil {
			promise.Reject(err.Error())
			return
		}
		promise.Resolve(nil)
	}()
	return promise
}

// ---------------------------------------------------------------------------
// 模块注册
// ---------------------------------------------------------------------------

func init() {
	dialer.DefaultSocketHook = protectOutboundSocket
	entry.Export("installSocketProtection", js.AsCallback(installSocketProtection))
	entry.Export("pauseSocketProtection", js.AsCallback(pauseSocketProtection))
	entry.Export("completeSocketProtection", js.AsCallback(completeSocketProtection))
	tunnel.RegisterClashHTCPProbe(tunprobe.ObserveTCPStage, tunprobe.ObserveGroupDialError)
	fdbased.RegisterRawIPTUNProbe(tunprobe.Enabled, tunprobe.RX, tunprobe.TX, tunprobe.RXError, tunprobe.TXError)
	entry.Export("initClash", js.AsCallback(initClash))
	entry.Export("startTun", js.AsCallback(startTun))
	entry.Export("getTunStartupStatus", js.AsCallback(getTunStartupStatus))
	entry.Export("getTunDiagnostics", js.AsCallback(func(env js.Env, this js.Value, args []js.Value) any {
		return tunprobe.SnapshotWithPayload(sampleTunPayload)
	}))
	entry.Export("stopTun", js.AsCallback(stopTun))
	entry.Export("startListener", js.AsCallback(startListener))
	entry.Export("stopListener", js.AsCallback(stopListener))
	entry.Export("forceGc", js.AsCallback(forceGc))
	entry.Export("shutdownClash", js.AsCallback(shutdownClash))
	entry.Export("loadConfig", js.AsCallback(loadConfig))
	entry.Export("validateConfig", js.AsCallback(validateConfig))
	entry.Export("updateConfig", js.AsCallback(updateConfig))
	entry.Export("getTraffic", js.AsCallback(getTraffic))
	entry.Export("getTotalTraffic", js.AsCallback(getTotalTraffic))
	entry.Export("resetTraffic", js.AsCallback(resetTraffic))
	entry.Export("getProxies", js.AsCallback(getProxies))
	entry.Export("changeProxy", js.AsCallback(changeProxy))
	entry.Export("asyncTestDelay", js.AsCallback(asyncTestDelay))
	entry.Export("getConnections", js.AsCallback(getConnections))
	entry.Export("closeConnections", js.AsCallback(closeConnections))
	entry.Export("closeConnection", js.AsCallback(closeConnection))
	entry.Export("getExternalProviders", js.AsCallback(getExternalProviders))
	entry.Export("getVpnOptions", js.AsCallback(getVpnOptions))
	entry.Export("getVersion", js.AsCallback(getVersion))
	entry.Export("getMemory", js.AsCallback(getMemory))
	entry.Export("getRequestList", js.AsCallback(getRequestList))
	entry.Export("clearRequestList", js.AsCallback(clearRequestList))
	entry.Export("setState", js.AsCallback(setState))
	entry.Export("setMode", js.AsCallback(setMode))
	entry.Export("setMixedPort", js.AsCallback(setMixedPort))
	entry.Export("updateDns", js.AsCallback(updateDns))
	entry.Export("startLog", js.AsCallback(startLog))
	entry.Export("stopLog", js.AsCallback(stopLog))
	entry.Export("startIpc", js.AsCallback(startIpc))
}

func main() {}
