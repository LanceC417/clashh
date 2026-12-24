// log_ring.go：NAPI 日志轮询用的线程安全有界缓冲。
// 不依赖 OHOS/cgo，可在宿主机单独测试；只在 NAPI JS 线程读取，原生线程仅追加。
package main

import (
	"encoding/json"
	"strings"
	"sync"
	"unicode/utf8"
)

const (
	// logRingCapacity：最多保留的日志事件条数。
	logRingCapacity = 512
	// logRingMaxBytes：最多保留的编码后 JSON 字节数（防止消费者停止轮询时无限增长）。
	logRingMaxBytes = 1 << 20
	// maxLogPayloadBytes：单条日志负载截断前的最大字节数，避免超大日志放大内存。
	maxLogPayloadBytes = 8 << 10
	// defaultLogDrainItems / Bytes：单次 NAPI 返回的默认上限，未取走的记录留给下一次轮询。
	defaultLogDrainItems = 128
	defaultLogDrainBytes = 256 << 10
	logTruncationMarker  = "…[truncated]"
)

// logRing 是固定容量环形队列；每个元素已是可直接拼接进 JSON 数组的编码对象。
type logRing struct {
	mu      sync.Mutex
	entries []string
	head    int
	size    int
	bytes   int
	dropped uint64
}

func newLogRing() *logRing {
	return &logRing{entries: make([]string, logRingCapacity)}
}

// truncateLogPayload 按 UTF-8 边界截断超长日志，并提示已截断。
func truncateLogPayload(payload string) string {
	if len(payload) <= maxLogPayloadBytes {
		return payload
	}
	cutoff := maxLogPayloadBytes - len(logTruncationMarker)
	for cutoff > 0 && !utf8.RuneStart(payload[cutoff]) {
		cutoff--
	}
	return payload[:cutoff] + logTruncationMarker
}

// encodeLogMessage 输出与旧回调相同的消息 JSON（type + payload），保证前端解析协议不变。
func encodeLogMessage(level, payload string) string {
	data, _ := json.Marshal(Message{Type: strings.ToLower(level), Payload: truncateLogPayload(payload)})
	return string(data)
}

// push 的最坏情况是丢弃最旧记录；返回值只供内部测试判断是否发生淘汰。
func (r *logRing) push(data string) bool {
	if len(data) == 0 || len(data) > logRingMaxBytes {
		return false
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	droppedAny := false
	// 总字节达到上限时从最旧记录开始淘汰，且始终保持至少留出新记录的空间。
	for r.size > 0 && r.bytes+len(data) > logRingMaxBytes {
		r.dropOldestLocked()
		droppedAny = true
	}
	if r.size == len(r.entries) {
		r.dropOldestLocked()
		droppedAny = true
	}
	tail := (r.head + r.size) % len(r.entries)
	r.entries[tail] = data
	r.size++
	r.bytes += len(data)
	return !droppedAny
}

func (r *logRing) dropOldestLocked() {
	old := r.entries[r.head]
	r.entries[r.head] = ""
	r.head = (r.head + 1) % len(r.entries)
	r.size--
	r.bytes -= len(old)
	r.dropped++
}

// drain 只取队首一批；调用方未取完的记录仍按序留在环形缓冲。
func (r *logRing) drain(maxItems, maxBytes int) []string {
	if maxItems <= 0 {
		maxItems = defaultLogDrainItems
	}
	if maxItems > logRingCapacity {
		maxItems = logRingCapacity
	}
	if maxBytes <= 0 {
		maxBytes = defaultLogDrainBytes
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.size == 0 {
		return nil
	}
	capacity := maxItems
	if r.size < capacity {
		capacity = r.size
	}
	items := make([]string, 0, capacity)
	total := 0
	for r.size > 0 && len(items) < maxItems {
		next := r.entries[r.head]
		// 至少取第一条，避免调用者给的字节预算较小导致永远无法前进。
		if len(items) > 0 && total+len(next) > maxBytes {
			break
		}
		items = append(items, next)
		total += len(next)
		r.entries[r.head] = ""
		r.head = (r.head + 1) % len(r.entries)
		r.size--
		r.bytes -= len(next)
	}
	return items
}

func (r *logRing) clear() {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.entries = make([]string, logRingCapacity)
	r.head, r.size, r.bytes, r.dropped = 0, 0, 0, 0
}

func (r *logRing) snapshot() (size, bytes int, dropped uint64) {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.size, r.bytes, r.dropped
}

// encodeLogBatch 把已经编码的条目拼成一个 JSON 数组；空队列返回 [] 而不是 null。
func encodeLogBatch(items []string) string {
	if len(items) == 0 {
		return "[]"
	}
	return "[" + strings.Join(items, ",") + "]"
}
