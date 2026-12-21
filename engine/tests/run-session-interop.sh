#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
swiftc -emit-library -emit-module -module-name CaptureCore Sources/CaptureCore/*.swift -o "$scratch/libCaptureCore.dylib" -emit-module-path "$scratch/CaptureCore.swiftmodule"
swiftc -I "$scratch" -L "$scratch" -lCaptureCore engine/tests/SessionInterop.swift -o "$scratch/interop"
python - "$scratch" <<'PY'
from portable import session
from portable.capture_model import CaptureModel, memory_size
from pathlib import Path
import subprocess
import sys
folder = Path(sys.argv[1])
source, result = folder / 'source', folder / 'result'

def round_trip(model, password=None):
    source.write_bytes(session.encode(model, password))
    subprocess.run([folder / 'interop', source, result], check=True)
    data = result.read_bytes()
    assert data.startswith(session.MAGIC) == bool(password)
    return session.decode(data, password)

model = session.decode(Path('Tests/Fixtures/session.json').read_bytes())
restored = round_trip(model, '测试-Interop-1')
assert restored.favorites == {'demo'} and restored.messages['demo'][0][0]['mqtt'][0]['topic'] == 'sample'
print('PASS Python → Swift → Python encrypted session')

# Nine connections fit the default desktop budgets, but together exceed 64 MiB.
for char, password in [('A', None), ('/', '测试-Interop-1')]:
    model = CaptureModel()
    payload = char * (128 << 10)
    for i in range(9):
        fid = str(i)
        flow = dict(id=fid, url='https://example.test/ws', host='example.test', scheme='https',
                    method='GET', path='/ws', port=443, startedAt=1230, httpVersion='HTTP/1.1',
                    statusCode=101, requestHeaders=[], responseHeaders=[], webSocket=dict(state='open'))
        event = dict(type='request', flow=flow)
        model.apply(event, memory_size(event))
        for j in range(60):
            msg = dict(id=f'{i}-{j}', timestamp=1231+j, fromClient=False, byteCount=len(payload),
                       kind='text', truncated=False, text=payload)
            event = dict(type='webSocketMessage', flowID=fid, socketMessage=msg)
            model.apply(event, memory_size(event))
    assert not model.evictions and not model.dropped
    restored = round_trip(model, password)
    assert list(restored.flows) == list(model.flows) and not restored.dropped
    for fid in model.flows:
        assert [msg for msg, _ in restored.messages[fid]] == [msg for msg, _ in model.messages[fid]]
    print('PASS 67.5 MiB, 540 messages, encrypted =', bool(password))
PY
