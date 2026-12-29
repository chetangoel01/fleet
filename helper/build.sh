#!/bin/sh
# Builds Fleet's helper for Linux into build/helper/: fleetd-linux-amd64.gz and fleetd-linux-arm64.gz (64-bit PCs and
# servers, and 64-bit Raspberry Pi OS and other ARM machines), with install.sh and fleetd.service beside them. Fleet for
# iPhone carries the folder, to put the helper on a machine over SSH (iOS/Remote/HelperInstall.swift).
#
# And for Windows into build/helper-windows/: fleetd-windows-amd64.exe and fleetd-windows-arm64.exe with install.ps1,
# the folder a Windows PC's owner runs install.ps1 from. The iPhone app does not carry it.
#
#   helper/build.sh                 the build; fails without Go
#   helper/build.sh --if-possible   what xcodegen runs first (project.yml): without Go, a warning and an empty folder,
#                                   and the iPhone app says the installer is missing when asked
#
# Needs Go (brew install go): the same Go the iPhone's Tailscale kit is built with. The version is project.yml's.
set -eu
export PATH="/opt/homebrew/bin:/usr/local/go/bin:$PATH"
root=$(cd "$(dirname "$0")/.." && pwd)
out=$root/build/helper
windows=$root/build/helper-windows
mkdir -p "$out" "$windows"
cp "$root/helper/install.sh" "$root/helper/fleetd.service" "$out/"
cp "$root/helper/install.ps1" "$windows/"
if ! command -v go > /dev/null; then
    rm -f "$out"/fleetd-*.gz "$windows"/fleetd-*.exe
    [ "${1:-}" = --if-possible ] && { echo "warning: Go is needed to build Fleet's helper for Linux (brew install go); the iPhone app is built without it." >&2; exit 0; }
    echo "Go is needed to build Fleet's helper for Linux: brew install go" >&2
    exit 1
fi
version=$(awk '$1 == "MARKETING_VERSION:" { print $2 }' "$root/project.yml")
cd "$root/helper"
for arch in amd64 arm64; do
    CGO_ENABLED=0 GOOS=linux GOARCH=$arch go build -trimpath -ldflags "-s -w -X main.version=$version" -o "$out/fleetd-linux-$arch" .
    gzip -9nf "$out/fleetd-linux-$arch"
done
for arch in amd64 arm64; do
    CGO_ENABLED=0 GOOS=windows GOARCH=$arch go build -trimpath -ldflags "-s -w -X main.version=$version" -o "$windows/fleetd-windows-$arch.exe" .
done
