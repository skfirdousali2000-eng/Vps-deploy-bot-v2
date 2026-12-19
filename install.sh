#!/usr/bin/env bash
# AxionHost VPS Bot installer / updater
# Supports Ubuntu and Debian. Run from the folder containing bot.py.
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
warn(){ printf '%b[!]%b %s\n' "$YELLOW" "$NC" "$*"; }
die(){ printf '%b[x]%b %s\n' "$RED" "$NC" "$*" >&2; exit 1; }

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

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
    log "Existing bot/config/database backup saved in $BACKUP_DIR (if present)."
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
}

install_container_runtime(){
    if command -v incus >/dev/null 2>&1; then
        log "Incus detected; keeping existing Incus runtime."
        return
    fi
    if command -v lxc >/dev/null 2>&1 && command -v lxd >/dev/null 2>&1; then
        log "LXD/LXC already installed."
    else
        command -v snap >/dev/null 2>&1 || die "snapd is unavailable; cannot install LXD."
        if ! snap list lxd >/dev/null 2>&1; then
            log "Installing LXD snap..."
            snap install lxd
        fi
    fi
    export PATH="/snap/bin:$PATH"
    if command -v lxd >/dev/null 2>&1; then
        lxd waitready --timeout=90 2>/dev/null || true
        if ! lxc info >/dev/null 2>&1; then
            log "Initializing LXD only because the daemon is not initialized..."
            lxd init --auto
        fi
    else
        warn "LXD command not found after installation; check snap services before creating VPSs."
    fi
}

install_python(){
    log "Creating isolated Python virtual environment..."
    mkdir -p "$APP_DIR"
    python3 -m venv "$VENV_PATH"
    "$VENV_PATH/bin/python" -m pip install --upgrade pip setuptools wheel
    if [[ -f "$SCRIPT_DIR/requirements.txt" ]]; then
        "$VENV_PATH/bin/pip" install -r "$SCRIPT_DIR/requirements.txt"
    else
        warn "requirements.txt not found; installing dependencies used by the current bot."
        "$VENV_PATH/bin/pip" install 'discord.py>=2.4,<3' 'python-dotenv>=1.0' 'requests>=2.31' 'psutil>=5.9' 'aiohttp>=3.9' 'PyNaCl>=1.5' 'Pillow>=10.0' 'cryptography>=42.0'
    fi
    "$VENV_PATH/bin/pip" check
}

read_old_env(){
    local key="$1"
    if [[ -f "$ENV_PATH" ]]; then
        sed -n "s/^${key}=//p" "$ENV_PATH" | head -n 1
    fi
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
    read -r -p "VPS user role ID [${old_role:-leave blank to use bot default}]: " VPS_USER_ROLE_ID
    VPS_USER_ROLE_ID="${VPS_USER_ROLE_ID:-$old_role}"
    [[ -z "$VPS_USER_ROLE_ID" || "$VPS_USER_ROLE_ID" =~ ^[0-9]{15,25}$ ]] || die "VPS role ID must be a valid Discord ID or blank."

    # Preserve unrelated advanced settings already present in .env.
    local tmp; tmp="$(mktemp)"
    if [[ -f "$ENV_PATH" ]]; then
        grep -Ev '^(DISCORD_TOKEN|MAIN_ADMIN_ID|GUILD_ID|BOT_PREFIX|PREFIX|BOT_NAME|BOT_DEVELOPER|VPS_USER_ROLE_ID)=' "$ENV_PATH" > "$tmp" || true
    fi
    {
        printf 'DISCORD_TOKEN=%s\n' "$DISCORD_TOKEN"
        printf 'MAIN_ADMIN_ID=%s\n' "$MAIN_ADMIN_ID"
        printf 'GUILD_ID=%s\n' "$GUILD_ID"
        printf 'BOT_PREFIX=%s\nPREFIX=%s\n' "$BOT_PREFIX" "$BOT_PREFIX"
        printf 'BOT_NAME=%s\nBOT_DEVELOPER=%s\n' "$BOT_NAME" "$BOT_DEVELOPER"
        [[ -n "$VPS_USER_ROLE_ID" ]] && printf 'VPS_USER_ROLE_ID=%s\n' "$VPS_USER_ROLE_ID"
    } >> "$tmp"
    install -m 600 "$tmp" "$ENV_PATH"
    rm -f "$tmp"
    log "Configuration saved securely to $ENV_PATH (mode 600)."
}

deploy_bot(){
    [[ -f "$SCRIPT_DIR/bot.py" ]] || die "bot.py must be in the same folder as install.sh."
    install -m 700 "$SCRIPT_DIR/bot.py" "$BOT_PATH"
    if [[ -f "$SCRIPT_DIR/requirements.txt" ]]; then install -m 644 "$SCRIPT_DIR/requirements.txt" "$APP_DIR/requirements.txt"; fi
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
    if getent group lxd >/dev/null 2>&1; then usermod -aG lxd root || true; fi
    if getent group libvirt >/dev/null 2>&1; then usermod -aG libvirt root || true; fi
    if getent group kvm >/dev/null 2>&1; then usermod -aG kvm root || true; fi
    systemctl enable --now libvirtd 2>/dev/null || systemctl enable --now virtqemud 2>/dev/null || warn "libvirt service not available; KVM may need host-specific setup."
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

install_or_update(){
    check_os
    [[ -f "$SCRIPT_DIR/bot.py" ]] || die "Place bot.py beside install.sh before installing."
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
