package tun

import (
	"net/netip"
	"strings"

	C "github.com/metacubex/mihomo/constant"
	LC "github.com/metacubex/mihomo/listener/config"
)

// externalTunOptions creates the native options for a HarmonyOS-supplied raw
// IP tunnel. The VPN service already configured addresses, routing, and MTU.
func externalTunOptions(fd int, profile LC.Tun, v4, v6 []netip.Prefix) LC.Tun {
	var hijack []string
	for _, original := range profile.DNSHijack {
		target := strings.TrimSpace(original)
		if _, after, hasScheme := strings.Cut(target, "://"); hasScheme {
			target = after
		}
		// Mirror sing_tun's accepted target grammar while ensuring unsupported
		// desktop syntax cannot prevent the system VPN from starting.
		target = strings.Replace(target, "any", "0.0.0.0", 1)
		if _, err := netip.ParseAddrPort(target); err == nil {
			hijack = append(hijack, target)
		}
	}
	if len(hijack) == 0 {
		hijack = []string{"0.0.0.0:53"}
	}
	return LC.Tun{
		Enable: true, Device: "tun0", Stack: C.TunGvisor,
		DNSHijack: hijack, MTU: 1400, FileDescriptor: fd,
		Inet4Address: v4, Inet6Address: v6,
		UDPTimeout: profile.UDPTimeout, ICMPTimeout: profile.ICMPTimeout,
		DisableICMPForwarding: profile.DisableICMPForwarding,
	}
}
