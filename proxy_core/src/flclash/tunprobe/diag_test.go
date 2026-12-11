package tunprobe

import (
	"encoding/binary"
	"encoding/json"
	"net"
	"net/netip"
	"strings"

	D "github.com/miekg/dns"
	"testing"
	"time"
)

func ipv4Frame(protocol byte, src, dst uint16) []byte {
	p := make([]byte, 24)
	p[0], p[9] = 0x45, protocol
	binary.BigEndian.PutUint16(p[20:22], src)
	binary.BigEndian.PutUint16(p[22:24], dst)
	return p
}

func TestCountsOnlySyntheticAndProtocolMetadata(t *testing.T) {
	Begin()
	defer Clear()
	RX(ipv4Frame(6, 49152, FixturePort))
	RX(ipv4Frame(17, 49153, 53))
	RX([]byte{5})
	TX(ipv4Frame(6, FixturePort, 49152))
	TX(ipv4Frame(17, 53, 49153))
	RXError(13)
	TXError(1)
	Established(true, FixturePort)
	var counters map[string]int
	if err := json.Unmarshal([]byte(Snapshot()), &counters); err != nil {
		t.Fatal(err)
	}
	for key, want := range map[string]int{
		"rx": 3, "tx": 2, "v4": 2, "other": 1, "tcp": 1, "udp": 1, "dnsRX": 1, "dnsTX": 1,
		"fixtureRX": 1, "fixtureTX": 1, "fixtureFlows": 1, "rxErrors": 1, "rxErrno": 13, "txErrors": 1, "txErrno": 1,
	} {
		if counters[key] != want {
			t.Errorf("%s: got %d want %d", key, counters[key], want)
		}
	}
}

func TestExpiredWindowDoesNotCaptureOrReport(t *testing.T) {
	current.Store(&counters{until: time.Now().Add(-time.Second)})
	defer Clear()
	RX(ipv4Frame(6, 50000, FixturePort))
	if Enabled() || Snapshot() != "" || current.Load().rx.Load() != 0 {
		t.Fatal("expired counters active")
	}
}

func TestDNSWireCountersReportOnlyAnswersAndBaseRCodes(t *testing.T) {
	BeginWithFakeRanges(netip.MustParsePrefix("198.18.0.0/16"), netip.Prefix{})
	defer Clear()
	q := new(D.Msg).SetQuestion("local-synthetic.invalid.", D.TypeA)
	ok := new(D.Msg).SetReply(q)
	ok.Compress = true
	ok.Answer = []D.RR{
		&D.A{Hdr: D.RR_Header{Name: q.Question[0].Name, Rrtype: D.TypeA, Class: D.ClassINET}, A: net.IPv4(198, 18, 0, 4)},
		&D.AAAA{Hdr: D.RR_Header{Name: q.Question[0].Name, Rrtype: D.TypeAAAA, Class: D.ClassINET}, AAAA: net.ParseIP("2001:db8::2")},
	}
	fail := new(D.Msg).SetRcode(q, D.RcodeServerFailure)
	for _, tc := range []struct {
		msg      *D.Msg
		truncate bool
	}{{ok, false}, {fail, false}, {ok, true}} {
		wire, err := tc.msg.Pack()
		if err != nil {
			t.Fatal(err)
		}
		p := append(ipv4Frame(17, 53, 53000), 0, 0, 0, 0)
		binary.BigEndian.PutUint16(p[24:26], uint16(len(wire)+8))
		if tc.truncate {
			wire = wire[:len(wire)-5]
		}
		TX(append(p, wire...))
	}
	s := SnapshotWithPayload(func(since time.Time) PayloadTotals {
		if since.IsZero() || time.Since(since) > window {
			t.Fatal("wrong diagnostic window")
		}
		return PayloadTotals{TCPUp: 24, TCPDown: 17, UDPUp: 5, UDPDown: 4}
	})
	if strings.Contains(s, "synthetic") || strings.Contains(s, "198.18") || strings.Contains(s, "2001:") {
		t.Fatal("private packet field leaked")
	}
	var counters map[string]uint64
	if err := json.Unmarshal([]byte(s), &counters); err != nil {
		t.Fatal(err)
	}
	for k, v := range map[string]uint64{
		"dnsTX": 3, "dnsRcode0": 2, "dnsRcode2": 1, "dnsA": 1, "dnsAAAA": 1, "dnsFake": 1, "dnsPartial": 1,
		"tcpPayloadUp": 24, "tcpPayloadDown": 17, "udpPayloadUp": 5, "udpPayloadDown": 4,
	} {
		if counters[k] != v {
			t.Errorf("%s=%d, want %d", k, counters[k], v)
		}
	}
}

func TestExpiredSnapshotDoesNotSamplePayload(t *testing.T) {
	current.Store(&counters{until: time.Now().Add(-time.Second)})
	defer Clear()
	got := SnapshotWithPayload(func(time.Time) PayloadTotals {
		t.Fatal("expired observer sampled trackers")
		return PayloadTotals{}
	})
	if got != "" {
		t.Fatal(got)
	}
}

func TestTCPRouteBucketsNeverExposeNodeNames(t *testing.T) {
	Begin()
	defer Clear()
	const privateLabel = "private-node-fixture"
	s := SnapshotWithPayload(func(time.Time) PayloadTotals {
		var totals PayloadTotals
		for _, leaf := range []string{"DIRECT", "COMPATIBLE", "REJECT", "REJECT-DROP", "PASS", privateLabel, ""} {
			totals.TCPRoutes.Observe(leaf)
		}
		totals.TCPRoutesWithResponse.Observe(privateLabel)
		return totals
	})
	if strings.Contains(s, privateLabel) {
		t.Fatal("node name leaked")
	}
	var got map[string]uint64
	if err := json.Unmarshal([]byte(s), &got); err != nil {
		t.Fatal(err)
	}
	for k, want := range map[string]uint64{
		"tcpDirect": 2, "tcpDenied": 3, "tcpOther": 1, "tcpUnknown": 1,
		"tcpDirectWithResponse": 0, "tcpDeniedWithResponse": 0, "tcpOtherWithResponse": 1, "tcpUnknownWithResponse": 0,
	} {
		if got[k] != want {
			t.Errorf("%s=%d, want %d", k, got[k], want)
		}
	}
}

func TestTCPStageCountersAreBoundedAndReset(t *testing.T) {
	Begin()
	defer Clear()
	for _, stage := range []uint8{0, 3, 4, 3, 5, 6, 7, 12, 14, 14, 18, 20, 42, 255} {
		ObserveTCPStage(stage)
	}
	read := func() map[string]uint64 {
		var m map[string]uint64
		if err := json.Unmarshal([]byte(Snapshot()), &m); err != nil {
			t.Fatal(err)
		}
		return m
	}
	for k, want := range map[string]uint64{"tcpAccepted": 1, "tcpDialAttempt": 2, "tcpDialError": 1, "tcpDialReturned": 1, "tcpEarlyWriteError": 1, "tcpConnectExhausted": 1, "tcpMetadataDrop": 0, "tcpRuleError": 0, "tcpDialTargetDirect": 1, "tcpDialTargetDenied": 0, "tcpDialTargetGroup": 2, "tcpDialErrorTargetGroup": 1, "tcpDialErrorTargetOther": 0} {
		if got := read()[k]; got != want {
			t.Errorf("%s=%d, want %d", k, got, want)
		}
	}
	Begin()
	if got := read()["tcpDialAttempt"]; got != 0 {
		t.Fatalf("stage carried between sessions: %d", got)
	}
}

func TestDirectRuleBucketsSeparatePolicyFromGroup(t *testing.T) {
	Begin()
	defer Clear()
	s := SnapshotWithPayload(func(time.Time) PayloadTotals {
		var totals PayloadTotals
		totals.TCPDirectRules.Observe("DIRECT", 1, "GeoIP")
		totals.TCPDirectRules.Observe("DIRECT", 2, "GeoIP")
		totals.TCPDirectRules.Observe("COMPATIBLE", 3, "Match")
		totals.TCPDirectRules.Observe("DIRECT", 1, "Match")
		totals.TCPDirectRules.Observe("private-fixture", 4, "GeoIP")
		return totals
	})
	var got map[string]uint64
	if err := json.Unmarshal([]byte(s), &got); err != nil {
		t.Fatal(err)
	}
	for k, want := range map[string]uint64{"tcpDirectViaGroup": 2, "tcpDirectGeoIP": 1, "tcpDirectMatch": 1, "tcpDirectGeoSite": 0} {
		if got[k] != want {
			t.Errorf("%s=%d, want %d", k, got[k], want)
		}
	}
}
