package main

import (
	"encoding/json"
	"os"
	"runtime"
	"strings"
	"testing"
	"time"
)

func TestPairing(t *testing.T) {
	address, _, _ := startScratch(t)
	host := "127.0.0.1:4790"
	phoneKey := strings.Repeat("cd34", 16)
	start := map[string]string{"X-Fleet": "1", "X-Fleet-Key": phoneKey}
	if code, _ := ask(t, "POST", address, "/containers/web/start", host, start); code != 404 {
		t.Fatalf("an unpaired phone's key was taken: %d", code)
	}
	if code, _ := ask(t, "POST", address, "/pair", host, map[string]string{"X-Fleet": "1", "X-Fleet-Pair": "0000-0000-0000-0000", "X-Fleet-Key": phoneKey}); code != 404 {
		t.Errorf("a code with none waiting got %d", code)
	}
	code, err := newPairingCode()
	if err != nil {
		t.Fatal(err)
	}
	if len(code) != 19 || strings.Count(code, "-") != 3 {
		t.Fatalf("code %q is not four groups of four", code)
	}
	typed := strings.ToLower(strings.ReplaceAll(code, "-", " ")) // as a person might type it
	pairWith := func(c string, extra map[string]string) (int, []byte) {
		headers := map[string]string{"X-Fleet": "1", "X-Fleet-Pair": c, "X-Fleet-Key": phoneKey, "X-Fleet-Name": "Dana's iPhone"}
		for k, v := range extra {
			headers[k] = v
		}
		return ask(t, "POST", address, "/pair", host, headers)
	}
	if got, _ := pairWith(typed, map[string]string{"Origin": "https://evil.example"}); got != 404 {
		t.Errorf("a page could pair: %d", got)
	}
	if got, _ := pairWith("AAAA-AAAA-AAAA-AAAA", nil); got != 404 {
		t.Errorf("a wrong code got %d", got)
	}
	got, body := pairWith(typed, nil)
	if got != 200 {
		t.Fatalf("the right code got %d: %s", got, body)
	}
	var answer map[string]string
	json.Unmarshal(body, &answer)
	if answer["phone"] != mark(phoneKey) {
		t.Errorf("answer %s, want the phone's mark %s", body, mark(phoneKey))
	}
	if again, _ := pairWith(typed, nil); again != 404 {
		t.Errorf("a code was good twice: %d", again)
	}
	if got, _ := ask(t, "POST", address, "/containers/web/start", host, start); got != 200 {
		t.Errorf("the paired phone's key was refused: %d", got)
	}
	data, _ := os.ReadFile(stateFile("phones.json"))
	if strings.Contains(string(data), phoneKey) || !strings.Contains(string(data), "Dana's iPhone") {
		t.Errorf("phones.json should hold the name and the key's hash, not the key: %s", data)
	}
	if info, err := os.Stat(stateFile("phones.json")); err == nil && info.Mode().Perm()&0o077 != 0 && runtime.GOOS != "windows" {
		t.Errorf("phones.json is open to others: %v", info.Mode())
	}
	_, status := ask(t, "GET", address, "/status", host, nil)
	var read struct{ Phones []string }
	json.Unmarshal(status, &read)
	if len(read.Phones) != 1 || read.Phones[0] != mark(phoneKey) {
		t.Errorf("status phones %v, want [%s]", read.Phones, mark(phoneKey))
	}
	if !forgetPhone(mark(phoneKey)) {
		t.Fatal("could not forget the phone")
	}
	if got, _ := ask(t, "POST", address, "/containers/web/start", host, start); got != 404 {
		t.Errorf("a forgotten phone's key was taken: %d", got)
	}
}

func TestPairingCodeRunsOut(t *testing.T) {
	address, _, _ := startScratch(t)
	host := "127.0.0.1:4790"
	key := strings.Repeat("ef56", 16)
	try := func(c string) int {
		got, _ := ask(t, "POST", address, "/pair", host, map[string]string{"X-Fleet": "1", "X-Fleet-Pair": c, "X-Fleet-Key": key})
		return got
	}
	code, _ := newPairingCode()
	for i := 0; i < pairingTries; i++ {
		try("AAAA-AAAA-AAAA-AAAA")
	}
	if got := try(code); got != 404 {
		t.Errorf("the code still worked after %d wrong ones: %d", pairingTries, got)
	}
	code, _ = newPairingCode()
	writeJSON(stateFile("pairing.json"), pendingCode{Hash: hashHex(normalCode(code)), Expires: time.Now().Add(-time.Minute).UTC().Format(time.RFC3339)})
	if got := try(code); got != 404 {
		t.Errorf("an expired code worked: %d", got)
	}
	code, _ = newPairingCode()
	if got := try(code); got != 200 {
		t.Errorf("a fresh code got %d", got)
	}
}

func TestNormalCode(t *testing.T) {
	for typed, want := range map[string]string{"abcd-efgh-jkmn-pq01": "ABCDEFGHJKMNPQ01", " o0il ": "0011", "u!": ""} {
		if got := normalCode(typed); got != want {
			t.Errorf("normalCode(%q) = %q, want %q", typed, got, want)
		}
	}
	if got := cleanName("  \x00Dana's iPhone\n"); got != "Dana's iPhone" {
		t.Errorf("cleanName gave %q", got)
	}
	if got := cleanName(""); got != "iPhone" {
		t.Errorf("an empty name gave %q", got)
	}
}
