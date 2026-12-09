#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
swift build --product StarRaftJS
ln -s "$(swift build --show-bin-path)/StarRaftJS" "$scratch/StarRaftJS"
swiftc -emit-library -emit-module -module-name CaptureCore Sources/CaptureCore/*.swift -o "$scratch/libCaptureCore.dylib" -emit-module-path "$scratch/CaptureCore.swiftmodule"
swiftc -I "$scratch" -L "$scratch" -lCaptureCore Sources/BangCapture/PythonDecryption.swift engine/tests/DecryptionProcessHarness.swift -o "$scratch/runner-check"
"$scratch/runner-check"
