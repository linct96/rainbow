#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# shellcheck source=rainbow.sh
source "$root/rainbow.sh"

ip() {
  case "$*" in
    '-6 route get 2606:4700:4700::1111')
      printf '%s\n' '2606:4700:4700::1111 via fe80::1 dev eth0 src 2001:db8::2'
      ;;
    '-6 -d -j addr show dev eth0 scope global')
      printf '[{"linkinfo":{"info_kind":"%s"},"addr_info":%s}]\n' "$LINK_KIND" "$ADDRESSES"
      ;;
    *) return 1 ;;
  esac
}
systemctl() {
  case "$*" in
    'is-active --quiet rainbow-xray'|'is-active --quiet rainbow-sing-box') return 0 ;;
    'show -p MainPID --value rainbow-xray') echo 123 ;;
    'show -p MainPID --value rainbow-sing-box') echo 456 ;;
    *) return 1 ;;
  esac
}
ss() {
  [[ "$*" != '-4 -H -lntupe' ]] || return 0
  [[ "$*" == '-6 -H -lntupe' ]] || return 1
  printf '%s\n' \
    'tcp LISTEN 0 10 0.0.0.0:10182 *:* users:(("xray",pid=123,fd=4))' \
    'tcp LISTEN 0 10 [2001:db8::4]:10184 [::]:* users:(("xray",pid=123,fd=5))' \
    'tcp LISTEN 0 10 [::]:8443 [::]:* users:(("xray",pid=123,fd=6))' \
    'udp UNCONN 0 0 [::]:10183 [::]:* users:(("xray",pid=123,fd=7)) v6only:0' \
    'tcp LISTEN 0 10 [::1]:10300 [::]:* users:(("xray",pid=123,fd=8))' \
    'tcp LISTEN 0 10 *:10192 *:* users:(("test,pid=123,x",pid=789,fd=8),("sing-box",pid=456,fd=8))' \
    'udp UNCONN 0 0 *:10193 *:* users:(("sing-box",pid=456,fd=9))' \
    'tcp LISTEN 0 10 *:10194 *:* users:(("sing-box",pid=456,fd=10))'
}

mkdir "$tmp/xray" "$tmp/sing-box"
cat > "$tmp/xray/config.json" <<'EOF'
{"inbounds":[
  {"tag":"rainbow-vless-xhttp","protocol":"vless","port":10182,"listen":"0.0.0.0","settings":{"clients":[{"id":"uuid"}]}},
  {"tag":"rainbow-vless-tcp","protocol":"vless","port":10184,"listen":"2001:0db8:0:0:0:0:0:4","settings":{"clients":[{"id":"other"}]}},
  {"tag":"rainbow-vless-xhttp-h3","protocol":"vless","port":10183,"listen":"::","streamSettings":{"network":"xhttp","tlsSettings":{"alpn":["h3"]}},"settings":{"clients":[{"id":"uuid"}]}},
  {"tag":"custom-ws","protocol":"vless","port":8443,"listen":"::"},
  {"tag":"custom-local","protocol":"vless","port":10300,"listen":"::1"}]}
EOF
cat > "$tmp/sing-box/config.json" <<'EOF'
{"inbounds":[
  {"tag":"rainbow-anytls","type":"anytls","listen_port":10192,"listen":"0.0.0.0","users":[{"password":"pass"}]},
  {"tag":"rainbow-tuic","type":"tuic","listen_port":10193,"listen":"0.0.0.0","users":[{"uuid":"uuid","password":"pass"}]},
  {"tag":"rainbow-hysteria2","type":"hysteria2","listen_port":10194,"listen":"0.0.0.0","users":[{"password":"pass"}]}]}
EOF

LINK_KIND=ether
ADDRESSES='[{"local":"fd00::1","scope":"global"},{"local":"2001:db8::2","scope":"global","temporary":true},{"local":"2001:db8::1","scope":"global"},{"local":"2001:db8::4","scope":"global"}]'
[[ $(detect_public_ipv6_addresses) == $'2001:db8::1\n2001:db8::4' ]]
LINK_KIND=wireguard
if detect_public_ipv6_addresses; then exit 1; fi
LINK_KIND=ether

xhttp='vless://uuid@192.0.2.1:10182?security=reality&type=xhttp&sni=origin.test&path=%2Fab#one'
tcp='vless://other@node.test:10184?security=reality&flow=xtls-rprx-vision&type=tcp#two-WARP'
h3='vless://uuid@h3.test:10183?type=xhttp&security=tls&sni=h3.test&alpn=h3#three'
ws='vless://uuid@cdn.test:8443?type=ws&security=tls&host=cdn.test#cdn'
tunnel='vless://uuid@tunnel.test:8443?type=ws&security=tls&host=tunnel.test#tunnel'
loopback='vless://uuid@host.test:10300?type=tcp&security=reality#local'
wrong_pid='vless://uuid@host.test:10192?type=tcp&security=reality#other-service'
already_v6='vless://uuid@[2001:db8::3]:10182?type=xhttp&security=reality#already'
{
  printf '出站：直出\n分享链接：%s\n出站：WARP\n分享链接：%s\n' "$xhttp" "$tcp"
  printf '分享链接：%s\n' "$h3" "$ws" "$tunnel" "$loopback" "$wrong_pid" "$already_v6"
} > "$tmp/xray/client.txt"
anytls='anytls://pass@node.test:10192/?sni=node.test#four'
tuic='tuic://uuid:pass@node.test:10193?allow_insecure=1&sni=node.test#five'
hy2='hysteria2://pass@node.test:10194/?sni=node.test#wrong-transport'
printf '分享链接：%s\n' "$anytls" "$tuic" "$hy2" > "$tmp/sing-box/client.txt"

{
  printf 'Xray：\n出站：直出\n%s\n%s\n\n' "$xhttp" "${xhttp/192.0.2.1/[2001:db8::1]}-IPv6"
  printf '出站：WARP\n%s\n%s\n\n' "$tcp" "${tcp/@node.test/@[2001:db8::4]}-IPv6"
  printf '%s\n%s\n' "$h3" "${h3/@h3.test/@[2001:db8::1]}-IPv6"
  printf '\n%s\n' "$ws" "$tunnel" "$loopback" "$wrong_pid" "$already_v6"
} > "$tmp/expected"
show_nodes rainbow-xray "$tmp/xray/client.txt" Xray | diff -u "$tmp/expected" -
{
  printf 'sing-box：\n%s\n%s\n\n' "$anytls" "${anytls/@node.test/@[2001:db8::1]}-IPv6"
  printf '%s\n%s\n\n%s\n' "$tuic" "${tuic/@node.test/@[2001:db8::1]}-IPv6" "$hy2"
} > "$tmp/expected"
show_nodes rainbow-sing-box "$tmp/sing-box/client.txt" sing-box | diff -u "$tmp/expected" -

ADDRESSES='[{"local":"fd00::1","scope":"global"}]'
if detect_public_ipv6_addresses; then exit 1; fi
printf 'sing-box：\n%s\n\n%s\n\n%s\n' "$anytls" "$tuic" "$hy2" > "$tmp/expected"
show_nodes rainbow-sing-box "$tmp/sing-box/client.txt" sing-box | diff -u "$tmp/expected" -
printf 'IPv6 listing tests passed\n'
