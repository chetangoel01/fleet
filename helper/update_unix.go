//go:build !windows

package main

import (
	"log"
	"os"
	"path/filepath"
	"runtime"
	"syscall"
)

// installedPath is where install.sh puts the helper and its service runs it from: a folder of its own, which the
// service may write to (fleetd.service), so an update can put a new helper beside it and rename it into its place.
// /usr/local/bin/fleetd leads there, for `sudo fleetd --pair` and the rest.
const installedPath = "/usr/local/lib/fleetd/fleetd"

// installedHelperFile is the running helper's file where it is the installed one and its folder can be written to,
// else "": a helper put in by an installer from before updates (/usr/local/bin/fleetd, under a service that keeps
// /usr read-only) takes none until it is installed again.
func installedHelperFile() string {
	if runtime.GOOS != "linux" {
		return ""
	}
	running, err := os.Executable()
	if err != nil {
		return ""
	}
	if resolved, err := filepath.EvalSymlinks(running); err == nil {
		running = resolved
	}
	const writable = 2 // W_OK
	if running != installedPath || syscall.Access(filepath.Dir(running), writable) != nil {
		return ""
	}
	return running
}

// newFileFor is where the new helper is written before it takes the old one's place: beside it, so the rename is one step.
func newFileFor(target string) string { return target + ".new" }

// swapIn renames the new helper over the old one. The running helper goes on from the old file until it starts again.
func swapIn(fresh, target string) error { return os.Rename(fresh, target) }

// startAgain runs the new helper in this process's place, with the same arguments and environment: the same process to
// systemd, answering again within a second. Should that fail, the helper leaves, and systemd starts it again.
func startAgain(target string) {
	err := syscall.Exec(target, os.Args, os.Environ())
	log.Printf("could not start the new helper (%v); leaving, for the system to start it again", err)
	os.Exit(1)
}
