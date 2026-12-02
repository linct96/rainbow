#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
tmp=$(cd "$tmp" && pwd -P)
trap 'rm -rf -- "$tmp"' EXIT
export HOME="$tmp/home" FIXTURE="$tmp"
mkdir -m 0700 "$HOME"
# shellcheck source=rainbow.sh
source "$root/rainbow.sh"

if ! command -v flock >/dev/null; then
  # macOS has no flock CLI; exercise the same inherited descriptor with flock(2).
  flock() {
    python3 - "$@" <<'PY'
import fcntl, sys
flags = sys.argv[1:-1]
mode = fcntl.LOCK_SH if '-s' in flags else fcntl.LOCK_EX
if '-n' in flags:
    mode |= fcntl.LOCK_NB
try:
    fcntl.flock(int(sys.argv[-1]), mode)
except BlockingIOError:
    sys.exit(1)
PY
  }
  export -f flock
fi
systemctl() {
  case "$1" in
    cat)
      local unit=$2
      [[ "$unit" == *.* ]] || unit+=.service
      if [[ -f "$FIXTURE/systemctl/$unit" ]]; then cat "$FIXTURE/systemctl/$unit"
      elif [[ -f "$FIXTURE/units/$unit" ]]; then cat "$FIXTURE/units/$unit"
      else return 1; fi
      ;;
    show)
      [[ "$*" == 'show --all --property=LoadState --property=ActiveState --property=NeedDaemonReload --property=FragmentPath --property=DropInPaths --property=ExecStart rainbow-'*.service ]] || return 1
      local unit=${!#} path reload=no cmd
      if [[ "$unit" == rainbow-xray.service && -f "$FIXTURE/manager-only" ]]; then
        cat "$FIXTURE/manager-only"; return
      fi
      path="$FIXTURE/systemctl/$unit"
      if [[ ! -f "$path" ]]; then path="$FIXTURE/units/$unit"; fi
      if [[ ! -f "$path" ]]; then printf 'LoadState=not-found\nActiveState=inactive\n'; return; fi
      if [[ -f "$FIXTURE/manager-reload" ]]; then reload=yes; fi
      printf 'LoadState=loaded\nActiveState=active\nNeedDaemonReload=%s\nFragmentPath=%s\n' "$reload" "$path"
      if [[ "$unit" == rainbow-xray.service && -f "$FIXTURE/drop-in.conf" ]]; then
        printf 'DropInPaths=%s/drop-in.conf' "$FIXTURE"
        if [[ -f "$FIXTURE/20 local settings.conf" ]]; then printf ' %s/20 local settings.conf' "$FIXTURE"; fi
        printf '\n'
      fi
      if [[ "$unit" == rainbow-xray.service && -f "$FIXTURE/effective-exec" ]]; then
        printf 'ExecStart='; cat "$FIXTURE/effective-exec"
      else
        cmd=$(awk '/^ExecStart=/ {sub(/^ExecStart=/, ""); print; exit}' "$path")
        printf 'ExecStart={ path=%s ; argv[]=%s ; ignore_errors=no ; pid=0 }\n' "${cmd%% *}" "$cmd"
      fi
      ;;
    is-active) return 0 ;;
    disable|daemon-reload) printf '%s\n' "$*" >> "$FIXTURE/service-events" ;;
    *) return 1 ;;
  esac
}
busctl() {
  case "$*" in
    '--system --json=short call org.freedesktop.systemd1 /org/freedesktop/systemd1 org.freedesktop.systemd1.Manager GetUnit s rainbow-xray.service')
      printf '%s\n' '{"type":"o","data":["/org/freedesktop/systemd1/unit/rainbow_2dxray_2eservice"]}' ;;
    '--system --json=short get-property org.freedesktop.systemd1 /org/freedesktop/systemd1/unit/rainbow_2dxray_2eservice org.freedesktop.systemd1.Unit DropInPaths')
      local -a paths=("$FIXTURE/drop-in.conf")
      if [[ -f "$FIXTURE/20 local settings.conf" ]]; then paths+=("$FIXTURE/20 local settings.conf"); fi
      jq -cn --args '{type:"as",data:$ARGS.positional}' "${paths[@]}" ;;
    *) return 1 ;;
  esac
}
export -f systemctl busctl

# Stub external network probes and render deterministic URI blocks, including a late failure.
require_root() { :; }
detect_public_ipv6_addresses() { return 1; }
render_node_clients() {
  cat "$2" || return 1
  if [[ ${PAUSE_RENDER:-} == "$3" ]]; then
    local attempt
    touch "$tmp/paused"
    for attempt in {1..500}; do [[ ! -e "$tmp/resume" ]] || break; sleep 0.01; done
    [[ -e "$tmp/resume" ]] || return 1
  fi
  if [[ -n ${TRACK_RENDER:-} ]]; then touch "$tmp/rendered"; fi
  [[ ${FAIL_RENDER:-} != "$3" ]]
}
write_link() { printf '出站：直出\n分享链接：%s\n' "$2" > "$1"; }
expect_once() { [[ $(grep -Fxc "$1" "$2") == 1 ]]; }

refresh_xray_client_info
refresh_sing_box_client_info
run_command list > "$tmp/absent"
grep -q '^Xray：$' "$tmp/absent"
grep -q '^sing-box：$' "$tmp/absent"
[[ ! -e "$RAINBOW_HOME" && ! -e "$HOME/.rainbow-xray.lock" ]]
for engine in xray sing-box; do
  if [[ "$engine" == xray ]]; then
    home=$XRAY_HOME peer=$SING_BOX_HOME first=tcp second=ws refresh=refresh_xray_client_info
  else
    home=$SING_BOX_HOME peer=$XRAY_HOME first=tuic second=anytls refresh=refresh_sing_box_client_info
  fi
  [[ ! -e "$peer" ]]
  mkdir -p "$home"
  previous="$engine://first-generation"
  latest="$engine://next-generation"
  other="$engine://second-node"
  write_link "$home/client-$first.txt" "$previous"
  write_link "$home/client-$second.txt" "$other"
  "$refresh"
  cp "$home/client.txt" "$tmp/original"
  run_command "$engine" list > "$tmp/expected"
  run_command list > "$tmp/all"
  show_all_nodes > "$tmp/menu"
  tail -n +3 "$tmp/menu" | cmp - "$tmp/all"
  expect_once "$previous" "$tmp/expected"
  expect_once "$other" "$tmp/expected"
  expect_once "$previous" "$tmp/all"
  expect_once "$other" "$tmp/all"
  cmp "$tmp/original" "$home/client.txt"

  if FAIL_RENDER=$second "$refresh" || FAIL_RENDER=$second run_command list > "$tmp/failed-list"; then exit 1; fi
  cmp "$tmp/original" "$home/client.txt"
  [[ ! -s "$tmp/failed-list" ]]

  # A config writer holds the exclusive lock; list fails closed without publishing output.
  (
    lock_core_config "$home"
    if run_command "$engine" list > "$tmp/busy-list"; then exit 1; fi
    [[ ! -s "$tmp/busy-list" ]]
  )

  rm -f "$tmp/paused" "$tmp/resume" "$tmp/rendered"
  PAUSE_RENDER=$first "$refresh" &
  writer_a=$!
  for _ in {1..100}; do [[ ! -e "$tmp/paused" ]] || break; sleep 0.01; done
  [[ -e "$tmp/paused" ]]
  write_link "$home/replacement" "$latest"
  mv -f -- "$home/replacement" "$home/client-$first.txt"
  TRACK_RENDER=1 "$refresh" &
  writer_b=$!
  run_command "$engine" list > "$tmp/reader-a" &
  reader_a=$!
  run_command list > "$tmp/reader-b" &
  reader_b=$!
  wait "$reader_a" "$reader_b"
  cmp "$tmp/original" "$home/client.txt"
  [[ ! -e "$tmp/rendered" ]]
  for output in "$tmp/reader-a" "$tmp/reader-b"; do
    expect_once "$latest" "$output"
    expect_once "$other" "$output"
    if grep -Fq "$previous" "$output"; then exit 1; fi
  done
  touch "$tmp/resume"
  wait "$writer_a" "$writer_b"
  expect_once "分享链接：$latest" "$home/client.txt"
  expect_once "分享链接：$other" "$home/client.txt"
  [[ $(grep -c '^分享链接：' "$home/client.txt") == 2 ]]
  [[ -z $(command find "$home" -name '.client.*' -print) ]]
  rm -rf "$home"
done
[[ -z $(command find "$HOME" -name '.rainbow-list.*' -print) ]]

# Execute the actual dispatch in a relocated copy. Substitute fixed absolute paths,
# not an environment-based production override, and mock Linux's numeric ownership.
mkdir -m 0700 "$tmp/root" "$tmp/alternate" "$tmp/units" "$tmp/systemctl"
state="$tmp/root/rainbow"
fixture="$tmp/repository-script"
# Keep the source-vs-executable check intact. The extra fixture commands call the
# normal install/uninstall functions without fetching cores or entering the menu.
# shellcheck disable=SC2016 # Match the literal root guard in a fixture copy.
sed -e "s|/root/rainbow|$state|g" \
  -e "s|/etc/systemd/system|$tmp/units|g" \
  -e "s|/usr/local/bin/rb|$tmp/bin/rb|g" \
  -e "s|/tmp/rainbow.XXXXXX|$tmp/runtime.XXXXXX|g" \
  -e 's/\[\[ ${EUID} -eq 0 \]\]/true/g' \
  -e '/^  run_command "\$@"$/i\
  if [[ ${1:-} == fixture-install ]]; then require_root; install_rainbow_command; exit; fi\
  if [[ ${1:-} == fixture-uninstall ]]; then uninstall_rainbow; exit; fi\
' "$root/rainbow.sh" > "$fixture"

stat() {
  [[ "$1 $2 $3" == '-c %u %a --' ]] || return 1
  python3 - "$4" <<'PY'
import os, stat, sys
p = sys.argv[1]
s = os.lstat(p)
# The fixture's outside ancestors can include an OS temporary directory.
fixture = os.environ['FIXTURE']
if fixture.startswith(p + '/'):
    print('0 755')
    sys.exit()
if p == fixture and os.path.isfile(fixture + '/untrusted-bin-parent'):
    print('1001 755')
    sys.exit()
uid = 0 if s.st_uid == os.getuid() and not os.path.exists(p + '.foreign-owner') else 1001
print(uid, '%o' % stat.S_IMODE(s.st_mode))
PY
}
find() {
  if [[ "$1" != -P ]]; then command find "$@"; return; fi
  [[ "$*" == *'-uid 0 -o -perm /022'* ]] || return 1
  python3 - "$2" <<'PY'
import os, stat, sys

def paths(start):
    yield start
    for root, dirs, files in os.walk(start):
        for child in dirs + files:
            yield os.path.join(root, child)

for path in paths(sys.argv[1]):
    try:
        s = os.lstat(path)
    except FileNotFoundError:
        continue
    if (s.st_uid != os.getuid() or s.st_mode & 0o022 or
        not (stat.S_ISREG(s.st_mode) or stat.S_ISDIR(s.st_mode)) or
        os.path.exists(path + '.foreign-owner')):
        print(path)
        break
PY
}
getent() {
  [[ "$1 $2" == 'passwd fixture-user' ]] || return 1
  printf 'fixture-user:x:1001:1001::%s/alternate:/bin/bash\n' "$FIXTURE"
}
curl() { touch "$FIXTURE/unexpected-download"; return 1; }
export -f stat find getent curl
export SUDO_USER=fixture-user

mkdir -p "$tmp/alternate/rainbow"
printf 'legacy\n' > "$tmp/alternate/rainbow/node-prefix"
if HOME="$HOME" bash "$fixture" prefix set fresh > "$tmp/legacy" 2>&1; then exit 1; fi
grep -Fq "$tmp/alternate/rainbow" "$tmp/legacy"
grep -Fq 'systemctl daemon-reload' "$tmp/legacy"
[[ ! -e "$state" ]]
mv "$tmp/alternate/rainbow" "$tmp/alternate/retained"

printf '[Service]\nExecStart=%s/old/rainbow/xray/xray run -config %s/old/rainbow/xray/config.json\n' "$tmp" "$tmp" \
  > "$tmp/units/rainbow-xray.service"
if bash "$fixture" prefix set fresh > "$tmp/legacy-unit" 2>&1; then exit 1; fi
grep -Fq 'rainbow-xray.service' "$tmp/legacy-unit"
[[ ! -e "$state" ]]
rm "$tmp/units/rainbow-xray.service"

ln -s "$tmp/alternate/retained" "$state"
if bash "$fixture" prefix set bad 2>/dev/null; then exit 1; fi
rm "$state"
mkdir "$state"
touch "$state/unrelated"
if bash "$fixture" fixture-uninstall <<< UNINSTALL 2>/dev/null; then exit 1; fi
[[ -f "$state/unrelated" && ! -e "$tmp/service-events" ]]
rm "$state/unrelated"

bash "$fixture" prefix set stable >/dev/null
[[ $(cat "$state/node-prefix") == stable && ! -e "$HOME/rainbow" ]]
[[ $(HOME="$tmp/alternate" bash "$fixture" prefix show) == stable ]]
[[ $(stat -c '%u %a' -- "$state") == '0 700' ]]
[[ $(stat -c '%u %a' -- "$state/node-prefix") == '0 600' ]]
chmod g+w "$state/node-prefix"
if bash "$fixture" fixture-uninstall <<< UNINSTALL 2>/dev/null; then exit 1; fi
chmod g-w "$state/node-prefix"
touch "$state/node-prefix.foreign-owner"
if bash "$fixture" prefix remove 2>/dev/null; then exit 1; fi
rm "$state/node-prefix.foreign-owner"

# A migrated binary path alone is insufficient if an old unit argument remains.
printf '[Service]\nExecStart=%s/xray/xray run -config %s/old/rainbow/xray/config.json\n' "$state" "$tmp" \
  > "$tmp/systemctl/rainbow-xray.service"
if bash "$fixture" list 2>/dev/null; then exit 1; fi
rm "$tmp/systemctl/rainbow-xray.service"

# Files can be correct even while the systemd manager has a different cached command.
printf '[Service]\n# %s/xray/config.json\nExecStart=%s/xray/xray run -config %s/xray/config.json\n' \
  "$state" "$state" "$state" > "$tmp/systemctl/rainbow-xray.service"
printf '{ path=%s/xray/xray ; argv[]=%s/xray/xray run -config %s/other-config.json ; ignore_errors=no ; pid=201 ; code=(null) ; status=0/0 }\n' \
  "$state" "$state" "$tmp" > "$tmp/effective-exec"
if bash "$fixture" prefix show > "$tmp/wrong-exec" 2>&1; then exit 1; fi
grep -Fq 'systemd 启动配置' "$tmp/wrong-exec"
printf '{ path=%s/xray/xray ; argv[]=%s/xray/xray run -config %s/xray/config.json ; ignore_errors=no ; pid=201 ; code=(null) ; status=0/0 }\n' \
  "$state" "$state" "$state" > "$tmp/effective-exec"
[[ $(bash "$fixture" prefix show) == stable ]]
# A drop-in that clears ExecStart must not be masked by the old loaded command.
dropin="$tmp/drop-in.conf"
printf '[Service]\nExecStart=  \n' > "$dropin"
if bash "$fixture" prefix set bad 2>/dev/null; then exit 1; fi
command_line="ExecStart=$state/xray/xray run -config $state/xray/config.json"
printf '[Install]\n%s\n' "$command_line" >> "$dropin"
if bash "$fixture" prefix set bad 2>/dev/null; then exit 1; fi
# A headerless file must not inherit [Service] from the previous file.
printf '[Service]\nExecStart=\n' > "$dropin"
restore="$tmp/20 local settings.conf"
printf '%s\n' "$command_line" > "$restore"
if bash "$fixture" prefix set bad 2>/dev/null; then exit 1; fi
# A typed D-Bus path with spaces remains a single filename.
printf '[Service]\n# %s/xray/config.json\n%s\n' "$state" "$command_line" > "$restore"
[[ $(bash "$fixture" prefix show) == stable ]]
# The manager checks for newly added or removed drop-ins not present in its cached path list.
: > "$tmp/manager-reload"
if bash "$fixture" prefix set bad 2>/dev/null; then exit 1; fi
rm "$tmp/manager-reload" "$dropin" "$restore" "$tmp/systemctl/rainbow-xray.service"
# Missing unit files do not prove the manager unloaded them.
{
  printf 'LoadState=loaded\nActiveState=active\nExecStart='
  cat "$tmp/effective-exec"
} > "$tmp/manager-only"
if bash "$fixture" prefix set bad 2>/dev/null; then exit 1; fi
printf 'LoadState=not-found\nActiveState=active\n' > "$tmp/manager-only"
if bash "$fixture" prefix set bad 2>/dev/null; then exit 1; fi
rm "$tmp/manager-only"
[[ $(bash "$fixture" prefix show) == stable ]]

mkdir -m 0700 "$state/xray" "$state/cloudflared"
printf '%s\n' '{"inbounds":[{"tag":"rainbow-vless-ws-tunnel","settings":{"clients":[{"id":"uuid","email":"rainbow-ws-tunnel"}]},"streamSettings":{"wsSettings":{"path":"/"}}}]}' \
  > "$state/xray/config.json"
printf '%s\n' 'https://fixture.trycloudflare.com' > "$state/cloudflared/quick-tunnel.log"
printf '[Service]\nExecStart=%s/cloudflared/cloudflared tunnel\nExecStartPost=%s/bin/rb quick-tunnel-refresh\n' "$state" "$tmp" \
  > "$tmp/units/rainbow-cloudflared-quick.service"
HOME="$tmp/alternate" bash "$fixture" quick-tunnel-refresh >/dev/null
expect_once 'fixture.trycloudflare.com' "$state/cloudflared/hostname"
[[ $(grep -c '^分享链接：.*fixture.trycloudflare.com' "$state/xray/client.txt") == 1 ]]
[[ -f "$tmp/root/.rainbow-xray-client.lock" && ! -e "$tmp/alternate/.rainbow-xray-client.lock" ]]
[[ $(stat -c '%u %a' -- "$state/xray/client.txt") == '0 600' ]]

# First install can create its bin directory only under trusted parents.
: > "$tmp/untrusted-bin-parent"
if bash "$fixture" fixture-install 2>/dev/null; then exit 1; fi
[[ ! -e "$tmp/bin" ]]
rm "$tmp/untrusted-bin-parent"
bash "$fixture" fixture-install >/dev/null
[[ $(stat -c '%u %a' -- "$tmp/bin") == '0 755' ]]
cmp "$fixture" "$tmp/bin/rb"
[[ -x "$tmp/bin/rb" && ! -e "$tmp/unexpected-download" ]]
HOME="$tmp/alternate" "$tmp/bin/rb" fixture-install >/dev/null
cmp "$fixture" "$tmp/bin/rb"
chmod g+w "$tmp/bin/rb"
if bash "$tmp/bin/rb" fixture-install 2>/dev/null; then exit 1; fi
chmod g-w "$tmp/bin/rb"
mv "$tmp/bin/rb" "$tmp/old-rb"
ln -s "$tmp/old-rb" "$tmp/bin/rb"
if bash "$tmp/bin/rb" fixture-install 2>/dev/null; then exit 1; fi
bash "$fixture" fixture-install >/dev/null
[[ ! -L "$tmp/bin/rb" ]]
cmp "$fixture" "$tmp/bin/rb"

ln -s "$tmp/alternate/retained/node-prefix" "$tmp/root/.rainbow-xray.lock"
if HOME="$tmp/alternate" bash "$fixture" fixture-uninstall <<< UNINSTALL 2>/dev/null; then exit 1; fi
[[ -f "$state/node-prefix" && ! -e "$tmp/service-events" ]]
rm "$tmp/root/.rainbow-xray.lock"
cp "$tmp/units/rainbow-cloudflared-quick.service" "$tmp/systemctl/rainbow-cloudflared-quick.service"
HOME="$tmp/alternate" bash "$fixture" fixture-uninstall <<< UNINSTALL >/dev/null
expect_once 'disable --now rainbow-cloudflared-quick' "$tmp/service-events"
[[ ! -e "$state" && ! -e "$tmp/bin/rb" && ! -e "$tmp/units/rainbow-cloudflared-quick.service" ]]
[[ -f "$tmp/root/.rainbow-xray.lock" && -f "$tmp/root/.rainbow-sing-box.lock" ]]
[[ $(cat "$tmp/alternate/retained/node-prefix") == legacy && ! -e "$tmp/alternate/rainbow" ]]

echo 'State and aggregate listing tests passed'
