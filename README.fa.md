<div dir="rtl">

# linux-backup-telegram

[English](README.md) · **فارسی**

> پشتیبان‌گیری خودمیزبان (Self-hosted) از لینوکس با یک ربات تلگرام به‌عنوان رابط کاربری.
> پشتیبان‌های رمزنگاری‌شدهٔ خارج از سرور در پنج دقیقه — بدون S3، بدون AWS، بدون هیچ سرویس ابری شخص ثالث.

`linux-backup-telegram` مجموعه‌ای کوچک از اسکریپت‌های Bash است که از پایگاه‌های دادهٔ شما (MySQL / PostgreSQL، چه در Docker و چه روی خود سرور) و پوشه‌های کد پشتیبان می‌گیرد، هر آرشیو را با AES-256 رمزنگاری می‌کند و آن را به یک چت تلگرام می‌فرستد. یک ربات همراه نیز منوی تعاملی در اختیارتان می‌گذارد تا بتوانید از روی گوشی پشتیبان‌گیری را اجرا کنید، وضعیت را ببینید و زمان‌بندی را روشن/خاموش کنید.

</div>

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

<div dir="rtl">

---

## امکانات

**موتور پشتیبان‌گیری**
- MySQL و PostgreSQL — چه در Docker (با `docker exec`) و چه روی خود سرور (`mysqldump` / `pg_dump`)
- پوشه‌های کد یا هر دایرکتوری دلخواه، با استثناهای منطقی برای `tar` (مانند `node_modules`، `.git`، …)
- رمزنگاری AES-256-CBC با PBKDF2 (عبارت عبور در فایل ریشه‌مالکیت `/etc/backup.secret` نگهداری می‌شود)
- ارسال به تلگرام با تقسیم خودکار فایل‌های بزرگ‌تر از ۵۰ مگابایت (محدودیت آپلود ربات تلگرام)
- نگهداری محلی با پاک‌سازی خودکار
- بررسی صحت هر آرشیو (رمزگشایی + آزمون یکپارچگی) پیش از اتمام‌شده‌تلقی‌کردن آن
- **خطاهای پرسروصدا** — شکست‌های خاموش در pipe (مثل `mysqldump 2>/dev/null | gzip` که فایل صفر بایتی می‌سازد) رخ نمی‌دهد؛ هر dump هم `PIPESTATUS` و هم خالی‌نبودن خروجی را بررسی می‌کند

**منوی ربات تلگرام**

| دکمه | کاری که انجام می‌دهد |
|---|---|
| 🔄 Run Backup | اجرای کامل پشتیبان‌گیری همین حالا |
| 📊 Status | نمایش اینکه آیا پشتیبان‌گیری در حال اجراست و آخرین خطوط شروع/پایان |
| 📦 List backups | ۱۰ نسخهٔ پشتیبان محلی اخیر همراه با حجم و تعداد فایل |
| 💾 Disk health | خروجی `df -h` برای محل پشتیبان + حجم کل دایرکتوری پشتیبان |
| 📋 Last log | انتهای فایل `/var/log/backup.log` (۳۰ خط آخر) |
| 🎯 Backup one item | کیبورد اینلاین که هر پایگاه داده و پوشهٔ کد را فهرست می‌کند؛ با لمس، فقط از همان مورد پشتیبان بگیرید |
| 🩺 Health check | اجرای آزمایشی: هر پایگاه داده، عبارت عبور، API تلگرام و ابزارهای لازم را بررسی می‌کند |
| ⏸️ Pause/Resume | خط cron را کامنت/آن‌کامنت می‌کند تا زمان‌بندی برای نگهداری متوقف شود |

به‌علاوهٔ یک **لاگ ممیزی** (`/var/log/backup-audit.log`) که هر اجرای دستی را ثبت می‌کند.

---

## نصب سریع

> روی Ubuntu 22.04 / 24.04 آزمایش شده. باید روی هر توزیع مبتنی بر systemd با bash نسخهٔ ۴ به بالا کار کند.

</div>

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

<div dir="rtl">

نصب‌کننده این کارها را انجام می‌دهد:
1. شما را گام‌به‌گام در تلگرام، رمزنگاری، ذخیره‌سازی، پایگاه‌های داده، پوشه‌های کد و زمان‌بندی راهنمایی می‌کند
2. یک عبارت عبور تصادفی AES تولید می‌کند (یا عبارت شما را می‌پذیرد)
3. فایل `/etc/backup/backup.conf` را می‌نویسد (با مجوز 600 و مالکیت root)
4. اسکریپت‌های `backup.sh` و `backup-bot.sh` را در `/usr/local/bin/` نصب می‌کند
5. فایل `/etc/cron.d/linux-backup-telegram` را نصب می‌کند
6. سرویس `backup-bot.service` (systemd) را نصب و اجرا می‌کند
7. کیبورد منو را برای هر چت مجاز ارسال می‌کند

پس از نصب، تلگرام را باز کنید و **🩺 Health check** را بزنید تا صحت سرتاسری بررسی شود.

---

## راه‌اندازی ربات تلگرام شما

1. [@BotFather](https://t.me/BotFather) را باز کنید، دستور `/newbot` را بفرستید، مراحل را دنبال کنید و توکن را کپی کنید.
2. [@userinfobot](https://t.me/userinfobot) را باز کنید تا شناسهٔ عددی چت خود را پیدا کنید.
3. ابتدا یک پیام به ربات جدیدتان بفرستید (وگرنه ربات نمی‌تواند به شما پیام بدهد).
4. توکن و شناسهٔ چت را هنگام پرسش در نصب‌کننده وارد کنید.

می‌توانید چند شناسهٔ چت را مجاز کنید (مثلاً خودتان + یک هم‌تیمی، یا خودتان + یک گروه).

---

## فایل‌های نصب‌شده

| مسیر | کاربرد |
|---|---|
| `/usr/local/bin/backup.sh` | اسکریپت اصلی پشتیبان‌گیری (پیکربندی را می‌خواند) |
| `/usr/local/bin/backup-bot.sh` | شنوندهٔ ربات تلگرام |
| `/etc/backup/backup.conf` | همهٔ تنظیمات شما (مالکیت root، مجوز 600) |
| `/etc/backup.secret` | عبارت عبور AES (مالکیت root، مجوز 600) |
| `/etc/cron.d/linux-backup-telegram` | زمان‌بندی |
| `/etc/systemd/system/backup-bot.service` | یونیت systemd ربات |
| `/var/backups/auto/` | محل موقت محلی (طبق سیاست نگهداری پاک می‌شود) |
| `/var/lib/backup-bot/offset` | offset به‌روزرسانی تلگرام (تا ربات پس از ری‌استارت پیام‌های قدیمی را دوباره پردازش نکند) |
| `/var/log/backup.log` | خروجی پشتیبان‌گیری |
| `/var/log/backup-bot.log` | خروجی ربات |
| `/var/log/backup-audit.log` | اینکه چه کسی، چه زمانی پشتیبان‌گیری دستی را اجرا کرده است |

---

## پیکربندی

پس از نصب، فایل `/etc/backup/backup.conf` به این شکل است (بخشی از آن — نمونهٔ کامل را در [`config/backup.conf.example`](config/backup.conf.example) ببینید):

</div>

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

<div dir="rtl">

با دستور `sudo nano /etc/backup/backup.conf` ویرایش کنید، سپس برای اعمال تغییرات `sudo systemctl restart backup-bot` را اجرا کنید.

---

## استفاده از خط فرمان (CLI)

می‌توانید `backup.sh` را بدون ربات و مستقیم اجرا کنید:

</div>

```bash
sudo backup.sh                          # full backup
sudo backup.sh --only mysql:appdb       # one MySQL DB
sudo backup.sh --only pg:appdb          # one PostgreSQL DB
sudo backup.sh --only code:/opt/myapp   # one codebase directory
sudo backup.sh --health                 # dry-run health check, no artifacts
```

<div dir="rtl">

---

## بازگردانی یک پشتیبان

هر آرتیفکت به‌صورت `*.sql.gz.enc` (پایگاه‌های داده) یا `*.tar.gz.enc` (کد) ارسال می‌شود. فایل‌های بزرگ به‌صورت `.partaa`، `.partab`، … می‌رسند — پیش از رمزگشایی آن‌ها را دوباره به هم بچسبانید.

</div>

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

<div dir="rtl">

---

## نکات امنیتی

- فایل عبارت عبور (`/etc/backup.secret`) و فایل پیکربندی (`/etc/backup/backup.conf`) با مجوز `600` و مالکیت root هستند.
- همهٔ اسکریپت‌ها با مجوز `700` و مالکیت root هستند.
- ربات فقط به پیام‌های چت‌هایی که در `TELEGRAM_CHAT_IDS` فهرست شده‌اند پاسخ می‌دهد. هر فرستندهٔ دیگری پاسخ `🚫 Unauthorized` می‌گیرد.
- برای حداکثر امنیت، **به‌جای root از یک کاربر پایگاه دادهٔ فقط‌خواندنی و اختصاصی برای پشتیبان‌گیری استفاده کنید**. برای MySQL:
  ```sql
  CREATE USER 'backup'@'%' IDENTIFIED BY 'strong_random_pass';
  GRANT SELECT, SHOW VIEW, EVENT, TRIGGER, LOCK TABLES, RELOAD, REPLICATION CLIENT
    ON *.* TO 'backup'@'%';
  FLUSH PRIVILEGES;
  ```
- توکن ربات تلگرام یک راز است — هر کسی آن را داشته باشد می‌تواند جای ربات شما را بگیرد. با آن مثل یک رمز عبور رفتار کنید. برای چرخش (rotate): فقط از طریق `@BotFather` آن را دوباره تولید کنید، `backup.conf` را به‌روز کنید و `systemctl restart backup-bot` را اجرا کنید.
- این پروژه پشتیبان‌ها را *به* تلگرام می‌فرستد. تلگرام *فقط* برای چت‌های محرمانه (Secret Chat) رمزنگاری سرتاسری دارد؛ API ربات این‌گونه نیست. این برای پشتیبان‌های *رمزنگاری‌شده* مشکلی ندارد (فایل‌ها پیش از خروج از سرور شما به‌صورت متن‌رمز AES-256 هستند) اما توجه داشته باشید: *نام فایل‌ها* و *حجم فایل‌ها* برای تلگرام قابل مشاهده است.

---

## عیب‌یابی

| نشانه | علت محتمل | راه‌حل |
|---|---|---|
| ربات پاسخ نمی‌دهد | سرویس در حال اجرا نیست | `sudo systemctl status backup-bot` ← `journalctl -u backup-bot -n 50` |
| `🚫 Unauthorized` | شناسهٔ چت در `TELEGRAM_CHAT_IDS` نیست | آن را اضافه کنید و ربات را ری‌استارت کنید |
| dump‌های خالی پایگاه داده (۰ بایت) | کاربر پایگاه داده مجوز ندارد، یا کانتینر/هاست در دسترس نیست | از ربات **🩺 Health check** را اجرا کنید — هر پایگاه داده را پینگ می‌کند |
| پشتیبان هرگز نمی‌رسد | فایل تلگرام بزرگ‌تر از ۵۰ مگابایت و تقسیم غیرفعال است، یا مشکل شبکه | `/var/log/backup.log` را بررسی کنید؛ مطمئن شوید `TG_SPLIT_BYTES`/`TG_PART_SIZE` تنظیم شده‌اند |
| ربات پس از ری‌استارت روی پیام‌های قدیمی گیر می‌کند | offset کهنه | `sudo systemctl stop backup-bot && echo 0 \| sudo tee /var/lib/backup-bot/offset && sudo systemctl start backup-bot` |

---

## حذف نصب

</div>

```bash
sudo bash uninstall.sh
```

<div dir="rtl">

پیش از حذف هر یک از این موارد جداگانه از شما پرسیده می‌شود: پیکربندی، عبارت عبور، لاگ‌ها یا پشتیبان‌های محلی. مقدار پیش‌فرض برای هر کدام **نگه‌داشتن** است.

---

## چرا این پروژه وجود دارد

بیشتر ابزارهای پشتیبان‌گیری یا شما را به یک فروشندهٔ ابری قفل می‌کنند (AWS Backup، Backblaze، …) یا به نصب کامل یک سرویس نیاز دارند (Restic، Borg، Duplicati). برای پروژه‌های کوچک/متوسط روی یک VPS تکی، این اغلب بیش از حد است. این پروژه به شما می‌دهد:

- **بدون زیرساخت** فراتر از تلگرام (یک اپلیکیشن رایگان و فراگیر که همین حالا روی گوشی شماست)
- **رمزنگاری سرتاسری** در حالت سکون، با عبارت عبوری که فقط شما در اختیار دارید
- **دید عملیاتی** — یک لمس روی گوشی نشان می‌دهد «آیا پشتیبان من سالم است»
- **همه‌چیز باز** — کدی از جنس Bash که در یک بعدازظهر می‌توانید بخوانید؛ هیچ چیز پنهانی در یک باینری نیست

اگر از این ابزار فراتر رفتید، آرشیوهای شما فایل‌های ساده openssl با AES-256-CBC هستند — قابل انتقال به هر ابزار دیگری.

---

## مشارکت

از Pull Requestها استقبال می‌شود. مواردی که به‌ویژه مفید خواهند بود:
- مقصد اختیاری S3/rclone (علاوه بر تلگرام)
- فایل فهرست آرشیو رمزنگاری‌شده برای پرس‌وجوی سریع‌تر «درون این پشتیبان چیست»
- آزمایش روی ARM64
- اسکریپت‌های init غیر systemd (runit، OpenRC)

---

## مجوز

MIT — به [LICENSE](LICENSE) مراجعه کنید.

</div>
