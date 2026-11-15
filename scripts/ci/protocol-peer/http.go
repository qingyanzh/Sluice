package main

import (
	"bufio"
	"context"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/binary"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"os"
	"time"

	"github.com/quic-go/quic-go"
	"github.com/quic-go/quic-go/http3"
	"github.com/quic-go/quic-go/quicvarint"
	"golang.org/x/net/http2"
	"golang.zx2c4.com/wireguard/tun/netstack"
)

func testTLS(cert, key, clientCA string) (*tls.Config, error) {
	pair, err := tls.LoadX509KeyPair(cert, key)
	if err != nil {
		return nil, err
	}
	config := &tls.Config{Certificates: []tls.Certificate{pair}, MinVersion: tls.VersionTLS13, NextProtos: []string{"h2", "h3"}}
	if clientCA != "" {
		pem, err := os.ReadFile(clientCA)
		if err != nil {
			return nil, err
		}
		config.ClientCAs = x509.NewCertPool()
		if !config.ClientCAs.AppendCertsFromPEM(pem) {
			return nil, fmt.Errorf("empty client CA")
		}
		config.ClientAuth = tls.RequireAndVerifyClientCert
	}
	return config, nil
}

func h2server(listen, cert, key, mode string) error {
	listener, err := net.Listen("tcp", listen)
	if err != nil {
		return err
	}
	defer listener.Close()
	if mode != "h2-clear" {
		config, err := testTLS(cert, key, "")
		if err != nil {
			return err
		}
		listener = tls.NewListener(listener, config)
	}
	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != "CONNECT" {
			http.Error(w, "CONNECT required", 405)
			return
		}
		if r.URL.Path == "/vpn" {
			masqueH2(w, r, cert, key)
			return
		}
		host, _, err := net.SplitHostPort(r.Host)
		if err != nil || host != "127.0.0.1" {
			http.Error(w, "loopback required", 403)
			return
		}
		wire, err := net.DialTimeout("tcp", r.Host, 5*time.Second)
		if err != nil {
			http.Error(w, "dial failed", 502)
			return
		}
		defer wire.Close()
		w.WriteHeader(200)
		w.(http.Flusher).Flush()
		go func() { io.Copy(wire, r.Body); wire.(*net.TCPConn).CloseWrite() }()
		buffer := make([]byte, 16384)
		for {
			n, err := wire.Read(buffer)
			if n > 0 {
				if _, e := w.Write(buffer[:n]); e != nil {
					return
				}
				w.(http.Flusher).Flush()
			}
			if err != nil {
				return
			}
		}
	})
	server := http2.Server{}
	for {
		wire, err := listener.Accept()
		if err != nil {
			return err
		}
		go func() {
			if secure, ok := wire.(*tls.Conn); ok {
				if err := secure.Handshake(); err != nil {
					wire.Close()
					return
				}
			}
			server.ServeConn(wire, &http2.ServeConnOpts{Handler: handler})
		}()
	}
}

// RFC 9297 capsules over HTTP/2; the IP endpoint is the independent gVisor stack.
func masqueH2(w http.ResponseWriter, r *http.Request, cert, key string) {
	dev, stack, err := netstack.CreateNetTUN([]netip.Addr{netip.MustParseAddr("10.54.0.1"), netip.MustParseAddr("fd54::1")}, nil, 1280)
	if err != nil {
		http.Error(w, "stack", 500)
		return
	}
	defer dev.Close()
	go func() { <-r.Context().Done(); dev.Close() }()
	if err = origins(stack, cert, key, "10.54.0.1", "fd54::1"); err != nil {
		http.Error(w, "origins", 500)
		return
	}
	w.Header().Set("Capsule-Protocol", "?1")
	w.WriteHeader(200)
	assignment := []byte{0, 4, 10, 54, 0, 2, 32}
	assignment = append(assignment, 0, 6)
	v6 := netip.MustParseAddr("fd54::2").As16()
	assignment = append(assignment, v6[:]...)
	assignment = append(assignment, 128)
	w.Write(quicvarint.Append(quicvarint.Append(nil, 1), uint64(len(assignment))))
	w.Write(assignment)
	w.(http.Flusher).Flush()
	go func() {
		reader := bufio.NewReader(r.Body)
		for {
			kind, err := quicvarint.Read(reader)
			if err != nil {
				return
			}
			length, err := quicvarint.Read(reader)
			if err != nil || length > 65536 {
				return
			}
			data := make([]byte, int(length))
			if _, err = io.ReadFull(reader, data); err != nil {
				return
			}
			if kind == 0 && len(data) > 1 && data[0] == 0 {
				if _, err = dev.Write([][]byte{data[1:]}, 0); err != nil {
					return
				}
			}
		}
	}()
	buffers := [][]byte{make([]byte, 65536)}
	sizes := []int{0}
	for {
		n, err := dev.Read(buffers, sizes, 0)
		if err != nil {
			return
		}
		for i := 0; i < n; i++ {
			payload := append([]byte{0}, buffers[i][:sizes[i]]...)
			header := quicvarint.Append(quicvarint.Append(nil, 0), uint64(len(payload)))
			if _, err = w.Write(append(header, payload...)); err != nil {
				return
			}
			w.(http.Flusher).Flush()
		}
	}
}

func h3origin(listen, cert, key string) error {
	config, err := testTLS(cert, key, "")
	if err != nil {
		return err
	}
	server := http3.Server{Addr: listen, TLSConfig: config, Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		payload := make([]byte, 1024*1024)
		for i := range payload {
			payload[i] = byte(i)
		}
		w.Write(payload)
	})}
	return server.ListenAndServe()
}

type socksPacketConn struct {
	net.PacketConn
	relay   net.Addr
	target  *net.UDPAddr
	control net.Conn
}

func (c *socksPacketConn) WriteTo(p []byte, _ net.Addr) (int, error) {
	header := append([]byte{0, 0, 0, 1}, c.target.IP.To4()...)
	header = binary.BigEndian.AppendUint16(header, uint16(c.target.Port))
	_, err := c.PacketConn.WriteTo(append(header, p...), c.relay)
	if err != nil {
		return 0, err
	}
	return len(p), nil
}
func (c *socksPacketConn) ReadFrom(p []byte) (int, net.Addr, error) {
	data := make([]byte, len(p)+300)
	for {
		n, _, err := c.PacketConn.ReadFrom(data)
		if err != nil {
			return 0, nil, err
		}
		if n < 10 || data[0] != 0 || data[1] != 0 || data[2] != 0 {
			continue
		}
		offset := 10
		if data[3] == 4 {
			offset = 22
		} else if data[3] == 3 {
			offset = 7 + int(data[4])
		}
		if n < offset {
			continue
		}
		return copy(p, data[offset:n]), c.target, nil
	}
}
func (c *socksPacketConn) Close() error { c.control.Close(); return c.PacketConn.Close() }
func h3client(proxy, target, cert string) error {
	control, err := net.DialTimeout("tcp", proxy, 5*time.Second)
	if err != nil {
		return err
	}
	control.SetDeadline(time.Now().Add(5 * time.Second))
	control.Write([]byte{5, 1, 0})
	reply := make([]byte, 2)
	if _, err = io.ReadFull(control, reply); err != nil {
		return err
	}
	if reply[1] != 0 {
		return fmt.Errorf("SOCKS authentication refused")
	}
	control.Write([]byte{5, 3, 0, 1, 0, 0, 0, 0, 0, 0})
	header := make([]byte, 4)
	if _, err = io.ReadFull(control, header); err != nil {
		return err
	}
	if header[1] != 0 || header[3] != 1 {
		return fmt.Errorf("SOCKS association refused")
	}
	addr := make([]byte, 6)
	if _, err = io.ReadFull(control, addr); err != nil {
		return err
	}
	control.SetDeadline(time.Time{})
	relay := &net.UDPAddr{IP: net.IP(addr[:4]), Port: int(binary.BigEndian.Uint16(addr[4:]))}
	destination, err := net.ResolveUDPAddr("udp4", target)
	if err != nil {
		return err
	}
	socket, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		return err
	}
	wire := &socksPacketConn{PacketConn: socket, relay: relay, target: destination, control: control}
	defer wire.Close()
	pem, err := os.ReadFile(cert)
	if err != nil {
		return err
	}
	roots := x509.NewCertPool()
	roots.AppendCertsFromPEM(pem)
	transport := &http3.Transport{TLSClientConfig: &tls.Config{RootCAs: roots, ServerName: "test.local"}, Dial: func(ctx context.Context, _ string, tlsConfig *tls.Config, quicConfig *quic.Config) (*quic.Conn, error) {
		return quic.DialEarly(ctx, wire, destination, tlsConfig, quicConfig)
	}}
	defer transport.Close()
	client := http.Client{Transport: transport, Timeout: 30 * time.Second}
	response, err := client.Get("https://" + target + "/data")
	if err != nil {
		return err
	}
	defer response.Body.Close()
	data, err := io.ReadAll(response.Body)
	if err != nil {
		return err
	}
	expected := make([]byte, 1024*1024)
	for i := range expected {
		expected[i] = byte(i)
	}
	if response.StatusCode != 200 || sha256.Sum256(data) != sha256.Sum256(expected) {
		return fmt.Errorf("HTTP/3 content mismatch")
	}
	fmt.Println("HTTP/3 1048576-byte payload verified")
	return nil
}
