//go:build !linux && !windows

package main

import "log"

// advertise is not done on other systems: a Mac has its own helper, and this one runs there only for the apps' tests,
// which give the phone the address in place of Bonjour.
func advertise(port int, print string) {
	log.Printf("not telling the home network of this machine on this system")
}
