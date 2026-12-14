#!/usr/bin/env bash
# scripts/deploy.sh — production deploy, OPERATOR side (the half that does not need a GitHub runner).
#
# WHY THIS EXISTS
#   .github/workflows/deploy.yml is the routine path — an operator dispatches it on a CI-green
#   commit (it is MANUAL-ONLY: a green CI run on main deploys nothing by itself) — but a workflow
#   can only run once GitHub hands it a runner. When the hosted pool is saturated, both the CI job
#   and the deploy job sit `queued` with no runner assigned, and the release is blocked on
#   infrastructure that has nothing to do with the release (observed 2026-10-13: CI queued 17+ min
#   with 0 running).
#   This script is the same deploy WITHOUT that dependency. It is not a second deploy
#   implementation: all of the real work — sync to the release commit, build, swap, health/migration/
#   smoke/secrets gates, automatic rollback — stays in scripts/deploy-prod.sh, which runs on the
#   server. This script only performs the ssh the workflow would perform, plus the gate check.
#
#   git show <sha>:scripts/deploy-prod.sh | ssh ubuntu@65.109.232.89 "TARGET_SHA=<sha> bash -s"
#   (the script comes from the TARGET COMMIT, not the working copy — see LINE ENDINGS below)
#
# THE GATE (fail-honest: the deploy REFUSES to run without one of these two)
#   default       CI must have ALREADY passed for that exact SHA. Read from the GitHub API, which
#                 is always reachable and needs no runner — but it does need CI to have finished,
#                 so it cannot unblock a run stuck in the queue.
#   --local-gate  run the SAME gate CI runs (`bash ./ci.sh`) here, on that exact commit, and deploy
#                 only if it exits 0. This is the path that does not wait for a runner. It is a
#                 substitution of EXECUTOR, not of the gate: same script, same commit. It requires a
#                 clean tree at exactly the target commit, because gating anything else would prove
#                 nothing about what gets deployed.
#
#   There is deliberately no "deploy anyway" bypass: an unvalidated release is the exact thing the
#   gate exists to prevent. If you believe the gate is wrong, fix the gate.
#
#   --local-gate is SPENDY: the gate is a sequence of INDEPENDENT tiers and costs ~90 minutes on a
#   Windows checkout — long enough that an operator waits it out instead of running it. So it
#   NARROWS by default: scripts/ci_tiers.sh derives the tier set from the diff and ci.sh runs only
#   those (SAMEN_CI_TIERS=<csv>), while the preflights and every cross-cutting verifier still run.
#
#   The baseline that makes narrowing SOUND is evidence, not an assumption: a tier may be skipped
#   only because the code it covers was already validated at the baseline commit. So the baseline
#   is the newest ancestor of the target for which CI itself concluded SUCCESS. If there is no such
#   ancestor — no gh, no network, no successful run, rewritten history — there is nothing to vouch
#   for and the FULL gate runs. `--since <ref>` replaces that with the operator's own attestation;
#   `--full-gate` ignores narrowing entirely.
#
#   A narrowed run is never dressed up as the full gate: ci.sh labels its verdict `TIER SUBSET`,
#   and this script logs which tiers were skipped and on what basis they could be skipped.
#
#   Narrowing also happens in CI (its `tiers` job derives a set for the push diff and puts it in
#   the gate job's NAME, "Full CI (<tiers>)"), so the DEFAULT gate reads that name and accepts
#   only "Full CI" (runs from before this, which ran everything) or "Full CI (all)". A run named
#   "Full CI (core)" and the like is a narrowed green: it is REFUSED here as a full verdict, and
#   the message names the tiers it did cover. Use --local-gate --full-gate, or wait for a run
#   named "Full CI (all)".
#
# LINE ENDINGS (why the script does not come from the working copy)
#   deploy-prod.sh reaches the server on STDIN, so the server's bash parses those bytes verbatim.
#   A CRLF checkout — `core.autocrlf=true` on Windows — makes `set -o pipefail\r` fail before
#   anything is synced: "set: pipefail\r: invalid option name". So the bytes sent are read from the
#   TARGET COMMIT's blob (`git show <sha>:scripts/deploy-prod.sh`), not from the working copy, and
#   any CR is stripped before they go out. The runner-less path therefore does not depend on the
#   operator's line-ending settings, and a dirty local copy can never be what gets deployed.
#
# THE DEBRIS GATE (step 2b, after the gate above and before the ssh)
#   scripts/check-seed-debris.sh runs the four seed-debris counts read-only against production and
#   exits 1 when one is not 0, 2 when it cannot read them. Either one refuses the deploy, so a
#   deploy never carries seed debris forward and never disagrees with the cron/CI check. The script
#   is read from the TARGET COMMIT's blob (CR stripped, like deploy-prod.sh) and runs read-only;
#   this gate trusts only its exit status, because the script parses its own table.
#   A script that always exits 0 (like the one before c1bbb281) cannot gate, so the target's
#   script must pass `--self-test`: it runs the parser over a fixed table with known debris and
#   exits 1. No table is parsed here and no wording is matched, so a change to the table format
#   is made in one file.
#   The workflow path (.github/workflows/deploy.yml) runs deploy-prod.sh on the server, which
#   gates on the same script with --local (docker exec instead of ssh) before it builds. Both
#   paths therefore run the same SQL; neither re-implements it.
#
# NOT VERIFIED BY THIS SCRIPT: deploy-prod.sh's own server-side gates (health, migrations, smoke,
#   secrets) and its rollback. Those still run and still decide — this script adds no trust in them.
#
# Usage:
#   scripts/deploy.sh [--sha <sha>] [--local-gate] [--since <ref>] [--full-gate]
#                     [--host <user@host>] [--key <path>] [--pin-host-key] [--dry-run]
#
#   --sha <sha>       deploy this commit (default: origin/main after a fetch)
#   --local-gate      validate by running ./ci.sh here instead of reading CI's verdict
#   --since <ref>     with --local-gate: narrow against this baseline instead of the newest
#                     CI-validated ancestor (an attestation — you are vouching for it)
#   --full-gate       with --local-gate: run every tier; no narrowing
#   --host <target>   ssh target (default: $DEPLOY_HOST or ubuntu@65.109.232.89)
#   --key <path>      ssh identity file (default: none — use your agent/default keys)
#   --pin-host-key    append the host's pinned ed25519 key to known_hosts if it is missing
#   --dry-run         do the resolve + gate, print the exact command, then STOP (never connects)
#
# Exit: 0 deployed (or --dry-run reached the ssh step), non-zero otherwise.
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEPLOY_HOST_DEFAULT="${DEPLOY_HOST:-ubuntu@65.109.232.89}"
# The same pinned host key the workflow trusts (single trust anchor, in two places on purpose: a
# deploy must not depend on the workflow file being readable to know who it is talking to).
PINNED_HOST_KEY='65.109.232.89 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDCica1GLo+FC+WEsWXNn5IFKLeZ63y3HJHAOFP+XkgO'

TARGET_SHA=""
LOCAL_GATE=0
SINCE=""
FULL_GATE=0
HOST="$DEPLOY_HOST_DEFAULT"
KEY=""
PIN_HOST_KEY=0
DRY_RUN=0
START="$(date +%s)"

log() { printf '[deploy-operator %s] %s\n' "$(date -u +%H:%M:%S)" "$*"; }
die() {
  log "FAIL: $*"
  exit 1
}

usage() {
  sed -n '/^# Usage:/,/^# Exit:/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --sha)
      [[ $# -ge 2 ]] || die "--sha needs a value"
      TARGET_SHA="$2"
      shift 2
      ;;
    --local-gate)
      LOCAL_GATE=1
      shift
      ;;
    --since)
      [[ $# -ge 2 ]] || die "--since needs a value"
      SINCE="$2"
      shift 2
      ;;
    --full-gate)
      FULL_GATE=1
      shift
      ;;
    --host)
      [[ $# -ge 2 ]] || die "--host needs a value"
      HOST="$2"
      shift 2
      ;;
    --key)
      [[ $# -ge 2 ]] || die "--key needs a value"
      KEY="$2"
      shift 2
      ;;
    --pin-host-key)
      PIN_HOST_KEY=1
      shift
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *) die "unknown argument: $1 (try --help)" ;;
  esac
done

# Narrowing knobs are meaningless on the default gate (which reads CI's verdict for the EXACT
# sha, a full-gate result). Refuse rather than silently ignore them — a knob that does nothing
# while appearing to do something is how an operator talks themselves into a weaker gate.
if [ "$LOCAL_GATE" -eq 0 ]; then
  [ -z "$SINCE" ] || die "--since only applies to --local-gate (the default gate reads CI's verdict for the exact SHA — there is nothing to narrow)"
  [ "$FULL_GATE" -eq 0 ] || die "--full-gate only applies to --local-gate (the default gate is already CI's full gate)"
fi

[ -f "$REPO_ROOT/scripts/deploy-prod.sh" ] || die "not a samen checkout: $REPO_ROOT (no scripts/deploy-prod.sh)"

# ── 1. resolve the target commit ──────────────────────────────────────────────
cd "$REPO_ROOT"
git rev-parse --git-dir >/dev/null 2>&1 || die "$REPO_ROOT is not a git checkout"

if [ -z "$TARGET_SHA" ]; then
  log "no --sha given: fetching origin and deploying origin/main"
  git fetch --quiet origin || die "git fetch failed (network / remote)"
  TARGET_SHA="$(git rev-parse origin/main)" || die "could not resolve origin/main"
fi
git cat-file -e "$TARGET_SHA^{commit}" 2>/dev/null \
  || die "TARGET_SHA=$TARGET_SHA is not a commit in this checkout (fetch it first)"
SHA="$(git rev-parse "$TARGET_SHA^{commit}")"
SHORT="$(git rev-parse --short "$SHA")"
log "target: $SHORT ($(git log -1 --format=%s "$SHA"))"

# ── 2. the gate ───────────────────────────────────────────────────────────────
SLUG="$(git remote get-url origin 2>/dev/null |
  sed -E 's#^(git@github\.com:|https://github\.com/)##; s#\.git$##')"
[[ "$SLUG" == */* ]] || SLUG="$(gh repo view --json nameWithOwner -q .nameWithOwner 2>/dev/null || true)"

# ci_validated_ancestor <sha> — the NEWEST ancestor of <sha> for which CI concluded SUCCESS, or
# nothing when there is nothing to vouch for (no gh, no network, no successful run, rewritten
# history). This is the only basis on which tiers may be skipped: a tier is skipped because CI
# validated the code it covers at this commit — never because we assume it still passes. Empty
# output is a REFUSAL to narrow, not an error, so it is returned on every path.
ci_validated_ancestor() {
  local target="$1" sha
  command -v gh >/dev/null 2>&1 || return 0
  [ -n "$SLUG" ] || return 0
  # Newest first, so the first one that turns out to be an ancestor is the newest ancestor.
  for sha in $(gh api "repos/$SLUG/actions/workflows/ci.yml/runs?status=success&per_page=50" \
    --jq '.workflow_runs[].head_sha' 2>/dev/null); do
    if git merge-base --is-ancestor "$sha" "$target" 2>/dev/null; then
      printf '%s' "$sha"
      return 0
    fi
  done
  return 0
}

if [ "$LOCAL_GATE" -eq 1 ]; then
  # Substituting the EXECUTOR, not the gate: require that what we are about to gate is what we are
  # about to deploy. A dirty tree or a different HEAD would validate something else entirely.
  DIRTY="$(git status --porcelain --untracked-files=no)"
  [ -z "$DIRTY" ] || die "--local-gate needs a clean tree — commit or stash first:
$DIRTY"
  HEAD_SHA="$(git rev-parse HEAD)"
  [ "$HEAD_SHA" = "$SHA" ] \
    || die "--local-gate gates the CHECKED-OUT commit, but HEAD is $(git rev-parse --short "$HEAD_SHA") and the target is $SHORT. Check out the target (git checkout $SHORT) or pass --sha $HEAD_SHA."

  # ── which tiers does THIS change actually need? ────────────────────────────────────────────
  # Same script, same commit: what changes is how many of its independent tiers run. The
  # baseline is derived (or attested) and the selector is allowed to refuse — see the header.
  GATE_SINCE="$SINCE"
  GATE_BASIS=""
  if [ "$FULL_GATE" -eq 1 ]; then
    GATE_BASIS=""
  elif [ -n "$GATE_SINCE" ]; then
    GATE_BASIS="--since $GATE_SINCE, as attested by the operator"
  else
    GATE_SINCE="$(ci_validated_ancestor "$SHA")"
    GATE_BASIS="the newest ancestor CI validated"
  fi

  TIERS="all"
  if [ "$FULL_GATE" -eq 0 ] && [ -n "$GATE_SINCE" ]; then
    log "gate: narrowing to $GATE_BASIS — the [ci-tiers] lines below are this decision's reasoning"
    TIERS="$(bash "$REPO_ROOT/scripts/ci_tiers.sh" --repo "$REPO_ROOT" --since "$GATE_SINCE" "$SHA")" || TIERS="all"
  fi
  [ -n "$TIERS" ] || TIERS="all"   # an empty answer is a refusal to narrow, never a subset

  if [ "$TIERS" = "all" ]; then
    GATE_ENV=""
    GATE_LABEL="the FULL gate"
    if [ "$FULL_GATE" -eq 1 ]; then
      log "gate: --full-gate — running the FULL gate (bash ./ci.sh) on $SHORT (~90 min)"
    else
      log "gate: no tier subset could be vouched for — running the FULL gate (bash ./ci.sh) on $SHORT (~90 min)"
    fi
  else
    GATE_ENV="$TIERS"
    GATE_LABEL="TIER SUBSET $TIERS"
    log "gate: running only the tiers this change needs (SAMEN_CI_TIERS=$TIERS) on $SHORT"
    log "gate: SKIPPED tiers are not re-run here; each is skipped because the baseline above already validated the code it covers."
  fi

  GATE_RC=0
  if [ -n "$GATE_ENV" ]; then
    SAMEN_CI_TIERS="$GATE_ENV" bash "$REPO_ROOT/ci.sh" || GATE_RC=$?
  else
    bash "$REPO_ROOT/ci.sh" || GATE_RC=$?
  fi
  [ "$GATE_RC" -eq 0 ] \
    || die "local ./ci.sh FAILED on $SHORT ($GATE_LABEL, exit $GATE_RC) — refusing to deploy an unvalidated commit"

  if [ "$GATE_ENV" = "" ]; then
    log "gate: local ./ci.sh PASSED on $SHORT ✔ (the full gate — no GitHub runner involved)"
  else
    log "gate: local ./ci.sh PASSED on $SHORT ✔ ($GATE_LABEL — not the full gate; no GitHub runner involved)"
  fi
else
  [ -n "$SLUG" ] || die "cannot determine the GitHub repo (no origin remote, gh unavailable) — use --local-gate"
  command -v gh >/dev/null 2>&1 || die "gh is not installed, so CI's verdict cannot be read — use --local-gate"

  log "gate: asking GitHub for CI's verdict on $SHORT (no runner needed for this call)"
  VERDICT="$(gh api "repos/$SLUG/actions/workflows/ci.yml/runs?head_sha=$SHA&per_page=30" \
    --jq '[.workflow_runs[]] | sort_by(.created_at) | reverse | .[0] | "\(.conclusion // .status)|\(.id)|\(.created_at)"' 2>/dev/null)"
  [ -n "$VERDICT" ] || die "could not read CI runs for $SHORT from $SLUG (gh auth? network?) — use --local-gate"

  STATE="${VERDICT%%|*}"
  RUN_ID="$(printf '%s' "$VERDICT" | cut -d'|' -f2)"
  case "$STATE" in
    success)
      # A CI success is a verdict for the WHOLE gate only if the job that passed ran the whole
      # gate. ci.yml names that job "Full CI (<tiers>)" (see its `tiers` job), so the tier set a
      # run actually executed is readable from the API without opening a log. A narrowed run —
      # docs, tooling — is a green that must not be debited as the full gate: it never ran the app
      # tiers. Runs from before that change are named plainly "Full CI" and did run everything, so
      # they still count.
      GATE_JOB="$(gh api "repos/$SLUG/actions/runs/$RUN_ID/jobs?per_page=100" \
        --jq '[.jobs[] | select(.name | startswith("Full CI"))] | sort_by(.started_at) | reverse | .[0].name // ""' 2>/dev/null)"
      case "$GATE_JOB" in
        "Full CI" | "Full CI (all)")
          log "gate: CI run $RUN_ID concluded SUCCESS for $SHORT ✔ (\"$GATE_JOB\" — the full gate)"
          ;;
        "")
          die "could not read which job CI run $RUN_ID ran for $SHORT (gh auth? network?) — an unreadable run is not a full verdict. Re-run with --local-gate to run the full gate here."
          ;;
        *)
          GATE_TIERS="$(printf '%s' "$GATE_JOB" | sed 's/^Full CI (\(.*\))$/\1/')"
          log "gate: CI run $RUN_ID passed for $SHORT, but as \"$GATE_JOB\" — that is a SUBSET, not the full gate"
          die "CI validated only '$GATE_TIERS' on $SHORT. A narrowed CI green is not a full gate: re-run with --local-gate --full-gate to run the whole gate here, or wait for a run named \"Full CI (all)\"."
          ;;
      esac
      ;;
    null | "")
      log "gate: CI has produced no run for $SHORT yet (queued/not started)"
      die "CI has NOT validated $SHORT — a queued run means no runner was assigned. Re-run with --local-gate to run the same gate here instead of waiting for GitHub's pool."
      ;;
    queued | in_progress | requested | waiting | pending)
      log "gate: CI run $RUN_ID is still '$STATE' for $SHORT — it is waiting on a runner"
      die "CI has NOT validated $SHORT yet. Re-run with --local-gate to run the same gate here instead of waiting for GitHub's pool."
      ;;
    *)
      log "gate: CI run $RUN_ID concluded '$STATE' for $SHORT"
      die "CI did NOT pass for $SHORT. Fix the failure (or re-run CI), then deploy — an unvalidated release is what the gate is for."
      ;;
  esac
fi

# ── 2b. gate: no seed debris in production ───────────────────────────────────
# A deploy must not carry a dirty database forward, and it must not disagree with the check a
# cron job or a CI step runs. scripts/check-seed-debris.sh sends the four counts read-only and
# exits 1 when one is not 0, 2 when it cannot read them — either one refuses the deploy.
# The script comes from the TARGET COMMIT's blob for the same reason deploy-prod.sh does: a CRLF
# checkout would make bash mis-parse its first `set -o pipefail` line, which would look like a
# debris failure. Both temp files are removed on every exit path.
cleanup_tmp() {
  [ -z "${DEBRIS_TMP:-}" ] || rm -f "$DEBRIS_TMP"
  [ -z "${SCRIPT_TMP:-}" ] || rm -f "$SCRIPT_TMP"
  return 0
}
trap cleanup_tmp EXIT

if [ "$DRY_RUN" -eq 1 ]; then
  log "gate: --dry-run would also run this, just before the ssh (it fails the deploy on a non-zero count):"
  printf '  DEBRIS_TMP=$(mktemp /tmp/samen-seed-debris.XXXXXX)\n  git show %s:scripts/check-seed-debris.sh | sed "s/\\r$//" > "$DEBRIS_TMP"\n  bash "$DEBRIS_TMP" --self-test   # must exit 1, or the script cannot report a failure\n  bash "$DEBRIS_TMP"              # exit 1 or 2 => die, nothing is sent\n' "$SHORT"
else
  DEBRIS_TMP="$(mktemp "${TMPDIR:-/tmp}/samen-seed-debris.XXXXXX")" \
    || die "could not create a temp file for scripts/check-seed-debris.sh"
  git -C "$REPO_ROOT" show "$SHA:scripts/check-seed-debris.sh" 2>/dev/null | sed 's/\r$//' > "$DEBRIS_TMP"
  [ "$?" -eq 0 ] && [ -s "$DEBRIS_TMP" ] \
    || die "could not read scripts/check-seed-debris.sh from $SHORT (git show failed) — refusing to deploy without the debris check"
  # A script from before c1bbb281 prints the counts and ALWAYS exits 0, so its exit alone cannot
  # gate a deploy — hit for real while adding this gate: deploying 3c17a7a ran the old script,
  # showed 1/1/1/0, and the deploy went ahead. The guard is the script's own --self-test: it runs
  # the parser over a fixed table with known debris and must exit 1. An always-zero script ignores
  # the flag, runs the query and exits 0, so it is refused. No table is parsed here and no wording
  # is matched, so the parsing and the table format live in one place: that script.
  SELFTEST_RC=0
  bash "$DEBRIS_TMP" --self-test >/dev/null 2>&1 || SELFTEST_RC=$?
  [ "$SELFTEST_RC" -eq 1 ] \
    || die "scripts/check-seed-debris.sh in $SHORT failed its --self-test (exit $SELFTEST_RC, want 1), so it cannot gate the deploy — deploy a commit whose script can report a failure"
  log "gate: checking production for seed debris (scripts/check-seed-debris.sh, read-only) ..."
  DEBRIS_RC=0
  bash "$DEBRIS_TMP" || DEBRIS_RC=$?
  [ "$DEBRIS_RC" -eq 0 ] \
    || die "gate: seed-debris check FAILED on production (exit $DEBRIS_RC) — the counts above are not all 0; the deploy would carry them forward. Look at them first, then re-run."
  log "gate: no seed debris in production ✔ (the four counts above are all 0)"
fi

# ── 3. transport: the same ssh the workflow performs ─────────────────────────
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=15)
[ -n "$KEY" ] && SSH_OPTS+=(-i "$KEY")
if [ "$PIN_HOST_KEY" -eq 1 ]; then
  mkdir -p "$HOME/.ssh"
  if ! grep -qF "${PINNED_HOST_KEY%% *}" "$HOME/.ssh/known_hosts" 2>/dev/null; then
    printf '%s\n' "$PINNED_HOST_KEY" >> "$HOME/.ssh/known_hosts"
    log "pinned $HOST's ed25519 host key into ~/.ssh/known_hosts"
  else
    log "host key for $HOST already present in ~/.ssh/known_hosts"
  fi
fi

log "deploying $SHORT to $HOST via scripts/deploy-prod.sh (server-side build/gates/rollback)"
if [ "$DRY_RUN" -eq 1 ]; then
  log "--dry-run: stopping before ssh. Would run:"
  printf '  git show %s:scripts/deploy-prod.sh | sed "s/\\r$//" | ssh %s %s "TARGET_SHA=%s bash -s"\n' \
    "$SHORT" "${SSH_OPTS[*]}" "$HOST" "$SHA"
  log "gate satisfied for $SHORT; nothing was deployed"
  exit 0
fi

# The script is taken from the TARGET COMMIT (never the working copy) and CR is stripped, so a
# CRLF checkout cannot break the server's parse of `set -o pipefail` — see LINE ENDINGS above.
# Written to a temp file rather than piped straight into ssh so that a failure to read the blob is
# reported here, not mistaken for a server-side deploy failure halfway through.
SCRIPT_TMP="$(mktemp "${TMPDIR:-/tmp}/samen-deploy-prod.XXXXXX")" \
  || die "could not create a temp file for the deploy script"
git -C "$REPO_ROOT" show "$SHA:scripts/deploy-prod.sh" 2>/dev/null | sed 's/\r$//' > "$SCRIPT_TMP"
[ "$?" -eq 0 ] && [ -s "$SCRIPT_TMP" ] \
  || die "could not read scripts/deploy-prod.sh from $SHORT (git show failed) — nothing was sent"
if grep -q $'\r' "$SCRIPT_TMP" 2>/dev/null; then
  die "deploy-prod.sh still contains CR after normalisation — refusing to send a script the server's bash may mis-parse"
fi
case "$(head -1 "$SCRIPT_TMP")" in
  '#!'*) ;;
  *) die "deploy-prod.sh does not start with a shebang — refusing to send it" ;;
esac

ssh "${SSH_OPTS[@]}" "$HOST" "TARGET_SHA=$SHA bash -s" < "$SCRIPT_TMP"
RC=$?
if [ "$RC" -ne 0 ]; then
  die "server-side deploy FAILED for $SHORT (exit $RC) — see the deploy log above; deploy-prod.sh rolls back on its own gates"
fi
log "DEPLOY OK — $SHORT in $(( $(date +%s) - START ))s (operator path, no GitHub runner used)"
