#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)

echo "==> 1. 语法检查 (bash -n)"
bash -n "$root/rainbow.sh" "$root/tests/run.sh"

echo "==> 2. 静态检查 (shellcheck)"
if command -v shellcheck >/dev/null 2>&1; then
  shellcheck -x -P "$root" "$root/rainbow.sh" "$root/tests/run.sh"
else
  echo "警告：未安装 shellcheck，跳过静态检查" >&2
fi

echo "==> 3. 核心单元测试 (nodes.json -> 配置与分享链接)"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

export RAINBOW_HOME="$tmp/rainbow"
export RAINBOW_SYSTEMD_DIR="$tmp/systemd"
# shellcheck source=rainbow.sh
source "$root/rainbow.sh"

assert_eq() {
  local expected=$1 actual=$2 msg=$3
  if [[ "$expected" != "$actual" ]]; then
    printf '断言失败 [%s]:\n  期望: %s\n  实际: %s\n' "$msg" "$expected" "$actual" >&2
    exit 1
  fi
}

# 准备模拟 WARP 配置
mkdir -p "$WARP_HOME"
cat > "$WGCF_PROFILE" <<'EOF'
[Interface]
PrivateKey = test-priv-key
Address = 172.16.0.2/32, 2606:4700:110::2/128
[Peer]
PublicKey = test-pub-key
AllowedIPs = 0.0.0.0/0, ::/0
Endpoint = 162.159.192.1:2408
EOF

# 测试自签证书生成
ensure_self_signed_cert
[[ -s "$SELF_CERT" && -s "$SELF_KEY" ]] || { echo "自签证书未生成" >&2; exit 1; }
hy2_pin=$(cert_sha256_pin "$SELF_CERT")
[[ -n "$hy2_pin" ]] || { echo "HY2 指纹为空" >&2; exit 1; }

# 写入全协议样本节点
nodes_write "$(jq -n --arg pin "$hy2_pin" '{
  "tcp": {
    core: "xray", type: "tcp", port: 20001, address: "1.2.3.4", warp: false,
    uuid: "11111111-1111-1111-1111-111111111111", sni: "www.kernel.org",
    private_key: "priv1", public_key: "pub1", short_id: "a1b2c3d4"
  },
  "xhttp": {
    core: "xray", type: "xhttp", port: 20002, address: "2001:db8::1", warp: true,
    uuid: "22222222-2222-2222-2222-222222222222", sni: "mirror.sg.gs", path: "/xhttp1",
    private_key: "priv2", public_key: "pub2", short_id: "deadbeef"
  },
  "xhttp-h3": {
    core: "xray", type: "xhttp-h3", port: 20003, address: "h3.example.com", warp: false,
    uuid: "33333333-3333-3333-3333-333333333333", sni: "h3.example.com", path: "/h3path"
  },
  "ws": {
    core: "xray", type: "ws", port: 20004, client_port: 2053, address: "cdn.cf.example", warp: false,
    uuid: "44444444-4444-4444-4444-444444444444", sni: "cdn.example.com", path: "/wspath",
    decryption: "mlkem768x25519plus.native.dec", encryption: "mlkem768x25519plus.native.enc"
  },
  "tunnel-quick": {
    core: "xray", type: "tunnel-quick", port: 20005, address: "demo.trycloudflare.com", warp: true,
    uuid: "55555555-5555-5555-5555-555555555555", sni: "demo.trycloudflare.com", path: "/qt",
    decryption: "none", encryption: "none", preferred_address: ""
  },
  "tunnel-named": {
    core: "xray", type: "tunnel-named", port: 20006, address: "cf.best.ip", warp: false,
    uuid: "66666666-6666-6666-6666-666666666666", sni: "tun.example.com", path: "/nt",
    decryption: "none", encryption: "none", preferred_address: "cf.best.ip"
  },
  "tuic": {
    core: "sing-box", type: "tuic", port: 30001, address: "1.2.3.4", warp: false,
    uuid: "77777777-7777-7777-7777-777777777777", password: "pw1", sni: "rainbow.local",
    tls_mode: "self", cert_sha256: ""
  },
  "anytls": {
    core: "sing-box", type: "anytls", port: 30002, address: "node.example.com", warp: true,
    uuid: "", password: "pw2", sni: "node.example.com",
    tls_mode: "acme", cert_sha256: ""
  },
  "hysteria2": {
    core: "sing-box", type: "hysteria2", port: 30003, address: "1.2.3.4", warp: false,
    uuid: "", password: "pw3", sni: "rainbow.local",
    tls_mode: "self", cert_sha256: $pin
  }
}')"

# 验证 Xray 配置渲染
xray_cfg=$(render_xray_config)
assert_eq "6" "$(jq '.inbounds | length' <<<"$xray_cfg")" "Xray 入站数量"
assert_eq "2" "$(jq '.outbounds | length' <<<"$xray_cfg")" "Xray 含 WARP 出站数量"
assert_eq '["rainbow-tunnel-quick","rainbow-xhttp"]' \
  "$(jq -c '.routing.rules[0].inboundTag | sort' <<<"$xray_cfg")" "Xray WARP 路由标签"
assert_eq "127.0.0.1" \
  "$(jq -r '.inbounds[] | select(.tag=="rainbow-tunnel-quick") | .listen' <<<"$xray_cfg")" "Tunnel 仅监听本机"
assert_eq "::" \
  "$(jq -r '.inbounds[] | select(.tag=="rainbow-tcp") | .listen' <<<"$xray_cfg")" "直连双栈监听"
assert_eq "h3" \
  "$(jq -r '.inbounds[] | select(.tag=="rainbow-xhttp-h3") | .streamSettings.tlsSettings.alpn[0]' <<<"$xray_cfg")" "XHTTP H3 ALPN"

# 验证 sing-box 配置渲染
sb_cfg=$(render_sing_box_config)
assert_eq "3" "$(jq '.inbounds | length' <<<"$sb_cfg")" "sing-box 入站数量"
assert_eq "1" "$(jq '.endpoints | length' <<<"$sb_cfg")" "sing-box WARP endpoint 数量"
assert_eq '["rainbow-anytls"]' \
  "$(jq -c '.route.rules[0].inbound' <<<"$sb_cfg")" "sing-box WARP 路由标签"
assert_eq "$ACME_CERT" \
  "$(jq -r '.inbounds[] | select(.tag=="rainbow-anytls") | .tls.certificate_path' <<<"$sb_cfg")" "sing-box ACME 证书路径"
assert_eq "$SELF_CERT" \
  "$(jq -r '.inbounds[] | select(.tag=="rainbow-tuic") | .tls.certificate_path' <<<"$sb_cfg")" "sing-box 自签证书路径"

# 验证分享链接渲染
uri_xhttp=$(render_node_uri xhttp "$(nodes_read | jq -c '.xhttp')")
[[ "$uri_xhttp" == vless://22222222-2222-2222-2222-222222222222@\[2001:db8::1\]:20002*security=reality*WARP ]] \
  || { echo "XHTTP IPv6+WARP 链接格式异常: $uri_xhttp" >&2; exit 1; }

uri_ws=$(render_node_uri ws "$(nodes_read | jq -c '.ws')")
[[ "$uri_ws" == vless://44444444-4444-4444-4444-444444444444@cdn.cf.example:2053*sni=cdn.example.com* ]] \
  || { echo "WS CDN 应使用 client_port 渲染分享链接: $uri_ws" >&2; exit 1; }
assert_eq "20004" \
  "$(jq -r '.inbounds[] | select(.tag=="rainbow-ws") | .port' <<<"$xray_cfg")" "WS 源站监听使用高位 port"

# 回归测试：无 client_port 的旧 WS 节点只改源站端口时，应保留原客户端端口
legacy_ws='{"core":"xray","type":"ws","port":443,"address":"cdn.example.com","warp":false,"uuid":"44444444-4444-4444-4444-444444444444","sni":"cdn.example.com","path":"/wspath","encryption":"none"}'
edited_legacy_ws=$(update_node_port_json "$legacy_ws" 20101)
assert_eq "20101" "$(jq -r '.port' <<<"$edited_legacy_ws")" "旧 WS 节点源站端口已更新"
assert_eq "443" "$(jq -r '.client_port' <<<"$edited_legacy_ws")" "旧 WS 节点保留原客户端端口 443"
uri_legacy_ws=$(render_node_uri ws "$edited_legacy_ws")
[[ "$uri_legacy_ws" == vless://44444444-4444-4444-4444-444444444444@cdn.example.com:443* ]] \
  || { echo "旧 WS 节点改源站端口后分享链接应保留 :443: $uri_legacy_ws" >&2; exit 1; }

uri_tunnel=$(render_node_uri tunnel-named "$(nodes_read | jq -c '.["tunnel-named"]')")
[[ "$uri_tunnel" == vless://66666666-6666-6666-6666-666666666666@cf.best.ip:443*sni=tun.example.com*host=tun.example.com* ]] \
  || { echo "Named Tunnel 链接格式异常: $uri_tunnel" >&2; exit 1; }

uri_tuic=$(render_node_uri tuic "$(nodes_read | jq -c '.tuic')")
[[ "$uri_tuic" == *"&allow_insecure=1#"* ]] \
  || { echo "自签 TUIC 缺少 allow_insecure=1: $uri_tuic" >&2; exit 1; }

uri_anytls=$(render_node_uri anytls "$(nodes_read | jq -c '.anytls')")
[[ "$uri_anytls" != *"insecure=1"* ]] \
  || { echo "ACME AnyTLS 不应包含 insecure=1: $uri_anytls" >&2; exit 1; }

uri_hy2=$(render_node_uri hysteria2 "$(nodes_read | jq -c '.hysteria2')")
[[ "$uri_hy2" == *"&insecure=1&pinSHA256=${hy2_pin}#"* ]] \
  || { echo "自签 HY2 缺少 pinSHA256: $uri_hy2" >&2; exit 1; }

# 验证临时隧道刷新回调
mkdir -p "$CF_HOME"
printf '2026-12-03 INF |  https://fresh-demo-123.trycloudflare.com  |\n' > "$CF_QUICK_LOG"
quick_tunnel_refresh >/dev/null
assert_eq "fresh-demo-123.trycloudflare.com" \
  "$(nodes_read | jq -r '.["tunnel-quick"].sni')" "临时隧道 SNI 刷新"
assert_eq "fresh-demo-123.trycloudflare.com" \
  "$(nodes_read | jq -r '.["tunnel-quick"].address')" "临时隧道默认地址刷新"

# 验证节点端口冲突检测（编辑节点时排除自身、检测其他节点占用）
if node_port_conflict tcp 20001; then
  echo "节点自身当前端口不应判定为冲突" >&2; exit 1
fi
if ! node_port_conflict tcp 30001; then
  echo "与其他节点重复的端口应判定为冲突" >&2; exit 1
fi
if node_port_conflict tcp 45678; then
  echo "未使用端口不应判定为冲突" >&2; exit 1
fi
assert_eq "tcp" "$(node_proto ws)" "WS 协议传输层为 tcp"
assert_eq "udp" "$(node_proto xhttp-h3)" "XHTTP-H3 协议传输层为 udp"
assert_eq "udp" "$(node_proto hysteria2)" "Hysteria2 协议传输层为 udp"

# 验证删除全部 WARP 节点后不再生成 WARP 出站
nodes_delete '["xhttp","tunnel-quick","anytls"]'
assert_eq "1" "$(render_xray_config | jq '.outbounds | length')" "无 WARP 时 Xray 仅保留 direct"
assert_eq "0" "$(render_sing_box_config | jq '(.endpoints // []) | length')" "无 WARP 时 sing-box 不含 endpoint"

# 验证搭建协议列表随 ACME 证书与已搭建状态动态展示
opts_no_acme=$(deploy_protocol_options)
[[ "$opts_no_acme" != *"xhttp-h3"* && "$opts_no_acme" != *"ws "* ]] \
  || { echo "无 ACME 证书时不应列出需证书协议" >&2; exit 1; }
[[ $(grep '^tcp ' <<<"$opts_no_acme") == *"[已搭建]"* ]] \
  || { echo "已搭建的协议应标注 [已搭建]" >&2; exit 1; }
[[ $(grep '^hysteria2 ' <<<"$opts_no_acme") == *"[已搭建]"* ]] \
  || { echo "已搭建的 sing-box 协议应标注 [已搭建]" >&2; exit 1; }
[[ $(grep '^anytls ' <<<"$opts_no_acme") != *"[已搭建]"* ]] \
  || { echo "已删除的协议不应标注 [已搭建]" >&2; exit 1; }

mkdir -p "$(dirname "$ACME_CERT")"
cp "$SELF_CERT" "$ACME_CERT"
cp "$SELF_KEY" "$ACME_KEY"
printf 'example.com\n' > "$TLS_DOMAIN_FILE"
opts_with_acme=$(deploy_protocol_options)
[[ "$opts_with_acme" == *"xhttp-h3 "* && "$opts_with_acme" == *"ws "* ]] \
  || { echo "有 ACME 证书时应列出 H3 与 WS CDN 协议" >&2; exit 1; }

echo "==> 全部检查通过！"
