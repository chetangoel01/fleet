#!/bin/zsh
# A scratch Linux machine's helper for testLinuxMachine, on this Mac's loopback only:
#
#   iOSUITests/linux-helper.sh start DIR             # helper/ built for this Mac, on 127.0.0.1:4796, answering samples/linux-vps.json
#   iOSUITests/linux-helper.sh start DIR windows     # the same, answering samples/windows-pc.json, for testWindowsPC
#   iOSUITests/linux-helper.sh stop DIR
#
# It is the real helper (its Host rule, its key, its commands), answering a saved Linux status in place of readings
# (--status-file), with a key of its own (DIR/key, for TEST_RUNNER_FLEET_LINUX_KEY), a Restart that only leaves
# DIR/restarted, and a container engine that is not there, so nothing on this Mac is touched. Needs Go.
set -eu
action=$1
dir=${2:A}
root=${0:A:h:h}
sample=$root/samples/linux-vps.json
[[ ${3:-} == windows ]] && sample=$root/samples/windows-pc.json
export PATH=/opt/homebrew/bin:/usr/local/go/bin:$PATH

case $action in
start)
    mkdir -p $dir
    if /usr/bin/nc -z -G 2 127.0.0.1 4796 2>/dev/null; then print "something already answers on 127.0.0.1:4796"; exit 1; fi
    (cd $root/helper && go build -o $dir/fleetd .)
    [[ -f $dir/key ]] || head -c 32 /dev/urandom | xxd -p -c 64 | tr -d '\n' > $dir/key
    print "#!/bin/sh\ntouch $dir/restarted" > $dir/restart
    chmod +x $dir/restart
    rm -f $dir/restarted
    ( nohup $dir/fleetd --listen 127.0.0.1:4796 --status-file $sample --key-file $dir/key \
        --restart-tool $dir/restart --docker-socket $dir/no-engine.sock > $dir/fleetd.log 2>&1 < /dev/null & echo $! > $dir/fleetd.pid )
    for _ in {1..20}; do /usr/bin/nc -z -G 1 127.0.0.1 4796 2>/dev/null && { print "answering; key in $dir/key"; exit 0 }; sleep 0.25; done
    print "the helper did not start: $(cat $dir/fleetd.log)"; exit 1
    ;;
stop)
    # Waits for it to be gone, so a helper started next can have the port at once.
    if [[ -f $dir/fleetd.pid ]]; then
        pid=$(cat $dir/fleetd.pid)
        kill $pid 2>/dev/null || true
        for _ in {1..40}; do kill -0 $pid 2>/dev/null || break; sleep 0.25; done
    fi
    rm -f $dir/fleetd.pid
    ;;
esac
