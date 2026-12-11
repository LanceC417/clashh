package main

import (
	"errors"
	"sync"
	"time"
)

var errUnprotectedSocket = errors.New("VPN socket protection not confirmed")

type socketProtectionRequest struct {
	fd   int
	done chan bool
}

type socketProtectionQueue struct {
	mu      sync.Mutex
	pending map[uint32]socketProtectionRequest
	next    uint32
	limit   int
	closeFD func(int)
}

// The queued descriptor is owned until JS completes or discards the event.
// A timeout must not close/reuse an FD still inside a platform protect call.
func (q *socketProtectionQueue) request(fd int, timeout time.Duration, post func(uint32, int) bool) error {
	q.mu.Lock()
	if len(q.pending) >= q.limit {
		q.mu.Unlock()
		q.closeFD(fd)
		return errUnprotectedSocket
	}
	for {
		q.next++
		if q.next != 0 {
			if _, exists := q.pending[q.next]; !exists {
				break
			}
		}
	}
	id := q.next
	req := socketProtectionRequest{fd: fd, done: make(chan bool, 1)}
	if q.pending == nil {
		q.pending = make(map[uint32]socketProtectionRequest)
	}
	q.pending[id] = req
	q.mu.Unlock()
	if !post(id, fd) {
		q.complete(id, false)
		return errUnprotectedSocket
	}
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	select {
	case ok := <-req.done:
		if ok {
			return nil
		}
	case <-timer.C:
	}
	return errUnprotectedSocket
}

func (q *socketProtectionQueue) complete(id uint32, ok bool) {
	q.mu.Lock()
	req, found := q.pending[id]
	delete(q.pending, id)
	q.mu.Unlock()
	if found {
		q.closeFD(req.fd)
		select {
		case req.done <- ok:
		default:
		}
	}
}

func (q *socketProtectionQueue) denyPending() {
	q.mu.Lock()
	defer q.mu.Unlock()
	for _, req := range q.pending {
		select {
		case req.done <- false:
		default:
		}
	}
}
