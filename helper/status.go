// The status: the readings taken side by side within a few seconds, the history the sampler keeps, and what both share.

package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"math"
	"os"
	"os/exec"
	"runtime"
	"sort"
	"strings"
	"sync"
	"time"
)

type reading = map[string]any

func unknown(message string) reading { return reading{"state": "unknown", "error": message} }

func none() reading { return reading{"state": "none"} }

func iso(t time.Time) string { return t.UTC().Format(time.RFC3339) }

func oneDecimal(value float64) float64 { return math.Round(value*10) / 10 }

// runTool runs a tool, gives up on it after `limit`, and says whether it ended well. `output` gets what it printed.
func runTool(limit time.Duration, output *bytes.Buffer, command ...string) error {
	if len(command) == 0 {
		return errNoSuchTool
	}
	ctx, cancel := context.WithTimeout(context.Background(), limit)
	defer cancel()
	cmd := exec.CommandContext(ctx, command[0], command[1:]...)
	cmd.Env = append(os.Environ(), "LC_ALL=C")
	if output != nil {
		cmd.Stdout = output
	}
	err := cmd.Run()
	if ctx.Err() != nil {
		return fmt.Errorf("%s: no answer within %s", command[0], limit)
	}
	return err
}

// output is what a tool printed, or an error when it could not be run or ended badly.
func output(limit time.Duration, command ...string) (string, error) {
	var printed bytes.Buffer
	err := runTool(limit, &printed, command...)
	return printed.String(), err
}

// statusWait is how long a status waits for its readings. The apps give up after 6 s; a reading still going then is
// reported as not read.
const statusWait = 4 * time.Second

var counters struct {
	sync.Mutex
	requests int
}

func countRequest() {
	counters.Lock()
	counters.requests++
	counters.Unlock()
}

// status is the whole answer, in the shape fleetd gives (snake case, as the apps decode it).
func status() reading {
	if *statusFile != "" {
		return savedStatus()
	}
	start := time.Now()
	var lock sync.Mutex
	taken := reading{}
	slow := map[string]int{}
	readings := map[string]func() reading{
		"memory": memory, "disks": disks, "files": openFiles, "power": power, "containers": containers, "jobs": jobs,
		"busiest": busiest, "thermal": thermal, "tailnet": tailnet,
	}
	var group sync.WaitGroup
	for name, read := range readings {
		group.Add(1)
		go func(name string, read func() reading) {
			defer group.Done()
			began := time.Now()
			value := read()
			lock.Lock()
			taken[name] = value
			if ms := int(time.Since(began).Milliseconds()); ms >= 100 {
				slow[name] = ms
			}
			lock.Unlock()
		}(name, read)
	}
	done := make(chan struct{})
	go func() { group.Wait(); close(done) }()

	cpu, network := loadAndNetwork()
	result := reading{
		"host": shownName(), "build": version, "time": iso(start), "system": runtime.GOOS,
		"hardware": hardware(), "cpu": cpu, "network": network,
		// What a Mac's helper reads that has no counterpart here: none, which the apps show as nothing.
		"awake": none(), "time_machine": none(), "brew": none(),
		"history":  reading{"every_s": 60, "points": historySince(start.Add(-historySpan))},
		"updates":  updatesNow(),
		"commands": commandsTaken(),
	}
	if up, ok := uptimeSeconds(); ok {
		result["uptime_s"] = up
	}

	select {
	case <-done:
	case <-time.After(statusWait - time.Since(start)):
	}
	lock.Lock()
	for name := range readings {
		if value, ok := taken[name]; ok {
			result[name] = value
		} else {
			result[name] = unknown(fmt.Sprintf("not read within %d s", int(statusWait.Seconds())))
			slow[name] = int(time.Since(start).Milliseconds())
		}
	}
	lock.Unlock()
	if key := commandKey(); key != "" {
		result["key"] = mark(key)
	}
	result["phones"] = phoneMarks()
	if lan := lanStatus(); lan != nil {
		result["lan"] = lan
	}
	counters.Lock()
	result["helper"] = reading{"requests": counters.requests}
	counters.Unlock()
	result["slow_ms"] = slow
	result["took_ms"] = int(time.Since(start).Milliseconds())
	return result
}

// savedStatus is the status in --status-file, as of now: its time and its history moved up to now, with this helper's
// key and the commands it takes, so the apps' tests read a Linux machine that is not there and send it commands, and its
// own version where it was built with one (not "dev"), so a test sees an update take.
func savedStatus() reading {
	var saved reading
	data, err := os.ReadFile(*statusFile)
	if err == nil {
		err = json.Unmarshal(data, &saved)
	}
	if err != nil {
		return reading{"host": hostName(), "system": runtime.GOOS, "error": err.Error()}
	}
	now := time.Now()
	saved["time"] = iso(now)
	if history, ok := saved["history"].(map[string]any); ok {
		if points, ok := history["points"].([]any); ok && len(points) > 0 {
			last, _ := points[len(points)-1].([]any)
			if len(last) > 0 {
				if at, ok := last[0].(float64); ok {
					shift := float64(now.Unix()) - at
					for _, point := range points {
						if values, ok := point.([]any); ok && len(values) > 0 {
							values[0] = values[0].(float64) + shift
						}
					}
				}
			}
		}
	}
	if versionPattern.MatchString(version) {
		saved["build"] = version
	}
	delete(saved, "key")
	if key := commandKey(); key != "" {
		saved["key"] = mark(key)
	}
	saved["commands"] = commandsTaken()
	saved["phones"] = phoneMarks()
	delete(saved, "lan")
	if lan := lanStatus(); lan != nil {
		saved["lan"] = lan
	}
	return saved
}

// commandsTaken names the commands this helper takes, so an app offers only those: Restart where it can restart this
// machine, the containers' Start and Restart where an engine answers, and Update where it can update itself (from 0.4.11).
func commandsTaken() []string {
	taken := []string{}
	if canRestart() {
		taken = append(taken, "restart")
	}
	if dockerSocketPath() != "" {
		taken = append(taken, "containers")
	}
	if updateTarget() != "" {
		taken = append(taken, "update")
	}
	return taken
}

var snapshotLock sync.Mutex
var lastSnapshot struct {
	at   time.Time
	body []byte
}

// snapshot is the status as sent. Requests closer than 5 s apart share one.
func snapshot() []byte {
	snapshotLock.Lock()
	defer snapshotLock.Unlock()
	if lastSnapshot.body != nil && time.Since(lastSnapshot.at) < 5*time.Second {
		return lastSnapshot.body
	}
	body, err := json.Marshal(status())
	if err != nil {
		body = []byte("{}")
	}
	lastSnapshot.at, lastSnapshot.body = time.Now(), body
	return body
}

func forgetSnapshot() {
	snapshotLock.Lock()
	lastSnapshot.body = nil
	snapshotLock.Unlock()
}

// History: a point a minute for the last three hours (unix time, CPU %, memory used %, bytes a second down and up),
// from counts the sampler takes every 20 s. A gap of more than 45 s between counts (the machine was suspended) starts
// the minute again, as nothing is known about the time between.

const historySpan = 3 * time.Hour

type counts struct {
	at       time.Time
	cores    []coreTimes
	received uint64
	sent     uint64
}

type coreTimes struct{ busy, total uint64 }

var sampled struct {
	sync.Mutex
	ticks   []counts // the last two, older first
	history [][]int64
	minute  struct {
		since                       time.Time
		busy, total, received, sent uint64
	}
	processes processTimes
}

func startSampler() {
	sample()
	go func() {
		for range time.Tick(20 * time.Second) {
			sample()
		}
	}()
}

func sample() {
	now := readCounts()
	processes := readProcesses()
	sampled.Lock()
	defer sampled.Unlock()
	sampled.processes = processes
	defer func() { sampled.ticks = append(sampled.ticks, now)[max(0, len(sampled.ticks)+1-2):] }()
	oldest := now.at.Add(-historySpan).Unix()
	kept := sampled.history[:0]
	for _, point := range sampled.history {
		if point[0] >= oldest {
			kept = append(kept, point)
		}
	}
	sampled.history = kept
	m := &sampled.minute
	if len(sampled.ticks) == 0 {
		m.since, m.busy, m.total, m.received, m.sent = now.at, 0, 0, 0, 0
		return
	}
	before := sampled.ticks[len(sampled.ticks)-1]
	if now.at.Sub(before.at) >= 45*time.Second || len(before.cores) != len(now.cores) {
		m.since, m.busy, m.total, m.received, m.sent = now.at, 0, 0, 0, 0
		return
	}
	for i := range now.cores {
		m.busy += now.cores[i].busy - before.cores[i].busy
		m.total += now.cores[i].total - before.cores[i].total
	}
	m.received += now.received - before.received
	m.sent += now.sent - before.sent
	seconds := now.at.Sub(m.since).Seconds()
	if seconds < 55 {
		return
	}
	cpu := int64(0)
	if m.total > 0 {
		cpu = int64(math.Round(float64(m.busy) / float64(m.total) * 100))
	}
	used, _ := memoryUsedPct()
	sampled.history = append(sampled.history, []int64{now.at.Unix(), cpu, int64(used),
		int64(float64(m.received) / seconds), int64(float64(m.sent) / seconds)})
	if len(sampled.history) > 180 {
		sampled.history = sampled.history[len(sampled.history)-180:]
	}
	m.since, m.busy, m.total, m.received, m.sent = now.at, 0, 0, 0, 0
}

func historySince(since time.Time) [][]int64 {
	sampled.Lock()
	defer sampled.Unlock()
	points := [][]int64{}
	for _, point := range sampled.history {
		if point[0] >= since.Unix() {
			points = append(points, point)
		}
	}
	return points
}

// loadAndNetwork is how busy each core was and how much went over the network since the sampler's count from 8 to
// 32 s ago; just after a start there is none, and a tenth of a second is taken now instead.
func loadAndNetwork() (reading, reading) {
	now := readCounts()
	var before *counts
	sampled.Lock()
	for i := range sampled.ticks {
		age := now.at.Sub(sampled.ticks[i].at)
		if age >= 8*time.Second && age <= 32*time.Second && len(sampled.ticks[i].cores) == len(now.cores) {
			tick := sampled.ticks[i]
			before = &tick
			break
		}
	}
	sampled.Unlock()
	if before == nil {
		earlier := now
		before = &earlier
		time.Sleep(100 * time.Millisecond)
		now = readCounts()
	}
	seconds := math.Max(now.at.Sub(before.at).Seconds(), 0.001)
	over := math.Round(seconds*10) / 10
	var cpu reading
	if len(now.cores) == 0 {
		cpu = unknown("processor counters unreadable")
	} else {
		cores := make([]int, len(now.cores))
		sum := 0
		for i := range now.cores {
			total := now.cores[i].total - before.cores[i].total
			if total > 0 {
				cores[i] = int(math.Round(float64(now.cores[i].busy-before.cores[i].busy) / float64(total) * 100))
			}
			sum += cores[i]
		}
		cpu = reading{"state": "ok", "usage_pct": sum / len(cores), "cores_pct": cores, "over_s": over}
	}
	network := reading{"state": "ok", "over_s": over,
		"down_bps": int64(float64(now.received-before.received) / seconds),
		"up_bps":   int64(float64(now.sent-before.sent) / seconds)}
	for key, value := range networkPlace() {
		network[key] = value
	}
	if address := tailscaleIPv4(); address != "" {
		network["tailscale"] = address
	}
	return cpu, network
}

// Readings that take long or change slowly (the updates waiting) are taken in the background, every half hour, and the
// status gives the last.

var slowReadings struct {
	sync.Mutex
	updates reading
}

func startSlowReadings() {
	go func() {
		time.Sleep(5 * time.Second)
		for {
			value := updates()
			slowReadings.Lock()
			slowReadings.updates = value
			slowReadings.Unlock()
			forgetSnapshot()
			time.Sleep(30 * time.Minute)
		}
	}()
}

func updatesNow() reading {
	slowReadings.Lock()
	defer slowReadings.Unlock()
	if slowReadings.updates == nil {
		if *once {
			return updates()
		}
		return unknown("not read yet")
	}
	return slowReadings.updates
}

// The Tailscale tool's own account of this machine and its tailnet.

type tailscaleStatus struct {
	BackendState string
	Self         *tailscalePeer
	Peer         map[string]*tailscalePeer
}

type tailscalePeer struct {
	HostName     string
	DNSName      string
	OS           string
	TailscaleIPs []string
	Online       bool
	Active       bool
	CurAddr      string
	Relay        string
}

var tailscaleCache struct {
	sync.Mutex
	at     time.Time
	status *tailscaleStatus
	err    error
}

// readTailscale is `tailscale status --json`, kept for 5 s, so the name and the tailnet reading share one run.
func readTailscale() (*tailscaleStatus, error) {
	tailscaleCache.Lock()
	defer tailscaleCache.Unlock()
	if time.Since(tailscaleCache.at) < 5*time.Second {
		return tailscaleCache.status, tailscaleCache.err
	}
	printed, err := output(3*time.Second, *tailscaleTool, "status", "--json")
	var parsed tailscaleStatus
	if err == nil {
		if jsonErr := json.Unmarshal([]byte(printed), &parsed); jsonErr != nil {
			err = fmt.Errorf("status unreadable")
		}
	}
	tailscaleCache.at, tailscaleCache.err = time.Now(), err
	tailscaleCache.status = nil
	if err == nil {
		tailscaleCache.status = &parsed
	}
	return tailscaleCache.status, err
}

// tailnetName is this machine's name on the tailnet (its MagicDNS name's first label), which the tailnet's admin may
// have changed from the machine's own; "" when Tailscale does not say.
func tailnetName() string {
	parsed, err := readTailscale()
	if err != nil || parsed == nil || parsed.Self == nil {
		return ""
	}
	return strings.ToLower(strings.SplitN(parsed.Self.DNSName, ".", 2)[0])
}

// shownName is the name the apps show: the tailnet's, which is the one a person picked for it, else the machine's own.
func shownName() string {
	if name := tailnetName(); name != "" {
		return name
	}
	return hostName()
}

// ownNames are the names a request may call this machine by, lower case.
func ownNames() []string {
	names := []string{strings.ToLower(hostName())}
	if name := tailnetName(); name != "" && name != names[0] {
		names = append(names, name)
	}
	return names
}

func hostName() string {
	name, _ := os.Hostname()
	return strings.SplitN(name, ".", 2)[0]
}

// tailnet is the other devices online and whether this machine reaches each directly or through a relay, and the
// Macs and Linux machines on the tailnet, online or not, as fleetd gives them.
func tailnet() reading {
	if _, err := exec.LookPath(*tailscaleTool); err != nil {
		return reading{"state": "absent"}
	}
	parsed, err := readTailscale()
	if err != nil || parsed == nil {
		if err == nil {
			err = fmt.Errorf("status unreadable")
		}
		return unknown(err.Error())
	}
	peers := []reading{}
	devices := []reading{}
	for _, peer := range parsed.Peer {
		if peer == nil || peer.HostName == "" || peer.HostName == "localhost" {
			continue
		}
		if peer.Online {
			direct := peer.CurAddr != ""
			relay := peer.Relay
			peers = append(peers, reading{"name": peer.HostName, "direct": direct, "active": direct || peer.Active, "relay": relay})
		}
		if peer.OS == "macOS" || peer.OS == "linux" || peer.OS == "windows" {
			address := ""
			for _, ip := range peer.TailscaleIPs {
				if tailscaleAddress(ip) {
					address = ip
					break
				}
			}
			if address == "" {
				continue
			}
			device := reading{"name": peer.HostName, "address": address, "os": peer.OS, "online": peer.Online}
			if dns := strings.TrimSuffix(peer.DNSName, "."); dns != "" {
				device["dns"] = dns
			}
			devices = append(devices, device)
		}
	}
	sort.Slice(peers, func(i, j int) bool { return peers[i]["name"].(string) < peers[j]["name"].(string) })
	sort.Slice(devices, func(i, j int) bool {
		return strings.ToLower(devices[i]["name"].(string)) < strings.ToLower(devices[j]["name"].(string))
	})
	result := reading{"state": "ok", "running": parsed.BackendState == "Running", "peers": peers, "devices": devices}
	if offers := tailnetOffers(); len(offers) > 0 {
		result["offers"] = offers
	}
	return result
}

// tailnetOffers is what this machine does for the rest of the tailnet, as its Tailscale settings say: "exit node",
// "subnet routes", "relay". Tailscale's own debug command gives the settings; where it does not, nothing is said.
func tailnetOffers() []string {
	printed, err := output(3*time.Second, *tailscaleTool, "debug", "prefs")
	if err != nil {
		return nil
	}
	var prefs struct {
		AdvertiseRoutes []string
		RelayServerPort *int
	}
	if json.Unmarshal([]byte(printed), &prefs) != nil {
		return nil
	}
	offers := []string{}
	exit, routes := false, false
	for _, route := range prefs.AdvertiseRoutes {
		if route == "0.0.0.0/0" || route == "::/0" {
			exit = true
		} else {
			routes = true
		}
	}
	if exit {
		offers = append(offers, "exit node")
	}
	if routes {
		offers = append(offers, "subnet routes")
	}
	if prefs.RelayServerPort != nil {
		offers = append(offers, "relay")
	}
	return offers
}

// Processes: each one's CPU time and memory, which the sampler counts every 20 s, so the busiest is the one that used
// the most since then.

type processTimes struct {
	at    time.Time
	ticks map[int]uint64
}

type process struct {
	name     string
	ticks    uint64
	resident uint64
}

func readProcesses() processTimes {
	times := processTimes{at: time.Now(), ticks: map[int]uint64{}}
	for pid, each := range listProcesses() {
		times.ticks[pid] = each.ticks
	}
	return times
}

// busiest is the process that used the most CPU since the sampler's last count (as a share of one core, as a Mac's
// ps gives it), and the one holding the most memory.
func busiest() reading {
	sampled.Lock()
	before := sampled.processes
	sampled.Unlock()
	if before.ticks == nil || time.Since(before.at) < 500*time.Millisecond {
		before = readProcesses()
		time.Sleep(500 * time.Millisecond)
	}
	now := listProcesses()
	seconds := math.Max(time.Since(before.at).Seconds(), 0.001)
	topCPU, topCPUValue := "", -1.0
	topMemory, topMemoryValue := "", uint64(0)
	for pid, each := range now {
		used := each.ticks
		if earlier, ok := before.ticks[pid]; ok && earlier <= used {
			used -= earlier
		}
		if pct := float64(used) / clockTicks / seconds * 100; pct > topCPUValue {
			topCPU, topCPUValue = each.name, pct
		}
		if each.resident > topMemoryValue {
			topMemory, topMemoryValue = each.name, each.resident
		}
	}
	if topCPU == "" {
		return unknown("no process could be read")
	}
	return reading{"state": "ok",
		"cpu":    reading{"name": topCPU, "pct": oneDecimal(topCPUValue)},
		"memory": reading{"name": topMemory, "mb": topMemoryValue / 1_048_576}}
}
