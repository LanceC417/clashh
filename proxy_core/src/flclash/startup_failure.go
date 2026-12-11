package main

import (
	"errors"
	"strings"
	"syscall"
)

// Never include raw native error strings in the user-visible status: imported
// profiles can put arbitrary gateway/route values inside parse errors.
func tunStartupFailureCode(err error) string {
	message := strings.ToLower(err.Error())
	switch {
	case strings.Contains(message, "invalid tun fd"), errors.Is(err, syscall.EBADF), strings.Contains(message, "bad file descriptor"):
		return "TUN-FD"
	case strings.Contains(message, "unix.fstat"):
		return "TUN-FSTAT"
	case strings.Contains(message, "unix.setnonblock"):
		return "TUN-FLAGS"
	case strings.Contains(message, "unix.getsockname"):
		return "TUN-SOCKADDR"
	case strings.Contains(message, "failed to create eventfd"):
		return "TUN-EVENT"
	case strings.Contains(message, "unsupported on current platform"), strings.Contains(message, "without gvisor"):
		return "TUN-STACK"
	case errors.Is(err, syscall.EACCES), errors.Is(err, syscall.EPERM), strings.Contains(message, "permission denied"), strings.Contains(message, "operation not permitted"):
		return "TUN-PERM"
	case strings.Contains(message, "createinbounddispatcher"):
		return "TUN-ENDPOINT"
	case strings.Contains(message, "parse "), strings.Contains(message, "auto-route"):
		return "TUN-CONFIG"
	default:
		return "TUN-START"
	}
}
