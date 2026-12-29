//go:build windows

// What a Windows PC says of itself, from the system's own calls (kernel32, ntdll, iphlpapi), its registry and Windows
// Update. Read as the system account, as install.ps1's task starts the helper, though nothing here needs more than
// reading.

package main

import (
	"cmp"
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
	"unsafe"
)

var (
	kernel32 = syscall.NewLazyDLL("kernel32.dll")
	ntdll    = syscall.NewLazyDLL("ntdll.dll")
	iphlpapi = syscall.NewLazyDLL("iphlpapi.dll")

	getSystemTimes           = kernel32.NewProc("GetSystemTimes")
	getTickCount64           = kernel32.NewProc("GetTickCount64")
	globalMemoryStatusEx     = kernel32.NewProc("GlobalMemoryStatusEx")
	getLogicalDrives         = kernel32.NewProc("GetLogicalDrives")
	getDriveType             = kernel32.NewProc("GetDriveTypeW")
	getDiskFreeSpaceEx       = kernel32.NewProc("GetDiskFreeSpaceExW")
	getVolumeInformation     = kernel32.NewProc("GetVolumeInformationW")
	getSystemPowerStatus     = kernel32.NewProc("GetSystemPowerStatus")
	processMemoryInfo        = kernel32.NewProc("K32GetProcessMemoryInfo")
	ntQuerySystemInformation = ntdll.NewProc("NtQuerySystemInformation")
	getIfTable2              = iphlpapi.NewProc("GetIfTable2")
	freeMibTable             = iphlpapi.NewProc("FreeMibTable")
	getBestInterface         = iphlpapi.NewProc("GetBestInterface")
)

// clockTicks is the unit of a process's CPU time on Windows: 100 ns, ten million a second.
const clockTicks = 10_000_000

// defaultRestartTool is Windows's own restart, at once: Fleet's iPhone app asked first.
const defaultRestartTool = "shutdown /r /t 0"

// systemRestarts says whether Windows lets the helper restart it: it runs elevated, as the system account does.
func systemRestarts() bool {
	token, err := syscall.OpenCurrentProcessToken()
	if err != nil {
		return false
	}
	defer token.Close()
	var elevated, size uint32
	const tokenElevation = 20
	err = syscall.GetTokenInformation(token, tokenElevation, (*byte)(unsafe.Pointer(&elevated)), uint32(unsafe.Sizeof(elevated)), &size)
	return err == nil && elevated != 0
}

func call(proc *syscall.LazyProc, args ...uintptr) (uintptr, bool) {
	if proc.Find() != nil {
		return 0, false
	}
	result, _, _ := proc.Call(args...)
	return result, true
}

func filetime(low, high uint32) uint64 { return uint64(high)<<32 | uint64(low) }

// readCounts is each core's busy and total time (ntdll's per-processor times, or the machine's as one where that
// cannot be read), and the bytes the PC's own network adapters moved: hardware ones, which leaves out loopback,
// Tailscale's adapter (its traffic crosses a real one as well) and virtual switches.
func readCounts() counts {
	result := counts{at: time.Now()}
	// SYSTEM_PROCESSOR_PERFORMANCE_INFORMATION: idle, kernel (idle included), user, DPC and interrupt times, a count.
	type perCore struct {
		idle, kernel, user, dpc, interrupt int64
		count                              uint32
		_                                  uint32
	}
	cores := make([]perCore, runtime.NumCPU())
	var size uint32
	const systemProcessorPerformanceInformation = 8
	status, ok := call(ntQuerySystemInformation, systemProcessorPerformanceInformation, uintptr(unsafe.Pointer(&cores[0])),
		uintptr(len(cores))*unsafe.Sizeof(cores[0]), uintptr(unsafe.Pointer(&size)))
	if ok && status == 0 && size > 0 {
		for _, core := range cores[:int(size/uint32(unsafe.Sizeof(cores[0])))] {
			total := uint64(core.kernel + core.user)
			result.cores = append(result.cores, coreTimes{busy: total - min(uint64(core.idle), total), total: total})
		}
	} else {
		var idle, kernel, user syscall.Filetime
		if done, ok := call(getSystemTimes, uintptr(unsafe.Pointer(&idle)), uintptr(unsafe.Pointer(&kernel)), uintptr(unsafe.Pointer(&user))); ok && done != 0 {
			total := filetime(kernel.LowDateTime, kernel.HighDateTime) + filetime(user.LowDateTime, user.HighDateTime)
			busy := total - min(filetime(idle.LowDateTime, idle.HighDateTime), total)
			result.cores = []coreTimes{{busy: busy, total: total}}
		}
	}
	for _, adapter := range adapters() {
		if adapter.hardware && adapter.up {
			result.received += adapter.received
			result.sent += adapter.sent
		}
	}
	return result
}

type adapter struct {
	index          uint32
	kind           uint32 // IANA ifType: 6 Ethernet, 71 Wi-Fi
	hardware, up   bool
	received, sent uint64
}

// adapters reads iphlpapi's table of network adapters (MIB_IF_TABLE2), each row a MIB_IF_ROW2 of 1352 bytes, at the
// offsets Windows's headers give it.
func adapters() []adapter {
	var table *uint32 // MIB_IF_TABLE2: the count of rows, then the rows from offset 8
	if result, ok := call(getIfTable2, uintptr(unsafe.Pointer(&table))); !ok || result != 0 || table == nil {
		return nil
	}
	defer call(freeMibTable, uintptr(unsafe.Pointer(table)))
	const rowSize = 1352
	count := int(*table)
	found := make([]adapter, 0, count)
	for i := 0; i < count; i++ {
		row := unsafe.Slice((*byte)(unsafe.Add(unsafe.Pointer(table), 8+i*rowSize)), rowSize)
		u32 := func(at int) uint32 { return *(*uint32)(unsafe.Pointer(&row[at])) }
		u64 := func(at int) uint64 { return *(*uint64)(unsafe.Pointer(&row[at])) }
		found = append(found, adapter{index: u32(8), kind: u32(1128), hardware: row[1152]&1 != 0, up: u32(1156) == 1,
			received: u64(1208), sent: u64(1280)})
	}
	return found
}

// networkPlace is the adapter the way to the internet goes out of, what kind it is, its address and its network.
func networkPlace() reading {
	place := reading{}
	var index uint32
	if result, ok := call(getBestInterface, uintptr(0x01010101), uintptr(unsafe.Pointer(&index))); !ok || result != 0 {
		return place
	}
	each, err := net.InterfaceByIndex(int(index))
	if err != nil {
		return place
	}
	place["interface"] = each.Name
	place["kind"] = "Ethernet"
	for _, adapter := range adapters() {
		if adapter.index == index && adapter.kind == 71 {
			place["kind"] = "Wi-Fi"
		}
	}
	addresses, _ := each.Addrs()
	for _, address := range addresses {
		if network, ok := address.(*net.IPNet); ok && network.IP.To4() != nil {
			place["address"] = network.IP.String()
			ones, _ := network.Mask.Size()
			place["subnet"] = fmt.Sprintf("%s/%d", network.IP.Mask(network.Mask).String(), ones)
			break
		}
	}
	return place
}

func uptimeSeconds() (int64, bool) {
	milliseconds, ok := call(getTickCount64)
	return int64(milliseconds / 1000), ok
}

// MEMORYSTATUSEX
type memoryStatus struct {
	length, load                                   uint32
	totalPhys, availPhys, totalPage, availPage     uint64
	totalVirtual, availVirtual, availExtendVirtual uint64
}

func readMemory() (memoryStatus, bool) {
	status := memoryStatus{length: uint32(unsafe.Sizeof(memoryStatus{}))}
	done, ok := call(globalMemoryStatusEx, uintptr(unsafe.Pointer(&status)))
	return status, ok && done != 0 && status.totalPhys > 0
}

func memoryUsedPct() (float64, bool) {
	status, ok := readMemory()
	if !ok {
		return 0, false
	}
	return math.Round(float64(status.totalPhys-min(status.availPhys, status.totalPhys)) / float64(status.totalPhys) * 100), true
}

// memory is the share in use and the share still free, and the page file's use: the commit limit beyond the memory
// itself, and what is committed beyond what is in memory.
func memory() reading {
	status, ok := readMemory()
	if !ok {
		return unknown("GlobalMemoryStatusEx failed")
	}
	used, _ := memoryUsedPct()
	swapTotal := status.totalPage - min(status.totalPhys, status.totalPage)
	committed := status.totalPage - min(status.availPage, status.totalPage)
	inMemory := status.totalPhys - min(status.availPhys, status.totalPhys)
	swapUsed := committed - min(inMemory, committed)
	return reading{"state": "ok", "used_pct": used, "free_pct": math.Round(float64(status.availPhys) / float64(status.totalPhys) * 100),
		"swap_used_mb": min(swapUsed, swapTotal) / 1_048_576, "swap_total_mb": swapTotal / 1_048_576,
		"total_gb": oneDecimal(float64(status.totalPhys) / 1e9)}
}

// disks is each fixed drive by its letter: the system's (usually C:) as "System", the others by their label.
func disks() reading {
	mask, ok := call(getLogicalDrives)
	if !ok || mask == 0 {
		return unknown("GetLogicalDrives failed")
	}
	system := strings.ToUpper(strings.TrimSuffix(os.Getenv("SystemDrive"), `\`))
	items := []reading{}
	for letter := 'A'; letter <= 'Z'; letter++ {
		if mask&(1<<uint(letter-'A')) == 0 {
			continue
		}
		root := string(letter) + `:\`
		path, _ := syscall.UTF16PtrFromString(root)
		const driveFixed = 3
		if kind, _ := call(getDriveType, uintptr(unsafe.Pointer(path))); kind != driveFixed {
			continue
		}
		var available, total, free uint64
		if done, _ := call(getDiskFreeSpaceEx, uintptr(unsafe.Pointer(path)), uintptr(unsafe.Pointer(&available)),
			uintptr(unsafe.Pointer(&total)), uintptr(unsafe.Pointer(&free))); done == 0 || total == 0 {
			continue
		}
		name := ""
		if string(letter)+":" == system {
			name = "System"
		} else {
			label := make([]uint16, 261)
			if done, _ := call(getVolumeInformation, uintptr(unsafe.Pointer(path)), uintptr(unsafe.Pointer(&label[0])), uintptr(len(label)),
				0, 0, 0, 0, 0); done != 0 {
				name = syscall.UTF16ToString(label)
			}
			if name == "" {
				name = "Drive " + string(letter)
			}
		}
		items = append(items, reading{"name": name, "path": root,
			"free_gb": oneDecimal(float64(available) / 1e9), "total_gb": oneDecimal(float64(total) / 1e9)})
	}
	if len(items) == 0 {
		return unknown("no fixed drive found")
	}
	sort.Slice(items, func(i, j int) bool { return items[i]["path"].(string) < items[j]["path"].(string) })
	return reading{"state": "ok", "items": items}
}

// openFiles: Windows has handles where Linux has open files, and no limit across the machine to measure them by.
func openFiles() reading { return none() }

// power is a battery's charge and whether the PC is on its adapter, where it has a battery; a desktop has none.
func power() reading {
	var status struct {
		acLine, flag, percent, saver byte
		lifeTime, fullLifeTime       uint32
	}
	if done, ok := call(getSystemPowerStatus, uintptr(unsafe.Pointer(&status))); !ok || done == 0 {
		return unknown("GetSystemPowerStatus failed")
	}
	const noBattery, unknownStatus = 128, 255
	if status.flag&noBattery != 0 || status.flag == unknownStatus || status.percent > 100 {
		return none()
	}
	return reading{"state": "ok", "battery_pct": int(status.percent), "charging": status.flag&8 != 0, "on_adapter": status.acLine == 1}
}

// thermal: Windows gives a processor's temperature only to drivers, and through WMI on some machines only, so the
// helper leaves it out rather than show a number that is not the processor's.
func thermal() reading { return none() }

// registryText is a text value under HKEY_LOCAL_MACHINE, or "".
func registryText(key, name string) string {
	path, _ := syscall.UTF16PtrFromString(key)
	var handle syscall.Handle
	if syscall.RegOpenKeyEx(syscall.HKEY_LOCAL_MACHINE, path, 0, syscall.KEY_READ|syscall.KEY_WOW64_64KEY, &handle) != nil {
		return ""
	}
	defer syscall.RegCloseKey(handle)
	value, _ := syscall.UTF16PtrFromString(name)
	var kind, size uint32
	if syscall.RegQueryValueEx(handle, value, nil, &kind, nil, &size) != nil || size == 0 || (kind != syscall.REG_SZ && kind != syscall.REG_EXPAND_SZ) {
		return ""
	}
	buffer := make([]uint16, size/2+1)
	if syscall.RegQueryValueEx(handle, value, nil, &kind, (*byte)(unsafe.Pointer(&buffer[0])), &size) != nil {
		return ""
	}
	return strings.TrimSpace(syscall.UTF16ToString(buffer))
}

func registryKeyExists(key string) bool {
	path, _ := syscall.UTF16PtrFromString(key)
	var handle syscall.Handle
	if syscall.RegOpenKeyEx(syscall.HKEY_LOCAL_MACHINE, path, 0, syscall.KEY_READ|syscall.KEY_WOW64_64KEY, &handle) != nil {
		return false
	}
	syscall.RegCloseKey(handle)
	return true
}

const currentVersion = `SOFTWARE\Microsoft\Windows NT\CurrentVersion`

// osName is Windows's name for itself with its release, "Windows 11 Pro 23H2". Windows 11 still calls itself
// "Windows 10" in the registry; its build, from 22000, tells it apart.
func osName() string {
	name := registryText(currentVersion, "ProductName")
	if name == "" {
		return "Windows"
	}
	if build, _ := strconv.Atoi(registryText(currentVersion, "CurrentBuildNumber")); build >= 22000 {
		name = strings.Replace(name, "Windows 10", "Windows 11", 1)
	}
	if release := registryText(currentVersion, "DisplayVersion"); release != "" {
		name += " " + release
	}
	return name
}

// hardware is what this PC is: its maker's name for it from the firmware, whether it is a virtual machine, its
// processor's cores, its memory and its Windows.
func hardware() reading {
	build := registryText(currentVersion, "CurrentBuildNumber")
	result := reading{"os": osName(), "cores": runtime.NumCPU(), "arch": runtime.GOARCH}
	if build != "" {
		result["kernel"] = "10.0." + build
	}
	if status, ok := readMemory(); ok {
		result["memory_gb"] = oneDecimal(float64(status.totalPhys) / 1e9)
	}
	const bios = `HARDWARE\DESCRIPTION\System\BIOS`
	vendor, product := registryText(bios, "SystemManufacturer"), registryText(bios, "SystemProductName")
	both := strings.ToLower(vendor + " " + product)
	for _, sign := range []string{"virtual machine", "vmware", "virtualbox", "qemu", "kvm", "xen", "parallels", "bochs", "utm"} {
		if strings.Contains(both, sign) {
			result["virtual"] = true
			result["model"] = "Virtual machine"
			return result
		}
	}
	placeholder := func(text string) bool {
		lower := strings.ToLower(text)
		return text == "" || strings.Contains(lower, "to be filled") || strings.Contains(lower, "default string") ||
			strings.Contains(lower, "system product name") || strings.Contains(lower, "system manufacturer")
	}
	switch {
	case !placeholder(product) && !placeholder(vendor) && !strings.HasPrefix(strings.ToLower(product), strings.ToLower(vendor)):
		result["model"] = strings.TrimSpace(strings.TrimSuffix(strings.TrimSuffix(vendor, " Inc."), ",") + " " + product)
	case !placeholder(product):
		result["model"] = product
	default:
		result["model"] = "Windows PC"
	}
	return result
}

// listProcesses is every process's name (its program, without ".exe"), CPU time (in 100 ns) and working set, by its
// id. The system account can open nearly all of them; one it cannot still counts, with no time.
func listProcesses() map[int]process {
	found := map[int]process{}
	snapshot, err := syscall.CreateToolhelp32Snapshot(syscall.TH32CS_SNAPPROCESS, 0)
	if err != nil {
		return found
	}
	defer syscall.CloseHandle(snapshot)
	var entry syscall.ProcessEntry32
	entry.Size = uint32(unsafe.Sizeof(entry))
	const queryLimited = 0x1000 // PROCESS_QUERY_LIMITED_INFORMATION
	for err = syscall.Process32First(snapshot, &entry); err == nil; err = syscall.Process32Next(snapshot, &entry) {
		pid := int(entry.ProcessID)
		if pid == 0 {
			continue // the idle process, whose time is the cores' idle time
		}
		name := strings.TrimSuffix(syscall.UTF16ToString(entry.ExeFile[:]), ".exe")
		each := process{name: name}
		if handle, err := syscall.OpenProcess(queryLimited, false, uint32(pid)); err == nil {
			var creation, exit, kernel, user syscall.Filetime
			if syscall.GetProcessTimes(handle, &creation, &exit, &kernel, &user) == nil {
				each.ticks = filetime(kernel.LowDateTime, kernel.HighDateTime) + filetime(user.LowDateTime, user.HighDateTime)
			}
			// PROCESS_MEMORY_COUNTERS: its size, page faults, then sizes, the working set second.
			var counters struct {
				size, faults               uint32
				peakWorkingSet, workingSet uintptr
				rest                       [6]uintptr
			}
			counters.size = uint32(unsafe.Sizeof(counters))
			if done, _ := call(processMemoryInfo, uintptr(handle), uintptr(unsafe.Pointer(&counters)), uintptr(counters.size)); done != 0 {
				each.resident = uint64(counters.workingSet)
			}
			syscall.CloseHandle(handle)
		}
		found[pid] = each
	}
	return found
}

// jobs: Windows has services where Linux has systemd's units, and no record of one that failed apart from those set
// to start with it; the helper leaves them out for now.
func jobs() reading { return none() }

// updateSearch asks Windows Update for what it already knows waits (Online false: from what Windows last fetched, so
// the helper fetches nothing and installs nothing), one line for each, security updates marked, and whether an
// installed one waits for a restart.
const updateSearch = `$ErrorActionPreference = 'Stop'
$tab = [char]9
$session = New-Object -ComObject Microsoft.Update.Session
$searcher = $session.CreateUpdateSearcher()
$searcher.Online = $false
$found = $searcher.Search("IsInstalled=0 and IsHidden=0 and Type='Software'")
foreach ($update in $found.Updates) {
  $security = 0
  foreach ($category in $update.Categories) { if ($category.CategoryID -eq '0fa1201d-4330-4fa8-8ae9-b877473b6441') { $security = 1 } }
  "update$tab$security$tab$($update.Title)"
}
"restart$tab$([int](New-Object -ComObject Microsoft.Update.SystemInfo).RebootRequired)"
`

// updates is Windows Update's waiting updates and whether one waits for a restart.
func updates() reading {
	shell := filepath.Join(cmp.Or(os.Getenv("SystemRoot"), `C:\Windows`), `System32\WindowsPowerShell\v1.0\powershell.exe`)
	if _, err := os.Stat(shell); err != nil {
		return none()
	}
	printed, err := output(5*time.Minute, shell, "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-Command", updateSearch)
	if err != nil {
		return unknown("Windows Update: " + firstLine(printed, err))
	}
	result := reading{"state": "ok", "manager": "Windows Update"}
	names := []string{}
	security := 0
	for _, line := range strings.Split(printed, "\n") {
		fields := strings.SplitN(strings.TrimRight(line, "\r"), "\t", 3)
		switch {
		case len(fields) == 3 && fields[0] == "update":
			names = append(names, fields[2])
			if fields[1] == "1" {
				security++
			}
		case len(fields) == 2 && fields[0] == "restart" && fields[1] == "1":
			result["reboot_required"] = true
		}
	}
	if registryKeyExists(`SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired`) {
		result["reboot_required"] = true
	}
	result["count"] = len(names)
	result["security"] = security
	if len(names) > 30 {
		names = names[:30]
	}
	result["names"] = names
	result["checked"] = iso(time.Now())
	return result
}

// firstLine is the first line a tool printed, or its error where it printed none.
func firstLine(printed string, err error) string {
	if line, _, _ := strings.Cut(strings.TrimSpace(printed), "\n"); line != "" {
		return strings.TrimSpace(line)
	}
	var ended *exec.ExitError
	if errors.As(err, &ended) {
		return fmt.Sprintf("ended with %d", ended.ExitCode())
	}
	return err.Error()
}
