#!/bin/sh
# Installs or updates Cooler, the root fan controller, from Fleet.app. Fleet offers it
# as Install Fan Control… or Update Fan Control… and runs it with sudo in a Terminal
# window; nothing else installs it, so upgrading Fleet never needs a password. It
# keeps the selected profile and an Apple Automatic choice, and runs the brief
# full-speed hardware check only on a first install.
#   install.sh [HELPER RESOURCES]   (default: this app bundle)
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH
here=$(cd "$(dirname "$0")" && pwd)
helper=${1:-$here/../../Helpers/cooler}
resources=${2:-$here}
base='/Library/Application Support/Cooler'
job=system/com.chetangoel.cooler
plist=/Library/LaunchDaemons/com.chetangoel.cooler.plist
[ "$(/usr/bin/id -u)" = 0 ] || { echo 'Run this as root.' >&2; exit 1; }
refuse() {
  echo 'Cooler cannot control the fans on this Mac; the controller was not installed.' >&2
  exit 0
}
# Reads this Mac's sensors and fans without changing them; the helper prints why it cannot.
"$helper" check "$resources/config.json" >/dev/null || refuse
if /usr/bin/pgrep -x 'Macs Fan Control|Stats|TG Pro|smcFanControl|macfan' >/dev/null; then
  echo 'Quit other fan controllers, then run this again.' >&2
  exit 1
fi
first=0
[ -f "$base/config.json" ] || first=1
# A first install briefly runs every fan at full speed to confirm macOS lets Cooler
# take them, before anything is installed.
if [ "$first" = 1 ]; then "$helper" hardware-check >/dev/null || { "$helper" auto || true; refuse; }; fi
# Apple Automatic persists as a disabled launchd job; an upgrade keeps it off.
off=0
if /bin/launchctl print-disabled system | /usr/bin/grep -Eq '"com\.chetangoel\.cooler" => (disabled|true)'; then off=1; fi
if /bin/launchctl print "$job" >/dev/null 2>&1; then /bin/launchctl bootout "$job"; fi
# The controller being replaced hands the fans back; one moved to a chip it cannot read refuses, and never had them.
if [ -x "$base/cooler" ]; then "$base/cooler" auto || true; fi
/usr/bin/install -d -o root -g wheel -m 755 "$base"
/usr/bin/install -o root -g wheel -m 755 "$helper" "$base/cooler"
/usr/bin/install -o root -g wheel -m 755 "$resources/uninstall.sh" "$base/uninstall.sh"
/usr/bin/install -o root -g wheel -m 755 "$resources/apply-profile.sh" "$base/apply-profile"
# What Fleet's helper compares with the copy in the app to know an update is due.
/usr/bin/install -o root -g wheel -m 644 "$resources/version" "$base/version"
# A broken sudoers file disables sudo, so the rule is checked before it is installed.
/usr/sbin/visudo -cqf "$resources/sudoers"
/usr/bin/install -o root -g wheel -m 440 "$resources/sudoers" /etc/sudoers.d/cooler
if [ "$first" = 1 ]; then
  /usr/bin/install -o root -g wheel -m 644 "$resources/config.json" "$base/config.json"
fi
/usr/bin/install -o root -g wheel -m 644 "$resources/com.chetangoel.cooler.plist" "$plist"
# Files copied out of the downloaded app keep its quarantine flag, and launchd
# refuses to load a quarantined daemon plist.
for installed in "$plist" "$base/cooler" "$base/uninstall.sh" "$base/apply-profile" "$base/config.json" "$base/version"; do
  /usr/bin/xattr -d com.apple.quarantine "$installed" 2>/dev/null || true
done
"$base/cooler" auto
if [ "$off" = 1 ]; then
  echo 'Cooler is installed and stays off because Apple Automatic is selected.'
  exit 0
fi
/bin/launchctl enable "$job"
/bin/launchctl bootstrap system "$plist"
echo 'Cooler is running.'
