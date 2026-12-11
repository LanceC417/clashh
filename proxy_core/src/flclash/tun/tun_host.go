//go:build !((ohos || android) && cgo)

// tun_host.go：宿主机（darwin/linux 非 OHOS）占位，使 go test ./... 可编译。
package tun
