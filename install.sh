#!/usr/bin/env bash
# sing-box-tcp-brutal: One-click installer & manager for
# sing-box (VLESS + xtls-rprx-vision + REALITY) + HyNetworks/tcp-brutal v2 (brutalctl)
# Target OS: Debian 11+ / Ubuntu 20.04+ (Linux kernel >= 5.10)
# Clients: iOS Shadowrocket, Clash Verge Rev / FlClash / Mihomo, sing-box, v2rayN, etc.

set -Eeuo pipefail

readonly SCRIPT_VERSION="1.1.0"
readonly CMD_NAME="sbb"
readonly INSTALL_BIN="/usr/local/bin/${CMD_NAME}"
readonly DAEMON_BIN="/usr/local/bin/sbb-brutal-auto"
readonly DAEMON_SERVICE="/etc/systemd/system/sbb-brutal-auto.service"
readonly SINGBOX_CONFIG="/etc/sing-box/config.json"
readonly STATE_DIR="/etc/sing-box-brutal"
readonly SETTINGS_FILE="${STATE_DIR}/settings.env"
readonly SYSCTL_FILE="/etc/sysctl.d/99-sbb-tcp.conf"
readonly TCP_BRUTAL_INSTALL_URL="https://tcp.hy2.sh/"
readonly DEFAULT_RAW_URL="${SBB_RAW_URL:-https://raw.githubusercontent.com/ykkaabb/sing-box-tcp-brutal/main/install.sh}"

# State variables populated during install or loaded from settings.env
SERVER_HOST=""
PORT="443"
SNI="www.microsoft.com"
FINGERPRINT="chrome"
UUID=""
PRIVATE_KEY=""
PUBLIC_KEY=""
SHORT_ID=""
REMARK="VPS-REALITY-Brutal"
RATE_MBPS="150"
BRUTAL_TTL="1800"
BRUTAL_INTERVAL="3"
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
  major="${kver%%.*}"
  minor="${kver#*.}"
  minor="${minor%%[^0-9]*}"
  if [[ ! "${major}" =~ ^[0-9]+$ || ! "${minor}" =~ ^[0-9]+$ ]]; then
    die "无法解析内核版本：${kver}"
  fi
  if (( major < 5 || (major == 5 && minor < 10) )); then
    die "Linux 内核版本过低（当前 ${kver}），HyNetworks/tcp-brutal v2 要求内核 >= 5.10。请先升级内核或更换 Debian 12+ / Ubuntu 22.04+。"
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

check_port_free() {
  local p="$1"
  local listeners
  listeners="$(ss -Htlpn "( sport = :${p} )" 2>/dev/null || true)"
  if [[ -n "${listeners}" ]] && ! grep -q '"sing-box"' <<< "${listeners}"; then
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
# Package & kernel module installation
# ---------------------------------------------------------------------------
install_base_deps() {
  info "安装基础依赖..."
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq curl ca-certificates jq openssl iproute2 qrencode gnupg >/dev/null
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

  # Ensure sing-box system user exists if referenced by packaged systemd unit
  if grep -q '^User=sing-box' /lib/systemd/system/sing-box.service /usr/lib/systemd/system/sing-box.service 2>/dev/null; then
    if ! id -u sing-box >/dev/null 2>&1; then
      useradd -r -s /usr/sbin/nologin sing-box || true
    fi
  fi

  ok "sing-box 安装完成：$(sing-box version | head -n 1)"
}

# ---------------------------------------------------------------------------
# State, sing-box config, brutal-auto daemon & client outputs
# ---------------------------------------------------------------------------
load_settings() {
  if [[ ! -f "${SETTINGS_FILE}" ]]; then
    die "未找到配置文件 ${SETTINGS_FILE}，请先执行安装。"
  fi
  # shellcheck source=/dev/null
  source "${SETTINGS_FILE}"
}

save_settings() {
  mkdir -p "${STATE_DIR}"
  chmod 700 "${STATE_DIR}"
  cat > "${SETTINGS_FILE}" <<EOF
# Managed by sing-box-tcp-brutal (sbb)
SERVER_HOST=$(printf '%q' "${SERVER_HOST}")
PORT=$(printf '%q' "${PORT}")
SNI=$(printf '%q' "${SNI}")
FINGERPRINT=$(printf '%q' "${FINGERPRINT}")
UUID=$(printf '%q' "${UUID}")
PRIVATE_KEY=$(printf '%q' "${PRIVATE_KEY}")
PUBLIC_KEY=$(printf '%q' "${PUBLIC_KEY}")
SHORT_ID=$(printf '%q' "${SHORT_ID}")
REMARK=$(printf '%q' "${REMARK}")
RATE_MBPS=$(printf '%q' "${RATE_MBPS}")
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
          listen: "::",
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

PORT="${PORT:-443}"
RATE_MBPS="${RATE_MBPS:-150}"
TTL="${BRUTAL_TTL:-1800}"
INTERVAL="${BRUTAL_INTERVAL:-3}"
EXTRA_PREFIXES="${EXTRA_PREFIXES:-}"

declare -A LAST_SEEN

get_peers() {
  ss -Htn state established "( sport = :${PORT} )" 2>/dev/null \
    | awk '{print $5}' \
    | sed -E 's/:[0-9]+$//; s/^\[//; s/\]$//; s/^::ffff://' \
    | sort -u
}

# Apply optional static prefixes on startup
if [[ -n "${EXTRA_PREFIXES}" ]]; then
  read -r -a static_arr <<< "${EXTRA_PREFIXES}"
  for static_prefix in "${static_arr[@]}"; do
    [[ -n "${static_prefix}" ]] || continue
    brutalctl add "${static_prefix}" "${RATE_MBPS}" >/dev/null 2>&1 || true
  done
fi

while true; do
  now="$(date +%s)"

  while IFS= read -r ip; do
    [[ -z "${ip}" ]] && continue
    # Skip loopback and IPv6 link-local addresses
    [[ "${ip}" == 127.* || "${ip}" == "::1" || "${ip}" == fe80:* || "${ip}" == FE80:* ]] && continue

    if [[ "${ip}" == *:* ]]; then
      prefix="${ip}/128"
    else
      prefix="${ip}/32"
    fi

    if [[ -z "${LAST_SEEN[${prefix}]+x}" ]]; then
      brutalctl add "${prefix}" "${RATE_MBPS}" >/dev/null 2>&1 || true
    fi
    LAST_SEEN["${prefix}"]="${now}"
  done < <(get_peers)

  for prefix in "${!LAST_SEEN[@]}"; do
    if (( now - LAST_SEEN["${prefix}"] > TTL )); then
      brutalctl del "${prefix}" >/dev/null 2>&1 || true
      unset "LAST_SEEN[${prefix}]"
    fi
  done

  sleep "${INTERVAL}"
done
EOF
  chmod 755 "${DAEMON_BIN}"

  cat > "${DAEMON_SERVICE}" <<EOF
[Unit]
Description=Auto-manage HyNetworks tcp-brutal v2 rules for sing-box clients
After=network-online.target sing-box.service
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
  systemctl enable sing-box.service >/dev/null 2>&1 || true
  systemctl enable sbb-brutal-auto.service >/dev/null 2>&1 || true
  ok "已配置 systemd 服务：sing-box.service & sbb-brutal-auto.service"
}

open_firewall_if_ufw() {
  local p="$1"
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi "Status: active"; then
    ufw allow "${p}/tcp" >/dev/null 2>&1 || true
    ok "已在 UFW 防火墙放行 ${p}/tcp。"
  fi
}

install_self_command() {
  # Only copy if invoked from an actual script file (not process substitution /dev/fd/63)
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
    warn "当前通过管道运行且未指定 SBB_RAW_URL；请手动将 install.sh 复制为 ${INSTALL_BIN} 以启用 ${CMD_NAME} 快捷命令。"
  fi
}

generate_client_artifacts() {
  load_settings

  local host_for_uri="${SERVER_HOST}"
  if [[ "${host_for_uri}" == *:* && "${host_for_uri}" != \[*\] ]]; then
    host_for_uri="[${host_for_uri}]"
  fi

  local remark_encoded
  remark_encoded="$(printf '%s' "${REMARK}" | jq -sRr @uri)"

  local vless_uri
  vless_uri="vless://${UUID}@${host_for_uri}:${PORT}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${SNI}&fp=${FINGERPRINT}&pbk=${PUBLIC_KEY}&sid=${SHORT_ID}&type=tcp#${remark_encoded}"

  printf '%s\n' "${vless_uri}" > "${STATE_DIR}/shadowrocket.uri"
  chmod 600 "${STATE_DIR}/shadowrocket.uri"

  local remark_yaml server_yaml
  remark_yaml="$(jq -Rn --arg r "${REMARK}" '$r')"
  if [[ "${SERVER_HOST}" == *:* ]]; then
    server_yaml="\"${SERVER_HOST}\""
  else
    server_yaml="${SERVER_HOST}"
  fi

  local clash_line
  clash_line="- {name: ${remark_yaml}, type: vless, server: ${server_yaml}, port: ${PORT}, uuid: ${UUID}, network: tcp, tls: true, udp: true, flow: xtls-rprx-vision, servername: ${SNI}, client-fingerprint: ${FINGERPRINT}, reality-opts: {public-key: ${PUBLIC_KEY}, short-id: \"${SHORT_ID}\"}}"

  cat > "${STATE_DIR}/clash.yaml" <<EOF
proxies:
  ${clash_line}
EOF
  chmod 600 "${STATE_DIR}/clash.yaml"

  printf '%s\n' "${clash_line}" > "${STATE_DIR}/clash-line.yaml"
  chmod 600 "${STATE_DIR}/clash-line.yaml"

  jq -nc \
    --arg tag "${REMARK}" \
    --arg server "${SERVER_HOST}" \
    --argjson port "${PORT}" \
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
  generate_client_artifacts
  load_settings

  local vless_uri clash_line sb_outbound
  vless_uri="$(cat "${STATE_DIR}/shadowrocket.uri")"
  clash_line="$(cat "${STATE_DIR}/clash-line.yaml")"
  sb_outbound="$(cat "${STATE_DIR}/sing-box-outbound.json")"

  printf '\n%s================ 节点配置信息 ================%s\n' "${BOLD}${GREEN}" "${NC}"
  printf '协议架构 : VLESS + xtls-rprx-vision + REALITY + TCP Brutal v2 (brutalctl)\n'
  printf '服务器   : %s:%s | 伪装 SNI: %s | Brutal: %s Mbps\n' "${SERVER_HOST}" "${PORT}" "${SNI}" "${RATE_MBPS}"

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

  printf '\n配置已同步保存至 %s/（clash-line.yaml / clash.yaml / shadowrocket.uri / sing-box-outbound.json）\n' "${STATE_DIR}"
  printf '提示：小火箭保持 Mux 关闭，Clash 不要开启 smux（服务端已通过 tcp-brutal v2 透明加速）。\n'
  printf '%s==============================================%s\n\n' "${BOLD}${GREEN}" "${NC}"
}

# ---------------------------------------------------------------------------
# Actions
# ---------------------------------------------------------------------------
do_install() {
  local arg_port="" arg_sni="" arg_rate="" arg_host="" arg_remark="" non_interactive="false"

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --port)   [[ $# -ge 2 ]] || die "--port 需要指定端口号"; arg_port="$2"; shift 2 ;;
      --sni)    [[ $# -ge 2 ]] || die "--sni 需要指定伪装域名"; arg_sni="$2"; shift 2 ;;
      --rate)   [[ $# -ge 2 ]] || die "--rate 需要指定速率"; arg_rate="$2"; shift 2 ;;
      --host)   [[ $# -ge 2 ]] || die "--host 需要指定服务器地址"; arg_host="$2"; shift 2 ;;
      --remark) [[ $# -ge 2 ]] || die "--remark 需要指定节点名称"; arg_remark="$2"; shift 2 ;;
      -y|--yes) non_interactive="true"; shift ;;
      *) die "未知安装参数：$1" ;;
    esac
  done

  require_root
  check_os_and_kernel
  install_base_deps
  configure_sysctl_fq_bbr
  install_tcp_brutal
  install_sing_box

  local detected_ip=""
  detected_ip="$(detect_public_ip || true)"

  if [[ "${non_interactive}" == "true" ]]; then
    SERVER_HOST="${arg_host:-${detected_ip}}"
    PORT="${arg_port:-443}"
    SNI="${arg_sni:-www.microsoft.com}"
    RATE_MBPS="${arg_rate:-150}"
    REMARK="${arg_remark:-VPS-REALITY-Brutal}"
  else
    printf '\n%s--- 交互式参数配置（回车直接使用默认值）---%s\n' "${BOLD}" "${NC}"
    read -r -p "VPS 公网 IP 或域名 [${detected_ip:-必填}]: " input_host
    SERVER_HOST="${input_host:-${arg_host:-${detected_ip}}}"

    read -r -p "监听端口 [${arg_port:-443}]: " input_port
    PORT="${input_port:-${arg_port:-443}}"

    read -r -p "REALITY 伪装域名 SNI [${arg_sni:-www.microsoft.com}]: " input_sni
    SNI="${input_sni:-${arg_sni:-www.microsoft.com}}"

    read -r -p "TCP Brutal 下行目标速率 Mbps（建议晚高峰极限的 80%~100%）[${arg_rate:-150}]: " input_rate
    RATE_MBPS="${input_rate:-${arg_rate:-150}}"

    read -r -p "节点备注名称 [${arg_remark:-VPS-REALITY-Brutal}]: " input_remark
    REMARK="${input_remark:-${arg_remark:-VPS-REALITY-Brutal}}"
  fi

  [[ -n "${SERVER_HOST}" ]] || die "未能自动获取 VPS 公网 IP，请使用 --host 手动指定。"
  validate_port "${PORT}"   || die "端口无效：${PORT}（需在 1-65535 之间）。"
  validate_sni "${SNI}"     || die "伪装域名格式无效：${SNI}。"
  validate_rate "${RATE_MBPS}" || die "速率无效：${RATE_MBPS}（需在 1-10000 Mbps 之间）。"

  if ! check_port_free "${PORT}"; then
    if [[ "${non_interactive}" == "true" ]]; then
      die "端口 ${PORT} 已被占用，请更换端口重试。"
    fi
    read -r -p "端口 ${PORT} 似乎已被占用，是否仍继续？[y/N]: " yn
    [[ "${yn,,}" == "y" ]] || exit 1
  fi

  test_sni_tls13 "${SNI}"

  FINGERPRINT="chrome"
  BRUTAL_TTL="1800"
  BRUTAL_INTERVAL="3"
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
  install_brutal_auto_daemon
  open_firewall_if_ufw "${PORT}"
  install_self_command

  # Start/restart services to load new config and settings
  systemctl restart sing-box.service
  systemctl restart sbb-brutal-auto.service
  ok "服务已启动：sing-box.service & sbb-brutal-auto.service"

  show_client_info
  warn "请同时确认你的云厂商控制台安全组已放行 TCP 端口 ${PORT}。"
}

do_status() {
  require_root
  load_settings

  printf '\n%s================ 服务与加速状态 ================%s\n' "${BOLD}${CYAN}" "${NC}"
  printf 'sing-box 服务        : %s (%s)\n' \
    "$(systemctl is-active sing-box.service 2>/dev/null || true)" \
    "$(sing-box version 2>/dev/null | head -n 1 || echo 'unknown')"
  printf 'brutal-auto 守护     : %s\n' "$(systemctl is-active sbb-brutal-auto.service 2>/dev/null || true)"
  printf '当前配置             : 端口 %s | SNI %s | Brutal %s Mbps\n' "${PORT}" "${SNI}" "${RATE_MBPS}"
  printf '默认队列 / 拥塞控制  : %s / %s\n' \
    "$(sysctl -n net.core.default_qdisc 2>/dev/null || echo 'unknown')" \
    "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo 'unknown')"
  printf 'brutal 内核可用      : %s\n' \
    "$(grep -qw brutal /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null && echo 'YES' || echo 'NO')"

  printf '\n%s[brutalctl list] 当前动态加速规则与活跃连接：%s\n' "${BOLD}" "${NC}"
  brutalctl list 2>/dev/null || warn "brutalctl list 执行失败。"

  printf '\n%s[ss -ti] 代理端口 %s 实时拥塞控制校验：%s\n' "${BOLD}" "${PORT}" "${NC}"
  local ss_out
  ss_out="$(ss -ti "sport = :${PORT}" 2>/dev/null || true)"
  if [[ -n "${ss_out}" ]]; then
    printf '%s\n' "${ss_out}"
  else
    echo "（当前无活跃连接，连上客户端测速后再运行此命令即可看到 brutal 字样）"
  fi
  printf '%s================================================%s\n\n' "${BOLD}${CYAN}" "${NC}"
}

apply_rate_now() {
  local new_rate="$1"
  load_settings
  validate_rate "${new_rate}" || die "速率无效：${new_rate}（需为 1-10000 之间的整数 Mbps）。"

  RATE_MBPS="${new_rate}"
  save_settings

  # Update active peers immediately (brutalctl updates existing connections on the fly)
  local ip prefix
  while IFS= read -r ip; do
    [[ -z "${ip}" || "${ip}" == 127.* || "${ip}" == "::1" || "${ip}" == fe80:* || "${ip}" == FE80:* ]] && continue
    if [[ "${ip}" == *:* ]]; then
      prefix="${ip}/128"
    else
      prefix="${ip}/32"
    fi
    brutalctl add "${prefix}" "${RATE_MBPS}" >/dev/null 2>&1 || true
  done < <(
    ss -Htn state established "( sport = :${PORT} )" 2>/dev/null \
      | awk '{print $5}' \
      | sed -E 's/:[0-9]+$//; s/^\[//; s/\]$//; s/^::ffff://' \
      | sort -u
  )

  systemctl restart sbb-brutal-auto.service
  ok "TCP Brutal 下行目标速率已更新为 ${RATE_MBPS} Mbps（已对在线与新建连接生效）。"
}

do_change_port() {
  local new_port="$1"
  load_settings
  validate_port "${new_port}" || die "端口无效：${new_port}。"
  check_port_free "${new_port}" || die "端口 ${new_port} 已被其他进程占用。"

  PORT="${new_port}"
  save_settings
  write_sing_box_config
  open_firewall_if_ufw "${PORT}"
  systemctl restart sing-box.service
  systemctl restart sbb-brutal-auto.service
  ok "端口已更改为 ${PORT}，请同步更新客户端节点并确认云安全组放行。"
  show_client_info
}

do_change_sni() {
  local new_sni="$1"
  load_settings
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
  [[ -n "${new_remark}" ]] || die "节点名称不能为空。"

  REMARK="${new_remark}"
  save_settings
  ok "节点名称已更改为 ${REMARK}。"
  show_client_info
}

do_update() {
  require_root
  info "更新 sing-box（APT 官方源）..."
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y --only-upgrade -qq sing-box >/dev/null || apt-get install -y -qq sing-box >/dev/null

  info "更新 HyNetworks/tcp-brutal v2..."
  bash <(curl -fsSL "${TCP_BRUTAL_INSTALL_URL}")
  modprobe brutal >/dev/null 2>&1 || true

  if [[ -n "${DEFAULT_RAW_URL}" ]]; then
    info "更新 ${CMD_NAME} 脚本自身..."
    local tmp_self
    tmp_self="$(mktemp)"
    if curl -fsSL --max-time 15 "${DEFAULT_RAW_URL}" -o "${tmp_self}" && bash -n "${tmp_self}"; then
      mv "${tmp_self}" "${INSTALL_BIN}"
      chmod 755 "${INSTALL_BIN}"
      ok "${CMD_NAME} 脚本已更新至最新版本。"
    else
      rm -f "${tmp_self}"
      warn "脚本自身更新失败（网络波动或校验未通过），保留当前版本。"
    fi
  fi

  if [[ -f "${SETTINGS_FILE}" ]]; then
    systemctl restart sing-box.service
    systemctl restart sbb-brutal-auto.service
  fi
  ok "组件更新完成：$(sing-box version | head -n 1)"
}

do_logs() {
  require_root
  printf '%s--- sing-box 最近 30 条日志 ---%s\n' "${BOLD}${CYAN}" "${NC}"
  journalctl -u sing-box.service -n 30 --no-pager || true
  printf '\n%s--- sbb-brutal-auto 最近 20 条日志 ---%s\n' "${BOLD}${CYAN}" "${NC}"
  journalctl -u sbb-brutal-auto.service -n 20 --no-pager || true
}

do_uninstall() {
  require_root
  local force="${1:-false}"

  if [[ "${force}" != "true" ]]; then
    read -r -p "确认卸载 sbb、清理 brutalctl 规则并移除配置文件？[y/N]: " yn
    [[ "${yn,,}" == "y" ]] || { echo "已取消。"; return 0; }
  fi

  systemctl disable --now sbb-brutal-auto.service >/dev/null 2>&1 || true
  rm -f "${DAEMON_SERVICE}" "${DAEMON_BIN}"

  if command -v brutalctl >/dev/null 2>&1; then
    brutalctl flush >/dev/null 2>&1 || true
  fi

  systemctl disable --now sing-box.service >/dev/null 2>&1 || true
  rm -rf "${STATE_DIR}"
  rm -f "${SYSCTL_FILE}" "${INSTALL_BIN}"

  systemctl daemon-reload

  local purge_sb="n"
  if [[ "${force}" != "true" ]]; then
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
    printf '\n%s============================================%s\n' "${BOLD}${CYAN}" "${NC}"
    printf '%s  sing-box REALITY + TCP Brutal v2 管理菜单  v%s%s\n' "${BOLD}" "${SCRIPT_VERSION}" "${NC}"
    printf '%s============================================%s\n' "${BOLD}${CYAN}" "${NC}"
    if [[ -f "${SETTINGS_FILE}" ]]; then
      # shellcheck source=/dev/null
      source "${SETTINGS_FILE}"
      printf '当前状态：端口 %s | SNI %s | Brutal %s Mbps\n\n' "${PORT}" "${SNI}" "${RATE_MBPS}"
    else
      printf '当前状态：尚未安装\n\n'
    fi
    cat <<'EOF'
  1) 全新安装 / 重新配置（VLESS + Vision + REALITY + TCP Brutal v2）
  2) 查看客户端配置（Clash 单行 + 小火箭链接/二维码 + sing-box JSON）
  3) 查看运行状态与 brutalctl 加速验证
  4) 动态调整 Brutal 下行速率（即时生效）
  5) 修改监听端口
  6) 修改 REALITY 伪装域名（SNI）
  7) 修改节点备注名称（支持中文/Emoji，如 "🇯🇵 日本 专线"）
  8) 更新 sing-box、tcp-brutal 与 sbb 脚本
  9) 查看服务日志
  10) 完整卸载
  0) 退出
EOF
    printf '\n'
    read -r -p "请输入选项 [0-10]: " choice
    case "${choice}" in
      1) do_install ;;
      2) show_client_info ;;
      3) do_status ;;
      4)
        read -r -p "请输入新的 Brutal 下行速率（Mbps，如 150）: " r
        apply_rate_now "${r}"
        ;;
      5)
        read -r -p "请输入新的监听端口（1-65535）: " p
        do_change_port "${p}"
        ;;
      6)
        read -r -p "请输入新的伪装域名 SNI（如 gateway.icloud.com）: " s
        do_change_sni "${s}"
        ;;
      7)
        read -r -p "请输入新的节点名称（如 🇯🇵 日本 专线）: " rm_name
        do_change_remark "${rm_name}"
        ;;
      8) do_update ;;
      9) do_logs ;;
      10) do_uninstall; exit 0 ;;
      0) exit 0 ;;
      *) warn "无效选项：${choice}" ;;
    esac
  done
}

usage() {
  cat <<EOF
用法：
  bash install.sh [命令] [参数]
  ${CMD_NAME} [命令] [参数]

命令：
  (无参数)              未安装时进入一键安装；已安装时打开交互式管理菜单
  --install [选项]      安装或重新配置
      --host <IP/域名>  指定 VPS 公网地址（默认自动探测）
      --port <端口>     指定监听端口（默认 443）
      --sni <域名>      指定 REALITY 伪装域名（默认 www.microsoft.com）
      --rate <Mbps>     指定 TCP Brutal 下行目标速率（默认 150）
      --remark <名称>   指定节点名称（默认 VPS-REALITY-Brutal）
      -y, --yes         非交互模式，直接使用默认值或命令行参数
  info                  查看 Clash 单行节点、小火箭链接/二维码与 sing-box JSON
  status                查看服务状态、brutalctl 规则与实时拥塞控制校验
  rate <Mbps>           动态修改 Brutal 下行速率并即时生效
  port <端口>           修改监听端口
  sni <域名>            修改 REALITY 伪装域名
  remark <名称>         修改节点备注名称（支持中文与 Emoji）
  update                更新 sing-box、tcp-brutal 与 sbb 脚本自身
  logs                  查看近期服务日志
  uninstall [--yes]     完整卸载并清理 brutalctl 规则
  -h, --help            显示此帮助
EOF
}

main() {
  local cmd="${1:-}"
  case "${cmd}" in
    "")
      if [[ -f "${SETTINGS_FILE}" ]]; then
        show_menu
      else
        do_install
      fi
      ;;
    --install|install)
      shift
      do_install "$@"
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
    update)
      do_update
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
