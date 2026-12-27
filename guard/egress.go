//go:build linux

package main

import (
	"encoding/binary"
	"fmt"
	"net"

	"github.com/google/nftables"
	"github.com/google/nftables/expr"
	"golang.org/x/sys/unix"
)

// 出网规则，只管服务自己发起的连接。挡哪些网段、放行哪个 DNS 由 napboxd 传进来，这里只负责加。
// 服务各有自己的网络，出网都要经过虚拟机转发（network.go），规则就加在转发这条路上：
//   - 不是从服务那边来的包（外面回给服务的包）一律放行；
//   - 服务发给别的服务的一律放行。它们在同一个网桥上，包不出虚拟机，但内核照样让它过一遍转发的规则；
//   - open <DNS 服务器> <网段或地址...>：放行到 DNS 服务器的 53 端口，挡住列出的网段和地址，其余（外网）放行；
//   - none <DNS 服务器> <网桥地址>：发给 DNS 服务器的 UDP 查询改送到网桥地址上网络小容器听的端口，它马上回
//     "没有这个名字"（offlinedns.go）；其余全部挡住。已经建立的出网连接，服务之后发的包也会被挡，切过来就断。
//
// 宿主机经端口转发连进来的连接不走转发这条路（网络小容器在虚拟机的网络里，直接连服务的地址），不受影响。
// 挡的方式：TCP 回 RST（新连接立刻被拒、已有连接立刻断），别的回 ICMP 端口不可达。DNS 不能只靠 ICMP（见 offlinedns.go）。
const tableName = "napbox"

// args：open 后面是 DNS 服务器和要挡的网段或地址，none 后面是 DNS 服务器和网桥地址
func applyEgress(mode string, args []string) error {
	var dns, bridge *net.IPNet
	var blocked []*net.IPNet
	var err error
	switch {
	case mode == "open" && len(args) >= 1:
		if dns, err = ipv4(args[0], "DNS 服务器"); err != nil {
			return err
		}
		for _, a := range args[1:] {
			n, err := target(a)
			if err != nil {
				return err
			}
			blocked = append(blocked, n)
		}
	case mode == "none" && len(args) == 2:
		if dns, err = ipv4(args[0], "DNS 服务器"); err != nil {
			return err
		}
		if bridge, err = ipv4(args[1], "网桥地址"); err != nil {
			return err
		}
	default:
		return fmt.Errorf("用法：egress open <DNS 服务器> [网段或地址...] | egress none <DNS 服务器> <网桥地址>")
	}
	c, err := nftables.New()
	if err != nil {
		return err
	}
	// 先确保表存在再删掉重建：整批是一个事务，规则要么全换成新的，要么保持原样
	table := &nftables.Table{Family: nftables.TableFamilyINet, Name: tableName}
	c.AddTable(table)
	c.DelTable(table)
	c.AddTable(table)
	accept := nftables.ChainPolicyAccept
	chain := c.AddChain(&nftables.Chain{
		Name: "forward", Table: table, Type: nftables.ChainTypeFilter,
		Hooknum: nftables.ChainHookForward, Priority: nftables.ChainPriorityFilter, Policy: &accept,
	})
	add := func(exprs ...expr.Any) { c.AddRule(&nftables.Rule{Table: table, Chain: chain, Exprs: exprs}) }
	acceptVerdict := &expr.Verdict{Kind: expr.VerdictAccept}

	add(append(ifname(expr.MetaKeyIIFNAME, bridgeName, expr.CmpOpNeq), acceptVerdict)...)
	add(append(ifname(expr.MetaKeyOIFNAME, bridgeName, expr.CmpOpEq), acceptVerdict)...)

	if mode == "open" {
		for _, proto := range []byte{unix.IPPROTO_UDP, unix.IPPROTO_TCP} {
			rule := append(nfproto(unix.NFPROTO_IPV4), daddr(dns)...)
			rule = append(rule, l4proto(proto)...)
			add(append(append(rule, dport(53)...), acceptVerdict)...)
		}
		for _, n := range blocked {
			family := byte(unix.NFPROTO_IPV6)
			if len(n.IP) == net.IPv4len {
				family = unix.NFPROTO_IPV4
			}
			reject(add, append(nfproto(family), daddr(n)...))
		}
	} else {
		answerDNSInside(c, table, dns, bridge)
		reject(add, nil)
	}
	if err := c.Flush(); err != nil {
		return fmt.Errorf("加出网规则失败：%w", err)
	}
	return nil
}

// reject 对匹配 match 的包：TCP 回 RST，其余回 ICMP 端口不可达
func reject(add func(...expr.Any), match []expr.Any) {
	tcp := append(append([]expr.Any{}, match...), l4proto(unix.IPPROTO_TCP)...)
	add(append(tcp, &expr.Reject{Type: unix.NFT_REJECT_TCP_RST})...)
	add(append(append([]expr.Any{}, match...), &expr.Reject{Type: unix.NFT_REJECT_ICMPX_UNREACH, Code: unix.NFT_REJECT_ICMPX_PORT_UNREACH})...)
}

// answerDNSInside：none 模式下服务发给 DNS 服务器的 UDP 查询，目的地址改成网桥地址上网络小容器听的端口（offlinedns.go）。
// 改完是发给虚拟机自己的包，不走转发，挡的规则管不到它；回答经连接跟踪换回 DNS 服务器的地址，解析器认。
// 只改发给 DNS 服务器的：服务自己在环境里跑的 DNS（发给别的服务的地址）不动。TCP 的查询照样回 RST，马上失败
func answerDNSInside(c *nftables.Conn, table *nftables.Table, dns, bridge *net.IPNet) {
	chain := c.AddChain(&nftables.Chain{
		Name: "prerouting", Table: table, Type: nftables.ChainTypeNAT,
		Hooknum: nftables.ChainHookPrerouting, Priority: nftables.ChainPriorityNATDest,
	})
	rule := ifname(expr.MetaKeyIIFNAME, bridgeName, expr.CmpOpEq)
	rule = append(rule, nfproto(unix.NFPROTO_IPV4)...)
	rule = append(rule, daddr(dns)...)
	rule = append(rule, l4proto(unix.IPPROTO_UDP)...)
	rule = append(rule, dport(53)...)
	port := binary.BigEndian.AppendUint16(nil, offlineDNSPort)
	rule = append(rule,
		&expr.Immediate{Register: 1, Data: bridge.IP},
		&expr.Immediate{Register: 2, Data: port},
		&expr.NAT{Type: expr.NATTypeDestNAT, Family: unix.NFPROTO_IPV4, RegAddrMin: 1, RegProtoMin: 2, Specified: true},
	)
	c.AddRule(&nftables.Rule{Table: table, Chain: chain, Exprs: rule})
}

func eq(data []byte) *expr.Cmp { return &expr.Cmp{Op: expr.CmpOpEq, Register: 1, Data: data} }

// dport 匹配 TCP、UDP 的目的端口：传输层头第 2 字节起 2 字节
func dport(port uint16) []expr.Any {
	return []expr.Any{
		&expr.Payload{DestRegister: 1, Base: expr.PayloadBaseTransportHeader, Offset: 2, Len: 2},
		eq(binary.BigEndian.AppendUint16(nil, port)),
	}
}

// ifname 匹配包进来（IIFNAME）或出去（OIFNAME）的网卡叫不叫这个名字
func ifname(key expr.MetaKey, name string, op expr.CmpOp) []expr.Any {
	b := make([]byte, unix.IFNAMSIZ)
	copy(b, name)
	return []expr.Any{&expr.Meta{Key: key, Register: 1}, &expr.Cmp{Op: op, Register: 1, Data: b}}
}

func nfproto(p byte) []expr.Any {
	return []expr.Any{&expr.Meta{Key: expr.MetaKeyNFPROTO, Register: 1}, eq([]byte{p})}
}

func l4proto(p byte) []expr.Any {
	return []expr.Any{&expr.Meta{Key: expr.MetaKeyL4PROTO, Register: 1}, eq([]byte{p})}
}

// daddr 匹配目的地址在网段 n 里：IPv4 头第 16 字节起 4 字节，IPv6 头第 24 字节起 16 字节
func daddr(n *net.IPNet) []expr.Any {
	ip, offset := n.IP.To4(), uint32(16)
	if ip == nil {
		ip, offset = n.IP.To16(), 24
	}
	size := uint32(len(ip))
	return []expr.Any{
		&expr.Payload{DestRegister: 1, Base: expr.PayloadBaseNetworkHeader, Offset: offset, Len: size},
		&expr.Bitwise{SourceRegister: 1, DestRegister: 1, Len: size, Mask: n.Mask, Xor: make([]byte, size)},
		eq(ip.Mask(n.Mask)),
	}
}

// ipv4 解析单个 IPv4 地址，what 是报错时怎么称呼它
func ipv4(s, what string) (*net.IPNet, error) {
	n, err := target(s)
	if err != nil || len(n.IP) != net.IPv4len || n.Mask.String() != "ffffffff" {
		return nil, fmt.Errorf("%s %q 不是 IPv4 地址", what, s)
	}
	return n, nil
}

// target 解析网段（10.0.0.0/8）或单个地址（198.18.0.1，当成 /32 或 /128）。IPv4 的 IP 是 4 字节
func target(s string) (*net.IPNet, error) {
	if _, n, err := net.ParseCIDR(s); err == nil {
		return n, nil
	}
	ip := net.ParseIP(s)
	if ip == nil {
		return nil, fmt.Errorf("%q 不是网段或 IP 地址", s)
	}
	bits := 128
	if ip.To4() != nil {
		ip, bits = ip.To4(), 32
	}
	return &net.IPNet{IP: ip, Mask: net.CIDRMask(bits, bits)}, nil
}
