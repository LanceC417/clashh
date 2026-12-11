package main

import (
	"net/netip"
	"testing"

	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	R "github.com/metacubex/mihomo/rules"
)

// LAN uses the same GEOIP resolver path as CN without requiring geographic
// data. This test demonstrates what a pre-proxy resolution can do; it does
// not assert what any particular subscription or real resolver returns.
func TestGeoIPBeforeProxyCanResolveAndRouteKnownNameDirect(t *testing.T) {
	for _, noResolve := range []bool{false, true} {
		params := []string{}
		if noResolve {
			params = []string{"no-resolve"}
		}
		rule, err := R.ParseRule("GEOIP", "LAN", "DIRECT", params, nil)
		if err != nil {
			t.Fatal(err)
		}
		metadata := &C.Metadata{Host: "route-fixture.invalid", DNSMode: C.DNSFakeIP}
		lookups := 0
		matched, adapter := rule.Match(metadata, C.RuleMatchHelper{ResolveIP: func() {
			lookups++
			metadata.DstIP = netip.MustParseAddr("192.168.254.8")
		}})
		if !noResolve && (!matched || adapter != "DIRECT" || lookups != 1) {
			t.Fatalf("expected pre-proxy resolution and direct: match=%v adapter=%q lookups=%d", matched, adapter, lookups)
		}
		if noResolve && (matched || lookups != 0) {
			t.Fatalf("no-resolve caused a synthetic lookup or classified an unresolved domain: match=%v lookups=%d", matched, lookups)
		}
		metadata.DstIP = netip.MustParseAddr("192.168.254.8")
		matched, adapter = rule.Match(metadata, C.RuleMatchHelper{})
		if !matched || adapter != "DIRECT" {
			t.Fatal("an actual private destination address should still match")
		}
	}
}

func TestMatchedSelectorCanSilentlyDefaultToDirect(t *testing.T) {
	raw, err := decodeRuntimeRawConfig([]byte(`{
		"mode":"rule",
        "dns":{"default-nameserver":["127.0.0.1"]},
		"proxies":[{"name":"fixture-proxy","type":"socks5","server":"127.0.0.1","port":9}],
		"proxy-groups":[{"name":"fixture-group","type":"select","proxies":["DIRECT","fixture-proxy"]}],
		"rules":["MATCH,fixture-group"]
	}`))
	if err != nil {
		t.Fatal(err)
	}
	cfg, err := config.ParseRawConfig(&raw)
	if err != nil {
		t.Fatal(err)
	}
	metadata := &C.Metadata{NetWork: C.TCP, Type: C.TUN, Host: "route-fixture.invalid"}
	matched, target := cfg.Rules[0].Match(metadata, C.RuleMatchHelper{})
	if !matched || target != "fixture-group" {
		t.Fatal("synthetic rule should match the group")
	}
	group := cfg.Proxies[target]
	if applied := applyExplicitSelections(cfg.Proxies, map[string]string{target: "retired-synthetic-node"}); len(applied) != 0 {
		t.Fatalf("retired node should be rejected: %v", applied)
	}
	if leaf := group.Unwrap(metadata, false).Name(); leaf != "DIRECT" {
		t.Fatalf("default leaf=%q, want DIRECT", leaf)
	}
	if applied := applyExplicitSelections(cfg.Proxies, map[string]string{target: "fixture-proxy"}); len(applied) != 1 {
		t.Fatalf("real synthetic selection should apply: %v", applied)
	}
	if leaf := group.Unwrap(metadata, false).Name(); leaf != "fixture-proxy" {
		t.Fatalf("valid explicit choice ignored: %q", leaf)
	}
}
