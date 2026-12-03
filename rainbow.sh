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

ui_input() {
  local prompt=$1 default=${2:-} placeholder=${3:-}
  local -a args=(--prompt "$prompt " --prompt.foreground 212)
  [[ -n "$default" ]] && args+=(--value "$default")
  [[ -n "$placeholder" ]] && args+=(--placeholder "$placeholder")
  gum input "${args[@]}"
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
  local used port
  used=$(nodes_read | jq -r '.[].port // empty' 2>/dev/null || true)
  for _ in $(seq 1 40); do
    port=$(( (RANDOM % 40000) + 20000 ))
    if ! printf '%s\n' "$used" | grep -qx "$port" \
      && ! ss -tuln 2>/dev/null | grep -qE "[:.]${port}[[:space:]]"; then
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
  [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$ ]]
}

detect_public_ipv4() {
  local ip
  for url in "https://api.ipify.org" "https://ipv4.icanhazip.com" "https://ifconfig.me/ip"; do
    ip=$(curl -4 --connect-timeout 4 -fsSL "$url" 2>/dev/null | tr -d '[:space:]' || true)
    if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      printf '%s\n' "$ip"
      return 0
    fi
  done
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

node_host_prefix() {
  hostname -s 2>/dev/null || hostname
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
  if [[ -x "$BIN_DIR/gum" ]] && "$BIN_DIR/gum" --version 2>/dev/null | grep -q "v${GUM_VERSION}"; then
    return 0
  fi
  if [[ ! -x "$BIN_DIR/gum" ]] && command -v gum >/dev/null 2>&1 \
    && ! gum --version 2>/dev/null | grep -qE "v2\.0\."; then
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
  WARP_DOMAIN_STRATEGY=""
  WARP_MTU=1280

  ip -4 route show default 2>/dev/null | grep -q . && has_v4=1
  ip -6 route show default 2>/dev/null | grep -q . && has_v6=1

  if (( has_v4 )); then
    (( ! has_v6 )) && WARP_DOMAIN_STRATEGY="ForceIPv4"
    resolved=$(getent ahostsv4 "$ep_host" 2>/dev/null | awk 'NR==1{print $1}' || true)
    if [[ -n "$resolved" ]]; then
      WARP_ENDPOINT="${resolved}:${ep_port}"
      WARP_ENDPOINT_ADDRESS=$resolved
      WARP_MTU=1440
    else
      WARP_ENDPOINT_ADDRESS=$ep_host
    fi
  elif (( has_v6 )); then
    WARP_DOMAIN_STRATEGY="ForceIPv6"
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
  cat > "$SYSTEMD_DIR/${ACME_SERVICE}.service" <<EOF
[Unit]
Description=Rainbow ACME Certificate Renewal
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$RAINBOW_BIN --acme-renew
EOF

  cat > "$SYSTEMD_DIR/${ACME_TIMER}" <<EOF
[Unit]
Description=Daily Rainbow ACME Renewal

[Timer]
OnCalendar=daily
RandomizedDelaySec=6h
Persistent=true

[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
  systemctl enable --now "$ACME_TIMER" >/dev/null 2>&1
}

acme_renew() {
  local domain src_cert src_key
  domain=$(acme_domain) || return 1
  [[ -x "$LEGO_BIN" && -s "$ACME_TOKEN_FILE" && -n "$domain" ]] || return 1
  CF_DNS_API_TOKEN_FILE="$ACME_TOKEN_FILE" "$LEGO_BIN" renew \
    --days 30 --dns cloudflare --domains "$domain" --domains "*.$domain" --path "$ACME_DATA"
  src_cert="$ACME_DATA/certificates/${domain}.crt"
  src_key="$ACME_DATA/certificates/${domain}.key"
  [[ -s "$src_cert" && -s "$src_key" ]] || return 1
  if cmp -s "$src_cert" "$ACME_CERT" && cmp -s "$src_key" "$ACME_KEY"; then
    ui_info "ACME 证书暂无需续期"
    return 0
  fi
  install -m 0644 "$src_cert" "$ACME_CERT"
  install -m 0600 "$src_key" "$ACME_KEY"
  systemctl is-active --quiet "$XRAY_SERVICE" && systemctl restart "$XRAY_SERVICE" || true
  systemctl is-active --quiet "$SING_BOX_SERVICE" && systemctl restart "$SING_BOX_SERVICE" || true
  ui_info "ACME 证书已续期并重载服务"
}

configure_acme_interactive() {
  local domain token src_cert src_key
  domain=$(ui_input "根域名：" "$(acme_domain || true)" "example.com") || return 1
  domain=$(printf '%s' "$domain" | tr '[:upper:]' '[:lower:]' | sed 's/\.$//')
  valid_domain "$domain" || { ui_error "域名格式无效：$domain"; return 1; }
  token=$(gum input --password --prompt "Cloudflare API Token： " --prompt.foreground 212 \
    --placeholder "需 Zone:Read 与 DNS:Edit 权限") || return 1
  [[ -n "$token" ]] || { ui_error "Token 不能为空"; return 1; }

  ensure_lego || return 1
  install -d -m 0700 "$ACME_HOME" "$ACME_DATA" "$(dirname "$ACME_CERT")"
  printf '%s\n' "$token" > "$ACME_TOKEN_FILE"
  chmod 0600 "$ACME_TOKEN_FILE"

  run_spin "正在向 Let's Encrypt 申请 ${domain} 与 *.${domain} 证书..." \
    env CF_DNS_API_TOKEN_FILE="$ACME_TOKEN_FILE" "$LEGO_BIN" run \
      --accept-tos --server letsencrypt --dns cloudflare \
      --domains "$domain" --domains "*.$domain" --path "$ACME_DATA" || return 1

  src_cert="$ACME_DATA/certificates/${domain}.crt"
  src_key="$ACME_DATA/certificates/${domain}.key"
  [[ -s "$src_cert" && -s "$src_key" ]] || { ui_error "未生成有效的证书文件"; return 1; }
  install -m 0644 "$src_cert" "$ACME_CERT"
  install -m 0600 "$src_key" "$ACME_KEY"
  printf '%s\n' "$domain" > "$TLS_DOMAIN_FILE"
  if ! has_valid_acme; then
    rm -f "$ACME_CERT" "$ACME_KEY" "$TLS_DOMAIN_FILE"
    ui_error "证书校验失败，未生效"
    return 1
  fi
  install_acme_timer
  systemctl is-active --quiet "$XRAY_SERVICE" && systemctl restart "$XRAY_SERVICE" || true
  systemctl is-active --quiet "$SING_BOX_SERVICE" && systemctl restart "$SING_BOX_SERVICE" || true
  ui_info "ACME 证书配置成功，已开启每日自动续期"
}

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
        ui_confirm "确认移除 ACME 证书？依赖该证书的节点（H3 / WS CDN / ACME sing-box）将同步删除。" false || continue
        systemctl disable --now "$ACME_TIMER" >/dev/null 2>&1 || true
        rm -f "$SYSTEMD_DIR/${ACME_TIMER}" "$SYSTEMD_DIR/${ACME_SERVICE}.service"
        systemctl daemon-reload || true
        rm -rf "$ACME_CERT" "$ACME_KEY" "$TLS_DOMAIN_FILE" "$ACME_TOKEN_FILE" "$ACME_DATA"

        # 清理依赖 ACME 证书的节点
        local next
        next=$(nodes_read | jq 'with_entries(select(
          (.key != "xhttp-h3") and (.key != "ws") and (.value.tls_mode != "acme")
        ))')
        nodes_write "$next"
        apply_core_if_installed xray || true
        apply_core_if_installed sing-box || true
        ui_info "ACME 证书及依赖节点已移除"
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
  install -d -m 0700 "$RAINBOW_HOME"
  printf '%s\n' "$1" > "$NODES_FILE"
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
    tcp)          printf 'VLESS REALITY TCP' ;;
    xhttp)        printf 'VLESS REALITY XHTTP' ;;
    xhttp-h3)     printf 'VLESS XHTTP H3' ;;
    ws)           printf 'VLESS WS CF-CDN' ;;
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
    tcp)          printf 'TCP' ;;
    xhttp)        printf 'XHTTP' ;;
    xhttp-h3)     printf 'H3' ;;
    ws)           printf 'WS' ;;
    tunnel-quick) printf 'TUNNEL' ;;
    tunnel-named) printf 'TUNNEL-NAMED' ;;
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
      --arg strategy "$WARP_DOMAIN_STRATEGY" \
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
      (if $t == "tcp" then "tcp"
       elif ($t == "xhttp" or $t == "xhttp-h3") then "xhttp"
       else "ws" end) as $net |
      (if ($t == "tcp" or $t == "xhttp") then "reality"
       elif ($t == "xhttp-h3" or $t == "ws") then "tls"
       else "none" end) as $sec |
      (if ($t == "tunnel-quick" or $t == "tunnel-named") then "127.0.0.1" else "::" end) as $listen |
      {
        tag: ("rainbow-" + $k),
        listen: $listen,
        port: $n.port,
        protocol: "vless",
        settings: {
          clients: [{id: $n.uuid, flow: (if $t == "tcp" then "xtls-rprx-vision" else "" end)}],
          decryption: ($n.decryption // "none")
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
              } + if $t == "xhttp-h3" then {alpn: ["h3"]} else {} end)}
            else {} end
        ),
        sniffing: {enabled: true, destOverride: ["http", "tls", "quic"]}
      };

    ($nodes | to_entries | map(select(.value.core == "xray"))) as $items |
    ($items | map(select(.value.warp == true) | "rainbow-" + .key)) as $warp_tags |
    {
      log: {loglevel: "warning"},
      inbounds: ($items | map(make_inbound(.key; .value))),
      outbounds: ([{protocol: "freedom", tag: "direct"}] + if $warp != null then [$warp] else [] end)
    } + if ($warp_tags | length) > 0 then {
      routing: {rules: [{type: "field", inboundTag: $warp_tags, outboundTag: "rainbow-warp"}]}
    } else {} end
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
    ($items | map(select(.value.warp == true) | "rainbow-" + .key)) as $warp_tags |
    {
      log: {level: "info"},
      inbounds: ($items | map(make_inbound(.key; .value))),
      outbounds: [{type: "direct", tag: "direct"}]
    }
    + if $warp != null then {endpoints: [$warp]} else {} end
    + if ($warp_tags | length) > 0 then {
        route: {
          rules: [{inbound: $warp_tags, action: "route", outbound: "rainbow-warp"}],
          final: "direct"
        }
      } else {route: {final: "direct"}} end
  '
}

# 生成单节点分享链接（直接从 nodes.json 的节点对象渲染）
render_node_uri() {
  local key=$1 node_json=$2 prefix label
  prefix=$(node_host_prefix)
  label="${prefix}-$(node_short_tag "$key")"
  [[ $(jq -r '.warp // false' <<<"$node_json") == "true" ]] && label+="-WARP"

  jq -r --arg share_label "$label" '
    def fmt_host: if (contains(":") and (startswith("[") | not)) then "[" + . + "]" else . end;
    (.address | fmt_host) as $host |
    ($share_label | @uri) as $tag |
    if .type == "tcp" then
      "vless://\(.uuid)@\($host):\(.port)?encryption=none&flow=xtls-rprx-vision&security=reality&sni=\(.sni)&fp=chrome&pbk=\(.public_key)&sid=\(.short_id)&type=tcp&headerType=none#\($tag)"
    elif .type == "xhttp" then
      "vless://\(.uuid)@\($host):\(.port)?encryption=none&security=reality&sni=\(.sni)&fp=chrome&pbk=\(.public_key)&sid=\(.short_id)&type=xhttp&path=\(.path | @uri)&mode=auto#\($tag)"
    elif .type == "xhttp-h3" then
      "vless://\(.uuid)@\($host):\(.port)?encryption=none&security=tls&sni=\(.sni)&alpn=h3&type=xhttp&path=\(.path | @uri)&mode=auto#\($tag)"
    elif .type == "ws" then
      "vless://\(.uuid)@\($host):\(.port)?encryption=\((.encryption // "none") | @uri)&security=tls&sni=\(.sni)&fp=chrome&type=ws&host=\(.sni)&path=\(.path | @uri)#\($tag)"
    elif (.type == "tunnel-quick" or .type == "tunnel-named") then
      "vless://\(.uuid)@\($host):443?encryption=\((.encryption // "none") | @uri)&security=tls&sni=\(.sni)&fp=chrome&type=ws&host=\(.sni)&path=\(.path | @uri)#\($tag)"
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

apply_core() {
  local core=$1
  if [[ "$core" == "xray" ]]; then
    install -d -m 0755 "$XRAY_HOME"
    render_xray_config > "$XRAY_CONFIG"
    "$XRAY_BIN" run -test -config "$XRAY_CONFIG" >/dev/null || {
      ui_error "Xray 配置校验失败"
      return 1
    }
    run_spin "正在重启 Xray..." systemctl restart "$XRAY_SERVICE"
  else
    install -d -m 0755 "$SING_BOX_HOME"
    render_sing_box_config > "$SING_BOX_CONFIG"
    "$SING_BOX_BIN" check -c "$SING_BOX_CONFIG" >/dev/null || {
      ui_error "sing-box 配置校验失败"
      return 1
    }
    run_spin "正在重启 sing-box..." systemctl restart "$SING_BOX_SERVICE"
  fi
}

apply_core_if_installed() {
  local core=$1
  if [[ "$core" == "xray" && -x "$XRAY_BIN" ]]; then
    apply_core xray
  elif [[ "$core" == "sing-box" && -x "$SING_BOX_BIN" ]]; then
    apply_core sing-box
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
  next=$(nodes_read | jq --arg h "$host" '
    if .["tunnel-quick"] then
      .["tunnel-quick"].sni = $h
      | if (.["tunnel-quick"].preferred_address // "") == "" then
          .["tunnel-quick"].address = $h
        else . end
    else . end
  ')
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
Requires=${XRAY_SERVICE}.service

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
Requires=${XRAY_SERVICE}.service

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

# ==============================================================================
# 节点搭建：Xray 与 sing-box
# ==============================================================================

prompt_port() {
  local default_port port
  default_port=$(random_port)
  while true; do
    port=$(ui_input "监听端口：" "$default_port") || return 1
    valid_port "$port" && { printf '%s\n' "$port"; return 0; }
    ui_warn "请输入 1-65535 之间的有效端口号"
  done
}

prompt_address() {
  local default_addr=${1:-} addr
  [[ -n "$default_addr" ]] || default_addr=$(detect_public_ipv4 || true)
  while true; do
    addr=$(ui_input "节点连接地址 (IP 或域名)：" "$default_addr") || return 1
    [[ -n "$addr" ]] && { printf '%s\n' "$addr"; return 0; }
    ui_warn "地址不能为空"
  done
}

prompt_warp() {
  if ui_confirm "是否通过 WARP 出站？" false; then
    ensure_warp || return 1
    printf 'true\n'
  else
    printf 'false\n'
  fi
}

generate_vless_enc() {
  local out dec enc
  out=$("$XRAY_BIN" vlessenc) || return 1
  dec=$(awk -F '"' '/"decryption"/ {v=$4} END {print v}' <<<"$out")
  enc=$(awk -F '"' '/"encryption"/ {v=$4} END {print v}' <<<"$out")
  [[ -n "$dec" && -n "$enc" ]] || return 1
  printf '%s\t%s\n' "$dec" "$enc"
}

setup_xray_node() {
  local type=$1
  ensure_xray || return 1

  local port address sni path warp uuid priv="" pub="" sid="" dec="none" enc="none"
  local preferred="" token=""

  case "$type" in
    tcp|xhttp)
      port=$(prompt_port) || return 0
      address=$(prompt_address) || return 0
      sni=$(ui_input "REALITY 伪装域名：" "$(detect_reality_sni)") || return 0
      valid_domain "$sni" || { ui_error "域名格式无效：$sni"; return 1; }
      [[ "$type" == "xhttp" ]] && { path=$(ui_input "XHTTP 路径：" "/$(random_hex 6)") || return 0; }
      warp=$(prompt_warp) || return 1
      local keys
      keys=$("$XRAY_BIN" x25519)
      priv=$(awk -F ': *' 'tolower($1) ~ /^private/ {print $2; exit}' <<<"$keys")
      pub=$(awk -F ': *' 'tolower($1) ~ /^(password|public)/ {print $2; exit}' <<<"$keys")
      sid=$(random_hex 8)
      ;;

    xhttp-h3)
      has_valid_acme || { ui_warn "XHTTP + H3 需要先在「证书管理」中申请 ACME 证书"; return 1; }
      port=$(prompt_port) || return 0
      sni=$(ui_input "TLS 域名：" "h3.$(acme_domain)") || return 0
      valid_domain "$sni" || { ui_error "域名格式无效：$sni"; return 1; }
      address=$(prompt_address "$sni") || return 0
      path=$(ui_input "XHTTP 路径：" "/$(random_hex 6)") || return 0
      warp=$(prompt_warp) || return 1
      ;;

    ws)
      has_valid_acme || { ui_warn "WS + Cloudflare CDN 需要先在「证书管理」中申请 ACME 证书"; return 1; }
      local sub
      sub=$(ui_input "子域名前缀（根域名 $(acme_domain)）：" "cdn") || return 0
      sni="${sub}.$(acme_domain)"
      valid_domain "$sni" || { ui_error "域名格式无效：$sni"; return 1; }
      preferred=$(ui_input "优选域名/IP（留空直接用 ${sni}）：" "" "可选") || return 0
      address=${preferred:-$sni}
      port=$(ui_choose "选择 Cloudflare HTTPS 代理端口：" 443 2053 2083 2087 2096 8443) || return 0
      path=$(ui_input "WebSocket 路径：" "/$(random_hex 6)") || return 0
      if ui_confirm "是否启用 VLESS ENC（仅新版 Xray 客户端支持）？" false; then
        IFS=$'\t' read -r dec enc < <(generate_vless_enc) || { ui_error "生成 VLESS ENC 密钥失败"; return 1; }
      fi
      warp=$(prompt_warp) || return 1
      ;;

    tunnel-quick)
      port=$(random_port)
      preferred=$(ui_input "优选域名/IP（留空使用临时域名）：" "" "可选") || return 0
      address=${preferred:-pending.trycloudflare.com}
      sni="pending.trycloudflare.com"
      path=$(ui_input "WebSocket 路径：" "/$(random_hex 6)") || return 0
      if ui_confirm "是否启用 VLESS ENC（仅新版 Xray 客户端支持）？" false; then
        IFS=$'\t' read -r dec enc < <(generate_vless_enc) || { ui_error "生成 VLESS ENC 密钥失败"; return 1; }
      fi
      warp=$(prompt_warp) || return 1
      ;;

    tunnel-named)
      local default_host=""
      has_valid_acme && default_host="tunnel.$(acme_domain)"
      sni=$(ui_input "固定隧道域名：" "$default_host" "tunnel.example.com") || return 0
      valid_domain "$sni" || { ui_error "域名格式无效：$sni"; return 1; }
      token=$(gum input --password --prompt "Cloudflare Tunnel Token： " --prompt.foreground 212) || return 0
      [[ -n "$token" ]] || { ui_error "Token 不能为空"; return 1; }
      preferred=$(ui_input "优选域名/IP（留空直接用 ${sni}）：" "" "可选") || return 0
      address=${preferred:-$sni}
      port=$(random_port)
      path=$(ui_input "WebSocket 路径：" "/$(random_hex 6)") || return 0
      if ui_confirm "是否启用 VLESS ENC（仅新版 Xray 客户端支持）？" false; then
        IFS=$'\t' read -r dec enc < <(generate_vless_enc) || { ui_error "生成 VLESS ENC 密钥失败"; return 1; }
      fi
      warp=$(prompt_warp) || return 1
      ;;
  esac

  [[ -n "${path:-}" && "$path" != /* ]] && path="/$path"
  uuid=$("$XRAY_BIN" uuid)

  local node_json
  node_json=$(jq -n \
    --arg type "$type" \
    --argjson port "$port" \
    --arg address "$address" \
    --argjson warp "$warp" \
    --arg uuid "$uuid" \
    --arg sni "${sni:-}" \
    --arg path "${path:-}" \
    --arg private_key "$priv" \
    --arg public_key "$pub" \
    --arg short_id "$sid" \
    --arg decryption "$dec" \
    --arg encryption "$enc" \
    --arg preferred_address "$preferred" '
    {
      core: "xray", type: $type, port: $port, address: $address, warp: $warp,
      uuid: $uuid, sni: $sni, path: $path,
      private_key: $private_key, public_key: $public_key, short_id: $short_id,
      decryption: $decryption, encryption: $encryption,
      preferred_address: $preferred_address
    }')

  nodes_set "$type" "$node_json"
  apply_core xray || return 1

  if [[ "$type" == "tunnel-quick" ]]; then
    setup_quick_tunnel_service "$port" || return 1
    node_json=$(nodes_read | jq -c '.["tunnel-quick"]')
  elif [[ "$type" == "tunnel-named" ]]; then
    setup_named_tunnel_service "$token" || return 1
    ui_info "请在 Cloudflare Zero Trust Published Application 中配置："
    printf '  Hostname: %s\n  Service:  http://127.0.0.1:%s\n\n' "$sni" "$port"
  fi

  ui_info "$(node_type_title "$type") 节点已生效！"
  printf '\n%s\n' "$(render_node_uri "$type" "$node_json")"
}

setup_sing_box_node() {
  local type=$1
  ensure_sing_box || return 1

  local port address warp uuid="" password tls_mode sni cert_sha256=""
  port=$(prompt_port) || return 0
  address=$(prompt_address) || return 0
  warp=$(prompt_warp) || return 1

  if has_valid_acme; then
    local root_domain
    root_domain=$(acme_domain)
    tls_mode="acme"
    sni=$root_domain
    if [[ "$address" == *."$root_domain" && "${address%."$root_domain"}" != *.* ]]; then
      sni=$address
    fi
  else
    ensure_self_signed_cert || { ui_error "生成自签证书失败"; return 1; }
    tls_mode="self"
    sni=$SELF_SNI
    [[ "$type" == "hysteria2" ]] && cert_sha256=$(cert_sha256_pin "$SELF_CERT")
  fi

  [[ "$type" == "tuic" ]] && uuid=$("$SING_BOX_BIN" generate uuid)
  password=$(random_hex 16)

  local node_json
  node_json=$(jq -n \
    --arg type "$type" \
    --argjson port "$port" \
    --arg address "$address" \
    --argjson warp "$warp" \
    --arg uuid "$uuid" \
    --arg password "$password" \
    --arg sni "$sni" \
    --arg tls_mode "$tls_mode" \
    --arg cert_sha256 "$cert_sha256" '
    {
      core: "sing-box", type: $type, port: $port, address: $address, warp: $warp,
      uuid: $uuid, password: $password, sni: $sni,
      tls_mode: $tls_mode, cert_sha256: $cert_sha256
    }')

  nodes_set "$type" "$node_json"
  apply_core sing-box || return 1

  ui_info "$(node_type_title "$type") 节点已生效！"
  printf '\n%s\n' "$(render_node_uri "$type" "$node_json")"
}

menu_xray() {
  while true; do
    ui_title "搭建 Xray 节点"
    local choice
    choice=$(ui_choose "选择协议（同协议再次搭建将覆盖重建）：" \
      "VLESS + REALITY + TCP" \
      "VLESS + REALITY + XHTTP" \
      "VLESS + XHTTP + H3 (需 ACME 证书)" \
      "VLESS + TLS + WS + Cloudflare CDN (需 ACME 证书)" \
      "VLESS + WS + Cloudflare 临时隧道 (Quick Tunnel)" \
      "VLESS + WS + Cloudflare 固定隧道 (Named Tunnel)" \
      "返回主菜单") || return 0
    case "$choice" in
      "VLESS + REALITY + TCP")                          setup_xray_node tcp || true; ui_pause ;;
      "VLESS + REALITY + XHTTP")                        setup_xray_node xhttp || true; ui_pause ;;
      "VLESS + XHTTP + H3 (需 ACME 证书)")              setup_xray_node xhttp-h3 || true; ui_pause ;;
      "VLESS + TLS + WS + Cloudflare CDN (需 ACME 证书)") setup_xray_node ws || true; ui_pause ;;
      "VLESS + WS + Cloudflare 临时隧道 (Quick Tunnel)") setup_xray_node tunnel-quick || true; ui_pause ;;
      "VLESS + WS + Cloudflare 固定隧道 (Named Tunnel)") setup_xray_node tunnel-named || true; ui_pause ;;
      "返回主菜单") return 0 ;;
    esac
  done
}

menu_sing_box() {
  while true; do
    ui_title "搭建 sing-box 节点"
    local choice
    choice=$(ui_choose "选择协议（同协议再次搭建将覆盖重建）：" \
      "TUIC" \
      "AnyTLS" \
      "Hysteria2" \
      "返回主菜单") || return 0
    case "$choice" in
      "TUIC")       setup_sing_box_node tuic || true; ui_pause ;;
      "AnyTLS")     setup_sing_box_node anytls || true; ui_pause ;;
      "Hysteria2")  setup_sing_box_node hysteria2 || true; ui_pause ;;
      "返回主菜单") return 0 ;;
    esac
  done
}

# ==============================================================================
# 查看节点、切换 WARP、卸载节点与一键卸载
# ==============================================================================

show_all_nodes() {
  ui_title "所有节点"
  local nodes_json keys key node_json egress port uri
  nodes_json=$(nodes_read)
  keys=$(jq -r 'keys[]' <<<"$nodes_json")
  if [[ -z "$keys" ]]; then
    gum style --faint "当前尚未搭建任何节点。"
    return 0
  fi

  while IFS= read -r key; do
    [[ -n "$key" ]] || continue
    node_json=$(jq -c --arg k "$key" '.[$k]' <<<"$nodes_json")
    egress=$(jq -r 'if .warp then "WARP" else "直出" end' <<<"$node_json")
    port=$(jq -r '.port' <<<"$node_json")
    uri=$(render_node_uri "$key" "$node_json")
    gum style --foreground 212 --bold "$(node_type_title "$key")  [端口: ${port} | 出站: ${egress}]"
    printf '%s\n\n' "$uri"
  done <<<"$keys"
}

node_port_conflict() {
  local self_key=$1 port=$2
  nodes_read | jq -e --arg k "$self_key" --argjson p "$port" \
    'to_entries | any(.key != $k and .value.port == $p)' >/dev/null 2>&1
}

manage_edit_node() {
  ui_title "编辑节点"
  local nodes_json keys key
  nodes_json=$(nodes_read)
  keys=$(jq -r 'keys[]' <<<"$nodes_json")
  if [[ -z "$keys" ]]; then
    gum style --faint "当前没有可编辑的节点。"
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

    local address sni path warp preferred tls_mode enc warp_label enc_label pref_label
    port=$(jq -r '.port' <<<"$draft_json")
    address=$(jq -r '.address // ""' <<<"$draft_json")
    sni=$(jq -r '.sni // ""' <<<"$draft_json")
    path=$(jq -r '.path // ""' <<<"$draft_json")
    warp=$(jq -r '.warp // false' <<<"$draft_json")
    preferred=$(jq -r '.preferred_address // ""' <<<"$draft_json")
    tls_mode=$(jq -r '.tls_mode // ""' <<<"$draft_json")
    enc=$(jq -r '.encryption // "none"' <<<"$draft_json")

    [[ "$warp" == "true" ]] && warp_label="开启" || warp_label="关闭"
    [[ "$enc" != "none" ]] && enc_label="已启用" || enc_label="未启用"
    pref_label=${preferred:-（默认域名）}

    local -a items=()
    case "$type" in
      tcp)
        items=(
          "监听端口         : ${port}"
          "连接地址         : ${address}"
          "REALITY 伪装域名 : ${sni}"
          "WARP 出站        : ${warp_label}"
          "重置凭据 (UUID 与 REALITY 密钥)"
        )
        ;;
      xhttp)
        items=(
          "监听端口         : ${port}"
          "连接地址         : ${address}"
          "REALITY 伪装域名 : ${sni}"
          "XHTTP 路径       : ${path}"
          "WARP 出站        : ${warp_label}"
          "重置凭据 (UUID 与 REALITY 密钥)"
        )
        ;;
      xhttp-h3)
        items=(
          "监听端口 (UDP)   : ${port}"
          "TLS 域名         : ${sni}"
          "连接地址         : ${address}"
          "XHTTP 路径       : ${path}"
          "WARP 出站        : ${warp_label}"
          "重置凭据 (UUID)"
        )
        ;;
      ws)
        items=(
          "CF HTTPS 端口    : ${port}"
          "服务域名         : ${sni}"
          "优选域名/IP      : ${pref_label}"
          "WebSocket 路径   : ${path}"
          "VLESS ENC        : ${enc_label}"
          "WARP 出站        : ${warp_label}"
          "重置凭据 (UUID)"
        )
        ;;
      tunnel-quick)
        items=(
          "本地回源端口     : ${port}"
          "优选域名/IP      : ${pref_label}"
          "WebSocket 路径   : ${path}"
          "VLESS ENC        : ${enc_label}"
          "WARP 出站        : ${warp_label}"
          "重置凭据 (UUID)"
        )
        ;;
      tunnel-named)
        items=(
          "固定隧道域名     : ${sni}"
          "优选域名/IP      : ${pref_label}"
          "本地回源端口     : ${port}"
          "WebSocket 路径   : ${path}"
          "VLESS ENC        : ${enc_label}"
          "WARP 出站        : ${warp_label}"
          "重置凭据 (UUID)"
        )
        ;;
      tuic|anytls|hysteria2)
        items=(
          "监听端口         : ${port}"
          "连接地址         : ${address}"
        )
        [[ "$tls_mode" == "acme" ]] && items+=("TLS SNI          : ${sni}")
        items+=(
          "WARP 出站        : ${warp_label}"
          "重置凭据"
        )
        ;;
    esac
    items+=("保存并应用" "放弃并返回")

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
        if node_port_conflict "$key" "$new_val"; then
          ui_error "端口 ${new_val} 已被其他节点占用"
          ui_pause
          continue
        fi
        draft_json=$(jq -c --argjson p "$new_val" '.port = $p' <<<"$draft_json")
        ;;

      "CF HTTPS 端口"*)
        new_val=$(ui_choose "选择 Cloudflare HTTPS 代理端口：" 443 2053 2083 2087 2096 8443) || continue
        if node_port_conflict "$key" "$new_val"; then
          ui_error "端口 ${new_val} 已被其他节点占用"
          ui_pause
          continue
        fi
        draft_json=$(jq -c --argjson p "$new_val" '.port = $p' <<<"$draft_json")
        ;;

      "连接地址"*)
        new_val=$(ui_input "节点连接地址 (IP 或域名)：" "$address") || continue
        [[ -n "$new_val" ]] || { ui_error "地址不能为空"; ui_pause; continue; }
        draft_json=$(jq -c --arg a "$new_val" '.address = $a' <<<"$draft_json")
        if [[ "$core" == "sing-box" && "$tls_mode" == "acme" ]] && has_valid_acme; then
          local root_d
          root_d=$(acme_domain)
          if [[ "$new_val" == *."$root_d" && "${new_val%."$root_d"}" != *.* ]]; then
            draft_json=$(jq -c --arg s "$new_val" '.sni = $s' <<<"$draft_json")
          fi
        fi
        ;;

      "优选域名/IP"*)
        new_val=$(ui_input "优选域名/IP（留空还原默认域名）：" "$preferred" "可选") || continue
        draft_json=$(jq -c --arg pref "$new_val" '
          .preferred_address = $pref
          | .address = (if $pref != "" then $pref else .sni end)
        ' <<<"$draft_json")
        ;;

      "REALITY 伪装域名"*|"TLS 域名"*|"服务域名"*|"固定隧道域名"*|"TLS SNI"*)
        new_val=$(ui_input "新域名：" "$sni") || continue
        valid_domain "$new_val" || { ui_error "域名格式无效：$new_val"; ui_pause; continue; }
        draft_json=$(jq -c --arg s "$new_val" '
          . as $old
          | .sni = $s
          | if (.type == "ws" or .type == "tunnel-named") and (.preferred_address // "") == "" then
              .address = $s
            elif .type == "xhttp-h3" and $old.address == $old.sni then
              .address = $s
            else . end
        ' <<<"$draft_json")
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
        draft_json=$(jq -c '.warp = (.warp | not)' <<<"$draft_json")
        ;;

      "重置凭据"*)
        ui_confirm "确认重新生成该节点的凭据？（旧分享链接将失效）" false || continue
        if [[ "$core" == "xray" ]]; then
          local new_uuid
          new_uuid=$("$XRAY_BIN" uuid)
          draft_json=$(jq -c --arg u "$new_uuid" '.uuid = $u' <<<"$draft_json")
          if [[ "$type" == "tcp" || "$type" == "xhttp" ]]; then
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

      "保存并应用")
        if [[ "$draft_json" == "$orig_json" ]]; then
          ui_info "未作任何修改。"
          return 0
        fi
        if [[ $(jq -r '.warp' <<<"$draft_json") == "true" ]]; then
          ensure_warp || { ui_pause; continue; }
        fi
        nodes_set "$key" "$draft_json"
        if ! apply_core "$core"; then
          nodes_set "$key" "$orig_json"
          ui_error "应用失败，已恢复原节点配置。"
          ui_pause
          continue
        fi

        local new_port
        new_port=$(jq -r '.port' <<<"$draft_json")
        if [[ "$type" == "tunnel-quick" && "$new_port" != "$old_port" ]]; then
          setup_quick_tunnel_service "$new_port" || return 1
          draft_json=$(nodes_read | jq -c '.["tunnel-quick"]')
        elif [[ "$type" == "tunnel-named" && "$new_port" != "$old_port" ]]; then
          ui_warn "本地回源端口已变更，请同步更新 Cloudflare Published Application 为：http://127.0.0.1:${new_port}"
        fi

        ui_info "$(node_type_title "$key") 节点已更新并生效！"
        printf '\n%s\n' "$(render_node_uri "$key" "$draft_json")"
        return 0
        ;;

      "放弃并返回")
        return 0
        ;;
    esac
  done
}

manage_warp_switch() {
  ui_title "切换节点 WARP 出口"
  local nodes_json keys key
  nodes_json=$(nodes_read)
  keys=$(jq -r 'keys[]' <<<"$nodes_json")
  if [[ -z "$keys" ]]; then
    gum style --faint "当前没有可切换的节点。"
    return 0
  fi

  local -a options=() selected_items=() selected_args=()
  local title port is_warp label
  while IFS= read -r key; do
    [[ -n "$key" ]] || continue
    title=$(node_type_title "$key")
    port=$(jq -r --arg k "$key" '.[$k].port' <<<"$nodes_json")
    is_warp=$(jq -r --arg k "$key" '.[$k].warp' <<<"$nodes_json")
    label="${key}  |  ${title} (端口 ${port})"
    options+=("$label")
    [[ "$is_warp" == "true" ]] && selected_items+=("$label")
  done <<<"$keys"

  if [[ ${#selected_items[@]} -gt 0 ]]; then
    local selected_csv
    selected_csv=$(IFS=,; printf '%s' "${selected_items[*]}")
    selected_args=(--selected "$selected_csv")
  fi

  local chosen
  chosen=$(gum choose --no-limit --cursor.foreground 212 --selected.foreground 212 \
    --header "空格勾选走 WARP 的节点，回车保存（Esc 取消）：" \
    ${selected_args[@]+"${selected_args[@]}"} "${options[@]}") || return 0

  local warp_keys_json='[]'
  if [[ -n "$chosen" ]]; then
    ensure_warp || return 1
    warp_keys_json=$(printf '%s\n' "$chosen" | awk '{print $1}' | jq -R . | jq -s .)
  fi

  local next
  next=$(jq --argjson w "$warp_keys_json" '
    with_entries(.value.warp = (.key as $k | ($w | index($k) != null)))
  ' <<<"$nodes_json")
  nodes_write "$next"

  apply_core_if_installed xray || true
  apply_core_if_installed sing-box || true
  ui_info "节点 WARP 出口已更新"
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
  chosen=$(gum choose --no-limit --cursor.foreground 212 --selected.foreground 212 \
    --header "空格勾选要删除的节点，回车确认（Esc 取消）：" "${options[@]}") || return 0
  [[ -n "$chosen" ]] || return 0

  ui_confirm "确认删除选中的节点？" false || return 0

  local del_keys del_json
  del_keys=$(printf '%s\n' "$chosen" | awk '{print $1}')
  del_json=$(printf '%s\n' "$del_keys" | jq -R . | jq -s .)
  nodes_delete "$del_json"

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

  apply_core_if_installed xray || true
  apply_core_if_installed sing-box || true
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
# 首次运行线性引导
# ==============================================================================

wizard_protocol_options() {
  printf '%s\n' \
    "tcp           |  VLESS REALITY TCP（推荐直连，免域名）" \
    "xhttp         |  VLESS REALITY XHTTP（推荐直连，免域名）" \
    "hysteria2     |  Hysteria2（高速 UDP，抗弱网）" \
    "tuic          |  TUIC（QUIC 高速直连）" \
    "anytls        |  AnyTLS（轻量化直连）"
  if has_valid_acme; then
    printf '%s\n' \
      "xhttp-h3      |  VLESS XHTTP H3（直连 QUIC，需 UDP 放行）" \
      "ws            |  VLESS WS + Cloudflare CDN（套盾防封）"
  fi
  printf '%s\n' \
    "tunnel-quick  |  Cloudflare 临时隧道（免域名穿透，测试用）" \
    "tunnel-named  |  Cloudflare 固定隧道（自有域名穿透）"
}

onboarding_wizard() {
  # ---- 步骤 1/3：域名与证书 ----
  ui_title "快速引导 (1/3) · 域名与证书"
  if has_valid_acme; then
    gum style --foreground 42 "已检测到有效 ACME 证书 ($(acme_domain))，将自动复用。"
    printf '\n'
    read -r -p "按 Enter 进入下一步..." _ || true
  else
    gum style --faint "配置 Cloudflare ACME 泛域名证书后，可启用 H3 / WS CDN 节点，sing-box 也将使用正式证书。"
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

  # ---- 步骤 2/3：选择要搭建的节点 ----
  ui_title "快速引导 (2/3) · 选择节点"
  if has_valid_acme; then
    gum style --foreground 42 "证书状态：ACME 已安装 ($(acme_domain), *.$(acme_domain))"
  else
    gum style --faint "证书状态：未配置（仅显示无需 ACME 证书的协议）"
  fi
  printf '\n'
  local -a proto_options=()
  local line chosen
  while IFS= read -r line; do
    [[ -n "$line" ]] && proto_options+=("$line")
  done < <(wizard_protocol_options)

  chosen=$(gum choose --no-limit --cursor.foreground 212 --selected.foreground 212 \
    --header "空格勾选要安装的协议（可多选），回车继续（Esc 返回主菜单）：" \
    "${proto_options[@]}") || return 0
  if [[ -z "$chosen" ]]; then
    ui_warn "未选择任何节点，进入主菜单。"
    return 0
  fi

  local -a selected_types=()
  local t
  while IFS= read -r t; do
    [[ -n "$t" ]] && selected_types+=("$t")
  done < <(printf '%s\n' "$chosen" | awk '{print $1}')

  # ---- 步骤 3/3：统一选项与极简部署 ----
  ui_title "快速引导 (3/3) · 参数确认与部署"
  local warp="false"
  if ui_confirm "是否让所选节点默认走 WARP 出站？" false; then
    ensure_warp || return 1
    warp="true"
  fi

  local public_ip="" reality_sni="" need_xray=0 need_sb=0
  local quick_port="" named_token="" named_sni="" named_port=""
  local -a tips=()

  for t in "${selected_types[@]}"; do
    case "$t" in
      tcp|xhttp|xhttp-h3|ws|tunnel-quick|tunnel-named) need_xray=1 ;;
      tuic|anytls|hysteria2) need_sb=1 ;;
    esac
  done

  if (( need_xray )); then
    ensure_xray || return 1
  fi
  if (( need_sb )); then
    ensure_sing_box || return 1
  fi

  # 直连节点统一探测一次公网 IPv4
  for t in "${selected_types[@]}"; do
    case "$t" in
      tcp|xhttp|tuic|anytls|hysteria2)
        if [[ -z "$public_ip" ]]; then
          public_ip=$(detect_public_ipv4 || true)
          [[ -n "$public_ip" ]] || { public_ip=$(prompt_address) || return 0; }
        fi
        ;;
    esac
  done

  # REALITY 节点统一探测一次地区推荐伪装域名
  for t in "${selected_types[@]}"; do
    if [[ "$t" == "tcp" || "$t" == "xhttp" ]]; then
      reality_sni=$(detect_reality_sni)
      break
    fi
  done

  # 逐个生成并写入 nodes.json（仅对专属必填项交互）
  for t in "${selected_types[@]}"; do
    local port address sni="" path="" uuid="" password="" priv="" pub="" sid=""
    local preferred="" tls_mode="" cert_sha256="" node_json

    case "$t" in
      tcp|xhttp)
        port=$(random_port)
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
        port=$(random_port)
        sni="h3.$(acme_domain)"
        address=$sni
        path="/$(random_hex 6)"
        uuid=$("$XRAY_BIN" uuid)
        tips+=("XHTTP-H3：请将 ${sni} 解析到 ${public_ip:-服务器 IP}（Cloudflare 关闭小黄云），并放行 UDP 端口 ${port}。")
        ;;

      ws)
        ui_info "配置 VLESS WS + Cloudflare CDN："
        local sub
        sub=$(ui_input "子域名前缀（根域名 $(acme_domain)）：" "cdn") || return 0
        sni="${sub}.$(acme_domain)"
        valid_domain "$sni" || { ui_error "域名格式无效：$sni"; return 1; }
        preferred=$(ui_input "优选域名/IP（留空直接用 ${sni}）：" "" "可选") || return 0
        address=${preferred:-$sni}
        port=$(ui_choose "选择 Cloudflare HTTPS 代理端口：" 443 2053 2083 2087 2096 8443) || return 0
        path="/$(random_hex 6)"
        uuid=$("$XRAY_BIN" uuid)
        tips+=("WS CF-CDN：请在 Cloudflare 将 ${sni} 指向服务器 IP，开启小黄云，SSL/TLS 设为 Full (strict)。")
        ;;

      tunnel-quick)
        ui_info "配置 Cloudflare 临时隧道："
        port=$(random_port)
        quick_port=$port
        preferred=$(ui_input "优选域名/IP（留空使用临时域名）：" "" "可选") || return 0
        address=${preferred:-pending.trycloudflare.com}
        sni="pending.trycloudflare.com"
        path="/$(random_hex 6)"
        uuid=$("$XRAY_BIN" uuid)
        ;;

      tunnel-named)
        ui_info "配置 Cloudflare 固定隧道："
        local default_host=""
        has_valid_acme && default_host="tunnel.$(acme_domain)"
        sni=$(ui_input "固定隧道域名：" "$default_host" "tunnel.example.com") || return 0
        valid_domain "$sni" || { ui_error "域名格式无效：$sni"; return 1; }
        named_token=$(gum input --password --prompt "Cloudflare Tunnel Token： " --prompt.foreground 212) || return 0
        [[ -n "$named_token" ]] || { ui_error "Token 不能为空"; return 1; }
        preferred=$(ui_input "优选域名/IP（留空直接用 ${sni}）：" "" "可选") || return 0
        address=${preferred:-$sni}
        port=$(random_port)
        named_sni=$sni
        named_port=$port
        path="/$(random_hex 6)"
        uuid=$("$XRAY_BIN" uuid)
        tips+=("固定隧道：请在 Cloudflare Zero Trust Published Application 配置 Hostname=${named_sni} -> http://127.0.0.1:${named_port}。")
        ;;

      tuic|anytls|hysteria2)
        port=$(random_port)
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

    if [[ "$t" == "tuic" || "$t" == "anytls" || "$t" == "hysteria2" ]]; then
      node_json=$(jq -n \
        --arg type "$t" --argjson port "$port" --arg address "$address" --argjson warp "$warp" \
        --arg uuid "$uuid" --arg password "$password" --arg sni "$sni" \
        --arg tls_mode "$tls_mode" --arg cert_sha256 "$cert_sha256" '
        {
          core: "sing-box", type: $type, port: $port, address: $address, warp: $warp,
          uuid: $uuid, password: $password, sni: $sni,
          tls_mode: $tls_mode, cert_sha256: $cert_sha256
        }')
    else
      node_json=$(jq -n \
        --arg type "$t" --argjson port "$port" --arg address "$address" --argjson warp "$warp" \
        --arg uuid "$uuid" --arg sni "$sni" --arg path "$path" \
        --arg private_key "$priv" --arg public_key "$pub" --arg short_id "$sid" \
        --arg preferred_address "$preferred" '
        {
          core: "xray", type: $type, port: $port, address: $address, warp: $warp,
          uuid: $uuid, sni: $sni, path: $path,
          private_key: $private_key, public_key: $public_key, short_id: $short_id,
          decryption: "none", encryption: "none", preferred_address: $preferred_address
        }')
    fi
    nodes_set "$t" "$node_json"
  done

  # 统一应用各内核配置与隧道服务
  if (( need_xray )); then
    apply_core xray || return 1
  fi
  if (( need_sb )); then
    apply_core sing-box || return 1
  fi
  if [[ -n "$quick_port" ]]; then
    setup_quick_tunnel_service "$quick_port" || return 1
  fi
  if [[ -n "$named_token" ]]; then
    setup_named_tunnel_service "$named_token" || return 1
  fi

  # ---- 完成展示 ----
  show_all_nodes
  if [[ ${#tips[@]} -gt 0 ]]; then
    local tip
    gum style --foreground 214 --bold "后续配置提醒："
    for tip in "${tips[@]}"; do
      printf '  • %s\n' "$tip"
    done
    printf '\n'
  fi
  gum style --faint "部署完成！后续随时运行 rb 即可打开管理菜单。"
  ui_pause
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

show_status_bar() {
  local xray_st="未装" sb_st="未装" acme_st="未配置" count
  [[ -x "$XRAY_BIN" ]] && xray_st="已装"
  [[ -x "$SING_BOX_BIN" ]] && sb_st="已装"
  has_valid_acme && acme_st="$(acme_domain)"
  count=$(nodes_read | jq 'length')

  gum style --border rounded --border-foreground 240 --padding "0 1" --margin "0 0 1 0" \
    "Xray: ${xray_st}  |  sing-box: ${sb_st}  |  节点数: ${count}  |  ACME: ${acme_st}"
}

main_menu() {
  require_root
  ensure_base_deps
  ensure_gum
  install_rb_command

  if [[ $(nodes_read | jq 'length') -eq 0 ]]; then
    ui_title "欢迎使用 Rainbow"
    gum style --faint "当前尚未搭建任何节点，可通过快速引导按步骤完成证书与节点部署。"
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
      "查看所有节点" \
      "搭建 Xray 节点" \
      "搭建 sing-box 节点" \
      "编辑节点" \
      "切换节点 WARP 出口" \
      "卸载节点" \
      "证书管理" \
      "更新脚本" \
      "一键卸载" \
      "退出") || exit 0

    case "$action" in
      "查看所有节点")       show_all_nodes; ui_pause ;;
      "搭建 Xray 节点")     menu_xray ;;
      "搭建 sing-box 节点") menu_sing_box ;;
      "编辑节点")           manage_edit_node || true; ui_pause ;;
      "切换节点 WARP 出口") manage_warp_switch || true; ui_pause ;;
      "卸载节点")           manage_remove_nodes || true; ui_pause ;;
      "证书管理")           manage_tls ;;
      "更新脚本")           update_rainbow || true; ui_pause ;;
      "一键卸载")           uninstall_rainbow ;;
      "退出")               exit 0 ;;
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
