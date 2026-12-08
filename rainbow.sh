#!/usr/bin/env bash
# Rainbow — 简洁易用的个人代理节点一键部署脚本 (Xray + sing-box + gum)

set -Eeuo pipefail

# ==============================================================================
# 常量与路径
# ==============================================================================

readonly RAINBOW_REPO="linct96/rainbow"
readonly RAINBOW_URL="https://raw.githubusercontent.com/${RAINBOW_REPO}/main/rainbow.sh"
readonly GUM_VERSION="0.17.0"
readonly RAINBOW_BIN="${RAINBOW_BIN:-/usr/local/bin/rb}"
readonly RAINBOW_HOME="${RAINBOW_HOME:-/root/rainbow}"
readonly SYSTEMD_DIR="${RAINBOW_SYSTEMD_DIR:-/etc/systemd/system}"

readonly BIN_DIR="$RAINBOW_HOME/bin"
readonly NODES_FILE="$RAINBOW_HOME/nodes.json"
readonly NODE_PREFIX_FILE="$RAINBOW_HOME/prefix"
readonly XRAY_HOME="$RAINBOW_HOME/xray"
readonly XRAY_BIN="$XRAY_HOME/xray"
readonly XRAY_CONFIG="$XRAY_HOME/config.json"
readonly SING_BOX_HOME="$RAINBOW_HOME/sing-box"
readonly SING_BOX_BIN="$SING_BOX_HOME/sing-box"
readonly SING_BOX_CONFIG="$SING_BOX_HOME/config.json"
readonly WARP_HOME="$RAINBOW_HOME/warp"
readonly WGCF_BIN="$WARP_HOME/wgcf"
readonly WGCF_ACCOUNT="$WARP_HOME/wgcf-account.toml"
readonly WGCF_PROFILE="$WARP_HOME/wgcf-profile.conf"
readonly TLS_HOME="$RAINBOW_HOME/tls"
readonly SELF_CERT="$TLS_HOME/self-signed/cert.pem"
readonly SELF_KEY="$TLS_HOME/self-signed/key.pem"
readonly SELF_SNI="rainbow.local"
readonly ACME_CERT="$TLS_HOME/acme/cert.pem"
readonly ACME_KEY="$TLS_HOME/acme/key.pem"
readonly TLS_DOMAIN_FILE="$TLS_HOME/domain"
readonly ACME_HOME="$RAINBOW_HOME/acme"
readonly LEGO_BIN="$ACME_HOME/lego"
readonly ACME_DATA="$ACME_HOME/data"
readonly ACME_TOKEN_FILE="$ACME_HOME/cf-token"
readonly CF_HOME="$RAINBOW_HOME/cloudflared"
readonly CF_BIN="$CF_HOME/cloudflared"
readonly CF_QUICK_LOG="$CF_HOME/quick.log"
readonly CF_NAMED_TOKEN="$CF_HOME/named-token"

readonly XRAY_SERVICE="rainbow-xray"
readonly SING_BOX_SERVICE="rainbow-sing-box"
readonly CF_QUICK_SERVICE="rainbow-cloudflared-quick"
readonly CF_NAMED_SERVICE="rainbow-cloudflared-named"
readonly ACME_SERVICE="rainbow-acme"
readonly ACME_TIMER="rainbow-acme.timer"

export PATH="$BIN_DIR:$PATH"

PUBLIC_IPV4=""
PUBLIC_IPV6=""

# ==============================================================================
# UI 与基础工具
# ==============================================================================

ui_info()  { printf '\033[32m[INFO]\033[0m %s\n' "$*"; }
ui_warn()  { printf '\033[33m[WARN]\033[0m %s\n' "$*" >&2; }
ui_error() { printf '\033[31m[ERROR]\033[0m %s\n' "$*" >&2; }
die()      { ui_error "$*"; exit 1; }

ui_title() {
  clear 2>/dev/null || true
  gum style --foreground 212 --bold --margin "0 0 1 0" "Rainbow · $1"
}

ui_pause() {
  printf '\n'
  read -r -p "按 Enter 键返回..." _ || true
}

ui_choose() {
  local header=$1; shift
  gum choose --header "$header" --cursor.foreground 212 --selected.foreground 212 "$@"
}

ui_choose_multi() {
  local header=$1; shift
  gum choose --no-limit \
    --header "$header" \
    --cursor-prefix "[ ] " \
    --selected-prefix "[✓] " \
    --unselected-prefix "[ ] " \
    --cursor.foreground 212 \
    --selected.foreground 42 \
    "$@"
}

ui_input() {
  local -a args=()
  if [[ $1 == --password ]]; then
    args+=(--password)
    shift
  fi
  local prompt=$1 default=${2:-} placeholder=${3:-} value
  args+=(--prompt "$prompt " --prompt.foreground 212)
  [[ -n "$default" ]] && args+=(--value "$default")
  [[ -n "$placeholder" ]] && args+=(--placeholder "$placeholder")
  value=$(gum input "${args[@]}") || return
  trim_whitespace "$value" && printf '\n'
}

ui_confirm() {
  local prompt=$1 default=${2:-true}
  if [[ "$default" == "false" ]]; then
    gum confirm --default=false "$prompt"
  else
    gum confirm "$prompt"
  fi
}

run_spin() {
  local title=$1; shift
  if ! command -v gum >/dev/null 2>&1 || [[ ! -t 1 ]]; then
    ui_info "$title"
    "$@"
    return
  fi
  local log
  log=$(mktemp)
  # shellcheck disable=SC2016
  if RAINBOW_SPIN_LOG="$log" gum spin --spinner dot --title "$title" -- \
      bash -c '"$@" >"$RAINBOW_SPIN_LOG" 2>&1' _ "$@"; then
    rm -f "$log"
    return 0
  else
    local rc=$?
    ui_error "${title}失败："
    cat "$log" >&2
    rm -f "$log"
    return "$rc"
  fi
}

detect_arch() {
  case "$(uname -m)" in
    x86_64|amd64)  printf 'amd64\n' ;;
    aarch64|arm64) printf 'arm64\n' ;;
    *) die "不支持的 CPU 架构：$(uname -m)" ;;
  esac
}

random_hex() {
  od -An -N "$1" -tx1 /dev/urandom | tr -d ' \n'
}

random_port() {
  local nodes_json=${1:-$(nodes_read)} used port
  used=$(jq -r '.[].port // empty' <<<"$nodes_json" 2>/dev/null || true)
  for _ in $(seq 1 40); do
    port=$(( (RANDOM % 40000) + 20000 ))
    if ! grep -qx "$port" <<<"$used" \
      && ! ss -tuln 2>/dev/null | grep -E "[:.]${port}[[:space:]]" >/dev/null; then
      printf '%s\n' "$port"
      return 0
    fi
  done
  printf '%s\n' $(( (RANDOM % 40000) + 20000 ))
}

valid_port() {
  [[ "$1" =~ ^[0-9]+$ && "$1" -ge 1 && "$1" -le 65535 ]]
}

valid_domain() {
  local d=${1:-}
  (( ${#d} > 0 && ${#d} <= 253 )) || return 1
  [[ "$d" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)+$ ]] || return 1
  [[ ! "${d##*.}" =~ ^[0-9]+$ ]]
}

valid_ipv4() {
  local addr=${1:-}
  [[ "$addr" =~ ^(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})$ ]] || return 1
  (( BASH_REMATCH[1] <= 255 && BASH_REMATCH[2] <= 255 \
    && BASH_REMATCH[3] <= 255 && BASH_REMATCH[4] <= 255 ))
}

valid_ipv6() {
  local addr=${1:-}
  [[ "$addr" == \[?*\] ]] && addr=${addr:1:${#addr}-2}
  [[ "$addr" == *:* && "$addr" =~ ^[0-9A-Fa-f:.]+$ ]] || return 1

  local has_double=0 left="" right=""
  if [[ "$addr" == *::* ]]; then
    has_double=1
    left=${addr%%::*}
    right=${addr#*::}
    # :: 只能出现一次，且两侧不能以 : 开头或结尾（同时拦截 :::）
    [[ "$right" == *::* ]] && return 1
    [[ "$left" == :* || "$left" == *: || "$right" == :* || "$right" == *: ]] && return 1
  else
    [[ "$addr" == :* || "$addr" == *: ]] && return 1
    left=$addr
  fi

  local groups=0 tail=""
  if (( has_double )); then
    if [[ "$right" == *.* ]]; then
      if [[ "$right" == *:* ]]; then
        tail=${right##*:}
        right=${right%:*}
      else
        tail=$right
        right=""
      fi
      valid_ipv4 "$tail" || return 1
      groups=2
    fi
  else
    if [[ "$left" == *.* ]]; then
      tail=${left##*:}
      left=${left%:*}
      valid_ipv4 "$tail" || return 1
      groups=2
    fi
  fi

  local part seg
  local -a segs=()
  for part in "$left" "$right"; do
    [[ -n "$part" ]] || continue
    IFS=':' read -r -a segs <<<"$part"
    for seg in "${segs[@]}"; do
      [[ "$seg" =~ ^[0-9A-Fa-f]{1,4}$ ]] || return 1
      (( groups += 1 ))
    done
  done

  if (( has_double )); then
    (( groups < 8 ))
  else
    (( groups == 8 ))
  fi
}

is_ip_address() {
  valid_ipv4 "${1:-}" || valid_ipv6 "${1:-}"
}

valid_address() {
  local addr=${1:-}
  [[ -n "$addr" ]] || return 1
  if [[ "$addr" =~ ^[0-9.]+$ ]]; then
    valid_ipv4 "$addr"
    return
  fi
  is_ip_address "$addr" || valid_domain "$addr"
}

detect_public_ip() {
  local family=$1 ip url validate
  local -a urls=()
  case "$family" in
    4) validate=valid_ipv4; urls=(https://api.ipify.org https://ipv4.icanhazip.com https://ifconfig.me/ip) ;;
    6) validate=valid_ipv6; urls=(https://api6.ipify.org https://ipv6.icanhazip.com https://ifconfig.me/ip) ;;
    *) return 1 ;;
  esac
  for url in "${urls[@]}"; do
    ip=$(curl "-$family" --connect-timeout 2 --max-time 3 -fsSL "$url" 2>/dev/null) || continue
    ip=${ip#"${ip%%[![:space:]]*}"}
    ip=${ip%"${ip##*[![:space:]]}"}
    if "$validate" "$ip"; then
      printf '%s\n' "$ip"
      return 0
    fi
  done
  return 1
}

probe_public_addresses() {
  local family address
  PUBLIC_IPV4="" PUBLIC_IPV6=""
  while read -r family address; do
    case "$family" in
      4) PUBLIC_IPV4=$address ;;
      6) PUBLIC_IPV6=$address ;;
    esac
  done < <(
    printf '4 %s\n' "$(detect_public_ip 4 || true)" &
    printf '6 %s\n' "$(detect_public_ip 6 || true)" &
    wait
  )
}

detect_reality_sni() {
  local country
  country=$(curl --connect-timeout 4 -fsSL https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null \
    | awk -F= '$1 == "loc" {gsub(/\r/, "", $2); print $2; exit}' || true)
  case "$country" in
    SG) printf 'mirror.sg.gs\n' ;;
    US) printf 'www.stanford.edu\n' ;;
    *)  printf 'www.kernel.org\n' ;;
  esac
}

trim_whitespace() {
  local s=${1:-}
  s=${s#"${s%%[![:space:]]*}"}
  s=${s%"${s##*[![:space:]]}"}
  printf '%s' "$s"
}

valid_node_prefix() {
  local p=${1:-}
  (( ${#p} > 0 && ${#p} <= 24 )) || return 1
  [[ "$p" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,22}[A-Za-z0-9])?$ ]]
}

default_host_prefix() {
  local h
  h=$(hostname -s 2>/dev/null || hostname 2>/dev/null || true)
  trim_whitespace "$h"
  printf '\n'
}

has_custom_node_prefix() {
  local p=""
  [[ -s "$NODE_PREFIX_FILE" ]] || return 1
  IFS= read -r p < "$NODE_PREFIX_FILE" || true
  p=$(trim_whitespace "$p")
  [[ -n "$p" ]]
}

node_host_prefix() {
  local p=""
  if [[ -s "$NODE_PREFIX_FILE" ]]; then
    IFS= read -r p < "$NODE_PREFIX_FILE" || true
    p=$(trim_whitespace "$p")
    if [[ -n "$p" ]]; then
      printf '%s\n' "$p"
      return 0
    fi
  fi
  default_host_prefix
}

set_node_prefix() {
  local p tmp
  p=$(trim_whitespace "${1:-}")
  if [[ -z "$p" ]]; then
    rm -f "$NODE_PREFIX_FILE" || return 1
    return 0
  fi
  valid_node_prefix "$p" || return 1
  install -d -m 0700 "$RAINBOW_HOME" || return 1
  tmp=$(mktemp "${NODE_PREFIX_FILE}.XXXXXX") || return 1
  if ! printf '%s\n' "$p" > "$tmp" || ! chmod 0600 "$tmp" || ! mv -f "$tmp" "$NODE_PREFIX_FILE"; then
    rm -f "$tmp"
    return 1
  fi
}

node_subdomain_label() {
  local suffix=$1 domain=$2 prefix label
  prefix=$(node_host_prefix || true)
  label="${prefix:+${prefix}-}${suffix}"
  # ACME 泛域名证书只覆盖一级子域名。
  if [[ "$prefix" == *.* ]] || ! valid_domain "$prefix.$domain" || ! valid_domain "$label.$domain"; then
    label=$suffix
  fi
  printf '%s\n' "$label"
}

github_asset_url() {
  local repo=$1 pattern=$2
  curl --retry 3 -fsSL "https://api.github.com/repos/${repo}/releases/latest" \
    | jq -r --arg re "$pattern" \
        '.assets[] | select(.name | test($re)) | .browser_download_url' \
    | head -n 1
}

download_file() {
  curl --retry 3 -fsSL "$1" -o "$2"
}

# ==============================================================================
# 环境引导与按需安装
# ==============================================================================

require_root() {
  [[ ${EUID} -eq 0 ]] || die "请使用 root 用户运行：sudo bash $0"
}

ensure_base_deps() {
  local -a missing=()
  local cmd
  for cmd in curl jq openssl tar unzip; do
    command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
  done
  command -v flock >/dev/null 2>&1 || missing+=(util-linux)
  [[ ${#missing[@]} -eq 0 ]] && return 0

  ui_info "正在安装缺失的基础依赖：${missing[*]}"
  if command -v apt-get >/dev/null 2>&1; then
    DEBIAN_FRONTEND=noninteractive apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${missing[@]}"
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y -q "${missing[@]}"
  elif command -v yum >/dev/null 2>&1; then
    yum install -y -q "${missing[@]}"
  elif command -v pacman >/dev/null 2>&1; then
    pacman -Sy --noconfirm "${missing[@]}"
  elif command -v apk >/dev/null 2>&1; then
    apk add --no-cache "${missing[@]}"
  else
    die "请手动安装依赖：${missing[*]}"
  fi
}

ensure_gum() {
  # gum v2.0.x 存在多选空格键失效的上游回归 (charmbracelet/gum#1143)，固定安装 v0.17.0 保证空格切换生效
  if [[ -x "$BIN_DIR/gum" ]] && "$BIN_DIR/gum" --version 2>/dev/null | grep "v${GUM_VERSION}" >/dev/null; then
    return 0
  fi
  if [[ ! -x "$BIN_DIR/gum" ]] && command -v gum >/dev/null 2>&1 \
    && ! gum --version 2>/dev/null | grep -E "v2\.0\." >/dev/null; then
    return 0
  fi
  local arch gum_arch url tmp bin
  arch=$(detect_arch)
  [[ "$arch" == "amd64" ]] && gum_arch="x86_64" || gum_arch="arm64"
  ui_info "正在安装 gum v${GUM_VERSION}..."
  url="https://github.com/charmbracelet/gum/releases/download/v${GUM_VERSION}/gum_${GUM_VERSION}_Linux_${gum_arch}.tar.gz"
  tmp=$(mktemp -d)
  download_file "$url" "$tmp/gum.tar.gz"
  tar -xzf "$tmp/gum.tar.gz" -C "$tmp"
  bin=$(find "$tmp" -type f -name gum | head -n 1)
  [[ -n "$bin" ]] || { rm -rf "$tmp"; die "解压 gum 失败"; }
  install -d -m 0755 "$BIN_DIR"
  install -m 0755 "$bin" "$BIN_DIR/gum"
  rm -rf "$tmp"
}

install_rb_command() {
  local src=${BASH_SOURCE[0]:-}
  [[ -n "$src" && "$src" -ef "$RAINBOW_BIN" ]] && return 0
  install -d -m 0755 "$(dirname "$RAINBOW_BIN")"
  if [[ -f "$src" && -r "$src" ]]; then
    install -m 0755 "$src" "$RAINBOW_BIN"
  else
    download_file "$RAINBOW_URL" "$RAINBOW_BIN"
    chmod 0755 "$RAINBOW_BIN"
  fi
}

ensure_xray() {
  [[ -x "$XRAY_BIN" && -f "$SYSTEMD_DIR/${XRAY_SERVICE}.service" ]] && return 0
  local arch xray_arch url tmp
  arch=$(detect_arch)
  [[ "$arch" == "amd64" ]] && xray_arch="64" || xray_arch="arm64-v8a"
  url=$(github_asset_url "XTLS/Xray-core" "^Xray-linux-${xray_arch}\\.zip$")
  [[ -n "$url" ]] || { ui_error "获取 Xray 下载地址失败"; return 1; }
  tmp=$(mktemp -d)
  # shellcheck disable=SC2016
  if ! run_spin "正在下载安装 Xray..." bash -c \
      'curl --retry 3 -fsSL "$1" -o "$2/xray.zip" && unzip -qo "$2/xray.zip" -d "$2/out"' \
      _ "$url" "$tmp"; then
    rm -rf "$tmp"; return 1
  fi
  install -d -m 0755 "$XRAY_HOME"
  install -m 0755 "$tmp/out/xray" "$XRAY_BIN"
  [[ -f "$tmp/out/geoip.dat" ]] && install -m 0644 "$tmp/out/geoip.dat" "$XRAY_HOME/"
  [[ -f "$tmp/out/geosite.dat" ]] && install -m 0644 "$tmp/out/geosite.dat" "$XRAY_HOME/"
  rm -rf "$tmp"

  cat > "$SYSTEMD_DIR/${XRAY_SERVICE}.service" <<EOF
[Unit]
Description=Rainbow Xray Service
After=network.target

[Service]
Environment=XRAY_LOCATION_ASSET=$XRAY_HOME
ExecStart=$XRAY_BIN run -config $XRAY_CONFIG
Restart=on-failure
RestartSec=5s
LimitNOFILE=infinity

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable "$XRAY_SERVICE" >/dev/null 2>&1 || true
}

ensure_sing_box() {
  [[ -x "$SING_BOX_BIN" && -f "$SYSTEMD_DIR/${SING_BOX_SERVICE}.service" ]] && return 0
  local arch url tmp bin
  arch=$(detect_arch)
  url=$(github_asset_url "SagerNet/sing-box" "^sing-box-.*-linux-${arch}\\.tar\\.gz$")
  [[ -n "$url" ]] || { ui_error "获取 sing-box 下载地址失败"; return 1; }
  tmp=$(mktemp -d)
  # shellcheck disable=SC2016
  if ! run_spin "正在下载安装 sing-box..." bash -c \
      'curl --retry 3 -fsSL "$1" -o "$2/sb.tar.gz" && tar -xzf "$2/sb.tar.gz" -C "$2"' \
      _ "$url" "$tmp"; then
    rm -rf "$tmp"; return 1
  fi
  bin=$(find "$tmp" -type f -name sing-box | head -n 1)
  [[ -n "$bin" ]] || { rm -rf "$tmp"; ui_error "解压 sing-box 失败"; return 1; }
  install -d -m 0755 "$SING_BOX_HOME"
  install -m 0755 "$bin" "$SING_BOX_BIN"
  rm -rf "$tmp"

  cat > "$SYSTEMD_DIR/${SING_BOX_SERVICE}.service" <<EOF
[Unit]
Description=Rainbow sing-box Service
After=network.target

[Service]
ExecStart=$SING_BOX_BIN run -c $SING_BOX_CONFIG
Restart=on-failure
RestartSec=5s
LimitNOFILE=infinity

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable "$SING_BOX_SERVICE" >/dev/null 2>&1 || true
}

ensure_cloudflared() {
  [[ -x "$CF_BIN" ]] && return 0
  local arch url
  arch=$(detect_arch)
  url=$(github_asset_url "cloudflare/cloudflared" "^cloudflared-linux-${arch}$")
  [[ -n "$url" ]] || { ui_error "获取 cloudflared 下载地址失败"; return 1; }
  install -d -m 0700 "$CF_HOME"
  run_spin "正在下载安装 cloudflared..." curl --retry 3 -fsSL "$url" -o "$CF_BIN" || return 1
  chmod 0755 "$CF_BIN"
}

ensure_lego() {
  [[ -x "$LEGO_BIN" ]] && return 0
  local arch url tmp
  arch=$(detect_arch)
  url=$(github_asset_url "go-acme/lego" "^lego_v.*_linux_${arch}\\.tar\\.gz$")
  [[ -n "$url" ]] || { ui_error "获取 lego 下载地址失败"; return 1; }
  tmp=$(mktemp -d)
  # shellcheck disable=SC2016
  if ! run_spin "正在下载安装 lego..." bash -c \
      'curl --retry 3 -fsSL "$1" -o "$2/lego.tar.gz" && tar -xzf "$2/lego.tar.gz" -C "$2" lego' \
      _ "$url" "$tmp"; then
    rm -rf "$tmp"; return 1
  fi
  install -d -m 0700 "$ACME_HOME" "$ACME_DATA"
  install -m 0755 "$tmp/lego" "$LEGO_BIN"
  rm -rf "$tmp"
}

ensure_warp() {
  if [[ -s "$WGCF_PROFILE" ]]; then
    return 0
  fi
  install -d -m 0700 "$WARP_HOME"
  if [[ ! -x "$WGCF_BIN" ]]; then
    local arch url
    arch=$(detect_arch)
    url=$(github_asset_url "ViRb3/wgcf" "^wgcf_.*_linux_${arch}$")
    [[ -n "$url" ]] || { ui_error "获取 wgcf 下载地址失败"; return 1; }
    run_spin "正在下载安装 wgcf..." curl --retry 3 -fsSL "$url" -o "$WGCF_BIN" || return 1
    chmod 0755 "$WGCF_BIN"
  fi
  if [[ ! -s "$WGCF_ACCOUNT" ]]; then
    run_spin "正在注册 Cloudflare WARP 账户..." \
      "$WGCF_BIN" register --accept-tos --config "$WGCF_ACCOUNT" || {
        [[ -s "$WGCF_ACCOUNT" ]] || return 1
      }
    chmod 0600 "$WGCF_ACCOUNT"
  fi
  run_spin "正在生成 WARP WireGuard 配置..." \
    "$WGCF_BIN" generate --config "$WGCF_ACCOUNT" --profile "$WGCF_PROFILE" || return 1
  chmod 0600 "$WGCF_PROFILE"
}

# ==============================================================================
# WARP 参数解析
# ==============================================================================

wgcf_value() {
  awk -v k="$1" '
    $0 ~ "^[[:space:]]*" k "[[:space:]]*=" {
      sub("^[^=]*=[[:space:]]*", ""); sub("[[:space:]]*$", ""); gsub("\r", "")
      print; exit
    }
  ' "$WGCF_PROFILE"
}

load_warp_vars() {
  [[ -s "$WGCF_PROFILE" ]] || return 1
  WARP_PRIVATE_KEY=$(wgcf_value PrivateKey)
  WARP_ADDRESSES=$(wgcf_value Address)
  WARP_PUBLIC_KEY=$(wgcf_value PublicKey)
  WARP_ALLOWED_IPS=$(wgcf_value AllowedIPs)
  WARP_ALLOWED_IPS=${WARP_ALLOWED_IPS:-0.0.0.0/0, ::/0}
  WARP_ENDPOINT=$(wgcf_value Endpoint)

  local ep_host ep_port resolved="" has_v4=0 has_v6=0
  ep_host=${WARP_ENDPOINT%:*}; ep_host=${ep_host#[}; ep_host=${ep_host%]}
  ep_port=${WARP_ENDPOINT##*:}
  WARP_ENDPOINT_PORT=$ep_port
  # 旧版 Xray 的 WireGuard 域名策略，仅用于保留已有节点的默认行为。
  WARP_LEGACY_DOMAIN_STRATEGY=""
  WARP_MTU=1280

  ip -4 route show default 2>/dev/null | grep . >/dev/null && has_v4=1
  ip -6 route show default 2>/dev/null | grep . >/dev/null && has_v6=1

  if (( has_v4 )); then
    (( ! has_v6 )) && WARP_LEGACY_DOMAIN_STRATEGY="ForceIPv4"
    resolved=$(getent ahostsv4 "$ep_host" 2>/dev/null | awk 'NR==1{print $1}' || true)
    if [[ -n "$resolved" ]]; then
      WARP_ENDPOINT="${resolved}:${ep_port}"
      WARP_ENDPOINT_ADDRESS=$resolved
      WARP_MTU=1440
    else
      WARP_ENDPOINT_ADDRESS=$ep_host
    fi
  elif (( has_v6 )); then
    WARP_LEGACY_DOMAIN_STRATEGY="ForceIPv6"
    resolved=$(getent ahostsv6 "$ep_host" 2>/dev/null | awk 'NR==1{print $1}' || true)
    if [[ -n "$resolved" ]]; then
      WARP_ENDPOINT="[${resolved}]:${ep_port}"
      WARP_ENDPOINT_ADDRESS=$resolved
      WARP_MTU=1420
    else
      WARP_ENDPOINT_ADDRESS=$ep_host
    fi
  else
    WARP_ENDPOINT_ADDRESS=$ep_host
  fi
}

# ==============================================================================
# TLS 证书管理
# ==============================================================================

has_valid_acme() {
  [[ -s "$TLS_DOMAIN_FILE" && -s "$ACME_CERT" && -s "$ACME_KEY" ]] || return 1
  openssl x509 -in "$ACME_CERT" -noout -checkend 0 >/dev/null 2>&1
}

acme_domain() {
  [[ -s "$TLS_DOMAIN_FILE" ]] && tr -d '[:space:]' < "$TLS_DOMAIN_FILE"
}

ensure_self_signed_cert() {
  if [[ -s "$SELF_CERT" && -s "$SELF_KEY" ]] \
    && openssl x509 -in "$SELF_CERT" -noout -checkend 0 >/dev/null 2>&1; then
    return 0
  fi
  install -d -m 0700 "$(dirname "$SELF_CERT")"
  openssl ecparam -name prime256v1 -genkey -noout -out "$SELF_KEY" 2>/dev/null
  openssl req -new -x509 -sha256 -days 3650 \
    -key "$SELF_KEY" -out "$SELF_CERT" -subj "/CN=${SELF_SNI}" \
    -addext "subjectAltName=DNS:${SELF_SNI}" 2>/dev/null
  chmod 0644 "$SELF_CERT"
  chmod 0600 "$SELF_KEY"
}

cert_sha256_pin() {
  openssl x509 -in "$1" -noout -fingerprint -sha256 | sed 's/^.*=//'
}

install_acme_timer() {
  cat > "$SYSTEMD_DIR/${ACME_SERVICE}.service" <<EOF || return 1
[Unit]
Description=Rainbow ACME Certificate Renewal
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$RAINBOW_BIN --acme-renew
EOF

  cat > "$SYSTEMD_DIR/${ACME_TIMER}" <<EOF || return 1
[Unit]
Description=Daily Rainbow ACME Renewal

[Timer]
OnCalendar=daily
RandomizedDelaySec=6h
Persistent=true

[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload && systemctl enable --now "$ACME_TIMER" >/dev/null 2>&1
}

restart_active_cores() {
  local failed=0
  if systemctl is-active --quiet "$XRAY_SERVICE"; then
    systemctl restart "$XRAY_SERVICE" || failed=1
  fi
  if systemctl is-active --quiet "$SING_BOX_SERVICE"; then
    systemctl restart "$SING_BOX_SERVICE" || failed=1
  fi
  return "$failed"
}

# 仅在子 shell 中调用，进程退出时自动释放锁。
acme_lock() {
  exec 9>"$ACME_HOME/.update-lock" || return 1
  flock -n 9 || {
    ui_warn "另一个 ACME 更新正在执行，或 flock 不可用，请稍后重试。"
    return 1
  }
}

acme_renew() (
  local domain src_cert src_key
  [[ -d "$ACME_HOME" ]] || return 1
  acme_lock || return 1
  domain=$(acme_domain) || return 1
  [[ -x "$LEGO_BIN" && -s "$ACME_TOKEN_FILE" && -n "$domain" ]] || return 1
  CF_DNS_API_TOKEN_FILE="$ACME_TOKEN_FILE" "$LEGO_BIN" renew \
    --days 30 --dns cloudflare --domains "$domain" --domains "*.$domain" --path "$ACME_DATA" || return 1
  src_cert="$ACME_DATA/certificates/${domain}.crt"
  src_key="$ACME_DATA/certificates/${domain}.key"
  if cmp -s "$src_cert" "$ACME_CERT" && cmp -s "$src_key" "$ACME_KEY"; then
    ui_info "ACME 证书暂无需续期"
    return 0
  fi
  if ! acme_validate_certificate "$domain" "$src_cert" "$src_key"; then
    ui_error "续期产物未通过证书校验，保留当前证书。"
    return 1
  fi
  install -m 0644 "$src_cert" "$ACME_CERT" || return 1
  install -m 0600 "$src_key" "$ACME_KEY" || return 1
  if ! restart_active_cores; then
    ui_error "ACME 证书已续期保存，但部分服务重启失败，请检查：systemctl status ${XRAY_SERVICE} ${SING_BOX_SERVICE}"
    return 1
  fi
  ui_info "ACME 证书已续期并重载服务"
)

acme_uncovered_nodes() {
  jq -c --arg d "$1" '
    def covered:
      ascii_downcase | . == $d or
        (endswith("." + $d) and (rtrimstr("." + $d) | length > 0 and (contains(".") | not)));
    with_entries(select(
      (.key == "xhttp-tls" or .key == "xhttp-h3" or .key == "ws" or .value.tls_mode == "acme")
      and ((.value.sni // "" | covered) | not)))
  ' <<<"$2"
}

acme_migrate_nodes() {
  local domain=$1 old_domain=$2 draft=$3 affected=$4
  local key sni normalized label target
  while IFS= read -r key; do
    sni=$(jq -r --arg k "$key" '.[$k].sni // ""' <<<"$affected") || return 1
    normalized=$(printf '%s' "$sni" | tr '[:upper:]' '[:lower:]')
    target=$domain
    if [[ -n "$old_domain" && "$normalized" == *."$old_domain" ]]; then
      label=${normalized%."$old_domain"}
      if [[ "$label" != *.* ]] && valid_domain "$label.$domain"; then
        target="$label.$domain"
      fi
    fi
    draft=$(jq --arg k "$key" --arg sni "$sni" --arg target "$target" '
      .[$k] |= (.sni = $target |
        if $sni != "" and (.address // "" | ascii_downcase) == ($sni | ascii_downcase)
          then .address = $target else . end |
        if $sni != "" and (.preferred_address // "" | ascii_downcase) == ($sni | ascii_downcase)
          then .preferred_address = $target else . end)
    ' <<<"$draft") || return 1
  done < <(jq -r 'keys[]' <<<"$affected")
  printf '%s\n' "$draft"
}

acme_validate_certificate() {
  local domain=$1 cert=$2 key=$3 names cert_pub key_pub
  openssl x509 -in "$cert" -noout -checkend 0 >/dev/null 2>&1 || return 1
  names=$(openssl x509 -in "$cert" -noout -ext subjectAltName) || return 1
  names=$(printf ',%s,' "${names#*$'\n'}" | tr -d '[:space:]')
  [[ "$names" == *",DNS:${domain},"* && "$names" == *",DNS:*.${domain},"* ]] || return 1
  cert_pub=$(openssl x509 -in "$cert" -noout -pubkey) || return 1
  key_pub=$(openssl pkey -in "$key" -passin pass: -pubout) || return 1
  [[ -n "$cert_pub" && "$cert_pub" == "$key_pub" ]]
}

acme_restart_cores() {
  local svc id i=0
  local -a ids=()
  run_spin "正在重启内核服务..." systemctl restart "$@" || return 1
  for svc; do
    id=$(systemctl show --property=InvocationID --value "$svc") || return 1
    [[ -n "$id" ]] || return 1
    ids+=("$id")
  done
  sleep 1  # Type=simple 的启动命令返回时，内核尚可能在初始化。
  for svc; do
    systemctl is-active --quiet "$svc" &&
      [[ "$(systemctl show --property=InvocationID --value "$svc")" == "${ids[i]}" ]] || return 1
    i=$((i + 1))
  done
}

acme_apply_update() (
  local domain=$1 issue_dir=$2 draft=$3 affected=$4
  local backup slot file svc restore_ok=1 restart_attempted=0 units_changed=0 committed=0
  local timer_active=0 timer_enabled=0 timer_attempted=0 timer_restored=1
  local cert_dir="$issue_dir/data/certificates"
  local -a issued=()
  local -a files=("$ACME_CERT" "$ACME_KEY" "$TLS_DOMAIN_FILE" "$ACME_TOKEN_FILE")
  for file in "$cert_dir/$domain".*; do
    [[ -f "$file" ]] || continue
    issued+=("$file")
    files+=("$ACME_DATA/certificates/${file##*/}")
  done
  if systemctl is-active --quiet "$ACME_TIMER"; then timer_active=1; fi
  if systemctl is-enabled --quiet "$ACME_TIMER"; then timer_enabled=1; fi
  if (( ! timer_active || ! timer_enabled )); then
    files+=("$SYSTEMD_DIR/$ACME_TIMER" "$SYSTEMD_DIR/$ACME_SERVICE.service")
  fi
  local -a active=() tunnel_units=()
  local update_xray=0 update_sb=0
  if jq -e 'any(.[]; .core == "xray")' <<<"$affected" >/dev/null; then
    files+=("$XRAY_CONFIG")
    update_xray=1
  fi
  if jq -e 'any(.[]; .core == "sing-box")' <<<"$affected" >/dev/null; then
    files+=("$SING_BOX_CONFIG")
    update_sb=1
  fi
  [[ "$affected" == '{}' ]] || files+=("$NODES_FILE")
  for svc in "$XRAY_SERVICE" "$SING_BOX_SERVICE"; do
    if systemctl is-active --quiet "$svc"; then
      active+=("$svc")
      if [[ "$svc" == "$XRAY_SERVICE" ]]; then
        for file in "$SYSTEMD_DIR/$CF_QUICK_SERVICE.service" "$SYSTEMD_DIR/$CF_NAMED_SERVICE.service"; do
          if [[ -f "$file" ]] && grep -Fxq "Requires=$XRAY_SERVICE.service" "$file"; then
            tunnel_units+=("$file")
            files+=("$file")
          fi
        done
      fi
    fi
  done

  backup=$(mktemp -d "$ACME_HOME/.backup.XXXXXX") || return 1
  if ! printf '%s\n' "${files[@]}" > "$backup/paths"; then
    rm -rf "$backup"
    return 1
  fi
  for slot in "${!files[@]}"; do
    file=${files[slot]}
    if [[ -e "$file" ]] && ! cp -p "$file" "$backup/$slot"; then
      rm -rf "$backup"
      ui_error "无法备份现有配置，未执行切换。"
      return 1
    fi
  done

  # 由 EXIT trap 调用。
  # shellcheck disable=SC2329
  rollback_acme_update() {
    trap '' INT HUP TERM
    if (( committed )); then
      rm -rf "$backup"
      return
    fi
    if (( timer_attempted )); then
      (( timer_active )) || systemctl stop "$ACME_TIMER" || timer_restored=0
      (( timer_enabled )) || systemctl disable "$ACME_TIMER" || timer_restored=0
    fi
    for slot in "${!files[@]}"; do
      file=${files[slot]}
      if [[ -f "$backup/$slot" ]]; then
        cp -p "$backup/$slot" "$file" || restore_ok=0
      else
        rm -f "$file" || restore_ok=0
      fi
    done
    if (( restore_ok && restart_attempted )) && ! acme_restart_cores "${active[@]}"; then
      ui_warn "原服务重启失败，请检查：systemctl status ${active[*]}"
    fi
    # 回滚重启也先使用未绑定隧道的单位定义，之后再恢复原依赖。
    if (( units_changed || timer_attempted )); then
      systemctl daemon-reload || restore_ok=0
    fi
    if (( restore_ok && timer_restored )); then
      rm -rf "$backup"
      ui_error "ACME 切换失败，已恢复原证书与节点配置。"
    else
      ui_error "ACME 切换失败，部分配置未能恢复，原配置备份位于：$backup"
    fi
  }
  trap rollback_acme_update EXIT
  trap 'exit 1' INT HUP TERM

  install -m 0644 "$cert_dir/$domain.crt" "$ACME_CERT" &&
    install -m 0600 "$cert_dir/$domain.key" "$ACME_KEY" &&
    { [[ "$affected" == '{}' ]] || nodes_write "$draft"; } &&
    { (( ! update_xray )) || apply_core xray config-only; } &&
    { (( ! update_sb )) || apply_core sing-box config-only; } &&
    install -m 0600 "$issue_dir/token" "$ACME_TOKEN_FILE" &&
    printf '%s\n' "$domain" > "$TLS_DOMAIN_FILE" || return 1
  for file in "${issued[@]}"; do
    install -m 0600 "$file" "$ACME_DATA/certificates/${file##*/}" || return 1
  done
  # 旧版 Requires 会连带重启隧道，临时隧道会因此更换域名。
  if (( ${#tunnel_units[@]} )); then
    units_changed=1
    for file in "${tunnel_units[@]}"; do
      sed "s/^Requires=${XRAY_SERVICE}\.service$/Wants=${XRAY_SERVICE}.service/" "$file" > "$backup/unit" &&
        install -m 0644 "$backup/unit" "$file" || return 1
    done
    systemctl daemon-reload || return 1
  fi
  if (( ${#active[@]} )); then
    restart_attempted=1
    acme_restart_cores "${active[@]}" || return 1
  fi
  if (( ! timer_active || ! timer_enabled )); then
    timer_attempted=1
    install_acme_timer || return 1
  fi
  committed=1
)

configure_acme_interactive() (
  local domain default_domain token issue_dir orig draft affected keys action="" key node
  default_domain=$(acme_domain || true)
  domain=$(ui_input "根域名：" "$default_domain" "example.com") || return 1
  domain=$(printf '%s' "$domain" | tr '[:upper:]' '[:lower:]' | sed 's/\.$//')
  valid_domain "$domain" || { ui_error "域名格式无效：$domain"; return 1; }

  orig=$(nodes_read) || return 1
  draft=$orig
  affected='{}'
  if [[ "$domain" != "$default_domain" ]]; then
    affected=$(acme_uncovered_nodes "$domain" "$orig") || return 1
  fi
  if [[ "$affected" != '{}' ]]; then
    keys=$(jq -r 'keys[]' <<<"$affected") || return 1
    ui_warn "新证书 ${domain} / *.${domain} 不覆盖以下节点："
    while IFS= read -r key; do
      printf '  %s：%s\n' "$(node_type_title "$key")" "$(jq -r --arg k "$key" '.[$k].sni // "未设置"' <<<"$affected")"
    done <<<"$keys"
    action=$(ui_choose "请选择如何处理这些节点：" "更新节点证书" "卸载不兼容的节点" "取消") || return 0
    case "$action" in
      "更新节点证书")
        draft=$(acme_migrate_nodes "$domain" "$default_domain" "$orig" "$affected") || return 1
        while IFS= read -r key; do
          local new_sni
          node=$(jq -c --arg k "$key" '.[$k]' <<<"$draft")
          new_sni=$(jq -r '.sni' <<<"$node")
          printf '  %s：%s → %s\n' "$(node_type_title "$key")" \
            "$(jq -r --arg k "$key" '.[$k].sni // "未设置"' <<<"$affected")" "$new_sni"
          render_deploy_tips "$key" "$node"
          if jq -e '.core == "sing-box" and .address == .sni' <<<"$node" >/dev/null; then
            printf '    DNS 解析：将 %s 指向 %s（仅 DNS，不走 Cloudflare CDN）\n' "$new_sni" "$(origin_ip_hint)"
          fi
        done <<<"$keys"
        ui_confirm "确认申请新证书并迁移这些节点？（请先准备上述 DNS/CDN 配置）" false || return 0
        ;;
      "卸载不兼容的节点")
        ui_confirm "确认在新证书签发后卸载上述节点？" false || return 0
        draft=$(jq --argjson affected "$affected" 'del(.[$affected | keys[]])' <<<"$orig") || return 1
        ;;
      *) return 0 ;;
    esac
  fi

  token=$(ui_input --password "Cloudflare API Token：" "" "需 Zone:Read 与 DNS:Edit 权限") || return 1
  [[ -n "$token" ]] || { ui_error "Token 不能为空"; return 1; }

  ensure_lego || return 1
  install -d -m 0700 "$ACME_HOME" "$ACME_DATA/accounts" "$ACME_DATA/certificates" "$(dirname "$ACME_CERT")" || return 1
  acme_lock || return 1
  issue_dir=$(mktemp -d "$ACME_HOME/.issue.XXXXXX") || return 1
  trap 'rm -rf "$issue_dir"' EXIT
  (umask 077; printf '%s\n' "$token" > "$issue_dir/token") &&
    mkdir "$issue_dir/data" && ln -s "$ACME_DATA/accounts" "$issue_dir/data/accounts" || return 1

  run_spin "正在向 Let's Encrypt 申请 ${domain} 与 *.${domain} 证书..." \
    env CF_DNS_API_TOKEN_FILE="$issue_dir/token" "$LEGO_BIN" run \
      --accept-tos --server letsencrypt --dns cloudflare \
      --domains "$domain" --domains "*.$domain" --path "$issue_dir/data" || return 1
  if ! acme_validate_certificate "$domain" "$issue_dir/data/certificates/$domain.crt" "$issue_dir/data/certificates/$domain.key"; then
    ui_error "未生成覆盖新根域名和泛域名的有效证书，已保留原证书与配置。"
    return 1
  fi
  if [[ "$(nodes_read)" != "$orig" || "$(acme_domain || true)" != "$default_domain" ]]; then
    ui_error "节点或证书域名在申请期间发生变化，未执行切换，请重试。"
    return 1
  fi
  acme_apply_update "$domain" "$issue_dir" "$draft" "$affected" || return 1

  if [[ "$action" == "更新节点证书" ]]; then
    ui_info "节点配置已保留。请在新域名可用后重新导入以下链接："
    while IFS= read -r key; do
      printf '\n%s\n' "$(render_node_links "$key" "$(jq -c --arg k "$key" '.[$k]' <<<"$draft")")"
    done <<<"$keys"
  elif [[ "$action" == "卸载不兼容的节点" ]]; then
    ui_info "不兼容的节点已卸载，其余节点已保留。"
  fi
  ui_info "ACME 证书配置成功，已开启每日自动续期"
)

manage_tls() {
  while true; do
    ui_title "证书管理"
    if has_valid_acme; then
      local expiry
      expiry=$(openssl x509 -in "$ACME_CERT" -noout -enddate 2>/dev/null | sed 's/^notAfter=//')
      gum style --foreground 42 "ACME 证书：已配置 ($(acme_domain), *.$(acme_domain))  到期：$expiry"
    else
      gum style --faint "ACME 证书：未配置（使用 Cloudflare DNS-01 申请泛域名证书）"
    fi
    printf '\n'

    local action
    action=$(ui_choose "请选择操作：" \
      "申请 / 更新 ACME 证书" \
      "移除 ACME 证书" \
      "返回主菜单") || return 0

    case "$action" in
      "申请 / 更新 ACME 证书")
        configure_acme_interactive || true
        ui_pause
        ;;
      "移除 ACME 证书")
        if ! has_valid_acme; then
          ui_warn "当前未配置 ACME 证书"
          ui_pause
          continue
        fi
        ui_confirm "确认移除 ACME 证书？依赖该证书的节点（H2 / H3 / WS CDN / ACME sing-box）将同步删除。" false || continue
        systemctl disable --now "$ACME_TIMER" >/dev/null 2>&1 || true
        rm -f "$SYSTEMD_DIR/${ACME_TIMER}" "$SYSTEMD_DIR/${ACME_SERVICE}.service"
        systemctl daemon-reload || true
        rm -rf "$ACME_CERT" "$ACME_KEY" "$TLS_DOMAIN_FILE" "$ACME_TOKEN_FILE" "$ACME_DATA"

        # 清理依赖 ACME 证书的节点
        local next
        next=$(nodes_read | jq 'with_entries(select(
          (.key != "xhttp-tls") and (.key != "xhttp-h3") and (.key != "ws") and (.value.tls_mode != "acme")
        ))')
        nodes_write "$next"
        local apply_failed=0
        apply_core_if_installed xray || apply_failed=1
        apply_core_if_installed sing-box || apply_failed=1
        if (( apply_failed )); then
          ui_warn "ACME 证书及依赖节点记录已移除，但部分内核配置应用失败，请检查服务状态。"
        else
          ui_info "ACME 证书及依赖节点已移除"
        fi
        ui_pause
        ;;
      "返回主菜单")
        return 0
        ;;
    esac
  done
}

# ==============================================================================
# nodes.json 存储与配置 / 链接渲染
# ==============================================================================

nodes_read() {
  if [[ -s "$NODES_FILE" ]]; then
    cat "$NODES_FILE"
  else
    printf '{}\n'
  fi
}

nodes_write() {
  install -d -m 0700 "$RAINBOW_HOME" &&
    printf '%s\n' "$1" > "$NODES_FILE" &&
    chmod 0600 "$NODES_FILE"
}

nodes_set() {
  local key=$1 node_json=$2 next
  next=$(nodes_read | jq --arg k "$key" --argjson v "$node_json" '.[$k] = $v')
  nodes_write "$next"
}

nodes_delete() {
  local keys_json=$1 next
  next=$(nodes_read | jq --argjson keys "$keys_json" 'del(.[$keys[]])')
  nodes_write "$next"
}

node_type_title() {
  case "$1" in
    raw)          printf 'VLESS RAW REALITY' ;;
    xhttp)        printf 'VLESS XHTTP REALITY' ;;
    xhttp-tls)     printf 'VLESS XHTTP H2' ;;
    xhttp-h3)     printf 'VLESS XHTTP H3' ;;
    ws)           printf 'VLESS WS TLS' ;;
    tunnel-quick) printf 'VLESS WS 临时隧道' ;;
    tunnel-named) printf 'VLESS WS 固定隧道' ;;
    tuic)         printf 'TUIC' ;;
    anytls)       printf 'AnyTLS' ;;
    hysteria2)    printf 'Hysteria2' ;;
    *)            printf '%s' "$1" ;;
  esac
}

node_short_tag() {
  case "$1" in
    raw)          printf 'RAW' ;;
    xhttp)        printf 'XHTTP' ;;
    xhttp-tls)     printf 'H2' ;;
    xhttp-h3)     printf 'H3' ;;
    ws)           printf 'WS' ;;
    tunnel-quick|tunnel-named) printf 'TUNNEL' ;;
    tuic)         printf 'TUIC' ;;
    anytls)       printf 'ANYTLS' ;;
    hysteria2)    printf 'HY2' ;;
    *)            printf '%s' "$1" ;;
  esac
}

# 从 nodes.json 全量渲染 Xray config.json 到 stdout
render_xray_config() {
  local nodes_json has_warp warp_json='null'
  nodes_json=$(nodes_read)
  has_warp=$(jq '[.[] | select(.core == "xray" and .warp == true)] | length > 0' <<<"$nodes_json")
  if [[ "$has_warp" == "true" ]]; then
    load_warp_vars || return 1
    warp_json=$(jq -n \
      --arg secret "$WARP_PRIVATE_KEY" \
      --arg addresses "$WARP_ADDRESSES" \
      --arg pub "$WARP_PUBLIC_KEY" \
      --arg allowed "$WARP_ALLOWED_IPS" \
      --arg endpoint "$WARP_ENDPOINT" \
      --arg strategy "$WARP_LEGACY_DOMAIN_STRATEGY" \
      --argjson mtu "$WARP_MTU" '
      def csv: split(",") | map(gsub("^[ \t]+|[ \t]+$"; "")) | map(select(length > 0));
      {
        tag: "rainbow-warp",
        protocol: "wireguard",
        settings: ({
          secretKey: $secret,
          address: ($addresses | csv),
          peers: [{endpoint: $endpoint, publicKey: $pub, allowedIPs: ($allowed | csv)}],
          mtu: $mtu
        } + if $strategy != "" then {domainStrategy: $strategy} else {} end)
      }')
  fi

  jq -n \
    --argjson nodes "$nodes_json" \
    --argjson warp "$warp_json" \
    --arg acme_cert "$ACME_CERT" \
    --arg acme_key "$ACME_KEY" '
    def make_inbound($k; $n):
      ($n.type) as $t |
      ($t == "xhttp-tls" or $t == "xhttp-h3") as $xhttp_tls |
      (if $t == "raw" then "raw"
       elif ($t == "xhttp" or $xhttp_tls) then "xhttp"
       else "ws" end) as $net |
      (if ($t == "raw" or $t == "xhttp") then "reality"
       elif ($xhttp_tls or $t == "ws") then "tls"
       else "none" end) as $sec |
      (if ($t == "tunnel-quick" or $t == "tunnel-named") then "127.0.0.1" else "::" end) as $listen |
      {
        tag: ("rainbow-" + $k),
        listen: $listen,
        port: $n.port,
        protocol: "vless",
        settings: {
          clients: [{id: $n.uuid, flow: (if $t == "raw" then "xtls-rprx-vision" else "" end)}],
          decryption: $n.decryption
        },
        streamSettings: (
          {network: $net, security: $sec}
          + if $net == "ws" then
              {wsSettings: ({path: $n.path} + if $sec == "tls" then {host: $n.sni} else {} end)}
            elif $net == "xhttp" then
              {xhttpSettings: {path: $n.path}}
            else {} end
          + if $sec == "reality" then
              {realitySettings: {
                show: false,
                target: ($n.sni + ":443"),
                xver: 0,
                serverNames: [$n.sni],
                privateKey: $n.private_key,
                shortIds: [$n.short_id]
              }}
            elif $sec == "tls" then
              {tlsSettings: ({
                certificates: [{certificateFile: $acme_cert, keyFile: $acme_key}]
              } + if $xhttp_tls then {alpn: [(if $t == "xhttp-tls" then "h2" else "h3" end)]} else {} end)}
            else {} end
        ),
        # 优先策略只处理传入的域名，不把字面 IP 替换成嗅探到的域名。
        sniffing: ({enabled: true, destOverride: ["http", "tls", "quic"]}
          + if ($n.warp_ip_strategy | . == "prefer_ipv4" or . == "prefer_ipv6")
            then {routeOnly: true} else {} end)
      };

    ($nodes | to_entries | map(select(.value.core == "xray"))) as $items |
    ($items | map(select(.value.warp == true))) as $warp_nodes |
    (["warp", "direct"] | map(. as $egress |
      ["prefer_ipv4", "prefer_ipv6"][] as $strategy | {
        tag: ("rainbow-" + $egress + "-" + $strategy),
        warp: ($egress == "warp"),
        inbounds: ($items | map(select(.value.warp_ip_strategy == $strategy
          and ((.value.warp == true) == ($egress == "warp"))) | "rainbow-" + .key)),
        targetStrategy: (if $strategy == "prefer_ipv4" then "ForceIPv4v6" else "ForceIPv6v4" end)
      }) | map(select(.inbounds | length > 0))) as $preferred |
    ($preferred | map({type: "field", inboundTag: .inbounds, outboundTag: .tag})) as $preferred_rules |
    ($preferred_rules + if ($warp_nodes | length) > 0 then
      [{type: "field", outboundTag: "rainbow-warp", inboundTag:
        (($warp_nodes | map("rainbow-" + .key)) + if any($preferred[]; .warp)
          then ["rainbow-warp-resolved"] else [] end)}]
      else [] end) as $rules |
    {
      log: {loglevel: "warning"},
      inbounds: ($items | map(make_inbound(.key; .value))),
      outbounds: ([{protocol: "freedom", tag: "direct"}] + (if $warp == null then [] else [$warp] end)
        + ($preferred | map({tag: .tag, targetStrategy: .targetStrategy} + if .warp then
          # loopback 保留 XUDP 数据报的逐包目标，再交给共享 WireGuard。
          {protocol: "loopback", settings: {inboundTag: "rainbow-warp-resolved"}}
        else
          # Freedom 的逐包解析策略在不同内核版本中分别从 settings 和 sockopt 读取。
          {protocol: "freedom", settings: {targetStrategy: .targetStrategy},
           streamSettings: {sockopt: {domainStrategy: .targetStrategy}}}
        end)))
    } + if ($rules | length) > 0 then {routing: {rules: $rules}} else {} end
  '
}

# 从 nodes.json 全量渲染 sing-box config.json 到 stdout
render_sing_box_config() {
  local nodes_json has_warp warp_json='null'
  nodes_json=$(nodes_read)
  has_warp=$(jq '[.[] | select(.core == "sing-box" and .warp == true)] | length > 0' <<<"$nodes_json")
  if [[ "$has_warp" == "true" ]]; then
    load_warp_vars || return 1
    warp_json=$(jq -n \
      --arg secret "$WARP_PRIVATE_KEY" \
      --arg addresses "$WARP_ADDRESSES" \
      --arg pub "$WARP_PUBLIC_KEY" \
      --arg allowed "$WARP_ALLOWED_IPS" \
      --arg ep_addr "$WARP_ENDPOINT_ADDRESS" \
      --argjson ep_port "$WARP_ENDPOINT_PORT" \
      --argjson mtu "$WARP_MTU" '
      def csv: split(",") | map(gsub("^[ \t]+|[ \t]+$"; "")) | map(select(length > 0));
      {
        type: "wireguard",
        tag: "rainbow-warp",
        system: false,
        mtu: $mtu,
        address: ($addresses | csv),
        private_key: $secret,
        peers: [{
          address: $ep_addr,
          port: $ep_port,
          public_key: $pub,
          allowed_ips: ($allowed | csv)
        }]
      }')
  fi

  jq -n \
    --argjson nodes "$nodes_json" \
    --argjson warp "$warp_json" \
    --arg acme_cert "$ACME_CERT" \
    --arg acme_key "$ACME_KEY" \
    --arg self_cert "$SELF_CERT" \
    --arg self_key "$SELF_KEY" '
    def make_inbound($k; $n):
      ($n.type) as $t |
      (if $n.tls_mode == "acme" then $acme_cert else $self_cert end) as $cert |
      (if $n.tls_mode == "acme" then $acme_key else $self_key end) as $key |
      ({
        type: $t,
        tag: ("rainbow-" + $k),
        listen: "::",
        listen_port: $n.port,
        users: [
          {name: "rainbow", password: $n.password}
          + if $t == "tuic" then {uuid: $n.uuid} else {} end
        ],
        tls: ({enabled: true, certificate_path: $cert, key_path: $key}
          + if $t == "tuic" then {alpn: ["h3"]} else {} end)
      } + if $t == "tuic" then {
        congestion_control: "bbr",
        zero_rtt_handshake: false
      } else {} end);

    ($nodes | to_entries | map(select(.value.core == "sing-box"))) as $items |
    ($items | map(select(.value.warp == true))) as $warp_nodes |
    (["prefer_ipv4", "prefer_ipv6"] | map(. as $strategy | {
      inbound: ($items | map(select(.value.warp_ip_strategy == $strategy) | "rainbow-" + .key)),
      action: "resolve", strategy: $strategy
    }) | map(select(.inbound | length > 0))) as $resolve_rules |
    ($resolve_rules + if ($warp_nodes | length) > 0 then
      [{inbound: ($warp_nodes | map("rainbow-" + .key)), action: "route", outbound: "rainbow-warp"}]
      else [] end) as $rules |
    {
      log: {level: "info"},
      inbounds: ($items | map(make_inbound(.key; .value))),
      outbounds: [{type: "direct", tag: "direct"}],
      route: ({final: "direct"} + if ($rules | length) > 0 then {rules: $rules} else {} end)
    } + if $warp != null then {endpoints: [$warp]} else {} end
  '
}

# 生成单节点分享链接（直接从 nodes.json 的节点对象渲染）
render_node_uri() {
  local key=$1 node_json=$2 variant=${3:-} origin=${4:-} prefix label
  prefix=$(node_host_prefix)
  label="${prefix}-${variant:-$(node_short_tag "$key")}"

  jq -r --arg share_label "$label" --arg variant "$variant" --arg origin "$origin" '
    def is_ws: .type == "ws" or .type == "tunnel-quick" or .type == "tunnel-named";
    def is_cf_h2: .type == "xhttp-tls" and .cf_cdn == true;
    def has_preferred: (.preferred_address // "") != "";
    # 旧节点没有 preferred_port，保留原本使用的客户端端口。
    def cf_port: if has_preferred then (.preferred_port // .client_port // 443)
                 else (.client_port // 443) end;
    def fmt_host: if (contains(":") and (startswith("[") | not)) then "[" + . + "]" else . end;
    ((if is_cf_h2 and $variant == "IP-H2" then $origin
      elif (is_ws or is_cf_h2) then
        if has_preferred then .preferred_address else .sni end
      else .address end) | fmt_host) as $host |
    ($share_label + (if .warp then "-WARP" else "" end) | @uri) as $tag |
    if .type == "raw" then
      "vless://\(.uuid)@\($host):\(.port)?encryption=none&flow=xtls-rprx-vision&security=reality&sni=\(.sni)&fp=chrome&pbk=\(.public_key)&sid=\(.short_id)&type=tcp&headerType=none#\($tag)"
    elif .type == "xhttp" then
      "vless://\(.uuid)@\($host):\(.port)?encryption=none&security=reality&sni=\(.sni)&fp=chrome&pbk=\(.public_key)&sid=\(.short_id)&type=xhttp&path=\(.path | @uri)&mode=auto#\($tag)"
    elif is_cf_h2 and $variant == "IP-H2" then
      "vless://\(.uuid)@\($host):\(.port)?encryption=none&security=tls&sni=\(.sni)&alpn=h2&type=xhttp&path=\(.path | @uri)&mode=auto#\($tag)"
    elif is_cf_h2 then
      (if $variant == "CDN-H3" then ["h3", "packet-up"] else ["h2", "auto"] end) as $http |
      "vless://\(.uuid)@\($host):\(cf_port)?encryption=none&security=tls&sni=\(.sni)&fp=chrome&alpn=\($http[0])&type=xhttp&host=\(.sni)&path=\(.path | @uri)&mode=\($http[1])#\($tag)"
    elif (.type == "xhttp-tls" or .type == "xhttp-h3") then
      "vless://\(.uuid)@\($host):\(.port)?encryption=none&security=tls&sni=\(.sni)&alpn=\(if .type == "xhttp-tls" then "h2" else "h3" end)&type=xhttp&path=\(.path | @uri)&mode=auto#\($tag)"
    elif is_ws then
      "vless://\(.uuid)@\($host):\(cf_port)?encryption=\(.encryption | @uri)&security=tls&sni=\(.sni)&fp=chrome&type=ws&host=\(.sni)&path=\(.path | @uri)#\($tag)"
    elif .type == "tuic" then
      "tuic://\(.uuid):\(.password)@\($host):\(.port)?congestion_control=bbr&alpn=h3&sni=\(.sni)&udp_relay_mode=native"
      + (if .tls_mode == "self" then "&allow_insecure=1" else "" end)
      + "#\($tag)"
    elif .type == "anytls" then
      "anytls://\(.password)@\($host):\(.port)/?sni=\(.sni)"
      + (if .tls_mode == "self" then "&insecure=1" else "" end)
      + "#\($tag)"
    elif .type == "hysteria2" then
      "hysteria2://\(.password)@\($host):\(.port)/?sni=\(.sni)"
      + (if .tls_mode == "self" then "&insecure=1&pinSHA256=\(.cert_sha256)" else "" end)
      + "#\($tag)"
    else "" end
  ' <<<"$node_json"
}

# CDN H2 节点可用多种客户端入口，均指向同一个源站入站。
render_node_links() {
  local key=$1 node_json=$2 origin
  if [[ "$key" != "xhttp-tls" ]] || ! is_cf_cdn_node "$node_json"; then
    render_node_uri "$key" "$node_json"
    return
  fi

  origin=$(origin_ip_hint)
  if is_ip_address "$origin"; then
    printf '  IP-H2\n'
    render_node_uri "$key" "$node_json" "IP-H2" "$origin"
  else
    printf '  未检测到源站公网 IP，跳过直连链接。\n'
  fi
  printf '  CDN-H2\n'
  render_node_uri "$key" "$node_json" "CDN-H2"
  printf '  CDN-H3\n'
  render_node_uri "$key" "$node_json" "CDN-H3"
}

is_cf_cdn_node() {
  jq -e '.type == "ws" or (.type == "xhttp-tls" and .cf_cdn == true)' <<<"$1" >/dev/null 2>&1
}

format_uri_host() {
  local host=$1
  if [[ "$host" == *:* && "$host" != \[* ]]; then
    printf '[%s]' "$host"
  else
    printf '%s' "$host"
  fi
}

origin_ip_hint() {
  if [[ -n "$PUBLIC_IPV4" ]]; then
    printf '%s' "$PUBLIC_IPV4"
  elif [[ -n "$PUBLIC_IPV6" ]]; then
    printf '%s' "$PUBLIC_IPV6"
  else
    printf '服务器 IP'
  fi
}

node_egress_label() {
  jq -r '
    (if .warp == true then "WARP" else "直出" end) +
    (if .warp_ip_strategy == "prefer_ipv4" then " · 优先 IPv4"
     elif .warp_ip_strategy == "prefer_ipv6" then " · 优先 IPv6"
     else "" end)' <<<"$1"
}

node_summary_line() {
  local key=$1 node_json=$2 title egress port
  title=$(node_type_title "$key")
  egress=$(node_egress_label "$node_json")
  port=$(jq -r '.port' <<<"$node_json")
  printf '%s  [端口: %s | 出站: %s]' "$title" "$port" "$egress"
}

render_cf_cdn_checklist() {
  local node_json=$1 indent=${2:-"    "}
  local type sni port link_port preferred origin_ip ssl_hint pref_host
  type=$(jq -r '.type' <<<"$node_json")
  sni=$(jq -r '.sni' <<<"$node_json")
  port=$(jq -r '.port' <<<"$node_json")
  preferred=$(jq -r '.preferred_address // ""' <<<"$node_json")
  link_port=$(jq -r 'if (.preferred_address // "") != "" then (.preferred_port // .client_port // 443)
                    else (.client_port // 443) end' <<<"$node_json")
  origin_ip=$(origin_ip_hint)

  ssl_hint="SSL/TLS 设为 Full (strict)"
  [[ "$type" == "xhttp-tls" ]] && ssl_hint+="，并确保开启 HTTP/2 to Origin"

  printf '%s1. DNS 解析：%s -> %s（开启小黄云），%s\n' "$indent" "$sni" "$origin_ip" "$ssl_hint"
  if [[ "$port" != "$link_port" ]]; then
    printf '%s2. 回源规则：Origin Rule 匹配 Hostname 等于 %s -> 目标端口改写为 %s（放行 TCP %s）\n' \
      "$indent" "$sni" "$port" "$port"
  else
    printf '%s2. 防火墙：分享链接端口与源站一致，放行 TCP %s\n' "$indent" "$port"
  fi
  if [[ -n "$preferred" ]]; then
    pref_host=$(format_uri_host "$preferred")
    printf '%s3. 服务域名及端口：客户端连 %s:%s（SNI 仍为 %s）\n' "$indent" "$pref_host" "$link_port" "$sni"
  else
    printf '%s3. 服务域名：可在「编辑节点」更改客户端连接地址\n' "$indent"
  fi
}

render_deploy_tips() {
  local key=$1 node_json=$2
  local type title sni port address preferred origin_ip transport pref_host addr_host preferred_port
  type=$(jq -r '.type' <<<"$node_json")
  title=$(node_type_title "$key")
  sni=$(jq -r '.sni // ""' <<<"$node_json")
  port=$(jq -r '.port' <<<"$node_json")
  address=$(jq -r '.address // ""' <<<"$node_json")
  preferred=$(jq -r '.preferred_address // ""' <<<"$node_json")
  preferred_port=$(jq -r '.preferred_port // 443' <<<"$node_json")
  origin_ip=$(origin_ip_hint)

  if is_cf_cdn_node "$node_json"; then
    printf '  • %s（Cloudflare CDN）\n' "$title"
    render_cf_cdn_checklist "$node_json" "    "
    return 0
  fi

  case "$type" in
    xhttp-tls|xhttp-h3)
      transport="TCP"
      [[ "$type" == "xhttp-h3" ]] && transport="UDP"
      printf '  • %s（直连）\n' "$title"
      if is_ip_address "$address"; then
        addr_host=$(format_uri_host "$address")
        printf '    1. 直连配置：默认直连 %s:%s，无需 DNS 解析，请放行 %s %s\n' \
          "$addr_host" "$port" "$transport" "$port"
      else
        printf '    1. DNS 解析：将 %s 解析到 %s（关闭小黄云，仅 DNS），并放行 %s %s\n' \
          "$address" "$origin_ip" "$transport" "$port"
      fi
      ;;
    tunnel-named)
      printf '  • %s\n' "$title"
      printf '    1. 隧道路由：Cloudflare Zero Trust Published Application 配置 %s -> http://127.0.0.1:%s\n' \
        "$sni" "$port"
      if [[ -n "$preferred" ]]; then
        pref_host=$(format_uri_host "$preferred")
        printf '    2. 服务域名及端口：客户端连 %s:%s（SNI 仍为 %s），隧道 Hostname 仍保持 %s\n' \
          "$pref_host" "$preferred_port" "$sni" "$sni"
      else
        printf '    2. 服务域名：可在「编辑节点」更改客户端连接地址，无需改动隧道路由\n'
      fi
      ;;
    tunnel-quick)
      if [[ -n "$preferred" ]]; then
        pref_host=$(format_uri_host "$preferred")
        printf '  • %s\n' "$title"
        printf '    1. 服务域名及端口：客户端连 %s:%s（SNI 为临时域名 %s）\n' "$pref_host" "$preferred_port" "$sni"
      fi
      ;;
  esac
}

render_edit_tips() {
  local orig_json=$1 draft_json=$2
  local type old_sni new_sni old_port new_port old_cport new_cport
  local old_pref new_pref old_pref_port new_pref_port old_addr new_addr origin_ip transport pref_host addr_host
  local -a lines=()

  type=$(jq -r '.type' <<<"$draft_json")
  old_sni=$(jq -r '.sni // ""' <<<"$orig_json")
  new_sni=$(jq -r '.sni // ""' <<<"$draft_json")
  old_port=$(jq -r '.port' <<<"$orig_json")
  new_port=$(jq -r '.port' <<<"$draft_json")
  old_cport=$(jq -r '.client_port // 443' <<<"$orig_json")
  new_cport=$(jq -r '.client_port // 443' <<<"$draft_json")
  old_pref=$(jq -r '.preferred_address // ""' <<<"$orig_json")
  new_pref=$(jq -r '.preferred_address // ""' <<<"$draft_json")
  old_pref_port=$(jq -r '.preferred_port // .client_port // 443' <<<"$orig_json")
  new_pref_port=$(jq -r '.preferred_port // .client_port // 443' <<<"$draft_json")
  old_addr=$(jq -r '.address // ""' <<<"$orig_json")
  new_addr=$(jq -r '.address // ""' <<<"$draft_json")
  origin_ip=$(origin_ip_hint)

  if is_cf_cdn_node "$draft_json"; then
    local pref_changed=0 link_port=$new_cport
    [[ "$old_pref" != "$new_pref" || ( -n "$new_pref" && "$old_pref_port" != "$new_pref_port" ) ]] && pref_changed=1
    [[ -z "$new_pref" ]] || link_port=$new_pref_port

    if [[ "$old_sni" != "$new_sni" ]]; then
      lines+=("DNS 解析：将新域名 ${new_sni} 指向 ${origin_ip}（开启小黄云），SSL/TLS 设为 Full (strict)")
    fi
    if [[ "$old_sni" != "$new_sni" || "$old_port" != "$new_port" || "$old_cport" != "$new_cport" ]] || (( pref_changed )); then
      if [[ "$link_port" != "$new_port" ]]; then
        lines+=("回源规则：确认 Origin Rule 将 ${new_sni} 的目标端口设为 ${new_port}（放行 TCP ${new_port}）")
      elif [[ "$old_port" != "$new_port" ]]; then
        lines+=("防火墙：放行 TCP ${new_port}；若已有 Origin Rule，确认其目标端口也是 ${new_port}")
      fi
    fi

    if (( pref_changed )); then
      if [[ -n "$new_pref" ]]; then
        pref_host=$(format_uri_host "$new_pref")
        lines+=("服务域名：客户端改连 ${pref_host}:${link_port}（SNI 为 ${new_sni}），请重新导入链接")
      else
        lines+=("服务域名：已恢复为 ${new_sni}:${link_port}，请重新导入链接")
      fi
    elif [[ "$old_cport" != "$new_cport" ]]; then
      local cf_port_label="服务端口"
      if [[ -n "$new_pref" ]]; then
        lines+=("${cf_port_label}：业务域名端口改为 ${new_cport}，当前入口仍使用 ${link_port}")
      else
        lines+=("${cf_port_label}：连接端口已更新为 ${link_port}，请重新导入分享链接")
      fi
    fi
  else
    case "$type" in
      xhttp-tls|xhttp-h3)
        if [[ "$old_port" != "$new_port" || "$old_addr" != "$new_addr" ]]; then
          transport="TCP"
          [[ "$type" == "xhttp-h3" ]] && transport="UDP"
          if is_ip_address "$new_addr"; then
            addr_host=$(format_uri_host "$new_addr")
            lines+=("直连配置：客户端将直连 ${addr_host}:${new_port}，请放行 ${transport} ${new_port}")
          else
            lines+=("DNS 解析：请确认 ${new_addr} 指向 ${origin_ip}（关闭小黄云，仅 DNS），并放行 ${transport} ${new_port}")
          fi
        fi
        ;;
      tunnel-quick|tunnel-named)
        if [[ "$type" == "tunnel-named" && ( "$old_sni" != "$new_sni" || "$old_port" != "$new_port" ) ]]; then
          lines+=("隧道路由：请同步更新 Cloudflare Zero Trust Published Application 为 ${new_sni} -> http://127.0.0.1:${new_port}")
        fi
        if [[ "$old_pref" != "$new_pref" || ( -n "$new_pref" && "$old_pref_port" != "$new_pref_port" ) ]]; then
          if [[ -n "$new_pref" ]]; then
            pref_host=$(format_uri_host "$new_pref")
            lines+=("服务域名：客户端改连 ${pref_host}:${new_pref_port}（SNI 和 WebSocket Host 为 ${new_sni}），请重新导入链接")
          else
            lines+=("服务域名：已恢复为 ${new_sni}:443，请重新导入链接")
          fi
        fi
        ;;
    esac
  fi

  (( ${#lines[@]} > 0 )) || return 0
  local idx=1 line
  for line in "${lines[@]}"; do
    printf '  %d. %s\n' "$idx" "$line"
    ((idx++))
  done
}

apply_core() {
  local core=$1
  local home cfg svc label tmp_dir tmp_cfg backup_cfg="" was_active=0
  local -a check_cmd=()

  if [[ "$core" == "xray" ]]; then
    home=$XRAY_HOME
    cfg=$XRAY_CONFIG
    svc=$XRAY_SERVICE
    label="Xray"
    check_cmd=("$XRAY_BIN" run -test -config)
  else
    home=$SING_BOX_HOME
    cfg=$SING_BOX_CONFIG
    svc=$SING_BOX_SERVICE
    label="sing-box"
    check_cmd=("$SING_BOX_BIN" check -c)
  fi

  install -d -m 0755 "$home" || return 1
  tmp_dir=$(mktemp -d "${home}/.apply.XXXXXX") || return 1
  tmp_cfg="${tmp_dir}/config.json"

  if [[ "$core" == "xray" ]]; then
    if ! render_xray_config > "$tmp_cfg"; then
      rm -rf "$tmp_dir"
      ui_error "${label} 配置生成失败"
      return 1
    fi
  else
    if ! render_sing_box_config > "$tmp_cfg"; then
      rm -rf "$tmp_dir"
      ui_error "${label} 配置生成失败"
      return 1
    fi
  fi

  if ! "${check_cmd[@]}" "$tmp_cfg" >/dev/null; then
    rm -rf "$tmp_dir"
    ui_error "${label} 配置校验失败"
    return 1
  fi

  # config-only 由调用方负责备份和重启，避免部分内核先加载新证书。
  if [[ "${2:-}" != "config-only" ]] && systemctl is-active --quiet "$svc" 2>/dev/null; then
    was_active=1
  fi

  if [[ "${2:-}" != "config-only" && -f "$cfg" ]]; then
    backup_cfg="${tmp_dir}/config.bak.json"
    cp -p "$cfg" "$backup_cfg" || { rm -rf "$tmp_dir"; return 1; }
  fi

  if ! chmod 0600 "$tmp_cfg" || ! mv -f "$tmp_cfg" "$cfg"; then
    rm -rf "$tmp_dir"
    ui_error "${label} 配置文件写入失败"
    return 1
  fi

  if [[ "${2:-}" != "config-only" ]] && ! run_spin "正在重启 ${label}..." systemctl restart "$svc"; then
    if [[ -n "$backup_cfg" ]]; then
      mv -f "$backup_cfg" "$cfg"
      if (( was_active )); then
        if ! systemctl restart "$svc" >/dev/null 2>&1; then
          ui_warn "${label} 已恢复旧配置文件，但重启原服务失败，请手动检查：systemctl status ${svc}"
        fi
      fi
    else
      rm -f "$cfg"
    fi
    rm -rf "$tmp_dir"
    return 1
  fi

  rm -rf "$tmp_dir"
  return 0
}

apply_core_if_installed() {
  local core=$1
  if [[ "$core" == "xray" && -x "$XRAY_BIN" ]]; then
    apply_core xray
  elif [[ "$core" == "sing-box" && -x "$SING_BOX_BIN" ]]; then
    apply_core sing-box
  fi
}

# 尝试应用受影响的内核配置；若任一内核失败，回滚 nodes.json 与已应用的内核
apply_cores_with_rollback() {
  local orig_nodes=$1 need_xray=$2 need_sb=$3
  local applied_xray=0

  if (( need_xray )); then
    if apply_core xray; then
      applied_xray=1
    else
      nodes_write "$orig_nodes"
      return 1
    fi
  fi

  if (( need_sb )); then
    if ! apply_core sing-box; then
      nodes_write "$orig_nodes"
      if (( applied_xray )); then
        apply_core xray || ui_warn "已恢复节点记录，但回滚 Xray 配置失败，请手动检查：systemctl status ${XRAY_SERVICE}"
      fi
      return 1
    fi
  fi

  return 0
}

save_and_apply_node() {
  local key=$1 core=$2 draft_json=$3 orig_json=$4
  local old_port new_port unit_file unit_bak=""
  old_port=$(jq -r '.port // empty' <<<"$orig_json")
  new_port=$(jq -r '.port // empty' <<<"$draft_json")
  unit_file="$SYSTEMD_DIR/${CF_QUICK_SERVICE}.service"

  nodes_set "$key" "$draft_json"
  if ! apply_core "$core"; then
    nodes_set "$key" "$orig_json"
    return 1
  fi

  if [[ "$key" == "tunnel-quick" && "$new_port" != "$old_port" ]]; then
    if [[ -f "$unit_file" ]]; then
      unit_bak=$(mktemp)
      cp "$unit_file" "$unit_bak"
    fi
    if ! setup_quick_tunnel_service "$new_port"; then
      nodes_set "$key" "$orig_json"
      apply_core "$core" || ui_warn "已恢复节点记录，但回滚 Xray 配置失败，请手动检查：systemctl status ${XRAY_SERVICE}"
      if [[ -n "$unit_bak" ]]; then
        install -m 0644 "$unit_bak" "$unit_file"
        rm -f "$unit_bak"
        systemctl daemon-reload >/dev/null 2>&1 || true
        systemctl restart "$CF_QUICK_SERVICE" >/dev/null 2>&1 || true
      else
        rm -f "$unit_file"
        systemctl daemon-reload >/dev/null 2>&1 || true
      fi
      return 1
    fi
    [[ -n "$unit_bak" ]] && rm -f "$unit_bak"
  fi
}

# ==============================================================================
# Cloudflare Tunnel 服务管理
# ==============================================================================

quick_tunnel_refresh() {
  local host=""
  for _ in $(seq 1 30); do
    if [[ -s "$CF_QUICK_LOG" ]]; then
      host=$(grep -Eo '[a-z0-9-]+\.trycloudflare\.com' "$CF_QUICK_LOG" | tail -n 1 || true)
      [[ -n "$host" ]] && break
    fi
    sleep 1
  done
  [[ -n "$host" ]] || { ui_error "未获取到临时隧道域名"; return 1; }

  local next
  next=$(nodes_read | jq --arg h "$host" 'if .["tunnel-quick"] then .["tunnel-quick"].sni = $h else . end')
  nodes_write "$next"
  ui_info "临时隧道域名已更新：$host"
}

setup_quick_tunnel_service() {
  local port=$1
  ensure_cloudflared || return 1
  cat > "$SYSTEMD_DIR/${CF_QUICK_SERVICE}.service" <<EOF
[Unit]
Description=Rainbow Cloudflare Quick Tunnel
After=network-online.target ${XRAY_SERVICE}.service
Wants=${XRAY_SERVICE}.service

[Service]
ExecStartPre=$(command -v truncate) -s 0 $CF_QUICK_LOG
ExecStart=$CF_BIN tunnel --config /dev/null --no-autoupdate --url http://127.0.0.1:${port}
ExecStartPost=$RAINBOW_BIN --quick-tunnel-refresh
Restart=always
RestartSec=5s
TimeoutStartSec=45s
StandardOutput=append:$CF_QUICK_LOG
StandardError=append:$CF_QUICK_LOG

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable "$CF_QUICK_SERVICE" >/dev/null 2>&1 || true
  run_spin "正在启动 Cloudflare 临时隧道并获取域名..." systemctl restart "$CF_QUICK_SERVICE"
}

setup_named_tunnel_service() {
  local token=$1
  ensure_cloudflared || return 1
  install -d -m 0700 "$CF_HOME"
  printf '%s\n' "$token" > "$CF_NAMED_TOKEN"
  chmod 0600 "$CF_NAMED_TOKEN"
  cat > "$SYSTEMD_DIR/${CF_NAMED_SERVICE}.service" <<EOF
[Unit]
Description=Rainbow Cloudflare Named Tunnel
After=network-online.target ${XRAY_SERVICE}.service
Wants=${XRAY_SERVICE}.service

[Service]
ExecStart=$CF_BIN tunnel --no-autoupdate run --token-file $CF_NAMED_TOKEN
Restart=always
RestartSec=5s

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable "$CF_NAMED_SERVICE" >/dev/null 2>&1 || true
  run_spin "正在启动 Cloudflare 固定隧道..." systemctl restart "$CF_NAMED_SERVICE"
}

restart_named_tunnel_and_wait() {
  local invocation attempt
  run_spin "正在重启 Cloudflare 固定隧道..." systemctl restart "$CF_NAMED_SERVICE" || return 1

  ui_info "正在等待 Cloudflare 隧道连接..."
  for ((attempt=0; attempt<20; attempt++)); do
    # Type=simple 的重启成功不代表已连上；只看本次服务实例的日志。
    invocation=$(systemctl show --property=InvocationID --value "$CF_NAMED_SERVICE") || return 1
    if [[ -n "$invocation" ]] && systemctl is-active --quiet "$CF_NAMED_SERVICE" &&
      journalctl --quiet --no-pager -o cat "_SYSTEMD_INVOCATION_ID=$invocation" |
        grep -F 'Registered tunnel connection' >/dev/null; then
      return 0
    fi
    sleep 1
  done
  return 1
}

update_named_tunnel_token() {
  local token=$1 tmp_dir
  if [[ ! -f "$CF_NAMED_TOKEN" ]] || ! tmp_dir=$(mktemp -d "$CF_HOME/.token.XXXXXX"); then
    ui_error "无法备份原隧道 Token，未作修改。"
    return 1
  fi
  if ! install -m 0600 "$CF_NAMED_TOKEN" "$tmp_dir/old" ||
     ! (umask 077; printf '%s\n' "$token" > "$tmp_dir/new") ||
     ! mv -f "$tmp_dir/new" "$CF_NAMED_TOKEN"; then
    rm -rf "$tmp_dir"
    ui_error "写入隧道 Token 失败，未作修改。"
    return 1
  fi

  if restart_named_tunnel_and_wait; then
    rm -rf "$tmp_dir"
    return 0
  fi

  if ! mv -f "$tmp_dir/old" "$CF_NAMED_TOKEN"; then
    ui_error "恢复原 Token 失败，备份保留在：$tmp_dir/old"
    return 1
  fi
  rm -rf "$tmp_dir"
  ui_error "新 Token 未能连通，已恢复原 Token。"
  if ! restart_named_tunnel_and_wait; then
    ui_warn "旧 Token 也未能连通，请检查：journalctl -u $CF_NAMED_SERVICE -n 30"
  fi
  return 1
}

# ==============================================================================
# 节点通用辅助
# ==============================================================================

prompt_address() {
  local default_addr=${1:-} addr
  while true; do
    addr=$(ui_input "节点连接地址 (IP 或域名)：" "$default_addr") || return 1
    if [[ -z "$addr" ]]; then
      ui_warn "地址不能为空"
      continue
    fi
    if valid_address "$addr"; then
      printf '%s\n' "$addr"
      return 0
    fi
    ui_warn "连接地址格式无效（请输入合法 IPv4、IPv6 或域名，勿包含端口）：${addr}"
    default_addr=$addr
  done
}

prompt_optional_address() {
  local prompt=$1 default_addr=${2:-} placeholder=${3:-可选} addr
  while true; do
    addr=$(ui_input "$prompt" "$default_addr" "$placeholder") || return 1
    if [[ -z "$addr" ]] || valid_address "$addr"; then
      printf '%s\n' "$addr"
      return 0
    fi
    ui_warn "地址格式无效（请输入合法 IPv4、IPv6 或域名，勿包含端口）：${addr}"
    default_addr=$addr
  done
}

prompt_preferred_port() {
  local default_port=${1:-443} value
  while true; do
    value=$(ui_input "服务端口（留空使用 443）：" "$default_port") || return 1
    value=${value:-443}
    if valid_port "$value"; then
      printf '%s\n' "$((10#$value))"
      return 0
    fi
    ui_warn "端口号必须在 1-65535 之间"
  done
}

generate_vless_enc() {
  local out dec enc
  out=$("$XRAY_BIN" vlessenc) || return 1
  dec=$(awk -F '"' '/"decryption"/ {v=$4} END {print v}' <<<"$out")
  enc=$(awk -F '"' '/"encryption"/ {v=$4} END {print v}' <<<"$out")
  [[ -n "$dec" && -n "$enc" ]] || return 1
  printf '%s\t%s\n' "$dec" "$enc"
}

# ==============================================================================
# 查看节点、编辑节点、卸载节点与一键卸载
# ==============================================================================

show_all_nodes() {
  ui_title "查看节点"
  local nodes_json rows key node_json uri
  nodes_json=$(nodes_read)
  rows=$(
    jq -r 'keys_unsorted[]' <<<"$nodes_json" | while IFS= read -r key; do
      [[ -n "$key" ]] || continue
      printf '%s\t%s\n' "$(node_type_title "$key")" "$key"
    done | LC_ALL=C sort
  )
  if [[ -z "$rows" ]]; then
    gum style --faint "当前尚未搭建任何节点。"
    return 0
  fi

  while IFS=$'\t' read -r _ key; do
    node_json=$(jq -c --arg k "$key" '.[$k]' <<<"$nodes_json")
    uri=$(render_node_links "$key" "$node_json")
    gum style --foreground 212 --bold "$(node_summary_line "$key" "$node_json")"
    printf '%s\n\n' "$uri"
  done <<<"$rows"
}

node_proto() {
  case "$1" in
    xhttp-h3|tuic|hysteria2) printf 'udp\n' ;;
    *) printf 'tcp\n' ;;
  esac
}

node_port_conflict() {
  local self_key=$1 port=$2
  nodes_read | jq -e --arg k "$self_key" --argjson p "$port" \
    'to_entries | any(.key != $k and .value.port == $p)' >/dev/null 2>&1
}

port_occupied() {
  local self_key=$1 port=$2 proto=${3:-tcp}
  node_port_conflict "$self_key" "$port" && return 0
  local own_port
  own_port=$(nodes_read | jq -r --arg k "$self_key" '.[$k].port // empty')
  [[ "$own_port" == "$port" ]] && return 1
  local ss_flag="-tln"
  [[ "$proto" == "udp" ]] && ss_flag="-uln"
  ss "$ss_flag" 2>/dev/null | awk 'NR>1 {print $4}' | grep -E ":${port}$" >/dev/null
}

manage_edit_node() {
  ui_title "编辑节点"
  local nodes_json keys key
  nodes_json=$(nodes_read)
  keys=$(jq -r 'keys[]' <<<"$nodes_json")
  if [[ -z "$keys" ]]; then
    gum style --faint "当前没有可编辑的节点。"
    ui_pause
    return 0
  fi

  local -a node_options=()
  local title port chosen
  while IFS= read -r key; do
    [[ -n "$key" ]] || continue
    title=$(node_type_title "$key")
    port=$(jq -r --arg k "$key" '.[$k].port' <<<"$nodes_json")
    node_options+=("${key}  |  ${title} (端口 ${port})")
  done <<<"$keys"
  node_options+=("返回主菜单")

  chosen=$(ui_choose "选择要编辑的节点：" "${node_options[@]}") || return 0
  [[ "$chosen" == "返回主菜单" ]] && return 0
  key=$(awk '{print $1}' <<<"$chosen")

  local orig_json draft_json core type old_port
  orig_json=$(jq -c --arg k "$key" '.[$k]' <<<"$nodes_json")
  draft_json=$orig_json
  core=$(jq -r '.core' <<<"$orig_json")
  type=$(jq -r '.type' <<<"$orig_json")
  old_port=$(jq -r '.port' <<<"$orig_json")

  while true; do
    ui_title "编辑节点 · $(node_type_title "$key")"
    if [[ "$draft_json" != "$orig_json" ]]; then
      gum style --foreground 214 "● 有未保存的修改（选择「保存并应用」生效）"
      printf '\n'
    fi

    local address sni path preferred tls_mode enc client_port cf_cdn warp_label ip_label enc_label pref_label preferred_port
    port=$(jq -r '.port' <<<"$draft_json")
    address=$(jq -r '.address // ""' <<<"$draft_json")
    sni=$(jq -r '.sni // ""' <<<"$draft_json")
    path=$(jq -r '.path // ""' <<<"$draft_json")
    preferred=$(jq -r '.preferred_address // ""' <<<"$draft_json")
    preferred_port=$(jq -r 'if (.preferred_address // "") != "" then (.preferred_port // .client_port // 443) else (.client_port // 443) end' <<<"$draft_json")
    tls_mode=$(jq -r '.tls_mode // ""' <<<"$draft_json")
    enc=$(jq -r '.encryption // "none"' <<<"$draft_json")
    cf_cdn=$(jq -r '.cf_cdn // false' <<<"$draft_json")

    IFS=$'\t' read -r warp_label ip_label < <(jq -r '
      [if .warp == true then "开启" else "关闭（直出）" end,
       if .warp_ip_strategy == "prefer_ipv4" then "优先 IPv4"
       elif .warp_ip_strategy == "prefer_ipv6" then "优先 IPv6"
       else "默认" end] | @tsv' <<<"$draft_json")
    [[ "$enc" != "none" ]] && enc_label="已启用" || enc_label="未启用"
    pref_label=${preferred:-${sni:-（等待隧道域名）}}

    local -a items=()
    case "$type" in
      raw)
        items=(
          "监听端口         : ${port}"
          "连接地址         : ${address}"
          "REALITY 伪装域名 : ${sni}"
          "重置凭据 (UUID 与 REALITY 密钥)"
        )
        ;;
      xhttp)
        items=(
          "监听端口         : ${port}"
          "连接地址         : ${address}"
          "REALITY 伪装域名 : ${sni}"
          "XHTTP 路径       : ${path}"
          "重置凭据 (UUID 与 REALITY 密钥)"
        )
        ;;
      xhttp-tls)
        if [[ "$cf_cdn" == "true" ]]; then
          client_port=$preferred_port
          items=(
            "监听端口 (源站)  : ${port}"
            "服务域名         : ${pref_label}"
            "服务端口         : ${client_port}"
          )
          items+=(
            "XHTTP 路径       : ${path}"
            "重置凭据 (UUID)"
          )
        else
          items=(
            "监听端口 (TCP)   : ${port}"
            "连接地址         : ${address}"
            "XHTTP 路径       : ${path}"
            "重置凭据 (UUID)"
          )
        fi
        ;;
      xhttp-h3)
        items=(
          "监听端口 (UDP)   : ${port}"
          "连接地址         : ${address}"
          "TLS 域名         : ${sni}"
          "XHTTP 路径       : ${path}"
          "重置凭据 (UUID)"
        )
        ;;
      ws)
        client_port=$(jq -r '.client_port // 443' <<<"$draft_json")
        items=(
          "监听端口 (源站)  : ${port}"
          "业务域名         : ${sni}"
          "服务域名         : ${pref_label}"
          "服务端口         : ${preferred_port}"
        )
        [[ -n "$preferred" ]] && items+=("业务域名端口     : ${client_port}")
        items+=(
          "WebSocket 路径   : ${path}"
          "VLESS ENC        : ${enc_label}"
          "重置凭据 (UUID)"
        )
        ;;
      tunnel-quick|tunnel-named)
        [[ "$type" == "tunnel-named" ]] && items+=("固定隧道域名     : ${sni}")
        items+=(
          "本地回源端口     : ${port}"
          "服务域名         : ${pref_label}"
        )
        [[ -n "$preferred" ]] && items+=("服务端口         : ${preferred_port}")
        items+=(
          "WebSocket 路径   : ${path}"
          "VLESS ENC        : ${enc_label}"
          "重置凭据 (UUID)"
        )
        [[ "$type" == "tunnel-named" ]] && items+=("修改 Cloudflare Tunnel Token")
        ;;
      tuic|anytls|hysteria2)
        items=(
          "监听端口         : ${port}"
          "连接地址         : ${address}"
        )
        [[ "$tls_mode" == "acme" ]] && items+=("TLS SNI          : ${sni}")
        items+=("重置凭据")
        ;;
    esac
    items+=(
      "WARP 出站        : ${warp_label}"
      "出站 IP 优先级   : ${ip_label}"
      "保存并应用" "放弃并返回"
    )

    local picked new_val
    picked=$(ui_choose "选择要微调的项目（Esc 放弃修改）：" "${items[@]}") || return 0

    case "$picked" in
      "监听端口"*|"本地回源端口"*)
        new_val=$(ui_input "新端口号：" "$port") || continue
        if ! valid_port "$new_val"; then
          ui_error "端口号必须在 1-65535 之间"
          ui_pause
          continue
        fi
        if port_occupied "$key" "$new_val" "$(node_proto "$type")"; then
          ui_error "端口 ${new_val} 已被其他节点或进程占用"
          ui_pause
          continue
        fi
        draft_json=$(jq -c --argjson p "$new_val" '.port = $p' <<<"$draft_json")
        ;;

      "服务端口"*|"业务域名端口"*)
        if [[ "$picked" == "服务端口"* && -n "$preferred" ]]; then
          new_val=$(prompt_preferred_port "$preferred_port") || continue
          draft_json=$(jq -c --argjson p "$new_val" '.preferred_port = $p' <<<"$draft_json")
        else
          new_val=$(ui_choose "选择 Cloudflare HTTPS 入口端口：" 443 2053 2083 2087 2096 8443) || continue
          draft_json=$(jq -c --argjson p "$new_val" '.client_port = $p' <<<"$draft_json")
        fi
        ;;

      "连接地址"*)
        new_val=$(prompt_address "$address") || continue
        draft_json=$(jq -c --arg a "$new_val" '.address = $a' <<<"$draft_json")
        if [[ "$core" == "sing-box" && "$tls_mode" == "acme" ]] && has_valid_acme; then
          local root_d
          root_d=$(acme_domain)
          if [[ "$new_val" == *."$root_d" && "${new_val%."$root_d"}" != *.* ]]; then
            draft_json=$(jq -c --arg s "$new_val" '.sni = $s' <<<"$draft_json")
          fi
        fi
        ;;

      "服务域名"*)
        new_val=$(prompt_optional_address "服务域名（域名或 IP，留空恢复为 ${sni}）：" "${preferred:-$sni}" "可选") || continue
        [[ "$new_val" != "$sni" ]] || new_val=""
        draft_json=$(jq -c --arg pref "$new_val" '
          (if $pref == "" then del(.preferred_port)
           elif (.preferred_address // "") == "" then .preferred_port = 443
           else . end) | .preferred_address = $pref' <<<"$draft_json")
        ;;

      "REALITY 伪装域名"*|"TLS 域名"*|"业务域名"*|"固定隧道域名"*|"TLS SNI"*)
        new_val=$(ui_input "新域名：" "$sni") || continue
        valid_domain "$new_val" || { ui_error "域名格式无效：$new_val"; ui_pause; continue; }
        draft_json=$(jq -c --arg s "$new_val" '.sni = $s' <<<"$draft_json")
        ;;

      "XHTTP 路径"*|"WebSocket 路径"*)
        new_val=$(ui_input "新路径：" "$path") || continue
        [[ -n "$new_val" ]] || { ui_error "路径不能为空"; ui_pause; continue; }
        [[ "$new_val" == /* ]] || new_val="/$new_val"
        draft_json=$(jq -c --arg p "$new_val" '.path = $p' <<<"$draft_json")
        ;;

      "VLESS ENC"*)
        if [[ "$enc" == "none" ]]; then
          local dec_new enc_new
          IFS=$'\t' read -r dec_new enc_new < <(generate_vless_enc) || {
            ui_error "生成 VLESS ENC 密钥失败"
            ui_pause
            continue
          }
          draft_json=$(jq -c --arg d "$dec_new" --arg e "$enc_new" \
            '.decryption = $d | .encryption = $e' <<<"$draft_json")
        else
          draft_json=$(jq -c '.decryption = "none" | .encryption = "none"' <<<"$draft_json")
        fi
        ;;

      "WARP 出站"*)
        new_val=$(ui_choose "选择是否启用 WARP 出站：" "开启" "关闭（直出）") || continue
        case "$new_val" in
          "开启") draft_json=$(jq -c '.warp = true' <<<"$draft_json") ;;
          "关闭（直出）") draft_json=$(jq -c '.warp = false' <<<"$draft_json") ;;
        esac
        ;;

      "出站 IP 优先级"*)
        new_val=$(ui_choose "选择出站 IP 优先级（只影响域名的地址选择，不保证连接失败时回退）：" \
          "默认" "优先 IPv4" "优先 IPv6") || continue
        case "$new_val" in
          "默认") draft_json=$(jq -c 'del(.warp_ip_strategy)' <<<"$draft_json") ;;
          "优先 IPv4") draft_json=$(jq -c '.warp_ip_strategy = "prefer_ipv4"' <<<"$draft_json") ;;
          "优先 IPv6") draft_json=$(jq -c '.warp_ip_strategy = "prefer_ipv6"' <<<"$draft_json") ;;
        esac
        ;;

      "重置凭据"*)
        ui_confirm "确认重新生成该节点的凭据？（旧分享链接将失效）" false || continue
        if [[ "$core" == "xray" ]]; then
          local new_uuid
          new_uuid=$("$XRAY_BIN" uuid)
          draft_json=$(jq -c --arg u "$new_uuid" '.uuid = $u' <<<"$draft_json")
          if [[ "$type" == "raw" || "$type" == "xhttp" ]]; then
            local keys priv_n pub_n sid_n
            keys=$("$XRAY_BIN" x25519)
            priv_n=$(awk -F ': *' 'tolower($1) ~ /^private/ {print $2; exit}' <<<"$keys")
            pub_n=$(awk -F ': *' 'tolower($1) ~ /^(password|public)/ {print $2; exit}' <<<"$keys")
            sid_n=$(random_hex 8)
            draft_json=$(jq -c --arg pk "$priv_n" --arg pbk "$pub_n" --arg sid "$sid_n" \
              '.private_key = $pk | .public_key = $pbk | .short_id = $sid' <<<"$draft_json")
          fi
        else
          local new_pw new_sb_uuid=""
          new_pw=$(random_hex 16)
          draft_json=$(jq -c --arg pw "$new_pw" '.password = $pw' <<<"$draft_json")
          if [[ "$type" == "tuic" ]]; then
            new_sb_uuid=$("$SING_BOX_BIN" generate uuid)
            draft_json=$(jq -c --arg u "$new_sb_uuid" '.uuid = $u' <<<"$draft_json")
          fi
        fi
        ;;

      "修改 Cloudflare Tunnel Token")
        [[ "$type" == "tunnel-named" ]] || continue
        local new_token
        new_token=$(ui_input --password "同一条固定隧道的新 Cloudflare Tunnel Token：") || continue
        if [[ -z "$new_token" ]]; then
          ui_error "Token 不能为空"
        elif ui_confirm "确认立即更换 Token 并重连隧道？（连接会短暂中断；其他编辑不会保存）" false; then
          if update_named_tunnel_token "$new_token"; then
            ui_info "Cloudflare Tunnel Token 已更新，节点已重新连接。"
            printf '\n%s\n' "$(render_node_links "$key" "$orig_json")"
          fi
        else
          unset new_token
          continue
        fi
        unset new_token
        ui_pause
        ;;

      "保存并应用")
        if [[ "$draft_json" == "$orig_json" ]]; then
          ui_info "未作任何修改。"
          ui_pause
          return 0
        fi
        if [[ "$(nodes_read | jq -c --arg k "$key" '.[$k]')" != "$orig_json" ]]; then
          ui_warn "该节点已在其他操作中变更，请重新打开编辑菜单。"
          ui_pause
          return 1
        fi
        if [[ "$core" == "xray" ]] &&
          jq -en --argjson old "$orig_json" --argjson new "$draft_json" '
            def server: del(.client_port, .preferred_address, .preferred_port);
            ($old | server) == ($new | server)' >/dev/null; then
          nodes_set "$key" "$draft_json"
        else
          if [[ $(jq -r '.warp' <<<"$draft_json") == "true" ]]; then
            ensure_warp || { ui_pause; continue; }
          fi
          if ! save_and_apply_node "$key" "$core" "$draft_json" "$orig_json"; then
            ui_error "应用失败，已恢复原节点配置。"
            ui_pause
            continue
          fi
        fi

        local new_port edit_tips
        new_port=$(jq -r '.port' <<<"$draft_json")
        if [[ "$type" == "tunnel-quick" && "$new_port" != "$old_port" ]]; then
          draft_json=$(nodes_read | jq -c '.["tunnel-quick"]')
        fi

        ui_info "$(node_type_title "$key") 节点已更新并生效！"
        printf '\n%s\n' "$(render_node_links "$key" "$draft_json")"
        edit_tips=$(render_edit_tips "$orig_json" "$draft_json")
        if [[ -n "$edit_tips" ]]; then
          printf '\n'
          gum style --foreground 214 --bold "后续配置提醒："
          printf '%s\n' "$edit_tips"
        fi
        ui_pause
        return 0
        ;;

      "放弃并返回")
        return 0
        ;;
    esac
  done
}

remove_nodes_by_keys() {
  local del_keys=$1
  local orig_nodes del_json need_xray=0 need_sb=0 key core
  orig_nodes=$(nodes_read)
  del_json=$(printf '%s\n' "$del_keys" | jq -R 'select(length > 0)' | jq -s .)

  while IFS= read -r key; do
    [[ -n "$key" ]] || continue
    core=$(jq -r --arg k "$key" '.[$k].core // ""' <<<"$orig_nodes")
    if [[ "$core" == "xray" && -x "$XRAY_BIN" ]]; then
      need_xray=1
    elif [[ "$core" == "sing-box" && -x "$SING_BOX_BIN" ]]; then
      need_sb=1
    fi
  done <<<"$del_keys"

  nodes_delete "$del_json"

  if ! apply_cores_with_rollback "$orig_nodes" "$need_xray" "$need_sb"; then
    ui_error "删除失败：内核配置应用失败，已恢复原节点配置。"
    return 1
  fi

  while IFS= read -r key; do
    case "$key" in
      tunnel-quick)
        systemctl disable --now "$CF_QUICK_SERVICE" >/dev/null 2>&1 || true
        rm -f "$SYSTEMD_DIR/${CF_QUICK_SERVICE}.service" "$CF_QUICK_LOG"
        systemctl daemon-reload || true
        ;;
      tunnel-named)
        systemctl disable --now "$CF_NAMED_SERVICE" >/dev/null 2>&1 || true
        rm -f "$SYSTEMD_DIR/${CF_NAMED_SERVICE}.service" "$CF_NAMED_TOKEN"
        systemctl daemon-reload || true
        ;;
    esac
  done <<<"$del_keys"

  return 0
}

manage_remove_nodes() {
  ui_title "卸载节点"
  local nodes_json keys key
  nodes_json=$(nodes_read)
  keys=$(jq -r 'keys[]' <<<"$nodes_json")
  if [[ -z "$keys" ]]; then
    gum style --faint "当前没有已搭建的节点。"
    return 0
  fi

  local -a options=()
  local title port
  while IFS= read -r key; do
    [[ -n "$key" ]] || continue
    title=$(node_type_title "$key")
    port=$(jq -r --arg k "$key" '.[$k].port' <<<"$nodes_json")
    options+=("${key}  |  ${title} (端口 ${port})")
  done <<<"$keys"

  local chosen
  chosen=$(ui_choose_multi "空格勾选要删除的节点，回车确认（Esc 取消）：" "${options[@]}") || return 0
  [[ -n "$chosen" ]] || return 0

  ui_confirm "确认删除选中的节点？" false || return 0

  local del_keys
  del_keys=$(printf '%s\n' "$chosen" | awk '{print $1}')
  remove_nodes_by_keys "$del_keys" || return 1
  ui_info "选中节点已删除"
}

uninstall_rainbow() {
  ui_title "一键卸载"
  ui_warn "此操作将停止并删除所有 Rainbow 服务、配置、证书和 rb 命令。"
  ui_confirm "确认彻底卸载 Rainbow？" false || return 0

  local unit
  for unit in "$ACME_TIMER" "$ACME_SERVICE" "$CF_QUICK_SERVICE" "$CF_NAMED_SERVICE" \
      "$XRAY_SERVICE" "$SING_BOX_SERVICE"; do
    systemctl disable --now "$unit" >/dev/null 2>&1 || true
    rm -f "$SYSTEMD_DIR/${unit}.service" "$SYSTEMD_DIR/${unit}"
  done
  systemctl daemon-reload || true
  rm -rf -- "$RAINBOW_HOME" "$RAINBOW_BIN"
  ui_info "Rainbow 已彻底卸载。"
  printf '\n如需再次安装，请运行：\n  bash <(curl -Ls %s)\n' "$RAINBOW_URL"
  exit 0
}

# ==============================================================================
# 统一节点搭建与首次引导
# ==============================================================================

deploy_protocol_options() {
  local nodes_json key label
  nodes_json=$(nodes_read)
  while IFS=$'\t' read -r key label; do
    [[ -n "$key" ]] || continue
    if jq -e --arg k "$key" 'has($k)' <<<"$nodes_json" >/dev/null 2>&1; then
      label="[已搭建] $label"
    fi
    printf '%-13s |  %s\n' "$key" "$label"
  done < <(
    printf '%s\t%s\n' \
      raw          "$(node_type_title raw)（推荐直连，免域名）" \
      xhttp        "$(node_type_title xhttp)（推荐直连，免域名）" \
      hysteria2    "Hysteria2（高速 UDP，抗弱网）" \
      tuic         "TUIC（QUIC 高速直连）" \
      anytls       "AnyTLS（轻量化直连）"
    if has_valid_acme; then
      printf '%s\t%s\n' \
        xhttp-tls  "$(node_type_title xhttp-tls)（TLS / CF CDN，需 TCP 放行）" \
        xhttp-h3   "$(node_type_title xhttp-h3)（直连 QUIC，需 UDP 放行）" \
        ws         "VLESS WS TLS（套盾防封）"
    fi
    printf '%s\t%s\n' \
      tunnel-quick "Cloudflare 临时隧道（免域名穿透，测试用）" \
      tunnel-named "Cloudflare 固定隧道（自有域名穿透）"
  ) | LC_ALL=C sort -k1,1
}

deploy_nodes_interactive() {
  local select_title=${1:-搭建节点}
  local deploy_title=${2:-搭建节点 · 参数确认与部署}

  ui_title "$select_title"
  if has_valid_acme; then
    gum style --foreground 42 "证书状态：ACME 已安装 ($(acme_domain), *.$(acme_domain))"
  else
    gum style --faint "证书状态：未配置（仅显示免证书协议；如需 H2 / H3 / WS CDN 请先到「证书管理」申请）"
  fi
  printf '\n'

  local -a proto_options=()
  local line chosen
  while IFS= read -r line; do
    [[ -n "$line" ]] && proto_options+=("$line")
  done < <(deploy_protocol_options)

  chosen=$(ui_choose_multi "空格勾选要搭建的协议（可多选），回车继续（Esc 返回主菜单）：" "${proto_options[@]}") || return 0
  if [[ -z "$chosen" ]]; then
    ui_warn "未选择任何节点。"
    return 0
  fi

  local -a selected_types=() existing=()
  local existing_nodes t
  existing_nodes=$(nodes_read)
  while IFS= read -r t; do
    [[ -n "$t" ]] || continue
    selected_types+=("$t")
    if jq -e --arg k "$t" 'has($k)' <<<"$existing_nodes" >/dev/null 2>&1; then
      existing+=("$(node_type_title "$t")")
    fi
  done < <(printf '%s\n' "$chosen" | awk '{print $1}')

  if [[ ${#existing[@]} -gt 0 ]]; then
    local existing_names
    existing_names=$(IFS='、'; printf '%s' "${existing[*]}")
    printf '\n'
    ui_warn "以下协议已存在，继续将覆盖重建（微调参数请使用「编辑节点」）：${existing_names}"
    ui_confirm "确认覆盖重建？" false || return 0
  fi

  ui_title "$deploy_title"

  local public_ip=$PUBLIC_IPV4 reality_sni="" need_xray=0 need_sb=0
  local quick_port="" named_token=""

  for t in "${selected_types[@]}"; do
    case "$t" in
      raw|xhttp|xhttp-tls|xhttp-h3|ws|tunnel-quick|tunnel-named) need_xray=1 ;;
      tuic|anytls|hysteria2) need_sb=1 ;;
    esac
  done

  if (( need_xray )); then
    ensure_xray || return 1
  fi
  if (( need_sb )); then
    ensure_sing_box || return 1
  fi

  for t in "${selected_types[@]}"; do
    case "$t" in
      raw|xhttp|xhttp-h3|tuic|anytls|hysteria2)
        if [[ -z "$public_ip" ]]; then
          public_ip=$(prompt_address "$PUBLIC_IPV6") || return 0
        fi
        ;;
    esac
  done

  for t in "${selected_types[@]}"; do
    if [[ "$t" == "raw" || "$t" == "xhttp" ]]; then
      reality_sni=$(detect_reality_sni)
      break
    fi
  done

  local orig_nodes draft_nodes deployment_acme_domain
  orig_nodes=$(nodes_read)
  deployment_acme_domain=$(acme_domain || true)
  draft_nodes=$orig_nodes

  for t in "${selected_types[@]}"; do
    local port address="" sni="" path="" uuid="" password="" priv="" pub="" sid=""
    local preferred="" tls_mode="" cert_sha256="" cf_cdn="false" node_json cert_domain
    local preferred_port=443

    case "$t" in
      raw|xhttp)
        port=$(random_port "$draft_nodes")
        address=$public_ip
        sni=$reality_sni
        [[ "$t" == "xhttp" ]] && path="/$(random_hex 6)"
        local keys
        keys=$("$XRAY_BIN" x25519)
        priv=$(awk -F ': *' 'tolower($1) ~ /^private/ {print $2; exit}' <<<"$keys")
        pub=$(awk -F ': *' 'tolower($1) ~ /^(password|public)/ {print $2; exit}' <<<"$keys")
        sid=$(random_hex 8)
        uuid=$("$XRAY_BIN" uuid)
        ;;

      xhttp-h3)
        port=$(random_port "$draft_nodes")
        address=$public_ip
        cert_domain=$(acme_domain)
        sni="$(node_subdomain_label h3 "$cert_domain").$cert_domain"
        path="/$(random_hex 6)"
        uuid=$("$XRAY_BIN" uuid)
        ;;

      ws|xhttp-tls)
        local sub subdomain_tag=ws
        if [[ "$t" == "xhttp-tls" ]]; then
          cf_cdn="true"
          subdomain_tag=xhttp
        fi
        ui_info "配置 $(node_type_title "$t") + Cloudflare CDN："
        cert_domain=$(acme_domain)
        sub=$(ui_input "子域名前缀（根域名 ${cert_domain}）：" "$(node_subdomain_label "$subdomain_tag" "$cert_domain")") || return 0
        sub=$(printf '%s' "$sub" | tr '[:upper:]' '[:lower:]')
        sni="${sub}.${cert_domain}"
        valid_domain "$sni" || { ui_error "域名格式无效：$sni"; return 1; }
        if [[ "$sub" == *.* ]]; then
          ui_error "TLS 域名不受当前 ACME 证书覆盖：$sni"
          return 1
        fi
        preferred=$(prompt_optional_address "服务域名（域名或 IP，留空使用 ${sni}）：" "" "可选") || return 0
        port=$(random_port "$draft_nodes")
        path="/$(random_hex 6)"
        uuid=$("$XRAY_BIN" uuid)
        ;;

      tunnel-quick)
        ui_info "配置 Cloudflare 临时隧道："
        port=$(random_port "$draft_nodes")
        quick_port=$port
        preferred=$(prompt_optional_address "服务域名（域名或 IP，留空使用临时隧道域名）：" "" "可选") || return 0
        sni="pending.trycloudflare.com"
        path="/$(random_hex 6)"
        uuid=$("$XRAY_BIN" uuid)
        ;;

      tunnel-named)
        ui_info "配置 Cloudflare 固定隧道："
        local default_host=""
        if has_valid_acme; then
          cert_domain=$(acme_domain)
          default_host="$(node_subdomain_label tunnel "$cert_domain").$cert_domain"
        fi
        sni=$(ui_input "固定隧道域名：" "$default_host" "tunnel.example.com") || return 0
        valid_domain "$sni" || { ui_error "域名格式无效：$sni"; return 1; }
        named_token=$(ui_input --password "Cloudflare Tunnel Token：") || return 0
        [[ -n "$named_token" ]] || { ui_error "Token 不能为空"; return 1; }
        preferred=$(prompt_optional_address "服务域名（域名或 IP，留空使用 ${sni}）：" "" "可选") || return 0
        port=$(random_port "$draft_nodes")
        path="/$(random_hex 6)"
        uuid=$("$XRAY_BIN" uuid)
        ;;

      tuic|anytls|hysteria2)
        port=$(random_port "$draft_nodes")
        address=$public_ip
        if has_valid_acme; then
          tls_mode="acme"
          sni=$(acme_domain)
        else
          ensure_self_signed_cert || { ui_error "生成自签证书失败"; return 1; }
          tls_mode="self"
          sni=$SELF_SNI
          [[ "$t" == "hysteria2" ]] && cert_sha256=$(cert_sha256_pin "$SELF_CERT")
        fi
        [[ "$t" == "tuic" ]] && uuid=$("$SING_BOX_BIN" generate uuid)
        password=$(random_hex 16)
        ;;
    esac

    [[ -z "$sni" || "$preferred" != "$sni" ]] || preferred=""
    if [[ -n "$preferred" ]]; then
      preferred_port=$(prompt_preferred_port) || return 0
    fi

    if [[ "$t" == "tuic" || "$t" == "anytls" || "$t" == "hysteria2" ]]; then
      node_json=$(jq -n \
        --arg type "$t" --argjson port "$port" --arg address "$address" \
        --arg uuid "$uuid" --arg password "$password" --arg sni "$sni" \
        --arg tls_mode "$tls_mode" --arg cert_sha256 "$cert_sha256" '
        {
          core: "sing-box", type: $type, port: $port, address: $address, warp: false,
          uuid: $uuid, password: $password, sni: $sni,
          tls_mode: $tls_mode, cert_sha256: $cert_sha256
        }')
    else
      node_json=$(jq -n \
        --arg type "$t" --argjson port "$port" --arg address "$address" \
        --arg uuid "$uuid" --arg sni "$sni" --arg path "$path" \
        --arg private_key "$priv" --arg public_key "$pub" --arg short_id "$sid" \
        --arg preferred_address "$preferred" --argjson cf_cdn "$cf_cdn" \
        --argjson preferred_port "$preferred_port" '
        {
          core: "xray", type: $type, port: $port, warp: false,
          uuid: $uuid, sni: $sni, path: $path,
          private_key: $private_key, public_key: $public_key, short_id: $short_id,
          decryption: "none", encryption: "none", preferred_address: $preferred_address
        } + (if $type == "ws" then {client_port: 443}
             elif $type == "xhttp-tls" then
               {cf_cdn: $cf_cdn, client_port: 443} + (if $cf_cdn then {} else {address: $address} end)
             elif $type == "tunnel-quick" or $type == "tunnel-named" then {}
             else {address: $address} end)
          + (if $preferred_address != "" then {preferred_port: $preferred_port} else {} end)')
    fi
    draft_nodes=$(jq --arg k "$t" --argjson v "$node_json" '.[$k] = $v' <<<"$draft_nodes")
  done

  local warp=false dec enc
  if ui_confirm "是否让本次所选节点默认走 WARP 出站？" false; then
    warp=true
  fi

  for t in "${selected_types[@]}"; do
    case "$t" in
      ws|tunnel-quick|tunnel-named)
        if ui_confirm "$(node_type_title "$t") 是否启用 VLESS ENC？（需客户端支持，默认关闭）" false; then
          IFS=$'\t' read -r dec enc < <(generate_vless_enc) || {
            ui_error "生成 VLESS ENC 密钥失败"
            return 1
          }
          draft_nodes=$(jq --arg k "$t" --arg dec "$dec" --arg enc "$enc" \
            '.[$k] += {decryption: $dec, encryption: $enc}' <<<"$draft_nodes") || return 1
        fi
        ;;
    esac
  done

  if [[ "$warp" == true ]]; then
    ensure_warp || return 1
    draft_nodes=$(jq 'reduce $ARGS.positional[] as $k (. ; .[$k].warp = true)' \
      --args "${selected_types[@]}" <<<"$draft_nodes") || return 1
  fi

  if [[ "$(nodes_read)" != "$orig_nodes" || "$(acme_domain || true)" != "$deployment_acme_domain" ]]; then
    ui_warn "节点或证书域名已变更，未应用本次搭建，请重试。"
    return 1
  fi
  nodes_write "$draft_nodes" || return 1

  if ! apply_cores_with_rollback "$orig_nodes" "$need_xray" "$need_sb"; then
    ui_error "部署失败：内核配置应用失败，已恢复原节点配置。"
    return 1
  fi
  if [[ -n "$quick_port" ]]; then
    setup_quick_tunnel_service "$quick_port" || return 1
  fi
  if [[ -n "$named_token" ]]; then
    setup_named_tunnel_service "$named_token" || return 1
  fi

  ui_title "部署完成"
  local latest_nodes n_json n_uri deploy_tips="" node_tip
  latest_nodes=$(nodes_read)
  for t in "${selected_types[@]}"; do
    n_json=$(jq -c --arg k "$t" '.[$k]' <<<"$latest_nodes")
    n_uri=$(render_node_links "$t" "$n_json")
    gum style --foreground 212 --bold "$(node_summary_line "$t" "$n_json")"
    printf '%s\n\n' "$n_uri"
    node_tip=$(render_deploy_tips "$t" "$n_json")
    if [[ -n "$node_tip" ]]; then
      [[ -n "$deploy_tips" ]] && deploy_tips+=$'\n'
      deploy_tips+="$node_tip"
    fi
  done
  if [[ -n "$deploy_tips" ]]; then
    gum style --foreground 214 --bold "后续配置提醒："
    printf '%s\n\n' "$deploy_tips"
  fi
  gum style --faint "需要微调端口、域名、路径或 WARP 出站，请使用主菜单「编辑节点」。"
  ui_pause
}

onboarding_wizard() {
  # ---- 步骤 1/4：节点前缀 ----
  ui_title "快速引导 (1/4) · 节点前缀"
  local current_prefix def_prefix input_prefix prefix_prompt input_default=""
  current_prefix=$(node_host_prefix || true)
  def_prefix=$(default_host_prefix || true)
  if has_custom_node_prefix; then
    gum style --foreground 42 "当前前缀：${current_prefix}（自定义；默认主机名：${def_prefix:-未知}）"
  else
    gum style --faint "当前前缀：${current_prefix:-未设置}（默认主机名）"
  fi
  gum style --faint "节点前缀用于生成分享链接名称（如 jp-RAW）与新建节点的默认子域名（如 jp-ws.example.com）。"
  gum style --foreground 214 "建议设置一个简洁的前缀（仅支持字母、数字和连字符 -，不超过 24 个字符，如 jp、sg、us1），避免主机名过长导致节点名称和子域名冗长。"
  printf '\n'

  if [[ -n "$current_prefix" ]]; then
    prefix_prompt="节点前缀（留空沿用 ${current_prefix}）："
  else
    prefix_prompt="节点前缀："
  fi
  while true; do
    input_prefix=$(ui_input "$prefix_prompt" "$input_default" "例如 jp、sg、us1") || return 0
    if [[ -z "$input_prefix" ]]; then
      if [[ -n "$current_prefix" ]]; then
        break
      fi
      ui_warn "节点前缀不能为空，请输入一个简洁的前缀"
      input_default=""
      continue
    fi
    if ! valid_node_prefix "$input_prefix"; then
      ui_warn "节点前缀格式无效（仅支持字母、数字和连字符 -，不能以 - 开头或结尾，且不超过 24 个字符）"
      input_default=$input_prefix
      continue
    fi
    if ! set_node_prefix "$input_prefix"; then
      ui_error "保存节点前缀失败"
      return 1
    fi
    break
  done

  # ---- 步骤 2/4：域名与证书 ----
  ui_title "快速引导 (2/4) · 域名与证书"
  if has_valid_acme; then
    gum style --foreground 42 "已检测到有效 ACME 证书 ($(acme_domain))，将自动复用。"
    printf '\n'
    read -r -p "按 Enter 进入下一步..." _ || true
  else
    gum style --faint "配置 Cloudflare ACME 泛域名证书后，可启用 H2 / H3 / WS CDN 节点，sing-box 也将使用正式证书。"
    gum style --faint "如果没有域名，可直接跳过，使用 REALITY / 自签 sing-box / 临时隧道。"
    printf '\n'
    if ui_confirm "是否现在申请 Cloudflare ACME 证书？" false; then
      while true; do
        if configure_acme_interactive && has_valid_acme; then
          printf '\n'
          read -r -p "证书已安装生效，按 Enter 进入下一步..." _ || true
          break
        fi
        printf '\n'
        ui_warn "ACME 证书未能成功安装。"
        local retry_action
        retry_action=$(ui_choose "请选择下一步：" \
          "重新申请证书" \
          "跳过证书，继续无证书部署" \
          "退出引导，返回主菜单") || return 0
        case "$retry_action" in
          "重新申请证书")
            printf '\n'
            ;;
          "跳过证书，继续无证书部署")
            break
            ;;
          "退出引导，返回主菜单")
            return 0
            ;;
        esac
      done
    fi
  fi

  # ---- 步骤 3/4 & 4/4：选择并一键部署 ----
  deploy_nodes_interactive "快速引导 (3/4) · 选择节点" "快速引导 (4/4) · 参数确认与部署" || return 1
}

# ==============================================================================
# 主菜单与入口
# ==============================================================================

update_rainbow() {
  ui_title "更新脚本"
  local tmp sha="" url version_label="main"
  tmp=$(mktemp)

  # 通过 GitHub Commits API 获取最新 commit SHA，避免 raw.githubusercontent.com 的 CDN 缓存
  sha=$(curl --connect-timeout 5 -fsSL \
    -H "Accept: application/vnd.github.sha" \
    "https://api.github.com/repos/${RAINBOW_REPO}/commits/main" 2>/dev/null \
    | tr -d '[:space:]' || true)
  if [[ "$sha" =~ ^[0-9a-fA-F]{40}$ ]]; then
    url="https://raw.githubusercontent.com/${RAINBOW_REPO}/${sha}/rainbow.sh"
    version_label="${sha:0:7}"
  else
    url="${RAINBOW_URL}?t=$(date +%s)"
  fi

  if ! run_spin "正在下载最新脚本 (${version_label})..." \
      curl --retry 3 -fsSL -H "Cache-Control: no-cache" "$url" -o "$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  if ! bash -n "$tmp" 2>/dev/null; then
    rm -f "$tmp"
    ui_error "下载的脚本语法校验失败，已放弃更新。"
    return 1
  fi
  if [[ -f "$RAINBOW_BIN" ]] && cmp -s "$tmp" "$RAINBOW_BIN"; then
    rm -f "$tmp"
    ui_info "当前已是最新版本 (${version_label})，无需更新。"
    return 0
  fi
  install -d -m 0755 "$(dirname "$RAINBOW_BIN")"
  install -m 0755 "$tmp" "$RAINBOW_BIN"
  rm -f "$tmp"
  ui_info "脚本已更新至 ${version_label}，正在重新启动..."
  sleep 1
  exec "$RAINBOW_BIN"
}

core_status_segment() {
  local name=$1 bin=$2 svc=$3
  if [[ ! -x "$bin" ]]; then
    printf '\033[2m○ %s 未装\033[0m' "$name"
  elif command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet "$svc" 2>/dev/null; then
    printf '\033[38;5;42m●\033[0m %s \033[38;5;42m运行中\033[0m' "$name"
  else
    printf '\033[38;5;214m●\033[0m %s \033[38;5;214m已停止\033[0m' "$name"
  fi
}

nodes_summary_segment() {
  local nodes_json=$1 count keys key tag tags="" shown=0 omitted=0
  count=$(jq 'length' <<<"$nodes_json")
  if [[ "$count" -eq 0 ]]; then
    printf '\033[2m0 个\033[0m'
    return 0
  fi

  keys=$(jq -r 'keys[]' <<<"$nodes_json")
  while IFS= read -r key; do
    [[ -n "$key" ]] || continue
    tag=$(node_short_tag "$key")
    local candidate="${tags:+${tags} · }${tag}"
    if (( shown >= 4 || (shown > 0 && ${#candidate} > 32) )); then
      omitted=1
      break
    fi
    tags=$candidate
    (( shown += 1 ))
  done <<<"$keys"

  (( omitted )) && tags+=" 等"
  printf '%s 个 \033[2m(%s)\033[0m' "$count" "$tags"
}

acme_status_segment() {
  if ! has_valid_acme; then
    printf '\033[2m○ 未配置\033[0m'
    return 0
  fi
  local domain
  domain=$(acme_domain)
  if openssl x509 -in "$ACME_CERT" -noout -checkend 1296000 >/dev/null 2>&1; then
    printf '\033[38;5;42m●\033[0m %s' "$domain"
  else
    printf '\033[38;5;214m●\033[0m %s \033[38;5;214m(即将到期)\033[0m' "$domain"
  fi
}

prefix_status_segment() {
  local prefix
  prefix=$(node_host_prefix || true)
  if [[ -z "$prefix" ]]; then
    printf '\033[2m未设置\033[0m'
  elif has_custom_node_prefix; then
    printf '%s' "$prefix"
  else
    printf '%s \033[2m(默认)\033[0m' "$prefix"
  fi
}

manage_node_prefix() {
  while true; do
    ui_title "节点前缀"
    local current def_prefix
    current=$(node_host_prefix || true)
    def_prefix=$(default_host_prefix || true)
    if has_custom_node_prefix; then
      gum style --foreground 42 "当前前缀：${current}（自定义；默认主机名：${def_prefix:-未知}）"
    else
      gum style --faint "当前前缀：${current:-未设置}（默认主机名）"
    fi
    gum style --faint "用于生成分享链接名称（如 ${current:-node}-RAW）与新建节点的默认子域名（仅支持字母、数字和连字符 -，不超过 24 个字符）。"
    printf '\n'

    local action
    action=$(ui_choose "请选择操作：" \
      "修改节点前缀" \
      "恢复默认主机名" \
      "返回主菜单") || return 0

    case "$action" in
      "修改节点前缀")
        local new_prefix
        new_prefix=$(ui_input "节点前缀名称：" "$current" "${def_prefix:-例如 sg-oracle}") || continue
        if [[ -z "$new_prefix" ]]; then
          ui_warn "节点前缀不能为空（如需恢复主机名请选择「恢复默认主机名」）"
          ui_pause
          continue
        fi
        if ! valid_node_prefix "$new_prefix"; then
          ui_error "节点前缀格式无效（仅支持字母、数字和连字符 -，不能以 - 开头或结尾，且不超过 24 个字符）"
          ui_pause
          continue
        fi
        if ! set_node_prefix "$new_prefix"; then
          ui_error "保存节点前缀失败"
          ui_pause
          continue
        fi
        ui_info "节点前缀已更新为：${new_prefix}（查看节点时立即生效）"
        ui_pause
        ;;
      "恢复默认主机名")
        if ! has_custom_node_prefix; then
          ui_info "当前已使用默认主机名（${def_prefix:-未知}）"
          ui_pause
          continue
        fi
        set_node_prefix ""
        ui_info "已恢复为默认主机名：$(default_host_prefix)"
        ui_pause
        ;;
      "返回主菜单")
        return 0
        ;;
    esac
  done
}

status_bar_width() {
  sed $'s/\033\\[[0-9;]*m//g' | jq -Rs '
    split("\n") | map(
      explode | map(
        if . < 128 or . == 183 or . == 9472 or . == 9675 or . == 9679 then 1
        else 2 end
      ) | add // 0
    ) | max // 44 | if . < 44 then 44 else . end
  '
}

show_status_bar() {
  local nodes_json xray_seg sb_seg nodes_seg prefix_seg acme_seg v4_seg v6_seg
  nodes_json=$(nodes_read)
  xray_seg=$(core_status_segment "Xray" "$XRAY_BIN" "$XRAY_SERVICE")
  sb_seg=$(core_status_segment "sing-box" "$SING_BOX_BIN" "$SING_BOX_SERVICE")
  nodes_seg=$(nodes_summary_segment "$nodes_json")
  prefix_seg=$(prefix_status_segment)
  acme_seg=$(acme_status_segment)

  if [[ -n "$PUBLIC_IPV4" ]]; then
    v4_seg=$PUBLIC_IPV4
  else
    v4_seg=$'\033[2m未探测到\033[0m'
  fi
  if [[ -n "$PUBLIC_IPV6" ]]; then
    v6_seg=$PUBLIC_IPV6
  else
    v6_seg=$'\033[2m未探测到\033[0m'
  fi

  local line_core line_acme line_nodes line_prefix line_v4 line_v6 width divider=""
  line_core=$(printf '\033[2m核心\033[0m   %s   %s' "$xray_seg" "$sb_seg")
  line_acme=$(printf '\033[2m证书\033[0m   %s' "$acme_seg")
  line_nodes=$(printf '\033[2m节点\033[0m   %s' "$nodes_seg")
  line_prefix=$(printf '\033[2m前缀\033[0m   %s' "$prefix_seg")
  line_v4=$(printf '\033[2mIPv4\033[0m   %s' "$v4_seg")
  line_v6=$(printf '\033[2mIPv6\033[0m   %s' "$v6_seg")

  width=$(printf '%s\n%s\n%s\n%s\n%s\n%s\n' \
    "$line_core" "$line_acme" "$line_nodes" "$line_prefix" "$line_v4" "$line_v6" | status_bar_width)
  local i
  for (( i = 0; i < width; i++ )); do
    divider+="─"
  done

  local content
  content=$(printf '%s\n%s\n%s\n%s\n\033[2m%s\033[0m\n%s\n%s' \
    "$line_core" "$line_acme" "$line_nodes" "$line_prefix" "$divider" "$line_v4" "$line_v6")

  gum style --border rounded --border-foreground 240 --padding "0 1" --margin "0 0 1 0" "$content"
}

main_menu() {
  require_root
  ensure_base_deps
  ensure_gum
  install_rb_command

  ui_info "正在查询公网 IPv4 / IPv6…"
  probe_public_addresses

  if [[ $(nodes_read | jq 'length') -eq 0 ]]; then
    ui_title "欢迎使用 Rainbow"
    show_status_bar
    gum style --faint "当前尚未搭建任何节点，可通过快速引导按步骤完成节点前缀、证书与节点部署。"
    printf '\n'
    if ui_confirm "是否启动快速部署引导？（选否直接进入主菜单）" true; then
      onboarding_wizard || true
    fi
  fi

  while true; do
    ui_title "主菜单"
    show_status_bar
    local action
    action=$(ui_choose "请选择操作：" \
      "查看节点" \
      "搭建节点" \
      "编辑节点" \
      "卸载节点" \
      "证书管理" \
      "节点前缀" \
      "更新脚本" \
      "一键卸载" \
      "退出") || exit 0

    case "$action" in
      "查看节点")     show_all_nodes; ui_pause ;;
      "搭建节点")     deploy_nodes_interactive || true ;;
      "编辑节点")     manage_edit_node || true ;;
      "卸载节点")     manage_remove_nodes || true; ui_pause ;;
      "证书管理")     manage_tls ;;
      "节点前缀")     manage_node_prefix ;;
      "更新脚本")     update_rainbow || true; ui_pause ;;
      "一键卸载")     uninstall_rainbow ;;
      "退出")         exit 0 ;;
    esac
  done
}

run_entry() {
  case "${1:-}" in
    --acme-renew)
      require_root
      acme_renew
      ;;
    --quick-tunnel-refresh)
      require_root
      quick_tunnel_refresh
      ;;
    *)
      main_menu
      ;;
  esac
}

if [[ "${BASH_SOURCE[0]:-$0}" == "$0" ]]; then
  umask 077
  run_entry "$@"
fi
