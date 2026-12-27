package main

import (
	"testing"

	"golang.org/x/net/dns/dnsmessage"
)

func query(t *testing.T, header dnsmessage.Header, name string, kind dnsmessage.Type) []byte {
	t.Helper()
	builder := dnsmessage.NewBuilder(nil, header)
	if err := builder.StartQuestions(); err != nil {
		t.Fatal(err)
	}
	question := dnsmessage.Question{Name: dnsmessage.MustNewName(name), Type: kind, Class: dnsmessage.ClassINET}
	if err := builder.Question(question); err != nil {
		t.Fatal(err)
	}
	// 解析器常带 EDNS 的附加记录，回答里不用带回去
	if err := builder.StartAdditionals(); err != nil {
		t.Fatal(err)
	}
	var opt dnsmessage.ResourceHeader
	if err := opt.SetEDNS0(1232, dnsmessage.RCodeSuccess, false); err != nil {
		t.Fatal(err)
	}
	if err := builder.OPTResource(opt, dnsmessage.OPTResource{}); err != nil {
		t.Fatal(err)
	}
	message, err := builder.Finish()
	if err != nil {
		t.Fatal(err)
	}
	return message
}

func TestOfflineAnswerIsNameErrorWithSameIDAndQuestion(t *testing.T) {
	reply, ok := offlineAnswer(query(t, dnsmessage.Header{ID: 0x1234, RecursionDesired: true}, "registry.npmjs.org.", dnsmessage.TypeAAAA))
	if !ok {
		t.Fatal("没有回答")
	}
	var message dnsmessage.Message
	if err := message.Unpack(reply); err != nil {
		t.Fatal(err)
	}
	h := message.Header
	if h.ID != 0x1234 || !h.Response || !h.RecursionDesired || h.RCode != dnsmessage.RCodeNameError {
		t.Fatalf("回答的头不对：%+v", h)
	}
	if len(message.Questions) != 1 || message.Questions[0].Name.String() != "registry.npmjs.org." ||
		message.Questions[0].Type != dnsmessage.TypeAAAA {
		t.Fatalf("问题没原样带上：%+v", message.Questions)
	}
	if len(message.Answers)+len(message.Authorities)+len(message.Additionals) != 0 {
		t.Fatalf("只回问题，别的都不带：%+v", message)
	}
}

func TestOfflineAnswerIgnoresWhatIsNotAQuery(t *testing.T) {
	cases := map[string][]byte{
		"回答":    query(t, dnsmessage.Header{ID: 1, Response: true}, "a.example.", dnsmessage.TypeA),
		"别的操作码": query(t, dnsmessage.Header{ID: 1, OpCode: 5}, "a.example.", dnsmessage.TypeA),
		"太短":    {0x12, 0x34, 0x01},
	}
	// 头是对的、没有问题
	builder := dnsmessage.NewBuilder(nil, dnsmessage.Header{ID: 1})
	empty, err := builder.Finish()
	if err != nil {
		t.Fatal(err)
	}
	cases["没有问题"] = empty
	for name, message := range cases {
		if _, ok := offlineAnswer(message); ok {
			t.Errorf("%s：不该回答", name)
		}
	}
}
