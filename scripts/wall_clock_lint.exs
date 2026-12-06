#!/usr/bin/env elixir
# Pins the WALL-CLOCK DOORWAY contract: lib code must not stamp or date a row straight
# from `Date.utc_today/0` / `DateTime.utc_now/0` — it goes through `Samen.Clock`.
#
# WHY. On 2026-12-02 CI went red on a commit that changed no code: the stock ledger's
# `inserted_at` — the FIFO layer date the obsolescence cut is compared against — was
# stamped with the wall clock inside lib, while the test pinned `assessed_on`. The date
# suites could not see it, and the CALENDAR LINT (`scripts/test_calendar_lint.exs`) could
# not either: that lint inspects `*_test.exs` only, and the clock that broke the gate lived
# in lib. `Samen.Clock` (`samen_core/lib/samen/clock.ex`) is the seam the shifted suite
# (`scripts/clock_seam_test.sh`) moves; `Samen.Transformers.CoreAttributes.now/0` is the one
# stamping site wired to it.
#
# That leaves exactly the hole this file closes. A NEW stamping site in lib — a fresh
# `default: &DateTime.utc_now/0`, a `force_change_attribute(:inserted_at, DateTime.utc_now())`,
# a hand-rolled `defp now, do: DateTime.utc_now()` — sits outside the seam, and
# `clock_seam_test.sh` would still print six PASSes because it only shifts `Samen.Clock`
# (its witness cannot see a second clock that was never routed). So the doorway is refused
# statically:
#
#   W1 STAMP     a stamping/date attribute assigned the wall clock DIRECTLY
#                (`inserted_at: DateTime.utc_now()`, `*_at:`, `*_on:`, `*_date:`, and the
#                same value piped through `DateTime.truncate/2`).
#   W2 DEFAULT   a `default:` that reads the wall clock — inline, as a capture
#                (`&DateTime.utc_now/0`), an anonymous fn, or an MFA tuple.
#   W3 FORCE     `force_change_attribute`/`change_attribute` on a stamping attribute with
#                the wall clock as the value.
#   W4 HELPER    a `def`/`defp` with a clock-ish name whose whole body IS the wall clock
#                (`defp now, do: DateTime.utc_now()`), optionally truncated. That is
#                verbatim the helper the original break hid behind.
#
# WHAT IS DELIBERATELY NOT FLAGGED. The wall clock is legitimate for behaviour that is
# ABOUT now rather than a date the data carries: token/session expiry, rate-limit windows,
# partition months, telemetry, cache ages, budget windows — ~370 such reads in lib. So the
# rules match only a DIRECT read in a stored-date position; a value computed from it
# (`expires_at: DateTime.add(DateTime.utc_now(), ttl)`) is not flagged, which keeps the gate
# free of a suppression list. Widening it would make the guard decorative.
#
# THE BASELINE (`scripts/wall_clock_baseline.txt`). 54 such sites already ship, spread over
# the six apps (`occurred_at`, `entry_date`, `sent_at`, …). They are real debt — each is a
# date a shifted-clock suite cannot move — but converting them is a behavioural change to
# audit/posting paths, not a lint change, so they are grandfathered by a checked-in list of
# `path<TAB>rule<TAB>subject<TAB>count`. The list is a RATCHET, not a mute button:
#   * a NEW site fails the gate, including a second one in an already-listed file (count);
#   * a FIXED site fails the gate too, until its count is lowered — so the list can only
#     shrink, and it can never keep covering a site that no longer exists.
# After fixing sites, regenerate it with `--write-baseline` (ci.sh never passes that flag).
#
# THE BASELINE IS THE ONLY ESCAPE. `samen_core/lib/samen/clock.ex` IS the seam and is skipped
# by path — the one place allowed to read the wall clock for dates. Everything else is either
# fixed or carried in the baseline, where the ratchet keeps it honest. There is deliberately
# no per-line marker: the scan is line-based, so a string literal that happened to contain
# the marker's text would silence a real flag.
#
# Usage:  git ls-files 'samen_core/lib/**/*.ex' … | elixir scripts/wall_clock_lint.exs
#         (paths may also be given as arguments; stdin is used when there are none)
#         --baseline <file>   use this baseline (default scripts/wall_clock_baseline.txt)
#         --no-baseline       report every site (what the sabotage twin uses)
#         --write-baseline    rewrite the baseline from what is on disk, then exit 0
# Exit:   0 clean · 1 at least one new site or stale entry · 2 usage/parse error
#
# Wired into ci.sh beside the calendar lint (static, no DB, ~2s) and pinned by
# scripts/wall_clock_lint_test.sh, whose sabotage twin plants each W-shape and requires
# this lint to fail on it.

defmodule WallClockLint do
  @seam "samen_core/lib/samen/clock.ex"
  @default_baseline "scripts/wall_clock_baseline.txt"

  @stamp_suffixes ["_at", "_on", "_date"]
  @stamp_names ["inserted_at", "updated_at", "date"]
  @clock_helpers [:now, :today, :utc_now, :utc_today, :current_time, :timestamp, :now_utc]

  def run(paths, opts) do
    scans =
      Enum.map(paths, fn path ->
        case scan(path) do
          {:ok, flags} -> {path, flags}
          {:error, reason} -> {:error, path, reason}
        end
      end)

    case Enum.find(scans, &match?({:error, _, _}, &1)) do
      {:error, path, reason} ->
        IO.puts(:stderr, "#{path}: cannot parse: #{reason}")
        2

      nil ->
        apply_baseline(scans, opts)
    end
  end

  # ── scan ──────────────────────────────────────────────────────────────────

  defp scan(path) do
    with {:ok, src} <- File.read(path),
         {:ok, ast} <- Code.string_to_quoted(src) do
      # Windows callers hand us backslash paths; the seam check is about the file, not the
      # spelling, so normalise before matching.
      if String.ends_with?(String.replace(path, "\\", "/"), @seam) do
        {:ok, []}
      else
        {:ok, scan_rules(ast)}
      end
    else
      {:error, %{__exception__: true} = e} -> {:error, Exception.message(e)}
      {:error, reason} -> {:error, inspect(reason)}
    end
  end

  # ── baseline ratchet ──────────────────────────────────────────────────────

  defp apply_baseline(scans, opts) do
    observed =
      scans
      |> Enum.flat_map(fn {path, flags} ->
        Enum.map(flags, fn {line, rule, kind, subject, message} ->
          {{path, rule, subject}, {line, rule, kind, subject, message}}
        end)
      end)
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    baseline = if opts[:no_baseline], do: %{}, else: load_baseline(opts[:baseline])

    if opts[:write_baseline] do
      write_baseline(observed, opts[:baseline])
    else
      report(observed, baseline, scans, opts)
    end
  end

  defp report(observed, baseline, scans, _opts) do
    files = length(scans)

    new_flags =
      observed
      |> Enum.flat_map(fn {{path, rule, subject} = key, flags} ->
        base = Map.get(baseline, key, 0)
        excess = length(flags) - base

        if excess > 0 do
          header =
            if base == 0 do
              nil
            else
              "#{path}: #{length(flags)} #{rule} site(s) for #{subject}, baseline allows #{base}"
            end

          Enum.map(flags, fn {line, rule, kind, subject, message} ->
            {line, rule, kind, subject, message, path, header}
          end)
        else
          []
        end
      end)
      |> Enum.sort_by(fn {line, _, _, _, _, path, _} -> {path, line} end)

    Enum.each(new_flags, fn {line, rule, kind, subject, message, path, header} ->
      if header, do: IO.puts("#{path}: #{header}")
      IO.puts("#{path}:#{line}: #{rule} #{kind}: #{subject} #{message}")
    end)

    stale =
      baseline
      |> Enum.flat_map(fn {{path, rule, subject} = key, base} ->
        seen = Map.get(observed, key, []) |> length()

        if seen < base do
          [{path, rule, subject, base, seen}]
        else
          []
        end
      end)
      |> Enum.sort()

    Enum.each(stale, fn {path, rule, subject, base, seen} ->
      IO.puts(
        "#{path}: stale baseline: #{rule} #{subject} — baseline lists #{base}, the file has " <>
          "#{seen}. Lower the count in #{@default_baseline} to keep the ratchet honest."
      )
    end)

    grandfathered =
      observed
      |> Enum.map(fn {key, flags} -> min(length(flags), Map.get(baseline, key, 0)) end)
      |> Enum.sum()

    flags_total = length(new_flags) + length(stale)

    if grandfathered > 0 do
      IO.puts(
        "   (#{grandfathered} pre-existing site(s) grandfathered by #{@default_baseline} — " <>
          "that list may only shrink; each entry is a date the seam cannot move yet)"
      )
    end

    IO.puts(
      "== wall-clock lint: #{files} lib file(s) scanned, #{length(new_flags)} doorway flag(s), " <>
        "#{length(stale)} stale baseline entr(ies) =="
    )

    if flags_total == 0, do: 0, else: 1
  end

  defp load_baseline(nil), do: load_baseline(@default_baseline)

  defp load_baseline(path) do
    case File.read(path) do
      {:ok, src} ->
        src
        |> String.split("\n")
        |> Enum.map(&String.trim_trailing/1)
        |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))
        |> Enum.reduce(%{}, fn line, acc ->
          case String.split(line, "\t") do
            [path, rule, subject, count] ->
              Map.update(acc, {path, rule, subject}, String.to_integer(count), &(&1 + String.to_integer(count)))

            _ ->
              IO.puts(:stderr, "#{path}: malformed baseline line: #{line}")
              System.halt(2)
          end
        end)

      {:error, :enoent} when path in [@default_baseline] ->
        IO.puts(:stderr, "warning: no baseline at #{path}; every existing site will be reported")
        %{}

      {:error, reason} ->
        IO.puts(:stderr, "#{path}: cannot read baseline: #{inspect(reason)}")
        System.halt(2)
    end
  end

  defp write_baseline(observed, path) do
    path = path || @default_baseline

    body =
      observed
      |> Enum.map(fn {{path, rule, subject}, flags} -> {path, rule, subject, length(flags)} end)
      |> Enum.sort()
      |> Enum.map_join("\n", fn {p, rule, subject, count} ->
        Enum.join([p, rule, subject, count], "\t")
      end)

    header = """
    # Wall-clock doorway debt — the ratchet for scripts/wall_clock_lint.exs.
    #
    # One line per site: path<TAB>rule<TAB>subject<TAB>count. These are stored dates lib
    # still stamps from the wall clock instead of through Samen.Clock. The list may only
    # SHRINK: adding a site fails the gate, and fixing one fails the gate until its count
    # is lowered (that staleness check is what stops this file becoming a mute button).
    # Regenerate after fixing sites:  elixir scripts/wall_clock_lint.exs <paths> --write-baseline
    """

    File.write!(path, header <> body <> "\n")
    IO.puts("== wall-clock lint: wrote #{path} (#{map_size(observed)} entr(ies)) ==")
    0
  end

  # ── rules ─────────────────────────────────────────────────────────────────

  defp scan_rules(ast) do
    {_, flags} = Macro.prewalk(ast, [], fn node, acc -> {node, check_node(node) ++ acc} end)
    Enum.reverse(flags)
  end

  # W2 — a `default:` that reads the wall clock, inline or captured or in an fn/MFA.
  # MUST precede the W1 clause: that one matches every atom-keyed pair, so an earlier
  # {:default, _} clause is the only way this rule can ever run.
  defp check_node({:default, value}) do
    if default_reads_clock?(value) do
      [{line_of(value), "W2", "default", "`default:`",
        "reads the wall clock, so every insert of this resource is wall-clock stamped " <>
          "outside `Samen.Clock`. Default it through the seam (`Samen.Clock.now/0`) or leave " <>
          "it to `Samen.Transformers.CoreAttributes.now/0`."}]
    else
      []
    end
  end

  # W2, macro form: `attribute :inserted_at, :utc_datetime, default: &DateTime.utc_now/0` is
  # a pair (above); `attribute ... do default(&DateTime.utc_now/0) end` is a CALL.
  defp check_node({:default, meta, [value]}) when is_list(meta) do
    if default_reads_clock?(value) do
      [{meta[:line] || 0, "W2", "default", "`default/1`",
        "reads the wall clock, so every insert of this resource is wall-clock stamped " <>
          "outside `Samen.Clock`. Default it through the seam (`Samen.Clock.now/0`) or leave " <>
          "it to `Samen.Transformers.CoreAttributes.now/0`."}]
    else
      []
    end
  end

  # W1 — a stamping/date key whose value IS the wall clock (or that value truncated).
  defp check_node({key, value}) when is_atom(key) do
    if stamp_key?(key) and direct_clock?(value) do
      [{line_of(value), "W1", "stamp", "`#{key}:`",
        "is a stored date stamped straight from the wall clock. Route it through " <>
          "`Samen.Clock` (`Samen.Clock.now()` / `.today()`), or let " <>
          "`Samen.Transformers.CoreAttributes.now/0` default it — a shifted-clock suite " <>
          "cannot move a row stamped here, so the calendar owns this fixture again."}]
    else
      []
    end
  end

  # W1, call form: `Map.put(attrs, :inserted_at, DateTime.utc_now())` stamps exactly like the
  # keyword pair but is a call, not a pair — found by planting it as a real sabotage in
  # samen_core/lib/samen/approvals.ex, which the pair-only rule did not see. `Keyword.put`
  # and `put_new` are the same move.
  defp check_node({{:., _, [{:__aliases__, _, [module]}, fun]}, meta, [_, key, value]})
       when module in [:Map, :Keyword] and fun in [:put, :put_new] and is_atom(key) do
    if stamp_key?(key) and direct_clock?(value) do
      [{meta[:line] || 0, "W1", "stamp", "`#{module}.#{fun}(.., #{key}, ..)`",
        "stamps a stored date straight from the wall clock. Route it through `Samen.Clock` " <>
          "(`Samen.Clock.now()` / `.today()`) — a shifted-clock suite cannot move a row " <>
          "stamped here."}]
    else
      []
    end
  end

  # W3 — force_change_attribute/2..3 on a stamping attribute with the clock as the value.
  # Two spellings: a local call and the usual remote one (`Ash.Changeset.force_change_attribute`).
  defp check_node({{:., _, [_, name]}, meta, args})
       when name in [:force_change_attribute, :change_attribute] and is_list(args) do
    force_check(name, meta, args)
  end

  defp check_node({name, meta, args})
       when name in [:force_change_attribute, :change_attribute] and is_list(args) do
    force_check(name, meta, args)
  end

  # W4 — a clock-ish helper whose whole body is the wall clock. A zero-arity head carries
  # `nil` args, not `[]` (which is why this clause has to accept both).
  defp check_node({kind, meta, [{name, _, args}, [do: body]]})
       when kind in [:def, :defp] and is_atom(name) and (is_list(args) or is_nil(args)) do
    arity = if is_list(args), do: length(args), else: 0

    if name in @clock_helpers and direct_clock?(body) do
      [{meta[:line] || 0, "W4", "helper", "#{name}/#{arity}",
        "returns the wall clock. This is the shape the original stamping bug hid behind: " <>
          "define the clock once in `Samen.Clock` and call it."}]
    else
      []
    end
  end

  defp check_node(_node), do: []

  defp force_check(name, meta, args) do
    stamp_attrs = Enum.filter(args, &(is_atom(&1) and stamp_key?(&1)))

    if stamp_attrs != [] and Enum.any?(args, &direct_clock?/1) do
      [{meta[:line] || 0, "W3", "force", Enum.map_join(stamp_attrs, ", ", &inspect/1),
        "is stamped from the wall clock by `#{name}`, bypassing the seam. Read " <>
          "`Samen.Clock.now/0` instead."}]
    else
      []
    end
  end

  # ── predicates ────────────────────────────────────────────────────────────

  defp stamp_key?(key) do
    s = Atom.to_string(key)
    s in @stamp_names or Enum.any?(@stamp_suffixes, &String.ends_with?(s, &1))
  end

  # A DIRECT wall-clock read: the call itself, or that call piped through
  # `DateTime.truncate/2` only. Arithmetic (`DateTime.add(DateTime.utc_now(), ttl)`) is a
  # computed value, not a stamp, and is deliberately not matched.
  defp direct_clock?(ast) do
    case unwrap(ast) do
      {{:., _, [{:__aliases__, _, [:Date]}, :utc_today]}, _, args} ->
        is_list(args)

      {{:., _, [{:__aliases__, _, [:DateTime]}, :utc_now]}, _, args} ->
        is_list(args)

      {{:., _, [{:__aliases__, _, [:NaiveDateTime]}, :utc_now]}, _, args} ->
        is_list(args)

      {{:., _, [{:__aliases__, _, [:DateTime]}, :truncate]}, _, [inner, _]} ->
        direct_clock?(inner)

      {:|>, _, [inner, {{:., _, [{:__aliases__, _, [:DateTime]}, :truncate]}, _, _}]} ->
        direct_clock?(inner)

      _ ->
        false
    end
  end

  defp default_reads_clock?(value) do
    case unwrap(value) do
      {:&, _, [{:/, _, [call, arity]}]} when is_integer(arity) -> direct_clock?(call)
      {:fn, _, [{:->, _, [[], body]}]} -> direct_clock?(body)
      {:{}, _, [Date, :utc_today, []]} -> true
      {:{}, _, [DateTime, :utc_now, args]} when is_list(args) -> true
      {:{}, _, [NaiveDateTime, :utc_now, args]} when is_list(args) -> true
      other -> direct_clock?(other)
    end
  end

  # `defp now do ... end` wraps the body in a block; `... do: (expr)` may too.
  defp unwrap({:__block__, _, [single]}), do: unwrap(single)
  defp unwrap({:do, body}), do: unwrap(body)
  defp unwrap(other), do: other

  def parse_argv(argv), do: parse_argv(argv, [], [])

  defp parse_argv([], opts, paths), do: {opts, Enum.reverse(paths)}

  defp parse_argv(["--no-baseline" | rest], opts, paths),
    do: parse_argv(rest, [{:no_baseline, true} | opts], paths)

  defp parse_argv(["--write-baseline" | rest], opts, paths),
    do: parse_argv(rest, [{:write_baseline, true} | opts], paths)

  defp parse_argv(["--baseline", file | rest], opts, paths),
    do: parse_argv(rest, [{:baseline, file} | opts], paths)

  defp parse_argv([path | rest], opts, paths), do: parse_argv(rest, opts, [path | paths])

  # Keyword pairs and map entries carry no metadata of their own, so the line comes from
  # the first node in the value that has it.
  defp line_of(ast) do
    {_, line} =
      Macro.prewalk(ast, 0, fn
        {_, meta, _} = node, 0 when is_list(meta) -> {node, meta[:line] || 0}
        node, acc -> {node, acc}
      end)

    line
  end
end

{opts, given} = WallClockLint.parse_argv(System.argv())

paths =
  case given do
    [] -> IO.stream(:stdio, :line) |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
    paths -> paths
  end

if paths == [] do
  IO.puts(
    :stderr,
    "usage: git ls-files '*/lib/**/*.ex' | elixir scripts/wall_clock_lint.exs [--baseline FILE|--no-baseline|--write-baseline]"
  )

  exit(2)
end

case WallClockLint.run(paths, opts) do
  0 -> :ok
  code -> System.halt(code)
end
