#!/usr/bin/env bash
# Pins scripts/wall_clock_lint.exs — the WALL-CLOCK DOORWAY contract of the root gate.
#
# WHY. The calendar lint reads `*_test.exs`; the clock that broke the gate on 2026-12-02
# lived in lib (`inserted_at` stamped with `Date.utc_today/0`). `Samen.Clock` closed that
# instance, and `scripts/clock_seam_test.sh` proves the seam moves the rows it stamps — but
# only for code that GOES THROUGH the seam. A new stamping site in lib would be invisible
# to both, and the seam run would still print six PASSes. This twin is what makes the
# doorway lint a gate rather than a suggestion: each rule must FLAG a planted shape, and
# the shapes that are legitimately not stamped dates must stay clean.
#
# WHAT THIS PROVES:
#   1. W1 flags `inserted_at: DateTime.utc_now()` and `*_on: Date.utc_today()`;
#   2. W2 flags a `default:` that reads the wall clock — both the keyword form and the
#      `default(&DateTime.utc_now/0)` macro form inside an `attribute ... do` block;
#   3. W3 flags `force_change_attribute(:updated_at, DateTime.utc_now())` (remote call);
#   4. W4 flags the helper the original break hid behind: `defp now, do: DateTime.utc_now()`;
#   5. FALSE-POSITIVE CONTROLS stay clean: an expiry computed from the clock
#      (`DateTime.add(DateTime.utc_now(), ttl)`), a `Samen.Clock.now()` stamp, and a
#      `default: &Samen.Clock.now/0`. If these were flagged the gate would need a
#      suppression list and become decorative;
#   6. the ratchet: a site listed in the baseline passes, a SECOND site in the same file
#      fails (count grew), and a baseline entry whose site is gone fails (stale) — so the
#      list of 110 grandfathered sites can only shrink (and it is the ONLY escape: there is
#      no per-line marker to suppress a flag);
#   7. `samen_core/lib/samen/clock.ex` itself is exempt (it IS the seam);
#   8. the REAL tree against the REAL baseline is clean — the only case that can catch the
#      checked-in baseline rotting behind a fixed or moved site.
#
# Usage: scripts/wall_clock_lint_test.sh
# Exit:  0 only if every case holds. Needs Elixir; no DB, no patch, writes only under mktemp.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LINT="$REPO_ROOT/scripts/wall_clock_lint.exs"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/wall_clock_lint.XXXXXX")"

cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

pass_count=0
fail_count=0

note() { echo "== $* =="; }
ok() { echo "PASS: $*"; pass_count=$((pass_count + 1)); }
bad() { echo "FAIL: $*"; fail_count=$((fail_count + 1)); }

# Elixir is a native binary here, so an MSYS path (/tmp/...) is :enoent to it; hand it the
# Windows spelling. Repo-relative paths from git ls-files work as-is.
to_elixir_path() {
  if command -v cygpath >/dev/null 2>&1; then cygpath -w "$1"; else printf '%s\n' "$1"; fi
}

lint_paths() {
  # Flags go through on argv untouched; only PATH arguments are converted (cygpath on
  # `--baseline` would turn the flag itself into a Windows path and the lint would silently
  # fall back to the checked-in baseline instead of the one a case built). Paths travel on
  # stdin, because the real-tree case is 1300+ files (over the Windows argv cap).
  local flags=() paths=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --baseline) flags+=("--baseline" "$(to_elixir_path "$2")"); shift 2 ;;
      --*) flags+=("$1"); shift ;;
      *) paths+=("$(to_elixir_path "$1")"); shift ;;
    esac
  done
  printf '%s\n' "${paths[@]}" | elixir "$LINT" "${flags[@]}" 2>&1
}

plant() {
  local rel="$1"
  local body="$2"
  mkdir -p "$WORK/$(dirname "$rel")"
  printf '%s\n' "$body" >"$WORK/$rel"
  printf '%s' "$WORK/$rel"
}

# ── 1..4. every rule flags its own shape ──────────────────────────────────────────────────
note "each doorway shape must be flagged"

W1_FILE="$(plant w1/stamp.ex '
defmodule PlantW1 do
  def attrs, do: %{inserted_at: DateTime.utc_now()}
  def dated, do: %{occurred_on: Date.utc_today()}
end
')"
out="$(lint_paths "$W1_FILE" --no-baseline)"; code=$?
if [[ "$code" == 1 ]] && [[ "$(printf '%s' "$out" | grep -c 'W1 stamp')" == 2 ]]; then
  ok "W1 flags a wall-clock stamp and a wall-clock date (2 sites)"
else
  bad "W1 did not flag both shapes (exit $code)"; printf '%s\n' "$out" | sed 's/^/    /'
fi

W1C_FILE="$(plant w1c/map_put.ex '
defmodule PlantW1c do
  def attrs(attrs), do: Map.put(attrs, :inserted_at, DateTime.utc_now())
end
')"
out="$(lint_paths "$W1C_FILE" --no-baseline)"; code=$?
if [[ "$code" == 1 ]] && printf '%s' "$out" | grep -q 'W1 stamp'; then
  ok "W1 also flags the call form \`Map.put(attrs, :inserted_at, DateTime.utc_now())\`"
else
  bad "the Map.put stamping shape was NOT flagged (exit $code)"; printf '%s\n' "$out" | sed 's/^/    /'
fi

W2_FILE="$(plant w2/default.ex '
defmodule PlantW2 do
  attribute(:inserted_at, :utc_datetime, default: &DateTime.utc_now/0)

  attribute(:updated_at, :utc_datetime) do
    default(&DateTime.utc_now/0)
  end
end
')"
out="$(lint_paths "$W2_FILE" --no-baseline)"; code=$?
if [[ "$code" == 1 ]] && [[ "$(printf '%s' "$out" | grep -c 'W2 default')" == 2 ]]; then
  ok "W2 flags a captured default and a default/1 macro call (2 sites)"
else
  bad "W2 did not flag both default shapes (exit $code)"; printf '%s\n' "$out" | sed 's/^/    /'
fi

W3_FILE="$(plant w3/force.ex '
defmodule PlantW3 do
  def touch(changeset) do
    Ash.Changeset.force_change_attribute(changeset, :updated_at, DateTime.utc_now())
  end
end
')"
out="$(lint_paths "$W3_FILE" --no-baseline)"; code=$?
if [[ "$code" == 1 ]] && printf '%s' "$out" | grep -q 'W3 force'; then
  ok "W3 flags a force_change_attribute stamped from the wall clock"
else
  bad "W3 did not flag the force_change_attribute (exit $code)"; printf '%s\n' "$out" | sed 's/^/    /'
fi

W4_FILE="$(plant w4/helper.ex '
defmodule PlantW4 do
  defp now, do: DateTime.utc_now()
  def stamp, do: %{touched_at: now()}
end
')"
out="$(lint_paths "$W4_FILE" --no-baseline)"; code=$?
if [[ "$code" == 1 ]] && printf '%s' "$out" | grep -q 'W4 helper'; then
  ok "W4 flags \`defp now, do: DateTime.utc_now()\` — the helper the original break hid behind"
else
  bad "W4 did not flag the clock helper (exit $code)"; printf '%s\n' "$out" | sed 's/^/    /'
fi

# ── 5. false-positive controls ───────────────────────────────────────────────────────────
note "clock reads that are not stamps must stay clean"

CLEAN_FILE="$(plant clean/not_a_stamp.ex '
defmodule PlantClean do
  def expiry, do: %{expires_at: DateTime.add(DateTime.utc_now(), 3600)}
  def sealed, do: %{occurred_at: Samen.Clock.now()}
  def today_anchor, do: %{assessed_on: Samen.Clock.today()}
  attribute(:sealed_at, :utc_datetime, default: &Samen.Clock.now/0)
end
')"
out="$(lint_paths "$CLEAN_FILE" --no-baseline)"; code=$?
if [[ "$code" == 0 ]] && printf '%s' "$out" | grep -q '0 doorway flag(s)'; then
  ok "an expiry computed from the clock and seam-stamped dates are clean (false-positive control)"
else
  bad "a legitimate clock read was flagged (exit $code)"; printf '%s\n' "$out" | sed 's/^/    /'
fi

# ── 6. the ratchet ───────────────────────────────────────────────────────────────────────
note "the baseline ratchets: listed passes, a new site fails, a stale entry fails"

ONE_FILE="$(plant ratchet/one.ex '
defmodule PlantRatchet do
  def attrs, do: %{inserted_at: DateTime.utc_now()}
end
')"
TWO_FILE_DIR="$WORK/ratchet"
TWO_FILE="$TWO_FILE_DIR/two.ex"

# A baseline is path<TAB>rule<TAB>subject<TAB>count, keyed on the path string as passed
# (hence the cygpath'd spelling here, matching what lint_paths hands the lint).
baseline_for() {
  local file="$1" count="$2"
  local subject="$3"
  local path
  path="$(to_elixir_path "$file")"
  printf '%s\tW1\t%s\t%s\n' "$path" "$subject" "$count" >"$WORK/$(basename "$file" .ex).baseline"
  printf '%s' "$WORK/$(basename "$file" .ex).baseline"
}

BASE1="$(baseline_for "$ONE_FILE" 1 '`inserted_at:`')"
out="$(lint_paths "$ONE_FILE" --baseline "$BASE1")"; code=$?
if [[ "$code" == 0 ]] && printf '%s' "$out" | grep -q '1 pre-existing site(s) grandfathered'; then
  ok "a baselined site passes and is reported as grandfathered"
else
  bad "a baselined site did not pass (exit $code)"; printf '%s\n' "$out" | sed 's/^/    /'
fi

# Same file, a SECOND stamping site: the count grew past the baseline.
# A SECOND site with the SAME subject, so this exercises the count ratchet (a different
# attribute would be a fresh key and fail for a different reason).
{
  cat "$ONE_FILE"
  printf '%s\n' '
defmodule PlantRatchetTwo do
  def later, do: %{inserted_at: DateTime.utc_now()}
end'
} >"$TWO_FILE"
BASE2="$(baseline_for "$TWO_FILE" 1 '`inserted_at:`')"
out="$(lint_paths "$TWO_FILE" --baseline "$BASE2")"; code=$?
if [[ "$code" == 1 ]] && printf '%s' "$out" | grep -q 'baseline allows 1'; then
  ok "a NEW site in an already-baselined file fails the gate (ratchet, not a mute button)"
else
  bad "a new site slipped past the baseline (exit $code)"; printf '%s\n' "$out" | sed 's/^/    /'
fi

BASE_STALE="$(baseline_for "$ONE_FILE" 2 '`inserted_at:`')"
out="$(lint_paths "$ONE_FILE" --baseline "$BASE_STALE")"; code=$?
if [[ "$code" == 1 ]] && printf '%s' "$out" | grep -q 'stale baseline'; then
  ok "a baseline entry whose site is gone fails until the count is lowered (list can only shrink)"
else
  bad "a stale baseline entry did not fail (exit $code)"; printf '%s\n' "$out" | sed 's/^/    /'
fi

# ── 7. the seam is exempt ────────────────────────────────────────────────────────────────
note "Samen.Clock itself is the one licensed wall-clock reader"
SEAM_FILE="$(plant samen_core/lib/samen/clock.ex '
defmodule Samen.Clock do
  def now, do: DateTime.utc_now()
  def today, do: Date.utc_today()
end
')"
out="$(lint_paths "$SEAM_FILE" --no-baseline)"; code=$?
if [[ "$code" == 0 ]] && printf '%s' "$out" | grep -q '0 doorway flag(s)'; then
  ok "the seam module is exempt (it is where the wall clock is supposed to be read)"
else
  bad "the seam module was flagged (exit $code)"; printf '%s\n' "$out" | sed 's/^/    /'
fi

# ── 8. the real tree against the real baseline ───────────────────────────────────────────
note "the checked-in baseline must match the tree (catches a rotted ratchet)"
out="$(cd "$REPO_ROOT" && git ls-files 'samen*/lib/**/*.ex' 'demo/lib/**/*.ex' \
  'driftwood/lib/**/*.ex' 'pawchart/lib/**/*.ex' | elixir "$LINT" 2>&1)"; code=$?
if [[ "$code" == 0 ]] && printf '%s' "$out" | grep -q '0 doorway flag(s), 0 stale baseline'; then
  ok "the tree matches scripts/wall_clock_baseline.txt exactly (no new site, no stale entry)"
else
  bad "the tree and the baseline disagree (exit $code) — a new doorway or a rotted entry:"
  printf '%s\n' "$out" | grep -E ': W[0-9] |stale baseline' | head -10 | sed 's/^/    /'
fi

echo ""
echo "== wall-clock lint regression: $pass_count passed, $fail_count failed =="
if [[ "$fail_count" -gt 0 ]]; then
  exit 1
fi
exit 0
