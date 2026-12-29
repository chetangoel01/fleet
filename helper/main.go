// fleetd for Linux (and, next, Windows): what Fleet's apps ask a machine that is not a Mac how it is doing, as
// fleetd/main.swift is a Mac's. It answers the same status (Shared/FleetStatus.swift reads both), on this machine's
// Tailscale address at port 4791, where the apps ask a Mac through Tailscale's forward, and on 127.0.0.1:4790 for
// whoever is on this machine. The same rules hold for who may ask and what a command must carry. Standard library
// only, so it builds to one file with nothing else to install. See README.md, "Linux machines".
package main

import (
	"cmp"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"log"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"time"
)

// version is the release this helper came from: helper/build.sh writes project.yml's MARKETING_VERSION into it.
var version = "dev"

// Settings, each a flag, so a check can point a scratch helper at its own files and tools.
var (
	keyFile       = flag.String("key-file", defaultKeyFile(), "where the key a command must carry is kept")
	listenAt      = flag.String("listen", "", "answer only on this address (host:port) in place of the Tailscale address and 127.0.0.1:4790")
	tailscaleTool = flag.String("tailscale", defaultTailscale(), "Tailscale's command-line tool")
	dockerSocket  = flag.String("docker-socket", "", "the container engine's socket (default: Docker's or Podman's, where one answers)")
	restartTool   = flag.String("restart-tool", defaultRestartTool, "what Restart runs, a second after its answer is out")
	statusFile    = flag.String("status-file", "", "answer this saved status in place of the readings, as now, for the apps' tests (samples/linux-vps.json)")
	once          = flag.Bool("once", false, "print the status and leave")
	waitForIt     = flag.Bool("wait", false, "wait up to 20 s for the helper on 127.0.0.1:4790 to answer, say what it answered, and leave")
	showVersion   = flag.Bool("version", false, "print the version and leave")
	pairPhone     = flag.Bool("pair", false, "wait for a phone on the home network, ask here whether to let it in, and leave once one is (as root or an administrator)")
	listPhones    = flag.Bool("phones", false, "list the paired phones by their marks, and leave")
	forgetMark    = flag.String("forget", "", "let the paired phone with this mark go, and leave")
	restartSwitch = flag.String("restart", "", "off: no phone can restart this machine; on: paired phones can again (as root or an administrator), and leave")
)

// The helper's own port on every system, which Tailscale forwards 4791 to on a Mac. Here 4791 is answered on the
// Tailscale address itself, so no forward is needed.
const (
	localPort     = "4790"
	tailscalePort = "4791"
)

// defaultKeyFile is where systemd keeps the helper's state (StateDirectory=fleetd sets STATE_DIRECTORY), or the
// same place by hand; on Windows, Fleet's folder in ProgramData, which install.ps1 keeps to the system and
// administrators.
func defaultKeyFile() string {
	if dir := os.Getenv("STATE_DIRECTORY"); dir != "" {
		return filepath.Join(strings.Split(dir, ":")[0], "key")
	}
	if runtime.GOOS == "windows" {
		return filepath.Join(cmp.Or(os.Getenv("ProgramData"), `C:\ProgramData`), "Fleet", "key")
	}
	return "/var/lib/fleetd/key"
}

// defaultTailscale is Tailscale's tool where the system's path finds it, or where Tailscale's Windows installer puts
// it, which a task started by the system may not have on its path.
func defaultTailscale() string {
	if runtime.GOOS == "windows" && !lookPath("tailscale") {
		return filepath.Join(cmp.Or(os.Getenv("ProgramFiles"), `C:\Program Files`), "Tailscale", "tailscale.exe")
	}
	return "tailscale"
}

func main() {
	flag.Parse()
	log.SetFlags(0)
	log.SetPrefix("fleetd: ")
	if *showVersion {
		fmt.Println(version)
		return
	}
	if *once {
		body, _ := json.MarshalIndent(status(), "", "  ")
		os.Stdout.Write(append(body, '\n'))
		return
	}
	if *waitForIt {
		os.Exit(waitForHelper())
	}
	if *pairPhone {
		os.Exit(pairFromTerminal())
	}
	if *listPhones {
		os.Exit(printPhones())
	}
	if *forgetMark != "" {
		os.Exit(forgetFromCommandLine(*forgetMark))
	}
	if *restartSwitch != "" {
		os.Exit(switchRestart(*restartSwitch))
	}
	startSampler()
	startSlowReadings()
	saveAnswerToken()
	handler := &server{}
	go startLan(handler)
	if *listenAt != "" {
		serveOn(*listenAt, handler, true)
		select {}
	}
	go serveOn(net.JoinHostPort("127.0.0.1", localPort), handler, true)
	go followTailscaleAddress(handler)
	select {}
}

// waitForHelper is what the installer runs once the service is started: it asks the helper on this machine until it
// answers, for 20 s at most, and prints what it answered.
func waitForHelper() int {
	client := &http.Client{Timeout: 6 * time.Second}
	for deadline := time.Now().Add(20 * time.Second); time.Now().Before(deadline); time.Sleep(time.Second) {
		response, err := client.Get("http://127.0.0.1:" + localPort + "/status")
		if err != nil {
			continue
		}
		var answered struct {
			Host, Build, Key string
			Phones           []string
			Network          struct{ Tailscale string }
			Lan              *struct{ Port int }
		}
		err = json.NewDecoder(response.Body).Decode(&answered)
		response.Body.Close()
		if err != nil || response.StatusCode != http.StatusOK {
			continue
		}
		fmt.Println(helperAnswered(answered.Build, answered.Host, answered.Lan != nil, answered.Network.Tailscale, len(answered.Phones), answered.Key))
		return 0
	}
	fmt.Fprintln(os.Stderr, "fleetd: the helper did not answer on 127.0.0.1:"+localPort+" within 20 s")
	return 1
}

// helperAnswered is the installer's last line about the helper: where Fleet's apps find it, and who it takes commands
// from. Someone new reads it before pairing their first phone, on the home network, where Tailscale is not needed.
func helperAnswered(build, host string, home bool, tailscale string, phones int, key string) string {
	var where []string
	if home {
		where = append(where, "on the home network")
	}
	if tailscale != "" {
		where = append(where, "at "+tailscale+" on Tailscale")
	}
	found := "only on this machine"
	if len(where) > 0 {
		found = strings.Join(where, " and ")
	}
	var from []string
	switch phones {
	case 0:
	case 1:
		from = append(from, "1 phone paired")
	default:
		from = append(from, fmt.Sprintf("%d phones paired", phones))
	}
	if key != "" {
		from = append(from, "a key whose mark is "+key)
	}
	takes := "no phone paired yet"
	if len(from) > 0 {
		takes = strings.Join(from, ", and ")
	}
	return fmt.Sprintf("Fleet's helper %s answers as %s %s; %s.", build, host, found, takes)
}

// serveOn answers on one address until its listener fails. With `must`, a listener that cannot be opened ends the helper.
func serveOn(address string, handler http.Handler, must bool) error {
	listener, err := net.Listen("tcp", address)
	if err != nil {
		if must {
			log.Fatalf("cannot listen on %s: %v", address, err)
		}
		return err
	}
	log.Printf("%s answering on %s", version, address)
	return serve(listener, handler)
}

func serve(listener net.Listener, handler http.Handler) error {
	server := &http.Server{
		Handler: handler,
		// A request has 5 s to come in and its head may be 8 KB, as fleetd's; nothing after the head is read.
		ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout:       5 * time.Second,
		WriteTimeout:      20 * time.Second,
		MaxHeaderBytes:    8192,
		ErrorLog:          log.New(discard{}, "", 0),
	}
	server.SetKeepAlivesEnabled(false)
	return server.Serve(&capped{Listener: listener, open: make(chan struct{}, mostConnections)})
}

type discard struct{}

func (discard) Write(p []byte) (int, error) { return len(p), nil }

// followTailscaleAddress answers on this machine's Tailscale address, port 4791, once Tailscale has given it one, and
// again on the new one should it change. Only that address: a VPS has a public one, and nothing is answered there.
func followTailscaleAddress(handler http.Handler) {
	var current string
	var listener net.Listener
	waiting := false
	for {
		address := tailscaleIPv4()
		if address != current {
			if listener != nil {
				listener.Close()
				listener = nil
			}
			current = ""
			if address != "" {
				l, err := net.Listen("tcp", net.JoinHostPort(address, tailscalePort))
				if err != nil {
					// Another program has the port (on a Raspberry Pi, Fleet's watcher): tried again in a while.
					log.Printf("cannot listen on %s:%s: %v", address, tailscalePort, err)
				} else {
					listener, current = l, address
					waiting = false
					log.Printf("%s answering on %s:%s", version, address, tailscalePort)
					go serve(l, handler)
				}
			} else if !waiting {
				log.Printf("waiting for Tailscale to give this machine an address")
				waiting = true
			}
		}
		time.Sleep(10 * time.Second)
	}
}

// tailscaleAddress says whether host is an IPv4 address in Tailscale's range, 100.64.0.0/10.
func tailscaleAddress(host string) bool {
	ip := net.ParseIP(host)
	if ip == nil || strings.Count(host, ".") != 3 {
		return false
	}
	four := ip.To4()
	return four != nil && four[0] == 100 && four[1] >= 64 && four[1] <= 127
}

// tailscaleIPv4 is this machine's Tailscale address, or "" while it has none.
func tailscaleIPv4() string {
	interfaces, _ := net.Interfaces()
	for _, each := range interfaces {
		addresses, _ := each.Addrs()
		for _, address := range addresses {
			if network, ok := address.(*net.IPNet); ok && tailscaleAddress(network.IP.String()) {
				return network.IP.String()
			}
		}
	}
	return ""
}

// mostConnections is how many are open at once; one more is closed at once. A connection that sends nothing is
// dropped after 5 s, so a few hundred of them cannot hold the helper's files for long.
const mostConnections = 64

type capped struct {
	net.Listener
	open chan struct{}
}

func (c *capped) Accept() (net.Conn, error) {
	for {
		conn, err := c.Listener.Accept()
		if err != nil {
			return nil, err
		}
		select {
		case c.open <- struct{}{}:
			return &counted{Conn: conn, done: func() { <-c.open }}, nil
		default:
			conn.Close()
		}
	}
}

type counted struct {
	net.Conn
	once sync.Once
	done func()
}

func (c *counted) Close() error {
	c.once.Do(c.done)
	return c.Conn.Close()
}

// The server

type server struct{}

func (s *server) ServeHTTP(w http.ResponseWriter, r *http.Request) { s.answer(w, r, false) }

// answer answers a request on 127.0.0.1:4790 or the Tailscale address, or, with `lan`, one on the home network that
// lanServer has already found to carry a key.
func (*server) answer(w http.ResponseWriter, r *http.Request, lan bool) {
	answer := func(code int, body []byte, kind string) {
		w.Header().Set("Content-Type", kind)
		w.Header().Set("Content-Length", fmt.Sprint(len(body)))
		w.WriteHeader(code)
		w.Write(body)
	}
	empty := []byte("{}")
	if !lan && !addressedHere(r.Host) {
		answer(http.StatusNotFound, empty, "application/json")
		return
	}
	if r.Method == http.MethodGet && r.URL.Path == "/status" && r.URL.RawQuery == "" {
		// Over Tailscale only with this machine's key or a paired phone's: any device on the tailnet reaches the port,
		// and the status names what runs here. Whoever is on this machine reads it at 127.0.0.1 as before.
		if !lan && !fromHere(r.RemoteAddr) && !keyed(r) {
			answer(http.StatusUnauthorized, []byte(`{"error":"Fleet's key is needed"}`), "application/json")
			return
		}
		countRequest()
		answer(http.StatusOK, snapshot(), "application/json")
		return
	}
	target, isCommand := commandTarget(r)
	// `fleetd --pair`, on this machine.
	if isCommand && !lan && fromHere(r.RemoteAddr) {
		if code, body, ok := answerFromTerminal(target, r); ok {
			if body == nil {
				w.WriteHeader(code)
				return
			}
			data, _ := json.Marshal(body)
			answer(code, data, "application/json")
			return
		}
	}
	if !isCommand || !keyed(r) {
		answer(http.StatusNotFound, empty, "application/json")
		return
	}
	if wanted, ok := strings.CutPrefix(target, "/update/"); ok {
		answerUpdate(w, wanted, answer)
		return
	}
	job, after := commandFor(target)
	if job == nil {
		answer(http.StatusNotFound, empty, "application/json")
		return
	}
	if !job() {
		answer(http.StatusBadGateway, empty, "application/json")
		return
	}
	forgetSnapshot() // the next status shows the change
	answer(http.StatusOK, empty, "application/json")
	if after != nil {
		if flusher, ok := w.(http.Flusher); ok {
			flusher.Flush()
		}
		go func() { time.Sleep(time.Second); after() }()
	}
}

// fromHere says whether a request came from this machine itself.
func fromHere(remote string) bool {
	host, _, err := net.SplitHostPort(remote)
	ip := net.ParseIP(host)
	return err == nil && ip != nil && ip.IsLoopback()
}

// addressedHere says whether a request's Host is this machine: the loopback address or localhost, on any port; a
// Tailscale address, on any port; or this machine's own name, bare or under .ts.net, on port 4791 only, which is how
// Fleet on a Mac asks. A web page that points another name at this helper gets nothing (see fleetd's addressedHere).
// Go's server has already turned away a request with no Host or with more than one.
func addressedHere(hostHeader string) bool {
	value := strings.ToLower(strings.TrimSpace(hostHeader))
	host, port := value, ""
	if h, p, err := net.SplitHostPort(value); err == nil {
		host, port = h, p
	}
	if host == "127.0.0.1" || host == "localhost" || tailscaleAddress(host) {
		return true
	}
	if port != tailscalePort {
		return false
	}
	for _, name := range ownNames() {
		if host == name || (strings.HasPrefix(host, name+".") && strings.HasSuffix(host, ".ts.net")) {
			return true
		}
	}
	return false
}

// commandTarget is what a command asks for, such as "/power/restart": a POST with an X-Fleet header and no Origin.
// A web page cannot add the header without first asking the helper's leave, which is never given, and a browser puts
// Origin on every request a page sends this way.
func commandTarget(r *http.Request) (string, bool) {
	if r.Method != http.MethodPost || len(r.Header.Values("X-Fleet")) == 0 || len(r.Header.Values("Origin")) > 0 {
		return "", false
	}
	return r.URL.RequestURI(), true
}

// commandKey is the key every command must carry, or "" while this machine has none: 32 characters at least, so a
// file that is empty or cut short is no key. Read at each use, so a key saved a moment ago counts at once.
func commandKey() string {
	data, err := os.ReadFile(*keyFile)
	if err != nil {
		return ""
	}
	key := strings.TrimSpace(string(data))
	if len(key) < 32 {
		return ""
	}
	return key
}

// keyed says whether a request carries this machine's key, or a paired phone's, in its X-Fleet-Key header, compared
// in constant time.
func keyed(r *http.Request) bool {
	given := r.Header.Values("X-Fleet-Key")
	if len(given) != 1 {
		return false
	}
	value := strings.TrimSpace(given[0])
	if key := commandKey(); key != "" && subtle.ConstantTimeCompare([]byte(value), []byte(key)) == 1 {
		return true
	}
	return phoneKeyed(value)
}

// mark is the first eight characters of a secret's SHA-256, as the status gives the key's: enough to tell whether two
// are the same, and nothing to work it out from.
func mark(secret string) string {
	sum := sha256.Sum256([]byte(secret))
	return hex.EncodeToString(sum[:4])
}

// commandFor is the work a command stands for and what to do a second after its answer is out, or a nil job for a
// command this helper does not take.
func commandFor(target string) (job func() bool, after func()) {
	if target == "/power/restart" {
		if !canRestart() {
			return nil, nil
		}
		// The answer goes out first: the restart takes the connection with it.
		return func() bool { return true }, func() {
			if err := runTool(30*time.Second, nil, splitTool(*restartTool)...); err != nil {
				log.Printf("restart failed: %v", err)
			}
		}
	}
	parts := strings.Split(target, "/")
	if len(parts) == 4 && parts[0] == "" && parts[1] == "containers" && (parts[3] == "start" || parts[3] == "restart") {
		name, action := parts[2], parts[3]
		return func() bool { return containerCommand(name, action) }, nil
	}
	return nil, nil
}

func splitTool(command string) []string { return strings.Fields(command) }

func lookPath(tool string) bool {
	_, err := exec.LookPath(tool)
	return err == nil
}

// canRestart says whether Restart can work here: the tool is there and, for systemd's own, the system lets the helper
// use it (on Linux, the helper runs as root). A stand-in tool given with --restart-tool counts on any system.
func canRestart() bool {
	if restartTurnedOff() {
		return false
	}
	tool := splitTool(*restartTool)
	if len(tool) == 0 || !lookPath(tool[0]) {
		return false
	}
	return *restartTool != defaultRestartTool || systemRestarts()
}

var errNoSuchTool = errors.New("no such tool")

// restartTurnedOff says whether Restart is turned off on this machine (`fleetd --restart off`): a file beside the key
// while it is. Read on each command and each status, so the service needs no restart for it, and the status then
// leaves "restart" out of its commands, which is how a phone knows not to offer it.
func restartTurnedOff() bool {
	_, err := os.Stat(stateFile("no-restart"))
	return err == nil
}

// switchRestart turns Restart off or on for the phones, from the command line.
func switchRestart(to string) int {
	switch strings.ToLower(to) {
	case "off":
		if err := os.WriteFile(stateFile("no-restart"), []byte("Restart is turned off for the phones: fleetd --restart on turns it on.\n"), 0o600); err != nil {
			fmt.Fprintln(os.Stderr, "fleetd: Restart could not be turned off:", err)
			return 1
		}
		forgetSnapshot()
		fmt.Println("Restart is off: no phone can restart this machine. fleetd --restart on turns it on again.")
	case "on":
		if err := os.Remove(stateFile("no-restart")); err != nil && !errors.Is(err, os.ErrNotExist) {
			fmt.Fprintln(os.Stderr, "fleetd: Restart could not be turned on:", err)
			return 1
		}
		forgetSnapshot()
		fmt.Println("Restart is on: a paired phone can restart this machine.")
	default:
		fmt.Fprintln(os.Stderr, "fleetd: --restart takes on or off")
		return 2
	}
	return 0
}
