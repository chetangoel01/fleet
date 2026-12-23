#!/bin/sh
# Stops Cooler, returns every fan to Apple automatic control, and removes the
# controller. The selected profile (config.json) stays for a reinstall. Run it as
#   sudo '/Library/Application Support/Cooler/uninstall.sh'
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH
[ "$(/usr/bin/id -u)" = 0 ] || { echo 'Run with administrator privileges.' >&2; exit 1; }
base='/Library/Application Support/Cooler'
job=system/com.chetangoel.cooler
if /bin/launchctl print "$job" >/dev/null 2>&1; then /bin/launchctl bootout "$job"; fi
# A controller moved by Migration Assistant to a chip it has no sensor map for refuses `auto` too, and never had the
# fans there: the removal goes on (until 2026-12-23 it stopped here, before removing anything).
if [ -x "$base/cooler" ]; then "$base/cooler" auto || echo 'The controller could not hand the fans back (above); removing it anyway.' >&2; fi
/bin/rm -f /Library/LaunchDaemons/com.chetangoel.cooler.plist /etc/sudoers.d/cooler \
  "$base/cooler" "$base/apply-profile" "$base/status.json" "$base/version" "$base/uninstall.sh"
echo 'Cooler removed; fans restored to Apple automatic control. Your profile is kept for a reinstall.'
