#!/usr/bin/env bash
set -Eeuo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
source "$ROOT/singbox-docker.sh"
TEST_ROOT=$(mktemp -d)
trap 'rm -rf "$TEST_ROOT"' EXIT
passed=0
fixture(){
  WORK_DIR=$(mktemp -d "$TEST_ROOT/case-XXXXXX")
  CONFIG_DIR="$WORK_DIR/config"; CONFIG_FILE="$CONFIG_DIR/config.json"; BACKUP_DIR="$WORK_DIR/backup"
  mkdir -p "$CONFIG_DIR" "$BACKUP_DIR"
  printf '%s\n' '{"inbounds":[{"type":"vless","tag":"v"},{"type":"hysteria2","tag":"h"},{"type":"direct","tag":"door"}],"outbounds":[{"type":"direct","tag":"direct"}],"route":{"final":"direct","rules":[{"domain":["example.com"],"action":"reject"}]}}' > "$CONFIG_FILE"
  printf '%s' 'socks5://fixture-user:fixture-password@127.0.0.1:1080' | socks_uri_parse > "$WORK_DIR/proxy"
  cp "$CONFIG_FILE" "$WORK_DIR/original"
}
commit(){ socks_config "$@" > "$WORK_DIR/next"; mv "$WORK_DIR/next" "$CONFIG_FILE"; }
run_test(){ "$@"; passed=$((passed+1)); echo "PASS $1"; }
parse_variants() (
  fixture
  local encoded
  encoded=$(printf '%s' 'fixture-user:colon:password' | base64 | tr -d '\n=')
  printf 'socks://%s@127.0.0.1:7391#label' "$encoded" | socks_uri_parse > "$WORK_DIR/result"
  jq -e '.username == "fixture-user" and .password == "colon:password" and .server_port == 7391' "$WORK_DIR/result" >/dev/null
  printf '%s' 'socks5://user%40test:p%3Ass%2Fword@[::1]:1080' | socks_uri_parse > "$WORK_DIR/result"
  jq -e '.username == "user@test" and .password == "p:ss/word" and .server == "::1"' "$WORK_DIR/result" >/dev/null
  printf '%s' 'socks://127.0.0.1:1080' | socks_uri_parse | jq -e 'has("password") | not' >/dev/null
)
reject_invalid_and_hide_credentials() (
  fixture
  local value
  for value in 'http://secret:password@127.0.0.1:1080' 'socks://not-base64@127.0.0.1:1080' \
    'socks://host:0' 'socks://host:65536' 'socks://host:1080/path' 'socks://host:1080?foo=bar' \
    'socks://u:p%0Ainjected@host:1080'; do
    if printf '%s' "$value" | socks_uri_parse > "$WORK_DIR/result" 2> "$WORK_DIR/error"; then exit 1; fi
    [ ! -s "$WORK_DIR/result" ]; ! grep -qE 'secret|password|injected' "$WORK_DIR/error"
  done
)
binding_preserves_and_restores_routes() (
  fixture
  commit import sb-socks-us "$WORK_DIR/proxy" tcp
  commit bind v sb-socks-us
  jq -e '.route.final == "direct" and .route.rules[0] == {inbound:["v"],action:"route",outbound:"sb-socks-us"} and .route.rules[1].action == "reject" and .outbounds[1].network == "tcp"' "$CONFIG_FILE" >/dev/null
  commit bind h sb-socks-us
  commit unbind v
  jq -e '.route.rules | length == 2 and .[0].inbound == ["h"]' "$CONFIG_FILE" >/dev/null
  commit unbind h
  jq -e '.route.rules == [{domain:["example.com"],action:"reject"}]' "$CONFIG_FILE" >/dev/null
  commit remove sb-socks-us
  diff <(jq -S . "$CONFIG_FILE") <(jq -S . "$WORK_DIR/original")
)
binding_failure_and_foreign_references() (
  fixture; commit import sb-socks-us "$WORK_DIR/proxy" both
  if socks_config bind door sb-socks-us > /dev/null 2>&1; then exit 1; fi
  if socks_config import sb-socks-us "$WORK_DIR/proxy" tcp > /dev/null 2>&1; then exit 1; fi
  commit bind v sb-socks-us
  if socks_config remove sb-socks-us > /dev/null 2>&1; then exit 1; fi
  commit unbind v
  jq '.dns={servers:[{type:"https",tag:"dns",server:"example.com",detour:"sb-socks-us"}]}' "$CONFIG_FILE" > "$WORK_DIR/next"
  mv "$WORK_DIR/next" "$CONFIG_FILE"
  if socks_config remove sb-socks-us > /dev/null 2>&1; then exit 1; fi
)
rebind_and_prune_keep_custom_rules() (
  fixture; commit import sb-socks-us "$WORK_DIR/proxy" tcp; commit import sb-socks-jp "$WORK_DIR/proxy" both
  commit bind v sb-socks-us
  jq '.route.rules += [{inbound:["v"],domain:["custom.test"],action:"route",outbound:"sb-socks-us"}]' "$CONFIG_FILE" > "$WORK_DIR/next"
  mv "$WORK_DIR/next" "$CONFIG_FILE"
  commit bind v sb-socks-jp
  jq -e '[.route.rules[] | select(.inbound == ["v"])] | length == 2' "$CONFIG_FILE" >/dev/null
  commit prune v
  jq -e '.route.rules | length == 2 and .[1].domain == ["custom.test"]' "$CONFIG_FILE" >/dev/null
  socks_config view > "$WORK_DIR/view"
  ! grep -qE 'fixture-user|fixture-password' "$WORK_DIR/view"
)
failed_candidate_never_changes_config() (
  fixture; commit import sb-socks-us "$WORK_DIR/proxy" tcp
  cp "$CONFIG_FILE" "$WORK_DIR/before"
  backup_config(){ :; }; check_config(){ return 1; }
  if socks_apply bind v sb-socks-us; then exit 1; fi
  cmp "$CONFIG_FILE" "$WORK_DIR/before"
)
no_op_does_not_restart() (
  fixture
  backup_config(){ touch "$WORK_DIR/unexpected-backup"; }
  apply_config(){ touch "$WORK_DIR/unexpected-restart"; }
  socks_apply unbind v
  [ ! -f "$WORK_DIR/unexpected-backup" ]; [ ! -f "$WORK_DIR/unexpected-restart" ]
)
restart_failure_restores_routing() (
  fixture; commit import sb-socks-us "$WORK_DIR/proxy" tcp
  cp "$CONFIG_FILE" "$WORK_DIR/before"
  backup_config(){ :; }; check_config(){ return 0; }
  service_container(){ echo old-id; }; docker(){ echo sha256:old; }
  restart_service(){ return 1; }
  recover_service(){ cmp "$CONFIG_FILE" "$WORK_DIR/before"; touch "$WORK_DIR/recovered"; }
  if socks_apply bind v sb-socks-us; then exit 1; fi
  cmp "$CONFIG_FILE" "$WORK_DIR/before"; [ -f "$WORK_DIR/recovered" ]
)
for test in parse_variants reject_invalid_and_hide_credentials binding_preserves_and_restores_routes \
  binding_failure_and_foreign_references rebind_and_prune_keep_custom_rules failed_candidate_never_changes_config \
  no_op_does_not_restart restart_failure_restores_routing; do run_test "$test"; done
echo "$passed SOCKS5 egress tests passed"
