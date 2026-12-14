#!/usr/bin/env bash
# scripts/seed_debris_selftest_test.sh — regression test for the --self-test contract of
# scripts/check-seed-debris.sh.
#
# WHY. Three callers trust that contract: scripts/deploy.sh, scripts/deploy-prod.sh and
# .github/workflows/seed-debris.yml. The two deploy gates run `--self-test` FIRST and refuse the
# target unless it exits exactly 1, because a script that always exits 0 (like the one before
# c1bbb281) cannot gate a deploy. `--self-test` feeds a fixed table with known debris through the
# script's own parser, so an edit to the parser, or to the sample table, could quietly turn that 1
# into a 0 or a 2 — the gate would then refuse every deploy, or (worse) the sample would drift away
# from the table the parser is meant to read and nobody would notice until a release was blocked.
# This test fails at that edit instead.
#
# WHAT IT PROVES — driving the REAL script, on throwaway COPIES of it:
#   1. `--self-test` exits 1 (the status the two deploy gates require);
#   2. it never reaches the network: with DEPLOY_HOST pointed at an unroutable address the answer
#      is still 1, so a future edit that runs the query in self-test mode fails here;
#   3. NEGATIVE CONTROL (a): a copy whose sample counts are all 0 exits 0 — so the 1 in (1) is the
#      parser reporting debris, not "any non-zero status";
#   4. NEGATIVE CONTROL (b): a copy whose sample row holds a word instead of a number exits 2 — a
#      broken parse is reported as unreadable, never as a passing gate.
#
# No database, no ssh, no network: every run uses an unroutable DEPLOY_HOST.
#
# Usage: bash scripts/seed_debris_selftest_test.sh    (exit 0 = every assertion holds)

set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$SELF_DIR/check-seed-debris.sh"
[[ -f "$SCRIPT" ]] || { echo "FATAL: missing $SCRIPT"; exit 1; }

# Unroutable on purpose (RFC 5737 documentation range): a self-test that connects must fail here.
export DEPLOY_HOST="203.0.113.9"
export DB_CONTAINER="definitely-not-a-container"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/samen_seed_debris_selftest.XXXXXX")"
PASS=0
FAIL=0

cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT
trap 'exit 130' INT TERM

pass() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; }

# Run a script copy's --self-test with a ceiling, so a copy that tries to connect cannot hang the
# gate. Prints its exit status on stdout; 124 means it timed out (a failure for every assertion).
run_selftest() {
  local file="$1" rc=0
  if command -v timeout >/dev/null 2>&1; then
    timeout 30 bash "$file" --self-test >/dev/null 2>&1 || rc=$?
  else
    bash "$file" --self-test >/dev/null 2>&1 || rc=$?
  fi
  printf '%s\n' "$rc"
}

# Rewrite the counts in the sample table: the one line under the dashed separator of the
# --self-test heredoc. `replacement` is literal text (e.g. "0 | 0 | 0 | 0" or "n/a | 1 | 1 | 0").
mutate_sample_row() {
  local src="$1" dest="$2" replacement="$3"
  awk -v repl="$replacement" '
    { print }
    /^-+(\+-+)+$/ { print "@@ROW@@"; getline; print "@@SKIP@@" }
  ' "$src" | awk -v repl="$replacement" '
    /^@@ROW@@$/ { print "           " repl; next }
    /^@@SKIP@@$/ { next }
    { print }
  ' > "$dest"
}

assert_rc() {
  local label="$1" got="$2" want="$3"
  if [[ "$got" == "$want" ]]; then
    pass "$label (exit $got)"
  else
    fail "$label (exit $got, want $want)"
  fi
}

echo "==> seed-debris --self-test contract (scripts/check-seed-debris.sh)"

# 1 + 2. The real script: exit 1, and it does not reach the network.
assert_rc "--self-test on the real script exits 1" "$(run_selftest "$SCRIPT")" 1

# 3. Negative control (a): sample debris zeroed ⇒ exit 0. The 1 above is the parser's verdict.
ZEROED="$WORK/zeroed.sh"
mutate_sample_row "$SCRIPT" "$ZEROED" "0 | 0 | 0 | 0"
chmod +x "$ZEROED"
if [[ "$(grep -c '@@' "$ZEROED")" != "0" ]]; then
  fail "the sample-table rewrite left markers behind — this test cannot vouch for the control"
else
  assert_rc "negative control: sample counts all 0 exits 0 (the probe can fail)" \
    "$(run_selftest "$ZEROED")" 0
fi

# 4. Negative control (b): a word in the counts ⇒ exit 2, never 1 and never 0.
WORDED="$WORK/worded.sh"
mutate_sample_row "$SCRIPT" "$WORDED" "n/a | 1 | 1 | 0"
chmod +x "$WORDED"
assert_rc "negative control: an unreadable sample row exits 2 (not a pass, not a gate)" \
  "$(run_selftest "$WORDED")" 2

echo ""
if [[ "$FAIL" -ne 0 ]]; then
  echo "SEED-DEBRIS SELFTEST: FAILED ($FAIL failed, $PASS passed)"
  echo "  A change to the parser or the sample table in scripts/check-seed-debris.sh broke the"
  echo "  --self-test contract that scripts/deploy.sh, scripts/deploy-prod.sh and the Seed debris"
  echo "  workflow rely on. Repair the script; do not relax this test."
  exit 1
fi

echo "SEED-DEBRIS SELFTEST: PASSED ($PASS assertions)"
