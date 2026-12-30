// A stand-in computer on a tailnet of a UI test's own (a headscale on this Mac), for testTailnetTwoAccounts: it joins
// the tailnet with a key, as a device of its own under a name of its own, and answers Fleet's helper port (4791) there
// with the scratch helper on this Mac, its status under that name and with its address on this tailnet, and without
// the home network's port, so Fleet reaches it over this tailnet alone.
package main

import (
	"bytes"
	"context"
	"encoding/json"
	"flag"
	"io"
	"log"
	"net/http"
	"net/http/httputil"
	"net/url"
	"strconv"
	"time"

	"tailscale.com/tsnet"
)

func main() {
	control := flag.String("control", "", "the tailnet's control server, e.g. http://127.0.0.1:8090")
	authKey := flag.String("authkey", "", "a key that joins the tailnet")
	name := flag.String("name", "studio", "its name on the tailnet, and the name its status gives")
	dir := flag.String("dir", "", "where it keeps its state")
	helper := flag.String("helper", "http://127.0.0.1:4806", "the scratch helper it answers with")
	flag.Parse()

	server := &tsnet.Server{Hostname: *name, Dir: *dir, ControlURL: *control, AuthKey: *authKey, Ephemeral: true,
		UserLogf: log.Printf, Logf: func(string, ...any) {}}
	defer server.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	if _, err := server.Up(ctx); err != nil {
		log.Fatal(err)
	}
	cancel()
	listener, err := server.Listen("tcp", ":4791")
	if err != nil {
		log.Fatal(err)
	}
	v4, _ := server.TailscaleIPs()
	log.Printf("%s on the tailnet at %s", *name, v4)

	target, err := url.Parse(*helper)
	if err != nil {
		log.Fatal(err)
	}
	proxy := httputil.NewSingleHostReverseProxy(target)
	proxy.ModifyResponse = func(response *http.Response) error {
		if response.Request.URL.Path != "/status" || response.StatusCode != http.StatusOK {
			return nil
		}
		body, err := io.ReadAll(response.Body)
		response.Body.Close()
		if err != nil {
			return err
		}
		var status map[string]any
		if err := json.Unmarshal(body, &status); err == nil {
			status["host"] = *name
			delete(status, "lan")
			if network, ok := status["network"].(map[string]any); ok {
				network["tailscale"] = v4.String()
				delete(network, "address")
			}
			if changed, err := json.Marshal(status); err == nil {
				body = changed
			}
		}
		response.Body = io.NopCloser(bytes.NewReader(body))
		response.ContentLength = int64(len(body))
		response.Header.Set("Content-Length", strconv.Itoa(len(body)))
		return nil
	}
	log.Fatal(http.Serve(listener, proxy))
}
