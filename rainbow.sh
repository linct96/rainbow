#!/usr/bin/env bash

set -Eeuo pipefail

readonly SING_BOX_REPO="SagerNet/sing-box"
readonly XRAY_REPO="XTLS/Xray-core"
readonly WGCF_REPO="ViRb3/wgcf"
readonly LEGO_REPO="go-acme/lego"
readonly CLOUDFLARED_REPO="cloudflare/cloudflared"
readonly RAINBOW_URL="https://raw.githubusercontent.com/linct96/rainbow/main/rainbow.sh"
readonly RAINBOW_SYSTEMD_DIR="/etc/systemd/system"
readonly RAINBOW_BIN="/usr/local/bin/rb"
readonly RAINBOW_STATE_HOME="/root/rainbow"
# Sourcing exposes functions to fixture tests; privileged entry points require canonical state.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  readonly RAINBOW_HOME="$RAINBOW_STATE_HOME"
else
  readonly RAINBOW_HOME="${HOME:-/root}/rainbow"
fi
readonly NODE_PREFIX_FILE="$RAINBOW_HOME/node-prefix"
readonly SING_BOX_HOME="$RAINBOW_HOME/sing-box"
readonly XRAY_HOME="$RAINBOW_HOME/xray"
readonly WARP_HOME="$XRAY_HOME/warp"
readonly WGCF_BIN="$WARP_HOME/wgcf"
readonly WGCF_ACCOUNT="$WARP_HOME/wgcf-account.toml"
readonly WGCF_PROFILE="$WARP_HOME/wgcf-profile.conf"
readonly TLS_HOME="$RAINBOW_HOME/tls"
readonly SELF_SIGNED_TLS_HOME="$TLS_HOME/self-signed"
readonly SELF_SIGNED_TLS_CERT="$SELF_SIGNED_TLS_HOME/cert.pem"
readonly SELF_SIGNED_TLS_KEY="$SELF_SIGNED_TLS_HOME/key.pem"
readonly ACME_TLS_HOME="$TLS_HOME/acme"
readonly ACME_TLS_CERT="$ACME_TLS_HOME/cert.pem"
readonly ACME_TLS_KEY="$ACME_TLS_HOME/key.pem"
readonly TLS_DOMAIN_FILE="$TLS_HOME/domain"
readonly ACME_HOME="$RAINBOW_HOME/acme"
readonly ACME_BIN="$ACME_HOME/lego"
readonly ACME_DATA_HOME="$ACME_HOME/data"
readonly ACME_CF_TOKEN_FILE="$ACME_HOME/cf-token"
readonly ACME_SERVICE="rainbow-acme"
readonly ACME_TIMER="rainbow-acme.timer"
readonly SELF_SIGNED_TLS_SERVER_NAME="rainbow.local"
readonly SING_BOX_SERVICE="rainbow-sing-box"
readonly XRAY_SERVICE="rainbow-xray"
readonly CLOUDFLARED_HOME="$RAINBOW_HOME/cloudflared"
readonly CLOUDFLARED_BIN="$CLOUDFLARED_HOME/cloudflared"
readonly CLOUDFLARED_LOG="$CLOUDFLARED_HOME/quick-tunnel.log"
readonly CLOUDFLARED_HOST_FILE="$CLOUDFLARED_HOME/hostname"
readonly CLOUDFLARED_ADDRESS_FILE="$CLOUDFLARED_HOME/client-address"
readonly CLOUDFLARED_SERVICE="rainbow-cloudflared-quick"
readonly CLOUDFLARED_NAMED_TOKEN_FILE="$CLOUDFLARED_HOME/named-token"
readonly CLOUDFLARED_NAMED_HOST_FILE="$CLOUDFLARED_HOME/named-hostname"
readonly CLOUDFLARED_NAMED_SERVICE="rainbow-cloudflared-named"

SING_BOX_TLS_CERT="$SELF_SIGNED_TLS_CERT"
SING_BOX_TLS_KEY="$SELF_SIGNED_TLS_KEY"
SING_BOX_TLS_IS_PUBLIC=0
SING_BOX_TLS_SERVER_NAME="$SELF_SIGNED_TLS_SERVER_NAME"

INFO_COLOR=""
INFO_RESET_COLOR=""
WARN_COLOR=""
WARN_RESET_COLOR=""
ERROR_COLOR=""
ERROR_RESET_COLOR=""
if [[ -z "${NO_COLOR:-}" && "${TERM:-}" != "dumb" ]]; then
  [[ -t 1 ]] && INFO_COLOR=$'\033[32m' && INFO_RESET_COLOR=$'\033[0m'
  [[ -t 2 ]] && WARN_COLOR=$'\033[33m' && ERROR_COLOR=$'\033[31m' \
    && WARN_RESET_COLOR=$'\033[0m' && ERROR_RESET_COLOR=$'\033[0m'
fi
readonly INFO_COLOR INFO_RESET_COLOR WARN_COLOR WARN_RESET_COLOR ERROR_COLOR \
  ERROR_RESET_COLOR

info() {
  printf '%s[INFO]%s %s\n' "$INFO_COLOR" "$INFO_RESET_COLOR" "$*"
}

warn() {
  printf '%s[WARN]%s %s\n' "$WARN_COLOR" "$WARN_RESET_COLOR" "$*" >&2
}

error() {
  printf '%s[ERROR]%s %s\n' "$ERROR_COLOR" "$ERROR_RESET_COLOR" "$*" >&2
}

die() {
  error "$*"
  exit 1
}

clear_screen() {
  if [[ -t 1 ]]; then
    printf '\033[2J\033[H'
  fi
}

show_header() {
  printf 'Rainbow - %s\n\n' "$1"
}

pause_menu() {
  [[ -t 0 ]] || return 0
  printf '\n'
  read -r -p '按 Enter 键返回菜单...' _
}

require_root() {
  [[ ${EUID} -eq 0 ]] || die "请使用 root 用户运行：sudo bash $0"
  [[ "$RAINBOW_HOME" == "$RAINBOW_STATE_HOME" ]] || die "请直接运行脚本以使用标准状态目录：$RAINBOW_STATE_HOME"
  validate_rainbow_state || exit 1
}

root_owned_state_path() {
  local path=$1 fields owner mode
  [[ ! -L "$path" && ( -d "$path" || -f "$path" ) ]] || return 1
  fields=$(stat -c '%u %a' -- "$path") || return 1
  read -r owner mode <<< "$fields"
  [[ "$owner" == 0 && "$mode" =~ ^[0-7]{3,4}$ ]] && (( (8#$mode & 022) == 0 ))
}

has_rainbow_state() {
  local home=$1 marker
  for marker in node-prefix xray/config.json xray/xray sing-box/config.json sing-box/sing-box \
    tls/domain tls/self-signed/cert.pem tls/acme/cert.pem acme/lego acme/cf-token \
    cloudflared/cloudflared; do
    [[ ! -f "$home/$marker" ]] || return 0
  done
  return 1
}

refuse_legacy_state() {
  error "发现非标准路径或无法验证的旧 Rainbow 安装：$1"
  error "未修改安装。请先停止相关 Rainbow 服务并备份；检查旧数据可信后，由 root 迁移到 $RAINBOW_HOME，修正服务单元及配置中的绝对路径，执行 systemctl daemon-reload 后重试。不要覆盖已有安装。"
  return 1
}

systemd_dropin_paths() {
  local manager=org.freedesktop.systemd1 reply object
  reply=$(busctl --system --json=short call "$manager" /org/freedesktop/systemd1 \
    "$manager.Manager" GetUnit s "$1") || return 1
  object=$(jq -er 'select(.type == "o" and (.data | length == 1)) | .data[0]
    | select(type == "string" and startswith("/org/freedesktop/systemd1/unit/"))' <<< "$reply") || return 1
  reply=$(busctl --system --json=short get-property "$manager" "$object" "$manager.Unit" DropInPaths) || return 1
  jq -er 'select(.type == "as") | .data | select(type == "array" and length > 0
    and all(.[]; type == "string" and startswith("/") and (contains("\n") | not))) | join("\n")' <<< "$reply"
}

validate_rainbow_unit() {
  local unit=$1 executable=$2 expected=$3 properties property path prefix suffix paths
  local load='' active='' reload='' fragment='' dropins='' effective='' starts=0
  local -a files=()
  properties=$(LC_ALL=C systemctl show --all --property=LoadState --property=ActiveState \
    --property=NeedDaemonReload --property=FragmentPath --property=DropInPaths \
    --property=ExecStart "$unit" 2>/dev/null) || return 1
  while IFS= read -r property; do
    case "$property" in
      LoadState=*) load=${property#*=} ;;
      ActiveState=*) active=${property#*=} ;;
      NeedDaemonReload=*) reload=${property#*=} ;;
      FragmentPath=*) fragment=${property#*=} ;;
      DropInPaths=*) dropins=${property#*=} ;;
      ExecStart=?*) effective=${property#*=}; starts=$((starts + 1)) ;;
    esac
  done <<< "$properties"
  path="$RAINBOW_SYSTEMD_DIR/$unit"
  if [[ "$load" == not-found ]]; then
    [[ "$active" == inactive && -z "$fragment" && -z "$dropins" && "$starts" == 0 && ! -e "$path" && ! -L "$path" ]]
    return
  fi
  # Refuse stale fragments or a changed drop-in set instead of using cached commands.
  [[ "$load" == loaded && "$reload" == no && "$starts" == 1 && "$fragment" == /* && -f "$fragment" ]] || return 1
  if [[ -n "$dropins" ]]; then
    # systemctl renders this array with spaces, which are also valid in filenames.
    paths=$(systemd_dropin_paths "$unit") || return 1
    while IFS= read -r path; do
      [[ -f "$path" ]] || return 1
      files+=("$path")
    done <<< "$paths"
  fi
  if [[ -n "$expected" ]]; then
    prefix="{ path=$executable ; argv[]=$expected ; ignore_errors=no ; "
    suffix=${effective#"$prefix"}
    [[ "$suffix" != "$effective" && "$suffix" != *'{'* && "$suffix" == *' }' ]] || return 1
  else
    [[ "$effective" == "{ path=$executable ; "* ]] || return 1
  fi

  # Read real file boundaries, not systemctl cat's path comments. Ignore directives
  # outside [Service] and fail closed on unsupported logical line continuations.
  awk -v executable="$executable" -v canonical="$RAINBOW_HOME/" -v expected="$expected" '
    FNR == 1 { section = "" }
    /^[[:space:]]*([#;]|$)/ { next }
    /\\[[:space:]]*$/ { bad = 1; next }
    /^[[:space:]]*\[/ {
      section = $0; sub(/^[[:space:]]+/, "", section); sub(/[[:space:]]+$/, "", section)
      if (section !~ /^\[[^][]+\]$/) bad = 1
      next
    }
    section == "" { bad = 1; next }
    section != "[Service]" { next }
    /^[[:space:]]*ExecStart[[:space:]]*=/ {
      value = $0; sub(/^[^=]*=[[:space:]]*/, "", value); sub(/[[:space:]]+$/, "", value)
      if (value == "") { starts = 0; next }
      starts++
      split(value, args, /[[:space:]]+/)
      if (args[1] != executable || (expected != "" && value != expected)) bad = 1
    }
    /^[[:space:]]*(ExecStart[^=]*|Environment|WorkingDirectory)[[:space:]]*=/ {
      value = $0
      while ((at = index(value, canonical)))
        value = substr(value, 1, at - 1) substr(value, at + length(canonical))
      if (index(value, "/rainbow/")) bad = 1
    }
    END { exit (starts != 1 || bad) }
  ' "$fragment" ${files[@]+"${files[@]}"}
}

validate_rainbow_state() {
  local unit executable account_home unsafe expected
  root_owned_state_path "${RAINBOW_HOME%/*}" && [[ -d "${RAINBOW_HOME%/*}" ]] || {
    error "Rainbow 状态父目录必须由 root 所有，且不可由组或其他用户写入：${RAINBOW_HOME%/*}"
    return 1
  }
  if [[ -e "$RAINBOW_HOME" || -L "$RAINBOW_HOME" ]]; then
    if [[ -L "$RAINBOW_HOME" || ! -d "$RAINBOW_HOME" ]] \
      || ! unsafe=$(find -P "$RAINBOW_HOME" -ignore_readdir_race \
        \( ! -uid 0 -o -perm /022 -o \! \( -type d -o -type f \) \) -print -quit) \
      || [[ -n "$unsafe" ]]; then
      error "Rainbow 状态必须为 root 所有的普通文件和目录，且不可由组或其他用户写入：${unsafe:-$RAINBOW_HOME}"
      return 1
    fi
    if ! has_rainbow_state "$RAINBOW_HOME"; then
      if ! unsafe=$(find "$RAINBOW_HOME" -mindepth 1 -maxdepth 1 -print -quit) || [[ -n "$unsafe" ]]; then
        error "无法确认 ${RAINBOW_HOME} 是 Rainbow 状态目录，请备份并检查该目录，未修改。"
        return 1
      fi
    fi
  fi
  for unit in "$XRAY_SERVICE" "$SING_BOX_SERVICE" "$CLOUDFLARED_SERVICE" \
    "$CLOUDFLARED_NAMED_SERVICE" "$ACME_SERVICE"; do
    expected=''
    case "$unit" in
      "$XRAY_SERVICE")
        executable="$XRAY_HOME/xray"; expected="$executable run -config $XRAY_HOME/config.json" ;;
      "$SING_BOX_SERVICE")
        executable="$SING_BOX_HOME/sing-box"; expected="$executable run -c $SING_BOX_HOME/config.json" ;;
      "$ACME_SERVICE") executable="$RAINBOW_BIN" ;;
      *) executable="$CLOUDFLARED_BIN" ;;
    esac
    validate_rainbow_unit "$unit.service" "$executable" "$expected" || {
      refuse_legacy_state "$unit.service (systemd 启动配置)"; return 1
    }
  done
  has_rainbow_state "$RAINBOW_HOME" && return 0
  # Legacy HOME is only a discovery hint; never used for reads of contents, writes or removal.
  for account_home in "${HOME:-}" "$(getent passwd root 2>/dev/null | cut -d: -f6)" \
    "${SUDO_USER:+$(getent passwd "$SUDO_USER" 2>/dev/null | cut -d: -f6)}"; do
    [[ "$account_home" == /* && "$account_home/rainbow" != "$RAINBOW_HOME" ]] || continue
    [[ ! "$account_home/rainbow" -ef "$RAINBOW_HOME" ]] || continue
    if has_rainbow_state "$account_home/rainbow"; then
      refuse_legacy_state "$account_home/rainbow"
      return 1
    fi
  done
  return 0
}

require_commands() {
  local command_name
  [[ $# -gt 0 ]] || set -- curl jq sha256sum systemctl install tar unzip openssl
  for command_name in "$@"; do
    command -v "$command_name" >/dev/null 2>&1 || die "缺少依赖：${command_name}"
  done
}

detect_arch() {
  case "$(uname -m)" in
    x86_64 | amd64) ARCH="amd64" ;;
    aarch64 | arm64) ARCH="arm64" ;;
    *) die "不支持的系统架构：$(uname -m)，当前仅支持 amd64 和 arm64" ;;
  esac
}

trusted_bin_directory() {
  local dir=${1:-${RAINBOW_BIN%/*}}
  until [[ -z "$dir" ]]; do
    [[ -d "$dir" ]] && root_owned_state_path "$dir" || return 1
    dir=${dir%/*}
  done
}

valid_installed_rainbow_command() {
  [[ -f "$RAINBOW_BIN" && -x "$RAINBOW_BIN" ]] && trusted_bin_directory && root_owned_state_path "$RAINBOW_BIN"
}

install_rainbow_command() (
  local source_file=${BASH_SOURCE[0]} running_fd="/proc/$$/fd/255" staged
  local bin_dir=${RAINBOW_BIN%/*} ancestor
  if [[ "$source_file" -ef "$RAINBOW_BIN" ]]; then
    valid_installed_rainbow_command || die "rb 已安装路径不安全：$RAINBOW_BIN"
    return 0
  fi
  [[ ! -d "$RAINBOW_BIN" ]] || die "rb 的目标路径不是普通文件：$RAINBOW_BIN"
  ancestor=$bin_dir
  while [[ ! -e "$ancestor" && ! -L "$ancestor" ]]; do
    ancestor=${ancestor%/*}; ancestor=${ancestor:-/}
  done
  trusted_bin_directory "$ancestor" || die "rb 的目标目录不安全：$ancestor"
  [[ "$ancestor" == "$bin_dir" ]] || install -d -m 0755 -- "$bin_dir" || return 1
  trusted_bin_directory || die "rb 的目标目录不安全：$bin_dir"
  staged=$(mktemp "$bin_dir/.rb.XXXXXX") || return 1
  trap 'rm -f -- "$staged"' EXIT
  trap 'exit 1' HUP INT TERM
  if [[ -f "$running_fd" && "$source_file" -ef "$running_fd" ]]; then
    cat -- "$running_fd" > "$staged" || return 1
  elif [[ -f "$source_file" && -r "$source_file" ]]; then
    cat -- "$source_file" > "$staged" || return 1
  else
    [[ ! -e "$RAINBOW_BIN" && ! -L "$RAINBOW_BIN" ]] \
      || die '无法从流式脚本更新现有 rb；请先保存脚本到本地文件，再以 root 运行该文件。'
    warn "无法复制流式脚本；首次安装 rb 将从 $RAINBOW_URL 下载。"
    download "$RAINBOW_URL" "$staged" || return 1
  fi
  bash -n "$staged" || die '更新脚本语法检查失败。'
  chmod 0755 "$staged" && mv -f -- "$staged" "$RAINBOW_BIN" || return 1
  info "rb 命令已安装：${RAINBOW_BIN}"
)

show_installation_status() {
  local product binary_path tunnel_status="未配置"

  printf '%s\n' '当前安装状态：'
  for product in sing-box xray; do
    binary_path="$RAINBOW_HOME/$product/$product"
    if [[ -x "$binary_path" ]]; then
      printf '  %-8s 已安装（路径：%s）\n' "$product" "$binary_path"
    else
      printf '  %-8s 未安装（路径：-）\n' "$product"
    fi
  done
  if systemctl is-active --quiet "$CLOUDFLARED_SERVICE"; then
    tunnel_status="运行中"
    [[ ! -s "$CLOUDFLARED_HOST_FILE" ]] \
      || tunnel_status+="（$(<"$CLOUDFLARED_HOST_FILE")）"
  elif systemctl is-active --quiet "$CLOUDFLARED_NAMED_SERVICE"; then
    tunnel_status="运行中"
    [[ ! -s "$CLOUDFLARED_NAMED_HOST_FILE" ]] \
      || tunnel_status+="（$(<"$CLOUDFLARED_NAMED_HOST_FILE")）"
  elif systemctl cat "$CLOUDFLARED_SERVICE" >/dev/null 2>&1 \
    || systemctl cat "$CLOUDFLARED_NAMED_SERVICE" >/dev/null 2>&1; then
    tunnel_status="未运行"
  fi
  printf '  %-8s %s\n' '隧道' "$tunnel_status"
  show_tls_status
  printf '  %-8s %s\n' '节点前缀' "$(get_node_prefix)"
  printf '\n'
}

get_node_prefix() {
  local prefix

  if [[ -s "$NODE_PREFIX_FILE" ]]; then
    IFS= read -r prefix < "$NODE_PREFIX_FILE"
  fi
  printf '%s\n' "${prefix:-$(hostname)}"
}

save_node_prefix() {
  local prefix=$1

  [[ ${#prefix} -ge 1 && ${#prefix} -le 64 && ! "$prefix" =~ [[:cntrl:]] ]] \
    || return 1
  install -d -m 0700 "$RAINBOW_HOME"
  printf '%s\n' "$prefix" > "$NODE_PREFIX_FILE"
  chmod 0600 "$NODE_PREFIX_FILE"
}

configure_node_prefix() {
  local default_prefix input

  default_prefix=$(hostname)
  show_header '节点名称设置'
  printf '当前节点前缀：%s\n' "$(get_node_prefix)"
  read -r -p "请输入节点前缀（直接回车使用 ${default_prefix}）：" input
  input=${input:-$default_prefix}

  save_node_prefix "$input" || {
    error '节点前缀长度必须为 1 到 64 个字符，且不能包含控制字符。'
    return 1
  }
  printf '节点名称将使用：%s-{协议}\n' "$input"
}

show_tls_status() {
  local domain="-" self_signed_status acme_status
  if [[ -s "$SELF_SIGNED_TLS_CERT" && -s "$SELF_SIGNED_TLS_KEY" ]]; then
    self_signed_status="已配置"
  elif [[ -e "$SELF_SIGNED_TLS_CERT" || -e "$SELF_SIGNED_TLS_KEY" ]]; then
    self_signed_status="状态异常"
  else
    self_signed_status="未配置"
  fi
  [[ -s "$TLS_DOMAIN_FILE" ]] && IFS= read -r domain < "$TLS_DOMAIN_FILE"
  if [[ -s "$ACME_TLS_CERT" && -s "$ACME_TLS_KEY" ]]; then
    acme_status="${domain}，已配置"
  elif [[ -e "$ACME_TLS_CERT" || -e "$ACME_TLS_KEY" ]]; then
    acme_status="${domain}，状态异常"
  else
    acme_status="未配置"
  fi
  printf '  %-8s 自签证书（%s），ACME（%s）\n' \
    'TLS' "$self_signed_status" "$acme_status"
}

select_action() {
  printf '%s\n' \
    '请选择操作：' \
    '1) 查看所有节点' \
    '2) 搭建 X-ray 节点' \
    '3) 搭建 sing-box 节点' \
    '4) 编辑节点' \
    '5) 卸载节点' \
    '6) 证书管理' \
    '7) 设置节点名称前缀' \
    '8) 重启服务' \
    '9) 切换节点 WARP 出口' \
    '10) 切换入站 IP 模式' \
    '99) 一键卸载' \
    '0) 退出脚本' \
    ''

  while true; do
    read -r -p '请输入 [0/1/2/3/4/5/6/7/8/9/10/99]：' choice
    case "$choice" in
      1) ACTION="show-nodes"; return ;;
      2) ACTION="xray-node"; return ;;
      3) ACTION="sing-box-node"; return ;;
      4) ACTION="edit-node"; return ;;
      5) ACTION="remove-nodes"; return ;;
      6) ACTION="tls"; return ;;
      7) ACTION="node-prefix"; return ;;
      8) ACTION="restart-service"; return ;;
      9) ACTION="warp-switch"; return ;;
      10) ACTION="ip-mode"; return ;;
      99) ACTION="uninstall"; return ;;
      0) exit ;;
      *) printf '无效选项，请输入 0 到 10 或 99。\n' >&2 ;;
    esac
  done
}

read_latest_version() {
  local latest_json
  info "正在查询 ${PRODUCT} 最新版本"
  latest_json=$(curl --retry 3 -fsSL "https://api.github.com/repos/${REPO}/releases/latest") \
    || die "查询 ${PRODUCT} 最新版本失败"
  VERSION=$(jq -r '.tag_name // empty' <<<"$latest_json")
  [[ -n "$VERSION" ]] || die "未获取到 ${PRODUCT} 最新版本号"
  VERSION_NUMBER="${VERSION#v}"
  info "准备安装 ${PRODUCT} ${VERSION}"
}

download() {
  local url=$1 output=$2
  curl --retry 3 -fL "$url" -o "$output" \
    || die "下载失败：${url}"
}

uninstall_rainbow() (
  local answer unit

  printf '%s\n' \
    '此操作将停止并删除 Rainbow 管理的 Xray、sing-box、节点配置和 rb 命令。' \
    '删除后无法恢复。'
  read -r -p '请输入 UNINSTALL 确认卸载：' answer
  [[ "$answer" == "UNINSTALL" ]] || {
    printf '已取消卸载。\n'
    return 1
  }

  require_root
  lock_core_config "$XRAY_HOME" || return 1
  lock_core_config "$SING_BOX_HOME" || return 1
  has_rainbow_state "$RAINBOW_HOME" || {
    error "无法确认 ${RAINBOW_HOME} 是 Rainbow 状态目录，未卸载。"
    return 1
  }
  for unit in "$ACME_TIMER" "$ACME_SERVICE" "$CLOUDFLARED_SERVICE" \
    "$CLOUDFLARED_NAMED_SERVICE" \
    "$XRAY_SERVICE" "$SING_BOX_SERVICE"; do
    systemctl cat "$unit" >/dev/null 2>&1 || continue
    systemctl disable --now "$unit" || {
      printf '停止服务 %s 失败，卸载已中止。\n' "$unit" >&2
      return 1
    }
  done

  rm -f "$RAINBOW_SYSTEMD_DIR/${XRAY_SERVICE}.service" \
    "$RAINBOW_SYSTEMD_DIR/${SING_BOX_SERVICE}.service" \
    "$RAINBOW_SYSTEMD_DIR/${CLOUDFLARED_SERVICE}.service" \
    "$RAINBOW_SYSTEMD_DIR/${CLOUDFLARED_NAMED_SERVICE}.service" \
    "$RAINBOW_SYSTEMD_DIR/${ACME_SERVICE}.service" \
    "$RAINBOW_SYSTEMD_DIR/${ACME_TIMER}" || return
  systemctl daemon-reload || return
  rm -rf -- "$RAINBOW_HOME" || return
  rm -f -- "$RAINBOW_BIN" || return
  printf 'Rainbow 已卸载。\n'
)

verify_sha256() {
  local file=$1 expected=$2 actual
  actual=$(sha256sum "$file" | awk '{print $1}')
  [[ "$actual" == "$expected" ]] || die "SHA-256 校验失败"
}

install_sing_box() {
  local archive_name archive_url api_url digest expected extracted_dir
  archive_name="sing-box-${VERSION_NUMBER}-linux-${ARCH}.tar.gz"
  archive_url="https://github.com/${SING_BOX_REPO}/releases/download/${VERSION}/${archive_name}"
  api_url="https://api.github.com/repos/${SING_BOX_REPO}/releases/tags/${VERSION}"

  download "$archive_url" "$TMP_DIR/$archive_name"
  digest=$(curl --retry 3 -fsSL "$api_url" \
    | jq -r --arg name "$archive_name" '.assets[] | select(.name == $name) | .digest // empty') \
    || die "获取校验值失败"
  [[ "$digest" == sha256:* ]] || die "sing-box Release 未提供 SHA-256 校验值"
  expected=${digest#sha256:}
  verify_sha256 "$TMP_DIR/$archive_name" "$expected"

  tar -xzf "$TMP_DIR/$archive_name" -C "$TMP_DIR"
  extracted_dir="$TMP_DIR/sing-box-${VERSION_NUMBER}-linux-${ARCH}"
  install -d -m 0755 "$SING_BOX_HOME"
  install -m 0755 "$extracted_dir/sing-box" "$SING_BOX_HOME/sing-box"

  if [[ ! -e "$SING_BOX_HOME/config.json" ]]; then
    install -m 0644 /dev/null "$SING_BOX_HOME/config.json"
    printf '%s\n' '{"log":{"level":"info"},"inbounds":[]}' > "$SING_BOX_HOME/config.json"
  fi

  install -m 0644 /dev/null "$RAINBOW_SYSTEMD_DIR/${SING_BOX_SERVICE}.service" || return 1
  cat > "$RAINBOW_SYSTEMD_DIR/${SING_BOX_SERVICE}.service" <<EOF || return 1
[Unit]
Description=Rainbow sing-box service
After=network.target

[Service]
ExecStart=$SING_BOX_HOME/sing-box run -c $SING_BOX_HOME/config.json
Restart=on-failure
RestartSec=5s
LimitNOFILE=infinity

[Install]
WantedBy=multi-user.target
EOF

  "$SING_BOX_HOME/sing-box" check -c "$SING_BOX_HOME/config.json" || return 1
  systemctl daemon-reload || return 1
  systemctl enable "$SING_BOX_SERVICE" || return 1
  restart_node_warp_services "$SING_BOX_SERVICE" || return 1
  "$SING_BOX_HOME/sing-box" version
  systemctl --no-pager --full status "$SING_BOX_SERVICE" || true
}

install_xray() {
  local xray_arch archive_name archive_url digest_url expected
  command -v unzip >/dev/null 2>&1 || die "安装 Xray 需要 unzip"

  case "$ARCH" in
    amd64) xray_arch="64" ;;
    arm64) xray_arch="arm64-v8a" ;;
  esac

  archive_name="Xray-linux-${xray_arch}.zip"
  archive_url="https://github.com/${XRAY_REPO}/releases/download/${VERSION}/${archive_name}"
  digest_url="${archive_url}.dgst"

  download "$archive_url" "$TMP_DIR/$archive_name"
  download "$digest_url" "$TMP_DIR/$archive_name.dgst"
  expected=$(awk -F '= ' '/^SHA2-256= / {print $2; exit}' "$TMP_DIR/$archive_name.dgst")
  [[ "$expected" =~ ^[0-9a-fA-F]{64}$ ]] || die "未获取到有效的 SHA-256 校验值"
  verify_sha256 "$TMP_DIR/$archive_name" "${expected,,}"

  unzip -q "$TMP_DIR/$archive_name" -d "$TMP_DIR/xray"
  install -d -m 0755 "$XRAY_HOME"
  install -m 0755 "$TMP_DIR/xray/xray" "$XRAY_HOME/xray"
  install -m 0644 "$TMP_DIR/xray/geoip.dat" "$TMP_DIR/xray/geosite.dat" "$XRAY_HOME/"

  if [[ ! -e "$XRAY_HOME/config.json" ]]; then
    install -m 0644 /dev/null "$XRAY_HOME/config.json"
    printf '%s\n' '{"log":{"loglevel":"warning"},"inbounds":[],"outbounds":[{"protocol":"freedom"}]}' \
      > "$XRAY_HOME/config.json"
  fi

  install -m 0644 /dev/null "$RAINBOW_SYSTEMD_DIR/${XRAY_SERVICE}.service" || return 1
  cat > "$RAINBOW_SYSTEMD_DIR/${XRAY_SERVICE}.service" <<EOF || return 1
[Unit]
Description=Rainbow Xray service
After=network.target

[Service]
Environment=XRAY_LOCATION_ASSET=$XRAY_HOME
ExecStart=$XRAY_HOME/xray run -config $XRAY_HOME/config.json
Restart=on-failure
RestartSec=5s
LimitNOFILE=infinity

[Install]
WantedBy=multi-user.target
EOF

  "$XRAY_HOME/xray" run -test -config "$XRAY_HOME/config.json" || return 1
  systemctl daemon-reload || return 1
  systemctl enable "$XRAY_SERVICE" || return 1
  restart_node_warp_services "$XRAY_SERVICE" || return 1
  "$XRAY_HOME/xray" version
  systemctl --no-pager --full status "$XRAY_SERVICE" || true
}

install_cloudflared() {
  local actual release_json asset_name asset_url digest expected

  detect_arch
  asset_name="cloudflared-linux-${ARCH}"
  info '正在查询 cloudflared 最新版本'
  release_json=$(curl --retry 3 -fsSL \
    "https://api.github.com/repos/${CLOUDFLARED_REPO}/releases/latest") \
    || {
      printf '查询 cloudflared 最新版本失败。\n' >&2
      return 1
    }
  asset_url=$(jq -r --arg name "$asset_name" \
    '.assets[] | select(.name == $name) | .browser_download_url' <<<"$release_json")
  digest=$(jq -r --arg name "$asset_name" \
    '.assets[] | select(.name == $name) | .digest // empty' <<<"$release_json")
  [[ -n "$asset_url" && "$asset_url" != "null" ]] || {
    printf '未找到 cloudflared 安装包：%s\n' "$asset_name" >&2
    return 1
  }
  [[ "$digest" == sha256:* ]] || {
    printf 'cloudflared Release 未提供 SHA-256 校验值。\n' >&2
    return 1
  }

  curl --retry 3 -fL "$asset_url" -o "$TMP_DIR/$asset_name" || {
    printf '下载 cloudflared 失败。\n' >&2
    return 1
  }
  expected=${digest#sha256:}
  actual=$(sha256sum "$TMP_DIR/$asset_name" | awk '{print $1}')
  [[ "$actual" == "$expected" ]] || {
    printf 'cloudflared SHA-256 校验失败。\n' >&2
    return 1
  }
  install -d -m 0700 "$CLOUDFLARED_HOME"
  install -m 0755 "$TMP_DIR/$asset_name" "$CLOUDFLARED_BIN"
  "$CLOUDFLARED_BIN" version
}

rainbow_is_initialized() {
  [[ -x "$XRAY_HOME/xray" && -f "$XRAY_HOME/config.json" \
    && -f "$RAINBOW_SYSTEMD_DIR/${XRAY_SERVICE}.service" \
    && -x "$SING_BOX_HOME/sing-box" && -f "$SING_BOX_HOME/config.json" \
    && -f "$RAINBOW_SYSTEMD_DIR/${SING_BOX_SERVICE}.service" \
    && -x "$WGCF_BIN" && -s "$WGCF_ACCOUNT" && -s "$WGCF_PROFILE" \
    && -s "$SELF_SIGNED_TLS_CERT" && -s "$SELF_SIGNED_TLS_KEY" ]]
}

initialize_rainbow() {
  info "开始初始化 Rainbow"

  if [[ ! -x "$XRAY_HOME/xray" || ! -f "$XRAY_HOME/config.json" \
    || ! -f "$RAINBOW_SYSTEMD_DIR/${XRAY_SERVICE}.service" ]]; then
    detect_arch
    PRODUCT="xray"
    REPO="$XRAY_REPO"
    read_latest_version
    install_xray || return 1
  fi

  if [[ ! -x "$SING_BOX_HOME/sing-box" || ! -f "$SING_BOX_HOME/config.json" \
    || ! -f "$RAINBOW_SYSTEMD_DIR/${SING_BOX_SERVICE}.service" ]]; then
    detect_arch
    PRODUCT="sing-box"
    REPO="$SING_BOX_REPO"
    read_latest_version
    install_sing_box || return 1
  fi

  ensure_warp_profile || die "初始化 WARP 配置失败"
  ensure_self_signed_certificate || die "初始化自签证书失败"
  info "Rainbow 初始化完成"
}

random_hex() {
  od -An -N "$1" -tx1 /dev/urandom | tr -d ' \n'
}

node_transport() {
  case "$1" in xhttp-h3|tuic|hysteria2) printf 'udp\n' ;; *) printf 'tcp\n' ;; esac
}

node_setup_bind() {
  case "$2" in
    ws) printf '0.0.0.0\n' ;;
    ws-tunnel|ws-named-tunnel) printf '127.0.0.1\n' ;;
    *) managed_ingress_listen "$1" ;;
  esac
}

node_port_available() {
  local home=$1 tag=$2 port=$3 transport=$4 bind=$5
  local xray_plan='' sing_plan='' sockets pid='' old_plan owners candidate custom peer peer_home pending
  candidate=$(bind_key "$bind") || return 1
  case "$candidate" in 4:0.0.0.0) candidate='4:*' ;; 6:\*) candidate='d:*' ;; esac
  if [[ -e "$XRAY_HOME/config.json" ]]; then
    xray_plan=$(ingress_plan xray "$XRAY_HOME/config.json") || return 1
  fi
  if [[ -e "$SING_BOX_HOME/config.json" ]]; then
    sing_plan=$(ingress_plan sing-box "$SING_BOX_HOME/config.json") || return 1
  fi
  if [[ "$home" == "$XRAY_HOME" ]]; then
    old_plan=$xray_plan custom=$sing_plan peer=sing-box peer_home=$SING_BOX_HOME
    pid=$(systemctl show -p MainPID --value "$XRAY_SERVICE" 2>/dev/null) || pid=''
  else
    old_plan=$sing_plan custom=$xray_plan peer=xray peer_home=$XRAY_HOME
    pid=$(systemctl show -p MainPID --value "$SING_BOX_SERVICE" 2>/dev/null) || pid=''
  fi
  if [[ -d "$peer_home/.pending-node" ]]; then
    pending=$(ingress_plan "$peer" "$peer_home/.pending-node/config.json") || return 1
    custom+=$'\n'"$pending"
  fi
  sockets=$(ingress_sockets "$pid") || { error '无法检查实际监听端口。'; return 1; }
  owners=$(socket_owners "$old_plan" "$sockets") || return 1
  awk -v own="$tag" -v port="$port" -v proto="$transport" -v addr="$candidate" "$INGRESS_MATCH_AWK"'
    FILENAME == ARGV[1] || FILENAME == ARGV[2] {
      if (NF < 6) next
      if (FILENAME == ARGV[1] && $6 == own) { ids[$5] = 1; next }
      if ($2 == proto && covers_port($3,port) && overlaps($4,addr)) bad=1
      next
    }
    $1 == proto && $2 == port && overlaps($3,addr) {
      if ($4 != 1 || $5 != 1 || $8 != own || ++old_sockets > 1) bad=1
    }
    END { for (id in ids) if (++n > 1) bad=1; exit bad }
  ' <(printf '%s\n' "$old_plan") <(printf '%s\n' "$custom") <(printf '%s\n' "$owners")
}

check_node_port() {
  local home=$1 type=$2 port=$3 tag="rainbow-$2" bind transport
  if [[ "$home" == "$XRAY_HOME" ]]; then tag="rainbow-vless-$type"; fi
  bind=$(node_setup_bind "$home" "$type") || return 1
  transport=$(node_transport "$type") || return 1
  node_port_available "$home" "$tag" "$port" "$transport" "$bind"
}

random_high_port() {
  local i port
  for ((i = 0; i < 100; i++)); do
    port=$((10000 + $(od -An -N 4 -tu4 /dev/urandom) % 55536))
    if check_node_port "$1" "$2" "$port"; then
      printf '%s\n' "$port"
      return
    fi
  done
  return 1
}

read_node_port() {
  local input port home=$1 type=$2

  while true; do
    read -r -p '请输入监听端口（直接回车随机生成）：' input || return 1
    if [[ -z "$input" ]]; then
      NODE_PORT=$(random_high_port "$home" "$type") || {
        printf '未找到可用的随机端口。\n' >&2
        return 1
      }
      printf '已选择随机端口：%s\n' "$NODE_PORT"
      return
    fi

    if [[ ! "$input" =~ ^[0-9]+$ || ${#input} -gt 5 ]]; then
      printf '端口必须是 1 到 65535 之间的整数。\n' >&2
    else
      port=$((10#$input))
      if ((port < 1 || port > 65535)); then
        printf '端口必须是 1 到 65535 之间的整数。\n' >&2
      elif ! check_node_port "$home" "$type" "$port"; then
        printf '端口 %s 不可用。\n' "$port" >&2
      else
        NODE_PORT=$port
        return
      fi
    fi
  done
}

valid_cf_https_port() {
  [[ "$1" =~ ^(443|2053|2083|2087|2096|8443)$ ]]
}

read_cf_https_port() {
  local input port

  while true; do
    read -r -p '请输入 Cloudflare HTTPS 端口 [443]：' input || return 1
    input=${input:-443}
    if ! valid_cf_https_port "$input"; then
      printf '仅支持 Cloudflare HTTPS 端口：443、2053、2083、2087、2096、8443。\n' >&2
      continue
    fi
    port=$((10#$input))
    if ! check_node_port "$XRAY_HOME" ws "$port"; then
      printf '端口 %s 已被占用。\n' "$port" >&2
      continue
    fi
    NODE_PORT=$port
    return
  done
}

detect_public_ipv4() {
  local address
  local -a bind_args=()
  if [[ -n "${1:-}" ]]; then bind_args=(--interface "$1"); fi
  address=$(curl ${bind_args[@]+"${bind_args[@]}"} --noproxy '*' --connect-timeout 4 \
    --max-time 6 -4 -fsSL https://api.ipify.org 2>/dev/null) || return 1
  [[ "$address" =~ ^([0-9]{1,3}[.]){3}[0-9]{1,3}$ ]] || return 1
  printf '%s\n' "$address"
}

assigned_ingress_addresses() {
  local family=$1
  shift
  ip "-$family" -d -j addr show "$@" scope global 2>/dev/null | jq -er --arg family "$family" '
    .[] | select(.linkinfo.info_kind != "wireguard" and .linkinfo.info_kind != "tun")
    | .addr_info[]? | select(.scope == "global"
      and ($family == "4" or ((.local // "") | test("^[23][0-9a-fA-F]{3}:")))
      and ([.temporary, .deprecated, .tentative, .dadfailed] | any | not)) | .local
  '
}

default_ingress_addresses() {
  local family=$1 target=1.1.1.1 route device source addresses
  [[ "$family" == 4 ]] || target=2606:4700:4700::1111
  route=$(ip "-$family" route get "$target" 2>/dev/null) || return 1
  read -r device source < <(awk 'NR == 1 {
    for (i = 1; i < NF; i++) {
      if ($i == "dev") device = $(i + 1)
      if ($i == "src") source = $(i + 1)
    }
    print device, source
  }' <<< "$route")
  [[ -n "$device" ]] || return 1
  addresses=$(assigned_ingress_addresses "$family" dev "$device") || return 1
  if [[ -n "$source" ]] && grep -Fqx -- "$source" <<< "$addresses"; then
    printf '%s\n' "$source"
    grep -Fxv -- "$source" <<< "$addresses" || true
  else
    printf '%s\n' "$addresses"
  fi
}

detect_public_ipv6_addresses() {
  default_ingress_addresses 6
}

read_ip_mode() {
  local home=$1 mode listen extra
  if [[ ! -e "$home/ip-mode" ]]; then printf 'legacy\t0.0.0.0\n'; return; fi
  if ! IFS=$'\t' read -r mode listen extra < "$home/ip-mode" || [[ -n "$extra" ]]; then
    error '无法读取入站 IP 模式。'; return 1
  fi
  case "$mode:$listen" in
    dual:::) ;;
    ipv4:*) [[ "$listen" =~ ^([0-9]{1,3}[.]){3}[0-9]{1,3}$ && "$listen" != 0.0.0.0 ]] || return 1 ;;
    ipv6:*) [[ "$listen" =~ ^[23][[:xdigit:]]{3}:[[:xdigit:]:]+$ ]] || return 1 ;;
    *) error '无效的入站 IP 模式文件。'; return 1 ;;
  esac
  printf '%s\t%s\n' "$mode" "$listen"
}

canonical_ipv6() {
  [[ "$1" =~ ^[[:xdigit:]:]+$ && "$1" == *:* ]] || return 1
  ip -6 -j route get "$1" 2>/dev/null | jq -er '.[0].dst'
}

requested_ingress_bind() {
  local mode=$1 requested=$2 addresses family=${1#ipv}
  if [[ "$mode" == dual ]]; then
    [[ -z "$requested" ]] || { error '双栈模式不能指定单个绑定地址。'; return 1; }
    printf '::\n'; return
  fi
  if [[ -n "$requested" ]]; then
    addresses=$(assigned_ingress_addresses "$family" up) || return 1
    if [[ "$family" == 6 ]] && ! grep -Fqx -- "$requested" <<< "$addresses"; then
      requested=$(canonical_ipv6 "$requested") || return 1
    fi
    grep -Fqx -- "$requested" <<< "$addresses" && printf '%s\n' "$requested"
  else
    addresses=$(default_ingress_addresses "$family") || return 1
    printf '%s\n' "${addresses%%$'\n'*}"
  fi
}

default_direct_share_address() {
  local state mode bind
  state=$(read_ip_mode "$1") || return 1
  IFS=$'\t' read -r mode bind <<< "$state"
  case "$mode" in
    ipv6) printf '%s\n' "$bind" ;;
    ipv4) detect_public_ipv4 "$bind" ;;
    *) detect_public_ipv4 ;;
  esac
}

managed_ingress_listen() {
  local state mode listen
  state=$(read_ip_mode "$1") || return 1
  IFS=$'\t' read -r mode listen <<< "$state"
  if [[ "$mode" == ipv4 || "$mode" == ipv6 ]]; then
    requested_ingress_bind "$mode" "$listen" >/dev/null || {
      error "绑定地址 $listen 已不可用，请重新应用入站 IP 模式。"; return 1;
    }
  fi
  printf '%s\n' "$listen"
}

detect_reality_server_name() {
  local country

  country=$(curl --retry 2 --connect-timeout 5 -fsSL \
    https://www.cloudflare.com/cdn-cgi/trace \
    | awk -F= '$1 == "loc" {gsub(/\r/, "", $2); print $2; exit}' || true)
  case "$country" in
    SG) printf '%s\n' 'mirror.sg.gs' ;;
    US) printf '%s\n' 'www.stanford.edu' ;;
    *) printf '%s\n' 'www.kernel.org' ;;
  esac
}

valid_direct_share_address() {
  [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] ||
    { [[ "$1" == *:* ]] && bind_key "$1" >/dev/null; }
}

read_node_address() {
  local home=$1 default_address input
  default_address=$(default_direct_share_address "$home" || true)

  while true; do
    if [[ -n "$default_address" ]]; then
      read -r -p "请输入节点地址（直接回车使用 ${default_address}）：" input || return 1
      NODE_ADDRESS=${input:-$default_address}
    else
      read -r -p '请输入节点 IP 或域名：' NODE_ADDRESS || return 1
    fi
    if valid_direct_share_address "$NODE_ADDRESS"; then return; fi
    printf '节点地址格式错误。\n' >&2
  done
}

read_node_details() {
  local default_domain input

  if [[ "$NODE_TYPE" == "ws" ]]; then
    read_ws_node_details
    return
  fi
  if [[ "$NODE_TYPE" == "ws-tunnel" || "$NODE_TYPE" == "ws-named-tunnel" ]]; then
    read_tunnel_node_details
    return
  fi

  if [[ "$NODE_TYPE" == "xhttp-h3" ]]; then
    read_node_port "$XRAY_HOME" "$NODE_TYPE" || return
    IFS= read -r input < "$TLS_DOMAIN_FILE" || return 1
    default_domain="h3.${input}"
    while true; do
      read -r -p "请输入 TLS 域名 [${default_domain}]：" input || return 1
      NODE_SERVER_NAME=$(normalize_domain "${input:-$default_domain}")
      if valid_domain "$NODE_SERVER_NAME" \
        && certificate_matches_hostname "$ACME_TLS_CERT" "$NODE_SERVER_NAME"; then
        break
      fi
      printf '请输入当前 ACME 证书覆盖的有效域名。\n' >&2
    done
    while true; do
      read -r -p "请输入节点 IP 或域名 [${NODE_SERVER_NAME}]：" input || return 1
      NODE_ADDRESS=${input:-$NODE_SERVER_NAME}
      valid_direct_share_address "$NODE_ADDRESS" && break
      printf '节点地址格式错误。\n' >&2
    done
  else
    read_node_port "$XRAY_HOME" "$NODE_TYPE" || return
    read_node_address "$XRAY_HOME" || return
    default_domain=$(detect_reality_server_name)
    info "按服务器地区推荐 REALITY 伪装域名：$default_domain"
    while true; do
      read -r -p "请输入 REALITY 伪装域名（直接回车确认 ${default_domain}）：" input || return 1
      NODE_SERVER_NAME=$(normalize_domain "${input:-$default_domain}")
      valid_domain "$NODE_SERVER_NAME" && break
      printf 'REALITY 伪装域名格式错误，请输入域名，不含协议、端口或路径。\n' >&2
    done
  fi

  NODE_PATH=""
  if [[ "$NODE_TYPE" == "xhttp" || "$NODE_TYPE" == "xhttp-h3" ]]; then
    read -r -p '请输入 XHTTP 路径（直接回车随机生成）：' input || return 1
    NODE_PATH=${input:-/$(random_hex 4)}
    [[ "$NODE_PATH" == /* ]] || NODE_PATH="/$NODE_PATH"
    [[ "$NODE_PATH" =~ ^/[A-Za-z0-9._~/-]*$ ]] || {
      printf 'XHTTP 路径只能包含字母、数字、/、-、_、. 和 ~。\n' >&2
      return 1
    }
    printf 'XHTTP 路径：%s\n' "$NODE_PATH"
  fi
}

resolve_xray_cli_node_details() {
  local index start
  local -a cf_ports=(443 2053 2083 2087 2096 8443)

  if [[ -z "$NODE_PORT" ]]; then
    if [[ "$NODE_TYPE" == "ws" ]]; then
      start=$(($(od -An -N 1 -tu1 /dev/urandom) % ${#cf_ports[@]}))
      for ((index = 0; index < ${#cf_ports[@]}; index++)); do
        NODE_PORT=${cf_ports[(start + index) % ${#cf_ports[@]}]}
        if check_node_port "$XRAY_HOME" "$NODE_TYPE" "$NODE_PORT"; then
          break
        fi
        NODE_PORT=""
      done
      [[ -n "$NODE_PORT" ]] || {
        xray_cli_error '没有可用的 Cloudflare HTTPS 端口。'
        return
      }
    else
      NODE_PORT=$(random_high_port "$XRAY_HOME" "$NODE_TYPE") || {
        xray_cli_error '未找到可用的随机端口。'
        return
      }
    fi
    info "已选择随机端口：$NODE_PORT"
  elif ! check_node_port "$XRAY_HOME" "$NODE_TYPE" "$NODE_PORT"; then
    xray_cli_error "端口 ${NODE_PORT} 已被占用。"
    return
  fi

  case "$NODE_TYPE" in
    xhttp | tcp)
      if [[ -z "$NODE_SERVER_NAME" ]]; then
        NODE_SERVER_NAME=$(detect_reality_server_name)
        info "已选择内置 REALITY 伪装域名：$NODE_SERVER_NAME"
      fi
      if [[ -z "$NODE_ADDRESS" ]]; then
        NODE_ADDRESS=$(default_direct_share_address "$XRAY_HOME") || {
          xray_cli_error '无法检测节点连接地址，请使用 --address 指定域名或 IP 地址。'
          return
        }
      fi
      [[ "$NODE_TYPE" != "xhttp" ]] || NODE_PATH=${NODE_PATH:-/$(random_hex 4)}
      ;;
    xhttp-h3)
      NODE_ADDRESS=${NODE_ADDRESS:-$NODE_SERVER_NAME}
      certificate_matches_hostname "$ACME_TLS_CERT" "$NODE_SERVER_NAME" || {
          xray_cli_error "当前 ACME 证书不包含域名：$NODE_SERVER_NAME"
          return
        }
      NODE_PATH=${NODE_PATH:-/$(random_hex 4)}
      ;;
    ws)
      NODE_ADDRESS=${NODE_ADDRESS:-$NODE_SERVER_NAME}
      certificate_matches_hostname "$ACME_TLS_CERT" "$NODE_SERVER_NAME" || {
          xray_cli_error "当前 ACME 证书不包含域名：$NODE_SERVER_NAME"
          return
        }
      if ! command -v getent >/dev/null 2>&1 \
        || ! getent ahosts "$NODE_ADDRESS" >/dev/null 2>&1; then
          xray_cli_error "优选域名无法解析：$NODE_ADDRESS"
          return
      fi
      NODE_PATH=${NODE_PATH:-/$(random_hex 4)}
      ;;
    ws-tunnel)
      NODE_SERVER_NAME=""
      if [[ -n "$NODE_ADDRESS" ]]; then
        if ! command -v getent >/dev/null 2>&1 \
          || ! getent ahosts "$NODE_ADDRESS" >/dev/null 2>&1; then
          xray_cli_error "优选域名无法解析：$NODE_ADDRESS"
          return
        fi
      fi
      NODE_PATH=${NODE_PATH:-/$(random_hex 4)}
      ;;
    ws-named-tunnel)
      NODE_ADDRESS=${NODE_ADDRESS:-$NODE_SERVER_NAME}
      NODE_PATH=${NODE_PATH:-/$(random_hex 4)}
      ;;
  esac
}

valid_domain_prefix() {
  [[ ${#1} -ge 1 && ${#1} -le 63 \
    && "$1" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]]
}

read_websocket_path() {
  local input

  read -r -p '请输入 WebSocket 路径（直接回车随机生成）：' input || return 1
  NODE_PATH=${input:-/$(random_hex 4)}
  [[ "$NODE_PATH" == /* ]] || NODE_PATH="/$NODE_PATH"
  [[ "$NODE_PATH" =~ ^/[A-Za-z0-9._~/-]*$ ]] || {
    printf 'WebSocket 路径只能包含字母、数字、/、-、_、. 和 ~。\n' >&2
    return 1
  }
}

read_ws_node_details() {
  local input root_domain

  valid_acme_certificate || {
    printf 'VLESS + WebSocket 节点必须先配置有效的 ACME 证书。\n' >&2
    return 1
  }
  IFS= read -r root_domain < "$TLS_DOMAIN_FILE"
  read_cf_https_port || return

  while true; do
    printf '当前证书根域名：%s\n' "$root_domain"
    read -r -p '请输入 CDN 域名前缀 [cdn]：' input || return 1
    input=$(normalize_domain "${input:-cdn}")
    if valid_domain_prefix "$input"; then
      NODE_DOMAIN_PREFIX=$input
      break
    fi
    printf '域名前缀只能包含小写字母、数字和连字符，且不能以连字符开头或结尾。\n' >&2
  done

  NODE_SERVER_NAME="${NODE_DOMAIN_PREFIX}.${root_domain}"
  NODE_ADDRESS=$NODE_SERVER_NAME
  certificate_matches_hostname "$ACME_TLS_CERT" "$NODE_SERVER_NAME" || {
      printf '当前 ACME 证书不包含域名：%s\n' "$NODE_SERVER_NAME" >&2
      return 1
    }
  printf '完整节点域名：%s\n' "$NODE_SERVER_NAME"

  command -v getent >/dev/null 2>&1 || {
    printf '校验优选域名需要 getent 命令。\n' >&2
    return 1
  }
  while true; do
    read -r -p "请输入优选域名（直接回车使用 ${NODE_SERVER_NAME}）：" input || return 1
    input=$(normalize_domain "$input")
    NODE_ADDRESS=${input:-$NODE_SERVER_NAME}
    if ! valid_domain "$NODE_ADDRESS"; then
      printf '优选域名格式错误，请勿输入协议、路径或端口。\n' >&2
    elif ! getent ahosts "$NODE_ADDRESS" >/dev/null 2>&1; then
      printf '优选域名无法解析：%s\n' "$NODE_ADDRESS" >&2
    else
      break
    fi
  done
  printf '%s\n' \
    "客户端连接地址：$NODE_ADDRESS" \
    "TLS SNI / WebSocket Host：$NODE_SERVER_NAME"

  read_websocket_path || return
  printf '%s\n' \
    "WebSocket 路径：$NODE_PATH" \
    '' \
    '请在 Cloudflare 添加并开启小黄云：' \
    "  类型：A" \
    "  名称：$NODE_DOMAIN_PREFIX" \
    '  内容：服务器公网 IP' \
    '  代理状态：已代理（开启小黄云）' \
    "  完整域名：$NODE_SERVER_NAME" \
    "  端口：$NODE_PORT" \
    '  SSL/TLS 模式：Full (strict)'
}

read_quick_tunnel_node_details() {
  local input

  read_node_port "$XRAY_HOME" "$NODE_TYPE" || return
  NODE_SERVER_NAME=""
  read_websocket_path || return

  while true; do
    read -r -p '请输入优选域名（直接回车使用临时隧道域名）：' input || return 1
    input=$(normalize_domain "$input")
    if [[ -z "$input" ]]; then
      NODE_ADDRESS=$input
      break
    elif ! valid_domain "$input"; then
      printf '优选域名格式错误，请勿输入协议、路径或端口。\n' >&2
    elif ! command -v getent >/dev/null 2>&1 \
      || ! getent ahosts "$input" >/dev/null 2>&1; then
      printf '优选域名无法解析：%s\n' "$input" >&2
    else
      NODE_ADDRESS=$input
      break
    fi
  done
  printf '%s\n' \
    "本地监听端口：$NODE_PORT" \
    "WebSocket 路径：$NODE_PATH" \
    '临时隧道域名将在 cloudflared 启动后生成。'
}

read_tunnel_node_details() {
  read -r -s -p '请输入 Cloudflare Tunnel Token（留空创建临时隧道）：' \
    NODE_TUNNEL_TOKEN || return 1
  printf '\n'

  if [[ -z "$NODE_TUNNEL_TOKEN" ]]; then
    NODE_TYPE="ws-tunnel"
    read_quick_tunnel_node_details
  else
    NODE_TYPE="ws-named-tunnel"
    if ! read_named_tunnel_node_details; then
      NODE_TUNNEL_TOKEN=""
      return 1
    fi
  fi
}

read_named_tunnel_node_details() {
  local input root_domain

  [[ -s "$TLS_DOMAIN_FILE" ]] || {
    printf '未找到可复用的根域名，请先通过证书管理配置域名。\n' >&2
    return 1
  }
  IFS= read -r root_domain < "$TLS_DOMAIN_FILE"
  valid_domain "$root_domain" || {
    printf '已保存的根域名格式错误：%s\n' "$root_domain" >&2
    return 1
  }
  read_node_port "$XRAY_HOME" "$NODE_TYPE" || return

  while true; do
    printf '当前根域名：%s\n' "$root_domain"
    read -r -p '请输入固定隧道子域名前缀 [tunnel]：' input || return 1
    input=$(normalize_domain "${input:-tunnel}")
    if valid_domain_prefix "$input"; then
      NODE_SERVER_NAME="${input}.${root_domain}"
      break
    fi
    printf '子域名前缀只能包含小写字母、数字和连字符，且不能以连字符开头或结尾。\n' >&2
  done

  read_websocket_path || return

  while true; do
    read -r -p "请输入优选域名（直接回车使用 ${NODE_SERVER_NAME}）：" input || return 1
    input=$(normalize_domain "$input")
    NODE_ADDRESS=${input:-$NODE_SERVER_NAME}
    if ! valid_domain "$NODE_ADDRESS"; then
      printf '优选域名格式错误，请勿输入协议、路径或端口。\n' >&2
    elif [[ -n "$input" ]] && { ! command -v getent >/dev/null 2>&1 \
      || ! getent ahosts "$input" >/dev/null 2>&1; }; then
      printf '优选域名无法解析：%s\n' "$input" >&2
    else
      break
    fi
  done

  printf '%s\n' \
    "完整隧道域名：$NODE_SERVER_NAME" \
    "本地回源地址：http://127.0.0.1:$NODE_PORT" \
    "WebSocket 路径：$NODE_PATH" \
    '' \
    '请在该 Tunnel 的 Published application 中添加：' \
    "  Hostname：$NODE_SERVER_NAME" \
    "  Service：http://127.0.0.1:$NODE_PORT"
  if [[ -t 0 ]]; then
    read -r -p '配置完成后按 Enter 继续...' _ || return 1
  fi
}

select_warp_mode() {
  local choice

  printf '%s\n' \
    '' \
    '请选择该节点的 WARP 出站模式：' \
    '1) 仅启用直连节点（默认）' \
    '2) 仅创建 WARP 节点' \
    '3) 同时创建直出和 WARP 节点' \
    ''
  while true; do
    read -r -p '请输入 [1/2/3]（直接回车选择 1）：' choice || return 1
    case "${choice:-1}" in
      1) WARP_MODE="direct"; return ;;
      2) WARP_MODE="warp"; return ;;
      3) WARP_MODE="both"; return ;;
      *) printf '无效选项，请输入 1、2 或 3。\n' >&2 ;;
    esac
  done
}

select_vless_encryption() {
  local choice

  VLESS_ENCRYPTION_ENABLED=0
  NODE_ENCRYPTION="none"
  NODE_DECRYPTION="none"
  [[ "$NODE_TYPE" == ws* ]] || return 0
  printf '%s\n' \
    '' \
    '是否启用 VLESS ENC：' \
    '1) 不启用（默认，兼容性最好）' \
    '2) 启用（仅支持新版 Xray 内核客户端）' \
    ''
  while true; do
    read -r -p '请输入 [1/2]（直接回车选择 1）：' choice || return 1
    case "${choice:-1}" in
      1) return ;;
      2) VLESS_ENCRYPTION_ENABLED=1; return ;;
      *) printf '无效选项，请输入 1 或 2。\n' >&2 ;;
    esac
  done
}

install_wgcf() {
  local release_json tag version asset_name asset_url expected actual

  detect_arch
  info "正在查询 wgcf 最新版本"
  release_json=$(curl --retry 3 -fsSL "https://api.github.com/repos/${WGCF_REPO}/releases/latest") || {
    printf '查询 wgcf 最新版本失败。\n' >&2
    return 1
  }
  tag=$(jq -r '.tag_name // empty' <<<"$release_json")
  version=${tag#v}
  asset_name="wgcf_${version}_linux_${ARCH}"
  asset_url=$(jq -r --arg name "$asset_name" \
    '.assets[] | select(.name == $name) | .browser_download_url' <<<"$release_json")
  expected=$(jq -r --arg name "$asset_name" \
    '.assets[] | select(.name == $name) | .digest // empty' <<<"$release_json")
  expected=${expected#sha256:}
  [[ -n "$version" && -n "$asset_url" ]] || {
    printf '未找到适用于当前架构的 wgcf 安装包。\n' >&2
    return 1
  }

  curl --retry 3 -fL "$asset_url" -o "$TMP_DIR/$asset_name" || {
    printf '下载 wgcf 失败。\n' >&2
    return 1
  }
  actual=$(sha256sum "$TMP_DIR/$asset_name" | awk '{print $1}')
  [[ "$expected" =~ ^[0-9a-fA-F]{64}$ && "$actual" == "$expected" ]] || {
    printf 'wgcf SHA-256 校验失败。\n' >&2
    return 1
  }

  install -d -m 0700 "$WARP_HOME"
  install -m 0755 "$TMP_DIR/$asset_name" "$WGCF_BIN"
  info "wgcf ${tag} 已安装"
}

read_wgcf_profile_value() {
  local key=$1
  awk -v key="$key" '
    $0 ~ "^[[:space:]]*" key "[[:space:]]*=" {
      sub("^[^=]*=[[:space:]]*", "")
      sub("[[:space:]]*$", "")
      gsub("\\r", "")
      print
      exit
    }
  ' "$WGCF_PROFILE"
}

load_wgcf_profile() {
  [[ -s "$WGCF_PROFILE" ]] || return 1

  WARP_PRIVATE_KEY=$(read_wgcf_profile_value PrivateKey)
  WARP_ADDRESSES=$(read_wgcf_profile_value Address)
  WARP_PUBLIC_KEY=$(read_wgcf_profile_value PublicKey)
  WARP_ALLOWED_IPS=$(read_wgcf_profile_value AllowedIPs)
  WARP_ENDPOINT=$(read_wgcf_profile_value Endpoint)
  [[ -n "$WARP_PRIVATE_KEY" && -n "$WARP_ADDRESSES" && -n "$WARP_PUBLIC_KEY" \
    && -n "$WARP_ENDPOINT" ]] || return 1
  WARP_ALLOWED_IPS=${WARP_ALLOWED_IPS:-0.0.0.0/0, ::/0}
}

detect_warp_domain_strategy() {
  WARP_DOMAIN_STRATEGY=""
  WARP_ENDPOINT_FAMILY=""
  if ip -4 route show default | grep -q .; then
    WARP_ENDPOINT_FAMILY="4"
  elif ip -6 route show default | grep -q .; then
    WARP_ENDPOINT_FAMILY="6"
  fi
  if [[ "$WARP_ENDPOINT_FAMILY" == "4" ]] && ! ip -6 route show default | grep -q .; then
    WARP_DOMAIN_STRATEGY="ForceIPv4"
  elif [[ "$WARP_ENDPOINT_FAMILY" == "6" ]]; then
    WARP_DOMAIN_STRATEGY="ForceIPv6"
  fi
}

resolve_warp_endpoint() {
  local endpoint_address resolved_address="" automatic_mtu=1280

  endpoint_address=${WARP_ENDPOINT%:*}
  endpoint_address=${endpoint_address#[}
  endpoint_address=${endpoint_address%]}
  WARP_ENDPOINT_PORT=${WARP_ENDPOINT##*:}
  [[ -n "$endpoint_address" && "$WARP_ENDPOINT_PORT" =~ ^[0-9]+$ ]] || return 1

  case "$WARP_ENDPOINT_FAMILY" in
    4)
      resolved_address=$(getent ahostsv4 "$endpoint_address" \
        | awk 'NR == 1 {print $1}' || true)
      automatic_mtu=1440
      ;;
    6)
      resolved_address=$(getent ahostsv6 "$endpoint_address" \
        | awk 'NR == 1 {print $1}' || true)
      automatic_mtu=1420
      ;;
    *) return 1 ;;
  esac

  WARP_ENDPOINT_ADDRESS=${resolved_address:-$endpoint_address}
  WARP_MTU=$automatic_mtu
  [[ -n "$resolved_address" ]] || WARP_MTU=1280
  if [[ -n "$resolved_address" ]]; then
    [[ "$WARP_ENDPOINT_FAMILY" == "4" ]] \
      && WARP_ENDPOINT="${resolved_address}:${WARP_ENDPOINT_PORT}" \
      || WARP_ENDPOINT="[${resolved_address}]:${WARP_ENDPOINT_PORT}"
  fi

  if [[ -n "${WARP_MTU_OVERRIDE:-}" ]]; then
    [[ "$WARP_MTU_OVERRIDE" =~ ^[0-9]+$ \
      && "$WARP_MTU_OVERRIDE" -ge 1280 && "$WARP_MTU_OVERRIDE" -le "$WARP_MTU" ]] || {
      printf 'WARP_MTU_OVERRIDE 必须在 1280 到 %s 之间。\n' "$WARP_MTU" >&2
      return 1
    }
    WARP_MTU=$WARP_MTU_OVERRIDE
  fi
}

ensure_warp_profile() {
  install -d -m 0700 "$WARP_HOME"
  [[ -x "$WGCF_BIN" ]] || install_wgcf || return
  load_wgcf_profile && return

  if [[ ! -s "$WGCF_ACCOUNT" ]]; then
    printf '%s\n' \
      '首次启用 WARP 需要通过 wgcf 注册 Cloudflare WARP 账户。' \
      '服务条款：https://www.cloudflare.com/application/terms/'
    (umask 077; "$WGCF_BIN" register --accept-tos --config "$WGCF_ACCOUNT") || {
      [[ -s "$WGCF_ACCOUNT" ]] || return 1
      info "wgcf 已生成账户，继续验证配置"
    }
    chmod 0600 "$WGCF_ACCOUNT"
  fi

  (umask 077; "$WGCF_BIN" generate --config "$WGCF_ACCOUNT" --profile "$WGCF_PROFILE") || return
  chmod 0600 "$WGCF_PROFILE"
  load_wgcf_profile || {
    printf 'wgcf 生成的 WireGuard 配置不完整。\n' >&2
    return 1
  }
}

readonly WARP_CSV_JQ='def csv: split(",") | map(gsub("^[ \t]+|[ \t]+$"; "")) | map(select(length > 0));'
# shellcheck disable=SC2016
readonly XRAY_WARP_OUTBOUND='{
  tag: "rainbow-warp",
  protocol: "wireguard",
  settings: ({
    secretKey: $warp_secret,
    address: ($warp_addresses | csv),
    peers: [{endpoint: $warp_endpoint, publicKey: $warp_public_key, allowedIPs: ($warp_allowed_ips | csv)}],
    mtu: $warp_mtu
  } + if $warp_domain_strategy == "" then {}
      else {domainStrategy: $warp_domain_strategy} end)
}'
# shellcheck disable=SC2016
readonly SING_BOX_WARP_ENDPOINT='{
  type: "wireguard",
  tag: "rainbow-warp",
  system: false,
  mtu: $warp_mtu,
  address: ($warp_addresses | csv),
  private_key: $warp_secret,
  peers: [{
    address: $warp_endpoint_address,
    port: $warp_endpoint_port,
    public_key: $warp_public_key,
    allowed_ips: ($warp_allowed_ips | csv)
  }]
}'

jq_warp() {
  jq --rawfile warp_secret <(printf '%s' "${WARP_PRIVATE_KEY:-}") \
    --arg warp_addresses "${WARP_ADDRESSES:-}" \
    --arg warp_public_key "${WARP_PUBLIC_KEY:-}" \
    --arg warp_allowed_ips "${WARP_ALLOWED_IPS:-}" \
    --arg warp_endpoint "${WARP_ENDPOINT:-}" \
    --arg warp_domain_strategy "${WARP_DOMAIN_STRATEGY:-}" \
    --arg warp_endpoint_address "${WARP_ENDPOINT_ADDRESS:-}" \
    --argjson warp_endpoint_port "${WARP_ENDPOINT_PORT:-0}" \
    --argjson warp_mtu "${WARP_MTU:-1280}" "$@"
}

# shellcheck disable=SC2016
readonly NODE_WARP_JQ='
  def routing_key: if $engine == "xray" then "routing" else "route" end;
  def warp_key: if $engine == "xray" then "outbounds" else "endpoints" end;
  def managed_tag:
    strings | test(if $engine == "xray" then
      "^rainbow-vless-(xhttp|xhttp-h3|tcp|ws|ws-tunnel|ws-named-tunnel)$"
      else "^rainbow-(tuic|anytls|hysteria2)$" end);
  def direct_account($tag): $tag | sub("^rainbow-vless-"; "rainbow-");
  def managed_rule($tag; $account):
    if $engine == "xray" then
      {type: "field", inboundTag: [$tag], user: [$account], outboundTag: "rainbow-warp"}
    else
      {inbound: [$tag], auth_user: [$account], action: "route", outbound: "rainbow-warp"}
    end;
  def legacy_rule($tag):
    managed_rule($tag; direct_account($tag) + "-warp") | del(.inboundTag, .inbound);
  def accounts:
    if $engine == "xray" then .settings.clients[]? else .users[]? end;
  def account_name: if $engine == "xray" then .email else .name end;
  def credential: if $engine == "xray" then .id else .password end;
  def account_uuid: if $engine == "xray" then .id else .uuid end;
  def owned_rule($tag; $account):
    . == managed_rule($tag; $account)
    or ($account == (direct_account($tag) + "-warp") and . == legacy_rule($tag));
  def owned_for_tag($tag):
    owned_rule($tag; direct_account($tag)) or owned_rule($tag; direct_account($tag) + "-warp");
  def first_item: if type == "array" then .[0] else null end;
  def rule_account:
    if $engine == "xray" then .user else .auth_user end | first_item;
  def rule_tag:
    (if $engine == "xray" then .inboundTag else .inbound end | first_item | strings // null)
    // ((rule_account | strings // "") | rtrimstr("-warp")
        | if $engine == "xray" then sub("^rainbow-"; "rainbow-vless-") else . end);
  def warp_entry:
    .tag == "rainbow-warp"
    and (if $engine == "xray" then .protocol else .type end) == "wireguard";
  def warp_exists: ([.[warp_key][]? | select(.tag == "rainbow-warp")] | length == 1 and all(.[]; warp_entry));
  def direct_outbound: .type == "direct" and (.detour // "") == "";
  def default_direct:
    if $engine == "xray" then .outbounds[0] | .protocol == "freedom"
      and (.proxySettings.tag // "") == "" and (.streamSettings.sockopt.dialerProxy // "") == ""
    elif (.route.final // "") != "" then
      .route.final as $tag | any(.outbounds[]?; .tag == $tag and direct_outbound)
    else .outbounds[0] | . == null or direct_outbound
    end;
  def egress($tag; $account):
    # Unknown rules can match; an exact managed rule for another account cannot.
    ([.[routing_key].rules[]? | rule_tag as $inbound | rule_account as $user
      | select(((($inbound | managed_tag) and owned_for_tag($inbound)) | not)
               or ($user == $account and ($inbound == $tag or . == legacy_rule($inbound))))][0]) as $first
    | if $first == null and default_direct then "direct"
      elif $first != null and ($first | owned_rule($tag; $account)) and warp_exists then "warp"
      else "unknown" end;
  def replacement_slots($tag):
    . as $config | [.inbounds[]? | select(.tag == $tag)] as $inbounds
    | [$inbounds[] | accounts | (account_name) as $name
        | {name: $name, credential: credential, uuid: account_uuid, route: ($config | egress($tag; $name))}] as $slots
    | if ($inbounds | length) != 1 or ($slots | length) == 0
      or ($slots | group_by(.route) | any(.[]; length > 1))
      or ($slots | group_by(.credential) | any(.[]; length > 1))
      or ($slots | group_by(.name) | any(.[]; length > 1))
      or ($slots | any(.[];
        (.credential | type != "string" or length == 0)
        or (.route != "warp" and .route != "direct")
        or (.name != direct_account($tag) and .name != (direct_account($tag) + "-warp")
            and ($engine != "xray" or .name != null or .route != "direct")))) then
        error("Cannot replace one route: existing accounts are custom or ambiguous")
      else $slots end;
  def replacement_name($tag; $mode; $preserve):
    direct_account($tag) as $direct | ($direct + "-warp") as $warp
    | (if $mode == "direct" then $direct else $warp end) as $preferred
    | if $preserve then replacement_slots($tag) as $slots
        | ([$slots[] | select(.route == $mode)][0]) as $old
        | if $old != null then ($old.name // $direct)
          elif any($slots[]; (.name // $direct) == $preferred)
          then (if $preferred == $warp then $direct else $warp end)
          else $preferred end
      else $preferred end;
  def replacement_rules($tag; $mode; $preserve; $account):
    (if $mode == "direct" then [] else [managed_rule($tag; $account)] end) as $new
    | .[routing_key].rules = (reduce .[routing_key].rules[]? as $rule
        ({rules: [], replaced: false};
          if ($rule | if $preserve then owned_rule($tag; $account) else owned_for_tag($tag) end) then
            if .replaced then . else .rules += $new | .replaced = true end
          else .rules += [$rule] end)
        | if .replaced then .rules else $new + .rules end);
  def replace_account($tag; $mode; $new):
    (replacement_slots($tag) | map(select(.route == $mode))) as $old
    | .inbounds |= map(if .tag == $tag then
        (if $engine == "xray" then .settings.clients else .users end) |=
          (if ($old | length) == 0 then . + [$new]
           else map(if account_name == $old[0].name then $new else . end) end)
      else . end);
  def without_unused_warp:
    if $engine == "xray" and (.outbounds[0] | warp_entry) then .
    elif ([. | del(.[warp_key][]? | select(warp_entry)) | .. | strings] | index("rainbow-warp")) != null then .
    else .[warp_key] = [.[warp_key][]? | select(warp_entry | not)] end;
  def with_warp($entry):
    if warp_exists then .
    elif any(.[warp_key][]?; .tag == "rainbow-warp") then error("rainbow-warp outbound is custom or ambiguous")
    else .[warp_key] += [$entry] end;
'

node_warp_accounts() {
  local engine=$1 config=$2
  jq -r --arg engine "$engine" "$NODE_WARP_JQ"'
    . as $config | .inbounds[]? | .tag as $tag
    | (if $engine == "xray" then
         select($tag | strings | test("^rainbow-vless-(xhttp|xhttp-h3|tcp|ws|ws-tunnel|ws-named-tunnel)$"))
         | .settings.clients[]? | [.email, .id]
       else
         select($tag | strings | test("^rainbow-(tuic|anytls|hysteria2)$"))
         | .users[]? | [.name, .password]
       end) as [$account, $credential]
    | ($tag | sub(if $engine == "xray" then "^rainbow-vless-" else "^rainbow-" end; "")) as $type
    | select($account == ("rainbow-" + $type) or $account == ("rainbow-" + $type + "-warp"))
    | [$tag, $type, $account, ($config | egress($tag; $account)), $credential] | @tsv
  ' "$config"
}

# shellcheck disable=SC2016
write_node_warp_config() {
  local engine=$1 config=$2 tag=$3 account=$4 mode=$5 entry
  if [[ "$engine" == xray ]]; then entry=$XRAY_WARP_OUTBOUND
  else entry=$SING_BOX_WARP_ENDPOINT; fi
  jq_warp --arg engine "$engine" --arg tag "$tag" --arg account "$account" \
    --arg mode "$mode" "$WARP_CSV_JQ $NODE_WARP_JQ"'
    ([.inbounds[]? | select(.tag == $tag)
        | if $engine == "xray" then .settings.clients[]? | .email else .users[]? | .name end
        | select(. == $account)]) as $matches
    | if ($matches | length) != 1 or egress($tag; $account) == "unknown" then
        error("Node or route is missing, ambiguous, or changed")
      else . end
    | managed_rule($tag; $account) as $rule
    | .[routing_key].rules = ((if $mode == "warp" then [$rule] else [] end)
        + [.[routing_key].rules[]? | select(owned_rule($tag; $account) | not)])
    | if $mode == "warp" then with_warp('"$entry"') else . end
    | if egress($tag; $account) == $mode then .
      else error("Cannot confirm the selected outbound") end
  ' "$config"
}

apply_node_warp() (
  local engine=$1 tag=$2 account=$3 mode=$4 home binary service stage='' candidate backup tunnel
  local swapped=0 committed=0 refresh=refresh_sing_box_client_info
  local -a check_args=(check -c) active_tunnels=()
  if [[ "$engine" == xray ]]; then
    home=$XRAY_HOME; binary="$home/xray"; service=$XRAY_SERVICE
    check_args=(run -test -config); refresh=refresh_xray_client_info
  else
    home=$SING_BOX_HOME; binary="$home/sing-box"; service=$SING_BOX_SERVICE
  fi
  lock_core_config "$home" || return 1
  require_no_pending_changes "$home" || return 1
  if [[ "$engine" == xray ]]; then
    for tunnel in "$CLOUDFLARED_SERVICE" "$CLOUDFLARED_NAMED_SERVICE"; do
      if systemctl is-active --quiet "$tunnel"; then active_tunnels+=("$tunnel"); fi
    done
  elif [[ "$mode" == warp ]] && ! sing_box_version_at_least 11; then
    error 'WARP 需要 sing-box 1.11.0 或更高版本。'; return 1
  fi
  if [[ "$mode" == warp ]] && ! jq -e --arg engine "$engine" "$NODE_WARP_JQ warp_exists" \
    "$home/config.json" >/dev/null; then
    command -v getent >/dev/null || { error '初始化 WARP 需要 getent。'; return 1; }
    ensure_warp_profile || return 1
    detect_warp_domain_strategy
    resolve_warp_endpoint || return 1
  fi

  # shellcheck disable=SC2329 # EXIT trap runs before the subshell releases its core lock.
  cleanup_node_warp() {
    trap '' HUP INT TERM
    if ((swapped && !committed)); then
      if install -m 0600 "$backup" "$stage/rollback.json" \
        && mv -f "$stage/rollback.json" "$home/config.json" \
        && restart_node_warp_services "$service" ${active_tunnels[@]+"${active_tunnels[@]}"} \
        && cmp -s "$backup" "$home/config.json"; then
        error '应用失败，已恢复并验证原配置。'
      else
        error "回滚未完成，请检查服务。备份：$backup"
      fi
    fi
    [[ -z "$stage" ]] || rm -rf -- "$stage"
  }
  trap cleanup_node_warp EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
  stage=$(mktemp -d "$home/.warp.XXXXXX") || return 1
  candidate="$stage/config.json"
  install -m 0600 "$home/config.json" "$stage/original.json" || return 1
  install -m 0600 /dev/null "$candidate" || return 1
  if ! write_node_warp_config "$engine" "$stage/original.json" "$tag" "$account" "$mode" > "$candidate" \
    || ! "$binary" "${check_args[@]}" "$candidate"; then
    error 'WARP 配置验证失败，原配置未修改。'
    return 1
  fi
  if ! cmp -s "$stage/original.json" "$home/config.json"; then
    error '配置校验期间有其他写入，请重新执行。'; return 1
  fi
  if cmp -s "$candidate" "$stage/original.json"; then
    info '该节点已使用所选出站。'
    return 0
  fi
  install -m 0600 "$candidate" "$stage/expected.json" || return 1
  backup=$(mktemp "$home/config.json.backup.XXXXXX") || return 1
  install -m 0600 "$stage/original.json" "$backup" || return 1
  swapped=1
  mv -f "$candidate" "$home/config.json" || return 1
  if ! restart_node_warp_services "$service" ${active_tunnels[@]+"${active_tunnels[@]}"} \
    || ! cmp -s "$stage/expected.json" "$home/config.json"; then
    error '重启或核对配置失败。'; return 1
  fi
  trap '' HUP INT TERM
  "$refresh" || { error '刷新链接失败。'; return 1; }
  committed=1
  info "当前出站：$(node_egress_label "$mode")"
  if [[ "$engine" == xray && -s "$CLOUDFLARED_HOST_FILE" ]] && systemctl is-active --quiet "$CLOUDFLARED_SERVICE"; then
    warn '临时 Tunnel 域名可能变化，请通过「查看所有节点」确认最新链接。'
  fi
)

require_no_pending_changes() {
  local home=$1
  [[ ! -e "$home/.pending-node" ]] || {
    error "${home##*/} 有待应用的节点配置；请先在「重启服务」中应用。"
    return 1
  }
}

restart_node_warp_services() {
  local service=$1 engine home
  shift
  case "$service" in
    "$XRAY_SERVICE") engine=xray; home=$XRAY_HOME ;;
    "$SING_BOX_SERVICE") engine=sing-box; home=$SING_BOX_HOME ;;
    *) return 1 ;;
  esac
  systemctl restart "$service" && wait_for_core_start "$engine" "$service" "$home/config.json" \
    && restore_active_tunnels "$@"
}

restore_active_tunnels() {
  local tunnel failed=0
  for tunnel in "$@"; do
    # Starting an already-active unit is a no-op, not a restart.
    systemctl start "$tunnel" && systemctl is-active --quiet "$tunnel" || failed=1
  done
  return "$failed"
}

validate_lock_file() {
  local file=$1
  [[ ! -e "$file" && ! -L "$file" ]] && return 0
  if [[ ! -L "$file" && -f "$file" ]] \
    && { [[ "$RAINBOW_HOME" != "$RAINBOW_STATE_HOME" ]] || root_owned_state_path "$file"; }; then
    return 0
  fi
  error "Rainbow 锁文件不安全：$file"
  return 1
}

# Config writers call this from a subshell so the lock spans validation, commit and rollback.
lock_core_config() {
  # Keep locks outside the tree uninstall removes, including before a first install.
  local home=$1 mode=${2:-exclusive} fd lock_file="${RAINBOW_HOME%/*}/.rainbow-${1##*/}.lock"
  local -a flags=(-n)
  [[ "$mode" != shared ]] || flags+=(-s)
  command -v flock >/dev/null || { error '读取或写入内核配置需要 flock。'; return 1; }
  validate_lock_file "$lock_file" || return 1
  if [[ "$home" == "$XRAY_HOME" ]]; then
    fd=9; exec 9>>"$lock_file" || return 1
  else
    fd=8; exec 8>>"$lock_file" || return 1
  fi
  flock "${flags[@]}" "$fd" || { error '该内核配置正在被其他操作修改，请稍后再试。'; return 1; }
}

ipv4_key() {
  local value=$1 octet key='' part
  local -a octets
  [[ "$value" =~ ^([0-9]{1,3}[.]){3}[0-9]{1,3}$ ]] || return 1
  IFS=. read -r -a octets <<< "$value"
  for part in "${octets[@]}"; do
    octet=$((10#$part)); ((octet <= 255)) || return 1
    key+="${key:+.}$octet"
  done
  printf '%s\n' "$key"
}

# Port reservations read and depend on both configs. Acquire both in a fixed order.
lock_both_cores() {
  lock_core_config "$XRAY_HOME" && lock_core_config "$SING_BOX_HOME"
}

# Use normalized keys, not textual IPv6 equality or a route lookup, for socket ownership.
bind_key() {
  local value=$1 left right part piece tail fill key='' i
  local -a head=(unused) end=(unused) words=() octets=()
  if [[ "$value" != *:* ]]; then
    value=$(ipv4_key "$value") || return 1
    printf '4:%s\n' "$value"; return
  fi
  if [[ "$value" == *.* ]]; then
    tail=$(ipv4_key "${value##*:}") || return 1
    IFS=. read -r -a octets <<< "$tail"
    printf -v tail '%x:%x' "$((octets[0]*256 + octets[1]))" "$((octets[2]*256 + octets[3]))"
    value="${value%:*}:$tail"
  fi
  [[ "$value" =~ ^[[:xdigit:]:]+$ ]] || return 1
  if [[ "$value" == *::* ]]; then
    left=${value%%::*}; right=${value#*::}
    [[ "$left" != :* && "$left" != *: && "$right" != :* && "$right" != *: && "$right" != *::* ]] || return 1
    IFS=: read -r -a head <<< "$left"
    IFS=: read -r -a end <<< "$right"
    fill=$((8 - ${#head[@]} - ${#end[@]})); ((fill >= 1)) || return 1
    words=(${head[@]+"${head[@]}"})
    for ((i=0; i<fill; i++)); do words+=(0); done
    words+=(${end[@]+"${end[@]}"})
  else
    [[ "$value" != :* && "$value" != *: ]] || return 1
    IFS=: read -r -a words <<< "$value"
  fi
  [[ ${#words[@]} == 8 ]] || return 1
  for part in "${words[@]}"; do
    [[ "$part" =~ ^[[:xdigit:]]{1,4}$ ]] || return 1
    printf -v piece '%04x' "$((16#$part))"
    key+="$piece"
  done
  case "$key" in
    00000000000000000000000000000000) printf '6:*\n' ;;
    00000000000000000000ffff*)
      printf '4:%d.%d.%d.%d\n' "$((16#${key:24:2}))" "$((16#${key:26:2}))" \
        "$((16#${key:28:2}))" "$((16#${key:30:2}))" ;;
    *) printf '6:%s\n' "$key" ;;
  esac
}

# A socket occurs once here, even when it accepts both families. Unknown v6only
# overlaps IPv4 for conflict checks but cannot prove IPv4 availability.
ingress_sockets() {
  local pid=$1 family output rows protocol port text owned socket_v6only key
  for family in 4 6; do
    output=$(ss "-$family" -H -lntupe) || return 1
    rows=$(awk -v pid="$pid" '
      NF == 0 { next }
      $1 !~ /^(tcp|udp)$/ || $5 !~ /:[0-9]+$/ { bad=1; next }
      {
        port=$5; sub(/^.*:/,"",port)
        bind=$5; sub(/:[0-9]+$/,"",bind); gsub(/^[[]|[]]$/,"",bind)
        v6only="?"; owned=0
        if (match($0, /[[:space:]]v6only:[01]([[:space:]]|$)/)) v6only=substr($0,RSTART+8,1)
        if (pid ~ /^[1-9][0-9]*$/ && match($0, /[[:space:]]users:\(/)) {
          users=substr($0,RSTART+RLENGTH)
          gsub(/"([^"\\]|\\.)*"/, "\"\"", users)
          owned=(index(users,"(\"\",pid=" pid ",fd=") != 0)
        }
        print $1,port,bind,owned,v6only
      }
      END { exit bad }
    ' <<< "$output") || return 1
    while read -r protocol port text owned socket_v6only; do
      [[ -n "$protocol" ]] || continue
      if [[ "$text" == '*' || "$text" == 0.0.0.0 ]]; then
        if [[ "$family" == 4 ]]; then key='4:*'; else key='6:*'; fi
      else
        key=$(bind_key "${text%%%*}") || return 1
        [[ "$key" != 4:0.0.0.0 ]] || key='4:*'
      fi
      if [[ "$key" == '6:*' ]]; then
        case "$socket_v6only" in 0) key='d:*' ;; \?) key='a:*' ;; esac
      fi
      printf '%s %s %s %s\n' "$protocol" "$port" "$key" "$owned"
    done <<< "$rows"
  done
}

service_ingress_listeners() {
  local pid
  pid=$(systemctl show -p MainPID --value "$1") || return 1
  [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
  ingress_sockets "$pid"
}

# shellcheck disable=SC2016
readonly MANAGED_INGRESS_JQ='
  def managed_ingress:
    if $engine == "xray" then
      .protocol == "vless" and ((.tag // "") | test("^rainbow-vless-(tcp|xhttp|xhttp-h3)$"))
    else
      (.type == "anytls" or .type == "tuic" or .type == "hysteria2") and .tag == ("rainbow-" + .type)
    end;
'

# Confirm Rainbow sockets only. Cloudflare inbounds listen on their origin port, not the share port.
wait_for_core_start() {
  local engine=$1 service=$2 config=$3 plan required actual owners attempt stable=0
  plan=$(ingress_plan "$engine" "$config") || return 1
  required=$(awk '$1 == "managed" || $6 ~ /^rainbow-vless-ws($|-)/' <<< "$plan") || return 1
  for attempt in {1..8}; do
    if systemctl is-active --quiet "$service" && {
      [[ -z "$required" ]] || {
        actual=$(service_ingress_listeners "$service") &&
        owners=$(socket_owners "$plan" "$actual") &&
        awk 'FILENAME == ARGV[1] { if ($5 == 1) seen[$7,$1,$2]=1; next }
             !seen[$5,$2,$3] { bad=1 } END { exit bad }' \
          <(printf '%s\n' "$owners") <(printf '%s\n' "$required")
      }
    }; then
      (( stable == 0 )) || return 0
      stable=1
    else
      stable=0
    fi
    [[ "$attempt" == 8 ]] || sleep 0.25
  done
  error "${service} 未稳定启动或缺少 Rainbow TCP/UDP 监听。"
  return 1
}

ingress_plan() {
  local rows kind transport port bind index tag key
  rows=$(jq -er --arg engine "$1" "$MANAGED_INGRESS_JQ"'
    def networks:
      if $engine == "xray" then
        if ((.streamSettings.network // "") | test("^(kcp|mkcp|quic)$"; "i")) or
          ((.streamSettings.network == "xhttp" or .streamSettings.network == "splithttp") and
            (.streamSettings.tlsSettings.alpn // []) == ["h3"]) then ["udp"]
        elif .protocol == "dokodemo-door" then ((.settings.network // "tcp") | split(","))
        elif .protocol == "socks" and .settings.udp == true then ["tcp","udp"]
        elif .protocol == "shadowsocks" then ((.settings.network // "tcp") | split(","))
        else ["tcp"] end
      elif (.type | IN("tuic","hysteria","hysteria2")) then ["udp"]
      elif (.type | IN("anytls","http","redirect","naive","trojan","vless","vmess","shadowtls")) then ["tcp"]
      elif (.network | IN("tcp","udp")) then [.network]
      else ["tcp","udp"] end;
    if type != "object" then error("invalid inbound config") else (.inbounds // []) end
    | [to_entries[] | .key as $index | .value
      | (.port // .listen_port) as $port
      | select($port != null and ((.listen // "") | startswith("/") or startswith("@") | not))
      | networks[] as $network
      | [(if managed_ingress then "managed" else "preserve" end), $network, $port,
         (if (.listen // "") == "" then "-" else .listen end), $index,
         (if ((.tag // "") | test("^rainbow-(vless-(tcp|xhttp|xhttp-h3|ws|ws-tunnel|ws-named-tunnel)|anytls|hysteria2|tuic)$"))
          then .tag else "-" end)] | @tsv] | join("\n")
  ' "$2") || return 1
  while IFS=$'\t' read -r kind transport port bind index tag; do
    [[ -n "$kind" ]] || continue
    [[ "$transport" =~ ^(tcp|udp)$ ]] || return 1
    [[ "$port" =~ ^[0-9]{1,5}(-[0-9]{1,5})?(,[0-9]{1,5}(-[0-9]{1,5})?)*$ ]] || port='*'
    if [[ "$bind" == '-' ]]; then
      if [[ "$1" == xray ]]; then key='g:*'; else key='u:*'; fi
    elif key=$(bind_key "$bind"); then
      case "$key" in
        4:0.0.0.0) key='g:*' ;;
        6:\*) if [[ "$kind" == managed ]]; then key='d:*'; fi ;;
      esac
    else
      key='u:*'
    fi
    printf '%s %s %s %s %s %s\n' "$kind" "$transport" "$port" "$key" "$index" "$tag"
  done <<< "$rows"
}

readonly INGRESS_MATCH_AWK='
  function covers_port(spec,port, parts,range,n,i) {
    if (spec == "*") return 1
    n=split(spec,parts,",")
    for (i=1;i<=n;i++) {
      if (split(parts[i],range,"-") == 1) { if (range[1]+0 == port) return 1 }
      else if (range[1]+0 <= port && range[2]+0 >= port) return 1
    }
    return 0
  }
  function overlaps(a,b, fa,fb) {
    fa=substr(a,1,1); fb=substr(b,1,1)
    if (fa ~ /[dau]/ || fb ~ /[dau]/) return 1
    if (fa == "g") fa="4"
    if (fb == "g") fb="4"
    return fa == fb && (a == b || a ~ /:\*$/ || b ~ /:\*$/)
  }
  function claims(bind,socket) {
    if (bind == "u:*") return 1
    if (bind == "g:*") return socket ~ /^(4|d|a):\*$/
    if (bind == "6:*") return socket ~ /^(6|d|a):\*$/
    return bind == socket
  }
'

socket_owners() {
  awk "$INGRESS_MATCH_AWK"'
    FILENAME == ARGV[1] {
      if (NF == 6) { ++n; kind[n]=$1; proto[n]=$2; port[n]=$3; bind[n]=$4; id[n]=$5; tag[n]=$6 }
      next
    }
    NF == 4 {
      matches=0; owner=0
      if ($4 == 1) for (i=1;i<=n;i++)
        if (proto[i] == $1 && covers_port(port[i],$2) && claims(bind[i],$3)) { matches++; owner=i }
      if (matches == 1) print $0,matches,kind[owner],id[owner],tag[owner]
      else print $0,matches,"- - -"
    }
  ' <(printf '%s\n' "$1") <(printf '%s\n' "$2")
}

verify_ingress_mode() {
  local service=$1 mode=$2 bind=$3 plan=$4 actual original expected key owners before
  key=$(bind_key "$bind") || return 1
  [[ "$mode" != dual ]] || key='d:*'
  expected=$(awk -v bind="$key" '$1 == "managed" { $4=bind } NF { print }' <<< "$plan") || return 1
  actual=$(service_ingress_listeners "$service" 2>/dev/null) || return 1
  original=${5-$actual}
  before=$(socket_owners "$plan" "$original") || return 1
  owners=$(socket_owners "$expected" "$actual") || return 1
  awk '
    FILENAME == ARGV[1] { if ($1 == "managed") { need[$5,$2,$3]=1; ports[$2,$3]=1 }; next }
    FILENAME == ARGV[2] { if ($6 == "preserve") previously[$1,$2,$3,$7]++; next }
    $4 == 1 && (($1,$2) in ports) {
      if ($6 == "managed" && (($7,$1,$2) in need)) seen[$7,$1,$2]++
      else if ($6 != "preserve" || --previously[$1,$2,$3,$7] < 0) bad=1
    }
    END { for (item in need) if (seen[item] != 1) bad=1; exit bad }
  ' <(printf '%s\n' "$expected") <(printf '%s\n' "$before") <(printf '%s\n' "$owners")
}

ingress_plan_has_bind() {
  local key
  key=$(bind_key "$3") || return 1
  [[ "$2" != dual ]] || key='d:*'
  awk -v bind="$key" '$1 == "managed" && $4 != bind { bad=1 } END { exit bad }' <<< "$1"
}

wait_for_ingress_mode() {
  local _attempt
  for _attempt in {1..8}; do
    if verify_ingress_mode "$@"; then return; fi
    sleep 0.25
  done
  return 1
}

apply_node_ip_mode() (
  local engine=$1 mode=$2 bind=$3 home=$4 service=$5 plan=$6 previous_state=$7
  local stage mode_backup='' tunnel current_state current_plan original swapped=0 committed=0
  local -a check_args=(check -c) active_tunnels=()
  lock_both_cores || return 1
  require_no_pending_changes "$home" || return 1
  current_state=$(read_ip_mode "$home") || return 1
  current_plan=$(ingress_plan "$engine" "$home/config.json") || return 1
  if [[ "$current_state" != "$previous_state" || "$current_plan" != "$plan" ]]; then
    error '入站配置在确认期间发生变化，请重新执行。'; return 1
  fi
  stage=$(mktemp -d "$home/.ip-mode.XXXXXX") || return 1
  # shellcheck disable=SC2329 # Invoked by the EXIT trap below.
  cleanup_ip_mode() {
    trap '' HUP INT TERM
    if (( swapped && ! committed )); then
      if install -m 0600 "$mode_backup" "$stage/rollback.json" \
        && mv -f "$stage/rollback.json" "$home/config.json" \
        && restart_node_warp_services "$service" ${active_tunnels[@]+"${active_tunnels[@]}"}; then
        error '切换未完成，已恢复原配置。'
      else
        error "回滚未完成，请检查服务。备份：$mode_backup"
      fi
    fi
    rm -rf -- "$stage"
  }
  trap cleanup_ip_mode EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM HUP
  printf '%s\t%s\n' "$mode" "$bind" > "$stage/ip-mode" || return 1
  chmod 0600 "$stage/ip-mode" || return 1
  if ! grep -q '^managed ' <<< "$plan"; then
    mv -f "$stage/ip-mode" "$home/ip-mode" || return 1
    info '已保存默认模式；暂无需要重启的直连节点。'
    return 0
  fi
  if [[ ! -x "$home/$engine" ]] || ! systemctl is-active --quiet "$service"; then
    error '请先启动对应的 Rainbow 服务，再切换已有节点的模式。'; return 1
  fi
  if [[ "$engine" == xray ]]; then
    check_args=(run -test -config)
    for tunnel in "$CLOUDFLARED_SERVICE" "$CLOUDFLARED_NAMED_SERVICE"; do
      if systemctl is-active --quiet "$tunnel"; then active_tunnels+=("$tunnel"); fi
    done
  fi
  original=$(service_ingress_listeners "$service") || return 1
  install -m 0600 "$home/config.json" "$stage/original.json" || return 1
  current_plan=$(ingress_plan "$engine" "$stage/original.json") || return 1
  [[ "$current_plan" == "$plan" ]] || { error '入站配置已变化，请重新执行。'; return 1; }
  install -m 0600 /dev/null "$stage/config.json" || return 1
  if ! jq --arg engine "$engine" --arg bind "$bind" "$MANAGED_INGRESS_JQ"'
    .inbounds |= map(if managed_ingress then .listen = $bind else . end)
  ' "$stage/original.json" > "$stage/config.json" \
    || ! "$home/$engine" "${check_args[@]}" "$stage/config.json"; then
    error '入站配置校验失败，未修改原配置。'; return 1
  fi
  cmp -s "$stage/original.json" "$home/config.json" || { error '配置校验期间有其他写入，请重新执行。'; return 1; }
  mode_backup=$(mktemp "$home/config.json.backup.XXXXXX") || return 1
  install -m 0600 "$stage/original.json" "$mode_backup" || return 1
  swapped=1
  mv -f "$stage/config.json" "$home/config.json" || return 1
  if ! restart_node_warp_services "$service" ${active_tunnels[@]+"${active_tunnels[@]}"}; then
    error '服务重启或 Tunnel 恢复失败。'; return 1
  fi
  if ! wait_for_ingress_mode "$service" "$mode" "$bind" "$plan" "$original"; then
    error '实际 TCP/UDP 监听不符合所选入站模式。'; return 1
  fi
  trap '' INT TERM HUP
  mv -f "$stage/ip-mode" "$home/ip-mode" || return 1
  committed=1
  info "入站模式已应用：$(ip_mode_label "$mode")；原配置备份：$mode_backup"
  if [[ "$engine" == xray && " ${active_tunnels[*]:-} " == *" $CLOUDFLARED_SERVICE "* ]]; then
    warn '临时 Tunnel 域名可能变化，请通过 rb list 查看。'
  fi
)

ip_mode_label() {
  case "$1" in
    dual) printf '双栈' ;;
    ipv4) printf '仅 IPv4' ;;
    ipv6) printf '仅 IPv6' ;;
    *) printf '未设置（保留现有配置）' ;;
  esac
}

run_ip_mode_command() {
  local engine=$1 home=$XRAY_HOME service=$XRAY_SERVICE
  shift
  [[ "$engine" == xray ]] || { home=$SING_BOX_HOME; service=$SING_BOX_SERVICE; }
  require_root
  require_commands jq systemctl
  [[ -f "$home/config.json" ]] || { error "请先安装 $engine。"; return 1; }
  local state current listen plan managed mode=${1:-} bind public_ipv4 requested='' yes=0
  state=$(read_ip_mode "$home") || return 1
  IFS=$'\t' read -r current listen <<< "$state"
  plan=$(ingress_plan "$engine" "$home/config.json") || return 1
  managed=$(awk '$1 == "managed" { print $2, $3 }' <<< "$plan")
  if [[ $# -eq 0 ]]; then
    printf '%s 入站模式：%s\n' "$engine" "$(ip_mode_label "$current")"
    if [[ "$current" != legacy ]]; then
      printf '绑定地址：%s\n' "$listen"
      if [[ -n "$managed" ]] && ! verify_ingress_mode "$service" "$current" "$listen" "$plan"; then
        warn '当前监听未符合所选模式，或服务未运行。'
      fi
    fi
    return 0
  fi
  case "$mode" in dual | ipv4 | ipv6) ;; *) error '模式仅支持 dual、ipv4、ipv6。'; return 2 ;; esac
  shift
  while (( $# )); do
    case "$1" in
      --bind) [[ $# -ge 2 && -n "$2" ]] || { error '--bind 缺少本机 IP。'; return 2; }
        requested=$2; shift 2 ;;
      --yes) yes=1; shift ;;
      *) error "未知 ip-mode 参数：$1"; return 2 ;;
    esac
  done
  bind=$(requested_ingress_bind "$mode" "$requested") || {
    error '未找到对应的本机地址；可用 --bind 指定 ip addr 显示的地址。'; return 1;
  }
  if [[ "$mode" == "$current" && "$bind" == "$listen" ]] \
    && ingress_plan_has_bind "$plan" "$mode" "$bind" \
    && { [[ -z "$managed" ]] || verify_ingress_mode "$service" "$mode" "$bind" "$plan"; }; then
    info "已使用所选入站模式：$(ip_mode_label "$mode")"
    return 0
  fi
  printf '%s：%s → %s，绑定 %s\n' "$engine" "$(ip_mode_label "$current")" "$(ip_mode_label "$mode")" "$bind"
  if [[ "$mode" == ipv6 ]]; then
    printf 'IPv6 分享地址：[%s]\n' "$bind"
  elif [[ "$mode" == ipv4 ]]; then
    if public_ipv4=$(detect_public_ipv4 "$bind"); then
      printf 'IPv4 分享地址：%s（原地址与绑定或公网地址一致时保留原链接）\n' "$public_ipv4"
    else
      warn '未检测到公网 IPv4；无法确认的旧 IPv4 或域名不会列为可用。'
    fi
  fi
  if [[ -n "$managed" ]]; then
    printf '受影响的直连入站（传输 / 端口）：\n%s\n' "$managed"
    if [[ "$yes" == 0 ]] && ! confirm_service_restart "$engine"; then info '已取消切换'; return 0; fi
  fi
  apply_node_ip_mode "$engine" "$mode" "$bind" "$home" "$service" "$plan" "$state"
}

manage_ip_mode() {
  local engine choice mode bind
  show_header '切换入站 IP 模式'
  printf '%s\n' '1) Xray' '2) sing-box' '0) 返回'
  read -r -p '请选择内核：' choice || return 0
  case "$choice" in 1) engine=xray ;; 2) engine=sing-box ;; 0) return 0 ;; *) error '无效内核。'; return 1 ;; esac
  run_ip_mode_command "$engine" || return 1
  printf '%s\n' '1) 双栈' '2) 仅 IPv4' '3) 仅 IPv6' '0) 返回'
  read -r -p '请选择模式：' choice || return 0
  case "$choice" in 1) mode=dual ;; 2) mode=ipv4 ;; 3) mode=ipv6 ;; 0) return 0 ;; *) error '无效模式。'; return 1 ;; esac
  if [[ "$mode" != dual ]]; then
    read -r -p '本机绑定地址（回车自动检测）：' bind || return 0
    if [[ -n "$bind" ]]; then run_ip_mode_command "$engine" "$mode" --bind "$bind"; return; fi
  fi
  run_ip_mode_command "$engine" "$mode"
}

manage_node_warp() {
  local engine home accounts tag type account state choice mode index=0
  local -a engines=() tags=() ids=() modes=()
  show_header '切换节点 WARP 出口'
  for engine in xray sing-box; do
    if [[ "$engine" == xray ]]; then home=$XRAY_HOME; else home=$SING_BOX_HOME; fi
    [[ -f "$home/config.json" ]] || continue
    accounts=$(node_warp_accounts "$engine" "$home/config.json") || return 1
    while IFS=$'\t' read -r tag type account state _; do
      [[ -n "$tag" ]] || continue
      engines[index]=$engine tags[index]=$tag ids[index]=$account modes[index]=$state
      index=$((index + 1))
      printf '%s) %s / %s（当前：%s）\n' "$index" "$engine" "$account" "$(node_egress_label "$state")"
    done <<< "$accounts"
  done
  ((index > 0)) || { info '没有可切换的节点，请先创建节点。'; return; }
  read -r -p '请选择节点编号（0 返回）：' choice || return 0
  [[ "$choice" == 0 ]] && return 0
  if [[ ! "$choice" =~ ^[1-9][0-9]?$ ]] || ((choice > index)); then
    error '无效的节点编号。'; return 1
  fi
  index=$((choice - 1))
  engine=${engines[index]}
  case "${modes[index]}" in
    direct) mode=warp ;;
    warp) mode=direct ;;
    *) error '无法确认当前出站，不修改自定义路由。'; return 1 ;;
  esac
  printf '将 %s 切换为%s。\n' "${ids[index]}" "$(node_egress_label "$mode")"
  if [[ "$engine" == xray ]] && systemctl is-active --quiet "$CLOUDFLARED_SERVICE"; then
    warn '重启 Xray 可能改变临时 Tunnel 域名，届时需要重新导入链接。'
  fi
  confirm_service_restart "$engine" || return 0
  apply_node_warp "$engine" "${tags[index]}" "${ids[index]}" "$mode"
}

node_egress_label() {
  case "$1" in
    warp) printf 'WARP' ;;
    direct) printf '直出' ;;
    *) printf '自定义／无法判定' ;;
  esac
}

resolve_existing_xray_tunnel_type() {
  [[ "$NODE_TYPE" == "ws-tunnel" && "$WARP_MODE" != "both" ]] || return 0
  jq -e 'any(.inbounds[]?; .tag == "rainbow-vless-ws-tunnel")' \
    "$XRAY_HOME/config.json" >/dev/null && return
  jq -e 'any(.inbounds[]?; .tag == "rainbow-vless-ws-named-tunnel")' \
    "$XRAY_HOME/config.json" >/dev/null && NODE_TYPE="ws-named-tunnel"
  return 0
}

# Read the saved block for exactly one credential, including its original link and address.
read_saved_client_block() {
  local file=$1 key=$2 credential=$3 block='' line matched=0 found=0
  [[ -s "$file" ]] || return 1
  while IFS= read -r line; do
    case "$line" in
      类型：*) block=''; matched=0 ;;
      "$key$credential") matched=1 ;;
    esac
    block+="$line"$'\n'
    if [[ "$line" == 分享链接：* && "$matched" == 1 ]]; then
      printf '%s' "$block"
      found=$((found + 1))
    fi
  done < "$file"
  [[ "$found" == 1 ]]
}

# Mode names describe routing, not the suffix on an account's name.
prepare_single_route_replacement() {
  local engine=$1 home=$2 type=$3 tag exists slots route credential uuid block
  local key=密码 selected='' other='' selected_credential='' selected_uuid='' other_credential='' other_uuid=''
  tag="rainbow-$type"
  if [[ "$engine" == xray ]]; then tag="rainbow-vless-$type"; key=UUID; fi
  exists=$(jq --arg tag "$tag" 'any(.inbounds[]?; .tag == $tag)' "$home/config.json") || return 2
  [[ "$exists" == true ]] || return 1
  if ! slots=$(jq -r --arg engine "$engine" --arg tag "$tag" "$NODE_WARP_JQ"'
      replacement_slots($tag)[] | [.route, .credential, (.uuid // "-")] | @tsv
    ' "$home/config.json"); then
    error '单一出站替换要求账号与实际出站一一对应；出站重复或自定义时不会修改配置。'
    return 2
  fi
  while IFS=$'\t' read -r route credential uuid; do
    if ! block=$(read_saved_client_block "$home/client-${type}.txt" "${key}：" "$credential") \
      || ! rewrite_saved_client_block "$engine" "$type" "$block" "$credential" "$uuid" "$credential" "$uuid" >/dev/null; then
      error '缺少唯一且匹配现有凭据的客户端链接，原配置未修改。'
      return 2
    fi
    if [[ "$route" == "$WARP_MODE" ]]; then
      selected=$block; selected_credential=$credential; selected_uuid=$uuid
    else
      other=$block; other_credential=$credential; other_uuid=$uuid
    fi
  done <<< "$slots"
  preserved_client_block=$other
  replacement_source_block=${selected:-$other}
  replacement_source_credential=${selected_credential:-${other_credential:-}}
  replacement_source_uuid=${selected_uuid:-${other_uuid:-}}
  replacement_new_slot=0
  [[ -n "$selected" ]] || replacement_new_slot=1
}

rewrite_saved_client_block() {
  local engine=$1 type=$2 block=$3 old=$4 old_uuid=$5 new=$6 new_uuid=$7 add_slot=${8:-0}
  local line prefix new_prefix uri label fragment links=0
  if [[ "$engine" == xray ]]; then
    prefix="vless://$old"; new_prefix="vless://$new"
  elif [[ "$type" == tuic ]]; then
    prefix="tuic://$old_uuid:$old"; new_prefix="tuic://$new_uuid:$new"
  else
    prefix="$type://$old"; new_prefix="$type://$new"
  fi
  while IFS= read -r line; do
    case "$line" in
      UUID：*) [[ "$old_uuid" != - && "$line" == "UUID：$old_uuid" ]] && line="UUID：$new_uuid" ;;
      "密码：$old") line="密码：$new" ;;
      类型：*)
        if [[ "$add_slot" == 1 ]]; then
          label=${line%-WARP}
          if [[ "$WARP_MODE" == warp ]]; then label+=-WARP; fi
          line=$label
        fi ;;
      分享链接：*)
        uri=${line#分享链接：}
        [[ "$uri" == "$prefix@"* ]] || return 1
        uri="$new_prefix${uri#"$prefix"}"
        if [[ "$add_slot" == 1 && "$uri" == *'#'* ]]; then
          fragment=${uri#*#}; fragment=${fragment%-WARP}
          if [[ "$WARP_MODE" == warp ]]; then fragment+=-WARP; fi
          uri="${uri%%#*}#$fragment"
        fi
        line="分享链接：$uri"; links=$((links + 1)) ;;
    esac
    printf '%s\n' "$line"
  done <<< "$block"
  [[ "$links" == 1 ]]
}

write_single_route_client_info() {
  local engine=$1 type=$2 file=$3 new=$4 uuid=$5
  install -m 0600 /dev/null "$file" || return 1
  rewrite_saved_client_block "$engine" "$type" "$replacement_source_block" \
    "$replacement_source_credential" "$replacement_source_uuid" "$new" "$uuid" \
    "$replacement_new_slot" >> "$file" || return 1
  if [[ -n "$preserved_client_block" ]]; then
    printf '\n%s\n' "$preserved_client_block" >> "$file" || return 1
  fi
}

generate_xray_credentials() {
  local encryption_output key_output

  NODE_UUID=$("$XRAY_HOME/xray" uuid) || return 1
  NODE_WARP_UUID=""
  if [[ "$WARP_MODE" == "both" ]]; then
    NODE_WARP_UUID=$("$XRAY_HOME/xray" uuid) || return 1
  fi
  if [[ "${PRESERVE_XRAY_COUNTERPART:-0}" == "1" ]]; then
    [[ "$NODE_UUID" =~ ^[0-9a-fA-F-]{36}$ ]]
    return
  fi
  if [[ "$NODE_TYPE" == ws* || "$NODE_TYPE" == "xhttp-h3" ]]; then
    NODE_PRIVATE_KEY=""
    NODE_PUBLIC_KEY=""
    NODE_SHORT_ID=""
    if [[ "$NODE_TYPE" == ws* && "${VLESS_ENCRYPTION_ENABLED:-0}" == "1" ]]; then
      encryption_output=$("$XRAY_HOME/xray" vlessenc) || return 1
      NODE_DECRYPTION=$(awk -F '"' '/"decryption"/ { value=$4 } END { print value }' \
        <<<"$encryption_output")
      NODE_ENCRYPTION=$(awk -F '"' '/"encryption"/ { value=$4 } END { print value }' \
        <<<"$encryption_output")
      [[ "$NODE_DECRYPTION" == mlkem768x25519plus.* \
        && "$NODE_ENCRYPTION" == mlkem768x25519plus.* ]] || return 1
    fi
    [[ "$NODE_UUID" =~ ^[0-9a-fA-F-]{36}$ \
      && ( -z "$NODE_WARP_UUID" || "$NODE_WARP_UUID" =~ ^[0-9a-fA-F-]{36}$ ) ]]
    return
  fi
  key_output=$("$XRAY_HOME/xray" x25519) || return 1
  NODE_PRIVATE_KEY=$(awk -F ': *' 'tolower($1) ~ /^private[[:space:]]*key$/ {print $2; exit}' \
    <<<"$key_output")
  NODE_PUBLIC_KEY=$(awk -F ': *' \
    'tolower($1) ~ /^(password|public[[:space:]]*key)/ {print $2; exit}' <<<"$key_output")
  NODE_SHORT_ID=$(random_hex 8) || return 1

  [[ "$NODE_UUID" =~ ^[0-9a-fA-F-]{36}$ && -n "$NODE_PRIVATE_KEY" \
    && -n "$NODE_PUBLIC_KEY" ]] || return 1
  [[ -z "$NODE_WARP_UUID" || "$NODE_WARP_UUID" =~ ^[0-9a-fA-F-]{36}$ ]] || return 1
}

# shellcheck disable=SC2016
write_xray_node_config() (
  umask 077
  local current_config=$1 config_file=$2 flow listen network security tag warp_email

  case "$NODE_TYPE" in
    xhttp) network="xhttp"; security="reality"; flow="" ;;
    xhttp-h3) network="xhttp"; security="tls"; flow="" ;;
    tcp) network="tcp"; security="reality"; flow="xtls-rprx-vision" ;;
    ws) network="ws"; security="tls"; flow="" ;;
    ws-tunnel | ws-named-tunnel) network="ws"; security="none"; flow="" ;;
  esac
  case "$NODE_TYPE" in
    ws) listen="0.0.0.0" ;;
    ws-tunnel | ws-named-tunnel) listen="127.0.0.1" ;;
    *) listen=$(managed_ingress_listen "$XRAY_HOME") || return 1 ;;
  esac
  tag="rainbow-vless-${NODE_TYPE}"
  warp_email="rainbow-${NODE_TYPE}-warp"

  jq_warp --arg engine xray \
    --argjson port "${NODE_PORT:-0}" \
    --rawfile uuid <(printf '%s' "$NODE_UUID") \
    --rawfile warp_uuid <(printf '%s' "${NODE_WARP_UUID:-}") \
    --arg warp_mode "$WARP_MODE" \
    --arg preserve_other "${PRESERVE_XRAY_COUNTERPART:-0}" \
    --rawfile decryption <(printf '%s' "${NODE_DECRYPTION:-none}") \
    --arg flow "$flow" \
    --arg listen "$listen" \
    --argjson manage_listen "$([[ -f "$XRAY_HOME/ip-mode" && "$NODE_TYPE" != ws* ]] && printf true || printf false)" \
    --arg network "$network" \
    --arg security "$security" \
    --arg tag "$tag" \
    --arg warp_email "$warp_email" \
    --arg path "${NODE_PATH:-}" \
    --arg target "${NODE_SERVER_NAME:-}:443" \
    --arg server_name "${NODE_SERVER_NAME:-}" \
    --rawfile private_key <(printf '%s' "${NODE_PRIVATE_KEY:-}") \
    --rawfile short_id <(printf '%s' "${NODE_SHORT_ID:-}") \
    --arg certificate_file "$ACME_TLS_CERT" \
    --arg key_file "$ACME_TLS_KEY" \
    "$WARP_CSV_JQ $NODE_WARP_JQ"'
      def same_node_type: .tag == $tag;
      def direct_client: {id: $uuid, flow: $flow, email: direct_account($tag)};
      def warp_client($id): {id: $id, flow: $flow, email: $warp_email};
      def selected_client($name): {id: $uuid, flow: $flow, email: $name};
      def node_clients:
        if $warp_mode == "both" then [direct_client, warp_client($warp_uuid)]
        elif $warp_mode == "direct" then [direct_client] else [warp_client($uuid)] end;

      replacement_name($tag; $warp_mode; $preserve_other == "1") as $selected
      | if $preserve_other == "1" then replace_account($tag; $warp_mode; selected_client($selected))
          | if $manage_listen then .inbounds |= map(if .tag == $tag then .listen = $listen else . end) else . end
      else .inbounds = (
        ((.inbounds // []) | map(select(same_node_type | not))) + [{
          tag: $tag,
          listen: $listen,
          port: $port,
          protocol: "vless",
          settings: {
            clients: node_clients,
            decryption: $decryption
          },
          streamSettings: (
            {network: $network, security: $security}
            + if $network == "ws" then
                {wsSettings: ({path: $path}
                  + if $security == "tls" then {host: $server_name} else {} end)}
              else {} end
            + if $security == "tls" then {
                tlsSettings: ({
                  certificates: [{
                    certificateFile: $certificate_file,
                    keyFile: $key_file
                  }]
                } + if $network == "xhttp" then {alpn: ["h3"]} else {} end)
              } elif $security == "reality" then {
                realitySettings: {
                  show: false,
                  target: $target,
                  xver: 0,
                  serverNames: [$server_name],
                  privateKey: $private_key,
                  shortIds: [$short_id]
                }
              } else {} end
            + if $network == "xhttp" then {xhttpSettings: {path: $path}} else {} end
          ),
          sniffing: {
            enabled: true,
            destOverride: ["http", "tls", "quic"]
          }
        }]) end
      | replacement_rules($tag; $warp_mode; $preserve_other == "1"; $selected)
      | if $warp_mode == "direct" then without_unused_warp else with_warp('"$XRAY_WARP_OUTBOUND"') end
      | if $preserve_other == "1" then replacement_slots($tag) as $slots
          | if any($slots[]; .route == $warp_mode) then . else error("Cannot confirm the replacement route") end
        elif $warp_mode != "direct" and egress($tag; $selected) != "warp" then
          error("Cannot confirm the WARP account route")
        else . end
    ' "$current_config" > "$config_file"
)

# Keep the query, authority, credentials and fragment byte-for-byte apart from legacy bypass flags.
# shellcheck disable=SC2016
readonly SELF_SIGNED_CLIENT_LINK_AWK='
  function normalize_self_signed_client_link(uri, hash, fragment, pos, base, n, fields, pair, i, query, key) {
    self_signed_link = 0
    if (uri !~ /^(tuic|anytls):\/\//) return uri
    hash = index(uri, "#")
    if (hash) { fragment = substr(uri, hash); base = substr(uri, 1, hash - 1) }
    else base = uri
    pos = index(base, "?")
    if (!pos) return uri
    n = split(substr(base, pos + 1), fields, "&")
    for (i = 1; i <= n; i++) {
      split(fields[i], pair, "=")
      if (tolower(pair[1]) == "sni" && tolower(pair[2]) == self_sni) self_signed_link = 1
    }
    if (!self_signed_link) return uri
    query = ""
    for (i = 1; i <= n; i++) {
      split(fields[i], pair, "=")
      key = tolower(pair[1])
      if (key ~ /^(insecure|allow_insecure|allowinsecure|skip[_-]cert[_-]verify)$/) continue
      query = query (query == "" ? "?" : "&") fields[i]
    }
    return substr(base, 1, pos - 1) query fragment
  }
'

self_signed_client_trust() {
  printf 'TLS 信任：请从服务器安全复制 %s（仅证书，请勿复制私钥），在客户端信任此证书，SNI 设为 %s，保持证书验证开启。' \
    "$SELF_SIGNED_TLS_CERT" "$SELF_SIGNED_TLS_SERVER_NAME"
  if ! self_signed_certificate_has_san "$SELF_SIGNED_TLS_CERT"; then
    printf '%s' ' 当前证书缺少匹配的 DNS SAN 或无法读取；不支持仅 CN 的客户端无法连接。请安排手动迁移到含 DNS:rainbow.local 的证书，重新分发信任证书，并在切换时更新所有使用此证书的 HY2 pin；Rainbow 不自动更换旧证书。'
  fi
  printf '\n'
}

render_node_clients() {
  local engine=$1 file=$2 type=$3 accounts key=UUID trust=''
  [[ "$engine" == xray ]] || key=密码
  accounts=$(node_warp_accounts "$engine" "${file%/*}/config.json") || return 1
  if [[ "$engine" == sing-box && ( "$type" == tuic || "$type" == anytls ) ]]; then
    trust=$(self_signed_client_trust)
  fi
  awk -v type="$type" -v key="${key}：" -v self_sni="$SELF_SIGNED_TLS_SERVER_NAME" \
    -v trust="$trust" "$SELF_SIGNED_CLIENT_LINK_AWK"'
    FILENAME == ARGV[1] {
      split($0, fields, "\t")
      if (fields[2] == type) status[fields[5]] = fields[4]
      next
    }
    index($0, key) == 1 { credential = substr($0, length(key) + 1) }
    /^出站：/ { next }
    /^分享链接：/ {
      state = status[credential]
      print "出站：" (state == "warp" ? "WARP" : (state == "direct" ? "直出" : "自定义／无法判定"))
      credential = ""
      $0 = "分享链接：" normalize_self_signed_client_link(substr($0, length("分享链接：") + 1))
      if (self_signed_link) print trust
    }
    /^TLS 信任：/ { next }
    { print }
  ' <(printf '%s\n' "$accounts") "$file"
}

write_xray_client_block() {
  local client_file=$1 uuid=$2 label=$3 encoded_encryption
  local encoded_label encoded_path uri host=$NODE_ADDRESS

  [[ "$host" != *:* ]] || host="[$host]"
  encoded_label=$(jq -rn --arg value "$label" '$value | @uri') || return 1
  encoded_encryption=$(printf '%s' "${NODE_ENCRYPTION:-none}" | jq -sRr '@uri') || return 1

  case "$NODE_TYPE" in
    xhttp-h3)
      encoded_path=$(jq -rn --arg value "$NODE_PATH" '$value | @uri') || return 1
      uri="vless://${uuid}@${host}:${NODE_PORT}?encryption=none&security=tls&sni=${NODE_SERVER_NAME}&alpn=h3&type=xhttp&path=${encoded_path}&mode=auto#${encoded_label}"
      ;;
    xhttp)
      encoded_path=$(jq -rn --arg value "$NODE_PATH" '$value | @uri') || return 1
      uri="vless://${uuid}@${host}:${NODE_PORT}?encryption=none&security=reality&sni=${NODE_SERVER_NAME}&fp=chrome&pbk=${NODE_PUBLIC_KEY}&sid=${NODE_SHORT_ID}&type=xhttp&path=${encoded_path}&mode=auto#${encoded_label}"
      ;;
    tcp)
      uri="vless://${uuid}@${host}:${NODE_PORT}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${NODE_SERVER_NAME}&fp=chrome&pbk=${NODE_PUBLIC_KEY}&sid=${NODE_SHORT_ID}&type=tcp&headerType=none#${encoded_label}"
      ;;
    ws)
      encoded_path=$(jq -rn --arg value "$NODE_PATH" '$value | @uri') || return 1
      uri="vless://${uuid}@${NODE_ADDRESS}:${NODE_PORT}?encryption=${encoded_encryption}&security=tls&sni=${NODE_SERVER_NAME}&fp=chrome&type=ws&host=${NODE_SERVER_NAME}&path=${encoded_path}#${encoded_label}"
      ;;
    ws-tunnel | ws-named-tunnel)
      encoded_path=$(jq -rn --arg value "$NODE_PATH" '$value | @uri') || return 1
      uri="vless://${uuid}@${NODE_ADDRESS}:${NODE_PORT}?encryption=${encoded_encryption}&security=tls&sni=${NODE_SERVER_NAME}&fp=chrome&type=ws&host=${NODE_SERVER_NAME}&path=${encoded_path}#${encoded_label}"
      ;;
    *) return 1 ;;
  esac

  printf '%s\n' \
    "类型：$label" \
    "地址：$NODE_ADDRESS" \
    "端口：$NODE_PORT" >> "$client_file" || return 1
  if [[ "$NODE_TYPE" == ws* ]]; then
    printf '%s\n' \
      "服务域名：$NODE_SERVER_NAME" \
      "WebSocket 路径：$NODE_PATH" \
      "VLESS ENC：$([[ "${NODE_ENCRYPTION:-none}" == "none" ]] \
        && printf '未启用' || printf '已启用')" \
      "UUID：$uuid" >> "$client_file" || return 1
  elif [[ "$NODE_TYPE" == "xhttp-h3" ]]; then
    printf '%s\n' \
      "服务域名：$NODE_SERVER_NAME" \
      "XHTTP 路径：$NODE_PATH" \
      'ALPN：h3' \
      "UUID：$uuid" >> "$client_file" || return 1
  else
    printf '%s\n' \
      "伪装域名：$NODE_SERVER_NAME" \
      "XHTTP 路径：${NODE_PATH:--}" \
      "UUID：$uuid" \
      "Public Key：$NODE_PUBLIC_KEY" \
      "Short ID：$NODE_SHORT_ID" >> "$client_file" || return 1
  fi
  printf '分享链接：%s\n' "$uri" >> "$client_file" || return 1
}

save_xray_client_info() {
  local client_file=$1 label prefix

  prefix=$(get_node_prefix) || return 1
  case "$NODE_TYPE" in
    xhttp) label="${prefix}-XHTTP" ;;
    xhttp-h3) label="${prefix}-H3" ;;
    tcp) label="${prefix}-TCP" ;;
    ws) label="${prefix}-CDN" ;;
    ws-tunnel | ws-named-tunnel) label="${prefix}-TUNNEL" ;;
  esac

  install -m 0600 /dev/null "$client_file" || return 1
  case "$WARP_MODE" in
    direct)
      write_xray_client_block "$client_file" "$NODE_UUID" "$label" || return 1
      ;;
    both)
      write_xray_client_block "$client_file" "$NODE_UUID" "$label" || return 1
      printf '\n' >> "$client_file" || return 1
      write_xray_client_block "$client_file" "$NODE_WARP_UUID" "${label}-WARP" || return 1
      ;;
    warp)
      write_xray_client_block "$client_file" "$NODE_UUID" "${label}-WARP" || return 1
      ;;
    *) return 1 ;;
  esac
}

build_client_snapshot() {
  local engine=$1 home=$2 snapshot=$3 client_file type
  local -a types
  case "$engine" in
    xray) types=(xhttp xhttp-h3 tcp ws ws-tunnel ws-named-tunnel) ;;
    sing-box) types=(tuic anytls hysteria2) ;;
    *) return 1 ;;
  esac
  for type in "${types[@]}"; do
    client_file="$home/client-${type}.txt"
    [[ -f "$client_file" ]] || continue
    [[ ! -s "$snapshot" ]] || printf '\n' >> "$snapshot" || return 1
    render_node_clients "$engine" "$client_file" "$type" >> "$snapshot" || return 1
  done
}

publish_client_snapshot() (
  local engine=$1 home=$2 snapshot all_clients="$2/client.txt"
  local lock_file="${RAINBOW_HOME%/*}/.rainbow-$1-client.lock"
  [[ -d "$home" ]] || return 0
  # Quick Tunnel's systemd callback can run while its parent holds the core config lock.
  validate_lock_file "$lock_file" || return 1
  exec 7>>"$lock_file" || return 1
  flock 7 || return 1
  [[ -d "$home" ]] || return 0
  snapshot=$(mktemp "$home/.client.XXXXXX") || return 1
  trap 'rm -f -- "$snapshot"' EXIT
  trap 'exit 1' HUP INT TERM
  build_client_snapshot "$engine" "$home" "$snapshot" || return 1
  [[ ! -d "$all_clients" ]] || return 1
  mv -f -- "$snapshot" "$all_clients"
)

refresh_xray_client_info() {
  publish_client_snapshot xray "$XRAY_HOME"
}

refresh_quick_tunnel_client() (
  local stage
  stage=$(mktemp -d "$XRAY_HOME/.quick-client.XXXXXX") || return 1
  trap 'rm -rf -- "$stage"' EXIT
  publish_quick_tunnel_client "$stage"
)

publish_quick_tunnel_client() {
  local client_file="$XRAY_HOME/client-ws-tunnel.txt" email hostname=""
  local first=1 label preferred_address="" prefix uuid rows stage=$1
  local NODE_TYPE NODE_ENCRYPTION NODE_ADDRESS NODE_PORT NODE_SERVER_NAME NODE_PATH

  for _ in {1..30}; do
    if [[ -s "$CLOUDFLARED_LOG" ]]; then
      hostname=$(grep -Eo '[a-z0-9-]+\.trycloudflare\.com' "$CLOUDFLARED_LOG" \
        | tail -n 1 || true)
    fi
    [[ -z "$hostname" ]] || break
    sleep 1
  done
  [[ "$hostname" =~ ^[a-z0-9-]+\.trycloudflare\.com$ ]] || {
    printf '未获取到 Cloudflare 临时隧道域名。\n' >&2
    return 1
  }
  [[ ! -s "$CLOUDFLARED_ADDRESS_FILE" ]] \
    || IFS= read -r preferred_address < "$CLOUDFLARED_ADDRESS_FILE" || return 1
  NODE_TYPE="ws-tunnel"
  NODE_ENCRYPTION="none"
  [[ ! -s "$XRAY_HOME/client-${NODE_TYPE}.enc" ]] \
    || IFS= read -r NODE_ENCRYPTION < "$XRAY_HOME/client-${NODE_TYPE}.enc" || return 1
  NODE_ADDRESS=${preferred_address:-$hostname}
  NODE_PORT=443
  NODE_SERVER_NAME=$hostname
  NODE_PATH=$(jq -er '
    .inbounds[] | select(.tag == "rainbow-vless-ws-tunnel")
    | .streamSettings.wsSettings.path
  ' "$XRAY_HOME/config.json") || return 1
  prefix=$(get_node_prefix) || return 1
  label="${prefix}-TUNNEL"
  rows=$(jq -er '
    .inbounds[] | select(.tag == "rainbow-vless-ws-tunnel")
    | .settings.clients[] | [.id, (.email // "")] | @tsv
  ' "$XRAY_HOME/config.json") || return 1
  install -m 0600 /dev/null "$stage/client.txt" || return 1

  while IFS=$'\t' read -r uuid email; do
    [[ -n "$uuid" ]] || continue
    [[ "$first" == "1" ]] || printf '\n' >> "$stage/client.txt" || return 1
    if [[ "$email" == "rainbow-${NODE_TYPE}-warp" ]]; then
      write_xray_client_block "$stage/client.txt" "$uuid" "${label}-WARP" || return 1
    else
      write_xray_client_block "$stage/client.txt" "$uuid" "$label" || return 1
    fi
    first=0
  done <<< "$rows"
  [[ "$first" == 0 ]] || return 1
  mv -f -- "$stage/client.txt" "$client_file" || return 1
  refresh_xray_client_info || return 1
  install -m 0600 /dev/null "$CLOUDFLARED_HOST_FILE" || return 1
  printf '%s\n' "$hostname" > "$CLOUDFLARED_HOST_FILE" || return 1
  info "Cloudflare 临时隧道域名：$hostname"
}

write_quick_tunnel_unit() {
  local unit=$1 port=$2 rm_bin truncate_bin
  rm_bin=$(command -v rm) || return 1
  truncate_bin=$(command -v truncate) || return 1
  cat > "$unit" <<EOF_UNIT
[Unit]
Description=Rainbow Cloudflare Quick Tunnel
After=network-online.target ${XRAY_SERVICE}.service
Wants=network-online.target
Requires=${XRAY_SERVICE}.service

[Service]
ExecStartPre=$truncate_bin -s 0 $CLOUDFLARED_LOG
ExecStartPre=$rm_bin -f $CLOUDFLARED_HOST_FILE
ExecStart=$CLOUDFLARED_BIN tunnel --config /dev/null --no-autoupdate --url http://127.0.0.1:$port
ExecStartPost=$RAINBOW_BIN quick-tunnel-refresh
Restart=always
RestartSec=5s
TimeoutStartSec=45s
StandardOutput=append:$CLOUDFLARED_LOG
StandardError=append:$CLOUDFLARED_LOG

[Install]
WantedBy=multi-user.target
EOF_UNIT
}

write_named_tunnel_unit() {
  cat > "$1" <<EOF_UNIT
[Unit]
Description=Rainbow Cloudflare Named Tunnel
After=network-online.target ${XRAY_SERVICE}.service
Wants=network-online.target
Requires=${XRAY_SERVICE}.service

[Service]
ExecStart=$CLOUDFLARED_BIN tunnel --no-autoupdate run --token-file $CLOUDFLARED_NAMED_TOKEN_FILE
Restart=always
RestartSec=5s

[Install]
WantedBy=multi-user.target
EOF_UNIT
}

setup_quick_tunnel_service() (
  local stage service=$CLOUDFLARED_SERVICE unit="$RAINBOW_SYSTEMD_DIR/$CLOUDFLARED_SERVICE.service"
  local enabled attempted=0 enable_attempted=0 committed=0 active=0
  local -a originals=("$unit" "$CLOUDFLARED_ADDRESS_FILE" "$CLOUDFLARED_HOST_FILE"
    "$XRAY_HOME/client-ws-tunnel.txt" "$XRAY_HOME/client.txt")
  [[ -x "$CLOUDFLARED_BIN" ]] || install_cloudflared || return 1
  enabled=$(systemctl is-enabled "$service" 2>/dev/null) || :
  case "$enabled" in
    enabled|disabled) ;;
    not-found|'') [[ ! -e "$unit" && ! -L "$unit" ]] || return 1 ;;
    *) return 1 ;;
  esac
  if systemctl is-active --quiet "$service"; then active=1; fi
  stage=$(mktemp -d "$XRAY_HOME/.quick-unit.XXXXXX") || return 1
  trap 'rm -rf -- "$stage"' EXIT
  snapshot_node_files "$stage" "${originals[@]}" || return 1
  write_quick_tunnel_unit "$stage/tunnel.service" "$NODE_PORT" || return 1
  printf '%s\n' "$NODE_ADDRESS" > "$stage/address" || return 1
  # shellcheck disable=SC2329 # Invoked by the EXIT trap.
  finish_quick_unit_update() {
    local failed=0
    if (( ! committed )); then
      if (( attempted )); then systemctl stop "$service" || failed=1; fi
      if (( enable_attempted )); then systemctl disable "$service" || failed=1; fi
      restore_node_files "$stage" "${originals[@]}" || failed=1
      systemctl daemon-reload || failed=1
      if (( attempted && active )); then restore_active_tunnels "$service" || failed=1; fi
      if (( failed )); then
        error "临时隧道回滚未完成，恢复文件：$stage"
        return
      fi
    fi
    rm -rf -- "$stage"
  }
  trap finish_quick_unit_update EXIT
  trap '' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
  install -m 0644 "$stage/tunnel.service" "$unit" || return 1
  install -m 0600 "$stage/address" "$CLOUDFLARED_ADDRESS_FILE" || return 1
  systemctl daemon-reload || return 1
  attempted=1
  start_updated_tunnel "$service" || return 1
  if [[ "$enabled" != enabled ]]; then
    enable_attempted=1
    systemctl enable "$service" || return 1
  fi
  committed=1
)

start_updated_tunnel() {
  local service=$1
  systemctl restart "$service" || return 1
  if [[ "$service" == "$CLOUDFLARED_SERVICE" ]]; then
    [[ -s "$CLOUDFLARED_HOST_FILE" && -s "$XRAY_HOME/client-ws-tunnel.txt" ]] || return 1
  else
    sleep 2
  fi
  systemctl is-active --quiet "$service"
}

snapshot_node_files() {
  local directory=$1 file index=0
  shift
  for file in "$@"; do
    if [[ -e "$file" || -L "$file" ]]; then
      cp -pP -- "$file" "$directory/$index" || return 1
    fi
    index=$((index + 1))
  done
}

restore_node_files() {
  local directory=$1 file index=0 failed=0
  shift
  for file in "$@"; do
    rm -f -- "$file" || failed=1
    if [[ -e "$directory/$index" || -L "$directory/$index" ]]; then
      cp -pP -- "$directory/$index" "$file" || failed=1
    fi
    index=$((index + 1))
  done
  return "$failed"
}

validate_core_candidate() {
  local engine=$1 home=$2 config=$3
  if [[ "$engine" == xray ]]; then
    "$home/xray" run -test -config "$config"
  else
    "$home/sing-box" check -c "$config"
  fi
}

# Apply under the caller's core lock. The pending directory is never read by systemd.
apply_node_candidate() (
  local engine=$1 home=$2 service=$3 candidate=$4 type tunnel='' unit='' enabled_before=''
  local rollback core_active=0 core_attempted=0 unit_attempted=0 tunnel_attempted=0
  local enable_attempted=0 committed=0
  local other old_active=0 tag="rainbow-" endpoint port bind
  local -a originals active_tunnels other_tunnels
  originals=("$home/config.json" "$home/client.txt")
  active_tunnels=(); other_tunnels=()
  IFS= read -r type < "$candidate/type" || return 1
  case "$engine:$type" in
    xray:tcp|xray:xhttp|xray:xhttp-h3|xray:ws|xray:ws-tunnel|xray:ws-named-tunnel|\
    sing-box:tuic|sing-box:anytls|sing-box:hysteria2) ;;
    *) return 1 ;;
  esac
  if [[ "$candidate" == "$home/.pending-node" ]]; then
    if ! cmp -s "$candidate/base.json" "$home/config.json"; then
      error '暂存后原配置已发生变化。请丢弃暂存并重新搭建。'; return 1
    fi
  fi
  [[ "$engine" != xray ]] || tag+="vless-"
  tag+="$type"
  if [[ "$candidate" == "$home/.pending-node" ]]; then
    validate_pending_acme_hostname "$engine" "$candidate" "$tag" || {
      error '暂存节点的 SNI 与当前 ACME 证书不匹配，或证书无效。请检查证书或重新搭建。'; return 1
    }
  fi
  endpoint=$(jq -er --arg tag "$tag" '[.inbounds[]? | select(.tag == $tag)]
    | select(length == 1) | .[0] | [(.port // .listen_port), (.listen // "0.0.0.0")] | @tsv' "$candidate/config.json") || return 1
  IFS=$'\t' read -r port bind <<< "$endpoint"
  node_port_available "$home" "$tag" "$port" "$(node_transport "$type")" "$bind" || {
    error '端口与已保存配置、暂存配置或实际监听冲突；未应用。'; return 1
  }
  originals+=("$home/client-$type.txt")
  if [[ "$engine" == xray ]]; then
    if [[ "$type" == ws* ]]; then originals+=("$home/client-$type.enc"); fi
    if [[ "$type" != ws-tunnel ]]; then originals+=("$home/client-ws-tunnel.txt"); fi
    originals+=("$CLOUDFLARED_HOST_FILE")
    if [[ -f "$candidate/tunnel.service" ]]; then
      case "$type" in
        ws-tunnel)
          tunnel=$CLOUDFLARED_SERVICE
          originals+=("$CLOUDFLARED_ADDRESS_FILE") ;;
        ws-named-tunnel)
          tunnel=$CLOUDFLARED_NAMED_SERVICE
          originals+=("$CLOUDFLARED_NAMED_TOKEN_FILE" "$CLOUDFLARED_NAMED_HOST_FILE") ;;
        *) return 1 ;;
      esac
      unit="$RAINBOW_SYSTEMD_DIR/$tunnel.service"
      originals+=("$unit")
      enabled_before=$(systemctl is-enabled "$tunnel" 2>/dev/null) || :
      case "$enabled_before" in
        enabled|disabled) ;;
        not-found|'') [[ ! -e "$unit" && ! -L "$unit" ]] || return 1 ;;
        *) error "无法安全替换 $tunnel（${enabled_before}）。"; return 1 ;;
      esac
      [[ -x "$CLOUDFLARED_BIN" ]] || install_cloudflared || return 1
    fi
    for other in "$CLOUDFLARED_SERVICE" "$CLOUDFLARED_NAMED_SERVICE"; do
      if systemctl is-active --quiet "$other"; then
        active_tunnels+=("$other")
        if [[ "$other" == "$tunnel" ]]; then old_active=1; else other_tunnels+=("$other"); fi
      fi
    done
  fi
  if systemctl is-active --quiet "$service"; then core_active=1; fi
  validate_core_candidate "$engine" "$home" "$candidate/config.json" || {
    error '节点配置验证失败，未修改现有配置。'; return 1;
  }
  rollback=$(mktemp -d "$home/.node-rollback.XXXXXX") || return 1
  if ! snapshot_node_files "$rollback" "${originals[@]}"; then
    rm -rf -- "$rollback"
    return 1
  fi
  # shellcheck disable=SC2329 # Invoked by the EXIT trap.
  finish_node_apply() {
    local failed=0
    trap '' HUP INT TERM
    if (( ! committed )); then
      if (( tunnel_attempted )); then systemctl stop "$tunnel" || failed=1; fi
      if (( enable_attempted )); then
        systemctl disable "$tunnel" || failed=1
      fi
      if ! restore_node_files "$rollback" "${originals[@]}"; then
        failed=1
      else
        if (( unit_attempted )); then
          systemctl daemon-reload || failed=1
        fi
        if (( core_attempted )); then
          if (( core_active )); then
            restart_node_warp_services "$service" ${active_tunnels[@]+"${active_tunnels[@]}"} || failed=1
          else
            systemctl stop "$service" || failed=1
            if (( old_active )); then restore_active_tunnels "$tunnel" || failed=1; fi
          fi
        fi
      fi
      if (( failed )); then
        error "节点应用失败且回滚未完成，请检查服务。恢复文件：$rollback"
        return
      fi
      error '节点应用失败，已恢复原有配置及服务状态。'
    fi
    rm -rf -- "$rollback"
  }
  trap finish_node_apply EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM HUP

  if [[ "$type" == ws* ]]; then
    if [[ -f "$candidate/client.enc" ]]; then
      install -m 0600 "$candidate/client.enc" "$home/client-$type.enc" || return 1
    else
      rm -f -- "$home/client-$type.enc" || return 1
    fi
  fi
  if [[ -f "$candidate/client.txt" ]]; then
    install -m 0600 "$candidate/client.txt" "$home/client-$type.txt" || return 1
  fi
  install -m 0600 "$candidate/config.json" "$home/config.json" || return 1
  if [[ "$engine" == xray ]]; then refresh_xray_client_info || return 1
  else refresh_sing_box_client_info || return 1; fi

  if [[ -n "$unit" ]]; then
    install -d -m 0700 "$CLOUDFLARED_HOME" || return 1
    unit_attempted=1
    install -m 0644 "$candidate/tunnel.service" "$unit" || return 1
    if [[ "$tunnel" == "$CLOUDFLARED_SERVICE" ]]; then
      install -m 0600 "$candidate/address" "$CLOUDFLARED_ADDRESS_FILE" || return 1
    else
      install -m 0600 "$candidate/token" "$CLOUDFLARED_NAMED_TOKEN_FILE" || return 1
      install -m 0600 "$candidate/hostname" "$CLOUDFLARED_NAMED_HOST_FILE" || return 1
    fi
    systemctl daemon-reload || return 1
  fi

  trap '' HUP
  core_attempted=1
  restart_node_warp_services "$service" ${other_tunnels[@]+"${other_tunnels[@]}"} || return 1
  if [[ -n "$tunnel" ]]; then
    tunnel_attempted=1
    start_updated_tunnel "$tunnel" || return 1
    if [[ "$enabled_before" != enabled ]]; then
      enable_attempted=1
      systemctl enable "$tunnel" || return 1
    fi
  fi
  trap '' INT TERM
  if [[ "$candidate" == "$home/.pending-node" ]]; then
    mv -- "$candidate" "$rollback/applied" || return 1
  fi
  committed=1
)

verify_named_tunnel_route() {
  local code

  for _ in {1..4}; do
    code=$(curl --http1.1 -ksS --connect-timeout 5 --max-time 5 -o /dev/null \
      -w '%{http_code}' \
      -H 'Connection: Upgrade' \
      -H 'Upgrade: websocket' \
      -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' \
      -H 'Sec-WebSocket-Version: 13' \
      "https://${NODE_SERVER_NAME}${NODE_PATH}" 2>/dev/null || true)
    [[ "$code" == "101" ]] && return
    sleep 2
  done
  return 1
}

defer_node_candidate() {
  local home=$1 candidate=$2
  install -m 0600 "$home/config.json" "$candidate/base.json" || return 1
  mv -- "$candidate" "$home/.pending-node" || return 1
  warn '新节点配置已暂存，当前服务与分享链接未修改；请在主菜单「重启服务」中应用。'
}

report_node_applied() {
  local engine=$1 home=$2 type=$3 file="$2/client-$3.txt" path
  info "${engine} 已重启，新配置已应用。"
  if [[ -f "$home/ip-mode" && "$type" != ws* ]]; then
    info '请使用 rb list 查看对应地址族的节点链接。'
    if [[ "$engine" == sing-box && "$type" != hysteria2 ]] && grep -Fqx "TLS SNI：$SELF_SIGNED_TLS_SERVER_NAME" "$file"; then
      self_signed_client_trust
    fi
  elif ! render_node_clients "$engine" "$file" "$type"; then
    warn "无法显示节点链接，请检查 $file。"
  fi
  if [[ "$type" == ws-tunnel ]]; then
    warn '临时隧道重启后域名可能变化，请使用最新分享链接。'
  elif [[ "$type" == ws-named-tunnel && -s "$CLOUDFLARED_NAMED_HOST_FILE" ]]; then
    path=$(jq -er 'first(.inbounds[]? | select(.tag == "rainbow-vless-ws-named-tunnel")
      | .streamSettings.wsSettings.path)' "$home/config.json") || return 0
    if NODE_PATH="$path" NODE_SERVER_NAME=$(<"$CLOUDFLARED_NAMED_HOST_FILE") verify_named_tunnel_route; then
      info '固定隧道 WebSocket 回源验证通过（HTTP 101）'
    else
      warn '固定隧道尚未返回 HTTP 101，请检查 Published application 和 DNS。'
    fi
  elif [[ "$type" == xhttp-h3 ]]; then
    warn '直连 H3：域名请使用 DNS only；请放行节点 UDP 端口，不自动回退 H2。'
  fi
}

setup_xray_node() (
  local candidate config_file
  local service_file="$RAINBOW_SYSTEMD_DIR/${XRAY_SERVICE}.service"
  local preserved_client_block replacement_source_block replacement_source_credential replacement_source_uuid replacement_new_slot

  if [[ ! -x "$XRAY_HOME/xray" || ! -f "$XRAY_HOME/config.json" \
    || ! -f "$service_file" ]] \
    || ! grep -qx "ExecStart=$XRAY_HOME/xray run -config $XRAY_HOME/config.json" "$service_file"; then
    printf '请先通过 Rainbow 安装 Xray。\n' >&2
    return 1
  fi
  command -v ss >/dev/null 2>&1 || {
    printf '搭建节点需要 ss 命令。\n' >&2
    return 1
  }
  lock_both_cores || return 1
  require_no_pending_changes "$XRAY_HOME" || return 1
  candidate=$(mktemp -d "$XRAY_HOME/.node-candidate.XXXXXX") || return 1
  trap 'rm -rf -- "$candidate"' EXIT
  config_file="$candidate/config.json"
  if [[ "$NODE_TYPE" == "ws" || "$NODE_TYPE" == "xhttp-h3" ]] \
    && ! valid_acme_certificate; then
    printf '此 TLS 节点必须先通过证书管理配置有效的 ACME 证书。\n' >&2
    return 1
  fi

  PRESERVE_XRAY_COUNTERPART=0
  if [[ "${CLI_MODE:-0}" == "1" ]]; then
    VLESS_ENCRYPTION_ENABLED=0
    NODE_ENCRYPTION="none"
    NODE_DECRYPTION="none"
  else
    select_warp_mode || return
    info '该类型节点配置将以本次选择为准覆盖，未选择的旧出站及链接将被移除。'
  fi
  if [[ "${CLI_MODE:-0}" == "1" ]]; then
    resolve_existing_xray_tunnel_type
  fi
  if [[ "${CLI_MODE:-0}" == "1" && "$WARP_MODE" != "both" ]]; then
    if prepare_single_route_replacement xray "$XRAY_HOME" "$NODE_TYPE"; then
      PRESERVE_XRAY_COUNTERPART=1
      info '将复用现有入口配置，只替换所选出站并保留另一出站'
    elif [[ $? -eq 2 ]]; then
      return 1
    fi
  fi
  if [[ "$PRESERVE_XRAY_COUNTERPART" == "0" && "${CLI_MODE:-0}" != "1" ]]; then
    select_vless_encryption || return
  fi
  if [[ "$WARP_MODE" != "direct" ]] && ! jq -e --arg engine xray "$NODE_WARP_JQ warp_exists" \
    "$XRAY_HOME/config.json" >/dev/null; then
    command -v getent >/dev/null 2>&1 || {
      printf '搭建 Xray WARP 节点需要 getent 命令。\n' >&2
      return 1
    }
    ensure_warp_profile || {
      printf 'WARP 配置失败，原配置未修改。\n' >&2
      return 1
    }
    detect_warp_domain_strategy
    resolve_warp_endpoint || {
      printf 'WARP Endpoint 解析失败，原配置未修改。\n' >&2
      return 1
    }
  fi
  if [[ "$PRESERVE_XRAY_COUNTERPART" == "0" ]]; then
    if [[ "${CLI_MODE:-0}" == "1" ]]; then
      resolve_xray_cli_node_details || return
    else
      read_node_details || return
    fi
  fi
  generate_xray_credentials || {
    printf '生成 Xray 凭据失败。\n' >&2
    return 1
  }
  write_xray_node_config "$XRAY_HOME/config.json" "$config_file" || return 1
  validate_core_candidate xray "$XRAY_HOME" "$config_file" || {
    error 'Xray 配置验证失败，原配置未修改。'; return 1;
  }
  if [[ "$PRESERVE_XRAY_COUNTERPART" == 1 && -s "$XRAY_HOME/client-${NODE_TYPE}.enc" ]]; then
    IFS= read -r NODE_ENCRYPTION < "$XRAY_HOME/client-${NODE_TYPE}.enc" || return 1
  fi
  printf '%s\n' "$NODE_TYPE" > "$candidate/type" || return 1
  if [[ "$NODE_TYPE" == ws* && "${NODE_ENCRYPTION:-none}" != none ]]; then
    printf '%s\n' "$NODE_ENCRYPTION" > "$candidate/client.enc" || return 1
  fi
  if [[ "$PRESERVE_XRAY_COUNTERPART" == 1 ]]; then
    write_single_route_client_info xray "$NODE_TYPE" "$candidate/client.txt" "$NODE_UUID" "$NODE_UUID" || return 1
  elif [[ "$PRESERVE_XRAY_COUNTERPART" == 0 && "$NODE_TYPE" == ws-tunnel ]]; then
    write_quick_tunnel_unit "$candidate/tunnel.service" "$NODE_PORT" || return 1
    printf '%s\n' "$NODE_ADDRESS" > "$candidate/address" || return 1
  else
    if [[ "$PRESERVE_XRAY_COUNTERPART" == 0 && "$NODE_TYPE" == ws-named-tunnel ]]; then
      [[ -n "$NODE_TUNNEL_TOKEN" ]] || return 1
      write_named_tunnel_unit "$candidate/tunnel.service" || return 1
      printf '%s\n' "$NODE_TUNNEL_TOKEN" > "$candidate/token" || return 1
      printf '%s\n' "$NODE_SERVER_NAME" > "$candidate/hostname" || return 1
      NODE_PORT=443 save_xray_client_info "$candidate/client.txt" || return 1
    else
      save_xray_client_info "$candidate/client.txt" || return 1
    fi
  fi

  if [[ "${CLI_MODE:-0}" != 1 ]] && ! confirm_service_restart 'Xray'; then
    defer_node_candidate "$XRAY_HOME" "$candidate"
    return
  fi
  apply_node_candidate xray "$XRAY_HOME" "$XRAY_SERVICE" "$candidate" || return 1
  report_node_applied xray "$XRAY_HOME" "$NODE_TYPE"
)

# Credentials are in the same URI form as the generated share links (TUIC needs both fields).
managed_share_credentials() {
  jq -r --arg engine "$1" --arg tag "${3:-}" "$MANAGED_INGRESS_JQ"'
    .inbounds[]? | select(if $tag == "" then managed_ingress else .tag == $tag end)
    | .tag as $name | (.port // .listen_port) as $port
    | if $engine == "xray" then .settings.clients[]?.id | [$name,"vless",$port,.]
      else .type as $type | .users[]?
        | [$name,$type,$port,(if $type == "tuic" then (.uuid + ":" + .password) else .password end)]
      end
    | select(.[3] | type == "string" and length > 0) | @tsv
  ' "$2"
}

# Split only the URI authority, leaving path/query/fragment byte-for-byte intact.
readonly SHARE_URI_AWK='
  function share_uri(uri, authority) {
    if (uri ~ /[[:space:]]/ || !match(uri,/^(vless|anytls|tuic|hysteria2):\/\/[^@\/?#]+@/)) return 0
    prefix=substr(uri,1,RLENGTH); rest=substr(uri,RLENGTH+1)
    scheme=prefix; sub(/:.*/,"",scheme)
    credential=substr(prefix,length(scheme)+4,length(prefix)-length(scheme)-4)
    if (!match(rest,/^([[][[:xdigit:].:]+[]]|[A-Za-z0-9.-]+):[0-9]+([\/?#]|$)/)) return 0
    match(rest,/^([[][[:xdigit:].:]+[]]|[A-Za-z0-9.-]+):[0-9]+/)
    authority=substr(rest,1,RLENGTH); tail=substr(rest,RLENGTH+1)
    port=authority; sub(/^.*:/,"",port)
    host=substr(authority,1,length(authority)-length(port)-1)
    if (length(port)>5 || port+0<1 || port+0>65535) return 0
    return 1
  }
  function share_type( query) {
    if (scheme != "vless") return scheme
    query=tail; sub(/#.*/,"",query); sub(/^[^?]*/,"",query)
    if (query ~ /[?&]type=xhttp(&|$)/ && query ~ /[?&]alpn=h3(&|$)/ && query ~ /[?&]security=tls(&|$)/) return "xhttp-h3"
    if (query ~ /[?&]security=reality(&|$)/) {
      if (query ~ /[?&]type=xhttp(&|$)/) return "xhttp"
      if (query ~ /[?&]type=tcp(&|$)/) return "tcp"
    }
    if (query ~ /[?&]type=ws(&|$)/ && query ~ /[?&]security=tls(&|$)/) return "ws"
    return ""
  }
'

show_owned_node_links() {
  local mode=$1 bind=$2 ipv4=$3 addresses=$4 owners=$5 credentials=$6 file=$7 trust=${8:-} ip key candidates=''
  key=$(bind_key "$bind") || return 1
  if [[ "$mode" == dual ]]; then key='d:*'; fi
  while read -r ip; do
    [[ -n "$ip" ]] || continue
    candidates+="$ip $(bind_key "$ip" || printf '-')"$'\n'
  done <<< "$addresses"
  awk -v self_sni="$SELF_SIGNED_TLS_SERVER_NAME" -v trust="$trust" -v mode="$mode" -v bind="$bind" -v bindkey="$key" -v ipv4="$ipv4" "$SELF_SIGNED_CLIENT_LINK_AWK$SHARE_URI_AWK"'
    FILENAME == ARGV[1] { if (NF == 2) { address[++count]=$1; key[count]=$2 }; next }
    FILENAME == ARGV[2] {
      if ($4 == 1 && $6 == "managed") { listeners[$8,$1,$2,$3]++; unique[$8,$1,$2]++ }
      if ($4 == 1 && $5 != 1) ambiguous[$1,$2]=1
      next
    }
    FILENAME == ARGV[3] {
      if (NF == 4) credentials[$1,$2,$3,$4]++
      next
    }
    function with_address(address,suffix,uri) {
      uri=prefix address ":" port tail
      return uri (index(uri,"#") ? "-" suffix : "#" suffix)
    }
    function v6_variant(tag,proto, i) {
      for (i=1;i<=count;i++) {
        if (listeners[tag,proto,port,key[i]] || listeners[tag,proto,port,"d:*"] ||
            listeners[tag,proto,port,"6:*"] || listeners[tag,proto,port,"a:*"])
          return with_address("[" address[i] "]","IPv6")
      }
      return ""
    }
    function print_links(uri, type,tag,proto,variant,i) {
      if (!share_uri(uri) || (type=share_type()) == "" || type == "ws") { print uri; return }
      tag=(scheme == "vless" ? "rainbow-vless-" : "rainbow-") type
      proto=(type ~ /^(xhttp-h3|tuic|hysteria2)$/ ? "udp" : "tcp")
      if (credentials[tag,scheme,port,credential] != 1 || unique[tag,proto,port] != 1 || ambiguous[proto,port]) {
        if (mode == "legacy") print uri
        else print "  无法确认此节点的监听，暂不展示此节点。"
        return
      }
      if (mode == "ipv6") {
        if (listeners[tag,proto,port,bindkey]) print with_address("[" bind "]","IPv6")
        else print "  IPv6 监听未生效，暂不展示此节点。"
      } else if (mode == "ipv4") {
        if (!listeners[tag,proto,port,bindkey]) print "  IPv4 监听未生效，暂不展示此节点。"
        else if (host == bind || (ipv4 != "" && host == ipv4)) print uri
        else if (ipv4 != "") print with_address(ipv4,"IPv4")
        else print "  无法检测公网 IPv4，暂不展示此节点。"
      } else if (mode == "dual" && !listeners[tag,proto,port,"d:*"]) {
        print "  双栈监听未生效，暂不展示此节点。"
      } else if (mode == "dual" && host ~ /^[[]/) {
        variant=""
        for (i=1;i<=count;i++) if (host == "[" address[i] "]") { variant=uri; break }
        if (variant == "") variant=v6_variant(tag,proto)
        if (variant != "") print variant
        if (ipv4 != "") print with_address(ipv4,"IPv4")
        else if (variant == "") print "  找不到有效的监听及分享地址，暂不展示此节点。"
      } else {
        print uri
        if (host !~ /^[[]/ && (variant=v6_variant(tag,proto)) != "") print variant
      }
    }
    /^出站：/ { outbound=$0 }
    /^分享链接：/ {
      sub(/^分享链接：/,"")
      if (shown++) print ""
      if (outbound != "") print outbound
      uri=normalize_self_signed_client_link($0)
      if (self_signed_link && trust != "") print trust
      print_links(uri)
      outbound=""
    }
  ' <(printf '%s\n' "$candidates") <(printf '%s\n' "$owners") <(printf '%s\n' "$credentials") "$file"
}

show_nodes() {
  local client_file=$2 service=$1 service_name=$3 state mode bind sockets='' ipv4='' ipv6_addresses='' all_ipv6
  local home=${4:-${2%/*}} engine=sing-box plan owners='' credentials='' trust=''
  local config="$home/config.json"

  printf '%s：\n' "$service_name"
  if ! systemctl is-active --quiet "$service"; then
    printf '  服务未运行，暂无已启用节点。\n'
    return 0
  elif [[ ! -s "$client_file" ]] || ! grep -q '^分享链接：' "$client_file"; then
    printf '  暂无可展示的节点信息。\n'
    return 0
  fi
  [[ "$service" != "$XRAY_SERVICE" ]] || engine=xray
  state=$(read_ip_mode "$home") || return 1
  IFS=$'\t' read -r mode bind <<< "$state"
  case "$mode" in
    ipv4|ipv6)
      if requested_ingress_bind "$mode" "$bind" >/dev/null 2>&1; then
        sockets=$(service_ingress_listeners "$service" 2>/dev/null) || sockets=''
        if [[ "$mode" == ipv4 && -n "$sockets" ]]; then ipv4=$(detect_public_ipv4 "$bind") || ipv4=''; fi
      fi
      ;;
    *)
      ipv6_addresses=$(detect_public_ipv6_addresses 2>/dev/null) || ipv6_addresses=''
      if [[ "$mode" == dual ]] && grep -Eq '^分享链接：[^@]+@[[]' "$client_file"; then
        ipv4=$(detect_public_ipv4) || ipv4=''
        all_ipv6=$(assigned_ingress_addresses 6 up 2>/dev/null) || all_ipv6=''
        ipv6_addresses+=$'\n'"$all_ipv6"
      fi
      if [[ "$mode" == dual || -n "$ipv6_addresses" ]]; then
        sockets=$(service_ingress_listeners "$service" 2>/dev/null) || sockets=''
      fi
      ;;
  esac
  if [[ -n "$sockets" ]] && plan=$(ingress_plan "$engine" "$config" 2>/dev/null); then
    owners=$(socket_owners "$plan" "$sockets") || owners=''
    credentials=$(managed_share_credentials "$engine" "$config") || credentials=''
  fi
  if [[ "$engine" == sing-box ]]; then trust=$(self_signed_client_trust); fi
  show_owned_node_links "$mode" "$bind" "$ipv4" "$ipv6_addresses" "$owners" "$credentials" "$client_file" "$trust"
}

show_core_nodes() (
  local engine=$1 home service name snapshot output
  case "$engine" in
    xray) home=$XRAY_HOME; service=$XRAY_SERVICE; name=Xray ;;
    sing-box) home=$SING_BOX_HOME; service=$SING_BOX_SERVICE; name=sing-box ;;
    *) return 1 ;;
  esac
  if [[ ! -d "$home" ]]; then
    show_nodes "$service" /dev/null "$name" "$home"
    return
  fi
  lock_core_config "$home" shared || return 1
  snapshot=$(mktemp "${RAINBOW_HOME%/*}/.rainbow-list.XXXXXX") || return 1
  trap 'rm -f -- "$snapshot"' EXIT
  trap 'exit 1' HUP INT TERM
  build_client_snapshot "$engine" "$home" "$snapshot" || return 1
  output=$(show_nodes "$service" "$snapshot" "$name" "$home") || return 1
  printf '%s\n' "$output"
)

show_all_core_nodes() {
  local xray sing_box
  xray=$(show_core_nodes xray) || return 1
  sing_box=$(show_core_nodes sing-box) || return 1
  printf '%s\n\n%s\n' "$xray" "$sing_box"
}

show_all_nodes() {
  clear_screen
  show_header '所有节点'
  show_all_core_nodes || return 1
  pause_menu
}

add_removable_node() {
  REMOVE_NODE_ENGINES+=("$1")
  REMOVE_NODE_TYPES+=("$2")
  REMOVE_NODE_LABELS+=("$3")
  REMOVE_NODE_COUNT=$((REMOVE_NODE_COUNT + 1))
}

discover_removable_nodes() {
  local label tag type

  REMOVE_NODE_ENGINES=()
  REMOVE_NODE_TYPES=()
  REMOVE_NODE_LABELS=()
  REMOVE_NODE_COUNT=0

  if [[ -f "$XRAY_HOME/config.json" ]]; then
    jq -e 'type == "object"' "$XRAY_HOME/config.json" >/dev/null || {
      printf 'Xray 配置格式错误，无法读取节点。\n' >&2
      return 1
    }
    for type in xhttp xhttp-h3 tcp ws ws-tunnel ws-named-tunnel; do
      tag="rainbow-vless-${type}"
      jq -e --arg tag "$tag" 'any(.inbounds[]?; .tag == $tag)' \
        "$XRAY_HOME/config.json" >/dev/null || continue
      case "$type" in
        xhttp) label="VLESS + REALITY + XHTTP" ;;
        xhttp-h3) label="VLESS + XHTTP + H3" ;;
        tcp) label="VLESS + REALITY + TCP" ;;
        ws) label="VLESS + TLS + WebSocket CDN" ;;
        ws-tunnel) label="VLESS + WebSocket Tunnel（临时）" ;;
        ws-named-tunnel) label="VLESS + WebSocket Tunnel（固定）" ;;
      esac
      add_removable_node "Xray" "$type" "$label"
    done
  fi

  if [[ -f "$SING_BOX_HOME/config.json" ]]; then
    jq -e 'type == "object"' "$SING_BOX_HOME/config.json" >/dev/null || {
      printf 'sing-box 配置格式错误，无法读取节点。\n' >&2
      return 1
    }
    for type in tuic anytls hysteria2; do
      tag="rainbow-${type}"
      jq -e --arg tag "$tag" 'any(.inbounds[]?; .tag == $tag)' \
        "$SING_BOX_HOME/config.json" >/dev/null || continue
      case "$type" in
        tuic) label="TUIC" ;;
        anytls) label="AnyTLS" ;;
        hysteria2) label="Hysteria2" ;;
      esac
      add_removable_node "sing-box" "$type" "$label"
    done
  fi
}

get_managed_node_port() {
  local home=$XRAY_HOME endpoint
  [[ "$1" == Xray ]] || home=$SING_BOX_HOME
  endpoint=$(edit_node_endpoint "$home" "$2") || return 1
  printf '%s\n' "${endpoint%%$'\t'*}"
}

read_edited_node_port() {
  local current_port=$1 input port home=$2 type=$3

  while true; do
    read -r -p "请输入新端口（当前 ${current_port}，直接回车取消）：" input
    [[ -n "$input" ]] || return 1
    if [[ ! "$input" =~ ^[0-9]+$ || ${#input} -gt 5 ]]; then
      printf '端口必须是 1 到 65535 之间的整数。\n' >&2
      continue
    fi
    port=$((10#$input))
    if ((port < 1 || port > 65535)); then
      printf '端口必须是 1 到 65535 之间的整数。\n' >&2
    elif ((port == current_port)); then
      printf '新端口与当前端口相同。\n' >&2
    elif [[ "$type" == "ws" ]] && ! valid_cf_https_port "$port"; then
      printf '仅支持 Cloudflare HTTPS 端口：443、2053、2083、2087、2096、8443。\n' >&2
    elif ! edited_node_port_available "$home" "$type" "$port" "$current_port"; then
      printf '端口 %s 已被占用。\n' "$port" >&2
    else
      EDIT_NODE_PORT=$port
      return
    fi
  done
}

write_edited_client_port() (
  local client_file=$1 current_port=$2 new_port=$3 output=$4 type=$5 credentials=$6
  local staged hosts host external=0
  [[ -s "$client_file" && -n "$credentials" ]] || return 1
  case "$type" in ws-tunnel|ws-named-tunnel) external=1; current_port=443; new_port=443 ;; esac
  staged=$(mktemp "${output}.XXXXXX") || return 1
  trap 'rm -f -- "$staged"' EXIT
  if ! awk -v old="$current_port" -v new="$new_port" -v type="$type" "$SHARE_URI_AWK"'
    FILENAME == ARGV[1] {
      if (NF != 4 || ++expected[$2,$4] != 1) bad=1
      next
    }
    /^端口：/ {
      if (pending || $0 != "端口：" old) bad=1
      pending=1
      $0="端口：" new
    }
    /^分享链接：/ {
      uri=substr($0,length("分享链接：")+1)
      if (!pending || !share_uri(uri) || port != old ||
          share_type() != (type ~ /^ws-/ ? "ws" : type) ||
          expected[scheme,credential] != 1 || ++seen[scheme,credential] != 1) bad=1
      else $0="分享链接：" prefix host ":" new tail
      pending=0
    }
    { print }
    END {
      for (item in expected) if (seen[item] != 1) bad=1
      exit (bad || pending)
    }
  ' <(printf '%s\n' "$credentials") "$client_file" > "$staged"; then return 1; fi
  hosts=$(awk "$SHARE_URI_AWK"'
    /^分享链接：/ && share_uri(substr($0,length("分享链接：")+1)) && host ~ /^[[]/ {
      print substr(host,2,length(host)-2)
    }
  ' "$staged") || return 1
  while read -r host; do
    [[ -n "$host" ]] || continue
    [[ "$host" == *:* ]] && bind_key "$host" >/dev/null || return 1
  done <<< "$hosts"
  if ((external)); then cmp -s "$client_file" "$staged" || return 1; fi
  mv -f -- "$staged" "$output"
)

edit_node_endpoint() {
  local home=$1 type=$2 engine=xray tag="rainbow-vless-$2"
  if [[ "$home" == "$SING_BOX_HOME" ]]; then engine=sing-box; tag="rainbow-$type"; fi
  jq -er --arg tag "$tag" --arg engine "$engine" '
    [.inbounds[]? | select(.tag == $tag)]
    | select(length == 1) | .[0]
    | (.port // .listen_port) as $port | select($port | type == "number" and floor == . and . >= 1 and . <= 65535)
    | [$port, (.listen // (if $engine == "xray" then "0.0.0.0" else "::" end))] | @tsv
  ' "$home/config.json" || return 1
}

edited_node_port_available() {
  local home=$1 type=$2 new=$3 current=$4 endpoint old bind tag="rainbow-$2" transport
  endpoint=$(edit_node_endpoint "$home" "$type") || return 1
  IFS=$'\t' read -r old bind <<< "$endpoint"
  if [[ "$old" != "$current" ]]; then
    error '节点端口已变化，请重新选择。'; return 1
  fi
  if [[ "$home" == "$XRAY_HOME" ]]; then tag="rainbow-vless-$type"; fi
  transport=$(node_transport "$type") || return 1
  node_port_available "$home" "$tag" "$new" "$transport" "$bind"
}

edit_node_port() (
  local engine=$1 type=$2 current_port=$3 new_port=$4 apply_failed=0
  local backup_file client_backup="" client_file="" client_output=""
  local config_file config_output service tag tunnel tunnel_address=""
  local -a tunnels=()

  local home=$XRAY_HOME core=xray credentials staged_client=""
  [[ "$engine" == Xray ]] || { home=$SING_BOX_HOME; core=sing-box; }
  lock_both_cores || return 1
  require_no_pending_changes "$home" || return 1
  [[ "$new_port" =~ ^[1-9][0-9]{0,4}$ && "$new_port" != "$current_port" ]] && ((new_port <= 65535)) || return 1
  if [[ "$type" == ws ]]; then valid_cf_https_port "$new_port" || return 1; fi
  edited_node_port_available "$home" "$type" "$new_port" "$current_port" || {
    error '无法安全使用新端口。'; return 1;
  }

  if [[ "$engine" == "Xray" ]]; then
    config_file="$XRAY_HOME/config.json"
    config_output="$TMP_DIR/edit-xray-node.json"
    service="$XRAY_SERVICE"
    tag="rainbow-vless-${type}"
    if ! jq --arg tag "$tag" --argjson port "$new_port" '
      .inbounds |= map(if .tag == $tag then .port = $port else . end)
    ' "$config_file" > "$config_output" \
      || ! "$XRAY_HOME/xray" run -test -config "$config_output"; then
      printf '修改后的 Xray 配置验证失败，原配置未修改。\n' >&2
      return 1
    fi
  else
    config_file="$SING_BOX_HOME/config.json"
    config_output="$TMP_DIR/edit-sing-box-node.json"
    service="$SING_BOX_SERVICE"
    tag="rainbow-${type}"
    if ! jq --arg tag "$tag" --argjson port "$new_port" '
      .inbounds |= map(if .tag == $tag then .listen_port = $port else . end)
    ' "$config_file" > "$config_output" \
      || ! "$SING_BOX_HOME/sing-box" check -c "$config_output"; then
      printf '修改后的 sing-box 配置验证失败，原配置未修改。\n' >&2
      return 1
    fi
  fi

  client_file="$home/client-${type}.txt"
  client_output="$TMP_DIR/edit-node-client.txt"
  credentials=$(managed_share_credentials "$core" "$config_file" "$tag") || return 1
  write_edited_client_port "$client_file" "$current_port" "$new_port" "$client_output" "$type" "$credentials" || {
    printf '节点客户端信息缺失或格式错误，原配置未修改。\n' >&2
    return 1
  }
  case "$type" in ws-tunnel|ws-named-tunnel) client_file="" ;; esac
  if [[ -n "$client_file" ]]; then
    staged_client=$(mktemp "${client_file}.XXXXXX") || return 1
    trap 'rm -f -- "$staged_client"' EXIT
    install -m 0600 "$client_output" "$staged_client" || return 1
  fi

  backup_file=$(mktemp "${config_file}.backup.XXXXXX")
  install -m 0600 "$config_file" "$backup_file" || return 1
  if [[ -n "$client_file" ]]; then
    client_backup=$(mktemp "${client_file}.backup.XXXXXX")
    install -m 0600 "$client_file" "$client_backup" || return 1
  fi

  if [[ "$engine" == Xray ]]; then
    for tunnel in "$CLOUDFLARED_SERVICE" "$CLOUDFLARED_NAMED_SERVICE"; do
      if systemctl is-active --quiet "$tunnel"; then tunnels+=("$tunnel"); fi
    done
  fi
  install -m 0600 "$config_output" "$config_file" || apply_failed=1
  if [[ "$apply_failed" == "0" && -n "$client_file" ]]; then
    mv -f -- "$staged_client" "$client_file" || apply_failed=1
    if [[ "$apply_failed" == "0" ]]; then
      if [[ "$engine" == "Xray" ]]; then
        refresh_xray_client_info || apply_failed=1
      else
        refresh_sing_box_client_info || apply_failed=1
      fi
    fi
  fi
  if [[ "$apply_failed" == "0" ]] && ! restart_node_warp_services "$service" ${tunnels[@]+"${tunnels[@]}"}; then
    apply_failed=1
  fi
  if [[ "$apply_failed" == "0" && "$type" == "ws-tunnel" ]]; then
    [[ ! -s "$CLOUDFLARED_ADDRESS_FILE" ]] \
      || IFS= read -r tunnel_address < "$CLOUDFLARED_ADDRESS_FILE"
    NODE_PORT=$new_port NODE_ADDRESS=$tunnel_address setup_quick_tunnel_service || apply_failed=1
  fi

  if [[ "$apply_failed" == "1" ]]; then
    local recovery_failed=0
    if install -m 0600 "$backup_file" "$config_file"; then
      restart_node_warp_services "$service" ${tunnels[@]+"${tunnels[@]}"} || recovery_failed=1
    else
      recovery_failed=1
    fi
    if [[ -n "$client_backup" ]]; then
      install -m 0600 "$client_backup" "$client_file" || recovery_failed=1
      if [[ "$engine" == Xray ]]; then refresh_xray_client_info || recovery_failed=1
      else refresh_sing_box_client_info || recovery_failed=1; fi
    fi
    if ((recovery_failed)); then error "回滚未完成，请检查服务。备份：$backup_file"; return 1; fi
    printf '节点端口修改失败，已恢复原配置。\n' >&2
    return 1
  fi

  if [[ "$type" == "ws-named-tunnel" ]]; then
    printf '请将 Cloudflare Tunnel Published application 的 Service 修改为：\n'
    printf '  http://127.0.0.1:%s\n' "$new_port"
  fi
  info "节点端口已从 ${current_port} 修改为 ${new_port}"
)

manage_node_edit() {
  local current_port engine index input home type

  clear_screen
  show_header '编辑节点'
  discover_removable_nodes || return 1
  if ((REMOVE_NODE_COUNT == 0)); then
    printf '当前没有 Rainbow 管理的节点。\n'
    return
  fi

  printf '可编辑节点：\n'
  for ((index = 0; index < REMOVE_NODE_COUNT; index++)); do
    current_port=$(get_managed_node_port "${REMOVE_NODE_ENGINES[index]}" \
      "${REMOVE_NODE_TYPES[index]}") || return 1
    printf '%d) %-8s %s（端口：%s）\n' "$((index + 1))" \
      "${REMOVE_NODE_ENGINES[index]}" "${REMOVE_NODE_LABELS[index]}" "$current_port"
  done
  read -r -p '请输入要编辑的节点序号：' input
  [[ "$input" =~ ^[0-9]+$ && ${#input} -le 3 ]] || {
    printf '序号格式错误。\n' >&2
    return 1
  }
  index=$((10#$input))
  ((index >= 1 && index <= REMOVE_NODE_COUNT)) || {
    printf '序号超出范围。\n' >&2
    return 1
  }
  index=$((index - 1))
  engine=${REMOVE_NODE_ENGINES[index]}
  type=${REMOVE_NODE_TYPES[index]}
  current_port=$(get_managed_node_port "$engine" "$type") || return 1
  home=$XRAY_HOME
  [[ "$engine" == Xray ]] || home=$SING_BOX_HOME
  command -v ss >/dev/null 2>&1 || {
    printf '编辑节点需要 ss 命令。\n' >&2
    return 1
  }
  read_edited_node_port "$current_port" "$home" "$type" || {
    printf '已取消编辑。\n'
    return
  }
  edit_node_port "$engine" "$type" "$current_port" "$EDIT_NODE_PORT"
}

parse_node_selection() {
  local index normalized=${1//,/ } selected=" " token max=$2

  SELECTED_NODE_INDEXES=()
  SELECTED_NODE_COUNT=0
  [[ -n "$normalized" && "$normalized" =~ ^[[:space:]0-9]+$ ]] || return 1
  for token in $normalized; do
    [[ ${#token} -le 3 ]] || return 1
    index=$((10#$token))
    ((index >= 1 && index <= max)) || return 1
    [[ "$selected" == *" $index "* ]] && continue
    SELECTED_NODE_INDEXES+=("$index")
    SELECTED_NODE_COUNT=$((SELECTED_NODE_COUNT + 1))
    selected+="$index "
  done
  ((SELECTED_NODE_COUNT > 0))
}

write_node_removal_config() (
  umask 077
  local engine=$1 current_config=$2 config_file=$3 types_json=$4
  # shellcheck disable=SC2016
  jq --arg engine "$engine" --argjson types "$types_json" "$NODE_WARP_JQ"'
    [$types[] | (if $engine == "xray" then "rainbow-vless-" else "rainbow-" end) + .] as $tags
    | .inbounds = [(.inbounds // [])[] | select(.tag as $tag | ($tags | index($tag)) == null)]
    | .[routing_key].rules = [.[routing_key].rules[]? | . as $rule
        | select(any($tags[]; . as $tag | $rule | owned_for_tag($tag)) | not)]
    | without_unused_warp
  ' "$current_config" > "$config_file"
)

write_xray_removal_config() {
  write_node_removal_config xray "$@"
}

write_sing_box_removal_config() {
  write_node_removal_config sing-box "$@"
}

remove_selected_nodes() (
  local apply_failed=0 index named_active=0 named_selected=0 quick_active=0
  local quick_selected=0 sing_backup="" sing_config="$TMP_DIR/remove-sing-box.json"
  local sing_count=0 sing_types_json type xray_backup=""
  local xray_config="$TMP_DIR/remove-xray.json" xray_count=0
  local xray_types_json
  local tunnel
  local -a sing_types=() xray_types=() surviving_tunnels=()

  for index in "${SELECTED_NODE_INDEXES[@]}"; do
    index=$((index - 1))
    if [[ "${REMOVE_NODE_ENGINES[index]}" == "Xray" ]]; then
      type=${REMOVE_NODE_TYPES[index]}
      xray_types+=("$type")
      xray_count=$((xray_count + 1))
      [[ "$type" != "ws-tunnel" ]] || quick_selected=1
      [[ "$type" != "ws-named-tunnel" ]] || named_selected=1
    else
      sing_types+=("${REMOVE_NODE_TYPES[index]}")
      sing_count=$((sing_count + 1))
    fi
  done

  if ((xray_count > 0)); then lock_core_config "$XRAY_HOME" || return 1; fi
  if ((sing_count > 0)); then lock_core_config "$SING_BOX_HOME" || return 1; fi
  if ((xray_count > 0)); then
    require_no_pending_changes "$XRAY_HOME" || return 1
    [[ -x "$XRAY_HOME/xray" ]] || {
      printf '缺少 Rainbow 管理的 Xray，无法删除节点。\n' >&2
      return 1
    }
    xray_types_json=$(printf '%s\n' "${xray_types[@]}" | jq -Rn '[inputs]')
    if ! write_xray_removal_config "$XRAY_HOME/config.json" "$xray_config" \
      "$xray_types_json" \
      || ! "$XRAY_HOME/xray" run -test -config "$xray_config"; then
      printf '删除后的 Xray 配置验证失败，原配置未修改。\n' >&2
      return 1
    fi
    xray_backup=$(mktemp "$XRAY_HOME/config.json.backup.XXXXXX")
    install -m 0600 "$XRAY_HOME/config.json" "$xray_backup" || return 1
  fi

  if ((sing_count > 0)); then
    require_no_pending_changes "$SING_BOX_HOME" || return 1
    [[ -x "$SING_BOX_HOME/sing-box" ]] || {
      printf '缺少 Rainbow 管理的 sing-box，无法删除节点。\n' >&2
      return 1
    }
    sing_types_json=$(printf '%s\n' "${sing_types[@]}" | jq -Rn '[inputs]')
    if ! write_sing_box_removal_config "$SING_BOX_HOME/config.json" "$sing_config" \
      "$sing_types_json" \
      || ! "$SING_BOX_HOME/sing-box" check -c "$sing_config"; then
      printf '删除后的 sing-box 配置验证失败，原配置未修改。\n' >&2
      return 1
    fi
    sing_backup=$(mktemp "$SING_BOX_HOME/config.json.backup.XXXXXX")
    install -m 0600 "$SING_BOX_HOME/config.json" "$sing_backup" || return 1
  fi

  if [[ "$quick_selected" == "1" ]] \
    && systemctl cat "$CLOUDFLARED_SERVICE" >/dev/null 2>&1; then
    systemctl is-active --quiet "$CLOUDFLARED_SERVICE" && quick_active=1
    if ! systemctl stop "$CLOUDFLARED_SERVICE"; then
      [[ "$quick_active" == "0" ]] || systemctl restart "$CLOUDFLARED_SERVICE" || true
      return 1
    fi
  fi
  if [[ "$named_selected" == "1" ]] \
    && systemctl cat "$CLOUDFLARED_NAMED_SERVICE" >/dev/null 2>&1; then
    systemctl is-active --quiet "$CLOUDFLARED_NAMED_SERVICE" && named_active=1
    if ! systemctl stop "$CLOUDFLARED_NAMED_SERVICE"; then
      [[ "$quick_active" == "0" ]] || systemctl restart "$CLOUDFLARED_SERVICE" || true
      return 1
    fi
  fi

  if [[ -n "$xray_backup" ]] && ! install -m 0600 "$xray_config" \
    "$XRAY_HOME/config.json"; then
    apply_failed=1
  fi
  if [[ "$apply_failed" == "0" && -n "$sing_backup" ]] \
    && ! install -m 0600 "$sing_config" "$SING_BOX_HOME/config.json"; then
    apply_failed=1
  fi
  if [[ -n "$xray_backup" ]]; then
    for tunnel in "$CLOUDFLARED_SERVICE" "$CLOUDFLARED_NAMED_SERVICE"; do
      if systemctl is-active --quiet "$tunnel"; then surviving_tunnels+=("$tunnel"); fi
    done
  fi
  # 重启代理可能切断当前 SSH；忽略挂断信号，确保后续清理完成。
  trap '' HUP
  if [[ "$apply_failed" == "0" && -n "$xray_backup" ]] \
    && ! restart_node_warp_services "$XRAY_SERVICE" ${surviving_tunnels[@]+"${surviving_tunnels[@]}"}; then
    apply_failed=1
  fi
  if [[ "$apply_failed" == "0" && -n "$sing_backup" ]] \
    && ! restart_node_warp_services "$SING_BOX_SERVICE"; then
    apply_failed=1
  fi

  if [[ "$apply_failed" == "1" ]]; then
    local recovery_failed=0
    if [[ -n "$xray_backup" ]]; then
      if install -m 0600 "$xray_backup" "$XRAY_HOME/config.json"; then
        restart_node_warp_services "$XRAY_SERVICE" ${surviving_tunnels[@]+"${surviving_tunnels[@]}"} || recovery_failed=1
      else recovery_failed=1; fi
    fi
    if [[ -n "$sing_backup" ]]; then
      if install -m 0600 "$sing_backup" "$SING_BOX_HOME/config.json"; then
        restart_node_warp_services "$SING_BOX_SERVICE" || recovery_failed=1
      else recovery_failed=1; fi
    fi
    if ((quick_active)); then restore_active_tunnels "$CLOUDFLARED_SERVICE" || recovery_failed=1; fi
    if ((named_active)); then restore_active_tunnels "$CLOUDFLARED_NAMED_SERVICE" || recovery_failed=1; fi
    if ((recovery_failed)); then error "节点回滚未完成；配置备份：$xray_backup $sing_backup"; return 1; fi
    trap - HUP
    printf '节点删除失败，已恢复原配置。\n' >&2
    return 1
  fi

  for type in ${xray_types[@]+"${xray_types[@]}"}; do
    rm -f "$XRAY_HOME/client-${type}.txt" "$XRAY_HOME/client-${type}.enc"
  done
  for type in ${sing_types[@]+"${sing_types[@]}"}; do
    rm -f "$SING_BOX_HOME/client-${type}.txt"
  done
  ((xray_count == 0)) || refresh_xray_client_info
  ((sing_count == 0)) || refresh_sing_box_client_info

  if [[ "$quick_selected" == "1" ]]; then
    systemctl disable "$CLOUDFLARED_SERVICE" >/dev/null 2>&1 || true
    rm -f "$RAINBOW_SYSTEMD_DIR/${CLOUDFLARED_SERVICE}.service" \
      "$CLOUDFLARED_LOG" "$CLOUDFLARED_HOST_FILE" "$CLOUDFLARED_ADDRESS_FILE"
  fi
  if [[ "$named_selected" == "1" ]]; then
    systemctl disable "$CLOUDFLARED_NAMED_SERVICE" >/dev/null 2>&1 || true
    rm -f "$RAINBOW_SYSTEMD_DIR/${CLOUDFLARED_NAMED_SERVICE}.service" \
      "$CLOUDFLARED_NAMED_TOKEN_FILE" "$CLOUDFLARED_NAMED_HOST_FILE"
  fi
  if [[ "$quick_selected" == "1" || "$named_selected" == "1" ]]; then
    systemctl daemon-reload
  fi
  trap - HUP
)

manage_node_removal() {
  local answer index input

  clear_screen
  show_header '卸载节点'
  discover_removable_nodes || return 1
  if ((REMOVE_NODE_COUNT == 0)); then
    printf '当前没有 Rainbow 管理的节点。\n'
    return
  fi

  printf '可卸载节点：\n'
  for ((index = 0; index < REMOVE_NODE_COUNT; index++)); do
    printf '%d) %-8s %s\n' "$((index + 1))" "${REMOVE_NODE_ENGINES[index]}" \
      "${REMOVE_NODE_LABELS[index]}"
  done
  printf '\n同一协议的直出和 WARP 节点会一起删除。\n'
  read -r -p '请输入要删除的序号，多个序号使用空格或逗号分隔：' input
  parse_node_selection "$input" "$REMOVE_NODE_COUNT" || {
    printf '序号格式错误或超出范围。\n' >&2
    return 1
  }

  printf '\n将删除：\n'
  for index in "${SELECTED_NODE_INDEXES[@]}"; do
    printf '  %d) %s - %s\n' "$index" "${REMOVE_NODE_ENGINES[index - 1]}" \
      "${REMOVE_NODE_LABELS[index - 1]}"
  done
  read -r -p '请输入 DELETE 确认删除：' answer
  [[ "$answer" == "DELETE" ]] || {
    printf '已取消删除。\n'
    return 1
  }

  remove_selected_nodes || return 1
  info "已删除 ${SELECTED_NODE_COUNT} 个节点"
}

manage_xray_nodes() {
  local choice

  while true; do
    clear_screen
    show_header 'X-ray 节点'
    printf '%s\n' \
      '请选择 X-ray 节点类型：' \
      '1) VLESS + REALITY + TCP' \
      '2) VLESS + REALITY + XHTTP' \
      '3) VLESS + XHTTP + H3' \
      '4) VLESS + TLS + WebSocket + Cloudflare CDN' \
      '5) VLESS + WebSocket + Cloudflare Tunnel' \
      '0) 返回' \
      ''
    read -r -p '请输入 [0/1/2/3/4/5]：' choice
    case "$choice" in
      1) NODE_TYPE="tcp"; setup_xray_node || true; pause_menu ;;
      2) NODE_TYPE="xhttp"; setup_xray_node || true; pause_menu ;;
      3) NODE_TYPE="xhttp-h3"; setup_xray_node || true; pause_menu ;;
      4) NODE_TYPE="ws"; setup_xray_node || true; pause_menu ;;
      5) NODE_TYPE="ws-tunnel"; setup_xray_node || true; pause_menu ;;
      0) return ;;
      *) printf '无效选项，请输入 0、1、2、3、4 或 5。\n' >&2 ;;
    esac
  done
}

valid_domain() {
  local domain=$1 label
  local -a labels
  [[ ${#domain} -le 253 && "$domain" == *.* ]] || return 1
  IFS='.' read -r -a labels <<<"$domain"
  for label in "${labels[@]}"; do
    [[ ${#label} -ge 1 && ${#label} -le 63 \
      && "$label" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$ ]] || return 1
  done
}

normalize_domain() {
  local domain=${1//$'\r'/}
  domain=${domain#"${domain%%[![:space:]]*}"}
  domain=${domain%"${domain##*[![:space:]]}"}
  domain=${domain%.}
  printf '%s\n' "$domain" | tr '[:upper:]' '[:lower:]'
}

valid_self_signed_certificate() {
  [[ -s "$SELF_SIGNED_TLS_CERT" && -s "$SELF_SIGNED_TLS_KEY" ]] \
    && openssl x509 -in "$SELF_SIGNED_TLS_CERT" -noout -checkend 0 >/dev/null 2>&1 \
    && { certificate_matches_hostname "$SELF_SIGNED_TLS_CERT" "$SELF_SIGNED_TLS_SERVER_NAME" \
      || legacy_self_signed_certificate_name "$SELF_SIGNED_TLS_CERT"; } \
    && validate_certificate_key_pair "$SELF_SIGNED_TLS_CERT" "$SELF_SIGNED_TLS_KEY"
}

valid_acme_certificate() {
  local domain
  [[ -s "$TLS_DOMAIN_FILE" && -s "$ACME_TLS_CERT" && -s "$ACME_TLS_KEY" ]] \
    || return 1
  IFS= read -r domain < "$TLS_DOMAIN_FILE"
  valid_domain "$domain" \
    && validate_certificate_pair "$domain" "$ACME_TLS_CERT" "$ACME_TLS_KEY"
}

select_sing_box_certificate() {
  local domain prefix
  SING_BOX_TLS_CERT="$SELF_SIGNED_TLS_CERT"
  SING_BOX_TLS_KEY="$SELF_SIGNED_TLS_KEY"
  SING_BOX_TLS_IS_PUBLIC=0
  SING_BOX_TLS_SERVER_NAME="$SELF_SIGNED_TLS_SERVER_NAME"

  valid_acme_certificate || return 0
  IFS= read -r domain < "$TLS_DOMAIN_FILE"
  SING_BOX_TLS_CERT="$ACME_TLS_CERT"
  SING_BOX_TLS_KEY="$ACME_TLS_KEY"
  SING_BOX_TLS_IS_PUBLIC=1
  SING_BOX_TLS_SERVER_NAME="$domain"

  if [[ "$NODE_ADDRESS" == "$domain" ]]; then
    return
  fi
  if [[ "$NODE_ADDRESS" == *."$domain" ]]; then
    prefix=${NODE_ADDRESS%."$domain"}
    if [[ "$prefix" != *.* ]]; then
      SING_BOX_TLS_SERVER_NAME=$NODE_ADDRESS
    fi
  fi
  return 0
}

install_lego() {
  local release_json tag version asset_name asset_url expected

  [[ -x "$ACME_BIN" ]] && return
  detect_arch
  info "正在查询 lego 最新版本"
  release_json=$(curl --retry 3 -fsSL \
    "https://api.github.com/repos/${LEGO_REPO}/releases/latest") || return 1
  tag=$(jq -r '.tag_name // empty' <<<"$release_json")
  version=${tag#v}
  asset_name="lego_v${version}_linux_${ARCH}.tar.gz"
  asset_url=$(jq -r --arg name "$asset_name" \
    '.assets[] | select(.name == $name) | .browser_download_url' <<<"$release_json")
  expected=$(jq -r --arg name "$asset_name" \
    '.assets[] | select(.name == $name) | .digest // empty' <<<"$release_json")
  expected=${expected#sha256:}
  [[ -n "$version" && -n "$asset_url" && "$expected" =~ ^[0-9a-fA-F]{64}$ ]] || return 1

  download "$asset_url" "$TMP_DIR/$asset_name"
  verify_sha256 "$TMP_DIR/$asset_name" "${expected,,}"
  tar -xzf "$TMP_DIR/$asset_name" -C "$TMP_DIR" lego
  install -d -m 0700 "$ACME_HOME" "$ACME_DATA_HOME"
  install -m 0755 "$TMP_DIR/lego" "$ACME_BIN"
  info "lego ${tag} 已安装"
}

run_lego() {
  local domain=$1 token_file=$2
  CF_DNS_API_TOKEN_FILE="$token_file" "$ACME_BIN" run \
    --accept-tos \
    --server letsencrypt \
    --dns cloudflare \
    --domains "$domain" \
    --domains "*.$domain" \
    --path "$ACME_DATA_HOME"
}

certificate_matches_hostname() {
  local result
  # Older OpenSSL x509 reports a mismatch in stdout but can still exit successfully.
  result=$(LC_ALL=C openssl x509 -in "$1" -noout -checkhost "$2" 2>/dev/null) || return 1
  [[ "$result" == "Hostname $2 does match certificate" ]]
}

# Preserve existing CN-only certificates even on OpenSSL versions that no longer match CN.
# This exception is for retaining the local legacy certificate, not for ACME or client verification.
legacy_self_signed_certificate_name() {
  local cert_file=$1 subject certificate_text
  subject=$(LC_ALL=C openssl x509 -in "$cert_file" -noout -subject -nameopt RFC2253) || return 1
  [[ "$subject" == "subject=CN=$SELF_SIGNED_TLS_SERVER_NAME" ]] || return 1
  certificate_text=$(LC_ALL=C openssl x509 -in "$cert_file" -noout -text) || return 1
  [[ "$certificate_text" != *'X509v3 Subject Alternative Name:'* ]]
}

self_signed_certificate_has_san() {
  LC_ALL=C openssl x509 -in "$1" -noout -text 2>/dev/null \
    | awk -v dns="DNS:$SELF_SIGNED_TLS_SERVER_NAME" '
        /X509v3 Subject Alternative Name:/ {
          if (getline > 0) {
            count = split($0, names, /[[:space:],]+/)
            for (i = 1; i <= count; i++) if (names[i] == dns) found = 1
          }
        }
        END { exit !found }
      '
}

validate_certificate_pair() {
  local domain=$1 cert_file=$2 key_file=$3
  openssl x509 -in "$cert_file" -noout -checkend 0 >/dev/null || return 1
  certificate_matches_hostname "$cert_file" "$domain" || return 1
  certificate_matches_hostname "$cert_file" "wildcard-check.$domain" || return 1
  validate_certificate_key_pair "$cert_file" "$key_file"
}

validate_certificate_key_pair() {
  local cert_file=$1 key_file=$2 cert_public_key key_public_key
  cert_public_key=$(openssl x509 -in "$cert_file" -pubkey -noout) || return 1
  key_public_key=$(openssl pkey -in "$key_file" -pubout 2>/dev/null) || return 1
  [[ -n "$cert_public_key" && "$cert_public_key" == "$key_public_key" ]]
}

generate_self_signed_certificate() {
  local cert_file=$1 key_file=$2
  openssl ecparam -name prime256v1 -genkey -noout -out "$key_file" || return 1
  openssl req -new -x509 -sha256 -days 3650 \
    -key "$key_file" -out "$cert_file" -subj "/CN=${SELF_SIGNED_TLS_SERVER_NAME}" \
    -config <(printf '[req]\ndistinguished_name=dn\nx509_extensions=tls\n[dn]\n[tls]\nsubjectAltName=DNS:%s\n' \
      "$SELF_SIGNED_TLS_SERVER_NAME") || return 1
  openssl x509 -in "$cert_file" -noout -checkend 0 >/dev/null \
    && certificate_matches_hostname "$cert_file" "$SELF_SIGNED_TLS_SERVER_NAME" \
    && self_signed_certificate_has_san "$cert_file" \
    && validate_certificate_key_pair "$cert_file" "$key_file"
}

certificate_snapshot_files() {
  local file
  for file in "$@"; do
    if [[ -e "$file" || -L "$file" ]]; then
      cp -a -- "$file" "$cert_stage/file-${#cert_files[@]}" || return 1
    fi
    cert_files+=("$file")
  done
}

certificate_disable_timer() {
  local state=$1
  shift
  if [[ "$state" == enabled-runtime ]]; then set -- --runtime "$@"; fi
  systemctl disable "$@" "$ACME_TIMER"
}

certificate_snapshot_timer() {
  timer_enable_state=$(systemctl is-enabled "$ACME_TIMER" 2>/dev/null) || true
  case "$timer_enable_state" in
    ''|not-found|disabled|enabled|enabled-runtime) ;;
    *) error "无法安全修改自动续期定时器（状态：$timer_enable_state）。"; return 1 ;;
  esac
  if systemctl is-active --quiet "$ACME_TIMER"; then timer_active=1; fi
}

certificate_restore_timer() {
  local failed=0
  if (( timer_units_changed )); then
    systemctl daemon-reload || failed=1
  fi
  case "$timer_enable_state" in
    enabled) systemctl enable "$ACME_TIMER" || failed=1 ;;
    enabled-runtime) systemctl enable --runtime "$ACME_TIMER" || failed=1 ;;
  esac
  if (( timer_active )); then systemctl start "$ACME_TIMER" || failed=1; fi
  return "$failed"
}

certificate_restart_cores() {
  if (( cert_restart_xray )); then
    cert_touched_xray=1
    restart_node_warp_services "$XRAY_SERVICE" ${cert_active_tunnels[@]+"${cert_active_tunnels[@]}"} || return 1
  fi
  if (( cert_restart_sing )); then
    cert_touched_sing=1
    restart_node_warp_services "$SING_BOX_SERVICE" || return 1
  fi
}

certificate_plan_restart() {
  local home=$1 service=$2 tunnel
  if systemctl is-active --quiet "$service"; then
    require_no_pending_changes "$home" || return 1
    if [[ "$service" == "$XRAY_SERVICE" ]]; then
      cert_restart_xray=1
      for tunnel in "$CLOUDFLARED_SERVICE" "$CLOUDFLARED_NAMED_SERVICE"; do
        if systemctl is-active --quiet "$tunnel"; then cert_active_tunnels+=("$tunnel"); fi
      done
    else
      cert_restart_sing=1
    fi
  fi
}

# The caller owns both core locks. Operations and EXIT recovery never reacquire them.
# shellcheck disable=SC2030 # Transaction callbacks see these subshell locals via dynamic scope.
certificate_transaction() (
  local cert_stage cert_committed=0 cert_restore_files=0
  local timer_touched=0 timer_units_changed=0 timer_active=0 timer_enable_state=''
  local cert_restart_xray=0 cert_restart_sing=0 cert_touched_xray=0 cert_touched_sing=0
  local -a cert_files=() cert_active_tunnels=()
  cert_stage=$(mktemp -d "${RAINBOW_HOME%/*}/.rainbow-cert.XXXXXX") || return 1
  # shellcheck disable=SC2329 # Invoked by EXIT trap.
  cleanup_certificate_transaction() {
    local index file backup failed=0
    trap '' HUP INT TERM
    if (( ! cert_committed )); then
      if (( timer_touched )); then
        if systemctl is-active --quiet "$ACME_TIMER"; then systemctl stop "$ACME_TIMER" || failed=1; fi
        if (( timer_units_changed )); then
          local current_timer_enable_state
          current_timer_enable_state=$(systemctl is-enabled "$ACME_TIMER" 2>/dev/null) || true
          if [[ "$current_timer_enable_state" == enabled* ]]; then
            certificate_disable_timer "$current_timer_enable_state" || failed=1
          fi
        fi
      fi
      if (( cert_restore_files )); then
        for index in "${!cert_files[@]}"; do
          file=${cert_files[index]}
          backup="$cert_stage/file-$index"
          rm -rf -- "$file" || { failed=1; continue; }
          if [[ -e "$backup" || -L "$backup" ]]; then
            cp -a -- "$backup" "$file" || failed=1
          fi
        done
      fi
      if (( cert_touched_xray )); then
        restart_node_warp_services "$XRAY_SERVICE" ${cert_active_tunnels[@]+"${cert_active_tunnels[@]}"} || failed=1
      fi
      if (( cert_touched_sing )); then restart_node_warp_services "$SING_BOX_SERVICE" || failed=1; fi
      if (( timer_touched )); then certificate_restore_timer || failed=1; fi
    fi
    if (( failed )); then
      error "证书操作回滚未完成。备份：$cert_stage"
    else
      rm -rf -- "$cert_stage"
    fi
  }
  trap cleanup_certificate_transaction EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM HUP
  "$@" || return 1
  cert_committed=1
)

# Match either path anywhere inside an inbound, including non-Rainbow TLS layouts.
# shellcheck disable=SC2016
readonly CERTIFICATE_REFERENCE_JQ='
  def references_certificate: any(.. | strings; . == $cert or . == $key);
'

certificate_referencing_inbounds() {
  local file=$1 cert_file=$2 key_file=$3
  if [[ ! -f "$file" ]]; then printf '[]\n'; return; fi
  jq -c --arg cert "$cert_file" --arg key "$key_file" "$CERTIFICATE_REFERENCE_JQ"'
    [.inbounds[]? | select(references_certificate)]
  ' "$file"
}

# Avoid invalidating staged links or certificate pins. Caller holds both core locks.
require_no_pending_certificate_references() {
  local home refs
  for home in "$XRAY_HOME" "$SING_BOX_HOME"; do
    refs=$(certificate_referencing_inbounds "$home/.pending-node/config.json" "$1" "$2") || return 1
    if [[ "$refs" != '[]' ]]; then
      error "暂存节点引用 $1；请先应用或丢弃暂存，再更新证书。"; return 1
    fi
  done
}

validate_pending_acme_hostname() {
  local engine=$1 candidate=$2 tag=$3 refs field hosts host uses_acme
  refs=$(certificate_referencing_inbounds "$candidate/config.json" "$ACME_TLS_CERT" "$ACME_TLS_KEY") || return 1
  uses_acme=$(jq -r --arg tag "$tag" 'any(.[]; .tag == $tag)' <<< "$refs") || return 1
  [[ "$uses_acme" == true ]] || return 0
  field=服务域名
  [[ "$engine" != sing-box ]] || field='TLS SNI'
  hosts=$(awk -v field="$field：" 'index($0, field) == 1 {print substr($0, length(field) + 1)}' "$candidate/client.txt") || return 1
  [[ -n "$hosts" ]] || return 1
  openssl x509 -in "$ACME_TLS_CERT" -noout -checkend 0 >/dev/null && validate_certificate_key_pair "$ACME_TLS_CERT" "$ACME_TLS_KEY" || return 1
  while IFS= read -r host; do
    [[ -n "$host" ]] && certificate_matches_hostname "$ACME_TLS_CERT" "$host" || return 1
  done <<< "$hosts"
}

install_tls_certificate() {
  local source_cert=$1 source_key=$2 target_cert=$3 target_key=$4 refs home service
  [[ -s "$source_cert" && -s "$source_key" ]] || return 1
  require_no_pending_certificate_references "$target_cert" "$target_key" || return 1
  for home in "$XRAY_HOME" "$SING_BOX_HOME"; do
    refs=$(certificate_referencing_inbounds "$home/config.json" "$target_cert" "$target_key") || return 1
    [[ "$refs" != '[]' ]] || continue
    service=$XRAY_SERVICE
    [[ "$home" != "$SING_BOX_HOME" ]] || service=$SING_BOX_SERVICE
    certificate_plan_restart "$home" "$service" || return 1
  done
  certificate_snapshot_files "$target_cert" "$target_key" || return 1
  cert_restore_files=1
  install -d -m 0700 "$(dirname "$target_cert")" \
    && install -m 0644 "$source_cert" "$target_cert" \
    && install -m 0600 "$source_key" "$target_key" \
    && certificate_restart_cores
}

deploy_acme_certificate() {
  local domain=$1 source_cert source_key staged_cert staged_key
  source_cert="$ACME_DATA_HOME/certificates/${domain}.crt"
  source_key="$ACME_DATA_HOME/certificates/${domain}.key"
  staged_cert="$TMP_DIR/tls-cert.pem"
  staged_key="$TMP_DIR/tls-key.pem"

  [[ -s "$source_cert" && -s "$source_key" ]] || return 1
  install -m 0644 "$source_cert" "$staged_cert" || return 1
  install -m 0600 "$source_key" "$staged_key" || return 1
  validate_certificate_pair "$domain" "$staged_cert" "$staged_key" || return 1
  install_tls_certificate "$staged_cert" "$staged_key" "$ACME_TLS_CERT" "$ACME_TLS_KEY"
}

install_acme_timer() {
  install -m 0644 /dev/null "$RAINBOW_SYSTEMD_DIR/${ACME_SERVICE}.service" || return 1
  cat > "$RAINBOW_SYSTEMD_DIR/${ACME_SERVICE}.service" <<EOF || return 1
[Unit]
Description=Rainbow ACME certificate renewal
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=$RAINBOW_BIN acme-renew
EOF

  install -m 0644 /dev/null "$RAINBOW_SYSTEMD_DIR/${ACME_TIMER}" || return 1
  cat > "$RAINBOW_SYSTEMD_DIR/${ACME_TIMER}" <<EOF || return 1
[Unit]
Description=Daily Rainbow ACME certificate renewal check

[Timer]
OnCalendar=daily
RandomizedDelaySec=6h
Persistent=true

[Install]
WantedBy=timers.target
EOF

  systemctl daemon-reload && systemctl enable --now "$ACME_TIMER"
}

apply_acme_install() {
  local command_name domain=$1 token_file=$2
  for command_name in openssl tar; do
    command -v "$command_name" >/dev/null 2>&1 || {
      printf '申请 ACME 证书需要 %s 命令。\n' "$command_name" >&2
      return 1
    }
  done
  printf '将申请包含 %s 和 *.%s 的证书。\n' "$domain" "$domain"

  certificate_snapshot_timer || return 1
  certificate_snapshot_files "$ACME_DATA_HOME" "$ACME_CF_TOKEN_FILE" "$TLS_DOMAIN_FILE" \
    "$RAINBOW_SYSTEMD_DIR/${ACME_SERVICE}.service" "$RAINBOW_SYSTEMD_DIR/${ACME_TIMER}" || return 1
  cert_restore_files=1
  install_lego || { error '安装 lego 失败。'; return 1; }
  run_lego "$domain" "$token_file" || { error 'ACME 证书签发失败。'; return 1; }
  deploy_acme_certificate "$domain" || { error '部署 ACME 证书失败。'; return 1; }
  install -d -m 0700 "$ACME_HOME" "$TLS_HOME" || return 1
  install -m 0600 "$token_file" "$ACME_CF_TOKEN_FILE" || return 1
  printf '%s\n' "$domain" > "$TLS_DOMAIN_FILE" || return 1
  chmod 0600 "$TLS_DOMAIN_FILE" || return 1
  timer_touched=1 timer_units_changed=1
  install_acme_timer || { error '自动续期定时器安装失败。'; return 1; }
}

install_acme_certificate_locked() {
  require_no_pending_certificate_references "$ACME_TLS_CERT" "$ACME_TLS_KEY" || return 1
  certificate_transaction apply_acme_install "$@" || return 1
  info "ACME 证书已安装：$ACME_TLS_CERT"
}

configure_acme_certificate() (
  local answer current_domain="" domain token token_file

  while true; do
    read -r -p '请输入根域名，例如 example.com：' domain || return 1
    domain=$(normalize_domain "$domain")
    valid_domain "$domain" && break
    printf '根域名格式错误。\n' >&2
  done
  lock_both_cores || return 1
  if [[ -s "$TLS_DOMAIN_FILE" ]]; then
    IFS= read -r current_domain < "$TLS_DOMAIN_FILE" || return 1
  fi
  if [[ -n "$current_domain" && "$current_domain" != "$domain" ]]; then
    printf '当前证书域名为 %s，替换后已有客户端需要更新 SNI。\n' "$current_domain"
    read -r -p '请输入 REPLACE 确认替换：' answer || return 1
    [[ "$answer" == "REPLACE" ]] || {
      printf '已取消证书替换。\n'
      return 1
    }
  fi
  read -r -s -p '请输入 Cloudflare API Token：' token || return 1
  printf '\n'
  [[ -n "$token" ]] || {
    printf 'Cloudflare API Token 不能为空。\n' >&2
    return 1
  }

  token_file="$TMP_DIR/cf-token"
  printf '%s' "$token" > "$token_file" || return 1
  chmod 0600 "$token_file" || return 1
  unset token
  install_acme_certificate_locked "$domain" "$token_file"
)

stage_acme_removal_config() {
  local engine=$1 home=$2 stage=$3 source types count refs
  source="$home/config.json"
  [[ -f "$source" ]] || { printf '[]\n'; return; }
  types=$(jq -c --arg cert "$ACME_TLS_CERT" --arg key "$ACME_TLS_KEY" \
    --arg engine "$engine" '
      [.inbounds[]?
        | if $engine == "xray" then
            select(.protocol == "vless" and
              (.tag == "rainbow-vless-ws" or .tag == "rainbow-vless-xhttp-h3") and
              any(.streamSettings.tlsSettings.certificates[]?;
                .certificateFile == $cert or .keyFile == $key))
            | .tag | sub("^rainbow-vless-"; "")
          else
            select((.type == "tuic" or .type == "anytls" or .type == "hysteria2")
              and .tag == ("rainbow-" + .type)
              and (.tls.certificate_path == $cert or .tls.key_path == $key)) | .type
          end]
    ' "$source") || return 1
  if [[ "$types" != '[]' ]]; then
    # The shared removal writers operate on tags; do not remove a second inbound with the same tag.
    count=$(jq --arg engine "$engine" --argjson types "$types" '
      (if $engine == "xray" then "rainbow-vless-" else "rainbow-" end) as $prefix
      | [.inbounds[]? | .tag as $tag | select(any($types[]; $tag == ($prefix + .)))] | length
    ' "$source") || return 1
    if [[ "$count" != "$(jq 'length' <<< "$types")" ]]; then
      error "$engine 的节点标签有歧义，无法安全移除 ACME 证书。"; return 1
    fi
    "write_${engine//-/_}_removal_config" "$source" "$stage" "$types" || return 1
  else
    cp -- "$source" "$stage" || return 1
  fi
  refs=$(certificate_referencing_inbounds "$stage" "$ACME_TLS_CERT" "$ACME_TLS_KEY") || return 1
  if [[ "$refs" != '[]' ]]; then
    error "$engine 中有自定义入站引用 ACME 证书或私钥；请先修改这些入站，再移除证书。"
    return 1
  fi
  if [[ "$engine" == xray ]]; then
    "$home/xray" run -test -config "$stage" >&2 || return 1
  else
    "$home/sing-box" check -c "$stage" >&2 || return 1
  fi
  printf '%s\n' "$types"
}

# shellcheck disable=SC2031 # Called inside certificate_transaction, using its transaction locals.
apply_acme_removal() {
  local xray_types sing_types type types engine home service file
  local xray_stage="$cert_stage/xray.json" sing_stage="$cert_stage/sing-box.json"
  local -a client_files=()

  require_no_pending_changes "$XRAY_HOME" && require_no_pending_changes "$SING_BOX_HOME" || return 1
  xray_types=$(stage_acme_removal_config xray "$XRAY_HOME" "$xray_stage") || return 1
  sing_types=$(stage_acme_removal_config sing-box "$SING_BOX_HOME" "$sing_stage") || return 1
  for engine in xray sing-box; do
    if [[ "$engine" == xray ]]; then
      home=$XRAY_HOME service=$XRAY_SERVICE types=$xray_types
    else
      home=$SING_BOX_HOME service=$SING_BOX_SERVICE types=$sing_types
    fi
    [[ "$types" != '[]' ]] || continue
    certificate_plan_restart "$home" "$service" || return 1
    certificate_snapshot_files "$home/config.json" "$home/client.txt" || return 1
    while IFS= read -r type; do
      client_files+=("$home/client-$type.txt")
      if [[ "$engine" == xray ]]; then client_files+=("$home/client-$type.enc"); fi
    done < <(jq -r '.[]' <<< "$types")
  done
  certificate_snapshot_files "$ACME_TLS_CERT" "$ACME_TLS_KEY" "$TLS_DOMAIN_FILE" \
    "$ACME_CF_TOKEN_FILE" "$ACME_DATA_HOME" ${client_files[@]+"${client_files[@]}"} || return 1
  certificate_snapshot_timer || return 1
  if [[ "$timer_enable_state" == enabled* ]] || (( timer_active )); then
    timer_touched=1
    if [[ "$timer_enable_state" == enabled* ]]; then
      certificate_disable_timer "$timer_enable_state" --now || return 1
    else
      systemctl stop "$ACME_TIMER" || return 1
    fi
  fi
  # A running renewal would own the core locks; queued invocations fail fast while we hold them.
  cert_restore_files=1
  if [[ "$xray_types" != '[]' ]]; then
    install -m 0600 "$xray_stage" "$XRAY_HOME/config.json" || return 1
  fi
  if [[ "$sing_types" != '[]' ]]; then
    install -m 0600 "$sing_stage" "$SING_BOX_HOME/config.json" || return 1
  fi
  certificate_restart_cores || return 1
  for file in ${client_files[@]+"${client_files[@]}"}; do rm -f -- "$file" || return 1; done
  [[ "$xray_types" == '[]' ]] || refresh_xray_client_info || return 1
  [[ "$sing_types" == '[]' ]] || refresh_sing_box_client_info || return 1
  rm -f -- "$ACME_TLS_CERT" "$ACME_TLS_KEY" "$TLS_DOMAIN_FILE" "$ACME_CF_TOKEN_FILE" \
    && rm -rf -- "$ACME_DATA_HOME"
}

remove_acme_certificate() (
  local answer assume_yes=${1:-0}
  lock_both_cores || return 1
  if [[ ! -e "$ACME_TLS_CERT" && ! -e "$ACME_TLS_KEY" \
    && ! -e "$TLS_DOMAIN_FILE" && ! -e "$ACME_CF_TOKEN_FILE" ]]; then
    printf '当前没有 ACME 证书。\n'
    return
  fi
  if [[ "$assume_yes" != "1" ]]; then
    read -r -p '请输入 REMOVE 确认移除当前 ACME 证书：' answer || return 1
    [[ "$answer" == REMOVE ]] || { printf '已取消移除。\n'; return 1; }
  fi
  if ! certificate_transaction apply_acme_removal; then
    error '未能移除 ACME 证书。'; return 1
  fi
  info 'ACME 证书及依赖此证书的节点已移除'
)

apply_acme_renewal() {
  local domain source
  [[ -x "$ACME_BIN" && -s "$ACME_CF_TOKEN_FILE" && -s "$TLS_DOMAIN_FILE" ]] || return 1
  IFS= read -r domain < "$TLS_DOMAIN_FILE" || return 1
  valid_domain "$domain" || return 1
  require_no_pending_certificate_references "$ACME_TLS_CERT" "$ACME_TLS_KEY" || return 1
  certificate_snapshot_files "$ACME_DATA_HOME" || return 1
  cert_restore_files=1
  run_lego "$domain" "$ACME_CF_TOKEN_FILE" || return 1
  source="$ACME_DATA_HOME/certificates/$domain"
  if cmp -s "$source.crt" "$ACME_TLS_CERT" && cmp -s "$source.key" "$ACME_TLS_KEY"; then
    info 'ACME 证书暂不需要续期'
    return
  fi
  deploy_acme_certificate "$domain" || return 1
  info 'ACME 证书已续期并部署'
}

renew_acme_certificate() (
  lock_both_cores || return 1
  certificate_transaction apply_acme_renewal
)

manage_tls_certificates() {
  local choice
  while true; do
    clear_screen
    show_header '证书管理'
    printf '%s\n' \
      '1) 申请/重新配置 ACME 证书' \
      '2) 移除当前 ACME 证书' \
      '0) 返回' \
      ''
    read -r -p '请输入 [0/1/2]：' choice
    case "$choice" in
      1) configure_acme_certificate || true; pause_menu ;;
      2) remove_acme_certificate || true; pause_menu ;;
      0) return ;;
      *) printf '无效选项，请输入 0、1 或 2。\n' >&2 ;;
    esac
  done
}

sing_box_version_at_least() {
  local major minor required_minor=$1 version
  version=$("$SING_BOX_HOME/sing-box" version | awk 'NR == 1 {print $3}')
  [[ "$version" =~ ^([0-9]+)[.]([0-9]+) ]] || return 1
  major=${BASH_REMATCH[1]}
  minor=${BASH_REMATCH[2]}
  ((major > 1 || (major == 1 && minor >= required_minor)))
}

# Used only from initialization or node setup with both core locks already held.
ensure_self_signed_certificate() {
  local cert_file="$TMP_DIR/sing-box-cert.pem" key_file="$TMP_DIR/sing-box-key.pem" home refs

  valid_self_signed_certificate && return
  for home in "$XRAY_HOME" "$SING_BOX_HOME"; do
    refs=$(certificate_referencing_inbounds "$home/config.json" "$SELF_SIGNED_TLS_CERT" "$SELF_SIGNED_TLS_KEY") || return 1
    if [[ "$refs" != '[]' ]]; then
      error '已有节点引用此自签证书；请手动恢复原证书或安排更换并更新客户端信任及 HY2 pin。'
      return 1
    fi
  done
  generate_self_signed_certificate "$cert_file" "$key_file" || return 1
  certificate_transaction install_tls_certificate "$cert_file" "$key_file" \
    "$SELF_SIGNED_TLS_CERT" "$SELF_SIGNED_TLS_KEY" || return 1
  info "已生成 sing-box 自签名 TLS 证书"
}

read_sing_box_node_details() {
  read_node_port "$SING_BOX_HOME" "$SING_NODE_TYPE" || return
  read_node_address "$SING_BOX_HOME"
}

resolve_sing_box_cli_node_details() {
  if [[ -z "$NODE_PORT" ]]; then
    NODE_PORT=$(random_high_port "$SING_BOX_HOME" "$SING_NODE_TYPE") || {
      printf '未找到可用的随机端口。\n' >&2
      return 1
    }
    printf '已选择随机端口：%s\n' "$NODE_PORT"
  elif ! check_node_port "$SING_BOX_HOME" "$SING_NODE_TYPE" "$NODE_PORT"; then
    printf '端口 %s 不可用。\n' "$NODE_PORT" >&2
    return 1
  fi

  if [[ -z "$NODE_ADDRESS" ]]; then
    NODE_ADDRESS=$(default_direct_share_address "$SING_BOX_HOME") || {
      printf '无法检测节点连接地址，请使用 --address 指定域名或 IP 地址。\n' >&2
      return 1
    }
  fi
}

# shellcheck disable=SC2016
write_sing_box_node_config() (
  umask 077
  local current_config=$1 config_file=$2 tag="rainbow-${SING_NODE_TYPE}" listen
  local direct_user="rainbow-${SING_NODE_TYPE}" warp_user="rainbow-${SING_NODE_TYPE}-warp"

  listen=$(managed_ingress_listen "$SING_BOX_HOME") || return 1
  jq_warp --arg engine sing-box \
    --arg listen "$listen" \
    --arg type "$SING_NODE_TYPE" \
    --arg tag "$tag" \
    --arg direct_user "$direct_user" \
    --arg warp_user "$warp_user" \
    --arg warp_mode "$WARP_MODE" \
    --argjson port "${NODE_PORT:-0}" \
    --rawfile uuid <(printf '%s' "${SING_NODE_UUID:-}") \
    --rawfile warp_uuid <(printf '%s' "${SING_NODE_WARP_UUID:-}") \
    --rawfile password <(printf '%s' "$SING_NODE_PASSWORD") \
    --rawfile warp_password <(printf '%s' "${SING_NODE_WARP_PASSWORD:-}") \
    --arg certificate_path "$SING_BOX_TLS_CERT" \
    --arg key_path "$SING_BOX_TLS_KEY" \
    "$WARP_CSV_JQ $NODE_WARP_JQ"'
      def user($name; $uuid; $password):
        {name: $name, password: $password}
        + if $type == "tuic" then {uuid: $uuid} else {} end;
      def selected_user:
        user(if $warp_mode == "direct" then $direct_user else $warp_user end; $uuid; $password);
      def node_users:
        if $warp_mode == "both" then
          [user($direct_user; $uuid; $password), user($warp_user; $warp_uuid; $warp_password)]
        else [selected_user] end;

      .inbounds = (
        ((.inbounds // []) | map(select(.tag != $tag))) + [
          ({
            type: $type,
            tag: $tag,
            listen: $listen,
            listen_port: $port,
            users: node_users,
            tls: ({
              enabled: true,
              certificate_path: $certificate_path,
              key_path: $key_path
            } + if $type == "tuic" then {alpn: ["h3"]} else {} end)
          } + if $type == "tuic" then {
            congestion_control: "bbr",
            zero_rtt_handshake: false
          } else {} end)
        ])
      | replacement_rules($tag; $warp_mode; false; (if $warp_mode == "direct" then $direct_user else $warp_user end))
      | if $warp_mode == "direct" then without_unused_warp
        else with_warp('"$SING_BOX_WARP_ENDPOINT"')
          | if egress($tag; $warp_user) == "warp" then . else error("Cannot confirm the WARP account route") end
        end
    ' "$current_config" > "$config_file"
)

write_sing_box_client_block() {
  local client_file=$1 uuid=$2 password=$3 label=$4 encoded_label uri host=$NODE_ADDRESS

  [[ "$host" != *:* ]] || host="[$host]"
  encoded_label=$(jq -rn --arg value "$label" '$value | @uri') || return 1

  case "$SING_NODE_TYPE" in
    tuic)
      uri="tuic://${uuid}:${password}@${host}:${NODE_PORT}?congestion_control=bbr&alpn=h3&sni=${SING_BOX_TLS_SERVER_NAME}&udp_relay_mode=native"
      ;;
    anytls)
      uri="anytls://${password}@${host}:${NODE_PORT}/?sni=${SING_BOX_TLS_SERVER_NAME}"
      ;;
    hysteria2)
      uri="hysteria2://${password}@${host}:${NODE_PORT}/?sni=${SING_BOX_TLS_SERVER_NAME}"
      if [[ "$SING_BOX_TLS_IS_PUBLIC" != "1" ]]; then
        uri+="&insecure=1&pinSHA256=${SING_BOX_CERT_SHA256}"
      fi
      ;;
    *) return 1 ;;
  esac
  uri+="#${encoded_label}"

  printf '%s\n' \
    "类型：$label" \
    "地址：$NODE_ADDRESS" \
    "端口：$NODE_PORT" \
    "TLS SNI：$SING_BOX_TLS_SERVER_NAME" \
    "UUID：${uuid:--}" \
    "密码：$password" \
    "分享链接：$uri" >> "$client_file"
}

save_sing_box_client_info() {
  local client_file=$1 label prefix

  prefix=$(get_node_prefix) || return 1
  case "$SING_NODE_TYPE" in
    tuic) label="${prefix}-TUIC" ;;
    anytls) label="${prefix}-AnyTLS" ;;
    hysteria2) label="${prefix}-HY2" ;;
  esac
  install -m 0600 /dev/null "$client_file" || return 1
  case "$WARP_MODE" in
    direct)
      write_sing_box_client_block "$client_file" "$SING_NODE_UUID" \
        "$SING_NODE_PASSWORD" "$label" || return 1
      ;;
    both)
      write_sing_box_client_block "$client_file" "$SING_NODE_UUID" \
        "$SING_NODE_PASSWORD" "$label" || return 1
      printf '\n' >> "$client_file" || return 1
      write_sing_box_client_block "$client_file" "$SING_NODE_WARP_UUID" \
        "$SING_NODE_WARP_PASSWORD" "${label}-WARP" || return 1
      ;;
    warp)
      write_sing_box_client_block "$client_file" "$SING_NODE_UUID" \
        "$SING_NODE_PASSWORD" "${label}-WARP" || return 1
      ;;
    *) return 1 ;;
  esac
}

refresh_sing_box_client_info() {
  publish_client_snapshot sing-box "$SING_BOX_HOME"
}

setup_sing_box_node() (
  local candidate command_name config_file
  local service_file="$RAINBOW_SYSTEMD_DIR/${SING_BOX_SERVICE}.service"

  if [[ ! -x "$SING_BOX_HOME/sing-box" || ! -f "$SING_BOX_HOME/config.json" \
    || ! -f "$service_file" ]] \
    || ! grep -qx \
      "ExecStart=$SING_BOX_HOME/sing-box run -c $SING_BOX_HOME/config.json" "$service_file"; then
    printf '请先通过 Rainbow 安装 sing-box。\n' >&2
    return 1
  fi
  lock_both_cores || return 1
  require_no_pending_changes "$SING_BOX_HOME" || return 1
  candidate=$(mktemp -d "$SING_BOX_HOME/.node-candidate.XXXXXX") || return 1
  trap 'rm -rf -- "$candidate"' EXIT
  config_file="$candidate/config.json"
  for command_name in openssl ss; do
    command -v "$command_name" >/dev/null 2>&1 || {
      printf '搭建 sing-box 节点需要 %s 命令。\n' "$command_name" >&2
      return 1
    }
  done
  if [[ "$SING_NODE_TYPE" == "anytls" ]] && ! sing_box_version_at_least 12; then
    printf 'AnyTLS 需要 sing-box 1.12.0 或更高版本。\n' >&2
    return 1
  fi
  if [[ "$SING_NODE_TYPE" == "hysteria2" ]] && ! sing_box_version_at_least 5; then
    printf 'Hysteria2 需要 sing-box 1.5.0 或更高版本。\n' >&2
    return 1
  fi
  if [[ "${CLI_MODE:-0}" != "1" ]]; then
    select_warp_mode || return
  fi
  if [[ "$WARP_MODE" != "direct" ]]; then
    if ! sing_box_version_at_least 11; then
      printf 'WARP 需要 sing-box 1.11.0 或更高版本。\n' >&2
      return 1
    fi
    command -v getent >/dev/null 2>&1 || {
      printf '搭建 sing-box WARP 节点需要 getent 命令。\n' >&2
      return 1
    }
    ensure_warp_profile || {
      printf 'WARP 配置失败，原配置未修改。\n' >&2
      return 1
    }
    detect_warp_domain_strategy
    resolve_warp_endpoint || {
      printf 'WARP Endpoint 解析失败，原配置未修改。\n' >&2
      return 1
    }
  fi

  if [[ "${CLI_MODE:-0}" == "1" ]]; then
    resolve_sing_box_cli_node_details || return
  else
    read_sing_box_node_details || return
  fi
  ensure_self_signed_certificate || {
    printf '生成 sing-box TLS 证书失败。\n' >&2
    return 1
  }
  select_sing_box_certificate || return 1
  SING_BOX_CERT_SHA256=""
  if [[ "$SING_NODE_TYPE" == "hysteria2" && "$SING_BOX_TLS_IS_PUBLIC" != "1" ]]; then
    SING_BOX_CERT_SHA256=$(openssl x509 -in "$SING_BOX_TLS_CERT" -noout -fingerprint -sha256) || {
      printf '读取 TLS 证书指纹失败。\n' >&2
      return 1
    }
    SING_BOX_CERT_SHA256=${SING_BOX_CERT_SHA256#*=}
  fi
  SING_NODE_PASSWORD=$(random_hex 16) || return 1
  SING_NODE_WARP_PASSWORD=""
  if [[ "$WARP_MODE" == "both" ]]; then
    SING_NODE_WARP_PASSWORD=$(random_hex 16) || return 1
  fi
  SING_NODE_UUID=""
  SING_NODE_WARP_UUID=""
  if [[ "$SING_NODE_TYPE" == "tuic" ]]; then
    SING_NODE_UUID=$("$SING_BOX_HOME/sing-box" generate uuid) || {
      printf '生成 TUIC UUID 失败。\n' >&2
      return 1
    }
    if [[ "$WARP_MODE" == "both" ]]; then
      SING_NODE_WARP_UUID=$("$SING_BOX_HOME/sing-box" generate uuid) || {
        printf '生成 TUIC WARP UUID 失败。\n' >&2
        return 1
      }
    fi
  fi

  write_sing_box_node_config "$SING_BOX_HOME/config.json" "$config_file" || return 1
  validate_core_candidate sing-box "$SING_BOX_HOME" "$config_file" || {
    error 'sing-box 配置验证失败，原配置未修改。'; return 1;
  }
  printf '%s\n' "$SING_NODE_TYPE" > "$candidate/type" || return 1
  save_sing_box_client_info "$candidate/client.txt" || return 1
  if [[ "${CLI_MODE:-0}" != 1 ]] && ! confirm_service_restart 'sing-box'; then
    defer_node_candidate "$SING_BOX_HOME" "$candidate"
    return
  fi
  apply_node_candidate sing-box "$SING_BOX_HOME" "$SING_BOX_SERVICE" "$candidate" || return 1
  report_node_applied sing-box "$SING_BOX_HOME" "$SING_NODE_TYPE"
)

manage_sing_box_nodes() {
  local choice

  while true; do
    clear_screen
    show_header 'sing-box 节点'
    printf '%s\n' \
      '请选择 sing-box 节点类型：' \
      '1) TUIC' \
      '2) AnyTLS' \
      '3) Hysteria2' \
      '0) 返回' \
      ''
    read -r -p '请输入 [0/1/2/3]：' choice
    case "$choice" in
      1) SING_NODE_TYPE="tuic"; setup_sing_box_node || true; pause_menu ;;
      2) SING_NODE_TYPE="anytls"; setup_sing_box_node || true; pause_menu ;;
      3) SING_NODE_TYPE="hysteria2"; setup_sing_box_node || true; pause_menu ;;
      0) return ;;
      *) printf '无效选项，请输入 0、1、2 或 3。\n' >&2 ;;
    esac
  done
}

init_temp_dir() {
  TMP_DIR=$(mktemp -d /tmp/rainbow.XXXXXX) || die '无法创建 Rainbow 临时目录。'
  readonly TMP_DIR
  trap 'rm -rf "$TMP_DIR"' EXIT
}

prepare_rainbow() {
  require_root
  require_commands
  init_temp_dir

  if [[ "$0" -ef "$RAINBOW_BIN" ]]; then
    valid_installed_rainbow_command || die "rb 已安装路径不安全：$RAINBOW_BIN"
    if [[ -x "$ACME_BIN" ]] && rainbow_is_initialized && valid_self_signed_certificate; then return 0; fi
  fi
  (
    lock_both_cores || return 1
    install_rainbow_command || return 1
    install -d -m 0700 "$RAINBOW_HOME" || return 1
    ensure_self_signed_certificate || die "初始化自签证书失败"
    rainbow_is_initialized || initialize_rainbow
    [[ -x "$ACME_BIN" ]] || install_lego || die "初始化 lego 失败"
  )
}

show_prefix_cli_help() {
  cat <<'EOF'
用法：
  rb prefix set <前缀>
  rb prefix show
  rb prefix remove
EOF
}

prefix_cli_error() {
  error "$1"
  printf '请使用 rb prefix --help 查看用法。\n' >&2
  return 2
}

run_prefix_command() {
  local command=${1:-}

  case "$command" in
    set)
      [[ $# -eq 2 ]] || { prefix_cli_error 'set 需要一个节点前缀。'; return; }
      require_root
      save_node_prefix "$2" \
        || { prefix_cli_error '节点前缀长度必须为 1 到 64 个字符，且不能包含控制字符。'; return; }
      info "节点前缀已设置为：$2"
      ;;
    show)
      [[ $# -eq 1 ]] || { prefix_cli_error 'show 不支持额外参数。'; return; }
      if [[ ${EUID} -eq 0 ]]; then require_root; fi
      printf '%s\n' "$(get_node_prefix)"
      ;;
    remove)
      [[ $# -eq 1 ]] || { prefix_cli_error 'remove 不支持额外参数。'; return; }
      require_root
      rm -f "$NODE_PREFIX_FILE"
      info "节点前缀已恢复为主机名：$(hostname)"
      ;;
    -h | --help | help) show_prefix_cli_help ;;
    '') prefix_cli_error '缺少 prefix 子命令。' ;;
    *) prefix_cli_error "未知 prefix 子命令：$command" ;;
  esac
}

show_xray_cli_help() {
  cat <<'EOF'
用法：
  rb xray list
  rb xray ip-mode [dual|ipv4|ipv6 [--bind <本机IP>] [--yes]]
  rb xray add <xhttp|xhttp-h3|tcp|cdn|tunnel> [选项]

选项：
  --port <端口>                  省略时随机生成
  --domain <完整域名>           XHTTP-H3、CDN 和固定 Tunnel 的服务域名
  --address <IP或域名>          优选连接地址，省略时使用服务器域名
  --warp <direct|both|warp>      替换指定出站并保留另一出站；both 替换两者
                                按实际路由选择要替换的账号；出站重复或无法确认时拒绝单独替换
  --sni <域名>                  REALITY 伪装域名，省略时按地区自动选择
  --path <路径>                 XHTTP、CDN 或 Tunnel 路径，省略时随机生成
  --token <Token>               Cloudflare Tunnel Token；省略时创建临时隧道
  -h, --help                    显示帮助

REALITY 内置伪装域名：新加坡 mirror.sg.gs，美国 www.stanford.edu，其他 www.kernel.org
XHTTP-H3 直连需要有效的 ACME 证书、DNS only 域名和 UDP 端口放行，不自动回退 H2。
EOF
}

xray_cli_error() {
  error "$1"
  printf '请使用 rb xray --help 查看用法。\n' >&2
  return 2
}

parse_xray_add_options() {
  CLI_MODE=1
  WARP_MODE="direct"
  NODE_PORT=""
  NODE_ADDRESS=""
  NODE_SERVER_NAME=""
  NODE_PATH=""
  NODE_TUNNEL_TOKEN=""
  XRAY_CLI_SNI=""

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --port | --domain | --address | --warp | --sni | --path | --token)
        [[ $# -ge 2 ]] || { xray_cli_error "缺少 $1 参数。"; return; }
        case "$1" in
          --port) NODE_PORT=$2 ;;
          --domain) NODE_SERVER_NAME=$2 ;;
          --address) NODE_ADDRESS=$2 ;;
          --warp) WARP_MODE=$2 ;;
          --sni) XRAY_CLI_SNI=$2 ;;
          --path) NODE_PATH=$2 ;;
          --token) NODE_TUNNEL_TOKEN=$2 ;;
        esac
        shift 2
        ;;
      *) xray_cli_error "未知参数：$1"; return ;;
    esac
  done

  if [[ -n "$NODE_PORT" ]]; then
    [[ "$NODE_PORT" =~ ^[0-9]+$ && ${#NODE_PORT} -le 5 ]] \
      || { xray_cli_error '端口必须是 1 到 65535 之间的整数。'; return; }
    NODE_PORT=$((10#$NODE_PORT))
    ((NODE_PORT >= 1 && NODE_PORT <= 65535)) \
      || { xray_cli_error '端口必须是 1 到 65535 之间的整数。'; return; }
  fi
  [[ -z "$NODE_ADDRESS" ]] || valid_direct_share_address "$NODE_ADDRESS" \
    || { xray_cli_error '节点地址格式错误。'; return; }
  [[ "$WARP_MODE" =~ ^(direct|both|warp)$ ]] \
    || { xray_cli_error '--warp 仅支持 direct、both 或 warp。'; return; }
  [[ -z "$NODE_PATH" ]] || {
    [[ "$NODE_PATH" == /* ]] || NODE_PATH="/$NODE_PATH"
    [[ "$NODE_PATH" =~ ^/[A-Za-z0-9._~/-]*$ ]] \
      || { xray_cli_error '路径格式错误。'; return; }
  }
  case "$XRAY_CLI_TYPE" in
    xhttp-h3)
      [[ -z "$XRAY_CLI_SNI" && -z "$NODE_TUNNEL_TOKEN" ]] \
        || { xray_cli_error 'XHTTP-H3 不支持 --sni 或 Tunnel Token。'; return; }
      valid_domain "$NODE_SERVER_NAME" \
        || { xray_cli_error 'XHTTP-H3 必须通过 --domain 指定证书覆盖的完整域名。'; return; }
      ;;
    xhttp)
      [[ -z "$NODE_SERVER_NAME" && -z "$NODE_TUNNEL_TOKEN" ]] \
        || { xray_cli_error 'XHTTP 不支持 --domain 或 Tunnel Token。'; return; }
      [[ -z "$XRAY_CLI_SNI" ]] || valid_domain "$XRAY_CLI_SNI" \
        || { xray_cli_error 'REALITY 伪装域名格式错误。'; return; }
      NODE_SERVER_NAME=$XRAY_CLI_SNI
      ;;
    tcp)
      [[ -z "$NODE_PATH" && -z "$NODE_SERVER_NAME" \
        && -z "$NODE_TUNNEL_TOKEN" ]] \
        || { xray_cli_error 'TCP 不支持路径、--domain 或 Tunnel Token。'; return; }
      [[ -z "$XRAY_CLI_SNI" ]] || valid_domain "$XRAY_CLI_SNI" \
        || { xray_cli_error 'REALITY 伪装域名格式错误。'; return; }
      NODE_SERVER_NAME=$XRAY_CLI_SNI
      ;;
    cdn)
      [[ -z "$XRAY_CLI_SNI" && -z "$NODE_TUNNEL_TOKEN" ]] \
        || { xray_cli_error 'CDN 不支持 --sni 或 Tunnel Token。'; return; }
      [[ -z "$NODE_PORT" ]] || valid_cf_https_port "$NODE_PORT" \
        || { xray_cli_error 'CDN 端口仅支持 443、2053、2083、2087、2096、8443。'; return; }
      valid_domain "$NODE_SERVER_NAME" \
        || { xray_cli_error 'CDN 必须通过 --domain 指定完整服务器域名。'; return; }
      [[ -z "$NODE_ADDRESS" ]] || valid_domain "$NODE_ADDRESS" \
        || { xray_cli_error 'CDN 优选地址必须是域名。'; return; }
      ;;
    tunnel)
      [[ -z "$XRAY_CLI_SNI" ]] \
        || { xray_cli_error 'Tunnel 不支持 --sni。'; return; }
      if [[ -n "$NODE_TUNNEL_TOKEN" ]]; then
        valid_domain "$NODE_SERVER_NAME" \
          || { xray_cli_error '固定 Tunnel 必须通过 --domain 指定完整服务器域名。'; return; }
        NODE_TYPE="ws-named-tunnel"
      elif [[ -n "$NODE_SERVER_NAME" ]]; then
        xray_cli_error '临时 Tunnel 不支持 --domain；固定 Tunnel 需提供 --token。'
        return
      fi
      [[ -z "$NODE_ADDRESS" ]] || valid_domain "$NODE_ADDRESS" \
        || { xray_cli_error 'Tunnel 优选地址必须是域名。'; return; }
      ;;
  esac
}

run_xray_command() {
  local command=${1:-}

  case "$command" in
    ip-mode) shift; run_ip_mode_command xray "$@" ;;
    list)
      [[ $# -eq 1 ]] || { xray_cli_error 'list 不支持额外参数。'; return; }
      require_root
      require_commands systemctl jq
      show_core_nodes xray
      ;;
    add)
      shift
      [[ $# -gt 0 ]] || { xray_cli_error '缺少 Xray 节点类型。'; return; }
      if [[ "$1" == "-h" || "$1" == "--help" ]]; then
        show_xray_cli_help
        return
      fi
      XRAY_CLI_TYPE=$1
      shift
      case "$XRAY_CLI_TYPE" in
        xhttp | xhttp-h3 | tcp) NODE_TYPE=$XRAY_CLI_TYPE ;;
        cdn) NODE_TYPE="ws" ;;
        tunnel) NODE_TYPE="ws-tunnel" ;;
        *) xray_cli_error "不支持的 Xray 节点类型：$XRAY_CLI_TYPE"; return ;;
      esac
      parse_xray_add_options "$@" || return
      prepare_rainbow
      setup_xray_node
      ;;
    -h | --help | help) show_xray_cli_help ;;
    '') xray_cli_error '缺少 Xray 子命令。' ;;
    *) xray_cli_error "未知 Xray 子命令：$command" ;;
  esac
}

show_sing_box_cli_help() {
  cat <<'EOF'
用法：
  rb sing-box list
  rb sing-box ip-mode [dual|ipv4|ipv6 [--bind <本机IP>] [--yes]]
  rb sing-box add <tuic|anytls|hysteria2> [选项]
  rb sing-box remove <tuic|anytls|hysteria2>... [--yes]

选项：
  --port <端口>                  省略时随机生成
  --address <IP或域名>          省略时自动检测公网 IPv4
  --warp <direct|both|warp>      默认 direct
  --yes                         删除时跳过确认
  -h, --help                    显示帮助
EOF
}

sing_box_cli_error() {
  error "$1"
  printf '请使用 rb sing-box --help 查看用法。\n' >&2
  return 2
}

parse_sing_box_add_options() {
  CLI_MODE=1
  WARP_MODE="direct"
  NODE_PORT=""
  NODE_ADDRESS=""

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --port)
        [[ $# -ge 2 ]] || { sing_box_cli_error '缺少 --port 参数。'; return; }
        NODE_PORT=$2
        shift 2
        ;;
      --address)
        [[ $# -ge 2 ]] || { sing_box_cli_error '缺少 --address 参数。'; return; }
        NODE_ADDRESS=$2
        shift 2
        ;;
      --warp)
        [[ $# -ge 2 ]] || { sing_box_cli_error '缺少 --warp 参数。'; return; }
        WARP_MODE=$2
        shift 2
        ;;
      *)
        sing_box_cli_error "未知参数：$1"
        return
        ;;
    esac
  done

  if [[ -n "$NODE_PORT" ]]; then
    [[ "$NODE_PORT" =~ ^[0-9]+$ && ${#NODE_PORT} -le 5 ]] \
      || { sing_box_cli_error '端口必须是 1 到 65535 之间的整数。'; return; }
    NODE_PORT=$((10#$NODE_PORT))
    ((NODE_PORT >= 1 && NODE_PORT <= 65535)) \
      || { sing_box_cli_error '端口必须是 1 到 65535 之间的整数。'; return; }
  fi
  [[ -z "$NODE_ADDRESS" ]] || valid_direct_share_address "$NODE_ADDRESS" \
    || { sing_box_cli_error '节点地址格式错误。'; return; }
  [[ "$WARP_MODE" =~ ^(direct|both|warp)$ ]] \
    || { sing_box_cli_error '--warp 仅支持 direct、both 或 warp。'; return; }
}

run_sing_box_remove_command() {
  local answer arg assume_yes=0 command_name index label requested=" "
  local requested_types="" tag type

  while [[ $# -gt 0 ]]; do
    arg=$1
    case "$arg" in
      --yes) assume_yes=1 ;;
      -h | --help) show_sing_box_cli_help; return ;;
      --*) sing_box_cli_error "未知参数：$arg"; return ;;
      *)
        [[ "$arg" =~ ^(tuic|anytls|hysteria2)$ ]] \
          || { sing_box_cli_error "不支持的 sing-box 节点类型：$arg"; return; }
        if [[ "$requested" != *" $arg "* ]]; then
          requested+="$arg "
          requested_types+="$arg "
        fi
        ;;
    esac
    shift
  done
  [[ -n "$requested_types" ]] \
    || { sing_box_cli_error '缺少 sing-box 节点类型。'; return; }

  require_root
  for command_name in install jq systemctl; do
    command -v "$command_name" >/dev/null 2>&1 || die "缺少依赖：${command_name}"
  done
  init_temp_dir
  if [[ ! -f "$SING_BOX_HOME/config.json" ]]; then
    warn '当前没有 sing-box 节点。'
    return
  fi
  jq -e 'type == "object"' "$SING_BOX_HOME/config.json" >/dev/null || {
    printf 'sing-box 配置格式错误，无法删除节点。\n' >&2
    return 1
  }
  REMOVE_NODE_ENGINES=()
  REMOVE_NODE_TYPES=()
  REMOVE_NODE_LABELS=()
  REMOVE_NODE_COUNT=0
  SELECTED_NODE_INDEXES=()
  SELECTED_NODE_COUNT=0
  for type in $requested_types; do
    case "$type" in
      tuic) label="TUIC" ;;
      anytls) label="AnyTLS" ;;
      hysteria2) label="Hysteria2" ;;
    esac
    tag="rainbow-${type}"
    if ! jq -e --arg tag "$tag" 'any(.inbounds[]?; .tag == $tag)' \
      "$SING_BOX_HOME/config.json" >/dev/null; then
      warn "当前没有 ${label} 节点。"
      continue
    fi
    add_removable_node "sing-box" "$type" "$label"
    SELECTED_NODE_INDEXES+=("$REMOVE_NODE_COUNT")
    SELECTED_NODE_COUNT=$((SELECTED_NODE_COUNT + 1))
  done
  ((SELECTED_NODE_COUNT > 0)) || return

  if [[ "$assume_yes" != "1" ]]; then
    printf '将删除 sing-box 节点：\n'
    for ((index = 0; index < REMOVE_NODE_COUNT; index++)); do
      printf '  - %s\n' "${REMOVE_NODE_LABELS[index]}"
    done
    printf '同一协议的直出和 WARP 节点会一起删除。\n'
    read -r -p '请输入 DELETE 确认删除：' answer || return 1
    [[ "$answer" == "DELETE" ]] || {
      printf '已取消删除。\n'
      return 1
    }
  fi

  remove_selected_nodes || return
  info "已删除 ${SELECTED_NODE_COUNT} 个 sing-box 节点"
}

run_sing_box_command() {
  local command=${1:-}

  case "$command" in
    ip-mode) shift; run_ip_mode_command sing-box "$@" ;;
    list)
      [[ $# -eq 1 ]] || { sing_box_cli_error 'list 不支持额外参数。'; return; }
      require_root
      require_commands systemctl jq
      show_core_nodes sing-box
      ;;
    add)
      shift
      [[ $# -gt 0 ]] || { sing_box_cli_error '缺少 sing-box 节点类型。'; return; }
      if [[ "$1" == "-h" || "$1" == "--help" ]]; then
        show_sing_box_cli_help
        return
      fi
      SING_NODE_TYPE=$1
      shift
      [[ "$SING_NODE_TYPE" =~ ^(tuic|anytls|hysteria2)$ ]] \
        || { sing_box_cli_error "不支持的 sing-box 节点类型：$SING_NODE_TYPE"; return; }
      parse_sing_box_add_options "$@" || return
      prepare_rainbow
      setup_sing_box_node
      ;;
    remove)
      shift
      run_sing_box_remove_command "$@"
      ;;
    -h | --help | help)
      show_sing_box_cli_help
      ;;
    '')
      sing_box_cli_error '缺少 sing-box 子命令。'
      ;;
    *)
      sing_box_cli_error "未知 sing-box 子命令：$command"
      ;;
  esac
}

show_certificate_cli_help() {
  cat <<'EOF'
用法：
  rb cert add --domain <根域名> --cfapitoken <Token>
  rb cert status
  rb cert remove [--yes]

选项：
  --domain     证书根域名，同时申请泛域名证书
  --cfapitoken Cloudflare API Token
  --yes       移除证书时跳过确认
  -h, --help  显示帮助
EOF
}

certificate_cli_error() {
  error "$1"
  printf '请使用 rb cert --help 查看用法。\n' >&2
  return 2
}

show_certificate_cli_status() {
  local acme_expires="-" acme_status="未配置" domain="-" self_expires="-"
  local self_status="未配置" timer_status="未运行"

  if valid_self_signed_certificate; then
    self_status="有效"
    if ! self_signed_certificate_has_san "$SELF_SIGNED_TLS_CERT"; then
      self_status="旧版 CN 证书（缺少 DNS SAN；不会自动更换）"
    fi
  elif [[ -e "$SELF_SIGNED_TLS_CERT" || -e "$SELF_SIGNED_TLS_KEY" ]]; then
    self_status="异常"
  fi
  if [[ -s "$SELF_SIGNED_TLS_CERT" ]]; then
    self_expires=$(openssl x509 -in "$SELF_SIGNED_TLS_CERT" -noout -enddate 2>/dev/null \
      | sed 's/^notAfter=//' || true)
    self_expires=${self_expires:--}
  fi

  [[ ! -s "$TLS_DOMAIN_FILE" ]] || IFS= read -r domain < "$TLS_DOMAIN_FILE"
  if valid_acme_certificate; then
    acme_status="有效"
  elif [[ -e "$ACME_TLS_CERT" || -e "$ACME_TLS_KEY" \
    || -e "$TLS_DOMAIN_FILE" ]]; then
    acme_status="异常"
  fi
  if [[ -s "$ACME_TLS_CERT" ]]; then
    acme_expires=$(openssl x509 -in "$ACME_TLS_CERT" -noout -enddate 2>/dev/null \
      | sed 's/^notAfter=//' || true)
    acme_expires=${acme_expires:--}
  fi
  systemctl is-active --quiet "$ACME_TIMER" && timer_status="运行中"

  printf '%s\n' \
    "自签证书：${self_status}" \
    "自签证书到期时间：${self_expires}" \
    "ACME 证书：${acme_status}" \
    "ACME 域名：${domain}" \
    "ACME 证书到期时间：${acme_expires}" \
    "自动续期：${timer_status}"
}

run_certificate_command() (
  local assume_yes=0 command=${1:-} command_name current_domain=""
  local domain="" token="" token_file
  shift || true

  case "$command" in
    add)
      while [[ $# -gt 0 ]]; do
        case "$1" in
          --domain)
            [[ $# -ge 2 ]] || { certificate_cli_error '缺少 --domain 参数。'; return; }
            domain=$2
            shift 2
            ;;
          --cfapitoken)
            [[ $# -ge 2 ]] || { certificate_cli_error '缺少 --cfapitoken 参数。'; return; }
            token=$2
            shift 2
            ;;
          -h | --help)
            show_certificate_cli_help
            return
            ;;
          *)
            certificate_cli_error "未知参数：$1"
            return
            ;;
        esac
      done
      domain=$(normalize_domain "$domain")
      valid_domain "$domain" \
        || { certificate_cli_error '--domain 必须是有效的根域名。'; return; }
      [[ -n "$token" ]] \
        || { certificate_cli_error '--cfapitoken 不能为空。'; return; }
      require_root
      require_commands
      init_temp_dir
      lock_both_cores || return 1
      [[ ! -s "$TLS_DOMAIN_FILE" ]] || IFS= read -r current_domain < "$TLS_DOMAIN_FILE" || return 1
      if [[ -n "$current_domain" && "$current_domain" != "$domain" ]]; then
        error "当前 ACME 证书域名为 ${current_domain}，请先执行 rb cert remove。"
        return 1
      fi
      token_file="$TMP_DIR/cf-token"
      printf '%s' "$token" > "$token_file" || return 1
      chmod 0600 "$token_file" || return 1
      unset token
      install_acme_certificate_locked "$domain" "$token_file"
      ;;
    status)
      if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
        show_certificate_cli_help
        return
      fi
      [[ $# -eq 0 ]] || { certificate_cli_error 'status 不支持额外参数。'; return; }
      require_root
      for command_name in openssl sed sha256sum systemctl; do
        command -v "$command_name" >/dev/null 2>&1 || die "缺少依赖：${command_name}"
      done
      show_certificate_cli_status
      ;;
    remove)
      while [[ $# -gt 0 ]]; do
        case "$1" in
          --yes) assume_yes=1 ;;
          -h | --help) show_certificate_cli_help; return ;;
          *) certificate_cli_error "未知参数：$1"; return ;;
        esac
        shift
      done
      require_root
      for command_name in install jq systemctl; do
        command -v "$command_name" >/dev/null 2>&1 || die "缺少依赖：${command_name}"
      done
      init_temp_dir
      remove_acme_certificate "$assume_yes"
      ;;
    -h | --help | help)
      show_certificate_cli_help
      ;;
    '')
      certificate_cli_error '缺少 cert 子命令。'
      ;;
    *)
      certificate_cli_error "未知 cert 子命令：$command"
      ;;
  esac
)

confirm_service_restart() {
  local name=$1 answer

  warn "重启 ${name} 会中断经过该服务的连接，包括使用它代理的 SSH。"
  read -r -p "是否立即重启 ${name}？[y/N]：" answer || return 1
  [[ "$answer" == "y" || "$answer" == "Y" ]]
}

restart_core_from_menu() (
  local engine=$1 home=$2 service=$3 name=$4 pending="$2/.pending-node" type tunnel answer
  local -a active_tunnels=()
  lock_both_cores || return 1
  if [[ -e "$pending" ]]; then
    IFS= read -r type < "$pending/type" || return 1
    warn "确认后将应用暂存的 ${name} 节点配置，并替换原有凭据和链接。"
    warn '重启将中断该内核连接；请勿通过该代理进行 SSH 操作。'
    read -r -p 'y 应用并重启，DISCARD 丢弃此次暂存，回车保留不动：' answer || return 0
    case "$answer" in
      y|Y) ;;
      DISCARD) rm -rf -- "$pending" || return 1; info '已丢弃暂存，运行配置未变。'; return 0 ;;
      *) info '已取消，暂存配置未修改。'; return 0 ;;
    esac
    apply_node_candidate "$engine" "$home" "$service" "$pending" || return 1
    report_node_applied "$engine" "$home" "$type"
    return
  fi
  validate_core_candidate "$engine" "$home" "$home/config.json" || {
    error "${name} 配置验证失败，未重启服务。"; return 1;
  }
  if ! confirm_service_restart "$name"; then info '已取消重启'; return 0; fi
  if [[ "$engine" == xray ]]; then
    for tunnel in "$CLOUDFLARED_SERVICE" "$CLOUDFLARED_NAMED_SERVICE"; do
      if systemctl is-active --quiet "$tunnel"; then active_tunnels+=("$tunnel"); fi
    done
  fi
  trap '' HUP
  if ! restart_node_warp_services "$service" ${active_tunnels[@]+"${active_tunnels[@]}"}; then
    error "${name} 重启失败，请检查 systemctl status ${service}。"
    return 1
  fi
  info "${name} 已重启"
  if [[ " ${active_tunnels[*]:-} " == *" $CLOUDFLARED_SERVICE "* ]]; then
    warn '临时隧道域名可能已变化，请重新导入最新分享链接。'
  fi
)

restart_tunnel_from_menu() (
  local service=$1 name=$2
  lock_core_config "$XRAY_HOME" || return 1
  if ! confirm_service_restart "$name"; then info '已取消重启'; return 0; fi
  if ! systemctl restart "$service" || ! systemctl is-active --quiet "$service"; then
    error "${name} 重启失败，请检查 systemctl status ${service}。"
    return 1
  fi
  info "${name} 已重启"
  if [[ "$service" == "$CLOUDFLARED_SERVICE" ]]; then
    warn '临时隧道域名可能已变化，请重新导入最新分享链接。'
    [[ ! -f "$XRAY_HOME/client-ws-tunnel.txt" ]] \
      || render_node_clients xray "$XRAY_HOME/client-ws-tunnel.txt" ws-tunnel
  fi
)

manage_service_restart() {
  local choice service name binary home engine

  while true; do
    clear_screen
    show_header '重启服务'
    printf '%s\n' \
      '1) 重启 Xray' \
      '2) 重启 sing-box' \
      '3) 重启 cloudflared（临时隧道）' \
      '4) 重启 cloudflared（固定隧道）' \
      '0) 返回' ''
    read -r -p '请输入 [0/1/2/3/4]：' choice || return 0
    home=""
    case "$choice" in
      1) service="$XRAY_SERVICE"; name="Xray"
         engine=xray; home=$XRAY_HOME; binary="$home/xray" ;;
      2) service="$SING_BOX_SERVICE"; name="sing-box"
         engine=sing-box; home=$SING_BOX_HOME; binary="$home/sing-box" ;;
      3) service="$CLOUDFLARED_SERVICE"; name="cloudflared（临时隧道）"
         binary="$CLOUDFLARED_BIN" ;;
      4) service="$CLOUDFLARED_NAMED_SERVICE"; name="cloudflared（固定隧道）"
         binary="$CLOUDFLARED_BIN" ;;
      0) return ;;
      *) printf '无效选项，请输入 0、1、2、3 或 4。\n' >&2; continue ;;
    esac
    if [[ ! -x "$binary" || ( -n "$home" && ! -f "$home/config.json" ) ]]; then
      error "未找到 ${name} 程序或配置，请先安装。"
      pause_menu
      continue
    fi
    if [[ -n "$home" ]]; then
      restart_core_from_menu "$engine" "$home" "$service" "$name" || true
    elif ! systemctl cat "$service" >/dev/null 2>&1; then
      error "未找到 ${name} 服务，请先搭建对应的 Tunnel 节点。"
    else
      restart_tunnel_from_menu "$service" "$name" || true
    fi
    pause_menu
  done
}

main() {
  prepare_rainbow

  while true; do
    clear_screen
    show_header '主菜单'
    show_installation_status
    select_action

    case "$ACTION" in
      uninstall) uninstall_rainbow && exit; pause_menu ;;
      show-nodes) show_all_nodes || pause_menu ;;
      remove-nodes) manage_node_removal || true; pause_menu ;;
      edit-node) manage_node_edit || true; pause_menu ;;
      xray-node) manage_xray_nodes ;;
      sing-box-node) manage_sing_box_nodes ;;
      tls) manage_tls_certificates ;;
      node-prefix) configure_node_prefix; pause_menu ;;
      restart-service) manage_service_restart ;;
      warp-switch) manage_node_warp || true; pause_menu ;;
      ip-mode) manage_ip_mode || true; pause_menu ;;
    esac
  done
}

run_command() {
  case "${1:-}" in
    --install)
      prepare_rainbow
      printf 'Rainbow 初始化安装完成，后续可直接运行 rb。\n'
      ;;
    sing-box)
      shift
      run_sing_box_command "$@"
      ;;
    xray)
      shift
      run_xray_command "$@"
      ;;
    list)
      [[ $# -eq 1 ]] || { error 'list 不支持额外参数。'; return 2; }
      require_root
      require_commands systemctl jq
      show_all_core_nodes
      ;;
    prefix)
      shift
      run_prefix_command "$@"
      ;;
    cert)
      shift
      run_certificate_command "$@"
      ;;
    acme-renew)
      require_root
      require_commands openssl sha256sum jq systemctl install
      init_temp_dir
      renew_acme_certificate
      ;;
    quick-tunnel-refresh)
      require_root
      require_commands jq install grep tail hostname
      refresh_quick_tunnel_client
      ;;
    *) main ;;
  esac
}

if [[ "${BASH_SOURCE[0]:-$0}" == "$0" ]]; then
  umask 077
  run_command "$@"
fi
