#!/usr/bin/env bash
# AxionHost VPS Bot installer / updater
# Ubuntu/Debian. Run as root from the folder containing bot.py.
set -Eeuo pipefail
IFS=$'\n\t'

APP_NAME="AxionHost"
APP_DIR="/opt/axionhost"
BOT_PATH="/root/bot.py"
ENV_PATH="/root/.env"
VENV_PATH="$APP_DIR/venv"
SERVICE_NAME="bot.service"
BACKUP_DIR="/var/backups/axionhost"
DEFAULT_GUILD="1559236626062905416"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; WHITE='\033[1;37m'; NC='\033[0m'
log(){ printf '%b[+]%b %s\n' "$GREEN" "$NC" "$*"; }
warn(){ printf '%b[!]%b %s\n' "$YELLOW" "$NC" "$*" >&2; }
die(){ printf '%b[x]%b %s\n' "$RED" "$NC" "$*" >&2; exit 1; }

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
LXD_LOG="/tmp/axionhost-lxd-check.log"

need_root(){ [[ ${EUID:-$(id -u)} -eq 0 ]] || die "Run as root: sudo bash install.sh"; }
check_os(){
    [[ -r /etc/os-release ]] || die "Cannot identify operating system."
    . /etc/os-release
    case "${ID:-}" in ubuntu|debian) ;; *) die "Only Ubuntu and Debian are supported (detected: ${PRETTY_NAME:-unknown}).";; esac
}

backup_existing(){
    mkdir -p "$BACKUP_DIR"
    local stamp; stamp="$(date +%Y%m%d-%H%M%S)"
    [[ -f "$BOT_PATH" ]] && cp -a "$BOT_PATH" "$BACKUP_DIR/bot.py.$stamp" || true
    [[ -f "$ENV_PATH" ]] && cp -a "$ENV_PATH" "$BACKUP_DIR/env.$stamp" || true
    [[ -f /root/vps.db ]] && cp -a /root/vps.db "$BACKUP_DIR/vps.db.$stamp" || true
    log "Backup saved in $BACKUP_DIR (existing files only)."
}

apt_install(){
    log "Installing OS packages..."
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y ca-certificates curl wget git unzip sqlite3 \
        python3 python3-venv python3-pip python3-dev build-essential pkg-config \
        snapd uidmap bridge-utils iproute2 iputils-ping \
        openssh-client openssh-server netcat-openbsd socat \
        util-linux procps psmisc rsync \
        qemu-system-x86 qemu-utils qemu-kvm \
        libvirt-daemon-system libvirt-clients virtinst dnsmasq-base cloud-image-utils
    systemctl enable --now snapd.socket 2>/dev/null || true
    export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/snap/bin"
}

lxd_api_ready(){
    local attempt
    : > "$LXD_LOG"
    for attempt in $(seq 1 30); do
        if timeout 6 lxc info >"$LXD_LOG" 2>&1; then
            log "LXD API is responding."
            return 0
        fi
        printf '[LXD] API not ready (attempt %s/30); retrying...\n' "$attempt"
        sleep 2
    done
    return 1
}

lxd_pool_count(){
    # LXD 4.x supports JSON output. Return 0 if parsing/query fails (safe fallback).
    local data
    data="$(timeout 10 lxc storage list --format=json 2>/dev/null)" || { echo unknown; return 0; }
    python3 -c 'import json,sys; x=json.load(sys.stdin); print(len(x) if isinstance(x,list) else "unknown")' <<<"$data" 2>/dev/null || echo unknown
}

lxd_instance_count(){
    local data
    data="$(timeout 10 lxc list --format=json 2>/dev/null)" || { echo unknown; return 0; }
    python3 -c 'import json,sys; x=json.load(sys.stdin); print(len(x) if isinstance(x,list) else "unknown")' <<<"$data" 2>/dev/null || echo unknown
}

install_container_runtime(){
    export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/snap/bin"

    if command -v incus >/dev/null 2>&1; then
        log "Incus detected; keeping the existing runtime and configuration."
        return 0
    fi

    if ! command -v lxc >/dev/null 2>&1 || ! command -v lxd >/dev/null 2>&1; then
        command -v snap >/dev/null 2>&1 || die "snapd is unavailable; cannot install LXD."
        if ! snap list lxd >/dev/null 2>&1; then
            log "Installing LXD snap..."
            snap install lxd
        fi
    else
        log "LXD/LXC already installed; existing configuration will be preserved."
    fi

    command -v lxc >/dev/null 2>&1 || die "LXC CLI is still missing. Check: snap services lxd"
    command -v lxd >/dev/null 2>&1 || die "LXD daemon binary is missing. Check: snap services lxd"

    # LXD 4.x may be socket-activated. Do not call lxd init while the API is
    # unavailable: that can block or overwrite an existing setup.
    if ! lxd_api_ready; then
        warn "LXD API did not answer. Restarting only the LXD daemon service..."
        systemctl restart snap.lxd.daemon 2>/dev/null || snap restart lxd.daemon 2>/dev/null || true
        sleep 3
        if ! lxd_api_ready; then
            cat "$LXD_LOG" >&2 || true
            journalctl -u snap.lxd.daemon -n 60 --no-pager >&2 2>/dev/null || true
            die "LXD is installed but its API is not responding. Installer stopped safely; existing pools/containers were not changed."
        fi
    fi

    local pools instances
    pools="$(lxd_pool_count)"
    instances="$(lxd_instance_count)"
    if [[ "$pools" == "0" && "$instances" == "0" ]]; then
        log "LXD is reachable but has no storage pool or instances; applying non-interactive first-time initialization."
        timeout 120 lxd init --auto || die "LXD automatic initialization failed. Check: journalctl -u snap.lxd.daemon -n 80 --no-pager"
    elif [[ "$pools" =~ ^[0-9]+$ ]] && (( pools > 0 )); then
        log "Existing LXD storage configuration detected; skipping initialization."
    else
        warn "Could not safely verify LXD pools/instances (pools=$pools, instances=$instances). Skipping auto-init to protect existing data."
    fi

    if ! timeout 10 lxc info >/dev/null 2>&1; then
        die "LXD API stopped responding after setup. Check: snap services lxd"
    fi
    log "LXD runtime check completed."
}

read_old_env(){
    local key="$1"
    if [[ -f "$ENV_PATH" ]]; then
        sed -n "s/^${key}=//p" "$ENV_PATH" | head -n 1
    fi
}

dotenv_quote(){
    local value="$1"
    value="${value//\\/\\\\}"
    value="${value//\"/\\\"}"
    printf '"%s"' "$value"
}

configure_env(){
    local old_token old_admin old_guild old_prefix old_name old_dev old_role
    old_token="$(read_old_env DISCORD_TOKEN || true)"
    old_admin="$(read_old_env MAIN_ADMIN_ID || true)"
    old_guild="$(read_old_env GUILD_ID || true)"
    old_prefix="$(read_old_env BOT_PREFIX || true)"
    old_name="$(read_old_env BOT_NAME || true)"
    old_dev="$(read_old_env BOT_DEVELOPER || true)"
    old_role="$(read_old_env VPS_USER_ROLE_ID || true)"

    echo
    printf '%b────────── AxionHost Configuration ──────────%b\n' "$WHITE" "$NC"
    read -r -s -p "Discord Bot Token [Enter keeps existing]: " DISCORD_TOKEN; echo
    DISCORD_TOKEN="${DISCORD_TOKEN:-$old_token}"
    [[ -n "$DISCORD_TOKEN" ]] || die "Discord token is required."
    [[ "$DISCORD_TOKEN" != *$'\n'* && "$DISCORD_TOKEN" != *$'\r'* ]] || die "Invalid Discord token."

    read -r -p "Main Admin Discord ID [${old_admin:-required}]: " MAIN_ADMIN_ID
    MAIN_ADMIN_ID="${MAIN_ADMIN_ID:-$old_admin}"
    [[ "$MAIN_ADMIN_ID" =~ ^[0-9]{15,25}$ ]] || die "Main Admin ID must be a valid 15-25 digit Discord ID."

    read -r -p "Guild ID [${old_guild:-$DEFAULT_GUILD}]: " GUILD_ID
    GUILD_ID="${GUILD_ID:-${old_guild:-$DEFAULT_GUILD}}"
    [[ "$GUILD_ID" =~ ^[0-9]{15,25}$ ]] || die "Guild ID must be a valid 15-25 digit Discord ID."

    read -r -p "Command prefix [${old_prefix:-$}]: " BOT_PREFIX
    BOT_PREFIX="${BOT_PREFIX:-${old_prefix:-$}}"
    [[ ${#BOT_PREFIX} -ge 1 && ${#BOT_PREFIX} -le 5 ]] || die "Prefix must be 1-5 characters."
    [[ "$BOT_PREFIX" != *[[:space:]]* && "$BOT_PREFIX" != *'`'* && "$BOT_PREFIX" != */* && "$BOT_PREFIX" != *$'\n'* ]] || die "Prefix contains unsupported characters."

    read -r -p "Bot display name [${old_name:-AxionHost}]: " BOT_NAME
    BOT_NAME="${BOT_NAME:-${old_name:-AxionHost}}"
    read -r -p "Developer name [${old_dev:-rehan.404}]: " BOT_DEVELOPER
    BOT_DEVELOPER="${BOT_DEVELOPER:-${old_dev:-rehan.404}}"
    read -r -p "VPS user role ID [${old_role:-blank = bot default}]: " VPS_USER_ROLE_ID
    VPS_USER_ROLE_ID="${VPS_USER_ROLE_ID:-$old_role}"
    [[ -z "$VPS_USER_ROLE_ID" || "$VPS_USER_ROLE_ID" =~ ^[0-9]{15,25}$ ]] || die "VPS role ID must be a valid Discord ID or blank."

    local tmp; tmp="$(mktemp)"
    if [[ -f "$ENV_PATH" ]]; then
        grep -Ev '^(DISCORD_TOKEN|MAIN_ADMIN_ID|GUILD_ID|BOT_PREFIX|PREFIX|BOT_NAME|BOT_DEVELOPER|VPS_USER_ROLE_ID)=' "$ENV_PATH" > "$tmp" || true
    fi
    {
        printf 'DISCORD_TOKEN=%s\n' "$(dotenv_quote "$DISCORD_TOKEN")"
        printf 'MAIN_ADMIN_ID=%s\n' "$MAIN_ADMIN_ID"
        printf 'GUILD_ID=%s\n' "$GUILD_ID"
        printf 'BOT_PREFIX=%s\nPREFIX=%s\n' "$(dotenv_quote "$BOT_PREFIX")" "$(dotenv_quote "$BOT_PREFIX")"
        printf 'BOT_NAME=%s\nBOT_DEVELOPER=%s\n' "$(dotenv_quote "$BOT_NAME")" "$(dotenv_quote "$BOT_DEVELOPER")"
        if [[ -n "$VPS_USER_ROLE_ID" ]]; then
            printf 'VPS_USER_ROLE_ID=%s\n' "$VPS_USER_ROLE_ID"
        fi
    } >> "$tmp"
    install -m 600 "$tmp" "$ENV_PATH"
    rm -f "$tmp"
    log "Configuration saved securely to $ENV_PATH (mode 600)."
}

install_python(){
    log "Creating isolated Python virtual environment..."
    mkdir -p "$APP_DIR"
    if [[ ! -x "$VENV_PATH/bin/python" ]]; then
        python3 -m venv "$VENV_PATH"
    fi
    "$VENV_PATH/bin/python" -m pip install --upgrade pip setuptools wheel
    if [[ -f "$SCRIPT_DIR/requirements.txt" ]]; then
        "$VENV_PATH/bin/pip" install -r "$SCRIPT_DIR/requirements.txt"
    else
        die "requirements.txt is missing. Keep it beside install.sh."
    fi
    "$VENV_PATH/bin/pip" check
}

deploy_bot(){
    [[ -f "$SCRIPT_DIR/bot.py" ]] || die "bot.py must be in the same folder as install.sh."
    install -m 700 "$SCRIPT_DIR/bot.py" "$BOT_PATH"
    install -m 644 "$SCRIPT_DIR/requirements.txt" "$APP_DIR/requirements.txt"
    log "Bot source installed at $BOT_PATH."
}

validate_source(){
    log "Checking Python syntax..."
    "$VENV_PATH/bin/python" -W error::SyntaxWarning -m py_compile "$BOT_PATH"
    log "Checking required imports..."
    "$VENV_PATH/bin/python" - <<'PY'
import discord, dotenv, requests, psutil, aiohttp
print('Python dependency import check passed.')
print('discord.py:', discord.__version__)
PY
}

configure_system(){
    mkdir -p /var/lib/rgnodes /var/lib/rgnodes-vps
    chmod 755 /var/lib/rgnodes /var/lib/rgnodes-vps
    for group_name in lxd libvirt kvm; do
        if getent group "$group_name" >/dev/null 2>&1; then usermod -aG "$group_name" root || true; fi
    done
    systemctl enable --now libvirtd 2>/dev/null || systemctl enable --now virtqemud 2>/dev/null || warn "libvirt service unavailable; KVM may need host-specific setup."
    systemctl enable --now ssh 2>/dev/null || systemctl enable --now sshd 2>/dev/null || true

    cat > "/etc/systemd/system/$SERVICE_NAME" <<EOF
[Unit]
Description=AxionHost Discord VPS Manager
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=root
WorkingDirectory=/root
Environment=PYTHONUNBUFFERED=1
Environment=PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/snap/bin
EnvironmentFile=$ENV_PATH
ExecStart=$VENV_PATH/bin/python $BOT_PATH
Restart=on-failure
RestartSec=5
TimeoutStartSec=90
TimeoutStopSec=30
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable "$SERVICE_NAME"
}

show_status(){
    echo
    printf '%b========== AXIONHOST STATUS ==========%b\n' "$WHITE" "$NC"
    systemctl --no-pager --full status "$SERVICE_NAME" || true
    echo
    printf 'Python: '; "$VENV_PATH/bin/python" --version 2>/dev/null || true
    printf 'LXC/Incus: '; command -v incus || command -v lxc || true
    printf 'KVM device: '; [[ -e /dev/kvm ]] && echo available || echo 'not available on this host'
    printf 'Prefix: '; grep -m1 '^BOT_PREFIX=' "$ENV_PATH" 2>/dev/null | cut -d= -f2- || true
}

install_or_update(){
    check_os
    [[ -f "$SCRIPT_DIR/bot.py" ]] || die "Place bot.py beside install.sh."
    [[ -f "$SCRIPT_DIR/requirements.txt" ]] || die "Place requirements.txt beside install.sh."
    backup_existing
    apt_install
    install_container_runtime
    install_python
    deploy_bot
    configure_env
    validate_source
    configure_system
    log "Starting AxionHost service..."
    systemctl restart "$SERVICE_NAME"
    sleep 5
    show_status
    if ! systemctl is-active --quiet "$SERVICE_NAME"; then
        warn "Service is not active. Recent logs follow:"
        journalctl -u "$SERVICE_NAME" -n 100 --no-pager || true
        die "Install completed but bot service did not stay active."
    fi
    log "Install/update finished."
}

menu(){
    need_root
    echo
    printf '%b╔══════════════════════════════════════╗%b\n' "$CYAN" "$NC"
    printf '%b║       AXIONHOST VPS BOT MANAGER      ║%b\n' "$CYAN" "$NC"
    printf '%b╚══════════════════════════════════════╝%b\n' "$CYAN" "$NC"
    echo "1) Install / Update bot and dependencies"
    echo "2) Start bot service"
    echo "3) Restart bot service"
    echo "4) Check service status"
    echo "5) View live logs"
    echo "6) Stop bot service"
    echo "7) Exit"
    echo
    read -r -p 'Select option [1-7]: ' choice
    case "$choice" in
        1) install_or_update ;;
        2) systemctl start "$SERVICE_NAME"; show_status ;;
        3) systemctl restart "$SERVICE_NAME"; show_status ;;
        4) show_status ;;
        5) journalctl -u "$SERVICE_NAME" -f ;;
        6) systemctl stop "$SERVICE_NAME"; show_status ;;
        7) exit 0 ;;
        *) die "Invalid option." ;;
    esac
}

main(){
    need_root
    if [[ $# -gt 0 ]]; then
        case "$1" in
            install|update) install_or_update ;;
            start) systemctl start "$SERVICE_NAME" ;;
            restart) systemctl restart "$SERVICE_NAME" ;;
            status) show_status ;;
            logs) journalctl -u "$SERVICE_NAME" -f ;;
            stop) systemctl stop "$SERVICE_NAME" ;;
            *) die "Usage: $0 [install|update|start|restart|status|logs|stop]" ;;
        esac
    else
        menu
    fi
}
main "$@"
