# linux-backup-telegram

**English** · [فارسی](README.fa.md)

> Self-hosted Linux backups with a Telegram bot front end.
> Encrypted offsite backups in five minutes — no S3, no AWS, no third-party SaaS.

`linux-backup-telegram` is a small set of Bash scripts that back up your databases (MySQL / PostgreSQL, in Docker or on the host) and code directories, encrypt each archive with AES-256, and ship it to a Telegram chat. A companion bot gives you an interactive menu so you can trigger backups, inspect status, and toggle the schedule from your phone.

```
┌──────────────────┐     cron / button     ┌──────────────────┐     encrypted     ┌─────────────┐
│  backup.sh       │  ───────────────────► │  dump + tar + gz │ ─────────────────►│  Telegram   │
│  (config-driven) │                       │  + openssl AES   │   (split if >50M) │  chat / bot │
└──────────────────┘                       └──────────────────┘                   └─────────────┘
        ▲                                                                                │
        │                                                                                │
        │                            taps "🔄 Run Backup"                                │
        └──────────────────  backup-bot.sh (systemd)  ◄──────────────────────────────────┘
```

---

## Features

**Backup engine**
- MySQL & PostgreSQL — Docker (`docker exec`) or host (`mysqldump` / `pg_dump`)
- Codebase / arbitrary directories with sensible `tar` excludes (`node_modules`, `.git`, …)
- AES-256-CBC encryption with PBKDF2 (passphrase stored in a root-owned `/etc/backup.secret`)
- Telegram delivery with automatic split for files >50 MB (Telegram's bot upload limit)
- Local retention with auto-cleanup
- Per-archive verification (decrypt + integrity test) before considering it done
- **Loud failures** — silent pipe failures (`mysqldump 2>/dev/null | gzip` producing 0-byte files) cannot happen; every dump checks both `PIPESTATUS` and non-empty output

**Telegram bot menu**

| Button | What it does |
|---|---|
| 🔄 Run Backup | Trigger a full backup right now |
| 📊 Status | Show whether a backup is running and the last start/finish lines |
| 📦 List backups | Last 10 local snapshots with size and file count |
| 💾 Disk health | `df -h` for the backup mount + total backup directory size |
| 📋 Last log | Tail of `/var/log/backup.log` (last 30 lines) |
| 🎯 Backup one item | Inline keyboard listing each DB and codebase; tap to back up just that one |
| 🩺 Health check | Dry-run: probes every DB, the passphrase, Telegram API, and required tools |
| ⏸️ Pause/Resume | Comments / uncomments the cron line so the schedule pauses for maintenance |

Plus an **audit log** (`/var/log/backup-audit.log`) recording every manual trigger.

---

## Quick install

> Tested on Ubuntu 22.04 / 24.04. Should work on any systemd-based distro with bash 4+.

```bash
# 1. Get the code
git clone https://github.com/YOUR_USER/linux-backup-telegram.git
cd linux-backup-telegram

# 2. Install prerequisites
sudo apt-get install -y bash curl openssl tar gzip jq
# (plus docker / mysql-client / postgresql-client if relevant)

# 3. Run the interactive installer
sudo bash install.sh
```

The installer will:
1. Walk you through Telegram, encryption, storage, DBs, codebases, and schedule
2. Generate a random AES passphrase (or accept yours)
3. Write `/etc/backup/backup.conf` (mode 600, root-owned)
4. Install `backup.sh` and `backup-bot.sh` to `/usr/local/bin/`
5. Install `/etc/cron.d/linux-backup-telegram`
6. Install and start `backup-bot.service` (systemd)
7. Send the menu keyboard to every authorized chat

After installation, open Telegram and tap **🩺 Health check** to verify end-to-end.

---

## Set up your Telegram bot

1. Open [@BotFather](https://t.me/BotFather), send `/newbot`, follow the prompts, copy the token.
2. Open [@userinfobot](https://t.me/userinfobot) to find your numeric chat ID.
3. Send any message to your new bot first (otherwise it can't message you).
4. Paste the token + chat ID into the installer when prompted.

You can authorize multiple chat IDs (e.g. you + a teammate, or you + a group chat).

---

## Files installed

| Path | Purpose |
|---|---|
| `/usr/local/bin/backup.sh` | Main backup script (sources config) |
| `/usr/local/bin/backup-bot.sh` | Telegram bot listener |
| `/etc/backup/backup.conf` | All your settings (root-owned, mode 600) |
| `/etc/backup.secret` | AES passphrase (root-owned, mode 600) |
| `/etc/cron.d/linux-backup-telegram` | Schedule |
| `/etc/systemd/system/backup-bot.service` | Bot systemd unit |
| `/var/backups/auto/` | Local staging (cleaned per retention policy) |
| `/var/lib/backup-bot/offset` | Telegram update offset (so the bot doesn't replay old messages on restart) |
| `/var/log/backup.log` | Backup output |
| `/var/log/backup-bot.log` | Bot output |
| `/var/log/backup-audit.log` | Who triggered manual backups, when |

---

## Configuration

After installation, `/etc/backup/backup.conf` looks like this (excerpt — see [`config/backup.conf.example`](config/backup.conf.example)):

```bash
TELEGRAM_BOT_TOKEN="123456:ABC..."
TELEGRAM_CHAT_IDS=("111111111")

ENCRYPTION_PASS_FILE="/etc/backup.secret"

BACKUP_DIR="/var/backups/auto"
RETENTION_DAYS=30

# Each entry: "container:user:pass:db"  (no external grants needed)
DOCKER_MYSQL_DATABASES=(
  "my-mysql:appuser:appsecret:appdb"
)

# Each entry: "host:port:user:pass:db"
HOST_MYSQL_DATABASES=()
DOCKER_PG_DATABASES=(
  "my-postgres:appuser:appsecret:appdb"
)
HOST_PG_DATABASES=()

CODEBASE_DIRS=(
  "/opt/myapp"
  "/var/www/html"
)

BACKUP_SCHEDULE="0 2 */3 * *"   # every 3 days at 02:00
```

Edit with `sudo nano /etc/backup/backup.conf`, then `sudo systemctl restart backup-bot` to pick up changes.

---

## CLI usage

You can drive `backup.sh` directly without the bot:

```bash
sudo backup.sh                          # full backup
sudo backup.sh --only mysql:appdb       # one MySQL DB
sudo backup.sh --only pg:appdb          # one PostgreSQL DB
sudo backup.sh --only code:/opt/myapp   # one codebase directory
sudo backup.sh --health                 # dry-run health check, no artifacts
```

---

## Restoring a backup

Every artifact ships as `*.sql.gz.enc` (DBs) or `*.tar.gz.enc` (code). Large files arrive as `.partaa`, `.partab`, … — reassemble before decrypting.

```bash
# 1. (If split) reassemble
cat mybackup.sql.gz.enc.parta? > mybackup.sql.gz.enc

# 2. Decrypt + extract
PASS="$(sudo cat /etc/backup.secret)"

# Database
openssl enc -aes-256-cbc -pbkdf2 -iter 100000 -d -pass pass:"$PASS" \
  -in mybackup.sql.gz.enc | gunzip > mybackup.sql

# Code archive
openssl enc -aes-256-cbc -pbkdf2 -iter 100000 -d -pass pass:"$PASS" \
  -in mycode.tar.gz.enc | tar -xzf - -C /tmp/restore/

# 3. Restore the DB
mysql -h 127.0.0.1 -u root -p appdb < mybackup.sql
# or for Postgres:
docker exec -i my-postgres psql -U appuser appdb < mybackup.sql
```

---

## Security notes

- The passphrase file (`/etc/backup.secret`) and the config file (`/etc/backup/backup.conf`) are mode `600`, owned by root.
- All scripts are mode `700`, owned by root.
- The bot only acts on messages from chat IDs listed in `TELEGRAM_CHAT_IDS`. Any other sender gets a `🚫 Unauthorized` reply.
- For maximum safety, **use a read-only database user dedicated to backups** rather than root. For MySQL:
  ```sql
  CREATE USER 'backup'@'%' IDENTIFIED BY 'strong_random_pass';
  GRANT SELECT, SHOW VIEW, EVENT, TRIGGER, LOCK TABLES, RELOAD, REPLICATION CLIENT
    ON *.* TO 'backup'@'%';
  FLUSH PRIVILEGES;
  ```
- The Telegram bot token is a secret — anyone with it can impersonate your bot. Treat it like a password. Rotating: just regenerate via `@BotFather`, update `backup.conf`, `systemctl restart backup-bot`.
- This project sends backups *to* Telegram. Telegram is end-to-end encrypted *only* for Secret Chats; the bot API is not. That's fine for *encrypted* backups (the files are AES-256 ciphertext before they leave your server) but be aware: the *filenames* and *file sizes* are visible to Telegram.

---

## Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| Bot doesn't respond | Service not running | `sudo systemctl status backup-bot` → `journalctl -u backup-bot -n 50` |
| `🚫 Unauthorized` | Chat ID not in `TELEGRAM_CHAT_IDS` | Add it, restart bot |
| Empty DB dumps (0 bytes) | DB user lacks privileges, or container/host unreachable | Run `🩺 Health check` from the bot — it pings each DB |
| Backup never arrives | Telegram file >50 MB and split disabled, or network issue | Check `/var/log/backup.log`; ensure `TG_SPLIT_BYTES`/`TG_PART_SIZE` set |
| Bot stuck on old messages after restart | Stale offset | `sudo systemctl stop backup-bot && echo 0 \| sudo tee /var/lib/backup-bot/offset && sudo systemctl start backup-bot` |

---

## Uninstall

```bash
sudo bash uninstall.sh
```

You'll be asked separately before any of: config, passphrase, logs, or local backups are deleted. The default for each is **preserve**.

---

## Why this exists

Most backup tools either lock you into a cloud vendor (AWS Backup, Backblaze, …) or require a full service installation (Restic, Borg, Duplicati). For small/medium projects on a single VPS, that's often overkill. This project gives you:

- **Zero infrastructure** beyond Telegram (a free, ubiquitous app already on your phone)
- **End-to-end encryption** at rest, with a passphrase only you hold
- **Operational visibility** — a tap on your phone shows "is my backup healthy"
- **Open everything** — Bash you can read in an afternoon; nothing hidden in a binary

If you outgrow it, your archives are plain AES-256-CBC openssl files — portable to any tool.

---

## Contributing

PRs welcome. Things that would be especially useful:
- Optional S3/rclone destination (in addition to Telegram)
- Encrypted archive index file for faster "what's in this backup" queries
- ARM64 testing
- Non-systemd init scripts (runit, OpenRC)

---

## License

MIT — see [LICENSE](LICENSE).
