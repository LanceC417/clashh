import json
import tempfile
import unittest
from pathlib import Path

from prepare_ohos_tun_overlay import materialize, gvisor_endpoint


GVISOR_SOURCE = """var _ stack.LinkEndpoint = (*endpoint)(nil)
type endpoint struct {
}
type Options struct {
}
func New() {
	e := &endpoint{
		mtu: opts.MTU,
	}
		if err := unix.SetNonblock(fd, true); err != nil { return nil, err }
		isSocket, err := IsSocketFD(fd)
		if err != nil {
			return nil, err
		}
}
func write() error {
	if errno := rawfile.NonBlockingWriteIovec(fd, iovecs); errno != 0 {
		return tcpip.TranslateErrno(errno)
	}
	return nil
}
"""
DISPATCHER_SOURCE = """func dispatch() {
	n, errno := rawfile.BlockingReadvUntilStopped(d.EFD, d.fd, d.buf.nextIovecs())
	if n <= 0 || errno != 0 {
		return false, tcpip.TranslateErrno(errno)
	}
	pkt := newPacket(Options{
		Payload: d.buf.pullBuffer(n),
	})
	defer pkt.DecRef()
}
"""
SINGTUN_SOURCE = """func makeEndpoints() {
	if vnetHdr {
		New(&Options{
			FDs: []int{t.tunFd},
		})
	}
	New(&Options{
		FDs: []int{t.tunFd},
	})
}
"""


class OverlayTest(unittest.TestCase):
    def test_only_platform_descriptor_skips_optional_probe(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            gvisor = root / "gvisor"
            original = gvisor / "pkg/tcpip/link/fdbased/endpoint.go"
            original.parent.mkdir(parents=True)
            original.write_text(GVISOR_SOURCE)
            (original.parent / "packet_dispatchers.go").write_text(DISPATCHER_SOURCE)
            singtun = root / "singtun"
            singtun.mkdir()
            (singtun / "tun_linux_gvisor.go").write_text(SINGTUN_SOURCE)
            alias = root / "cache-alias"
            alias.symlink_to(gvisor, target_is_directory=True)
            output = root / "overlay"
            output.mkdir()
            materialize(alias, singtun, output)

            replaced = json.loads((output / "overlay.json").read_text())["Replace"]
            lexical = str(alias.absolute() / "pkg/tcpip/link/fdbased/endpoint.go")
            self.assertIn(lexical, replaced)
            self.assertNotIn(str(original), replaced)
            self.assertEqual(original.read_text(), GVISOR_SOURCE)
            endpoint = (output / "endpoint.go").read_text()
            self.assertIn("unix.SetNonblock(fd, true)", endpoint)
            self.assertIn("if !opts.RawIPTUN {", endpoint)
            self.assertIn("isSocket, err = IsSocketFD(fd)", endpoint)
            self.assertIn("return nil, err", endpoint)
            constructors = (output / "tun_linux_gvisor.go").read_text()
            self.assertEqual(constructors.count("t.options.FileDescriptor > 0"), 2)

    def test_dependency_drift_fails_closed(self):
        with self.assertRaises(ValueError):
            gvisor_endpoint("type Options struct {\n}\n")


if __name__ == "__main__":
    unittest.main()
