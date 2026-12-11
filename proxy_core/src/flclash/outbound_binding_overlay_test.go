//go:build clashh_test_managed_outbound

package main

import (
	"context"
	"net"
	"net/netip"
	"testing"
	"time"

	"github.com/metacubex/mihomo/component/dialer"
)

func TestHarmonyOutboundIgnoresDesktopSocketRoutingOptions(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	oldIface, oldMark := dialer.DefaultInterface.Load(), dialer.DefaultRoutingMark.Load()
	defer func() { dialer.DefaultInterface.Store(oldIface); dialer.DefaultRoutingMark.Store(oldMark) }()
	const desktopOnly = "clashh-fixture-missing-interface"
	dialer.DefaultInterface.Store(desktopOnly)
	dialer.DefaultRoutingMark.Store(7)
	for _, test := range []struct {
		name    string
		options []dialer.Option
	}{
		{"global", nil},
		{"per-node", []dialer.Option{dialer.WithInterface(desktopOnly), dialer.WithRoutingMark(9)}},
	} {
		t.Run(test.name, func(t *testing.T) {
			conn, err := dialer.DialContext(ctx, "tcp4", listener.Addr().String(), test.options...)
			if err != nil {
				t.Fatalf("a desktop routing option blocked a protected-process TCP dial: %v", err)
			}
			conn.Close()
			// TEST-NET is only a routing hint to ListenPacket; it is not dialed.
			pc, err := dialer.ListenPacket(ctx, "udp4", "127.0.0.1:0", netip.MustParseAddrPort("192.0.2.1:443"), test.options...)
			if err != nil {
				t.Fatalf("a desktop routing option blocked a protected-process UDP socket: %v", err)
			}
			pc.Close()
		})
	}
}
