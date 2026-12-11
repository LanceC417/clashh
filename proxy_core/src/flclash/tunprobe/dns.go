package tunprobe

import (
	"encoding/binary"
	"net/netip"
)

// dnsAnswerCounts inspects at most the bounded DNS wire prefix. It skips
// encoded names without resolving compression pointers or materializing names.
func dnsAnswerCounts(wire []byte, v4, v6 netip.Prefix) (rcode, a, aaaa, fake uint64, header, complete bool) {
	if len(wire) < 12 || wire[2]&0x80 == 0 {
		return
	}
	header = true
	rcode = uint64(wire[3] & 15) // base-header RCODE (no EDNS extension parsing)
	qd, an := int(binary.BigEndian.Uint16(wire[4:6])), int(binary.BigEndian.Uint16(wire[6:8]))
	if qd > 16 || an > 64 {
		return
	}
	skipName := func(i int) int {
		for i < len(wire) {
			l := int(wire[i])
			i++
			switch {
			case l == 0:
				return i
			case l >= 192 && i < len(wire):
				return i + 1
			case l <= 63 && i+l <= len(wire):
				i += l
			default:
				return -1
			}
		}
		return -1
	}
	i := 12
	for j := 0; j < qd; j++ {
		i = skipName(i)
		if i < 0 || i+4 > len(wire) {
			return
		}
		i += 4
	}
	for j := 0; j < an; j++ {
		i = skipName(i)
		if i < 0 || i+10 > len(wire) {
			return
		}
		kind, class, size := binary.BigEndian.Uint16(wire[i:]), binary.BigEndian.Uint16(wire[i+2:]), int(binary.BigEndian.Uint16(wire[i+8:]))
		i += 10
		if i+size > len(wire) {
			return
		}
		switch {
		case class == 1 && kind == 1 && size == 4:
			a++
			if v4.Contains(netip.AddrFrom4([4]byte(wire[i : i+size]))) {
				fake++
			}
		case class == 1 && kind == 28 && size == 16:
			aaaa++
			if v6.Contains(netip.AddrFrom16([16]byte(wire[i : i+size]))) {
				fake++
			}
		}
		i += size
	}
	complete = true
	return
}

func (c *counters) countDNSResponse(ip, proto uint8, head []byte) {
	offset := 0
	switch ip {
	case 4:
		offset = int(head[0]&15) * 4
	case 6:
		offset = 40
	default:
		return
	}
	// Only UDP DNS is inspected: no TCP stream reassembly in diagnostics.
	if proto != 17 || offset+8 > len(head) {
		return
	}
	n := (int(binary.BigEndian.Uint16(head[offset+4:])) - 8)
	if n < 12 {
		return
	}
	if end := offset + 8 + n; end < len(head) {
		head = head[:end]
	}
	rc, a, aaaa, fake, header, complete := dnsAnswerCounts(head[offset+8:], c.fake4, c.fake6)
	if !header {
		return
	}
	c.dnsRCodes[rc].Add(1)
	if !complete {
		c.dnsPartial.Add(1)
		return
	}
	c.dnsA.Add(a)
	c.dnsAAAA.Add(aaaa)
	c.dnsFake.Add(fake)
}
