# shellcheck shell=bash
#
# laravel.sh — artisan-driven steps of the deploy. The remote PHP binary is
# resolved from the site's configured version (php8.3) with a fallback to the
# default `php`. A guard makes every helper a no-op for non-Laravel sites.

# Remote prelude that sets $PHP. Interpolated into command strings; expects the
# site PHP version as the single argument captured into $1 on the remote.
_php_bin_prelude() {
  local ver="$1"
  printf 'PHP=php; if command -v php%s >/dev/null 2>&1; then PHP=php%s; fi; ' "$ver" "$ver"
}

# is_laravel_like <framework>
_is_laravel_like() { [[ "$1" == "laravel" || "$1" == "statamic" ]]; }

# deploy_laravel_bootstrap_env <app_root> <app_url>
#   First deploy: a fresh clone has no .env (it is never in git), so artisan
#   would boot with no APP_KEY and a 500 on every page. Create it from
#   .env.example with production defaults and a new key. Prints "created" when
#   it wrote one; a .env that already exists is left untouched. Runs as the app
#   user so the file keeps the owner PHP-FPM reads it as.
deploy_laravel_bootstrap_env() {
  local app_root="$1" url="$2"
  ssh_app_script <<EOF
set -e
cd $(shq "$app_root")
[ -f .env ] && exit 0
[ -f .env.example ] || { echo "No .env and no .env.example to start from." >&2; exit 1; }
key="base64:\$(head -c 32 /dev/urandom | base64)"
umask 027
awk -v url=$(shq "$url") -v key="\$key" '
  BEGIN{ v["APP_ENV"]="production"; v["APP_DEBUG"]="false"; v["APP_URL"]=url; v["APP_KEY"]=key
         o[1]="APP_ENV"; o[2]="APP_DEBUG"; o[3]="APP_URL"; o[4]="APP_KEY" }
  { done=0
    for (i=1;i<=4;i++){ k=o[i]; if (k in v && index(\$0, k"=")==1){ print k"="v[k]; delete v[k]; done=1; break } }
    if (!done) print }
  END{ for (i=1;i<=4;i++){ k=o[i]; if (k in v) print k"="v[k] } }
' .env.example > .env
chmod 640 .env
echo created
EOF
}

# deploy_laravel_down <app_root> <php_version>
deploy_laravel_down() {
  local app_root="$1" ver="$2"
  ssh_app_exec "$app_root" "$(_php_bin_prelude "$ver") \$PHP artisan down --render='errors::503' --retry=15 || true"
}

# deploy_laravel_up <app_root> <php_version>
deploy_laravel_up() {
  local app_root="$1" ver="$2"
  ssh_app_exec "$app_root" "$(_php_bin_prelude "$ver") \$PHP artisan up || true"
}

# deploy_laravel_migrate <app_root> <php_version>
deploy_laravel_migrate() {
  local app_root="$1" ver="$2"
  ssh_app_exec "$app_root" "$(_php_bin_prelude "$ver") \$PHP artisan migrate --force"
}

# deploy_laravel_storage_link <app_root> <php_version>
#   Create public/storage -> storage/app/public. It is never in git, so a fresh
#   clone or a new release has none and every uploaded file 404s. Idempotent:
#   artisan skips a link that already exists.
deploy_laravel_storage_link() {
  local app_root="$1" ver="$2"
  ssh_app_exec "$app_root" "$(_php_bin_prelude "$ver") \$PHP artisan storage:link --no-interaction"
}

# deploy_laravel_optimize <app_root> <php_version>
#   Clear then rebuild all caches (config/route/view/event).
deploy_laravel_optimize() {
  local app_root="$1" ver="$2"
  ssh_app_exec "$app_root" "$(_php_bin_prelude "$ver") \
    \$PHP artisan optimize:clear && \
    \$PHP artisan optimize && \
    \$PHP artisan config:cache && \
    \$PHP artisan route:cache && \
    \$PHP artisan view:cache && \
    { \$PHP artisan event:cache || true; }"
}

# deploy_detect_worker <app_root> <framework> — decide which background worker a
# site needs, printed on stdout: horizon | queue | messenger | none.
#   * Laravel/Statamic: horizon if laravel/horizon is required; else queue when
#     QUEUE_CONNECTION is set to something other than 'sync'; else none.
#   * Symfony: messenger when symfony/messenger is required; else none.
deploy_detect_worker() {
  local app_root="$1" fw="$2"
  ssh_app_exec "$app_root" "
    [ -f composer.json ] || { echo none; exit 0; }
    case $(shq "$fw") in
      laravel|statamic)
        if grep -q '\"laravel/horizon\"' composer.json 2>/dev/null; then echo horizon; exit 0; fi
        qc=\$(grep -E '^QUEUE_CONNECTION=' .env 2>/dev/null | head -1 | cut -d= -f2- | tr -d '\"' | tr -d '[:space:]')
        if [ -n \"\$qc\" ] && [ \"\$qc\" != sync ]; then echo queue; else echo none; fi ;;
      symfony)
        if grep -q '\"symfony/messenger\"' composer.json 2>/dev/null; then echo messenger; else echo none; fi ;;
      *) echo none ;;
    esac
  "
}

# deploy_horizon_present <app_root> — 0 if laravel/horizon is installed in vendor.
deploy_horizon_present() {
  ssh_app_exec "$1" "test -d vendor/laravel/horizon"
}

# deploy_install_horizon <app_root> <php_version> — composer require laravel/horizon
# and run horizon:install, if Horizon isn't already in vendor. Because deploys
# reset the working tree to the repo tip, this re-runs each deploy until the
# project commits laravel/horizon to its own composer.json.
deploy_install_horizon() {
  local app_root="$1" ver="$2"
  ssh_app_exec "$app_root" "
    $(_php_bin_prelude "$ver")
    if [ -d vendor/laravel/horizon ]; then echo 'horizon already installed'; exit 0; fi
    export COMPOSER_MEMORY_LIMIT=-1
    composer require laravel/horizon --no-interaction --no-progress || exit 1
    \$PHP artisan horizon:install --no-interaction || true
    # Make the worker pool size controllable from the .env so 'server worker
    # <site> scale' can drive it without editing the repo's config by hand.
    if [ -f config/horizon.php ] && ! grep -q HORIZON_MAX_PROCESSES config/horizon.php; then
      sed -i -E \"s/('maxProcesses'[[:space:]]*=>[[:space:]]*)([0-9]+)/\\1(int) env('HORIZON_MAX_PROCESSES', \\2)/g\" config/horizon.php || true
    fi
    # Raise the supervisor job timeout from Horizon's stock 60s and make it env-driven.
    # 60s kills long jobs (e.g. LLM/API calls) mid-run BEFORE their own HTTP timeout can
    # throw a catchable exception, which leaves app-level records orphaned in 'processing'.
    # Default 300s > any sane per-request HTTP timeout; keep the connection retry_after above it.
    if [ -f config/horizon.php ] && ! grep -q HORIZON_TIMEOUT config/horizon.php; then
      sed -i -E \"s/('timeout'[[:space:]]*=>[[:space:]]*)([0-9]+)/\\1(int) env('HORIZON_TIMEOUT', 300)/g\" config/horizon.php || true
    fi
    echo 'horizon installed'
  "
}
