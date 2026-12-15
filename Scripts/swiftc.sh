#!/bin/sh
set -eu
build=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)/build
mkdir -p "$build"
developer_dir=${DEVELOPER_DIR:-$(/usr/bin/xcode-select -p)}
sdk=$(/usr/bin/env DEVELOPER_DIR="$developer_dir" /usr/bin/xcrun --sdk macosx --show-sdk-path)
# Some Command Line Tools upgrades leave two identical SwiftBridging maps.
# Hide only the obsolete duplicate for this compilation.
maps="$developer_dir/usr/include/swift"
if [ -f "$maps/module.modulemap" ] && /usr/bin/diff -q -I "^// Copyright" "$maps/module.modulemap" "$maps/bridging.modulemap" >/dev/null 2>&1; then
    : > "$build/empty.modulemap"
    printf '{"version":0,"roots":[{"type":"file","name":"%s/module.modulemap","external-contents":"%s/empty.modulemap"}]}\n' \
        "$maps" "$build" > "$build/swift-overlay.json"
    set -- -vfsoverlay "$build/swift-overlay.json" "$@"
fi
/usr/bin/env DEVELOPER_DIR="$developer_dir" /usr/bin/xcrun --sdk macosx swiftc -parse-as-library \
    -O -target arm64-apple-macosx13.0 -sdk "$sdk" \
    "$@"
