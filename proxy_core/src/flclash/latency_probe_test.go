package main

import (
	"context"
	"encoding/pem"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strconv"
	"sync"
	"testing"
	"time"

	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/component/ca"
)

// The pinned Mihomo URLTest performs real HEAD/TLS probes on loopback only.
// No third-party endpoints, credentials, system trust store or VPN are touched.
func TestLatencyProbeLocalTLS(t *testing.T) {
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodHead {
			t.Errorf("expected HEAD, got %s", r.Method)
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		if r.URL.Path == "/blocked-23" || r.URL.Path == "/blocked-49" {
			<-r.Context().Done()
			return
		}
		time.Sleep(8 * time.Millisecond)
		w.WriteHeader(http.StatusNoContent)
	}))
	defer server.Close()
	// Test-process memory only; production never disables TLS verification.
	if err := ca.AddCertificate(string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: server.Certificate().Raw}))); err != nil {
		t.Fatal(err)
	}
	defer ca.ResetCertificate()

	const count = 96
	var wg sync.WaitGroup
	slots := make(chan struct{}, 6)
	results := make([]error, count)
	delays := make([]uint16, count)
	for i := 0; i < count; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			slots <- struct{}{}
			defer func() { <-slots }()
			proxy, err := adapter.ParseProxy(map[string]any{"name": fmt.Sprintf("fixture-%d", i), "type": "direct"})
			if err != nil {
				results[i] = err
				return
			}
			path := "/ok"
			if i == 23 || i == 49 {
				path = fmt.Sprintf("/blocked-%d", i)
			}
			ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
			defer cancel()
			trace := new(probeTrace)
			delays[i], results[i] = proxy.URLTest(trace.context(ctx), server.URL+path, nil)
			if (i == 23 || i == 49) && trace.phase() != "http-response" {
				t.Errorf("blocked fixture %d failed at unexpected phase %s", i, trace.phase())
			}
		}(i)
	}
	wg.Wait()
	for i, err := range results {
		if i == 23 || i == 49 {
			if err == nil {
				t.Errorf("blocked fixture %d was reported reachable", i)
			}
		} else if err != nil || delays[i] == 0 {
			t.Errorf("fixture %d: delay=%d error=%v", i, delays[i], err)
		}
	}

	t.Run("real SOCKS route to same local HTTPS server", func(t *testing.T) {
		address := server.Listener.Addr().String()
		_, portText, err := net.SplitHostPort(address)
		if err != nil {
			t.Fatal(err)
		}
		port, err := strconv.Atoi(portText)
		if err != nil {
			t.Fatal(err)
		}
		socksPort, done := testSocksServeAt(t, 1, []byte{127, 0, 0, 1, byte(port >> 8), byte(port)}, func(conn net.Conn) error {
			upstream, err := net.DialTimeout("tcp4", address, time.Second)
			if err != nil {
				return err
			}
			defer upstream.Close()
			finished := make(chan struct{})
			go func() { _, _ = io.Copy(upstream, conn); _ = upstream.Close(); close(finished) }()
			_, _ = io.Copy(conn, upstream)
			_ = conn.Close()
			<-finished
			return nil
		})
		proxy, err := adapter.ParseProxy(map[string]any{"name": "fixture-socks", "type": "socks5", "server": "127.0.0.1", "port": socksPort})
		if err != nil {
			t.Fatal(err)
		}
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		delay, err := proxy.URLTest(ctx, server.URL+"/ok", nil)
		if err != nil || delay == 0 {
			t.Fatalf("SOCKS/TLS probe: delay=%d err=%v", delay, err)
		}
		if err := <-done; err != nil {
			t.Fatal(err)
		}
	})
}
