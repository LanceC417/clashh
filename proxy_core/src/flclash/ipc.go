//go:build ohos && cgo

// ipc.go：Unix socket RPC 服务（NDJSON 分帧）。
// 与 ArkTS RpcFraming 口径一致：单帧 = UTF-8 JSON + LF，单帧上限 1 MiB，
// 单连接未分帧缓冲上限 2 MiB，单连接并发处理帧上限 64；同一连接写入串行化。
package main

import (
	"bufio"
	"clashh/core/state"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net"
	"os"
	"sync"
)

// ClashRpcType：RPC 方法枚举（与 ArkTS 侧 RpcMethod 一致）
type ClashRpcType int

const (
	QueryTrafficNow ClashRpcType = iota
	QueryTunnelState
	QueryTrafficTotal
	QueryProxyGroup
	QueryProviders
	ChangeProxy
	HealthCheck
	UpdateProvider
	UploadProvider
	QueryConnections
	CloseConnection
	ClearConnections
	Load
	StartClash
	StopClash
	ValidConfig
	Reset
	GetCountryCode
	UpdateGeoData
	RegisterOnMessage
	GetRequestList
	ClearRequestList
	SetLogObserver
	StopLogObserver
	VpnOptions
	SetOptionState
	GetVpnRunTime
	VpnConfigInited
	SetNetInterfaces
	DownloadConfig
	SetSystemDns
	HealthCheckAll
	HealthCheckBatch
	GetVersion
	GetMemory
)

// RPC 服务端并发处理帧上限
const maxConcurrentFrames = 64

// RpcRequest：RPC 请求
type RpcRequest struct {
	Key    int          `json:"key"`
	Method ClashRpcType `json:"method"`
	Params []any        `json:"params"`
}

// RpcResult：RPC 响应
type RpcResult struct {
	Key    int          `json:"key"`
	Method ClashRpcType `json:"method"`
	Result string       `json:"result"`
	Error  string       `json:"error"`
}

// rpcRequestWire：用于区分“缺 key/method”和合法 zero 值。
type rpcRequestWire struct {
	Key    *int  `json:"key"`
	Method *int  `json:"method"`
	Params []any `json:"params"`
}

// parseRPCRequest：解析并校验单帧请求；非法返回 false。
func parseRPCRequest(payload []byte) (RpcRequest, bool) {
	var wire rpcRequestWire
	if err := json.Unmarshal(payload, &wire); err != nil {
		return RpcRequest{}, false
	}
	if wire.Key == nil || wire.Method == nil {
		return RpcRequest{}, false
	}
	if *wire.Method < int(QueryTrafficNow) || *wire.Method > int(GetMemory) {
		return RpcRequest{}, false
	}
	return RpcRequest{Key: *wire.Key, Method: ClashRpcType(*wire.Method), Params: wire.Params}, true
}

// ipcWriter：同一连接串行写帧，避免并发响应交错。
type ipcWriter struct {
	conn net.Conn
	mu   sync.Mutex
}

func (w *ipcWriter) send(result RpcResult) {
	data, err := json.Marshal(result)
	if err != nil {
		return
	}
	frame, err := encodeRPCFrame(data)
	if err != nil {
		// 响应超限时改发错误帧，保证客户端能收到确定的错误。
		fallback, marshalErr := json.Marshal(RpcResult{
			Key:    result.Key,
			Method: result.Method,
			Error:  "RPC 响应过大",
		})
		if marshalErr != nil {
			return
		}
		frame, err = encodeRPCFrame(fallback)
		if err != nil {
			return
		}
	}
	w.mu.Lock()
	defer w.mu.Unlock()
	if _, writeErr := w.conn.Write(frame); writeErr != nil {
		log.Printf("ipc_go 写入失败: %v", writeErr)
	}
}

// fileExists：文件是否存在
func fileExists(filename string) bool {
	_, err := os.Stat(filename)
	return !os.IsNotExist(err)
}

// startIpcProxy：启动 Unix socket RPC 服务
func startIpcProxy(path string) {
	// 清理残留 socket 文件
	if fileExists(path) {
		if err := os.Remove(path); err != nil {
			log.Println("ipc_go 清理失败:", err)
			return
		}
	}

	listener, err := net.Listen("unix", path)
	if err != nil {
		log.Println("ipc_go 监听失败:", err)
		return
	}
	defer listener.Close()
	log.Println("ipc_go 服务已启动:", path)

	for {
		conn, err := listener.Accept()
		if err != nil {
			log.Println("ipc_go Accept 错误:", err)
			continue
		}
		go handleConnection(conn)
	}
}

// handleConnection：按 NDJSON 帧处理单连接。半包累积、粘包逐帧分发；
// 超限只记录错误码与字节数，不打印请求载荷（可能含订阅凭据）。
func handleConnection(conn net.Conn) {
	defer conn.Close()
	writer := &ipcWriter{conn: conn}
	sem := make(chan struct{}, maxConcurrentFrames)
	reader := bufio.NewReaderSize(conn, 32*1024)
	buf := make([]byte, 0, 32*1024)
	chunk := make([]byte, 32*1024)

	for {
		n, readErr := reader.Read(chunk)
		if n > 0 {
			if len(buf)+n > MaxRPCBufferBytes {
				log.Printf("ipc_go 缓冲超限，关闭连接: buffer=%d", len(buf)+n)
				return
			}
			buf = append(buf, chunk[:n]...)
			frames, rest, frameErr := decodeRPCFrames(buf)
			buf = rest
			for _, payload := range frames {
				request, ok := parseRPCRequest(payload)
				if !ok {
					writer.send(RpcResult{Key: 0, Method: ClashRpcType(1), Error: RPCInvalidRequestError})
					continue
				}
				select {
				case sem <- struct{}{}:
					go func(req RpcRequest) {
						defer func() { <-sem }()
						handleRemoteRequest(req, writer.send)
					}(request)
				default:
					writer.send(RpcResult{Key: request.Key, Method: request.Method, Error: RPCBusyError})
				}
			}
			if frameErr != nil {
				log.Printf("ipc_go 分帧错误，关闭连接: %v 已读=%d", frameErr, len(buf))
				return
			}
		}
		if readErr != nil {
			if readErr != io.EOF {
				log.Printf("ipc_go 读取失败: %v", readErr)
			}
			return
		}
	}
}

// handleRemoteRequest：分发 RPC 请求
func handleRemoteRequest(request RpcRequest, fn func(RpcResult)) {
	ret := RpcResult{
		Key:    request.Key,
		Method: request.Method,
	}

	switch request.Method {
	case QueryTrafficNow:
		ret.Result = handleGetTraffic(true)
	case QueryTrafficTotal:
		ret.Result = handleGetTotalTraffic(true)
	case QueryProxyGroup:
		ret.Result = handleGetProxies()
	case QueryConnections:
		ret.Result = handleGetConnections()
	case CloseConnection:
		if len(request.Params) > 0 {
			id, _ := request.Params[0].(string)
			handleCloseConnection(id)
		}
		ret.Result = `{"status":"ok"}`
	case ClearConnections:
		handleCloseConnections()
		ret.Result = `{"status":"ok"}`
	case ChangeProxy:
		if len(request.Params) >= 2 {
			group, _ := request.Params[0].(string)
			proxy, _ := request.Params[1].(string)
			handleChangeProxy(fmt.Sprintf(`{"group-name":%q,"proxy-name":%q}`, group, proxy), func(v string) {
				ret.Result = v
				fn(ret)
			})
			return
		}
		ret.Error = "参数错误"
	case HealthCheck:
		if len(request.Params) > 0 {
			name, _ := request.Params[0].(string)
			handleAsyncTestDelay(fmt.Sprintf(`{"proxy-name":%q}`, name), func(v string) {
				ret.Result = v
				fn(ret)
			})
			return
		}
		ret.Result = delayResult(-1)
	case QueryProviders:
		ret.Result = handleGetExternalProviders()
	case UpdateProvider:
		if len(request.Params) > 0 {
			name, _ := request.Params[0].(string)
			if err := handleUpdateProvider(name); err != nil {
				ret.Error = err.Error()
			} else {
				ret.Result = `{"status":"ok"}`
			}
		} else {
			ret.Error = "缺少供应商名称"
		}
	case VpnOptions:
		ret.Result = GetVpnOptions()
	case ValidConfig:
		if len(request.Params) > 0 {
			content, _ := request.Params[0].(string)
			ret.Result = handleValidateConfig([]byte(content))
		}
	case StartClash:
		ret.Result = `{"status":"ok"}`
	case StopClash:
		handleShutdown()
		ret.Result = `{"status":"ok"}`
	case Load:
		if len(request.Params) > 0 {
			profileId, _ := request.Params[0].(string)
			raw := getRawConfigWithId(profileId)
			if raw != nil {
				if err := applyConfig(raw); err == nil {
					state.CurrentState.CurrentProfileName = profileId
					ret.Result = `{"status":"ok"}`
				} else {
					ret.Error = err.Error()
				}
			} else {
				ret.Error = "配置不存在"
			}
		}
	case GetVersion:
		ret.Result = fmt.Sprintf(`{"version":%q}`, Version)
	case SetOptionState:
		if len(request.Params) > 0 {
			content, _ := request.Params[0].(string)
			_ = json.Unmarshal([]byte(content), state.CurrentState)
		}
		ret.Result = `{"status":"ok"}`
	case SetSystemDns:
		if len(request.Params) > 0 {
			dnsList, _ := request.Params[0].(string)
			if err := updateSystemDns(dnsList); err != nil {
				ret.Error = err.Error()
			} else {
				ret.Result = `{"status":"ok"}`
			}
		}
	case GetRequestList:
		ret.Result = handleGetRequestList()
	case ClearRequestList:
		handleClearRequestList()
		ret.Result = `{"status":"ok"}`
	case GetMemory:
		handleGetMemory(func(v string) {
			ret.Result = v
			fn(ret)
		})
		return
	default:
		ret.Error = "不支持的方法: " + fmt.Sprint(request.Method)
	}
	fn(ret)
}
