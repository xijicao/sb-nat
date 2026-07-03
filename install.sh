#!/usr/bin/env sh
set -eu

SINGBOX_VERSION="${SINGBOX_VERSION:-1.13.13}"
CONFIG_DIR="/etc/sing-box"
CONFIG_PATH="${CONFIG_DIR}/config.json"
META_PATH="${CONFIG_DIR}/landing.env"
INFO_PATH="/root/singbox-landing-info.txt"
MANAGER_PATH="/usr/local/bin/sb"
SINGBOX_BIN="/usr/local/bin/sing-box"
OPENRC_SERVICE="/etc/init.d/sing-box"

log() { printf '%s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

need_root() {
  [ "$(id -u)" -eq 0 ] || die "Please run as root."
}

need_tty() {
  [ -r /dev/tty ] || die "Please run from an interactive terminal."
}

ask() {
  prompt="$1"
  default="${2:-}"
  if [ -n "$default" ]; then
    printf "%s [%s]: " "$prompt" "$default" > /dev/tty
  else
    printf "%s: " "$prompt" > /dev/tty
  fi
  read -r value < /dev/tty
  printf '%s' "${value:-$default}"
}

ask_yes_no() {
  prompt="$1"
  default="${2:-n}"
  answer="$(ask "$prompt (y/n)" "$default")"
  case "$answer" in
    y|Y|yes|YES|Yes) return 0 ;;
    *) return 1 ;;
  esac
}

safe_label() {
  printf '%s' "$1" | tr -cs 'A-Za-z0-9_.-' '-' | sed 's/^-*//;s/-*$//' | cut -c1-32
}

validate_port() {
  name="$1"
  port="$2"
  case "$port" in
    ''|*[!0-9]*) die "$name must be a port number." ;;
  esac
  [ "$port" -ge 1 ] && [ "$port" -le 65535 ] || die "$name must be between 1 and 65535."
}

detect_alpine() {
  [ -r /etc/os-release ] || die "Cannot read /etc/os-release."
  os_id="$(. /etc/os-release && printf '%s' "$ID")"
  [ "$os_id" = "alpine" ] || die "This installer is Alpine-only. Current OS: $os_id"
}

install_deps() {
  apk update
  apk add --no-cache ca-certificates curl openssl python3 tar gzip openrc iproute2
}

detect_arch() {
  machine="$(uname -m)"
  case "$machine" in
    x86_64|amd64) printf 'amd64' ;;
    aarch64|arm64) printf 'arm64' ;;
    armv7l|armv7*) printf 'armv7' ;;
    armv6l|armv6*) printf 'armv6' ;;
    i386|i686) printf '386' ;;
    *) die "Unsupported architecture: $machine" ;;
  esac
}

install_singbox() {
  if command -v sing-box >/dev/null 2>&1; then
    SINGBOX_BIN="$(command -v sing-box)"
    log "sing-box already installed: $SINGBOX_BIN"
    return
  fi

  arch="$(detect_arch)"
  asset="sing-box-${SINGBOX_VERSION}-linux-${arch}-musl.tar.gz"
  url="https://github.com/SagerNet/sing-box/releases/download/v${SINGBOX_VERSION}/${asset}"
  tmp_dir="$(mktemp -d)"
  archive="${tmp_dir}/${asset}"

  log "Downloading sing-box ${SINGBOX_VERSION} for Alpine/${arch}..."
  curl -fL --retry 3 --connect-timeout 15 --max-time 300 -o "$archive" "$url"
  tar -xzf "$archive" -C "$tmp_dir"
  bin_path="$(find "$tmp_dir" -type f -name sing-box | head -n 1)"
  [ -n "$bin_path" ] || die "Downloaded archive did not contain sing-box."
  install -m 0755 "$bin_path" "$SINGBOX_BIN"
  rm -rf "$tmp_dir"
  "$SINGBOX_BIN" version | head -n 1 || true
}

public_ipv4() {
  for u in https://api.ipify.org https://ipv4.icanhazip.com https://ifconfig.me/ip; do
    ip="$(curl -4 -fsSL --max-time 5 "$u" 2>/dev/null | tr -d '[:space:]' || true)"
    [ -n "$ip" ] && { printf '%s' "$ip"; return; }
  done
  printf 'YOUR_PUBLIC_IPV4'
}

public_ipv6() {
  for u in https://api64.ipify.org https://ipv6.icanhazip.com; do
    ip="$(curl -6 -fsSL --max-time 5 "$u" 2>/dev/null | tr -d '[:space:]' || true)"
    [ -n "$ip" ] && { printf '%s' "$ip"; return; }
  done
  printf 'YOUR_PUBLIC_IPV6'
}

random_uuid() {
  [ -r /proc/sys/kernel/random/uuid ] && cat /proc/sys/kernel/random/uuid && return
  python3 - <<'PY'
import uuid
print(uuid.uuid4())
PY
}

random_hex8() {
  openssl rand -hex 4
}

random_ss_password() {
  openssl rand -base64 32 | tr -d '\n\r'
}

reality_keypair() {
  out="$("$SINGBOX_BIN" generate reality-keypair)"
  REALITY_PRIVATE_KEY="$(printf '%s\n' "$out" | awk -F: '/PrivateKey/ {gsub(/^[ \t]+/,"",$2); print $2}')"
  REALITY_PUBLIC_KEY="$(printf '%s\n' "$out" | awk -F: '/PublicKey/ {gsub(/^[ \t]+/,"",$2); print $2}')"
  [ -n "$REALITY_PRIVATE_KEY" ] && [ -n "$REALITY_PUBLIC_KEY" ] || die "Failed to generate Reality keypair."
}

display_host() {
  case "$1" in
    *:*) printf '[%s]' "$1" ;;
    *) printf '%s' "$1" ;;
  esac
}

write_config() {
  mkdir -p "$CONFIG_DIR"
  chmod 700 "$CONFIG_DIR"
  export CONFIG_PATH LANDING_MODE LANDING_NAME SS_METHOD SS_PASSWORD REALITY_UUID REALITY_SNI REALITY_PRIVATE_KEY REALITY_SID
  python3 - <<'PY'
import json, os

mode = os.environ["LANDING_MODE"]
cfg = {
    "log": {"level": "warn", "timestamp": True},
    "dns": {
        "servers": [{"type": "local", "tag": "dns_local"}],
        "final": "dns_local",
        "strategy": "prefer_ipv4",
    },
    "inbounds": [],
    "outbounds": [
        {"type": "direct", "tag": "direct", "domain_resolver": {"server": "dns_local"}},
        {"type": "block", "tag": "block"},
    ],
    "route": {
        "default_domain_resolver": "dns_local",
        "auto_detect_interface": True,
        "final": "direct",
    },
}

if mode in ("ss2022", "both"):
    cfg["inbounds"].append({
        "type": "shadowsocks",
        "tag": "ss-in",
        "listen": "::",
        "listen_port": 8443,
        "method": os.environ["SS_METHOD"],
        "password": os.environ["SS_PASSWORD"],
    })

if mode in ("reality", "both"):
    cfg["inbounds"].append({
        "type": "vless",
        "tag": "reality-in",
        "listen": "::",
        "listen_port": 443,
        "users": [{
            "name": os.environ["LANDING_NAME"],
            "uuid": os.environ["REALITY_UUID"],
            "flow": "xtls-rprx-vision",
        }],
        "tls": {
            "enabled": True,
            "server_name": os.environ["REALITY_SNI"],
            "reality": {
                "enabled": True,
                "handshake": {"server": os.environ["REALITY_SNI"], "server_port": 443},
                "private_key": os.environ["REALITY_PRIVATE_KEY"],
                "short_id": [os.environ["REALITY_SID"]],
            },
        },
    })

with open(os.environ["CONFIG_PATH"], "w", encoding="utf-8") as f:
    json.dump(cfg, f, ensure_ascii=False, indent=2)
    f.write("\n")
PY
  chmod 600 "$CONFIG_PATH"
}

write_meta() {
  cat > "$META_PATH" <<EOF
LANDING_NAME="${LANDING_NAME}"
LANDING_MODE="${LANDING_MODE}"
IPV4_HOST="${IPV4_HOST}"
IPV6_HOST="${IPV6_HOST:-}"
SS_LINK_HOST="${SS_LINK_HOST:-$IPV4_HOST}"
SS_PUBLIC_PORT="${SS_PUBLIC_PORT:-8443}"
SS_METHOD="${SS_METHOD:-}"
SS_PASSWORD="${SS_PASSWORD:-}"
REALITY_PUBLIC_PORT="${REALITY_PUBLIC_PORT:-443}"
REALITY_SNI="${REALITY_SNI:-}"
REALITY_UUID="${REALITY_UUID:-}"
REALITY_PUBLIC_KEY="${REALITY_PUBLIC_KEY:-}"
REALITY_PRIVATE_KEY="${REALITY_PRIVATE_KEY:-}"
REALITY_SID="${REALITY_SID:-}"
EOF
  chmod 600 "$META_PATH"
}

write_openrc_service() {
  cat > "$OPENRC_SERVICE" <<EOF
#!/sbin/openrc-run
name="sing-box"
description="sing-box service"
supervisor=supervise-daemon
command="${SINGBOX_BIN}"
command_args="run -c ${CONFIG_PATH}"
command_user="root"
respawn_delay=3
respawn_max=0

depend() {
  need net
}

start_pre() {
  ${SINGBOX_BIN} check -c ${CONFIG_PATH}
}
EOF
  chmod +x "$OPENRC_SERVICE"
  rc-update add sing-box default
  rc-service sing-box restart
}

write_manager() {
  cat > "$MANAGER_PATH" <<'EOF'
#!/usr/bin/env sh
set -eu

CONFIG_PATH="/etc/sing-box/config.json"
META_PATH="/etc/sing-box/landing.env"
INFO_PATH="/root/singbox-landing-info.txt"
OPENRC_SERVICE="/etc/init.d/sing-box"

load_meta() {
  [ -r "$META_PATH" ] || { echo "Missing $META_PATH" >&2; exit 1; }
  . "$META_PATH"
}

display_host() {
  case "$1" in
    *:*) printf '[%s]' "$1" ;;
    *) printf '%s' "$1" ;;
  esac
}

write_info() {
  load_meta
  {
    echo "Alpine NAT sing-box landing"
    echo "==========================="
    echo "name: $LANDING_NAME"
    echo "mode: $LANDING_MODE"
    echo "ipv4_host: $IPV4_HOST"
    [ -n "${IPV6_HOST:-}" ] && echo "ipv6_host: $IPV6_HOST"
    if [ "$LANDING_MODE" = "ss2022" ] || [ "$LANDING_MODE" = "both" ]; then
      link_host="$(display_host "$SS_LINK_HOST")"
      ss_link="$(python3 - <<PY
import base64
from urllib.parse import quote
method="${SS_METHOD}"
password="${SS_PASSWORD}"
host="${link_host}"
port="${SS_PUBLIC_PORT}"
name="${LANDING_NAME}-SS"
raw=f"{method}:{password}@{host}:{port}"
enc=base64.urlsafe_b64encode(raw.encode()).decode().rstrip("=")
print(f"ss://{enc}#{quote(name)}")
PY
)"
      echo
      echo "SS2022"
      echo "------"
      echo "listen_port_inside_server: 8443"
      echo "public_port_for_entry: $SS_PUBLIC_PORT"
      echo "method: $SS_METHOD"
      echo "password: $SS_PASSWORD"
      echo
      echo "ss_link:"
      echo "$ss_link"
      echo
      echo "Paste into entry:"
      echo "  sb add-ss '$ss_link'"
    fi
    if [ "$LANDING_MODE" = "reality" ] || [ "$LANDING_MODE" = "both" ]; then
      echo
      echo "Reality"
      echo "-------"
      echo "listen_port_inside_server: 443"
      echo "public_port_for_client: $REALITY_PUBLIC_PORT"
      echo "sni: $REALITY_SNI"
      echo "public_key: $REALITY_PUBLIC_KEY"
      echo "uuid: $REALITY_UUID"
      echo "short_id: $REALITY_SID"
      echo
      echo "reality_link:"
      python3 - <<PY
from urllib.parse import quote
host="${IPV4_HOST}"
port="${REALITY_PUBLIC_PORT}"
uuid="${REALITY_UUID}"
sni="${REALITY_SNI}"
pbk="${REALITY_PUBLIC_KEY}"
sid="${REALITY_SID}"
name="${LANDING_NAME}-Reality"
print(f"vless://{uuid}@{host}:{port}?encryption=none&flow=xtls-rprx-vision&security=reality&sni={sni}&fp=chrome&pbk={pbk}&sid={sid}&type=tcp&headerType=none#{quote(name)}")
PY
    fi
  } > "$INFO_PATH"
  chmod 600 "$INFO_PATH"
}

restart_service() {
  rc-service sing-box restart
}

status_service() {
  rc-service sing-box status || true
}

test_status() {
  echo "== sing-box version =="
  sing-box version || true
  echo
  echo "== config check =="
  sing-box check -c "$CONFIG_PATH" || true
  echo
  echo "== OpenRC status =="
  rc-service sing-box status || true
  echo
  echo "== OpenRC default runlevel =="
  rc-update show default | grep sing-box || true
  echo
  echo "== listen ports =="
  ss -tulpn 2>/dev/null || netstat -tulpn 2>/dev/null || true
}

reset_ss() {
  load_meta
  if [ "$LANDING_MODE" = "reality" ]; then
    echo "This install has no SS2022 inbound." >&2
    exit 1
  fi
  new_password="$(openssl rand -base64 32 | tr -d '\n\r')"
  backup="/etc/sing-box/config.json.bak.reset-ss.$(date +%Y%m%d%H%M%S)"
  cp "$CONFIG_PATH" "$backup"
  SS_PASSWORD="$new_password" python3 - <<'PY'
import json, os
path="/etc/sing-box/config.json"
with open(path, "r", encoding="utf-8") as f:
    cfg=json.load(f)
for inbound in cfg.get("inbounds", []):
    if inbound.get("type") == "shadowsocks" and inbound.get("tag") == "ss-in":
        inbound["password"] = os.environ["SS_PASSWORD"]
with open(path + ".tmp", "w", encoding="utf-8") as f:
    json.dump(cfg, f, ensure_ascii=False, indent=2)
    f.write("\n")
os.chmod(path + ".tmp", 0o600)
os.replace(path + ".tmp", path)
PY
  if ! sing-box check -c "$CONFIG_PATH"; then
    cp "$backup" "$CONFIG_PATH"
    echo "Config check failed. Rolled back: $backup" >&2
    exit 1
  fi
  sed -i "s#^SS_PASSWORD=.*#SS_PASSWORD=\"${new_password}\"#" "$META_PATH"
  restart_service
  write_info
  echo "SS password reset. New info:"
  cat "$INFO_PATH"
}

backup_install() {
  archive="/root/singbox-alpine-landing-backup-$(date +%Y%m%d%H%M%S).tar.gz"
  tar -czf "$archive" /etc/sing-box /root/singbox-landing-info.txt /usr/local/bin/sb /usr/local/bin/sing-box /etc/init.d/sing-box 2>/dev/null || true
  chmod 600 "$archive" 2>/dev/null || true
  echo "$archive"
}

uninstall() {
  printf "Type UNINSTALL_LANDING to remove install with backup: "
  read -r confirm
  [ "$confirm" = "UNINSTALL_LANDING" ] || { echo "Cancelled."; exit 0; }
  archive="$(backup_install)"
  rc-service sing-box stop 2>/dev/null || true
  rc-update del sing-box default 2>/dev/null || true
  rm -f /etc/init.d/sing-box /usr/local/bin/sb /usr/local/bin/sing-box /root/singbox-landing-info.txt
  rm -rf /etc/sing-box
  echo "Removed. Backup: $archive"
}

purge() {
  printf "Type PURGE_LANDING to remove install WITHOUT backup: "
  read -r confirm
  [ "$confirm" = "PURGE_LANDING" ] || { echo "Cancelled."; exit 0; }
  rc-service sing-box stop 2>/dev/null || true
  rc-update del sing-box default 2>/dev/null || true
  rm -f /etc/init.d/sing-box /usr/local/bin/sb /usr/local/bin/sing-box /root/singbox-landing-info.txt
  rm -rf /etc/sing-box
  echo "Purged."
}

case "${1:-menu}" in
  info) write_info; cat "$INFO_PATH" ;;
  refresh-info) write_info ;;
  restart) restart_service ;;
  status) status_service ;;
  test) test_status ;;
  reset-ss) reset_ss ;;
  backup) backup_install ;;
  uninstall) uninstall ;;
  purge) purge ;;
  menu|*)
    echo "Alpine NAT sing-box landing manager"
    echo "1. Show info"
    echo "2. Restart"
    echo "3. Status"
    echo "4. Test"
    echo "5. Reset SS password"
    echo "6. Backup"
    echo "7. Uninstall with backup"
    echo "8. Purge without backup"
    echo "0. Exit"
    printf "Choose: "
    read -r c
    case "$c" in
      1) "$0" info ;;
      2) "$0" restart ;;
      3) "$0" status ;;
      4) "$0" test ;;
      5) "$0" reset-ss ;;
      6) "$0" backup ;;
      7) "$0" uninstall ;;
      8) "$0" purge ;;
      0) exit 0 ;;
    esac
    ;;
esac
EOF
  chmod 700 "$MANAGER_PATH"
}

install_landing() {
  raw_name="$(ask "Landing name" "landing")"
  LANDING_NAME="$(safe_label "$raw_name")"
  [ -n "$LANDING_NAME" ] || LANDING_NAME="landing"

  log "Install mode:"
  log "1. SS2022 landing only"
  log "2. Reality direct only"
  log "3. SS2022 landing + Reality direct"
  mode_choice="$(ask "Choose mode" "1")"
  case "$mode_choice" in
    1|ss2022) LANDING_MODE="ss2022" ;;
    2|reality) LANDING_MODE="reality" ;;
    3|both) LANDING_MODE="both" ;;
    *) die "Invalid mode: $mode_choice" ;;
  esac

  if ask_yes_no "Does this NAT machine have usable IPv6? If yes, SS2022 links will use IPv6" "n"; then
    HAS_IPV6="1"
  else
    HAS_IPV6="0"
  fi

  IPV4_HOST="$(public_ipv4)"
  IPV6_HOST=""
  [ "$HAS_IPV6" = "1" ] && IPV6_HOST="$(public_ipv6)"

  if [ "$LANDING_MODE" = "ss2022" ] || [ "$LANDING_MODE" = "both" ]; then
    SS_PUBLIC_PORT="$(ask "SS2022 public mapped port" "8443")"
    validate_port "SS2022 public mapped port" "$SS_PUBLIC_PORT"
    SS_METHOD="${SS_METHOD:-2022-blake3-aes-256-gcm}"
    SS_PASSWORD="${SS_PASSWORD:-$(random_ss_password)}"
    if [ "$HAS_IPV6" = "1" ]; then
      SS_LINK_HOST="$IPV6_HOST"
    else
      SS_LINK_HOST="$IPV4_HOST"
    fi
  else
    SS_PUBLIC_PORT=""
    SS_METHOD=""
    SS_PASSWORD=""
    SS_LINK_HOST="$IPV4_HOST"
  fi

  if [ "$LANDING_MODE" = "reality" ] || [ "$LANDING_MODE" = "both" ]; then
    REALITY_PUBLIC_PORT="$(ask "Reality public mapped port" "443")"
    validate_port "Reality public mapped port" "$REALITY_PUBLIC_PORT"
    REALITY_SNI="$(ask "Reality SNI / camouflage site" "www.sony.jp")"
    REALITY_UUID="$(random_uuid)"
    REALITY_SID="$(random_hex8)"
    reality_keypair
  else
    REALITY_PUBLIC_PORT=""
    REALITY_SNI=""
    REALITY_UUID=""
    REALITY_PUBLIC_KEY=""
    REALITY_PRIVATE_KEY=""
    REALITY_SID=""
  fi

  write_config
  write_meta
  "$SINGBOX_BIN" check -c "$CONFIG_PATH"
  write_openrc_service
  write_manager
  "$MANAGER_PATH" refresh-info

  log ""
  log "Installed Alpine NAT landing."
  log "Info: $INFO_PATH"
  log "Manager: sb"
  log "Crash auto-restart: OpenRC supervise-daemon respawn_delay=3 respawn_max=0"
}

main() {
  need_root
  need_tty
  detect_alpine
  install_deps
  install_singbox
  install_landing
}

main "$@"
