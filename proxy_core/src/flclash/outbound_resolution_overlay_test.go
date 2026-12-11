//go:build clashh_test_managed_outbound

package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/netip"
	"strings"
	"syscall"
	"testing"

	"clashh/core/tunprobe"
	"github.com/metacubex/mihomo/component/dialer"
	"github.com/metacubex/mihomo/component/resolver"
)

type refusedFixtureResolver struct{ resolver.Resolver }

func (refusedFixtureResolver) Invalid() bool { return true }
func (refusedFixtureResolver) LookupIPv4(context.Context, string) ([]netip.Addr, error) {
	return nil, fmt.Errorf("synthetic resolver transport address private-fixture.invalid: %w", syscall.ECONNREFUSED)
}

func TestProxyHostResolverTransportFailureIsDNSStage(t *testing.T) {
	tunprobe.Begin()
	defer tunprobe.Clear()
	_, err := dialer.DialContext(context.Background(), "tcp4", "private-fixture.invalid:443", dialer.WithResolver(refusedFixtureResolver{}))
	if !errors.Is(err, syscall.ECONNREFUSED) {
		t.Fatalf("did not preserve resolver cause: %v", err)
	}
	tunprobe.ObserveGroupDialError(err)
	// Inject a socket refusal only after resolution as a contrast.
	tunprobe.ObserveGroupDialError(syscall.ECONNREFUSED)
	snap := tunprobe.Snapshot()
	if strings.Contains(snap, "private-fixture.invalid") {
		t.Fatal("hostname leaked into counters")
	}
	var got map[string]uint64
	if err := json.Unmarshal([]byte(snap), &got); err != nil {
		t.Fatal(err)
	}
	if got["tcpGroupFailDNS"] != 1 || got["tcpGroupFailRefused"] != 1 {
		t.Fatalf("DNS transport refusal was counted as an outbound socket refusal: dns=%d refused=%d", got["tcpGroupFailDNS"], got["tcpGroupFailRefused"])
	}
}
