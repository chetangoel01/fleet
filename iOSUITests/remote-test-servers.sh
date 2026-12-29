#!/bin/zsh
# Stand-ins for a Mac's Remote Login and Screen Sharing, for testRemoteAccess and testRemoteSetup, on this Mac's
# loopback only:
#
#   iOSUITests/remote-test-servers.sh start DIR             # SSH on 127.0.0.1:2222, the screen on 127.0.0.1:5959
#   iOSUITests/remote-test-servers.sh start DIR FLEETD      # and that helper, a scratch copy, on 127.0.0.1:4796
#   iOSUITests/remote-test-servers.sh stop DIR
#
# FLEET_LISTEN=<this Mac's Tailscale address> puts the SSH and screen stand-ins there instead of on the loopback, for
# testTailnetRemoteAccess, which reaches them across the tailnet through Fleet's own Tailscale connection. Only the
# tailnet's own devices reach that address.
#
# The SSH server is macOS's own sshd, run as you, not as root, from a config in DIR: it takes keys only, from
# DIR/authorized_keys (which the test fills with the simulator's key), lets in only you, and starts the files in
# DIR/home. Nothing of the Mac's own sshd, Remote Login or ~/.ssh is used or changed. The screen is rfb-stand-in.py.
#
# The helper, for testRemoteSetup and testWiFiPairing, has a key of its own (DIR/helper-key, for TEST_RUNNER_FLEET_HELPER_KEY), names the
# stand-in sshd's host key as this Mac's identity and DIR/authorized_keys as the account's, and answers "Allow this
# iPhone?" itself, so nothing appears on this Mac's screen. It also answers on 127.0.0.1:4798 as on the home network,
# not advertised by Bonjour (the test passes the app the address as `-nearbyHelper`), and says Allow to a pairing after
# 4 seconds, its certificate and the iPhones it lets in kept in DIR. Its commands run stand-ins that refuse, and its Tailscale is a
# stand-in listing a made-up tailnet (testTailnetList), at addresses no machine has. It is on 4796, which the test passes the app as `-helperPort`: on m5-macbook on 2026-12-27 the helper's
# listener could not have 127.0.0.1:4791 (EADDRINUSE) while Tailscale listened on 4791 at the tailnet address, though a
# plain socket could.
set -eu
listen=${FLEET_LISTEN:-127.0.0.1}
action=$1
dir=${2:A}
here=${0:A:h}

case $action in
start)
    mkdir -p $dir/home/Folder
    print "A file to read on the iPhone." > $dir/home/hello.txt
    print "Inside a folder." > $dir/home/Folder/inside.txt
    print -l "# Notes" "" "- one" "- **two**" > $dir/home/notes.md
    : > $dir/authorized_keys
    [[ -f $dir/host_ed25519 ]] || ssh-keygen -q -t ed25519 -N '' -f $dir/host_ed25519
    cat > $dir/sshd_config <<EOF
ListenAddress $listen:2222
HostKey $dir/host_ed25519
PidFile $dir/sshd.pid
AuthorizedKeysFile $dir/authorized_keys
AllowUsers $USER
LogLevel VERBOSE
PerSourcePenalties no
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
StrictModes no
Subsystem sftp /usr/libexec/sftp-server -d $dir/home
EOF
    /usr/sbin/sshd -f $dir/sshd_config -E $dir/sshd.log
    ( cd $dir && nohup /usr/bin/python3 -I $here/rfb-stand-in.py 5959 $dir/screen.log $listen > $dir/rfb.out 2>&1 < /dev/null & echo $! > $dir/rfb.pid )
    if [[ -n ${3:-} ]]; then
        if /usr/bin/nc -z -G 2 127.0.0.1 4796 2>/dev/null; then print "something already answers on 127.0.0.1:4796"; exit 1; fi
        mkdir -p $dir/hostkeys
        cp $dir/host_ed25519.pub $dir/hostkeys/ssh_host_ed25519_key.pub
        [[ -f $dir/helper-key ]] || head -c 32 /dev/urandom | xxd -p -c 64 | tr -d '\n' > $dir/helper-key
        print '#!/bin/sh\nexit 1' > $dir/refuse
        print '#!/bin/sh\n[ "$1" = status ] && cat "$(dirname "$0")/tailnet.json"' > $dir/tailscale
        chmod +x $dir/refuse $dir/tailscale
        cat > $dir/tailnet.json <<'JSON'
{"BackendState": "Running", "Peer": {
 "a": {"HostName": "studio", "DNSName": "studio.tail-check.ts.net.", "OS": "macOS", "Online": true, "TailscaleIPs": ["100.64.0.11"], "CurAddr": "192.0.2.11:41641"},
 "b": {"HostName": "Air", "DNSName": "air.tail-check.ts.net.", "OS": "macOS", "Online": false, "TailscaleIPs": ["100.64.0.12"]},
 "c": {"HostName": "raspberrypi", "DNSName": "raspberrypi.tail-check.ts.net.", "OS": "linux", "Online": true, "TailscaleIPs": ["100.64.0.13"], "Relay": "fra"},
 "d": {"HostName": "iPhone", "DNSName": "iphone.tail-check.ts.net.", "OS": "iOS", "Online": true, "TailscaleIPs": ["100.64.0.14"]},
 "e": {"HostName": "desk", "DNSName": "desk.tail-check.ts.net.", "OS": "windows", "Online": true, "TailscaleIPs": ["100.64.0.15"]}}}
JSON
        # A connection still closing on the port (TIME_WAIT, up to 30 s on macOS), such as one to the scratch Linux
        # helper a test before had there, keeps the helper from listening on it: wait for those to end.
        for _ in {1..60}; do
            /usr/sbin/netstat -an -p tcp | awk '$4 == "127.0.0.1.4796" { found = 1 } END { exit !found }' || break
            sleep 1
        done
        # Started from this script, which outlives its first second: a helper whose parent is launchd at start takes
        # itself for the installed one and writes to its log.
        nohup ${3:A} --port 4796 --key-file $dir/helper-key --authorized-keys $dir/authorized_keys --host-keys $dir/hostkeys \
            --allow-answer yes --docker-socket $dir/no-docker.sock --apply-profile $dir/refuse --sleep-tool $dir/refuse \
            --restart-tool $dir/refuse --lock-tool $dir/refuse --backup-tool $dir/refuse --tailscale $dir/tailscale \
            --reconnect-window 0 --links-file $dir/links.plist --wake-port 40007 --logout-notices fleet.check.remote \
            --lan-port 4798 --lan-address 127.0.0.1 --no-bonjour --pair-delay 4 \
            > $dir/helper.log 2>&1 < /dev/null &
        print $! > $dir/helper.pid
        # A second scratch copy, for testMacPairingClosed: nothing answers its question, and its pairing is closed (no
        # pairing-open beside its key), so a pairing never begins and nothing appears on this Mac's screen.
        mkdir -p $dir/closed
        [[ -f $dir/closed/key ]] || head -c 32 /dev/urandom | xxd -p -c 64 > $dir/closed/key
        rm -f $dir/closed/pairing-open
        nohup ${3:A} --port 4802 --key-file $dir/closed/key --authorized-keys $dir/closed/authorized_keys --host-keys $dir/hostkeys \
            --docker-socket $dir/no-docker.sock --apply-profile $dir/refuse --sleep-tool $dir/refuse \
            --restart-tool $dir/refuse --lock-tool $dir/refuse --backup-tool $dir/refuse --tailscale $dir/tailscale \
            --reconnect-window 0 --links-file $dir/closed/links.plist --wake-port 40009 --logout-notices fleet.check.closed \
            --lan-port 4803 --lan-address 127.0.0.1 --no-bonjour \
            > $dir/closed/helper.log 2>&1 < /dev/null &
        print $! > $dir/closed/helper.pid
    fi
    sleep 1
    print "ssh: $(cat $dir/sshd.pid 2>/dev/null || print 'did not start, see sshd.log'), screen: $(cat $dir/rfb.pid)" \
        "${3:+helper: $(cat $dir/helper.pid)}"
    ;;
stop)
    [[ -f $dir/sshd.pid ]] && kill $(cat $dir/sshd.pid) 2>/dev/null || true
    [[ -f $dir/rfb.pid ]] && kill $(cat $dir/rfb.pid) 2>/dev/null || true
    [[ -f $dir/helper.pid ]] && kill $(cat $dir/helper.pid) 2>/dev/null || true
    [[ -f $dir/closed/helper.pid ]] && kill $(cat $dir/closed/helper.pid) 2>/dev/null || true
    rm -f $dir/sshd.pid $dir/rfb.pid $dir/helper.pid $dir/closed/helper.pid
    ;;
esac
