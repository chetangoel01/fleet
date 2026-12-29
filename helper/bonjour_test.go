package main

import (
	"encoding/binary"
	"maps"
	"net"
	"slices"
	"testing"
)

// query is a question as a phone's Bonjour asks it, the name given once and pointed to after.
func query(kind uint16, labels ...string) []byte {
	b := make([]byte, 12)
	binary.BigEndian.PutUint16(b[4:], 1)
	b = appendName(b, labels)
	b = binary.BigEndian.AppendUint16(b, kind)
	return binary.BigEndian.AppendUint16(b, 0x8001) // with the "answer me directly" bit, which is answered to all
}

// records reads a reply's answers and extras as (name, type) pairs, and the TXT strings.
func records(t *testing.T, reply []byte) ([]string, []string) {
	t.Helper()
	count := int(binary.BigEndian.Uint16(reply[6:])) + int(binary.BigEndian.Uint16(reply[8:])) + int(binary.BigEndian.Uint16(reply[10:]))
	var seen, txt []string
	at := 12
	for range count {
		name, end, ok := readName(reply, at)
		if !ok {
			t.Fatalf("an unreadable record at %d", at)
		}
		kind, length := binary.BigEndian.Uint16(reply[end:]), int(binary.BigEndian.Uint16(reply[end+8:]))
		data := reply[end+10 : end+10+length]
		seen = append(seen, joinName(name)+" "+map[uint16]string{typeA: "A", typePTR: "PTR", typeTXT: "TXT", typeSRV: "SRV"}[kind])
		if kind == typeTXT {
			for i := 0; i < len(data); i += 1 + int(data[i]) {
				txt = append(txt, string(data[i+1:i+1+int(data[i])]))
			}
		}
		at = end + 10 + length
	}
	return seen, txt
}

func joinName(labels []string) string {
	name := ""
	for _, label := range labels {
		name += label + "."
	}
	return name
}

func TestBonjourAnswers(t *testing.T) {
	s := fleetService{instance: "vps", port: 4792, txt: []string{"v=1", "kind=linux", "id=0123456789abcdef"}}
	home := []net.IP{net.IPv4(192, 168, 1, 20)}

	seen, txt := records(t, s.answer(query(typePTR, "_fleet", "_tcp", "local"), home))
	want := []string{"_fleet._tcp.local. PTR", "vps._fleet._tcp.local. SRV", "vps._fleet._tcp.local. TXT", "vps.local. A"}
	if !slices.Equal(seen, want) || !slices.Equal(txt, s.txt) {
		t.Fatalf("browsing for Fleet: %v %v", seen, txt)
	}
	if seen, _ := records(t, s.answer(query(typeA, "VPS", "local"), home)); !slices.Equal(seen, []string{"vps.local. A"}) {
		t.Fatalf("this machine's address, asked in capitals: %v", seen)
	}
	if seen, _ := records(t, s.answer(query(typeSRV, "vps", "_fleet", "_tcp", "local"), home)); !slices.Equal(seen, []string{"vps._fleet._tcp.local. SRV", "vps.local. A"}) {
		t.Fatalf("where the service is: %v", seen)
	}
	if reply := s.answer(query(typePTR, "_airplay", "_tcp", "local"), home); reply != nil {
		t.Fatal("answered a question about another service")
	}
	// A reply heard from another device is not answered.
	heard := query(typePTR, "_fleet", "_tcp", "local")
	heard[2] = 0x84
	if s.answer(heard, home) != nil {
		t.Fatal("answered a reply")
	}
	// A name pointing back at itself is not followed for ever.
	loop := append(make([]byte, 12), 0xc0, 12, 0, 12, 0, 1)
	binary.BigEndian.PutUint16(loop[4:], 1)
	if s.answer(loop, home) != nil {
		t.Fatal("answered a question whose name never ends")
	}
}

// lifetimes reads how long a reply lets each record be kept, by its (name, type) as records gives them.
func lifetimes(t *testing.T, reply []byte) map[string]uint32 {
	t.Helper()
	count := int(binary.BigEndian.Uint16(reply[6:])) + int(binary.BigEndian.Uint16(reply[10:]))
	kept := map[string]uint32{}
	at := 12
	for range count {
		name, end, ok := readName(reply, at)
		if !ok {
			t.Fatalf("an unreadable record at %d", at)
		}
		kind, length := binary.BigEndian.Uint16(reply[end:]), int(binary.BigEndian.Uint16(reply[end+8:]))
		kept[joinName(name)+" "+map[uint16]string{typeA: "A", typePTR: "PTR", typeTXT: "TXT", typeSRV: "SRV"}[kind]] = binary.BigEndian.Uint32(reply[end+4:])
		at = end + 10 + length
	}
	return kept
}

// As the helper stops it says every record it announced again, with no time left, so a phone drops this machine at
// once; seen on 2026-12-29, a Linux machine whose helper was taken off stayed listed on the home network for an hour.
func TestBonjourFarewell(t *testing.T) {
	s := fleetService{instance: "vps", port: 4792, txt: []string{"v=1", "kind=linux"}}
	home := []net.IP{net.IPv4(192, 168, 1, 20)}
	hello, bye := lifetimes(t, s.announcement(home)), lifetimes(t, s.farewell(home))
	want := map[string]uint32{"_fleet._tcp.local. PTR": 4500, "vps._fleet._tcp.local. SRV": 120, "vps._fleet._tcp.local. TXT": 4500, "vps.local. A": 120}
	if !maps.Equal(hello, want) {
		t.Fatalf("announced: %v", hello)
	}
	for record := range want {
		if ttl, ok := bye[record]; !ok || ttl != 0 {
			t.Fatalf("farewell: %v", bye)
		}
	}
	if kept := lifetimes(t, s.answer(query(typePTR, "_fleet", "_tcp", "local"), home)); kept["_fleet._tcp.local. PTR"] != 4500 {
		t.Fatalf("an answer after a farewell was made must keep its time: %v", kept)
	}
}
