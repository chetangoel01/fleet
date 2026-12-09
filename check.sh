#!/bin/zsh
# Asks each Mac's helper for its status and prints the release it runs and every reading it
# could not take. Fails if a Mac does not answer or the releases differ. Run from any of the
# Macs after installing or upgrading.
#
#   ./check.sh                  this Mac, m1-server and mini (from mini: ./check.sh local m1-server m5-macbook)
#   ./check.sh local mini       only the ones named ("local" is this Mac)
#   ./check.sh --save DIR ...   also keep each status as DIR/<mac>.json, to compare before and after
set -uo pipefail
save=
if [[ ${1:-} == --save ]]; then save=$2; mkdir -p $save; shift 2; fi
hosts=($@)
(( $#hosts )) || hosts=(local m1-server mini)

# The other Macs are read the way the app reads them: at the Tailscale address this Mac's Tailscale lists for
# the name, through Tailscale's forward to the helper, and by name only where it lists none. A name alone does
# not resolve where Tailscale's DNS is off, as on mini (2026-12-09: m1-server and m5-macbook "did not answer").
typeset -A addresses
addresses=(${=$(/usr/bin/python3 -I -c '
import json, os, subprocess
for tool in ("/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/opt/homebrew/bin/tailscale"):
    if os.access(tool, os.X_OK):
        # Started without a terminal, the app binary takes itself for the app unless told otherwise.
        out = subprocess.run([tool, "status", "--json"], env={"TAILSCALE_BE_CLI": "1"}, stdin=subprocess.DEVNULL,
                             capture_output=True, timeout=3).stdout
        for peer in json.loads(out).get("Peer", {}).values():
            ips = [a for a in peer.get("TailscaleIPs") or [] if "." in a]
            if peer.get("DNSName") and ips:
                print(peer["DNSName"].split(".")[0], ips[0])
        break' 2>/dev/null)})

failed=0 releases=()
for host in $hosts; do
    if [[ $host == local ]]; then url=http://127.0.0.1:4790/status; else url=http://${addresses[$host]:-$host}:4791/status; fi
    reply=$(curl -s -m 15 --retry 5 --retry-connrefused --retry-delay 1 $url)
    line=$(print -r -- $reply | /usr/bin/python3 -I -c '
import json, sys
d = json.load(sys.stdin)
states = {k: v["state"] for k, v in d.items() if isinstance(v, dict) and "state" in v}
unknown = sorted(k + ": " + d[k].get("error", "") for k, s in states.items() if s == "unknown")
print(d["build"], d["host"], "| not read: " + ("; ".join(unknown) or "nothing"),
      "| absent here: " + (", ".join(sorted(k for k, s in states.items() if s == "none")) or "nothing"))' 2>/dev/null)
    if [[ -z $line ]]; then print "FAIL  $host did not answer"; failed=1; continue; fi
    [[ -n $save ]] && print -r -- $reply > $save/${line[(w)2]}.json
    releases+=(${line%% *})
    print "ok    ${line#* }, release ${line%% *}"
done
typeset -U releases
if (( $#releases > 1 )); then print "FAIL  the Macs run different releases: $releases"; failed=1; fi
exit $failed
