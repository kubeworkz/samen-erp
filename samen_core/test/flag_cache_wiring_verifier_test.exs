defmodule Mix.Tasks.Samen.Verify.FlagCacheWiringTest do
  @moduledoc """
  `mix samen.verify.flag_cache_wiring` — the silently-off-everywhere build gate.

  GREEN: a host that mounts `Samen.Scopes.Primitives` and wires
  `Samen.FeatureFlags.Cache, flag_module:` is clean. RED: the mount without the wiring is
  ONE named violation attributed to the app and the rule. ANTI-VACUITY: the walker is
  asserted to have actually SEEN a mount (the macro's own definition and `@doc` examples
  must NOT read as one), and an empty tree FAILS rather than passing quietly.
  """
  use ExUnit.Case, async: true

  alias Mix.Tasks.Samen.Verify.FlagCacheWiring, as: V

  @repo_root Path.expand("../..", __DIR__)

  # ---------------------------------------------------------------------------
  # scratch trees
  # ---------------------------------------------------------------------------

  defp tree!(apps) do
    root = Path.join(System.tmp_dir!(), "fcw_#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    for {app, files} <- apps do
      for {rel, content} <- files do
        path = Path.join([root, to_string(app), rel])
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, content)
      end
    end

    root
  end

  defp mix_exs(app) do
    """
    defmodule #{Macro.camelize(app)}.MixProject do
      def project, do: [app: :#{app}, version: "0.0.0"]
    end
    """
  end

  # `:mount?` / `:wired?` select which pieces land in the app's files.
  defp app_files(app, opts \\ []) do
    mount? = Keyword.get(opts, :mount?, true)
    wired? = Keyword.get(opts, :wired?, true)

    wiring =
      if wired? do
        "config :samen_core, Samen.FeatureFlags.Cache, " <>
          "flag_module: #{Macro.camelize(app)}.Primitives.FeatureFlag\n"
      else
        # The seam a host DOES set, and the one that made samenerp look wired.
        "config :samen_core, Samen.FeatureFlags, emit: {Samen.Analytics, :track}\n"
      end

    primitives =
      if mount? do
        """
        defmodule #{Macro.camelize(app)}.Primitives do
          use Ash.Domain, validate_config_inclusion?: false

          use Samen.Scopes.Primitives,
            otp_app: :#{app},
            repo: #{Macro.camelize(app)}.Repo,
            namespace: #{Macro.camelize(app)}.Primitives
        end
        """
      else
        """
        defmodule #{Macro.camelize(app)}.NotFlags do
          def nothing, do: :ok
        end
        """
      end

    %{
      "mix.exs" => mix_exs(app),
      "config/config.exs" => "import Config\n" <> wiring,
      "lib/#{app}/primitives.ex" => primitives
    }
  end

  defp records(root, app \\ "widgets") do
    V.violation_records(root: root)
    |> Enum.filter(&(&1[:app] == app))
  end

  # ---------------------------------------------------------------------------
  # GREEN
  # ---------------------------------------------------------------------------

  test "GREEN: mounted flags with flag_module wired is clean" do
    root = tree!(widgets: app_files("widgets"))

    assert V.violations(root: root) == []
    assert V.violation_records(root: root) == []

    # Non-vacuity: the walker actually SAW the mount and the wiring.
    [scan] = V.scan(root: root).apps
    assert scan.primitives_mount != []
    assert scan.lib_files >= 1
    assert scan.flag_module
  end

  # ---------------------------------------------------------------------------
  # RED
  # ---------------------------------------------------------------------------

  test "RED: the mount without flag_module is ONE named violation" do
    root = tree!(widgets: app_files("widgets", wired?: false))

    assert [record] = records(root)
    assert record.kind == :missing_flag_module
    assert record.rule == :flag_cache_wiring
    assert record.app == "widgets"
    assert record.message =~ "primitives.ex"
    assert record.message =~ "Samen.FeatureFlags.Cache"
    assert record.message =~ "flag_module"
  end

  test "the emit seam alone does NOT satisfy the gate (the samenerp defect)" do
    root = tree!(widgets: app_files("widgets", wired?: false))

    assert [%{kind: :missing_flag_module}] = records(root)
  end

  test "a host that mounts no flags owes nothing — the obligation is one-directional" do
    root = tree!(widgets: app_files("widgets", mount?: false, wired?: false))

    assert V.violations(root: root) == []
  end

  # ---------------------------------------------------------------------------
  # ANTI-VACUITY — the mount signal is the CALL, not the definition or the docs
  # ---------------------------------------------------------------------------

  test "the macro's own definition + @doc examples never read as a mount" do
    [scan] = V.scan(root: Path.join(@repo_root, "samen_core")).apps

    assert scan.lib_files > 50, "expected the samen_core lib walk to be non-vacuous"
    assert scan.primitives_mount == [],
           "samen_core ships the `Samen.Scopes.Primitives` DEFINITION (and @doc examples) — " <>
             "neither is a host mount, so its shipped lib/ mounts no flag table"
  end

  @tag timeout: 300_000
  test "the real monorepo tree satisfies its own gate (every host mount is wired)" do
    [samenerp] = V.scan(root: Path.join(@repo_root, "samenerp")).apps

    assert samenerp.primitives_mount != [],
           "expected samenerp's shipped lib to mount Samen.Scopes.Primitives — the walk went " <>
             "vacuous (a glob that matches nothing must never read as no violation)"

    assert samenerp.flag_module

    assert V.violations(root: @repo_root) == []
  end

  # ---------------------------------------------------------------------------
  # FAIL-CLOSED
  # ---------------------------------------------------------------------------

  test "an explicit --root that is not a directory is :bad_root, never a skip" do
    missing = Path.join(System.tmp_dir!(), "fcw_missing_#{System.unique_integer([:positive])}")

    assert [%{kind: :bad_root}] = V.violation_records(root: missing)
  end

  test "an explicit --root that discovers no app is :empty_discovery, never a pass" do
    empty = Path.join(System.tmp_dir!(), "fcw_empty_#{System.unique_integer([:positive])}")
    File.mkdir_p!(empty)
    on_exit(fn -> File.rm_rf!(empty) end)

    assert [%{kind: :empty_discovery}] = V.violation_records(root: empty)
  end

  # ---------------------------------------------------------------------------
  # CLI
  # ---------------------------------------------------------------------------

  test "unknown switches and a bad --format are violations (a mistyped run never exits 0)" do
    assert V.cli_opts(["--root", "/tmp"])[:root] == "/tmp"
    assert V.cli_opts(["--format", "json"])[:format] == "json"
    assert V.cli_invalid(["--rrot"]) != []
  end

  test "END TO END: a red tree exits 1 and prints its JSON report" do
    root = tree!(widgets: app_files("widgets", wired?: false))

    {output, status} =
      System.cmd(
        "mix",
        ["samen.verify.flag_cache_wiring", "--root", root, "--format", "json"],
        cd: Path.join(@repo_root, "samen_core"),
        env: [{"MIX_ENV", "test"}],
        stderr_to_stdout: true
      )

    assert status == 1, "expected a failing exit — got #{status}:\n#{output}"

    document =
      output
      |> String.split("\n", trim: true)
      |> Enum.reverse()
      |> Enum.find_value(fn line ->
        case Jason.decode(String.trim(line)) do
          {:ok, %{"task" => _} = doc} -> doc
          _ -> nil
        end
      end)

    assert document, "no JSON report on stdout:\n#{output}"
    assert document["task"] == "samen.verify.flag_cache_wiring"
    assert document["status"] == "fail"
    assert document["violation_count"] == 1
  end
end
