#!/bin/bash
# ============================================================
#  linux-backup-telegram — interactive installer
#
#  Run as root:  sudo bash install.sh
#  Re-running is safe; it will overwrite the scripts and the
#  systemd unit, but prompt before overwriting the config.
# ============================================================
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")" && pwd)"
BIN_DIR="/usr/local/bin"
CONFIG_DIR="/etc/backup"
CONFIG_FILE="$CONFIG_DIR/backup.conf"
SECRET_FILE_DEFAULT="/etc/backup.secret"
SYSTEMD_DIR="/etc/systemd/system"
CRON_FILE="/etc/cron.d/linux-backup-telegram"
LOG_FILE="/var/log/backup.log"
BOT_LOG="/var/log/backup-bot.log"
AUDIT_LOG="/var/log/backup-audit.log"
BACKUP_DIR_DEFAULT="/var/backups/auto"

c_green=$'\e[32m'; c_yellow=$'\e[33m'; c_red=$'\e[31m'; c_bold=$'\e[1m'; c_dim=$'\e[2m'; c_reset=$'\e[0m'
info()  { echo "${c_green}[*]${c_reset} $*"; }
warn()  { echo "${c_yellow}[!]${c_reset} $*"; }
err()   { echo "${c_red}[x]${c_reset} $*" >&2; }
ask()   { local prompt="$1" default="${2:-}" var; if [ -n "$default" ]; then read -r -p "    $prompt [${c_dim}$default${c_reset}]: " var; echo "${var:-$default}"; else read -r -p "    $prompt: " var; echo "$var"; fi; }
ask_secret() { local prompt="$1" var; read -r -s -p "    $prompt: " var; echo >&2; echo "$var"; }
ask_yn()    { local prompt="$1" default="${2:-y}" var; read -r -p "    $prompt (y/n) [${c_dim}$default${c_reset}]: " var; var="${var:-$default}"; [[ "$var" =~ ^[Yy] ]]; }

# ── Pre-flight ──────────────────────────────────────────────
if [ "$EUID" -ne 0 ]; then
  err "Run as root: sudo bash $0"; exit 1
fi

echo "${c_bold}╔══════════════════════════════════════════════════════════╗${c_reset}"
echo "${c_bold}║   linux-backup-telegram — interactive installer          ║${c_reset}"
echo "${c_bold}╚══════════════════════════════════════════════════════════╝${c_reset}"
echo

info "Checking required tools..."
missing=()
for cmd in bash curl openssl tar gzip jq find sed awk; do
  command -v "$cmd" >/dev/null || missing+=("$cmd")
done
if [ "${#missing[@]}" -gt 0 ]; then
  err "Missing tools: ${missing[*]}"
  warn "Install with: apt-get install -y ${missing[*]}"
  exit 1
fi
command -v docker >/dev/null   || warn "docker not found (only needed for Docker-based DBs)"
command -v mysqldump >/dev/null || warn "mysqldump not found (only needed for host-based MySQL)"
command -v pg_dump >/dev/null   || warn "pg_dump not found (only needed for host-based PostgreSQL)"

# ── Existing config? ────────────────────────────────────────
if [ -f "$CONFIG_FILE" ]; then
  warn "Existing config found at $CONFIG_FILE"
  if ! ask_yn "Reuse existing config (recommended) and just refresh scripts/service?" "y"; then
    cp "$CONFIG_FILE" "${CONFIG_FILE}.bak.$(date +%s)"
    info "Backed up old config; will prompt for new values."
    GENERATE_CONFIG=1
  else
    GENERATE_CONFIG=0
  fi
else
  GENERATE_CONFIG=1
fi

# ── Collect config ──────────────────────────────────────────
if [ "$GENERATE_CONFIG" -eq 1 ]; then
  echo
  info "Step 1/6 — Telegram"
  TELEGRAM_BOT_TOKEN=$(ask "Bot token (from @BotFather)")
  echo "    Open @userinfobot in Telegram to find your chat ID."
  raw_ids=$(ask "Authorized chat IDs (comma- or space-separated)")
  CHAT_IDS_ARR=()
  for id in ${raw_ids//,/ }; do CHAT_IDS_ARR+=("$id"); done

  echo
  info "Step 2/6 — Encryption"
  SECRET_FILE=$(ask "Path to passphrase file" "$SECRET_FILE_DEFAULT")
  if [ -f "$SECRET_FILE" ]; then
    info "Existing passphrase file found — reusing."
  elif ask_yn "Generate a random 32-byte passphrase?" "y"; then
    openssl rand -base64 32 > "$SECRET_FILE"
    info "Generated passphrase at $SECRET_FILE"
    warn "IMPORTANT: copy this passphrase to a password manager NOW:"
    echo "    $(cat "$SECRET_FILE")"
    echo "    Without it, your encrypted backups cannot be opened."
  else
    pw=$(ask_secret "Passphrase")
    printf '%s' "$pw" > "$SECRET_FILE"
  fi
  chmod 600 "$SECRET_FILE"; chown root:root "$SECRET_FILE"

  echo
  info "Step 3/6 — Storage"
  BACKUP_DIR=$(ask "Local staging directory" "$BACKUP_DIR_DEFAULT")
  RETENTION_DAYS=$(ask "Local retention in days" "30")

  echo
  info "Step 4/6 — Databases"
  DOCKER_MYSQL=()
  HOST_MYSQL=()
  DOCKER_PG=()
  HOST_PG=()
  if ask_yn "Add MySQL database(s) running in Docker?" "n"; then
    while :; do
      c=$(ask "  Container name")
      u=$(ask "  MySQL user (must have privileges INSIDE container)")
      p=$(ask_secret "  Password")
      d=$(ask "  Database name")
      DOCKER_MYSQL+=("$c:$u:$p:$d")
      ask_yn "Add another MySQL (Docker)?" "n" || break
    done
  fi
  if ask_yn "Add MySQL database(s) running on the host?" "n"; then
    while :; do
      h=$(ask "  Host" "127.0.0.1"); pt=$(ask "  Port" "3306")
      u=$(ask "  User"); p=$(ask_secret "  Password"); d=$(ask "  Database")
      HOST_MYSQL+=("$h:$pt:$u:$p:$d")
      ask_yn "Add another MySQL (host)?" "n" || break
    done
  fi
  if ask_yn "Add PostgreSQL database(s) in Docker?" "n"; then
    while :; do
      c=$(ask "  Container name"); u=$(ask "  User"); p=$(ask_secret "  Password"); d=$(ask "  Database")
      DOCKER_PG+=("$c:$u:$p:$d")
      ask_yn "Add another PG (Docker)?" "n" || break
    done
  fi
  if ask_yn "Add PostgreSQL database(s) on the host?" "n"; then
    while :; do
      h=$(ask "  Host" "127.0.0.1"); pt=$(ask "  Port" "5432")
      u=$(ask "  User"); p=$(ask_secret "  Password"); d=$(ask "  Database")
      HOST_PG+=("$h:$pt:$u:$p:$d")
      ask_yn "Add another PG (host)?" "n" || break
    done
  fi

  echo
  info "Step 5/6 — Codebase directories"
  CODEBASE=()
  if ask_yn "Add code/app directories to back up?" "y"; then
    while :; do
      d=$(ask "  Path")
      if [ -d "$d" ]; then
        CODEBASE+=("$d")
      else
        warn "Directory does not exist — added anyway (will be skipped if still missing at backup time)"
        CODEBASE+=("$d")
      fi
      ask_yn "Add another directory?" "n" || break
    done
  fi

  echo
  info "Step 6/6 — Schedule"
  BACKUP_SCHEDULE=$(ask "Cron schedule" "0 2 */3 * *")

  # ── Render config file ─────────────────────────────────────
  mkdir -p "$CONFIG_DIR"
  {
    echo "# Generated by install.sh on $(date)"
    echo
    echo 'TELEGRAM_BOT_TOKEN="'"$TELEGRAM_BOT_TOKEN"'"'
    echo 'TELEGRAM_CHAT_IDS=('
    for id in "${CHAT_IDS_ARR[@]}"; do echo '  "'"$id"'"'; done
    echo ')'
    echo
    echo 'ENCRYPTION_PASS_FILE="'"$SECRET_FILE"'"'
    echo
    echo 'BACKUP_DIR="'"$BACKUP_DIR"'"'
    echo "RETENTION_DAYS=$RETENTION_DAYS"
    echo 'LOG_FILE="'"$LOG_FILE"'"'
    echo 'AUDIT_LOG="'"$AUDIT_LOG"'"'
    echo 'TG_SPLIT_BYTES=$((50 * 1024 * 1024))'
    echo 'TG_PART_SIZE="45m"'
    echo
    echo 'DOCKER_MYSQL_DATABASES=('
    for e in "${DOCKER_MYSQL[@]}"; do echo '  "'"$e"'"'; done
    echo ')'
    echo 'HOST_MYSQL_DATABASES=('
    for e in "${HOST_MYSQL[@]}"; do echo '  "'"$e"'"'; done
    echo ')'
    echo 'DOCKER_PG_DATABASES=('
    for e in "${DOCKER_PG[@]}"; do echo '  "'"$e"'"'; done
    echo ')'
    echo 'HOST_PG_DATABASES=('
    for e in "${HOST_PG[@]}"; do echo '  "'"$e"'"'; done
    echo ')'
    echo
    echo 'CODEBASE_DIRS=('
    for d in "${CODEBASE[@]}"; do echo '  "'"$d"'"'; done
    echo ')'
    echo
    echo 'TAR_EXCLUDES=('
    for ex in node_modules .git vendor __pycache__ .venv venv "*.log" .next dist build; do
      echo '  "'"$ex"'"'
    done
    echo ')'
    echo
    echo 'BACKUP_SCHEDULE="'"$BACKUP_SCHEDULE"'"'
  } > "$CONFIG_FILE"
  chmod 600 "$CONFIG_FILE"; chown root:root "$CONFIG_FILE"
  info "Wrote $CONFIG_FILE"
fi

# ── Install scripts ─────────────────────────────────────────
echo
info "Installing scripts to $BIN_DIR..."
install -o root -g root -m 700 "$REPO_DIR/scripts/backup.sh"     "$BIN_DIR/backup.sh"
install -o root -g root -m 700 "$REPO_DIR/scripts/backup-bot.sh" "$BIN_DIR/backup-bot.sh"
bash -n "$BIN_DIR/backup.sh"     && info "backup.sh syntax OK"
bash -n "$BIN_DIR/backup-bot.sh" && info "backup-bot.sh syntax OK"

# ── Logs ────────────────────────────────────────────────────
for f in "$LOG_FILE" "$BOT_LOG" "$AUDIT_LOG"; do
  touch "$f"; chmod 664 "$f"
done

# ── Cron ────────────────────────────────────────────────────
# shellcheck disable=SC1090
source "$CONFIG_FILE"
echo
info "Installing cron schedule: $BACKUP_SCHEDULE"
cat > "$CRON_FILE" <<EOF
# linux-backup-telegram — automatic backups
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
$BACKUP_SCHEDULE root /usr/local/bin/backup.sh >> $LOG_FILE 2>&1
EOF
chmod 644 "$CRON_FILE"; chown root:root "$CRON_FILE"

# ── Systemd ─────────────────────────────────────────────────
echo
info "Installing systemd service..."
install -o root -g root -m 644 "$REPO_DIR/systemd/backup-bot.service" "$SYSTEMD_DIR/backup-bot.service"
systemctl daemon-reload
systemctl enable --now backup-bot.service
sleep 1
systemctl is-active --quiet backup-bot.service \
  && info "backup-bot.service is active" \
  || { err "backup-bot.service failed to start — check: journalctl -u backup-bot -n 50"; exit 1; }

# ── Send menu to chats ──────────────────────────────────────
echo
info "Pushing menu keyboard to authorized chats..."
KB='{"keyboard":[[{"text":"🔄 Run Backup"},{"text":"📊 Status"}],[{"text":"📦 List backups"},{"text":"💾 Disk health"}],[{"text":"📋 Last log"},{"text":"🎯 Backup one item"}],[{"text":"🩺 Health check"},{"text":"⏸️ Pause/Resume"}]],"resize_keyboard":true,"is_persistent":true}'
for cid in "${TELEGRAM_CHAT_IDS[@]}"; do
  curl -s -X POST "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
    -d chat_id="$cid" \
    -d parse_mode="Markdown" \
    --data-urlencode "text=🤖 *Backup bot installed and running.*" \
    --data-urlencode "reply_markup=$KB" \
    | jq -r '"  chat \(.result.chat.id // "?"): ok=\(.ok)"'
done

echo
echo "${c_bold}${c_green}✓ Installation complete.${c_reset}"
echo
echo "Next steps:"
echo "  - Test a manual backup:        sudo /usr/local/bin/backup.sh --health"
echo "  - View the bot service:        sudo systemctl status backup-bot"
echo "  - Tap '🩺 Health check' in Telegram to verify end-to-end."
echo "  - Edit config later:           sudo nano $CONFIG_FILE  (then sudo systemctl restart backup-bot)"
echo "  - Uninstall:                   sudo bash $REPO_DIR/uninstall.sh"
