#!/bin/zsh
# A scratch Linux machine's helper for testLinuxMachine, on this Mac's loopback only:
#
#   iOSUITests/linux-helper.sh start DIR             # helper/ built for this Mac, on 127.0.0.1:4796, answering samples/linux-vps.json
#   iOSUITests/linux-helper.sh start DIR windows     # the same, answering samples/windows-pc.json, for testWindowsPC
#   iOSUITests/linux-helper.sh start DIR pair        # the Linux one on 127.0.0.1:4795 (beside the Mac's scratch helper
#                                                    # on 4796), also answering the home network on 127.0.0.1:4799,
#                                                    # for testLinuxPairing: once the test leaves DIR/pair-now, someone
#                                                    # at its terminal runs `fleetd --pair` and answers y (DIR/pair.log)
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
# No home network but for the pairing test, and then on the loopback alone, with nothing said to the network.
lan=(--lan-port 0) port=4796
[[ ${3:-} == pair ]] && lan=(--lan-port 4799 --lan-address 127.0.0.1 --no-bonjour) port=4795
export PATH=/opt/homebrew/bin:/usr/local/go/bin:$PATH

case $action in
start)
    mkdir -p $dir
    if /usr/bin/nc -z -G 2 127.0.0.1 $port 2>/dev/null; then print "something already answers on 127.0.0.1:$port"; exit 1; fi
    (cd $root/helper && go build -o $dir/fleetd .)
    [[ -f $dir/key ]] || head -c 32 /dev/urandom | xxd -p -c 64 | tr -d '\n' > $dir/key
    print "#!/bin/sh\ntouch $dir/restarted" > $dir/restart
    chmod +x $dir/restart
    rm -f $dir/restarted $dir/pair-now $dir/pair.log $dir/phones.json
    ( nohup $dir/fleetd --listen 127.0.0.1:$port --status-file $sample --key-file $dir/key $lan \
        --restart-tool $dir/restart --docker-socket $dir/no-engine.sock > $dir/fleetd.log 2>&1 < /dev/null & echo $! > $dir/fleetd.pid )
    if [[ ${3:-} == pair ]]; then
        # y once the question has been up 4 seconds, as a person reading the digits takes a moment.
        ( nohup zsh -c "while [[ ! -f $dir/pair-now ]]; do sleep 0.5; done; { until grep -q 'Allow?' $dir/pair.log; do sleep 0.5; done; sleep 4; print y } | $dir/fleetd --pair --listen 127.0.0.1:$port --key-file $dir/key" \
            > $dir/pair.log 2>&1 < /dev/null & echo $! > $dir/pair.pid )
    fi
    for _ in {1..20}; do /usr/bin/nc -z -G 1 127.0.0.1 $port 2>/dev/null && { print "answering; key in $dir/key"; exit 0 }; sleep 0.25; done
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
    [[ -f $dir/pair.pid ]] && { pkill -P $(cat $dir/pair.pid) 2>/dev/null; kill $(cat $dir/pair.pid) 2>/dev/null; rm -f $dir/pair.pid }
    ;;
esac
