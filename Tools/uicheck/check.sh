#!/bin/bash
# Type-check the iPad app (Core + App) on Linux against minimal UIKit/SwiftUI stand-ins.
# This catches Swift errors in our own code; it cannot validate Apple API details.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
WORK=${WORK:-/tmp/swiftlinux-uicheck}
rm -rf "$WORK/Sources/AppModule"
mkdir -p "$WORK/Sources"
for m in Combine UniformTypeIdentifiers UIKit SwiftUI WebKit; do
  rm -rf "$WORK/Sources/$m"; cp -r "$HERE/$m" "$WORK/Sources/$m"
done
mkdir -p "$WORK/Sources/AppModule"
cp -r "$REPO/SwiftLinux.swiftpm/Core" "$WORK/Sources/AppModule/Core"
cp -r "$REPO/SwiftLinux.swiftpm/App" "$WORK/Sources/AppModule/App"
# Objective-C selectors are unavailable on Linux.
find "$WORK/Sources/AppModule/App" -name '*.swift' -exec sed -i -E 's/#selector\(([A-Za-z_]+(\([^)]*\))?)\)/Selector("\1")/g; s/@objc //g' {} +
cat > "$WORK/Package.swift" <<'PKG'
// swift-tools-version: 5.9
import PackageDescription
let package = Package(
    name: "UICheck",
    targets: [
        .target(name: "Combine"),
        .target(name: "UniformTypeIdentifiers"),
        .target(name: "UIKit"),
        .target(name: "SwiftUI", dependencies: ["UIKit", "Combine", "UniformTypeIdentifiers"]),
        .target(name: "WebKit", dependencies: ["UIKit"]),
        .executableTarget(name: "AppModule", dependencies: ["SwiftUI", "UIKit", "Combine", "UniformTypeIdentifiers", "WebKit"]),
    ]
)
PKG
cd "$WORK"
if swift build > build.log 2>&1; then
  echo "UI type-check passed"
else
  grep -E "error:" build.log | grep -v "failed with a nonzero exit code" | sed 's/\x1b\[[0-9;]*m//g' | sort -u
  exit 1
fi
