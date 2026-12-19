# AxionHost VPS Bot — Full Package

AxionHost Discord VPS management bot for LXC/LXD and the KVM/libvirt functions included in the supplied `bot.py`.

## Package files

- `bot.py` — complete bot source, preserved from the latest source file supplied in this conversation.
- `install.sh` — Ubuntu/Debian installer, updater and systemd service manager.
- `requirements.txt` — Python dependencies.

## Supported host

- Ubuntu or Debian with root access.
- LXD/LXC (or Incus where supported by the bot) for containers.
- KVM/libvirt functions require `/dev/kvm` and host virtualization support. They will not work on providers that do not expose KVM.
- Internet access for Python packages, Discord API and image downloads.

## Install

Upload all three files into the same directory on the VPS, then run:

```bash
cd /path/to/Vps-deploy-bot-v2
chmod +x install.sh
sudo ./install.sh
```

Choose **1) Install / Update**. The installer asks for:
1. Discord bot token (input is hidden; Enter keeps the saved token).
2. Main admin Discord user ID.
3. Guild ID (defaults to the configured AxionHost guild).
4. Command prefix (defaults to `$`).
5. Bot display name and developer label.
6. Optional VPS user role ID (blank keeps the bot's built-in default).

The installer saves secrets in `/root/.env` with mode `600`. Existing unrelated `.env` settings are preserved. Existing bot, env and `/root/vps.db` are backed up under `/var/backups/axionhost/` before an update.

## LXD install behaviour and safety

The installer detects an existing LXD installation and checks the LXD API with bounded retries. If the API is not responding, it attempts a daemon restart and prints diagnostics if it still fails. It does **not** run `lxd init` while the API is unavailable.

If LXD responds but has no storage pool and no instances, the installer runs `lxd init --auto` for first-time setup. If existing pools are detected, it leaves them untouched. If instances exist but no pool is reported, it stops rather than risk changing the existing setup.

## Service management

```bash
systemctl status bot
systemctl restart bot
systemctl stop bot
systemctl start bot
journalctl -u bot -f
```

You can also run `./install.sh status`, `./install.sh restart`, etc.

## Important

- The bot runs as root because it manages host virtualization resources. Keep the VPS and Discord token secure.
- Never share `/root/.env` or your bot token.
- A running Discord service does not prove that LXD, KVM, SSH access, tunnels, or VPS provisioning work end-to-end. Test those functions on the actual host.
- Do not delete LXD storage pools or run `lxd init` manually unless you have confirmed the host's current storage/network configuration and have backups.
