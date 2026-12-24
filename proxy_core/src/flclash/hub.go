//go:build ohos && cgo

// hub.go：内核功能处理器
// 每个 handle* 函数对应一个 NAPI 导出或 RPC 方法
package main

import (
	"clashh/core/state"
	tuncore "clashh/core/tun"
	"clashh/core/tunprobe"
	"context"
	"encoding/json"
	"fmt"
	"net/netip"
	"os"
	"runtime"
	"sync"
	"time"

	"github.com/metacubex/mihomo/adapter/outboundgroup"
	"github.com/metacubex/mihomo/component/profile/cachefile"
	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/hub"
	"github.com/metacubex/mihomo/hub/executor"
	LC "github.com/metacubex/mihomo/listener/config"
	"github.com/metacubex/mihomo/listener/sing_tun"
	"github.com/metacubex/mihomo/log"
	"github.com/metacubex/mihomo/tunnel"
	"github.com/metacubex/mihomo/tunnel/statistic"
)

// ---------------------------------------------------------------------------
// 内核生命周期
// ---------------------------------------------------------------------------

// handleInitClash：初始化内核
func handleInitClash(homeDirStr string) bool {
	if homeDirStr == "" {
		return false
	}
	initHomeDir(homeDirStr)
	isInit = true
	log.Infoln("ClashH 内核初始化完成，homeDir=%s", homeDirStr)
	return true
}

// handleValidateConfig：校验配置
func handleValidateConfig(bytes []byte) string {
	_, err := config.Parse(bytes)
	return validateConfigResult(err)
}

// handleUpdateConfig：更新配置并重载内核
func handleUpdateConfig(bytes []byte) string {
	var params GenerateConfigParams
	if err := json.Unmarshal(bytes, &params); err != nil {
		return updateConfigResult(err)
	}

	raw, err := decodeRuntimeRawConfig(params.Config)
	if err != nil {
		return updateConfigResult(err)
	}
	sanitizeRuntimeRawConfig(&raw)

	// Apply this profile's explicit choices independently of the optional global cache.
	if err := applyConfigWithSelections(&raw, params.Params.SelectedMap); err != nil {
		return updateConfigResult(err)
	}
	if params.ProfileId != "" {
		state.CurrentState.CurrentProfileName = params.ProfileId
	}
	return updateConfigResult(nil)
}

// sanitizeRuntimeRawConfig：订阅/调用方不能决定宿主机的监听面。
// ArkTS loadProfile 已做同样清洗；这里是无条件兜底，避免其他 RPC 入口绕过。
func sanitizeRuntimeRawConfig(raw *config.RawConfig) {
	raw.AllowLan = false
	raw.BindAddress = "127.0.0.1"
	// 显式空列表会让入站过滤器拒绝所有来源（包括本机回环），nil 则回退内核默认值。
	// 宿主永远只监听回环，这里显式仅允许回环，既不继承订阅名单也不放开 LAN。
	raw.LanAllowedIPs = []netip.Prefix{netip.MustParsePrefix("127.0.0.1/32"), netip.MustParsePrefix("::1/128")}
	raw.LanDisAllowedIPs = nil
	raw.Port = 0
	raw.SocksPort = 0
	raw.RedirPort = 0
	raw.TProxyPort = 0
	if raw.MixedPort < 1024 || raw.MixedPort > 65535 {
		raw.MixedPort = 7890
	}
	raw.Listeners = nil
	raw.Tunnels = nil
	raw.ShadowSocksConfig = ""
	raw.VmessConfig = ""
	raw.TuicServer = config.RawTuicServer{}
	raw.Authentication = nil
	raw.SkipAuthPrefixes = nil
	// TUN 的 53 端口由内核在进程内劫持；这里不再额外开 DNS 监听端口。
	raw.DNS.Listen = ""
	raw.Tun.Enable = true
	raw.Tun.AutoRoute = false
	raw.Tun.AutoDetectInterface = false
	raw.Tun.Stack = C.TunGvisor
	raw.Tun.DNSHijack = []string{"any:53", "tcp://any:53"}
}

// handleShutdown：关闭内核
func handleShutdown() bool {
	handleStopListener()
	StopTun()
	handleStopLog()
	executor.Shutdown()
	isInit = false
	return true
}

// handleForceGc：强制回收内存
func handleForceGc() {
	runtime.GC()
}

// ---------------------------------------------------------------------------
// TUN 隧道
// ---------------------------------------------------------------------------

// tunListener：当前 TUN 监听器
var (
	tunListener     *sing_tun.Listener
	tunGeneration   int64
	tunStartupState = "idle"
)

// TunStartupStatus distinguishes a queued native start from a usable listener.
func TunStartupStatus() string {
	tunLock.Lock()
	defer tunLock.Unlock()
	return tunStartupState
}

// StartTUN attaches the already-protected HarmonyOS extension process to
// the OS-owned VPN interface. Generation rejects a listener started after stop.
func StartTUN(fd int) bool {
	if fd <= 0 {
		log.Warnln("TUN fd 无效(%d)，拒绝启动 TUN", fd)
		return false
	}

	tunLock.Lock()
	tunGeneration++
	generation := tunGeneration
	tunStartupState = "starting"
	cfg := getCurrentConfig()
	if cfg != nil && cfg.DNS.EnhancedMode == C.DNSFakeIP {
		tunprobe.BeginWithFakeRanges(cfg.DNS.FakeIPRange, cfg.DNS.FakeIPRange6)
	} else {
		tunprobe.Begin()
	}
	tunLock.Unlock()

	StartKeepalive()

	options := LC.Tun{}
	if cfg != nil {
		options = cfg.General.Tun
	}
	log.Infoln("TUN 启动参数: device=%s stack=%s dnsHijack=%v mtu=%d", options.Device, options.Stack, options.DNSHijack, options.MTU)

	go func() {
		tun, err := tuncore.Start(fd, options)
		if err != nil {
			log.Errorln("启动 TUN 失败: %v", err)
			tunLock.Lock()
			if tunGeneration == generation {
				StopKeepalive()
				tunStartupState = "failed:" + tunStartupFailureCode(err)
			}
			tunLock.Unlock()
			return
		}

		tunLock.Lock()
		if tunGeneration != generation {
			tunLock.Unlock()
			_ = tun.Close()
			log.Warnln("TUN 启动完成时已停止，释放 fd=%d", fd)
			return
		}
		tunListener = tun
		tunStartupState = "ready"
		state.CurrentState.TunIp = state.DefaultIpv4Address
		tunLock.Unlock()
		log.Infoln("TUN 隧道已启动，fd=%d", fd)
	}()
	return true
}

// StopTun：停止 TUN 隧道
func StopTun() {
	tunLock.Lock()
	tunGeneration++
	listener := tunListener
	tunListener = nil
	tunStartupState = "idle"
	tunprobe.Clear()
	tunLock.Unlock()

	StopKeepalive()

	if listener != nil {
		_ = listener.Close()
		log.Infoln("TUN 隧道已停止")
	}
}

// GetVpnOptions：获取 VPN 选项（供 UI 配置系统 VPN）
func GetVpnOptions() string {
	mtu := 1400
	if cfg := getCurrentConfig(); cfg != nil && cfg.General.Tun.MTU > 0 {
		mtu = int(cfg.General.Tun.MTU)
	}
	options := map[string]any{
		"enable":      true,
		"ipv4Address": state.DefaultIpv4Address,
		"dnsServer":   state.GetDnsServerAddress(),
		"ipv6":        state.CurrentState.Ipv6,
		"mtu":         mtu,
		"routes":      []string{"0.0.0.0/0"},
	}
	data, _ := json.Marshal(options)
	return string(data)
}

// ---------------------------------------------------------------------------
// 数据查询
// ---------------------------------------------------------------------------

// handleGetProxies：获取代理列表（JSON）
func handleGetProxies() string {
	// adapter.Proxy 自带 MarshalJSON，可完整输出代理组的 now/all、节点历史与能力信息。
	data, _ := json.Marshal(map[string]any{
		"proxies": tunnel.Proxies(),
		"mode":    tunnel.Mode().String(),
	})
	return string(data)
}

// handleChangeProxy：切换代理节点。
// 成功必须返回空字符串、失败返回错误文本：App 以“返回值非空”判定失败。
func handleChangeProxy(data string, fn func(string)) {
	var params ChangeProxyParams
	if err := json.Unmarshal([]byte(data), &params); err != nil ||
		params.GroupName == nil || params.ProxyName == nil {
		fn(changeProxyError("参数错误"))
		return
	}
	applyLock.Lock()
	defer applyLock.Unlock()
	proxy := tunnel.Proxies()[*params.GroupName]
	if proxy == nil {
		fn(changeProxyError("代理组不存在: " + *params.GroupName))
		return
	}
	selector, ok := proxy.Adapter().(outboundgroup.SelectAble)
	if !ok {
		fn(changeProxyError("不是可切换的代理组: " + *params.GroupName))
		return
	}
	if err := selector.Set(*params.ProxyName); err != nil {
		fn(changeProxyError(err.Error()))
		return
	}
	// 与公开 mihomo 的 API 路由一致：持久化选择，配置重载后仍保持该节点。
	// A DNS-only rebuild must retain a choice just made while connected.
	if lastAppliedSelections == nil {
		lastAppliedSelections = make(map[string]string)
	}
	lastAppliedSelections[*params.GroupName] = *params.ProxyName
	cachefile.Cache().SetSelected(*params.GroupName, *params.ProxyName)
	fn(changeProxySuccess())
}

// handleAsyncTestDelay：延迟测试
func handleAsyncTestDelay(data string, fn func(string)) {
	var params TestDelayParams
	if err := json.Unmarshal([]byte(data), &params); err != nil {
		fn(detailedProbeResult(-1, "invalid", 0))
		return
	}
	proxy := tunnel.Proxies()[params.ProxyName]
	if proxy == nil {
		fn(detailedProbeResult(-1, "missing", 0))
		return
	}
	url := params.TestUrl
	if url == "" {
		url = "http://www.gstatic.com/generate_204"
	}
	// 参数边界：忽略非正值，最长 30s，避免不可达节点占住测速通道。
	timeout := time.Duration(params.Timeout) * time.Millisecond
	if timeout <= 0 {
		timeout = 5 * time.Second
	}
	if timeout > 30*time.Second {
		timeout = 30 * time.Second
	}
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), timeout)
		defer cancel()
		start := time.Now()
		trace := new(probeTrace)
		delay, err := proxy.URLTest(trace.context(ctx), url, nil)
		fn(detailedProbeResult(int(delay), probeFailure(err), time.Since(start), trace.phase()))
	}()
}

// handleGetTraffic：获取实时流量
func handleGetTraffic(onlyProxy bool) string {
	up, down := statistic.DefaultManager.Now()
	data, _ := json.Marshal(map[string]int64{"up": up, "down": down})
	return string(data)
}

// handleGetTotalTraffic：获取总流量
func handleGetTotalTraffic(onlyProxy bool) string {
	up, down := statistic.DefaultManager.Total()
	data, _ := json.Marshal(map[string]int64{"up": up, "down": down})
	return string(data)
}

// handleResetTraffic：重置流量统计
func handleResetTraffic() {
	statistic.DefaultManager.ResetStatistic()
}

// handleGetConnections：获取连接列表
func handleGetConnections() string {
	snapshot := statistic.DefaultManager.Snapshot()
	data, _ := json.Marshal(snapshot)
	return string(data)
}

// handleCloseConnections：关闭全部连接
func handleCloseConnections() bool {
	statistic.DefaultManager.Range(func(c statistic.Tracker) bool {
		_ = c.Close()
		return true
	})
	return true
}

// handleCloseConnection：关闭指定连接
func handleCloseConnection(connectionId string) bool {
	if c := statistic.DefaultManager.Get(connectionId); c != nil {
		_ = c.Close()
	}
	return true
}

// ---------------------------------------------------------------------------
// 供应商（订阅）
// ---------------------------------------------------------------------------

// handleGetExternalProviders：获取全部供应商
func handleGetExternalProviders() string {
	providers := getExternalProvidersRaw()
	result := make([]*ExternalProvider, 0, len(providers))
	for _, p := range providers {
		item, err := toExternalProvider(p)
		if err == nil {
			result = append(result, item)
		}
	}
	data, _ := json.Marshal(result)
	return string(data)
}

// handleUpdateProvider 同步拉取一次当前配置中的 ProxyProvider；
// 更新成功/失败直接来自内核，不把失败伪装为成功，也不在无网络时伪造结果。
func handleUpdateProvider(name string) error {
	if !validNativeID(name) {
		return fmt.Errorf("供应商名称无效")
	}
	provider, ok := tunnel.Providers()[name]
	if !ok || provider == nil {
		return fmt.Errorf("供应商不存在: %s", name)
	}
	return provider.Update()
}

// ---------------------------------------------------------------------------
// 日志
// ---------------------------------------------------------------------------

const maxRequestList = 1000

var (
	logCallbackLock sync.Mutex
	logSubscription <-chan log.Event
	logGeneration   uint64
	bufferedLogs    = newLogRing()

	requestList []statistic.Tracker
	requestLock sync.RWMutex
)

func init() {
	statistic.DefaultRequestNotify = func(tracker statistic.Tracker) {
		if info := tracker.Info(); info != nil && info.Metadata != nil && info.Metadata.Type == C.TUN {
			tcp := info.Metadata.NetWork == C.TCP
			tunprobe.Established(tcp, info.Metadata.DstPort)
		}
		requestLock.Lock()
		defer requestLock.Unlock()
		requestList = append(requestList, tracker)
		if len(requestList) > maxRequestList {
			requestList = append([]statistic.Tracker(nil), requestList[len(requestList)-maxRequestList:]...)
		}
	}
}

// Only sample the request list the app already maintains, limiting counts to
// the active diagnostic window and TUN flows, without retaining any new metadata.
func sampleTunPayload(since time.Time) (totals tunprobe.PayloadTotals) {
	requestLock.RLock()
	defer requestLock.RUnlock()
	for _, tracker := range requestList {
		info := tracker.Info()
		if info == nil || info.Metadata == nil || info.Metadata.Type != C.TUN || info.Start.Before(since) {
			continue
		}
		u, d := info.UploadTotal.Load(), info.DownloadTotal.Load()
		var up, down uint64
		if u > 0 {
			up = uint64(u)
		}
		if d > 0 {
			down = uint64(d)
		}
		if info.Metadata.NetWork == C.TCP {
			totals.TCPUp += up
			totals.TCPDown += down
			leaf := info.Chain.Last()
			totals.TCPRoutes.Observe(leaf)
			totals.TCPDirectRules.Observe(leaf, len(info.Chain), info.Rule)
			if down > 0 {
				totals.TCPRoutesWithResponse.Observe(leaf)
			}
		} else {
			totals.UDPUp += up
			totals.UDPDown += down
		}
		totals.Samples++
	}
	return
}

// handleStartLog：订阅 mihomo 日志事件，只追加到原生有界环形缓冲。
// ArkTS 通过 drainLogs 在 JS 线程同步拉取；这里不跨线程创建或持有任何 napi_value。
func handleStartLog() {
	// 先订阅再切换当前代次，避免持有回调锁时进入日志源锁。
	sub := log.Subscribe()
	logCallbackLock.Lock()
	old := logSubscription
	logSubscription = sub
	logGeneration++
	generation := logGeneration
	bufferedLogs.clear()
	logCallbackLock.Unlock()

	if old != nil {
		log.UnSubscribe(old)
	}
	go func(events <-chan log.Event, generation uint64) {
		for event := range events {
			// 即使已被新订阅替换，也继续排空旧通道直到关闭，避免源侧阻塞或泄漏 worker。
			appendLogEvent(generation, event.LogLevel, event.Payload)
		}
	}(sub, generation)
	log.Infoln("日志订阅已启动（轮询）")
}

// appendLogEvent 在同一把锁下验证代次并追加，保证停止后的旧 worker 不能写入新缓冲。
func appendLogEvent(generation uint64, level log.LogLevel, payload string) {
	logCallbackLock.Lock()
	defer logCallbackLock.Unlock()
	if logSubscription == nil || logGeneration != generation {
		return
	}
	logObserver(level, payload)
}

// handleStopLog：取消订阅并清空缓冲；已启动的 worker 会排空旧通道后自行退出。
func handleStopLog() {
	logCallbackLock.Lock()
	sub := logSubscription
	logSubscription = nil
	logGeneration++
	bufferedLogs.clear()
	logCallbackLock.Unlock()

	if sub != nil {
		log.UnSubscribe(sub)
	}
}

// handleDrainLogs：取走一批待展示日志并编码为 JSON 数组。
func handleDrainLogs(maxItems, maxBytes int) string {
	return encodeLogBatch(bufferedLogs.drain(maxItems, maxBytes))
}

func handleGetRequestList() string {
	requestLock.RLock()
	defer requestLock.RUnlock()
	data, _ := json.Marshal(requestList)
	return string(data)
}

func handleClearRequestList() {
	requestLock.Lock()
	requestList = nil
	requestLock.Unlock()
}

// logObserver：把 mihomo 日志事件转成 App 可解析的 JSON 并写入轮询缓冲。
// 调用方必须持有 logCallbackLock。
func logObserver(level log.LogLevel, payload string) {
	bufferedLogs.push(encodeLogMessage(level.String(), payload))
}

// handleGetMemory：获取内存占用
func handleGetMemory(fn func(value string)) {
	var m runtime.MemStats
	runtime.ReadMemStats(&m)
	fn(memoryResult(m.Alloc))
}

// 全局锁
var tunLock sync.Mutex

// 编译期引用 hub 包（启动 external controller 能力）
var _ = hub.WithExternalController
var _ = os.Getenv
