#!/bin/bash
# Local macOS storage compatibility check. Run from any directory. Optional arguments
# are trusted release commits. Set LUMEN_UPGRADE_MIB=512 to exercise large archives.
# Use --modern REF for versions that already write checksummed restore points
# and understand extended preferences. The default refs predate both features.
# This does not install, open or replace an application.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d "${TMPDIR:-/tmp}/lumen-upgrade.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT

build_fixture() {
    local dir=$1
    shift
    mkdir -p "$dir/Sources/Fixture"
    cp scripts/fixtures/ProfileUpgrade.swift "$dir/Sources/Fixture/main.swift"
    cat > "$dir/Package.swift" <<'SWIFT'
// swift-tools-version:5.9
import PackageDescription
let package = Package(name: "Upgrade", platforms: [.macOS(.v14)], targets: [
    .target(name: "BrowserCore"),
    .executableTarget(name: "Fixture", dependencies: ["BrowserCore"])
])
SWIFT
    swift build --package-path "$dir" --jobs 4 --product Fixture "$@"
}

mkdir -p "$tmp/current/Sources"
cp -R Sources/BrowserCore "$tmp/current/Sources/"
build_fixture "$tmp/current" -Xswiftc -DCURRENT
if [ "${LUMEN_UPGRADE_MIB:-0}" != 0 ]; then
    "$tmp/current/.build/debug/Fixture" write "$tmp/current/vault"
    "$tmp/current/.build/debug/Fixture" roundtrip "$tmp/current/vault"
    "$tmp/current/.build/debug/Fixture" reopen "$tmp/current/vault"
    echo "PASS working tree -> working tree (large restore point and undo)"
fi
operation=upgrade
if [ "${1:-}" = --modern ]; then
    shift
    [ "$#" -gt 0 ] || { echo "--modern needs a release commit" >&2; exit 2; }
    operation=roundtrip
fi
if [ "$#" -eq 0 ]; then set -- 6fabb879 bf96f68b; fi
for ref in "$@"; do
    commit=$(git rev-parse --verify --end-of-options "$ref^{commit}")
    dir=$(mktemp -d "$tmp/previous.XXXXXXXX")
    git archive "$commit" Sources/BrowserCore | tar -xf - -C "$dir"
    build_fixture "$dir"
    "$dir/.build/debug/Fixture" write "$dir/vault"
    "$tmp/current/.build/debug/Fixture" "$operation" "$dir/vault"
    "$dir/.build/debug/Fixture" reopen "$dir/vault"
    echo "PASS $commit -> working tree -> $commit (profile data and restore point compatibility)"
    # A current reader must accept the extended fields. Only legacy readers
    # are expected to refuse the write below.
    if [ "$operation" = roundtrip ]; then continue; fi
    "$tmp/current/.build/debug/Fixture" add-local "$dir/vault"
    "$dir/.build/debug/Fixture" legacy-refuse "$dir/vault"
    "$tmp/current/.build/debug/Fixture" check-local "$dir/vault"
    echo "PASS old reader and writer refused, templates, projects and pins retained"
    "$tmp/current/.build/debug/Fixture" clear-local "$dir/vault"
    "$dir/.build/debug/Fixture" legacy-compatible "$dir/vault"
    echo "PASS legacy settings write after removing the last extended field"
done
