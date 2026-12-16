#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'

APP_NAME="AxionHost"
BOT_PATH="/root/bot.py"
ENV_PATH="/root/.env"
VENV_PATH="/opt/axionhost/venv"
SERVICE_NAME="bot.service"
BACKUP_DIR="/root/axionhost-backups"
TARGET_GUILD_DEFAULT="1559236626062905416"

RED='\033[0;31m'; GRN='\033[0;32m'; YEL='\033[1;33m'; CYN='\033[0;36m'; WHT='\033[1;37m'; NC='\033[0m'

log(){ echo -e "${GRN}[+]${NC} $*"; }
warn(){ echo -e "${YEL}[!]${NC} $*"; }
die(){ echo -e "${RED}[x]${NC} $*" >&2; exit 1; }

need_root(){ [[ $EUID -eq 0 ]] || die "Run as root: sudo bash install.sh"; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

backup_existing(){
    mkdir -p "$BACKUP_DIR"
    local stamp
    stamp="$(date +%Y%m%d-%H%M%S)"
    [[ -f "$BOT_PATH" ]] && cp -a "$BOT_PATH" "$BACKUP_DIR/bot.py.$stamp"
    [[ -f "$ENV_PATH" ]] && cp -a "$ENV_PATH" "$BACKUP_DIR/env.$stamp"
    log "Backup created in $BACKUP_DIR"
}

ensure_low_memory_swap(){
    # Avoid OOM during package installation on small VPS hosts.
    if swapon --noheadings --show 2>/dev/null | grep -q .; then
        log "Swap already configured."
        return
    fi
    local ram_kb free_kb
    ram_kb="$(awk '/MemTotal/ {print $2}' /proc/meminfo 2>/dev/null || echo 0)"
    free_kb="$(df -Pk / | awk 'NR==2 {print $4}' 2>/dev/null || echo 0)"
    if [[ "$ram_kb" =~ ^[0-9]+$ && "$free_kb" =~ ^[0-9]+$ ]] && (( ram_kb <= 4194304 && free_kb >= 2097152 )); then
        warn "Low RAM detected; creating a conservative 1GB swap file to reduce apt OOM risk."
        if command -v fallocate >/dev/null 2>&1; then fallocate -l 1G /swapfile || dd if=/dev/zero of=/swapfile bs=1M count=1024 status=none
        else dd if=/dev/zero of=/swapfile bs=1M count=1024 status=none; fi
        chmod 600 /swapfile
        mkswap /swapfile >/dev/null
        swapon /swapfile
        grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
        log "1GB swap enabled."
    else
        warn "Swap not created (RAM/disk conditions do not meet safe threshold)."
    fi
}

apt_batch(){
    local label="$1"; shift
    log "Installing package batch: $label"
    if ! apt-get -o Dpkg::Use-Pty=0 -o Acquire::Retries=3 install -y --no-install-recommends "$@"; then
        return 1
    fi
}

apt_install(){
    export DEBIAN_FRONTEND=noninteractive
    ensure_low_memory_swap
    log "Updating APT package indexes..."
    apt-get -o Acquire::Retries=3 update

    # Smaller batches prevent one enormous apt transaction from exhausting RAM.
    apt_batch "base + Python" \
        ca-certificates curl wget git unzip jq sqlite3 \
        python3 python3-venv python3-pip python3-dev \
        build-essential pkg-config libffi-dev libssl-dev libsodium-dev || die "Base/Python dependency installation failed. Check RAM, swap and dpkg --audit."

    apt_batch "LXC networking + SSH" \
        lxc lxc-utils uidmap bridge-utils iproute2 iputils-ping \
        openssh-client openssh-server netcat-openbsd socat \
        util-linux procps psmisc rsync || warn "Some optional LXC/network utilities could not be installed; continuing with available packages."
    apt_batch "Snap package manager" snapd || warn "snapd installation failed; LXD snap installation may need manual setup."

    # KVM packages are optional on providers without nested virtualization or repos.
    apt_batch "KVM/libvirt" \
        qemu-system-x86 qemu-utils qemu-kvm \
        libvirt-daemon-system libvirt-clients virtinst \
        dnsmasq-base cloud-image-utils || warn "KVM package batch failed; LXC mode remains available. Review apt output if KVM is required."

    apt-get clean || true
    log "APT package stages completed."
}

install_lxd(){
    if command -v lxc >/dev/null 2>&1 && command -v lxd >/dev/null 2>&1; then
        log "LXD/LXC already available."
        return
    fi

    if command -v snap >/dev/null 2>&1; then
        systemctl enable --now snapd.socket 2>/dev/null || true
        if ! snap list lxd >/dev/null 2>&1; then
            snap install lxd
        fi
        if command -v lxd >/dev/null 2>&1; then
            lxd waitready --timeout=60 2>/dev/null || true
            if ! lxc info >/dev/null 2>&1; then
                lxd init --auto || true
            fi
        fi
    else
        warn "snapd is not available; keeping any existing LXC installation."
    fi

    if command -v lxc >/dev/null 2>&1 && ! lxc info >/dev/null 2>&1; then
        warn "LXC command exists but the daemon is not ready. Bot will continue; node setup must be fixed before deployment."
    fi
}

install_python(){
    log "Creating isolated Python environment: $VENV_PATH"
    mkdir -p /opt/axionhost
    python3 -m venv "$VENV_PATH"
    PIP_NO_CACHE_DIR=1 "$VENV_PATH/bin/python" -m pip install --no-cache-dir --prefer-binary --upgrade pip setuptools wheel

    # requirements.txt is optional; the fallback list covers the current AxionHost bot.
    if [[ -f "$SCRIPT_DIR/requirements.txt" ]]; then
        PIP_NO_CACHE_DIR=1 "$VENV_PATH/bin/pip" install --no-cache-dir --prefer-binary -r "$SCRIPT_DIR/requirements.txt"
    fi

    PIP_NO_CACHE_DIR=1 "$VENV_PATH/bin/pip" install --no-cache-dir --prefer-binary --upgrade \
        'discord.py>=2.4,<3' \
        python-dotenv \
        requests \
        psutil \
        aiohttp \
        PyNaCl \
        Pillow \
        cryptography
}

configure_env(){
    local old_token old_admin old_prefix old_guild
    old_token="$(grep -E '^DISCORD_TOKEN=' "$ENV_PATH" 2>/dev/null | head -1 | cut -d= -f2- || true)"
    old_admin="$(grep -E '^MAIN_ADMIN_ID=' "$ENV_PATH" 2>/dev/null | head -1 | cut -d= -f2- || true)"
    old_prefix="$(grep -E '^BOT_PREFIX=' "$ENV_PATH" 2>/dev/null | head -1 | cut -d= -f2- || true)"
    old_guild="$(grep -E '^GUILD_ID=' "$ENV_PATH" 2>/dev/null | head -1 | cut -d= -f2- || true)"

    echo
    echo -e "${WHT}────────── AxionHost Configuration ──────────${NC}"
    read -r -s -p "Discord Bot Token [Enter=keep existing]: " DISCORD_TOKEN
    echo
    [[ -z "$DISCORD_TOKEN" ]] && DISCORD_TOKEN="$old_token"
    [[ -n "$DISCORD_TOKEN" ]] || die "Discord token is required."

    read -r -p "Main Admin Discord ID [${old_admin:-required}]: " MAIN_ADMIN_ID
    MAIN_ADMIN_ID="${MAIN_ADMIN_ID:-$old_admin}"
    [[ "$MAIN_ADMIN_ID" =~ ^[0-9]{15,25}$ ]] || die "Invalid Main Admin Discord ID."

    read -r -p "Guild ID [${old_guild:-$TARGET_GUILD_DEFAULT}]: " GUILD_ID
    GUILD_ID="${GUILD_ID:-${old_guild:-$TARGET_GUILD_DEFAULT}}"
    [[ "$GUILD_ID" =~ ^[0-9]{15,25}$ ]] || die "Invalid Guild ID."

    read -r -p 'Command prefix [$]: ' BOT_PREFIX
    BOT_PREFIX="${BOT_PREFIX:-${old_prefix:-$}}"
    [[ ${#BOT_PREFIX} -le 5 && ${#BOT_PREFIX} -ge 1 ]] || die "Prefix must be 1-5 characters."
    [[ "$BOT_PREFIX" != */* && "$BOT_PREFIX" != *' '* && "$BOT_PREFIX" != *$'\t'* && "$BOT_PREFIX" != *'`'* ]] || die "Invalid prefix."

    read -r -p 'Bot name [AxionHost]: ' BOT_NAME
    BOT_NAME="${BOT_NAME:-AxionHost}"

    read -r -p 'Developer name [rehan.404]: ' BOT_DEVELOPER
    BOT_DEVELOPER="${BOT_DEVELOPER:-rehan.404}"

    cat > "$ENV_PATH" <<EOF
DISCORD_TOKEN=$DISCORD_TOKEN
MAIN_ADMIN_ID=$MAIN_ADMIN_ID
GUILD_ID=$GUILD_ID
BOT_PREFIX=$BOT_PREFIX
PREFIX=$BOT_PREFIX
BOT_NAME=$BOT_NAME
BOT_DEVELOPER=$BOT_DEVELOPER
BOT_VERSION=23.0-AxionHost-RewardGuard-Stable
KVM_ENABLED=true
RESOURCE_AUTOSCALE_ENABLED=true
REWARD_CHECK_INTERVAL=43200
REWARD_AUTO_SUSPEND=true
REWARD_AUTO_RESTORE=false
REMOTE_NODE_ONLY=false
VPS_ENABLED=true
PINGGY_ENABLED=true
PINGGY_AUTO_START=true
CLOUDFLARE_INSTALL_ENABLED=true
AUTO_RESOURCE_ALLOCATION=true
AUTO_OPTIMIZE_ENABLED=true
AUTO_OPTIMIZE_THRESHOLD=72
AUTO_OPTIMIZE_COOLDOWN=900
EOF
    chmod 600 "$ENV_PATH"
}

deploy_bot(){
    [[ -f "$SCRIPT_DIR/bot.py" ]] || die "bot.py must be in the same GitHub folder as install.sh."
    cp -f "$SCRIPT_DIR/bot.py" "$BOT_PATH"
    chmod 700 "$BOT_PATH"
    log "Installed bot.py -> $BOT_PATH"
}

validate_source(){
    log "Running Python syntax check..."
    "$VENV_PATH/bin/python" -W error::SyntaxWarning -m py_compile "$BOT_PATH"

    log "Running duplicate Discord command/alias audit..."
    "$VENV_PATH/bin/python" - "$BOT_PATH" <<'PY'
import ast,sys
from collections import defaultdict
p=sys.argv[1]
t=ast.parse(open(p,encoding='utf-8').read())
d=defaultdict(list)
for n in ast.walk(t):
    if not isinstance(n,(ast.FunctionDef,ast.AsyncFunctionDef)): continue
    for dec in n.decorator_list:
        if not isinstance(dec,ast.Call) or not isinstance(dec.func,ast.Attribute): continue
        if dec.func.attr not in ('command','hybrid_command','group','hybrid_group'): continue
        name=n.name; aliases=[]
        for kw in dec.keywords:
            if kw.arg=='name' and isinstance(kw.value,ast.Constant) and isinstance(kw.value.value,str): name=kw.value.value
            elif kw.arg=='aliases' and isinstance(kw.value,(ast.List,ast.Tuple,ast.Set)):
                aliases += [x.value for x in kw.value.elts if isinstance(x,ast.Constant) and isinstance(x.value,str)]
        for x in [name,*aliases]: d[x].append((n.name,n.lineno))
bad={k:v for k,v in d.items() if len(v)>1}
if bad:
    for k,v in sorted(bad.items()): print(f'DUPLICATE: {k} -> {v}')
    raise SystemExit(2)
print(f'Command/alias audit passed: {len(d)} unique names.')
PY
}

create_service(){
    cat > /etc/systemd/system/$SERVICE_NAME <<EOF
[Unit]
Description=AxionHost Discord VPS Manager
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
WorkingDirectory=/root
Environment=PYTHONUNBUFFERED=1
EnvironmentFile=$ENV_PATH
ExecStart=$VENV_PATH/bin/python /root/bot.py
Restart=always
RestartSec=5
TimeoutStartSec=60
TimeoutStopSec=30
LimitNOFILE=1048576
LimitNPROC=65535
TasksMax=8192
OOMScoreAdjust=-200

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable "$SERVICE_NAME"
}

configure_system(){
    mkdir -p /var/lib/rgnodes /var/lib/rgnodes-vps /opt/axionhost
    chmod 755 /var/lib/rgnodes /var/lib/rgnodes-vps

    cat > /etc/sysctl.d/99-axionhost.conf <<'EOF'
fs.file-max=4194304
fs.inotify.max_user_instances=8192
fs.inotify.max_user_watches=1048576
fs.inotify.max_queued_events=65536
EOF
    sysctl --system >/dev/null 2>&1 || true

    systemctl enable --now libvirtd 2>/dev/null || true
    systemctl enable --now ssh 2>/dev/null || true

    if getent group lxd >/dev/null 2>&1; then
        usermod -aG lxd root || true
    fi
    if getent group libvirt >/dev/null 2>&1; then
        usermod -aG libvirt root || true
    fi
    if getent group kvm >/dev/null 2>&1; then
        usermod -aG kvm root || true
    fi
}

final_verify(){
    log "Restarting $SERVICE_NAME..."
    systemctl restart "$SERVICE_NAME"
    sleep 8

    echo
    echo -e "${WHT}========== AXIONHOST FINAL CHECK ==========${NC}"
    echo -n "Service: "; systemctl is-active "$SERVICE_NAME" || true
    echo -n "Enabled: "; systemctl is-enabled "$SERVICE_NAME" || true
    echo -n "Python:  "; "$VENV_PATH/bin/python" --version
    echo -n "LXC:    "; command -v lxc || true
    echo -n "KVM:    "; [[ -e /dev/kvm ]] && echo "/dev/kvm OK" || echo "/dev/kvm unavailable (LXC still works)"
    echo -n "Virsh:  "; command -v virsh || true
    echo -n "Prefix: "; grep '^BOT_PREFIX=' "$ENV_PATH" | cut -d= -f2-
    echo -n "Guild:  "; grep '^GUILD_ID=' "$ENV_PATH" | cut -d= -f2-

    echo
    echo "----- Recent service log -----"
    journalctl -u "$SERVICE_NAME" --since '20 seconds ago' --no-pager | tail -80 || true

    if ! systemctl is-active --quiet "$SERVICE_NAME"; then
        echo
        echo "----- Full recent error log -----"
        journalctl -u "$SERVICE_NAME" -n 150 --no-pager || true
        die "AxionHost service did not remain active."
    fi

    log "Installation and source checks completed."
}

main(){
    need_root
    echo -e "${CYN}AxionHost — VPS Bot Installer / Updater${NC}"
    echo
    backup_existing
    apt_install
    install_lxd
    install_python
    deploy_bot
    configure_env
    configure_system
    validate_source
    create_service
    final_verify
}

main "$@"
