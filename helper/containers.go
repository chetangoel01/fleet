// Containers, read from the engine's own socket (Docker's or Podman's), and the two things a command may ask of one.

package main

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"sort"
	"strings"
	"time"
)

// engineRequest is one request to the engine over its socket, within `limit`: a GET, or a POST when post is set.
func engineRequest(socket, path string, post bool, limit time.Duration) ([]byte, error) {
	client := &http.Client{
		Timeout: limit,
		Transport: &http.Transport{
			DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
				return (&net.Dialer{}).DialContext(ctx, "unix", socket)
			},
			DisableKeepAlives: true,
		},
	}
	method := http.MethodGet
	if post {
		method = http.MethodPost
	}
	request, err := http.NewRequest(method, "http://engine"+path, nil)
	if err != nil {
		return nil, err
	}
	response, err := client.Do(request)
	if err != nil {
		return nil, err
	}
	defer response.Body.Close()
	body, err := io.ReadAll(io.LimitReader(response.Body, 8<<20))
	if err != nil {
		return nil, err
	}
	if response.StatusCode >= 300 {
		return nil, fmt.Errorf("engine answered %d", response.StatusCode)
	}
	return body, nil
}

// dockerSocketPath is the engine's socket, or "" where none is there.
func dockerSocketPath() string {
	if *dockerSocket != "" {
		return *dockerSocket
	}
	for _, path := range []string{"/var/run/docker.sock", "/run/podman/podman.sock"} {
		if info, err := os.Stat(path); err == nil && info.Mode()&os.ModeSocket != 0 {
			return path
		}
	}
	return ""
}

func engineName(socket string) string {
	if strings.Contains(socket, "podman") {
		return "Podman"
	}
	return "Docker"
}

type engineContainer struct {
	ID     string `json:"Id"`
	Names  []string
	State  string
	Status string
	Ports  []struct{ PublicPort int }
}

func containerList(socket string) ([]engineContainer, error) {
	body, err := engineRequest(socket, "/containers/json?all=1", false, 3*time.Second)
	if err != nil {
		return nil, err
	}
	var list []engineContainer
	if err := json.Unmarshal(body, &list); err != nil {
		return nil, fmt.Errorf("engine reply was not a container list")
	}
	return list, nil
}

func containers() reading {
	socket := dockerSocketPath()
	if socket == "" {
		return none()
	}
	engine := engineName(socket)
	list, err := containerList(socket)
	if err != nil {
		failed := unknown(err.Error())
		failed["engine"] = engine
		return failed
	}
	items := []reading{}
	for _, container := range list {
		name := "?"
		if len(container.Names) > 0 {
			name = strings.TrimLeft(container.Names[0], "/")
		}
		seen := map[int]bool{}
		ports := []int{}
		for _, port := range container.Ports {
			if port.PublicPort > 0 && !seen[port.PublicPort] {
				seen[port.PublicPort] = true
				ports = append(ports, port.PublicPort)
			}
		}
		sort.Ints(ports)
		state := container.State
		if state == "" {
			state = "?"
		}
		items = append(items, reading{"name": name, "state": state, "status": container.Status, "ports": ports})
	}
	sort.Slice(items, func(i, j int) bool { return items[i]["name"].(string) < items[j]["name"].(string) })
	return reading{"state": "ok", "engine": engine, "items": items}
}

// containerCommand starts or restarts the container of that name. The name is only compared with the engine's own
// list: what is sent to the engine is the id it gave for that name, so nothing from the request reaches it.
func containerCommand(name, action string) bool {
	socket := dockerSocketPath()
	if socket == "" {
		return false
	}
	list, err := containerList(socket)
	if err != nil {
		return false
	}
	for _, container := range list {
		if len(container.Names) == 0 || container.Names[0] != "/"+name {
			continue
		}
		id := container.ID
		if id == "" || strings.Trim(id, "0123456789abcdef") != "" {
			return false
		}
		// A restart waits for the container to stop: 10 s unless it was made with another wait.
		_, err := engineRequest(socket, "/containers/"+id+"/"+action, true, 15*time.Second)
		return err == nil
	}
	return false
}
