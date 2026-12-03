// Independent reference peers built from quic-go/connect-ip-go and wireguard-go.
// Both use gVisor's userspace network stack. They create no host interface,
// route, DNS setting, firewall rule or externally exposed proxy listener.
package main

import (
	"crypto/sha256"
	"crypto/tls"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/netip"
	"os"

	connectip "github.com/quic-go/connect-ip-go"
	"github.com/quic-go/quic-go"
	"github.com/quic-go/quic-go/http3"
	"github.com/yosida95/uritemplate/v3"
	"golang.zx2c4.com/wireguard/device"
	"golang.zx2c4.com/wireguard/tun"
	"golang.zx2c4.com/wireguard/tun/netstack"
)

func origins(stack *netstack.Net, cert, key, ipv4, ipv6 string) error {
	if err := originFamily(stack, cert, key, net.ParseIP(ipv4)); err != nil {
		return err
	}
	return originFamily(stack, cert, key, net.ParseIP(ipv6))
}
func originFamily(stack *netstack.Net, cert, key string, address net.IP) error {
	tcpListener, err := stack.ListenTCP(&net.TCPAddr{IP: address, Port: 8443})
	if err != nil {
		return err
	}
	pair, err := tls.LoadX509KeyPair(cert, key)
	if err != nil {
		return err
	}
	listener := tls.NewListener(tcpListener, &tls.Config{Certificates: []tls.Certificate{pair}, MinVersion: tls.VersionTLS13})
	payload := make([]byte, 1024*1024)
	for i := range payload {
		payload[i] = byte(i)
	}
	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Connection", "close")
		if r.Method == "POST" {
			h := sha256.New()
			if _, err := io.Copy(h, r.Body); err != nil {
				http.Error(w, err.Error(), 500)
				return
			}
			fmt.Fprintf(w, "%x", h.Sum(nil))
			return
		}
		if r.URL.Path == "/data" {
			w.Write(payload)
		} else {
			io.WriteString(w, "protocol interop ok")
		}
	})
	go func() {
		if err := http.Serve(listener, handler); err != nil {
			log.Print(err)
		}
	}()
	udp, err := stack.ListenUDP(&net.UDPAddr{IP: address, Port: 9053})
	if err != nil {
		return err
	}
	go func() {
		defer udp.Close()
		buffer := make([]byte, 65535)
		for {
			n, peer, err := udp.ReadFrom(buffer)
			if err != nil {
				return
			}
			if _, err := udp.WriteTo(buffer[:n], peer); err != nil {
				log.Printf("UDP echo write %d bytes to %s: %v", n, peer, err)
				return
			}
		}
	}()
	return nil
}

func wireguard(listen, private, public, cert, key string) error {
	tuntap, stack, err := netstack.CreateNetTUN([]netip.Addr{netip.MustParseAddr("10.53.0.1"), netip.MustParseAddr("fd53::1")}, nil, 1420)
	if err != nil {
		return err
	}
	dev := device.NewDevice(tuntap, &loopbackBind{}, device.NewLogger(device.LogLevelError, "wireguard-go "))
	defer dev.Close()
	if err := dev.IpcSet(fmt.Sprintf("private_key=%s\nlisten_port=%s\npublic_key=%s\nallowed_ip=10.53.0.2/32\nallowed_ip=fd53::2/128\n", private, listen, public)); err != nil {
		return err
	}
	if err := dev.Up(); err != nil {
		return err
	}
	if err := origins(stack, cert, key, "10.53.0.1", "fd53::1"); err != nil {
		return err
	}
	fmt.Println("wireguard-go ready")
	select {}
}

func bridge(connection *connectip.Conn, dev tun.Device) {
	defer connection.Close()
	defer dev.Close()
	go func() {
		buffers := [][]byte{make([]byte, 65535)}
		sizes := []int{0}
		for {
			n, err := dev.Read(buffers, sizes, 0)
			if err != nil {
				return
			}
			for i := 0; i < n; i++ {
				if icmp, err := connection.WritePacket(buffers[i][:sizes[i]]); err != nil {
					return
				} else if len(icmp) > 0 {
					log.Printf("CONNECT-IP packet too large: IP=%d ICMP=%d", sizes[i], len(icmp))
					dev.Write([][]byte{icmp}, 0)
				}
			}
		}
	}()
	buffer := make([]byte, 65535)
	for {
		n, err := connection.ReadPacket(buffer)
		if err != nil {
			return
		}
		if _, err = dev.Write([][]byte{buffer[:n]}, 0); err != nil {
			return
		}
	}
}

func masque(listen, cert, key, clientCA string) error {
	tlsConfig, err := testTLS(cert, key, clientCA)
	if err != nil {
		return err
	}
	proxy := connectip.Proxy{}
	mux := http.NewServeMux()
	mux.HandleFunc("/vpn", func(w http.ResponseWriter, r *http.Request) {
		request, err := connectip.ParseProxyRequest(r, uritemplate.MustNew("https://"+r.Host+"/vpn"))
		if err != nil {
			http.Error(w, err.Error(), 400)
			return
		}
		connection, err := proxy.Proxy(w, request)
		if err != nil {
			log.Print(err)
			return
		}
		dev, stack, err := netstack.CreateNetTUN([]netip.Addr{netip.MustParseAddr("10.54.0.1"), netip.MustParseAddr("fd54::1")}, nil, 1280)
		if err != nil {
			connection.Close()
			log.Print(err)
			return
		}
		if err = origins(stack, cert, key, "10.54.0.1", "fd54::1"); err != nil {
			connection.Close()
			dev.Close()
			log.Print(err)
			return
		}
		if err = connection.AssignAddresses([]netip.Prefix{netip.MustParsePrefix("10.54.0.2/32"), netip.MustParsePrefix("fd54::2/128")}); err != nil {
			connection.Close()
			dev.Close()
			log.Print(err)
			return
		}
		if err = connection.AdvertiseRoute([]connectip.IPRoute{{StartIP: netip.MustParseAddr("10.54.0.1"), EndIP: netip.MustParseAddr("10.54.0.1"), IPProtocol: 0}, {StartIP: netip.MustParseAddr("fd54::1"), EndIP: netip.MustParseAddr("fd54::1"), IPProtocol: 0}}); err != nil {
			connection.Close()
			dev.Close()
			log.Print(err)
			return
		}
		bridge(connection, dev)
	})
	// CONNECT-IP needs room for a 1280-byte IP packet and HTTP/3/QUIC overhead.
	// Match connect-ip-go's own Transport default; quic-go's generic 1200-byte
	// initial packet can otherwise drop the first TLS flight inside the tunnel.
	server := http3.Server{Addr: listen, Handler: mux, EnableDatagrams: true, TLSConfig: tlsConfig,
		QUICConfig: &quic.Config{EnableDatagrams: true, InitialPacketSize: 1350}}
	fmt.Println("connect-ip-go ready")
	return server.ListenAndServe()
}

func main() {
	mode := flag.String("mode", "", "wireguard or masque")
	listen := flag.String("listen", "", "loopback UDP endpoint (port only for WireGuard)")
	private := flag.String("private-key", "", "test WireGuard private key in hex")
	public := flag.String("peer-key", "", "test WireGuard peer public key in hex")
	cert := flag.String("cert", "", "test certificate")
	key := flag.String("key", "", "test TLS private key")
	clientCA := flag.String("client-ca", "", "optional test client CA")
	proxy := flag.String("socks", "", "loopback SOCKS proxy")
	target := flag.String("target", "", "loopback HTTP/3 origin")
	flag.Parse()
	if *mode != "wireguard" && *mode != "h3-client" {
		host, _, err := net.SplitHostPort(*listen)
		if err != nil || host != "127.0.0.1" {
			log.Fatal("reference listeners must bind to loopback")
		}
	}
	var err error
	switch *mode {
	case "wireguard":
		err = wireguard(*listen, *private, *public, *cert, *key)
	case "masque":
		host, _, e := net.SplitHostPort(*listen)
		if e != nil || host != "127.0.0.1" {
			log.Fatal("MASQUE reference must bind to loopback")
		}
		err = masque(*listen, *cert, *key, *clientCA)
	case "h2", "h2-clear":
		err = h2server(*listen, *cert, *key, *mode)
	case "h3-origin":
		err = h3origin(*listen, *cert, *key)
	case "h3-client":
		err = h3client(*proxy, *target, *cert)
	default:
		fmt.Fprintln(os.Stderr, "choose -mode wireguard or masque")
		os.Exit(2)
	}
	if err != nil {
		log.Fatal(err)
	}
}
