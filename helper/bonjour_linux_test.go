//go:build linux

package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestAvahiService(t *testing.T) {
	avahiServices = t.TempDir()
	s := fleetService{instance: "pi", port: 4792, txt: []string{"v=1", "kind=linux", "id=0123456789abcdef", "model=Raspberry Pi 4 Model B <Rev 1.5>"}}
	if err := writeAvahiService(s); err != nil {
		t.Fatal(err)
	}
	data, _ := os.ReadFile(filepath.Join(avahiServices, "fleet.service"))
	for _, want := range []string{"<type>_fleet._tcp</type>", "<port>4792</port>", "<txt-record>id=0123456789abcdef</txt-record>",
		"<txt-record>model=Raspberry Pi 4 Model B &lt;Rev 1.5&gt;</txt-record>", "<name replace-wildcards=\"yes\">%h</name>"} {
		if !strings.Contains(string(data), want) {
			t.Errorf("fleet.service has no %s:\n%s", want, data)
		}
	}
}
