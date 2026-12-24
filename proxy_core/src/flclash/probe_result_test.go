package main

import (
	"context"
	"errors"
	"fmt"
	"net"
	"strings"
	"testing"
	"time"
)

func TestProbeFailureCategories(t *testing.T) {
	for _, tt := range []struct {
		err      error
		category string
	}{
		{nil, "ok"}, {fmt.Errorf("inner: %w", context.DeadlineExceeded), "timeout"},
		{context.Canceled, "cancelled"}, {&net.DNSError{Err: "not found", Name: "private.example"}, "dns"},
		{errors.New("tls: unknown certificate private.example"), "tls"},
		{errors.New("connection refused private.example"), "dial"},
		{errors.New("unexpected EOF"), "eof"}, {errors.New("private.example sensitive"), "other"},
	} {
		if got := probeFailure(tt.err); got != tt.category {
			t.Fatalf("expected %s, got %s", tt.category, got)
		}
		body := detailedProbeResult(123, probeFailure(tt.err), 12*time.Millisecond)
		if strings.Contains(body, "private.example") || !strings.Contains(body, `"failure":"`+tt.category+`"`) {
			t.Fatalf("invalid result: %s", body)
		}
	}
	if body := detailedProbeResult(0, "ok", time.Millisecond); !strings.Contains(body, `"delay":1`) {
		t.Fatalf("0 ms should be valid: %s", body)
	}
}
