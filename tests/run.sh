#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)

echo "==> 1. 语法检查 (bash -n)"
bash -n "$root/rainbow.sh"
bash -n "$root/tests/run.sh"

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

default_host_prefix() { printf 'sg-oracle\n'; }

assert_eq 'h3' "$(node_host_prefix() { printf 'bad.host\n'; }; node_subdomain_label h3 example.com)" \
  "不能用作一级子域名的节点前缀不应拼入域名"
assert_eq 'tunnel' "$(node_host_prefix() { printf 'edge-\n'; }; node_subdomain_label tunnel example.com)" \
  "节点前缀本身无效时，即使拼接后缀后合法也应回退"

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
  "xhttp-h2": {
    core: "xray", type: "xhttp-h2", port: 20007, address: "1.2.3.4", warp: false,
    uuid: "88888888-8888-8888-8888-888888888888", sni: "h2.example.com", path: "/h2path"
  },
  "xhttp-h3": {
    core: "xray", type: "xhttp-h3", port: 20003, address: "1.2.3.4", warp: false,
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
assert_eq "7" "$(jq '.inbounds | length' <<<"$xray_cfg")" "Xray 入站数量"
assert_eq "7" "$(jq '[.inbounds[].port] | unique | length' <<<"$xray_cfg")" "Xray 入站端口应互不冲突"
assert_eq "2" "$(jq '.outbounds | length' <<<"$xray_cfg")" "Xray 含 WARP 出站数量"
assert_eq '["rainbow-tunnel-quick","rainbow-xhttp"]' \
  "$(jq -c '.routing.rules[0].inboundTag | sort' <<<"$xray_cfg")" "Xray WARP 路由标签"
assert_eq "127.0.0.1" \
  "$(jq -r '.inbounds[] | select(.tag=="rainbow-tunnel-quick") | .listen' <<<"$xray_cfg")" "Tunnel 仅监听本机"
assert_eq "::" \
  "$(jq -r '.inbounds[] | select(.tag=="rainbow-tcp") | .listen' <<<"$xray_cfg")" "直连双栈监听"
assert_eq 'vless,xhttp,tls,h2,/h2path' \
  "$(jq -r '.inbounds[] | select(.tag=="rainbow-xhttp-h2") | [.protocol, .streamSettings.network, .streamSettings.security, .streamSettings.tlsSettings.alpn[], .streamSettings.xhttpSettings.path] | join(",")' <<<"$xray_cfg")" "XHTTP H2 入站配置"
assert_eq "$ACME_CERT" \
  "$(jq -r '.inbounds[] | select(.tag=="rainbow-xhttp-h2") | .streamSettings.tlsSettings.certificates[0].certificateFile' <<<"$xray_cfg")" "XHTTP H2 ACME 证书路径"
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

# 「所有节点」按显示标题排序，不按内部键名排序
node_titles=$(
  ui_title() { :; }
  gum() { printf '%s\n' "${!#}"; }
  show_all_nodes | awk -F '  \\[端口: ' 'NF > 1 { print $1 }'
)
expected_titles=$(printf '%s\n' \
  'AnyTLS' 'Hysteria2' 'TUIC' 'VLESS TCP REALITY' \
  'VLESS WS TLS' 'VLESS WS 临时隧道' 'VLESS WS 固定隧道' \
  'VLESS XHTTP H2' 'VLESS XHTTP H3' 'VLESS XHTTP REALITY')
assert_eq "$expected_titles" "$node_titles" "所有节点应按显示标题排序"

# 验证分享链接渲染
uri_xhttp=$(render_node_uri xhttp "$(nodes_read | jq -c '.xhttp')")
[[ "$uri_xhttp" == vless://22222222-2222-2222-2222-222222222222@\[2001:db8::1\]:20002*security=reality*WARP ]] \
  || { echo "XHTTP IPv6+WARP 链接格式异常: $uri_xhttp" >&2; exit 1; }

uri_h2=$(render_node_uri xhttp-h2 "$(nodes_read | jq -c '.["xhttp-h2"]')")
[[ "$uri_h2" == vless://88888888-8888-8888-8888-888888888888@1.2.3.4:20007\?encryption=none\&security=tls\&sni=h2.example.com\&alpn=h2\&type=xhttp\&path=%2Fh2path\&mode=auto#*-H2 ]] \
  || { echo "XHTTP H2 IP 直连链接格式异常: $uri_h2" >&2; exit 1; }

uri_h3=$(render_node_uri xhttp-h3 "$(nodes_read | jq -c '.["xhttp-h3"]')")
[[ "$uri_h3" == vless://33333333-3333-3333-3333-333333333333@1.2.3.4:20003\?encryption=none\&security=tls\&sni=h3.example.com\&alpn=h3\&type=xhttp\&path=%2Fh3path\&mode=auto#* ]] \
  || { echo "XHTTP H3 IP 直连链接格式异常: $uri_h3" >&2; exit 1; }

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
assert_eq "tcp" "$(node_proto xhttp-h2)" "XHTTP-H2 协议传输层为 tcp"
assert_eq "udp" "$(node_proto xhttp-h3)" "XHTTP-H3 协议传输层为 udp"
assert_eq "udp" "$(node_proto hysteria2)" "Hysteria2 协议传输层为 udp"

# 验证依赖 ACME 证书的节点识别与域名覆盖检查（即便旧证书文件不存在也生效）
acme_deps=$(acme_dependent_nodes | sort | paste -sd ',' -)
assert_eq "anytls,ws,xhttp-h2,xhttp-h3" "$acme_deps" "识别依赖 ACME 证书的节点"
acme_domain_covers_nodes "example.com" \
  || { echo "同根域名 example.com 应覆盖现有 ACME 节点" >&2; exit 1; }
if acme_domain_covers_nodes "newdom.org"; then
  echo "不同根域名 newdom.org 不应覆盖使用 example.com 的现有节点" >&2; exit 1
fi

# 验证删除全部 WARP 节点后不再生成 WARP 出站
nodes_delete '["xhttp","tunnel-quick","anytls"]'
assert_eq "1" "$(render_xray_config | jq '.outbounds | length')" "无 WARP 时 Xray 仅保留 direct"
assert_eq "0" "$(render_sing_box_config | jq '(.endpoints // []) | length')" "无 WARP 时 sing-box 不含 endpoint"

# 验证搭建协议列表随 ACME 证书与已搭建状态动态展示
opts_no_acme=$(deploy_protocol_options)
[[ "$opts_no_acme" != *"xhttp-h2"* && "$opts_no_acme" != *"xhttp-h3"* && "$opts_no_acme" != *"ws "* ]] \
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
[[ $(grep '^xhttp-h2 ' <<<"$opts_with_acme") == *"VLESS XHTTP H2"*"[已搭建]"* ]] \
  || { echo "有 ACME 证书时应列出 H2 及其部署状态" >&2; exit 1; }
[[ "$opts_with_acme" == *"xhttp-h3 "* && "$opts_with_acme" == *"ws "* ]] \
  || { echo "有 ACME 证书时应列出 H3 与 WS CDN 协议" >&2; exit 1; }

echo "==> 4. 配置原子应用、编辑回滚与删除失败处理测试"
mkdir -p "$BIN_DIR" "$XRAY_HOME" "$SING_BOX_HOME" "$SYSTEMD_DIR" "$CF_HOME"

MOCK_STATE="$tmp/mock_state"
mkdir -p "$MOCK_STATE"
export MOCK_STATE

cat > "$XRAY_BIN" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == "run" && "${2:-}" == "-test" && "${3:-}" == "-config" ]]; then
  cfg=${4:-}
  printf '%s\n' "$cfg" >> "$MOCK_STATE/xray_checked_paths"
  [[ "$cfg" == *.json ]] || { echo "Xray test config must end with .json: $cfg" >&2; exit 2; }
  [[ ! -f "$MOCK_STATE/xray_check_fail" ]] || { echo "mock xray check fail" >&2; exit 1; }
  exit 0
fi
exit 0
EOF
chmod +x "$XRAY_BIN"

cat > "$SING_BOX_BIN" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == "check" && "${2:-}" == "-c" ]]; then
  cfg=${3:-}
  [[ "$cfg" == *.json ]] || { echo "sing-box check config must end with .json: $cfg" >&2; exit 2; }
  [[ ! -f "$MOCK_STATE/sb_check_fail" ]] || { echo "mock sing-box check fail" >&2; exit 1; }
  exit 0
fi
exit 0
EOF
chmod +x "$SING_BOX_BIN"

cat > "$BIN_DIR/systemctl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$MOCK_STATE/systemctl_calls"
case "${1:-}" in
  is-active)
    [[ ! -f "$MOCK_STATE/service_inactive" ]]
    ;;
  restart)
    svc=${2:-}
    if [[ -f "$MOCK_STATE/restart_fail_once_${svc}" ]]; then
      rm -f "$MOCK_STATE/restart_fail_once_${svc}"
      echo "mock restart fail for $svc" >&2
      exit 1
    fi
    if [[ -f "$MOCK_STATE/restart_fail_always_${svc}" ]]; then
      echo "mock restart always fail for $svc" >&2
      exit 1
    fi
    exit 0
    ;;
  *)
    exit 0
    ;;
esac
EOF
chmod +x "$BIN_DIR/systemctl"

# 初始化一组干净的 Xray + sing-box 节点并首次应用成功
nodes_write '{
  "tcp": {
    "core": "xray", "type": "tcp", "port": 20001, "address": "1.2.3.4", "warp": false,
    "uuid": "11111111-1111-1111-1111-111111111111", "sni": "www.kernel.org",
    "private_key": "priv1", "public_key": "pub1", "short_id": "a1b2c3d4"
  },
  "tunnel-quick": {
    "core": "xray", "type": "tunnel-quick", "port": 20005, "address": "demo.trycloudflare.com", "warp": false,
    "uuid": "55555555-5555-5555-5555-555555555555", "sni": "demo.trycloudflare.com", "path": "/qt",
    "decryption": "none", "encryption": "none", "preferred_address": ""
  },
  "tuic": {
    "core": "sing-box", "type": "tuic", "port": 30001, "address": "1.2.3.4", "warp": false,
    "uuid": "77777777-7777-7777-7777-777777777777", "password": "pw1", "sni": "rainbow.local",
    "tls_mode": "self", "cert_sha256": ""
  }
}'
apply_core xray >/dev/null
apply_core sing-box >/dev/null
assert_eq "20001" "$(jq -r '.inbounds[] | select(.tag=="rainbow-tcp") | .port' "$XRAY_CONFIG")" "初始 Xray 配置写入成功"
assert_eq "30001" "$(jq -r '.inbounds[] | select(.tag=="rainbow-tuic") | .listen_port' "$SING_BOX_CONFIG")" "初始 sing-box 配置写入成功"
checked_path=$(tail -n 1 "$MOCK_STATE/xray_checked_paths")
[[ "$checked_path" != "$XRAY_CONFIG" ]] \
  || { echo "apply_core 应先校验临时配置文件，而不是直接校验正式配置" >&2; exit 1; }

# 4.1 编辑节点校验失败：nodes.json 和 Xray 正式配置都应保持旧版本
orig_tcp=$(nodes_read | jq -c '.tcp')
bad_tcp=$(jq -c '.port = 29999' <<<"$orig_tcp")
touch "$MOCK_STATE/xray_check_fail"
: > "$MOCK_STATE/systemctl_calls"
if save_and_apply_node tcp xray "$bad_tcp" "$orig_tcp" 2>/dev/null; then
  echo "校验失败时 save_and_apply_node 不应返回成功" >&2; exit 1
fi
rm -f "$MOCK_STATE/xray_check_fail"
assert_eq "20001" "$(nodes_read | jq -r '.tcp.port')" "校验失败后 nodes.json 应回滚"
assert_eq "20001" "$(jq -r '.inbounds[] | select(.tag=="rainbow-tcp") | .port' "$XRAY_CONFIG")" "校验失败后正式配置不得被新配置覆盖"
[[ ! -s "$MOCK_STATE/systemctl_calls" ]] \
  || { echo "校验失败时不应触发 systemctl restart" >&2; exit 1; }

# 4.2 编辑节点重启失败：nodes.json、正式配置回滚，并重新拉起原服务
bad_tcp2=$(jq -c '.port = 29998' <<<"$orig_tcp")
touch "$MOCK_STATE/restart_fail_once_${XRAY_SERVICE}"
: > "$MOCK_STATE/systemctl_calls"
if save_and_apply_node tcp xray "$bad_tcp2" "$orig_tcp" >/dev/null 2>&1; then
  echo "重启失败时 save_and_apply_node 不应返回成功" >&2; exit 1
fi
assert_eq "20001" "$(nodes_read | jq -r '.tcp.port')" "重启失败后 nodes.json 应回滚"
assert_eq "20001" "$(jq -r '.inbounds[] | select(.tag=="rainbow-tcp") | .port' "$XRAY_CONFIG")" "重启失败后 Xray config.json 应回滚为旧配置"
restart_count=$(grep -c "^restart ${XRAY_SERVICE}$" "$MOCK_STATE/systemctl_calls")
assert_eq "2" "$restart_count" "重启失败后应使用恢复的旧配置再次重启原服务"

# 4.3 删除节点应用失败：必须返回失败、回滚配置，且不能提前删除 tunnel 服务文件
printf '[Unit]\nDescription=mock\n' > "$SYSTEMD_DIR/${CF_QUICK_SERVICE}.service"
printf 'mock log\n' > "$CF_QUICK_LOG"
touch "$MOCK_STATE/xray_check_fail"
if remove_nodes_by_keys "tunnel-quick" >/dev/null 2>&1; then
  echo "内核应用失败时 remove_nodes_by_keys 不应返回成功" >&2; exit 1
fi
rm -f "$MOCK_STATE/xray_check_fail"
assert_eq "true" "$(nodes_read | jq 'has("tunnel-quick")')" "删除失败后 nodes.json 应恢复 tunnel-quick"
assert_eq "20005" "$(jq -r '.inbounds[] | select(.tag=="rainbow-tunnel-quick") | .port' "$XRAY_CONFIG")" "删除失败后 Xray 配置应保留 tunnel-quick"
[[ -f "$SYSTEMD_DIR/${CF_QUICK_SERVICE}.service" ]] \
  || { echo "删除失败后不应移除 tunnel-quick systemd 服务文件" >&2; exit 1; }

# 4.4 跨内核删除（Xray 成功、sing-box 失败）：应回滚 nodes.json 与 Xray 配置
touch "$MOCK_STATE/sb_check_fail"
if remove_nodes_by_keys $'tcp\ntuic' >/dev/null 2>&1; then
  echo "sing-box 失败时跨内核删除不应返回成功" >&2; exit 1
fi
rm -f "$MOCK_STATE/sb_check_fail"
assert_eq "true" "$(nodes_read | jq 'has("tcp") and has("tuic")')" "跨内核删除失败后 nodes.json 应全部恢复"
assert_eq "20001" "$(jq -r '.inbounds[] | select(.tag=="rainbow-tcp") | .port' "$XRAY_CONFIG")" "跨内核删除失败后已应用的 Xray 配置也应回滚"

# 4.5 删除成功路径：正确更新配置并清理 tunnel 服务文件
remove_nodes_by_keys "tunnel-quick" >/dev/null
assert_eq "false" "$(nodes_read | jq 'has("tunnel-quick")')" "删除成功后 nodes.json 不再包含 tunnel-quick"
assert_eq "1" "$(jq '.inbounds | length' "$XRAY_CONFIG")" "删除成功后 Xray 配置已移除 tunnel-quick"
[[ ! -f "$SYSTEMD_DIR/${CF_QUICK_SERVICE}.service" ]] \
  || { echo "删除成功后应清理 tunnel-quick systemd 服务文件" >&2; exit 1; }

# 4.6 多选部署中途按 Esc 取消：不得提前写入前面已生成的节点记录
nodes_write '{}'
printf '[Unit]\nDescription=mock\n' > "$SYSTEMD_DIR/${XRAY_SERVICE}.service"
cat > "$XRAY_BIN" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  x25519) printf 'PrivateKey: priv_mock\nPassword: pub_mock\n' ;;
  uuid)   printf 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa\n' ;;
  *)      exit 0 ;;
esac
EOF
chmod +x "$XRAY_BIN"
cat > "$BIN_DIR/gum" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  style)   exit 0 ;;
  choose)  printf 'tcp | mock\nws | mock\n' ;;
  confirm) exit 1 ;;
  input)   exit 130 ;;
  *)       exit 0 ;;
esac
EOF
chmod +x "$BIN_DIR/gum"
PUBLIC_IPV4="1.2.3.4"
detect_reality_sni() { printf 'www.kernel.org\n'; }
deploy_nodes_interactive >/dev/null 2>&1
assert_eq "{}" "$(nodes_read | jq -c .)" "多选部署中途取消后 nodes.json 不应残留未部署的 tcp 记录"

# 4.7 编辑临时隧道改端口但隧道服务重启失败：应回滚 nodes.json、Xray 配置与隧道服务文件
nodes_write '{
  "tunnel-quick": {
    "core": "xray", "type": "tunnel-quick", "port": 20005, "address": "demo.trycloudflare.com", "warp": false,
    "uuid": "55555555-5555-5555-5555-555555555555", "sni": "demo.trycloudflare.com", "path": "/qt",
    "decryption": "none", "encryption": "none", "preferred_address": ""
  }
}'
printf '#!/usr/bin/env bash\nexit 0\n' > "$CF_BIN"
chmod +x "$CF_BIN"
apply_core xray >/dev/null
printf '[Service]\nExecStart=%s tunnel --url http://127.0.0.1:20005\n' "$CF_BIN" \
  > "$SYSTEMD_DIR/${CF_QUICK_SERVICE}.service"
orig_qt=$(nodes_read | jq -c '.["tunnel-quick"]')
new_qt=$(jq -c '.port = 20099' <<<"$orig_qt")
touch "$MOCK_STATE/restart_fail_once_${CF_QUICK_SERVICE}"
if save_and_apply_node "tunnel-quick" xray "$new_qt" "$orig_qt" >/dev/null 2>&1; then
  echo "临时隧道重启失败时 save_and_apply_node 不应返回成功" >&2; exit 1
fi
assert_eq "20005" "$(nodes_read | jq -r '.["tunnel-quick"].port')" "临时隧道重启失败后 nodes.json 应回滚旧端口"
assert_eq "20005" "$(jq -r '.inbounds[] | select(.tag=="rainbow-tunnel-quick") | .port' "$XRAY_CONFIG")" "临时隧道重启失败后 Xray 配置应回滚旧端口"
grep -q '127\.0\.0\.1:20005' "$SYSTEMD_DIR/${CF_QUICK_SERVICE}.service" \
  || { echo "临时隧道重启失败后 systemd 服务文件应恢复旧端口 20005" >&2; exit 1; }

# 4.8 自动续期后服务重启失败：acme_renew 必须返回非零，不得误报成功
mkdir -p "$ACME_HOME" "$ACME_DATA/certificates"
printf '#!/usr/bin/env bash\nexit 0\n' > "$LEGO_BIN"
chmod +x "$LEGO_BIN"
printf 'mock-token\n' > "$ACME_TOKEN_FILE"
printf 'example.com\n' > "$TLS_DOMAIN_FILE"
printf 'old-cert\n' > "$ACME_CERT"
printf 'old-key\n' > "$ACME_KEY"
printf 'new-cert\n' > "$ACME_DATA/certificates/example.com.crt"
printf 'new-key\n' > "$ACME_DATA/certificates/example.com.key"
touch "$MOCK_STATE/restart_fail_once_${XRAY_SERVICE}"
if acme_renew >/dev/null 2>&1; then
  echo "续期后服务重启失败时 acme_renew 不应返回成功" >&2; exit 1
fi
rm -f "$MOCK_STATE/restart_fail_once_${XRAY_SERVICE}"

# 4.9 单独部署 XHTTP-H3：默认连接地址应为公网 IP，SNI 保持 ACME 子域名；手动填域名时提示确认 DNS 解析
is_ip_address "1.2.3.4" || { echo "IPv4 应识别为 IP 地址" >&2; exit 1; }
is_ip_address "2001:db8::1" || { echo "IPv6 应识别为 IP 地址" >&2; exit 1; }
is_ip_address "[2001:db8::1]" || { echo "带括号 IPv6 应识别为 IP 地址" >&2; exit 1; }
if is_ip_address "edge.example.net"; then
  echo "域名不应识别为 IP 地址" >&2; exit 1
fi

nodes_write '{}'
cp "$SELF_CERT" "$ACME_CERT"
cp "$SELF_KEY" "$ACME_KEY"
printf 'example.com\n' > "$TLS_DOMAIN_FILE"
cat > "$BIN_DIR/gum" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  style)   exit 0 ;;
  choose)  printf 'xhttp-h3 | mock\n' ;;
  confirm) exit 1 ;;
  *)       exit 0 ;;
esac
EOF
chmod +x "$BIN_DIR/gum"
PUBLIC_IPV6="2001:db8::1"
h3_ip_out=$(deploy_nodes_interactive </dev/null 2>&1)
PUBLIC_IPV6=""
assert_eq "1.2.3.4" "$(nodes_read | jq -r '.["xhttp-h3"].address')" "XHTTP-H3 默认连接地址应为公网 IP"
assert_eq "sg-oracle-h3.example.com" "$(nodes_read | jq -r '.["xhttp-h3"].sni')" "XHTTP-H3 TLS SNI 应使用节点前缀加 -h3"
[[ "$h3_ip_out" == *"已默认直连 IP（1.2.3.4），无需配置 DNS 解析"* ]] \
  || { echo "XHTTP-H3 使用 IP 时应提示直连无需 DNS 解析: $h3_ip_out" >&2; exit 1; }

# 4.9b 未检测到公网 IPv4 时手动输入域名，提示应改为提醒确认 DNS 解析
nodes_write '{}'
PUBLIC_IPV4=""
cat > "$BIN_DIR/gum" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  style)   exit 0 ;;
  choose)  printf 'xhttp-h3 | mock\n' ;;
  confirm) exit 1 ;;
  input)   printf 'edge.example.net\n' ;;
  *)       exit 0 ;;
esac
EOF
chmod +x "$BIN_DIR/gum"
h3_dom_out=$(deploy_nodes_interactive </dev/null 2>&1)
PUBLIC_IPV4="1.2.3.4"
assert_eq "edge.example.net" "$(nodes_read | jq -r '.["xhttp-h3"].address')" "手动填域名时 XHTTP-H3 连接地址应为该域名"
assert_eq "sg-oracle-h3.example.com" "$(nodes_read | jq -r '.["xhttp-h3"].sni')" "手动填连接域名不应改动 XHTTP-H3 的 ACME SNI"
[[ "$h3_dom_out" == *"请确认 edge.example.net 已解析到服务器 IP"* && "$h3_dom_out" != *"无需配置 DNS 解析"* ]] \
  || { echo "XHTTP-H3 手动填域名时应提醒确认 DNS 解析: $h3_dom_out" >&2; exit 1; }

# 4.10 编辑 XHTTP-H3 菜单回归测试：连接地址与 TLS 域名互不悄悄联动覆盖
nodes_write "$(nodes_read | jq '.["xhttp-h3"] |= (.address = "1.2.3.4" | .sni = "sg-oracle-cdn.example.com")')"
cat > "$BIN_DIR/gum" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
pop_line() {
  local f=$1 line
  IFS= read -r line < "$f"
  tail -n +2 "$f" > "${f}.tmp"
  mv "${f}.tmp" "$f"
  printf '%s\n' "$line"
}
case "${1:-}" in
  style)  exit 0 ;;
  choose) pop_line "$MOCK_STATE/gum_choose_queue" ;;
  input)  pop_line "$MOCK_STATE/gum_input_queue" ;;
  *)      exit 0 ;;
esac
EOF
chmod +x "$BIN_DIR/gum"

# 4.10a 先将连接地址改为 edge.example.com，再改 TLS 域名为 tls.example.com，连接地址应保留 edge.example.com
printf '%s\n' \
  "xhttp-h3  |  VLESS XHTTP H3" \
  "连接地址         : 1.2.3.4" \
  "TLS 域名         : sg-oracle-cdn.example.com" \
  "保存并应用" > "$MOCK_STATE/gum_choose_queue"
printf '%s\n' \
  "edge.example.com" \
  "tls.example.com" > "$MOCK_STATE/gum_input_queue"
manage_edit_node </dev/null >/dev/null 2>&1
assert_eq "edge.example.com" "$(nodes_read | jq -r '.["xhttp-h3"].address')" "改 TLS 域名后连接地址应保留 edge.example.com"
assert_eq "tls.example.com" "$(nodes_read | jq -r '.["xhttp-h3"].sni')" "TLS 域名应更新为 tls.example.com"

# 4.10b 当连接地址恰好等于 SNI 时，只改 TLS 域名仍不得改动连接地址
nodes_write "$(nodes_read | jq '.["xhttp-h3"].sni = "edge.example.com"')"
printf '%s\n' \
  "xhttp-h3  |  VLESS XHTTP H3" \
  "TLS 域名         : edge.example.com" \
  "保存并应用" > "$MOCK_STATE/gum_choose_queue"
printf '%s\n' \
  "cert.example.com" > "$MOCK_STATE/gum_input_queue"
manage_edit_node </dev/null >/dev/null 2>&1
assert_eq "edge.example.com" "$(nodes_read | jq -r '.["xhttp-h3"].address')" "地址恰好等于 SNI 时改 TLS 域名不得改动连接地址"
assert_eq "cert.example.com" "$(nodes_read | jq -r '.["xhttp-h3"].sni')" "TLS 域名应更新为 cert.example.com"

# 4.10c 再将连接地址改为另一 ACME 子域名 edge2.example.com，不得悄悄覆盖已设定的 TLS 域名
printf '%s\n' \
  "xhttp-h3  |  VLESS XHTTP H3" \
  "连接地址         : edge.example.com" \
  "保存并应用" > "$MOCK_STATE/gum_choose_queue"
printf '%s\n' \
  "edge2.example.com" > "$MOCK_STATE/gum_input_queue"
manage_edit_node </dev/null >/dev/null 2>&1
assert_eq "edge2.example.com" "$(nodes_read | jq -r '.["xhttp-h3"].address')" "连接地址应更新为 edge2.example.com"
assert_eq "cert.example.com" "$(nodes_read | jq -r '.["xhttp-h3"].sni')" "改连接地址不得悄悄覆盖已设定的 TLS 域名"

# 4.11 地址格式校验：IPv4 / IPv6 / 方括号 / 域名 / 纯数字点分串
for v in "0.0.0.0" "1.2.3.4" "255.255.255.255"; do
  valid_ipv4 "$v" || { echo "合法 IPv4 应通过校验: $v" >&2; exit 1; }
  valid_address "$v" || { echo "合法 IPv4 应通过 valid_address: $v" >&2; exit 1; }
done
for v in "256.0.0.1" "01.2.3.4" "00.0.0.0" "1.2.3" "1.2.3.4.5" "1.2.3.4:443" "[1.2.3.4]" ""; do
  if valid_ipv4 "$v"; then
    echo "非法 IPv4 不应通过 valid_ipv4: $v" >&2; exit 1
  fi
  if valid_address "$v"; then
    echo "非法 IPv4/纯数字点分串不应通过 valid_address: $v" >&2; exit 1
  fi
done

for v in "::" "::1" "1::" "2001:db8::1" "[2001:db8::1]" "[::1]" \
  "1:2:3:4:5:6:7:8" "1:2:3:4:5:6::8" "1:2:3:4:5:6:7::" \
  "::192.0.2.1" "::ffff:192.0.2.1" "[::ffff:192.0.2.1]" \
  "64:ff9b::192.0.2.1" "0:0:0:0:0:ffff:192.0.2.1" "1:2:3:4:5::192.0.2.1"; do
  valid_ipv6 "$v" || { echo "合法 IPv6 应通过校验: $v" >&2; exit 1; }
  valid_address "$v" || { echo "合法 IPv6 应通过 valid_address: $v" >&2; exit 1; }
done
for v in "2001:db8:1" "[2001:db8:1]" "[2001:db8::1]:443" "[[2001:db8::1]]" \
  "[2001:db8::1" "2001:db8::1]" "2001::db8::1" ":::" "1:::2" \
  ":2001:db8::1" "2001:db8::1:" "1:2:3:4:5:6:7::8" "1:2:3:4:5:6:7:8:9" \
  "1:2:3:4:5:6::192.0.2.1" "1:2:3:4:5:6:7:192.0.2.1" "192.0.2.1::" \
  "::ffff:256.0.2.1" "::ffff:01.0.2.1" "12345::1" "fe80::1%eth0"; do
  if valid_ipv6 "$v"; then
    echo "非法 IPv6 不应通过 valid_ipv6: $v" >&2; exit 1
  fi
  if valid_address "$v"; then
    echo "非法 IPv6 不应通过 valid_address: $v" >&2; exit 1
  fi
done

for v in "edge.example.net" "h3.example.com" "1.2.3.4.nip.io" "xn--bcher-kva.xn--p1ai"; do
  valid_address "$v" || { echo "合法域名应通过 valid_address: $v" >&2; exit 1; }
done
for v in "edge.example.net:443" "https://edge.example.net" "edge.example.net/path" "foo.123" "-a.example.com"; do
  if valid_address "$v"; then
    echo "非法域名不应通过 valid_address: $v" >&2; exit 1
  fi
done

# 4.12 公网地址探测：按地址族请求，跳过请求失败或内容无效的来源
cat > "$BIN_DIR/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
url=${!#}
mode=$(cat "$MOCK_STATE/curl_mode")
printf '%s %s\n' "$1" "$url" >> "$MOCK_STATE/curl_calls"
case "$mode:$1:$url" in
  fallback:-4:*api.ipify.org*)     printf '198.51.100.1'; exit 18 ;;
  fallback:-4:*ipv4.icanhazip.com*) printf '198.51.\n100.2\n' ;;
  fallback:-4:*ifconfig.me*)        printf ' 198.51.100.10\r\n' ;;
  fallback:-6:*api6.ipify.org*)     printf '2001:db8:1\n' ;;
  fallback:-6:*ipv6.icanhazip.com*) printf '2001:db8::10\n' ;;
  menu:-4:*api.ipify.org*)          printf '198.51.100.10\n' ;;
  menu:-6:*api6.ipify.org*)         printf '2001:db8::10\n' ;;
  *)                              exit 1 ;;
esac
EOF
chmod +x "$BIN_DIR/curl"

printf 'fallback\n' > "$MOCK_STATE/curl_mode"
probe_public_addresses
assert_eq "198.51.100.10" "$PUBLIC_IPV4" "IPv4 应跳过失败响应和被换行拆断的地址"
assert_eq "2001:db8::10" "$PUBLIC_IPV6" "IPv6 应跳过不合法地址"

printf 'allbad\n' > "$MOCK_STATE/curl_mode"
probe_public_addresses
assert_eq "" "$PUBLIC_IPV4" "IPv4 探测失败时不得保留旧结果"
assert_eq "" "$PUBLIC_IPV6" "IPv6 探测失败时不得保留旧结果"
strip_ansi_out() {
  sed $'s/\033\\[[0-9;]*m//g'
}

missing_out=$(gum() { printf '%s\n' "${!#}"; }; show_status_bar | strip_ansi_out)
[[ "$missing_out" == *"IPv4   未探测到"* && "$missing_out" == *"IPv6   未探测到"* ]] \
  || { echo "主菜单应标注未探测到的地址: $missing_out" >&2; exit 1; }

# 启动时探测一次，首次引导和主菜单重复绘制都使用同一份结果
nodes_write '{}'
printf 'menu\n' > "$MOCK_STATE/curl_mode"
: > "$MOCK_STATE/curl_calls"
menu_out=$(
  require_root() { :; }
  ensure_base_deps() { :; }
  ensure_gum() { :; }
  install_rb_command() { :; }
  ui_title() { :; }
  ui_confirm() { return 0; }
  onboarding_wizard() { printf 'onboarding: %s %s\n' "$PUBLIC_IPV4" "$PUBLIC_IPV6"; }
  gum() { printf '%s\n' "${!#}"; }
  ui_choose() {
    if [[ -f "$MOCK_STATE/menu_seen" ]]; then
      printf '退出\n'
    else
      touch "$MOCK_STATE/menu_seen"
      printf '查看所有节点\n'
    fi
  }
  main_menu </dev/null
)
menu_out_plain=$(printf '%s\n' "$menu_out" | strip_ansi_out)
[[ "$menu_out_plain" == *"IPv4   198.51.100.10"* && "$menu_out_plain" == *"IPv6   2001:db8::10"* ]] \
  || { echo "主菜单应展示探测到的两种地址: $menu_out_plain" >&2; exit 1; }
[[ "$menu_out" == *"onboarding: 198.51.100.10 2001:db8::10"* ]] \
  || { echo "首次引导应复用启动时的地址: $menu_out" >&2; exit 1; }
assert_eq "2" "$(awk 'END {print NR}' "$MOCK_STATE/curl_calls")" "多次展示菜单不应重复探测"
: > "$MOCK_STATE/curl_calls"

# 4.13 创建与编辑节点手填连接地址：非法格式提示重填，取消不保存，合法带方括号 IPv6 可保存并正确生成链接
cat > "$BIN_DIR/gum" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
pop_line() {
  local f=$1 line
  IFS= read -r line < "$f"
  tail -n +2 "$f" > "${f}.tmp"
  mv "${f}.tmp" "$f"
  if [[ "$line" == "__ESC__" ]]; then
    exit 130
  fi
  printf '%s\n' "$line"
}
case "${1:-}" in
  style)   exit 0 ;;
  confirm) exit 1 ;;
  choose)  pop_line "$MOCK_STATE/gum_choose_queue" ;;
  input)
    printf '%s\n' "$*" >> "$MOCK_STATE/gum_inputs"
    pop_line "$MOCK_STATE/gum_input_queue"
    ;;
  *)       exit 0 ;;
esac
EOF
chmod +x "$BIN_DIR/gum"

# 4.13a 只有 IPv6 时作为可编辑建议，重填非法地址后可保存带方括号的 IPv6
nodes_write '{}'
PUBLIC_IPV4=""
PUBLIC_IPV6="2001:db8::1"
printf '%s\n' "xhttp-h3 | mock" > "$MOCK_STATE/gum_choose_queue"
printf '%s\n' \
  "2001:db8:1" \
  "edge.example.net:443" \
  "256.0.0.1" \
  "[2001:db8::1]" > "$MOCK_STATE/gum_input_queue"
deploy_nodes_interactive </dev/null >/dev/null 2>&1
[[ $(head -n 1 "$MOCK_STATE/gum_inputs") == *"--value 2001:db8::1" ]] \
  || { echo "查不到 IPv4 时应复用已探测的 IPv6 作为可编辑建议" >&2; exit 1; }
assert_eq "[2001:db8::1]" "$(nodes_read | jq -r '.["xhttp-h3"].address')" "创建阶段应拒绝非法地址并接受带方括号 IPv6"
uri_h3_v6=$(render_node_uri xhttp-h3 "$(nodes_read | jq -c '.["xhttp-h3"]')")
[[ "$uri_h3_v6" == vless://*@\[2001:db8::1\]:* ]] \
  || { echo "带方括号 IPv6 分享链接格式异常: $uri_h3_v6" >&2; exit 1; }

# 4.13b 编辑阶段：输入非法地址后按 Esc 取消，原地址不得被改写
printf '%s\n' \
  "xhttp-h3  |  VLESS XHTTP H3" \
  "连接地址         : [2001:db8::1]" \
  "保存并应用" > "$MOCK_STATE/gum_choose_queue"
printf '%s\n' \
  "2001:db8:1" \
  "edge.example.net:443" \
  "__ESC__" > "$MOCK_STATE/gum_input_queue"
manage_edit_node </dev/null >/dev/null 2>&1
assert_eq "[2001:db8::1]" "$(nodes_read | jq -r '.["xhttp-h3"].address')" "编辑阶段输入非法地址后取消不得修改原地址"

# 4.13c 编辑阶段：优选域名/IP 同样拒绝非法地址并在修正后保存
nodes_write '{
  "ws": {
    "core": "xray", "type": "ws", "port": 20004, "client_port": 443,
    "address": "cdn.example.com", "warp": false,
    "uuid": "44444444-4444-4444-4444-444444444444", "sni": "cdn.example.com",
    "path": "/wspath", "decryption": "none", "encryption": "none", "preferred_address": ""
  }
}'
printf '%s\n' \
  "ws  |  VLESS WS TLS" \
  "优选域名/IP      : （默认域名）" \
  "保存并应用" > "$MOCK_STATE/gum_choose_queue"
printf '%s\n' \
  "edge.example.net:443" \
  "2001:db8::1" > "$MOCK_STATE/gum_input_queue"
manage_edit_node </dev/null >/dev/null 2>&1
assert_eq "2001:db8::1" "$(nodes_read | jq -r '.ws.preferred_address')" "优选域名/IP 应拒绝带端口地址并接受合法 IPv6"
assert_eq "2001:db8::1" "$(nodes_read | jq -r '.ws.address')" "优选域名/IP 更新后应同步写入 address"
[[ ! -s "$MOCK_STATE/curl_calls" ]] \
  || { echo "搭建与编辑不应重新探测公网地址" >&2; exit 1; }

# 4.13d WS CDN 和固定隧道预填节点专属子域名
nodes_write '{}'
: > "$MOCK_STATE/gum_inputs"
printf '%s\n' 'ws | mock' > "$MOCK_STATE/gum_choose_queue"
printf '%s\n' 'sg-oracle-ws' '' > "$MOCK_STATE/gum_input_queue"
deploy_nodes_interactive </dev/null >/dev/null 2>&1
printf '%s\n' 'tunnel-named | mock' > "$MOCK_STATE/gum_choose_queue"
printf '%s\n' 'sg-oracle-tunnel.example.com' 'mock-token' '' > "$MOCK_STATE/gum_input_queue"
deploy_nodes_interactive </dev/null >/dev/null 2>&1
grep -Fq -- '--value sg-oracle-ws' "$MOCK_STATE/gum_inputs" \
  || { echo "WS CDN 应预填节点前缀加 -ws" >&2; exit 1; }
grep -Fq -- '--value sg-oracle-tunnel.example.com' "$MOCK_STATE/gum_inputs" \
  || { echo "固定隧道应预填含节点前缀的完整域名" >&2; exit 1; }
assert_eq 'sg-oracle-ws.example.com,sg-oracle-tunnel.example.com' \
  "$(nodes_read | jq -r '[.ws.sni, .["tunnel-named"].sni] | join(",")')" "WS CDN 和固定隧道应保存各自的 SNI"

# 4.14 主面板状态卡片：内核三态、节点摘要（含超限截断）、证书状态与自适应分隔线
cat > "$BIN_DIR/systemctl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == "is-active" ]]; then
  svc=${!#}
  [[ "$svc" == "rainbow-xray" ]]
  exit $?
fi
exit 0
EOF
chmod +x "$BIN_DIR/systemctl"

# 4.14a Xray 运行中 + sing-box 已停止 + 3 节点 + ACME 有效证书 + 长 IPv6
nodes_write '{"tcp":{"core":"xray","type":"tcp","port":20001},"xhttp":{"core":"xray","type":"xhttp","port":20002},"ws":{"core":"xray","type":"ws","port":20004}}'
PUBLIC_IPV4="198.51.100.10"
PUBLIC_IPV6="2001:0db8:85a3:0000:0000:8a2e:0370:7334"
status_card=$(gum() { printf '%s\n' "${!#}"; }; show_status_bar | strip_ansi_out)
[[ "$status_card" == *"核心   ● Xray 运行中   ● sing-box 已停止"* ]] \
  || { echo "主面板应区分运行中与已停止内核: $status_card" >&2; exit 1; }
[[ "$status_card" == *"节点   3 个 (TCP · WS · XHTTP)"* ]] \
  || { echo "主面板应列出已搭节点协议摘要: $status_card" >&2; exit 1; }
[[ "$status_card" == *"证书   ● example.com"* ]] \
  || { echo "主面板应展示有效 ACME 域名: $status_card" >&2; exit 1; }
divider_line=$(grep '^─' <<<"$status_card")
assert_eq "46" "$(printf '%s' "$divider_line" | status_bar_width)" "分隔线应自适应长 IPv6 行宽 (46 列)"

# 4.14b 超过 4 个节点时自动省略尾部协议并标注「等」
nodes_write '{"tcp":{},"xhttp":{},"xhttp-h3":{},"ws":{},"tuic":{},"hysteria2":{}}'
PUBLIC_IPV6=""
status_many=$(gum() { printf '%s\n' "${!#}"; }; show_status_bar | strip_ansi_out)
[[ "$status_many" == *"节点   6 个 (HY2 · TCP · TUIC · WS 等)"* ]] \
  || { echo "主面板节点超过 4 个时应自动截断并标注等: $status_many" >&2; exit 1; }
divider_min=$(grep '^─' <<<"$status_many")
assert_eq "44" "$(printf '%s' "$divider_min" | status_bar_width)" "内容较窄时分隔线应保持最小宽度 44 列"

# 4.15 H2、H3、REALITY 可同时搭建；移除 ACME 只清理依赖证书的节点
nodes_write '{}'
PUBLIC_IPV4='198.51.100.10'
h2_deploy_out=$(
  gum() {
    if [[ "$1" == choose ]]; then
      printf '%s\n' 'xhttp-h2 | mock' 'xhttp-h3 | mock' 'tcp | mock'
    elif [[ "$1" == confirm ]]; then
      return 1
    fi
  }
  deploy_nodes_interactive </dev/null
)
assert_eq '198.51.100.10,sg-oracle-h2.example.com' \
  "$(nodes_read | jq -r '.["xhttp-h2"] | [.address, .sni] | join(",")')" "H2 复用公网 IP，SNI 使用节点前缀加 -h2"
h2_port=$(nodes_read | jq -r '.["xhttp-h2"].port')
h3_port=$(nodes_read | jq -r '.["xhttp-h3"].port')
[[ "$h2_deploy_out" == *"TCP 端口 $h2_port"* && "$h2_deploy_out" == *"UDP 端口 $h3_port"* ]] \
  || { echo "H2/H3 应分别提示放行 TCP/UDP 端口" >&2; exit 1; }
assert_eq '["h2","h3"]' "$(jq -c '[.inbounds[] | .streamSettings.tlsSettings.alpn[]?]' "$XRAY_CONFIG")" "H2/H3 应同时使用各自的 ALPN"
if (nodes_read() { printf '%s\n' '{"xhttp-h2":{"sni":"h2.example.com"}}'; }; acme_domain_covers_nodes "newdom.org"); then
  echo "仅有 H2 节点时也必须拒绝更换到不覆盖其 SNI 的证书域名" >&2; exit 1
fi
printf '%s\n' 'xhttp-h2 | mock' 'TLS 域名' 'TLS 域名' '保存并应用' > "$MOCK_STATE/gum_choose_queue"
printf '%s\n' 'h2.other.net' 'deep.h2.example.com' > "$MOCK_STATE/gum_input_queue"
h2_edit_out=$(manage_edit_node </dev/null 2>&1)
[[ "$h2_edit_out" == *"TLS 域名不受当前 ACME 证书覆盖：h2.other.net"* &&
   "$h2_edit_out" == *"TLS 域名不受当前 ACME 证书覆盖：deep.h2.example.com"* ]] \
  || { echo "H2 编辑应拒绝证书覆盖范围外的 SNI: $h2_edit_out" >&2; exit 1; }
assert_eq 'sg-oracle-h2.example.com' "$(nodes_read | jq -r '.["xhttp-h2"].sni')" "非法 H2 SNI 不得保存"
printf '%s\n' 'xhttp-h2 | mock' 'TLS 域名' '保存并应用' > "$MOCK_STATE/gum_choose_queue"
printf '%s\n' 'Alt.Example.com' > "$MOCK_STATE/gum_input_queue"
manage_edit_node </dev/null >/dev/null 2>&1
assert_eq '198.51.100.10,alt.example.com' \
  "$(nodes_read | jq -r '.["xhttp-h2"] | [.address, .sni] | join(",")')" "H2 可改为证书覆盖的 SNI，连接地址保持独立"
(
  gum() { :; }
  ui_confirm() { return 0; }
  ui_choose() {
    if [[ -f "$TLS_DOMAIN_FILE" ]]; then printf '移除 ACME 证书\n'; else printf '返回主菜单\n'; fi
  }
  manage_tls </dev/null
) >/dev/null
assert_eq '["tcp"]' "$(nodes_read | jq -c 'keys')" "移除 ACME 应清理 H2 和 H3，并保留 REALITY"
assert_eq '["rainbow-tcp"]' "$(jq -c '[.inbounds[].tag]' "$XRAY_CONFIG")" "移除 ACME 后 Xray 不应仍引用证书"

# 4.16 0 节点 + 未装内核 + 未配置证书
nodes_write '{}'
rm -f "$XRAY_BIN" "$SING_BOX_BIN" "$ACME_CERT" "$ACME_KEY" "$TLS_DOMAIN_FILE"
status_empty=$(gum() { printf '%s\n' "${!#}"; }; show_status_bar | strip_ansi_out)
[[ "$status_empty" == *"核心   ○ Xray 未装   ○ sing-box 未装"* ]] \
  || { echo "未装内核应显示 ○ 未装: $status_empty" >&2; exit 1; }
[[ "$status_empty" == *"节点   0 个"* && "$status_empty" != *"节点   0 个 ("* ]] \
  || { echo "0 节点不应出现空括号: $status_empty" >&2; exit 1; }
[[ "$status_empty" == *"证书   ○ 未配置"* ]] \
  || { echo "未配置 ACME 应显示 ○ 未配置: $status_empty" >&2; exit 1; }

# 4.17 节点前缀：默认主机名展示、交互菜单修改与恢复默认、链接与子域名联动
(
  ui_title() { :; }
  ui_pause() { :; }
  gum() {
    case "${1:-}" in
      style) printf '%s\n' "${!#}" ;;
      choose)
        local line
        IFS= read -r line < "$MOCK_STATE/prefix_choose_queue"
        tail -n +2 "$MOCK_STATE/prefix_choose_queue" > "$MOCK_STATE/prefix_choose_queue.tmp"
        mv "$MOCK_STATE/prefix_choose_queue.tmp" "$MOCK_STATE/prefix_choose_queue"
        printf '%s\n' "$line"
        ;;
      input)
        local line
        IFS= read -r line < "$MOCK_STATE/prefix_input_queue"
        tail -n +2 "$MOCK_STATE/prefix_input_queue" > "$MOCK_STATE/prefix_input_queue.tmp"
        mv "$MOCK_STATE/prefix_input_queue.tmp" "$MOCK_STATE/prefix_input_queue"
        printf '%s\n' "$line"
        ;;
    esac
  }

  assert_eq "sg-oracle" "$(node_host_prefix)" "未自定义时节点前缀应默认为主机名"
  default_panel=$(show_status_bar | strip_ansi_out)
  [[ "$default_panel" == *"前缀   sg-oracle (默认)"* ]] \
    || { echo "默认主面板应展示主机名前缀及默认标识: $default_panel" >&2; exit 1; }

  # 通过菜单修改为自定义前缀（含前后空格），并测试空白输入不覆盖
  printf '%s\n' "修改节点前缀" "修改节点前缀" "返回主菜单" > "$MOCK_STATE/prefix_choose_queue"
  printf '%s\n' "  tokyo-01  " "   " > "$MOCK_STATE/prefix_input_queue"
  manage_node_prefix >/dev/null 2>&1

  assert_eq "tokyo-01" "$(node_host_prefix)" "自定义节点前缀应去除前后空格并持久化"
  has_custom_node_prefix || { echo "应标记为已自定义节点前缀" >&2; exit 1; }
  custom_panel=$(show_status_bar | strip_ansi_out)
  [[ "$custom_panel" == *"前缀   tokyo-01"* && "$custom_panel" != *"前缀   tokyo-01 (默认)"* ]] \
    || { echo "自定义后主面板应直接展示新前缀: $custom_panel" >&2; exit 1; }

  sample_tcp='{"core":"xray","type":"tcp","port":20001,"address":"1.2.3.4","warp":false,"uuid":"11111111-1111-1111-1111-111111111111","sni":"www.kernel.org","private_key":"p","public_key":"k","short_id":"abcd"}'
  custom_uri=$(render_node_uri tcp "$sample_tcp")
  [[ "$custom_uri" == *"#tokyo-01-TCP" ]] \
    || { echo "分享链接应立即使用新的自定义节点前缀: $custom_uri" >&2; exit 1; }
  assert_eq "tokyo-01-h2" "$(node_subdomain_label h2 example.com)" "新建节点子域名应使用新的自定义前缀"

  # 通过菜单恢复默认主机名
  printf '%s\n' "恢复默认主机名" "返回主菜单" > "$MOCK_STATE/prefix_choose_queue"
  manage_node_prefix >/dev/null 2>&1

  assert_eq "sg-oracle" "$(node_host_prefix)" "恢复默认后应回退为主机名"
  if has_custom_node_prefix; then
    echo "恢复默认后不应保留自定义前缀文件" >&2; exit 1
  fi
  reset_panel=$(show_status_bar | strip_ansi_out)
  [[ "$reset_panel" == *"前缀   sg-oracle (默认)"* ]] \
    || { echo "恢复默认后主面板应重新标注 (默认): $reset_panel" >&2; exit 1; }
)

# 4.18 快速引导第一步：提醒设置简洁节点前缀、留空沿用、超长重填与 Esc 退出
(
  titles_log="$MOCK_STATE/onboarding_titles"
  deploy_log="$MOCK_STATE/onboarding_deploy"
  ui_title() { printf '%s\n' "$1" >> "$titles_log"; }
  ui_confirm() { return 1; }
  has_valid_acme() { return 1; }
  deploy_nodes_interactive() {
    printf '%s|%s|%s\n' "$1" "$2" "$(node_host_prefix)" >> "$deploy_log"
  }
  gum() {
    case "${1:-}" in
      style) printf '%s\n' "${!#}" ;;
      input)
        local line
        IFS= read -r line < "$MOCK_STATE/onboarding_input_queue"
        tail -n +2 "$MOCK_STATE/onboarding_input_queue" > "$MOCK_STATE/onboarding_input_queue.tmp"
        mv "$MOCK_STATE/onboarding_input_queue.tmp" "$MOCK_STATE/onboarding_input_queue"
        [[ "$line" == "__ESC__" ]] && return 130
        printf '%s\n' "$line"
        ;;
    esac
  }

  # 4.18a 留空直接沿用默认主机名，且展示简洁前缀提醒与 1/4~4/4 步骤标题
  rm -f "$NODE_PREFIX_FILE" "$titles_log" "$deploy_log"
  printf '%s\n' "" > "$MOCK_STATE/onboarding_input_queue"
  ob_keep_out=$(onboarding_wizard 2>&1)
  [[ "$ob_keep_out" == *"建议设置一个简洁的前缀"* ]] \
    || { echo "引导第一步应提醒用户设置简洁前缀: $ob_keep_out" >&2; exit 1; }
  assert_eq "sg-oracle" "$(node_host_prefix)" "引导第一步留空应沿用默认主机名"
  if has_custom_node_prefix; then
    echo "引导第一步留空沿用默认主机名时不应写入自定义前缀文件" >&2; exit 1
  fi
  assert_eq $'快速引导 (1/4) · 节点前缀\n快速引导 (2/4) · 域名与证书' "$(cat "$titles_log")" "引导前两步标题应为 1/4 与 2/4"
  assert_eq "快速引导 (3/4) · 选择节点|快速引导 (4/4) · 参数确认与部署|sg-oracle" "$(cat "$deploy_log")" "引导后两步应传入 3/4 与 4/4 并沿用当前前缀"

  # 4.18b 输入含点号、首尾连字符、非法字符或超长前缀均提示重填，再输入合法简洁前缀立即生效
  rm -f "$NODE_PREFIX_FILE" "$titles_log" "$deploy_log"
  long_prefix=$(printf 'a%.0s' {1..25})
  max_prefix=$(printf 'a%.0s' {1..24})
  for bad_p in "jp.sg" "-jp" "jp-" "jp_sg" "日本" "$long_prefix"; do
    if valid_node_prefix "$bad_p"; then
      echo "节点前缀应拒绝非法值: $bad_p" >&2; exit 1
    fi
  done
  for ok_p in "a" "jp1" "jp-sg" "SG-01" "$max_prefix"; do
    valid_node_prefix "$ok_p" || { echo "节点前缀应接受合法值: $ok_p" >&2; exit 1; }
  done
  printf '%s\n' "jp.sg" "$long_prefix" "  jp-1  " > "$MOCK_STATE/onboarding_input_queue"
  ob_set_out=$(onboarding_wizard 2>&1)
  [[ "$ob_set_out" == *"仅支持字母、数字和连字符 -"* ]] \
    || { echo "引导第一步输入非法前缀应提示仅支持字母、数字和连字符: $ob_set_out" >&2; exit 1; }
  assert_eq "jp-1" "$(node_host_prefix)" "引导第一步设置简洁前缀后应去除空格并保存"
  has_custom_node_prefix || { echo "引导第一步设置后应标记为自定义前缀" >&2; exit 1; }
  assert_eq "快速引导 (3/4) · 选择节点|快速引导 (4/4) · 参数确认与部署|jp-1" "$(cat "$deploy_log")" "后续部署步骤应立即使用新前缀"

  # 4.18c 在第一步按 Esc 应直接退出引导，不进入后续步骤且不改动已保存前缀
  : > "$titles_log"
  : > "$deploy_log"
  printf '%s\n' "__ESC__" > "$MOCK_STATE/onboarding_input_queue"
  onboarding_wizard >/dev/null 2>&1
  assert_eq "快速引导 (1/4) · 节点前缀" "$(cat "$titles_log")" "第一步按 Esc 后不应继续进入第二步"
  [[ ! -s "$deploy_log" ]] || { echo "第一步按 Esc 后不应进入节点部署步骤" >&2; exit 1; }
  assert_eq "jp-1" "$(node_host_prefix)" "第一步按 Esc 不应覆盖已有前缀"

  # 4.18d 替换目标文件失败时：保留旧前缀、清理临时文件、报错并中止引导
  : > "$titles_log"
  : > "$deploy_log"
  printf '%s\n' "us-2" > "$MOCK_STATE/onboarding_input_queue"
  ob_fail_rc=0
  ob_fail_out=$(
    mv() {
      [[ "${!#}" == "$NODE_PREFIX_FILE" ]] && return 1
      command mv "$@"
    }
    onboarding_wizard 2>&1
  ) || ob_fail_rc=$?
  [[ "$ob_fail_rc" -ne 0 ]] || { echo "替换前缀文件失败时引导应返回非零退出码" >&2; exit 1; }
  [[ "$ob_fail_out" == *"保存节点前缀失败"* ]] \
    || { echo "替换前缀文件失败时应输出错误提示: $ob_fail_out" >&2; exit 1; }
  assert_eq "jp-1" "$(node_host_prefix)" "替换前缀文件失败时必须完整保留旧前缀，不得清空或回退主机名"
  assert_eq "快速引导 (1/4) · 节点前缀" "$(cat "$titles_log")" "替换前缀文件失败后不得继续进入后续引导步骤"
  [[ ! -s "$deploy_log" ]] || { echo "替换前缀文件失败后不得继续部署节点" >&2; exit 1; }
  leftover_tmp=$(find "$RAINBOW_HOME" -maxdepth 1 -name 'prefix.*' 2>/dev/null || true)
  [[ -z "$leftover_tmp" ]] || { echo "替换前缀文件失败后应清理临时文件: $leftover_tmp" >&2; exit 1; }

  # 4.18e 写入临时文件失败（例如路径不可写/磁盘满）：不得破坏旧前缀，且不得继续引导
  : > "$titles_log"
  : > "$deploy_log"
  printf '%s\n' "us-3" > "$MOCK_STATE/onboarding_input_queue"
  ob_write_fail_rc=0
  ob_write_fail_out=$(
    # shellcheck disable=SC2329
    mktemp() { printf '%s/missing-dir/prefix.tmp\n' "$RAINBOW_HOME"; }
    onboarding_wizard 2>&1
  ) || ob_write_fail_rc=$?
  [[ "$ob_write_fail_rc" -ne 0 ]] || { echo "写入临时文件失败时引导应返回非零退出码" >&2; exit 1; }
  [[ "$ob_write_fail_out" == *"保存节点前缀失败"* ]] \
    || { echo "写入临时文件失败时应输出错误提示: $ob_write_fail_out" >&2; exit 1; }
  assert_eq "jp-1" "$(node_host_prefix)" "写入临时文件失败时必须保留旧前缀"
  assert_eq "快速引导 (1/4) · 节点前缀" "$(cat "$titles_log")" "写入临时文件失败后不得进入后续步骤"
  [[ ! -s "$deploy_log" ]] || { echo "写入临时文件失败后不得继续部署节点" >&2; exit 1; }
  leftover_tmp=$(find "$RAINBOW_HOME" -maxdepth 1 -name 'prefix.*' 2>/dev/null || true)
  [[ -z "$leftover_tmp" ]] || { echo "写入临时文件失败后应清理临时文件: $leftover_tmp" >&2; exit 1; }

  rm -f "$NODE_PREFIX_FILE"
)

echo "==> 全部检查通过！"
