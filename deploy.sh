#!/usr/bin/env bash
#
# deploy.sh — One-shot bootstrap for the POS app on a fresh Ubuntu 22.04/24.04 server
# Stack: PHP 8.3 · MySQL 8 · Nginx · Supervisor · Certbot
#
# USAGE:
#   1) Put the application code at /var/www/pos  (git clone or upload a zip there),
#      OR set REPO_URL below to have the script clone it for you.
#   2) Edit the CONFIG block below (domain, db password, email).
#   3) Run:   sudo bash deploy.sh
#
# The script is idempotent — safe to re-run. It will NOT overwrite an existing .env.
# ---------------------------------------------------------------------------

set -euo pipefail

# ============================ CONFIG — EDIT THESE ============================
APP_NAME="My POS"                       # display name
DOMAIN="yourdomain.com"                  # primary domain (DNS A-record must point here)
DOMAIN_WWW="www.yourdomain.com"          # www alias ("" to disable)
APP_DIR="/var/www/pos"                   # deploy path / web root parent
REPO_URL="https://github.com/ManjuNathBasker/al-pos.git"   # git URL to clone; leave "" if code already in APP_DIR

DB_NAME="pos"
DB_USER="pos_user"
DB_PASS="CHANGE_ME_STRONG_PASSWORD"      # <-- set a strong password

ENABLE_SSL="yes"                         # "yes" runs Certbot (DNS must resolve first); "no" to skip
SSL_EMAIL="bijunathg@aol.com"            # email for Let's Encrypt notices

PHP_VER="8.3"
NODE_MAJOR="20"
RUN_NPM_BUILD="yes"                      # "no" if you uploaded a prebuilt public/build folder
SWAP_SIZE="2G"                           # swap file size (recommended on 1GB instances); "0" to skip
# ===========================================================================

log()  { echo -e "\n\033[1;32m==>\033[0m \033[1m$*\033[0m"; }
warn() { echo -e "\033[1;33m[warn]\033[0m $*"; }
die()  { echo -e "\033[1;31m[error]\033[0m $*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "Run with sudo:  sudo bash deploy.sh"
[ "$DB_PASS" != "CHANGE_ME_STRONG_PASSWORD" ] || die "Set a real DB_PASS in the CONFIG block first."

export DEBIAN_FRONTEND=noninteractive

# ---------------------------------------------------------------------------
log "1/13  System update + base packages"
apt-get update -y
apt-get upgrade -y
apt-get install -y software-properties-common curl git unzip ca-certificates lsb-release

# ---------------------------------------------------------------------------
log "1b/13  Swap file (prevents OOM during composer/npm build on small instances)"
if [ "$SWAP_SIZE" != "0" ]; then
  if ! swapon --show | grep -q '/swapfile'; then
    if fallocate -l "$SWAP_SIZE" /swapfile 2>/dev/null || \
       dd if=/dev/zero of=/swapfile bs=1M count=$(( ${SWAP_SIZE%G} * 1024 )) status=none; then
      chmod 600 /swapfile
      mkswap /swapfile
      swapon /swapfile
      grep -q '/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
      # gentler swap usage: only spill under real memory pressure
      sysctl -w vm.swappiness=10 >/dev/null
      grep -q 'vm.swappiness' /etc/sysctl.conf || echo 'vm.swappiness=10' >> /etc/sysctl.conf
      echo "Swap of ${SWAP_SIZE} active."
    else
      warn "Could not create swap file — continuing without it."
    fi
  else
    echo "Swap already present — skipping."
  fi
else
  echo "SWAP_SIZE=0 — skipping swap creation."
fi

# ---------------------------------------------------------------------------
log "2/13  PHP ${PHP_VER} + extensions"
add-apt-repository -y ppa:ondrej/php
apt-get update -y
apt-get install -y \
  php${PHP_VER}-fpm php${PHP_VER}-cli php${PHP_VER}-mysql php${PHP_VER}-mbstring \
  php${PHP_VER}-xml php${PHP_VER}-bcmath php${PHP_VER}-curl php${PHP_VER}-gd \
  php${PHP_VER}-zip php${PHP_VER}-tokenizer php${PHP_VER}-intl
# modest upload limits for receipts/images
PHP_INI="/etc/php/${PHP_VER}/fpm/php.ini"
sed -i 's/^upload_max_filesize.*/upload_max_filesize = 20M/' "$PHP_INI"
sed -i 's/^post_max_size.*/post_max_size = 25M/' "$PHP_INI"
systemctl restart php${PHP_VER}-fpm

# ---------------------------------------------------------------------------
log "3/13  Composer"
if ! command -v composer >/dev/null 2>&1; then
  curl -sS https://getcomposer.org/installer | php
  mv composer.phar /usr/local/bin/composer
fi
composer --version

# ---------------------------------------------------------------------------
if [ "$RUN_NPM_BUILD" = "yes" ]; then
  log "4/13  Node.js ${NODE_MAJOR}"
  if ! command -v node >/dev/null 2>&1; then
    curl -fsSL https://deb.nodesource.com/setup_${NODE_MAJOR}.x | bash -
    apt-get install -y nodejs
  fi
  node -v
else
  log "4/13  Node.js — skipped (RUN_NPM_BUILD=no)"
fi

# ---------------------------------------------------------------------------
log "5/13  MySQL server + database"
apt-get install -y mysql-server
systemctl enable --now mysql
# Ubuntu root uses auth_socket → no password needed via sudo
mysql <<SQL
CREATE DATABASE IF NOT EXISTS \`${DB_NAME}\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER IF NOT EXISTS '${DB_USER}'@'localhost' IDENTIFIED BY '${DB_PASS}';
ALTER USER '${DB_USER}'@'localhost' IDENTIFIED BY '${DB_PASS}';
GRANT ALL PRIVILEGES ON \`${DB_NAME}\`.* TO '${DB_USER}'@'localhost';
FLUSH PRIVILEGES;
SQL

# ---------------------------------------------------------------------------
log "6/13  Application code"
mkdir -p "$(dirname "$APP_DIR")"
if [ -n "$REPO_URL" ] && [ ! -d "$APP_DIR/.git" ] && [ ! -f "$APP_DIR/artisan" ]; then
  git clone "$REPO_URL" "$APP_DIR"
fi
[ -f "$APP_DIR/artisan" ] || die "No Laravel app found at $APP_DIR. Upload the code or set REPO_URL."
cd "$APP_DIR"
composer install --no-dev --optimize-autoloader

# ---------------------------------------------------------------------------
log "7/13  Environment (.env)"
if [ ! -f .env ]; then
  cp .env.example .env
  php artisan key:generate --force
fi
PROTO="http"; [ "$ENABLE_SSL" = "yes" ] && PROTO="https"
set_env() { # key value
  if grep -qE "^#?\s*${1}=" .env; then
    sed -i "s|^#\?\s*${1}=.*|${1}=${2}|" .env
  else
    echo "${1}=${2}" >> .env
  fi
}
set_env APP_NAME "\"${APP_NAME}\""
set_env APP_ENV "production"
set_env APP_DEBUG "false"
set_env APP_URL "${PROTO}://${DOMAIN}"
set_env DB_CONNECTION "mysql"
set_env DB_HOST "127.0.0.1"
set_env DB_PORT "3306"
set_env DB_DATABASE "${DB_NAME}"
set_env DB_USERNAME "${DB_USER}"
set_env DB_PASSWORD "\"${DB_PASS}\""
set_env SESSION_DRIVER "database"
set_env QUEUE_CONNECTION "database"
set_env CACHE_STORE "database"

# ---------------------------------------------------------------------------
log "8/13  Build assets + migrate + seed permissions"
if [ "$RUN_NPM_BUILD" = "yes" ]; then
  npm install
  npm run build
fi
php artisan migrate --force
# Only PermissionSeeder has data; UserSeeder/POSDemoSeeder are intentionally empty.
php artisan db:seed --class=PermissionSeeder --force
php artisan storage:link || true
php artisan config:cache
php artisan route:cache
php artisan view:cache

# ---------------------------------------------------------------------------
log "9/13  File ownership + permissions"
chown -R www-data:www-data "$APP_DIR"
find "$APP_DIR" -type f -exec chmod 644 {} \;
find "$APP_DIR" -type d -exec chmod 755 {} \;
chmod -R 775 "$APP_DIR/storage" "$APP_DIR/bootstrap/cache"

# ---------------------------------------------------------------------------
log "10/13  Nginx vhost"
apt-get install -y nginx
SERVER_NAMES="$DOMAIN"; [ -n "$DOMAIN_WWW" ] && SERVER_NAMES="$DOMAIN $DOMAIN_WWW"
cat > /etc/nginx/sites-available/pos <<NGINX
server {
    listen 80;
    server_name ${SERVER_NAMES};
    root ${APP_DIR}/public;

    index index.php;
    charset utf-8;
    client_max_body_size 25M;

    location / {
        try_files \$uri \$uri/ /index.php?\$query_string;
    }

    location = /favicon.ico { access_log off; log_not_found off; }
    location = /robots.txt  { access_log off; log_not_found off; }

    error_page 404 /index.php;

    location ~ \.php\$ {
        fastcgi_pass unix:/run/php/php${PHP_VER}-fpm.sock;
        fastcgi_param SCRIPT_FILENAME \$realpath_root\$fastcgi_script_name;
        include fastcgi_params;
    }

    location ~ /\.(?!well-known).* {
        deny all;
    }
}
NGINX
ln -sf /etc/nginx/sites-available/pos /etc/nginx/sites-enabled/pos
rm -f /etc/nginx/sites-enabled/default
nginx -t
systemctl reload nginx

# ---------------------------------------------------------------------------
log "11/13  Supervisor queue worker"
apt-get install -y supervisor
cat > /etc/supervisor/conf.d/pos-worker.conf <<SUP
[program:pos-worker]
process_name=%(program_name)s_%(process_num)02d
command=php ${APP_DIR}/artisan queue:work --sleep=3 --tries=3 --timeout=90
autostart=true
autorestart=true
stopasgroup=true
killasgroup=true
user=www-data
numprocs=1
redirect_stderr=true
stdout_logfile=${APP_DIR}/storage/logs/worker.log
stopwaitsecs=3600
SUP
supervisorctl reread
supervisorctl update
supervisorctl restart pos-worker:* 2>/dev/null || supervisorctl start pos-worker:*

# ---------------------------------------------------------------------------
log "12/13  Scheduler cron (www-data)"
CRON_LINE="* * * * * php ${APP_DIR}/artisan schedule:run >> /dev/null 2>&1"
( crontab -u www-data -l 2>/dev/null | grep -vF "artisan schedule:run" ; echo "$CRON_LINE" ) | crontab -u www-data -

# ---------------------------------------------------------------------------
log "13/13  SSL (Certbot)"
if [ "$ENABLE_SSL" = "yes" ]; then
  apt-get install -y certbot python3-certbot-nginx
  CERT_DOMAINS="-d ${DOMAIN}"; [ -n "$DOMAIN_WWW" ] && CERT_DOMAINS="$CERT_DOMAINS -d ${DOMAIN_WWW}"
  if certbot --nginx $CERT_DOMAINS --non-interactive --agree-tos -m "$SSL_EMAIL" --redirect; then
    echo "SSL installed."
  else
    warn "Certbot failed (is DNS pointed at this server yet?). Site still works on http://. Re-run later: sudo certbot --nginx $CERT_DOMAINS"
  fi
else
  warn "ENABLE_SSL=no — skipping HTTPS. App served over http://${DOMAIN}"
fi

# ---------------------------------------------------------------------------
echo -e "\n\033[1;32m========================================================\033[0m"
echo -e "\033[1;32m  Deployment complete.\033[0m"
echo -e "  URL:        ${PROTO}://${DOMAIN}"
echo -e "  First run:  open the site → it redirects to /register"
echo -e "              → the first account becomes the owner + company."
echo -e "  Worker:     sudo supervisorctl status"
echo -e "  Logs:       tail -f ${APP_DIR}/storage/logs/laravel.log"
echo -e "\033[1;32m========================================================\033[0m"
