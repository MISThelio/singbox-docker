#!/usr/bin/env bash
# Offline checks for gateway_render: proxy_protocol switch, relays and custom include points.
set -Eeuo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
source "$ROOT/singbox-docker.sh"
TEST_ROOT=$(mktemp -d)
trap 'rm -rf "$TEST_ROOT"' EXIT
NORMALIZE="$ROOT/tests/nginx-normalize.py"
passed=0
red(){ printf '%s\n' "$1"; }

fixture(){
  CONFIG_DIR=$(mktemp -d "$TEST_ROOT/case-XXXXXX")
  jq -n "$1" > "$CONFIG_DIR/.shared-443"
}
base='{version:1,nginx_image:"x",tls_port:25864,dynamic_stream:false,
  domains:{"node.example.com":{kind:"vless",tag:"vless-28710",backend_port:28710}}}'
run_test(){ "$@"; passed=$((passed+1)); printf 'PASS %s\n' "$1"; }

switch_off_keeps_direct_routes() (
  fixture "$base"
  gateway_render "$CONFIG_DIR/out"
  grep -q ' node.example.com 127.0.0.1:28710;' "$CONFIG_DIR/out"
  grep -q ' default 127.0.0.1:25864;' "$CONFIG_DIR/out"
  ! grep -q 'proxy_protocol\|real_ip_header' "$CONFIG_DIR/out"
  grep -q 'listen 80 default_server; listen \[::\]:80 default_server;' "$CONFIG_DIR/out"
)

switch_on_routes_through_relays() (
  fixture "$base | .proxy_protocol=true | .default_relay_port=28712 | .domains[\"node.example.com\"].relay_port=28711"
  gateway_render "$CONFIG_DIR/out"
  grep -q ' node.example.com 127.0.0.1:28711;' "$CONFIG_DIR/out"
  grep -q ' default 127.0.0.1:28712;' "$CONFIG_DIR/out"
  grep -q 'ssl_preread on; proxy_protocol on;' "$CONFIG_DIR/out"
  grep -q 'listen 127.0.0.1:28711 proxy_protocol;.*proxy_pass 127.0.0.1:28710;' "$CONFIG_DIR/out"
  grep -q 'listen 127.0.0.1:28712 proxy_protocol;.*proxy_pass 127.0.0.1:25864;' "$CONFIG_DIR/out"
  [ "$(grep -c 'real_ip_header proxy_protocol;' "$CONFIG_DIR/out")" -eq 1 ]
)

switch_on_requires_relay_ports() (
  fixture "$base | .proxy_protocol=true | .default_relay_port=28712"
  if gateway_render "$CONFIG_DIR/out" 2>/dev/null; then exit 1; fi
  fixture "$base | .proxy_protocol=true | .domains[\"node.example.com\"].relay_port=28711"
  if gateway_render "$CONFIG_DIR/out" 2>/dev/null; then exit 1; fi
)

include_points_in_each_block() (
  fixture "$base"
  gateway_render "$CONFIG_DIR/out"
  # map.d inside the SNI map, stream.d inside stream, http.d inside http.
  awk '/map \$ssl_preread_server_name/{m=1} m&&/include \/etc\/sb-gateway\/custom\/map.d\/\*.conf;/{ok=1} m&&/^ }/{m=0} END{exit !ok}' "$CONFIG_DIR/out"
  awk '/^stream \{/{s=1} s&&/include \/etc\/sb-gateway\/custom\/stream.d\/\*.conf;/{ok=1} /^}/{s=0} END{exit !ok}' "$CONFIG_DIR/out"
  awk '/^http \{/{h=1} h&&/include \/etc\/sb-gateway\/custom\/http.d\/\*.conf;/{ok=1} /^}/{h=0} END{exit !ok}' "$CONFIG_DIR/out"
)

custom_sites_survive_regeneration() (
  # Hand-written sites placed in custom/ come back unchanged after any re-render.
  fixture "$base | .proxy_protocol=true | .default_relay_port=28712 | .domains[\"node.example.com\"].relay_port=28711"
  local gw="$CONFIG_DIR/gw"
  mkdir -p "$gw/custom/map.d" "$gw/custom/http.d" "$gw/custom/stream.d"
  printf ' site.example.com 127.0.0.1:25865;\n' > "$gw/custom/map.d/10-site.conf"
  printf 'server { listen 127.0.0.1:25865 ssl proxy_protocol; server_name site.example.com; location / { proxy_pass http://127.0.0.1:3000; } }\n' > "$gw/custom/http.d/20-site.conf"
  gateway_render "$gw/nginx.conf"
  python3 -I "$NORMALIZE" "$gw/nginx.conf" --root /etc/sb-gateway="$gw" > "$CONFIG_DIR/first"
  jq '.domains["other.example.com"]={kind:"anytls",tag:"anytls-29000",backend_port:29000,relay_port:29001}' \
    "$CONFIG_DIR/.shared-443" > "$CONFIG_DIR/next" && mv "$CONFIG_DIR/next" "$CONFIG_DIR/.shared-443"
  gateway_render "$gw/nginx.conf"
  python3 -I "$NORMALIZE" "$gw/nginx.conf" --root /etc/sb-gateway="$gw" > "$CONFIG_DIR/second"
  grep -q 'site.example.com 127.0.0.1:25865;' "$CONFIG_DIR/second"
  grep -q 'proxy_pass http://127.0.0.1:3000;' "$CONFIG_DIR/second"
  # Nothing from the first render is lost; additions all belong to the new node.
  # diff exits 1 when files differ; capture it so pipefail does not mask grep.
  diff "$CONFIG_DIR/first" "$CONFIG_DIR/second" > "$CONFIG_DIR/delta" || true
  ! grep -q '^<' "$CONFIG_DIR/delta"
  grep -q '^> *other.example.com 127.0.0.1:29001;' "$CONFIG_DIR/delta"
  grep -q '^> *proxy_pass 127.0.0.1:29000;' "$CONFIG_DIR/delta"
)

normalizer_detects_changes() (
  local dir; dir=$(mktemp -d "$TEST_ROOT/norm-XXXXXX")
  printf 'http { b 1; a 2; server { location /x { return 1; } location /y { return 2; } } }\n' > "$dir/a.conf"
  printf 'http {\n a 2; # comment\n b 1;\n server { location /x { return 1; } location /y { return 2; } } }\n' > "$dir/b.conf"
  printf 'http { b 1; a 2; server { location /y { return 2; } location /x { return 1; } } }\n' > "$dir/c.conf"
  cmp <(python3 -I "$NORMALIZE" "$dir/a.conf") <(python3 -I "$NORMALIZE" "$dir/b.conf")
  ! cmp -s <(python3 -I "$NORMALIZE" "$dir/a.conf") <(python3 -I "$NORMALIZE" "$dir/c.conf")
)

allocation_skips_relay_ports() (
  fixture "$base | .proxy_protocol=true | .default_relay_port=28712 | .domains[\"node.example.com\"].relay_port=28711"
  port_used(){ return 1; }
  local p
  # Seed 3207 makes the first candidate 20000 + RANDOM % 20000 == 28711 (a relay port).
  RANDOM=3207
  [ $((20000 + RANDOM % 20000)) -eq 28711 ]
  # Call without $(...): bash reseeds RANDOM in command-substitution subshells.
  RANDOM=3207
  allocate_private_port > "$CONFIG_DIR/port"
  p=$(cat "$CONFIG_DIR/port")
  case "$p" in 28710|28711|28712|25864) exit 1 ;; esac
)

for t in switch_off_keeps_direct_routes switch_on_routes_through_relays switch_on_requires_relay_ports \
  include_points_in_each_block custom_sites_survive_regeneration normalizer_detects_changes allocation_skips_relay_ports; do
  run_test "$t"
done
printf '%s gateway render tests passed\n' "$passed"
