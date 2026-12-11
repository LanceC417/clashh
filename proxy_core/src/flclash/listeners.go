//go:build ohos && cgo

// listeners.go：代理监听器生命周期（NAPI startListener/stopListener）。
// TUN 由 StartTUN/StopTun 单独管理，这里绝不调用 listener.Cleanup()（会误关 TUN）。
package main

import (
	"sync"
	"sync/atomic"

	"github.com/metacubex/mihomo/adapter/inbound"
	"github.com/metacubex/mihomo/listener"
	LC "github.com/metacubex/mihomo/listener/config"
	"github.com/metacubex/mihomo/log"
	"github.com/metacubex/mihomo/tunnel"
)

var (
	// runLock：串行化监听器/TUN 的启动与停止。
	runLock sync.Mutex
	// coreRunning：内核是否处于运行态（StartListener 成功到 StopListener 之间）。
	coreRunning atomic.Bool
)

// coreIsRunning：当前是否运行中。
func coreIsRunning() bool {
	return coreRunning.Load()
}

// handleStartListener：启动代理监听器（HTTP/SOCKS/Redir/TProxy/Mixed/自定义入站/SS/Vmess/Tuic）。
func handleStartListener() bool {
	runLock.Lock()
	defer runLock.Unlock()

	coreRunning.Store(true)
	updateListenersLocked(true)
	log.Infoln("[Listener] 代理监听器已启动")
	return true
}

// handleStopListener：停止代理监听器，保留 TUN（由 StopTun 负责）。
func handleStopListener() bool {
	runLock.Lock()
	defer runLock.Unlock()

	coreRunning.Store(false)
	closeProxyListenersLocked()
	log.Infoln("[Listener] 代理监听器已停止")
	return true
}

// updateListenersLocked：按当前期望配置重建代理监听器；调用方必须持有 runLock。
func updateListenersLocked(force bool) {
	cfg := getCurrentConfig()
	if cfg == nil {
		log.Warnln("[Listener] 配置尚未加载，跳过监听器更新")
		return
	}
	general := cfg.General

	if force {
		closeProxyListenersLocked()
	}

	// 自定义入站监听器（listeners: 段）。
	listener.PatchInboundListeners(cfg.Listeners, tunnel.Tunnel, true)
	listener.SetAllowLan(general.AllowLan)
	inbound.SetSkipAuthPrefixes(general.SkipAuthPrefixes)
	inbound.SetAllowedIPs(general.LanAllowedIPs)
	inbound.SetDisAllowedIPs(general.LanDisAllowedIPs)
	listener.SetBindAddress(general.BindAddress)

	listener.ReCreateHTTP(general.Port, tunnel.Tunnel)
	listener.ReCreateSocks(general.SocksPort, tunnel.Tunnel)
	listener.ReCreateRedir(general.RedirPort, tunnel.Tunnel)
	listener.ReCreateTProxy(general.TProxyPort, tunnel.Tunnel)
	listener.ReCreateMixed(general.MixedPort, tunnel.Tunnel)
	listener.ReCreateShadowSocks(general.ShadowSocksConfig, tunnel.Tunnel)
	listener.ReCreateVmess(general.VmessConfig, tunnel.Tunnel)
	listener.ReCreateTuic(general.TuicServer, tunnel.Tunnel)
}

// closeProxyListenersLocked：关闭全部代理监听器（不碰 TUN）；调用方必须持有 runLock。
func closeProxyListenersLocked() {
	listener.PatchInboundListeners(nil, tunnel.Tunnel, true)
	listener.ReCreateHTTP(0, tunnel.Tunnel)
	listener.ReCreateSocks(0, tunnel.Tunnel)
	listener.ReCreateRedir(0, tunnel.Tunnel)
	listener.ReCreateTProxy(0, tunnel.Tunnel)
	listener.ReCreateMixed(0, tunnel.Tunnel)
	listener.ReCreateShadowSocks("", tunnel.Tunnel)
	listener.ReCreateVmess("", tunnel.Tunnel)
	listener.ReCreateTuic(LC.TuicServer{Enable: false}, tunnel.Tunnel)
}
