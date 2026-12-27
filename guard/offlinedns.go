//go:build linux

package main

import (
	"context"
	"fmt"
	"net"
	"os"
	"strconv"
)

// 断网（出网模式 none）时替 DNS 服务器回答服务的查询：出网规则把服务发给 DNS 服务器的 UDP 查询改送到这里
// （egress.go 的 answerDNSInside），每条都马上回"没有这个名字"（offlineAnswer）。服务名不经过这里，它们在 /etc/hosts 里。
//
// 不能只靠出网规则回 ICMP 不可达（2026-12-06 实测）：musl（alpine 这类镜像）的解析器不看 ICMP，每次都等满超时（10 秒）；
// glibc、Node 看，但内核给 ICMP 不可达限速，连着查时一半收不到，也等满 5 秒。
//
// 听在网桥地址上，服务才够得到；open 模式下没有包改送过来，一直听着也碍不着谁。
const offlineDNSPort = 5053

func serveOfflineDNS() error {
	address := os.Getenv("NAPBOX_BRIDGE_ADDRESS")
	if net.ParseIP(address).To4() == nil {
		return fmt.Errorf("NAPBOX_BRIDGE_ADDRESS %q 不是 IPv4 地址", address)
	}
	listen := net.JoinHostPort(address, strconv.Itoa(offlineDNSPort))
	conn, err := freebind.ListenPacket(context.Background(), "udp4", listen)
	if err != nil {
		return fmt.Errorf("断网时回答查名字：听不了 %s：%w", listen, err)
	}
	buffer := make([]byte, 65535)
	for {
		n, from, err := conn.ReadFrom(buffer)
		if err != nil {
			return fmt.Errorf("断网时回答查名字：收不到查询：%w", err)
		}
		if reply, ok := offlineAnswer(buffer[:n]); ok {
			// 发不出去（服务刚停了这类）只丢这一条，解析器自己会重问
			_, _ = conn.WriteTo(reply, from)
		}
	}
}
