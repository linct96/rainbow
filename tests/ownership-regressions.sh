#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp"
# shellcheck source=rainbow.sh
source "$root/rainbow.sh"
mkdir -p "$XRAY_HOME" "$SING_BOX_HOME"
expect_failure() { if "$@"; then printf 'Expected failure: %s\n' "$1" >&2; return 1; fi; }
systemctl() { printf '201\n'; }
# shellcheck disable=SC2329 # The first fixture returns no live sockets.
ss() { :; }
detect_public_ipv6_addresses() { printf '2001:db8::10\n'; }
assigned_ingress_addresses() { printf '192.0.2.2\n192.0.2.2\n'; }
[[ $(requested_ingress_bind ipv4 192.0.2.2) == 192.0.2.2 ]]

# Current and staged configs reserve across processes and cores even with no live socket.
printf '%s\n' '{"inbounds":[{"type":"anytls","tag":"rainbow-anytls","listen":"192.0.2.2","listen_port":2001}]}' > "$SING_BOX_HOME/config.json"
mkdir "$SING_BOX_HOME/.pending-node"
jq '.inbounds[0].listen_port=2002' "$SING_BOX_HOME/config.json" > "$SING_BOX_HOME/.pending-node/config.json"
for port in 2001 2002; do
  expect_failure node_port_available "$XRAY_HOME" rainbow-vless-tcp "$port" tcp 192.0.2.2
  node_port_available "$XRAY_HOME" rainbow-vless-tcp "$port" tcp 192.0.2.3
  node_port_available "$XRAY_HOME" rainbow-vless-xhttp-h3 "$port" udp 192.0.2.2
done

# A stale confirmation and a stale share file must both fail without publishing changes.
expect_failure edited_node_port_available "$SING_BOX_HOME" anytls 2004 1999
printf '端口：2002\n分享链接：anytls://pass@host.test:2002/?sni=host.test\n' > "$tmp/client"
printf 'unchanged\n' > "$tmp/output"
expect_failure write_edited_client_port "$tmp/client" 2001 2003 "$tmp/output" anytls $'rainbow-anytls\tanytls\t2001\tpass'
[[ $(<"$tmp/output") == unchanged ]]

# A v6-only custom socket shares the managed node's PID, protocol and port. Not its credentials.
cat > "$XRAY_HOME/config.json" <<'EOF'
{"inbounds":[{"protocol":"vless","tag":"rainbow-vless-tcp","listen":"192.0.2.2","port":3001,"settings":{"clients":[{"id":"one"}]}},
 {"protocol":"http","tag":"custom","port":3001,"listen":"2001:db8::10"}]}
EOF
uri='vless://one@host.test:3001?type=tcp&security=reality#test'
printf '分享链接：%s\n' "$uri" > "$XRAY_HOME/client.txt"
ss() {
  case "$1" in
    -4) echo 'tcp LISTEN 0 10 192.0.2.2:3001 0.0.0.0:* users:(("xray",pid=201,fd=4))' ;;
    -6) echo 'tcp LISTEN 0 10 [2001:db8::10]:3001 [::]:* users:(("xray",pid=201,fd=5)) v6only:1' ;;
  esac
}
output=$(show_nodes "$XRAY_SERVICE" "$XRAY_HOME/client.txt" Xray)
grep -Fxq "$uri" <<< "$output"
expect_failure grep -Fq -- '-IPv6' <<< "$output"

# A surviving custom IPv4 wildcard is not a leak from the managed IPv6 node.
jq '.inbounds[0].listen="2001:db8::11" | .inbounds[1].listen="0.0.0.0"' "$XRAY_HOME/config.json" > "$tmp/config"
plan=$(ingress_plan xray "$tmp/config")
service_ingress_listeners() { printf 'tcp 3001 4:* 1\ntcp 3001 %s 1\n' "$(bind_key 2001:db8::12)"; }
original=$(printf 'tcp 3001 4:* 1\ntcp 3001 %s 1\n' "$(bind_key 2001:db8::11)")
verify_ingress_mode "$XRAY_SERVICE" ipv6 2001:db8::12 "$plan" "$original"
printf 'Port reservation and socket ownership tests passed\n'
