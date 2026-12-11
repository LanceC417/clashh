//go:build ohos && cgo

// lib_linux.go：OHOS 平台实现
// 提供 TUN 生命周期所需状态与进程映射。
package main

import (
	"encoding/json"
	"fmt"
	"sync"
	"sync/atomic"
	"time"
)

// ProcessMap：进程映射（uid -> 进程名）
type ProcessMap struct {
	m sync.Map
}

func (cm *ProcessMap) Store(key int64, value string) {
	cm.m.Store(key, value)
}

func (cm *ProcessMap) Load(key int64) (string, bool) {
	value, ok := cm.m.Load(key)
	if !ok || value == nil {
		return "", false
	}
	return value.(string), true
}

func (cm *ProcessMap) Delete(key int64) {
	cm.m.Delete(key)
}

// processMap：全局进程映射
var processMap ProcessMap

// SetProcessMap：设置进程映射（JSON 字符串）
func SetProcessMap(params string) any {
	var uidMap map[string]string
	if err := json.Unmarshal([]byte(params), &uidMap); err != nil {
		return nil
	}
	// 清理旧映射
	processMap.m.Range(func(k, v any) bool {
		processMap.Delete(k.(int64))
		return true
	})
	for uidStr, processName := range uidMap {
		var uid int64
		fmt.Sscan(uidStr, &uid)
		processMap.Store(uid, processName)
	}
	return nil
}

// keepalive：内核保活（可重复启动/停止，避免 Once 无法二次启动）
var (
	keepaliveMu    sync.Mutex
	keepaliveTicks atomic.Int64
	keepaliveStop  chan struct{}
)

// StartKeepalive：启动保活协程
func StartKeepalive() {
	keepaliveMu.Lock()
	defer keepaliveMu.Unlock()
	if keepaliveStop != nil {
		return
	}
	stop := make(chan struct{})
	keepaliveStop = stop
	go func() {
		ticker := time.NewTicker(30 * time.Second)
		defer ticker.Stop()
		for {
			select {
			case <-ticker.C:
				// 周期性触发原子操作，保持 Go 运行时活跃（防止后台冻结）
				keepaliveTicks.Add(1)
			case <-stop:
				return
			}
		}
	}()
}

// StopKeepalive：停止保活协程
func StopKeepalive() {
	keepaliveMu.Lock()
	defer keepaliveMu.Unlock()
	if keepaliveStop != nil {
		close(keepaliveStop)
		keepaliveStop = nil
	}
}
