#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
swiftc -emit-library -emit-module -module-name CaptureCore Sources/CaptureCore/*.swift -o "$scratch/libCaptureCore.dylib" -emit-module-path "$scratch/CaptureCore.swiftmodule"
swiftc -I "$scratch" -L "$scratch" -lCaptureCore engine/tests/SessionInterop.swift -o "$scratch/interop"
python - "$scratch" <<'PY'
from portable import session
from pathlib import Path
import subprocess
import sys
folder = Path(sys.argv[1])
model = session.decode(Path('Tests/Fixtures/session.json').read_bytes())
source, result = folder / 'source', folder / 'result'
source.write_bytes(session.encode(model, '测试-Interop-1'))
subprocess.run([folder / 'interop', source, result], check=True)
restored = session.decode(result.read_bytes(), '测试-Interop-1')
assert restored.favorites == {'demo'} and restored.messages['demo'][0][0]['mqtt'][0]['topic'] == 'sample'
print('PASS Python → Swift → Python encrypted session')
PY
