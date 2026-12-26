#!/usr/bin/env bash
# sing-box-tcp-brutal: One-click installer & manager
# Modes:
#   1. standalone : sing-box (VLESS + xtls-rprx-vision + REALITY) + tcp-brutal v2
#   2. landing    : sing-box only (no tcp-brutal, ideal for same-DC LAN landing VPS)
#   3. relay      : zhboner/realm TCP port forwarder + tcp-brutal v2 (for relay VPS)
#
# Target OS : Debian 11+ / Ubuntu 20.04+ (Linux kernel >= 5.10 for tcp-brutal)
# Clients   : iOS Shadowrocket, Clash Verge Rev / FlClash / Mihomo, sing-box, v2rayN

set -Eeuo pipefail

readonly SCRIPT_VERSION="2.0.1"
readonly CMD_NAME="sbb"
readonly INSTALL_BIN="/usr/local/bin/${CMD_NAME}"
readonly DAEMON_BIN="/usr/local/bin/sbb-brutal-auto"
readonly DAEMON_SERVICE="/etc/systemd/system/sbb-brutal-auto.service"
readonly SINGBOX_CONFIG="/etc/sing-box/config.json"
readonly REALM_BIN="/usr/local/bin/realm"
readonly REALM_DIR="/etc/realm"
readonly REALM_CONFIG="${REALM_DIR}/config.json"
readonly REALM_SERVICE="/etc/systemd/system/realm.service"
readonly STATE_DIR="/etc/sing-box-brutal"
readonly SETTINGS_FILE="${STATE_DIR}/settings.env"
readonly SYSCTL_FILE="/etc/sysctl.d/99-sbb-tcp.conf"
readonly TCP_BRUTAL_INSTALL_URL="https://tcp.hy2.sh/"
readonly DEFAULT_RAW_URL="${SBB_RAW_URL:-https://raw.githubusercontent.com/ykkaabb/sing-box-tcp-brutal/main/install.sh}"

# State variables populated during install or loaded from settings.env
MODE="standalone"
SERVER_HOST=""
LISTEN_ADDR="::"
PORT="443"
CLIENT_HOST=""
CLIENT_PORT="443"
SNI="www.microsoft.com"
FINGERPRINT="chrome"
UUID=""
PRIVATE_KEY=""
PUBLIC_KEY=""
SHORT_ID=""
REMARK="VPS-REALITY-Brutal"
RATE_MBPS="150"
BRUTAL_PORTS="443"
BRUTAL_TTL="1800"
BRUTAL_INTERVAL="1"
EXTRA_PREFIXES=""

# Color helpers (disabled when not attached to a TTY)
if [[ -t 1 ]]; then
  RED=$'\033[0;31m'
  GREEN=$'\033[0;32m'
  YELLOW=$'\033[1;33m'
  CYAN=$'\033[0;36m'
  BOLD=$'\033[1m'
  NC=$'\033[0m'
else
  RED=""
  GREEN=""
  YELLOW=""
  CYAN=""
  BOLD=""
  NC=""
fi

info() { printf '%s[INFO]%s %s\n' "${CYAN}" "${NC}" "$*"; }
ok()   { printf '%s[ OK ]%s %s\n' "${GREEN}" "${NC}" "$*"; }
warn() { printf '%s[WARN]%s %s\n' "${YELLOW}" "${NC}" "$*" >&2; }
err()  { printf '%s[ERR ]%s %s\n' "${RED}" "${NC}" "$*" >&2; }
die()  { err "$*"; exit 1; }

on_error() {
  local line="$1"
  err "脚本在第 ${line} 行执行失败，请检查上方报错信息。"
}
trap 'on_error ${LINENO}' ERR

# ---------------------------------------------------------------------------
# Environment & validation helpers
# ---------------------------------------------------------------------------
require_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    die "请使用 root 权限运行此脚本（例如：sudo bash install.sh 或 sudo ${CMD_NAME}）。"
  fi
}

check_os_and_kernel() {
  local need_brutal="${1:-true}"

  if [[ ! -f /etc/os-release ]]; then
    die "无法识别操作系统（缺少 /etc/os-release）。"
  fi
  # shellcheck source=/dev/null
  source /etc/os-release

  case "${ID:-}" in
    debian|ubuntu) ;;
    *)
      die "当前系统为 ${ID:-unknown}，本脚本仅支持 Debian / Ubuntu。"
      ;;
  esac

  if [[ ! -d /run/systemd/system ]]; then
    die "未检测到 systemd 运行环境，无法管理后台服务。"
  fi

  local arch
  arch="$(dpkg --print-architecture)"
  case "${arch}" in
    amd64|arm64) ;;
    *)
      die "暂不支持当前架构：${arch}（仅支持 amd64 / arm64）。"
      ;;
  esac

  local kver major minor
  kver="$(uname -r)"
  if [[ "${need_brutal}" == "true" ]]; then
    major="${kver%%.*}"
    minor="${kver#*.}"
    minor="${minor%%[^0-9]*}"
    if [[ ! "${major}" =~ ^[0-9]+$ || ! "${minor}" =~ ^[0-9]+$ ]]; then
      die "无法解析内核版本：${kver}"
    fi
    if (( major < 5 || (major == 5 && minor < 10) )); then
      die "Linux 内核版本过低（当前 ${kver}），HyNetworks/tcp-brutal v2 要求内核 >= 5.10。请先升级内核或更换 Debian 12+ / Ubuntu 22.04+。"
    fi
  fi

  ok "环境检查通过：${PRETTY_NAME:-${ID}} | 架构 ${arch} | 内核 ${kver}"
}

validate_port() {
  local p="$1"
  [[ "${p}" =~ ^[0-9]+$ ]] && (( p >= 1 && p <= 65535 ))
}

validate_rate() {
  local r="$1"
  [[ "${r}" =~ ^[0-9]+$ ]] && (( r >= 1 && r <= 10000 ))
}

validate_sni() {
  local s="$1"
  [[ "${s}" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)+$ ]]
}

validate_remote() {
  # Accepts IPv4:port, domain:port, or [IPv6]:port
  local target="$1"
  local host port
  if [[ "${target}" =~ ^\[([0-9A-Fa-f:]+)\]:([0-9]+)$ ]]; then
    host="${BASH_REMATCH[1]}"
    port="${BASH_REMATCH[2]}"
    [[ "${host}" == *:* ]] && validate_port "${port}"
    return $?
  elif [[ "${target}" =~ ^([^:]+):([0-9]+)$ ]]; then
    host="${BASH_REMATCH[1]}"
    port="${BASH_REMATCH[2]}"
    if [[ "${host}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || validate_sni "${host}"; then
      validate_port "${port}"
      return $?
    fi
  fi
  return 1
}

check_port_free() {
  local p="$1"
  local allow_proc="${2:-sing-box}"
  local listeners
  listeners="$(ss -Htlpn "( sport = :${p} )" 2>/dev/null || true)"
  if [[ -n "${listeners}" ]] && ! grep -q "\"${allow_proc}\"" <<< "${listeners}"; then
    warn "检测到端口 ${p} 已被其他进程占用："
    printf '%s\n' "${listeners}" >&2
    return 1
  fi
  return 0
}

detect_public_ip() {
  local ip=""
  local url
  for url in "https://api.ipify.org" "https://ipv4.icanhazip.com" "https://ifconfig.me/ip"; do
    ip="$(curl -4 -fsS --max-time 5 "${url}" 2>/dev/null | tr -d '[:space:]' || true)"
    if [[ "${ip}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
      printf '%s\n' "${ip}"
      return 0
    fi
  done
  for url in "https://api6.ipify.org" "https://ipv6.icanhazip.com"; do
    ip="$(curl -6 -fsS --max-time 5 "${url}" 2>/dev/null | tr -d '[:space:]' || true)"
    if [[ "${ip}" == *:* ]]; then
      printf '%s\n' "${ip}"
      return 0
    fi
  done
  return 1
}

detect_private_ip() {
  local ip
  while IFS= read -r ip; do
    case "${ip}" in
      10.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[0-1].*|100.[6-9][0-9].*|100.1[0-2][0-7].*)
        printf '%s\n' "${ip}"
        return 0
        ;;
    esac
  done < <(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 || true)
  return 1
}

is_dualstack_ready() {
  [[ -f /proc/net/if_inet6 ]] && [[ "$(sysctl -n net.ipv6.bindv6only 2>/dev/null || echo 1)" == "0" ]]
}

format_listen_endpoint() {
  local port="$1"
  if is_dualstack_ready; then
    printf '[::]:%s\n' "${port}"
  else
    printf '0.0.0.0:%s\n' "${port}"
  fi
}

format_host_port() {
  local host="$1"
  local port="$2"
  if [[ "${host}" == *:* && "${host}" != \[*\] ]]; then
    printf '[%s]:%s\n' "${host}" "${port}"
  else
    printf '%s:%s\n' "${host}" "${port}"
  fi
}

test_sni_tls13() {
  local sni="$1"
  info "正在从本机探测伪装域名 ${sni}:443 的 TLS 1.3 连通性..."
  local out
  out="$(openssl s_client -connect "${sni}:443" -servername "${sni}" -tls1_3 -brief </dev/null 2>&1 || true)"
  if grep -qiE "TLSv1\.3|Protocol version: TLSv1\.3" <<< "${out}"; then
    ok "伪装域名 ${sni} 支持 TLS 1.3 且本机可达。"
  else
    warn "未能确认 ${sni} 的 TLS 1.3 握手（可能目标站点不支持 TLS 1.3 或本机访问受限），建议更换如 www.microsoft.com / gateway.icloud.com。"
  fi
}

# ---------------------------------------------------------------------------
# Package & binary installation
# ---------------------------------------------------------------------------
install_base_deps() {
  local need_qr="${1:-true}"
  info "安装基础依赖..."
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  local pkgs=(curl ca-certificates jq openssl iproute2 gnupg tar)
  if [[ "${need_qr}" == "true" ]]; then
    pkgs+=(qrencode)
  fi
  apt-get install -y -qq "${pkgs[@]}" >/dev/null
  ok "基础依赖安装完成。"
}

configure_sysctl_fq_bbr() {
  info "配置系统默认队列调度 fq 与回退拥塞控制 BBR（供 TCP pacing 与首包使用）..."
  cat > "${SYSCTL_FILE}" <<'EOF'
# Managed by sing-box-tcp-brutal (sbb)
# fq qdisc is required for accurate TCP pacing (tcp-brutal & BBR)
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
  sysctl --system >/dev/null 2>&1 || warn "部分 sysctl 参数未生效（容器虚拟化环境常见），将继续执行。"
}

install_tcp_brutal() {
  if command -v brutalctl >/dev/null 2>&1 \
    && grep -qw brutal /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
    ok "已检测到 tcp-brutal 内核模块与 brutalctl，跳过重复安装。"
    return 0
  fi

  info "正在通过官方脚本安装 HyNetworks/tcp-brutal v2（内核模块 + brutalctl）..."
  bash <(curl -fsSL "${TCP_BRUTAL_INSTALL_URL}")

  modprobe brutal >/dev/null 2>&1 || true

  if ! command -v brutalctl >/dev/null 2>&1; then
    die "未找到 brutalctl 命令，tcp-brutal v2 安装可能未完成。"
  fi
  if ! grep -qw brutal /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
    die "内核可用拥塞控制列表中未检测到 brutal（常见原因：OpenVZ/LXC 容器不允许加载内核模块，或缺少 linux-headers-$(uname -r)）。"
  fi
  ok "HyNetworks/tcp-brutal v2 安装并加载成功。"
}

install_sing_box() {
  info "配置 SagerNet 官方 APT 仓库并安装 sing-box 稳定版..."
  mkdir -p /etc/apt/keyrings
  curl -fsSL https://sing-box.app/gpg.key -o /etc/apt/keyrings/sagernet.asc
  chmod a+r /etc/apt/keyrings/sagernet.asc

  cat > /etc/apt/sources.list.d/sagernet.sources <<'EOF'
Types: deb
URIs: https://deb.sagernet.org/
Suites: *
Components: *
Enabled: yes
Signed-By: /etc/apt/keyrings/sagernet.asc
EOF

  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq sing-box >/dev/null

  if ! command -v sing-box >/dev/null 2>&1; then
    die "sing-box 安装失败。"
  fi

  if grep -q '^User=sing-box' /lib/systemd/system/sing-box.service /usr/lib/systemd/system/sing-box.service 2>/dev/null; then
    if ! id -u sing-box >/dev/null 2>&1; then
      useradd -r -s /usr/sbin/nologin sing-box || true
    fi
  fi

  ok "sing-box 安装完成：$(sing-box version | head -n 1)"
}

install_realm() {
  local arch target_triple url tmp_dir extracted_bin
  arch="$(dpkg --print-architecture)"
  case "${arch}" in
    amd64) target_triple="x86_64-unknown-linux-musl" ;;
    arm64) target_triple="aarch64-unknown-linux-musl" ;;
    *) die "realm 不支持架构：${arch}" ;;
  esac

  url="https://github.com/zhboner/realm/releases/latest/download/realm-${target_triple}.tar.gz"
  info "正在下载官方静态版 realm（${target_triple}）..."

  tmp_dir="$(mktemp -d)"
  if ! curl -fsSL --max-time 60 "${url}" -o "${tmp_dir}/realm.tar.gz"; then
    rm -rf "${tmp_dir}"
    die "下载 realm 失败：${url}"
  fi

  tar -xzf "${tmp_dir}/realm.tar.gz" -C "${tmp_dir}"
  extracted_bin="$(find "${tmp_dir}" -type f -name realm | head -n 1 || true)"
  if [[ -z "${extracted_bin}" ]]; then
    rm -rf "${tmp_dir}"
    die "解压 realm 压缩包后未找到可执行文件。"
  fi

  install -m 755 "${extracted_bin}" "${REALM_BIN}"
  rm -rf "${tmp_dir}"

  cat > "${REALM_SERVICE}" <<EOF
[Unit]
Description=Realm high-performance TCP relay
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${REALM_BIN} -c ${REALM_CONFIG}
Restart=always
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
  ok "realm 安装完成：$(${REALM_BIN} -v 2>&1 | head -n 1)"
}

# ---------------------------------------------------------------------------
# State, sing-box config, realm config, brutal-auto daemon & client outputs
# ---------------------------------------------------------------------------
load_settings() {
  if [[ ! -f "${SETTINGS_FILE}" ]]; then
    die "未找到配置文件 ${SETTINGS_FILE}，请先执行安装。"
  fi
  # shellcheck source=/dev/null
  source "${SETTINGS_FILE}"
  # Backwards compatibility with v1.x settings.env
  MODE="${MODE:-standalone}"
  LISTEN_ADDR="${LISTEN_ADDR:-::}"
  CLIENT_HOST="${CLIENT_HOST:-${SERVER_HOST}}"
  CLIENT_PORT="${CLIENT_PORT:-${PORT}}"
  BRUTAL_PORTS="${BRUTAL_PORTS:-${PORT}}"
}

save_settings() {
  mkdir -p "${STATE_DIR}"
  chmod 700 "${STATE_DIR}"
  cat > "${SETTINGS_FILE}" <<EOF
# Managed by sing-box-tcp-brutal (sbb)
MODE=$(printf '%q' "${MODE}")
SERVER_HOST=$(printf '%q' "${SERVER_HOST}")
LISTEN_ADDR=$(printf '%q' "${LISTEN_ADDR}")
PORT=$(printf '%q' "${PORT}")
CLIENT_HOST=$(printf '%q' "${CLIENT_HOST}")
CLIENT_PORT=$(printf '%q' "${CLIENT_PORT}")
SNI=$(printf '%q' "${SNI}")
FINGERPRINT=$(printf '%q' "${FINGERPRINT}")
UUID=$(printf '%q' "${UUID}")
PRIVATE_KEY=$(printf '%q' "${PRIVATE_KEY}")
PUBLIC_KEY=$(printf '%q' "${PUBLIC_KEY}")
SHORT_ID=$(printf '%q' "${SHORT_ID}")
REMARK=$(printf '%q' "${REMARK}")
RATE_MBPS=$(printf '%q' "${RATE_MBPS}")
BRUTAL_PORTS=$(printf '%q' "${BRUTAL_PORTS}")
BRUTAL_TTL=$(printf '%q' "${BRUTAL_TTL}")
BRUTAL_INTERVAL=$(printf '%q' "${BRUTAL_INTERVAL}")
EXTRA_PREFIXES=$(printf '%q' "${EXTRA_PREFIXES:-}")
EOF
  chmod 600 "${SETTINGS_FILE}"
}

write_sing_box_config() {
  local tmp_cfg
  tmp_cfg="$(mktemp)"

  jq -n \
    --arg listen "${LISTEN_ADDR}" \
    --argjson port "${PORT}" \
    --arg uuid "${UUID}" \
    --arg sni "${SNI}" \
    --arg priv "${PRIVATE_KEY}" \
    --arg sid "${SHORT_ID}" \
    '{
      log: {
        level: "warn",
        timestamp: true
      },
      inbounds: [
        {
          type: "vless",
          tag: "vless-reality-in",
          listen: $listen,
          listen_port: $port,
          users: [
            {
              name: "default",
              uuid: $uuid,
              flow: "xtls-rprx-vision"
            }
          ],
          tls: {
            enabled: true,
            server_name: $sni,
            reality: {
              enabled: true,
              handshake: {
                server: $sni,
                server_port: 443
              },
              private_key: $priv,
              short_id: [$sid]
            }
          }
        }
      ],
      outbounds: [
        {
          type: "direct",
          tag: "direct"
        }
      ],
      route: {
        rules: [
          {
            action: "sniff"
          }
        ],
        final: "direct"
      }
    }' > "${tmp_cfg}"

  if ! sing-box check -c "${tmp_cfg}"; then
    rm -f "${tmp_cfg}"
    die "生成的 sing-box 配置校验失败，已中止写入。"
  fi

  mkdir -p /etc/sing-box
  # Backup outside /etc/sing-box/ because sing-box.service loads -C /etc/sing-box (*.json)
  if [[ -f "${SINGBOX_CONFIG}" ]]; then
    mkdir -p "${STATE_DIR}"
    cp -a "${SINGBOX_CONFIG}" "${STATE_DIR}/config.json.bak"
  fi

  mv "${tmp_cfg}" "${SINGBOX_CONFIG}"
  if id -u sing-box >/dev/null 2>&1; then
    chown root:sing-box "${SINGBOX_CONFIG}"
    chmod 640 "${SINGBOX_CONFIG}"
  else
    chown root:root "${SINGBOX_CONFIG}"
    chmod 600 "${SINGBOX_CONFIG}"
  fi
  ok "已写入并通过校验：${SINGBOX_CONFIG}"
}

ensure_realm_config() {
  mkdir -p "${REALM_DIR}"
  if [[ ! -f "${REALM_CONFIG}" ]]; then
    cat > "${REALM_CONFIG}" <<'EOF'
{
  "log": {
    "level": "warn",
    "output": "stdout"
  },
  "network": {
    "no_tcp": false,
    "use_udp": false,
    "tcp_keepalive": 15,
    "tcp_keepalive_probe": 3
  },
  "endpoints": []
}
EOF
    chmod 600 "${REALM_CONFIG}"
  fi
}

sync_brutal_ports_from_realm() {
  ensure_realm_config
  local ports_str
  ports_str="$(
    jq -r '.endpoints[].listen' "${REALM_CONFIG}" 2>/dev/null \
      | sed -E 's/^.*:([0-9]+)$/\1/' \
      | grep -E '^[0-9]+$' \
      | sort -nu \
      | tr '\n' ' ' \
      | sed -E 's/[[:space:]]+$//' || true
  )"
  BRUTAL_PORTS="${ports_str}"
  save_settings
}

realm_upsert_endpoint() {
  local listen_port="$1"
  local remote_addr="$2"
  local listen_ep tmp_cfg

  validate_port "${listen_port}" || die "本地监听端口无效：${listen_port}"
  validate_remote "${remote_addr}" || die "目标地址格式无效：${remote_addr}（示例：10.0.0.2:443 或 [fd00::2]:443）"

  ensure_realm_config
  listen_ep="$(format_listen_endpoint "${listen_port}")"

  tmp_cfg="$(mktemp)"
  jq \
    --arg port_suffix ":${listen_port}" \
    --arg listen "${listen_ep}" \
    --arg remote "${remote_addr}" \
    '
    .endpoints = (
      [(.endpoints // [])[] | select((.listen | endswith($port_suffix)) | not)]
      + [{listen: $listen, remote: $remote}]
    )
    ' "${REALM_CONFIG}" > "${tmp_cfg}"

  mv "${tmp_cfg}" "${REALM_CONFIG}"
  chmod 600 "${REALM_CONFIG}"
  sync_brutal_ports_from_realm
  open_firewall_if_ufw "${listen_port}"
}

realm_delete_endpoint() {
  local listen_port="$1"
  local before_cnt after_cnt tmp_cfg

  validate_port "${listen_port}" || die "端口无效：${listen_port}"
  ensure_realm_config

  before_cnt="$(jq '.endpoints | length' "${REALM_CONFIG}")"
  tmp_cfg="$(mktemp)"
  jq \
    --arg port_suffix ":${listen_port}" \
    '.endpoints = [(.endpoints // [])[] | select((.listen | endswith($port_suffix)) | not)]' \
    "${REALM_CONFIG}" > "${tmp_cfg}"
  after_cnt="$(jq '.endpoints | length' "${tmp_cfg}")"

  if [[ "${before_cnt}" == "${after_cnt}" ]]; then
    rm -f "${tmp_cfg}"
    die "未找到监听端口 ${listen_port} 对应的转发规则。"
  fi

  mv "${tmp_cfg}" "${REALM_CONFIG}"
  chmod 600 "${REALM_CONFIG}"
  sync_brutal_ports_from_realm
}

install_brutal_auto_daemon() {
  info "部署 brutalctl 动态客户端自动追踪服务（适配家宽 CGNAT / 手机 5G）..."

  cat > "${DAEMON_BIN}" <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail

SETTINGS_FILE="/etc/sing-box-brutal/settings.env"
if [[ ! -f "${SETTINGS_FILE}" ]]; then
  echo "Missing ${SETTINGS_FILE}" >&2
  exit 1
fi
# shellcheck source=/dev/null
source "${SETTINGS_FILE}"

BRUTAL_PORTS="${BRUTAL_PORTS:-${PORT:-443}}"
RATE_MBPS="${RATE_MBPS:-150}"
TTL="${BRUTAL_TTL:-1800}"
INTERVAL="${BRUTAL_INTERVAL:-1}"
EXTRA_PREFIXES="${EXTRA_PREFIXES:-}"

declare -A LAST_SEEN

log_info() { echo "[sbb-brutal-auto] $*"; }
log_err()  { echo "[sbb-brutal-auto] ERROR: $*" >&2; }

is_skip_ip() {
  local ip="$1"
  case "${ip}" in
    ""|127.*|::1|fe80:*|FE80:*|10.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[0-1].*|fc??:*|fd??:*|FC??:*|FD??:*)
      return 0
      ;;
  esac
  return 1
}

get_peers() {
  local -a ports_arr=()
  read -r -a ports_arr <<< "${BRUTAL_PORTS}"
  local p
  for p in "${ports_arr[@]}"; do
    [[ "${p}" =~ ^[0-9]+$ ]] || continue
    ss -Htn state established "( sport = :${p} )" 2>/dev/null || true
  done \
    | awk 'NF>=4 {print $NF}' \
    | sed -E 's/:[0-9]+$//; s/^\[//; s/\]$//; s/^::ffff://' \
    | sort -u
}

log_info "started: ports=[${BRUTAL_PORTS}] rate=${RATE_MBPS}Mbps ttl=${TTL}s interval=${INTERVAL}s"

# Apply optional static prefixes on startup
if [[ -n "${EXTRA_PREFIXES}" ]]; then
  read -r -a static_arr <<< "${EXTRA_PREFIXES}"
  for static_prefix in "${static_arr[@]}"; do
    [[ -n "${static_prefix}" ]] || continue
    if brutalctl add "${static_prefix}" "${RATE_MBPS}"; then
      log_info "static add ${static_prefix} ${RATE_MBPS}Mbps"
    else
      log_err "static brutalctl add ${static_prefix} ${RATE_MBPS} failed"
    fi
  done
fi

while true; do
  now="$(date +%s)"

  while IFS= read -r ip; do
    is_skip_ip "${ip}" && continue

    if [[ "${ip}" == *:* ]]; then
      prefix="${ip}/128"
    else
      prefix="${ip}/32"
    fi

    if [[ -z "${LAST_SEEN[${prefix}]+x}" ]]; then
      if brutalctl add "${prefix}" "${RATE_MBPS}"; then
        log_info "add ${prefix} ${RATE_MBPS}Mbps"
      else
        log_err "brutalctl add ${prefix} ${RATE_MBPS} failed"
      fi
    fi
    LAST_SEEN["${prefix}"]="${now}"
  done < <(get_peers)

  for prefix in "${!LAST_SEEN[@]}"; do
    if (( now - LAST_SEEN["${prefix}"] > TTL )); then
      if brutalctl del "${prefix}"; then
        log_info "del ${prefix} (idle > ${TTL}s)"
      else
        log_err "brutalctl del ${prefix} failed"
      fi
      unset "LAST_SEEN[${prefix}]"
    fi
  done

  sleep "${INTERVAL}"
done
EOF
  chmod 755 "${DAEMON_BIN}"

  cat > "${DAEMON_SERVICE}" <<EOF
[Unit]
Description=Auto-manage HyNetworks tcp-brutal v2 rules for proxy/relay clients
After=network-online.target sing-box.service realm.service
Wants=network-online.target

[Service]
Type=simple
ExecStart=${DAEMON_BIN}
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
  systemctl enable sbb-brutal-auto.service >/dev/null 2>&1 || true
  ok "已配置守护服务：sbb-brutal-auto.service"
}

open_firewall_if_ufw() {
  local p="$1"
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi "Status: active"; then
    ufw allow "${p}/tcp" >/dev/null 2>&1 || true
    ok "已在 UFW 防火墙放行 ${p}/tcp。"
  fi
}

install_self_command() {
  local src="${BASH_SOURCE[0]:-}"
  if [[ -f "${src}" ]]; then
    if [[ "$(readlink -f "${src}")" != "${INSTALL_BIN}" ]]; then
      cp -f "${src}" "${INSTALL_BIN}"
      chmod 755 "${INSTALL_BIN}"
      ok "已安装快捷管理命令：${CMD_NAME}（随时输入 ${CMD_NAME} 呼出菜单）。"
    fi
  elif [[ -n "${DEFAULT_RAW_URL}" ]]; then
    if curl -fsSL "${DEFAULT_RAW_URL}" -o "${INSTALL_BIN}"; then
      chmod 755 "${INSTALL_BIN}"
      ok "已安装快捷管理命令：${CMD_NAME}。"
    fi
  else
    warn "当前通过管道运行且未指定 SBB_RAW_URL；请手动将 install.sh 复制为 ${INSTALL_BIN}。"
  fi
}

generate_client_artifacts() {
  load_settings

  local target_host="${CLIENT_HOST:-${SERVER_HOST}}"
  local target_port="${CLIENT_PORT:-${PORT}}"

  local host_for_uri="${target_host}"
  if [[ "${host_for_uri}" == *:* && "${host_for_uri}" != \[*\] ]]; then
    host_for_uri="[${host_for_uri}]"
  fi

  local remark_encoded
  remark_encoded="$(printf '%s' "${REMARK}" | jq -sRr @uri)"

  local vless_uri
  vless_uri="vless://${UUID}@${host_for_uri}:${target_port}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${SNI}&fp=${FINGERPRINT}&pbk=${PUBLIC_KEY}&sid=${SHORT_ID}&type=tcp#${remark_encoded}"

  printf '%s\n' "${vless_uri}" > "${STATE_DIR}/shadowrocket.uri"
  chmod 600 "${STATE_DIR}/shadowrocket.uri"

  local remark_yaml server_yaml
  remark_yaml="$(jq -Rn --arg r "${REMARK}" '$r')"
  if [[ "${target_host}" == *:* ]]; then
    server_yaml="\"${target_host}\""
  else
    server_yaml="${target_host}"
  fi

  local clash_line
  clash_line="- {name: ${remark_yaml}, type: vless, server: ${server_yaml}, port: ${target_port}, uuid: ${UUID}, network: tcp, tls: true, udp: true, flow: xtls-rprx-vision, servername: ${SNI}, client-fingerprint: ${FINGERPRINT}, reality-opts: {public-key: ${PUBLIC_KEY}, short-id: \"${SHORT_ID}\"}}"

  cat > "${STATE_DIR}/clash.yaml" <<EOF
proxies:
  ${clash_line}
EOF
  chmod 600 "${STATE_DIR}/clash.yaml"

  printf '%s\n' "${clash_line}" > "${STATE_DIR}/clash-line.yaml"
  chmod 600 "${STATE_DIR}/clash-line.yaml"

  jq -nc \
    --arg tag "${REMARK}" \
    --arg server "${target_host}" \
    --argjson port "${target_port}" \
    --arg uuid "${UUID}" \
    --arg sni "${SNI}" \
    --arg fp "${FINGERPRINT}" \
    --arg pbk "${PUBLIC_KEY}" \
    --arg sid "${SHORT_ID}" \
    '{
      type: "vless",
      tag: $tag,
      server: $server,
      server_port: $port,
      uuid: $uuid,
      flow: "xtls-rprx-vision",
      tls: {
        enabled: true,
        server_name: $sni,
        utls: {
          enabled: true,
          fingerprint: $fp
        },
        reality: {
          enabled: true,
          public_key: $pbk,
          short_id: $sid
        }
      }
    }' > "${STATE_DIR}/sing-box-outbound.json"
  chmod 600 "${STATE_DIR}/sing-box-outbound.json"
}

show_client_info() {
  load_settings
  if [[ "${MODE}" == "relay" ]]; then
    warn "当前节点运行在【线路机中转模式（relay）】，客户端配置请在【落地机】运行 sbb info 获取。"
    do_relay_list
    return 0
  fi

  generate_client_artifacts
  load_settings

  local vless_uri clash_line sb_outbound
  vless_uri="$(cat "${STATE_DIR}/shadowrocket.uri")"
  clash_line="$(cat "${STATE_DIR}/clash-line.yaml")"
  sb_outbound="$(cat "${STATE_DIR}/sing-box-outbound.json")"

  printf '\n%s================ 节点配置信息 ================%s\n' "${BOLD}${GREEN}" "${NC}"
  if [[ "${MODE}" == "landing" ]]; then
    printf '运行模式 : 落地机（sing-box REALITY，无 tcp-brutal）\n'
    printf '本机监听 : %s:%s\n' "${LISTEN_ADDR}" "${PORT}"
    printf '客户端连 : %s:%s（线路机入口） | 伪装 SNI: %s\n' "${CLIENT_HOST}" "${CLIENT_PORT}" "${SNI}"
  else
    printf '运行模式 : 单机一体（VLESS + Vision + REALITY + TCP Brutal v2）\n'
    printf '服务器   : %s:%s | 伪装 SNI: %s | Brutal: %s Mbps\n' "${CLIENT_HOST}" "${CLIENT_PORT}" "${SNI}" "${RATE_MBPS}"
  fi

  printf '\n%s[1] Clash / Mihomo（Clash Verge Rev / FlClash / Stash）单行节点（直接粘贴到 proxies: 下）：%s\n' "${BOLD}${CYAN}" "${NC}"
  printf '%s\n' "${clash_line}"

  printf '\n%s[2] 通用分享链接（小火箭 Shadowrocket / v2rayN / Karing / Hiddify / Loon）：%s\n' "${BOLD}${CYAN}" "${NC}"
  printf '%s\n' "${vless_uri}"

  if command -v qrencode >/dev/null 2>&1; then
    printf '\n%s[3] 小火箭 / 手机客户端扫码导入二维码：%s\n' "${BOLD}${CYAN}" "${NC}"
    qrencode -t ANSIUTF8 -m 1 "${vless_uri}"
  fi

  printf '\n%s[4] sing-box 客户端（SFI / SFA / SFM）Outbound JSON：%s\n' "${BOLD}${CYAN}" "${NC}"
  printf '%s\n' "${sb_outbound}"

  if [[ "${MODE}" == "landing" ]]; then
    local lan_hint="${LISTEN_ADDR}"
    if [[ "${lan_hint}" == "::" || "${lan_hint}" == "0.0.0.0" ]]; then
      lan_hint="$(detect_private_ip || printf '%s' "${SERVER_HOST}")"
    fi
    local remote_ep
    remote_ep="$(format_host_port "${lan_hint}" "${PORT}")"
    printf '\n%s[5] 线路机一键配置命令（复制到线路机以 root 执行，自动装 realm + tcp-brutal v2）：%s\n' "${BOLD}${YELLOW}" "${NC}"
    printf 'bash <(curl -fsSL %s) --relay --port %s --remote %s --rate 150 --yes\n' \
      "${DEFAULT_RAW_URL}" "${CLIENT_PORT}" "${remote_ep}"
  fi

  printf '\n配置已同步保存至 %s/（clash-line.yaml / clash.yaml / shadowrocket.uri / sing-box-outbound.json）\n' "${STATE_DIR}"
  printf '提示：小火箭保持 Mux 关闭，Clash 不要开启 smux（加速由服务端 tcp-brutal v2 透明完成）。\n'
  printf '%s==============================================%s\n\n' "${BOLD}${GREEN}" "${NC}"
}

# ---------------------------------------------------------------------------
# Install actions (standalone / landing / relay)
# ---------------------------------------------------------------------------
do_install_singbox_mode() {
  local target_mode="$1"
  shift

  local arg_port="" arg_sni="" arg_rate="" arg_host="" arg_listen="" arg_client_host="" arg_client_port="" arg_remark="" non_interactive="false"

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --port)        [[ $# -ge 2 ]] || die "--port 需要指定端口号"; arg_port="$2"; shift 2 ;;
      --sni)         [[ $# -ge 2 ]] || die "--sni 需要指定伪装域名"; arg_sni="$2"; shift 2 ;;
      --rate)        [[ $# -ge 2 ]] || die "--rate 需要指定速率"; arg_rate="$2"; shift 2 ;;
      --host)        [[ $# -ge 2 ]] || die "--host 需要指定服务器地址"; arg_host="$2"; shift 2 ;;
      --listen)      [[ $# -ge 2 ]] || die "--listen 需要指定监听地址"; arg_listen="$2"; shift 2 ;;
      --client-host) [[ $# -ge 2 ]] || die "--client-host 需要指定线路机公网地址"; arg_client_host="$2"; shift 2 ;;
      --client-port) [[ $# -ge 2 ]] || die "--client-port 需要指定线路机转发端口"; arg_client_port="$2"; shift 2 ;;
      --remark)      [[ $# -ge 2 ]] || die "--remark 需要指定节点名称"; arg_remark="$2"; shift 2 ;;
      -y|--yes)      non_interactive="true"; shift ;;
      *) die "未知安装参数：$1" ;;
    esac
  done

  require_root
  local need_brutal="true"
  [[ "${target_mode}" == "landing" ]] && need_brutal="false"

  check_os_and_kernel "${need_brutal}"
  install_base_deps "true"
  configure_sysctl_fq_bbr
  if [[ "${need_brutal}" == "true" ]]; then
    install_tcp_brutal
  fi
  install_sing_box

  local detected_ip="" detected_lan=""
  detected_ip="$(detect_public_ip || true)"
  detected_lan="$(detect_private_ip || true)"

  MODE="${target_mode}"

  if [[ "${target_mode}" == "landing" ]]; then
    local default_listen="${arg_listen:-${detected_lan:-::}}"
    if [[ "${non_interactive}" == "true" ]]; then
      LISTEN_ADDR="${default_listen}"
      PORT="${arg_port:-443}"
      SERVER_HOST="${arg_host:-${detected_ip:-${detected_lan}}}"
      CLIENT_HOST="${arg_client_host:-${arg_host:-${detected_ip}}}"
      CLIENT_PORT="${arg_client_port:-${PORT}}"
      SNI="${arg_sni:-www.microsoft.com}"
      REMARK="${arg_remark:-VPS-REALITY-Relay}"
    else
      printf '\n%s--- 落地机参数配置（回车使用默认值）---%s\n' "${BOLD}" "${NC}"
      if [[ -n "${detected_lan}" ]]; then
        info "检测到本机内网 IP：${detected_lan}（同机房中转建议只监听内网 IP，不对外暴露）"
      fi
      read -r -p "本机 sing-box 监听地址（填内网 IP 或 ::）[${default_listen}]: " input_listen
      LISTEN_ADDR="${input_listen:-${default_listen}}"

      read -r -p "本机 sing-box 监听端口 [${arg_port:-443}]: " input_port
      PORT="${input_port:-${arg_port:-443}}"

      read -r -p "线路机公网 IP 或域名（用于直接生成客户端配置）[${arg_client_host:-${detected_ip:-必填}}]: " input_chost
      CLIENT_HOST="${input_chost:-${arg_client_host:-${detected_ip}}}"

      read -r -p "线路机 realm 对外端口（客户端连接的端口）[${arg_client_port:-${PORT}}]: " input_cport
      CLIENT_PORT="${input_cport:-${arg_client_port:-${PORT}}}"

      read -r -p "REALITY 伪装域名 SNI [${arg_sni:-www.microsoft.com}]: " input_sni
      SNI="${input_sni:-${arg_sni:-www.microsoft.com}}"

      read -r -p "节点备注名称（支持中文/Emoji，如 🇯🇵 日本 专线）[${arg_remark:-VPS-REALITY-Relay}]: " input_remark
      REMARK="${input_remark:-${arg_remark:-VPS-REALITY-Relay}}"

      SERVER_HOST="${detected_ip:-${LISTEN_ADDR}}"
    fi
    RATE_MBPS="0"
    BRUTAL_PORTS=""
  else
    LISTEN_ADDR="${arg_listen:-::}"
    if [[ "${non_interactive}" == "true" ]]; then
      SERVER_HOST="${arg_host:-${detected_ip}}"
      CLIENT_HOST="${arg_client_host:-${SERVER_HOST}}"
      PORT="${arg_port:-443}"
      CLIENT_PORT="${arg_client_port:-${PORT}}"
      SNI="${arg_sni:-www.microsoft.com}"
      RATE_MBPS="${arg_rate:-150}"
      REMARK="${arg_remark:-VPS-REALITY-Brutal}"
    else
      printf '\n%s--- 单机模式参数配置（回车使用默认值）---%s\n' "${BOLD}" "${NC}"
      read -r -p "VPS 公网 IP 或域名 [${detected_ip:-必填}]: " input_host
      SERVER_HOST="${input_host:-${arg_host:-${detected_ip}}}"
      CLIENT_HOST="${arg_client_host:-${SERVER_HOST}}"

      read -r -p "监听端口 [${arg_port:-443}]: " input_port
      PORT="${input_port:-${arg_port:-443}}"
      CLIENT_PORT="${arg_client_port:-${PORT}}"

      read -r -p "REALITY 伪装域名 SNI [${arg_sni:-www.microsoft.com}]: " input_sni
      SNI="${input_sni:-${arg_sni:-www.microsoft.com}}"

      read -r -p "TCP Brutal 下行目标速率 Mbps（建议晚高峰极限的 80%~100%）[${arg_rate:-150}]: " input_rate
      RATE_MBPS="${input_rate:-${arg_rate:-150}}"

      read -r -p "节点备注名称（支持中文/Emoji，如 🇯🇵 日本 专线）[${arg_remark:-VPS-REALITY-Brutal}]: " input_remark
      REMARK="${input_remark:-${arg_remark:-VPS-REALITY-Brutal}}"
    fi
    validate_rate "${RATE_MBPS}" || die "速率无效：${RATE_MBPS}（需在 1-10000 Mbps 之间）。"
    BRUTAL_PORTS="${PORT}"
  fi

  [[ -n "${CLIENT_HOST}" ]] || die "未能自动获取服务器公网地址，请手动指定。"
  validate_port "${PORT}"        || die "本地监听端口无效：${PORT}（需在 1-65535 之间）。"
  validate_port "${CLIENT_PORT}" || die "客户端连接端口无效：${CLIENT_PORT}（需在 1-65535 之间）。"
  validate_sni "${SNI}"          || die "伪装域名格式无效：${SNI}。"

  if ! check_port_free "${PORT}" "sing-box"; then
    if [[ "${non_interactive}" == "true" ]]; then
      die "端口 ${PORT} 已被占用，请更换端口重试。"
    fi
    read -r -p "端口 ${PORT} 似乎已被占用，是否仍继续？[y/N]: " yn
    [[ "${yn,,}" == "y" ]] || exit 1
  fi

  test_sni_tls13 "${SNI}"

  FINGERPRINT="chrome"
  BRUTAL_TTL="1800"
  BRUTAL_INTERVAL="1"
  EXTRA_PREFIXES=""

  info "正在生成 UUID、REALITY X25519 密钥对与 Short ID..."
  UUID="$(sing-box generate uuid)"
  local keypair
  keypair="$(sing-box generate reality-keypair)"
  PRIVATE_KEY="$(awk '/^PrivateKey:/ {print $2}' <<< "${keypair}")"
  PUBLIC_KEY="$(awk '/^PublicKey:/ {print $2}' <<< "${keypair}")"
  SHORT_ID="$(sing-box generate rand --hex 8)"

  if [[ -z "${UUID}" || -z "${PRIVATE_KEY}" || -z "${PUBLIC_KEY}" || -z "${SHORT_ID}" ]]; then
    die "密钥生成失败，请检查 sing-box 版本与输出。"
  fi

  save_settings
  write_sing_box_config
  systemctl enable sing-box.service >/dev/null 2>&1 || true
  systemctl restart sing-box.service

  if [[ "${need_brutal}" == "true" ]]; then
    install_brutal_auto_daemon
    systemctl restart sbb-brutal-auto.service
    ok "服务已启动：sing-box.service & sbb-brutal-auto.service"
  else
    # Ensure brutal daemon is stopped if switching from standalone to landing
    systemctl disable --now sbb-brutal-auto.service >/dev/null 2>&1 || true
    ok "服务已启动：sing-box.service（落地机模式，未启用 tcp-brutal）"
  fi

  open_firewall_if_ufw "${PORT}"
  install_self_command
  show_client_info

  if [[ "${MODE}" == "landing" ]]; then
    warn "请确认落地机与线路机之间的内网防火墙放行了 TCP 端口 ${PORT}。"
  else
    warn "请确认云厂商控制台安全组已放行 TCP 端口 ${PORT}。"
  fi
}

do_install_relay() {
  local arg_port="" arg_remote="" arg_rate="" non_interactive="false"

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --port)   [[ $# -ge 2 ]] || die "--port 需要指定本地监听端口"; arg_port="$2"; shift 2 ;;
      --remote) [[ $# -ge 2 ]] || die "--remote 需要指定落地机地址:端口"; arg_remote="$2"; shift 2 ;;
      --rate)   [[ $# -ge 2 ]] || die "--rate 需要指定速率"; arg_rate="$2"; shift 2 ;;
      -y|--yes) non_interactive="true"; shift ;;
      *) die "未知线路机安装参数：$1" ;;
    esac
  done

  require_root
  check_os_and_kernel "true"
  install_base_deps "false"
  configure_sysctl_fq_bbr
  install_tcp_brutal
  install_realm

  local listen_port remote_addr
  if [[ "${non_interactive}" == "true" ]]; then
    listen_port="${arg_port:-443}"
    remote_addr="${arg_remote}"
    RATE_MBPS="${arg_rate:-150}"
  else
    printf '\n%s--- 线路机中转模式配置（realm + tcp-brutal v2）---%s\n' "${BOLD}" "${NC}"
    read -r -p "本机 realm 对外监听端口（客户端连接此端口）[${arg_port:-443}]: " input_port
    listen_port="${input_port:-${arg_port:-443}}"

    read -r -p "落地机地址:端口（同机房填内网 IP:端口，如 10.0.0.2:443）[${arg_remote:-必填}]: " input_remote
    remote_addr="${input_remote:-${arg_remote}}"

    read -r -p "TCP Brutal 下行目标速率 Mbps（建议先从 100~150 起步测试）[${arg_rate:-150}]: " input_rate
    RATE_MBPS="${input_rate:-${arg_rate:-150}}"
  fi

  [[ -n "${remote_addr}" ]] || die "请指定落地机地址:端口（例如：--remote 10.0.0.2:443）。"
  validate_port "${listen_port}" || die "监听端口无效：${listen_port}。"
  validate_remote "${remote_addr}" || die "落地机地址格式无效：${remote_addr}（示例：10.0.0.2:443）。"
  validate_rate "${RATE_MBPS}" || die "速率无效：${RATE_MBPS}（需在 1-10000 Mbps 之间）。"

  if ! check_port_free "${listen_port}" "realm"; then
    if [[ "${non_interactive}" == "true" ]]; then
      die "端口 ${listen_port} 已被其他进程占用。"
    fi
    read -r -p "端口 ${listen_port} 似乎已被占用，是否仍继续？[y/N]: " yn
    [[ "${yn,,}" == "y" ]] || exit 1
  fi

  MODE="relay"
  SERVER_HOST="$(detect_public_ip || true)"
  PORT="${listen_port}"
  BRUTAL_TTL="1800"
  BRUTAL_INTERVAL="1"
  EXTRA_PREFIXES=""

  save_settings
  realm_upsert_endpoint "${listen_port}" "${remote_addr}"
  install_brutal_auto_daemon

  systemctl enable realm.service >/dev/null 2>&1 || true
  systemctl restart realm.service
  systemctl restart sbb-brutal-auto.service
  install_self_command

  ok "线路机中转服务已启动：realm.service & sbb-brutal-auto.service"
  do_relay_list
  printf '\n%s常用维护命令：%s\n' "${BOLD}${CYAN}" "${NC}"
  printf '  %s relay add <本地端口> <落地IP:端口>   # 新增转发规则\n' "${CMD_NAME}"
  printf '  %s relay del <本地端口>                # 删除转发规则\n' "${CMD_NAME}"
  printf '  %s rate <Mbps>                         # 动态调整 Brutal 速率\n' "${CMD_NAME}"
  printf '  %s status                              # 查看 realm 与 brutal 生效状态\n\n' "${CMD_NAME}"
  warn "请确认线路机云安全组已放行 TCP 端口 ${listen_port}。"
}

do_install_wizard() {
  require_root
  printf '\n%s================ 选择部署模式 ================%s\n' "${BOLD}${CYAN}" "${NC}"
  cat <<'EOF'
  1) 单机一体模式（默认）：单台 VPS 直连（sing-box REALITY + tcp-brutal v2）
  2) 落地机模式（双机内网）：仅装 sing-box REALITY，不装 tcp-brutal，支持直出线路机客户端配置
  3) 线路机模式（双机中转）：装 realm 端口转发 + tcp-brutal v2，自动加速所有转发端口
EOF
  printf '\n'
  read -r -p "请选择模式 [1-3]（默认 1）: " mode_choice
  case "${mode_choice:-1}" in
    1) do_install_singbox_mode "standalone" ;;
    2) do_install_singbox_mode "landing" ;;
    3) do_install_relay ;;
    *) die "无效选择：${mode_choice}" ;;
  esac
}

# ---------------------------------------------------------------------------
# Management actions
# ---------------------------------------------------------------------------
do_relay_list() {
  ensure_realm_config
  printf '\n%s[realm 转发规则列表]%s (%s)\n' "${BOLD}${CYAN}" "${NC}" "${REALM_CONFIG}"
  local count
  count="$(jq '.endpoints | length' "${REALM_CONFIG}")"
  if [[ "${count}" -eq 0 ]]; then
    echo "（当前无转发规则）"
    return 0
  fi
  printf '%-24s  -->  %s\n' "本地监听" "转发目标（落地机）"
  printf '%-24s  ---  %s\n' "------------------------" "------------------------"
  jq -r '.endpoints[] | "\(.listen)\t\(.remote)"' "${REALM_CONFIG}" \
    | while IFS=$'\t' read -r l r; do
        printf '%-24s  -->  %s\n' "${l}" "${r}"
      done
}

do_relay_add() {
  require_root
  load_settings
  [[ "${MODE}" == "relay" ]] || die "当前节点为 ${MODE} 模式，仅 relay（线路机）模式支持 realm 规则管理。"
  local listen_port="$1"
  local remote_addr="$2"

  check_port_free "${listen_port}" "realm" || die "端口 ${listen_port} 已被其他进程占用。"
  realm_upsert_endpoint "${listen_port}" "${remote_addr}"
  systemctl restart realm.service
  systemctl restart sbb-brutal-auto.service
  ok "已添加转发规则：:${listen_port} --> ${remote_addr}（已纳入 TCP Brutal 自动追踪）。"
  do_relay_list
}

do_relay_del() {
  require_root
  load_settings
  [[ "${MODE}" == "relay" ]] || die "当前节点为 ${MODE} 模式，仅 relay（线路机）模式支持 realm 规则管理。"
  local listen_port="$1"

  realm_delete_endpoint "${listen_port}"
  systemctl restart realm.service
  systemctl restart sbb-brutal-auto.service
  ok "已删除本地端口 ${listen_port} 的转发规则。"
  do_relay_list
}

do_status() {
  require_root
  load_settings

  printf '\n%s================ 服务与加速状态 ================%s\n' "${BOLD}${CYAN}" "${NC}"
  printf '运行模式             : %s\n' "${MODE}"

  if [[ "${MODE}" == "relay" ]]; then
    printf 'realm 服务           : %s (%s)\n' \
      "$(systemctl is-active realm.service 2>/dev/null || true)" \
      "$(${REALM_BIN} -v 2>&1 | head -n 1 || echo 'unknown')"
    printf 'brutal-auto 守护     : %s\n' "$(systemctl is-active sbb-brutal-auto.service 2>/dev/null || true)"
    printf '监听端口 / Brutal    : [%s] | %s Mbps\n' "${BRUTAL_PORTS}" "${RATE_MBPS}"
  elif [[ "${MODE}" == "landing" ]]; then
    printf 'sing-box 服务        : %s (%s)\n' \
      "$(systemctl is-active sing-box.service 2>/dev/null || true)" \
      "$(sing-box version 2>/dev/null | head -n 1 || echo 'unknown')"
    printf '本机监听 / 线路入口  : %s:%s  <--  %s:%s\n' "${LISTEN_ADDR}" "${PORT}" "${CLIENT_HOST}" "${CLIENT_PORT}"
    printf '伪装 SNI             : %s\n' "${SNI}"
  else
    printf 'sing-box 服务        : %s (%s)\n' \
      "$(systemctl is-active sing-box.service 2>/dev/null || true)" \
      "$(sing-box version 2>/dev/null | head -n 1 || echo 'unknown')"
    printf 'brutal-auto 守护     : %s\n' "$(systemctl is-active sbb-brutal-auto.service 2>/dev/null || true)"
    printf '当前配置             : 端口 %s | SNI %s | Brutal %s Mbps\n' "${PORT}" "${SNI}" "${RATE_MBPS}"
  fi

  printf '默认队列 / 拥塞控制  : %s / %s\n' \
    "$(sysctl -n net.core.default_qdisc 2>/dev/null || echo 'unknown')" \
    "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo 'unknown')"

  if [[ "${MODE}" == "relay" ]]; then
    do_relay_list
  fi

  if [[ "${MODE}" != "landing" ]]; then
    printf 'brutal 内核可用      : %s\n' \
      "$(grep -qw brutal /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null && echo 'YES' || echo 'NO')"

    printf '\n%s[brutalctl list] 当前动态加速规则与活跃连接：%s\n' "${BOLD}" "${NC}"
    brutalctl list 2>/dev/null || warn "brutalctl list 执行失败。"

    local -a ports_arr=()
    read -r -a ports_arr <<< "${BRUTAL_PORTS}"
    printf '\n%s[ss -ti] 监听端口 [%s] 实时拥塞控制校验：%s\n' "${BOLD}" "${BRUTAL_PORTS}" "${NC}"
    local ss_out="" p
    for p in "${ports_arr[@]}"; do
      [[ "${p}" =~ ^[0-9]+$ ]] || continue
      ss_out+="$(ss -ti "sport = :${p}" 2>/dev/null || true)"$'\n'
    done
    ss_out="$(printf '%s' "${ss_out}" | sed '/^[[:space:]]*$/d')"
    if [[ -n "${ss_out}" ]]; then
      printf '%s\n' "${ss_out}"
    else
      echo "（当前无活跃连接，连上客户端测速后再运行此命令即可看到 brutal 字样）"
    fi
  fi
  printf '%s================================================%s\n\n' "${BOLD}${CYAN}" "${NC}"
}

apply_rate_now() {
  local new_rate="$1"
  load_settings
  [[ "${MODE}" != "landing" ]] || die "当前为落地机（landing）模式，未启用 tcp-brutal；请在线路机上调整速率。"
  validate_rate "${new_rate}" || die "速率无效：${new_rate}（需为 1-10000 之间的整数 Mbps）。"

  RATE_MBPS="${new_rate}"
  save_settings

  local -a ports_arr=()
  read -r -a ports_arr <<< "${BRUTAL_PORTS}"
  local ip prefix p
  while IFS= read -r ip; do
    case "${ip}" in
      ""|127.*|::1|fe80:*|FE80:*|10.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[0-1].*|fc??:*|fd??:*|FC??:*|FD??:*)
        continue
        ;;
    esac
    if [[ "${ip}" == *:* ]]; then
      prefix="${ip}/128"
    else
      prefix="${ip}/32"
    fi
    brutalctl add "${prefix}" "${RATE_MBPS}" >/dev/null 2>&1 || true
  done < <(
    for p in "${ports_arr[@]}"; do
      [[ "${p}" =~ ^[0-9]+$ ]] || continue
      ss -Htn state established "( sport = :${p} )" 2>/dev/null || true
    done \
      | awk 'NF>=4 {print $NF}' \
      | sed -E 's/:[0-9]+$//; s/^\[//; s/\]$//; s/^::ffff://' \
      | sort -u
  )

  systemctl restart sbb-brutal-auto.service
  ok "TCP Brutal 下行目标速率已更新为 ${RATE_MBPS} Mbps（已对在线与新建连接生效）。"
}

do_change_port() {
  local new_port="$1"
  load_settings
  [[ "${MODE}" != "relay" ]] || die "线路机模式请使用 ${CMD_NAME} relay add / del 管理转发端口。"
  validate_port "${new_port}" || die "端口无效：${new_port}。"
  check_port_free "${new_port}" "sing-box" || die "端口 ${new_port} 已被其他进程占用。"

  PORT="${new_port}"
  if [[ "${MODE}" == "standalone" ]]; then
    CLIENT_PORT="${new_port}"
    BRUTAL_PORTS="${new_port}"
  fi
  save_settings
  write_sing_box_config
  open_firewall_if_ufw "${PORT}"
  systemctl restart sing-box.service
  if [[ "${MODE}" == "standalone" ]]; then
    systemctl restart sbb-brutal-auto.service
  fi
  ok "本机监听端口已更改为 ${PORT}。"
  show_client_info
}

do_change_sni() {
  local new_sni="$1"
  load_settings
  [[ "${MODE}" != "relay" ]] || die "线路机模式不涉及 SNI 配置，请在落地机修改。"
  validate_sni "${new_sni}" || die "伪装域名格式无效：${new_sni}。"
  test_sni_tls13 "${new_sni}"

  SNI="${new_sni}"
  save_settings
  write_sing_box_config
  systemctl restart sing-box.service
  ok "伪装域名已更改为 ${SNI}，请同步更新客户端节点。"
  show_client_info
}

do_change_remark() {
  local new_remark="$1"
  load_settings
  [[ "${MODE}" != "relay" ]] || die "线路机模式不生成节点配置，请在落地机修改备注。"
  [[ -n "${new_remark}" ]] || die "节点名称不能为空。"

  REMARK="${new_remark}"
  save_settings
  ok "节点名称已更改为 ${REMARK}。"
  show_client_info
}

do_change_client_endpoint() {
  local new_host="$1"
  local new_port="$2"
  load_settings
  [[ "${MODE}" != "relay" ]] || die "此命令仅适用于落地机或单机模式。"
  [[ -n "${new_host}" ]] || die "线路机公网地址不能为空。"
  validate_port "${new_port}" || die "线路机端口无效：${new_port}。"

  CLIENT_HOST="${new_host}"
  CLIENT_PORT="${new_port}"
  save_settings
  ok "客户端入口已更新为 ${CLIENT_HOST}:${CLIENT_PORT}。"
  show_client_info
}

do_update() {
  require_root
  local cur_mode="standalone"
  if [[ -f "${SETTINGS_FILE}" ]]; then
    load_settings
    cur_mode="${MODE}"
  fi

  if [[ "${cur_mode}" != "relay" ]]; then
    info "更新 sing-box（APT 官方源）..."
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y --only-upgrade -qq sing-box >/dev/null || apt-get install -y -qq sing-box >/dev/null
    ok "sing-box 当前版本：$(sing-box version | head -n 1)"
  fi

  if [[ "${cur_mode}" == "relay" ]]; then
    install_realm
  fi

  if [[ "${cur_mode}" != "landing" ]]; then
    info "更新 HyNetworks/tcp-brutal v2..."
    bash <(curl -fsSL "${TCP_BRUTAL_INSTALL_URL}")
    modprobe brutal >/dev/null 2>&1 || true
  fi

  if [[ -n "${DEFAULT_RAW_URL}" ]]; then
    info "更新 ${CMD_NAME} 脚本自身..."
    local tmp_self
    tmp_self="$(mktemp)"
    if curl -fsSL --max-time 15 "${DEFAULT_RAW_URL}" -o "${tmp_self}" && bash -n "${tmp_self}"; then
      mv "${tmp_self}" "${INSTALL_BIN}"
      chmod 755 "${INSTALL_BIN}"
      ok "${CMD_NAME} 脚本已更新至最新版本。"
      if [[ -f "${SETTINGS_FILE}" && "${cur_mode}" != "landing" ]]; then
        "${INSTALL_BIN}" _sync-daemon
      fi
    else
      rm -f "${tmp_self}"
      warn "脚本自身更新失败（网络波动或校验未通过），保留当前版本。"
    fi
  fi

  if [[ -f "${SETTINGS_FILE}" ]]; then
    [[ "${cur_mode}" != "relay" ]]   && systemctl restart sing-box.service
    [[ "${cur_mode}" == "relay" ]]   && systemctl restart realm.service
    [[ "${cur_mode}" != "landing" ]] && systemctl restart sbb-brutal-auto.service
  fi
  ok "组件更新并重启完成。"
}

do_logs() {
  require_root
  load_settings
  if [[ "${MODE}" != "relay" ]]; then
    printf '%s--- sing-box 最近 30 条日志 ---%s\n' "${BOLD}${CYAN}" "${NC}"
    journalctl -u sing-box.service -n 30 --no-pager || true
  fi
  if [[ "${MODE}" == "relay" ]]; then
    printf '%s--- realm 最近 30 条日志 ---%s\n' "${BOLD}${CYAN}" "${NC}"
    journalctl -u realm.service -n 30 --no-pager || true
  fi
  if [[ "${MODE}" != "landing" ]]; then
    printf '\n%s--- sbb-brutal-auto 最近 20 条日志 ---%s\n' "${BOLD}${CYAN}" "${NC}"
    journalctl -u sbb-brutal-auto.service -n 20 --no-pager || true
  fi
}

do_uninstall() {
  require_root
  local force="${1:-false}"

  if [[ "${force}" != "true" ]]; then
    read -r -p "确认卸载 sbb、清理 brutalctl 规则并移除相关配置？[y/N]: " yn
    [[ "${yn,,}" == "y" ]] || { echo "已取消。"; return 0; }
  fi

  systemctl disable --now sbb-brutal-auto.service >/dev/null 2>&1 || true
  rm -f "${DAEMON_SERVICE}" "${DAEMON_BIN}"

  systemctl disable --now realm.service >/dev/null 2>&1 || true
  rm -f "${REALM_SERVICE}" "${REALM_BIN}"
  rm -rf "${REALM_DIR}"

  if command -v brutalctl >/dev/null 2>&1; then
    brutalctl flush >/dev/null 2>&1 || true
  fi

  systemctl disable --now sing-box.service >/dev/null 2>&1 || true
  rm -rf "${STATE_DIR}"
  rm -f "${SYSCTL_FILE}" "${INSTALL_BIN}"

  systemctl daemon-reload

  local purge_sb="n"
  if [[ "${force}" != "true" ]] && dpkg -s sing-box >/dev/null 2>&1; then
    read -r -p "是否同时卸载 sing-box 软件包与 /etc/sing-box/config.json？[y/N]: " purge_sb
  fi
  if [[ "${purge_sb,,}" == "y" ]]; then
    rm -f "${SINGBOX_CONFIG}"
    apt-get remove --purge -y -qq sing-box >/dev/null 2>&1 || true
  fi

  ok "卸载与路由规则清理完成。"
}

# ---------------------------------------------------------------------------
# Interactive menu & CLI dispatcher
# ---------------------------------------------------------------------------
show_menu() {
  require_root
  while true; do
    load_settings
    printf '\n%s================================================%s\n' "${BOLD}${CYAN}" "${NC}"
    printf '%s  sing-box REALITY + realm + TCP Brutal v2  v%s%s\n' "${BOLD}" "${SCRIPT_VERSION}" "${NC}"
    printf '%s================================================%s\n' "${BOLD}${CYAN}" "${NC}"

    if [[ "${MODE}" == "relay" ]]; then
      printf '当前模式：线路机中转（realm + tcp-brutal v2）| 监听 [%s] | %s Mbps\n\n' "${BRUTAL_PORTS}" "${RATE_MBPS}"
      cat <<'EOF'
  1) 查看 realm 转发规则
  2) 添加 realm 转发规则
  3) 删除 realm 转发规则
  4) 查看运行状态与 brutalctl 加速验证
  5) 动态调整 Brutal 下行速率（即时生效）
  6) 更新 realm、tcp-brutal 与 sbb 脚本
  7) 查看服务日志
  8) 重新部署 / 切换模式
  9) 完整卸载
  0) 退出
EOF
      printf '\n'
      read -r -p "请输入选项 [0-9]: " choice
      case "${choice}" in
        1) do_relay_list ;;
        2)
          read -r -p "本机 realm 监听端口: " rp
          read -r -p "落地机地址:端口（如 10.0.0.2:443）: " rr
          do_relay_add "${rp}" "${rr}"
          ;;
        3)
          do_relay_list
          read -r -p "请输入要删除的本地监听端口: " dp
          do_relay_del "${dp}"
          ;;
        4) do_status ;;
        5)
          read -r -p "请输入新的 Brutal 下行速率（Mbps，如 150）: " r
          apply_rate_now "${r}"
          ;;
        6) do_update ;;
        7) do_logs ;;
        8) do_install_wizard ;;
        9) do_uninstall; exit 0 ;;
        0) exit 0 ;;
        *) warn "无效选项：${choice}" ;;
      esac
    elif [[ "${MODE}" == "landing" ]]; then
      printf '当前模式：落地机（sing-box REALITY）| 监听 %s:%s | 入口 %s:%s\n\n' \
        "${LISTEN_ADDR}" "${PORT}" "${CLIENT_HOST}" "${CLIENT_PORT}"
      cat <<'EOF'
  1) 查看客户端配置（Clash 单行 + 小火箭链接/二维码 + sing-box JSON + 线路机一键命令）
  2) 查看运行状态
  3) 修改本机 sing-box 监听端口
  4) 修改线路机公网入口（IP/域名与端口，用于刷新客户端配置）
  5) 修改 REALITY 伪装域名（SNI）
  6) 修改节点备注名称（支持中文/Emoji）
  7) 更新 sing-box 与 sbb 脚本
  8) 查看服务日志
  9) 重新部署 / 切换模式
  10) 完整卸载
  0) 退出
EOF
      printf '\n'
      read -r -p "请输入选项 [0-10]: " choice
      case "${choice}" in
        1) show_client_info ;;
        2) do_status ;;
        3)
          read -r -p "请输入新的本机监听端口（1-65535）: " p
          do_change_port "${p}"
          ;;
        4)
          read -r -p "请输入线路机公网 IP 或域名 [${CLIENT_HOST}]: " ch
          read -r -p "请输入线路机 realm 监听端口 [${CLIENT_PORT}]: " cp
          do_change_client_endpoint "${ch:-${CLIENT_HOST}}" "${cp:-${CLIENT_PORT}}"
          ;;
        5)
          read -r -p "请输入新的伪装域名 SNI（如 gateway.icloud.com）: " s
          do_change_sni "${s}"
          ;;
        6)
          read -r -p "请输入新的节点名称（如 🇯🇵 日本 专线）: " rm_name
          do_change_remark "${rm_name}"
          ;;
        7) do_update ;;
        8) do_logs ;;
        9) do_install_wizard ;;
        10) do_uninstall; exit 0 ;;
        0) exit 0 ;;
        *) warn "无效选项：${choice}" ;;
      esac
    else
      printf '当前模式：单机一体（sing-box + tcp-brutal v2）| 端口 %s | SNI %s | %s Mbps\n\n' \
        "${PORT}" "${SNI}" "${RATE_MBPS}"
      cat <<'EOF'
  1) 查看客户端配置（Clash 单行 + 小火箭链接/二维码 + sing-box JSON）
  2) 查看运行状态与 brutalctl 加速验证
  3) 动态调整 Brutal 下行速率（即时生效）
  4) 修改监听端口
  5) 修改 REALITY 伪装域名（SNI）
  6) 修改节点备注名称（支持中文/Emoji，如 "🇯🇵 日本 专线"）
  7) 更新 sing-box、tcp-brutal 与 sbb 脚本
  8) 查看服务日志
  9) 重新部署 / 切换模式
  10) 完整卸载
  0) 退出
EOF
      printf '\n'
      read -r -p "请输入选项 [0-10]: " choice
      case "${choice}" in
        1) show_client_info ;;
        2) do_status ;;
        3)
          read -r -p "请输入新的 Brutal 下行速率（Mbps，如 150）: " r
          apply_rate_now "${r}"
          ;;
        4)
          read -r -p "请输入新的监听端口（1-65535）: " p
          do_change_port "${p}"
          ;;
        5)
          read -r -p "请输入新的伪装域名 SNI（如 gateway.icloud.com）: " s
          do_change_sni "${s}"
          ;;
        6)
          read -r -p "请输入新的节点名称（如 🇯🇵 日本 专线）: " rm_name
          do_change_remark "${rm_name}"
          ;;
        7) do_update ;;
        8) do_logs ;;
        9) do_install_wizard ;;
        10) do_uninstall; exit 0 ;;
        0) exit 0 ;;
        *) warn "无效选项：${choice}" ;;
      esac
    fi
  done
}

usage() {
  cat <<EOF
用法：
  bash install.sh [命令] [参数]
  ${CMD_NAME} [命令] [参数]

部署命令：
  (无参数)              未安装时进入模式选择向导；已安装时打开交互式管理菜单
  --standalone [选项]   单机一体模式（sing-box REALITY + tcp-brutal v2）
  --install [选项]      同 --standalone（向下兼容）
  --landing [选项]      落地机模式（仅 sing-box REALITY，适合同机房内网落地）
      --listen <IP>         本机监听地址（落地机建议填内网 IP，默认自动探测内网或 ::）
      --port <端口>         本机 sing-box 监听端口（默认 443）
      --client-host <地址>  线路机公网 IP/域名（用于直接生成客户端配置）
      --client-port <端口>  线路机 realm 监听端口（默认同 --port）
      --host <地址>         单机模式 VPS 公网 IP/域名（默认自动探测）
      --sni <域名>          REALITY 伪装域名（默认 www.microsoft.com）
      --rate <Mbps>         单机模式 TCP Brutal 下行目标速率（默认 150）
      --remark <名称>       节点名称（默认 VPS-REALITY-Brutal）
      -y, --yes             非交互模式
  --relay [选项]        线路机中转模式（zhboner/realm + tcp-brutal v2）
      --port <端口>         本机 realm 对外监听端口（默认 443）
      --remote <IP:端口>    落地机目标地址:端口（例如 10.0.0.2:443）
      --rate <Mbps>         TCP Brutal 下行目标速率（默认 150）
      -y, --yes             非交互模式

运维命令：
  info                          查看 Clash 单行节点、小火箭链接/二维码与 sing-box JSON
  status                        查看服务状态、转发规则、brutalctl 与实时拥塞控制校验
  rate <Mbps>                   动态修改 Brutal 下行速率并即时生效（单机 / 线路机）
  port <端口>                   修改 sing-box 监听端口（单机 / 落地机）
  sni <域名>                    修改 REALITY 伪装域名（单机 / 落地机）
  remark <名称>                 修改节点备注名称（支持中文与 Emoji）
  endpoint <线路IP> <线路端口>  修改落地机导出配置所用的线路机入口地址
  relay list                    列出线路机所有 realm 转发规则
  relay add <本地端口> <目标>   新增一条 realm 转发规则并纳入 Brutal 自动追踪
  relay del <本地端口>          删除指定本地端口的 realm 转发规则
  update                        更新组件（sing-box / realm / tcp-brutal）与 sbb 脚本自身
  logs                          查看近期服务日志
  uninstall [--yes]             完整卸载并清理 brutalctl 规则
  -h, --help                    显示此帮助
EOF
}

main() {
  local cmd="${1:-}"
  case "${cmd}" in
    "")
      if [[ -f "${SETTINGS_FILE}" ]]; then
        show_menu
      else
        do_install_wizard
      fi
      ;;
    --install|install|--standalone|standalone)
      shift
      do_install_singbox_mode "standalone" "$@"
      ;;
    --landing|landing)
      shift
      do_install_singbox_mode "landing" "$@"
      ;;
    --relay|relay-install)
      shift
      do_install_relay "$@"
      ;;
    relay)
      shift
      local sub="${1:-list}"
      case "${sub}" in
        list)
          require_root
          do_relay_list
          ;;
        add)
          [[ $# -ge 3 ]] || die "用法：${CMD_NAME} relay add <本地端口> <落地IP:端口>"
          do_relay_add "$2" "$3"
          ;;
        del|rm|remove)
          [[ $# -ge 2 ]] || die "用法：${CMD_NAME} relay del <本地端口>"
          do_relay_del "$2"
          ;;
        *)
          die "未知 relay 子命令：${sub}（支持 list / add / del）"
          ;;
      esac
      ;;
    info)
      require_root
      show_client_info
      ;;
    status)
      do_status
      ;;
    rate)
      require_root
      [[ $# -ge 2 ]] || die "请指定速率，例如：${CMD_NAME} rate 150"
      apply_rate_now "$2"
      ;;
    port)
      require_root
      [[ $# -ge 2 ]] || die "请指定端口，例如：${CMD_NAME} port 8443"
      do_change_port "$2"
      ;;
    sni)
      require_root
      [[ $# -ge 2 ]] || die "请指定域名，例如：${CMD_NAME} sni gateway.icloud.com"
      do_change_sni "$2"
      ;;
    remark)
      require_root
      [[ $# -ge 2 ]] || die "请指定节点名称，例如：${CMD_NAME} remark \"🇯🇵 日本 专线\""
      do_change_remark "$2"
      ;;
    endpoint)
      require_root
      [[ $# -ge 3 ]] || die "用法：${CMD_NAME} endpoint <线路机公网IP> <线路机端口>"
      do_change_client_endpoint "$2" "$3"
      ;;
    update)
      do_update
      ;;
    _sync-daemon)
      require_root
      load_settings
      if [[ "${MODE}" != "landing" ]]; then
        install_brutal_auto_daemon
        systemctl restart sbb-brutal-auto.service
      fi
      ;;
    logs)
      do_logs
      ;;
    uninstall)
      shift || true
      if [[ "${1:-}" == "-y" || "${1:-}" == "--yes" ]]; then
        do_uninstall "true"
      else
        do_uninstall "false"
      fi
      ;;
    -h|--help|help)
      usage
      ;;
    *)
      usage
      die "未知命令：${cmd}"
      ;;
  esac
}

main "$@"
