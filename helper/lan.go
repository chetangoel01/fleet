// The home network: port 4792, over TLS with a certificate of the helper's own, where Fleet on an iPhone on the same
// Wi‑Fi pairs (pairing.go) and then asks with the key it made. Only addresses a home network or a tailnet uses get an
// answer, as on a Mac (fleetd/main.swift's `nearby`): a VPS has a public address, and nothing is answered there.
package main

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"flag"
	"fmt"
	"log"
	"math/big"
	"net"
	"net/http"
	"os"
	"strings"
	"sync"
	"time"
)

var (
	lanPort     = flag.Int("lan-port", 4792, "the home network's port, over TLS, where phones pair (0: none)")
	lanAddress  = flag.String("lan-address", "", "answer the home network on this address alone, for checks (default: every address, nearby ones only)")
	noBonjour   = flag.Bool("no-bonjour", false, "do not tell the home network where to find this machine")
	allowAnswer = flag.String("allow-answer", "", "answer every pairing yes or no in place of a person, for checks")
	pairDelay   = flag.Duration("pair-delay", time.Second, "how long --allow-answer takes to answer")
)

// The certificate, made once and kept in the state folder, readable by root alone, and its fingerprint: the SHA-256 of
// the certificate, which a phone pins when it pairs.
var (
	identityLock sync.Mutex
	identity     *tls.Certificate
	fingerprint  string
)

func lanFingerprint() string {
	identityLock.Lock()
	defer identityLock.Unlock()
	return fingerprint
}

// loadIdentity reads the certificate, or makes one: ECDSA P-256, self-signed, named "Fleet helper", good for 20 years.
func loadIdentity() error {
	path := stateFile("identity.pem")
	data, err := os.ReadFile(path)
	if err != nil {
		key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
		if err != nil {
			return err
		}
		serial, _ := rand.Int(rand.Reader, new(big.Int).Lsh(big.NewInt(1), 63))
		now := time.Now()
		template := &x509.Certificate{
			SerialNumber: serial, Subject: pkix.Name{CommonName: "Fleet helper"},
			NotBefore: now.Add(-time.Hour), NotAfter: now.AddDate(20, 0, 0),
			KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
			BasicConstraintsValid: true,
		}
		der, err := x509.CreateCertificate(rand.Reader, template, template, &key.PublicKey, key)
		if err != nil {
			return err
		}
		keyDER, err := x509.MarshalECPrivateKey(key)
		if err != nil {
			return err
		}
		data = append(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}), pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: keyDER})...)
		os.MkdirAll(stateFile(""), 0o700)
		if err := os.WriteFile(path+".new", data, 0o600); err != nil {
			return err
		}
		if err := os.Rename(path+".new", path); err != nil {
			return err
		}
	}
	made, err := tls.X509KeyPair(data, data)
	if err != nil {
		return fmt.Errorf("%s: %w", path, err)
	}
	sum := sha256.Sum256(made.Certificate[0])
	identityLock.Lock()
	identity, fingerprint = &made, hex.EncodeToString(sum[:])
	identityLock.Unlock()
	return nil
}

// nearby says whether an address is one a home network or a tailnet uses: private (10/8, 172.16/12, 192.168/16, and
// fc00::/7), link-local, the tailnet's 100.64/10, or this machine itself.
func nearby(address net.Addr) bool {
	host := address.String()
	if h, _, err := net.SplitHostPort(host); err == nil {
		host = h
	}
	if zone := strings.IndexByte(host, '%'); zone >= 0 {
		host = host[:zone]
	}
	ip := net.ParseIP(host)
	if ip == nil {
		return false
	}
	if four := ip.To4(); four != nil && four[0] == 100 && four[1]&0xc0 == 64 {
		return true
	}
	return ip.IsLoopback() || ip.IsPrivate() || ip.IsLinkLocalUnicast()
}

// nearbyOnly closes, unanswered, a connection from any address that is not nearby.
type nearbyOnly struct{ net.Listener }

func (n nearbyOnly) Accept() (net.Conn, error) {
	for {
		conn, err := n.Listener.Accept()
		if err != nil || nearby(conn.RemoteAddr()) {
			return conn, err
		}
		conn.Close()
	}
}

// lanServer answers the home network: the pairing with no key; the status, the commands and "/pair/forget" with the
// key of a phone let in (or this machine's own). Every Host is taken: the connection is TLS with the helper's own
// certificate, which no web page's request is made over, and everything but pairing needs a key.
type lanServer struct{ inner *server }

func (l lanServer) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	answerJSON := func(code int, body any) {
		data, _ := json.Marshal(body)
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("Content-Length", fmt.Sprint(len(data)))
		w.WriteHeader(code)
		w.Write(data)
	}
	if target, isCommand := commandTarget(r); isCommand {
		if code, body, ok := answerPairing(target, r); ok {
			answerJSON(code, body)
			return
		}
		if target == "/pair/forget" {
			// A phone that deletes this machine has it let the phone go.
			if key := strings.TrimSpace(r.Header.Get("X-Fleet-Key")); phoneKeyed(key) && forgetPhone(hashHex(key)) {
				forgetSnapshot()
				answerJSON(http.StatusOK, map[string]any{})
				return
			}
			answerJSON(http.StatusNotFound, map[string]any{})
			return
		}
	}
	if !keyed(r) {
		if r.Method == http.MethodGet && r.URL.Path == "/status" {
			answerJSON(http.StatusForbidden, map[string]any{"error": "not paired"})
			return
		}
		answerJSON(http.StatusNotFound, map[string]any{})
		return
	}
	l.inner.answer(w, r, true)
}

// startLan answers on the home network once the certificate is ready, and tells the network where to find this
// machine. Tried again a minute later when the port is taken or the certificate cannot be made.
func startLan(handler *server) {
	if *lanPort == 0 {
		return
	}
	for {
		err := loadIdentity()
		var listener net.Listener
		if err == nil {
			address := net.JoinHostPort(*lanAddress, fmt.Sprint(*lanPort))
			listener, err = net.Listen("tcp", address)
		}
		if err != nil {
			log.Printf("cannot answer on the home network: %v", err)
			time.Sleep(time.Minute)
			continue
		}
		log.Printf("%s answering phones on the home network on port %d", version, *lanPort)
		if !*noBonjour {
			go advertise(*lanPort, lanFingerprint())
		}
		config := &tls.Config{MinVersion: tls.VersionTLS12, Certificates: []tls.Certificate{*identity}}
		serve(tls.NewListener(nearbyOnly{listener}, config), lanServer{inner: handler})
		listener.Close()
		time.Sleep(time.Minute)
	}
}

// lanStatus is what the status says of the home network: the port, and the certificate's fingerprint, by which a phone
// added over Tailscale knows this machine when it later finds it on the Wi‑Fi.
func lanStatus() map[string]any {
	print := lanFingerprint()
	if print == "" {
		return nil
	}
	return map[string]any{"port": *lanPort, "fingerprint": print}
}
