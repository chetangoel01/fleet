// Pairing on the home network, as a Mac's helper does it (fleetd/main.swift, "The home network"): Fleet on an iPhone
// on the same Wi‑Fi finds this machine by Bonjour (bonjour*.go), and pairs with it on port 4792, over TLS with a
// certificate of the helper's own. Each phone gets a key of its own, of which phones.json keeps only the SHA-256.
//
// The phone begins with a commitment to a number it keeps to itself, gets the helper's number, then sends its own
// with the key it made. Both sides work the same six digits out of the two numbers, the key and the certificate as
// each sees it, and the person at this machine is asked whether to let that phone in, with the digits. A device in
// between would have to show the phone another certificate, and could not choose numbers that come out the same on
// both sides: it has one chance in a million.
//
// A Mac asks in an alert on its screen. A Linux machine or Windows PC may have nobody at a screen, so it asks in a
// terminal: `fleetd --pair`, run as root or an administrator, waits for a phone and asks there. While nothing is
// waiting, a phone that begins is told what to run, and the phone keeps trying until it is.
package main

import (
	"bufio"
	"bytes"
	"cmp"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"sync"
	"time"
	"unicode"
)

// phone is one paired phone as phones.json keeps it: never its key, only the key's SHA-256. The same file as a Mac's.
type phone struct {
	Name  string `json:"name"`
	Hash  string `json:"key_sha256"`
	Added string `json:"added"`
}

func stateFile(name string) string { return filepath.Join(filepath.Dir(*keyFile), name) }

func hashHex(secret string) string {
	sum := sha256.Sum256([]byte(secret))
	return hex.EncodeToString(sum[:])
}

func readJSON(path string, into any) error {
	data, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	return json.Unmarshal(data, into)
}

// writeJSON replaces a file whole, readable by its owner only, so a reader never finds it half written.
func writeJSON(path string, value any) error {
	data, err := json.MarshalIndent(value, "", "  ")
	if err != nil {
		return err
	}
	os.MkdirAll(filepath.Dir(path), 0o700)
	temporary := path + ".new"
	if err := os.WriteFile(temporary, append(data, '\n'), 0o600); err != nil {
		return err
	}
	return os.Rename(temporary, path)
}

var phonesLock sync.Mutex

func pairedPhones() []phone {
	var phones []phone
	readJSON(stateFile("phones.json"), &phones)
	return phones
}

// phoneKeyed says whether a key is a paired phone's, comparing hashes in constant time.
func phoneKeyed(given string) bool {
	if len(given) < 32 {
		return false
	}
	hash := []byte(hashHex(given))
	found := 0
	for _, p := range pairedPhones() {
		found |= subtle.ConstantTimeCompare(hash, []byte(p.Hash))
	}
	return found == 1
}

// phoneMarks are the paired phones' marks, for the status: a phone finds its own there to know it is paired.
func phoneMarks() []string {
	marks := []string{}
	for _, p := range pairedPhones() {
		if len(p.Hash) >= 8 {
			marks = append(marks, p.Hash[:8])
		}
	}
	return marks
}

// addPhone lets a phone in, in place of any entry with the same key.
func addPhone(name, key string) bool {
	phonesLock.Lock()
	defer phonesLock.Unlock()
	hash := hashHex(key)
	phones := slices.DeleteFunc(pairedPhones(), func(p phone) bool { return p.Hash == hash })
	phones = append(phones, phone{Name: name, Hash: hash, Added: iso(time.Now())})
	return writeJSON(stateFile("phones.json"), phones) == nil
}

// forgetPhone lets the phone whose key's SHA-256 begins with this go: a mark of 8 characters, or the whole hash.
func forgetPhone(markGiven string) bool {
	markGiven = strings.ToLower(markGiven)
	if len(markGiven) < 8 {
		return false
	}
	phonesLock.Lock()
	defer phonesLock.Unlock()
	phones := pairedPhones()
	kept := slices.DeleteFunc(slices.Clone(phones), func(p phone) bool { return strings.HasPrefix(p.Hash, markGiven) })
	if len(kept) == len(phones) {
		return false
	}
	return writeJSON(stateFile("phones.json"), kept) == nil
}

// cleanName keeps a phone's name to 64 printable characters, or "iPhone".
func cleanName(name string) string {
	name = strings.Map(func(r rune) rune {
		if unicode.IsPrint(r) {
			return r
		}
		return -1
	}, strings.TrimSpace(name))
	if runes := []rune(name); len(runes) > 64 {
		name = strings.TrimSpace(string(runes[:64]))
	}
	if name == "" {
		return "iPhone"
	}
	return name
}

// pairingKey is a key a phone made for this machine: 32 to 128 characters of base64url, as Fleet makes 32 random bytes.
func pairingKey(given string) (string, bool) {
	if len(given) < 32 || len(given) > 128 {
		return "", false
	}
	for _, r := range given {
		if !(r < 128 && (unicode.IsLetter(r) || unicode.IsDigit(r) || r == '-' || r == '_')) {
			return "", false
		}
	}
	return given, true
}

// pairingDigits are the six digits both sides show, as "482 913", worked out as the phone and a Mac's helper do.
func pairingDigits(fingerprint, key string, phoneNonce, helperNonce []byte) string {
	print, _ := hex.DecodeString(fingerprint)
	keyHash := sha256.Sum256([]byte(key))
	input := slices.Concat([]byte("fleet pairing 1"), print, keyHash[:], phoneNonce, helperNonce)
	sum := sha256.Sum256(input)
	digits := fmt.Sprintf("%06d", binary.BigEndian.Uint32(sum[:4])%1_000_000)
	return digits[:3] + " " + digits[3:]
}

func randomBytes(n int) []byte {
	b := make([]byte, n)
	rand.Read(b)
	return b
}

// A pairing under way: one at a time.
type pairingState struct {
	session    string
	name       string
	commitment []byte
	nonce      []byte // the helper's
	key        string // the phone's, once sent
	digits     string
	state      string // begun, then asking, then allowed, denied or ended
	changed    time.Time
}

var (
	pairingLock sync.Mutex
	pairing     *pairingState
	// No pairing begins for a while after one ends with Don't Allow, so a device on the network cannot keep asking.
	quietUntil time.Time
	// Until when someone is at `fleetd --pair` to answer; it asks again at least every 20 s while it runs.
	listeningUntil time.Time
	// When the pairings of the last 10 minutes began, so a device on the network cannot begin them without end.
	starts []time.Time
	// The shortest time between two pairings' beginnings: a phone begins once, and tries again after 2 s.
	startGap = 2 * time.Second
)

// How long a question waits for an answer, how long a pairing is kept after it last changed, how long a phone that
// began one has to send its key, and how many pairings may begin in 10 minutes, as long as `fleetd --pair` waits.
const (
	questionLife = 2 * time.Minute
	pairingLife  = 150 * time.Second
	finishLife   = 20 * time.Second
	mostStarts   = 20
	startsSpan   = 10 * time.Minute
)

// sweepPairing ends a question nobody answered and forgets a pairing gone quiet. With pairingLock held.
func sweepPairing(now time.Time) {
	if pairing == nil {
		return
	}
	if pairing.state == "asking" && now.Sub(pairing.changed) > questionLife {
		pairing.state, pairing.changed = "ended", now
	}
	if now.Sub(pairing.changed) > pairingLife || (pairing.state == "begun" && now.Sub(pairing.changed) > finishLife) {
		pairing = nil
	}
}

// underWay says whether a pairing is between its beginning and its answer, which no other may take the place of.
// With pairingLock held.
func underWay() bool {
	return pairing != nil && (pairing.state == "begun" || pairing.state == "asking")
}

// tooSoon says why a pairing may not begin now, as a phone shows it, when one began less than 2 s ago or 20 have in
// the last 10 minutes; "" when it may, and then counts it. With pairingLock held.
func tooSoon(now time.Time) string {
	starts = slices.DeleteFunc(starts, func(t time.Time) bool { return now.Sub(t) > startsSpan })
	switch {
	case len(starts) > 0 && now.Sub(starts[len(starts)-1]) < startGap:
		return "a pairing began a moment ago; try again in a few seconds"
	case len(starts) >= mostStarts:
		return "too many pairings began in the last 10 minutes; try again later"
	}
	starts = append(starts, now)
	return ""
}

// someoneToAsk says whether a pairing can be answered now: `fleetd --pair` is waiting, or --allow-answer answers.
func someoneToAsk(now time.Time) bool { return *allowAnswer != "" || now.Before(listeningUntil) }

// finishPairing ends the question with its answer, and lets the phone in when it was yes; nil is no answer.
// With pairingLock held.
func finishPairing(session string, allowed *bool) bool {
	if pairing == nil || pairing.session != session || pairing.state != "asking" {
		return false
	}
	switch {
	case allowed == nil:
		pairing.state = "ended"
	case *allowed:
		pairing.state = "ended"
		if addPhone(pairing.name, pairing.key) {
			pairing.state = "allowed"
			forgetSnapshot()
		}
	default:
		pairing.state = "denied"
		quietUntil = time.Now().Add(15 * time.Second)
	}
	pairing.changed = time.Now()
	log.Printf("pairing with “%s”: %s", pairing.name, pairing.state)
	return true
}

// pairingCommand is what to run on this machine to answer a pairing, as a phone shows it.
func pairingCommand() string {
	if runtime.GOOS == "windows" {
		path, err := os.Executable()
		if err != nil {
			path = `C:\Program Files\Fleet\fleetd.exe`
		}
		return "& \"" + path + "\" --pair"
	}
	return "sudo fleetd --pair"
}

// answerPairing answers the pairing's requests on the home network, which need no key: "/pair/begin",
// "/pair/finish", "/pair/state" and "/pair/cancel", as commands (POST, X-Fleet, no Origin). False for any other.
func answerPairing(target string, r *http.Request) (int, any, bool) {
	header := func(name string) string { return strings.TrimSpace(r.Header.Get(name)) }
	refused := map[string]any{}
	pairingLock.Lock()
	defer pairingLock.Unlock()
	now := time.Now()
	sweepPairing(now)
	switch target {
	case "/pair/begin":
		commitment, err := hex.DecodeString(header("X-Fleet-Commit"))
		if err != nil || len(commitment) != 32 || lanFingerprint() == "" {
			return http.StatusBadRequest, map[string]any{"error": "a pairing begins with X-Fleet-Commit, 64 hexadecimal characters"}, true
		}
		// One under way is never taken over: a device on the network could otherwise end every phone's pairing.
		if underWay() || now.Before(quietUntil) {
			return http.StatusConflict, map[string]any{"error": "this machine is answering another pairing"}, true
		}
		// Nobody to ask: the phone says what to run here, and tries again until it runs.
		if !someoneToAsk(now) {
			return http.StatusLocked, map[string]any{"error": "nobody is here to answer", "run": pairingCommand(), "host": hostName()}, true
		}
		if why := tooSoon(now); why != "" {
			return http.StatusTooManyRequests, map[string]any{"error": why}, true
		}
		pairing = &pairingState{session: hex.EncodeToString(randomBytes(16)), name: cleanName(header("X-Fleet-Name")),
			commitment: commitment, nonce: randomBytes(16), state: "begun", changed: now}
		return http.StatusOK, map[string]any{"session": pairing.session, "nonce": hex.EncodeToString(pairing.nonce),
			"host": hostName(), "fingerprint": lanFingerprint()}, true
	case "/pair/finish":
		if pairing == nil || header("X-Fleet-Session") != pairing.session || pairing.state != "begun" {
			return http.StatusNotFound, refused, true
		}
		key, ok := pairingKey(header("X-Fleet-Key"))
		phoneNonce, err := hex.DecodeString(header("X-Fleet-Nonce"))
		committed := sha256.Sum256(slices.Concat(phoneNonce, []byte(key)))
		if !ok || err != nil || len(phoneNonce) != 16 || !bytes.Equal(committed[:], pairing.commitment) {
			pairing = nil
			return http.StatusBadRequest, map[string]any{"error": "the key or the number does not match the pairing's beginning"}, true
		}
		pairing.key, pairing.state, pairing.changed = key, "asking", now
		pairing.digits = pairingDigits(lanFingerprint(), key, phoneNonce, pairing.nonce)
		log.Printf("asking whether to let in “%s” (%s)", pairing.name, pairing.digits)
		if *allowAnswer != "" {
			session, allowed := pairing.session, *allowAnswer == "yes"
			go func() {
				time.Sleep(*pairDelay)
				pairingLock.Lock()
				finishPairing(session, &allowed)
				pairingLock.Unlock()
			}()
		}
		return http.StatusOK, map[string]any{"state": "asking"}, true
	case "/pair/state":
		if pairing == nil || header("X-Fleet-Session") != pairing.session {
			return http.StatusNotFound, refused, true
		}
		body := map[string]any{"state": pairing.state}
		if pairing.state == "allowed" {
			body["phone"], body["host"] = mark(pairing.key), hostName()
		}
		return http.StatusOK, body, true
	case "/pair/cancel":
		if pairing == nil || header("X-Fleet-Session") != pairing.session {
			return http.StatusNotFound, refused, true
		}
		pairing = nil
		return http.StatusOK, refused, true
	}
	return 0, nil, false
}

// The answering side, on 127.0.0.1 only, for `fleetd --pair`. It carries X-Fleet-Token, the token the helper writes
// at start into its state folder, which only root (an administrator on Windows) can read.

var answerToken = hex.EncodeToString(randomBytes(32))

func saveAnswerToken() {
	if err := writeJSON(stateFile("answer-token"), answerToken); err != nil {
		log.Printf("cannot save the token `fleetd --pair` answers with: %v", err)
	}
}

// answerFromTerminal answers "/pair/listen", which waits up to 20 s for a question and gives it (session, name and
// digits), and "/pair/answer", which gives the person's answer: X-Fleet-Session and X-Fleet-Allow, yes, no, or
// nothing for no answer. False for any other request.
func answerFromTerminal(target string, r *http.Request) (int, any, bool) {
	if target != "/pair/listen" && target != "/pair/answer" {
		return 0, nil, false
	}
	if subtle.ConstantTimeCompare([]byte(r.Header.Get("X-Fleet-Token")), []byte(answerToken)) != 1 {
		return http.StatusNotFound, map[string]any{}, true
	}
	if target == "/pair/answer" {
		pairingLock.Lock()
		defer pairingLock.Unlock()
		var allowed *bool
		switch r.Header.Get("X-Fleet-Allow") {
		case "yes", "no":
			yes := r.Header.Get("X-Fleet-Allow") == "yes"
			allowed = &yes
		}
		if !finishPairing(r.Header.Get("X-Fleet-Session"), allowed) {
			return http.StatusNotFound, map[string]any{}, true
		}
		return http.StatusOK, map[string]any{"state": pairing.state}, true
	}
	for deadline := time.Now().Add(20 * time.Second); ; time.Sleep(200 * time.Millisecond) {
		pairingLock.Lock()
		now := time.Now()
		listeningUntil = now.Add(30 * time.Second)
		sweepPairing(now)
		if pairing != nil && pairing.state == "asking" {
			question := map[string]any{"session": pairing.session, "name": pairing.name, "digits": pairing.digits}
			pairingLock.Unlock()
			return http.StatusOK, question, true
		}
		pairingLock.Unlock()
		if now.After(deadline) || r.Context().Err() != nil {
			return http.StatusNoContent, nil, true
		}
	}
}

// pairFromTerminal is `fleetd --pair`: it waits up to 10 minutes for a phone, asks whether to let it in with the
// digits both show, and leaves once one is let in. The answer is read from standard input.
func pairFromTerminal() int {
	var token string
	if err := readJSON(stateFile("answer-token"), &token); err != nil || token == "" {
		who := "as root (sudo fleetd --pair)"
		if runtime.GOOS == "windows" {
			who = "in PowerShell run as administrator"
		}
		fmt.Fprintf(os.Stderr, "fleetd: run this %s, while Fleet's helper is running.\n", who)
		return 1
	}
	client := &http.Client{Timeout: 30 * time.Second}
	// The helper on this machine: where --listen puts it, for checks, or 127.0.0.1:4790.
	helper := cmp.Or(*listenAt, "127.0.0.1:"+localPort)
	ask := func(path string, headers map[string]string) (int, map[string]string) {
		request, _ := http.NewRequest(http.MethodPost, "http://"+helper+path, nil)
		request.Header.Set("X-Fleet", "1")
		request.Header.Set("X-Fleet-Token", token)
		for name, value := range headers {
			request.Header.Set(name, value)
		}
		response, err := client.Do(request)
		if err != nil {
			return 0, nil
		}
		defer response.Body.Close()
		var body map[string]string
		json.NewDecoder(io.LimitReader(response.Body, 1<<16)).Decode(&body)
		return response.StatusCode, body
	}
	lines := make(chan string)
	go func() {
		in := bufio.NewScanner(os.Stdin)
		for in.Scan() {
			lines <- in.Text()
		}
		close(lines)
	}()
	host := hostName()
	fmt.Printf("Waiting for a phone. On your iPhone, on the same Wi‑Fi as %s, open Fleet and pick %s.\n(Control-C stops this.)\n", host, host)
	asked := ""
	for deadline := time.Now().Add(10 * time.Minute); time.Now().Before(deadline); {
		code, question := ask("/pair/listen", nil)
		if code == 0 {
			fmt.Fprintln(os.Stderr, "fleetd: Fleet's helper is not answering on this machine (is it running?)")
			return 1
		}
		if code != http.StatusOK || question["session"] == "" || question["session"] == asked {
			continue
		}
		asked = question["session"]
		fmt.Printf("\nAllow “%s”?\nIt asks to watch this machine with Fleet, and to restart it when you ask.\n"+
			"Allow it only if Fleet on that iPhone shows\n\n    %s\n\nAllow? [y/N] ", question["name"], question["digits"])
		answer := ""
		select {
		case line, open := <-lines:
			if !open {
				fmt.Println()
			}
			switch strings.ToLower(strings.TrimSpace(line)) {
			case "y", "yes":
				answer = "yes"
			default:
				answer = "no"
			}
		case <-time.After(questionLife):
			fmt.Println()
		}
		code, said := ask("/pair/answer", map[string]string{"X-Fleet-Session": asked, "X-Fleet-Allow": answer})
		switch {
		case code == http.StatusOK && said["state"] == "allowed":
			fmt.Printf("“%s” is paired with %s. To pair another phone, run this again.\n", question["name"], host)
			if restartTurnedOff() {
				fmt.Printf("Restart is off for the phones. To turn it on: %s\n", strings.Replace(pairingCommand(), "--pair", "--restart on", 1))
			} else {
				fmt.Printf("It can restart %s. To turn that off: %s\n", host, strings.Replace(pairingCommand(), "--pair", "--restart off", 1))
			}
			return 0
		case answer == "":
			fmt.Println("Nobody answered. Waiting for a phone again.")
		case code != http.StatusOK:
			fmt.Println("That phone gave up. Waiting for a phone again.")
		default:
			fmt.Println("Not allowed. Waiting for a phone again.")
		}
	}
	fmt.Println("No phone was paired in 10 minutes. Run this again when it's ready.")
	return 1
}

func printPhones() int {
	phones := pairedPhones()
	if len(phones) == 0 {
		fmt.Println("No phones are paired.")
		return 0
	}
	for _, p := range phones {
		fmt.Printf("%s  %s  paired %s\n", p.Hash[:8], p.Name, p.Added)
	}
	return 0
}

func forgetFromCommandLine(markGiven string) int {
	if !forgetPhone(markGiven) {
		fmt.Fprintln(os.Stderr, "fleetd: no paired phone has the mark", markGiven)
		return 1
	}
	forgetSnapshot()
	fmt.Println("That phone is no longer paired.")
	return 0
}
