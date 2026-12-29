//go:build !linux && !windows

// Systems the helper does not read (it is for Linux and Windows; a Mac has its own helper): every reading says so,
// and the rest (the server, the key, Tailscale, the containers) works as elsewhere, which is what the apps' tests use
// on a Mac.

package main

import (
	"runtime"
	"time"
)

const notRead = "not read on this system"

// clockTicks is the unit of a process's CPU time, which nothing here reads.
const clockTicks = 100

const defaultRestartTool = "shutdown -r now"

func readCounts() counts             { return counts{at: time.Now()} }
func networkPlace() reading          { return reading{} }
func uptimeSeconds() (int64, bool)   { return 0, false }
func memoryUsedPct() (float64, bool) { return 0, false }
func memory() reading                { return unknown(notRead) }
func disks() reading                 { return unknown(notRead) }
func openFiles() reading             { return unknown(notRead) }
func power() reading                 { return unknown(notRead) }
func thermal() reading               { return unknown(notRead) }
func jobs() reading                  { return none() }
func updates() reading               { return none() }
func systemRestarts() bool           { return false }
func listProcesses() map[int]process { return nil }
func hardware() reading              { return reading{"cores": runtime.NumCPU(), "arch": runtime.GOARCH} }
