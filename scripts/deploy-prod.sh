#!/usr/bin/env bash
# scripts/deploy-prod.sh — production deploy for samenerp (server-side half).
#
# Runs ON the server, normally piped over ssh by .github/workflows/deploy.yml, which is
# MANUAL-ONLY: a green CI run never starts a release by itself, an operator dispatches it.
#
#   ssh ubuntu@65.109.232.89 "TARGET_SHA=<sha> bash -s" < scripts/deploy-prod.sh
#
# Can also be run by hand the same way for an emergency deploy.
#
# Contract:
#   * ALL code changes arrive via `git push` → CI → this script. Never edit the
#     server checkout by hand — every run resets the tree to TARGET_SHA and any
#     un-pushed server-side commit is discarded (a backup branch is cut first).
#   * Server-only secrets live in samenerp/.env.production.local (untracked,
#     gitignored). The tracked samenerp/.env.production holds placeholders only.
#   * TARGET_SHA must be a commit CI has already validated (the workflow passes the
#     github.sha of the dispatched ref; nothing in the workflow enforces that check).
#
# Gates (any failure after the container swap ⇒ automatic rollback to the
# :previous image, exit 1):
#   0. no seed debris: scripts/check-seed-debris.sh --local (same SQL as the
#      operator path; runs BEFORE the build, so a dirty database costs nothing)
#   1. compose config resolves (env files present, YAML valid)
#   2. docker build succeeds (pre-swap ⇒ old container keeps serving)
#   3. container reaches healthz=healthy within 120s
#   4. "Migration and seed complete" printed AND max(schema_migrations) >=
#      newest migration file (the entrypoint swallows migrate errors — this
#      catches the archived_at class of bug before a human ever sees a 500)
#   5. smoke: /healthz=200, the five tenant surfaces answer 302/200 (never
#      404/500), app log free of Sent 500 / Postgrex / missing-column / crash
#   6. secrets actually loaded in the container (RESEND key + aud role)
#
# Fast paths: already-at-TARGET and healthy ⇒ skip. Changed files all match the
# docs/CI-only skip patterns ⇒ skip (no rebuild for README/docs/tooling edits).
set -euo pipefail

REPO="${REPO:-$HOME/samen-erp}"
APP_DIR="$REPO/samenerp"
CONTAINER="samenerp-app-1"
DB_CONTAINER="samenerp-db-1"
TARGET_SHA="${TARGET_SHA:-}"
START="$(date +%s)"
PHASE="sync" # sync → built → swapped — gates only roll back once swapped
# Root CI drivers (ci.sh, ci-fast.sh) gate COMMITS, not the runtime: the Dockerfile copies
# them into the build stage but nothing compiles them and the final image does not carry
# them (only the release, priv dirs and entrypoint.sh). A change to them alone cannot change
# the running app, so they belong with scripts/ and docs/ here.
SKIP_PATTERNS='(^docs/)|(^\.github/)|(^scripts/)|(^ci\.sh$)|(^ci-fast\.sh$)|(^spec/)|(^_orch)|(^demo/)|(^driftwood/)|(\.md$)|(^samen_core/test/)|(^samen_web/test/)|(^samenerp/test/)'
# Outside the repo so the dirty-tree guard never sees it (and /tmp clearing on a
# reboot merely costs one redundant rebuild, never a wrong skip).
DEPLOYED_SHA_FILE="/tmp/samenerp-deployed-sha"

log() { printf '[deploy %s] %s\n' "$(date -u +%H:%M:%S)" "$*"; }
die() {
  log "FAIL: $*"
  # Only roll back once the swap happened — before that the old container is
  # untouched and still serving (a failed build is a plain abort).
  if [ "$PHASE" = "swapped" ]; then rollback; fi
  exit 1
}

rollback() {
  log "ROLLING BACK to samenerp-app:previous ..."
  if docker image inspect samenerp-app:previous >/dev/null 2>&1; then
    docker tag samenerp-app:previous samenerp-app:latest
    (cd "$APP_DIR" && docker compose -f docker-compose.prod.yml up -d --no-build) || true
    log "rollback issued — check: docker logs $CONTAINER"
    # The tree is still reset to the FAILED target while the old image serves.
    # Put it back on the pre-deploy commit so HEAD describes reality — otherwise
    # the fast path ("already at TARGET && healthy") claims the failed code is
    # live and silently skips the retry (that exact lie stranded the tree after
    # run 35957261969).
    if [ -n "${BACKUP:-}" ]; then
      git reset --hard --quiet "$BACKUP" \
        && log "tree reset back to $BACKUP (matches the image now serving)" \
        || log "WARN: could not reset tree to $BACKUP — fast paths may skip the retry"
    fi
  else
    log "no :previous image exists — manual intervention required"
  fi
}

# Keep the last 10 deploy logs. `|| true` matters: on the first-ever deploy the
# glob matches nothing, ls exits 2, and pipefail+set -e would abort the script
# HERE — before the exec/tee below, i.e. with no output at all (hit for real in
# run 35953123332: bare "exit code 2").
ls -1t /tmp/deploy-*.log 2>/dev/null | tail -n +11 | xargs -r rm -f || true
exec > >(tee -a "/tmp/deploy-$(date +%Y%m%d-%H%M%S).log") 2>&1

cd "$REPO"
[ -f "$APP_DIR/docker-compose.prod.yml" ] || die "not a samenerp deploy checkout: $REPO"

# ── 0. secrets present BEFORE anything touches the tree ────────────────────────
ENV_LOCAL="$APP_DIR/.env.production.local"
if [ ! -f "$ENV_LOCAL" ]; then
  die "$ENV_LOCAL is missing — server-only secrets live there (see header). Create it before deploying."
fi
grep -q '^SAMEN_RESEND_API_KEY=..' "$ENV_LOCAL" \
  || die "$ENV_LOCAL lacks SAMEN_RESEND_API_KEY — refusing to deploy (email would silently break)."

# ── 1. resolve target ─────────────────────────────────────────────────────────
log "fetching origin ..."
git fetch --quiet origin || die "git fetch failed (network / remote '$(git remote get-url origin)')"
if [ -z "$TARGET_SHA" ]; then
  TARGET_SHA="$(git rev-parse origin/main)"
  log "TARGET_SHA not given — defaulting to origin/main"
fi
git cat-file -e "$TARGET_SHA^{commit}" 2>/dev/null \
  || die "TARGET_SHA=$TARGET_SHA not found after fetch — did CI validate a commit that never reached origin/main?"
TARGET_SHORT="$(git rev-parse --short "$TARGET_SHA")"
log "target: $TARGET_SHORT ($(git log -1 --format=%s "$TARGET_SHA"))"

# ── 2. fail-honest guards on the working tree ────────────────────────────────
# Known server-dirty files (all content-safe: .env.production's secrets are
# duplicated in the untracked .env.production.local, and origin/main's Dockerfile
# already carries CACHEBUST — the reset replaces both without losing anything).
# Matched as path SUFFIXES so staged, unstaged, and untracked (??) states all hit.
UNKNOWN_DIRTY="$(git status --porcelain |
  grep -vE '[[:space:]]samenerp/\.env\.production(\.local)?$' |
  grep -vE '[[:space:]]samenerp/Dockerfile$' || true)"
[ -z "$UNKNOWN_DIRTY" ] || die "server checkout has un-pushed changes — push them first:
$UNKNOWN_DIRTY"

# ── 3. fast paths ────────────────────────────────────────────────────────────
# HEAD == TARGET alone CANNOT prove the target's code is live: a FAILED build
# aborts pre-swap, leaving the tree reset to TARGET while the OLD image keeps
# serving (hit 2026-09-29: the failed 17fde50 dispatch left the tree at 17fde50,
# and the next run's fast path claimed victory while the 4-day-old image — the
# one that cannot register users — was still up). The image's true SHA is
# recorded at the END of a fully-gated deploy and must MATCH for the skip.
if [ "$(git rev-parse HEAD)" = "$(git rev-parse "$TARGET_SHA")" ]; then
  DEPLOYED="$(cat "$DEPLOYED_SHA_FILE" 2>/dev/null || echo unknown)"
  HEALTH="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$CONTAINER" 2>/dev/null || echo absent)"
  if [ "$HEALTH" = "healthy" ] && [ "$DEPLOYED" = "$TARGET_SHA" ]; then
    log "already at $TARGET_SHORT, deployed-sha matches, container healthy — nothing to do. ✔"
    exit 0
  fi
  log "tree at $TARGET_SHORT but deployed-sha='$DEPLOYED' / container '$HEALTH' — redeploying (HEAD alone is not proof)."
fi

CHANGED="$(git diff --name-only HEAD "$TARGET_SHA" 2>/dev/null || true)"
if [ -n "$CHANGED" ]; then
  OUTSIDE="$(printf '%s\n' "$CHANGED" | grep -vE "$SKIP_PATTERNS" || true)"
  if [ -z "$OUTSIDE" ]; then
    # HEAD → TARGET is docs/CI/tooling only. That skips the BUILD, but the target may only be
    # RECORDED as deployed when the image actually serving (the commit in DEPLOYED_SHA_FILE)
    # differs from the target in those same skip-pattern files alone. A tree left ahead of the
    # image by a failed pre-swap build is not proof: skipping on HEAD alone is the 2026-09-29
    # lie the fast path above already guards against. Unknown / unhealthy ⇒ build normally.
    DEPLOYED="$(cat "$DEPLOYED_SHA_FILE" 2>/dev/null || echo unknown)"
    HEALTH="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$CONTAINER" 2>/dev/null || echo absent)"
    DRIFT="deployed-sha '$DEPLOYED' / container '$HEALTH' cannot vouch for the serving code"
    if [ "$HEALTH" = "healthy" ] && git cat-file -e "$DEPLOYED^{commit}" 2>/dev/null; then
      DRIFT="$(git diff --name-only "$DEPLOYED" "$TARGET_SHA" 2>/dev/null | grep -vE "$SKIP_PATTERNS" || true)"
    fi
    if [ -z "$DRIFT" ]; then
      # Move the tree to the target as well — HEAD must describe what is serving, or the next
      # dispatch of this SAME sha cannot take the "already at TARGET && deployed-sha matches"
      # fast path, and every later deploy diffs from a stale base. The change is docs/CI/
      # tooling only, so nothing is rebuilt. Record the sha ONLY after the reset succeeds.
      log "resetting tree to $TARGET_SHORT (docs/CI/tooling only — no rebuild)"
      git -c advice.detachedHead=false reset --hard --quiet "$TARGET_SHA" \
        || die "could not reset the tree to $TARGET_SHORT — deployed-sha NOT recorded"
      [ -f "$ENV_LOCAL" ] || die "$ENV_LOCAL vanished after reset — it must be gitignored"
      printf '%s' "$TARGET_SHA" > "$DEPLOYED_SHA_FILE"
      log "only docs/CI/tooling files changed — skipping build (serving code is $(git rev-parse --short "$DEPLOYED"); recorded $TARGET_SHORT as deployed):"
      printf '%s\n' "$CHANGED" | sed 's/^/    /'
      exit 0
    fi
    log "only docs/CI/tooling files changed HEAD→$TARGET_SHORT, but not skipping — $DRIFT:"
    printf '%s\n' "$DRIFT" | sed 's/^/    /'
  fi
fi

# ── 4. sync: backup branch, then reset to the CI-validated commit ────────────
BACKUP="backup/pre-deploy-$(date +%Y%m%d-%H%M%S)"
git branch -f "$BACKUP" HEAD >/dev/null 2>&1 || die "could not cut backup branch"
# Keep the last 5 backup branches.
git for-each-ref --sort=creatordate --format='%(refname:short)' refs/heads/backup/pre-deploy-* |
  head -n -5 | xargs -r -n1 git branch -D >/dev/null 2>&1 || true
log "backup: $BACKUP"

log "resetting tree to $TARGET_SHORT (discards known-dirty Dockerfile/.env.production mods; secrets are in .env.production.local)"
git -c advice.detachedHead=false reset --hard --quiet "$TARGET_SHA"
[ -f "$ENV_LOCAL" ] || die "$ENV_LOCAL vanished after reset — it must be gitignored"

# Compose resolves BOTH env files + skips the legacy nginx service (profiles).
(cd "$APP_DIR" && docker compose -f docker-compose.prod.yml config -q) \
  || die "docker compose config failed — env files / compose YAML broken"

# ── 4b. gate: no seed debris (pre-build, pre-swap) ──────────────────────────
# The operator path (scripts/deploy.sh) gates on this same script over ssh. A workflow dispatch
# runs ONLY this script, so without this step the routine path would deploy with no debris gate.
# `--local` sends the same SQL through `docker exec` instead, because this host IS the database
# host and the crash-free way to ask it is not an ssh hop to itself. Fail-honest: an absent, or
# gated-less, script refuses the deploy rather than quietly dropping the gate.
DEBRIS_SCRIPT="$REPO/scripts/check-seed-debris.sh"
[ -f "$DEBRIS_SCRIPT" ] \
  || die "scripts/check-seed-debris.sh is missing from $TARGET_SHORT — refusing to deploy without the debris gate"
# The script parses its own table, so only its exit status is used here. A script that predates
# c1bbb281 prints the counts and always exits 0, so its exit alone cannot gate: the --self-test
# probe refuses it. The probe parses nothing and matches no text — the parser and the table format
# live in that one script.
SELFTEST_RC=0
bash "$DEBRIS_SCRIPT" --self-test >/dev/null 2>&1 || SELFTEST_RC=$?
[ "$SELFTEST_RC" -eq 1 ] \
  || die "gate: scripts/check-seed-debris.sh in $TARGET_SHORT failed its --self-test (exit $SELFTEST_RC, want 1), so it cannot report a failure — nothing was built or swapped."
log "gate: checking for seed debris (scripts/check-seed-debris.sh --local, read-only) ..."
DEBRIS_RC=0
bash "$DEBRIS_SCRIPT" --local || DEBRIS_RC=$?
[ "$DEBRIS_RC" -eq 0 ] \
  || die "gate: seed-debris check FAILED (exit $DEBRIS_RC) — the counts above are not all 0; a deploy must not carry seed debris forward. Nothing was built or swapped."
log "gate: no seed debris ✔ (the four counts above are all 0)"

# ── 5. build (pre-swap: a failure here leaves the old container serving) ─────
PHASE="built"
log "snapshotting current image as :previous (rollback target)"
docker tag samenerp-app:latest samenerp-app:previous 2>/dev/null \
  || log "no current :latest image — rollback will be unavailable this run"

# The vestigial compose nginx (port 80 is owned by system nginx) may linger in
# 'created' state from earlier manual ups; it never starts under its profile.
docker rm -f samenerp-nginx-1 >/dev/null 2>&1 || true

log "building image (long: full mix compile on cache-miss) ..."
if ! (cd "$APP_DIR" && docker compose -f docker-compose.prod.yml build app); then
  die "docker build failed — old container still running (see build log above)"
fi

# ── 5b. prepare the persistent KMS key dir ───────────────────────────────────
# `runtime.exs` points `:kms_key_dir` at a dir on the app_data volume, but that
# volume is root-owned while the app runs as uid 1000(app) — so the app cannot
# create it, and because the keystore holds the `sys:bidx` sign-in key, EVERY
# login breaks the moment KMS is first used. Hit for real on 2026-09-24.
# Idempotent: `mkdir -p` + `chown` on an existing dir is a no-op.
KEY_UID="$(docker run --rm --entrypoint id samenerp-app:latest -u app 2>/dev/null || echo 1000)"
KEY_GID="$(docker run --rm --entrypoint id samenerp-app:latest -g app 2>/dev/null || echo 65533)"
KEY_VOL="$(docker volume ls --format '{{.Name}}' | grep -E '(^|_)app_data$' | head -1)"
if [ -n "$KEY_VOL" ]; then
  docker run --rm -u 0 --entrypoint sh -v "$KEY_VOL:/keys" samenerp-app:latest \
    -c "mkdir -p /keys/kms_keys && chown -R $KEY_UID:$KEY_GID /keys/kms_keys" \
    && log "KMS key dir ready on volume $KEY_VOL (uid $KEY_UID) " \
    || log "WARN: could not prepare the KMS key dir on $KEY_VOL — check sign-in if KMS is file-backed"
else
  log "WARN: no *_app_data volume found — skipping KMS key-dir preparation"
fi

# ── 6. swap ──────────────────────────────────────────────────────────────────
PHASE="swapped"
log "starting new container ..."
(cd "$APP_DIR" && docker compose -f docker-compose.prod.yml up -d) \
  || die "compose up failed"

# ── 7. gate: health ──────────────────────────────────────────────────────────
log "waiting for container health (max 120s) ..."
for _ in $(seq 1 60); do
  H="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$CONTAINER" 2>/dev/null || echo absent)"
  [ "$H" = "healthy" ] && break
  sleep 2
done
[ "${H:-}" = "healthy" ] || die "container not healthy after 120s (state: ${H:-absent})"
log "container healthy ✔"

# ── 8. gate: migrations actually applied ─────────────────────────────────────
# POLL instead of grepping once. Historically the entrypoint's migrate/seed eval
# booted the endpoint, so the healthcheck answered /healthz from inside that eval
# BEFORE its marker was printed: "healthy" could precede the marker, and a single
# instant grep lost that race in run 35957261969 (green at +10s, marker a moment
# later → spurious rollback). The entrypoint now runs that eval with
# PHX_SERVER=false (no listener until the real start), so the marker precedes
# health by construction — the poll stays as defence in depth rather than being
# re-derived from an ordering guarantee that a future edit could quietly drop.
# Capture the log to avoid pipefail/SIGPIPE quirks with `grep -q`.
log "waiting for 'Migration and seed complete' in the app log (max 120s) ..."
MIG_OK=""
for _ in $(seq 1 60); do
  APP_LOG="$(docker logs "$CONTAINER" 2>&1 || true)"
  case "$APP_LOG" in
    *"Migration and seed complete"*) MIG_OK=1; break ;;
  esac
  sleep 2
done
[ -n "$MIG_OK" ] \
  || die "entrypoint did not reach 'Migration and seed complete' — migrate/seed failed (it aborts the boot rather than swallowing it; check 'docker logs $CONTAINER')"
log "migrate/seed marker seen ✔"

LATEST_FILE="$(ls "$APP_DIR/priv/repo/migrations"/*.exs | sort | tail -1)"
# Version = the LEADING DIGITS only (20260922030000_add_automation_scope.exs →
# 20260922030000). Comparing the whole basename made both `[` tests error with
# "integer expected", so this gate could never fail — it passed vacuously in
# run 20260924-151315 until fixed.
LATEST_VERSION="$(basename "$LATEST_FILE" .exs)"
LATEST_VERSION="${LATEST_VERSION%%[!0-9]*}"
DB_MAX="$(docker exec "$DB_CONTAINER" psql -U postgres -d samenerp -Atc 'SELECT max(version) FROM schema_migrations' 2>/dev/null || true)"
DB_MAX="${DB_MAX:-0}" # max() over zero rows prints empty, not 0
if [ "$DB_MAX" -lt "$LATEST_VERSION" ]; then
  die "migrations behind: db max=$DB_MAX < newest file=$LATEST_VERSION ($LATEST_FILE) — the new tables would 404/500"
elif [ "$DB_MAX" -gt "$LATEST_VERSION" ]; then
  log "WARN: db schema ahead of code (db=$DB_MAX > code=$LATEST_VERSION) — a rollback deploy?"
fi
log "migrations applied (db max=$DB_MAX ≥ $LATEST_VERSION) ✔"

# ── 9. gate: HTTP smoke (5 surface paths must exist, never 404/500) ─────────
# This gate runs seconds after the container is recreated, so the first request
# can be reset while the listener is still coming up (curl exit 56 — the
# dc1ff641 deploy aborted here on an otherwise healthy release; the same probes
# answered 200/302 by hand immediately afterwards). A bare `curl` failure under
# `set -e` also exited with no message at all, hiding WHICH gate died. So: retry
# a short window on transport errors and boot-time 5xx (never a pass — only
# 200/302 can pass), and always name the gate and the last outcome when it dies.
SMOKE_ATTEMPTS=6
SMOKE_RETRY_SECONDS=2
smoke() { # path want_really (200|302)
  local path="$1" code="" rc=0 attempt
  for ((attempt = 1; attempt <= SMOKE_ATTEMPTS; attempt++)); do
    rc=0
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 "http://127.0.0.1:8080$path")" || rc=$?
    if [ "$rc" -eq 0 ]; then
      case "$code" in
        200 | 302)
          log "smoke $path → $code ✔"
          return 0
          ;;
        5??) : ;; # app still booting behind the proxy — retried below, never a pass
        *) die "gate 9 (HTTP smoke): $path → $code (expected 200/302)" ;;
      esac
    fi
    if [ "$attempt" -lt "$SMOKE_ATTEMPTS" ]; then
      if [ "$rc" -ne 0 ]; then
        log "smoke $path → curl exit $rc (attempt $attempt/$SMOKE_ATTEMPTS, listener may still be booting), retrying in ${SMOKE_RETRY_SECONDS}s"
      else
        log "smoke $path → $code (attempt $attempt/$SMOKE_ATTEMPTS, expected 200/302), retrying in ${SMOKE_RETRY_SECONDS}s"
      fi
      sleep "$SMOKE_RETRY_SECONDS"
    fi
  done
  if [ "$rc" -ne 0 ]; then
    die "gate 9 (HTTP smoke): $path → curl exit $rc after $SMOKE_ATTEMPTS attempts (expected 200/302) — nothing answered on 127.0.0.1:8080"
  fi
  die "gate 9 (HTTP smoke): $path → $code after $SMOKE_ATTEMPTS attempts (expected 200/302)"
}
smoke "/healthz"
smoke "/crm/dashboard"
smoke "/support"
smoke "/support/kb"
smoke "/settings"
smoke "/automation"

# ── 10. gate: clean app log (crash / missing-column / 500 classes) ──────────
BAD="$(docker logs "$CONTAINER" 2>&1 |
  grep -E 'Sent 500|Postgrex\.Error|column .* does not exist|\*\* \(' || true)"
[ -z "$BAD" ] || die "app log shows failures after swap:
$BAD"

# ── 11. gate: server-only secrets actually loaded ───────────────────────────
for VAR in SAMEN_RESEND_API_KEY SAMEN_AUD_EVENT_APP_ROLE; do
  VAL="$(docker exec "$CONTAINER" printenv "$VAR" 2>/dev/null || true)"
  [ -n "$VAL" ] || die "$VAR not present in container env — .env.production.local not picked up"
done
log "secrets loaded (RESEND, aud role) ✔"

# ── 12. gate: the KMS key dir is writable (file-backed adapters) ─────────────
# Guard for the 2026-09-24 incident: an unwritable/absent key dir cannot persist
# `sys:bidx`, so every login would silently fail — and only on the next login.
if [ "$(docker exec "$CONTAINER" printenv SAMEN_KMS_ADAPTER 2>/dev/null || true)" = "file_backed" ]; then
  KEY_DIR="$(docker exec "$CONTAINER" printenv SAMEN_KMS_KEY_DIR 2>/dev/null || true)"
  KEY_DIR="${KEY_DIR:-/app/data/kms_keys}"
  docker exec "$CONTAINER" sh -c "mkdir -p '$KEY_DIR' && touch '$KEY_DIR/.write_probe' && rm -f '$KEY_DIR/.write_probe'" \
    || die "KMS key dir '$KEY_DIR' is not creatable/writable by the app user — the blind-index key cannot persist, so logins would break on the next recreate"
  log "KMS key dir writable ✔ ($KEY_DIR)"
fi

# ── done ─────────────────────────────────────────────────────────────────────
log "DEPLOY OK — $TARGET_SHORT in $(( $(date +%s) - START ))s"
# Record what is ACTUALLY serving — the fast path above trusts only this.
printf '%s' "$TARGET_SHA" > "$DEPLOYED_SHA_FILE"
log "  image:  $(docker inspect -f '{{.Id}}' "$CONTAINER" | cut -c8-19)"
log "  rollback image: samenerp-app:previous ($(docker inspect -f '{{.Id}}' samenerp-app:previous 2>/dev/null | cut -c8-19 || echo none))"
log "  backup branch:  $BACKUP"
