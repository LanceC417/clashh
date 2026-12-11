package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/netip"
	"reflect"
	"testing"
	"time"

	"github.com/metacubex/mihomo/adapter/inbound"
	"github.com/metacubex/mihomo/component/resolver"
	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/hub/executor"
	"github.com/metacubex/mihomo/listener/sing"
	"github.com/metacubex/mihomo/listener/sing_tun"
	"github.com/metacubex/mihomo/tunnel"
	M "github.com/metacubex/sing/common/metadata"
	D "github.com/miekg/dns"
)

func testSocksEcho(t *testing.T) (int, <-chan error) {
	t.Helper()
	return testSocksEchoAt(t, 1, []byte{192, 0, 2, 1, 0, 80})
}

func testSocksEchoAt(t *testing.T, addressType byte, target []byte) (int, <-chan error) {
	t.Helper()
	return testSocksServeAt(t, addressType, target, func(conn net.Conn) error {
		_, err := io.CopyN(conn, conn, 4)
		return err
	})
}

func testSocksServeAt(t *testing.T, addressType byte, target []byte, serve func(net.Conn) error) (int, <-chan error) {
	t.Helper()
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = listener.Close() })
	result := make(chan error, 1)
	go func() {
		conn, err := listener.Accept()
		if err != nil {
			result <- err
			return
		}
		defer conn.Close()
		_ = conn.SetDeadline(time.Now().Add(4 * time.Second))
		reply := func(b []byte) error { _, err := conn.Write(b); return err }
		var header [4]byte
		if _, err := io.ReadFull(conn, header[:2]); err != nil {
			result <- err
			return
		}
		if header[0] != 5 {
			result <- fmt.Errorf("not SOCKS5")
			return
		}
		if _, err := io.CopyN(io.Discard, conn, int64(header[1])); err != nil {
			result <- err
			return
		}
		if err := reply([]byte{5, 0}); err != nil {
			result <- err
			return
		}
		if _, err := io.ReadFull(conn, header[:]); err != nil {
			result <- err
			return
		}
		if header != [4]byte{5, 1, 0, addressType} {
			result <- fmt.Errorf("unexpected synthetic CONNECT header: %v", header)
			return
		}
		addr := make([]byte, len(target))
		if _, err := io.ReadFull(conn, addr); err != nil {
			result <- err
			return
		}
		if !bytes.Equal(addr, target) {
			result <- fmt.Errorf("not reserved synthetic target")
			return
		}
		if err := reply([]byte{5, 0, 0, 1, 127, 0, 0, 1, 0, 0}); err != nil {
			result <- err
			return
		}
		// The fake SOCKS outlet never dials a target; the fixture owns this stream.
		result <- serve(conn)
	}()
	return listener.Addr().(*net.TCPAddr).Port, result
}

func TestExplicitSelectionUsesChosenLocalProxyWithoutDiskCache(t *testing.T) {
	for _, profile := range []string{"", `,"profile":{"store-selected":false}`} {
		t.Run(fmt.Sprintf("profile-key-%t", profile != ""), func(t *testing.T) {
			port, serverResult := testSocksEcho(t)
			data := fmt.Sprintf(`{"dns":{"default-nameserver":["127.0.0.1"]},"proxies":[{"name":"fixture-node","type":"socks5","server":"127.0.0.1","port":%d}],"proxy-groups":[{"name":"selected-group","type":"select","proxies":["REJECT","fixture-node"]}],"rules":["MATCH,selected-group"]%s}`, port, profile)
			var raw config.RawConfig // same zero-valued JSON path as the app, NOT YAML defaults
			if err := json.Unmarshal([]byte(data), &raw); err != nil {
				t.Fatal(err)
			}
			cfg, err := config.ParseRawConfig(runtimeProfileWithDNS(raw, ""))
			if err != nil {
				t.Fatal(err)
			}
			if cfg.Profile.StoreSelected {
				t.Fatal("synthetic config must have cache disabled")
			}
			group := cfg.Proxies["selected-group"]
			metadata := &C.Metadata{Type: C.TUN, NetWork: C.TCP, DstIP: netip.MustParseAddr("192.0.2.1"), DstPort: 80}
			if before := group.Unwrap(metadata, false).Name(); before != "REJECT" {
				t.Fatalf("negative control: default = %s, want REJECT", before)
			}
			choices := applyExplicitSelections(cfg.Proxies, map[string]string{
				"selected-group": "fixture-node", "missing-group": "fixture-node", "fixture-node": "REJECT",
			})
			if want := map[string]string{"selected-group": "fixture-node"}; !reflect.DeepEqual(choices, want) {
				t.Fatal(choices)
			}
			if bad := applyExplicitSelections(cfg.Proxies, map[string]string{"selected-group": "nonmember"}); len(bad) != 0 {
				t.Fatal("accepted invalid member")
			}
			ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
			defer cancel()
			conn, err := group.DialContext(ctx, metadata)
			if err != nil {
				t.Fatal(err)
			}
			defer conn.Close()
			_ = conn.SetDeadline(time.Now().Add(4 * time.Second))
			if _, err := io.WriteString(conn, "ping"); err != nil {
				t.Fatal(err)
			}
			out := make([]byte, 4)
			if _, err := io.ReadFull(conn, out); err != nil {
				t.Fatal(err)
			}
			if string(out) != "ping" {
				t.Fatalf("bad echo %q", out)
			}
			if err := <-serverResult; err != nil {
				t.Fatal(err)
			}
		})
	}
}

func TestDNSOverrideNeverReplacesModeRulesOrBaseResolver(t *testing.T) {
	raw := config.DefaultRawConfig()
	raw.Mode = 1
	raw.Rule = []string{"MATCH,selected-group"}
	raw.DNS.Enable = true
	raw.DNS.NameServer = []string{"192.0.2.53"}
	raw.DNS.ProxyServerNameserver = []string{"192.0.2.54"}
	for _, dns := range []string{"192.0.2.105", ""} {
		effective := runtimeProfileWithDNS(*raw, dns)
		want := dns
		if want == "" {
			want = "192.0.2.53"
		}
		if len(effective.DNS.NameServer) != 1 || effective.DNS.NameServer[0] != want {
			t.Fatal(effective.DNS.NameServer)
		}
		if effective.Mode != raw.Mode || !reflect.DeepEqual(effective.Rule, raw.Rule) ||
			!reflect.DeepEqual(effective.DNS.ProxyServerNameserver, raw.DNS.ProxyServerNameserver) || raw.DNS.NameServer[0] != "192.0.2.53" {
			t.Fatal("DNS override altered authored mode, rule, proxy DNS, or base")
		}
	}
}

// Drive the real TUN listener handler and Mihomo relay, not Proxy.URLTest.
// The only actual socket goes to a loopback SOCKS fixture. The DNS name is
// reserved and must be mapped from its synthesized address, with no upstream.
func TestApplicationFlowResolvesFakeIPAndReturnsThroughTUNHandler(t *testing.T) {
	const host = "clashh-regression.invalid"
	mapping := netip.MustParsePrefix("198.18.0.0/16")
	for _, mode := range []string{"rule", "global"} {
		t.Run(mode, func(t *testing.T) {
			target := append([]byte{byte(len(host))}, []byte(host)...)
			target = append(target, 0, 80)
			port, proxyDone := testSocksEchoAt(t, 3, target)
			hostConfig := fmt.Sprintf(`{"mode":"%s","profile":{"store-selected":false},"dns":{"enable":true,"enhanced-mode":"fake-ip","fake-ip-range":"198.18.0.1/16","default-nameserver":["127.0.0.1"],"nameserver":["127.0.0.1"]},"proxies":[{"name":"fixture-node","type":"socks5","server":"127.0.0.1","port":%d}],"proxy-groups":[{"name":"rules-node","type":"select","proxies":["REJECT","fixture-node"]}],"rules":["DOMAIN,%s,rules-node","MATCH,REJECT"]}`, mode, port, host)
			raw, err := decodeRuntimeRawConfig([]byte(hostConfig))
			if err != nil {
				t.Fatal(err)
			}
			// No real TUN interface, DNS socket or any system network changes.
			cfg, err := config.ParseRawConfig(&raw)
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(executor.Shutdown)
			executor.ApplyConfig(cfg, true)
			if picks := applyExplicitSelections(tunnel.Tunnel.Proxies(), map[string]string{"rules-node": "fixture-node", "GLOBAL": "fixture-node"}); len(picks) != 2 {
				t.Fatalf("did not apply both choices: %v", picks)
			}

			ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
			defer cancel()
			query := new(D.Msg).SetQuestion(host+".", D.TypeA)
			payload, err := query.Pack()
			if err != nil {
				t.Fatal(err)
			}
			dnsReply, err := resolver.RelayDnsPacket(ctx, payload, make([]byte, 2048))
			if err != nil {
				t.Fatal(err)
			}
			var reply D.Msg
			if err := reply.Unpack(dnsReply); err != nil {
				t.Fatal(err)
			}
			if reply.Rcode != D.RcodeSuccess || len(reply.Answer) != 1 {
				t.Fatalf("expected one DNS answer: code=%d records=%d", reply.Rcode, len(reply.Answer))
			}
			answer, ok := reply.Answer[0].(*D.A)
			if !ok {
				t.Fatalf("expected an A answer, got %T", reply.Answer[0])
			}
			ip, ok := netip.AddrFromSlice(answer.A)
			if !ok || !mapping.Contains(ip.Unmap()) {
				t.Fatal("response did not contain a synthesized address")
			}

			a, b := net.Pipe()
			defer a.Close()
			defer b.Close()
			deadline, _ := ctx.Deadline()
			_ = a.SetDeadline(deadline)
			h := &sing_tun.ListenerHandler{ListenerHandler: &sing.ListenerHandler{ListenerConfig: sing.ListenerConfig{Tunnel: tunnel.Tunnel, Type: C.TUN}}}
			done := make(chan error, 1)
			go func() {
				done <- h.NewConnection(ctx, b, M.Metadata{
					Source:      M.ParseSocksaddr("192.0.2.2:52001"),
					Destination: M.Socksaddr{Addr: ip.Unmap(), Port: 80},
				})
			}()
			if _, err := io.WriteString(a, "ping"); err != nil {
				t.Fatal(err)
			}
			got := make([]byte, 4)
			if _, err := io.ReadFull(a, got); err != nil || string(got) != "ping" {
				t.Fatalf("application payload was not returned: got=%q err=%v", got, err)
			}
			if err := <-proxyDone; err != nil {
				t.Fatal(err)
			}
			_ = a.Close()
			select {
			case err := <-done:
				if err != nil {
					t.Fatal(err)
				}
			case <-ctx.Done():
				t.Fatal("relay did not close")
			}
		})
	}
}

func TestRuntimeConfigAcceptsCanonicalAndLegacyRuleSpelling(t *testing.T) {
	for _, tc := range []struct{ input, expect string }{
		{`{"rules":["MATCH,REJECT"]}`, "MATCH,REJECT"},
		{`{"rule":["MATCH,DIRECT"]}`, "MATCH,DIRECT"},
		{`{"rules":["MATCH,REJECT"],"rule":["MATCH,DIRECT"]}`, "MATCH,REJECT"},
	} {
		cfg, err := decodeRuntimeRawConfig([]byte(tc.input))
		if err != nil || !reflect.DeepEqual(cfg.Rule, []string{tc.expect}) {
			t.Fatalf("rules=%v err=%v", cfg.Rule, err)
		}
	}
	if _, err := decodeRuntimeRawConfig([]byte(`{"rules":"MATCH,DIRECT"}`)); err == nil {
		t.Fatal("malformed rule list must not silently disappear")
	}
}

func TestRuntimeMissingModeDefaultsToNativeRuleMode(t *testing.T) {
	for _, input := range []string{`{}`, `{"mode":null}`, `{"mode":"rule"}`, `{"mode":"global"}`, `{"mode":"direct"}`} {
		got, err := decodeRuntimeRawConfig([]byte(input))
		if err != nil {
			t.Fatal(err)
		}
		want, err := config.UnmarshalRawConfig([]byte(input))
		if err != nil {
			t.Fatal(err)
		}
		if got.Mode != want.Mode {
			t.Errorf("%s: app bridge mode %s, native YAML mode %s", input, got.Mode, want.Mode)
		}
	}
}

func TestRuntimeConfigPreservesMixedPortClientAccess(t *testing.T) {
	previous := inbound.AllowedIPs()
	defer inbound.SetAllowedIPs(previous)
	for _, tc := range []struct {
		input   string
		allowed bool
	}{
		{`{"mixed-port":7890}`, true},
		{`{"mixed-port":7890,"lan-allowed-ips":["127.0.0.0/8"]}`, true},
		{`{"mixed-port":7890,"lan-allowed-ips":[]}`, false},
	} {
		raw, err := decodeRuntimeRawConfig([]byte(tc.input))
		if err != nil {
			t.Fatal(err)
		}
		inbound.SetAllowedIPs(raw.LanAllowedIPs)
		// This is the same acceptance check used by the real mixed listener.
		accepted := inbound.IsRemoteAddrDisAllowed(&net.TCPAddr{IP: net.ParseIP("127.0.0.1"), Port: 12345})
		if accepted != tc.allowed {
			t.Errorf("%s: mixed-port client accepted=%t, want %t", tc.input, accepted, tc.allowed)
		}
	}
}
