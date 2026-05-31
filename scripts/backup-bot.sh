#!/bin/bash
# ============================================================
#  linux-backup-telegram — Telegram bot listener
#  Persistent menu with on-demand controls.
# ============================================================
set -u

CONFIG_FILE="${BACKUP_CONFIG:-/etc/backup/backup.conf}"
if [ ! -r "$CONFIG_FILE" ]; then
  echo "FATAL: config file not readable: $CONFIG_FILE" >&2
  exit 1
fi
# shellcheck disable=SC1090
source "$CONFIG_FILE"

BACKUP_SCRIPT="${BACKUP_SCRIPT:-/usr/local/bin/backup.sh}"
STATE_DIR="${STATE_DIR:-/var/lib/backup-bot}"
OFFSET_FILE="$STATE_DIR/offset"
CRON_FILE="${CRON_FILE:-/etc/cron.d/linux-backup-telegram}"
API="https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}"

mkdir -p "$STATE_DIR"
[ -f "$OFFSET_FILE" ] || echo 0 > "$OFFSET_FILE"
touch "$AUDIT_LOG" 2>/dev/null || true

log() { echo "[$(date '+%F %T')] $*"; }

audit() {
  echo "[$(date '+%F %T')] chat_id=$1 action=$2 detail=${3:-}" >> "$AUDIT_LOG"
}

is_authorized() {
  local cid="$1"
  for a in "${TELEGRAM_CHAT_IDS[@]}"; do
    [ "$cid" = "$a" ] && return 0
  done
  return 1
}

is_backup_running() {
  pgrep -fx "bash $BACKUP_SCRIPT" >/dev/null \
    || pgrep -fx "bash $BACKUP_SCRIPT --only.*" >/dev/null \
    || pgrep -f "$BACKUP_SCRIPT --only" >/dev/null
}

# ── Telegram API helpers ────────────────────────────────────
tg_send() {
  local chat_id="$1" text="$2" extra="${3:-}"
  local args=(-d chat_id="$chat_id" -d parse_mode="Markdown" --data-urlencode "text=$text")
  [ -n "$extra" ] && args+=(--data-urlencode "reply_markup=$extra")
  curl -s -X POST "$API/sendMessage" "${args[@]}" >/dev/null
}

tg_answer_cb() {
  local cb_id="$1" text="${2:-}"
  curl -s -X POST "$API/answerCallbackQuery" \
    -d callback_query_id="$cb_id" \
    --data-urlencode "text=$text" >/dev/null
}

main_keyboard() {
  cat <<'JSON'
{"keyboard":[
  [{"text":"🔄 Run Backup"},{"text":"📊 Status"}],
  [{"text":"📦 List backups"},{"text":"💾 Disk health"}],
  [{"text":"📋 Last log"},{"text":"🎯 Backup one item"}],
  [{"text":"🩺 Health check"},{"text":"⏸️ Pause/Resume"}]
],"resize_keyboard":true,"is_persistent":true}
JSON
}

# ── Feature: send main menu ────────────────────────────────
cmd_menu() {
  local chat_id="$1"
  tg_send "$chat_id" "🤖 *Menu ready*

Tap a button to control your backups." "$(main_keyboard)"
}

# ── Feature: Run full backup ────────────────────────────────
cmd_run_backup() {
  local chat_id="$1"
  if is_backup_running; then
    tg_send "$chat_id" "⚠️ A backup is already running — wait for it to finish."
    return
  fi
  tg_send "$chat_id" "🚀 Backup started (triggered manually). You'll get the files when it finishes."
  audit "$chat_id" "run_backup" "full"
  setsid bash "$BACKUP_SCRIPT" </dev/null >/dev/null 2>&1 &
  disown
}

# ── Feature: Status ─────────────────────────────────────────
cmd_status() {
  local chat_id="$1"
  if is_backup_running; then
    local recent; recent=$(tail -5 "$LOG_FILE" 2>/dev/null | sed 's/`/'\''/g')
    tg_send "$chat_id" "⏳ Backup currently *running*.

Last log lines:
\`\`\`
$recent
\`\`\`"
    return
  fi
  local last_start last_end
  last_start=$(grep '══════ Backup started' "$LOG_FILE" 2>/dev/null | tail -1)
  last_end=$(grep '══════ Backup finished' "$LOG_FILE" 2>/dev/null | tail -1)
  tg_send "$chat_id" "💤 Idle.

Last run:
\`\`\`
${last_start:-(none)}
${last_end:-(in progress or not finished)}
\`\`\`"
}

# ── Feature: List backups ───────────────────────────────────
cmd_list_backups() {
  local chat_id="$1"
  if [ ! -d "$BACKUP_DIR" ]; then
    tg_send "$chat_id" "📦 No backups yet — \`$BACKUP_DIR\` does not exist."
    return
  fi
  local entries
  entries=$(find "$BACKUP_DIR" -maxdepth 1 -mindepth 1 -type d -printf '%f\n' 2>/dev/null \
    | sort -r | head -10)
  if [ -z "$entries" ]; then
    tg_send "$chat_id" "📦 No backups found in \`$BACKUP_DIR\`."
    return
  fi
  local out="📦 *Recent backups* (newest first):
\`\`\`"
  while IFS= read -r d; do
    local size files
    size=$(du -sh "$BACKUP_DIR/$d" 2>/dev/null | cut -f1)
    files=$(find "$BACKUP_DIR/$d" -type f 2>/dev/null | wc -l)
    out+=$'\n'"$d  $size  ($files files)"
  done <<<"$entries"
  out+=$'\n'"\`\`\`"
  tg_send "$chat_id" "$out"
}

# ── Feature: Disk health ────────────────────────────────────
cmd_disk() {
  local chat_id="$1"
  local df_line backup_size
  df_line=$(df -h "$BACKUP_DIR" 2>/dev/null | tail -1)
  backup_size=$(du -sh "$BACKUP_DIR" 2>/dev/null | cut -f1)
  tg_send "$chat_id" "💾 *Disk health*
\`\`\`
$df_line
\`\`\`
Backup directory size: \`${backup_size:-unknown}\`"
}

# ── Feature: Last log ───────────────────────────────────────
cmd_log() {
  local chat_id="$1"
  if [ ! -r "$LOG_FILE" ]; then
    tg_send "$chat_id" "📋 Log file unreadable: \`$LOG_FILE\`"
    return
  fi
  local tail_text
  tail_text=$(tail -30 "$LOG_FILE" 2>/dev/null | sed 's/`/'\''/g')
  tg_send "$chat_id" "📋 *Last 30 log lines:*
\`\`\`
$tail_text
\`\`\`"
}

# ── Feature: Backup one item — show inline keyboard ─────────
cmd_pick_item() {
  local chat_id="$1"
  local rows=()
  for entry in "${DOCKER_MYSQL_DATABASES[@]:-}" "${HOST_MYSQL_DATABASES[@]:-}"; do
    [ -z "$entry" ] && continue
    local d; d=$(echo "$entry" | awk -F: '{print $NF}')
    rows+=("[{\"text\":\"🗄️ MySQL: $d\",\"callback_data\":\"only|mysql|$d\"}]")
  done
  for entry in "${DOCKER_PG_DATABASES[@]:-}" "${HOST_PG_DATABASES[@]:-}"; do
    [ -z "$entry" ] && continue
    local d; d=$(echo "$entry" | awk -F: '{print $NF}')
    rows+=("[{\"text\":\"🐘 PG: $d\",\"callback_data\":\"only|pg|$d\"}]")
  done
  for dir in "${CODEBASE_DIRS[@]:-}"; do
    [ -z "$dir" ] && continue
    rows+=("[{\"text\":\"💻 Code: $(basename "$dir")\",\"callback_data\":\"only|code|$dir\"}]")
  done
  if [ "${#rows[@]}" -eq 0 ]; then
    tg_send "$chat_id" "🎯 No backup items configured."
    return
  fi
  local joined; joined=$(IFS=,; echo "${rows[*]}")
  local kb="{\"inline_keyboard\":[$joined]}"
  tg_send "$chat_id" "🎯 *Pick an item to back up:*" "$kb"
}

# ── Feature: Health check ───────────────────────────────────
cmd_health() {
  local chat_id="$1"
  tg_send "$chat_id" "🩺 Running health check..."
  audit "$chat_id" "health" ""
  local out
  out=$(bash "$BACKUP_SCRIPT" --health 2>&1 | sed 's/`/'\''/g' | tail -40)
  tg_send "$chat_id" "🩺 *Health check result:*
\`\`\`
$out
\`\`\`"
}

# ── Feature: Pause / resume schedule ────────────────────────
schedule_state() {
  if [ ! -f "$CRON_FILE" ]; then echo "missing"; return; fi
  if grep -qE '^[^#].*backup\.sh' "$CRON_FILE"; then echo "active"; else echo "paused"; fi
}

cmd_toggle_schedule() {
  local chat_id="$1"
  local state; state=$(schedule_state)
  case "$state" in
    missing)
      tg_send "$chat_id" "⚠️ Schedule file not found: \`$CRON_FILE\`. Run \`install.sh\` to (re)install."
      ;;
    active)
      sed -i -E 's|^([^#].*backup\.sh)|# PAUSED \1|' "$CRON_FILE"
      tg_send "$chat_id" "⏸️ Schedule *paused*. The cron job will not fire until you resume."
      audit "$chat_id" "pause_schedule" ""
      ;;
    paused)
      sed -i -E 's|^# PAUSED (.*backup\.sh)|\1|' "$CRON_FILE"
      tg_send "$chat_id" "▶️ Schedule *resumed*."
      audit "$chat_id" "resume_schedule" ""
      ;;
  esac
}

# ── Trigger single-item backup ──────────────────────────────
trigger_only() {
  local chat_id="$1" type="$2" name="$3"
  if is_backup_running; then
    tg_send "$chat_id" "⚠️ A backup is already running — try again after it finishes."
    return
  fi
  tg_send "$chat_id" "🚀 Single-item backup started: \`$type:$name\`"
  audit "$chat_id" "run_backup" "only $type:$name"
  setsid bash "$BACKUP_SCRIPT" --only "$type:$name" </dev/null >/dev/null 2>&1 &
  disown
}

# ── Dispatchers ─────────────────────────────────────────────
handle_message() {
  local upd="$1"
  local chat_id text
  chat_id=$(jq -r '.message.chat.id // empty' <<<"$upd")
  text=$(jq -r '.message.text // empty' <<<"$upd")
  [ -z "$chat_id" ] && return

  if ! is_authorized "$chat_id"; then
    log "rejected chat_id=$chat_id text=$text"
    tg_send "$chat_id" "🚫 Unauthorized."
    return
  fi

  log "chat_id=$chat_id text=$text"
  case "$text" in
    "/start"|"/menu")             cmd_menu "$chat_id" ;;
    "🔄 Run Backup"|"/backup")    cmd_run_backup "$chat_id" ;;
    "📊 Status"|"/status")        cmd_status "$chat_id" ;;
    "📦 List backups"|"/list")    cmd_list_backups "$chat_id" ;;
    "💾 Disk health"|"/disk")     cmd_disk "$chat_id" ;;
    "📋 Last log"|"/log")         cmd_log "$chat_id" ;;
    "🎯 Backup one item"|"/only") cmd_pick_item "$chat_id" ;;
    "🩺 Health check"|"/health")  cmd_health "$chat_id" ;;
    "⏸️ Pause/Resume"|"/schedule") cmd_toggle_schedule "$chat_id" ;;
    *) ;;
  esac
}

handle_callback() {
  local cb="$1"
  local chat_id data cb_id
  chat_id=$(jq -r '.callback_query.message.chat.id // empty' <<<"$cb")
  data=$(jq -r '.callback_query.data // empty' <<<"$cb")
  cb_id=$(jq -r '.callback_query.id // empty' <<<"$cb")
  [ -z "$chat_id" ] && return

  if ! is_authorized "$chat_id"; then
    tg_answer_cb "$cb_id" "Unauthorized"
    return
  fi
  tg_answer_cb "$cb_id" ""

  log "chat_id=$chat_id callback=$data"
  case "$data" in
    only\|*)
      local rest="${data#only|}"
      local type="${rest%%|*}"
      local name="${rest#*|}"
      trigger_only "$chat_id" "$type" "$name"
      ;;
    *) ;;
  esac
}

handle_update() {
  local upd="$1"
  if [ "$(jq -r '.callback_query // empty' <<<"$upd")" != "" ]; then
    handle_callback "$upd"
  elif [ "$(jq -r '.message // empty' <<<"$upd")" != "" ]; then
    handle_message "$upd"
  fi
}

# ── Main loop ───────────────────────────────────────────────
log "bot starting (offset=$(cat "$OFFSET_FILE"))"
while :; do
  offset=$(cat "$OFFSET_FILE")
  resp=$(curl -s --max-time 60 "$API/getUpdates?offset=$offset&timeout=30")
  if [ -z "$resp" ] || [ "$(jq -r '.ok // false' <<<"$resp")" != "true" ]; then
    log "poll failed; sleeping 5s"; sleep 5; continue
  fi
  count=$(jq '.result | length' <<<"$resp")
  [ "$count" -eq 0 ] && continue
  for i in $(seq 0 $((count-1))); do
    upd=$(jq -c ".result[$i]" <<<"$resp")
    upd_id=$(jq -r '.update_id' <<<"$upd")
    handle_update "$upd"
    echo "$((upd_id+1))" > "$OFFSET_FILE"
  done
done
