#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home" CERT_EVENTS="$tmp/events" CERT_FIXTURE="$tmp"
mkdir -p "$HOME" "$tmp/systemd" "$tmp/work"
# Redirect the two systemd unit output paths; all systemctl calls are mocked.
sed "s|/etc/systemd/system|$tmp/systemd|g" "$root/rainbow.sh" > "$tmp/rainbow.sh"
# shellcheck source=rainbow.sh
source "$tmp/rainbow.sh"
TMP_DIR="$tmp/work"
require_root() { :; }
require_commands() { :; }
init_temp_dir() { :; }

flock() {
  [[ "$*" != 7 ]] || return 0
  printf 'lock %s\n' "$2" >> "$CERT_EVENTS"
  [[ "$1" == -n && ! -e "$tmp/busy-$2" ]]
}
require_no_pending_changes() {
  printf 'guard %s\n' "${1##*/}" >> "$CERT_EVENTS"
  [[ ! -e "$1/pending" ]]
}
run_lego() {
  printf 'lego\n' >> "$CERT_EVENTS"
  install -d "$ACME_DATA_HOME/certificates" || return 1
  cp "$tmp/next.crt" "$ACME_DATA_HOME/certificates/$1.crt" || return 1
  cp "$tmp/next.key" "$ACME_DATA_HOME/certificates/$1.key"
}
install_lego() { [[ -x "$ACME_BIN" ]]; }
install() {
  if [[ -e "$tmp/fail-install" && "${*: -1}" == "$(cat "$tmp/fail-install")" ]]; then
    command rm "$tmp/fail-install"
    return 1
  fi
  command install "$@"
}
rm() {
  if [[ -e "$tmp/fail-rm" && "${*: -1}" == "$(cat "$tmp/fail-rm")" ]]; then
    local path=${*: -1}
    command rm "$tmp/fail-rm" "$path/certificates/example.test.key"
    return 1
  fi
  command rm "$@"
}
systemctl() {
  local unit=${*: -1} state="$tmp/state-${*: -1}"
  case "$1" in
    is-enabled) cat "$tmp/timer-enabled"; [[ $(cat "$tmp/timer-enabled") == enabled* ]] ;;
    is-active) [[ -f "$state" ]] ;;
    daemon-reload) printf 'daemon-reload\n' >> "$CERT_EVENTS" ;;
    enable|disable|start|stop|restart)
      printf '%s\n' "$*" >> "$CERT_EVENTS"
      case "$1:$unit" in
        enable:"$ACME_TIMER")
          if [[ "$*" == *--runtime* ]]; then printf 'enabled-runtime\n'; else printf 'enabled\n'; fi > "$tmp/timer-enabled"
          if [[ "$*" == *--now* ]]; then touch "$state"; fi ;;
        disable:"$ACME_TIMER") printf 'disabled\n' > "$tmp/timer-enabled"
          if [[ "$*" == *--now* ]]; then command rm -f "$state"; fi ;;
        restart:"$XRAY_SERVICE")
          command rm -f "$tmp/state-$CLOUDFLARED_SERVICE" "$tmp/state-$CLOUDFLARED_NAMED_SERVICE"
          cp "$XRAY_HOME/config.json" "$tmp/xray-runtime" ;;
        restart:"$SING_BOX_SERVICE") cp "$SING_BOX_HOME/config.json" "$tmp/sing-box-runtime" ;;
        start:*) touch "$state" ;;
        stop:*) command rm -f "$state" ;;
      esac
      if [[ -e "$tmp/fail-service" && "$*" == "$(cat "$tmp/fail-service")" ]]; then
        command rm "$tmp/fail-service"
        return 1
      fi
      if [[ -e "$tmp/signal-service" && "$*" == "$(cat "$tmp/signal-service")" ]]; then
        command rm "$tmp/signal-service"
        # shellcheck disable=SC2016
        sh -c 'kill -TERM "$PPID"'
      fi
      ;;
    *) printf 'Unexpected systemctl: %s\n' "$*" >&2; return 2 ;;
  esac
}
detect_public_ipv6_addresses() { return 1; }

must_fail() { if "$@" > "$tmp/failed-output" 2>&1; then printf 'Unexpected success: %s\n' "$*" >&2; return 1; fi; }
assert_no_changes() { diff -r "$RAINBOW_HOME" "$tmp/original"; }
assert_recovered() {
  assert_no_changes
  cmp "$XRAY_HOME/config.json" "$tmp/xray-runtime"
  if [[ -e "$tmp/sing-box-runtime" ]]; then cmp "$SING_BOX_HOME/config.json" "$tmp/sing-box-runtime"; fi
  [[ $(cat "$tmp/timer-enabled") == enabled ]]
  systemctl is-active --quiet "$ACME_TIMER"
  systemctl is-active --quiet "$CLOUDFLARED_SERVICE"
  systemctl is-active --quiet "$CLOUDFLARED_NAMED_SERVICE"
}

mkdir -p "$XRAY_HOME" "$SING_BOX_HOME" "$SELF_SIGNED_TLS_HOME" "$ACME_TLS_HOME" "$ACME_DATA_HOME/certificates"
cat > "$XRAY_HOME/xray" <<'SH'
#!/usr/bin/env bash
printf 'validate xray\n' >> "$CERT_EVENTS"
[[ "$1 $2 $3" == 'run -test -config' && -s "$4" ]]
SH
cat > "$SING_BOX_HOME/sing-box" <<'SH'
#!/usr/bin/env bash
printf 'validate sing-box\n' >> "$CERT_EVENTS"
[[ "$1 $2" == 'check -c' && -s "$3" && ! -f "$CERT_FIXTURE/fail-validation" ]]
SH
cp "$XRAY_HOME/xray" "$ACME_BIN"
chmod +x "$XRAY_HOME/xray" "$SING_BOX_HOME/sing-box" "$ACME_BIN"

# Real certificate fixtures, with only fixture-local paths and no CA/network calls.
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 2 \
  -subj /CN=rainbow.local -config <(printf '[req]\ndistinguished_name=dn\n[dn]\n') \
  -out "$SELF_SIGNED_TLS_CERT" -keyout "$SELF_SIGNED_TLS_KEY" 2> "$tmp/openssl.log"
cp "$SELF_SIGNED_TLS_CERT" "$tmp/cn-only"
cp "$SELF_SIGNED_TLS_KEY" "$tmp/cn-only.key"
(
  lock_both_cores
  ensure_self_signed_certificate
)
cmp "$tmp/cn-only" "$SELF_SIGNED_TLS_CERT"
must_fail self_signed_certificate_has_san "$SELF_SIGNED_TLS_CERT"
generate_self_signed_certificate "$tmp/generated.crt" "$tmp/generated.key"
self_signed_certificate_has_san "$tmp/generated.crt"
certificate_matches_hostname "$tmp/generated.crt" rainbow.local
must_fail certificate_matches_hostname "$tmp/generated.crt" wrong.test
must_fail validate_certificate_key_pair "$tmp/generated.crt" "$tmp/cn-only.key"
(
  # shellcheck disable=SC2329 # Called by the sourced hostname checker.
  openssl() { printf 'Hostname wrong.test does NOT match certificate\n'; return 0; }
  must_fail certificate_matches_hostname "$tmp/generated.crt" wrong.test
)
for name in old next; do
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 2 \
    -subj /CN=example.test \
    -config <(printf '[req]\ndistinguished_name=dn\nx509_extensions=tls\n[dn]\n[tls]\nsubjectAltName=DNS:example.test,DNS:*.example.test\n') \
    -out "$tmp/$name.crt" -keyout "$tmp/$name.key" 2> "$tmp/openssl.log"
done
cp "$tmp/old.crt" "$ACME_TLS_CERT"
cp "$tmp/old.key" "$ACME_TLS_KEY"
cp "$tmp/old.crt" "$ACME_DATA_HOME/certificates/example.test.crt"
cp "$tmp/old.key" "$ACME_DATA_HOME/certificates/example.test.key"
printf 'old-token' > "$ACME_CF_TOKEN_FILE"
printf 'example.test\n' > "$TLS_DOMAIN_FILE"
valid_acme_certificate
must_fail validate_certificate_pair 'wrong.test' "$ACME_TLS_CERT" "$ACME_TLS_KEY"

jq -n --arg cert "$ACME_TLS_CERT" '{inbounds:[
  {tag:"rainbow-vless-ws",protocol:"vless",streamSettings:{tlsSettings:{certificates:[{certificateFile:$cert}]}}},
  {tag:"custom-xray",protocol:"socks"}]}' > "$XRAY_HOME/config.json"
jq -n --arg key "$ACME_TLS_KEY" --arg self "$SELF_SIGNED_TLS_CERT" '{inbounds:[
  {tag:"rainbow-tuic",type:"tuic",tls:{key_path:$key}},
  {tag:"rainbow-hysteria2",type:"hysteria2",tls:{certificate_path:$self}},
  {tag:"custom-sing",type:"socks"}]}' > "$SING_BOX_HOME/config.json"
for path in "$XRAY_HOME/client-ws.txt" "$XRAY_HOME/client-ws.enc" "$XRAY_HOME/client.txt" \
  "$SING_BOX_HOME/client-tuic.txt" "$SING_BOX_HOME/client.txt"; do printf 'persistent\n' > "$path"; done
printf 'enabled\n' > "$tmp/timer-enabled"
for unit in "$XRAY_SERVICE" "$SING_BOX_SERVICE" "$CLOUDFLARED_SERVICE" "$CLOUDFLARED_NAMED_SERVICE" "$ACME_TIMER"; do
  touch "$tmp/state-$unit"
done
printf 'old timer unit\n' > "$tmp/systemd/$ACME_TIMER"
printf 'old service unit\n' > "$tmp/systemd/$ACME_SERVICE.service"
cp -R "$RAINBOW_HOME" "$tmp/original"

# Surviving unmanaged inbounds may reference either ACME file, even when sharing a managed-looking tag.
for engine in xray sing-box; do
  if [[ "$engine" == xray ]]; then
    path="$XRAY_HOME/config.json"
    jq --arg key "$ACME_TLS_KEY" '.inbounds[1].streamSettings.tlsSettings.certificates = [{keyFile:$key}]' "$path" > "$tmp/custom"
  else
    path="$SING_BOX_HOME/config.json"
    jq --arg cert "$ACME_TLS_CERT" '.inbounds[2] += {tag:"rainbow-anytls",tls:{certificate_path:$cert}}' "$path" > "$tmp/custom"
  fi
  cp "$tmp/custom" "$path"
  : > "$CERT_EVENTS"
  must_fail remove_acme_certificate 1
  grep -Fq '有自定义入站引用' "$tmp/failed-output"
  cmp "$tmp/custom" "$path"
  ! grep -Eq '^(disable|restart)' "$CERT_EVENTS" || exit 1
  cp "$tmp/original/$engine/config.json" "$path"
done

: > "$CERT_EVENTS"
touch "$tmp/fail-validation"
must_fail remove_acme_certificate 1
printf 'lock 9\nlock 8\nguard xray\nguard sing-box\nvalidate xray\nvalidate sing-box\n' > "$tmp/expected"
diff -u "$tmp/expected" "$CERT_EVENTS"
assert_no_changes
command rm "$tmp/fail-validation"

touch "$SING_BOX_HOME/pending"
must_fail remove_acme_certificate 1
must_fail renew_acme_certificate
command rm "$SING_BOX_HOME/pending"
assert_no_changes

# Even if live nodes do not use ACME, a pending node prevents replacing it.
(
  cp "$XRAY_HOME/config.json" "$tmp/live-xray"
  cp "$SING_BOX_HOME/config.json" "$tmp/live-sing"
  pending="$SING_BOX_HOME/.pending-node"
  mkdir "$pending"
  cp "$SING_BOX_HOME/config.json" "$pending/config.json"
  jq 'del(.inbounds[0])' "$tmp/live-xray" > "$XRAY_HOME/config.json"
  jq 'del(.inbounds[0])' "$tmp/live-sing" > "$SING_BOX_HOME/config.json"
  : > "$CERT_EVENTS"
  must_fail install_acme_certificate_locked new.test "$ACME_CF_TOKEN_FILE"
  must_fail renew_acme_certificate
  ! grep -Eq '^(lego|restart)' "$CERT_EVENTS" || exit 1
  cmp "$tmp/old.crt" "$ACME_TLS_CERT"
  printf 'TLS SNI：node.example.test\n' > "$pending/client.txt"
  validate_pending_acme_hostname sing-box "$pending" rainbow-tuic
  printf 'TLS SNI：other.test\n' > "$pending/client.txt"
  must_fail validate_pending_acme_hostname sing-box "$pending" rainbow-tuic
  # An unrelated ACME node in the same config is not the node being applied.
  validate_pending_acme_hostname sing-box "$pending" rainbow-hysteria2
  cp "$tmp/live-xray" "$XRAY_HOME/config.json"
  cp "$tmp/live-sing" "$SING_BOX_HOME/config.json"
  command rm -r "$pending"
)
assert_no_changes

# No overlap with a core writer for add/renew/remove; no renewal starts without both locks.
for fd in 9 8; do
  touch "$tmp/busy-$fd"
  : > "$CERT_EVENTS"
  must_fail run_certificate_command add --domain example.test --cfapitoken token
  must_fail renew_acme_certificate
  must_fail remove_acme_certificate 1
  ! grep -Eq '^(lego|validate|disable|restart)' "$CERT_EVENTS" || exit 1
  command rm "$tmp/busy-$fd"
done

for failure in "disable --now $ACME_TIMER" "restart $SING_BOX_SERVICE" "start $CLOUDFLARED_SERVICE"; do
  printf '%s' "$failure" > "$tmp/fail-service"
  must_fail remove_acme_certificate 1
  if [[ -e "$tmp/xray-runtime" ]]; then assert_recovered; else assert_no_changes; fi
done
printf '%s' "$SING_BOX_HOME/config.json" > "$tmp/fail-install"
must_fail remove_acme_certificate 1
assert_recovered
printf '%s' "$ACME_DATA_HOME" > "$tmp/fail-rm"
must_fail remove_acme_certificate 1
assert_recovered
printf '%s' "restart $SING_BOX_SERVICE" > "$tmp/signal-service"
must_fail remove_acme_certificate 1
assert_recovered

printf '%s' "restart $SING_BOX_SERVICE" > "$tmp/fail-service"
must_fail renew_acme_certificate
assert_recovered
printf '%s' "enable --now $ACME_TIMER" > "$tmp/fail-service"
must_fail run_certificate_command add --domain example.test --cfapitoken token
assert_recovered
cmp "$tmp/systemd/$ACME_TIMER" <(printf 'old timer unit\n')
cmp "$tmp/systemd/$ACME_SERVICE.service" <(printf 'old service unit\n')

: > "$CERT_EVENTS"
renew_acme_certificate
cmp "$tmp/next.crt" "$ACME_TLS_CERT"
cmp "$tmp/next.key" "$ACME_TLS_KEY"
[[ $(grep '^lock' "$CERT_EVENTS") == $'lock 9\nlock 8' ]]
: > "$CERT_EVENTS"
renew_acme_certificate
! grep -Eq '^(guard|restart)' "$CERT_EVENTS" || exit 1
remove_acme_certificate 1
[[ ! -e "$ACME_TLS_CERT" && ! -e "$ACME_TLS_KEY" && ! -e "$ACME_CF_TOKEN_FILE" && ! -e "$TLS_DOMAIN_FILE" && ! -e "$ACME_DATA_HOME" ]]
[[ $(cat "$tmp/timer-enabled") == disabled ]]
must_fail systemctl is-active --quiet "$ACME_TIMER"
jq -e '.inbounds | map(.tag) == ["custom-xray"]' "$XRAY_HOME/config.json" > /dev/null
jq -e '.inbounds | map(.tag) == ["rainbow-hysteria2", "custom-sing"]' "$SING_BOX_HOME/config.json" > /dev/null
[[ ! -e "$XRAY_HOME/client-ws.txt" && ! -e "$XRAY_HOME/client-ws.enc" && ! -e "$SING_BOX_HOME/client-tuic.txt" ]]

# Existing CN-only self-signed cert remains usable for existing pinned HY2; no auto replacement when still referenced.
cmp "$tmp/cn-only" "$SELF_SIGNED_TLS_CERT"
cp "$tmp/generated.key" "$SELF_SIGNED_TLS_KEY"
must_fail ensure_self_signed_certificate
cmp "$tmp/cn-only" "$SELF_SIGNED_TLS_CERT"
cp "$tmp/cn-only.key" "$SELF_SIGNED_TLS_KEY"

NODE_ADDRESS='203.0.113.8' NODE_PORT=1234
for type in tuic anytls; do
  file="$SING_BOX_HOME/client-$type.txt"
  SING_NODE_TYPE="$type" write_sing_box_client_block "$file" existing-uuid existing-secret fixture
  ! grep -Eq 'allow_insecure|insecure=' "$file" || exit 1
  render_node_clients sing-box "$file" "$type" > "$tmp/creation"
  grep -Fq 'SNI 设为 rainbow.local' "$tmp/creation"
  grep -Fq '更新所有使用此证书的 HY2 pin' "$tmp/creation"
done
cat > "$SING_BOX_HOME/client.txt" <<'LINKS'
分享链接：tuic://old-id:old-secret@203.0.113.8:1234?allow_insecure=1&sni=rainbow.local&alpn=h3#label
分享链接：anytls://old-secret@203.0.113.8:1234/?sni=rainbow.local&insecure=1#label%20with%20space
分享链接：anytls://public-secret@203.0.113.8:1234/?sni=example.test#public
分享链接：hysteria2://pinned@203.0.113.8:1234/?sni=rainbow.local&insecure=1&pinSHA256=fixture#hy2
LINKS
cp "$SING_BOX_HOME/client.txt" "$tmp/legacy-links"
show_nodes "$SING_BOX_SERVICE" "$SING_BOX_HOME/client.txt" sing-box > "$tmp/list"
[[ $(grep -c '^TLS 信任：' "$tmp/list") == 2 ]]
grep -Fxq 'tuic://old-id:old-secret@203.0.113.8:1234?sni=rainbow.local&alpn=h3#label' "$tmp/list"
grep -Fxq 'anytls://old-secret@203.0.113.8:1234/?sni=rainbow.local#label%20with%20space' "$tmp/list"
grep -Fxq 'anytls://public-secret@203.0.113.8:1234/?sni=example.test#public' "$tmp/list"
grep -Fxq 'hysteria2://pinned@203.0.113.8:1234/?sni=rainbow.local&insecure=1&pinSHA256=fixture#hy2' "$tmp/list"
cmp "$tmp/legacy-links" "$SING_BOX_HOME/client.txt"
printf 'Certificate tests passed\n'
