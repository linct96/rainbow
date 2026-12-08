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

CONFIRM_WARP=0
gum() {
  case "$1" in
    choose) printf '%s\n' "$@" >> "$tmp/menu-options"; pop_answer choose | tr ';' '\n' ;;
    input)
      printf 'input\n' >> "$tmp/prompt-order"
      local answer
      answer=$(pop_answer input) || return 1
      if [[ "$answer" == "__ACCEPT_DEFAULT__" ]]; then
        while (( $# > 1 )); do
          if [[ "$1" == "--value" ]]; then
            printf '%s\n' "$2"
            return
          fi
          shift
        done
        return 1
      fi
      printf '%s\n' "$answer"
      ;;
    confirm)
      case "${!#}" in
        '是否现在申请 Cloudflare ACME 证书？'|'确认删除选中的节点？'|'确认覆盖重建？') return 0 ;;
        '确认立即更换 Token 并重连隧道？'*) [[ "${CONFIRM_TUNNEL_TOKEN:-1}" == 1 ]] ;;
        '确认申请新证书并迁移这些节点？'*|'确认在新证书签发后卸载上述节点？') return 0 ;;
        *"是否走 Cloudflare CDN"*) printf "unexpected CDN prompt\n" >> "$tmp/prompt-order"; return 1 ;;
        '是否让本次所选节点默认走 WARP 出站？')
          printf 'warp\n' >> "$tmp/prompt-order"
          (( CONFIRM_WARP ))
          ;;
        *'是否启用 VLESS ENC？'*)
          printf 'enc\n' >> "$tmp/prompt-order"
          printf '%s %s\n' "$2" "${!#}" >> "$tmp/enc-prompts"
          [[ -s "$tmp/enc" && "$(pop_answer enc)" == "yes" ]]
          ;;
        *) return 1 ;;
      esac
      ;;
    style) : ;;
  esac
}
ui_title() { :; }
flock() { [[ "$*" == '-n 9' ]]; }
ss() { :; }
ip() { :; }
detect_reality_sni() { printf 'www.kernel.org\n'; }
ensure_lego() {
  mkdir -p "$ACME_HOME"
  install -m 0755 "$tmp/lego" "$LEGO_BIN"
}

cat > "$tmp/lego" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ "${ACME_ISSUE_FAIL:-0}" != 1 && -s "$CF_DNS_API_TOKEN_FILE" ]] || exit 1
domain= path=
while (( $# )); do
  case "$1" in
    --domains) domain=${domain:-$2}; shift ;;
    --path) path=$2; shift ;;
  esac
  shift
done
mkdir -p "$path/certificates"
cert_domain=${ACME_CERT_OVERRIDE:-$domain}
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 30 \
  -subj "/CN=$cert_domain" -addext "subjectAltName=DNS:$cert_domain,DNS:*.$cert_domain" \
  -out "$path/certificates/$domain.crt" -keyout "$path/certificates/$domain.key" 2>/dev/null
EOF

cat > "$tmp/core" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  x25519) printf 'PrivateKey: test-key\nPassword: test-pub\n' ;;
  uuid|generate) printf '11111111-1111-4111-8111-111111111111\n' ;;
  vlessenc) printf '%s\n' '{' '  "decryption": "test-dec",' '  "encryption": "test/enc"' '}' ;;
  run|check)
    [[ "${REJECT_CORE_CONFIG:-0}" != 1 ]] || exit 1
    jq -e '.inbounds | type == "array"' "${!#}" >/dev/null
    ;;
  *) exit 1 ;;
esac
EOF
ensure_xray() { mkdir -p "$XRAY_HOME" && install -m 0755 "$tmp/core" "$XRAY_BIN"; }
ensure_sing_box() { mkdir -p "$SING_BOX_HOME" && install -m 0755 "$tmp/core" "$SING_BOX_BIN"; }
ensure_cloudflared() { mkdir -p "$CF_HOME"; }
install() {
  command install "$@" || return 1
  if [[ "${INTERRUPT_ACME_PUBLISH:-0}" == 1 && "${!#}" == "$ACME_CERT" ]]; then
    bash -c 'kill -TERM "$PPID"'
  fi
}
systemctl() {
  [[ "$1" != "restart" ]] || printf '%s\n' "${@:2}" >> "$tmp/restarts"
  case "$*" in
    "is-active --quiet $XRAY_SERVICE") [[ -f "$XRAY_CONFIG" ]] ;;
    "is-active --quiet $SING_BOX_SERVICE") [[ -f "$SING_BOX_CONFIG" ]] ;;
    "is-active --quiet $ACME_TIMER") [[ -f "$tmp/timer-active" ]] ;;
    "is-enabled --quiet $ACME_TIMER") [[ -f "$tmp/timer-enabled" ]] ;;
    "enable --now $ACME_TIMER")
      touch "$tmp/timer-enabled"
      [[ "${ACME_TIMER_FAIL:-0}" != 1 ]] && touch "$tmp/timer-active"
      ;;
    "stop $ACME_TIMER")
      [[ "${ACME_TIMER_FAIL:-0}" != 1 ]] || return 1
      rm -f "$tmp/timer-active"
      ;;
    "disable $ACME_TIMER") rm -f "$tmp/timer-enabled" ;;
    "show --property=InvocationID --value $XRAY_SERVICE"|"show --property=InvocationID --value $SING_BOX_SERVICE")
      printf '%s-invocation\n' "${!#}"
      ;;
    "daemon-reload")
      if [[ -f "$SYSTEMD_DIR/$CF_QUICK_SERVICE.service" ]] &&
         grep -Fxq "Requires=$XRAY_SERVICE.service" "$SYSTEMD_DIR/$CF_QUICK_SERVICE.service"; then
        touch "$tmp/quick-requires-xray"
      else
        rm -f "$tmp/quick-requires-xray"
      fi
      ;;
    "restart $XRAY_SERVICE $SING_BOX_SERVICE")
      if [[ -f "$tmp/quick-requires-xray" ]]; then
        printf 'INF |  https://changed.trycloudflare.com  |\n' > "$CF_QUICK_LOG"
        quick_tunnel_refresh
      fi
      [[ "$(acme_domain)" != "${REJECT_ACME_RESTART_DOMAIN:-}" ]]
      ;;
    "restart $CF_QUICK_SERVICE")
      printf 'INF |  https://fresh.trycloudflare.com  |\n' > "$CF_QUICK_LOG"
      quick_tunnel_refresh
      ;;
    "restart $CF_NAMED_SERVICE") cp "$CF_NAMED_TOKEN" "$tmp/running-token" ;;
    "show --property=InvocationID --value $CF_NAMED_SERVICE") printf 'named-invocation\n' ;;
  esac
}
journalctl() {
  [[ "${!#}" == "_SYSTEMD_INVOCATION_ID=named-invocation" ]] || return 1
  if [[ "$(<"$tmp/running-token")" != "rejected-test-token" ]]; then
    printf 'INF Registered tunnel connection\n'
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
assert_eq $'anytls\nhysteria2\nraw\ntuic\ntunnel-named\ntunnel-quick\nxhttp' \
  "$(awk '{print $1}' "$tmp/protocol-options")" "无 ACME 证书时按 key 排序"
expect_absent "$tmp/protocol-options" '\[已搭建\]'
assert_eq 15 "$(awk '{print index($0, "|")}' "$tmp/protocol-options" | sort -u)" "无证书时分隔符统一位于第 15 列"

printf '==> 首次引导、批量搭建与分享\n'
PUBLIC_IPV4='198.51.100.10'
protocols='raw;xhttp;xhttp-tls;xhttp-h3;ws;tunnel-quick;tunnel-named;tuic;anytls;hysteria2'
printf '%s\n' "$protocols" > "$tmp/choose"
printf '%s\n' ' jp ' 'example.com' 'dns-test-token' '__ACCEPT_DEFAULT__' '' ' jp-ws ' '  ' '' ' jp-tunnel.example.com ' ' test-token ' '' > "$tmp/input"
onboarding_wizard </dev/null > "$tmp/deployed"
assert_eq jp "$(node_host_prefix)" "首次引导保存节点前缀"
assert_eq 'test-token' "$(<"$CF_NAMED_TOKEN")" "固定隧道 Token 去除首尾空白"
assert_eq '10' "$(nodes_read | jq length)" "部署十种当前协议"
assert_eq '["xhttp-tls","xhttp-h3"]' "$(nodes_read | jq -c '[.["xhttp-tls"].type, .["xhttp-h3"].type]')" "XHTTP TLS 使用新标识，H3 标识不变"

assert_eq 3 "$(wc -l < "$tmp/enc-prompts" | tr -d ' ')" "仅三种 WS 节点询问 VLESS ENC"
for title in 'VLESS WS TLS' 'VLESS WS 临时隧道' 'VLESS WS 固定隧道'; do
  expect_link "$tmp/enc-prompts" "^--default=false ${title} 是否启用 VLESS ENC"
done
assert_eq true "$(nodes_read | jq '[.[] | select(.core == "xray")] | all(.decryption == "none" and .encryption == "none")')" \
  "VLESS ENC 默认关闭"
deploy_protocol_options > "$tmp/protocol-options"
assert_eq $'anytls\nhysteria2\nraw\ntuic\ntunnel-named\ntunnel-quick\nws\nxhttp\nxhttp-h3\nxhttp-tls' \
  "$(awk '{print $1}' "$tmp/protocol-options")" "有 ACME 证书时按 key 排序"
assert_eq 10 "$(grep -Fc '|  [已搭建] ' "$tmp/protocol-options")" "已搭建标记位于协议名前"
assert_eq 15 "$(awk '{print index($0, "|")}' "$tmp/protocol-options" | sort -u)" "有证书时分隔符统一位于第 15 列"

expect_link "$tmp/protocol-options" '^anytls +\|  \[已搭建\] AnyTLS（轻量化直连）$'
assert_eq '7' "$(jq '.inbounds | length' "$XRAY_CONFIG")" "Xray 入站"
assert_eq '["anytls","hysteria2","tuic"]' "$(jq -c '[.inbounds[].type] | sort' "$SING_BOX_CONFIG")" "sing-box 入站"
assert_eq '["h2","h3"]' "$(jq -c '[.inbounds[].streamSettings.tlsSettings.alpn[]?] | sort' "$XRAY_CONFIG")" "XHTTP TLS 使用对应 ALPN"
assert_eq false "$(nodes_read | jq '[.ws, .["tunnel-quick"], .["tunnel-named"]] | any(.[]; has("address"))')" "Cloudflare 节点不重复存储地址"
expect_link "$tmp/deployed" '^vless://[^@]+@fresh\.trycloudflare\.com:443\?[^#]*sni=fresh\.trycloudflare\.com'
expect_link "$tmp/deployed" 'DNS 解析：jp-ws\.example\.com -> 198\.51\.100\.10（开启小黄云），SSL/TLS 设为 Full \(strict\)'
expect_link "$tmp/deployed" '回源规则：Origin Rule 匹配 Hostname 等于 jp-ws\.example\.com -> 目标端口改写为 [0-9]+（放行 TCP [0-9]+）'
expect_link "$tmp/deployed" 'Origin Rule.*jp-xhttp\.example\.com.*目标端口改写为 [0-9]+'
expect_link "$tmp/deployed" '^vless://[^@]+@jp-xhttp\.example\.com:443\?[^#]*sni=jp-xhttp\.example\.com[^#]*alpn=h2&type=xhttp&host=jp-xhttp\.example\.com'
assert_eq '[true,443,"jp-xhttp.example.com","",false]' \
  "$(nodes_read | jq -c '.["xhttp-tls"] | [.cf_cdn, .client_port, .sni, .preferred_address, has("preferred_port")]')" \
  "留空优选地址使用业务域名和默认 443"
expect_absent "$tmp/prompt-order" 'unexpected CDN prompt'
assert_eq $'  IP-H2\n  CDN-H2\n  CDN-H3' "$(grep -E '^  (IP-H2|CDN-H[23])$' "$tmp/deployed")" "三条分享链接标题"
expect_link "$tmp/deployed" '^vless://[^@]+@jp-xhttp\.example\.com:443\?[^#]*alpn=h2&type=xhttp[^#]*#jp-CDN-H2$'
expect_link "$tmp/deployed" '^vless://[^@]+@jp-xhttp\.example\.com:443\?[^#]*sni=jp-xhttp\.example\.com[^#]*alpn=h3&type=xhttp&host=jp-xhttp\.example\.com[^#]*mode=packet-up#jp-CDN-H3$'
expect_link "$tmp/deployed" '^vless://[^@]+@198\.51\.100\.10:[0-9]+\?[^#]*sni=jp-xhttp\.example\.com&alpn=h2&type=xhttp[^#]*#jp-IP-H2$'

expect_link "$tmp/deployed" '隧道路由：Cloudflare Zero Trust Published Application 配置 jp-tunnel\.example\.com -> http://127\.0\.0\.1:[0-9]+'
show_all_nodes > "$tmp/links"
assert_eq 12 "$(grep -Ec '^(vless|tuic|anytls|hysteria2)://' "$tmp/links")" "列出所有分享链接"
expect_link "$tmp/links" '^vless://[^?]+\?[^#]*&type=tcp&headerType=none#jp-RAW$'
expect_link "$tmp/links" '^vless://[^@]+@jp-ws\.example\.com:443\?.*#jp-WS$'
expect_link "$tmp/links" '^vless://[^@]+@jp-tunnel\.example\.com:443\?.*#jp-TUNNEL$'
expect_link "$tmp/links" '^vless://[^@]+@fresh\.trycloudflare\.com:443\?.*#jp-TUNNEL$'

printf '==> 编辑菜单的重置凭据紧挨保存和放弃\n'
for key in raw tunnel-named tuic; do
  case "$key" in
    raw) reset_label='重置凭据 (UUID 与 REALITY 密钥)' ;;
    tunnel-named) reset_label='重置凭据 (UUID)' ;;
    tuic) reset_label='重置凭据' ;;
  esac
  : > "$tmp/menu-options"
  printf '%s\n' "$key" '放弃并返回' > "$tmp/choose"
  manage_edit_node </dev/null >/dev/null
  assert_eq "$reset_label"$'\n保存并应用\n放弃并返回' \
    "$(tail -n 3 "$tmp/menu-options")" "$key 编辑菜单末尾顺序"
done

printf '==> 节点摘要统一显示源站监听端口\n'
summary_nodes=$(nodes_read)
for key in xhttp-tls ws tunnel-quick tunnel-named tuic; do
  summary_node=$(jq -c --arg key "$key" '.[$key]' <<<"$summary_nodes")
  summary_port=$(jq -r '.port' <<<"$summary_node")
  assert_eq "$(node_type_title "$key")  [端口: $summary_port | 出站: 直出]" \
    "$(node_summary_line "$key" "$summary_node")" "统一 $key 摘要"
done

printf '==> 编辑 WS 并保存（验证回源与优选提示）\n'
printf '%s\n' 'ws' '服务端口' '2053' '监听端口' '服务域名' '保存并应用' > "$tmp/choose"
printf '%s\n' ' 55001 ' ' 2001:db8::1 ' > "$tmp/input"
manage_edit_node </dev/null > "$tmp/edited"
assert_eq '[55001,2053,443,false]' "$(nodes_read | jq -c '.ws | [.port, .client_port, .preferred_port, has("address")]')" "WS 优选端口默认 443，不复用客户端 CF 端口"
assert_eq 55001 "$(jq -r '.inbounds[] | select(.tag=="rainbow-ws") | .port' "$XRAY_CONFIG")" "编辑后应用 WS 源站端口"
expect_link "$tmp/edited" '^vless://[^@]+@\[2001:db8::1\]:443\?[^#]*sni=jp-ws\.example\.com'
expect_link "$tmp/edited" 'Origin Rule.*jp-ws\.example\.com.*55001'

printf '==> 同时编辑 WS 默认 CF 端口和优选设置不重启内核\n'
before_restarts=$(<"$tmp/restarts")
printf '%s\n' 'ws' '业务域名端口' '8443' '服务域名' '服务端口' '保存并应用' > "$tmp/choose"
printf '%s\n' 'cf.only.example' '2087' > "$tmp/input"
manage_edit_node </dev/null > "$tmp/edited_ws_pref"
expect_link "$tmp/edited_ws_pref" '^vless://[^@]+@cf\.only\.example:2087\?'
assert_eq "$before_restarts" "$(<"$tmp/restarts")" "仅更新 WS 客户端配置不重启"
assert_eq '[8443,2087]' "$(nodes_read | jq -c '.ws | [.client_port, .preferred_port]')" "WS 默认和优选端口分别保存"
render_node_uri ws "$(nodes_read | jq -c '.ws | del(.preferred_port)')" > "$tmp/legacy_link"
expect_link "$tmp/legacy_link" '^vless://[^@]+@cf\.only\.example:8443\?'

printf '==> 仅编辑 WS 路径时不应输出 CF 提醒\n'
printf '%s\n' 'ws' 'WebSocket 路径' '保存并应用' > "$tmp/choose"
printf '%s\n' ' /newpath ' > "$tmp/input"
manage_edit_node </dev/null > "$tmp/edited_ws_path"
assert_eq '/newpath' "$(nodes_read | jq -r '.ws.path')" "WebSocket 路径去除首尾空白"
expect_absent "$tmp/edited_ws_path" 'Origin Rule|DNS|优选地址'

printf '==> 编辑 XHTTP H2 的 CDN 参数与服务域名\n'
: > "$tmp/menu-options"
printf '%s\n' 'xhttp-tls' '服务端口' '2083' '监听端口' '服务域名' '保存并应用' > "$tmp/choose"
printf '%s\n' '55002' 'cf.best.com' > "$tmp/input"
manage_edit_node </dev/null > "$tmp/edited_h2_cf"
assert_eq '[true,55002,2083,false]' "$(nodes_read | jq -c '.["xhttp-tls"] | [.cf_cdn, .port, .client_port, has("address")]')" "编辑后保留 XHTTP H2 CDN 模式"
expect_link "$tmp/edited_h2_cf" '^vless://[^@]+@cf\.best\.com:443\?[^#]*sni=jp-xhttp\.example\.com[^#]*alpn=h2&type=xhttp&host=jp-xhttp\.example\.com'
expect_link "$tmp/edited_h2_cf" 'Origin Rule.*jp-xhttp\.example\.com.*55002'

before_restarts=$(<"$tmp/restarts")
printf '%s\n' 'xhttp-tls' '服务域名' '保存并应用' > "$tmp/choose"
printf '%s\n' '2001:db8::a' > "$tmp/input"
manage_edit_node </dev/null > "$tmp/edited_h2_address"
assert_eq '["2001:db8::a","jp-xhttp.example.com"]' "$(nodes_read | jq -c '.["xhttp-tls"] | [.preferred_address, .sni]')" "编辑服务域名不改 SNI"
expect_link "$tmp/edited_h2_address" '^vless://[^@]+@\[2001:db8::a\]:443\?[^#]*sni=jp-xhttp\.example\.com[^#]*host=jp-xhttp\.example\.com'
assert_eq "$before_restarts" "$(<"$tmp/restarts")" "仅修改 H2 服务域名不重启"
printf '%s\n' 'xhttp-tls' '服务域名' '保存并应用' > "$tmp/choose"
printf '%s\n' '' > "$tmp/input"
manage_edit_node </dev/null > "$tmp/cleared_h2_address"
expect_link "$tmp/cleared_h2_address" '^vless://[^@]+@jp-xhttp\.example\.com:2083\?[^#]*host=jp-xhttp\.example\.com'
expect_link "$tmp/menu-options" '^服务域名 +: jp-xhttp\.example\.com$'

expect_absent "$tmp/menu-options" '^Cloudflare CDN +:'
expect_link "$tmp/menu-options" '^服务端口 +:'
assert_eq '服务端口' "$(awk '/^服务域名 +:/ {getline; print $1; exit}' "$tmp/menu-options")" "服务端口紧跟服务域名"
expect_absent "$tmp/menu-options" '^客户端 CF 端口 +:|默认域名|优选域名|业务域名|TLS 域名'

printf '==> 已有直连 H2 保持直连且不显示 CDN 开关\n'
legacy_nodes=$(nodes_read | jq -c '.["xhttp-tls"] |= (.cf_cdn = false | .address = "198.51.100.10" | del(.preferred_address, .preferred_port))')
nodes_write "$legacy_nodes"
: > "$tmp/menu-options"
printf '%s\n' 'xhttp-tls' 'XHTTP 路径' '保存并应用' > "$tmp/choose"
printf '%s\n' '/legacy' > "$tmp/input"
manage_edit_node </dev/null > "$tmp/edited_h2_direct"
assert_eq '[false,"198.51.100.10",55002,"/legacy"]' "$(nodes_read | jq -c '.["xhttp-tls"] | [.cf_cdn, .address, .port, .path]')" "保持已有直连 H2 模式"
expect_link "$tmp/edited_h2_direct" '^vless://[^@]+@198\.51\.100\.10:55002\?[^#]*sni=jp-xhttp\.example\.com&alpn=h2&type=xhttp&path='
assert_eq 1 "$(grep -c '^vless://' "$tmp/edited_h2_direct")" "已有直连 H2 仅导出一条链接"
expect_absent "$tmp/menu-options" '^Cloudflare CDN +:|^(客户端 CF 端口|服务端口) +:'

printf '==> 直接以 Cloudflare CDN 模式搭建 XHTTP H2\n'
printf '%s\n' 'xhttp-tls' > "$tmp/choose"
printf '%s\n' 'jp-xhttp-cf' 'cf.example.org' '8443' > "$tmp/input"
deploy_nodes_interactive </dev/null > "$tmp/deployed_h2_cf"
assert_eq '[true,443,"jp-xhttp-cf.example.com","cf.example.org",false]' \
  "$(nodes_read | jq -c '.["xhttp-tls"] | [.cf_cdn, .client_port, .sni, .preferred_address, has("address")]')" \
  "直接部署 XHTTP H2 CF CDN 节点"
expect_link "$tmp/deployed_h2_cf" '^vless://[^@]+@cf\.example\.org:8443\?[^#]*sni=jp-xhttp-cf\.example\.com[^#]*host=jp-xhttp-cf\.example\.com'
expect_link "$tmp/deployed_h2_cf" 'DNS 解析：jp-xhttp-cf\.example\.com.*HTTP/2 to Origin'
assert_eq 3 "$(grep -c '^vless://' "$tmp/deployed_h2_cf")" "同一 H2 入站导出三条链接"
expect_link "$tmp/deployed_h2_cf" '^vless://[^@]+@cf\.example\.org:8443\?[^#]*sni=jp-xhttp-cf\.example\.com[^#]*alpn=h3&type=xhttp&host=jp-xhttp-cf\.example\.com[^#]*mode=packet-up#jp-CDN-H3$'
assert_eq '["h2"]' "$(jq -c '.inbounds[] | select(.tag == "rainbow-xhttp-tls") | .streamSettings.tlsSettings.alpn' "$XRAY_CONFIG")" "H3 链接不增加或改变源站 H2 入站"
new_h2=$(nodes_read | jq -c '.["xhttp-tls"]')
PUBLIC_IPV4="" PUBLIC_IPV6=2001:db8::1 render_node_links xhttp-tls "$new_h2" > "$tmp/ipv6_h2"
expect_link "$tmp/ipv6_h2" '^vless://[^@]+@\[2001:db8::1\]:[0-9]+\?.*#jp-IP-H2$'
PUBLIC_IPV4="" PUBLIC_IPV6="" render_node_links xhttp-tls "$new_h2" > "$tmp/no_ip_h2"
expect_absent "$tmp/no_ip_h2" 'IP-H2'
assert_eq 2 "$(grep -c '^vless://' "$tmp/no_ip_h2")" "无公网 IP 时保留两条 CDN 链接"

before_restarts=$(<"$tmp/restarts")
printf '%s\n' 'xhttp-tls' '服务端口' '保存并应用' > "$tmp/choose"
printf '%s\n' '' > "$tmp/input"
manage_edit_node </dev/null > "$tmp/edited_h2_pref"
expect_link "$tmp/edited_h2_pref" '^vless://[^@]+@cf\.example\.org:443\?'
assert_eq "$before_restarts" "$(<"$tmp/restarts")" "仅修改 H2 优选端口不重启"

printf '==> 批量搭建时先填节点参数，再询问 WARP 和 VLESS ENC\n'
mkdir -p "$WARP_HOME"
printf '%s\n' 'PrivateKey = test-private' 'Address = 172.16.0.2/32' \
  'PublicKey = test-public' 'Endpoint = 192.0.2.1:2408' > "$WGCF_PROFILE"
CONFIRM_WARP=1
: > "$tmp/prompt-order"
printf '%s\n' 'ws;tunnel-quick;tunnel-named;tuic' > "$tmp/choose"
printf '%s\n' 'jp-ws' 'ws.edge.example' '2053' '2001:db8::2' '65536' '8443' \
  'jp-tunnel.example.com' 'test-token' 'named.edge.example' '' > "$tmp/input"
printf '%s\n' yes no yes > "$tmp/enc"
deploy_nodes_interactive </dev/null > "$tmp/deployed_enc" 2> "$tmp/deployed_warnings"
CONFIRM_WARP=0
assert_eq $'input\nwarp\nenc\nenc\nenc' \
  "$(awk '$0 != "input" || last != "input" { print } { last = $0 }' "$tmp/prompt-order")" \
  "填完所有节点参数后统一询问 WARP，再逐一询问 ENC"
assert_eq '[true,true,true,true,false]' \
  "$(nodes_read | jq -c '[.ws.warp, .["tunnel-quick"].warp, .["tunnel-named"].warp, .tuic.warp, .raw.warp]')" \
  "WARP 只应用到本次所选节点"
expect_link "$tmp/deployed_warnings" '1-65535'
for pair in 'ws:WS' 'tunnel-named:TUNNEL'; do
  assert_eq 'test-dec' "$(jq -r --arg tag "rainbow-${pair%:*}" '.inbounds[] | select(.tag == $tag) | .settings.decryption' "$XRAY_CONFIG")" \
    "${pair%:*} 启用服务端解密"
  expect_link "$tmp/deployed_enc" "^vless://[^?]+\\?encryption=test%2[Ff]enc&.*#jp-${pair#*:}-WARP$"
done
assert_eq '["none","none"]' "$(nodes_read | jq -c '.["tunnel-quick"] | [.decryption, .encryption]')" \
  "临时隧道选择关闭时不继承前一个节点的密钥"
expect_link "$tmp/deployed_enc" '^vless://[^@]+@ws\.edge\.example:2053\?[^#]*sni=jp-ws\.example\.com[^#]*host=jp-ws\.example\.com'
expect_link "$tmp/deployed_enc" '^vless://[^@]+@\[2001:db8::2\]:8443\?encryption=none&[^#]*sni=fresh\.trycloudflare\.com[^#]*host=fresh\.trycloudflare\.com.*#jp-TUNNEL-WARP$'
expect_link "$tmp/deployed_enc" '^vless://[^@]+@named\.edge\.example:443\?[^#]*sni=jp-tunnel\.example\.com'

printf '==> 节点级 WARP 开关与出站 IP 优先级\n'
for spec in 'tunnel-quick:IPv4' 'tunnel-named:IPv6' 'anytls:IPv4' 'hysteria2:IPv6'; do
  key=${spec%:*}
  {
    printf '%s\n' "$key" '出站 IP 优先级' "优先 ${spec#*:}"
    if [[ "$key" == anytls || "$key" == hysteria2 ]]; then
      printf '%s\n' 'WARP 出站' '开启'
    fi
    printf '%s\n' '保存并应用'
  } > "$tmp/choose"
  manage_edit_node </dev/null > "$tmp/warp_edit"
  expect_link "$tmp/warp_edit" '#jp-.*-WARP$'
done
assert_eq '["prefer_ipv4","prefer_ipv6","prefer_ipv4","prefer_ipv6"]' \
  "$(nodes_read | jq -c '[.["tunnel-quick"], .["tunnel-named"], .anytls, .hysteria2] | map(.warp_ip_strategy)')" \
  "按节点保存优先策略"
assert_eq '["ForceIPv4v6","ForceIPv6v4"]' \
  "$(jq -c '[.outbounds[] | select(.protocol == "loopback" and .settings.inboundTag == "rainbow-warp-resolved").targetStrategy]' "$XRAY_CONFIG")" \
  "Xray 两套优先策略复用同一个 WireGuard 出站，保留逐包目标"
assert_eq '["rainbow-warp"]' \
  "$(jq -c '[.outbounds[] | select(.protocol == "wireguard").tag]' "$XRAY_CONFIG")" \
  "Xray 没有复制隧道"
assert_eq '[["rainbow-tunnel-quick"],["rainbow-tunnel-named"],["rainbow-tunnel-named","rainbow-tunnel-quick","rainbow-warp-resolved","rainbow-ws"]]' \
  "$(jq -c '[.routing.rules[].inboundTag | sort]' "$XRAY_CONFIG")" "Xray 先匹配指定节点，解析后的流量走共享 WARP"
assert_eq '["rainbow-tunnel-named","rainbow-tunnel-quick"]' \
  "$(jq -c '[.inbounds[] | select(.sniffing.routeOnly == true).tag] | sort' "$XRAY_CONFIG")" "仅优先模式保留原始 IP 目标"
assert_eq '["rainbow-warp"]' "$(jq -c '[.endpoints[].tag]' "$SING_BOX_CONFIG")" "sing-box 没有复制隧道"
assert_eq '[[["rainbow-anytls"],"resolve","prefer_ipv4",null],[["rainbow-hysteria2"],"resolve","prefer_ipv6",null],[["rainbow-anytls","rainbow-hysteria2","rainbow-tuic"],"route",null,"rainbow-warp"]]' \
  "$(jq -c '[.route.rules[] | [(.inbound | sort),.action,.strategy,.outbound]]' "$SING_BOX_CONFIG")" \
  "sing-box 按节点按序匹配解析规则和共享 WARP"
assert_eq 'direct' "$(jq -r '.route.final' "$SING_BOX_CONFIG")" "未开启 WARP 的节点仍默认直出"

for key in tunnel-quick tunnel-named anytls hysteria2; do
  printf '%s\n' "$key" 'WARP 出站' '关闭（直出）' '保存并应用' > "$tmp/choose"
  manage_edit_node </dev/null > "$tmp/direct_edit"
  expect_absent "$tmp/direct_edit" '#jp-.*-WARP$'
done
assert_eq '["ForceIPv4v6","ForceIPv6v4"]' \
  "$(jq -c '[.outbounds[] | select(.protocol == "freedom" and .tag != "direct" and
    .targetStrategy == .settings.targetStrategy and .targetStrategy == .streamSettings.sockopt.domainStrategy) | .targetStrategy]' "$XRAY_CONFIG")" \
  "Xray 直出节点的目标解析和 UDP 逐包解析都保留两种优先级"
assert_eq '[[["rainbow-tunnel-quick"],"rainbow-direct-prefer_ipv4"],[["rainbow-tunnel-named"],"rainbow-direct-prefer_ipv6"],[["rainbow-ws"],"rainbow-warp"]]' \
  "$(jq -c '[.routing.rules[] | [.inboundTag,.outboundTag]]' "$XRAY_CONFIG")" "Xray 直出优先级不会走 WARP"
assert_eq '[[["rainbow-anytls"],"resolve","prefer_ipv4",null],[["rainbow-hysteria2"],"resolve","prefer_ipv6",null],[["rainbow-tuic"],"route",null,"rainbow-warp"]]' \
  "$(jq -c '[.route.rules[] | [.inbound,.action,.strategy,.outbound]]' "$SING_BOX_CONFIG")" "sing-box 直出节点先解析，再走默认的 direct 出站"
assert_eq '直出 · 优先 IPv6' "$(node_egress_label "$(nodes_read | jq -c '.hysteria2')")" "摘要显示直出优先级"

: > "$tmp/menu-options"
before_restarts=$(<"$tmp/restarts")
printf '%s\n' 'hysteria2' '出站 IP 优先级' '优先 IPv4' '保存并应用' > "$tmp/choose"
manage_edit_node </dev/null >/dev/null
expect_link "$tmp/menu-options" '^WARP 出站 +: 关闭（直出）$'
expect_link "$tmp/menu-options" '^出站 IP 优先级 +: 优先 IPv6$'
assert_eq '[false,"prefer_ipv4"]' "$(nodes_read | jq -c '.hysteria2 | [.warp,.warp_ip_strategy]')" "修改优先级不打开 WARP"
assert_eq "$before_restarts"$'\n'"$SING_BOX_SERVICE" "$(<"$tmp/restarts")" "直出优先级更改后应用内核配置"
assert_eq '["rainbow-anytls","rainbow-hysteria2"]' \
  "$(jq -c '.route.rules[] | select(.strategy == "prefer_ipv4") | .inbound' "$SING_BOX_CONFIG")" "保存后直出采用新优先级"
printf '%s\n' 'hysteria2' 'WARP 出站' '开启' '保存并应用' > "$tmp/choose"
manage_edit_node </dev/null >/dev/null
assert_eq '[[["rainbow-anytls","rainbow-hysteria2"],"prefer_ipv4",null],[["rainbow-hysteria2","rainbow-tuic"],null,"rainbow-warp"]]' \
  "$(jq -c '[.route.rules[] | [(.inbound | sort),.strategy,.outbound]]' "$SING_BOX_CONFIG")" "重新开启 WARP 保留优先级"
printf '%s\n' 'hysteria2' '出站 IP 优先级' '默认' '保存并应用' > "$tmp/choose"
manage_edit_node </dev/null >/dev/null
assert_eq '[true,false]' "$(nodes_read | jq -c '.hysteria2 | [.warp,has("warp_ip_strategy")]')" "切回默认不关闭 WARP"
assert_eq '["rainbow-anytls"]' \
  "$(jq -c '.route.rules[] | select(.action == "resolve") | .inbound' "$SING_BOX_CONFIG")" "默认策略不附加解析规则"

old_quick=$(nodes_read | jq -c '.["tunnel-quick"]')
old_xray=$(<"$XRAY_CONFIG")
before_restarts=$(<"$tmp/restarts")
printf '%s\n' 'tunnel-quick' '出站 IP 优先级' '优先 IPv6' '保存并应用' '放弃并返回' > "$tmp/choose"
REJECT_CORE_CONFIG=1 manage_edit_node </dev/null > "$tmp/rejected_ip_strategy" 2>&1
expect_link "$tmp/rejected_ip_strategy" '已恢复原节点配置'
assert_eq "$old_quick" "$(nodes_read | jq -c '.["tunnel-quick"]')" "内核校验失败时保留节点原有策略"
assert_eq "$old_xray" "$(<"$XRAY_CONFIG")" "内核校验失败时不替换现有配置"
assert_eq "$before_restarts" "$(<"$tmp/restarts")" "内核校验失败时不重启"

printf '==> 编辑两种隧道的优选端口，清空优选后走隧道域名 443\n'
before_restarts=$(<"$tmp/restarts")
before_tunnel_ports=$(nodes_read | jq -c '[.["tunnel-quick"].port, .["tunnel-named"].port]')
printf '%s\n' 'tunnel-quick' '服务端口' '保存并应用' > "$tmp/choose"
printf '%s\n' '9443' > "$tmp/input"
manage_edit_node </dev/null > "$tmp/edited_quick_pref"
expect_link "$tmp/edited_quick_pref" '^vless://[^@]+@\[2001:db8::2\]:9443\?[^#]*sni=fresh\.trycloudflare\.com[^#]*host=fresh\.trycloudflare\.com'

printf '%s\n' 'tunnel-named' '服务端口' '保存并应用' > "$tmp/choose"
printf '%s\n' '10443' > "$tmp/input"
manage_edit_node </dev/null > "$tmp/edited_named_pref"
expect_link "$tmp/edited_named_pref" '^vless://[^@]+@named\.edge\.example:10443\?[^#]*sni=jp-tunnel\.example\.com'
expect_absent "$tmp/edited_named_pref" '隧道路由：'

printf '%s\n' 'tunnel-named' '服务域名' '保存并应用' > "$tmp/choose"
printf '%s\n' '' > "$tmp/input"
manage_edit_node </dev/null > "$tmp/cleared_named_pref"
expect_link "$tmp/cleared_named_pref" '^vless://[^@]+@jp-tunnel\.example\.com:443\?'
assert_eq false "$(nodes_read | jq '.["tunnel-named"] | has("preferred_port")')" "清空地址移除优选端口"
assert_eq "$before_restarts" "$(<"$tmp/restarts")" "编辑优选端口不重启内核或隧道"
assert_eq "$before_tunnel_ports" "$(nodes_read | jq -c '[.["tunnel-quick"].port, .["tunnel-named"].port]')" "本地回源端口不变"

printf '==> 固定隧道原地更换 Token\n'
: > "$tmp/menu-options"
printf '%s\n' 'tunnel-quick' '放弃并返回' > "$tmp/choose"
manage_edit_node </dev/null >/dev/null
expect_absent "$tmp/menu-options" '^修改 Cloudflare Tunnel Token$'

before_restarts=$(<"$tmp/restarts")
before_nodes=$(nodes_read)
old_named_link=$(render_node_links tunnel-named "$(jq -c '.["tunnel-named"]' <<<"$before_nodes")")
printf '%s\n' 'tunnel-named' '修改 Cloudflare Tunnel Token' '放弃并返回' > "$tmp/choose"
printf '%s\n' 'cancelled-test-token' > "$tmp/input"
CONFIRM_TUNNEL_TOKEN=0 manage_edit_node </dev/null >/dev/null
assert_eq 'test-token' "$(<"$CF_NAMED_TOKEN")" "取消确认不修改 Token"
assert_eq "$before_restarts" "$(<"$tmp/restarts")" "取消确认不重启隧道"

printf '%s\n' 'tunnel-named' '修改 Cloudflare Tunnel Token' '放弃并返回' > "$tmp/choose"
printf '%s\n' ' rotated-test-token ' > "$tmp/input"
manage_edit_node </dev/null > "$tmp/rotated_token"
expect_link "$tmp/menu-options" '^修改 Cloudflare Tunnel Token$'
expect_link "$tmp/rotated_token" '节点已重新连接'
expect_absent "$tmp/rotated_token" 'rotated-test-token'
grep -Fx -- "$old_named_link" "$tmp/rotated_token" >/dev/null
assert_eq 'rotated-test-token' "$(<"$CF_NAMED_TOKEN")" "保存去除首尾空白的新 Token"
assert_eq 'rotated-test-token' "$(<"$tmp/running-token")" "隧道重启使用新 Token"
assert_eq "$CF_NAMED_TOKEN" "$(find "$CF_NAMED_TOKEN" -perm 0600 -print)" "Token 文件仅所有者可读写"
assert_eq "$before_nodes" "$(nodes_read)" "更新 Token 不改变任何节点配置"
assert_eq "$before_restarts"$'\n'"$CF_NAMED_SERVICE" "$(<"$tmp/restarts")" "只重启固定隧道"

before_restarts=$(<"$tmp/restarts")
printf '%s\n' 'tunnel-named' '修改 Cloudflare Tunnel Token' '放弃并返回' > "$tmp/choose"
printf '%s\n' 'rejected-test-token' > "$tmp/input"
(
  sleep() { :; }
  manage_edit_node </dev/null > "$tmp/rejected_token" 2>&1
)
expect_link "$tmp/rejected_token" '新 Token 未能连通，已恢复原 Token'
expect_absent "$tmp/rejected_token" '节点已重新连接|rejected-test-token'
assert_eq 'rotated-test-token' "$(<"$CF_NAMED_TOKEN")" "启动后连不通时回滚 Token"
assert_eq 'rotated-test-token' "$(<"$tmp/running-token")" "使用旧 Token 重新启动隧道"
assert_eq "$before_restarts"$'\n'"$CF_NAMED_SERVICE"$'\n'"$CF_NAMED_SERVICE" "$(<"$tmp/restarts")" "连接失败时只重启固定隧道并回滚"

printf '==> ACME 证书同域名更新、换域名失败回滚、迁移及卸载\n'
nodes_set tuic "$(nodes_read | jq -c '.tuic | .address = .sni')"
before_nodes=$(nodes_read)
: > "$tmp/menu-options"
printf '%s\n' 'EXAMPLE.COM.' 'dns-test-token-updated' > "$tmp/input"
configure_acme_interactive </dev/null > "$tmp/acme-same"
expect_absent "$tmp/menu-options" '更新节点证书|卸载不兼容的节点'
assert_eq "$before_nodes" "$(nodes_read)" "同域名更新不修改节点"
assert_eq 'dns-test-token-updated' "$(<"$ACME_TOKEN_FILE")" "同域名更新保存新续期凭据"

# 模拟升级前由 Requires 绑定 Xray、连带重启就会改域名的临时隧道。
quick_unit="$SYSTEMD_DIR/$CF_QUICK_SERVICE.service"
sed "s/^Wants=/Requires=/" "$quick_unit" > "$tmp/legacy-quick-unit"
cp "$tmp/legacy-quick-unit" "$quick_unit"
systemctl daemon-reload
printf '# 原有自定义注释\n' >> "$SYSTEMD_DIR/$ACME_TIMER"
printf '# 原有自定义注释\n' >> "$SYSTEMD_DIR/$ACME_SERVICE.service"
old_timer=$(<"$SYSTEMD_DIR/$ACME_TIMER")
old_acme_service=$(<"$SYSTEMD_DIR/$ACME_SERVICE.service")
old_cert=$(<"$ACME_CERT")
old_key=$(<"$ACME_KEY")
old_xray=$(<"$XRAY_CONFIG")
old_sb=$(<"$SING_BOX_CONFIG")
before_restarts=$(<"$tmp/restarts")
assert_old_acme_state() {
  assert_eq 'example.com' "$(acme_domain)" "根域名不变"
  assert_eq 'dns-test-token-updated' "$(<"$ACME_TOKEN_FILE")" "保留旧续期凭据"
  assert_eq "$old_cert" "$(<"$ACME_CERT")" "保留旧证书"
  assert_eq "$old_key" "$(<"$ACME_KEY")" "保留旧私钥"
  assert_eq "$old_xray" "$(<"$XRAY_CONFIG")" "保留旧 Xray 配置"
  assert_eq "$old_sb" "$(<"$SING_BOX_CONFIG")" "保留旧 sing-box 配置"
  assert_eq "$before_nodes" "$(nodes_read)" "保留原有节点"
  assert_eq "$old_timer" "$(<"$SYSTEMD_DIR/$ACME_TIMER")" "保留原 timer 单元文件"
  assert_eq "$old_acme_service" "$(<"$SYSTEMD_DIR/$ACME_SERVICE.service")" "保留原续期 service 单元文件"
  if ! cmp -s "$tmp/legacy-quick-unit" "$quick_unit" || [[ ! -f "$tmp/quick-requires-xray" ]]; then
    echo '回滚后未恢复原隧道依赖' >&2
    exit 1
  fi
}
printf '%s\n' 'example.net' > "$tmp/input"
printf '%s\n' '取消' > "$tmp/choose"
configure_acme_interactive </dev/null > "$tmp/acme-cancelled"
assert_old_acme_state

printf '%s\n' 'example.com' 'new-dns-token' > "$tmp/input"
if ACME_CERT_OVERRIDE=wrong.example configure_acme_interactive </dev/null > "$tmp/acme-invalid-same" 2>&1; then
  echo '同域名更新也应拒绝错误 SAN' >&2
  exit 1
fi
assert_old_acme_state
cmp "$ACME_CERT" "$ACME_DATA/certificates/example.com.crt"
cmp "$ACME_KEY" "$ACME_DATA/certificates/example.com.key"

for failure in 'ACME_ISSUE_FAIL=1' 'ACME_CERT_OVERRIDE=wrong.example' 'INTERRUPT_ACME_PUBLISH=1' \
  'REJECT_CORE_CONFIG=1' 'REJECT_ACME_RESTART_DOMAIN=example.net' 'ACME_TIMER_FAIL=1'; do
  if [[ "$failure" == ACME_TIMER_FAIL=* ]]; then
    rm -f "$tmp/timer-active" "$tmp/timer-enabled"
  fi
  before_restarts=$(<"$tmp/restarts")
  printf '%s\n' 'example.net' 'new-dns-token' > "$tmp/input"
  printf '%s\n' '更新节点证书' > "$tmp/choose"
  if (export "${failure?}"; configure_acme_interactive </dev/null) > "$tmp/acme-rejected" 2>&1; then
    echo "更新失败不应提交：$failure" >&2
    exit 1
  fi
  assert_old_acme_state
  expect_absent "$tmp/acme-rejected" '重新导入以下链接'
  if [[ -e "$ACME_DATA/certificates/example.net.crt" || -e "$ACME_DATA/certificates/example.net.key" ]]; then
    echo "回滚后不应保留新域名的续期产物：$failure" >&2
    exit 1
  fi
  if [[ "$failure" == REJECT_ACME_RESTART_DOMAIN=* || "$failure" == ACME_TIMER_FAIL=* ]]; then
    cores=$'\n'"$XRAY_SERVICE"$'\n'"$SING_BOX_SERVICE"
    assert_eq "$before_restarts$cores$cores" "$(<"$tmp/restarts")" "应用失败后以原证书重启内核"
  else
    assert_eq "$before_restarts" "$(<"$tmp/restarts")" "签发、校验失败或提前终止不重启内核"
  fi
done
[[ ! -e "$tmp/timer-active" && ! -e "$tmp/timer-enabled" ]]

printf '%s\n' 'example.net' 'new-dns-token' > "$tmp/input"
printf '%s\n' '更新节点证书' > "$tmp/choose"
configure_acme_interactive </dev/null > "$tmp/acme-migrated"
assert_eq 'example.net' "$(acme_domain)" "切换根域名"
assert_eq 'new-dns-token' "$(<"$ACME_TOKEN_FILE")" "换域名后保存新续期凭据"
assert_eq 'rotated-test-token' "$(<"$CF_NAMED_TOKEN")" "固定隧道 Token 不变"
expect_link "$quick_unit" '^Wants=rainbow-xray\.service$'
assert_eq "$(jq -S 'del(.ws.sni, .["xhttp-tls"].sni, .["xhttp-h3"].sni, .tuic.sni, .tuic.address, .anytls.sni, .hysteria2.sni)' <<<"$before_nodes")" \
  "$(nodes_read | jq -S 'del(.ws.sni, .["xhttp-tls"].sni, .["xhttp-h3"].sni, .tuic.sni, .tuic.address, .anytls.sni, .hysteria2.sni)')" "ACME 节点只更新 SNI 及同名入口，其余配置和临时隧道域名不变"
expect_link "$tmp/acme-migrated" 'jp-ws\.example\.com → jp-ws\.example\.net'
expect_link "$tmp/acme-migrated" 'Origin Rule 匹配 Hostname 等于 jp-ws\.example\.net'
expect_link "$tmp/acme-migrated" '^vless://.*sni=jp-ws\.example\.net.*host=jp-ws\.example\.net'
expect_link "$tmp/acme-migrated" 'DNS 解析：将 example\.net 指向 .*仅 DNS'
expect_link "$tmp/acme-migrated" '^tuic://[^@]+@example\.net:.*sni=example\.net'
expect_link "$XRAY_CONFIG" 'jp-ws\.example\.net'

acme_renew > "$tmp/acme-renewed"
expect_link "$tmp/acme-renewed" '已续期并重载服务'
assert_eq 'example.net' "$(acme_domain)" "自动续期使用迁移后的根域名"
cmp "$ACME_CERT" "$ACME_DATA/certificates/example.net.crt"

before_nodes=$(nodes_read)
printf '%s\n' 'jp-ws.example.net' 'other-dns-token' > "$tmp/input"
printf '%s\n' '卸载不兼容的节点' > "$tmp/choose"
configure_acme_interactive </dev/null > "$tmp/acme-uninstalled"
assert_eq 'jp-ws.example.net' "$(acme_domain)" "卸载路径也切换到新证书"
assert_eq "$(jq -S 'del(.["xhttp-tls"], .["xhttp-h3"], .tuic, .anytls, .hysteria2)' <<<"$before_nodes")" \
  "$(nodes_read | jq -S .)" "只卸载新证书不覆盖的 ACME 节点；保留 WS、REALITY 和隧道"
assert_eq 5 "$(jq '.inbounds | length' "$XRAY_CONFIG")" "卸载后 Xray 配置更新"
assert_eq 0 "$(jq '.inbounds | length' "$SING_BOX_CONFIG")" "卸载后 sing-box 配置更新"

printf '==> 批量卸载节点\n'
nodes_read | jq -r 'keys | join(";")' > "$tmp/choose"
manage_remove_nodes </dev/null >/dev/null
assert_eq '{}' "$(nodes_read | jq -c .)" "已删除全部节点记录"
assert_eq $'[]\n[]' "$(jq -c '.inbounds' "$XRAY_CONFIG" "$SING_BOX_CONFIG")" "两个内核均已清空入站"
[[ ! -e "$SYSTEMD_DIR/$CF_QUICK_SERVICE.service" && ! -e "$SYSTEMD_DIR/$CF_NAMED_SERVICE.service" ]] \
  || { echo "卸载后不应保留隧道服务" >&2; exit 1; }
printf '==> 主流程检查通过\n'
