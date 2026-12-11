//go:build with_gvisor

package main

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"fmt"
	"io"
	"net"
	"net/http/httptest"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/metacubex/gvisor/pkg/tcpip"
	"github.com/metacubex/gvisor/pkg/tcpip/adapters/gonet"
	"github.com/metacubex/gvisor/pkg/tcpip/header"
	"github.com/metacubex/gvisor/pkg/tcpip/link/channel"
	"github.com/metacubex/gvisor/pkg/tcpip/stack"
	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/hub/executor"
	"github.com/metacubex/mihomo/listener/sing"
	"github.com/metacubex/mihomo/listener/sing_tun"
	"github.com/metacubex/mihomo/transport/socks5"
	"github.com/metacubex/mihomo/tunnel"
	tun "github.com/metacubex/sing-tun"
	"github.com/metacubex/sing/common/logger"
	D "github.com/miekg/dns"
)

// A raw IPv4 link with no host routes, sockets, or real TUN descriptor.
type inMemoryIPLink struct{ endpoint *channel.Endpoint }

func (l inMemoryIPLink) Read([]byte) (int, error)                     { return 0, io.ErrClosedPipe }
func (l inMemoryIPLink) Write([]byte) (int, error)                    { return 0, io.ErrClosedPipe }
func (l inMemoryIPLink) WritePacket(*stack.PacketBuffer) (int, error) { return 0, io.ErrClosedPipe }
func (l inMemoryIPLink) Close() error                                 { l.endpoint.Close(); return nil }
func (l inMemoryIPLink) NewEndpoint() (stack.LinkEndpoint, stack.NICOptions, error) {
	return l.endpoint, stack.NICOptions{}, nil
}

func bridgeRawIPv4(ctx context.Context, src, dst *channel.Endpoint) {
	for {
		pkt := src.ReadContext(ctx)
		if pkt == nil {
			return
		}
		// Strip all gVisor packet metadata: the other stack receives raw bytes
		// just as it would from an Android/Harmony VPN-owned descriptor.
		raw := pkt.ToBuffer()
		pkt.DecRef()
		fresh := stack.NewPacketBuffer(stack.PacketBufferOptions{Payload: raw})
		dst.InjectInbound(header.IPv4ProtocolNumber, fresh)
		fresh.DecRef()
	}
}

// SOCKS5 UDP association, receiving and echoing only one synthetic packet.
func testSocksUDPEcho(t *testing.T, target netip.AddrPort, body string) (int, <-chan error) {
	t.Helper()
	control, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	outlet, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: control.Addr().(*net.TCPAddr).Port})
	if err != nil {
		_ = control.Close()
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = control.Close(); _ = outlet.Close() })
	done := make(chan error, 1)
	go func() {
		run := func() error {
			conn, err := control.Accept()
			if err != nil {
				return err
			}
			defer conn.Close()
			deadline := time.Now().Add(3 * time.Second)
			_ = conn.SetDeadline(deadline)
			_ = outlet.SetDeadline(deadline)
			_, cmd, _, err := socks5.ServerHandshake(conn, nil)
			if err != nil {
				return err
			}
			if cmd != socks5.CmdUDPAssociate {
				return fmt.Errorf("expected UDP associate, got %d", cmd)
			}
			buf := make([]byte, 512)
			n, peer, err := outlet.ReadFromUDP(buf)
			if err != nil {
				return err
			}
			addr, payload, err := socks5.DecodeUDPPacket(buf[:n])
			if err != nil {
				return err
			}
			if !bytes.Equal(addr, socks5.AddrFromStdAddrPort(target)) || string(payload) != body {
				return fmt.Errorf("SOCKS UDP got a different synthetic packet")
			}
			wire, err := socks5.EncodeUDPPacket(addr, payload)
			if err != nil {
				return err
			}
			if _, err = outlet.WriteToUDP(wire, peer); err != nil {
				return err
			}
			// Keep the control socket alive until the client has consumed the reply.
			done <- nil
			_, _ = io.Copy(io.Discard, conn)
			return nil
		}
		if err := run(); err != nil {
			done <- err
		}
	}()
	return control.Addr().(*net.TCPAddr).Port, done
}

func TestRawIPv4UDPAndTCPThroughGVisor(t *testing.T) {
	const host = "clashh-gvisor-fixture.invalid"
	prefix := netip.MustParsePrefix("198.18.0.0/16")
	for _, scenario := range []string{"implicit-rule", "rule", "global", "rule/provider-reload", "global/provider-reload"} {
		t.Run(scenario, func(t *testing.T) {
			mode, _, lateProvider := strings.Cut(scenario, "/")
			target := append([]byte{byte(len(host))}, []byte(host)...)
			target = append(target, 1, 187) // TCP 443
			// Reuse only the public Go fixture certificate; the SOCKS outlet
			// responds on its accepted connection and never dials a target.
			certFixture := httptest.NewTLSServer(nil)
			keys := certFixture.TLS.Certificates
			roots := x509.NewCertPool()
			roots.AddCert(certFixture.Certificate())
			certFixture.Close()
			port, proxyDone := testSocksServeAt(t, 3, target, func(conn net.Conn) error {
				stream := tls.Server(conn, &tls.Config{Certificates: keys, MinVersion: tls.VersionTLS12})
				defer stream.Close()
				if err := stream.Handshake(); err != nil {
					return err
				}
				var request [4]byte
				if _, err := io.ReadFull(stream, request[:]); err != nil {
					return err
				}
				if string(request[:]) != "ping" {
					return fmt.Errorf("unexpected TLS fixture request")
				}
				_, err := stream.Write(bytes.Repeat([]byte("pong"), 8*1024))
				return err
			})
			udpTarget := netip.MustParseAddrPort("192.0.2.123:443")
			udpPort, udpDone := testSocksUDPEcho(t, udpTarget, "datagram")
			body := fmt.Sprintf(`{"mode":"%s","profile":{"store-selected":false},"dns":{"enable":true,"enhanced-mode":"fake-ip","fake-ip-range":"198.18.0.1/16","default-nameserver":["127.0.0.1"],"nameserver":["127.0.0.1"]},"proxies":[{"name":"fixture-node","type":"socks5","server":"127.0.0.1","port":%d},{"name":"fixture-udp","type":"socks5","udp":true,"server":"127.0.0.1","port":%d}],"proxy-groups":[{"name":"rules-node","type":"select","proxies":["REJECT","fixture-node"]}],"rules":["DOMAIN,%s,rules-node","IP-CIDR,192.0.2.123/32,fixture-udp,no-resolve","MATCH,REJECT"]}`, mode, port, udpPort, host)
			if mode == "implicit-rule" {
				body = strings.Replace(body, `"mode":"implicit-rule",`, "", 1)
			}
			var providerPath string
			var writeProvider func(string)
			if lateProvider {
				dir := t.TempDir()
				oldHome := C.Path.HomeDir()
				C.SetHomeDir(dir)
				t.Cleanup(func() { C.SetHomeDir(oldHome) })
				providerPath = filepath.Join(dir, "fixture.yaml")
				writeProvider = func(name string) {
					t.Helper()
					body := fmt.Sprintf("proxies:\n- {name: %s, type: socks5, server: 127.0.0.1, port: %d}\n", name, port)
					if err := os.WriteFile(providerPath, []byte(body), 0600); err != nil {
						t.Fatal(err)
					}
				}
				writeProvider("other-node")
				body = strings.Replace(body, `"proxies":[{"name":"fixture-node","type":"socks5","server":"127.0.0.1","port":`+fmt.Sprint(port)+`},`, `"proxy-providers":{"late":{"type":"file","path":"fixture.yaml"}},"proxies":[`, 1)
				body = strings.Replace(body, `"proxies":["REJECT","fixture-node"]`, `"proxies":["REJECT"],"use":["late"]`, 1)
			}
			raw, err := decodeRuntimeRawConfig([]byte(body))
			if err != nil {
				t.Fatal(err)
			}
			expectedMode := tunnel.Rule
			selection := map[string]string{"rules-node": "fixture-node"}
			if mode == "global" {
				expectedMode = tunnel.Global
				selection["GLOBAL"] = "fixture-node"
				if lateProvider {
					selection["GLOBAL"] = "rules-node"
				}
			}
			t.Cleanup(executor.Shutdown)
			if lateProvider {
				initial, err := config.ParseRawConfig(&raw)
				if err != nil {
					t.Fatal(err)
				}
				executor.ApplyConfig(initial, true)
				retained := applyExplicitSelections(tunnel.Tunnel.Proxies(), selection)
				// Recompose and replay the retained selection while the node is still absent.
				dnsReload := runtimeProfileWithDNS(raw, "127.0.0.1:53")
				dnsReload.Tun.Enable = false // The fixture owns its own in-memory TUN.
				reloaded, err := config.ParseRawConfig(dnsReload)
				if err != nil {
					t.Fatal(err)
				}
				executor.ApplyConfig(reloaded, true)
				applyExplicitSelections(tunnel.Tunnel.Proxies(), retained)
				group := tunnel.Tunnel.Proxies()["rules-node"]
				metadata := &C.Metadata{NetWork: C.TCP, Type: C.TUN}
				if got := group.Unwrap(metadata, false).Name(); got != "REJECT" {
					t.Fatalf("unexpected leaf before refresh: %q", got)
				}
				writeProvider("fixture-node")
				if err := tunnel.Tunnel.Providers()["late"].Update(); err != nil {
					t.Fatal(err)
				}
				if got := group.Unwrap(metadata, false).Name(); got != "fixture-node" {
					t.Fatalf("saved node not restored after DNS reload and provider refresh: %q", got)
				}
			} else {
				cfg, err := config.ParseRawConfig(&raw)
				if err != nil {
					t.Fatal(err)
				}
				executor.ApplyConfig(cfg, true)
				if picks := applyExplicitSelections(tunnel.Tunnel.Proxies(), selection); len(picks) != len(selection) {
					t.Fatal(picks)
				}
			}
			if got := tunnel.Mode(); got != expectedMode {
				t.Fatalf("mode=%v, want %v", got, expectedMode)
			}

			ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
			defer cancel()
			deadline, _ := ctx.Deadline()
			clientEP, vpnEP := channel.New(64, 1500, ""), channel.New(64, 1500, "")
			client, err := tun.NewGVisorStack(clientEP)
			if err != nil {
				t.Fatal(err)
			}
			defer client.Close()
			clientAddr := tcpip.ProtocolAddress{Protocol: header.IPv4ProtocolNumber, AddressWithPrefix: tcpip.AddressWithPrefix{Address: tcpip.AddrFrom4([4]byte{192, 0, 2, 2}), PrefixLen: 32}}
			if err := client.AddProtocolAddress(tun.DefaultNIC, clientAddr, stack.AddressProperties{}); err != nil {
				t.Fatal(err)
			}

			h := &sing_tun.ListenerHandler{
				ListenerHandler: &sing.ListenerHandler{ListenerConfig: sing.ListenerConfig{Tunnel: tunnel.Tunnel, Type: C.TUN}},
				DnsAddrPorts:    []netip.AddrPort{netip.MustParseAddrPort("192.0.2.53:53")},
			}
			vpn, err := tun.NewStack("gvisor", tun.StackOptions{Context: ctx, Tun: inMemoryIPLink{vpnEP}, TunOptions: tun.Options{Inet4Address: []netip.Prefix{netip.MustParsePrefix("192.0.2.1/24")}}, UDPTimeout: time.Second, ICMPTimeout: time.Second, Handler: h, Logger: logger.NOP()})
			if err != nil {
				t.Fatal(err)
			}
			if err := vpn.Start(); err != nil {
				t.Fatal(err)
			}
			defer vpn.Close()
			var wg sync.WaitGroup
			wg.Add(2)
			go func() { defer wg.Done(); bridgeRawIPv4(ctx, clientEP, vpnEP) }()
			go func() { defer wg.Done(); bridgeRawIPv4(ctx, vpnEP, clientEP) }()
			defer func() { cancel(); wg.Wait(); clientEP.Close(); vpnEP.Close() }()

			dnsAddr := tcpip.FullAddress{NIC: tun.DefaultNIC, Addr: tcpip.AddrFrom4([4]byte{192, 0, 2, 53}), Port: 53}
			dns, err := gonet.DialUDP(client, nil, &dnsAddr, header.IPv4ProtocolNumber)
			if err != nil {
				t.Fatal(err)
			}
			defer dns.Close()
			_ = dns.SetDeadline(deadline)
			query := new(D.Msg).SetQuestion(host+".", D.TypeA)
			payload, err := query.Pack()
			if err != nil {
				t.Fatal(err)
			}
			if _, err := dns.Write(payload); err != nil {
				t.Fatal(err)
			}
			buf := make([]byte, 2048)
			n, err := dns.Read(buf)
			if err != nil {
				t.Fatalf("raw IPv4 UDP DNS round trip: %v", err)
			}
			var answer D.Msg
			if err := answer.Unpack(buf[:n]); err != nil {
				t.Fatal(err)
			}
			if answer.Id != query.Id || answer.Rcode != D.RcodeSuccess || len(answer.Answer) != 1 {
				t.Fatalf("DNS response: %v", answer)
			}
			ar, ok := answer.Answer[0].(*D.A)
			if !ok {
				t.Fatalf("wrong answer type: %T", answer.Answer[0])
			}
			ip, ok := netip.AddrFromSlice(ar.A)
			if !ok || !prefix.Contains(ip.Unmap()) {
				t.Fatalf("not a fake IPv4 address: %v", ip)
			}
			dest := tcpip.FullAddress{NIC: tun.DefaultNIC, Addr: tcpip.AddrFrom4(ip.Unmap().As4()), Port: 443}
			conn, err := gonet.DialContextTCP(ctx, client, dest, header.IPv4ProtocolNumber)
			if err != nil {
				t.Fatalf("raw IPv4 TCP connect: %v", err)
			}
			defer conn.Close()
			_ = conn.SetDeadline(deadline)
			// Use the certificate's reserved test name; the SOCKS CONNECT
			// assertion independently verifies the host recovered from fake DNS.
			secure := tls.Client(conn, &tls.Config{
				RootCAs: roots, ServerName: "example.com", MinVersion: tls.VersionTLS12,
			})
			defer secure.Close()
			if err := secure.HandshakeContext(ctx); err != nil {
				t.Fatalf("raw IPv4 TLS handshake: %v", err)
			}
			if _, err := io.WriteString(secure, "ping"); err != nil {
				t.Fatal(err)
			}
			want := bytes.Repeat([]byte("pong"), 8*1024)
			got := make([]byte, len(want))
			if n, err := io.ReadFull(secure, got); err != nil || !bytes.Equal(got, want) {
				t.Fatalf("raw IPv4 TLS response: read=%d want=%d err=%v", n, len(want), err)
			}
			if err := <-proxyDone; err != nil {
				t.Fatal(err)
			}
			if mode == "global" {
				// Explicitly select a separate, UDP-enabled SOCKS relay.
				picks := applyExplicitSelections(tunnel.Tunnel.Proxies(), map[string]string{"GLOBAL": "fixture-udp"})
				if len(picks) != 1 {
					t.Fatal(picks)
				}
			}
			gUDPAddr := tcpip.FullAddress{NIC: tun.DefaultNIC, Addr: tcpip.AddrFrom4(udpTarget.Addr().As4()), Port: udpTarget.Port()}
			clientUDP, err := gonet.DialUDP(client, nil, &gUDPAddr, header.IPv4ProtocolNumber)
			if err != nil {
				t.Fatal(err)
			}
			defer clientUDP.Close()
			_ = clientUDP.SetDeadline(deadline)
			if _, err = clientUDP.Write([]byte("datagram")); err != nil {
				t.Fatal(err)
			}
			n, err = clientUDP.Read(buf)
			if err != nil || string(buf[:n]) != "datagram" {
				select {
				case relayErr := <-udpDone:
					t.Fatalf("raw IPv4 UDP outside DNS: got=%q err=%v relay=%v", buf[:n], err, relayErr)
				default:
					t.Fatalf("raw IPv4 UDP outside DNS: got=%q err=%v", buf[:n], err)
				}
			}
			if err := <-udpDone; err != nil {
				t.Fatal(err)
			}

		})
	}
}
