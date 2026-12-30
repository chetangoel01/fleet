#!/bin/bash
# Two tailnets of the UI tests' own, on this Mac's loopback, for testTailnetTwoAccounts: two headscale servers (alpha at
# http://127.0.0.1:8090, beta at http://localhost:8091), each with one stand-in Mac (studio in alpha, den in beta) that answers Fleet's helper
# port on its tailnet with the scratch helper already running here (tailnet-standin), and one relay for both (the
# stand-in again, at 127.0.0.1:8092). Fleet in the simulator joins both with keys, so no Tailscale account of anyone's is
# used, and the stand-ins send Tailscale no logs (TS_NO_LOGS_NO_SUPPORT; the test sets it for Fleet too).
#
#   iOSUITests/two-tailnets.sh start DIR [HELPER]   # HELPER: the scratch helper's status port, default http://127.0.0.1:4806
#   iOSUITests/two-tailnets.sh stop DIR
#
# start builds headscale (into DIR/bin, with Go) and the stand-in the first time, and writes DIR/env with the
# TEST_RUNNER_FLEET_TAILNET_* settings the test reads. Every start begins with fresh tailnets.
set -eu
action=$1
dir=$(mkdir -p "$2" && cd "$2" && pwd)
here=$(cd "$(dirname "$0")" && pwd)
headscale_version=v0.29.9
export TS_NO_LOGS_NO_SUPPORT=true

stop() {
    for pid in "$dir"/*.pid; do [ -f "$pid" ] && kill "$(cat "$pid")" 2>/dev/null || true; rm -f "$pid"; done
    pkill -f "^$dir/bin/" 2>/dev/null || true
}

case $action in
start)
    stop
    [ -x "$dir/bin/headscale" ] || GOBIN="$dir/bin" go install "github.com/juanfont/headscale/cmd/headscale@$headscale_version"
    (cd "$here/tailnet-standin" && go build -o "$dir/bin/tailnet-standin" .)
    helper=${3:-http://127.0.0.1:4806}
    : > "$dir/env"
    # The relay, as Tailscale's own carry a device's first packets to another until they find a direct path (without
    # one, that took Fleet's first asks 20 s). Its certificate is made as it starts, so the map says not to check it.
    nohup "$dir/bin/tailnet-standin" -relay 127.0.0.1:8092 > "$dir/relay.log" 2>&1 < /dev/null &
    echo $! > "$dir/relay.pid"
    cat > "$dir/derp.yaml" <<YAML
regions:
  900:
    regionid: 900
    regioncode: local
    regionname: This Mac
    nodes:
      - name: 900a
        regionid: 900
        hostname: 127.0.0.1
        ipv4: 127.0.0.1
        ipv6: none
        stunport: -1
        derpport: 8092
        insecurefortests: true
YAML
    for _ in $(seq 40); do grep -q "relay at" "$dir/relay.log" 2>/dev/null && break; sleep 0.25; done
    port=8090
    for net in alpha beta; do
        n=$((port - 8090))
        rm -rf "$dir/$net"; mkdir -p "$dir/$net"
        # headscale names a tailnet by its server's host name, so the two are told apart by that: 127.0.0.1 and localhost.
        host=$([ $net = alpha ] && echo 127.0.0.1 || echo localhost)
        cat > "$dir/$net/config.yaml" <<YAML
server_url: http://$host:$port
listen_addr: 127.0.0.1:$port
metrics_listen_addr: 127.0.0.1:$((9190 + n))
grpc_listen_addr: 127.0.0.1:$((50543 + n))
grpc_allow_insecure: false
noise:
  private_key_path: $dir/$net/noise_private.key
prefixes:
  v4: 100.$((70 + 10 * n)).0.0/16
  allocation: sequential
derp:
  server:
    enabled: false
  urls: []
  paths:
    - $dir/derp.yaml
  auto_update_enabled: false
  update_frequency: 24h
disable_check_updates: true
database:
  type: sqlite
  sqlite:
    path: $dir/$net/db.sqlite
    write_ahead_log: true
log:
  level: warn
policy:
  mode: file
  path: ""
dns:
  magic_dns: true
  base_domain: $net.test
  override_local_dns: false
  nameservers:
    global: []
unix_socket: $dir/$net/headscale.sock
unix_socket_permission: "0770"
logtail:
  enabled: false
YAML
        hs="$dir/bin/headscale -c $dir/$net/config.yaml"
        nohup $hs serve > "$dir/$net/headscale.log" 2>&1 < /dev/null &
        echo $! > "$dir/$net-headscale.pid"
        for _ in $(seq 40); do [ -S "$dir/$net/headscale.sock" ] && break; sleep 0.25; done
        $hs users create "$net" > /dev/null
        user=$($hs users list -o json | python3 -I -c 'import json,sys; print(json.load(sys.stdin)[0]["id"])')
        key=$($hs preauthkeys create --user "$user" --reusable --expiration 2h -o json | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["key"])')
        name=$([ $net = alpha ] && echo studio || echo den)
        nohup "$dir/bin/tailnet-standin" -control "http://$host:$port" -authkey "$key" -name $name -dir "$dir/$net/standin" \
            -helper "$helper" > "$dir/$net/standin.log" 2>&1 < /dev/null &
        echo $! > "$dir/$net-standin.pid"
        suffix=$([ $net = alpha ] && echo "" || echo 2)
        echo "TEST_RUNNER_FLEET_TAILNET_CONTROL$suffix=http://$host:$port" >> "$dir/env"
        echo "TEST_RUNNER_FLEET_TAILNET_KEY$suffix=$key" >> "$dir/env"
        port=$((port + 1))
    done
    echo "TEST_RUNNER_FLEET_TAILNET_FOLDER=tailnet-two-$(date +%s)" >> "$dir/env"
    for net in alpha beta; do
        for _ in $(seq 60); do grep -q "on the tailnet" "$dir/$net/standin.log" 2>/dev/null && break; sleep 0.5; done
        tail -1 "$dir/$net/standin.log"
    done
    ;;
stop)
    stop
    ;;
esac
