//go:build windows

package main

import (
	"encoding/binary"
	"log"
	"syscall"
	"unsafe"
)

// Windows tells the home network of services itself (DnsServiceRegister, Windows 10 and later), whose responder
// already has UDP port 5353; asked to, it says where to find this machine.
var (
	dnsapi              = syscall.NewLazyDLL("dnsapi.dll")
	dnsServiceConstruct = dnsapi.NewProc("DnsServiceConstructInstance")
	dnsServiceRegister  = dnsapi.NewProc("DnsServiceRegister")
	dnsRequestPending   = uintptr(9506) // DNS_REQUEST_PENDING
	registeredCallback  = syscall.NewCallback(registeredWith)
	registration        *dnsServiceRegisterRequest // kept while Windows holds it
	registrationCancel  [8]byte                    // DNS_SERVICE_CANCEL
	registrationAddress uint32
	registrationKeys    []*uint16
	registrationValues  []*uint16
)

// dnsServiceRegisterRequest is DNS_SERVICE_REGISTER_REQUEST.
type dnsServiceRegisterRequest struct {
	Version         uint32
	InterfaceIndex  uint32
	ServiceInstance uintptr
	Callback        uintptr
	Context         uintptr
	Credentials     uintptr
	UnicastEnabled  int32
}

func registeredWith(status, context, instance uintptr) uintptr {
	if status != 0 {
		log.Printf("Windows did not tell the home network of Fleet's service: error %d", status)
	} else {
		log.Printf("Windows tells the home network where to find this machine")
	}
	return 0
}

func advertise(port int, print string) {
	s := newFleetService(port, print)
	if dnsServiceRegister.Find() != nil {
		log.Printf("this Windows cannot tell the home network of services; answering Bonjour itself")
		respond(s)
		return
	}
	home, addresses := homeInterface()
	var address *uint32
	if len(addresses) > 0 {
		registrationAddress = binary.LittleEndian.Uint32(addresses[0].To4()) // the bytes in network order, as IP4_ADDRESS keeps them
		address = &registrationAddress
	}
	name, _ := syscall.UTF16PtrFromString(s.instance + "._fleet._tcp.local")
	host, _ := syscall.UTF16PtrFromString(s.instance + ".local")
	registrationKeys, registrationValues = nil, nil
	for _, entry := range s.txt {
		key, value, _ := cut(entry, '=')
		k, _ := syscall.UTF16PtrFromString(key)
		v, _ := syscall.UTF16PtrFromString(value)
		registrationKeys, registrationValues = append(registrationKeys, k), append(registrationValues, v)
	}
	instance, _, err := dnsServiceConstruct.Call(uintptr(unsafe.Pointer(name)), uintptr(unsafe.Pointer(host)),
		uintptr(unsafe.Pointer(address)), 0, uintptr(port), 0, 0, uintptr(len(registrationKeys)),
		uintptr(unsafe.Pointer(&registrationKeys[0])), uintptr(unsafe.Pointer(&registrationValues[0])))
	if instance == 0 {
		log.Printf("cannot describe Fleet's service to Windows: %v", err)
		return
	}
	index := uint32(0)
	if home != nil {
		index = uint32(home.Index)
	}
	registration = &dnsServiceRegisterRequest{Version: 1, InterfaceIndex: index, ServiceInstance: instance, Callback: registeredCallback}
	result, _, _ := dnsServiceRegister.Call(uintptr(unsafe.Pointer(registration)), uintptr(unsafe.Pointer(&registrationCancel)))
	if result != dnsRequestPending {
		log.Printf("Windows refused to tell the home network of Fleet's service: error %d", result)
	}
}

func cut(text string, at byte) (string, string, bool) {
	for i := 0; i < len(text); i++ {
		if text[i] == at {
			return text[:i], text[i+1:], true
		}
	}
	return text, "", false
}
