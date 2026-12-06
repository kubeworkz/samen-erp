#!/usr/bin/env elixir
# Pins the TEST-CALENDAR contract: a test that hands the code under test a
# PINNED review/as-of anchor must not also let the calendar decide its outcome.
#
# WHY. `samenerp/test/kubeworkz_reserve_test.exs` drafted a write-down with
# `assessed_on: ~D[2028-06-01]`. The receipt it assessed was stamped by the code
# under test (`Date.utc_today/0`, the changeset default), so the 18-month cut —
# `assessed_on - 18 months` — drifted forward with the wall clock until, on
# 2026-12-02, it overtook the receipt and the assessment found nothing to draft.
# The suite had been green for weeks; CI went red on a commit that changed no
# code. `samen_core/test/finance_reserve_test.exs` hit the identical break on the
# same calendar day (fixed by 281bf2e7) because it pinned `~D[2028-06-01]` too.
#
# The class is: a fixture pins an absolute date that a cutoff compares against
# today. Statically that has one visible half — the pinned anchor going INTO the
# code under test — so that is what this lint refuses:
#
#   R1  ANCHOR: a `~D[...]` literal supplied as a review/assessment anchor
#       (value of an anchor key, or an argument to a draft/assess action) inside
#       a test that derives NO date from the clock at all. Such a test cannot be
#       calendar-independent: every date it uses is fixed while the code it
#       drives stamps its own rows with `Date.utc_today/0`. Derive the anchor
#       from the day the fixtures run instead:
#           defp aged_on, do: Date.add(Date.utc_today(), 600)
#       and the same fixture keeps its meaning forever.
#
#   R2  MIXED: one `test` that uses a `~D[...]` literal AND a clock-derived date
#       expression. Two different notions of "now" in one scenario is the same
#       hazard one step earlier, and it is free to check once R1 has been parsed.
#
# WHAT IS DELIBERATELY NOT FLAGGED (false positives are how a lint gets deleted):
#   * a report filter pinned for determinism with no clock anywhere in the test,
#     e.g. `as_of: ~D[2026-11-08]` on an aging report whose rows are also dated
#     explicitly — pinned in, pinned out, no drift;
#   * a pure-function pin such as
#     `assert ReserveAssessment.cutoff_for(policy, ~D[2028-06-01]) == ~D[2026-12-01]`
#     — the literal is both input and expected output and the test reads no clock;
#   * historical dates anywhere (`hired_at: ~D[2024-01-01]`).
# So the anchor key set is the review/assessment vocabulary (see @anchor_keys),
# NOT `as_of`: `as_of` is a report window, pinned deliberately and compared
# against explicitly dated rows. Widening it would flag a dozen legitimate
# fixtures and the gate would have to grow a suppression list, which is how this
# guard would become decorative.
#
# Usage:  git ls-files '*_test.exs' | elixir scripts/test_calendar_lint.exs
#         (paths may also be given as arguments; stdin is used when there are none)
# Exit:   0 clean · 1 at least one flag (every flag is printed) · 2 usage/parse error
#
# Wired into ci.sh ahead of the DB tiers (static, no DB, ~1s) and pinned by
# scripts/test_calendar_lint_test.sh, which plants the pre-fix fixture and
# requires this lint to fail on it.

defmodule CalendarLint do
  @clock_calls [:utc_today, :utc_now, :universal_time, :system_time]

  # Review/assessment anchors: the date the code under test compares its own
  # clock-stamped rows against. `as_of` is deliberately absent — see the header.
  @anchor_keys [
    :assessed_on,
    :cutoff,
    :cutoff_on,
    :reviewed_on,
    :valued_on,
    :valuation_on,
    :write_down_on,
    :obsolescence_on
  ]

  # Actions that take such an anchor positionally (or in a trailing keyword list).
  @anchor_calls [:draft, :draft!, :assess, :assess!, :write_down, :write_down!]

  def run(paths) do
    Enum.reduce(paths, {0, 0}, fn path, {files, flags} ->
      case scan(path) do
        {:ok, found} ->
          Enum.each(found, fn {line, rule, message} ->
            IO.puts("#{path}:#{line}: #{rule}: #{message}")
          end)

          {files + 1, flags + length(found)}

        {:error, reason} ->
          IO.puts(:stderr, "#{path}: cannot parse: #{reason}")
          System.halt(2)
      end
    end)
    |> then(fn {files, flags} ->
      IO.puts(
        "== test-calendar lint: #{files} test file(s) scanned, #{flags} pinned-anchor flag(s) =="
      )

      if flags == 0, do: 0, else: 1
    end)
  end

  defp scan(path) do
    with {:ok, src} <- File.read(path),
         {:ok, ast} <- Code.string_to_quoted(src) do
      helpers = clock_helpers(ast)

      {:ok, Enum.flat_map(test_blocks(ast), fn {name, line, body} -> check(name, line, body, helpers) end)}
    else
      {:error, %{__exception__: true} = e} -> {:error, Exception.message(e)}
      {:error, reason} -> {:error, inspect(reason)}
    end
  end

  # A test block: `test "name" do ... end`. The body is checked on its own so a
  # file that derives some fixtures from the clock does not launder a pinned test.
  defp test_blocks(ast) do
    {_, blocks} =
      Macro.prewalk(ast, [], fn
        {:test, meta, [name, [do: body]]} = node, acc when is_binary(name) ->
          {node, [{name, meta[:line], body} | acc]}

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(blocks)
  end

  # defp/def whose body reads the wall clock: the derived-anchor idiom
  # (`aged_on/0`, `booked_on/0`) that these fixtures are supposed to use.
  defp clock_helpers(ast) do
    {_, names} =
      Macro.prewalk(ast, MapSet.new(), fn
        {kind, _, [{name, _, args}, body]} = node, acc
        when kind in [:def, :defp] and is_atom(name) and is_list(args) ->
          if clock_expr?(body), do: {node, MapSet.put(acc, name)}, else: {node, acc}

        node, acc ->
          {node, acc}
      end)

    names
  end

  defp check(_name, test_line, body, helpers) do
    anchors = anchor_literals(body)
    clock = clock_expr?(body, helpers)

    r1 =
      if anchors != [] and not clock do
        Enum.map(anchors, fn {line, date} ->
          {line,
           "R1 anchor",
           "`~D[#{date}]` is a pinned review anchor: this test reads no clock, so the code " <>
             "under test stamps its own rows with Date.utc_today/0 and the cutoff moves with the " <>
             "calendar. Derive the anchor (e.g. `defp aged_on, do: Date.add(Date.utc_today(), 600)`) " <>
             "like samen_core/test/finance_reserve_test.exs and this fixture do."}
        end)
      else
        []
      end

    r2 =
      if anchors != [] and clock do
        Enum.map(anchors, fn {line, date} ->
          {line,
           "R2 mixed",
           "`~D[#{date}]` pins a date in a test that also derives a date from the clock: two " <>
             "notions of \"now\" in one scenario drift apart. Anchor the pinned value to the same " <>
             "clock-derived date the fixture rows get."}
        end)
      else
        []
      end

    (r1 ++ r2)
    |> Enum.map(fn
      {0, rule, message} -> {test_line, rule, message}
      {line, rule, message} -> {line, rule, message}
    end)
  end

  # A clock-derived date expression: a direct call (`Date.utc_today/0`) or a call
  # to a helper defined in the same file that does (the `aged_on()` idiom).
  defp clock_expr?(ast, helpers \\ MapSet.new()) do
    {_, found} =
      Macro.prewalk(ast, false, fn
        # `Samen.Clock.today()` / `.now()` — the seam the shifted-date suite reads
        # (scripts/clock_seam_test.sh). It is clock-derived just like Date.utc_today/0.
        {{:., _, [{:__aliases__, _, [:Samen, :Clock]}, fun]}, _, args} = node, _acc
        when fun in [:today, :now] and is_list(args) ->
          {node, true}

        # `Date.utc_today()` / `DateTime.utc_now()` — a REMOTE call, i.e. a dot node whose
        # function name is not the call's own head, so match on the dot form explicitly.
        {{:., _, [_, fun]}, _, args} = node, _acc when fun in @clock_calls and is_list(args) ->
          {node, true}

        {name, _, args} = node, _acc when name in @clock_calls and is_list(args) ->
          {node, true}

        {name, _, args} = node, acc when is_atom(name) and is_list(args) ->
          {node, acc or MapSet.member?(helpers, name)}

        node, acc ->
          {node, acc}
      end)

    found
  end

  # Literal dates in an anchor position. Returns [{line, "YYYY-MM-DD"}].
  defp anchor_literals(ast) do
    {_, found} =
      Macro.prewalk(ast, [], fn
        # `%{assessed_on: ~D[...]}` / `assessed_on: ~D[...]` — an anchor key.
        {key, value} = node, acc when is_atom(key) ->
          if key in @anchor_keys do
            {node, literal_dates(value) ++ acc}
          else
            {node, acc}
          end

        # `draft(..., ~D[...])` / `assess(..., ~D[...])` — an anchor argument.
        {name, _, args} = node, acc when name in @anchor_calls and is_list(args) ->
          {node, Enum.flat_map(args, &literal_dates/1) ++ acc}

        node, acc ->
          {node, acc}
      end)

    # First occurrence per date keeps the report readable.
    found
    |> Enum.reverse()
    |> Enum.uniq_by(fn {_line, date} -> date end)
  end

  defp literal_dates(value) do
    {_, dates} =
      Macro.prewalk(value, [], fn
        {:sigil_D, meta, [{:<<>>, _, [str]}, []]} = node, acc when is_binary(str) ->
          {node, [{meta[:line] || 0, str} | acc]}

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(dates)
  end
end

paths =
  case System.argv() do
    [] -> IO.stream(:stdio, :line) |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
    argv -> argv
  end

if paths == [] do
  IO.puts(:stderr, "usage: git ls-files '*_test.exs' | elixir scripts/test_calendar_lint.exs")
  exit(2)
end

case CalendarLint.run(paths) do
  0 -> :ok
  code -> System.halt(code)
end
