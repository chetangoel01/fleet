//go:build linux

package main

import (
	"bytes"
	"encoding/xml"
	"log"
	"os"
	"path/filepath"
	"strconv"
)

// avahiServices is where avahi reads the services it tells the network of; the unit lets the helper write there
// alone of /etc (fleetd.service's ReadWritePaths), and install.sh --remove takes the file away.
var avahiServices = "/etc/avahi/services"

// advertise tells the home network where to find this machine: through avahi where it runs, which every Raspberry Pi
// and most Linux desktops have, and otherwise by answering itself.
func advertise(port int, print string) {
	s := newFleetService(port, print)
	if _, err := os.Stat("/run/avahi-daemon/socket"); err == nil {
		if err := writeAvahiService(s); err == nil {
			log.Printf("avahi tells the home network where to find this machine")
			// Taken away as the helper stops, so avahi says it is gone; written again at the next start.
			onStop(func() { os.Remove(filepath.Join(avahiServices, "fleet.service")) })
			return
		} else {
			log.Printf("cannot give avahi Fleet's service: %v", err)
		}
	}
	respond(s)
}

func writeAvahiService(s fleetService) error {
	var b bytes.Buffer
	b.WriteString("<?xml version=\"1.0\" standalone='no'?>\n<!DOCTYPE service-group SYSTEM \"avahi-service.dtd\">\n")
	b.WriteString("<!-- Fleet's helper (fleetd), so Fleet on an iPhone finds this machine. fleetd writes this file. -->\n")
	b.WriteString("<service-group>\n  <name replace-wildcards=\"yes\">%h</name>\n  <service>\n    <type>_fleet._tcp</type>\n")
	b.WriteString("    <port>" + strconv.Itoa(s.port) + "</port>\n")
	for _, entry := range s.txt {
		b.WriteString("    <txt-record>")
		xml.EscapeText(&b, []byte(entry))
		b.WriteString("</txt-record>\n")
	}
	b.WriteString("  </service>\n</service-group>\n")
	path := filepath.Join(avahiServices, "fleet.service")
	if now, err := os.ReadFile(path); err == nil && bytes.Equal(now, b.Bytes()) {
		return nil
	}
	if err := os.WriteFile(path+".new", b.Bytes(), 0o644); err != nil {
		return err
	}
	return os.Rename(path+".new", path)
}
