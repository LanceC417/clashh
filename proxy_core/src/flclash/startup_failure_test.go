package main

import (
	"errors"
	"fmt"
	"syscall"
	"testing"
)

func TestTunStartupFailureCodeIsRedacted(t *testing.T) {
	cases := []struct {
		err  error
		want string
	}{
		{fmt.Errorf("native: %w", syscall.EBADF), "TUN-FD"},
		{errors.New("start: failed to create eventfd: operation not permitted"), "TUN-EVENT"},
		{errors.New("gVisor stack is unsupported on current platform"), "TUN-STACK"},
		{fmt.Errorf("startup: %w", syscall.EPERM), "TUN-PERM"},
		{errors.New("unix.Fstat(123) failed: permission denied"), "TUN-FSTAT"},
		{errors.New("unix.SetNonblock(123) failed: operation not permitted"), "TUN-FLAGS"},
		{errors.New("unix.Getsockname(123) failed: permission denied"), "TUN-SOCKADDR"},
		{errors.New("parse tun options: sensitive-profile-value"), "TUN-CONFIG"},
		{errors.New("sensitive-profile-value"), "TUN-START"},
	}
	for _, tt := range cases {
		if got := tunStartupFailureCode(tt.err); got != tt.want {
			t.Fatalf("code = %q, want %q", got, tt.want)
		}
	}
}
