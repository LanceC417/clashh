package main

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
)

func TestSavedSelectorChoiceSurvivesLateProviderRefresh(t *testing.T) {
	home := t.TempDir()
	previous := C.Path.HomeDir()
	C.SetHomeDir(home)
	defer C.SetHomeDir(previous)
	writeProvider := func(name string) {
		t.Helper()
		contents := "proxies:\n- {name: " + name + ", type: socks5, server: 127.0.0.1, port: 9}\n"
		if err := os.WriteFile(filepath.Join(home, "fixture.yaml"), []byte(contents), 0600); err != nil {
			t.Fatal(err)
		}
	}
	writeProvider("other-node")
	raw, err := decodeRuntimeRawConfig([]byte(`{
   "mode":"rule", "dns":{"default-nameserver":["127.0.0.1"]},
   "proxy-providers":{"fixture":{"type":"file","path":"./fixture.yaml"}},
   "proxy-groups":[{"name":"pick","type":"select","proxies":["DIRECT"],"use":["fixture"]}],
   "rules":["MATCH,pick"]
 }`))
	if err != nil {
		t.Fatal(err)
	}
	cfg, err := config.ParseRawConfig(&raw)
	if err != nil {
		t.Fatal(err)
	}
	pv := cfg.Providers["fixture"]
	if err := pv.Initial(); err != nil {
		t.Fatal(err)
	}
	metadata := &C.Metadata{NetWork: C.TCP, Type: C.TUN}
	retained := applyExplicitSelections(cfg.Proxies, map[string]string{"pick": "saved-node"})
	if retained["pick"] != "saved-node" {
		t.Error("saved choice was dropped before a reload could replay it")
	}
	rebuilt, err := config.ParseRawConfig(runtimeProfileWithDNS(raw, "127.0.0.1"))
	if err != nil {
		t.Fatal(err)
	}
	pv = rebuilt.Providers["fixture"]
	if err := pv.Initial(); err != nil {
		t.Fatal(err)
	}
	applyExplicitSelections(rebuilt.Proxies, retained)
	cfg = rebuilt
	if got := cfg.Proxies["pick"].Unwrap(metadata, false).Name(); got != "DIRECT" {
		t.Fatalf("missing node unexpectedly used: %s", got)
	}
	writeProvider("saved-node")
	if err := pv.Update(); err != nil {
		t.Fatal(err)
	}
	if got := cfg.Proxies["pick"].Unwrap(metadata, false).Name(); got != "saved-node" {
		t.Fatalf("saved selection lost after provider refresh: %s", got)
	}
}
