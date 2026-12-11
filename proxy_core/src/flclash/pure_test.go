package main

import (
	"bytes"
	"strings"
	"testing"
)

func TestChangeProxyContract(t *testing.T) {
	// App 侧把“非空返回值”一律当成失败，成功必须是空字符串。
	if got := changeProxySuccess(); got != "" {
		t.Fatalf("changeProxySuccess() = %q, want empty", got)
	}
	if got := changeProxyError("Not found group"); got != "Not found group" {
		t.Fatalf("changeProxyError() = %q", got)
	}
}

func TestUpdateConfigContract(t *testing.T) {
	if got := updateConfigResult(nil); got != "" {
		t.Fatalf("updateConfigResult(nil) = %q, want empty", got)
	}
	got := updateConfigResult(errTest("bad yaml"))
	// App 只认 invalid 标记，错误路径必须保留可读原因。
	if got != `{"status":"invalid","error":"bad yaml"}` {
		t.Fatalf("updateConfigResult(err) = %q", got)
	}
}

func TestValidateConfigContract(t *testing.T) {
	if got := validateConfigResult(nil); got != `{"status":"valid"}` {
		t.Fatalf("validateConfigResult(nil) = %q", got)
	}
	if got := validateConfigResult(errTest("x")); got != `{"status":"invalid","error":"x"}` {
		t.Fatalf("validateConfigResult(err) = %q", got)
	}
}

func TestDelayResult(t *testing.T) {
	if got := delayResult(0); got != `{"delay":-1}` {
		t.Fatalf("delayResult(0) = %q", got)
	}
	if got := delayResult(123); got != `{"delay":123}` {
		t.Fatalf("delayResult(123) = %q", got)
	}
}

func TestMemoryResult(t *testing.T) {
	if got := memoryResult(2 * 1024 * 1024); got != `{"inuse":2.0}` {
		t.Fatalf("memoryResult() = %q", got)
	}
}

func TestRPCFrameRoundTrip(t *testing.T) {
	payload := []byte(`{"key":1,"method":2,"params":[]}`)
	frame, err := encodeRPCFrame(payload)
	if err != nil {
		t.Fatalf("encodeRPCFrame: %v", err)
	}
	if len(frame) != len(payload)+1 || frame[len(frame)-1] != '\n' {
		t.Fatalf("frame should be payload + single LF, got %q", frame)
	}
	frames, rest, err := decodeRPCFrames(frame)
	if err != nil {
		t.Fatalf("decodeRPCFrames: %v", err)
	}
	if len(rest) != 0 || len(frames) != 1 || !bytes.Equal(frames[0], payload) {
		t.Fatalf("decode = %d frames, rest %d", len(frames), len(rest))
	}
}

func TestRPCFrameHalfPacket(t *testing.T) {
	frame, _ := encodeRPCFrame([]byte(`{"key":7}`))
	frames, rest, err := decodeRPCFrames(frame[:len(frame)-1])
	if err != nil || len(frames) != 0 || len(rest) != len(frame)-1 {
		t.Fatalf("half packet handled wrong: frames=%d rest=%d err=%v", len(frames), len(rest), err)
	}
	// 补齐 LF 后应解析出完整帧。
	frames, rest, err = decodeRPCFrames(append(rest, frame[len(frame)-1]))
	if err != nil || len(frames) != 1 || len(rest) != 0 {
		t.Fatalf("completed packet handled wrong: frames=%d rest=%d err=%v", len(frames), len(rest), err)
	}
}

func TestRPCFrameStickyPackets(t *testing.T) {
	a, _ := encodeRPCFrame([]byte(`{"a":1}`))
	b, _ := encodeRPCFrame([]byte(`{"b":2}`))
	frames, rest, err := decodeRPCFrames(append(a, b...))
	if err != nil || len(frames) != 2 || len(rest) != 0 {
		t.Fatalf("sticky packets: frames=%d rest=%d err=%v", len(frames), len(rest), err)
	}
}

func TestRPCFrameIgnoresEmptyFrames(t *testing.T) {
	frame, _ := encodeRPCFrame([]byte(`{"a":1}`))
	frames, rest, err := decodeRPCFrames(append([]byte("\n\n"), append(frame, '\n')...))
	if err != nil || len(frames) != 1 || len(rest) != 0 {
		t.Fatalf("empty frames: frames=%d rest=%d err=%v", len(frames), len(rest), err)
	}
}

func TestRPCFrameChineseSplitAcrossChunks(t *testing.T) {
	// 中文 UTF-8 字节可能被 socket 拆到两个 chunk；按字节累积、只在 LF 后解码才能还原。
	payload := []byte(`{"name":"节点·东京"}`)
	frame, _ := encodeRPCFrame(payload)
	var buf []byte
	var frames [][]byte
	for _, b := range frame {
		buf = append(buf, b)
		got, rest, err := decodeRPCFrames(buf)
		if err != nil {
			t.Fatalf("decodeRPCFrames: %v", err)
		}
		frames = append(frames, got...)
		buf = rest
	}
	if len(frames) != 1 || !bytes.Equal(frames[0], payload) {
		t.Fatalf("chinese frame = %d frames, %q", len(frames), frames)
	}
}

func TestRPCFrameRejectsBadLength(t *testing.T) {
	// 超过 1 MiB 的完整帧。
	big := append(make([]byte, MaxRPCFrameBytes+1), '\n')
	if _, _, err := decodeRPCFrames(big); err == nil {
		t.Fatal("oversized frame should be rejected")
	}
	// 未出现 LF 的缓冲超过 2 MiB。
	if _, _, err := decodeRPCFrames(make([]byte, MaxRPCBufferBytes+1)); err == nil {
		t.Fatal("oversized buffer should be rejected")
	}
	if _, err := encodeRPCFrame(nil); err == nil {
		t.Fatal("empty payload should be rejected")
	}
	if _, err := encodeRPCFrame(make([]byte, MaxRPCFrameBytes+1)); err == nil {
		t.Fatal("oversized payload should be rejected")
	}
}

type errTest string

func (e errTest) Error() string { return string(e) }

func TestNativeArgumentBounds(t *testing.T) {
	if nativeArgTooLarge(make([]byte, MaxNativeArgBytes)) {
		t.Fatal("limit-sized payload should be accepted")
	}
	if !nativeArgTooLarge(make([]byte, MaxNativeArgBytes+1)) {
		t.Fatal("oversized payload should be rejected")
	}
	for _, fd := range []int32{-1, 0} {
		if validTunFd(fd) {
			t.Fatalf("fd=%d should be invalid", fd)
		}
	}
	if !validTunFd(42) {
		t.Fatal("positive fd should be valid")
	}
	if validFdMapID(0) || validFdMapID(-3) {
		t.Fatal("non-positive fd map id must be rejected")
	}
	if !validFdMapID(1) {
		t.Fatal("positive fd map id should be valid")
	}
	if !validIpcPath("/data/storage/el2/base/files/ClashH.sock") {
		t.Fatal("absolute unix socket path should be valid")
	}
	if validIpcPath("ClashH.sock") || validIpcPath("") || validIpcPath("/"+strings.Repeat("a", MaxNativePathBytes)) {
		t.Fatal("relative/empty/oversized unix socket path must be rejected")
	}
	if !validNativeID("abc") || validNativeID("") || validNativeID(strings.Repeat("x", MaxNativeIDBytes+1)) {
		t.Fatal("native id bounds check failed")
	}
}
