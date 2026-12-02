#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home"
mkdir -p "$HOME" "$tmp/units"
# Use the real setup code with only the fixed systemd directory changed in the fixture.
sed "s|^readonly RAINBOW_SYSTEMD_DIR=.*|readonly RAINBOW_SYSTEMD_DIR=\"$tmp/units\"|" \
  "$root/rainbow.sh" > "$tmp/rainbow.sh"
# shellcheck source=rainbow.sh
source "$tmp/rainbow.sh"
TMP_DIR="$tmp"
mkdir -p "$XRAY_HOME" "$SING_BOX_HOME" "$CLOUDFLARED_HOME"
[[ "$RAINBOW_SYSTEMD_DIR" == "$tmp/units" ]]
printf 'ExecStart=%s/xray run -config %s/config.json\n' "$XRAY_HOME" "$XRAY_HOME" > "$tmp/units/$XRAY_SERVICE.service"
printf 'ExecStart=%s/sing-box run -c %s/config.json\n' "$SING_BOX_HOME" "$SING_BOX_HOME" > "$tmp/units/$SING_BOX_SERVICE.service"
cat > "$XRAY_HOME/xray" <<'FAKE'
#!/usr/bin/env bash
set -eu
case "$*" in
  uuid) cat "$HOME/next-uuid" ;;
  x25519) printf 'PrivateKey: example-private\nPassword: example-public\n' ;;
  vlessenc) printf '"decryption": "mlkem768x25519plus.example-dec"\n"encryption": "mlkem768x25519plus.example-enc"\n' ;;
  'run -test -config '*) [[ ! -e "$HOME/invalid" ]] && jq -e 'type == "object"' "$4" >/dev/null ;;
  *) exit 1 ;;
esac
FAKE
cat > "$SING_BOX_HOME/sing-box" <<'FAKE'
#!/usr/bin/env bash
set -eu
case "$*" in
  'generate uuid') cat "$HOME/next-uuid" ;;
  'check -c '*) [[ ! -e "$HOME/invalid" ]] && jq -e 'type == "object"' "$3" >/dev/null ;;
  *) exit 1 ;;
esac
FAKE
printf '#!/usr/bin/env bash\nexit 0\n' > "$CLOUDFLARED_BIN"
chmod +x "$XRAY_HOME/xray" "$SING_BOX_HOME/sing-box" "$CLOUDFLARED_BIN"

flock() { [[ "$*" == 7 || "$*" =~ ^-n\ [89]$ ]]; }
sleep() { :; }
curl() { printf 101; }
valid_acme_certificate() { return 0; }
select_sing_box_certificate() { :; }
ensure_self_signed_certificate() { :; }
random_hex() { printf '%0*d\n' "$(($1 * 2))" 1; }
port_in_use() { [[ "$1" == "${occupied_port:-}" ]]; }
select_warp_mode() { WARP_MODE=direct; }
select_vless_encryption() {
  VLESS_ENCRYPTION_ENABLED=${with_enc:-0}
  NODE_ENCRYPTION=none NODE_DECRYPTION=none
}
# Stub only interactive detail input; config generation, client writes and transactions are real.
read_node_details() {
  NODE_TYPE=${requested_type:-$NODE_TYPE}
  NODE_ADDRESS=link.example NODE_SERVER_NAME=sni.example NODE_PATH=/test
  NODE_TUNNEL_TOKEN='new-token'
}
read_sing_box_node_details() { NODE_ADDRESS=link.example; }

state="$tmp/service-state"
mkdir -p "$state"
ss() {
  [[ "$2 $3" == '-H -lntupe' ]] || return 1
  [[ "$1" == -4 ]] || return 0
  local svc pid config transport port listen
  for svc in "$XRAY_SERVICE" "$SING_BOX_SERVICE"; do
    [[ -f "$state/$svc.active" ]] || continue
    config="$state/$svc.config"; pid=201
    [[ "$svc" != "$SING_BOX_SERVICE" ]] || pid=202
    while read -r transport port listen; do
      [[ -n "$port" ]] || continue
      # A healthy-looking foreign PID or wrong transport is not sufficient.
      if [[ -f "$state/$svc.bad-sockets" ]]; then
        printf '%s LISTEN 0 0 %s:%s 0.0.0.0:* users:(("wrong,pid=%s,x",pid=999,fd=9))\n' "$transport" "$listen" "$port" "$pid"
        [[ "$transport" == udp ]] && transport=tcp || transport=udp
      fi
      printf '%s LISTEN 0 0 %s:%s 0.0.0.0:* users:(("core",pid=%s,fd=9))\n' "$transport" "$listen" "$port" "$pid"
    done < <(jq -r '.inbounds[]? | select(.tag | startswith("rainbow-"))
      | [(if .tag | test("-(tuic|hysteria2|xhttp-h3)$") then "udp" else "tcp" end),
        (.port // .listen_port), (.listen // "0.0.0.0")] | join(" ")' "$config")
  done
}
systemctl() {
  local action=$1 service=${2:-} config tunnel
  printf '%s\n' "$*" >> "$state/events"
  case "$action" in
    is-active) [[ -f "$state/$3.active" ]]; return ;;
    show) [[ "$5" != "$XRAY_SERVICE" ]] && printf 202 || printf 201; return ;;
    is-enabled)
      if [[ -f "$state/$service.enabled" ]]; then echo enabled; return; fi
      if [[ -f "$tmp/units/$service.service" ]]; then echo disabled; else echo not-found; fi
      return 1 ;;
    daemon-reload)
      if [[ -e "$state/fail-reload" ]]; then rm -f "$state/fail-reload"; return 1; fi
      return 0 ;;
    enable|disable)
      if [[ "$action" == enable ]]; then touch "$state/$service.enabled"
      else rm -f "$state/$service.enabled"; fi
      return ;;
    stop) rm -f "$state/$service.active"; return ;;
    restart|start) ;;
    cat) [[ -f "$tmp/units/$service.service" ]]; return ;;
    *) return 1 ;;
  esac
  if [[ "$action" == start && -f "$state/$service.active" ]]; then return 0; fi
  case "$service" in
    "$XRAY_SERVICE"|"$SING_BOX_SERVICE")
      if [[ "$service" == "$XRAY_SERVICE" ]]; then
        config="$XRAY_HOME/config.json"
        for tunnel in "$CLOUDFLARED_SERVICE" "$CLOUDFLARED_NAMED_SERVICE"; do
          rm -f "$state/$tunnel.active"
        done
      else config="$SING_BOX_HOME/config.json"; fi
      cp "$config" "$state/$service.config" || return 1
      rm -f "$state/$service.bad-sockets"
      if [[ -e "$state/$service.miss-once" ]]; then
        mv "$state/$service.miss-once" "$state/$service.bad-sockets"
      fi
      if [[ -e "$state/$service.interrupt" ]]; then
        rm "$state/$service.interrupt"
        # shellcheck disable=SC2016
        sh -c 'kill -TERM "$PPID"'
      fi
      touch "$state/$service.active" ;;
    "$CLOUDFLARED_SERVICE"|"$CLOUDFLARED_NAMED_SERVICE")
      [[ -f "$state/$XRAY_SERVICE.active" ]] || return 1
      if [[ -e "$state/$service.fail-once" ]]; then
        rm "$state/$service.fail-once"
        return 1
      fi
      if [[ "$service" == "$CLOUDFLARED_SERVICE" ]]; then
        rm -f "$CLOUDFLARED_HOST_FILE"
        printf 'fixture.trycloudflare.com\n' > "$CLOUDFLARED_LOG"
        refresh_quick_tunnel_client || return 1
      fi
      touch "$state/$service.active" ;;
    *) return 1 ;;
  esac
}

expect_failure() {
  if "$@"; then printf 'Unexpected success: %s\n' "$*" >&2; exit 1; fi
}
assert_live() {
  cmp "$1/config.json" "$state/$2.config"
}
set_uuid() { printf '00000000-0000-0000-0000-%012d\n' "$1" > "$HOME/next-uuid"; }

# Empty initialization-like plans need no ss sockets. Custom ports are not required.
printf '%s\n' '{"inbounds":[{"tag":"custom","port":8010}],"outbounds":[{"protocol":"freedom"}]}' > "$XRAY_HOME/config.json"
printf '%s\n' '{"inbounds":[],"outbounds":[{"type":"direct"}]}' > "$SING_BOX_HOME/config.json"
restart_node_warp_services "$XRAY_SERVICE"
restart_node_warp_services "$SING_BOX_SERVICE"

set_uuid 1
CLI_MODE=1 NODE_TYPE=tcp WARP_MODE=direct NODE_PORT=15001 NODE_ADDRESS=198.51.100.1 \
  XRAY_CLI_SNI=sni.example NODE_SERVER_NAME='' NODE_PATH='' setup_xray_node > /dev/null
assert_live "$XRAY_HOME" "$XRAY_SERVICE"
cp "$XRAY_HOME/config.json" "$tmp/x-live"
cp "$XRAY_HOME/client-tcp.txt" "$tmp/x-client"
cp "$XRAY_HOME/client.txt" "$tmp/x-all"
set_uuid 2
CLI_MODE=0 NODE_TYPE=tcp NODE_PORT=15001 setup_xray_node <<< n > /dev/null
[[ -s "$XRAY_HOME/.pending-node/config.json" ]]
cmp "$tmp/x-live" "$XRAY_HOME/config.json"
cmp "$tmp/x-client" "$XRAY_HOME/client-tcp.txt"
cmp "$tmp/x-all" "$XRAY_HOME/client.txt"
assert_live "$XRAY_HOME" "$XRAY_SERVICE"
expect_failure require_no_pending_changes "$XRAY_HOME"
CLI_MODE=1 NODE_TYPE=tcp expect_failure setup_xray_node
touch "$state/$XRAY_SERVICE.miss-once"
manage_service_restart <<< $'1\ny\n0' > /dev/null
cmp "$tmp/x-live" "$XRAY_HOME/config.json"
cmp "$tmp/x-client" "$XRAY_HOME/client-tcp.txt"
assert_live "$XRAY_HOME" "$XRAY_SERVICE"
[[ -s "$XRAY_HOME/.pending-node/config.json" ]]
manage_service_restart <<< $'1\ny\n0' > /dev/null
[[ ! -e "$XRAY_HOME/.pending-node" ]]
grep -q "$(<"$HOME/next-uuid")" "$XRAY_HOME/client-tcp.txt"
assert_live "$XRAY_HOME" "$XRAY_SERVICE"
jq -e 'any(.inbounds[]; .tag == "custom" and .port == 8010)' "$XRAY_HOME/config.json" >/dev/null

# CLI rotation may reuse the existing bound port without changing the entrance details.
set_uuid 3
CLI_MODE=1 NODE_TYPE=tcp WARP_MODE=direct NODE_PORT=15001 NODE_ADDRESS=198.51.100.2 \
  occupied_port=15001 NODE_PATH='' setup_xray_node > /dev/null
jq -e 'any(.inbounds[]; .tag == "rainbow-vless-tcp" and .port == 15001)' "$XRAY_HOME/config.json" >/dev/null
grep -q "$(<"$HOME/next-uuid")" "$XRAY_HOME/client-tcp.txt"
cp "$XRAY_HOME/config.json" "$tmp/x-live"
touch "$HOME/invalid"
CLI_MODE=0 NODE_TYPE=tcp NODE_PORT=15002 expect_failure setup_xray_node <<< y
rm "$HOME/invalid"
cmp "$tmp/x-live" "$XRAY_HOME/config.json"
# Rollback on TERM even when called in an ignored-errexit context.
touch "$state/$XRAY_SERVICE.interrupt"
CLI_MODE=0 NODE_TYPE=tcp NODE_PORT=15002 expect_failure setup_xray_node <<< y
cmp "$tmp/x-live" "$XRAY_HOME/config.json"
assert_live "$XRAY_HOME" "$XRAY_SERVICE"

# Failed nested write must not fall through and restart the core.
# shellcheck disable=SC2329 # Overrides a command called by sourced setup functions.
install() {
  if [[ "$*" == *'.node-candidate.'*'/client.txt' && -e "$tmp/writes-fail" ]]; then return 1; fi
  command install "$@"
}
: > "$state/events"
touch "$tmp/writes-fail"
CLI_MODE=0 NODE_TYPE=tcp NODE_PORT=15002 expect_failure setup_xray_node <<< y
rm "$tmp/writes-fail"
expect_failure grep -q '^restart ' "$state/events"
cmp "$tmp/x-live" "$XRAY_HOME/config.json"
unset -f install

set_uuid 4
# Quick Tunnel is fully staged; neither its unit, address, client, nor .enc changes until apply.
CLI_MODE=0 NODE_TYPE=ws-tunnel NODE_PORT=15003 with_enc=1 setup_xray_node <<< n > /dev/null
[[ ! -e "$CLOUDFLARED_ADDRESS_FILE" && ! -e "$XRAY_HOME/client-ws-tunnel.enc" ]]
[[ ! -e "$tmp/units/$CLOUDFLARED_SERVICE.service" ]]
# A failed daemon-reload rolls back all files before any core restart.
: > "$state/events"
touch "$state/fail-reload"
manage_service_restart <<< $'1\ny\n0' > /dev/null
expect_failure grep -q '^restart ' "$state/events"
cmp "$tmp/x-live" "$XRAY_HOME/config.json"
[[ ! -e "$tmp/units/$CLOUDFLARED_SERVICE.service" ]]
manage_service_restart <<< $'1\ny\n0' > /dev/null
[[ -f "$state/$CLOUDFLARED_SERVICE.active" && -f "$state/$CLOUDFLARED_SERVICE.enabled" ]]
grep -q 'http://127.0.0.1:15003' "$tmp/units/$CLOUDFLARED_SERVICE.service"
grep -q 'link.example:443' "$XRAY_HOME/client-ws-tunnel.txt"
grep -q 'example-enc' "$XRAY_HOME/client-ws-tunnel.enc"
cp "$tmp/units/$CLOUDFLARED_SERVICE.service" "$tmp/quick-unit"
cp "$XRAY_HOME/client-ws-tunnel.txt" "$tmp/quick-client"
cp "$XRAY_HOME/client-ws-tunnel.enc" "$tmp/quick-enc"
cp "$XRAY_HOME/config.json" "$tmp/x-live"
set_uuid 5
# Existing Quick Tunnel remains enabled, running with old credentials after failed replacement.
touch "$state/$CLOUDFLARED_SERVICE.fail-once"
CLI_MODE=0 NODE_TYPE=ws-tunnel NODE_PORT=15004 expect_failure setup_xray_node <<< y
[[ -f "$state/$CLOUDFLARED_SERVICE.active" && -f "$state/$CLOUDFLARED_SERVICE.enabled" ]]
cmp "$tmp/quick-unit" "$tmp/units/$CLOUDFLARED_SERVICE.service"
cmp "$tmp/quick-client" "$XRAY_HOME/client-ws-tunnel.txt"
cmp "$tmp/quick-enc" "$XRAY_HOME/client-ws-tunnel.enc"
cmp "$tmp/x-live" "$XRAY_HOME/config.json"
assert_live "$XRAY_HOME" "$XRAY_SERVICE"

# Existing disabled Named Tunnel retains token, hostname, unit and disabled/inactive state on failure.
printf 'old-token\n' > "$CLOUDFLARED_NAMED_TOKEN_FILE"
printf 'old.example\n' > "$CLOUDFLARED_NAMED_HOST_FILE"
printf 'old-unit\n' > "$tmp/units/$CLOUDFLARED_NAMED_SERVICE.service"
touch "$state/$CLOUDFLARED_NAMED_SERVICE.fail-once"
CLI_MODE=0 NODE_TYPE=ws-tunnel requested_type=ws-named-tunnel NODE_PORT=15005 \
  expect_failure setup_xray_node <<< y
[[ ! -e "$state/$CLOUDFLARED_NAMED_SERVICE.active" && ! -e "$state/$CLOUDFLARED_NAMED_SERVICE.enabled" ]]
[[ $(<"$CLOUDFLARED_NAMED_TOKEN_FILE") == old-token && $(<"$CLOUDFLARED_NAMED_HOST_FILE") == old.example ]]
[[ $(<"$tmp/units/$CLOUDFLARED_NAMED_SERVICE.service") == old-unit ]]
[[ -f "$state/$CLOUDFLARED_SERVICE.active" ]]
CLI_MODE=0 NODE_TYPE=ws-tunnel requested_type=ws-named-tunnel NODE_PORT=15005 setup_xray_node <<< y > /dev/null
[[ -f "$state/$CLOUDFLARED_NAMED_SERVICE.active" && -f "$state/$CLOUDFLARED_NAMED_SERVICE.enabled" ]]
grep -q 'link.example:443' "$XRAY_HOME/client-ws-named-tunnel.txt"
assert_live "$XRAY_HOME" "$XRAY_SERVICE"

# sing-box uses UDP socket ownership for TUIC; a failed apply preserves deferred credentials.
cp "$SING_BOX_HOME/config.json" "$tmp/s-live"
CLI_MODE=0 SING_NODE_TYPE=tuic NODE_PORT=16001 setup_sing_box_node <<< n > /dev/null
cmp "$tmp/s-live" "$SING_BOX_HOME/config.json"
[[ ! -e "$SING_BOX_HOME/client-tuic.txt" ]]
touch "$state/$SING_BOX_SERVICE.miss-once"
manage_service_restart <<< $'2\ny\n0' > /dev/null
cmp "$tmp/s-live" "$SING_BOX_HOME/config.json"
[[ ! -e "$SING_BOX_HOME/client-tuic.txt" && -d "$SING_BOX_HOME/.pending-node" ]]
assert_live "$SING_BOX_HOME" "$SING_BOX_SERVICE"
manage_service_restart <<< $'2\ny\n0' > /dev/null
[[ ! -e "$SING_BOX_HOME/.pending-node" && -s "$SING_BOX_HOME/client-tuic.txt" ]]
assert_live "$SING_BOX_HOME" "$SING_BOX_SERVICE"

# A manual edit after deferring must not be overwritten. Discard leaves it untouched.
CLI_MODE=0 NODE_TYPE=tcp NODE_PORT=17001 setup_xray_node <<< n >/dev/null
jq '.log = {loglevel:"error"}' "$XRAY_HOME/config.json" > "$tmp/manual"
cp "$tmp/manual" "$XRAY_HOME/config.json"
: > "$state/events"
manage_service_restart <<< $'1\ny\n0' > /dev/null
cmp "$tmp/manual" "$XRAY_HOME/config.json"
[[ -s "$XRAY_HOME/.pending-node/config.json" ]]
expect_failure grep -q '^restart ' "$state/events"
manage_service_restart <<< $'1\nDISCARD\n0' > /dev/null
[[ ! -e "$XRAY_HOME/.pending-node" ]]
cmp "$tmp/manual" "$XRAY_HOME/config.json"
expect_failure grep -q '^restart ' "$state/events"

printf 'Xray/sing-box node setup, deferred apply and rollback tests passed\n'
