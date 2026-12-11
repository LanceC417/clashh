// Package tunprobe keeps only bounded, aggregate diagnostics. It never
// retains IPs, ports other than classification, names or payload data.
package tunprobe

import (
	"encoding/binary"
	"encoding/json"
	"net/netip"
	"strconv"
	"sync/atomic"
	"time"
)

const FixturePort = 38089
const window = 2 * time.Minute

type counters struct {
	rx, tx, rx4, rx6, rxOther, rxTCP, rxUDP, dnsRX, dnsTX, fixtureRX, fixtureTX      atomic.Uint64
	rxNoData, rxErrors, txErrors, establishedTCP, establishedUDP, fixtureEstablished atomic.Uint64
	lastRXErrno, lastTXErrno                                                         atomic.Uint64
	started, until                                                                   time.Time
	fake4, fake6                                                                     netip.Prefix
	groupDialErrors                                                                  groupDialErrors
	tcpStages                                                                        [20]atomic.Uint64
	dnsRCodes                                                                        [16]atomic.Uint64
	dnsA, dnsAAAA, dnsFake, dnsPartial                                               atomic.Uint64
}

var current atomic.Pointer[counters]

func Begin() { BeginWithFakeRanges(netip.Prefix{}, netip.Prefix{}) }
func BeginWithFakeRanges(v4, v6 netip.Prefix) {
	now := time.Now()
	current.Store(&counters{started: now, until: now.Add(window), fake4: v4, fake6: v6})
}

func Clear() { current.Store(nil) }

func active() *counters {
	c := current.Load()
	if c == nil || time.Now().After(c.until) {
		return nil
	}
	return c
}

func Enabled() bool { return active() != nil }

// Classify reads only IP version, protocol and two transport port numbers.
func classify(head []byte, outgoing bool) (version, protocol uint8, dns, fixture bool) {
	if len(head) < 1 {
		return
	}
	version = head[0] >> 4
	i := 0
	switch version {
	case 4:
		if len(head) < 20 || binary.BigEndian.Uint16(head[6:8])&0x1fff != 0 {
			return
		}
		protocol, i = head[9], int(head[0]&15)*4
		if i < 20 {
			return
		}
	case 6:
		if len(head) < 40 {
			return
		}
		protocol, i = head[6], 40
	default:
		return
	}
	if (protocol != 6 && protocol != 17) || len(head) < i+4 {
		return
	}
	if outgoing {
		i -= 2
	}
	port := binary.BigEndian.Uint16(head[i+2 : i+4])
	return version, protocol, port == 53, protocol == 6 && port == FixturePort
}

func RX(head []byte) {
	c := active()
	if c == nil {
		return
	}
	c.rx.Add(1)
	ip, proto, dns, fixture := classify(head, false)
	switch ip {
	case 4:
		c.rx4.Add(1)
	case 6:
		c.rx6.Add(1)
	default:
		c.rxOther.Add(1)
	}
	if proto == 6 {
		c.rxTCP.Add(1)
	} else if proto == 17 {
		c.rxUDP.Add(1)
	}
	if dns {
		c.dnsRX.Add(1)
	}
	if fixture {
		c.fixtureRX.Add(1)
	}
}

func TX(head []byte) {
	c := active()
	if c == nil {
		return
	}
	c.tx.Add(1)
	ip, proto, dns, fixture := classify(head, true)
	if dns {
		c.dnsTX.Add(1)
		c.countDNSResponse(ip, proto, head)
	}
	if fixture {
		c.fixtureTX.Add(1)
	}
}

func RXError(errno uintptr) {
	c := active()
	if c == nil {
		return
	}
	if errno == 0 {
		c.rxNoData.Add(1)
		return
	}
	c.rxErrors.Add(1)
	c.lastRXErrno.Store(uint64(errno))
}
func TXError(errno uintptr) {
	c := active()
	if c == nil {
		return
	}
	c.txErrors.Add(1)
	c.lastTXErrno.Store(uint64(errno))
}

// ObserveTCPStage accepts only fixed enumerated events from the pinned tunnel.
func ObserveTCPStage(stage uint8) {
	if c := active(); c != nil && int(stage) < len(c.tcpStages) {
		c.tcpStages[stage].Add(1)
	}
}

func Established(tcp bool, port uint16) {
	c := active()
	if c == nil {
		return
	}
	if tcp {
		c.establishedTCP.Add(1)
	} else {
		c.establishedUDP.Add(1)
	}
	if tcp && port == FixturePort {
		c.fixtureEstablished.Add(1)
	}
}

// TCPRouteTotals holds sampled connection counts, never a route or node name.
type TCPRouteTotals struct {
	Direct, Denied, Other, Unknown uint64
}

func (r *TCPRouteTotals) Observe(leaf string) {
	switch leaf {
	case "DIRECT", "COMPATIBLE":
		r.Direct++
	case "REJECT", "REJECT-DROP", "PASS", "PASS-RULE":
		r.Denied++
	case "":
		r.Unknown++
	default:
		// A custom leaf may be a user-defined DIRECT or REJECT adapter.
		// Do not label this bucket "proxy" or retain the name.
		r.Other++
	}
}

// DirectRuleTotals distinguishes where a direct leaf was selected without
// exporting rule payloads, group names, destination names or addresses.
type DirectRuleTotals struct {
	Group, GeoIP, GeoSite, Domain, RuleSet, Match, Other uint64
}

func (r *DirectRuleTotals) Observe(leaf string, chainLen int, ruleType string) {
	if leaf != "DIRECT" && leaf != "COMPATIBLE" {
		return
	}
	if chainLen > 1 {
		r.Group++
		return
	}
	switch ruleType {
	case "GeoIP", "GEOIP":
		r.GeoIP++
	case "GeoSite", "GEOSITE":
		r.GeoSite++
	case "Domain", "DomainSuffix", "DomainKeyword", "DomainRegex":
		r.Domain++
	case "RuleSet", "RULE-SET":
		r.RuleSet++
	case "Match", "MATCH":
		r.Match++
	default:
		r.Other++
	}
}

type PayloadTotals struct {
	TCPUp, TCPDown, UDPUp, UDPDown, Samples uint64
	TCPRoutes, TCPRoutesWithResponse        TCPRouteTotals
	TCPDirectRules                          DirectRuleTotals
}

func Snapshot() string { return SnapshotWithPayload(nil) }

func SnapshotWithPayload(read func(time.Time) PayloadTotals) string {
	c := active()
	if c == nil {
		return ""
	}
	stats := map[string]uint64{
		"rx": c.rx.Load(), "tx": c.tx.Load(), "v4": c.rx4.Load(), "v6": c.rx6.Load(), "other": c.rxOther.Load(),
		"tcp": c.rxTCP.Load(), "udp": c.rxUDP.Load(), "dnsRX": c.dnsRX.Load(), "dnsTX": c.dnsTX.Load(),
		"fixtureRX": c.fixtureRX.Load(), "fixtureTX": c.fixtureTX.Load(), "fixtureFlows": c.fixtureEstablished.Load(),
		"tcpFlows": c.establishedTCP.Load(), "udpFlows": c.establishedUDP.Load(), "rxErrors": c.rxErrors.Load(),
		"txErrors": c.txErrors.Load(), "rxEmpty": c.rxNoData.Load(), "rxErrno": c.lastRXErrno.Load(), "txErrno": c.lastTXErrno.Load(),
		"dnsA": c.dnsA.Load(), "dnsAAAA": c.dnsAAAA.Load(), "dnsFake": c.dnsFake.Load(), "dnsPartial": c.dnsPartial.Load(),
	}
	for idx, key := range [...]string{
		"tcpAccepted", "tcpMetadataDrop", "tcpRuleError", "tcpDialAttempt",
		"tcpDialError", "tcpDialReturned", "tcpEarlyWriteError", "tcpConnectExhausted",
		"tcpModeDirect", "tcpModeGlobal", "tcpRuleFallback", "tcpRuleMatched",
		"tcpDialTargetDirect", "tcpDialTargetDenied", "tcpDialTargetGroup", "tcpDialTargetOther",
		"tcpDialErrorTargetDirect", "tcpDialErrorTargetDenied", "tcpDialErrorTargetGroup", "tcpDialErrorTargetOther",
	} {
		stats[key] = c.tcpStages[idx].Load()
	}
	for idx, key := range [...]string{"tcpGroupFailDNS", "tcpGroupFailLoop", "tcpGroupFailRoute", "tcpGroupFailTimeout", "tcpGroupFailRefused", "tcpGroupFailPermission", "tcpGroupFailOther"} {
		stats[key] = c.groupDialErrors[idx].Load()
	}
	for idx := range c.dnsRCodes {
		stats["dnsRcode"+strconv.Itoa(idx)] = c.dnsRCodes[idx].Load()
	}
	if read != nil {
		totals := read(c.started)
		stats["tcpPayloadUp"], stats["tcpPayloadDown"] = totals.TCPUp, totals.TCPDown
		stats["udpPayloadUp"], stats["udpPayloadDown"] = totals.UDPUp, totals.UDPDown
		stats["tcpDirect"], stats["tcpDenied"] = totals.TCPRoutes.Direct, totals.TCPRoutes.Denied
		stats["tcpOther"], stats["tcpUnknown"] = totals.TCPRoutes.Other, totals.TCPRoutes.Unknown
		stats["tcpDirectWithResponse"], stats["tcpDeniedWithResponse"] = totals.TCPRoutesWithResponse.Direct, totals.TCPRoutesWithResponse.Denied
		stats["tcpOtherWithResponse"], stats["tcpUnknownWithResponse"] = totals.TCPRoutesWithResponse.Other, totals.TCPRoutesWithResponse.Unknown
		dr := totals.TCPDirectRules
		stats["tcpDirectViaGroup"], stats["tcpDirectGeoIP"], stats["tcpDirectGeoSite"] = dr.Group, dr.GeoIP, dr.GeoSite
		stats["tcpDirectDomain"], stats["tcpDirectRuleSet"], stats["tcpDirectMatch"], stats["tcpDirectOtherRule"] =
			dr.Domain, dr.RuleSet, dr.Match, dr.Other
		if flows := stats["tcpFlows"] + stats["udpFlows"]; flows > totals.Samples {
			stats["trackerOmitted"] = flows - totals.Samples
		} else {
			stats["trackerOmitted"] = 0
		}
	}

	data, _ := json.Marshal(stats)
	return string(data)
}
