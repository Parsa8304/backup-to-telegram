#!/bin/bash
# ============================================================
#  linux-backup-telegram — main backup script
#  Backs up databases (MySQL/PostgreSQL, Docker or host) and
#  directories, encrypts with AES-256, and ships to Telegram.
#
#  Usage:
#    backup.sh                          # full backup
#    backup.sh --only mysql:<dbname>    # one MySQL DB
#    backup.sh --only pg:<dbname>       # one PostgreSQL DB
#    backup.sh --only code:<path>       # one codebase directory
#    backup.sh --health                 # dry-run: check reachability,
#                                       #          do not produce artifacts
# ============================================================
set -u

CONFIG_FILE="${BACKUP_CONFIG:-/etc/backup/backup.conf}"
if [ ! -r "$CONFIG_FILE" ]; then
  echo "FATAL: config file not readable: $CONFIG_FILE" >&2
  exit 1
fi
# shellcheck disable=SC1090
source "$CONFIG_FILE"

# ── Parse args ──────────────────────────────────────────────
MODE="full"
ONLY=""
while [ $# -gt 0 ]; do
  case "$1" in
    --only) MODE="only"; ONLY="$2"; shift 2 ;;
    --health) MODE="health"; shift ;;
    -h|--help) sed -n '2,16p' "$0"; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
done

DATE=$(date +"%Y-%m-%d_%H-%M-%S")
HOSTNAME_=$(hostname)
WORK_DIR="$BACKUP_DIR/$DATE"
SUMMARY_FILE="$WORK_DIR/backup_summary.txt"

ENCRYPTION_PASS=$(cat "$ENCRYPTION_PASS_FILE" 2>/dev/null || true)
if [ -z "$ENCRYPTION_PASS" ] && [ "$MODE" != "health" ]; then
  echo "FATAL: cannot read encryption passphrase from $ENCRYPTION_PASS_FILE" >&2
  exit 1
fi

mkdir -p "$WORK_DIR"
exec > >(tee -a "$LOG_FILE") 2>&1

ERRORS=()
log()  { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }
ok()   { log "✓ $*"; }
fail() { log "✗ $*"; ERRORS+=("$*"); }

# ── Helpers ─────────────────────────────────────────────────
encrypt_file() {
  local src="$1"
  local dst="${src}.enc"
  openssl enc -aes-256-cbc -pbkdf2 -iter 100000 \
    -pass pass:"$ENCRYPTION_PASS" -in "$src" -out "$dst" && rm -f "$src"
  echo "$dst"
}

verify_backup() {
  local enc_file="$1"
  local tmp
  tmp=$(mktemp)
  if ! openssl enc -aes-256-cbc -pbkdf2 -iter 100000 -d \
      -pass pass:"$ENCRYPTION_PASS" -in "$enc_file" -out "$tmp" 2>/dev/null; then
    rm -f "$tmp"
    fail "Verify FAILED (decryption error): $(basename "$enc_file")"
    return 1
  fi
  local base; base=$(basename "$enc_file" .enc)
  if   [[ "$base" == *.tar.gz ]]; then tar -tzf "$tmp" >/dev/null 2>&1
  elif [[ "$base" == *.sql.gz ]]; then gunzip -t "$tmp" 2>/dev/null
  fi
  local rc=$?
  rm -f "$tmp"
  if [ $rc -eq 0 ]; then
    ok "Verify OK: $(basename "$enc_file")"
    return 0
  fi
  fail "Verify FAILED (corrupt archive): $(basename "$enc_file")"
  return 1
}

tg_message() {
  local text="$1"
  for cid in "${TELEGRAM_CHAT_IDS[@]}"; do
    curl -s -X POST "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
      -d chat_id="$cid" \
      -d parse_mode="Markdown" \
      --data-urlencode "text=$text" >/dev/null
  done
}

tg_send_file() {
  local file="$1" caption="$2" size
  size=$(stat -c%s "$file" 2>/dev/null || stat -f%z "$file")
  for cid in "${TELEGRAM_CHAT_IDS[@]}"; do
    if [ "$size" -gt "$TG_SPLIT_BYTES" ]; then
      local base; base=$(basename "$file")
      split -b "$TG_PART_SIZE" "$file" "$WORK_DIR/${base}.part"
      local part_num=1
      for part in "$WORK_DIR/${base}.part"*; do
        curl -s -F chat_id="$cid" \
          -F document=@"$part" \
          -F caption="$caption (part $part_num)" \
          "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendDocument" >/dev/null
        ((part_num++))
      done
      rm -f "$WORK_DIR/${base}.part"*
    else
      curl -s -F chat_id="$cid" \
        -F document=@"$file" \
        -F caption="$caption" \
        "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendDocument" >/dev/null
    fi
  done
  ok "Sent to Telegram (${#TELEGRAM_CHAT_IDS[@]} recipients): $(basename "$file")"
}

# ── Health-check mode ───────────────────────────────────────
if [ "$MODE" = "health" ]; then
  log "══════ Health check: $DATE ══════"
  for cmd in curl openssl tar gzip; do
    command -v "$cmd" >/dev/null && ok "tool: $cmd" || fail "missing tool: $cmd"
  done
  [ -r "$ENCRYPTION_PASS_FILE" ] && ok "encryption passphrase readable" || fail "encryption passphrase unreadable: $ENCRYPTION_PASS_FILE"

  # Docker MySQL
  for entry in "${DOCKER_MYSQL_DATABASES[@]:-}"; do
    [ -z "$entry" ] && continue
    IFS=':' read -r c u p d <<<"$entry"
    if docker exec -e MYSQL_PWD="$p" "$c" mysql -u "$u" -e 'SELECT 1' "$d" >/dev/null 2>&1; then
      ok "MySQL reachable (docker): $d"
    else
      fail "MySQL unreachable (docker): $d"
    fi
  done
  # Host MySQL
  for entry in "${HOST_MYSQL_DATABASES[@]:-}"; do
    [ -z "$entry" ] && continue
    IFS=':' read -r h pt u p d <<<"$entry"
    if MYSQL_PWD="$p" mysql -h "$h" -P "$pt" -u "$u" -e 'SELECT 1' "$d" >/dev/null 2>&1; then
      ok "MySQL reachable (host): $d"
    else
      fail "MySQL unreachable (host): $d"
    fi
  done
  # Docker PG
  for entry in "${DOCKER_PG_DATABASES[@]:-}"; do
    [ -z "$entry" ] && continue
    IFS=':' read -r c u p d <<<"$entry"
    if docker exec -e PGPASSWORD="$p" "$c" psql -U "$u" -d "$d" -c 'SELECT 1' >/dev/null 2>&1; then
      ok "PostgreSQL reachable (docker): $d"
    else
      fail "PostgreSQL unreachable (docker): $d"
    fi
  done
  # Host PG
  for entry in "${HOST_PG_DATABASES[@]:-}"; do
    [ -z "$entry" ] && continue
    IFS=':' read -r h pt u p d <<<"$entry"
    if PGPASSWORD="$p" psql -h "$h" -p "$pt" -U "$u" -d "$d" -c 'SELECT 1' >/dev/null 2>&1; then
      ok "PostgreSQL reachable (host): $d"
    else
      fail "PostgreSQL unreachable (host): $d"
    fi
  done
  # Dirs
  for dir in "${CODEBASE_DIRS[@]:-}"; do
    [ -z "$dir" ] && continue
    [ -d "$dir" ] && ok "directory exists: $dir" || fail "directory missing: $dir"
  done
  # Telegram
  if curl -fsS "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/getMe" >/dev/null 2>&1; then
    ok "Telegram API reachable"
  else
    fail "Telegram API unreachable"
  fi

  rmdir "$WORK_DIR" 2>/dev/null
  if [ "${#ERRORS[@]}" -eq 0 ]; then
    log "══════ Health: all OK ══════"
    exit 0
  fi
  log "══════ Health: ${#ERRORS[@]} issue(s) ══════"
  exit 1
fi

# ── Per-item backup functions ──────────────────────────────
do_mysql_docker() {
  local container="$1" user="$2" pass="$3" dbname="$4"
  local dump_file="$WORK_DIR/db_mysql_${dbname}_${DATE}.sql.gz"
  docker exec -e MYSQL_PWD="$pass" "$container" \
    mysqldump -u "$user" --no-tablespaces --single-transaction --routines --triggers \
    "$dbname" 2>>"$LOG_FILE" | gzip > "$dump_file"
  if [ "${PIPESTATUS[0]}" -ne 0 ] || [ ! -s "$dump_file" ]; then
    fail "MySQL dump failed: $dbname"; rm -f "$dump_file"; return 1
  fi
  ok "MySQL dump: $dbname ($(du -h "$dump_file" | cut -f1))"
  local enc; enc=$(encrypt_file "$dump_file")
  verify_backup "$enc"
  tg_send_file "$enc" "🗄️ MySQL: $dbname — $DATE"
}

do_mysql_host() {
  local host="$1" port="$2" user="$3" pass="$4" dbname="$5"
  local dump_file="$WORK_DIR/db_mysql_${dbname}_${DATE}.sql.gz"
  MYSQL_PWD="$pass" mysqldump -h "$host" -P "$port" -u "$user" \
    --no-tablespaces --single-transaction --routines --triggers \
    "$dbname" 2>>"$LOG_FILE" | gzip > "$dump_file"
  if [ "${PIPESTATUS[0]}" -ne 0 ] || [ ! -s "$dump_file" ]; then
    fail "MySQL dump failed: $dbname"; rm -f "$dump_file"; return 1
  fi
  ok "MySQL dump: $dbname ($(du -h "$dump_file" | cut -f1))"
  local enc; enc=$(encrypt_file "$dump_file")
  verify_backup "$enc"
  tg_send_file "$enc" "🗄️ MySQL: $dbname — $DATE"
}

do_pg_docker() {
  local container="$1" user="$2" pass="$3" dbname="$4"
  local dump_file="$WORK_DIR/db_pg_${dbname}_${DATE}.sql.gz"
  docker exec -e PGPASSWORD="$pass" "$container" \
    pg_dump -U "$user" -Fp "$dbname" 2>>"$LOG_FILE" | gzip > "$dump_file"
  if [ "${PIPESTATUS[0]}" -ne 0 ] || [ ! -s "$dump_file" ]; then
    fail "PostgreSQL dump failed: $dbname"; rm -f "$dump_file"; return 1
  fi
  ok "PostgreSQL dump: $dbname ($(du -h "$dump_file" | cut -f1))"
  local enc; enc=$(encrypt_file "$dump_file")
  verify_backup "$enc"
  tg_send_file "$enc" "🗄️ PostgreSQL: $dbname — $DATE"
}

do_pg_host() {
  local host="$1" port="$2" user="$3" pass="$4" dbname="$5"
  local dump_file="$WORK_DIR/db_pg_${dbname}_${DATE}.sql.gz"
  PGPASSWORD="$pass" pg_dump -h "$host" -p "$port" -U "$user" -Fp \
    "$dbname" 2>>"$LOG_FILE" | gzip > "$dump_file"
  if [ "${PIPESTATUS[0]}" -ne 0 ] || [ ! -s "$dump_file" ]; then
    fail "PostgreSQL dump failed: $dbname"; rm -f "$dump_file"; return 1
  fi
  ok "PostgreSQL dump: $dbname ($(du -h "$dump_file" | cut -f1))"
  local enc; enc=$(encrypt_file "$dump_file")
  verify_backup "$enc"
  tg_send_file "$enc" "🗄️ PostgreSQL: $dbname — $DATE"
}

do_code() {
  local dir="$1"
  if [ ! -d "$dir" ]; then
    fail "Code directory missing: $dir"; return 1
  fi
  local safe_name; safe_name=$(echo "$dir" | tr '/' '_' | sed 's/^_//')
  local archive="$WORK_DIR/code_${safe_name}_${DATE}.tar.gz"
  local excludes=()
  for ex in "${TAR_EXCLUDES[@]}"; do
    [ -z "$ex" ] && continue
    excludes+=(--exclude="*/$ex")
  done
  if tar "${excludes[@]}" -czf "$archive" -C "$(dirname "$dir")" "$(basename "$dir")" 2>>"$LOG_FILE"; then
    ok "Code archive: $dir ($(du -h "$archive" | cut -f1))"
  else
    fail "Code archive failed: $dir"; return 1
  fi
  local enc; enc=$(encrypt_file "$archive")
  verify_backup "$enc"
  tg_send_file "$enc" "💻 Code: $safe_name — $DATE"
}

# ── Resolve a database entry by name (used by --only) ───────
find_mysql() {
  local target="$1"
  for entry in "${DOCKER_MYSQL_DATABASES[@]:-}"; do
    [ -z "$entry" ] && continue
    IFS=':' read -r c u p d <<<"$entry"
    [ "$d" = "$target" ] && { do_mysql_docker "$c" "$u" "$p" "$d"; return; }
  done
  for entry in "${HOST_MYSQL_DATABASES[@]:-}"; do
    [ -z "$entry" ] && continue
    IFS=':' read -r h pt u p d <<<"$entry"
    [ "$d" = "$target" ] && { do_mysql_host "$h" "$pt" "$u" "$p" "$d"; return; }
  done
  fail "MySQL database not in config: $target"
}

find_pg() {
  local target="$1"
  for entry in "${DOCKER_PG_DATABASES[@]:-}"; do
    [ -z "$entry" ] && continue
    IFS=':' read -r c u p d <<<"$entry"
    [ "$d" = "$target" ] && { do_pg_docker "$c" "$u" "$p" "$d"; return; }
  done
  for entry in "${HOST_PG_DATABASES[@]:-}"; do
    [ -z "$entry" ] && continue
    IFS=':' read -r h pt u p d <<<"$entry"
    [ "$d" = "$target" ] && { do_pg_host "$h" "$pt" "$u" "$p" "$d"; return; }
  done
  fail "PostgreSQL database not in config: $target"
}

# ════════════════════════════════════════════════════════════
log "══════ Backup started: $DATE (mode=$MODE${ONLY:+ only=$ONLY}) ══════"
tg_message "🔄 *Backup started*
Host: \`$HOSTNAME_\`
Date: \`$DATE\`
Mode: \`$MODE${ONLY:+ ($ONLY)}\`"

if [ "$MODE" = "only" ]; then
  type="${ONLY%%:*}"; name="${ONLY#*:}"
  case "$type" in
    mysql) find_mysql "$name" ;;
    pg)    find_pg "$name" ;;
    code)  do_code "$name" ;;
    *)     fail "Unknown --only type: $type (expected mysql|pg|code)" ;;
  esac
else
  log "── MySQL database backups ──"
  for entry in "${DOCKER_MYSQL_DATABASES[@]:-}"; do
    [ -z "$entry" ] && continue
    IFS=':' read -r c u p d <<<"$entry"; do_mysql_docker "$c" "$u" "$p" "$d"
  done
  for entry in "${HOST_MYSQL_DATABASES[@]:-}"; do
    [ -z "$entry" ] && continue
    IFS=':' read -r h pt u p d <<<"$entry"; do_mysql_host "$h" "$pt" "$u" "$p" "$d"
  done

  log "── PostgreSQL database backups ──"
  for entry in "${DOCKER_PG_DATABASES[@]:-}"; do
    [ -z "$entry" ] && continue
    IFS=':' read -r c u p d <<<"$entry"; do_pg_docker "$c" "$u" "$p" "$d"
  done
  for entry in "${HOST_PG_DATABASES[@]:-}"; do
    [ -z "$entry" ] && continue
    IFS=':' read -r h pt u p d <<<"$entry"; do_pg_host "$h" "$pt" "$u" "$p" "$d"
  done

  log "── Codebase backups ──"
  for dir in "${CODEBASE_DIRS[@]:-}"; do
    [ -z "$dir" ] && continue
    do_code "$dir"
  done

  log "── Cleaning up backups older than $RETENTION_DAYS days ──"
  find "$BACKUP_DIR" -maxdepth 1 -mindepth 1 -type d \
    -mtime "+$RETENTION_DAYS" -exec rm -rf {} + \
    && ok "Old backups cleaned up" \
    || fail "Cleanup encountered an error"
fi

# ── Summary ─────────────────────────────────────────────────
DISK_USED=$(du -sh "$WORK_DIR" 2>/dev/null | cut -f1)
TOTAL_FILES=$(find "$WORK_DIR" -type f 2>/dev/null | wc -l)
{
  echo "Backup Summary — $DATE"
  echo "Host: $HOSTNAME_"
  echo "Mode: $MODE${ONLY:+ ($ONLY)}"
  echo "Total files: $TOTAL_FILES"
  echo "Disk used: $DISK_USED"
  echo ""
  if [ "${#ERRORS[@]}" -eq 0 ]; then
    echo "Status: SUCCESS — no errors"
  else
    echo "Status: COMPLETED WITH ERRORS"
    echo ""
    echo "Errors:"
    for e in "${ERRORS[@]}"; do echo "  - $e"; done
  fi
} > "$SUMMARY_FILE"
cat "$SUMMARY_FILE"

if [ "${#ERRORS[@]}" -eq 0 ]; then
  STATUS_ICON="✅"; STATUS_TEXT="All backups completed and verified"
else
  STATUS_ICON="⚠️"; STATUS_TEXT="Completed with ${#ERRORS[@]} error(s) — check log"
fi
ERROR_LINES=""
if [ "${#ERRORS[@]}" -gt 0 ]; then
  ERROR_LINES=$'\nErrors:'
  for e in "${ERRORS[@]}"; do ERROR_LINES+=$'\n'"• $e"; done
fi
tg_message "${STATUS_ICON} *Backup complete*
Host: \`$HOSTNAME_\`
Date: \`$DATE\`
Mode: \`$MODE${ONLY:+ ($ONLY)}\`
Files: $TOTAL_FILES
Size: $DISK_USED
Status: $STATUS_TEXT${ERROR_LINES}"

log "══════ Backup finished ══════"
[ "${#ERRORS[@]}" -eq 0 ] || exit 1
