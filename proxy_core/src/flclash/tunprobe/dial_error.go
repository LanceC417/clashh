package tunprobe

import (
	"context"
	"errors"
	"net"
	"sync/atomic"
	"syscall"

	"github.com/metacubex/mihomo/component/loopback"
	"github.com/metacubex/mihomo/component/resolver"
)

type groupDialErrors [7]atomic.Uint64

// Only aggregate numeric stages. Errors may contain private hostnames or IPs;
// never retain or serialize the error or match on its text.
func ObserveGroupDialError(err error) {
	c := active()
	if c == nil || err == nil {
		return
	}
	var dnsErr *net.DNSError
	var proxyResolution interface{ ClashHProxyHostResolution() }
	var networkErr net.Error
	var bucket int
	switch {
	case errors.As(err, &proxyResolution), errors.As(err, &dnsErr), errors.Is(err, resolver.ErrIPNotFound), errors.Is(err, resolver.ErrIPVersion), errors.Is(err, resolver.ErrIPv6Disabled):
		bucket = 0
	case errors.Is(err, loopback.ErrReject):
		bucket = 1
	case errors.Is(err, syscall.ENETUNREACH), errors.Is(err, syscall.EHOSTUNREACH), errors.Is(err, syscall.EADDRNOTAVAIL):
		bucket = 2
	case errors.Is(err, context.DeadlineExceeded), errors.Is(err, syscall.ETIMEDOUT), errors.As(err, &networkErr) && networkErr.Timeout():
		bucket = 3
	case errors.Is(err, syscall.ECONNREFUSED):
		bucket = 4
	case errors.Is(err, syscall.EACCES), errors.Is(err, syscall.EPERM):
		bucket = 5
	default:
		bucket = 6
	}
	c.groupDialErrors[bucket].Add(1)
}
