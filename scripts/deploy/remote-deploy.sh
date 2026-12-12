#!/usr/bin/env bash
# Runs ON THE VPS, started by .github/workflows/deploy.yml after the build and checks have passed.
#
#   remote-deploy.sh <commit-sha> <incoming-dir>
#
# <incoming-dir> holds website-dist.tgz and admin-dist.tgz built by GitHub Actions.
# Config comes from the environment (set by the workflow): APP_DIR, PM2_APP, SITE_URL, DEPLOY_BRANCH.
#
# Safety rules:
#  - Never touches backend/.env, backend/uploads, the database, or any untracked/ignored file.
#  - Refuses to run if tracked files on the server were edited by hand (nothing is overwritten).
#  - Keeps the previous dist folders and node_modules; any failure restores them and the previous commit.
set -Eeuo pipefail

SHA="${1:?commit sha required}"
INCOMING="${2:?incoming dir required}"
APP_DIR="${APP_DIR:?APP_DIR not set}"
PM2_APP="${PM2_APP:?PM2_APP not set}"
SITE_URL="${SITE_URL:-}"
DEPLOY_BRANCH="${DEPLOY_BRANCH:-main}"

WEBSITE_DIR="$APP_DIR/sahajanand-website"
ADMIN_DIR="$APP_DIR/sahajanand-admin/frontend"
BACKEND_DIR="$APP_DIR/sahajanand-admin/backend"

log() { printf '\n[deploy] %s\n' "$*"; }
fail() { printf '\n[deploy] ERROR: %s\n' "$*" >&2; exit 1; }

# Non-interactive SSH sessions often miss PATH entries for node/pm2 (nvm, /usr/local)
export PATH="/usr/local/bin:/usr/bin:/bin:$PATH"
if ! command -v pm2 >/dev/null 2>&1 && [ -s "$HOME/.nvm/nvm.sh" ]; then
  # shellcheck disable=SC1091
  . "$HOME/.nvm/nvm.sh"
fi
for bin in git node npm pm2 tar curl; do
  command -v "$bin" >/dev/null 2>&1 || fail "'$bin' is not installed or not on PATH for user $(whoami)"
done

[ -d "$APP_DIR/.git" ] || fail "$APP_DIR is not a git checkout"
[ -f "$INCOMING/website-dist.tgz" ] && [ -f "$INCOMING/admin-dist.tgz" ] || fail "build archives missing in $INCOMING"
[ -f "$BACKEND_DIR/.env" ] || fail "$BACKEND_DIR/.env is missing (production env must exist on the server; it is never deployed)"

cd "$APP_DIR"

# ---------- Preflight ----------
log "Preflight checks"

CURRENT_BRANCH="$(git rev-parse --abbrev-ref HEAD)"
[ "$CURRENT_BRANCH" = "$DEPLOY_BRANCH" ] || fail "server checkout is on '$CURRENT_BRANCH', expected '$DEPLOY_BRANCH'"

if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
  git status --short --untracked-files=no
  fail "tracked files were modified on the server (listed above). Commit them to GitHub or revert them on the server, then re-run the deploy. Nothing was changed."
fi

# Need room for the new dist folders next to the old ones (+ headroom for npm ci)
NEED_KB=$(( ( $(du -sk "$INCOMING" | cut -f1) * 4 ) + 300000 ))
FREE_KB=$(df -Pk "$APP_DIR" | awk 'NR==2 {print $4}')
[ "$FREE_KB" -ge "$NEED_KB" ] || fail "not enough disk space: $((FREE_KB / 1024)) MB free, need about $((NEED_KB / 1024)) MB. Free some space and re-run."

PREV_SHA="$(git rev-parse HEAD)"
PORT="$( (grep -E '^PORT=' "$BACKEND_DIR/.env" || true) | tail -n1 | cut -d= -f2- | tr -d '[:space:]"'\''')"
PORT="${PORT:-5000}"
log "Current commit ${PREV_SHA:0:7} -> deploying ${SHA:0:7} (backend port $PORT)"

# ---------- Rollback ----------
STAGE="preflight"
DEPS_SWAPPED=0
rollback() {
  local code=$?
  trap - ERR
  set +e
  printf '\n[deploy] FAILED during "%s" (exit %s) - rolling back to %s\n' "$STAGE" "$code" "${PREV_SHA:0:7}" >&2
  cd "$APP_DIR"
  # Tree was verified clean before we started, so this only undoes our own fast-forward
  git reset --hard "$PREV_SHA" >/dev/null 2>&1
  for d in "$WEBSITE_DIR" "$ADMIN_DIR"; do
    if [ -d "$d/dist.prev" ]; then
      rm -rf "$d/dist.failed"
      [ -d "$d/dist" ] && mv "$d/dist" "$d/dist.failed"
      mv "$d/dist.prev" "$d/dist"
    fi
    rm -rf "$d/dist.new"
  done
  if [ "$DEPS_SWAPPED" = 1 ] && [ -d "$BACKEND_DIR/node_modules.prev" ]; then
    rm -rf "$BACKEND_DIR/node_modules"
    mv "$BACKEND_DIR/node_modules.prev" "$BACKEND_DIR/node_modules"
  fi
  pm2 restart "$PM2_APP" --update-env >/dev/null 2>&1
  printf '[deploy] Rollback finished. Site is back on %s.\n' "${PREV_SHA:0:7}" >&2
  exit "$code"
}
trap rollback ERR

# ---------- Code ----------
STAGE="git update"
log "Fetching $DEPLOY_BRANCH and fast-forwarding to ${SHA:0:7}"
git fetch --quiet origin "$DEPLOY_BRANCH"
git cat-file -e "$SHA^{commit}"
git merge --ff-only --quiet "$SHA"

# ---------- Frontend builds (prepared, then swapped) ----------
STAGE="unpack builds"
log "Unpacking website and admin builds"
for pair in "$WEBSITE_DIR:website-dist.tgz" "$ADMIN_DIR:admin-dist.tgz"; do
  dir="${pair%%:*}"; archive="${pair##*:}"
  rm -rf "$dir/dist.new"
  mkdir -p "$dir/dist.new"
  tar -xzf "$INCOMING/$archive" -C "$dir/dist.new"
  [ -f "$dir/dist.new/index.html" ] || [ -f "$dir/dist.new/admin/index.html" ] || false
done

# ---------- Backend dependencies (only when they changed) ----------
STAGE="backend dependencies"
if [ ! -d "$BACKEND_DIR/node_modules" ] || \
   ! git diff --quiet "$PREV_SHA" "$SHA" -- sahajanand-admin/backend/package.json sahajanand-admin/backend/package-lock.json; then
  log "Backend dependencies changed - running npm ci --omit=dev"
  rm -rf "$BACKEND_DIR/node_modules.prev"
  if [ -d "$BACKEND_DIR/node_modules" ]; then
    mv "$BACKEND_DIR/node_modules" "$BACKEND_DIR/node_modules.prev"
  fi
  DEPS_SWAPPED=1
  # No subshell here: with set -E the ERR trap would run inside it and roll back twice
  npm ci --prefix "$BACKEND_DIR" --omit=dev --no-audit --no-fund --loglevel=error
else
  log "Backend dependencies unchanged - skipping npm ci"
fi

# ---------- Go live ----------
STAGE="swap builds"
log "Switching website and admin to the new build"
for dir in "$WEBSITE_DIR" "$ADMIN_DIR"; do
  rm -rf "$dir/dist.prev"
  if [ -d "$dir/dist" ]; then mv "$dir/dist" "$dir/dist.prev"; fi
  mv "$dir/dist.new" "$dir/dist"
done

STAGE="restart backend"
log "Restarting PM2 app '$PM2_APP'"
pm2 describe "$PM2_APP" >/dev/null 2>&1 || false
pm2 restart "$PM2_APP" --update-env >/dev/null

# ---------- Health checks ----------
STAGE="health check"
log "Waiting for backend on 127.0.0.1:$PORT"
ok=0
for _ in $(seq 1 30); do
  headers="$(curl -s -o /dev/null -D - --max-time 5 "http://127.0.0.1:$PORT/api/blogs" || true)"
  if printf '%s' "$headers" | grep -q '^HTTP/[0-9.]* 200' && printf '%s' "$headers" | grep -qi '^x-service: *sahajanand-admin'; then
    ok=1; break
  fi
  sleep 3
done
[ "$ok" = 1 ] || { pm2 logs "$PM2_APP" --lines 30 --nostream 2>/dev/null | tail -n 30; false; }
log "Backend healthy"

if [ -n "$SITE_URL" ]; then
  for path in "/" "/admin/"; do
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 "$SITE_URL$path" || true)"
    log "GET $SITE_URL$path -> $code"
    [ "$code" = 200 ] || false
  done
fi

trap - ERR

# ---------- Cleanup (only our own temporary files) ----------
rm -rf "$BACKEND_DIR/node_modules.prev" "$WEBSITE_DIR/dist.failed" "$ADMIN_DIR/dist.failed"
rm -rf "$INCOMING"
# dist.prev is kept as a one-step manual rollback copy

log "Deployed ${SHA:0:7} successfully (previous: ${PREV_SHA:0:7})"
