package main

import (
	"context"
	"encoding/json"
	"errors"
	"github.com/metacubex/http/httptrace"
	"github.com/metacubex/tls"
	"net"
	"strings"
	"sync/atomic"
	"time"
)

// Probe errors retain a bounded category, never the raw error (which can contain
// node names, credentials, and network addresses).
func probeFailure(err error) string {
	if err == nil {
		return "ok"
	}
	if errors.Is(err, context.Canceled) {
		return "cancelled"
	}
	var dns *net.DNSError
	if errors.As(err, &dns) {
		if dns.Timeout() {
			return "timeout"
		}
		return "dns"
	}
	var network net.Error
	if errors.Is(err, context.DeadlineExceeded) || (errors.As(err, &network) && network.Timeout()) {
		return "timeout"
	}
	msg := strings.ToLower(err.Error())
	switch {
	case strings.Contains(msg, "certificate"), strings.Contains(msg, "x509"), strings.Contains(msg, "tls"):
		return "tls"
	case strings.Contains(msg, "no such host"), strings.Contains(msg, "dns"):
		return "dns"
	case strings.Contains(msg, "timeout"), strings.Contains(msg, "deadline exceeded"):
		return "timeout"
	case strings.Contains(msg, "refused"), strings.Contains(msg, "unreachable"), strings.Contains(msg, "reset by peer"):
		return "dial"
	case strings.Contains(msg, "eof"):
		return "eof"
	default:
		return "other"
	}
}

// A trace captures the farthest reached phase without modifying Mihomo's
// actual dialer or URLTest logic; callbacks can execute concurrently.
type probeTrace struct{ stage atomic.Int32 }

func (p *probeTrace) advance(step int32) {
	for {
		prior := p.stage.Load()
		if prior >= step || p.stage.CompareAndSwap(prior, step) {
			return
		}
	}
}

func (p *probeTrace) context(ctx context.Context) context.Context {
	return httptrace.WithClientTrace(ctx, &httptrace.ClientTrace{
		GetConn:           func(string) { p.advance(1) },
		TLSHandshakeStart: func() { p.advance(2) },
		TLSHandshakeDone: func(_ tls.ConnectionState, err error) {
			if err == nil {
				p.advance(3)
			}
		},
		GotConn: func(httptrace.GotConnInfo) { p.advance(4) },
		WroteRequest: func(info httptrace.WroteRequestInfo) {
			if info.Err == nil {
				p.advance(5)
			}
		},
		GotFirstResponseByte: func() { p.advance(6) },
	})
}

func (p *probeTrace) phase() string {
	switch p.stage.Load() {
	case 0:
		return "proxy-dial"
	case 1:
		return "http-connect"
	case 2:
		return "tls-handshake"
	case 3, 4:
		return "http-write"
	case 5:
		return "http-response"
	default:
		return "http-response-started"
	}
}

func detailedProbeResult(delay int, failure string, elapsed time.Duration, phases ...string) string {
	if failure != "ok" {
		delay = -1
	} else if delay < 1 {
		delay = 1
	}
	phase := "unknown"
	if len(phases) > 0 {
		phase = phases[0]
	}
	if failure == "ok" {
		phase = "complete"
	}
	body, _ := json.Marshal(struct {
		Delay   int    `json:"delay"`
		Failure string `json:"failure"`
		Elapsed int64  `json:"elapsedMs"`
		Phase   string `json:"phase"`
	}{delay, failure, elapsed.Milliseconds(), phase})
	return string(body)
}
