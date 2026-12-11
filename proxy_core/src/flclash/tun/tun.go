//go:build (ohos || android) && cgo

// tun.go：TUN 隧道启动
// 使用 mihomo 的 sing_tun 监听系统 VPN 虚拟网卡的文件描述符（fd）
package tun

import (
	"clashh/core/state"
	"net"
	"net/netip"

	LC "github.com/metacubex/mihomo/listener/config"
	"github.com/metacubex/mihomo/listener/sing_tun"
	"github.com/metacubex/mihomo/log"
	"github.com/metacubex/mihomo/tunnel"
)

// Props：TUN 启动参数（由 UI 通过 JSON 传入）
type Props struct {
	Fd       int    `json:"fd"`
	Gateway  string `json:"gateway"`
	Gateway6 string `json:"gateway6"`
	Portal   string `json:"portal"`
	Portal6  string `json:"portal6"`
	Dns      string `json:"dns"`
	Dns6     string `json:"dns6"`
}

// Start：用系统 VPN 的 fd 启动 TUN。
// options 来自当前生效配置的 tun 段（device/dns-hijack/mtu 等）；
// 路由与网卡地址由鸿蒙 VPN 服务管理，因此这里强制关闭 auto-route/auto-detect-interface，
// 并用 state 中的 TunIp 覆盖地址。fd<=0 由调用方拦截，这里再兜底一次。
func Start(fd int, options LC.Tun) (*sing_tun.Listener, error) {
	if fd <= 0 {
		return nil, net.InvalidAddrError("invalid tun fd")
	}

	var prefix4 []netip.Prefix
	inet4Prefix4, err := netip.ParsePrefix(state.CurrentState.TunIp)
	if err == nil {
		prefix4 = append(prefix4, inet4Prefix4)
	} else {
		tempPrefix4, err := netip.ParsePrefix(state.DefaultIpv4Address)
		if err != nil {
			log.Errorln("startTUN 解析 IPv4 地址失败: %v", err)
			return nil, err
		}
		prefix4 = append(prefix4, tempPrefix4)
	}

	var prefix6 []netip.Prefix
	if state.CurrentState.Ipv6 {
		tempPrefix6, err := netip.ParsePrefix(state.DefaultIpv6Address)
		if err != nil {
			log.Errorln("startTUN 解析 IPv6 地址失败: %v", err)
			return nil, err
		}
		prefix6 = append(prefix6, tempPrefix6)
	}

	// The OS owns this descriptor and the interface. Do not pass a desktop
	// profile's auto-redirect, route/UID filters, device name or GSO settings.
	options = externalTunOptions(fd, options, prefix4, prefix6)
	listener, err := sing_tun.New(options, tunnel.Tunnel)
	if err != nil {
		log.Errorln("startTUN 启动失败: %v", err)
		return nil, err
	}
	return listener, nil
}
