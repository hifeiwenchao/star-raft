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
assert restored.flows['demo']['captureEndReason'] == 'snapshot'
assert restored.flows['demo']['webSocket'].get('endedAt') is None
print('PASS Python → Swift → Python encrypted session')

for reason in ('paused', 'stopped', 'failed', 'snapshot'):
    flow = dict(id='request', url='https://example.test/', host='example.test', scheme='https',
                method='GET', path='/', port=443, startedAt=1230, httpVersion='HTTP/1.1',
                requestHeaders=[], responseHeaders=[])
    model = CaptureModel()
    model.apply(dict(type='request', flow=flow), memory_size(flow))
    if reason == 'paused':
        model.apply_paused(dict(type='response', flow=dict(id='request', statusCode=503, endedAt=1231,
                                                          responseBody=dict(text='hidden'))))
    else:
        model.finish_capture(reason)
    restored = round_trip(model)
    row = restored.flows['request']
    assert row['captureEndReason'] == reason and row.get('responseBody') is None
    assert row.get('statusCode') == (503 if reason == 'paused' else None)
    assert row.get('endedAt') == (1231 if reason == 'paused' else None)
print('PASS paused, stopped, failed and snapshot state')

for password in (None, '测试-Interop-1'):
    model = session.decode(Path('Tests/Fixtures/session.json').read_bytes())
    for index, content in enumerate([dict(text='a\0b'), dict(mqtt=[dict(packetType='PUBLISH', topic='t', payloadText='a\0b')])]):
        msg = dict(id=str(index), timestamp=1232+index, fromClient=True, byteCount=3,
                   kind='text' if 'text' in content else 'binary', truncated=False, **content)
        model.apply(dict(type='webSocketMessage', flowID='demo', socketMessage=msg), memory_size(msg))
    restored = round_trip(model, password)
    assert [m for m, _ in restored.messages['demo']] == [m for m, _ in model.messages['demo']]
    print('PASS NUL in text and MQTT payload, encrypted =', bool(password))

model = session.decode(Path('Tests/Fixtures/session.json').read_bytes())
model.clear_messages('demo')
packet = dict(packetType='PUBLISH', topic='t', qos=0, payloadText='x')
for i in range(2000):
    msg = dict(id=str(i), timestamp=1231+i, fromClient=False, byteCount=240, kind='binary',
               truncated=False, base64='MAQAAXR4'*40, mqtt=[packet]*40)
    model.apply(dict(type='webSocketMessage', flowID='demo', socketMessage=msg), memory_size(msg))
restored = round_trip(model)
assert not restored.dropped and len(restored.messages['demo']) == 2000
assert [m for m, _ in restored.messages['demo']] == [m for m, _ in model.messages['demo']]
print('PASS 2,000 dense messages with 80,000 PUBLISH packets')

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
