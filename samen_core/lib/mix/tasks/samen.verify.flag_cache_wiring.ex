defmodule Mix.Tasks.Samen.Verify.FlagCacheWiring do
  @shortdoc "Fail the build when a host mounts FeatureFlag rows but never wires Samen.FeatureFlags.Cache; --format json prints one machine-readable line."

  @moduledoc """
  `mix samen.verify.flag_cache_wiring` — the **silently-off-everywhere** build gate
  (ADR-020 §3.3; observed in production 2026-12-11).

  ## The defect this closes

  A host that mounts the Primitives scope owns a `FeatureFlag` resource: the operator
  flag admin lists and edits its rows, `Cache.invalidate/1` fires on every write, and the
  rows look exactly like working flags. But the flag ENGINE reads its DB seam from
  `Samen.FeatureFlags.Cache`, not from `Samen.FeatureFlags`:

      config :samen_core, Samen.FeatureFlags.Cache, flag_module: MyHost.Primitives.FeatureFlag

  With that seam absent, `Cache.load_config/2` returns `{:error, :no_flag_module}`, so
  `evaluate/2` fails SAFE to OFF — for every flag, on every surface, forever. That is
  what happened to samenerp: the row `ads.server_enabled` was created through the
  audited surface, the admin rendered it as ON, and every page still served nothing.
  `emit:` (the analytics seam) was configured, which is what made it look wired.

  Fail-SAFE is the right default for the engine. It is the wrong default for a BUILD:
  a gate that can never open is not a safe gate, it is an inert one, and nothing in the
  build said a word because a mounted flag table and a read flag table are identical on
  disk and at boot.

  ## What it checks

  Per app under the walked tree:

    1. **mounts flags** — its shipped `lib/` contains a real `use Samen.Scopes.Primitives`
       call (AST-matched, so the macro's own definition and its `@doc` examples never
       count), and
    2. **wires the cache** — some `config/*.exs` sets a non-nil `flag_module` under
       `config :samen_core, Samen.FeatureFlags.Cache, ...`.

  Mounted without wired is ONE violation, named with the mount location and the fix. A
  host that mounts no flags owes nothing — the obligation is one-directional, so a
  wired cache on a host with no flag table is not a violation.

  ## Which tree it walks

  Default: the current app (a host's own `ci.sh` gates itself with the bare command).
  `--root PATH` walks that tree instead — the umbrella checkout (every `*/mix.exs` app,
  which is how the ROOT gate certifies every host at once) or one standalone host. The
  root must exist as a directory and must discover at least one app: a tree that cannot
  be walked, or that yields no app, is a VIOLATION, never a quiet pass.

  The scan is STATIC (source + config only): no DB, no boot. That is why this task is a
  member of `Samen.Verifier.Registry.tree_scoped/0` (`samen.verify.fleet`).

  ## Usage

      mix samen.verify.flag_cache_wiring                    # this app
      mix samen.verify.flag_cache_wiring --root /path/checkout
      mix samen.verify.flag_cache_wiring --format json      # one line, for CI

  ## Output and exit code

  `--format text` prints the human report every verifier prints; `--format json` prints
  ONE line of JSON before halting, so a failing run's report is always readable:

      {"task":"samen.verify.flag_cache_wiring","status":"fail","violation_count":1,
       "violations":[{"message":"…","kind":"missing_flag_module","app":"samenerp",
       "rule":"flag_cache_wiring"}]}

  Exits 0 on success and 1 on any violation (fail-closed via `Samen.Verifier`) — including
  an unknown switch or a `--format` value this task does not print, because a mistyped
  invocation must never be quietly served a different report than it asked for.
  """

  use Mix.Task

  @task_name "samen.verify.flag_cache_wiring"

  # The mount-side signal: `use Samen.Scopes.Primitives, otp_app: …, repo: …` in a host's
  # lib — the macro that defines the host's FeatureFlag resource.
  @primitives_module [:Samen, :Scopes, :Primitives]

  # The wiring: `config :samen_core, Samen.FeatureFlags.Cache, flag_module: <Module>`.
  @cache_module [:FeatureFlags, :Cache]
  @flag_module_key :flag_module

  @cli_switches [root: :string] ++ [Samen.Verifier.format_switch()]

  @impl Mix.Task
  def run(args) do
    opts = cli_opts(args)

    # A bad `--format` cannot be reported in the format it asked for — report it in text.
    {format, format_violations} =
      case format_from(opts) do
        {:ok, format} -> {format, []}
        :error -> {:text, [Samen.Verifier.format_violation(Keyword.get(opts, :format))]}
      end

    Samen.Verifier.halt_if_violations(
      @task_name,
      format_violations ++ unknown_switch_violations(args) ++ violation_records(opts),
      format: format
    )
  end

  @doc false
  # Separated from `run/1` so a test can prove a switch is still RECOGNIZED (a switch
  # missing from `@cli_switches` would silently revert to a default with nothing red).
  def cli_opts(args), do: args |> parse_cli() |> elem(0)

  @doc false
  def cli_invalid(args), do: args |> parse_cli() |> elem(2)

  defp parse_cli(args), do: OptionParser.parse(args, strict: @cli_switches)

  @doc false
  def format_from(opts), do: Samen.Verifier.parse_format(opts)

  @cli_switch_names ~w(--root --format)
  @cli_switches_text "--root <path> and --format <text|json>"

  defp unknown_switch_violations(args) do
    Samen.Verifier.cli_argument_violations(cli_invalid(args), @cli_switch_names, @cli_switches_text)
  end

  @doc """
  The violation list as message STRINGS. `opts`: `:root` (an EXPLICIT tree; it must be a
  directory and is walked as given; default: the cwd).
  """
  def violations(opts \\ []), do: Enum.map(violation_records(opts), & &1.message)

  @doc """
  The same violations as RECORDS: `%{message:, kind:}` plus `:app`/`:rule` on the
  `missing_flag_module` family, so a machine consumer attributes a failure from fields
  rather than from the prose.
  """
  def violation_records(opts \\ []) do
    scan = scan(opts)

    cond do
      scan.bad_root -> [%{message: bad_root_message(scan.root), kind: :bad_root}]
      scan.apps == [] -> [%{message: empty_discovery_message(scan.root), kind: :empty_discovery}]
      true -> Enum.flat_map(scan.apps, &app_violations/1)
    end
  end

  @doc """
  The scan, exposed so the GREEN proof asserts what the walker actually SAW (anti-vacuity:
  a glob that matches nothing must never read as "no violation"). Each app is
  `%{app:, dir:, lib_files:, primitives_mount:, flag_module:}`; `primitives_mount` holds
  `{rel_path, line | :unparsable}` locations.
  """
  def scan(opts \\ []) do
    case root(opts) do
      {:bad_root, path} ->
        %{root: path, apps: [], bad_root: true}

      root ->
        apps = root |> app_dirs() |> Enum.map(&scan_app(root, &1))
        %{root: root, apps: apps, bad_root: false}
    end
  end

  # ---------------------------------------------------------------------------
  # The per-app verdict — flags mounted ⟹ the cache wired to them
  # ---------------------------------------------------------------------------

  # A host with no flag table owes nothing (the obligation is one-directional).
  defp app_violations(%{primitives_mount: []}), do: []

  defp app_violations(%{flag_module: true}), do: []

  defp app_violations(%{app: app, primitives_mount: mounts, flag_module: false}) do
    [
      %{
        kind: :missing_flag_module,
        app: app,
        rule: :flag_cache_wiring,
        message:
          "#{app}: mounts FeatureFlag rows (use Samen.Scopes.Primitives) at #{where(mounts)} " <>
            "but configures NO `config :samen_core, Samen.FeatureFlags.Cache, " <>
            "flag_module: <App>.Primitives.FeatureFlag` — `Samen.FeatureFlags.Cache` reads its " <>
            "DB seam from THAT app env (not from `Samen.FeatureFlags`), so every " <>
            "`evaluate/2` fails SAFE to OFF: rows exist, the operator flag admin edits them, " <>
            "and no surface reads them. Wire the cache to the Primitives mount, or remove the " <>
            "flag rows."
      }
    ]
  end

  defp where(locations) do
    Enum.map_join(locations, ", ", fn
      {path, :unparsable} -> "#{path} (unparsable — cannot certify)"
      {path, line} -> "#{path}:#{line}"
    end)
  end

  # ---------------------------------------------------------------------------
  # App discovery + the shipped-lib AST scan
  # ---------------------------------------------------------------------------

  defp app_dirs(root) do
    nested =
      root
      |> Samen.SourceGlob.expand!("*/mix.exs")
      |> Enum.map(&Path.dirname/1)
      |> Enum.filter(&File.dir?/1)
      |> Enum.map(fn dir -> {Path.basename(dir), dir} end)

    self =
      if File.regular?(Path.join(root, "mix.exs")), do: [{Path.basename(root), root}], else: []

    (self ++ nested)
    |> Enum.uniq_by(fn {_app, dir} -> Samen.SourceGlob.normalize(dir) end)
    |> Enum.sort()
  end

  defp scan_app(root, {app, dir}) do
    lib = source_files(root, Path.join(dir, "lib"))
    configs = config_files(Path.join(dir, "config"))

    %{
      app: app,
      dir: rel(dir, root),
      lib_files: length(lib),
      primitives_mount: mount_locations(lib),
      flag_module: Enum.any?(configs, &flag_module_config?/1)
    }
  end

  defp source_files(root, dir) do
    for path <- Samen.SourceGlob.expand!(dir, "**/*.ex"),
        File.regular?(path),
        {:ok, text} <- [File.read(path)] do
      %{path: rel(path, root), text: text, ast: parse(text)}
    end
  end

  defp config_files(dir) do
    for path <- Samen.SourceGlob.expand!(dir, "**/*.exs"),
        File.regular?(path),
        {:ok, text} <- [File.read(path)],
        ast = parse(text),
        ast != nil,
        do: ast
  end

  # `emit_warnings: false` — whether a host's source warns is not this gate's business.
  defp parse(text) do
    case Code.string_to_quoted(text, emit_warnings: false) do
      {:ok, ast} -> ast
      {:error, _} -> nil
    end
  end

  # The `use Samen.Scopes.Primitives` MOUNT locations in one pre-parsed shipped file. The
  # AST match (over the macro's own `defmacro` head and its `@doc` heredocs) is what keeps
  # the framework's definition from reading as a host mount.
  defp mount_locations(sources) do
    Enum.flat_map(sources, fn
      %{path: path, ast: nil, text: text} ->
        if String.contains?(text, "Samen.Scopes.Primitives"), do: [{path, :unparsable}], else: []

      %{path: path, ast: ast} ->
        for line <- call_lines(ast, &primitives_mount?/1), do: {path, line}
    end)
  end

  defp primitives_mount?({:use, _meta, [{:__aliases__, _m, parts} | _]}), do: primitives_alias?(parts)
  defp primitives_mount?(_), do: false

  # `Samen.Scopes.Primitives`, however the module is aliased/qualified at the tail.
  defp primitives_alias?(parts) when is_list(parts) do
    case Enum.take(parts, -3) do
      @primitives_module -> true
      _ -> false
    end
  end

  defp primitives_alias?(_), do: false

  # ---------------------------------------------------------------------------
  # Config detection (AST, over every config/*.exs)
  # ---------------------------------------------------------------------------

  # `config :samen_core, Samen.FeatureFlags.Cache, flag_module: <non-nil>`.
  defp flag_module_config?(ast) do
    ast_any?(ast, fn
      {:config, _meta, [:samen_core, target, opts]} ->
        cache_alias?(target) and truthy?(keyword_get(opts, @flag_module_key))

      _ ->
        false
    end)
  end

  # `Samen.FeatureFlags.Cache` as written literally in a config (or partially aliased:
  # the last two segments are what identify it).
  defp cache_alias?({:__aliases__, _meta, parts}) when is_list(parts) do
    case Enum.take(parts, -2) do
      @cache_module -> true
      _ -> false
    end
  end

  defp cache_alias?(_), do: false

  defp keyword_get(term, key) when is_list(term) do
    Enum.find_value(term, fn
      {^key, value} -> value
      _ -> nil
    end)
  end

  defp keyword_get(_term, _key), do: nil

  defp truthy?(nil), do: false
  defp truthy?(false), do: false
  defp truthy?(_), do: true

  defp ast_any?(ast, pred) do
    {_ast, found} = Macro.prewalk(ast, false, fn node, acc -> {node, acc or pred.(node)} end)
    found
  end

  defp call_lines(ast, pred) do
    {_ast, lines} =
      Macro.prewalk(ast, [], fn
        {name, meta, args} = node, acc when is_atom(name) and is_list(args) ->
          if pred.(node),
            do: {node, [Keyword.get(meta, :line, 0) | acc]},
            else: {node, acc}

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(lines)
  end

  # ---------------------------------------------------------------------------
  # The root + its degenerate shapes
  # ---------------------------------------------------------------------------

  defp root(opts) do
    case Keyword.get(opts, :root) do
      path when is_binary(path) ->
        expanded = Path.expand(path)
        if File.dir?(expanded), do: expanded, else: {:bad_root, expanded}

      _ ->
        Path.expand(File.cwd!())
    end
  end

  defp bad_root_message(path) do
    "--root #{path} is not a directory — a tree that cannot be walked certifies nothing " <>
      "(fail-closed: point --root at the checkout root that holds the app dirs, or at the " <>
      "host app itself)."
  end

  defp empty_discovery_message(root) do
    "the flag-cache-wiring scan found NO app dirs under #{root} — a scan that discovers " <>
      "nothing certifies nothing (fail-closed: an empty walk must never read as " <>
      "\"no violation\")."
  end

  # Both sides normalized: the walker's paths come back forward-slashed (Samen.SourceGlob)
  # while `root` is a `Path.expand/1` result, so a raw `Path.relative_to/2` would not strip
  # the prefix on Windows.
  defp rel(path, root) do
    Path.relative_to(Samen.SourceGlob.normalize(path), Samen.SourceGlob.normalize(root))
  end
end
