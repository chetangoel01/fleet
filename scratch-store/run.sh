#!/bin/zsh
# Scratch: builds Fleet for iPhone from main in the fleet-site clone with SiteShots.swift and StoreShots.swift added,
# takes the sample computers' shots (SiteShots) and the made-up studio's (StoreShots) in "Fleet iPhone 17 Site".
# Log /tmp/fleet-store/run.log; pictures in /tmp/fleet-store/shots/{site,store}.
export PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin
exec > /tmp/fleet-store/run.log 2>&1
cd ~/Desktop/Repositories/fleet-site
git fetch -q origin ${FLEET_REF:-main} && git checkout -q --detach FETCH_HEAD && git log --oneline -1
cp /tmp/fleet-site-phone/SiteShots.swift iOSUITests/SiteShots.swift
cp /tmp/fleet-store/StoreShots.swift iOSUITests/StoreShots.swift
mkdir -p build
[[ -d build/TailscaleKit.xcframework ]] || cp -R ../fleet-linux/build/TailscaleKit.xcframework build/
xcodegen > /tmp/fleet-store/xcodegen.log 2>&1 && echo XCODEGEN-OK || { echo XCODEGEN-FAILED; tail -20 /tmp/fleet-store/xcodegen.log; exit 1; }
udid=46511C11-8207-4AEF-B138-0D78E71B49D4
xcrun simctl boot $udid 2>/dev/null
xcrun simctl bootstatus $udid -b > /dev/null
xcrun simctl status_bar $udid override --time 9:41 --dataNetwork wifi --wifiMode active --wifiBars 3 --cellularMode active --cellularBars 4 --batteryState charged --batteryLevel 100
dest="platform=iOS Simulator,id=$udid"
if [[ -z ${SKIP_BUILD:-} ]]; then
  xcodebuild build-for-testing -project Fleet.xcodeproj -scheme FleetPhone -destination $dest -derivedDataPath build/derived -quiet 2>&1 \
    | grep -aE "error:" | head -30
  [[ ${pipestatus[1]} == 0 ]] && echo PHONE-BUILD-OK || { echo PHONE-BUILD-FAILED; exit 1; }
fi
export SITE_MACS='[{"name":"studio","alwaysOn":true,"sample":"studio"},{"name":"den","alwaysOn":true,"sample":"den"},{"name":"nas","alwaysOn":true,"system":"linux","sample":"nas"},{"name":"gaming-pc","system":"windows","sample":"gaming-pc"}]'
for t in ${=TESTS:-site store}; do
  rm -rf build/$t.xcresult
  if [[ $t == site ]]; then only=FleetPhoneUITests/SiteShots/testSiteShots; else only=FleetPhoneUITests/StoreShots/testStoreShots; fi
  TEST_RUNNER_SITE_MACS=$SITE_MACS TEST_RUNNER_SITE_ARGS="-hideSamplesNote YES" TEST_RUNNER_SITE_DARK=0 \
  TEST_RUNNER_STORE_DIR=/private/tmp/fleet-store TEST_RUNNER_STORE_USER=$USER \
    xcodebuild test-without-building -project Fleet.xcodeproj -scheme FleetPhone -destination $dest -derivedDataPath build/derived \
    -only-testing:$only -resultBundlePath build/$t.xcresult 2>&1 | grep -aE "error: |Test Case|\*\*" | head -30
  out=/tmp/fleet-store/shots/$t
  rm -rf $out; mkdir -p $out
  xcrun xcresulttool export attachments --path build/$t.xcresult --output-path $out > /dev/null 2>&1
  /usr/bin/python3 - $out <<'PY'
import json, os, sys
d = sys.argv[1]
for t in json.load(open(os.path.join(d, 'manifest.json'))):
    for a in t.get('attachments', []):
        name = a['suggestedHumanReadableName'].split('_0_')[0]
        os.rename(os.path.join(d, a['exportedFileName']), os.path.join(d, name + '.png'))
PY
  ls $out
done
echo ALL-DONE
