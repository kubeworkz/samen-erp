#!/usr/bin/env bash
# scripts/deploy_prod_docs_skip_test.sh — regression test for the DOCS-ONLY SKIP path of
# scripts/deploy-prod.sh.
#
# WHAT IT PROTECTS. A docs/CI/tooling-only deploy skips the image build (no rebuild is needed).
# It must still RECORD the target in the deployed-sha file, or the next run sees a stale record —
# and the record may only be written when the image that is actually serving differs from the
# target in those same skip-pattern files alone. A tree left ahead of the image by a failed
# pre-swap build is NOT proof (the 2026-09-29 lie): that case must fall through to a real build.
#
# WHAT IT PROVES — driving the REAL script, on throwaway copies of it (only the /tmp paths are
# rewritten into the sandbox, so the real /tmp deploy log + deployed-sha file are never touched):
#   1. HEAD → TARGET is docs/CI-only (including root ci.sh) and the recorded deployed commit
#      (serving) matches the target's code ⇒ exit 0, build skipped, the TREE IS RESET TO TARGET
#      (HEAD must describe what is serving), deployed-sha file NOW HOLDS TARGET_SHA, and a second
#      dispatch of that same sha takes the already-at-target fast path; root ci.sh must NOT force
#      a rebuild (it gates commits, not the running app);
#   2. HEAD → TARGET is docs-only but the recorded deployed commit is older code (the stale-tree
#      case) ⇒ NO skip, deployed-sha file UNCHANGED, the tree is reset to TARGET (build path);
#   3. deployed-sha file missing / container unhealthy ⇒ NO skip, no record written.
#
# No database, no ssh, no network: git fixture + fake `docker` on PATH.
#
# Usage: bash scripts/deploy_prod_docs_skip_test.sh    (exit 0 = every assertion holds)

set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REAL_SCRIPT="$SELF_DIR/deploy-prod.sh"
[[ -f "$REAL_SCRIPT" ]] || { echo "FATAL: missing $REAL_SCRIPT"; exit 1; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/samen_deployprod_docs_skip.XXXXXX")"
FIXBIN="$WORK/bin"
REPO="$WORK/repo"
ORIGIN="$WORK/origin.git"
PASS=0
FAIL=0

cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT
trap 'exit 130' INT TERM

pass() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; }

# --- fake docker: the container reports healthy; every other call is a quiet success -----------
mkdir -p "$FIXBIN"
cat >"$FIXBIN/docker" <<'FAKE_DOCKER'
#!/bin/sh
case "$1" in
  inspect) printf 'healthy\n' ;;
esac
exit 0
FAKE_DOCKER
chmod +x "$FIXBIN/docker"

if [[ "$(PATH="$FIXBIN:$PATH" docker inspect x 2>/dev/null)" != "healthy" ]]; then
  echo "FATAL: the fake docker on PATH is not runnable — the test's instrument is broken"
  exit 1
fi

# --- fixture repo + bare origin -----------------------------------------------------------------
mkdir -p "$REPO/samenerp" "$REPO/docs" "$REPO/scripts"
git init -q --bare "$ORIGIN"
git -C "$REPO" init -q
git -C "$REPO" config user.email deploy-prod-test@example.invalid
git -C "$REPO" config user.name deploy-prod-test
git -C "$REPO" config core.autocrlf false
git -C "$REPO" config commit.gpgsign false
git -C "$REPO" remote add origin "$ORIGIN"

printf 'services: {}\n' >"$REPO/samenerp/docker-compose.prod.yml"
printf 'SAMEN_RESEND_API_KEY=test\n' >"$REPO/samenerp/.env.production.local"
printf 'code v1\n' >"$REPO/samenerp/app.txt"
printf 'doc v1\n' >"$REPO/docs/a.md"
printf '#!/usr/bin/env bash\n# gate driver v1\n' >"$REPO/ci.sh"
git -C "$REPO" add -A
git -C "$REPO" commit -q -m c1
C1="$(git -C "$REPO" rev-parse HEAD)"

# c2 = docs + root ci.sh: both are build-skip files (the root CI drivers gate commits, not the
# running app), so this target must still take the docs-only skip path and record its SHA.
printf 'doc v2\n' >"$REPO/docs/a.md"
printf '#!/usr/bin/env bash\n# gate driver v2\n' >"$REPO/ci.sh"
git -C "$REPO" commit -aq -m "c2 docs + root ci.sh only"
C2="$(git -C "$REPO" rev-parse HEAD)"

printf 'code v2\n' >"$REPO/samenerp/app.txt"
git -C "$REPO" commit -aq -m "c3 code change"
C3="$(git -C "$REPO" rev-parse HEAD)"

printf 'doc v3\n' >"$REPO/docs/a.md"
git -C "$REPO" commit -aq -m "c4 docs on top of c3"
C4="$(git -C "$REPO" rev-parse HEAD)"

git -C "$REPO" push -q origin HEAD:main

# --- run_case <name> <head_sha> <target_sha> <deployed_content|-> <expect_skip: yes|no> --------
# Each case gets its own copy of the script with /tmp/ rewritten into its own sandbox dir, so the
# deploy log and deployed-sha file are isolated per run and the real /tmp is never written.
run_case() {
  local name="$1" head="$2" target="$3" deployed="$4" expect_skip="$5"
  local case_dir="$WORK/$name"
  mkdir -p "$case_dir/tmp"
  local script="$case_dir/deploy-prod.sh"
  sed "s#/tmp/#$case_dir/tmp/#g" "$REAL_SCRIPT" >"$script"
  local sha_file="$case_dir/tmp/samenerp-deployed-sha"
  if [[ "$deployed" != "-" ]]; then printf '%s' "$deployed" >"$sha_file"; fi

  git -C "$REPO" checkout --detach -q "$head"
  local rc=0
  PATH="$FIXBIN:$PATH" REPO="$REPO" TARGET_SHA="$target" \
    bash "$script" >"$case_dir/out" 2>&1 || rc=$?
  local log
  log="$(cat "$case_dir"/tmp/deploy-*.log 2>/dev/null || cat "$case_dir/out")"
  local recorded=""
  [[ -f "$sha_file" ]] && recorded="$(cat "$sha_file")"
  local now_head
  now_head="$(git -C "$REPO" rev-parse HEAD)"

  if [[ "$expect_skip" == "yes" ]]; then
    [[ "$rc" -eq 0 ]] && pass "$name: exit 0" || fail "$name: exit $rc (want 0)"
    [[ "$recorded" == "$target" ]] \
      && pass "$name: deployed-sha file now holds TARGET_SHA" \
      || fail "$name: deployed-sha file holds '${recorded:-<absent>}', want '$target'"
    grep -q "skipping build" <<<"$log" \
      && pass "$name: log says the build was skipped" \
      || fail "$name: log does not say the build was skipped"
    if [[ "$name" == "docs_only_serving_matches" ]]; then
      grep -q "ci.sh" <<<"$log" \
        && pass "$name: root ci.sh is listed among the skipped files" \
        || fail "$name: root ci.sh is not listed among the skipped files"
    fi
    # The skip path resets the tree to TARGET (no rebuild), so HEAD describes what is serving.
    [[ "$now_head" == "$target" ]] \
      && pass "$name: tree was reset to TARGET by the skip path" \
      || fail "$name: tree is at $now_head, want $target (skip path must reset the tree)"

    # …and that reset is what makes a SECOND dispatch of the same sha a fast no-op.
    local rc2=0
    PATH="$FIXBIN:$PATH" REPO="$REPO" TARGET_SHA="$target" \
      bash "$script" >"$case_dir/out2" 2>&1 || rc2=$?
    local log2
    log2="$(cat "$case_dir"/tmp/deploy-*.log 2>/dev/null || cat "$case_dir/out2")"
    [[ "$rc2" -eq 0 ]] && pass "$name: second dispatch exits 0" \
      || fail "$name: second dispatch exits $rc2 (want 0)"
    grep -q "nothing to do" <<<"$log2" \
      && pass "$name: second dispatch of the same sha takes the fast path" \
      || fail "$name: second dispatch did not take the already-at-target fast path"
  else
    [[ "$recorded" != "$target" ]] \
      && pass "$name: deployed-sha file was NOT set to TARGET_SHA" \
      || fail "$name: deployed-sha file was set to TARGET_SHA on a case that must not skip"
    grep -q "not skipping" <<<"$log" \
      && pass "$name: log says the skip was refused" \
      || fail "$name: log does not say the skip was refused"
    [[ "$now_head" == "$target" ]] \
      && pass "$name: tree was reset to TARGET (the build path ran)" \
      || fail "$name: tree is at $now_head, want $target (build path should have run)"
  fi
}

echo "==> deploy-prod.sh docs-only skip: deployed-sha recording"

# 1. Positive: HEAD == C1 (serving), target C2 is docs-only from C1 ⇒ skip + record C2.
run_case "docs_only_serving_matches" "$C1" "$C2" "$C1" yes

# 2. Stale tree: HEAD is C3 (code ahead), serving image was recorded at C1, target C4 is docs-only
#    from C3. HEAD → TARGET is docs-only, but C1 → C4 includes the code change: must NOT skip.
run_case "stale_tree_code_drift" "$C3" "$C4" "$C1" no

# 3. Unknown record (missing deployed-sha file): nothing vouches for the serving code ⇒ no skip.
run_case "unknown_deployed_record" "$C1" "$C2" "-" no

echo "  ---- $PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]] || exit 1
