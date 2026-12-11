//go:build cgo && ohos

package main

/*
#include <napi/native_api.h>
#include <stdint.h>
#include <stdlib.h>
extern void clashhFinishProtect(uint32_t id, int ok);

typedef struct { uint32_t id; int fd; } clashh_protect_request;
static void clashhCallProtect(napi_env env, napi_value cb, void* context, void* data) {
    clashh_protect_request* req = (clashh_protect_request*)data;
    if (!req) return;
    napi_value global, args[2];
    if (!env || !cb ||
        napi_get_global(env, &global) != napi_ok ||
        napi_create_uint32(env, req->id, &args[0]) != napi_ok ||
        napi_create_int32(env, req->fd, &args[1]) != napi_ok ||
        napi_call_function(env, global, cb, 2, args, NULL) != napi_ok) {
        clashhFinishProtect(req->id, 0);
    }
    free(req);
}

static napi_threadsafe_function clashhNewProtector(napi_env env, napi_value cb) {
    napi_threadsafe_function result = NULL;
    napi_value name;
    if (napi_create_string_utf8(env, "ClashHSafeSocketProtect", NAPI_AUTO_LENGTH, &name) != napi_ok ||
        napi_create_threadsafe_function(env, cb, NULL, name, 128, 1, NULL, NULL,
                                        NULL, clashhCallProtect, &result) != napi_ok)
        return NULL;
    return result;
}

static int clashhPostProtect(napi_threadsafe_function fn, uint32_t id, int fd) {
    clashh_protect_request* req = malloc(sizeof(*req));
    if (!req) return 0;
    req->id = id;
    req->fd = fd;
    if (napi_call_threadsafe_function(fn, req, napi_tsfn_nonblocking) == napi_ok) return 1;
    free(req);
    return 0;
}

static void clashhAbortProtector(napi_threadsafe_function fn) {
    if (fn) napi_release_threadsafe_function(fn, napi_tsfn_abort);
}
*/
import "C"

import (
	"sync"
	"syscall"
	"time"
	"unsafe"

	napi "github.com/likuai2010/ohos-napi"
	"github.com/likuai2010/ohos-napi/js"
	"golang.org/x/sys/unix"
)

var protectBridge struct {
	sync.Mutex
	required   bool
	tsfn       C.napi_threadsafe_function
	generation uint64
}

var protectedSockets = socketProtectionQueue{limit: 128, closeFD: func(fd int) { _ = unix.Close(fd) }}

func installSocketProtection(env js.Env, _ js.Value, args []js.Value) any {
	if len(args) != 1 {
		return false
	}
	next := C.clashhNewProtector(C.napi_env(unsafe.Pointer(env.Env)), C.napi_value(unsafe.Pointer(args[0].Value)))
	if next == nil {
		return false
	}
	protectBridge.Lock()
	old := protectBridge.tsfn
	protectBridge.required = true
	protectBridge.tsfn = next
	protectBridge.generation++
	protectedSockets.denyPending()
	protectBridge.Unlock()
	C.clashhAbortProtector(old)
	return true
}

func pauseSocketProtection(env js.Env, _ js.Value, args []js.Value) any {
	cleared := false
	if len(args) == 1 {
		cleared, _ = napi.GetValueBool(env.Env, args[0].Value)
	}
	protectBridge.Lock()
	old := protectBridge.tsfn
	protectBridge.tsfn = nil
	protectBridge.generation++
	if cleared {
		protectBridge.required = false
	}
	protectedSockets.denyPending()
	protectBridge.Unlock()
	C.clashhAbortProtector(old)
	return nil
}

//export clashhFinishProtect
func clashhFinishProtect(id C.uint32_t, ok C.int) {
	protectedSockets.complete(uint32(id), ok != 0)
}

func completeSocketProtection(env js.Env, _ js.Value, args []js.Value) any {
	if len(args) != 2 {
		return nil
	}
	id, st := napi.GetValueDouble(env.Env, args[0].Value)
	ok, st2 := napi.GetValueBool(env.Env, args[1].Value)
	if st == napi.StatusOK && st2 == napi.StatusOK && id >= 1 && id <= 4294967295 && id == float64(uint32(id)) {
		protectedSockets.complete(uint32(id), ok)
	}
	return nil
}

func protectOutboundSocket(_, _ string, raw syscall.RawConn) error {
	protectBridge.Lock()
	needed := protectBridge.required
	gen := protectBridge.generation
	protectBridge.Unlock()
	if !needed {
		return nil
	}
	var dup int
	var dupErr error
	if err := raw.Control(func(fd uintptr) { dup, dupErr = unix.FcntlInt(fd, unix.F_DUPFD_CLOEXEC, 0) }); err != nil {
		return err
	}
	if dupErr != nil {
		return dupErr
	}
	err := protectedSockets.request(dup, 1800*time.Millisecond, func(id uint32, fd int) bool {
		protectBridge.Lock()
		defer protectBridge.Unlock()
		return protectBridge.generation == gen && protectBridge.tsfn != nil &&
			C.clashhPostProtect(protectBridge.tsfn, C.uint32_t(id), C.int(fd)) != 0
	})
	if err != nil {
		return err
	}
	protectBridge.Lock()
	stillCurrent := protectBridge.generation == gen
	protectBridge.Unlock()
	if !stillCurrent {
		return errUnprotectedSocket
	}
	return nil
}
