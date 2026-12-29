package main

import (
	"encoding/json"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"
	"time"
)

// startScratch answers on a loopback port with a key of its own, a stand-in restart tool and a stand-in engine, as
// check-commands.sh does for a Mac's helper, and gives the address and the key.
func startScratch(t *testing.T) (string, string, string) {
	t.Helper()
	dir := t.TempDir()
	key := strings.Repeat("ab12", 16)
	if err := os.WriteFile(filepath.Join(dir, "key"), []byte(key+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	*keyFile = filepath.Join(dir, "key")
	restarted := filepath.Join(dir, "restarted")
	tool := filepath.Join(dir, "restart")
	script := "#!/bin/sh\ntouch " + restarted + "\n"
	if runtime.GOOS == "windows" {
		tool += ".cmd"
		script = "@echo off\r\ntype nul > \"" + restarted + "\"\r\n"
	}
	os.WriteFile(tool, []byte(script), 0o755)
	*restartTool = tool
	*dockerSocket = startEngine(t, dir)
	*tailscaleTool = filepath.Join(dir, "no-tailscale")
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	go serve(listener, &server{})
	t.Cleanup(func() { listener.Close() })
	forgetSnapshot()
	return listener.Addr().String(), key, restarted
}

// startEngine is a stand-in for Docker's socket: one container, "web", which takes start and restart.
func startEngine(t *testing.T, dir string) string {
	socket := filepath.Join(dir, "engine.sock")
	listener, err := net.Listen("unix", socket)
	if err != nil {
		t.Fatal(err)
	}
	mux := http.NewServeMux()
	mux.HandleFunc("/containers/json", func(w http.ResponseWriter, r *http.Request) {
		w.Write([]byte(`[{"Id":"0123abcd","Names":["/web"],"State":"exited","Status":"Exited (0) 1 hour ago","Ports":[{"PublicPort":8080},{"PublicPort":8080}]}]`))
	})
	mux.HandleFunc("/containers/0123abcd/start", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		w.WriteHeader(http.StatusNoContent)
	})
	go http.Serve(listener, mux)
	t.Cleanup(func() { listener.Close() })
	return socket
}

func ask(t *testing.T, method, address, path, host string, headers map[string]string) (int, []byte) {
	t.Helper()
	request, _ := http.NewRequest(method, "http://"+address+path, nil)
	request.Host = host
	for name, value := range headers {
		request.Header.Set(name, value)
	}
	response, err := http.DefaultClient.Do(request)
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	body := make([]byte, 1<<20)
	n, _ := response.Body.Read(body)
	for n < len(body) {
		more, err := response.Body.Read(body[n:])
		n += more
		if err != nil {
			break
		}
	}
	return response.StatusCode, body[:n]
}

func TestAddressedHere(t *testing.T) {
	name := strings.ToLower(hostName())
	cases := map[string]bool{
		"127.0.0.1:4790": true, "localhost": true, "LOCALHOST:9": true, "100.101.102.103:4791": true, "100.64.0.1": true,
		name + ":4791": true, name + ".tail1234.ts.net:4791": true,
		name + ":4790": false, name + ".evil.example:4791": false, "evil.example:4791": false, "100.128.0.1:4791": false,
		"100.64.0.1.example": false, "": false, "192.168.1.2:4791": false,
	}
	for host, want := range cases {
		if got := addressedHere(host); got != want {
			t.Errorf("addressedHere(%q) = %v, want %v", host, got, want)
		}
	}
}

func TestStatusShape(t *testing.T) {
	address, key, _ := startScratch(t)
	code, body := ask(t, "GET", address, "/status", "127.0.0.1:4790", nil)
	if code != 200 {
		t.Fatalf("status answered %d", code)
	}
	var parsed map[string]any
	if err := json.Unmarshal(body, &parsed); err != nil {
		t.Fatalf("status is not JSON: %v", err)
	}
	// What Shared/FleetStatus.swift's Status needs, each with a state where it is a reading.
	for _, name := range []string{"disks", "memory", "files", "power", "containers", "jobs", "busiest", "awake", "thermal", "time_machine", "brew"} {
		reading, ok := parsed[name].(map[string]any)
		if !ok || reading["state"] == nil {
			t.Errorf("%s missing or without a state: %v", name, parsed[name])
		}
	}
	if parsed["host"] == "" || parsed["system"] != "linux" && parsed["system"] != "darwin" && parsed["system"] != "windows" {
		t.Errorf("host %v, system %v", parsed["host"], parsed["system"])
	}
	if parsed["key"] != mark(key) {
		t.Errorf("key mark %v, want %v", parsed["key"], mark(key))
	}
	containers := parsed["containers"].(map[string]any)
	if containers["state"] != "ok" || len(containers["items"].([]any)) != 1 {
		t.Errorf("containers %v", containers)
	}
	if ports := containers["items"].([]any)[0].(map[string]any)["ports"].([]any); len(ports) != 1 {
		t.Errorf("ports counted twice: %v", ports)
	}
}

// TestStatusOverTailscaleNeedsAKey: a request from another machine, as one over Tailscale comes, reads the status only
// with this machine's key or a paired phone's; one from this machine reads it as before.
func TestStatusOverTailscaleNeedsAKey(t *testing.T) {
	_, key, _ := startScratch(t)
	read := func(remote string, headers map[string]string) int {
		request := httptest.NewRequest(http.MethodGet, "http://100.64.0.1:4791/status", nil)
		request.RemoteAddr = remote
		for name, value := range headers {
			request.Header.Set(name, value)
		}
		recorder := httptest.NewRecorder()
		(&server{}).ServeHTTP(recorder, request)
		return recorder.Code
	}
	for _, c := range []struct {
		remote  string
		headers map[string]string
		want    int
	}{
		{"100.101.102.103:50000", nil, http.StatusUnauthorized},
		{"100.101.102.103:50000", map[string]string{"X-Fleet-Key": strings.Repeat("cd34", 16)}, http.StatusUnauthorized},
		{"100.101.102.103:50000", map[string]string{"X-Fleet-Key": key}, http.StatusOK},
		{"127.0.0.1:50000", nil, http.StatusOK},
		{"[::1]:50000", nil, http.StatusOK},
	} {
		if got := read(c.remote, c.headers); got != c.want {
			t.Errorf("status from %s with %v: %d, want %d", c.remote, c.headers, got, c.want)
		}
	}
	// A paired phone's key reads it too.
	phoneKey := strings.Repeat("Ph_9", 11)
	if !addPhone("Phone", phoneKey) {
		t.Fatal("cannot add a phone")
	}
	if got := read("100.101.102.103:50000", map[string]string{"X-Fleet-Key": phoneKey}); got != http.StatusOK {
		t.Errorf("status with a paired phone's key: %d", got)
	}
}

func TestWrongHostGetsNothing(t *testing.T) {
	address, _, _ := startScratch(t)
	if code, _ := ask(t, "GET", address, "/status", "evil.example", nil); code != 404 {
		t.Errorf("a page's own name got %d", code)
	}
}

func TestCommands(t *testing.T) {
	address, key, restarted := startScratch(t)
	host := "127.0.0.1:4790"
	good := map[string]string{"X-Fleet": "1", "X-Fleet-Key": key}
	cases := []struct {
		name    string
		method  string
		path    string
		headers map[string]string
		want    int
	}{
		{"no header", "POST", "/containers/web/start", map[string]string{"X-Fleet-Key": key}, 404},
		{"no key", "POST", "/containers/web/start", map[string]string{"X-Fleet": "1"}, 404},
		{"wrong key", "POST", "/containers/web/start", map[string]string{"X-Fleet": "1", "X-Fleet-Key": strings.Repeat("0", 64)}, 404},
		{"from a page", "POST", "/containers/web/start", map[string]string{"X-Fleet": "1", "X-Fleet-Key": key, "Origin": "https://evil.example"}, 404},
		{"a GET", "GET", "/containers/web/start", good, 404},
		{"no such container", "POST", "/containers/nope/start", good, 502},
		{"no such action", "POST", "/containers/web/remove", good, 404},
		{"keep awake", "POST", "/awake/on", good, 404},
		{"start", "POST", "/containers/web/start", good, 200},
	}
	for _, c := range cases {
		if code, _ := ask(t, c.method, address, c.path, host, c.headers); code != c.want {
			t.Errorf("%s: %d, want %d", c.name, code, c.want)
		}
	}
	if code, _ := ask(t, "POST", address, "/power/restart", host, good); code != 200 {
		t.Fatalf("restart answered %d", code)
	}
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		if _, err := os.Stat(restarted); err == nil {
			return
		}
		time.Sleep(100 * time.Millisecond)
	}
	t.Error("restart's tool was not run a second after the answer")
}

// Restart turned off on the machine: the status stops offering it, the command is refused and nothing runs, and
// turned on again it is offered and taken.
func TestRestartSwitch(t *testing.T) {
	address, key, restarted := startScratch(t)
	host := "127.0.0.1:4790"
	good := map[string]string{"X-Fleet": "1", "X-Fleet-Key": key}
	offered := func() bool { return slices.Contains(commandsTaken(), "restart") }
	if !offered() {
		t.Fatal("restart is not offered to begin with")
	}
	if switchRestart("sideways") != 2 || switchRestart("off") != 0 {
		t.Fatal("--restart off failed")
	}
	if offered() {
		t.Error("restart is still offered once turned off")
	}
	if code, _ := ask(t, "POST", address, "/power/restart", host, good); code != 404 {
		t.Errorf("restart turned off answered %d", code)
	}
	time.Sleep(1500 * time.Millisecond)
	if _, err := os.Stat(restarted); err == nil {
		t.Fatal("restart's tool ran while Restart was off")
	}
	if switchRestart("on") != 0 || !offered() {
		t.Fatal("--restart on did not offer it again")
	}
	if code, _ := ask(t, "POST", address, "/power/restart", host, good); code != 200 {
		t.Errorf("restart turned on again answered %d", code)
	}
}

func TestShortKeyIsNoKey(t *testing.T) {
	address, _, _ := startScratch(t)
	os.WriteFile(*keyFile, []byte("short"), 0o600)
	if code, _ := ask(t, "POST", address, "/containers/web/start", "localhost", map[string]string{"X-Fleet": "1", "X-Fleet-Key": "short"}); code != 404 {
		t.Errorf("a key cut short was taken: %d", code)
	}
}

// The installer's last line, which someone new reads before pairing: no Tailscale talk unless it is there.
func TestHelperAnswered(t *testing.T) {
	for _, c := range []struct {
		home      bool
		tailscale string
		phones    int
		key, want string
	}{
		{true, "", 0, "", "Fleet's helper 0.4.12 answers as desk on the home network; no phone paired yet."},
		{true, "100.64.0.9", 1, "", "Fleet's helper 0.4.12 answers as desk on the home network and at 100.64.0.9 on Tailscale; 1 phone paired."},
		{false, "100.64.0.9", 0, "4414046f", "Fleet's helper 0.4.12 answers as desk at 100.64.0.9 on Tailscale; a key whose mark is 4414046f."},
		{true, "", 2, "4414046f", "Fleet's helper 0.4.12 answers as desk on the home network; 2 phones paired, and a key whose mark is 4414046f."},
		{false, "", 0, "", "Fleet's helper 0.4.12 answers as desk only on this machine; no phone paired yet."},
	} {
		if got := helperAnswered("0.4.12", "desk", c.home, c.tailscale, c.phones, c.key); got != c.want {
			t.Errorf("got  %q\nwant %q", got, c.want)
		}
	}
}
