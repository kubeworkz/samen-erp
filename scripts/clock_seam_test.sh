#!/usr/bin/env bash
# Pins the TEST-ENV CLOCK SEAM (`Samen.Clock`) by running the date-sensitive
# reserve suites at a today that is not today.
#
# WHY. `samenerp/test/kubeworkz_reserve_test.exs` pinned `assessed_on: ~D[2028-06-01]`
# and went red on 2026-12-02 with 220/221 tests passing, on a commit that changed
# no code: the 18-month cut is `assessed_on - 18 months`, and the receipt it was
# compared against was stamped by the code under test (`inserted_at` — the FIFO
# layer date). `samen_core/test/finance_reserve_test.exs` broke the same way that
# morning. A static lint sees only the anchor written down in the test; the clock
# that broke it lived in lib, so the fixture looked calendar-independent and
# passed for weeks. The only way to fail such a fixture ON ITS OWN COMMIT is to
# run the suite at a shifted today: then a pinned anchor and the stamped rows
# disagree immediately, and a derived anchor still agrees.
#
# WHAT THIS PROVES:
#   1. samen_core's `finance_reserve_test.exs` PASSES at the shifted today;
#   2. samenerp's `kubeworkz_reserve_test.exs` PASSES at the shifted today — the
#      receipts moved with the anchors, so the suite is calendar-independent;
#   3. WITNESS (`samenerp/test/support/clock_seam_witness.exs`) PASSES: a receipt
#      created under the shift really carries the shifted date and not the wall
#      clock. This is the non-vacuity proof for 1/2 — those suites would also pass
#      if the shift had been silently ignored, this one would not. It proves the
#      stamping site (`Samen.Transformers.CoreAttributes.now/0`) reads the seam;
#   3b. STAMP WITNESS (`samen_core/test/support/clock_seam_stamp_witness.exs`) PASSES:
#      every `samen_core` wall-clock site burned down so far stamps the shift on its
#      REAL stored column (batch 1: backup `verified_at`, DSAR `exported_at`, KMS
#      `created_at`, local-sink `captured_at`, timesheet `submitted_at`/`approved_at`;
#      batch 2: webhook + ingest `inserted_at`/`processed_at`, suppression and
#      deliverability-event `inserted_at`, mailbox `connected_at`/`occurred_at`/
#      `last_synced_at`, enrollment `enrolled_at`/`reply_cutoff_at`/`next_send_at`,
#      step-send `sent_at`; batch 3: leave `decided_at`, reminder `sent_at`, work-order
#      `released_at`/`completed_at`, sales-order `fulfilled_at`). The lint can only
#      prove the wall-clock read is gone; this proves the seam's value lands;
#   3c. LOGIN-FAILURE WITNESS
#      (`samen_web/test/support/clock_seam_login_failure_witness.exs`) PASSES: batch
#      2's eighth site. `Samen.Identity.LoginFailure` writes a HOST-mounted table, so
#      it is proven against `Samen.WebTest.Operator.LoginFailure` (samen_core mounts
#      no Identity domain) — the window stamps AND the window cutoff are the seam's;
#   3d. SUPPORT WITNESS (`samen_web/test/support/clock_seam_support_witness.exs`)
#      PASSES: batch 3's sixth site. `Samen.Scopes.Support.CsatSurveyDispatch` hangs
#      off the HOST's Ticket resource and samen_core ships no ticket fixture, so
#      `resolved_at` is proven against `Samen.WebTest.Support.Ticket` through the real
#      `Reads.update_ticket_status/4` path;
#   4. NEGATIVE CONTROL (`samenerp/test/support/clock_seam_pinned_anchor.exs`) FAILS,
#      on the anchor's own message ("nothing to draft") rather than a compile or
#      config error — so the green in 1/2 is not vacuous either.
#
# Both controls are CHECKED-IN fixtures under `samenerp/test/support/`, not
# generated from the live suite: a fixture copied at run time by `sed` silently
# stops proving anything the moment the assertion it copies is edited (it degrades
# to "could not build"), while a checked-in fixture either holds or the gate names
# it. They are `.exs` without a `_test` suffix, so the app suite never picks them
# up; this script is the only thing that runs them, explicitly, at a shifted today.
#
# The shift is a fixed far-future date, so the verdict never depends on the wall
# clock: it is the same on every runner, on every day.
#
# Usage: scripts/clock_seam_test.sh        (SAMEN_CLOCK_SEAM_DATE overrides the date)
# Exit:  0 only if all four cases hold. Writes nothing and leaves no residue.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SHIFTED="${SAMEN_CLOCK_SEAM_DATE:-2031-03-15}"
WITNESS_FILE="test/support/clock_seam_witness.exs"
PINNED_FILE="test/support/clock_seam_pinned_anchor.exs"
STAMP_WITNESS_FILE="test/support/clock_seam_stamp_witness.exs"
LOGIN_FAILURE_WITNESS_FILE="test/support/clock_seam_login_failure_witness.exs"
SUPPORT_WITNESS_FILE="test/support/clock_seam_support_witness.exs"

pass_count=0
fail_count=0

note() { echo "== $* =="; }
ok() { echo "PASS: $*"; pass_count=$((pass_count + 1)); }
bad() { echo "FAIL: $*"; fail_count=$((fail_count + 1)); }

# Shifted run of one app's file. Prints nothing but the tail on failure; returns status.
run_shifted() {
  local app="$1"
  local file="$2"
  (
    cd "$REPO_ROOT/$app" || exit 1
    # Same bootstrap as every tier in ci.sh: CI has this app's deps unfetched when the
    # seam step runs (the app tier fetches them afterwards), and `mix test` then aborts
    # with "dependency is not available" — which would read as a seam failure.
    mix deps.get --quiet
    SAMEN_TEST_TODAY="$SHIFTED" MIX_ENV=test mix test "$file"
  )
}

# A missing fixture is a FAILURE of this gate, named, not a quiet downgrade.
for f in "$WITNESS_FILE" "$PINNED_FILE"; do
  if [[ -f "$REPO_ROOT/samenerp/$f" ]]; then
    ok "checked-in fixture present: samenerp/$f"
  else
    bad "checked-in fixture MISSING: samenerp/$f — restore it; this gate proves nothing without it"
  fi
done

if [[ -f "$REPO_ROOT/samen_core/$STAMP_WITNESS_FILE" ]]; then
  ok "checked-in fixture present: samen_core/$STAMP_WITNESS_FILE"
else
  bad "checked-in fixture MISSING: samen_core/$STAMP_WITNESS_FILE — restore it; the burned-down stamps are unproven without it"
fi

if [[ -f "$REPO_ROOT/samen_web/$LOGIN_FAILURE_WITNESS_FILE" ]]; then
  ok "checked-in fixture present: samen_web/$LOGIN_FAILURE_WITNESS_FILE"
else
  bad "checked-in fixture MISSING: samen_web/$LOGIN_FAILURE_WITNESS_FILE — restore it; the login-failure stamps are unproven without it"
fi

if [[ -f "$REPO_ROOT/samen_web/$SUPPORT_WITNESS_FILE" ]]; then
  ok "checked-in fixture present: samen_web/$SUPPORT_WITNESS_FILE"
else
  bad "checked-in fixture MISSING: samen_web/$SUPPORT_WITNESS_FILE — restore it; the ticket resolved_at stamp is unproven without it"
fi

note "samen_core finance reserve suite at a shifted today ($SHIFTED)"
out="$(run_shifted samen_core test/finance_reserve_test.exs 2>&1)"
code=$?
if [[ "$code" == 0 ]] && printf '%s' "$out" | grep -qE "Result: [0-9]+ passed"; then
  ok "samen_core finance_reserve_test passes at $SHIFTED ($(printf '%s' "$out" | grep -oE "Result: .*" | tail -1))"
else
  bad "samen_core finance_reserve_test failed at $SHIFTED (exit $code)"
  printf '%s\n' "$out" | tail -25 | sed 's/^/    /'
fi

note "samen_core stamp witness: each burned-down site carries the shifted instant"
out="$(run_shifted samen_core "$STAMP_WITNESS_FILE" 2>&1)"
code=$?
witness_passed=$(printf '%s' "$out" | grep -oE "Result: [0-9]+ passed" | tail -1)
if [[ "$code" == 0 ]] && [[ "$witness_passed" == "Result: 17 passed" ]]; then
  ok "samen_core stamp witness passes at $SHIFTED ($witness_passed — the seam reaches all eighteen batch-1/2/3 stamps)"
else
  bad "samen_core stamp witness failed at $SHIFTED (exit $code, ${witness_passed:-no Result line}) — a burned-down stamp is not reading Samen.Clock, or the override was ignored"
  printf '%s\n' "$out" | tail -30 | sed 's/^/    /'
fi

note "samen_web login-failure witness: the durable window is stamped from the seam"
out="$(run_shifted samen_web "$LOGIN_FAILURE_WITNESS_FILE" 2>&1)"
code=$?
failure_passed=$(printf '%s' "$out" | grep -oE "Result: [0-9]+ passed" | tail -1)
if [[ "$code" == 0 ]] && [[ "$failure_passed" == "Result: 2 passed" ]]; then
  ok "samen_web login-failure witness passes at $SHIFTED ($failure_passed — window stamps and cutoff are the seam's)"
else
  bad "samen_web login-failure witness failed at $SHIFTED (exit $code, ${failure_passed:-no Result line}) — LoginFailure's window is not reading Samen.Clock, or samen_web's test env ignored the shift"
  printf '%s\n' "$out" | tail -30 | sed 's/^/    /'
fi

note "samen_web support witness: a resolved ticket is stamped from the seam"
out="$(run_shifted samen_web "$SUPPORT_WITNESS_FILE" 2>&1)"
code=$?
support_passed=$(printf '%s' "$out" | grep -oE "Result: [0-9]+ passed" | tail -1)
if [[ "$code" == 0 ]] && [[ "$support_passed" == "Result: 2 passed" ]]; then
  ok "samen_web support witness passes at $SHIFTED ($support_passed — ticket resolved_at is the seam's)"
else
  bad "samen_web support witness failed at $SHIFTED (exit $code, ${support_passed:-no Result line}) — CsatSurveyDispatch's resolved_at is not reading Samen.Clock, or samen_web's test env ignored the shift"
  printf '%s\n' "$out" | tail -30 | sed 's/^/    /'
fi

note "samenerp reserve suite at a shifted today ($SHIFTED)"
out="$(run_shifted samenerp test/kubeworkz_reserve_test.exs 2>&1)"
code=$?
if [[ "$code" == 0 ]] && printf '%s' "$out" | grep -qE "Result: [0-9]+ passed"; then
  ok "samenerp kubeworkz_reserve_test passes at $SHIFTED (the receipts moved with the anchors)"
else
  bad "samenerp kubeworkz_reserve_test failed at $SHIFTED (exit $code)"
  printf '%s\n' "$out" | tail -25 | sed 's/^/    /'
fi

# ── witness: the stamping site really reads the seam ──────────────────────────────────────
note "witness: rows are stamped at the shifted date"
out="$(run_shifted samenerp "$WITNESS_FILE" 2>&1)"
code=$?
if [[ "$code" == 0 ]] && printf '%s' "$out" | grep -qE "Result: 1 passed"; then
  ok "a receipt created under the shift carries $SHIFTED (the seam reaches CoreAttributes.now/0)"
else
  bad "the witness fixture did not pass at $SHIFTED (exit $code) — rows are not being stamped through Samen.Clock"
  printf '%s\n' "$out" | tail -25 | sed 's/^/    /'
fi

# ── negative control: a pinned anchor fails here, deterministically ──────────────────────
note "negative control: a pinned anchor must fail at the shifted today"
out="$(run_shifted samenerp "$PINNED_FILE" 2>&1)"
code=$?
if [[ "$code" != 0 ]] && printf '%s' "$out" | grep -q "nothing to draft"; then
  ok "the pre-fix pinned anchor fails on its own commit-shape, not on the calendar (exit $code, 'nothing to draft')"
else
  bad "a pinned anchor did NOT fail deterministically (exit $code) — either the shift proves nothing, or the run never reached the assertion (missing deps, bad config); output above"
  printf '%s\n' "$out" | tail -25 | sed 's/^/    /'
fi

echo ""
echo "== clock seam (shifted today $SHIFTED): $pass_count passed, $fail_count failed =="
if [[ "$fail_count" -gt 0 ]]; then
  exit 1
fi
exit 0
