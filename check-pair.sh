#!/bin/zsh
# Checks pairing over the home network on a scratch copy of the helper: its own ports, a scratch key and state folder,
# 127.0.0.1 only and not advertised, and "Allow …?" answered by `--allow-answer` in place of a person, so nothing appears
# on this Mac's screen and nothing on the network can reach it.
#
# How it could fail, each checked below: the encrypted port answering the status, or a command, without a key; the
# certificate changing between starts, readable by others, or not the one the pairing names; a pairing taken without
# its commitment, with a key or number that do not match it, twice from one beginning, or after Don't Allow; the six
# digits not the ones an iPhone works out; a second pairing let in while a question is up, or straight after Don't
# Allow; the list of iPhones readable by others or holding a key; a let-in iPhone's key not taking commands, or still
# taking them once it is taken off, by itself or by this Mac's key; the old port no longer answering as it did; a
# pairing begun while Fleet's menu does not have pairing open, or 10 minutes after it opened it, or pairing staying open
# once an iPhone is let in; a pairing under way taken over by another, or two begun within 2 seconds.
#
#   ./check-pair.sh                  the copy from ./build.sh
#   ./check-pair.sh /path/to/fleetd  another copy
set -uo pipefail
cd "${0:A:h}"
bin=${1:-build/fleetd}
port=4797 lan=4798
dir=$(mktemp -d)
key=$(head -c 32 /dev/urandom | xxd -p -c 64)       # made here, for the scratch helper alone
print -n $key > $dir/key
print '#!/bin/sh\nexit 1' > $dir/refuse; chmod +x $dir/refuse
helpers=()
# A scratch helper answering "Allow …?" with $1; with "none", nothing answers it (and pairing is open only while
# $dir/pairing-open says so, as Fleet's menu writes it), so no pairing may get as far as asking.
start() {
    local answer=(--allow-answer $1); [[ $1 == none ]] && answer=()
    $bin --port $port --lan-port $lan --lan-address 127.0.0.1 --no-bonjour --key-file $dir/key $answer \
        --authorized-keys $dir/authorized_keys --host-keys $dir/etc \
        --docker-socket $dir/no-docker.sock --apply-profile $dir/refuse --sleep-tool $dir/refuse --restart-tool $dir/refuse \
        --lock-tool $dir/refuse --backup-tool $dir/refuse --tailscale $dir/refuse --reconnect-window 0 \
        --links-file $dir/links.plist --wake-port 40008 --logout-notices fleet.check.$$ 2>>$dir/log &
    helpers+=($!)
    for _ in {1..40}; do curl -sk -m 1 -o /dev/null https://127.0.0.1:$lan/picture && break; sleep 0.25; done
}
stop() { kill $helpers[-1] 2>/dev/null; wait $helpers[-1] 2>/dev/null; sleep 0.5 }
trap 'kill $helpers 2>/dev/null; rm -rf $dir' EXIT

failed=0
check() { if [[ $2 == $3 ]]; then print "ok    $1"; else print "FAIL  $1: expected $3, got $2"; failed=1; fi }
url=https://127.0.0.1:$lan
# The code a request on the home network is answered with: $1 the path, the rest curl's own arguments.
# (Not "path": zsh ties that name to PATH.)
code() { local target=$1; shift; curl -sk -m 8 -o /dev/null -w '%{http_code}' "$@" $url$target; }
post() { local target=$1; shift; curl -sk -m 8 -X POST -H 'X-Fleet: 1' "$@" $url$target; }
field() { print -r -- "$1" | /usr/bin/python3 -I -c "import json,sys; v=json.load(sys.stdin).get('$2'); print(' '.join(v) if isinstance(v, list) else v)" 2>/dev/null; }
fingerprint() { print | openssl s_client -connect 127.0.0.1:$lan 2>/dev/null | openssl x509 -noout -fingerprint -sha256 | cut -d= -f2 | tr -d : | tr A-F a-f; }
perms() { stat -f %Lp $1; }
# What an iPhone makes for a pairing: a key and a number, and the commitment to both it begins with.
phone() {
    /usr/bin/python3 -I -c '
import base64, hashlib, os
key = base64.urlsafe_b64encode(os.urandom(32)).rstrip(b"=").decode()
nonce = os.urandom(16)
print(key, nonce.hex(), hashlib.sha256(nonce + key.encode()).hexdigest())'
}
# The six digits as an iPhone works them out: $1 fingerprint, $2 key, $3 its number, $4 the helper's.
digits() {
    /usr/bin/python3 -I -c '
import hashlib, sys
f, k, p, h = sys.argv[1:]
d = hashlib.sha256(b"fleet pairing 1" + bytes.fromhex(f) + hashlib.sha256(k.encode()).digest() + bytes.fromhex(p) + bytes.fromhex(h)).digest()
n = "%06d" % (int.from_bytes(d[:4], "big") % 1000000)
print(n[:3] + " " + n[3:])' $1 $2 $3 $4
}
# Pairs as a phone named $1 would, answered with what the helper was started with; sets $pstate, $pkey and $pmark.
pair() {
    local made=($(phone)) begun session nonce
    pkey=$made[1]
    begun=$(post /pair/begin -H "X-Fleet-Name: $1" -H "X-Fleet-Commit: $made[3]")
    session=$(field "$begun" session) nonce=$(field "$begun" nonce)
    pfinger=$(field "$begun" fingerprint) pdigits=$(digits $pfinger $pkey $made[2] $nonce)
    post /pair/finish -H "X-Fleet-Session: $session" -H "X-Fleet-Key: $pkey" -H "X-Fleet-Nonce: $made[2]" > /dev/null
    sleep 0.5
    local state=$(post /pair/state -H "X-Fleet-Session: $session")
    pmark=$(field "$state" phone) pstate=$(field "$state" state)
}

start yes
check "the old port answers the status, as before" "$(curl -s -m 8 -o /dev/null -w '%{http_code}' http://127.0.0.1:$port/status)" 200
check "the encrypted port: no status without a key" "$(code /status)" 403
check "the encrypted port: a wrong key is no key" "$(code /status -H 'X-Fleet-Key: nope')" 403
check "the encrypted port: the status with this Mac's key" "$(code /status -H "X-Fleet-Key: $key")" 200
check "the encrypted port: the picture without one" "$(code /picture)" 200
check "the encrypted port: no keep-awake without a key" "$(code /awake/off -X POST -H 'X-Fleet: 1')" 404
check "the certificate is this account's alone" "$(perms $dir/identity.p12)" 600
first=$(fingerprint)
check "the certificate's fingerprint" "${#first}" 64

check "a pairing must begin with a commitment" "$(code /pair/begin -X POST -H 'X-Fleet: 1' -H 'X-Fleet-Name: x')" 400
check "a pairing begun as a page would (no X-Fleet) is no pairing" "$(code /pair/begin -X POST -H 'X-Fleet-Commit: 00')" 404

touch $dir/pairing-open
pair 'Check iPhone'
check "a pairing answered Allow lets the iPhone in" "$pstate" allowed
check "the pairing names the certificate the connection had" "$pfinger" "$first"
check "the six digits shown are the iPhone's" "$(grep -c "Check iPhone.*($pdigits)" $dir/log)" 1
mark=$(print -n $pkey | shasum -a 256 | cut -c1-8)
check "the pairing gives the iPhone's mark" "$pmark" "$mark"
check "the iPhone's key reads the status" "$(code /status -H "X-Fleet-Key: $pkey")" 200
check "the iPhone's key takes commands (a sleep the stand-in refuses)" "$(code /power/sleep -X POST -H 'X-Fleet: 1' -H "X-Fleet-Key: $pkey")" 502
check "and works on the old port too" "$(curl -s -m 8 -o /dev/null -w '%{http_code}' -X POST -H 'X-Fleet: 1' -H "X-Fleet-Key: $pkey" http://127.0.0.1:$port/power/sleep)" 502
sleep 5.5
check "the status lists the iPhone's mark" "$(field "$(curl -s -m 8 http://127.0.0.1:$port/status)" phones)" "$mark"
check "the status names the encrypted port's certificate" "$(curl -s -m 8 http://127.0.0.1:$port/status | /usr/bin/python3 -I -c 'import json,sys; print(json.load(sys.stdin)["lan"]["fingerprint"])')" "$first"
check "the list of iPhones is this account's alone" "$(perms $dir/phones.json)" 600
check "the list holds no key" "$(grep -c $pkey $dir/phones.json)" 0
check "the list names the iPhone" "$(/usr/bin/python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))[0]["name"])' $dir/phones.json)" "Check iPhone"
first_key=$pkey first_mark=$mark

check "pairing that was open is closed once an iPhone is let in" "$( [[ -e $dir/pairing-open ]] && print open || print closed)" closed

# A finish whose key or number does not match the commitment is refused, and that beginning is spent.
made=($(phone)) other=($(phone))
begun=$(post /pair/begin -H 'X-Fleet-Name: Wrong' -H "X-Fleet-Commit: $made[3]")
session=$(field "$begun" session)
check "a key the commitment was not for is refused" "$(code /pair/finish -X POST -H 'X-Fleet: 1' -H "X-Fleet-Session: $session" -H "X-Fleet-Key: $other[1]" -H "X-Fleet-Nonce: $made[2]")" 400
check "and that beginning is spent" "$(code /pair/finish -X POST -H 'X-Fleet: 1' -H "X-Fleet-Session: $session" -H "X-Fleet-Key: $made[1]" -H "X-Fleet-Nonce: $made[2]")" 404
sleep 2.1   # pairings begin 2 seconds apart at least
begun=$(post /pair/begin -H 'X-Fleet-Name: Wrong' -H "X-Fleet-Commit: $made[3]")
session=$(field "$begun" session)
check "a number the commitment was not for is refused" "$(code /pair/finish -X POST -H 'X-Fleet: 1' -H "X-Fleet-Session: $session" -H "X-Fleet-Key: $made[1]" -H "X-Fleet-Nonce: $other[2]")" 400
check "an unknown pairing's state is a 404" "$(code /pair/state -X POST -H 'X-Fleet: 1' -H 'X-Fleet-Session: 0123')" 404
check "the key of a refused pairing takes nothing" "$(code /status -H "X-Fleet-Key: $made[1]")" 403

# The same certificate after a restart, and the same iPhones.
stop; start no
check "the certificate stays the same after a restart" "$(fingerprint)" "$first"
check "an iPhone let in stays in after a restart" "$(code /status -H "X-Fleet-Key: $first_key")" 200
pair 'Unwanted'
check "a pairing answered Don't Allow lets nothing in" "$pstate" denied
check "its key takes nothing" "$(code /status -H "X-Fleet-Key: $pkey")" 403
made=($(phone))
check "no pairing begins straight after a Don't Allow" "$(code /pair/begin -X POST -H 'X-Fleet: 1' -H 'X-Fleet-Name: Again' -H "X-Fleet-Commit: $made[3]")" 409

# Taking iPhones off: by themselves, and by this Mac's key.
check "an iPhone takes itself off with its own key" "$(code /pair/forget -X POST -H 'X-Fleet: 1' -H "X-Fleet-Key: $first_key")" 200
check "and its key then takes nothing" "$(code /status -H "X-Fleet-Key: $first_key")" 403
stop; start yes
pair 'Second'
second_key=$pkey second_mark=$pmark
check "an iPhone's key cannot take another off" "$(code /phones/forget\?mark=$second_mark -X POST -H 'X-Fleet: 1' -H "X-Fleet-Key: $second_key")" 404
check "this Mac's key takes an iPhone off by its mark" "$(code /phones/forget\?mark=$second_mark -X POST -H 'X-Fleet: 1' -H "X-Fleet-Key: $key")" 200
check "and its key then takes nothing" "$(code /status -H "X-Fleet-Key: $second_key")" 403
check "a mark that is not there is a 502" "$(code /phones/forget\?mark=$second_mark -X POST -H 'X-Fleet: 1' -H "X-Fleet-Key: $key")" 502

# Pairing only while Fleet's menu has it open ("Pair an iPhone…", and the first time Fleet opens), for 10 minutes;
# one pairing under way at a time; and none begun within 2 seconds of the last.
stop; start none
made=($(phone))
begin() { code /pair/begin -X POST -H 'X-Fleet: 1' -H "X-Fleet-Name: $1" -H "X-Fleet-Commit: $made[3]"; }
rm -f $dir/pairing-open
check "pairing closed: no pairing begins" "$(begin Closed)" 423
check "and the iPhone is told where to open it" "$(field "$(post /pair/begin -H 'X-Fleet-Name: Closed' -H "X-Fleet-Commit: $made[3]")" open)" "Pair an iPhone…"
touch -t $(date -v-11M +%Y%m%d%H%M.%S) $dir/pairing-open
check "pairing opened 11 minutes ago is closed again" "$(begin Late)" 423
touch $dir/pairing-open
begun=$(post /pair/begin -H 'X-Fleet-Name: Opened' -H "X-Fleet-Commit: $made[3]")
session=$(field "$begun" session)
check "pairing open: a pairing begins" "${#session}" 32
check "another cannot take the place of one under way" "$(begin Takeover)" 409
check "the first iPhone gives up" "$(code /pair/cancel -X POST -H 'X-Fleet: 1' -H "X-Fleet-Session: $session")" 200
check "a pairing within 2 seconds of the last is refused" "$(begin Soon)" 429
sleep 2.1
check "and after them it begins" "$(begin After)" 200
check "none of them got as far as a question" "$(grep -cE 'let in .(Closed|Late|Opened|Takeover|Soon|After)' $dir/log)" 0

(( failed )) && print "\nsome checks failed" || print "\nall checks passed"
exit $failed
