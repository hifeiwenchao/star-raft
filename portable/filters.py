"""Structured capture and MQTT filters shared by both Tk desktops."""
import json
import operator
import re
from functools import lru_cache
from urllib.parse import urlsplit


def topic_matches(topic, pattern):
    parts, levels = pattern.split('/'), topic.split('/')
    if topic.startswith('$') and parts[0] in ('+', '#'):
        return False
    for i, part in enumerate(parts):
        if part == '#':
            return i == len(parts) - 1
        if i >= len(levels) or part not in ('+', levels[i]):
            return False
    return len(parts) == len(levels)


_MISSING = object()


def _lookup(text, parts):
    if not text:
        return _MISSING
    try:
        node = json.loads(text)
        for part in parts:
            if isinstance(node, str):
                node = json.loads(node)
            node = node[int(part)] if isinstance(node, list) and part.isdecimal() else node[part]
        return node
    except (RecursionError, ValueError, KeyError, TypeError, IndexError):
        return _MISSING


def field(text, path):
    node = _lookup(text, path.split('.'))
    if node is _MISSING:
        return None
    try:
        return json.dumps(node, ensure_ascii=False, sort_keys=True)
    except (RecursionError, ValueError, TypeError):
        return None


def _comparison(value):
    m = re.fullmatch(r'(>=|<=|>|<|=)?(\d+(?:\.\d+)?)(ms|s|kb|mb|b)?', value)
    if not m:
        return lambda actual: False
    op, n, unit = m.groups()
    target = float(n) * {'s': 1000, 'kb': 1024, 'mb': 1048576}.get(unit, 1)
    compare = {'>': operator.gt, '<': operator.lt, '>=': operator.ge, '<=': operator.le}.get(op, operator.eq)
    return lambda actual: actual is not None and compare(actual, target)


def _matcher(key, raw):
    value = raw.casefold()
    if key in ('status', 'duration', 'size'):
        compare = _comparison(value)
    if key == 'json':
        parts = raw.split('.')

    def test(flow, messages, favorite):
        match key:
            case 'method': return value == flow.get('method', '').casefold()
            case 'url': return value in (flow.get('mappedURL') or flow.get('url', '')).casefold()
            case 'host':
                try:
                    return any(value in (urlsplit(flow.get(k) or '').hostname or '').casefold() for k in ('url', 'mappedURL'))
                except ValueError:
                    return False
            case 'status': return compare(flow.get('statusCode'))
            case 'duration':
                return flow.get('endedAt') is not None and compare((flow['endedAt'] - flow['startedAt']) * 1000)
            case 'size': return compare((flow.get('responseBody') or {}).get('byteCount'))
            case 'type': return value in (flow.get('responseBody') or {}).get('mimeType', '').lower()
            case 'protocol':
                socket = flow.get('webSocket')
                if value == 'mqtt':
                    return ((socket or {}).get('subprotocol') or '').lower().startswith('mqtt') or any(m.get('mqtt') for m, _ in messages)
                return value in ('ws', 'websocket') if socket else value == 'http'
            case 'topic': return any(topic_matches(p['topic'], raw) for m, _ in messages for p in m.get('mqtt') or [] if p.get('topic'))
            case 'body' | 'json':
                for side in ('requestBody', 'responseBody'):
                    text = (flow.get(side) or {}).get('text') or ''
                    if key == 'body' and value in text.casefold():
                        return True
                    if key == 'json' and _lookup(text, parts) is not _MISSING:
                        return True
                return False
            case 'is':
                if value == 'error':
                    return bool(flow.get('error')) or (flow.get('statusCode') or 0) >= 400
                if value == 'favorite':
                    return favorite
                if value == 'mapped':
                    return bool(flow.get('mappedURL'))
                mime = (flow.get('responseBody') or {}).get('mimeType', '').lower()
                return value == 'static' and mime.startswith(('image/', 'font/', 'text/css', 'application/javascript'))
            case _:
                return any(value in str(flow.get(k) or '').casefold() for k in ('url', 'mappedURL', 'method', 'host', 'statusCode'))
    return test


# Keep just the current query plan, never a flow, body or decoded JSON tree.
@lru_cache(maxsize=1)
def _compile(query):
    terms = query.split()
    keys = {'method', 'status', 'duration', 'topic', 'url', 'host', 'size', 'type', 'protocol', 'is', 'body', 'json'}
    if not any(':' in t and t.lstrip('-').partition(':')[0].lower() in keys for t in terms):
        return ((_matcher('', query), False),)
    checks = []
    for term in terms:
        token = term.removeprefix('-')
        key, _, raw = token.partition(':')
        key = key.lower()
        if key not in keys:
            raw = token
        if key in ('method', 'status', 'duration', 'size', 'type', 'is'):
            cost = 0
        elif key in ('body', 'json', 'topic'):
            cost = 2
        else:
            cost = 1
        checks.append((cost, _matcher(key, raw), term.startswith('-')))
    checks.sort(key=lambda item: item[0])
    return tuple((test, negative) for _, test, negative in checks)


def matches(flow, messages, favorite, query):
    for test, negative in _compile(query):
        if test(flow, messages, favorite) == negative:
            return False
    return True
