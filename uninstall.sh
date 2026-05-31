#!/bin/bash
# ============================================================
#  linux-backup-telegram — uninstaller
#  Stops the bot, removes scripts, cron, and systemd unit.
#  Config, secrets, logs, and existing backups are preserved
#  unless you opt-in to remove them.
# ============================================================
set -u

if [ "$EUID" -ne 0 ]; then
  echo "Run as root: sudo bash $0" >&2; exit 1
fi

c_green=$'\e[32m'; c_yellow=$'\e[33m'; c_reset=$'\e[0m'
info() { echo "${c_green}[*]${c_reset} $*"; }
warn() { echo "${c_yellow}[!]${c_reset} $*"; }

info "Stopping and disabling backup-bot.service..."
systemctl disable --now backup-bot.service 2>/dev/null || true
rm -f /etc/systemd/system/backup-bot.service
systemctl daemon-reload

info "Removing scripts..."
rm -f /usr/local/bin/backup.sh /usr/local/bin/backup-bot.sh

info "Removing cron schedule..."
rm -f /etc/cron.d/linux-backup-telegram

info "Removing bot state..."
rm -rf /var/lib/backup-bot

read -r -p "    Also remove config (/etc/backup/backup.conf) and passphrase (/etc/backup.secret)? (y/N): " yn
if [[ "$yn" =~ ^[Yy] ]]; then
  rm -f /etc/backup/backup.conf /etc/backup.secret
  rmdir /etc/backup 2>/dev/null || true
  warn "Config and passphrase removed — your old encrypted backups can no longer be opened."
else
  info "Config and passphrase preserved."
fi

read -r -p "    Also remove logs (/var/log/backup.log, backup-bot.log, backup-audit.log)? (y/N): " yn
if [[ "$yn" =~ ^[Yy] ]]; then
  rm -f /var/log/backup.log /var/log/backup-bot.log /var/log/backup-audit.log
  info "Logs removed."
else
  info "Logs preserved."
fi

read -r -p "    Also remove local backup directory (/var/backups/auto)? (y/N): " yn
if [[ "$yn" =~ ^[Yy] ]]; then
  rm -rf /var/backups/auto
  warn "Local backups removed."
else
  info "Local backups preserved."
fi

echo
info "Uninstall complete."
