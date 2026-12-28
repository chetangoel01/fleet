#!/bin/zsh
# Builds TailscaleKit.xcframework, Tailscale's own Swift kit for putting a Tailscale connection inside an app, from
# Tailscale's source (github.com/tailscale/libtailscale, BSD-3-Clause) at the commit below, into
# build/TailscaleKit.xcframework, which project.yml embeds in the iPhone app. Nobody's prebuilt copy is used.
#
#   iOS/Tailnet/build-tailscalekit.sh                # about five minutes the first time; nothing to do once built
#   iOS/Tailnet/build-tailscalekit.sh --if-possible  # what xcodegen runs first (project.yml, preGenCommand)
#
# Needs Go (brew install go) and Xcode. The kit's Go half carries Tailscale itself (tailscale.com, the version in
# libtailscale's go.mod at that commit). With --if-possible, a Mac without Go, or a build that fails, gets a warning
# and the project is made anyway: the Mac targets do not need the kit, and the iPhone app says what is missing when it
# is built. FLEET_SKIP_TAILSCALEKIT=1 skips it (release.sh, which builds the Mac app alone).
set -eu
commit=6e39932dde8ba75d13a79281cb0792d78e74e79f      # 2026-12-08, tailscale.com v1.106.3
export PATH=/opt/homebrew/bin:/usr/local/go/bin:$PATH
root=${0:A:h:h:h}
src=$root/build/libtailscale
out=$root/build/TailscaleKit.xcframework
log=$root/build/tailscalekit.log
lenient=0
[[ ${1:-} == --if-possible ]] && lenient=1

[[ -d $out && -f $out/.commit && $(<$out/.commit) == $commit ]] && exit 0
[[ ${FLEET_SKIP_TAILSCALEKIT:-} == 1 ]] && exit 0

give_up() {
    if (( lenient )); then
        print -u2 "warning: $1 The iPhone app needs it (iOS/Tailnet/build-tailscalekit.sh); the Mac targets do not."
        exit 0
    fi
    print -u2 "$1"
    exit 1
}

command -v go > /dev/null || give_up "Go is needed to build Tailscale's kit: brew install go."
mkdir -p $root/build
print "Building Tailscale's kit for the iPhone app from source, once (about five minutes; log in build/tailscalekit.log)"
if ! {
    { [[ -d $src/.git ]] || git clone -q https://github.com/tailscale/libtailscale.git $src } &&
    git -C $src fetch -q origin $commit &&
    git -C $src checkout -q --force --detach $commit &&
    git -C $src clean -qfdx &&
    ( cd $src/swift && make ios-fat )
} > $log 2>&1; then
    tail -20 $log >&2
    give_up "Tailscale's kit did not build: see build/tailscalekit.log."
fi
rm -rf $out
cp -R $src/swift/build/Build/Products/Release-iphonefat/TailscaleKit.xcframework $out
print $commit > $out/.commit
print "built $out"
