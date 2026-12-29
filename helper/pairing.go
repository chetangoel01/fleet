// Pairing: each phone gets a key of its own, in place of one key copied to every device.
//
// Someone at the machine asks for a pairing code (`fleetd --pair`, as root or an administrator). The code is good
// once, for 15 minutes. The phone sends it to POST /pair with a key it made itself, and the helper keeps that key's
// SHA-256 beside its own key, in phones.json. From then on a command carrying that key is taken, as one carrying
// the machine's own key always is. The machine's key keeps working, so Macs and phones set up before pairing go on
// as they were. `fleetd --phones` lists the paired phones and `fleetd --forget MARK` lets one go.
package main

import (
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"time"
	"unicode"
)

const (
	pairingLife  = 15 * time.Minute
	pairingTries = 5
	// Crockford's base32: no I, L, O or U, so a code read aloud or typed is not mistaken.
	codeAlphabet = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
	codeLength   = 16 // 80 bits
)

// phone is one paired phone as phones.json keeps it: never its key, only the key's SHA-256.
type phone struct {
	Name  string `json:"name"`
	Hash  string `json:"key_sha256"`
	Added string `json:"added"`
}

// pendingCode is the one pairing code waiting, as pairing.json keeps it.
type pendingCode struct {
	Hash    string `json:"code_sha256"`
	Expires string `json:"expires"`
	Tries   int    `json:"tries"`
}

var pairingLock sync.Mutex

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
	temporary := path + ".new"
	if err := os.WriteFile(temporary, append(data, '\n'), 0o600); err != nil {
		return err
	}
	return os.Rename(temporary, path)
}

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

// newPairingCode makes the one code waiting, in place of any before it, and gives it as four groups of four.
func newPairingCode() (string, error) {
	random := make([]byte, codeLength)
	if _, err := rand.Read(random); err != nil {
		return "", err
	}
	code := make([]byte, codeLength)
	for i, b := range random {
		code[i] = codeAlphabet[int(b)%len(codeAlphabet)] // 256 is a multiple of 32: no letter is likelier
	}
	pairingLock.Lock()
	defer pairingLock.Unlock()
	pending := pendingCode{Hash: hashHex(string(code)), Expires: time.Now().Add(pairingLife).UTC().Format(time.RFC3339)}
	if err := writeJSON(stateFile("pairing.json"), pending); err != nil {
		return "", err
	}
	return strings.Join([]string{string(code[0:4]), string(code[4:8]), string(code[8:12]), string(code[12:16])}, "-"), nil
}

// normalCode takes a code as a person might type it: any case, with or without dashes or spaces, and O for 0 or I
// and L for 1, as Crockford's base32 allows.
func normalCode(typed string) string {
	var b strings.Builder
	for _, r := range strings.ToUpper(typed) {
		switch {
		case r == 'O':
			b.WriteByte('0')
		case r == 'I' || r == 'L':
			b.WriteByte('1')
		case r < 128 && strings.ContainsRune(codeAlphabet, r):
			b.WriteRune(r)
		}
	}
	return b.String()
}

var errNotPaired = errors.New("no such pairing code")

// pair takes a phone's code, key and name. The code is good once: it is gone after a phone is paired with it, after
// its 15 minutes, and after five wrong codes in a row.
func pair(code, key, name string) (string, error) {
	pairingLock.Lock()
	defer pairingLock.Unlock()
	var pending pendingCode
	if readJSON(stateFile("pairing.json"), &pending) != nil || pending.Hash == "" {
		return "", errNotPaired
	}
	expires, err := time.Parse(time.RFC3339, pending.Expires)
	if err != nil || time.Now().After(expires) {
		os.Remove(stateFile("pairing.json"))
		return "", errNotPaired
	}
	if subtle.ConstantTimeCompare([]byte(hashHex(normalCode(code))), []byte(pending.Hash)) != 1 {
		pending.Tries++
		if pending.Tries >= pairingTries {
			os.Remove(stateFile("pairing.json"))
		} else {
			writeJSON(stateFile("pairing.json"), pending)
		}
		return "", errNotPaired
	}
	if len(key) < 32 || len(key) > 128 {
		return "", errors.New("a phone's key is 32 to 128 characters")
	}
	name = cleanName(name)
	hash := hashHex(key)
	phones := slices.DeleteFunc(pairedPhones(), func(p phone) bool { return p.Hash == hash })
	phones = append(phones, phone{Name: name, Hash: hash, Added: time.Now().UTC().Format(time.RFC3339)})
	if err := writeJSON(stateFile("phones.json"), phones); err != nil {
		return "", err
	}
	os.Remove(stateFile("pairing.json"))
	return hash[:8], nil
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
		name = string(runes[:64])
	}
	if name == "" {
		return "iPhone"
	}
	return name
}

// forgetPhone lets the phone with this mark go.
func forgetPhone(markGiven string) bool {
	pairingLock.Lock()
	defer pairingLock.Unlock()
	phones := pairedPhones()
	kept := slices.DeleteFunc(slices.Clone(phones), func(p phone) bool { return strings.HasPrefix(p.Hash, strings.ToLower(markGiven)) })
	if len(kept) == len(phones) || len(markGiven) < 8 {
		return false
	}
	return writeJSON(stateFile("phones.json"), kept) == nil
}

// answerPair is POST /pair: a command (POST, X-Fleet, no Origin) that carries X-Fleet-Pair, the code, X-Fleet-Key,
// the phone's new key, and X-Fleet-Name. A wrong code gets the same 404 as any other refused request.
func answerPair(r *http.Request) (int, []byte) {
	code, key, name := r.Header.Get("X-Fleet-Pair"), strings.TrimSpace(r.Header.Get("X-Fleet-Key")), r.Header.Get("X-Fleet-Name")
	markGiven, err := pair(code, key, name)
	if errors.Is(err, errNotPaired) {
		return http.StatusNotFound, []byte("{}")
	}
	if err != nil {
		body, _ := json.Marshal(map[string]string{"error": err.Error()})
		return http.StatusBadRequest, body
	}
	forgetSnapshot() // the next status lists the phone
	body, _ := json.Marshal(map[string]string{"host": hostName(), "phone": markGiven})
	return http.StatusOK, body
}

// The command-line side, run by someone at the machine.

func printPairingCode() int {
	code, err := newPairingCode()
	if err != nil {
		fmt.Fprintln(os.Stderr, "fleetd: could not make a pairing code:", err)
		return 1
	}
	fmt.Printf("Pair a phone with %s: in Fleet on the phone, add this computer and type\n\n    %s\n\nIt works once, for the next %d minutes.\n", hostName(), code, int(pairingLife.Minutes()))
	return 0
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
	fmt.Println("That phone is no longer paired.")
	return 0
}
