package main

import (
	"encoding/json"

	"github.com/metacubex/mihomo/adapter/outboundgroup"
	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	P "github.com/metacubex/mihomo/constant/provider"
)

// ArkTS sends the user's YAML field names in a JSON envelope. Mihomo's
// RawConfig gives the YAML "rules" field the JSON name "rule". Parse both
// spellings, preferring the source profile's canonical "rules" field.
func decodeRuntimeRawConfig(data []byte) (config.RawConfig, error) {
	// Match the native YAML loader's defaults before applying the JSON envelope.
	// A zero RawConfig also loses LAN allow prefixes and silently rejects every
	// mixed-port client, as well as selecting Global instead of Rule mode.
	raw := *config.DefaultRawConfig()
	wire := struct {
		*config.RawConfig
		YAMLRules *[]string `json:"rules"`
	}{RawConfig: &raw}
	if err := json.Unmarshal(data, &wire); err != nil {
		return config.RawConfig{}, err
	}
	if wire.YAMLRules != nil {
		raw.Rule = *wire.YAMLRules
	}
	return raw, nil
}

// Apply the app's per-profile choice after the optional global cache. Keep a
// saved manual choice pending for refreshable groups, even across DNS reloads.
func applyExplicitSelections(proxies map[string]C.Proxy, selected map[string]string) map[string]string {
	retained := make(map[string]string, len(selected))
	for group, name := range selected {
		proxy := proxies[group]
		if proxy == nil || name == "" {
			continue
		}
		adapter := proxy.Adapter()
		if selector, ok := adapter.(outboundgroup.SelectAble); ok && selector.Set(name) == nil {
			retained[group] = name
			continue
		}
		// A manual selector only uses the saved name if it becomes a member of
		// this same group. Until then, its ordinary fallback is unchanged.
		if selector, ok := adapter.(*outboundgroup.Selector); ok {
			for _, provider := range selector.Providers() {
				if vehicle := provider.VehicleType(); vehicle == P.File || vehicle == P.HTTP {
					selector.ForceSet(name)
					retained[group] = name
					break
				}
			}
		}
	}
	return retained
}

// Preserve the entire app-composed input on DNS changes. The base is never
// mutated, so clearing a custom DNS address restores that input's resolver.
func runtimeProfileWithDNS(base config.RawConfig, customDNS string) *config.RawConfig {
	base.Tun.Enable = true
	base.Tun.AutoRoute = false
	base.Tun.AutoDetectInterface = false
	if servers := parseDnsServers(customDNS); len(servers) > 0 {
		base.DNS.Enable = true
		base.DNS.NameServer = servers
	}
	return &base
}
