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
#   3. WITNESS: a copy of the samenerp suite whose seam assertion is pinned to the
#      shifted date itself (`== [~D[2031-03-15]]`) also PASSES. This is the
#      non-vacuity proof for 1/2: those suites would also pass if the shift had
#      been silently ignored, this one would not. It proves the stamping site
#      (`Samen.Transformers.CoreAttributes.now/0`) actually reads the seam;
#   4. NEGATIVE CONTROL: a copy whose anchor is pinned instead (`aged_on/0` →
#      `~D[2028-06-01]`, the exact pre-fix shape) FAILS, and fails on the
#      anchor's own message ("nothing to draft"), not on a compile or config
#      error — so the green in 1/2 is not vacuous either.
#
# The shift is a fixed far-future date, so the verdict never depends on the wall
# clock: it is the same on every runner, on every day.
#
# Usage: scripts/clock_seam_test.sh        (SAMEN_CLOCK_SEAM_DATE overrides the date)
# Exit:  0 only if all four cases hold. Leaves no temp test files.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SHIFTED="${SAMEN_CLOCK_SEAM_DATE:-2031-03-15}"
SAME_DATE_FILE="samenerp/test/tmp_clock_witness_test.exs"
PINNED_FILE="samenerp/test/tmp_clock_pinned_test.exs"

pass_count=0
fail_count=0

note() { echo "== $* =="; }
ok() { echo "PASS: $*"; pass_count=$((pass_count + 1)); }
bad() { echo "FAIL: $*"; fail_count=$((fail_count + 1)); }

# Never leave a test file behind: a residue would be picked up by the app gate's
# own `mix test` and fail it for the wrong reason.
cleanup() { rm -f "$REPO_ROOT/$SAME_DATE_FILE" "$REPO_ROOT/$PINNED_FILE"; }
trap cleanup EXIT

# Shifted run of one app's file. Prints the tail of the run; returns its status.
run_shifted() {
  local app="$1"
  local file="$2"
  (
    cd "$REPO_ROOT/$app" || exit 1
    mix deps.get --quiet
    SAMEN_TEST_TODAY="$SHIFTED" MIX_ENV=test mix test "$file"
  )
}

note "samen_core finance reserve suite at a shifted today ($SHIFTED)"
out="$(run_shifted samen_core test/finance_reserve_test.exs 2>&1)"
code=$?
if [[ "$code" == 0 ]] && printf '%s' "$out" | grep -qE "Result: [0-9]+ passed$"; then
  ok "samen_core finance_reserve_test passes at $SHIFTED ($(printf '%s' "$out" | grep -oE "Result: .*" | tail -1))"
else
  bad "samen_core finance_reserve_test failed at $SHIFTED (exit $code)"
  printf '%s\n' "$out" | tail -25 | sed 's/^/    /'
fi

note "samenerp reserve suite at a shifted today ($SHIFTED)"
out="$(run_shifted samenerp test/kubeworkz_reserve_test.exs 2>&1)"
code=$?
if [[ "$code" == 0 ]] && printf '%s' "$out" | grep -qE "Result: [0-9]+ passed$"; then
  ok "samenerp kubeworkz_reserve_test passes at $SHIFTED (the receipts moved with the anchors)"
else
  bad "samenerp kubeworkz_reserve_test failed at $SHIFTED (exit $code)"
  printf '%s\n' "$out" | tail -25 | sed 's/^/    /'
fi

# ── witness: the stamping site really reads the seam ──────────────────────────────────────
# Same suite, one line changed — the ledger-date assertion now pins the SHIFTED date
# itself. Green here means rows were stamped at $SHIFTED, i.e. the run in 1/2 was not a
# silently ignored shift.
note "witness: rows are stamped at the shifted date"
sed -e 's/defmodule Samenerp.KubeworkzReserveTest do/defmodule Samenerp.TmpClockWitnessTest do/' \
    -e "s/== \\[Samen.Clock.today()\\]/== [~D[$SHIFTED]]/" \
    "$REPO_ROOT/samenerp/test/kubeworkz_reserve_test.exs" >"$REPO_ROOT/$SAME_DATE_FILE"

if grep -q "== \[~D\[$SHIFTED\]\]" "$REPO_ROOT/$SAME_DATE_FILE"; then
  # App-relative path: run_shifted already `cd`s into the app.
  out="$(run_shifted samenerp "test/tmp_clock_witness_test.exs" 2>&1)"
  code=$?
  if [[ "$code" == 0 ]] && printf '%s' "$out" | grep -qE "Result: [0-9]+ passed$"; then
    ok "a ledger row created under the shift carries $SHIFTED (the seam reaches CoreAttributes.now/0)"
  else
    bad "ledger rows were NOT stamped at $SHIFTED — the seam is not reaching the stamping site (exit $code)"
    printf '%s\n' "$out" | tail -25 | sed 's/^/    /'
  fi
else
  bad "could not build the witness (the seam assertion in kubeworkz_reserve_test.exs moved?)"
fi
rm -f "$REPO_ROOT/$SAME_DATE_FILE"

# ── negative control: a pinned anchor fails here, deterministically ──────────────────────
note "negative control: a pinned anchor must fail at the shifted today"
sed -e 's/defmodule Samenerp.KubeworkzReserveTest do/defmodule Samenerp.TmpClockPinnedTest do/' \
    -e 's/defp aged_on, do: Date.add(booked_on(), 600)/defp aged_on, do: ~D[2028-06-01]/' \
    "$REPO_ROOT/samenerp/test/kubeworkz_reserve_test.exs" >"$REPO_ROOT/$PINNED_FILE"

if grep -q "defp aged_on, do: ~D\[2028-06-01\]" "$REPO_ROOT/$PINNED_FILE"; then
  out="$(run_shifted samenerp "test/tmp_clock_pinned_test.exs" 2>&1)"
  code=$?
  if [[ "$code" != 0 ]] && printf '%s' "$out" | grep -q "nothing to draft"; then
    ok "the pre-fix pinned anchor fails on its own commit-shape, not on the calendar (exit $code, 'nothing to draft')"
  else
    bad "a pinned anchor did NOT fail deterministically (exit $code) — the shift proves nothing"
    printf '%s\n' "$out" | tail -25 | sed 's/^/    /'
  fi
else
  bad "could not build the pinned control (the derived anchor in kubeworkz_reserve_test.exs moved?)"
fi
rm -f "$REPO_ROOT/$PINNED_FILE"

# Residue: each case removes its own temp file as it finishes (the EXIT trap is the backstop
# for an interrupt); prove the tree is clean here rather than trust the trap.
leftover="$(ls "$REPO_ROOT/$SAME_DATE_FILE" "$REPO_ROOT/$PINNED_FILE" 2>/dev/null || true)"
if [[ -z "$leftover" ]]; then
  ok "no temp test files left behind"
else
  bad "temp test files left behind: $leftover"
  cleanup
fi

echo ""
echo "== clock seam (shifted today $SHIFTED): $pass_count passed, $fail_count failed =="
if [[ "$fail_count" -gt 0 ]]; then
  exit 1
fi
exit 0
