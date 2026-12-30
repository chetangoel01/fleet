// A stand-in computer on a tailnet of a UI test's own (a headscale on this Mac), for testTailnetTwoAccounts: it joins
// the tailnet with a key, as a device of its own under a name of its own, and answers Fleet's helper port (4791) there
// with the scratch helper on this Mac, its status under that name and with its address on this tailnet, and without
// the home network's port, so Fleet reaches it over this tailnet alone.
//
// With -relay ADDR it is instead the tailnets' relay (DERP) on this Mac, over TLS with a certificate of its own that the
// relay map tells devices not to check, so a device's first packets to another go through at once, as Tailscale's own
// relays carry them, rather than wait for a direct path.
package main

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/json"
	"flag"
	"io"
	"log"
	"math/big"
	"net"
	"net/http"
	"net/http/httputil"
	"net/url"
	"strconv"
	"time"

	"tailscale.com/derp/derpserver"
	"tailscale.com/tsnet"
	"tailscale.com/types/key"
)

func main() {
	control := flag.String("control", "", "the tailnet's control server, e.g. http://127.0.0.1:8090")
	authKey := flag.String("authkey", "", "a key that joins the tailnet")
	name := flag.String("name", "studio", "its name on the tailnet, and the name its status gives")
	dir := flag.String("dir", "", "where it keeps its state")
	helper := flag.String("helper", "http://127.0.0.1:4806", "the scratch helper it answers with")
	relayAddress := flag.String("relay", "", "be the tailnets' relay at this address instead, e.g. 127.0.0.1:8092")
	flag.Parse()
	if *relayAddress != "" {
		relay(*relayAddress)
		return
	}

	server := &tsnet.Server{Hostname: *name, Dir: *dir, ControlURL: *control, AuthKey: *authKey, Ephemeral: true,
		UserLogf: log.Printf, Logf: func(string, ...any) {}}
	defer server.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	if _, err := server.Up(ctx); err != nil {
		log.Fatal(err)
	}
	cancel()
	listener, err := server.Listen("tcp", ":4791")
	if err != nil {
		log.Fatal(err)
	}
	v4, _ := server.TailscaleIPs()
	log.Printf("%s on the tailnet at %s", *name, v4)

	target, err := url.Parse(*helper)
	if err != nil {
		log.Fatal(err)
	}
	proxy := httputil.NewSingleHostReverseProxy(target)
	proxy.ModifyResponse = func(response *http.Response) error {
		if response.Request.URL.Path != "/status" || response.StatusCode != http.StatusOK {
			return nil
		}
		body, err := io.ReadAll(response.Body)
		response.Body.Close()
		if err != nil {
			return err
		}
		var status map[string]any
		if err := json.Unmarshal(body, &status); err == nil {
			status["host"] = *name
			delete(status, "lan")
			if network, ok := status["network"].(map[string]any); ok {
				network["tailscale"] = v4.String()
				delete(network, "address")
			}
			if changed, err := json.Marshal(status); err == nil {
				body = changed
			}
		}
		response.Body = io.NopCloser(bytes.NewReader(body))
		response.ContentLength = int64(len(body))
		response.Header.Set("Content-Length", strconv.Itoa(len(body)))
		return nil
	}
	log.Fatal(http.Serve(listener, proxy))
}

// relay serves DERP at address over TLS, with a certificate made here for 127.0.0.1 and localhost.
func relay(address string) {
	private, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		log.Fatal(err)
	}
	template := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "tailnet-standin relay"},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(24 * time.Hour),
		IPAddresses: []net.IP{net.IPv4(127, 0, 0, 1)}, DNSNames: []string{"localhost"},
		KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}}
	der, err := x509.CreateCertificate(rand.Reader, template, template, &private.PublicKey, private)
	if err != nil {
		log.Fatal(err)
	}
	server := derpserver.New(key.NewNode(), func(string, ...any) {})
	defer server.Close()
	handler := derpserver.Handler(server)
	mux := http.NewServeMux()
	mux.Handle("/derp", handler)
	mux.Handle("/derp/", handler)
	mux.HandleFunc("/generate_204", derpserver.ServeNoContent)
	web := &http.Server{Addr: address, Handler: mux,
		TLSConfig:    &tls.Config{Certificates: []tls.Certificate{{Certificate: [][]byte{der}, PrivateKey: private}}, NextProtos: []string{"http/1.1"}},
		TLSNextProto: map[string]func(*http.Server, *tls.Conn, http.Handler){}} // DERP upgrades an HTTP/1.1 connection
	listener, err := net.Listen("tcp", address)
	if err != nil {
		log.Fatal(err)
	}
	log.Printf("relay at %s", address)
	log.Fatal(web.ServeTLS(listener, "", ""))
}
