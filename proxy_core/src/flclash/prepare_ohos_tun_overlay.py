"""Adapt the two pinned dependencies for a HarmonyOS platform-owned TUN.

VpnConnection.create hands us a VPN virtual interface descriptor. gVisor's
ordinary socket-vs-device type check uses fstat, which HarmonyOS may refuse
on this descriptor. Using the interface type that the API already supplies
avoids an unnecessary metadata probe; it does not change system permissions
or ignore a failed read, write, or nonblocking setup.
"""

import json
import re
import sys
from pathlib import Path


def replace_once(source, anchor, replacement):
    if source.count(anchor) != 1:
        raise ValueError("pinned OHOS TUN overlay anchor changed; review the dependencies")
    return source.replace(anchor, replacement, 1)


def gvisor_endpoint(source):
    source = replace_once(source, "type Options struct {\n", """type Options struct {
	// RawIPTUN marks a descriptor explicitly supplied by the OS VPN API.
	// Such a device must use the raw IP dispatcher; it is not a packet socket.
	RawIPTUN bool

""")
    source = replace_once(source, """		isSocket, err := IsSocketFD(fd)
		if err != nil {
			return nil, err
		}
""", """		isSocket := false
		if !opts.RawIPTUN {
			var err error
			isSocket, err = IsSocketFD(fd)
			if err != nil {
				return nil, err
			}
		}
""")


    source = replace_once(source, 'var _ stack.LinkEndpoint = (*endpoint)(nil)', """// These callbacks are registered once before any endpoints start.
var rawIPProbeEnabled func() bool
var rawIPProbeRX, rawIPProbeTX func([]byte)
var rawIPProbeRXError, rawIPProbeTXError func(uintptr)

func RegisterRawIPTUNProbe(enabled func() bool, rx, tx func([]byte), rxError, txError func(uintptr)) {
	rawIPProbeEnabled, rawIPProbeRX, rawIPProbeTX = enabled, rx, tx
	rawIPProbeRXError, rawIPProbeTXError = rxError, txError
}

var _ stack.LinkEndpoint = (*endpoint)(nil)""")
    source = replace_once(source, 'type endpoint struct {\n', 'type endpoint struct {\n	rawIPTUN bool `state:"nosave"`\n')
    source = replace_once(source, 'e := &endpoint{\n		mtu:', 'e := &endpoint{\n		rawIPTUN: opts.RawIPTUN,\n		mtu:')
    return replace_once(source, """	if errno := rawfile.NonBlockingWriteIovec(fd, iovecs); errno != 0 {
		return tcpip.TranslateErrno(errno)
	}
	return nil
}""", """	errno := rawfile.NonBlockingWriteIovec(fd, iovecs)
	if e.rawIPTUN && rawIPProbeEnabled != nil && rawIPProbeEnabled() {
		if errno != 0 {
			rawIPProbeTXError(uintptr(errno))
		} else {
			// Send only classification fields to the counters, not packet contents.
			network, transport := pkt.NetworkHeader().Slice(), pkt.TransportHeader().Slice()
			var prefix [80]byte
			n := copy(prefix[:], network)
			n += copy(prefix[n:], transport)
			// Copy only a bounded DNS answer prefix for outgoing UDP/53.
			// The observer counts wire-header facts and never logs the bytes.
			if len(transport) == 8 && transport[0] == 0 && transport[1] == 53 {
				var dnsPrefix [640]byte
				m := copy(dnsPrefix[:], prefix[:n])
				size := pkt.Data().Size()
				if size > len(dnsPrefix)-m { size = len(dnsPrefix)-m }
				if size > 0 {
					if data, ok := pkt.Data().PullUp(size); ok { m += copy(dnsPrefix[m:], data) }
				}
				rawIPProbeTX(dnsPrefix[:m])
			} else {
				rawIPProbeTX(prefix[:n])
			}
		}
	}
	if errno != 0 {
		return tcpip.TranslateErrno(errno)
	}
	return nil
}""")


def gvisor_dispatcher(source):
    source = replace_once(source, """	n, errno := rawfile.BlockingReadvUntilStopped(d.EFD, d.fd, d.buf.nextIovecs())
	if n <= 0 || errno != 0 {
		return false, tcpip.TranslateErrno(errno)
	}""", """	n, errno := rawfile.BlockingReadvUntilStopped(d.EFD, d.fd, d.buf.nextIovecs())
	if n <= 0 || errno != 0 {
		if d.e.rawIPTUN && rawIPProbeRXError != nil {
			rawIPProbeRXError(uintptr(errno))
		}
		return false, tcpip.TranslateErrno(errno)
	}""")
    return replace_once(source, """		Payload: d.buf.pullBuffer(n),
	})
	defer pkt.DecRef()
""", """		Payload: d.buf.pullBuffer(n),
	})
	defer pkt.DecRef()
	if d.e.rawIPTUN && rawIPProbeEnabled != nil && rawIPProbeEnabled() {
		size := pkt.Data().Size()
		if size > 80 { size = 80 }
		if head, ok := pkt.Data().PullUp(size); ok {
			rawIPProbeRX(head)
		}
	}
""")


def singtun_endpoint(source):
    # The two gVisor endpoint initializers are the raw and vnet-header paths.
    # Flag only a pre-created interface, never a locally opened descriptor.
    if source.count("FDs:") != 2:
        raise ValueError("pinned sing-tun gVisor constructors changed; review the dependency")
    return re.sub(r"(?m)^(\t+)(FDs:\s+\[\]int\{t\.tunFd\},)$",
                  r"\1RawIPTUN:          t.options.FileDescriptor > 0,\n\1\2", source)


def mihomo_tcp_probe(source):
    label = "func handleTCPConn(connCtx C.ConnContext) {"
    if source.count(label) != 1:
        raise ValueError("pinned mihomo TCP handler changed")
    prefix, handler = source.split(label, 1)
    handler, tail = handler.split("\nfunc logMetadataErr(", 1)
    before = """// The host registers a numeric-only observer once during native initialization.
var clashHTCPProbe func(uint8)
var clashHTCPGroupError func(error)

func RegisterClashHTCPProbe(probe func(uint8), groupError func(error)) {
    clashHTCPProbe = probe
    clashHTCPGroupError = groupError
}

func observeClashHTCP(kind C.Type, stage uint8) {
	if kind == C.TUN && clashHTCPProbe != nil {
		clashHTCPProbe(stage)
	}
}

// Attribute attempts to the outer route target. A group may still choose a
// direct leaf; do not predict or unwrap dynamic groups before the real dial.
func clashHTCPTargetBucket(kind C.AdapterType) uint8 {
    switch kind {
    case C.Direct, C.Compatible:
        return 0
    case C.Reject, C.RejectDrop:
        return 1
    case C.Relay, C.Selector, C.Fallback, C.URLTest, C.LoadBalance:
        return 2
    default:
        return 3
    }
}

"""
    replacements = (
        ("\tmetadata := connCtx.Metadata()\n", "\tmetadata := connCtx.Metadata()\n\tobserveClashHTCP(metadata.Type, 0)\n"),
        ("\tif preHandleFailed {\n", "\tif preHandleFailed {\n\t\tobserveClashHTCP(metadata.Type, 1)\n"),
        ("\t\tlog.Warnln(\"[Metadata] parse failed: %s\", err.Error())", "\t\tobserveClashHTCP(metadata.Type, 2)\n\t\tlog.Warnln(\"[Metadata] parse failed: %s\", err.Error())"),
        ("\t\tremoteConn, err = proxy.DialContext(ctx, dialMetadata)\n\t\tif err != nil {", "\t\tobserveClashHTCP(metadata.Type, 3)\n\t\tvar bucket uint8\n\t\tif metadata.Type == C.TUN && clashHTCPProbe != nil {\n\t\t\tbucket = clashHTCPTargetBucket(proxy.Type())\n\t\t\tobserveClashHTCP(metadata.Type, 12 + bucket)\n\t\t}\n\t\tremoteConn, err = proxy.DialContext(ctx, dialMetadata)\n\t\tif err != nil {\n\t\t\tobserveClashHTCP(metadata.Type, 4)\n\t\t\tobserveClashHTCP(metadata.Type, 16 + bucket)\n\t\t\tif metadata.Type == C.TUN && bucket == 2 && clashHTCPGroupError != nil { clashHTCPGroupError(err) }"),
        ("\t\tif N.NeedHandshake(remoteConn) {", "\t\tobserveClashHTCP(metadata.Type, 5)\n\t\tif N.NeedHandshake(remoteConn) {"),
        ("\t\t\t_, err = remoteConn.Write(peekBytes)\n\t\t\tif err != nil {", "\t\t\t_, err = remoteConn.Write(peekBytes)\n\t\t\tif err != nil {\n\t\t\t\tobserveClashHTCP(metadata.Type, 6)"),
        ("\tif err != nil {\n\t\treturn\n\t}\n\tlogMetadata", "\tif err != nil {\n\t\tobserveClashHTCP(metadata.Type, 7)\n\t\treturn\n\t}\n\tlogMetadata"),
    )
    for old, new in replacements:
        handler = replace_once(handler, old, new)
    out = prefix + before + label + handler + "\nfunc logMetadataErr(" + tail
    mode_switch = """	switch mode {
	case Direct:
		proxy = proxies["DIRECT"]
	case Global:
		proxy = proxies["GLOBAL"]
	// Rule
	default:
		proxy, rule, err = match(metadata, helper)
	}"""
    return replace_once(out, mode_switch, """	switch mode {
	case Direct:
		if metadata.NetWork == C.TCP { observeClashHTCP(metadata.Type, 8) }
		proxy = proxies["DIRECT"]
	case Global:
		if metadata.NetWork == C.TCP { observeClashHTCP(metadata.Type, 9) }
		proxy = proxies["GLOBAL"]
	// Rule
	default:
		proxy, rule, err = match(metadata, helper)
		if metadata.NetWork == C.TCP && err == nil {
			if rule == nil { observeClashHTCP(metadata.Type, 10) } else { observeClashHTCP(metadata.Type, 11) }
		}
	}""")


def mihomo_system_outbound_routing(source):
    # The old per-socket protection hook skipped desktop binding/mark for
    # every outbound. HarmonyOS now protects the process instead. Keep route
    # selection with the OS, including for nodes loaded by providers.
    for anchor in ("socketHookToListenConfig(lc)", "socketHookToToDialer(dialer)"):
        source = replace_once(source, anchor + "\n\t} else {",
                              anchor + "\n\t} else if !clashHSystemOutboundRouting {")
    source = replace_once(source,
                          "return DefaultSocketHook(network, address, conn)\n\t\t}",
                          "return DefaultSocketHook(network, address, conn)\n\t\t}\n"
                          "\t\tif clashHSystemOutboundRouting { return nil }")
    source = replace_once(source, 'fmt.Errorf("dns resolve failed: %w", err)',
                          'clashHProxyResolutionError{err: fmt.Errorf("dns resolve failed: %w", err)}')
    return source + """
const clashHSystemOutboundRouting = true

// Retain the origin before typed transport errors can be mistaken for a
// failed connection to the proxy. Error text and unwrapping stay unchanged.
type clashHProxyResolutionError struct { err error }
func (e clashHProxyResolutionError) Error() string { return e.err.Error() }
func (e clashHProxyResolutionError) Unwrap() error { return e.err }
func (e clashHProxyResolutionError) ClashHProxyHostResolution() {}
"""


def materialize(gvisor_root, singtun_root, output_dir, mihomo_root=None):
    originals = (
        (gvisor_root / "pkg/tcpip/link/fdbased/endpoint.go", gvisor_endpoint),
        (gvisor_root / "pkg/tcpip/link/fdbased/packet_dispatchers.go", gvisor_dispatcher),
        (singtun_root / "tun_linux_gvisor.go", singtun_endpoint),
    )
    if mihomo_root is not None:
        originals += (
            (mihomo_root / "tunnel/tunnel.go", mihomo_tcp_probe),
            (mihomo_root / "component/dialer/dialer.go", mihomo_system_outbound_routing),
        )
    replace = {}
    for original, transform in originals:
        if not original.is_file():
            raise ValueError(f"dependency source not found: {original}")
        data = original.read_text()
        updated = transform(data)
        if updated == data:
            raise ValueError(f"overlay did not change {original.name}")
        if transform == singtun_endpoint and updated.count("RawIPTUN:") != 2:
            raise ValueError("overlay did not update both gVisor endpoint constructors")
        target = output_dir / original.name
        target.write_text(updated)
        # Match the path printed by 'go list -m'. Resolving symlinks breaks
        # the mapping on macOS, where /tmp and /private/tmp are both valid.
        replace[str(original.absolute())] = str(target.absolute())
    manifest = output_dir / "overlay.json"
    manifest.write_text(json.dumps({"Replace": replace}) + "\n")


if __name__ == "__main__":
    materialize(*(Path(argument) for argument in sys.argv[1:]))
