package main

import (
	"net"
	"testing"
	"time"

	"github.com/pion/stun/v4"
)

func TestSTUNBinding(t *testing.T) {
	server, err := startSTUN("127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer server.Close()
	client, err := net.Dial("udp", server.LocalAddr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	request, err := stun.Build(stun.TransactionID, stun.BindingRequest)
	if err != nil {
		t.Fatal(err)
	}
	buffer := make([]byte, 128)
	var count int
	for range 3 {
		if err := client.SetDeadline(time.Now().Add(500 * time.Millisecond)); err != nil {
			t.Fatal(err)
		}
		if _, err := client.Write(request.Raw); err != nil {
			t.Fatal(err)
		}
		count, err = client.Read(buffer)
		if failure, ok := err.(net.Error); !ok || !failure.Timeout() {
			break
		}
	}
	if err != nil {
		t.Fatal(err)
	}
	var response stun.Message
	if err := stun.Decode(buffer[:count], &response); err != nil {
		t.Fatal(err)
	}
	var mapping stun.XORMappedAddress
	if err := mapping.GetFrom(&response); err != nil {
		t.Fatal(err)
	}
	local := client.LocalAddr().(*net.UDPAddr)
	if response.Type != stun.BindingSuccess || response.TransactionID != request.TransactionID ||
		!mapping.IP.Equal(local.IP) || mapping.Port != local.Port {
		t.Fatalf("unexpected response for %v: %v %v", local, response, mapping)
	}
}
