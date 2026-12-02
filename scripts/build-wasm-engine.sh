#!/bin/bash
# Build the WebAssembly engine (the emulator with its RISC-V -> WebAssembly
# JIT) and pack it into the app: SwiftLinux.swiftpm/Resources/engine.svmz.
# Needs a Swift toolchain with the WebAssembly SDK, e.g.
#   swift sdk install <swift-6.x-RELEASE_wasm.artifactbundle.tar.gz>
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd)
SDK=${SWIFT_WASM_SDK:-$(swift sdk list 2>/dev/null | grep -m1 '_wasm$' || true)}
if [ -z "$SDK" ]; then
  echo "No WebAssembly Swift SDK found (swift sdk list)." >&2
  exit 1
fi
BUILD=${BUILD:-$REPO/.build-wasm}
cd "$REPO"
swift build --swift-sdk "$SDK" -c release --build-path "$BUILD" --product WasmEngine \
  -Xswiftc -Ounchecked -Xswiftc -enforce-exclusivity=unchecked -Xlinker --strip-all
WASM="$BUILD/release/WasmEngine.wasm"
ls -l "$WASM"
python3 "$REPO/scripts/svmz.py" pack "$WASM" "$REPO/SwiftLinux.swiftpm/Resources/engine.svmz"
