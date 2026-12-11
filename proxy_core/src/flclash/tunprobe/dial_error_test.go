package tunprobe

import (
	"encoding/json"
	"fmt"
	"net"
	"strings"
	"syscall"
	"testing"

	"github.com/metacubex/mihomo/component/loopback"
	"github.com/metacubex/mihomo/component/resolver"
)

func TestGroupDialFailuresUseOnlyFixedCategories(t *testing.T) {
	Begin()
	defer Clear()
	cases := []struct {
		err error
		key string
	}{
		{resolver.ErrIPNotFound, "tcpGroupFailDNS"},
		{&net.DNSError{Err: "fixture arbitrary text", Name: "private-fixture.invalid"}, "tcpGroupFailDNS"},
		{loopback.ErrReject, "tcpGroupFailLoop"},
		{syscall.ENETUNREACH, "tcpGroupFailRoute"},
		{syscall.EHOSTUNREACH, "tcpGroupFailRoute"},
		{syscall.ETIMEDOUT, "tcpGroupFailTimeout"},
		{syscall.ECONNREFUSED, "tcpGroupFailRefused"},
		{syscall.EACCES, "tcpGroupFailPermission"},
		{syscall.ECONNRESET, "tcpGroupFailOther"},
	}
	want := map[string]uint64{}
	for _, c := range cases {
		ObserveGroupDialError(fmt.Errorf("private-fixture.invalid: %w", c.err))
		want[c.key]++
	}
	ObserveGroupDialError(nil)
	snapshot := Snapshot()
	if strings.Contains(snapshot, "fixture") && strings.Contains(snapshot, "private-fixture.invalid") {
		t.Fatal("snapshot exposed address or raw error")
	}
	var got map[string]uint64
	if err := json.Unmarshal([]byte(snapshot), &got); err != nil {
		t.Fatal(err)
	}
	for key, value := range want {
		if got[key] != value {
			t.Errorf("%s=%d want %d", key, got[key], value)
		}
	}
}
