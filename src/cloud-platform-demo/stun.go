package main

import (
	"net"

	"github.com/pion/stun/v4"
)

func startSTUN(address string) (net.PacketConn, error) {
	conn, err := net.ListenPacket("udp", address)
	if err != nil {
		return nil, err
	}
	go func() {
		buf := make([]byte, 512)
		for {
			n, remote, err := conn.ReadFrom(buf)
			if err != nil {
				return
			}
			addr, ok := remote.(*net.UDPAddr)
			if !ok || n < 20 || n == len(buf) {
				continue
			}
			var request stun.Message
			if stun.Decode(buf[:n], &request) != nil || request.Type != stun.BindingRequest {
				continue
			}
			// A minimal Binding response consists of the header and one address attribute.
			response, err := stun.Build(&request, stun.BindingSuccess, &stun.XORMappedAddress{IP: addr.IP, Port: addr.Port})
			if err == nil {
				conn.WriteTo(response.Raw, remote)
			}
		}
	}()
	return conn, nil
}
