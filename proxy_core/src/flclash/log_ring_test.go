//go:build !ohos || !cgo

package main

import (
	"encoding/json"
	"fmt"
	"strings"
	"sync"
	"testing"
	"unicode/utf8"
)

// 宿主测试只编译 log_ring.go 与测试文件；生产构建中该类型由 constant.go 提供。
type Message struct {
	Type    string `json:"type"`
	Payload string `json:"payload"`
}

func TestLogRingFIFOAndBudgets(t *testing.T) {
	r := newLogRing()
	for _, s := range []string{"a", "bb", "ccc", "dddd"} {
		if !r.push(s) {
			t.Fatalf("unexpected eviction for %q", s)
		}
	}
	if size, bytes, dropped := r.snapshot(); size != 4 || bytes != 10 || dropped != 0 {
		t.Fatalf("snapshot = %d/%d/%d", size, bytes, dropped)
	}
	if got := strings.Join(r.drain(2, 0), ","); got != "a,bb" {
		t.Fatalf("first drain = %q", got)
	}
	// 第二条超出字节预算，必须留下供后续轮询；不得跳过队首。
	if got := strings.Join(r.drain(10, 3), ","); got != "ccc" {
		t.Fatalf("budget drain = %q", got)
	}
	if got := strings.Join(r.drain(10, 1), ","); got != "dddd" {
		t.Fatalf("must always make progress for oversized head: %q", got)
	}
	if got := encodeLogBatch(r.drain(10, 0)); got != "[]" {
		t.Fatalf("empty drain = %q", got)
	}
}

func TestLogRingCapacityAndEviction(t *testing.T) {
	r := newLogRing()
	for i := 0; i < logRingCapacity+7; i++ {
		r.push(fmt.Sprintf("%04d", i))
	}
	size, bytes, dropped := r.snapshot()
	if size != logRingCapacity || dropped != 7 || bytes > logRingMaxBytes {
		t.Fatalf("snapshot = %d/%d/%d", size, bytes, dropped)
	}
	got := r.drain(logRingCapacity+100, logRingMaxBytes)
	if len(got) != logRingCapacity || got[0] != "0007" || got[len(got)-1] != fmt.Sprintf("%04d", logRingCapacity+6) {
		t.Fatalf("unexpected retained order: len=%d first=%q last=%q", len(got), got[0], got[len(got)-1])
	}
	if size, bytes, _ := r.snapshot(); size != 0 || bytes != 0 {
		t.Fatalf("drain retained state %d/%d", size, bytes)
	}

	// 每条接近上限时，字节上限应先于条数上限触发淘汰。
	large := encodeLogMessage("INFO", strings.Repeat("x", maxLogPayloadBytes))
	for i := 0; i < 200; i++ {
		r.push(large)
	}
	size, bytes, dropped = r.snapshot()
	if size == 0 || size >= 200 || bytes > logRingMaxBytes || dropped == 0 {
		t.Fatalf("byte bound snapshot = %d/%d/%d", size, bytes, dropped)
	}
}

func TestTruncateUTF8AndEncodeMessage(t *testing.T) {
	payload := strings.Repeat("日", maxLogPayloadBytes/3+100)
	out := truncateLogPayload(payload)
	if len(out) > maxLogPayloadBytes || !utf8.ValidString(out) || !strings.HasSuffix(out, logTruncationMarker) {
		t.Fatalf("invalid truncation len=%d valid=%v", len(out), utf8.ValidString(out))
	}
	var msg Message
	if err := json.Unmarshal([]byte(encodeLogMessage("INFO", `上线
"ok"`)), &msg); err != nil {
		t.Fatal(err)
	}
	if msg.Type != "info" || msg.Payload != `上线
"ok"` {
		t.Fatalf("unexpected message: %+v", msg)
	}
	var batch []Message
	if err := json.Unmarshal([]byte(encodeLogBatch([]string{encodeLogMessage("WARN", "one"), encodeLogMessage("ERROR", "two")})), &batch); err != nil {
		t.Fatal(err)
	}
	if len(batch) != 2 || batch[0].Type != "warn" || batch[1].Type != "error" || batch[1].Payload != "two" {
		t.Fatalf("unexpected batch: %+v", batch)
	}
}

func TestLogRingConcurrentUse(t *testing.T) {
	r := newLogRing()
	var wg sync.WaitGroup
	for w := 0; w < 4; w++ {
		wg.Add(1)
		go func(id int) {
			defer wg.Done()
			for i := 0; i < 500; i++ {
				r.push(fmt.Sprintf("w%d-%04d", id, i))
			}
		}(w)
	}
	wg.Add(1)
	go func() {
		defer wg.Done()
		for i := 0; i < 300; i++ {
			items := r.drain(7, 100)
			if len(items) > 7 {
				t.Errorf("drain returned %d items", len(items))
			}
			if i%50 == 0 {
				r.clear()
			}
		}
		r.clear()
	}()
	wg.Wait()
	if size, bytes, _ := r.snapshot(); size > logRingCapacity || bytes > logRingMaxBytes {
		t.Fatalf("bounds exceeded after concurrency: %d/%d", size, bytes)
	}
	r.clear()
	if size, bytes, _ := r.snapshot(); size != 0 || bytes != 0 {
		t.Fatalf("clear retained %d/%d", size, bytes)
	}
}
