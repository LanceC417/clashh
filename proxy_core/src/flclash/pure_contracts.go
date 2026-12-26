// pure_contracts.go：不依赖 cgo/OHOS 的返回值契约与 RPC 分帧辅助。
// 这些函数可在宿主机直接 go test，OHOS 构建时同样编译。
package main

import (
	"errors"
	"fmt"
	"strings"
)

// RPC 分帧上限与客户端/服务端共享口径（与 ArkTS RpcFraming.ets 一致）。
const (
	// MaxRPCFrameBytes：单条 RPC JSON 帧上限（1 MiB）。
	MaxRPCFrameBytes = 1024 * 1024
	// MaxRPCBufferBytes：单连接未分帧累积缓冲上限（2 MiB）。
	MaxRPCBufferBytes = 2 * 1024 * 1024
	// RPCFrameDelimiter：NDJSON 帧分隔符。
	RPCFrameDelimiter byte = 0x0A
	// RPCInvalidRequestError：非法请求帧的统一错误文本。
	RPCInvalidRequestError = "RPC 请求格式错误"
	// RPCBusyError：服务端并发处理帧耗尽时的统一错误文本。
	RPCBusyError = "服务端繁忙，请稍后重试"
)

var (
	// ErrRPCFrameTooLarge：单帧超限（编码或解码）。
	ErrRPCFrameTooLarge = errors.New("rpc frame too large")
	// ErrRPCBufferTooLarge：未分帧缓冲超限。
	ErrRPCBufferTooLarge = errors.New("rpc buffer too large")
)

// changeProxySuccess：切换节点成功时必须返回空字符串。
// App 侧 ClashVpnAbility 依据“返回值非空即失败”显示错误，返回 JSON 会被误判为失败。
func changeProxySuccess() string { return "" }

// changeProxyError：切换节点失败时返回可直接展示的错误文本（ClashBox 契约）。
func changeProxyError(message string) string { return message }

// updateConfigResult：App 只把包含 "status":"invalid" 的返回值当失败，
// 因此成功返回空字符串（与参考内核一致），失败返回明确的 invalid 标记。
func updateConfigResult(err error) string {
	if err == nil {
		return ""
	}
	return fmt.Sprintf(`{"status":"invalid","error":%q}`, err.Error())
}

// validateConfigResult：配置校验结果（沿用仓库既有 JSON 状态，UI 直接展示）。
func validateConfigResult(err error) string {
	if err == nil {
		return `{"status":"valid"}`
	}
	return fmt.Sprintf(`{"status":"invalid","error":%q}`, err.Error())
}

// delayResult：测速结果。保留 delay 字段，App 同时兼容 delay/value。
func delayResult(delay int) string {
	if delay <= 0 {
		return `{"delay":-1}`
	}
	return fmt.Sprintf(`{"delay":%d}`, delay)
}

// memoryResult：内存占用结果（MiB，保留一位小数）。
func memoryResult(alloc uint64) string {
	return fmt.Sprintf(`{"inuse":%.1f}`, float64(alloc)/(1024*1024))
}

// encodeRPCFrame：把一条 JSON 负载编码为 NDJSON 帧（负载 + 单个 LF）。
// 空负载与超限负载直接拒绝，避免两端对截断行为产生不同猜测。
func encodeRPCFrame(payload []byte) ([]byte, error) {
	if len(payload) == 0 {
		return nil, errors.New("rpc payload is empty")
	}
	if len(payload) > MaxRPCFrameBytes {
		return nil, ErrRPCFrameTooLarge
	}
	frame := make([]byte, len(payload)+1)
	copy(frame, payload)
	frame[len(payload)] = RPCFrameDelimiter
	return frame, nil
}

// decodeRPCFrames：从累积缓冲中按 LF 切出所有完整帧，返回处理后的剩余半包。
// 空帧（连续 LF）忽略；完整帧超限或剩余半包超过缓冲上限时返回错误。
func decodeRPCFrames(buf []byte) (frames [][]byte, rest []byte, err error) {
	start := 0
	for i := 0; i < len(buf); i++ {
		if buf[i] != RPCFrameDelimiter {
			continue
		}
		payload := buf[start:i]
		start = i + 1
		if len(payload) == 0 {
			continue
		}
		if len(payload) > MaxRPCFrameBytes {
			return frames, nil, ErrRPCFrameTooLarge
		}
		cp := make([]byte, len(payload))
		copy(cp, payload)
		frames = append(frames, cp)
	}
	rest = make([]byte, len(buf)-start)
	copy(rest, buf[start:])
	if len(rest) > MaxRPCBufferBytes {
		return frames, nil, ErrRPCBufferTooLarge
	}
	return frames, rest, nil
}

// NAPI 同步入口的入参边界：避免把异常大的字符串或非法 id 传进内核。
const (
	// MaxNativeArgBytes：单个 JSON 控制参数字符串上限（1 MiB）。
	MaxNativeArgBytes = 1024 * 1024
	// MaxNativeConfigBytes：完整配置 JSON 上限（24 MiB，与 ArkTS ProfileCache.MAX_PARSED 对齐）。
	MaxNativeConfigBytes = 24 * 1024 * 1024
	// MaxNativeJSONBytes：状态类小 JSON（setState / updateDns）上限（64 KiB）。
	MaxNativeJSONBytes = 64 * 1024
	// MaxNativePathBytes：socket / homeDir 路径上限。
	MaxNativePathBytes = 4096
	// MaxNativeIDBytes：配置 id / 连接 id 上限。
	MaxNativeIDBytes = 512
)

// nativeArgTooLarge：控制类 JSON 参数超过 1 MiB 时拒绝。
func nativeArgTooLarge(payload []byte) bool { return len(payload) > MaxNativeArgBytes }

// nativeConfigTooLarge：配置校验/加载 JSON 超过 24 MiB 时拒绝。
func nativeConfigTooLarge(payload []byte) bool { return len(payload) > MaxNativeConfigBytes }

// validTunFd：TUN fd 必须为正数（0/负数都不是可用的系统 VPN 网卡）。
func validTunFd(fd int32) bool { return fd > 0 }

// validFdMapID：socket hook 生成的 id 从 1 开始，非法 id 不应放行任何等待者。
func validFdMapID(id int64) bool { return id > 0 }

// validIpcPath：Unix socket 路径必须非空、绝对、未超长。
func validIpcPath(path string) bool {
	return len(path) > 0 && len(path) <= MaxNativePathBytes && strings.HasPrefix(path, "/")
}

// validNativeID：配置 id / 连接 id 必须非空、不超长且不含路径穿越字符。
func validNativeID(id string) bool {
	if len(id) == 0 || len(id) > MaxNativeIDBytes {
		return false
	}
	return !strings.ContainsAny(id, `/\`) && !strings.Contains(id, "..") && !strings.ContainsRune(id, 0)
}
