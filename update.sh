#!/usr/bin/env bash
#
# update.sh — Redeploy / update the POS app after code changes
# Run this on the server AFTER new code is in place (git pull or fresh upload).
# Stack assumed already provisioned by deploy.sh (PHP 8.3 · MySQL · Nginx · Supervisor).
#
# USAGE:
#   sudo bash update.sh            # standard update (pull if git, build, migrate, cache, restart)
#   sudo bash update.sh --no-build # skip npm build (assets uploaded prebuilt)
#   sudo bash update.sh --no-pull  # skip git pull (you uploaded files manually)
#
# Safe sequence: maintenance mode ON → update → caches rebuilt → maintenance mode OFF.
# ---------------------------------------------------------------------------

set -euo pipefail

# ============================ CONFIG ============================
APP_DIR="/var/www/pos"
PHP_VER="8.3"
WORKER="pos-worker:*"
# ===============================================================

DO_PULL="yes"
DO_BUILD="yes"
for arg in "$@"; do
  case "$arg" in
    --no-pull)  DO_PULL="no" ;;
    --no-build) DO_BUILD="no" ;;
    *) echo "Unknown option: $arg" >&2; exit 1 ;;
  esac
done

log()  { echo -e "\n\033[1;32m==>\033[0m \033[1m$*\033[0m"; }
warn() { echo -e "\033[1;33m[warn]\033[0m $*"; }
die()  { echo -e "\033[1;31m[error]\033[0m $*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "Run with sudo:  sudo bash update.sh"
[ -f "$APP_DIR/artisan" ] || die "No Laravel app found at $APP_DIR."
cd "$APP_DIR"

# Always restore the site even if a step fails midway.
cleanup() {
  if [ "${DOWN:-0}" = "1" ]; then
    log "Bringing application back up"
    sudo -u www-data php artisan up || php artisan up || true
  fi
}
trap cleanup EXIT

# ---------------------------------------------------------------------------
log "1/9  Enabling maintenance mode"
php artisan down --retry=15 || true
DOWN=1

# ---------------------------------------------------------------------------
if [ "$DO_PULL" = "yes" ] && [ -d "$APP_DIR/.git" ]; then
  log "2/9  Pulling latest code (git)"
  # preserve ownership; pull as the repo owner if possible
  git config --global --add safe.directory "$APP_DIR" 2>/dev/null || true
  git pull --ff-only
else
  log "2/9  Skipping git pull (no .git or --no-pull) — using files already on disk"
fi

# ---------------------------------------------------------------------------
log "3/9  Composer install (production)"
composer install --no-dev --optimize-autoloader --no-interaction

# ---------------------------------------------------------------------------
if [ "$DO_BUILD" = "yes" ]; then
  log "4/9  Building frontend assets"
  npm install --no-audit --no-fund
  npm run build
else
  log "4/9  Skipping asset build (--no-build)"
fi

# ---------------------------------------------------------------------------
log "5/9  Running database migrations"
php artisan migrate --force

# ---------------------------------------------------------------------------
log "6/9  Rebuilding caches"
php artisan config:clear
php artisan config:cache
php artisan route:cache
php artisan view:cache
php artisan storage:link || true

# ---------------------------------------------------------------------------
log "7/9  Fixing permissions"
chown -R www-data:www-data "$APP_DIR"
chmod -R 775 "$APP_DIR/storage" "$APP_DIR/bootstrap/cache"

# ---------------------------------------------------------------------------
log "8/9  Restarting queue worker"
supervisorctl restart "$WORKER" 2>/dev/null || warn "Supervisor worker '$WORKER' not found — skipping."

# ---------------------------------------------------------------------------
log "9/9  Reloading PHP-FPM"
systemctl reload php${PHP_VER}-fpm || true

# trap cleanup will run `artisan up`
echo -e "\n\033[1;32m========================================================\033[0m"
echo -e "\033[1;32m  Update complete — application is back online.\033[0m"
echo -e "  Worker:  sudo supervisorctl status"
echo -e "  Logs:    tail -f ${APP_DIR}/storage/logs/laravel.log"
echo -e "\033[1;32m========================================================\033[0m"
