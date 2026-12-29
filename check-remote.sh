#!/bin/zsh
# Checks what the helper says and does for setting up Terminal and Files from an iPhone, on a scratch copy on another
# port with a scratch key: its authorized_keys and host keys are files of the check's own, and "Allow this iPhone?" is
# answered by `--allow-answer` in place of a person, so nothing appears on this Mac's screen and neither ~/.ssh nor
# /etc/ssh is read or changed.
#
# How it could fail, each checked below: the status not naming the account, this Mac's SSH identity or the keys let
# in, or giving a key let in away whole; a key let in without the helpers' key, or with a wrong one; a line with
# options before the key (a forced command, a tunnel), a key with a comment, a type an iPhone does not make (RSA), a
# key that is not the type it says, cut short or not base64 written into authorized_keys; a key let in after Don't
# Allow; the file or its folder readable by others, the lines already there lost, a line run into the last one when
# that has no line end, or one key written twice when asked twice.
#
#   ./check-remote.sh                  the copy from ./build.sh
#   ./check-remote.sh /path/to/fleetd  another copy
set -uo pipefail
cd "${0:A:h}"
bin=${1:-build/fleetd}
port=4797
dir=$(mktemp -d)
key=$(head -c 32 /dev/urandom | xxd -p -c 64)       # made here, for the scratch helper alone
other=$(head -c 32 /dev/urandom | xxd -p -c 64)
print -n $key > $dir/key
mkdir -p $dir/etc
ssh-keygen -q -t ed25519 -N '' -C 'host@check' -f $dir/etc/ssh_host_ed25519_key
ssh-keygen -q -t ecdsa -b 256 -N '' -C 'host@check' -f $dir/etc/ssh_host_ecdsa_key
print '#!/bin/sh\nexit 1' > $dir/refuse; chmod +x $dir/refuse
helpers=()
# A scratch helper answering "Allow this iPhone?" with $2, its authorized_keys in $1/.ssh.
start() {
    $bin --port $port --key-file $dir/key --authorized-keys $1/.ssh/authorized_keys --host-keys $dir/etc --allow-answer $2 \
        --docker-socket $dir/no-docker.sock --apply-profile $dir/refuse --sleep-tool $dir/refuse --restart-tool $dir/refuse \
        --lock-tool $dir/refuse --backup-tool $dir/refuse --tailscale $dir/refuse --reconnect-window 0 \
        --links-file $dir/links.plist --wake-port 40008 --logout-notices fleet.check.$$ 2>/dev/null &
    helpers+=($!)
    sleep 2
}
stop() { kill $helpers[-1] 2>/dev/null; wait $helpers[-1] 2>/dev/null; sleep 0.5 }
trap 'kill $helpers 2>/dev/null; rm -rf $dir' EXIT

failed=0
check() { if [[ $2 == $3 ]]; then print "ok    $1"; else print "FAIL  $1: expected $3, got $2"; failed=1; fi }
url=http://127.0.0.1:$port
# A command as the iPhone sends it, with the key given as $1, and the code it is answered with.
allow() { curl -s -m 25 -o /dev/null -w '%{http_code}' -X POST -H 'X-Fleet: 1' -H "X-Fleet-Key: $key" -H "X-Fleet-SSH-Key: $1" $url/remote/allow; }
# The status's remote_login, read fresh: the helper keeps a status 5 s.
login() { sleep 5.5; curl -s -m 8 $url/status | /usr/bin/python3 -I -c "import json,sys; print(json.dumps(json.load(sys.stdin).get('remote_login'), sort_keys=True))"; }
field() { print -r -- "$1" | /usr/bin/python3 -I -c "import json,sys; v=json.load(sys.stdin).get('$2'); print(' '.join(v) if isinstance(v, list) else v)"; }
mark() { print -n $1 | shasum -a 256 | cut -c1-8; }
blob() { cut -d' ' -f2 $1; }
perms() { stat -f %Lp $1; }

# Two iPhone keys, as Fleet makes them (Secure Enclave P-256, or Ed25519), and one RSA key, which it never makes.
ssh-keygen -q -t ecdsa -b 256 -N '' -C 'Fleet on iPhone' -f $dir/phone
ssh-keygen -q -t ed25519 -N '' -C 'Fleet on iPhone' -f $dir/phone2
ssh-keygen -q -t rsa -b 2048 -N '' -C 'Fleet on iPhone' -f $dir/rsa
phone="$(cut -d' ' -f1-2 $dir/phone.pub)" ed="$(cut -d' ' -f1-2 $dir/phone2.pub)"
# The key already let in: a laptop's, not one of this Mac's host keys, which the status rightly gives whole.
ssh-keygen -q -t ed25519 -N '' -C 'laptop' -f $dir/laptop

# An account with a key let in already, whose file has no line end after it.
home=$dir/home
mkdir -m 700 -p $home/.ssh
printf 'from="10.0.0.1" ssh-ed25519 %s laptop' "$(blob $dir/laptop.pub)" > $home/.ssh/authorized_keys
chmod 600 $home/.ssh/authorized_keys
before=$(cat $home/.ssh/authorized_keys)
start $home no

now=$(login)
check "the status names the account, this Mac's SSH identity and the key let in, by its mark" \
    "$(field $now user) | $(field $now host_keys) | $(field $now allowed) | $(field $now asking)" \
    "$USER | $(cut -d' ' -f1-2 $dir/etc/ssh_host_ecdsa_key.pub) $(cut -d' ' -f1-2 $dir/etc/ssh_host_ed25519_key.pub) | $(mark $(blob $dir/laptop.pub)) | None"
# JSON may write "/" as "\/", so that is undone first, or a key with a "/" in it would never be found.
check "the status gives no key let in away whole" "$(curl -s -m 8 $url/status | sed 's#\\/#/#g' | grep -cF -- $(blob $dir/laptop.pub))" "0"

code() { curl -s -m 25 -o /dev/null -w '%{http_code}' -X POST -H 'X-Fleet: 1' "$@" $url/remote/allow; }
check "no helpers' key, a wrong one: refused" "$(code -H "X-Fleet-SSH-Key: $phone") $(code -H "X-Fleet-Key: $other" -H "X-Fleet-SSH-Key: $phone")" "404 404"
check "no iPhone key, a line with options, a key with a comment, an RSA key: refused" \
    "$(code -H "X-Fleet-Key: $key") $(allow "command=\"/bin/sh\" $phone") $(allow "$phone Fleet on iPhone") $(allow "$(cut -d' ' -f1-2 $dir/rsa.pub)")" "404 404 404 404"
b=$(blob $dir/phone2.pub)
check "a key that is not the type it says, cut short, padded out, or not base64: refused" \
    "$(allow "ecdsa-sha2-nistp256 $b") $(allow "ssh-ed25519 ${b[1,-5]}") $(allow "ssh-ed25519 ${b}AAAA") $(allow "ssh-ed25519 ${b[1,-3]}!!")" "404 404 404 404"
check "nothing refused was written" "$(cat $home/.ssh/authorized_keys)" "$before"

check "Don't Allow: the request is taken, and the key is not let in" "$(allow $phone) $(cat $home/.ssh/authorized_keys | wc -l | tr -d ' ')" "200 0"
now=$(login)
check "Don't Allow: the status lists only the key there before, and asks nothing" "$(field $now allowed) $(field $now asking)" "$(mark $(blob $dir/laptop.pub)) None"
stop

start $home yes
check "Allow: the request is taken" "$(allow $phone)" "200"
sleep 1
day=$(date +%Y-%m-%d)
check "Allow: the key is added on a line of its own after the line there, which is kept" \
    "$(cat $home/.ssh/authorized_keys)" "$before
$phone Fleet on iPhone, allowed $day"
now=$(login)
check "Allow: the status lists the key by its mark" "$(field $now allowed)" "$(mark $(blob $dir/laptop.pub)) $(mark $(blob $dir/phone.pub))"
check "asked again for a key let in: taken, and not written twice" "$(allow $phone) $(grep -c "$(blob $dir/phone.pub)" $home/.ssh/authorized_keys)" "200 1"
check "an Ed25519 key, as an iPhone with no Secure Enclave makes" "$(allow $ed) $(sleep 1; tail -1 $home/.ssh/authorized_keys)" "200 $ed Fleet on iPhone, allowed $day"
stop

# An account with no ~/.ssh at all.
fresh=$dir/fresh
mkdir -m 700 $fresh
start $fresh yes
check "no ~/.ssh: the folder and the file are made, for the account alone" \
    "$(allow $phone) $(sleep 1; perms $fresh/.ssh) $(perms $fresh/.ssh/authorized_keys) $(cat $fresh/.ssh/authorized_keys)" \
    "200 700 600 $phone Fleet on iPhone, allowed $day"
now=$(login)
check "the status of an account with keys only Fleet added" "$(field $now allowed)" "$(mark $(blob $dir/phone.pub))"
stop

exit $failed
