#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
bash -n "$root/rainbow.sh"
bash -n "$root/tests/run.sh"
if command -v shellcheck >/dev/null 2>&1; then
  shellcheck -x -P "$root" "$root/rainbow.sh" "$root/tests/run.sh"
else
  echo "警告：未安装 shellcheck，跳过静态检查" >&2
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export RAINBOW_HOME="$tmp/rainbow" RAINBOW_SYSTEMD_DIR="$tmp/systemd" RAINBOW_BIN="$tmp/rb"
# shellcheck source=rainbow.sh
source "$root/rainbow.sh"
mkdir -p "$SYSTEMD_DIR"

assert_eq() {
  if [[ "$1" != "$2" ]]; then
    printf '断言失败 [%s]\n期望: %s\n实际: %s\n' "$3" "$1" "$2" >&2
    exit 1
  fi
}

expect_link() {
  if ! grep -Eq -- "$2" "$1"; then
    printf '未找到预期内容: %s\n' "$2" >&2
    exit 1
  fi
}

expect_absent() {
  if grep -Eq -- "$2" "$1"; then
    printf '出现不应存在的内容: %s\n' "$2" >&2
    exit 1
  fi
}

# 模拟终端选择、网络服务和内核二进制；脚本照常读写临时目录并渲染配置。
pop_answer() {
  local file="$tmp/$1" line
  IFS= read -r line < "$file" || return 1
  tail -n +2 "$file" > "$file.next"
  mv "$file.next" "$file"
  printf '%s\n' "$line"
}

CONFIRM_H2_CDN=0
gum() {
  case "$1" in
    choose) pop_answer choose | tr ';' '\n' ;;
    input) pop_answer input ;;
    confirm)
      case "${!#}" in
        '是否现在申请 Cloudflare ACME 证书？'|'确认删除选中的节点？'|'确认覆盖重建？') return 0 ;;
        'VLESS XHTTP H2 是否走 Cloudflare CDN（开启小黄云 + 回源规则）？') (( CONFIRM_H2_CDN )) ;;
        *) return 1 ;;
      esac
      ;;
    style) : ;;
  esac
}
ui_title() { :; }
ss() { :; }
detect_reality_sni() { printf 'www.kernel.org\n'; }
configure_acme_interactive() {
  ensure_self_signed_cert
  mkdir -p "$(dirname "$ACME_CERT")"
  cp "$SELF_CERT" "$ACME_CERT"
  cp "$SELF_KEY" "$ACME_KEY"
  printf 'example.com\n' > "$TLS_DOMAIN_FILE"
}

cat > "$tmp/core" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  x25519) printf 'PrivateKey: test-key\nPassword: test-pub\n' ;;
  uuid|generate) printf '11111111-1111-4111-8111-111111111111\n' ;;
  run|check) jq -e '.inbounds | type == "array"' "${!#}" >/dev/null ;;
  *) exit 1 ;;
esac
EOF
ensure_xray() { mkdir -p "$XRAY_HOME" && install -m 0755 "$tmp/core" "$XRAY_BIN"; }
ensure_sing_box() { mkdir -p "$SING_BOX_HOME" && install -m 0755 "$tmp/core" "$SING_BOX_BIN"; }
ensure_cloudflared() { mkdir -p "$CF_HOME"; }
systemctl() {
  if [[ "$*" == "restart $CF_QUICK_SERVICE" ]]; then
    printf 'INF |  https://fresh.trycloudflare.com  |\n' > "$CF_QUICK_LOG"
    quick_tunnel_refresh
  fi
}

printf '==> 交互输入去除首尾空白\n'
printf '%s\n' $' \t/path  with-space \t' $' \t ' > "$tmp/input"
assert_eq '/path  with-space' "$(ui_input '路径：')" "保留输入中间空格"
blank_input=$(ui_input '可选：')
assert_eq '' "$blank_input" "全空白输入视为空值"
if ui_input '取消输入：' >/dev/null; then
  echo "取消输入不应视为提交空值" >&2
  exit 1
fi

printf '==> 协议菜单按 key 排序\n'
deploy_protocol_options > "$tmp/protocol-options"
assert_eq $'anytls\nhysteria2\ntcp\ntuic\ntunnel-named\ntunnel-quick\nxhttp' \
  "$(awk '{print $1}' "$tmp/protocol-options")" "无 ACME 证书时按 key 排序"
expect_absent "$tmp/protocol-options" '\[已搭建\]'

printf '==> 首次引导、批量搭建与分享\n'
PUBLIC_IPV4='198.51.100.10'
protocols='tcp;xhttp;xhttp-h2;xhttp-h3;ws;tunnel-quick;tunnel-named;tuic;anytls;hysteria2'
printf '%s\n' "$protocols" > "$tmp/choose"
printf '%s\n' ' jp ' ' jp-ws ' '  ' '' ' jp-tunnel.example.com ' ' test-token ' '' > "$tmp/input"
onboarding_wizard </dev/null > "$tmp/deployed"
assert_eq jp "$(node_host_prefix)" "首次引导保存节点前缀"
assert_eq 'test-token' "$(<"$CF_NAMED_TOKEN")" "固定隧道 Token 去除首尾空白"
assert_eq '10' "$(nodes_read | jq length)" "部署十种当前协议"
deploy_protocol_options > "$tmp/protocol-options"
assert_eq $'anytls\nhysteria2\ntcp\ntuic\ntunnel-named\ntunnel-quick\nws\nxhttp\nxhttp-h2\nxhttp-h3' \
  "$(awk '{print $1}' "$tmp/protocol-options")" "有 ACME 证书时按 key 排序"
assert_eq 10 "$(grep -Fc '|  [已搭建] ' "$tmp/protocol-options")" "已搭建标记位于协议名前"
expect_link "$tmp/protocol-options" '^anytls +\|  \[已搭建\] AnyTLS（轻量化直连）$'
assert_eq '7' "$(jq '.inbounds | length' "$XRAY_CONFIG")" "Xray 入站"
assert_eq '["anytls","hysteria2","tuic"]' "$(jq -c '[.inbounds[].type] | sort' "$SING_BOX_CONFIG")" "sing-box 入站"
assert_eq '["h2","h3"]' "$(jq -c '[.inbounds[].streamSettings.tlsSettings.alpn[]?] | sort' "$XRAY_CONFIG")" "XHTTP TLS 使用对应 ALPN"
assert_eq false "$(nodes_read | jq '[.ws, .["tunnel-quick"], .["tunnel-named"]] | any(.[]; has("address"))')" "Cloudflare 节点不重复存储地址"
expect_link "$tmp/deployed" '^vless://[^@]+@fresh\.trycloudflare\.com:443\?[^#]*sni=fresh\.trycloudflare\.com'
expect_link "$tmp/deployed" 'DNS 解析：jp-ws\.example\.com -> 198\.51\.100\.10（开启小黄云），SSL/TLS 设为 Full \(strict\)'
expect_link "$tmp/deployed" '回源规则：Origin Rule 匹配 Hostname 等于 jp-ws\.example\.com -> 目标端口改写为 [0-9]+（放行 TCP [0-9]+）'
expect_link "$tmp/deployed" '套 CF 提示：如需开启小黄云 \+ 回源规则 \+ 优选域名'
expect_link "$tmp/deployed" '隧道路由：Cloudflare Zero Trust Published Application 配置 jp-tunnel\.example\.com -> http://127\.0\.0\.1:[0-9]+'
show_all_nodes > "$tmp/links"
assert_eq 10 "$(grep -Ec '^(vless|tuic|anytls|hysteria2)://' "$tmp/links")" "列出所有分享链接"
expect_link "$tmp/links" '^vless://[^@]+@jp-ws\.example\.com:443\?.*#jp-WS$'
expect_link "$tmp/links" '^vless://[^@]+@jp-tunnel\.example\.com:443\?.*#jp-TUNNEL-NAMED$'

printf '==> 编辑 WS 并保存（验证回源与优选提示）\n'
printf '%s\n' 'ws' '客户端 CF 端口' '2053' '监听端口' '优选域名/IP' '保存并应用' > "$tmp/choose"
printf '%s\n' ' 55001 ' ' 2001:db8::1 ' > "$tmp/input"
manage_edit_node </dev/null > "$tmp/edited"
assert_eq '[55001,2053,false]' "$(nodes_read | jq -c '.ws | [.port, .client_port, has("address")]')" "WS 源站与客户端端口独立"
assert_eq 55001 "$(jq -r '.inbounds[] | select(.tag=="rainbow-ws") | .port' "$XRAY_CONFIG")" "编辑后应用 WS 源站端口"
expect_link "$tmp/edited" '^vless://[^@]+@\[2001:db8::1\]:2053\?[^#]*sni=jp-ws\.example\.com'
expect_link "$tmp/edited" '1\. 回源规则：请将 Origin Rule（Hostname 等于 jp-ws\.example\.com）目标端口改为 55001（放行 TCP 55001）'
expect_link "$tmp/edited" '2\. 优选地址：已切换为 \[2001:db8::1\]:2053（SNI 仍为 jp-ws\.example\.com），以上 CF 规则仍绑定在 jp-ws\.example\.com'
expect_absent "$tmp/edited" '无需改动 CF 后台'

printf '==> 仅编辑 WS 优选地址时提示无需改动 CF 后台\n'
printf '%s\n' 'ws' '优选域名/IP' '保存并应用' > "$tmp/choose"
printf '%s\n' 'cf.only.example' > "$tmp/input"
manage_edit_node </dev/null > "$tmp/edited_ws_pref"
expect_link "$tmp/edited_ws_pref" '1\. 优选地址：已切换为 cf\.only\.example:2053（SNI 仍为 jp-ws\.example\.com），无需改动 CF 后台'

printf '==> 仅编辑 WS 路径时不应输出 CF 提醒\n'
printf '%s\n' 'ws' 'WebSocket 路径' '保存并应用' > "$tmp/choose"
printf '%s\n' ' /newpath ' > "$tmp/input"
manage_edit_node </dev/null > "$tmp/edited_ws_path"
assert_eq '/newpath' "$(nodes_read | jq -r '.ws.path')" "WebSocket 路径去除首尾空白"
expect_absent "$tmp/edited_ws_path" 'Origin Rule|DNS|优选地址'

printf '==> 编辑 XHTTP H2 开启 Cloudflare CDN、修改域名与切回直连\n'
printf '%s\n' 'xhttp-h2' 'Cloudflare CDN' '客户端 CF 端口' '2083' '监听端口' '优选域名/IP' '保存并应用' > "$tmp/choose"
printf '%s\n' '55002' 'cf.best.com' > "$tmp/input"
manage_edit_node </dev/null > "$tmp/edited_h2_cf"
assert_eq '[true,55002,2083,false]' "$(nodes_read | jq -c '.["xhttp-h2"] | [.cf_cdn, .port, .client_port, has("address")]')" "XHTTP H2 启用 CF CDN"
expect_link "$tmp/edited_h2_cf" '^vless://[^@]+@cf\.best\.com:2083\?[^#]*sni=jp-h2\.example\.com[^#]*alpn=h2&type=xhttp&host=jp-h2\.example\.com'
expect_link "$tmp/edited_h2_cf" '1\. DNS 解析：jp-h2\.example\.com -> 198\.51\.100\.10（开启小黄云），SSL/TLS 设为 Full \(strict\)，并确保开启 HTTP/2 to Origin'
expect_link "$tmp/edited_h2_cf" '2\. 回源规则：Origin Rule 匹配 Hostname 等于 jp-h2\.example\.com -> 目标端口改写为 55002（放行 TCP 55002）'
expect_link "$tmp/edited_h2_cf" '3\. 优选地址：客户端连 cf\.best\.com:2083（SNI 仍为 jp-h2\.example\.com），以上 CF 配置仍绑定在 jp-h2\.example\.com'

printf '%s\n' 'xhttp-h2' '服务域名' '保存并应用' > "$tmp/choose"
printf '%s\n' 'h2-new.example.com' > "$tmp/input"
manage_edit_node </dev/null > "$tmp/edited_h2_sni"
expect_link "$tmp/edited_h2_sni" '1\. DNS 与规则：将新域名 h2-new\.example\.com 指向 198\.51\.100\.10（开启小黄云），并配置 Origin Rule 匹配 Hostname 等于 h2-new\.example\.com -> 目标端口 55002'

printf '%s\n' 'xhttp-h2' 'Cloudflare CDN' '保存并应用' > "$tmp/choose"
manage_edit_node </dev/null > "$tmp/edited_h2_direct"
assert_eq '[false,"198.51.100.10",55002]' "$(nodes_read | jq -c '.["xhttp-h2"] | [.cf_cdn, .address, .port]')" "XHTTP H2 切回直连恢复地址"
expect_link "$tmp/edited_h2_direct" '^vless://[^@]+@198\.51\.100\.10:55002\?[^#]*sni=h2-new\.example\.com&alpn=h2&type=xhttp&path='
expect_link "$tmp/edited_h2_direct" '1\. 已切回直连：客户端直连 198\.51\.100\.10:55002，请放行 TCP 55002'
expect_link "$tmp/edited_h2_direct" '2\. 清理规则：原 Cloudflare Origin Rule'

printf '==> 直接以 Cloudflare CDN 模式搭建 XHTTP H2\n'
CONFIRM_H2_CDN=1
printf '%s\n' 'xhttp-h2' > "$tmp/choose"
printf '%s\n' 'jp-h2-cf' 'cf.example.org' > "$tmp/input"
deploy_nodes_interactive </dev/null > "$tmp/deployed_h2_cf"
CONFIRM_H2_CDN=0
assert_eq '[true,443,"jp-h2-cf.example.com","cf.example.org",false]' \
  "$(nodes_read | jq -c '.["xhttp-h2"] | [.cf_cdn, .client_port, .sni, .preferred_address, has("address")]')" \
  "直接部署 XHTTP H2 CF CDN 节点"
expect_link "$tmp/deployed_h2_cf" '^vless://[^@]+@cf\.example\.org:443\?[^#]*sni=jp-h2-cf\.example\.com[^#]*host=jp-h2-cf\.example\.com'
expect_link "$tmp/deployed_h2_cf" 'DNS 解析：jp-h2-cf\.example\.com -> 198\.51\.100\.10（开启小黄云），SSL/TLS 设为 Full \(strict\)，并确保开启 HTTP/2 to Origin'
expect_link "$tmp/deployed_h2_cf" '优选地址：客户端连 cf\.example\.org:443（SNI 仍为 jp-h2-cf\.example\.com），以上 CF 配置仍绑定在 jp-h2-cf\.example\.com'

printf '==> 批量卸载节点\n'
printf '%s\n' "$protocols" > "$tmp/choose"
manage_remove_nodes </dev/null >/dev/null
assert_eq '{}' "$(nodes_read | jq -c .)" "已删除全部节点记录"
assert_eq $'[]\n[]' "$(jq -c '.inbounds' "$XRAY_CONFIG" "$SING_BOX_CONFIG")" "两个内核均已清空入站"
[[ ! -e "$SYSTEMD_DIR/$CF_QUICK_SERVICE.service" && ! -e "$SYSTEMD_DIR/$CF_NAMED_SERVICE.service" ]] \
  || { echo "卸载后不应保留隧道服务" >&2; exit 1; }
printf '==> 主流程检查通过\n'
