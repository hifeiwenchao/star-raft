#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
scratch=$(mktemp -d "${TMPDIR:-/tmp}/star-raft-runtime.XXXXXX")
trap 'rm -rf "$scratch"' EXIT INT TERM
swiftc -emit-library -emit-module -module-name CaptureCore Sources/CaptureCore/*.swift -o "$scratch/libCaptureCore.dylib" -emit-module-path "$scratch/CaptureCore.swiftmodule"
swiftc -I "$scratch" -L "$scratch" -lCaptureCore Sources/BangCapture/CaptureEngine.swift engine/tests/RuntimeHarness.swift -o "$scratch/runtime-harness"
"$scratch/runtime-harness"
