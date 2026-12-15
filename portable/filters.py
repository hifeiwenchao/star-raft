"""Structured capture and MQTT filters shared by both Tk desktops."""
import json
import operator
import re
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


def field(text, path):
    try:
        node = json.loads(text)
        for part in path.split('.'):
            if isinstance(node, str):
                node = json.loads(node)
            node = node[int(part)] if isinstance(node, list) and part.isdecimal() else node[part]
        return json.dumps(node, ensure_ascii=False, sort_keys=True)
    except (RecursionError, ValueError, KeyError, TypeError, IndexError):
        return None


def number(actual, value):
    m = re.fullmatch(r'(>=|<=|>|<|=)?(\d+(?:\.\d+)?)(ms|s|kb|mb|b)?', value)
    if not m or actual is None:
        return False
    op, n, unit = m.groups()
    target = float(n) * {'s': 1000, 'kb': 1024, 'mb': 1048576}.get(unit, 1)
    return {'>': operator.gt, '<': operator.lt, '>=': operator.ge, '<=': operator.le}.get(op, operator.eq)(actual, target)


def matches(flow, messages, favorite, query):
    def free(text):
        return any(text.casefold() in str(flow.get(k) or '').casefold() for k in ('url', 'mappedURL', 'method', 'host', 'statusCode'))

    terms = query.split()
    keys = {'method', 'status', 'duration', 'topic', 'url', 'host', 'size', 'type', 'protocol', 'is', 'body', 'json'}
    if not any(':' in t and t.lstrip('-').partition(':')[0].lower() in keys for t in terms):
        return free(query)
    response = flow.get('responseBody') or {}
    mime = response.get('mimeType', '').lower()
    socket = flow.get('webSocket')

    def test(term):
        key, _, raw = term.partition(':')
        value = raw.casefold()
        match key.lower():
            case 'method': return value == flow.get('method', '').casefold()
            case 'url': return value in (flow.get('mappedURL') or flow.get('url', '')).casefold()
            case 'host':
                try:
                    return any(value in (urlsplit(flow.get(k) or '').hostname or '').casefold() for k in ('url', 'mappedURL'))
                except ValueError:
                    return False
            case 'status': return number(flow.get('statusCode'), value)
            case 'duration':
                return flow.get('endedAt') is not None and number((flow['endedAt'] - flow['startedAt']) * 1000, value)
            case 'size': return number(response.get('byteCount'), value)
            case 'type': return value in mime
            case 'protocol':
                if value == 'mqtt':
                    return ((socket or {}).get('subprotocol') or '').lower().startswith('mqtt') or any(m.get('mqtt') for m, _ in messages)
                return value in ('ws', 'websocket') if socket else value == 'http'
            case 'topic': return any(topic_matches(p['topic'], raw) for m, _ in messages for p in m.get('mqtt') or [] if p.get('topic'))
            case 'body' | 'json':
                texts = [(b or {}).get('text') or '' for b in (flow.get('requestBody'), response)]
                return any(value in text.casefold() if key.lower() == 'body' else field(text, raw) is not None for text in texts)
            case 'is':
                return {'error': bool(flow.get('error')) or (flow.get('statusCode') or 0) >= 400,
                        'favorite': favorite, 'mapped': bool(flow.get('mappedURL')),
                        'static': mime.startswith(('image/', 'font/', 'text/css', 'application/javascript'))}.get(value, False)
            case _: return free(term)
    return all(test(t.removeprefix('-')) != t.startswith('-') for t in terms)
