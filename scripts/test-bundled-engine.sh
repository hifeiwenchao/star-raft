#!/bin/bash
# Exercise the shipped runtime and addon using only the app and macOS system tools.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin

if [[ $# != 1 ]]; then
  echo "Usage: $0 path/to/星舟.app" >&2
  exit 2
fi
app=$(cd "$1" && pwd -P)
engine="$app/Contents/Helpers/mitmproxy.app/Contents/MacOS/mitmdump"
addon="$app/Contents/Resources/engine/capture_addon.py"
[[ -x "$engine" && -f "$addon" ]] || { echo "Missing bundled engine or addon in $app" >&2; exit 1; }

scratch=$(mktemp -d "${TMPDIR:-/tmp}/star-raft-engine-test.XXXXXX")
origin_pid=
engine_pid=
cleanup() {
  if [[ -n "$engine_pid" ]]; then kill "$engine_pid" 2>/dev/null || true; wait "$engine_pid" 2>/dev/null || true; fi
  if [[ -n "$origin_pid" ]]; then kill "$origin_pid" 2>/dev/null || true; wait "$origin_pid" 2>/dev/null || true; fi
  rm -rf "$scratch"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
cd "$scratch"
mkdir home ca tmp
chmod 700 home ca tmp

# Ask the OS for loopback ports. The origin keeps its socket until the request completes.
# Ruby here belongs to the build-time test runner, not the application.
ruby -rsocket -e '
  server = TCPServer.new("127.0.0.1", 0)
  File.write("origin.port", server.addr[1])
  socket = server.accept
  request = socket.gets
  abort "Unexpected origin request" unless request && request.start_with?("GET /bundled-engine-check ")
  while line = socket.gets
    break if line == "\r\n"
  end
  body = "star-raft-bundled-engine-ok"
  socket.write("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
  socket.close
' &
origin_pid=$!
origin_deadline=$((SECONDS + 10))
until [[ -s origin.port ]]; do
  if ! kill -0 "$origin_pid" 2>/dev/null || (( SECONDS >= origin_deadline )); then
    echo "Local test server did not start" >&2
    exit 1
  fi
  sleep 0.1
done
proxy_port=$(ruby -rsocket -e 'puts TCPServer.new("127.0.0.1", 0).addr[1]')

env -i HOME="$scratch/home" TMPDIR="$scratch/tmp/" PATH="$PATH" LANG=en_US.UTF-8 \
  PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 \
  "$engine" -q --set flow_detail=0 --set termlog_verbosity=error --set connection_strategy=lazy \
  --listen-host 127.0.0.1 --listen-port "$proxy_port" --set "confdir=$scratch/ca" -s "$addon" \
  >events.jsonl 2>engine.log &
engine_pid=$!

wait_event() {
  local pattern=$1 limit=$((SECONDS + 45))
  until grep -qF "$pattern" events.jsonl; do
    if ! kill -0 "$engine_pid" 2>/dev/null || (( SECONDS >= limit )); then
      echo "Bundled engine did not emit $pattern" >&2
      tail -c 8192 engine.log >&2
      tail -c 8192 events.jsonl >&2
      return 1
    fi
    sleep 0.1
  done
}
wait_event '"type":"ready"'
url="http://127.0.0.1:$(cat origin.port)/bundled-engine-check"
response=$(curl -q --silent --show-error --fail --max-time 10 --noproxy '' --proxy "http://127.0.0.1:$proxy_port" "$url")
[[ "$response" == star-raft-bundled-engine-ok ]]
wait "$origin_pid"
origin_pid=
wait_event '"type":"response"'
ruby -rjson -e '
  events = File.foreach("events.jsonl").map { |line| JSON.parse(line) rescue nil }.compact
  abort "Missing captured HTTP response" unless events.any? { |event|
    flow = event["flow"]
    event["type"] == "response" && flow["url"] == ARGV[0] && flow["statusCode"] == 200 &&
      flow.dig("responseBody", "text") == "star-raft-bundled-engine-ok"
  }
' "$url"
[[ -s ca/mitmproxy-ca-cert.pem ]]
echo "PASS bundled engine, fresh CA, forwarded HTTP request and captured response"
