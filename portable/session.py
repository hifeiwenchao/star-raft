"""Version 1 .starraft document and authenticated session envelope."""
import hashlib
import json
import math
import os
from pathlib import Path
import tempfile
import time
from datetime import datetime
from Crypto.Cipher import AES
from portable.capture_model import CaptureModel, memory_size

MAGIC = b'StarRaft-AES1\n'
LIMIT = 128 << 20


def key(password, salt):
    return hashlib.pbkdf2_hmac('sha256', password.encode(), salt, 600000, dklen=32)


def seal(data, password):
    salt, nonce = os.urandom(16), os.urandom(12)
    cipher = AES.new(key(password, salt), AES.MODE_GCM, nonce=nonce)
    cipher.update(MAGIC + salt)
    ciphertext, tag = cipher.encrypt_and_digest(data)
    return MAGIC + salt + nonce + ciphertext + tag


def unseal(data, password):
    start = len(MAGIC)
    if not password or len(data) < start + 44:
        raise ValueError('请检查密码及文件完整性。')
    salt = data[start:start+16]
    cipher = AES.new(key(password, salt), AES.MODE_GCM, nonce=data[start+16:start+28])
    cipher.update(MAGIC + salt)
    try:
        return cipher.decrypt_and_verify(data[start+28:-16], data[-16:])
    except ValueError as exc:
        raise ValueError('密码错误或加密会话已损坏。') from exc


def write(path, data):
    with tempfile.NamedTemporaryFile(dir=Path(path).parent, delete=False) as temp:
        pending = Path(temp.name)
        try:
            temp.write(data)
            temp.flush()
            os.fsync(temp.fileno())
        except BaseException:
            temp.close()
            pending.unlink(missing_ok=True)
            raise
    try:
        os.replace(pending, path)
    finally:
        pending.unlink(missing_ok=True)


def encode(model, password=None):
    rows = []
    for fid, flow in model.flows.items():
        row = dict(flow)
        row['socketMessages'] = [msg for msg, _ in model.messages.get(fid, ())]
        row['socketDroppedMessages'] = model.drops.get(fid, 0)
        mark = dict(row.get('annotation') or {})
        mark.update(isFavorite=fid in model.favorites, note=mark.get('note', ''))
        row['annotation'] = mark
        rows.append(row)
    data = json.dumps(dict(version=1, savedAt=time.time(), flows=rows), ensure_ascii=False,
                      allow_nan=False, separators=(',', ':')).encode()
    if len(data) > LIMIT:
        raise ValueError('文件超过 128 MiB。')
    return seal(data, password) if password else data


def check(condition):
    if not condition:
        raise ValueError('会话格式无效或超出容量限制。')


def strings(record, names):
    check(isinstance(record, dict))
    for name in names.split():
        value = record.get(name)
        if value is not None:
            check(isinstance(value, str) and '\x00' not in value)
            value.encode('utf-8')


def validate_message(msg):
    strings(msg, 'id text base64 kind')
    check(msg.get('id') and msg['kind'] in ('text', 'binary') and type(msg['fromClient']) is bool)
    datetime.fromtimestamp(msg['timestamp'])
    packets = msg.get('mqtt') or []
    check(isinstance(packets, list) and len(packets) <= 128)
    for packet in packets:
        strings(packet, 'packetType topic payloadText payloadBase64 error')
        check(packet.get('packetType'))


def decode(data, password=None):
    if data.startswith(MAGIC):
        data = unseal(data, password)
    check(len(data) <= LIMIT)
    document = json.loads(data)
    check(isinstance(document, dict) and document.get('version') == 1 and math.isfinite(document['savedAt']))
    flows = document['flows']
    check(isinstance(flows, list) and len(flows) <= 20000)
    model = CaptureModel(max_flows=20000, budget=256 << 20, max_messages=10000, per_flow=32 << 20)
    for row in flows:
        strings(row, 'id url mappedURL method scheme host path httpVersion error reason')
        fid = row['id']
        check(fid and fid not in model.flows and row['url'] and row['method'] and 1 <= row['port'] <= 65535)
        check(math.isfinite(row['startedAt']) and (row.get('endedAt') is None or math.isfinite(row['endedAt'])))
        check(row.get('statusCode') is None or type(row['statusCode']) is int)
        for side in ('request', 'response'):
            for h in row[side+'Headers']:
                strings(h, 'name value')
                check(isinstance(h.get('name'), str) and isinstance(h.get('value'), str))
            body = row.get(side+'Body')
            if body is not None:
                strings(body, 'base64 mimeType')
                check(body.get('text') is None or isinstance(body['text'], str))
                check(type(body['byteCount']) is int and body['byteCount'] >= 0)
        ws = row.get('webSocket')
        if ws is not None:
            strings(ws, 'state subprotocol')
            check(ws['state'] in ('open', 'closed'))
            if ws['state'] == 'open':
                ws.update(state='closed', closeReason='已保存的会话')
        messages = row.pop('socketMessages', None) or []
        check(isinstance(messages, list) and len(messages) <= 10000)
        model.apply(dict(type='request', flow=row), memory_size(row))
        if (row.get('annotation') or {}).get('isFavorite'):
            model.favorites.add(fid)
        seen = set()
        for msg in messages:
            validate_message(msg)
            check(msg['id'] not in seen)
            seen.add(msg['id'])
            model.apply(dict(type='webSocketMessage', flowID=fid, socketMessage=msg), memory_size(msg))
        check(not model.evictions and not model.dropped)
        previous = row.get('socketDroppedMessages') or 0
        check(type(previous) is int and previous >= 0)
        model.drops[fid] = previous
    model.dropped = sum(model.drops.values())
    return model
