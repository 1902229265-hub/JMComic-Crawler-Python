#!/bin/bash
set -euo pipefail
# Compile the production sources without an iOS app, Python or account data.
temp=$(mktemp -d)
trap 'rm -rf "$temp"' EXIT
mkdir "$temp/Sources"
cp PocketJM/Discovery/*.swift PocketJM/Routes.swift tests/DiscoveryChecks.swift "$temp/Sources"
cat > "$temp/Package.swift" <<'SWIFT'
// swift-tools-version: 5.9
import PackageDescription
let package = Package(name:"DiscoveryChecks",platforms:[.macOS(.v13)],
    dependencies:[.package(url:"https://github.com/scinfu/SwiftSoup.git",exact:"2.8.8")],
    targets:[.executableTarget(name:"DiscoveryChecks",
        dependencies:[.product(name:"SwiftSoup",package:"SwiftSoup")],path:"Sources")])
SWIFT
cd "$temp"
swift build -j 3
bin="$(swift build --show-bin-path)/DiscoveryChecks"
"$bin"
if [ "${1:-}" = "--public-control" ]; then
    echo 'Independent Pepper&Carrot API check. Not a JM network test.'
    "$bin" live
fi
