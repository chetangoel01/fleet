package main

import (
	"cmp"
	"errors"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
)

// installedHelperFile is the running helper's file where it is the one install.ps1 put in Fleet's folder in Program
// Files and it runs elevated, as its startup task runs it; else "".
func installedHelperFile() string {
	running, err := os.Executable()
	if err != nil {
		return ""
	}
	installed := filepath.Join(cmp.Or(os.Getenv("ProgramFiles"), `C:\Program Files`), "Fleet", "fleetd.exe")
	if !strings.EqualFold(filepath.Clean(running), installed) || !systemRestarts() {
		return ""
	}
	return running
}

func newFileFor(target string) string { return strings.TrimSuffix(target, ".exe") + ".new.exe" }

// swapIn puts the new helper in the old one's place. Windows does not let a running program's file be replaced, but it
// lets it be renamed: the running one becomes fleetd.old.exe, which the next update, or the installer, deletes.
func swapIn(fresh, target string) error {
	old := strings.TrimSuffix(target, ".exe") + ".old.exe"
	os.Remove(old)
	if err := os.Rename(target, old); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	if err := os.Rename(fresh, target); err != nil {
		os.Rename(old, target)
		return err
	}
	return nil
}

// startAgain leaves, once a PowerShell of its own is on its way to start the helper's startup task again, two seconds
// later, when this helper has let its ports go: the task runs fleetd.exe, which is now the new helper.
func startAgain(string) {
	const (
		detached         = 0x00000008 // DETACHED_PROCESS
		newProcessGroup  = 0x00000200 // CREATE_NEW_PROCESS_GROUP
		breakawayFromJob = 0x01000000 // CREATE_BREAKAWAY_FROM_JOB: not ended with the task that started this helper
	)
	start := func(flags uint32) error {
		command := exec.Command("powershell.exe", "-NoProfile", "-NonInteractive", "-Command",
			"Start-Sleep -Seconds 2; Start-ScheduledTask -TaskName 'Fleet helper'")
		command.SysProcAttr = &syscall.SysProcAttr{CreationFlags: flags, HideWindow: true}
		return command.Start()
	}
	// A job that does not let its processes break away refuses the flag: then without it.
	if err := start(detached | newProcessGroup | breakawayFromJob); err != nil {
		if err := start(detached | newProcessGroup); err != nil {
			log.Printf("could not have the startup task start the new helper: %v", err)
		}
	}
	os.Exit(0)
}
