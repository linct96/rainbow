#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp"
# shellcheck source=rainbow.sh
source "$root/rainbow.sh"
mkdir -p "$XRAY_HOME" "$SING_BOX_HOME"
NODE_PORT=3001 NODE_TYPE=tcp NODE_PATH=/ NODE_ADDRESS=example.test NODE_SERVER_NAME=example.test
NODE_UUID=first NODE_WARP_UUID=second NODE_SHORT_ID=55 NODE_PUBLIC_KEY=public NODE_PRIVATE_KEY=sample-key
WARP_PRIVATE_KEY=sample-profile-key
# Check the argv built by our own helper without inspecting other processes.
jq() {
  local arg
  for arg in "$@"; do
    case "$arg" in sample-key|sample-profile-key|first|second|new-secret) return 99 ;; esac
  done
  command jq "$@"
}
base="$tmp/start"
printf '%s\n' '{"inbounds":[{"protocol":"vless","port":3002,"streamSettings":{"network":"tcp","security":"reality"}}],"outbounds":[{"protocol":"freedom"}]}' > "$base"
cfg="$XRAY_HOME/config.json"
WARP_MODE=both write_xray_node_config "$base" "$cfg"
jq -e '.inbounds[0].port == 3002 and .inbounds[0].tag == null' "$cfg" >/dev/null
WARP_MODE=both save_xray_client_info "$XRAY_HOME/client-tcp.txt"
write_node_warp_config xray "$cfg" rainbow-vless-tcp rainbow-tcp warp > "$tmp/one"
write_node_warp_config xray "$tmp/one" rainbow-vless-tcp rainbow-tcp-warp direct > "$cfg"
WARP_MODE=direct
prepare_single_route_replacement xray "$XRAY_HOME" tcp
PRESERVE_XRAY_COUNTERPART=1 NODE_UUID=new-secret write_xray_node_config "$cfg" "$tmp/new"
write_single_route_client_info xray tcp "$tmp/newlinks" new-secret new-secret
state=$(node_warp_accounts xray "$tmp/new" | cut -f4,5 | sort)
[[ "$state" == $'direct\tnew-secret\nwarp\tfirst' ]]
grep -Fq 'vless://first@' "$tmp/newlinks"
grep -Fq 'vless://new-secret@' "$tmp/newlinks"
if grep -Fq 'vless://second@' "$tmp/newlinks"; then exit 1; fi
# Old generated unscoped rules: recreate or remove precisely that rule; keep custom ones.
for engine in xray sing-box; do
  if [[ "$engine" == xray ]]; then
    jq '.routing.rules=[{type:"field",user:["rainbow-tcp-warp"],outboundTag:"rainbow-warp"},{type:"field",domain:["example.test"],outboundTag:"custom"}]' "$cfg" > "$tmp/old"
    write_xray_node_config "$tmp/old" "$tmp/rebuilt"
    write_xray_removal_config "$tmp/old" "$tmp/removed" '["tcp"]'
    for file in "$tmp/rebuilt" "$tmp/removed"; do jq -e '.routing.rules|length==1 and .[0].outboundTag=="custom"' "$file" >/dev/null; done
  else
    printf '%s\n' '{"route":{"rules":[{"auth_user":["rainbow-tuic-warp"],"action":"route","outbound":"rainbow-warp"},{"auth_user":["other"],"action":"reject"}]}}' > "$tmp/old"
    SING_NODE_TYPE=tuic SING_NODE_PASSWORD=new-secret SING_NODE_UUID=fake write_sing_box_node_config "$tmp/old" "$tmp/rebuilt"
    write_sing_box_removal_config "$tmp/old" "$tmp/removed" '["tuic"]'
    for file in "$tmp/rebuilt" "$tmp/removed"; do jq -e '.route.rules==[{auth_user:["other"],action:"reject"}]' "$file" >/dev/null; done
  fi
done
# Newly owned rules take precedence without reordering custom rules. If the
# existing rule is already shadowed, rebuilding fails instead of lying about WARP.
jq '.routing.rules=[{type:"field",network:"tcp,udp",outboundTag:"custom"}]' "$base" > "$tmp/custom-xray"
WARP_MODE=both write_xray_node_config "$tmp/custom-xray" "$tmp/warp-xray"
jq -e '.routing.rules | length==2 and .[0].outboundTag=="rainbow-warp" and .[1].outboundTag=="custom"' "$tmp/warp-xray" >/dev/null
jq '.routing.rules |= reverse' "$tmp/warp-xray" > "$tmp/shadowed"
if WARP_MODE=both write_xray_node_config "$tmp/shadowed" "$tmp/rebuilt" 2>/dev/null; then exit 1; fi

printf '%s\n' '{"route":{"rules":[{"network":["tcp","udp"],"action":"route","outbound":"custom"}]}}' > "$tmp/custom-sing"
WARP_MODE=warp SING_NODE_TYPE=tuic SING_NODE_PASSWORD=new-secret SING_NODE_UUID=fake \
  write_sing_box_node_config "$tmp/custom-sing" "$tmp/warp-sing"
jq -e '.route.rules | length==2 and .[0].outbound=="rainbow-warp" and .[1].outbound=="custom"' "$tmp/warp-sing" >/dev/null
jq '.route.rules |= reverse' "$tmp/warp-sing" > "$tmp/shadowed"
if WARP_MODE=warp SING_NODE_TYPE=tuic SING_NODE_PASSWORD=new-secret SING_NODE_UUID=fake \
  write_sing_box_node_config "$tmp/shadowed" "$tmp/rebuilt" 2>/dev/null; then exit 1; fi

printf 'Legacy routes, credential rotation, route precedence and argv checks passed\n'
