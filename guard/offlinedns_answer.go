package main

import "golang.org/x/net/dns/dnsmessage"

// offlineAnswer 对一条查询回"没有这个名字"（NXDOMAIN），带上原来问的问题：解析器要对得上编号和问题才认。
// 不回 REFUSED、SERVFAIL：musl 只认"有"和"没有"，别的回答一律不理、接着等到超时。看不懂的、不是查询的不回。
func offlineAnswer(query []byte) ([]byte, bool) {
	var parser dnsmessage.Parser
	header, err := parser.Start(query)
	if err != nil || header.Response || header.OpCode != 0 {
		return nil, false
	}
	question, err := parser.Question()
	if err != nil {
		return nil, false
	}
	builder := dnsmessage.NewBuilder(nil, dnsmessage.Header{
		ID: header.ID, Response: true, RecursionDesired: header.RecursionDesired, RecursionAvailable: true,
		RCode: dnsmessage.RCodeNameError,
	})
	if builder.StartQuestions() != nil || builder.Question(question) != nil {
		return nil, false
	}
	reply, err := builder.Finish()
	return reply, err == nil
}
