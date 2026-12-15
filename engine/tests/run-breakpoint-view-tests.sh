#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
scratch=$(mktemp -d "${TMPDIR:-/tmp}/star-raft-breakpoint-view.XXXXXX")
trap 'rm -rf "$scratch"' EXIT INT TERM
swiftc -emit-library -emit-module -module-name CaptureCore Sources/CaptureCore/*.swift -o "$scratch/libCaptureCore.dylib" -emit-module-path "$scratch/CaptureCore.swiftmodule"
swiftc -I "$scratch" -L "$scratch" -lCaptureCore Sources/BangCapture/LibraryFiles.swift Sources/BangCapture/RequestLibrary.swift Sources/BangCapture/RequestEditorView.swift Sources/BangCapture/BreakpointView.swift engine/tests/BreakpointViewHarness.swift -o "$scratch/breakpoint-view-harness"
"$scratch/breakpoint-view-harness"
