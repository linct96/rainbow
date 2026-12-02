#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp"
# shellcheck source=rainbow.sh
source "$root/rainbow.sh"

states() {
  node_warp_accounts "$engine" "$config" | sort | cut -f4 | paste -sd ' ' -
}

for engine in xray sing-box; do
  dir="$tmp/$engine"
  mkdir -p "$dir"
  config="$dir/config.json"
  if [[ "$engine" == xray ]]; then
    type=tcp tag=rainbow-vless-tcp user=rainbow-tcp field=UUID
    printf '%s\n' '{"outbounds":[{"protocol":"freedom"}]}' > "$dir/base"
    NODE_TYPE=tcp NODE_PORT=1234 NODE_UUID=one NODE_WARP_UUID=two NODE_PATH=/ \
      NODE_SERVER_NAME=example.test NODE_PRIVATE_KEY=test NODE_SHORT_ID=abc WARP_MODE=both \
      write_xray_node_config "$dir/base" "$config"
  else
    type=tuic tag=rainbow-tuic user=rainbow-tuic field=密码
    printf '%s\n' '{}' > "$dir/base"
    SING_NODE_TYPE=tuic NODE_PORT=1234 SING_NODE_UUID=a SING_NODE_WARP_UUID=b \
      SING_NODE_PASSWORD=one SING_NODE_WARP_PASSWORD=two WARP_MODE=both \
      write_sing_box_node_config "$dir/base" "$config"
  fi
  jq -e .inbounds "$config" > "$dir/inbounds"
  printf '类型：保留原名称\n%s：one\n分享链接：first\n\n类型：原名称-WARP\n%s：two\n分享链接：second\n' \
    "$field" "$field" > "$dir/client-$type.txt"
  [[ $(states) == 'direct warp' ]]
  write_node_warp_config "$engine" "$config" "$tag" "$user" warp > "$dir/next"
  mv "$dir/next" "$config"
  [[ $(states) == 'warp warp' ]]
  write_node_warp_config "$engine" "$config" "$tag" "$user-warp" direct > "$dir/next"
  mv "$dir/next" "$config"
  [[ $(states) == 'warp direct' ]]
  rendered=$(render_node_clients "$engine" "$dir/client-$type.txt" "$type")
  [[ $(grep '^出站：' <<< "$rendered") == $'出站：WARP\n出站：直出' ]]
  [[ $(grep '^分享链接：' <<< "$rendered") == $'分享链接：first\n分享链接：second' ]]
  write_node_warp_config "$engine" "$config" "$tag" "$user" direct > "$dir/next"
  mv "$dir/next" "$config"
  [[ $(states) == 'direct direct' ]]
  jq -e .inbounds "$config" | cmp - "$dir/inbounds"

  if [[ "$engine" == xray ]]; then
    jq '.outbounds |= map(select(.tag != "rainbow-warp"))' "$config" > "$dir/next"
  else
    jq 'del(.endpoints)' "$config" > "$dir/next"
  fi
  mv "$dir/next" "$config"
  WARP_ADDRESSES=172.16.0.2/32 write_node_warp_config "$engine" "$config" "$tag" "$user" warp > "$dir/next"
  mv "$dir/next" "$config"
  [[ $(states) == 'warp direct' ]]

  if [[ "$engine" == xray ]]; then
    write_xray_removal_config "$config" "$dir/removed" '["tcp"]'
    jq -e '.routing.rules == [] and (.outbounds|length) == 1' "$dir/removed" >/dev/null
    jq '.routing.rules = [{type:"field",domain:["example.com"],outboundTag:"custom"}] + .routing.rules' \
      "$config" > "$dir/next"
  else
    write_sing_box_removal_config "$config" "$dir/removed" '["tuic"]'
    jq -e '.route.rules == [] and .endpoints == []' "$dir/removed" >/dev/null
    jq '.route.rules = [{inbound:"custom",action:"reject"}] + .route.rules' "$config" > "$dir/next"
  fi
  mv "$dir/next" "$config"
  [[ $(states) == 'unknown unknown' ]]
  if write_node_warp_config "$engine" "$config" "$tag" "$user" direct > /dev/null 2>&1; then
    echo 'Custom route must not be overwritten' >&2
    exit 1
  fi
done

mkdir -p "$XRAY_HOME"
NODE_TYPE=tcp NODE_PORT=1234 NODE_UUID=one NODE_WARP_UUID=two NODE_PATH=/ \
  NODE_SERVER_NAME=example.test NODE_PRIVATE_KEY=test NODE_SHORT_ID=abc WARP_MODE=both \
  write_xray_node_config "$tmp/xray/base" "$XRAY_HOME/config.json"
cp "$XRAY_HOME/config.json" "$tmp/original"
# shellcheck disable=SC2016
printf '#!/bin/sh\n[ "$1:$2:$3" = "run:-test:-config" ] || exit 1\ncase "$4" in *.json) exit 0;; *) exit 1;; esac\n' > "$XRAY_HOME/xray"
chmod +x "$XRAY_HOME/xray"
flock() { [[ "$*" == '-n 9' ]]; }
# The lifecycle lane supplies the real guard; isolate the writer if tested alone.
if ! declare -F require_no_pending_changes >/dev/null; then
  require_no_pending_changes() { [[ "$1" == "$XRAY_HOME" ]]; }
fi
sleep() { :; }
service_ingress_listeners() { printf 'tcp 1234 4:* 1\n'; }
systemctl() {
  case "$1:$2" in
    restart:rainbow-xray)
      printf 'restart\n' >> "$tmp/restarts"
      if cmp -s "$tmp/original" "$XRAY_HOME/config.json"; then return 0; fi
      if [[ -n "$signal" ]]; then sh -c 'kill -s "$1" "$PPID"' _ "$signal"; fi
      [[ "$restart_verifies" == 1 ]]
      ;;
    start:rainbow-cloudflared-quick|start:rainbow-cloudflared-named)
      printf '%s\n' "$2" >> "$tmp/tunnels"
      ;;
    is-active:--quiet)
      [[ "$3" == "$CLOUDFLARED_SERVICE" || "$3" == "$CLOUDFLARED_NAMED_SERVICE" ]] \
        || [[ "$3" == "$XRAY_SERVICE" ]] && { [[ "$3" != "$XRAY_SERVICE" ]] \
          || [[ "$restart_verifies" == 0 ]] || cmp -s "$tmp/original" "$XRAY_HOME/config.json"; }
      ;;
    *) return 1 ;;
  esac
}
printf 'old aggregate\n' > "$tmp/clients"
cp "$tmp/clients" "$XRAY_HOME/client.txt"
for signal in '' TERM HUP INT verify; do
  restart_verifies=0
  if [[ "$signal" == verify ]]; then signal=''; restart_verifies=1; fi
  : > "$tmp/restarts"; : > "$tmp/tunnels"
  status=0
  apply_node_warp xray rainbow-vless-tcp rainbow-tcp warp > "$tmp/log" 2>&1 || status=$?
  case "$signal" in TERM) [[ "$status" == 143 ]] ;; HUP) [[ "$status" == 129 ]] ;;
    INT) [[ "$status" == 130 ]] ;; '') [[ "$status" == 1 ]] ;; esac
  cmp "$tmp/original" "$XRAY_HOME/config.json"
  cmp "$tmp/clients" "$XRAY_HOME/client.txt"
  grep -q '已恢复并验证原配置' "$tmp/log"
  [[ $(wc -l < "$tmp/restarts") -eq 2 ]]
  [[ $(cat "$tmp/tunnels") == "$CLOUDFLARED_SERVICE"$'\n'"$CLOUDFLARED_NAMED_SERVICE" ]]
  [[ -z $(find "$XRAY_HOME" -name '.warp.*' -print) ]]
done

require_no_pending_changes() { [[ "$1" == "$XRAY_HOME" ]]; return 1; }
: > "$tmp/restarts"
if apply_node_warp xray rainbow-vless-tcp rainbow-tcp warp > /dev/null 2>&1; then
  echo 'Pending configuration must protect the WARP switch' >&2
  exit 1
fi
[[ ! -s "$tmp/restarts" ]]
cmp "$tmp/original" "$XRAY_HOME/config.json"

printf 'WARP switch tests passed\n'
