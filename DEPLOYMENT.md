# POS — AWS Lightsail Deployment Guide

Target stack: **Ubuntu 24.04 LTS · PHP 8.3 · MySQL 8.0 · Nginx · Supervisor · Certbot SSL**
App: Laravel 13 multi-tenant POS. Deploy path: `/var/www/pos`. Web root: `/var/www/pos/public`.

---

## 0. Create the Lightsail instance

1. AWS Lightsail → **Create instance** → Linux/Unix → **OS Only → Ubuntu 24.04 LTS**.
2. Plan: **2 GB RAM / 2 vCPU ($12/mo)** recommended (1 GB minimum for light use).
3. Create, then **Networking → attach a static IP**.
4. **Networking → Firewall**: ensure ports **22 (SSH)**, **80 (HTTP)**, **443 (HTTPS)** are open.
5. Point your domain's DNS **A record** at the static IP (needed before SSL in step 9).

SSH in (browser terminal, or your key):
```bash
ssh ubuntu@YOUR_STATIC_IP
```

---

## 1. System update + base tools

```bash
sudo apt update && sudo apt upgrade -y
sudo apt install -y software-properties-common curl git unzip ufw
```

(Optional but recommended on a fresh box) basic firewall:
```bash
sudo ufw allow OpenSSH
sudo ufw allow 'Nginx Full'
sudo ufw --force enable
```

---

## 2. Install PHP 8.3 + extensions

```bash
sudo add-apt-repository -y ppa:ondrej/php
sudo apt update
sudo apt install -y php8.3-fpm php8.3-cli php8.3-mysql php8.3-mbstring \
  php8.3-xml php8.3-bcmath php8.3-curl php8.3-gd php8.3-zip \
  php8.3-tokenizer php8.3-intl

php -v   # confirm 8.3.x
```

Tune PHP-FPM a little for a POS (optional):
```bash
sudo sed -i 's/^upload_max_filesize.*/upload_max_filesize = 20M/' /etc/php/8.3/fpm/php.ini
sudo sed -i 's/^post_max_size.*/post_max_size = 25M/' /etc/php/8.3/fpm/php.ini
sudo systemctl restart php8.3-fpm
```

---

## 3. Install Composer

```bash
curl -sS https://getcomposer.org/installer | php
sudo mv composer.phar /usr/local/bin/composer
composer --version
```

---

## 4. Install Node.js 20 (to build frontend assets)

```bash
curl -fsSL https://deb.nodesource.com/setup_20.x | sudo -E bash -
sudo apt install -y nodejs
node -v && npm -v
```
> Alternative: build assets on your local machine and upload the `public/build` folder; then you can skip Node on the server.

---

## 5. Install & secure MySQL 8.0

```bash
sudo apt install -y mysql-server
sudo systemctl enable --now mysql
sudo mysql_secure_installation     # set a root password, answer Y to the hardening prompts
```

Create the database and an app user:
```bash
sudo mysql -u root -p
```
```sql
CREATE DATABASE pos CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER 'pos_user'@'localhost' IDENTIFIED BY 'CHANGE_ME_STRONG_PASSWORD';
GRANT ALL PRIVILEGES ON pos.* TO 'pos_user'@'localhost';
FLUSH PRIVILEGES;
EXIT;
```

---

## 6. Get the application code

**Option A — Git (recommended):**
```bash
sudo mkdir -p /var/www
sudo chown -R $USER:$USER /var/www
cd /var/www
git clone YOUR_REPO_URL pos
cd /var/www/pos
```

**Option B — Upload from your Windows machine** (no git remote). From your PC, zip the project *excluding* `vendor`, `node_modules`, `.env`, then:
```bash
# on your PC
scp pos.zip ubuntu@YOUR_STATIC_IP:/tmp/
# on the server
cd /var/www && unzip /tmp/pos.zip -d pos && cd pos
```

Install PHP dependencies (production, no dev packages):
```bash
composer install --no-dev --optimize-autoloader
```

---

## 7. Configure the environment

```bash
cp .env.example .env
php artisan key:generate
nano .env
```

Set these values (everything else can stay default):
```ini
APP_NAME="My POS"
APP_ENV=production
APP_DEBUG=false
APP_URL=https://yourdomain.com

DB_CONNECTION=mysql
DB_HOST=127.0.0.1
DB_PORT=3306
DB_DATABASE=pos
DB_USERNAME=pos_user
DB_PASSWORD=CHANGE_ME_STRONG_PASSWORD

SESSION_DRIVER=database
QUEUE_CONNECTION=database
CACHE_STORE=database

# Email (optional now; needed for password resets / verification)
MAIL_MAILER=smtp
MAIL_HOST=your-smtp-host
MAIL_PORT=587
MAIL_USERNAME=your-smtp-user
MAIL_PASSWORD=your-smtp-pass
MAIL_FROM_ADDRESS="noreply@yourdomain.com"
```

---

## 8. Build, migrate, seed permissions, cache

```bash
# Frontend assets
npm install
npm run build

# Database schema
php artisan migrate --force

# Roles & permissions ONLY (UserSeeder/POSDemoSeeder are intentionally empty —
# the first real account is created on the registration page)
php artisan db:seed --class=PermissionSeeder --force

# Storage symlink + production caches
php artisan storage:link
php artisan config:cache
php artisan route:cache
php artisan view:cache
```

Set correct ownership/permissions (Nginx runs as `www-data`):
```bash
sudo chown -R www-data:www-data /var/www/pos
sudo find /var/www/pos -type f -exec chmod 644 {} \;
sudo find /var/www/pos -type d -exec chmod 755 {} \;
sudo chmod -R 775 /var/www/pos/storage /var/www/pos/bootstrap/cache
```

---

## 9. Configure Nginx (web root = public/)

```bash
sudo nano /etc/nginx/sites-available/pos
```
Paste:
```nginx
server {
    listen 80;
    server_name yourdomain.com www.yourdomain.com;
    root /var/www/pos/public;

    index index.php;
    charset utf-8;

    location / {
        try_files $uri $uri/ /index.php?$query_string;
    }

    location = /favicon.ico { access_log off; log_not_found off; }
    location = /robots.txt  { access_log off; log_not_found off; }

    error_page 404 /index.php;

    location ~ \.php$ {
        fastcgi_pass unix:/run/php/php8.3-fpm.sock;
        fastcgi_param SCRIPT_FILENAME $realpath_root$fastcgi_script_name;
        include fastcgi_params;
    }

    location ~ /\.(?!well-known).* {
        deny all;
    }

    client_max_body_size 25M;
}
```
Enable and reload:
```bash
sudo ln -s /etc/nginx/sites-available/pos /etc/nginx/sites-enabled/
sudo rm -f /etc/nginx/sites-enabled/default
sudo nginx -t
sudo systemctl reload nginx
```

You should now reach the app over **http://yourdomain.com**.

---

## 10. Free SSL with Certbot

```bash
sudo apt install -y certbot python3-certbot-nginx
sudo certbot --nginx -d yourdomain.com -d www.yourdomain.com
```
Choose redirect HTTP→HTTPS when prompted. Auto-renewal is installed; test it:
```bash
sudo certbot renew --dry-run
```

---

## 11. Queue worker (Supervisor)

The app uses database-backed queues. Run a persistent worker:
```bash
sudo apt install -y supervisor
sudo nano /etc/supervisor/conf.d/pos-worker.conf
```
```ini
[program:pos-worker]
process_name=%(program_name)s_%(process_num)02d
command=php /var/www/pos/artisan queue:work --sleep=3 --tries=3 --timeout=90
autostart=true
autorestart=true
stopasgroup=true
killasgroup=true
user=www-data
numprocs=1
redirect_stderr=true
stdout_logfile=/var/www/pos/storage/logs/worker.log
stopwaitsecs=3600
```
```bash
sudo supervisorctl reread
sudo supervisorctl update
sudo supervisorctl start pos-worker:*
```

---

## 12. Scheduler (cron)

```bash
sudo crontab -u www-data -e
```
Add:
```cron
* * * * * php /var/www/pos/artisan schedule:run >> /dev/null 2>&1
```

---

## 13. First login

1. Visit **https://yourdomain.com** → it redirects to **/register** (because no company exists yet).
2. Register the first account → this creates your first **Company** and owner user.
3. Log in, then create products, categories, tables, users, etc. from the dashboard.

---

## 14. Backups (Lightsail has no managed DB — do this)

- Lightsail console → your instance → **Snapshots → enable automatic snapshots**.
- Plus a nightly DB dump (belt and suspenders):
```bash
sudo crontab -e
```
```cron
0 2 * * * mysqldump -u pos_user -p'CHANGE_ME_STRONG_PASSWORD' pos | gzip > /var/backups/pos-$(date +\%F).sql.gz
```
```bash
sudo mkdir -p /var/backups
```

---

## Redeploy / update procedure (future code changes)

```bash
cd /var/www/pos
php artisan down
git pull                      # or upload new files
composer install --no-dev --optimize-autoloader
npm install && npm run build
php artisan migrate --force
php artisan config:cache && php artisan route:cache && php artisan view:cache
sudo chown -R www-data:www-data storage bootstrap/cache
sudo supervisorctl restart pos-worker:*
php artisan up
```

---

## Troubleshooting quick hits

| Symptom | Fix |
|---|---|
| 500 error, blank page | `tail -f storage/logs/laravel.log`; ensure `storage` & `bootstrap/cache` are `775` + owned by `www-data`. |
| 419 / CSRF on login | `APP_URL` must match the real https URL; run `php artisan config:cache` again. |
| Assets missing / unstyled | Re-run `npm run build`; confirm `public/build/manifest.json` exists. |
| "Permission denied" writing logs | `sudo chown -R www-data:www-data /var/www/pos/storage`. |
| Changed `.env` but no effect | `php artisan config:clear && php artisan config:cache`. |
| Queue jobs not processing | `sudo supervisorctl status`; check `storage/logs/worker.log`. |
