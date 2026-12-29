#!/bin/zsh
# Builds Fleet.app, signs it with Developer ID, notarizes it, publishes it as a GitHub
# release and updates the cask in chetangoel01/homebrew-tap.
#
#   ./release.sh                     the whole thing, once the version is typed
#   ./release.sh --confirm=VERSION   the same, with the version given in place of typed, where nothing can be typed
#   ./release.sh --no-publish        stop after the notarized disk image
#   ./release.sh --no-notarize       build and sign only; nothing is uploaded or published
#
# Before running it, raise MARKETING_VERSION in project.yml and commit on main. It publishes main only: it refuses
# another branch, changes not committed and a main that does not build on origin/main, lists what main has that
# origin/main does not, and goes on only once the version is typed. One run at a time. Needs Developer ID cloud
# signing for team P48VDW72LU, a notarytool keychain profile for that team (NOTARY_PROFILE, default
# "meeting-recorder"), xcodegen and a signed-in gh.
set -euo pipefail
cd "${0:A:h}"

publish=1 notarize=1 confirmed=
for argument in "$@"; do
    case $argument in
        --no-publish) publish=0 ;;
        --no-notarize) notarize=0 publish=0 ;;
        --confirm=*) confirmed=${argument#--confirm=} ;;
        *) print -u2 "usage: $0 [--confirm=VERSION] [--no-publish] [--no-notarize]"; exit 2 ;;
    esac
done

team=P48VDW72LU
profile=${NOTARY_PROFILE:-meeting-recorder}
out=build/release
version=$(awk '$1 == "MARKETING_VERSION:" { print $2 }' project.yml)
tag=v$version
dmg=$out/Fleet-$version.dmg

# One run at a time: each starts by emptying $out, and two started at once on 2026-12-10 (a retry while the first
# still ran) pulled each other's files away. The lock goes with the process, however it ends.
zmodload zsh/system
mkdir -p build
touch build/release.lock        # zsystem flock opens the file; it does not make it
zsystem flock -t 1 -f held build/release.lock || { print -u2 "another release.sh is running"; exit 1; }

if (( publish )); then
    gh auth status >/dev/null
    if git rev-parse $tag >/dev/null 2>&1; then print -u2 "tag $tag exists; raise MARKETING_VERSION in project.yml first"; exit 1; fi
    if [[ -n $(git status --porcelain) ]]; then print -u2 "commit before releasing: the working tree has changes"; exit 1; fi
    # Main alone is published: until 2026-12-23, run from another branch, it pushed that branch to main.
    [[ $(git symbolic-ref -q --short HEAD) == main ]] || { print -u2 "check out main first: release.sh publishes main"; exit 1; }
    # Only commits that build on the public main may be pushed: a branch from before the repo
    # went public would upload that older history along with the tag.
    git fetch -q origin main
    git merge-base --is-ancestor origin/main HEAD || { print -u2 "main does not build on origin/main"; exit 1; }
    git ls-remote -q git@github.com:chetangoel01/homebrew-tap.git HEAD >/dev/null
    # The release key, which the checksums are signed with further on (here only whether the keychain holds it).
    security find-generic-password -s 'Fleet release signing key' >/dev/null 2>&1 \
        || { print -u2 "the login keychain holds no 'Fleet release signing key' (helper/releasesign makes one)"; exit 1; }
    # Nothing is published unasked: the version is typed, or given as --confirm=VERSION where nothing can be typed.
    print "Fleet $version from main at $(git rev-parse --short HEAD) goes to GitHub as $tag and to the Homebrew tap."
    ahead=$(git log --oneline origin/main..HEAD)
    if [[ -n $ahead ]]; then print "These commits on main are not on origin/main yet, and are pushed with it:\n$ahead"; fi
    if [[ -z $confirmed ]]; then
        [[ -t 0 ]] || { print -u2 "nothing to type the version into: run it in a terminal, or pass --confirm=$version"; exit 1; }
        read -r "confirmed?Type $version to publish it: "
    fi
    [[ $confirmed == $version ]] || { print -u2 "not published: the version typed is not $version"; exit 1; }
fi

rm -rf $out
mkdir -p $out
FLEET_SKIP_TAILSCALEKIT=1 xcodegen generate --quiet       # the Mac app alone: no need for the iPhone's Tailscale kit

print "==> Archiving $version"
xcodebuild archive -project Fleet.xcodeproj -scheme Fleet -configuration Release \
    -destination 'generic/platform=macOS' -archivePath $out/Fleet.xcarchive -allowProvisioningUpdates -quiet

print "==> Signing with Developer ID"
cat > $out/exportOptions.plist <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key><string>developer-id</string>
    <key>teamID</key><string>$team</string>
    <key>signingStyle</key><string>automatic</string>
    <key>destination</key><string>export</string>
</dict>
</plist>
PLIST
xcodebuild -exportArchive -archivePath $out/Fleet.xcarchive -exportOptionsPlist $out/exportOptions.plist \
    -exportPath $out/export -allowProvisioningUpdates
app=$out/export/Fleet.app

codesign --verify --deep --strict $app
for code in $app $app/Contents/Helpers/fleetd $app/Contents/Helpers/cooler; do
    details=$(codesign -dvv $code 2>&1)
    [[ $details == *"Authority=Developer ID Application"* ]] || { print -u2 "$code is not signed with Developer ID"; exit 1; }
    [[ $details == *"(runtime)"* ]] || { print -u2 "$code lacks the hardened runtime"; exit 1; }
done
reported=$($app/Contents/Helpers/fleetd --once | /usr/bin/python3 -I -c 'import json,sys; print(json.load(sys.stdin)["build"])')
[[ $reported == $version ]] || { print -u2 "the helper reports $reported, not $version"; exit 1; }

if (( notarize )); then
    print "==> Notarizing the app"
    ditto -c -k --keepParent $app $out/Fleet-notarize.zip
    xcrun notarytool submit $out/Fleet-notarize.zip --keychain-profile $profile --wait
    xcrun stapler staple $app
    spctl -a -vv --type execute $app
fi

print "==> Making the disk image"
mkdir $out/dmg-root
cp -R $app $out/dmg-root/
hdiutil create -quiet -volname Fleet -srcfolder $out/dmg-root -format UDZO $dmg

if (( notarize )); then
    # The image is notarized as well as the app: an unstapled image is refused even when its app is fine.
    print "==> Notarizing the disk image"
    xcrun notarytool submit $dmg --keychain-profile $profile --wait
    xcrun stapler staple $dmg
fi
# The same image under a name that never changes, for the site's Download for Mac
# (releases/latest/download/Fleet.dmg). The cask and the release checks keep using the versioned one.
latest_dmg=$PWD/$out/Fleet.dmg
cp $dmg $latest_dmg

print "==> Packing the helpers for Linux and Windows"
# What a Linux machine's or Windows PC's owner downloads from the release: the helper with its installer (helper/).
helper/build.sh
# Whole paths: zip writes from inside build/helper-windows, where $out does not lead (0.4.10's first run stopped there).
helpers=($PWD/$out/Fleet-helper-linux.tar.gz $PWD/$out/Fleet-helper-windows.zip)
tar -czf $helpers[1] -C build helper
(cd build/helper-windows && zip -q -X $helpers[2] fleetd-windows-amd64.exe fleetd-windows-arm64.exe install.ps1)

print "==> Checksums"
# SHA256SUMS lists the downloads. Published, it goes with SHA256SUMS.sig, its signature with Fleet's release key, whose
# private half is in this Mac's login keychain ("Fleet release signing key") and whose public half every helper carries
# (releaseKey in helper/update.go): a helper takes an update only from a release with both, and checks them first. The
# private half goes from the keychain into the signing through a pipe, and nowhere else.
sums=$PWD/$out/SHA256SUMS
(cd $out && shasum -a 256 ${dmg:t} ${latest_dmg:t} ${helpers[1]:t} ${helpers[2]:t} > SHA256SUMS)
if (( publish )); then
    path=(/opt/homebrew/bin /usr/local/go/bin $path)
    release_key=$(sed -n 's/^[[:space:]]*releaseKey[[:space:]]*=[[:space:]]*"\(.*\)"$/\1/p' helper/update.go)
    [[ -n $release_key ]] || { print -u2 "helper/update.go has no release key (helper/releasesign makes one)"; exit 1; }
    security find-generic-password -s 'Fleet release signing key' -w | (cd helper && go run ./releasesign sign $sums)
    (cd helper && go run ./releasesign verify $sums $release_key)
fi

if (( publish )); then
    # The checksum first, and checked: taken inside sed's argument, a shasum that failed went unnoticed by set -e
    # and would have published the cask with an empty sha256.
    sha=$(shasum -a 256 $dmg | cut -d' ' -f1)
    [[ ${#sha} == 64 && $sha != *[^0-9a-f]* ]] || { print -u2 "no checksum for $dmg"; exit 1; }

    print "==> Publishing $tag"
    git tag $tag
    git push --atomic origin HEAD:main $tag
    gh release create $tag $dmg $latest_dmg $helpers $sums $sums.sig --repo chetangoel01/fleet --title "Fleet $version" --generate-notes

    print "==> Updating the Homebrew tap"
    tap=$out/homebrew-tap
    git clone -q git@github.com:chetangoel01/homebrew-tap.git $tap
    sed -e "s/^  version \".*\"/  version \"$version\"/" \
        -e "s/^  sha256 \".*\"/  sha256 \"$sha\"/" fleet.rb > $tap/Casks/fleet.rb
    if ! grep -q '^## Fleet' $tap/README.md; then
        cat >> $tap/README.md <<'README'

## Fleet

```bash
brew install --cask chetangoel01/tap/fleet
```

Menu bar status for a few Macs, read from a small helper on each.
Upgrade with `brew upgrade --cask fleet`. Source and releases:
https://github.com/chetangoel01/fleet
README
    fi
    git -C $tap add Casks/fleet.rb README.md
    git -C $tap commit -qm "fleet $version"
    git -C $tap push -q origin main
fi

print "==> Done: $dmg"
