"""Compare PUBLISH previews from one connection, in their capture order."""
import json
from decimal import Decimal, InvalidOperation


MISSING = object()


def comparable_topic(packet):
    topic = packet.get("topic")
    if packet.get("packetType") != "PUBLISH" or not topic:
        return None
    error = packet.get("error")
    # Older captures can overwrite a truncated-topic warning with a payload warning.
    if error and (not error.startswith("MQTT payload preview truncated") or len(topic.encode()) >= 509):
        return None
    if packet.get("payloadText") is None and packet.get("payloadBase64") is None:
        return None
    return topic


def json_value(packet):
    if packet.get("error") or packet.get("payloadText") is None:
        return MISSING
    try:
        return json.loads(packet["payloadText"], parse_float=Decimal, parse_constant=reject_constant)
    except (ValueError, RecursionError, InvalidOperation):
        return MISSING


def reject_constant(value):
    raise ValueError(value)


def identifier(value, path):
    for key in path:
        if isinstance(value, dict):
            value = value.get(key, MISSING)
        elif isinstance(value, list) and key.isascii() and key.isdecimal() and len(key) < 9 and int(key) < len(value):
            value = value[int(key)]
        else:
            return MISSING
    if value is None or value is MISSING or isinstance(value, (list, dict)):
        return MISSING
    # JSON numbers and booleans are distinct even though Python treats True == 1.
    return (isinstance(value, bool), value)


def render(value):
    if isinstance(value, Decimal):
        return str(value)
    if isinstance(value, dict):
        return '{' + ', '.join(json.dumps(k, ensure_ascii=False) + ': ' + render(v) for k, v in value.items()) + '}'
    if isinstance(value, list):
        return '[' + ', '.join(render(item) for item in value) + ']'
    return json.dumps(value, ensure_ascii=False)


def differences(before, after, ignored, path="$"):
    if before is MISSING:
        yield f"新增  {path}\n  + {render(after)}"
    elif after is MISSING:
        yield f"删除  {path}\n  − {render(before)}"
    elif isinstance(before, dict) and isinstance(after, dict):
        for key in sorted((before.keys() | after.keys()) - ignored):
            field = '.' + key if key.isidentifier() else '[' + json.dumps(key, ensure_ascii=False) + ']'
            yield from differences(before.get(key, MISSING), after.get(key, MISSING), ignored, path + field)
    elif isinstance(before, list) and isinstance(after, list):
        def by_id(items):
            result = {}
            for item in items:
                if not isinstance(item, dict) or not isinstance(item.get('id'), (str, int, Decimal)):
                    return None
                label = json.dumps(item['id'], ensure_ascii=False) if isinstance(item['id'], str) else str(item['id'])
                if label in result:
                    return None
                result[label] = item
            return result
        left, right = by_id(before), by_id(after)
        if 'id' not in ignored and left is not None and right is not None:
            for label in sorted(left.keys() | right.keys()):
                yield from differences(left.get(label, MISSING), right.get(label, MISSING), ignored, f'{path}[id={label}]')
            return
        for i in range(max(len(before), len(after))):
            yield from differences(before[i] if i < len(before) else MISSING,
                                   after[i] if i < len(after) else MISSING, ignored, f"{path}[{i}]")
    elif before != after or isinstance(before, bool) != isinstance(after, bool):
        yield f"变更  {path}\n  − {render(before)}\n  + {render(after)}"


def compare(messages, message_id, index, id_path="", ignored=(), baseline=None):
    """Return the baseline (message, packet index) and readable field differences."""
    end = next((i for i, msg in enumerate(messages) if msg['id'] == message_id), None)
    if end is None or not 0 <= index < len(messages[end].get('mqtt', [])):
        raise ValueError("所选消息已不在当前连接的记录中。")
    current = messages[end]['mqtt'][index]
    topic = comparable_topic(current)
    if topic is None:
        raise ValueError("这条消息缺少完整的 Topic 或可对比的 PUBLISH 负载。")
    path = id_path.strip().split('.') if id_path.strip() else []
    current_json = json_value(current)
    if baseline is not None:
        message, j = baseline
        prior = message['mqtt'][j]
        if comparable_topic(prior) is None or (message['id'] == message_id and j == index):
            raise ValueError('请选择另一条可对比的 PUBLISH 报文。')
        return message, j, describe(prior, current, json_value(prior), current_json, set(ignored))
    current_id = identifier(current_json, path) if path else None
    if path and ('' in path or current_id is MISSING):
        raise ValueError("当前负载中找不到指定的业务 ID，请检查字段路径。")
    for i in range(end, -1, -1):
        packets = messages[i].get('mqtt') or []
        for j in range((index if i == end else len(packets)) - 1, -1, -1):
            previous = packets[j]
            if comparable_topic(previous) != topic:
                continue
            previous_json = json_value(previous)
            if path and identifier(previous_json, path) != current_id:
                continue
            return messages[i], j, describe(previous, current, previous_json, current_json, set(ignored))
    criteria = "同 Topic、同业务 ID" if path else "同 Topic"
    raise ValueError(f"当前连接保留的消息中，没有更早的{criteria}的 PUBLISH。")


def describe(previous, current, before, after, ignored):
    if before is not MISSING and after is not MISSING:
        try:
            rows = []
            for item in differences(before, after, ignored):
                if len(rows) == 1000:
                    rows.append('仅展示前 1000 项差异。')
                    break
                rows.append(item)
            return '\n\n'.join(rows) or "未发现差异。"
        except RecursionError:
            pass  # Deep JSON can still be compared as captured text.
    def payload(packet):
        if packet.get('payloadText') is not None:
            return ('文本', packet['payloadText'])
        return ('Base64', packet.get('payloadBase64', ''))
    left, right = payload(previous), payload(current)
    partial = previous.get('error') or current.get('error')
    if left == right:
        return '已捕获的预览相同，负载已截断，无法判断完整内容。' if partial else '未发现差异。'
    note = '负载已截断，仅对比已捕获的预览。\n\n' if partial else ''
    return f'{note}变更  负载\n  − [{left[0]}] {left[1]}\n  + [{right[0]}] {right[1]}'
