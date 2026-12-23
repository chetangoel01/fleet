#!/bin/zsh
# Checks what the Mac app's Copy iPhone Key runs, without running it for real: the script is read from the
# app's own --dump and run in a scratch home, with a stand-in for ssh that gives each other Mac a scratch
# home too. No real key is made, read or sent, and the clipboard is not touched (the app's own copying is
# not covered here).
#
# How it could fail, each checked below: a Mac with no key makes none, or one the helper would refuse; a key
# another program could read; a key that already exists replaced, so the iPhone's stops working; a file too
# short to be a key left as it is; another Mac given a different key, or one others can read; one Mac that is
# off stopping the rest, or passing unnoticed; the key on a command line, where any program on the Mac can read it.
#
#   ./check-key.sh                    the app from ./build.sh
#   ./check-key.sh /path/to/Fleet.app another copy
set -uo pipefail
cd "${0:A:h}"
app=${1:-build/Fleet.app}
dir=$(mktemp -d)
trap 'rm -rf $dir' EXIT
failed=0
check() { if [[ $2 == $3 ]]; then print "ok    $1"; else print "FAIL  $1\n      got:    $2\n      wanted: $3"; failed=1; fi }

$app/Contents/MacOS/Fleet --dump samples/server-on-battery.json | sed -n '/Copy iPhone Key  →  runs: /,/^      then copies the key$/p' \
  | sed -e '1s/.*→  runs: //' -e '$d' > $dir/script
[[ -s $dir/script ]] || { print "FAIL  the app's --dump has no Copy iPhone Key script"; exit 1 }
# The other Macs, as the script names them: it leaves out the Mac it runs on, so which they are depends on where this
# runs. Until 2026-12-23 they were taken to be m1-server and mini, and every check but the first failed on mini.
others=(${=$(sed -n 's/^ *for mac in \(.*\); do$/\1/p' $dir/script)})
(( $#others >= 2 )) || { print "FAIL  these checks need 2 other Macs, and the script names ${#others}: ${others[*]}"; exit 1 }
answers=$others[1] off=$others[-1]

# The stand-in: "ssh [-o option]... mac command" runs the command with that Mac's scratch home, unless the Mac is off.
mkdir $dir/bin
cat > $dir/bin/ssh <<'SSH'
#!/bin/zsh
print -r -- "$@" >> $FAKE/args
mac=$argv[-2]
[[ -e $FAKE/off-$mac ]] && { print "ssh: connect to host $mac: Operation timed out" >&2; exit 255 }
HOME=$FAKE/$mac /bin/sh -c "$argv[-1]"
SSH
chmod +x $dir/bin/ssh

file="Library/Application Support/Fleet/key"
run() { FAKE=$dir HOME=$dir/here PATH=$dir/bin:/usr/bin:/bin /bin/zsh -c "$(<$dir/script)" 2>&1 }
mode() { stat -f %Lp "$1" }

mkdir $dir/here
said=$(run); status_=$?
key=$(<"$dir/here/$file")
check "no key yet: one is made, 64 hex characters, and the script ends well" "$status_ ${#key} ${key//[0-9a-f]/}" "0 64 "
check "only its owner can read it" "$(mode "$dir/here/$file")" "600"
held=(); for mac in $others; do held+=("$(<"$dir/$mac/$file") $(mode "$dir/$mac/$file")"); done
same=("${(@u)held}")
check "the other Macs ($others) all hold the same key, readable only by its owner" "$same ${#held}" "$key 600 ${#others}"
check "the key is on no command line" "$(grep -c -- $key $dir/args)" "0"

run >/dev/null
check "asked again: the key stays the same" "$(<"$dir/here/$file")" "$key"

print -n other > "$dir/$off/$file"; touch $dir/off-$off
said=$(run); status_=$?
check "a Mac that is off: the script fails and names it, and the Mac that answers is still given the key" "$status_ ${said##*not saved on } $(<"$dir/$answers/$file")" "1 $off. Choose Copy iPhone Key again on this Mac once it answers. $key"
check "the Mac that is off keeps what it had" "$(<"$dir/$off/$file")" "other"
rm $dir/off-$off; run >/dev/null
check "once it answers, it is given the key" "$(<"$dir/$off/$file")" "$key"

print -n tooshort > "$dir/here/$file"; chmod 644 "$dir/here/$file"
run >/dev/null
new=$(<"$dir/here/$file")
check "a file too short to be a key is replaced, and closed to others" "${#new} $(mode "$dir/here/$file") $(<"$dir/$off/$file")" "64 600 $new"
exit $failed
