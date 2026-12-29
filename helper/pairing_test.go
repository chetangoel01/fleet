package main

import (
	"crypto/sha256"
	"crypto/tls"
	"encoding/hex"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"
	"time"
)

// phoneSide is a phone on the home network: it pins nothing until it has seen the certificate, as Fleet on an iPhone
// learns it on the first answer, and gives what it saw.
type phoneSide struct {
	client *http.Client
	seen   string
	base   string
}

func newPhone(address string) *phoneSide {
	p := &phoneSide{base: "https://" + address}
	p.client = &http.Client{Timeout: 10 * time.Second, Transport: &http.Transport{TLSClientConfig: &tls.Config{
		InsecureSkipVerify: true,
		VerifyConnection: func(state tls.ConnectionState) error {
			sum := sha256.Sum256(state.PeerCertificates[0].Raw)
			p.seen = hex.EncodeToString(sum[:])
			return nil
		},
	}}}
	return p
}

func (p *phoneSide) ask(method, path string, headers map[string]string) (int, map[string]any) {
	request, _ := http.NewRequest(method, p.base+path, nil)
	if method == http.MethodPost {
		request.Header.Set("X-Fleet", "1")
	}
	for name, value := range headers {
		request.Header.Set(name, value)
	}
	response, err := p.client.Do(request)
	if err != nil {
		return 0, nil
	}
	defer response.Body.Close()
	var body map[string]any
	data, _ := io.ReadAll(response.Body)
	json.Unmarshal(data, &body)
	return response.StatusCode, body
}

// startLanScratch answers the home network on a loopback port, with a key file and certificate of its own, as
// check-pair.sh does for a Mac's helper.
func startLanScratch(t *testing.T) (address, local string) {
	t.Helper()
	local, _, _ = startScratch(t) // the key file's folder is the state folder, and 127.0.0.1 answers `fleetd --pair`
	if err := loadIdentity(); err != nil {
		t.Fatal(err)
	}
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	config := &tls.Config{MinVersion: tls.VersionTLS12, Certificates: []tls.Certificate{*identity}}
	go serve(tls.NewListener(nearbyOnly{listener}, config), lanServer{inner: &server{}})
	// Pairings may begin one after another here, but for the check of that limit itself.
	startGap = 0
	t.Cleanup(func() {
		listener.Close()
		*allowAnswer = ""
		pairingLock.Lock()
		pairing, quietUntil, listeningUntil, starts, startGap = nil, time.Time{}, time.Time{}, nil, 2*time.Second
		pairingLock.Unlock()
	})
	return listener.Addr().String(), local
}

// pair goes through a pairing as the phone does, and gives the digits it would show and the key it made.
func (p *phoneSide) pair(t *testing.T, name string) (code int, digits, key, session string) {
	t.Helper()
	key = strings.Repeat("Kz_9", 11)
	nonce := randomBytes(16)
	commit := sha256.Sum256(slices.Concat(nonce, []byte(key)))
	code, begun := p.ask(http.MethodPost, "/pair/begin", map[string]string{"X-Fleet-Name": name, "X-Fleet-Commit": hex.EncodeToString(commit[:])})
	if code != http.StatusOK {
		return code, "", key, ""
	}
	if begun["fingerprint"] != p.seen {
		t.Fatalf("the helper names a certificate other than the one it showed: %v, saw %s", begun["fingerprint"], p.seen)
	}
	theirs, _ := hex.DecodeString(begun["nonce"].(string))
	session = begun["session"].(string)
	code, _ = p.ask(http.MethodPost, "/pair/finish", map[string]string{"X-Fleet-Session": session, "X-Fleet-Key": key, "X-Fleet-Nonce": hex.EncodeToString(nonce)})
	return code, pairingDigits(p.seen, key, nonce, theirs), key, session
}

func (p *phoneSide) waitFor(t *testing.T, session, state string) map[string]any {
	t.Helper()
	for range 50 {
		code, body := p.ask(http.MethodPost, "/pair/state", map[string]string{"X-Fleet-Session": session})
		if code == http.StatusOK && body["state"] == state {
			return body
		}
		time.Sleep(50 * time.Millisecond)
	}
	t.Fatalf("the pairing never became %s", state)
	return nil
}

func TestPairingOnTheHomeNetwork(t *testing.T) {
	address, _ := startLanScratch(t)
	p := newPhone(address)

	if code, body := p.ask(http.MethodGet, "/status", nil); code != http.StatusForbidden || body["error"] != "not paired" {
		t.Fatalf("the status without a key: %d %v", code, body)
	}
	// Nobody to ask: the phone is told what to run here.
	if code, _, _, _ := p.pair(t, "Phone"); code != http.StatusLocked {
		t.Fatalf("a pairing with nobody to answer: %d", code)
	}
	*allowAnswer, *pairDelay = "yes", 300*time.Millisecond

	// A key that is not the one committed to ends the pairing.
	commit := sha256.Sum256([]byte("something else"))
	_, begun := p.ask(http.MethodPost, "/pair/begin", map[string]string{"X-Fleet-Commit": hex.EncodeToString(commit[:])})
	session, _ := begun["session"].(string)
	if code, _ := p.ask(http.MethodPost, "/pair/finish", map[string]string{"X-Fleet-Session": session, "X-Fleet-Key": strings.Repeat("a", 43), "X-Fleet-Nonce": strings.Repeat("00", 16)}); code != http.StatusBadRequest {
		t.Fatalf("a key that was not committed to: %d", code)
	}
	if code, _ := p.ask(http.MethodPost, "/pair/state", map[string]string{"X-Fleet-Session": session}); code != http.StatusNotFound {
		t.Fatalf("the pairing goes on after a wrong key: %d", code)
	}

	code, digits, key, session := p.pair(t, "Sam\t’s iPhone")
	if code != http.StatusOK {
		t.Fatalf("finish: %d", code)
	}
	pairingLock.Lock()
	asked := pairing.digits
	pairingLock.Unlock()
	if asked != digits || len(digits) != 7 || digits[3] != ' ' {
		t.Fatalf("the helper asks with %q, the phone shows %q", asked, digits)
	}
	allowed := p.waitFor(t, session, "allowed")
	if allowed["phone"] != mark(key) || allowed["host"] != hostName() {
		t.Fatalf("allowed: %v", allowed)
	}
	phones := pairedPhones()
	if len(phones) != 1 || phones[0].Name != "Sam’s iPhone" || phones[0].Hash != hashHex(key) {
		t.Fatalf("phones.json: %+v", phones)
	}
	data, _ := os.ReadFile(stateFile("phones.json"))
	if strings.Contains(string(data), key) {
		t.Fatal("phones.json holds the key itself")
	}
	if info, _ := os.Stat(stateFile("phones.json")); runtime.GOOS != "windows" && info.Mode().Perm() != 0o600 {
		t.Fatalf("phones.json is %v", info.Mode().Perm())
	}

	// The phone's key now reads the status, which names its mark and the certificate.
	code, status := p.ask(http.MethodGet, "/status", map[string]string{"X-Fleet-Key": key})
	lan, _ := status["lan"].(map[string]any)
	if code != http.StatusOK || !slices.Contains(toStrings(status["phones"]), mark(key)) || lan["fingerprint"] != p.seen {
		t.Fatalf("the status with the phone's key: %d phones %v lan %v", code, status["phones"], lan)
	}
	if code, _ := p.ask(http.MethodGet, "/status", map[string]string{"X-Fleet-Key": strings.Repeat("b", 43)}); code != http.StatusForbidden {
		t.Fatalf("the status with a key never let in: %d", code)
	}

	// A phone that deletes this machine has it let the phone go.
	if code, _ := p.ask(http.MethodPost, "/pair/forget", map[string]string{"X-Fleet-Key": key}); code != http.StatusOK || len(pairedPhones()) != 0 {
		t.Fatalf("forget: %d, %d phones", code, len(pairedPhones()))
	}
	if code, _ := p.ask(http.MethodGet, "/status", map[string]string{"X-Fleet-Key": key}); code != http.StatusForbidden {
		t.Fatalf("the status with a forgotten key: %d", code)
	}

	// Don't Allow, then quiet for a while.
	*allowAnswer = "no"
	_, _, _, session = p.pair(t, "Phone")
	p.waitFor(t, session, "denied")
	if code, _, _, _ := p.pair(t, "Phone"); code != http.StatusConflict {
		t.Fatalf("a pairing just after Don't Allow: %d", code)
	}
}

// TestPairingStartsAreLimited: a pairing under way is never taken over, one begins at most every 2 s, at most 20 in 10
// minutes, and a phone that begins and never sends its key holds the machine 20 s at most.
func TestPairingStartsAreLimited(t *testing.T) {
	address, _ := startLanScratch(t)
	p := newPhone(address)
	*allowAnswer = "yes"
	begin := func() int {
		commit := sha256.Sum256([]byte("a number and a key"))
		code, _ := p.ask(http.MethodPost, "/pair/begin", map[string]string{"X-Fleet-Commit": hex.EncodeToString(commit[:])})
		return code
	}
	if code := begin(); code != http.StatusOK {
		t.Fatalf("the first pairing: %d", code)
	}
	if code := begin(); code != http.StatusConflict {
		t.Fatalf("a second while the first is under way: %d", code)
	}
	// The first phone never sends its key: 20 s later another may begin.
	pairingLock.Lock()
	pairing.changed = time.Now().Add(-finishLife - time.Second)
	pairingLock.Unlock()
	if code := begin(); code != http.StatusOK {
		t.Fatalf("after a pairing whose phone went quiet: %d", code)
	}

	pairingLock.Lock()
	pairing, starts, startGap = nil, nil, 2*time.Second
	pairingLock.Unlock()
	begin()
	pairingLock.Lock()
	pairing = nil
	pairingLock.Unlock()
	if code := begin(); code != http.StatusTooManyRequests {
		t.Fatalf("a pairing begun within 2 s of the last: %d", code)
	}

	pairingLock.Lock()
	pairing, startGap, starts = nil, 0, nil
	for range mostStarts {
		starts = append(starts, time.Now().Add(-time.Minute))
	}
	pairingLock.Unlock()
	if code := begin(); code != http.StatusTooManyRequests {
		t.Fatalf("a 21st pairing in 10 minutes: %d", code)
	}
	pairingLock.Lock()
	starts[0] = time.Now().Add(-startsSpan - time.Second)
	pairingLock.Unlock()
	if code := begin(); code != http.StatusOK {
		t.Fatalf("once one of the 20 is over 10 minutes old: %d", code)
	}
}

func TestPairingAnsweredInTheTerminal(t *testing.T) {
	address, local := startLanScratch(t)
	p := newPhone(address)
	var token string
	saveAnswerToken()
	readJSON(stateFile("answer-token"), &token)
	if info, _ := os.Stat(stateFile("answer-token")); runtime.GOOS != "windows" && info.Mode().Perm() != 0o600 {
		t.Fatalf("the token is %v", info.Mode().Perm())
	}
	terminal := func(path string, headers map[string]string) (int, map[string]any) {
		headers["X-Fleet"] = "1"
		code, data := ask(t, http.MethodPost, local, path, "127.0.0.1", headers)
		var body map[string]any
		json.Unmarshal(data, &body)
		return code, body
	}
	if code, _ := terminal("/pair/listen", map[string]string{"X-Fleet-Token": "wrong"}); code != http.StatusNotFound {
		t.Fatalf("listening with a wrong token: %d", code)
	}
	questions := make(chan map[string]any)
	go func() {
		_, body := terminal("/pair/listen", map[string]string{"X-Fleet-Token": token})
		questions <- body
	}()
	time.Sleep(200 * time.Millisecond)
	code, digits, key, session := p.pair(t, "Phone")
	if code != http.StatusOK {
		t.Fatalf("a pairing while someone listens: %d", code)
	}
	question := <-questions
	if question["digits"] != digits || question["name"] != "Phone" || question["session"] != session {
		t.Fatalf("the terminal is asked %v, the phone shows %s", question, digits)
	}
	if code, body := terminal("/pair/answer", map[string]string{"X-Fleet-Token": token, "X-Fleet-Session": session, "X-Fleet-Allow": "yes"}); code != http.StatusOK || body["state"] != "allowed" {
		t.Fatalf("answering yes: %d %v", code, body)
	}
	p.waitFor(t, session, "allowed")
	if !phoneKeyed(key) {
		t.Fatal("the phone answered yes to is not let in")
	}
}

// toStrings reads a JSON list of strings.
func toStrings(value any) []string {
	var out []string
	list, _ := value.([]any)
	for _, each := range list {
		if text, ok := each.(string); ok {
			out = append(out, text)
		}
	}
	return out
}

func TestNearby(t *testing.T) {
	cases := map[string]bool{
		"192.168.1.20:5000": true, "10.0.0.2:1": true, "172.20.1.1:1": true, "100.101.102.103:1": true, "127.0.0.1:1": true,
		"[fe80::1%en0]:1": true, "[fd7a:115c:a1e0::1]:1": true, "[::1]:1": true,
		"8.8.8.8:1": false, "100.128.0.1:1": false, "172.32.0.1:1": false, "[2001:db8::1]:1": false, "51.75.1.2:443": false,
	}
	for address, want := range cases {
		host, port, _ := net.SplitHostPort(address)
		got := nearby(&net.TCPAddr{IP: net.ParseIP(strings.Split(host, "%")[0]), Port: atoi(port)})
		if got != want {
			t.Errorf("nearby(%s) = %v", address, got)
		}
	}
}

func atoi(text string) int {
	n := 0
	for _, r := range text {
		n = n*10 + int(r-'0')
	}
	return n
}

func TestIdentityIsKept(t *testing.T) {
	*keyFile = filepath.Join(t.TempDir(), "key")
	if err := loadIdentity(); err != nil {
		t.Fatal(err)
	}
	first := lanFingerprint()
	if err := loadIdentity(); err != nil || lanFingerprint() != first || len(first) != 64 {
		t.Fatalf("the certificate changed: %s, then %s (%v)", first, lanFingerprint(), err)
	}
	if info, _ := os.Stat(stateFile("identity.pem")); runtime.GOOS != "windows" && info.Mode().Perm() != 0o600 {
		t.Fatalf("identity.pem is %v", info.Mode().Perm())
	}
}

// The six digits for a known pairing, as Fleet on an iPhone and a Mac's helper work them out (the same steps in
// iOS/Nearby.swift's and fleetd's pairingDigits).
func TestPairingDigits(t *testing.T) {
	print := strings.Repeat("ab", 32)
	got := pairingDigits(print, "key", make([]byte, 16), []byte(strings.Repeat("\x01", 16)))
	if got != pairingDigitsVector {
		t.Fatalf("pairingDigits = %q, want %q", got, pairingDigitsVector)
	}
}

// Worked out apart from this code, in Python, from the same steps.
const pairingDigitsVector = "558 737"
