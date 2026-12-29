#!/bin/sh
# Puts Fleet's helper on this Linux machine, or takes it off, as root:
#
#   sudo sh install.sh            the helper beside this script (fleetd, fleetd.gz, or the release's
#                                 fleetd-linux-amd64.gz or -arm64.gz for this machine), as a systemd service
#   sudo sh install.sh --remove   stops it and takes it off, its key with it
#
# A file named key beside this script, 32 characters at least, becomes the key the helper's commands must carry, and is
# deleted once copied: Fleet for iPhone puts it there with the helper. Without one, a key the machine already has stays.
# The helper answers on the machine's Tailscale address at port 4791, on 127.0.0.1:4790, and on the home network at
# port 4792 (TLS, to nearby addresses only), where a phone pairs; nothing else. Run in a terminal on a machine with no
# phone yet, it then waits for one: Fleet on an iPhone on the same Wi‑Fi lists this machine, and the six digits the
# phone shows are asked about here (fleetd --pair).
set -eu

here=$(cd "$(dirname "$0")" && pwd)
# The helper in a folder of its own, which its service may write to, so an update from a phone can put a new one in its
# place (from 0.4.11); /usr/local/bin/fleetd leads there.
program=/usr/local/lib/fleetd
binary=$program/fleetd
link=/usr/local/bin/fleetd
unit=/etc/systemd/system/fleetd.service
state=/var/lib/fleetd

say() { printf '%s\n' "$*"; }
fail() { printf 'Fleet: %s\n' "$*" >&2; exit 1; }

[ "$(uname -s)" = Linux ] || fail "this installer is for Linux. On a Mac, Fleet's helper comes with Fleet (brew install --cask chetangoel01/tap/fleet)."
[ "$(id -u)" = 0 ] || fail "run it as root: sudo sh $0"
command -v systemctl > /dev/null && [ -d /run/systemd/system ] || fail "this machine does not run systemd, which keeps the helper going."

# The firewall, where ufw keeps one: the home network's port from private addresses, and Bonjour's questions.
ranges="10.0.0.0/8 172.16.0.0/12 192.168.0.0/16"
firewall() {
    command -v ufw > /dev/null && ufw status 2> /dev/null | grep -q '^Status: active' || return 0
    for range in $ranges; do ufw $1 allow proto tcp from "$range" to any port 4792 comment "Fleet helper" > /dev/null; done
    ufw $1 allow in proto udp to 224.0.0.251 port 5353 comment "Fleet helper" > /dev/null
}

if [ "${1:-}" = --remove ]; then
    systemctl disable --now fleetd 2> /dev/null || true
    rm -f "$unit" "$link" /etc/avahi/services/fleet.service
    rm -rf "$state" "$program"
    firewall delete || true
    systemctl daemon-reload
    say "Fleet's helper is off this machine."
    exit 0
fi

# A Raspberry Pi running Fleet's watcher already answers on port 4791.
if systemctl is-active --quiet fleet-watch 2> /dev/null; then
    fail "Fleet's watcher runs here and answers on port 4791 already; the helper is not needed on this machine."
fi

# The release's Fleet-helper-linux.tar.gz carries a helper for each kind of processor, fleetd-linux-amd64.gz and
# fleetd-linux-arm64.gz, and this machine's is picked. The iPhone sends the one it picked as fleetd.gz.
case "$(uname -m)" in
    x86_64 | amd64) arch=amd64 ;;
    aarch64 | arm64) arch=arm64 ;;
    *) arch=$(uname -m) ;;
esac
if [ -f "$here/fleetd.gz" ]; then
    gzip -dc "$here/fleetd.gz" > "$here/fleetd.new" || fail "could not unpack the helper"
elif [ -f "$here/fleetd" ]; then
    cp "$here/fleetd" "$here/fleetd.new"
elif [ -f "$here/fleetd-linux-$arch.gz" ]; then
    gzip -dc "$here/fleetd-linux-$arch.gz" > "$here/fleetd.new" || fail "could not unpack the helper"
else
    fail "there is no helper for this machine's processor ($(uname -m)) beside this script"
fi
chmod 0755 "$here/fleetd.new"
"$here/fleetd.new" --version > /dev/null 2>&1 || { rm -f "$here/fleetd.new"; fail "the helper does not run on this machine ($(uname -m))"; }
mkdir -p "$program"
chmod 0755 "$program"
rm -f "$binary.new"                                  # what an update that stopped halfway may have left
mv -f "$here/fleetd.new" "$binary"
ln -sfn "$binary" "$link"                            # in place of the helper itself, as installers before 0.4.11 put it

mkdir -p "$state"
chmod 0700 "$state"
if [ -f "$here/key" ]; then
    key=$(tr -d ' \r\n' < "$here/key")
    rm -f "$here/key"
    [ ${#key} -ge 32 ] || fail "the key given is too short"
    umask 077
    printf '%s\n' "$key" > "$state/key.new" && mv -f "$state/key.new" "$state/key"
fi

cat "$here/fleetd.service" > "$unit" 2> /dev/null || fail "fleetd.service is not beside this script"
systemctl daemon-reload
systemctl enable fleetd > /dev/null 2>&1
systemctl restart fleetd
firewall "" || say "Fleet: ufw did not take the rules for port 4792; a phone on the Wi‑Fi may not reach this machine."
"$binary" --wait || exit 1
# Someone at a terminal, on a machine with no phone yet and no key just given: it waits for the first one.
if [ -t 0 ] && [ -t 1 ] && [ -z "${key:-}" ] && [ ! -f "$state/phones.json" ]; then
    say ""
    "$binary" --pair || say "To pair a phone later, run: sudo fleetd --pair"
fi
