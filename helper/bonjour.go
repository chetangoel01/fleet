// Bonjour: telling the home network where to find this machine, as `_fleet._tcp` on port 4792, with a record of who
// it is (v=1, kind=linux or windows, id = the first 16 characters of the certificate's fingerprint, and the model),
// as a Mac's helper does. Fleet on an iPhone lists it on its first screen. On Linux, avahi does the telling where it
// runs (bonjour_linux.go); otherwise this small responder answers the questions a phone asks for Fleet, and nothing else.
package main

import (
	"encoding/binary"
	"log"
	"net"
	"runtime"
	"strings"
	"time"
)

// fleetService is what is said of this machine on the home network.
type fleetService struct {
	instance string   // its name in the list: the machine's name
	port     int      // 4792
	txt      []string // v=1, kind, id, model
}

func newFleetService(port int, print string) fleetService {
	txt := []string{"v=1", "kind=" + runtime.GOOS}
	if len(print) >= 16 {
		txt = append(txt, "id="+print[:16])
	}
	if model, ok := hardware()["model"].(string); ok && model != "" {
		txt = append(txt, "model="+model)
	}
	return fleetService{instance: hostName(), port: port, txt: txt}
}

const (
	typeA    = 1
	typePTR  = 12
	typeTXT  = 16
	typeAAAA = 28
	typeSRV  = 33
	typeANY  = 255
	classIN  = 1
	flush    = 0x8000 // the record is this machine's alone: a cache replaces what it had
)

var (
	serviceType = []string{"_fleet", "_tcp", "local"}
	allServices = []string{"_services", "_dns-sd", "_udp", "local"}
)

func (s fleetService) instanceName() []string { return append([]string{s.instance}, serviceType...) }
func (s fleetService) hostLabels() []string   { return []string{s.instance, "local"} }

func appendName(b []byte, labels []string) []byte {
	for _, label := range labels {
		if len(label) > 63 {
			label = label[:63]
		}
		b = append(b, byte(len(label)))
		b = append(b, label...)
	}
	return append(b, 0)
}

func appendRecord(b []byte, name []string, kind, class uint16, ttl uint32, data []byte) []byte {
	b = appendName(b, name)
	b = binary.BigEndian.AppendUint16(b, kind)
	b = binary.BigEndian.AppendUint16(b, class)
	b = binary.BigEndian.AppendUint32(b, ttl)
	b = binary.BigEndian.AppendUint16(b, uint16(len(data)))
	return append(b, data...)
}

// readName reads a name at `at`, following the pointers a message uses to repeat a name, and gives its labels and
// where the name ends.
func readName(message []byte, at int) ([]string, int, bool) {
	var labels []string
	end, jumps := -1, 0
	for at < len(message) {
		length := int(message[at])
		switch {
		case length == 0:
			if end < 0 {
				end = at + 1
			}
			return labels, end, true
		case length&0xc0 == 0xc0:
			if at+1 >= len(message) || jumps > 16 {
				return nil, 0, false
			}
			if end < 0 {
				end = at + 2
			}
			at, jumps = int(binary.BigEndian.Uint16(message[at:])&0x3fff), jumps+1
		default:
			if at+1+length > len(message) {
				return nil, 0, false
			}
			labels = append(labels, string(message[at+1:at+1+length]))
			at += 1 + length
		}
	}
	return nil, 0, false
}

func sameName(a, b []string) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if !strings.EqualFold(a[i], b[i]) {
			return false
		}
	}
	return true
}

// answer is the reply to a query, or nil when it asks nothing of this machine's. `addresses` are the machine's IPv4
// addresses on the home network.
func (s fleetService) answer(query []byte, addresses []net.IP) []byte {
	if len(query) < 12 || query[2]&0x80 != 0 { // a reply, not a question
		return nil
	}
	questions := int(binary.BigEndian.Uint16(query[4:]))
	at := 12
	var answers, extras [][]byte
	wantsService, wantsHost := false, false
	for range questions {
		name, end, ok := readName(query, at)
		if !ok || end+4 > len(query) {
			return nil
		}
		kind := binary.BigEndian.Uint16(query[end:])
		at = end + 4
		switch {
		case sameName(name, allServices) && (kind == typePTR || kind == typeANY):
			answers = append(answers, appendRecord(nil, allServices, typePTR, classIN, 4500, appendName(nil, serviceType)))
		case sameName(name, serviceType) && (kind == typePTR || kind == typeANY):
			answers = append(answers, s.pointer())
			wantsService = true
		case sameName(name, s.instanceName()) && (kind == typeSRV || kind == typeTXT || kind == typeANY):
			if kind != typeTXT {
				answers = append(answers, s.where())
				wantsHost = true
			}
			if kind != typeSRV {
				answers = append(answers, s.about())
			}
		case sameName(name, s.hostLabels()) && (kind == typeA || kind == typeANY):
			for _, ip := range addresses {
				answers = append(answers, appendRecord(nil, s.hostLabels(), typeA, classIN|flush, 120, ip.To4()))
			}
		}
	}
	if wantsService {
		extras = append(extras, s.where(), s.about())
		wantsHost = true
	}
	if wantsHost {
		for _, ip := range addresses {
			extras = append(extras, appendRecord(nil, s.hostLabels(), typeA, classIN|flush, 120, ip.To4()))
		}
	}
	if len(answers) == 0 {
		return nil
	}
	return s.message(answers, extras)
}

func (s fleetService) pointer() []byte {
	return appendRecord(nil, serviceType, typePTR, classIN, 4500, appendName(nil, s.instanceName()))
}

func (s fleetService) where() []byte {
	data := binary.BigEndian.AppendUint16(nil, 0) // priority
	data = binary.BigEndian.AppendUint16(data, 0) // weight
	data = binary.BigEndian.AppendUint16(data, uint16(s.port))
	return appendRecord(nil, s.instanceName(), typeSRV, classIN|flush, 120, appendName(data, s.hostLabels()))
}

func (s fleetService) about() []byte {
	var data []byte
	for _, entry := range s.txt {
		if len(entry) > 255 {
			entry = entry[:255]
		}
		data = append(append(data, byte(len(entry))), entry...)
	}
	return appendRecord(nil, s.instanceName(), typeTXT, classIN|flush, 4500, data)
}

func (s fleetService) message(answers, extras [][]byte) []byte {
	b := make([]byte, 12)
	binary.BigEndian.PutUint16(b[2:], 0x8400) // a reply, with authority
	binary.BigEndian.PutUint16(b[6:], uint16(len(answers)))
	binary.BigEndian.PutUint16(b[10:], uint16(len(extras)))
	for _, record := range append(answers, extras...) {
		b = append(b, record...)
	}
	return b
}

// announcement is what is said unasked when the helper starts: everything a phone would ask for.
func (s fleetService) announcement(addresses []net.IP) []byte {
	answers := [][]byte{s.pointer(), s.where(), s.about()}
	for _, ip := range addresses {
		answers = append(answers, appendRecord(nil, s.hostLabels(), typeA, classIN|flush, 120, ip.To4()))
	}
	return s.message(answers, nil)
}

// homeInterface is the interface the home network is on, and its IPv4 addresses: the first that is up, takes
// multicast and has a private address, leaving out containers' and virtual machines' bridges and Tailscale.
func homeInterface() (*net.Interface, []net.IP) {
	interfaces, _ := net.Interfaces()
	for i := range interfaces {
		each := &interfaces[i]
		name := strings.ToLower(each.Name)
		if each.Flags&net.FlagUp == 0 || each.Flags&net.FlagMulticast == 0 || each.Flags&net.FlagLoopback != 0 ||
			strings.HasPrefix(name, "docker") || strings.HasPrefix(name, "br-") || strings.HasPrefix(name, "veth") ||
			strings.HasPrefix(name, "virbr") || strings.HasPrefix(name, "tailscale") || strings.HasPrefix(name, "vethernet") {
			continue
		}
		var found []net.IP
		addresses, _ := each.Addrs()
		for _, address := range addresses {
			if network, ok := address.(*net.IPNet); ok && network.IP.To4() != nil && network.IP.IsPrivate() {
				found = append(found, network.IP.To4())
			}
		}
		if len(found) > 0 {
			return each, found
		}
	}
	return nil, nil
}

// respond answers Fleet's questions on the home network's multicast group, and says where this machine is when it
// starts and when its address changes.
func respond(s fleetService) {
	group := &net.UDPAddr{IP: net.IPv4(224, 0, 0, 251), Port: 5353}
	for {
		home, addresses := homeInterface()
		if home == nil {
			time.Sleep(time.Minute)
			continue
		}
		conn, err := net.ListenMulticastUDP("udp4", home, group)
		if err != nil {
			log.Printf("cannot answer Bonjour on %s: %v", home.Name, err)
			time.Sleep(10 * time.Minute)
			continue
		}
		log.Printf("telling the home network on %s where to find this machine", home.Name)
		for _, wait := range []time.Duration{0, time.Second, 2 * time.Second} {
			time.Sleep(wait)
			conn.WriteToUDP(s.announcement(addresses), group)
		}
		buffer := make([]byte, 9000)
		checked := time.Now()
		for {
			conn.SetReadDeadline(time.Now().Add(time.Minute))
			n, _, err := conn.ReadFromUDP(buffer)
			if err != nil && !isTimeout(err) {
				break
			}
			if time.Since(checked) > time.Minute {
				// A new address (a new Wi‑Fi, a lease renewed) is said again from the start.
				checked = time.Now()
				if now, found := homeInterface(); now == nil || now.Name != home.Name || !sameAddresses(found, addresses) {
					break
				}
			}
			if err == nil {
				if reply := s.answer(buffer[:n], addresses); reply != nil {
					conn.WriteToUDP(reply, group)
				}
			}
		}
		conn.Close()
	}
}

func isTimeout(err error) bool {
	timeout, ok := err.(net.Error)
	return ok && timeout.Timeout()
}

func sameAddresses(a, b []net.IP) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if !a[i].Equal(b[i]) {
			return false
		}
	}
	return true
}
