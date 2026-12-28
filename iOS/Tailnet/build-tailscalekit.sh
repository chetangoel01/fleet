#!/bin/zsh
# Builds TailscaleKit.xcframework, Tailscale's own Swift kit for putting a Tailscale connection inside an app, from
# Tailscale's source (github.com/tailscale/libtailscale, BSD-3-Clause) at the commit below, into
# build/TailscaleKit.xcframework, which project.yml embeds in the iPhone app. Nobody's prebuilt copy is used.
#
#   iOS/Tailnet/build-tailscalekit.sh        # about five minutes the first time; nothing to do once built
#
# Needs Go (brew install go) and Xcode. The kit's Go half carries Tailscale itself (tailscale.com, the version in
# libtailscale's go.mod at that commit).
set -eu
commit=6e39932dde8ba75d13a79281cb0792d78e74e79f      # 2026-12-08, tailscale.com v1.106.3
export PATH=/opt/homebrew/bin:/usr/local/go/bin:$PATH
root=${0:A:h:h:h}
src=$root/build/libtailscale
out=$root/build/TailscaleKit.xcframework
[[ -d $out && -f $out/.commit && $(<$out/.commit) == $commit ]] && exit 0

command -v go > /dev/null || { print "Go is needed to build Tailscale's kit: brew install go"; exit 1; }
[[ -d $src/.git ]] || git clone -q https://github.com/tailscale/libtailscale.git $src
git -C $src fetch -q origin $commit
git -C $src checkout -q --force --detach $commit
git -C $src clean -qfdx
( cd $src/swift && make ios-fat )
rm -rf $out
cp -R $src/swift/build/Build/Products/Release-iphonefat/TailscaleKit.xcframework $out
print $commit > $out/.commit
print "built $out"
