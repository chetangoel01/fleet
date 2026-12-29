package main

import (
	"cmp"
	"errors"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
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

// startAgain asks Task Scheduler for another run of the helper's startup task, then leaves. install.ps1 has the task
// queue a run asked for while one is under way (MultipleInstances Queue), so the run starts once this helper has gone
// and let its ports go, and runs fleetd.exe, which is now the new helper. Nothing this helper starts has to outlive
// it: on 2026-12-29, with a detached PowerShell left to start the task two seconds later, the helper did not come back
// (CI on Windows Server 2025), as a task's processes may end with it. Should the ask fail, the helper leaves with a
// failure, and the task's restart on failure starts it again a minute later.
func startAgain(string) {
	schtasks := filepath.Join(cmp.Or(os.Getenv("SystemRoot"), `C:\Windows`), "System32", "schtasks.exe")
	if output, err := exec.Command(schtasks, "/Run", "/TN", "Fleet helper").CombinedOutput(); err != nil {
		log.Printf("could not ask for the startup task again: %v: %s", err, output)
		os.Exit(1)
	}
	os.Exit(0)
}
