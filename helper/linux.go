//go:build linux

// What a Linux machine says of itself, from /proc, /sys and its own tools: systemd's, the package manager's and
// Tailscale's. Read as root, as systemd starts the helper, though nothing here needs more than reading.

package main

import (
	"errors"
	"fmt"
	"math"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"syscall"
	"time"
)

// clockTicks is the kernel's unit for a process's CPU time in /proc: 100 a second on every Linux Fleet meets.
const clockTicks = 100

func readFile(path string) string {
	data, err := os.ReadFile(path)
	if err != nil {
		return ""
	}
	return strings.TrimSpace(strings.TrimRight(string(data), "\x00"))
}

func number(text string) uint64 {
	value, _ := strconv.ParseUint(strings.TrimSpace(text), 10, 64)
	return value
}

// readCounts is each core's busy and total time, and the bytes the machine's own network interfaces moved: those
// with a device behind them, which leaves out loopback, Tailscale's tunnel (its traffic crosses a real interface as
// well) and containers' virtual ones.
func readCounts() counts {
	result := counts{at: time.Now()}
	for _, line := range strings.Split(readFile("/proc/stat"), "\n") {
		fields := strings.Fields(line)
		if len(fields) < 8 || !strings.HasPrefix(fields[0], "cpu") || fields[0] == "cpu" {
			continue
		}
		var values [10]uint64
		for i := 1; i < len(fields) && i <= 10; i++ {
			values[i-1] = number(fields[i])
		}
		// user nice system idle iowait irq softirq steal: guest time is counted in user already.
		busy := values[0] + values[1] + values[2] + values[5] + values[6] + values[7]
		result.cores = append(result.cores, coreTimes{busy: busy, total: busy + values[3] + values[4]})
	}
	primary := defaultInterface()
	for _, line := range strings.Split(readFile("/proc/net/dev"), "\n") {
		name, rest, found := strings.Cut(line, ":")
		name = strings.TrimSpace(name)
		fields := strings.Fields(rest)
		if !found || len(fields) < 9 || name == "lo" {
			continue
		}
		if _, err := os.Stat("/sys/class/net/" + name + "/device"); err != nil && name != primary {
			continue
		}
		result.received += number(fields[0])
		result.sent += number(fields[8])
	}
	return result
}

// defaultInterface is the interface the default IPv4 route goes out of, the one with the lowest metric.
func defaultInterface() string {
	best, bestMetric := "", uint64(math.MaxUint64)
	for _, line := range strings.Split(readFile("/proc/net/route"), "\n")[1:] {
		fields := strings.Fields(line)
		if len(fields) < 7 || fields[1] != "00000000" {
			continue
		}
		if flags, _ := strconv.ParseUint(fields[3], 16, 32); flags&1 == 0 {
			continue // not up
		}
		if metric := number(fields[6]); metric < bestMetric {
			best, bestMetric = fields[0], metric
		}
	}
	return best
}

// networkPlace is the default route's interface, what kind it is, its address and the network it is on.
func networkPlace() reading {
	place := reading{}
	name := defaultInterface()
	if name == "" {
		return place
	}
	place["interface"] = name
	if _, err := os.Stat("/sys/class/net/" + name + "/wireless"); err == nil || strings.HasPrefix(name, "wl") {
		place["kind"] = "Wi-Fi"
	} else {
		place["kind"] = "Ethernet"
	}
	if each, err := net.InterfaceByName(name); err == nil {
		addresses, _ := each.Addrs()
		for _, address := range addresses {
			if network, ok := address.(*net.IPNet); ok && network.IP.To4() != nil {
				place["address"] = network.IP.String()
				ones, _ := network.Mask.Size()
				place["subnet"] = fmt.Sprintf("%s/%d", network.IP.Mask(network.Mask).String(), ones)
				break
			}
		}
	}
	return place
}

func uptimeSeconds() (int64, bool) {
	fields := strings.Fields(readFile("/proc/uptime"))
	if len(fields) == 0 {
		return 0, false
	}
	seconds, err := strconv.ParseFloat(fields[0], 64)
	return int64(seconds), err == nil
}

func meminfo() map[string]uint64 {
	values := map[string]uint64{}
	for _, line := range strings.Split(readFile("/proc/meminfo"), "\n") {
		name, rest, found := strings.Cut(line, ":")
		if found {
			values[name] = number(strings.TrimSuffix(strings.TrimSpace(rest), " kB")) * 1024
		}
	}
	return values
}

func memoryUsedPct() (float64, bool) {
	values := meminfo()
	total, available := values["MemTotal"], values["MemAvailable"]
	if total == 0 {
		return 0, false
	}
	return math.Round(float64(total-min(available, total)) / float64(total) * 100), true
}

// memory is the share in use and the share the kernel can still hand out without swapping (MemAvailable), which
// is what a warning should follow, as a Mac's kernel's own measure is there.
func memory() reading {
	values := meminfo()
	total, available := values["MemTotal"], values["MemAvailable"]
	if total == 0 {
		return unknown("/proc/meminfo unreadable")
	}
	used, _ := memoryUsedPct()
	return reading{"state": "ok", "used_pct": used, "free_pct": math.Round(float64(available) / float64(total) * 100),
		"swap_used_mb":  (values["SwapTotal"] - min(values["SwapFree"], values["SwapTotal"])) / 1_048_576,
		"swap_total_mb": values["SwapTotal"] / 1_048_576, "total_gb": oneDecimal(float64(total) / 1e9)}
}

// The filesystems a person keeps things on, by their kind: what is left out is the kernel's own, the system's
// small ones (/boot) and those made from others (snaps, containers' layers).
var realFilesystems = map[string]bool{"ext2": true, "ext3": true, "ext4": true, "xfs": true, "btrfs": true, "zfs": true,
	"f2fs": true, "vfat": true, "exfat": true, "ntfs": true, "ntfs3": true, "fuseblk": true, "bcachefs": true, "jfs": true}

func disks() reading {
	type mount struct{ device, path string }
	var found []mount
	seen := map[string]int{}
	for _, line := range strings.Split(readFile("/proc/self/mountinfo"), "\n") {
		before, after, ok := strings.Cut(line, " - ")
		fields, tail := strings.Fields(before), strings.Fields(after)
		if !ok || len(fields) < 6 || len(tail) < 2 || !realFilesystems[tail[0]] {
			continue
		}
		device, path, options := fields[2], unescapeMount(fields[4]), fields[5]
		if strings.HasPrefix(path, "/boot") || strings.HasPrefix(path, "/snap/") || strings.HasPrefix(path, "/var/lib/docker") ||
			strings.HasPrefix(path, "/var/snap/") || strings.HasPrefix(path, "/run") {
			continue
		}
		if path != "/" && strings.HasPrefix(options, "ro") && (len(options) == 2 || options[2] == ',') {
			continue
		}
		// The same filesystem mounted twice (a bind mount, a Btrfs subvolume) counts once, under its shortest path.
		if index, ok := seen[device]; ok {
			if len(path) < len(found[index].path) {
				found[index].path = path
			}
			continue
		}
		seen[device] = len(found)
		found = append(found, mount{device, path})
	}
	items := []reading{}
	for _, each := range found {
		var space syscall.Statfs_t
		if syscall.Statfs(each.path, &space) != nil || space.Blocks == 0 {
			continue
		}
		size := uint64(space.Bsize)
		name := filepath.Base(each.path)
		if each.path == "/" {
			name = "System"
		}
		items = append(items, reading{"name": name, "path": each.path,
			"free_gb":  oneDecimal(float64(space.Bavail*size) / 1e9),
			"total_gb": oneDecimal(float64(space.Blocks*size) / 1e9)})
	}
	sort.Slice(items, func(i, j int) bool { return items[i]["path"].(string) < items[j]["path"].(string) })
	if len(items) == 0 {
		return unknown("no filesystem found")
	}
	return reading{"state": "ok", "items": items}
}

// unescapeMount undoes /proc's octal escapes in a mount's path ("\040" for a space).
func unescapeMount(path string) string {
	if !strings.Contains(path, `\`) {
		return path
	}
	var out strings.Builder
	for i := 0; i < len(path); i++ {
		if path[i] == '\\' && i+3 < len(path) {
			if value, err := strconv.ParseUint(path[i+1:i+4], 8, 8); err == nil {
				out.WriteByte(byte(value))
				i += 3
				continue
			}
		}
		out.WriteByte(path[i])
	}
	return out.String()
}

// openFiles is the files open across the machine against the kernel's limit.
func openFiles() reading {
	fields := strings.Fields(readFile("/proc/sys/fs/file-nr"))
	if len(fields) < 3 {
		return unknown("/proc/sys/fs/file-nr unreadable")
	}
	// A kernel with no limit to speak of gives the largest 64-bit number, which no app could read exactly.
	return reading{"state": "ok", "open": number(fields[0]) - number(fields[1]), "limit": min(number(fields[2]), 1<<53)}
}

// power is a battery's charge and whether the machine is on its adapter, where it has either; a server has neither.
func power() reading {
	result := reading{"state": "ok"}
	any := false
	supplies, _ := filepath.Glob("/sys/class/power_supply/*")
	for _, supply := range supplies {
		switch readFile(supply + "/type") {
		case "Battery":
			if readFile(supply+"/present") == "0" || readFile(supply+"/scope") == "Device" {
				continue
			}
			if capacity := readFile(supply + "/capacity"); capacity != "" {
				result["battery_pct"] = number(capacity)
				result["charging"] = readFile(supply+"/status") == "Charging"
				any = true
			}
		case "Mains", "USB", "USB_C", "USB_PD":
			if online := readFile(supply + "/online"); online != "" {
				result["on_adapter"] = online == "1" || result["on_adapter"] == true
				any = true
			}
		}
	}
	if !any {
		return none()
	}
	return result
}

// thermal is the processor's temperature, the hottest of its sensors, and the fans' speeds where the machine has
// any; a virtual machine has none.
func thermal() reading {
	hottest := -1.0
	fans := []float64{}
	monitors, _ := filepath.Glob("/sys/class/hwmon/hwmon*")
	for _, monitor := range monitors {
		name := readFile(monitor + "/name")
		processor := map[string]bool{"coretemp": true, "k10temp": true, "zenpower": true, "cpu_thermal": true, "soc_thermal": true,
			"cpu-thermal": true, "rpi_cpu": true}[name]
		inputs, _ := filepath.Glob(monitor + "/temp*_input")
		for _, input := range inputs {
			if value := float64(number(readFile(input))) / 1000; processor && value > 0 && value < 150 {
				hottest = math.Max(hottest, value)
			}
		}
		speeds, _ := filepath.Glob(monitor + "/fan*_input")
		for _, speed := range speeds {
			if rpm := number(readFile(speed)); rpm > 0 {
				fans = append(fans, float64(rpm))
			}
		}
	}
	if hottest < 0 {
		zones, _ := filepath.Glob("/sys/class/thermal/thermal_zone*")
		for _, zone := range zones {
			kind := readFile(zone + "/type")
			if !strings.Contains(kind, "cpu") && !strings.Contains(kind, "x86_pkg") && !strings.Contains(kind, "soc") {
				continue
			}
			if value := float64(number(readFile(zone+"/temp"))) / 1000; value > 0 && value < 150 {
				hottest = math.Max(hottest, value)
			}
		}
	}
	if hottest < 0 && len(fans) == 0 {
		return none()
	}
	result := reading{"state": "ok"}
	if hottest >= 0 {
		result["cpu_c"] = oneDecimal(hottest)
	}
	if len(fans) > 0 {
		result["fans_rpm"] = fans
	}
	return result
}

// hardware is what this machine is: a model a person would know it by, whether it is a virtual machine, its
// processor's cores and its memory, and its distribution's own name for itself.
func hardware() reading {
	result := reading{"os": osName(), "cores": runtime.NumCPU(), "arch": runtime.GOARCH, "kernel": readFile("/proc/sys/kernel/osrelease")}
	if total := meminfo()["MemTotal"]; total > 0 {
		result["memory_gb"] = oneDecimal(float64(total) / 1e9)
	}
	virtual := virtualization()
	if virtual != "" {
		result["virtual"] = true
	}
	switch model := readFile("/proc/device-tree/model"); {
	case model != "":
		result["model"] = model // "Raspberry Pi 4 Model B Rev 1.5"
	case virtual != "":
		result["model"] = "Virtual machine"
	default:
		vendor, product := readFile("/sys/class/dmi/id/sys_vendor"), readFile("/sys/class/dmi/id/product_name")
		placeholder := func(text string) bool {
			lower := strings.ToLower(text)
			return text == "" || strings.Contains(lower, "to be filled") || strings.Contains(lower, "default string") ||
				strings.Contains(lower, "system product name") || strings.Contains(lower, "system manufacturer")
		}
		switch {
		case !placeholder(product) && !placeholder(vendor) && !strings.HasPrefix(product, vendor):
			result["model"] = strings.TrimSpace(strings.TrimSuffix(strings.TrimSuffix(vendor, " Inc."), ",") + " " + product)
		case !placeholder(product):
			result["model"] = product
		default:
			result["model"] = "Linux computer"
		}
	}
	return result
}

// virtualization is the kind of virtual machine this is ("kvm"), as systemd tells, or "" for a real one.
func virtualization() string {
	if printed, err := output(2*time.Second, "systemd-detect-virt", "--vm"); err == nil {
		if kind := strings.TrimSpace(printed); kind != "" && kind != "none" {
			return kind
		}
		return ""
	}
	if strings.Contains(readFile("/proc/cpuinfo"), " hypervisor") {
		return "vm"
	}
	return ""
}

// osName is the distribution's own name for itself, "Ubuntu 24.04.1 LTS", or "Linux".
func osName() string {
	for _, line := range strings.Split(readFile("/etc/os-release"), "\n") {
		if value, found := strings.CutPrefix(line, "PRETTY_NAME="); found {
			if name := strings.Trim(value, `"'`); name != "" {
				return name
			}
		}
	}
	return "Linux"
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

func listProcesses() map[int]process {
	found := map[int]process{}
	entries, _ := os.ReadDir("/proc")
	page := uint64(os.Getpagesize())
	for _, entry := range entries {
		pid, err := strconv.Atoi(entry.Name())
		if err != nil {
			continue
		}
		line := readFile("/proc/" + entry.Name() + "/stat")
		open, close := strings.IndexByte(line, '('), strings.LastIndexByte(line, ')')
		if open < 0 || close < open {
			continue
		}
		fields := strings.Fields(line[close+1:])
		if len(fields) < 22 {
			continue
		}
		// After the name: state is fields[0], flags fields[6], utime fields[11], stime fields[12], rss (pages) fields[21].
		name := line[open+1 : close]
		if number(fields[6])&0x00200000 != 0 { // one of the kernel's own threads, "kworker/u16:0-events": by its kind
			name, _, _ = strings.Cut(name, "/")
		}
		found[pid] = process{name: name, ticks: number(fields[11]) + number(fields[12]), resident: number(fields[21]) * page}
	}
	return found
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
		return unknown("/proc unreadable")
	}
	return reading{"state": "ok",
		"cpu":    reading{"name": topCPU, "pct": oneDecimal(topCPUValue)},
		"memory": reading{"name": topMemory, "mb": topMemoryValue / 1_048_576}}
}

// jobs is systemd's units that failed, each with how its program last ended.
func jobs() reading {
	if _, err := os.Stat("/run/systemd/system"); err != nil || !lookPath("systemctl") {
		return none() // not started by systemd: a container, or another init
	}
	printed, err := output(3*time.Second, "systemctl", "list-units", "--state=failed", "--no-legend", "--plain", "--no-pager")
	if err != nil {
		return unknown("systemctl: " + err.Error())
	}
	units := []string{}
	for _, line := range strings.Split(printed, "\n") {
		if fields := strings.Fields(line); len(fields) > 0 && strings.Contains(fields[0], ".") {
			units = append(units, fields[0])
		}
	}
	failed := []reading{}
	if len(units) > 0 {
		shown, err := output(3*time.Second, append([]string{"systemctl", "show", "--no-pager", "-p", "Id", "-p", "ExecMainStatus", "-p", "ActiveState", "--"}, units...)...)
		if err != nil {
			return unknown("systemctl: " + err.Error())
		}
		for _, block := range strings.Split(strings.TrimSpace(shown), "\n\n") {
			values := map[string]string{}
			for _, line := range strings.Split(block, "\n") {
				if name, value, found := strings.Cut(line, "="); found {
					values[name] = value
				}
			}
			if values["Id"] == "" {
				continue
			}
			exit, _ := strconv.Atoi(values["ExecMainStatus"])
			failed = append(failed, reading{"label": strings.TrimSuffix(values["Id"], ".service"), "last_exit": exit,
				"running": values["ActiveState"] == "active"})
		}
	}
	return reading{"state": "ok", "failed": failed}
}

// updates is the packages the package manager would upgrade, from the lists as the system last refreshed them (the
// helper refreshes nothing and installs nothing), and whether an installed update waits for a restart.
func updates() reading {
	result := reading{"state": "ok"}
	names := []string{}
	security := 0
	switch {
	case lookPath("apt-get"):
		result["manager"] = "apt"
		printed, err := output(90*time.Second, "apt-get", "-s", "-q", "-o", "Debug::NoLocking=true", "upgrade")
		if err != nil {
			return unknown("apt-get: " + err.Error())
		}
		for _, line := range strings.Split(printed, "\n") {
			if fields := strings.Fields(line); len(fields) > 1 && fields[0] == "Inst" {
				names = append(names, fields[1])
				if strings.Contains(line, "-security") {
					security++
				}
			}
		}
	case lookPath("dnf"):
		result["manager"] = "dnf"
		printed, err := output(90*time.Second, "dnf", "-q", "check-update")
		var ended *exec.ExitError
		if err != nil && !(errors.As(err, &ended) && ended.ExitCode() == 100) {
			return unknown("dnf: " + err.Error())
		}
		for _, line := range strings.Split(printed, "\n") {
			if fields := strings.Fields(line); len(fields) == 3 && strings.Contains(fields[0], ".") && !strings.HasPrefix(line, " ") {
				names = append(names, strings.SplitN(fields[0], ".", 2)[0])
			}
		}
	default:
		return none()
	}
	result["count"] = len(names)
	result["security"] = security
	if len(names) > 30 {
		names = names[:30]
	}
	result["names"] = names
	if _, err := os.Stat("/var/run/reboot-required"); err == nil {
		result["reboot_required"] = true
	} else if lookPath("needs-restarting") {
		var ended *exec.ExitError
		if err := runTool(30*time.Second, nil, "needs-restarting", "-r"); errors.As(err, &ended) && ended.ExitCode() == 1 {
			result["reboot_required"] = true
		}
	}
	result["checked"] = iso(time.Now())
	return result
}

func lookPath(tool string) bool {
	_, err := exec.LookPath(tool)
	return err == nil
}

const defaultRestartTool = "systemctl reboot"

// canRestart says whether Restart can work here: systemd's tool is there and the helper runs as root, as systemd
// starts it. A check's stand-in tool counts as it is.
func canRestart() bool {
	tool := splitTool(*restartTool)
	if len(tool) == 0 || !lookPath(tool[0]) {
		return false
	}
	return *restartTool != defaultRestartTool || os.Geteuid() == 0
}
