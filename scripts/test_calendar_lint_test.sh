#!/usr/bin/env bash
# Pins scripts/test_calendar_lint.exs — the TEST-CALENDAR contract of the root gate.
#
# WHY. CI went red on `9ac03afb`'s ancestors with 220/221 samenerp tests passing, on a commit
# that changed no code: `kubeworkz_reserve_test.exs` drafted a write-down with
# `assessed_on: ~D[2028-06-01]` while the receipt it assessed was stamped by the code under test
# (`Date.utc_today/0`). The 18-month cut moved with the wall clock and overtook the receipt on
# 2026-12-02. `samen_core/test/finance_reserve_test.exs` broke the same way on the same day.
# The lint refuses that shape statically, in seconds, before the DB tiers are spent.
#
# WHAT THIS PROVES — the lint must flag the REAL pre-fix fixture, not a paraphrase of it:
#   1. the PRE-FIX TEST BLOCK is flagged R1. It is embedded below VERBATIM, byte for byte as of
#      `2baeff51^` — both `assessed_on: ~D[2028-06-01]` lines, the `stock!(…)` receipts that the
#      code stamps with `Date.utc_today/0`, and every assertion between them. It is wrapped in
#      the file's own `defmodule`/`use` lines (also verbatim) so Elixir can parse it, and the
#      pre-fix helper defs are omitted because the lint only PARSES — it never compiles or runs
#      the fixture, so `create_org!`/`stock!`/`gate` being undefined here costs the proof nothing.
#      Embedding (rather than a best-effort `git show`) is the point: CI checks out shallow, and a
#      `git show` fallback would have silently degraded the strongest case to an approximation on
#      exactly the checkout this gate runs on. When history IS present the embedded block is
#      byte-compared against `2baeff51^` so it cannot rot; on a shallow checkout the cross-check
#      says so and the block still stands on its own;
#   2. the positional shape (`draft(tenant, org, policy, ~D[2028-06-01])`, the samen_core break
#      fixed by 281bf2e7) is flagged R1 too;
#   3. R2 flags one test that mixes a literal with a clock-derived date;
#   4. the DERIVED shape (`assessed_on: aged_on()` beside `defp aged_on, do: Date.add(Date.utc_today(), 600)`)
#      is clean — the lint rejects the drift, not the fixture;
#   5. false-positive controls stay clean: a report filter pinned for determinism with explicit row
#      dates, a pure-function pin whose literal is both input and expected output, and a historical
#      `hired_at:`. A lint that reds these would have to grow a suppression list and become
#      decorative, so these are part of the contract.
#
# The current tree is NOT rescanned here: ci.sh has already run the lint over every tracked
# `*_test.exs` before it calls this file, and paying for a second ~5s sweep of 857 files to
# re-answer a question the gate just answered is the kind of cost that gets a guard deleted.
#
# NEGATIVE CONTROL: case 4 and case 5 use the same call shape as case 1/2 — only the anchor's
# provenance differs — so a passing 4/5 cannot come from the lint failing to parse the call.
#
# Usage: scripts/test_calendar_lint_test.sh
# Exit:  0 only if every case holds. Needs Elixir; git is used only for the case-1 provenance
#        cross-check (skipped on a shallow checkout). Needs no DB, applies no patch.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LINT="$REPO_ROOT/scripts/test_calendar_lint.exs"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/test_calendar_lint.XXXXXX")"
BEFORE_FIX="2baeff51^:samenerp/test/kubeworkz_reserve_test.exs"
TEST_NAME='the seeded 18-month rule reproduces JE-062 through the Gate'

cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

pass_count=0
fail_count=0

note() { echo "== $* =="; }
ok() { echo "PASS: $*"; pass_count=$((pass_count + 1)); }
bad() { echo "FAIL: $*"; fail_count=$((fail_count + 1)); }

# Elixir ships as a native binary here, so an MSYS path (`/tmp/...`) is :enoent to it;
# hand it the Windows spelling. Relative paths (git ls-files) work as-is.
to_elixir_path() {
  if command -v cygpath >/dev/null 2>&1; then
    cygpath -w "$1"
  else
    printf '%s\n' "$1"
  fi
}

# Run the lint over the given paths via stdin (Windows caps the argv length).
lint_paths() {
  local converted=()
  local path
  for path in "$@"; do
    converted+=("$(to_elixir_path "$path")")
  done
  printf '%s\n' "${converted[@]}" | elixir "$LINT" 2>/dev/null
}

plant() {
  local name="$1"
  local body="$2"
  printf '%s\n' "$body" >"$WORK/$name"
  printf '%s' "$WORK/$name"
}

# The pre-fix test block, from its `test "…" do` line to the matching `  end` that closes it.
# Used for BOTH the byte-exact provenance comparison and its anti-vacuity count, so the two can
# never describe different regions.
extract_test_block() {
  awk -v name="$TEST_NAME" '
    $0 == "  test \"" name "\" do" { inside = 1 }
    inside { print }
    inside && $0 == "  end" { exit }
  ' "$1"
}

# ── 1. the real pre-fix fixture, verbatim ──────────────────────────────────────────────────
note "the pre-fix fixture that went red must be flagged"

# The module shell is the pre-fix file's own first two lines; everything between them and the
# final `end` is the flagged test block verbatim. No helper defs, no other tests — the lint
# parses this file and never compiles it.
PREFIX_FILE="$WORK/kubeworkz_reserve_before_fix.exs"
{
  cat <<'ELIXIR'
defmodule Samenerp.KubeworkzReserveTest do
  use Samenerp.DataCase, async: false

  test "the seeded 18-month rule reproduces JE-062 through the Gate" do
    org = create_org!("Kubeworkz Obsolescence")
    admin = admin_scope(org.id)
    member = member_scope(org.id)

    summary = Books.seed!(org.id)

    # The seed opens the manual's rule, idempotently, and verify() sees it.
    assert summary.reserve_policies.created == 1
    assert Books.seed!(org.id).reserve_policies.created == 0
    assert {:ok, %{reserve_policies: 1}} = Books.verify(org.id)

    [spec] = Books.reserve_policies()
    assert spec.basis == :age
    assert spec.age_months == 18
    assert spec.pct == 100

    policy =
      Erp.InventoryReserve
      |> Ash.Query.filter(org_id == ^org.id and name == ^spec.name)
      |> Ash.read_one!(authorize?: false)

    soc_account = account!(org.id, "1400")
    gpu_account = account!(org.id, "1410")
    write_down = account!(org.id, "8000")

    warehouse = warehouse!(admin, org.id)

    # JE-062's two lines: 1 000 units of SoC at 1.00 and 1 000 of GPU at 1.50.
    soc = item!(admin, org.id, "SOC-JE062", "RISC-V64 SoC", soc_account)
    gpu = item!(admin, org.id, "GPU-JE062", "GPU", gpu_account)

    _ = stock!(org.id, soc, warehouse, 1_000, 100)
    _ = stock!(org.id, gpu, warehouse, 1_000, 150)

    # A 2028 review date: today's receipts are older than the 18-month cut.
    assert {:ok, draft} =
             Erp.ReserveWriteDown
             |> Ash.Changeset.for_create(
               :draft,
               %{org_id: org.id, policy_id: policy.id, assessed_on: ~D[2028-06-01]},
               scope: member
             )
             |> Ash.create()

    assert draft.status == :draft
    assert draft.amount_cents == 250_000

    # Drafting posts NOTHING.
    assert entries(org.id) == []

    assert {:gated, approval_id} = gate(draft, member)

    assert {:ok, _approved, %{executed: "post"}} =
             Samen.Approvals.approve(approval_id, "a2:reserve-decider")

    posted = Ash.get!(Erp.ReserveWriteDown, draft.id, authorize?: false)
    assert posted.status == :posted

    [entry] = entries(org.id)
    assert entry.status == :posted
    assert entry.source_key == "reserve_write_down"

    legs =
      Erp.JournalLine
      |> Ash.Query.filter(org_id == ^org.id and entry_id == ^entry.id)
      |> Ash.read!(authorize?: false)
      |> Enum.map(&{&1.account_id, &1.debit_cents, &1.credit_cents})
      |> Enum.sort()

    assert legs ==
             Enum.sort([
               {write_down.id, 250_000, 0},
               {soc_account.id, 0, 100_000},
               {gpu_account.id, 0, 150_000}
             ])

    # A second review has nothing left to propose: the value is already expensed.
    assert {:error, %Ash.Error.Invalid{} = err} =
             Erp.ReserveWriteDown
             |> Ash.Changeset.for_create(
               :draft,
               %{org_id: org.id, policy_id: policy.id, assessed_on: ~D[2028-06-01]},
               scope: member
             )
             |> Ash.create()

    assert Exception.message(err) =~ "nothing to draft"
  end
end
ELIXIR
} >"$PREFIX_FILE"

# Anti-vacuity: the region the provenance comparison reads must really be the flagged block —
# both pinned anchors, and the receipts the code under test stamps with today.
EMBEDDED_BLOCK="$WORK/embedded_block.exs"
extract_test_block "$PREFIX_FILE" >"$EMBEDDED_BLOCK"
block_lines="$(wc -l <"$EMBEDDED_BLOCK" | tr -d ' ')"
anchor_count="$(grep -c 'assessed_on: ~D\[2028-06-01\]' "$EMBEDDED_BLOCK" || true)"
if [[ "$block_lines" -gt 40 ]] && [[ "$anchor_count" == 2 ]]; then
  ok "the embedded region is the flagged block itself ($block_lines lines, both pinned anchors present)"
else
  bad "the embedded region is not the flagged block ($block_lines lines, $anchor_count pinned anchors) — the proof below would be vacuous"
fi

# Provenance cross-check, over exactly that region. Optional BY DESIGN: on a shallow checkout
# there is no history to compare against, and the block above is the pre-fix one either way, so
# the R1 proof below never weakens. This only catches the embedded copy rotting in a full clone.
if git -C "$REPO_ROOT" cat-file -e "$BEFORE_FIX" 2>/dev/null; then
  git -C "$REPO_ROOT" show "$BEFORE_FIX" >"$WORK/from_git.exs"
  extract_test_block "$WORK/from_git.exs" >"$WORK/git_block.exs"
  if cmp -s "$WORK/git_block.exs" "$EMBEDDED_BLOCK"; then
    ok "the embedded block is byte-identical to $BEFORE_FIX (provenance cross-check)"
  else
    bad "the embedded block has DRIFTED from $BEFORE_FIX — refresh it from git:"
    diff "$WORK/git_block.exs" "$EMBEDDED_BLOCK" | head -10 | sed 's/^/    /'
  fi
else
  echo "    (provenance cross-check skipped: $BEFORE_FIX is not in this checkout's history —"
  echo "     shallow clone. The embedded copy IS the pre-fix block, so the proof below holds)"
fi

out="$(lint_paths "$PREFIX_FILE")"
code=$?
anchor_lines=$(printf '%s' "$out" | grep -c 'R1 anchor' || true)
if [[ "$code" == 1 ]] && [[ "$anchor_lines" -gt 0 ]]; then
  ok "the verbatim pre-fix fixture is flagged R1 ($anchor_lines anchor line(s))"
else
  bad "the pre-fix fixture was NOT flagged R1 (exit $code)"
  printf '%s\n' "$out" | sed 's/^/    /'
fi

# ── 2. the positional shape (samen_core 281bf2e7) ──────────────────────────────────────────
note "a positional pinned anchor must be flagged"
POSITIONAL="$(plant positional_anchor_test.exs '
defmodule PlantPositionalAnchorTest do
  use ExUnit.Case

  test "a review date handed to draft/4 positionally" do
    assert {:ok, _draft} = draft(tenant, org, policy, ~D[2028-06-01])
  end
end
')"
out="$(lint_paths "$POSITIONAL")"
code=$?
if [[ "$code" == 1 ]] && printf '%s' "$out" | grep -q "R1 anchor"; then
  ok "a pinned positional anchor is flagged R1"
else
  bad "a pinned positional anchor was NOT flagged (exit $code)"
  printf '%s\n' "$out" | sed 's/^/    /'
fi

# ── 3. two notions of "now" in one test (R2) ───────────────────────────────────────────────
note "one test mixing a literal with a clock-derived date must be flagged"
MIXED="$(plant mixed_clock_test.exs '
defmodule PlantMixedClockTest do
  use ExUnit.Case

  test "mixed anchors" do
    today = Date.utc_today()
    assert {:ok, _} = draft(tenant, org, policy, ~D[2028-06-01])
    assert today
  end
end
')"
out="$(lint_paths "$MIXED")"
code=$?
if [[ "$code" == 1 ]] && printf '%s' "$out" | grep -q "R2 mixed"; then
  ok "a test mixing a literal with the clock is flagged R2"
else
  bad "a mixed-clock test was NOT flagged R2 (exit $code)"
  printf '%s\n' "$out" | sed 's/^/    /'
fi

# ── 4. the derived shape is clean (the negative control for 1 and 2) ───────────────────────
note "the derived anchor (the shipped fix) must be clean"
DERIVED="$(plant derived_anchor_test.exs '
defmodule PlantDerivedAnchorTest do
  use ExUnit.Case

  test "the seeded rule, anchored to the day the fixtures run" do
    assert {:ok, _draft} =
             Erp.ReserveWriteDown
             |> Ash.Changeset.for_create(
               :draft,
               %{org_id: org.id, policy_id: policy.id, assessed_on: aged_on()},
               scope: member
             )
             |> Ash.create()

    assert {:ok, _} = draft(tenant, org, policy, aged_on())
  end

  defp aged_on, do: Date.add(Date.utc_today(), 600)
end
')"
out="$(lint_paths "$DERIVED")"
code=$?
if [[ "$code" == 0 ]] && printf '%s' "$out" | grep -q "0 pinned-anchor flag(s)"; then
  ok "the derived anchor is clean — the lint rejects the drift, not the fixture"
else
  bad "the derived anchor was flagged (exit $code)"
  printf '%s\n' "$out" | sed 's/^/    /'
fi

# ── 5. false-positive controls ─────────────────────────────────────────────────────────────
note "legitimate pinned dates must stay clean"
CLEAN_A="$(plant report_filter_test.exs '
defmodule PlantReportFilterTest do
  use ExUnit.Case

  test "an aging report window pinned for determinism" do
    invoice = invoice!(org, customer_id, 14_000, date: ~D[2026-10-01])

    assert {:ok, %{current_cents: 0, days_30_cents: 14_000}} =
             Aging.report(scope, as_of: ~D[2026-11-08], rows: [invoice])
  end
end
')"
CLEAN_B="$(plant pure_pin_test.exs '
defmodule PlantPurePinTest do
  use ExUnit.Case

  test "the cut arithmetic, pinned in and pinned out" do
    policy = policy!(%{basis: :age, age_months: 18})
    assert ReserveAssessment.cutoff_for(policy, ~D[2028-06-01]) == ~D[2026-12-01]
  end
end
')"
CLEAN_C="$(plant historical_test.exs '
defmodule PlantHistoricalTest do
  use ExUnit.Case

  test "a historical hiring date" do
    assert {:ok, employee} = hire!(org, hired_at: ~D[2024-01-01])
    assert employee.hired_at == ~D[2024-01-01]
  end
end
')"
out="$(lint_paths "$CLEAN_A" "$CLEAN_B" "$CLEAN_C")"
code=$?
if [[ "$code" == 0 ]] && printf '%s' "$out" | grep -q "0 pinned-anchor flag(s)"; then
  ok "a pinned report window, a pure-function pin and a historical date stay clean (false-positive control)"
else
  bad "legitimate pinned dates were flagged (exit $code)"
  printf '%s\n' "$out" | sed 's/^/    /'
fi

echo ""
echo "== test-calendar lint regression: $pass_count passed, $fail_count failed =="
if [[ "$fail_count" -gt 0 ]]; then
  exit 1
fi
exit 0
