//go:build !linux

// The systems the helper does not read yet (Windows is next): every reading says so, and the rest (the server, the
// key, Tailscale, the containers) works as on Linux.

package main

import (
	"runtime"
	"time"
)

const notYet = "not read on this system yet"

func readCounts() counts             { return counts{at: time.Now()} }
func readProcesses() processTimes    { return processTimes{at: time.Now()} }
func networkPlace() reading          { return reading{} }
func uptimeSeconds() (int64, bool)   { return 0, false }
func memoryUsedPct() (float64, bool) { return 0, false }
func memory() reading                { return unknown(notYet) }
func disks() reading                 { return unknown(notYet) }
func openFiles() reading             { return unknown(notYet) }
func power() reading                 { return unknown(notYet) }
func thermal() reading               { return unknown(notYet) }
func busiest() reading               { return unknown(notYet) }
func jobs() reading                  { return none() }
func updates() reading               { return none() }
func canRestart() bool               { return false }
func hardware() reading              { return reading{"cores": runtime.NumCPU(), "arch": runtime.GOARCH} }

type processTimes struct {
	at    time.Time
	ticks map[int]uint64
}
