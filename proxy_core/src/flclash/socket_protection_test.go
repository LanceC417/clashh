package main

import (
	"errors"
	"sync/atomic"
	"testing"
	"time"
)

func TestSocketProtectionNeverOpensWithoutPlatformAck(t *testing.T) {
	var releases atomic.Int32
	q := socketProtectionQueue{limit: 1, closeFD: func(int) { releases.Add(1) }}
	var late uint32
	if err := q.request(11, time.Millisecond, func(id uint32, _ int) bool { late = id; return true }); !errors.Is(err, errUnprotectedSocket) {
		t.Fatalf("timeout did not deny: %v", err)
	}
	if releases.Load() != 0 {
		t.Fatal("closed descriptor while a platform call could still be using it")
	}
	if err := q.request(12, time.Second, func(uint32, int) bool { t.Fatal("capacity failed open"); return true }); !errors.Is(err, errUnprotectedSocket) {
		t.Fatalf("capacity did not deny: %v", err)
	}
	q.complete(late, true)
	q.complete(late, true)
	if releases.Load() != 2 {
		t.Fatalf("expected each duplicate to close exactly once, got %d", releases.Load())
	}
	if err := q.request(13, time.Second, func(id uint32, _ int) bool { q.complete(id, true); return true }); err != nil {
		t.Fatalf("ack did not permit dial: %v", err)
	}
	if err := q.request(14, time.Second, func(id uint32, _ int) bool { q.complete(id, false); return true }); !errors.Is(err, errUnprotectedSocket) {
		t.Fatalf("platform refusal did not deny: %v", err)
	}
	if err := q.request(15, time.Second, func(uint32, int) bool { return false }); !errors.Is(err, errUnprotectedSocket) {
		t.Fatalf("queue failure did not deny: %v", err)
	}
}

func TestSocketProtectionTeardownWakesDialWithoutReusingFD(t *testing.T) {
	var releases atomic.Int32
	q := socketProtectionQueue{limit: 1, closeFD: func(int) { releases.Add(1) }}
	posted := make(chan uint32, 1)
	done := make(chan error, 1)
	go func() { done <- q.request(31, time.Second, func(id uint32, _ int) bool { posted <- id; return true }) }()
	id := <-posted
	q.denyPending()
	if err := <-done; !errors.Is(err, errUnprotectedSocket) {
		t.Fatalf("teardown did not deny: %v", err)
	}
	if releases.Load() != 0 {
		t.Fatal("teardown closed a possible in-flight FD")
	}
	q.complete(id, false)
	if releases.Load() != 1 {
		t.Fatal("late discard did not close the duplicate")
	}
}
