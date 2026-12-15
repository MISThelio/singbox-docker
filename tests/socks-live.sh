#!/usr/bin/env bash
set -Eeuo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
source "$ROOT/singbox-docker.sh"
TEST_ROOT=$(mktemp -d)
pids=()
cleanup(){ for p in "${pids[@]}"; do kill "$p" 2>/dev/null || true; done; wait 2>/dev/null || true; rm -rf "$TEST_ROOT"; }
trap cleanup EXIT
free_port(){ python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()'; }
upstream=$(free_port); relay=$(free_port); client=$(free_port); web=$(free_port)
uuid=5a1d1492-9ac6-42b3-b274-02c4453c03af
jq -n --argjson port "$upstream" '{log:{level:"info"},inbounds:[{type:"socks",tag:"upstream",listen:"127.0.0.1",listen_port:$port,users:[{username:"fixture",password:"local-test-only"}]}],outbounds:[{type:"direct",tag:"direct"}]}' > "$TEST_ROOT/upstream.json"
WORK_DIR="$TEST_ROOT"; CONFIG_DIR="$TEST_ROOT"; CONFIG_FILE="$TEST_ROOT/relay.json"
jq -n --arg uuid "$uuid" --argjson port "$relay" '{inbounds:[{type:"vless",tag:"v",listen:"127.0.0.1",listen_port:$port,users:[{uuid:$uuid}]}],outbounds:[{type:"direct",tag:"direct"}]}' > "$CONFIG_FILE"
printf 'socks5://fixture:local-test-only@127.0.0.1:%s' "$upstream" | socks_uri_parse > "$TEST_ROOT/proxy"
socks_config import sb-socks-test "$TEST_ROOT/proxy" tcp > "$TEST_ROOT/next"
mv "$TEST_ROOT/next" "$CONFIG_FILE"
socks_config bind v sb-socks-test > "$TEST_ROOT/next"
mv "$TEST_ROOT/next" "$CONFIG_FILE"
jq -n --arg uuid "$uuid" --argjson port "$client" --argjson relay "$relay" '{inbounds:[{type:"socks",listen:"127.0.0.1",listen_port:$port}],outbounds:[{type:"vless",tag:"proxy",server:"127.0.0.1",server_port:$relay,uuid:$uuid}]}' > "$TEST_ROOT/client.json"
for config in upstream relay client; do
  sing-box check -c "$TEST_ROOT/$config.json"
  sing-box run -c "$TEST_ROOT/$config.json" > "$TEST_ROOT/$config.log" 2>&1 &
  pids+=("$!")
done
python3 - "$web" <<'PYWEB' &
from http.server import BaseHTTPRequestHandler, HTTPServer
import sys
class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200); self.end_headers(); self.wfile.write(b"socks-chain-ok")
    def log_message(self, *args): pass
HTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
PYWEB
pids+=("$!")
curl --noproxy '' -fsS --retry 10 --retry-all-errors --retry-delay 1 --max-time 3 \
  -x "socks5h://127.0.0.1:$client" "http://127.0.0.1:$web/" | grep -q socks-chain-ok
grep -q 'inbound/socks\[upstream\]' "$TEST_ROOT/upstream.log"
echo 'PASS real VLESS -> authenticated SOCKS5 -> HTTP chain'
udp_target=$(free_port); udp_client=$(free_port)
python3 - "$udp_target" "$TEST_ROOT" <<'PYUDP' &
import pathlib, socket, sys
root = pathlib.Path(sys.argv[2])
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.bind(("127.0.0.1", int(sys.argv[1])))
(root / "udp-ready").touch()
while True:
    data, address = s.recvfrom(2048)
    (root / "udp-hit").touch()
    s.sendto(data, address)
PYUDP
pids+=("$!")
jq --argjson port "$udp_client" --argjson target "$udp_target" '.inbounds += [{type:"direct",tag:"udp-probe",listen:"127.0.0.1",listen_port:$port,network:"udp",override_address:"127.0.0.1",override_port:$target}]' "$TEST_ROOT/client.json" > "$TEST_ROOT/next"
mv "$TEST_ROOT/next" "$TEST_ROOT/client.json"
kill "${pids[2]}"; wait "${pids[2]}" 2>/dev/null || true
sing-box run -c "$TEST_ROOT/client.json" >> "$TEST_ROOT/client.log" 2>&1 &
pids+=("$!")
for ((i=0;i<100;i++)); do [ ! -f "$TEST_ROOT/udp-ready" ] || break; sleep .05; done
sleep 1
udp_probe(){
  python3 - "$udp_client" "$1" <<'PYPROBE'
import socket, sys
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.settimeout(2)
s.sendto(b"udp-chain-test", ("127.0.0.1", int(sys.argv[1])))
try: ok = s.recv(2048) == b"udp-chain-test"
except socket.timeout: ok = False
sys.exit(0 if ok == (sys.argv[2] == "success") else 1)
PYPROBE
}
udp_probe failure
[ ! -f "$TEST_ROOT/udp-hit" ]
echo 'PASS TCP-only SOCKS binding rejects UDP without direct fallback'
# Enable the standard SOCKS UDP ASSOCIATE path using the same generated local account.
jq '(.outbounds[] | select(.tag == "sb-socks-test")) |= del(.network)' "$CONFIG_FILE" > "$TEST_ROOT/next"
mv "$TEST_ROOT/next" "$CONFIG_FILE"
kill "${pids[1]}"; wait "${pids[1]}" 2>/dev/null || true
sing-box run -c "$CONFIG_FILE" >> "$TEST_ROOT/relay.log" 2>&1 &
pids+=("$!")
sleep 1
udp_probe success
[ -f "$TEST_ROOT/udp-hit" ]
echo 'PASS real VLESS UDP through SOCKS5 UDP ASSOCIATE'
kill "${pids[0]}"; wait "${pids[0]}" 2>/dev/null || true
if curl --noproxy '' -fsS --max-time 3 -x "socks5h://127.0.0.1:$client" "http://127.0.0.1:$web/" > /dev/null 2>&1; then
  echo 'Unexpected direct fallback'; exit 1
fi
echo 'PASS failed upstream does not fall back to direct'
