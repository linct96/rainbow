#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp"
# shellcheck source=rainbow.sh
source "$root/rainbow.sh"

require_root() { :; }
require_no_pending_changes() { :; }
sleep() { :; }
flock() { [[ "$*" =~ ^-n\ [89]$ && ! -e "$tmp/lock-busy" ]]; }
ip() {
  case "$*" in
    '-4 route get 1.1.1.1') printf '1.1.1.1 dev eth0 src 10.0.0.2\n' ;;
    '-6 route get 2606:4700:4700::1111') printf '2606:4700:4700::1111 dev eth0 src 2001:db8::2\n' ;;
    '-6 -j route get 2001:0db8:0:0:0:0:0:1') printf '[{"type":"local","dst":"2001:db8::1"}]\n' ;;
    '-6 -j route get 0:0:0:0:0:0:0:1') printf '[{"type":"local","dst":"::1"}]\n' ;;
    '-4 -d -j addr show '*scope\ global)
      printf '%s\n' '[{"addr_info":[{"scope":"global","local":"10.0.0.3"},{"scope":"global","local":"10.0.0.2"}]}]' ;;
    '-6 -d -j addr show '*scope\ global)
      printf '%s\n' '[{"addr_info":[{"scope":"global","local":"2001:db8::2","temporary":true},{"scope":"global","local":"2001:db8::1"}]},{"linkinfo":{"info_kind":"wireguard"},"addr_info":[{"scope":"global","local":"2606:4700::2"}]}]' ;;
    *) return 1 ;;
  esac
}
detect_public_ipv4() { [[ ! -f "$tmp/no-public-v4" ]] && printf '198.51.100.4\n'; }
systemctl() {
  case "$*" in
    "is-active --quiet $service") [[ ! -f "$tmp/inactive" ]] ;;
    "is-active --quiet $CLOUDFLARED_SERVICE"|"is-active --quiet $CLOUDFLARED_NAMED_SERVICE") [[ "$engine" == xray ]] ;;
    "show -p MainPID --value $service") echo 708 ;;
    "restart $service")
      printf 'restart %s\n' "$service" >> "$tmp/events"
      if [[ -f "$tmp/fail-restart" ]]; then rm "$tmp/fail-restart"; return 1; fi
      cp "$home/config.json" "$home/runtime.json"
      if [[ -f "$tmp/interrupt" ]]; then
        rm "$tmp/interrupt"
        # shellcheck disable=SC2016
        sh -c 'kill -TERM "$PPID"'
        :
      fi
      ;;
    "start $CLOUDFLARED_SERVICE")
      printf 'start %s\n' "$CLOUDFLARED_SERVICE" >> "$tmp/events"
      if [[ -f "$tmp/fail-quick" ]]; then rm "$tmp/fail-quick"; return 1; fi
      ;;
    "start $CLOUDFLARED_NAMED_SERVICE") printf 'start %s\n' "$CLOUDFLARED_NAMED_SERVICE" >> "$tmp/events" ;;
    *) return 1 ;;
  esac
}
ss() {
  [[ "$2 $3" == '-H -lntupe' ]] || return 1
  local family=${1#-} transport port listen
  while read -r transport port listen; do
    [[ -n "$transport" ]] || continue
    if [[ "$listen" == 0:0:0:0:0:0:0:1 ]]; then listen=::1; fi
    if [[ "$family" == 6 && "$listen" == :: ]]; then
      printf '%s LISTEN 0 0 *:%s *:* users:(("core",pid=708,fd=9)) v6only:%s <->\n' \
        "$transport" "$port" "${v6only:-0}"
    elif [[ "$family" == 6 && "$listen" == *:* ]]; then
      printf '%s LISTEN 0 0 [%s]:%s [::]:* users:(("core",pid=708,fd=9)) v6only:0 <->\n' \
        "$transport" "$listen" "$port"
    elif [[ "$family" == 4 && "$listen" != *:* ]]; then
      printf '%s LISTEN 0 0 %s:%s 0.0.0.0:* users:(("core",pid=708,fd=9))\n' \
        "$transport" "$listen" "$port"
    fi
    if [[ "$family:$listen" == 6:10.0.0.3 && -f "$tmp/leak" ]]; then
      printf '%s LISTEN 0 0 *:%s *:* users:(("core",pid=708,fd=10)) v6only:0 <->\n' "$transport" "$port"
    fi
    # This socket belongs to a different process and must not affect the mode.
    if [[ "$family" == 4 ]]; then
      printf '%s LISTEN 0 0 *:%s *:* users:(("other,pid=708,x",pid=709,fd=9))\n' "$transport" "$port"
    fi
  done < <(jq -r '.inbounds[] | select(.tag | startswith("rainbow-") or . == "custom-peer")
    | [(if .tag | test("h3$|tuic$|hysteria2$") then "udp" else "tcp" end),
       (.port // .listen_port), .listen] | join(" ")' "$home/runtime.json")
}

[[ $(requested_ingress_bind ipv4 '') == 10.0.0.2 ]]
[[ $(requested_ingress_bind ipv6 '') == 2001:db8::1 ]]
[[ $(requested_ingress_bind ipv6 2001:0db8:0:0:0:0:0:1) == 2001:db8::1 ]]
[[ $(requested_ingress_bind ipv4 10.0.0.3) == 10.0.0.3 ]]
if requested_ingress_bind ipv6 2606:4700::2; then exit 1; fi
if requested_ingress_bind ipv4 198.51.100.4; then exit 1; fi
(lock_core_config "$XRAY_HOME"; lock_core_config "$SING_BOX_HOME")
[[ ! -d "$RAINBOW_HOME" && -f "$HOME/.rainbow-xray.lock" && -f "$HOME/.rainbow-sing-box.lock" ]]
select_action <<< 10 >/dev/null
[[ "$ACTION" == ip-mode ]]

for engine in xray sing-box; do
  if [[ "$engine" == xray ]]; then
    home=$XRAY_HOME service=$XRAY_SERVICE
    inbounds='[
      {"tag":"rainbow-vless-xhttp","protocol":"vless","port":10182,"listen":"0.0.0.0","settings":{"clients":[{"id":"uuid"}]},"streamSettings":{"network":"xhttp","security":"reality"}},
      {"tag":"rainbow-vless-xhttp-h3","protocol":"vless","port":10183,"listen":"0.0.0.0","streamSettings":{"network":"xhttp","security":"tls","tlsSettings":{"alpn":["h3"]}},"settings":{"clients":[{"id":"uuid"}]}},
      {"tag":"rainbow-vless-tcp","protocol":"vless","port":10184,"listen":"0.0.0.0"},
      {"tag":"rainbow-vless-ws","protocol":"vless","port":8443,"listen":"0.0.0.0"},
      {"tag":"rainbow-vless-ws-tunnel","protocol":"vless","port":1080,"listen":"127.0.0.1"}]'
    v4_uri='vless://uuid@192.0.2.1:10182?security=reality&type=xhttp&sni=sni.test&path=%2Fa#name-WARP'
    dns_uri='vless://uuid@node.test:10183?type=xhttp&security=tls&sni=node.test&alpn=h3#quic'
    unmanaged='vless://uuid@cdn.test:8443?type=ws&security=tls#cdn'
    # shellcheck disable=SC2016
    validator='[ "$1:$2:$3" = "run:-test:-config" ] && [ -s "$4" ]'
  else
    home=$SING_BOX_HOME service=$SING_BOX_SERVICE
    inbounds='[
      {"tag":"rainbow-anytls","type":"anytls","listen_port":10182,"listen":"0.0.0.0","users":[{"password":"password"}]},
      {"tag":"rainbow-tuic","type":"tuic","listen_port":10183,"listen":"0.0.0.0","users":[{"uuid":"uuid","password":"password"}]},
      {"tag":"rainbow-hysteria2","type":"hysteria2","listen_port":10184,"listen":"0.0.0.0"}]'
    v4_uri='anytls://password@192.0.2.1:10182/?sni=sni.test#name-WARP'
    dns_uri='tuic://uuid:password@node.test:10183?sni=node.test&allow_insecure=1#quic'
    unmanaged='other://not-managed@custom.test:8443/#custom'
    # shellcheck disable=SC2016
    validator='[ "$1:$2" = "check:-c" ] && [ -s "$3" ]'
  fi
  mkdir -p "$home"
  printf '#!/bin/sh\n%s\n%s\n' "[ ! -f '$tmp/fail-validation' ] || exit 1" "$validator" > "$home/$engine"
  chmod +x "$home/$engine"
  jq -n --argjson inbounds "$inbounds" '{inbounds: ($inbounds + [{tag:"custom",listen:"127.0.0.1"}]),routing:{rules:[{outboundTag:"warp"}]}}' > "$home/config.json"
  cp "$home/config.json" "$home/runtime.json"
  cp "$home/config.json" "$home/before.json"
  printf '出站：WARP\n分享链接：%s\n\n分享链接：%s\n\n分享链接：%s\n' "$v4_uri" "$dns_uri" "$unmanaged" > "$home/client.txt"
  cp "$home/client.txt" "$home/clients-before.txt"

  [[ $(read_ip_mode "$home") == $'legacy\t0.0.0.0' ]]
  run_command "$engine" ip-mode | grep '未设置' >/dev/null
  # Default answer cancels without files or restarts.
  run_command "$engine" ip-mode ipv4 <<< '' >/dev/null
  [[ ! -e "$home/ip-mode" ]]
  cmp "$home/before.json" "$home/config.json"

  run_command "$engine" ip-mode ipv6 --yes >/dev/null
  [[ $(read_ip_mode "$home") == $'ipv6\t2001:db8::1' ]]
  [[ $(default_direct_share_address "$home") == 2001:db8::1 ]]
  plan=$(ingress_plan "$engine" "$home/config.json")
  verify_ingress_mode "$service" ipv6 2001:db8::1 "$plan"
  if verify_ingress_mode "$service" dual :: "$plan"; then exit 1; fi
  output=$(show_nodes "$service" "$home/client.txt" "$engine")
  grep -Fx -- "${v4_uri/@192.0.2.1/@[2001:db8::1]}-IPv6" <<< "$output" >/dev/null
  grep -Fx -- "${dns_uri/@node.test/@[2001:db8::1]}-IPv6" <<< "$output" >/dev/null
  grep -Fx -- "$unmanaged" <<< "$output" >/dev/null
  if grep -Fx -- "$v4_uri" <<< "$output"; then exit 1; fi
  cmp "$home/client.txt" "$home/clients-before.txt"

  if [[ "$engine" == xray ]]; then
    jq -e '.inbounds[3].listen == "0.0.0.0" and .inbounds[4].listen == "127.0.0.1"' "$home/config.json" >/dev/null
    NODE_TYPE=tcp NODE_PORT=1234 NODE_UUID=one NODE_WARP_UUID='' NODE_PATH=/ \
      NODE_SERVER_NAME=example.test NODE_PRIVATE_KEY=test NODE_SHORT_ID=abc WARP_MODE=direct \
      write_xray_node_config "$home/config.json" "$home/new.json"
    jq -e 'any(.inbounds[]; .tag == "rainbow-vless-tcp" and .listen == "2001:db8::1" and .port == 1234)' "$home/new.json" >/dev/null
    # Single-route rotation only applies where the existing route is known.
    jq '.outbounds=[{protocol:"freedom"}] | .routing.rules=[]' "$home/before.json" > "$home/rotation.json"
    NODE_TYPE=xhttp NODE_PORT=1234 NODE_UUID=one NODE_WARP_UUID='' NODE_PATH=/ \
      NODE_SERVER_NAME=example.test NODE_PRIVATE_KEY=test NODE_SHORT_ID=abc WARP_MODE=direct \
      PRESERVE_XRAY_COUNTERPART=1 write_xray_node_config "$home/rotation.json" "$home/new.json"
    jq -e 'any(.inbounds[]; .tag == "rainbow-vless-xhttp" and .listen == "2001:db8::1" and .port == 10182)' "$home/new.json" >/dev/null
    grep -Fx "start $CLOUDFLARED_SERVICE" "$tmp/events" >/dev/null
  else
    SING_NODE_TYPE=tuic NODE_PORT=1234 SING_NODE_UUID=id SING_NODE_PASSWORD=password \
      SING_NODE_WARP_PASSWORD='' WARP_MODE=direct write_sing_box_node_config "$home/config.json" "$home/new.json"
    jq -e 'any(.inbounds[]; .tag == "rainbow-tuic" and .listen == "2001:db8::1" and .listen_port == 1234)' "$home/new.json" >/dev/null
  fi

  # Same-mode reapply must fix on-disk drift even if the old sockets still match.
  jq '.inbounds[0].listen = "0.0.0.0"' "$home/config.json" > "$home/drift.json"
  mv "$home/drift.json" "$home/config.json"
  run_command "$engine" ip-mode ipv6 --yes >/dev/null
  jq -e '.inbounds[0].listen == "2001:db8::1"' "$home/config.json" >/dev/null

  cp "$home/config.json" "$home/ipv6.json"
  cp "$tmp/events" "$tmp/noop-events"
  run_command "$engine" ip-mode ipv6 --yes >/dev/null
  cmp "$tmp/events" "$tmp/noop-events"
  plan=$(ingress_plan "$engine" "$home/config.json")
  if apply_node_ip_mode "$engine" ipv4 10.0.0.3 "$home" "$service" "$plan" $'legacy\t0.0.0.0' >/dev/null 2>&1; then
    echo 'Expected stale confirmation to fail' >&2; exit 1
  fi
  cmp "$tmp/events" "$tmp/noop-events"
  failures=(fail-validation fail-restart leak lock-busy inactive interrupt)
  if [[ "$engine" == xray ]]; then
    failures+=(fail-quick)
    named_before=$(grep -Fxc "start $CLOUDFLARED_NAMED_SERVICE" "$tmp/events")
  fi
  for failure in "${failures[@]}"; do
    touch "$tmp/$failure"
    status=0
    run_command "$engine" ip-mode ipv4 --bind 10.0.0.3 --yes >/dev/null 2>&1 || status=$?
    [[ "$status" != 0 ]] || { echo "Expected failure: $failure" >&2; exit 1; }
    if [[ "$failure" == interrupt ]]; then [[ "$status" == 143 ]]; fi
    rm -f "$tmp/$failure"
    [[ $(read_ip_mode "$home") == $'ipv6\t2001:db8::1' ]]
    cmp "$home/ipv6.json" "$home/config.json"
    cmp "$home/ipv6.json" "$home/runtime.json"
  done

  if [[ "$engine" == xray ]]; then
    [[ $(grep -Fxc "start $CLOUDFLARED_NAMED_SERVICE" "$tmp/events") -gt $((named_before + 1)) ]]
  fi
  # A preserved opposite-family listener at the same port must not block single-stack.
  jq --arg engine "$engine" '.inbounds += [{tag:"custom-peer",listen:"0:0:0:0:0:0:0:1"} +
    (if $engine == "xray" then {port:10182,protocol:"http"} else {listen_port:10182,type:"socks"} end)]' \
    "$home/config.json" > "$home/with-peer.json"
  cp "$home/with-peer.json" "$home/runtime.json"
  mv "$home/with-peer.json" "$home/config.json"
  run_command "$engine" ip-mode ipv4 --bind 10.0.0.3 --yes >/dev/null
  [[ $(read_ip_mode "$home") == $'ipv4\t10.0.0.3' ]]
  jq -e '.inbounds[-1].listen == "0:0:0:0:0:0:0:1"' "$home/config.json" >/dev/null
  touch "$tmp/lock-busy"
  cp "$home/config.json" "$home/before-edit.json"
  if [[ "$engine" == xray ]]; then edit_engine=Xray edit_type=xhttp; else edit_engine=sing-box edit_type=anytls; fi
  printf '端口：10182\n分享链接：%s\n' "$v4_uri" > "$home/client-$edit_type.txt"
  if TMP_DIR="$tmp" edit_node_port "$edit_engine" "$edit_type" 10182 40182 > "$tmp/edit.log" 2>&1; then
    echo 'Expected node edit to honor the mode/config lock' >&2; exit 1
  fi
  grep -F '内核配置正在被其他操作修改' "$tmp/edit.log" >/dev/null
  cmp "$home/before-edit.json" "$home/config.json"
  rm "$tmp/lock-busy"
  output=$(show_nodes "$service" "$home/client.txt" "$engine")
  grep -Fx -- "${v4_uri/@192.0.2.1/@198.51.100.4}-IPv4" <<< "$output" >/dev/null
  if grep -Fx -- "$v4_uri" <<< "$output"; then exit 1; fi
  jq 'del(.inbounds[-1])' "$home/config.json" > "$home/without-peer.json"
  cp "$home/without-peer.json" "$home/runtime.json"
  mv "$home/without-peer.json" "$home/config.json"
  grep -Fx -- "${dns_uri/@node.test/@198.51.100.4}-IPv4" <<< "$output" >/dev/null
  if grep -F -- '-IPv6' <<< "$output"; then exit 1; fi
  touch "$tmp/no-public-v4"
  show_nodes "$service" "$home/client.txt" "$engine" | grep '无法检测公网 IPv4' >/dev/null
  rm "$tmp/no-public-v4"

  if v6only=1 run_command "$engine" ip-mode dual --yes >/dev/null 2>&1; then
    echo 'Expected dual to reject a v6-only wildcard' >&2; exit 1
  fi
  [[ $(read_ip_mode "$home") == $'ipv4\t10.0.0.3' ]]
  run_command "$engine" ip-mode dual --yes >/dev/null
  [[ $(read_ip_mode "$home") == $'dual\t::' ]]
  output=$(show_nodes "$service" "$home/client.txt" "$engine")
  grep -Fx -- "$v4_uri" <<< "$output" >/dev/null
  grep -Fx -- "${v4_uri/@192.0.2.1/@[2001:db8::1]}-IPv6" <<< "$output" >/dev/null
  cmp "$home/client.txt" "$home/clients-before.txt"
  stale_v6_uri=${v4_uri/@192.0.2.1/@[2001:db8::99]}
  printf '分享链接：%s\n' "$stale_v6_uri" > "$home/client.txt"
  output=$(show_nodes "$service" "$home/client.txt" "$engine")
  if grep -Fx -- "$stale_v6_uri" <<< "$output"; then exit 1; fi
  grep -Fx -- "${v4_uri/@192.0.2.1/@[2001:db8::1]}-IPv6" <<< "$output" >/dev/null
  grep -Fx -- "${v4_uri/@192.0.2.1/@198.51.100.4}-IPv4" <<< "$output" >/dev/null
  jq -S 'del(.inbounds[].listen)' "$home/before.json" > "$home/expected.json"
  jq -S 'del(.inbounds[].listen)' "$home/config.json" | cmp - "$home/expected.json"
done

# Empty config stores a default without starting a service, and IPv6 literal formatting survives editing.
printf '{"inbounds":[]}\n' > "$home/config.json"
cp "$tmp/events" "$tmp/previous-events"
run_command sing-box ip-mode ipv6 --yes >/dev/null
cmp "$tmp/events" "$tmp/previous-events"
: > "$tmp/client.txt"
NODE_ADDRESS=2001:db8:1234::1 NODE_PORT=1234 SING_BOX_TLS_SERVER_NAME=example.test \
  SING_BOX_TLS_IS_PUBLIC=1 SING_NODE_TYPE=anytls write_sing_box_client_block "$tmp/client.txt" '' password sample
write_edited_client_port "$tmp/client.txt" 1234 2345 "$tmp/updated.txt" anytls $'rainbow-anytls\tanytls\t1234\tpassword'
grep -Fx '分享链接：anytls://password@[2001:db8:1234::1]:2345/?sni=example.test#sample' "$tmp/updated.txt" >/dev/null
printf 'Inbound IP-mode tests passed\n'
