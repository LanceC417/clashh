//go:build ohos && cgo

// common.go：公共工具函数
package main

import (
	"clashh/core/state"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"

	"github.com/metacubex/mihomo/component/resolver"
	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	P "github.com/metacubex/mihomo/constant/provider"
	"github.com/metacubex/mihomo/hub/executor"
	"github.com/metacubex/mihomo/log"
	"github.com/metacubex/mihomo/tunnel"
)

// homeDir：应用数据目录（全局）
var homeDir = ""

// GetHomeDir：获取应用数据目录
func GetHomeDir() string {
	return homeDir
}

// readFile：读取文件
func readFile(path string) ([]byte, error) {
	return os.ReadFile(path)
}

// getProfilePath：获取配置文件的路径
func getProfilePath(id string) string {
	return filepath.Join(homeDir, "profiles", id+".yaml")
}

// getRawConfigWithId：读取指定配置的 RawConfig
func getRawConfigWithId(id string) *config.RawConfig {
	path := getProfilePath(id)
	bytes, err := readFile(path)
	if err != nil {
		log.Errorln("读取配置失败: %v", err)
		return nil
	}
	raw, err := config.UnmarshalRawConfig(bytes)
	if err != nil {
		log.Errorln("解析配置失败: %v", err)
		return nil
	}
	return raw
}

// getExternalProvidersRaw：获取全部外部供应商
func getExternalProvidersRaw() map[string]P.ProxyProvider {
	return tunnel.Providers()
}

// toExternalProvider：转换为对外供应商结构
// 注：ProxyProvider 接口不含 UpdatedAt/SubscriptionInfo，
// 需要时通过类型断言获取（详见 mihomo providerForApi）
func toExternalProvider(p P.ProxyProvider) (*ExternalProvider, error) {
	proxies := []string{}
	for _, proxy := range p.Proxies() {
		proxies = append(proxies, proxy.Name())
	}

	// 供应商类型（ProxyProvider 只有 Proxy 类型）
	providerType := "proxy"
	if p.Type() == P.Rule {
		providerType = "rule"
	}

	vehicleType := ""
	switch p.VehicleType() {
	case P.File:
		vehicleType = "File"
	case P.HTTP:
		vehicleType = "HTTP"
	case P.Compatible:
		vehicleType = "Compatible"
	case P.Inline:
		vehicleType = "Inline"
	}

	return &ExternalProvider{
		Name:        p.Name(),
		Proxies:     proxies,
		Type:        providerType,
		VehicleType: vehicleType,
	}, nil
}

// 配置与生命周期状态：
//   - currentConfig 是“期望配置”，StartListener 据此重建代理监听器；
//   - lastAppliedRaw 保存最近一次成功下发的原始配置，DNS 变更时无需重读磁盘；
//   - lastAppliedSelections 保存已生效的显式选择和等待动态节点恢复的手动选择。
//   - configLock 保护 currentConfig，applyLock 串行化配置/选择/DNS 应用。
var (
	configLock            sync.RWMutex
	currentConfig         *config.Config
	lastAppliedRaw        *config.RawConfig
	lastAppliedSelections map[string]string
	applyLock             sync.Mutex
)

// getCurrentConfig：返回当前期望配置（可能为 nil）
func getCurrentConfig() *config.Config {
	configLock.RLock()
	defer configLock.RUnlock()
	return currentConfig
}

// runtimeSafeConfig：生成传给 executor 的副本。
// 始终清空 Inbound 与自定义 Listeners，避免 executor 在 runLock 外抢建/误关监听端口；
// 代理监听器统一由 runLock 保护的 updateListenersLocked/closeProxyListenersLocked 管理。
func runtimeSafeConfig(cfg *config.Config) *config.Config {
	effective := *cfg
	general := *cfg.General
	general.Inbound = config.Inbound{}
	effective.Listeners = nil
	effective.General = &general
	return &effective
}

func applyConfig(rawConfig *config.RawConfig) error {
	return applyConfigWithSelections(rawConfig, nil)
}

func applyConfigWithSelections(rawConfig *config.RawConfig, selected map[string]string) error {
	applyLock.Lock()
	defer applyLock.Unlock()
	return applyConfigLocked(rawConfig, selected, state.CurrentState.SystemDns)
}

// DNS/selection callers serialize via applyLock so a reload cannot clobber
// the proxy choice or accidentally replay another profile's app-composed config.
func applyConfigLocked(rawConfig *config.RawConfig, selected map[string]string, customDNS string) error {

	if homeDir == "" {
		return fmt.Errorf("内核尚未初始化")
	}
	// 确保 homeDir 存在
	if err := os.MkdirAll(homeDir, 0o755); err != nil {
		return err
	}

	cfg, err := config.ParseRawConfig(runtimeProfileWithDNS(*rawConfig, customDNS))
	if err != nil {
		return err
	}
	// Resolve and validate GLOBAL before the executor commits anything. A
	// global config with neither a saved valid choice nor an inheritable node
	// must fail explicitly instead of activating mihomo's DIRECT fallback.
	prepared, err := prepareRuntimeSelections(cfg.Proxies, selected, cfg.General.Mode)
	if err != nil {
		return err
	}

	configLock.Lock()
	currentConfig = cfg
	configLock.Unlock()

	executor.ApplyConfig(runtimeSafeConfig(cfg), false) // Apply the optional legacy cache first without touching listeners.
	// Re-apply after the legacy cache so a stale or cross-profile cached
	// GLOBAL value cannot override the validated manual/inherited route.
	lastAppliedSelections = applyExplicitSelections(cfg.Proxies, prepared)
	lastAppliedRaw = rawConfig

	// 在 runLock 下统一对账代理监听器（不碰 TUN），避免与 StartListener/StopListener 交叉。
	runLock.Lock()
	if coreIsRunning() {
		updateListenersLocked(false)
	} else {
		closeProxyListenersLocked()
	}
	runLock.Unlock()
	return nil
}

// updateSystemDns：显式更新上游 DNS。
// 语义：记录 SystemDns；仅在值变化且已加载配置时重载当前配置；始终清缓存，
// 避免 App 每次 updateConfig 后的重复全量 apply（性能审计目标）。
func updateSystemDns(dnsList string) error {
	applyLock.Lock()
	defer applyLock.Unlock()
	trimmed := strings.TrimSpace(dnsList)
	if trimmed != state.CurrentState.SystemDns {
		if lastAppliedRaw != nil {
			if err := applyConfigLocked(lastAppliedRaw, lastAppliedSelections, trimmed); err != nil {
				return err
			}
		}
		state.CurrentState.SystemDns = trimmed
	}

	resolver.ClearCache()
	resolver.ResetConnection()
	return nil
}

// isInit：内核是否已初始化
var isInit = false

// initHomeDir：初始化 homeDir
func initHomeDir(path string) {
	homeDir = path
	_ = os.MkdirAll(filepath.Join(homeDir, "profiles"), 0o755)
	_ = os.MkdirAll(filepath.Join(homeDir, "geo"), 0o755)
	C.SetHomeDir(homeDir)
	C.SetConfig(filepath.Join(homeDir, "config.yaml"))
}
