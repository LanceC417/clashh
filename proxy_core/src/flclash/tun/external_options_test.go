package tun

import (
	"net/netip"
	"reflect"
	"testing"

	C "github.com/metacubex/mihomo/constant"
	LC "github.com/metacubex/mihomo/listener/config"
)

func TestExternalTunOptionsIgnoresDesktopOnlySettings(t *testing.T) {
	v4 := []netip.Prefix{netip.MustParsePrefix("172.19.0.1/30")}
	cfg := LC.Tun{
		Device: "other-tun", Stack: C.TunSystem,
		DNSHijack: []string{"tcp://any:53", "invalid-profile-value", "udp://1.1.1.1:53"},
		AutoRoute: true, AutoRedirect: true, AutoDetectInterface: true, GSO: true, MTU: 9000,
		IncludeUIDRange: []string{"invalid-range"}, RouteAddressSet: []string{"unknown-rule-set"},
		FileDescriptor: 999, UDPTimeout: 60,
	}
	got := externalTunOptions(7, cfg, v4, nil)
	want := LC.Tun{
		Enable: true, Device: "tun0", Stack: C.TunGvisor, MTU: 1400, FileDescriptor: 7,
		DNSHijack: []string{"0.0.0.0:53", "1.1.1.1:53"}, Inet4Address: v4, UDPTimeout: 60,
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("got %+v, want %+v", got, want)
	}
}

func TestExternalTunOptionsDefaultsDNSWhenAllTargetsInvalid(t *testing.T) {
	got := externalTunOptions(7, LC.Tun{DNSHijack: []string{"invalid"}}, nil, nil)
	if !reflect.DeepEqual(got.DNSHijack, []string{"0.0.0.0:53"}) {
		t.Fatalf("default DNS interception missing: %v", got.DNSHijack)
	}
}
