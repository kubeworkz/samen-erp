defmodule Samen.TestDbTemplateTest do
  @moduledoc """
  Equivalence gate for the pre-migrated template boot (`Samen.TestDb`).

  The template is only a speed-up if a CLONE is indistinguishable from a full migrate, and
  only safe if it can never go stale. This gate proves both, on scratch databases:

    * a cloned target's schema is byte-for-byte the schema `Ecto.Migrator` produces from the
      same migration files (columns, indexes — compared table by table);
    * adding a migration file invalidates the stamp, so the next boot does NOT reuse the old
      template (the killer regression: a stale template that silently lacks the new schema);
    * the template carries exactly one stamp row with the fingerprint of the migrations on
      disk (a template that never records its stamp is rebuilt forever — and would let a
      "stamp always matches" edit go unnoticed);
    * a template with an attached session is reported as `{:template_busy, n}` and the boot
      falls back to the plain create, instead of failing on a Postgres error string;
    * an absent migrations directory means NO template (never a hash of nothing), and an
      unmigrated database is refused as a capture source.

  The sabotage twins for this gate break exactly these properties (stamp always matches,
  stamp never written, template busy check removed); each makes one named test here fail.
  """
  use ExUnit.Case, async: false

  alias Samen.TestDb

  defmodule ScratchRepo do
    use Ecto.Repo, otp_app: :samen_core, adapter: Ecto.Adapters.Postgres
  end

  @user System.get_env("USER") || "postgres"
  # Qualified on purpose: the stamp lives OUTSIDE `public`, so the schema comparison below needs
  # no exclusion at all — a clone's public schema must equal a full migrate's exactly.
  @stamp_table "samen_test_meta.samen_test_template_meta"

  setup do
    # `Path.expand/1` normalises the Windows temp path to forward slashes: `Ecto.Migrator`
    # finds migrations with `Path.wildcard/1`, which does not glob a backslash path on this
    # host (``…\\Temp\x/**/*.exs`` → no matches), so an un-normalised dir would silently
    # collect zero migrations.
    dir =
      Path.expand(
        Path.join(System.tmp_dir!(), "samen_tdb_migrations_#{System.unique_integer([:positive])}")
      )

    File.mkdir_p!(dir)

    # Every scratch database this test creates is dropped through ONE maintenance connection:
    # a `Postgrex.start_link` per database costs ~0.4s on this host, which is more than the
    # boots the gate is measuring.
    {:ok, cleaner} = Agent.start(fn -> [] end)
    Process.put(:samen_test_db_cleaner, cleaner)

    on_exit(fn ->
      stop_repo()
      drop_databases(Agent.get(cleaner, & &1))
      Agent.stop(cleaner)
      File.rm_rf!(dir)
    end)

    {:ok, dir: dir}
  end

  test "a cloned target has exactly the schema a full migrate produces", %{dir: dir} do
    write_migration(dir, "20260101000001", "gate_probe")
    write_migration(dir, "20260101000002", "gate_probe_v2")

    template = track(db("tpl_equiv"))
    target = track(db("equiv_target"))
    second = track(db("equiv_second"))
    control = track(db("equiv_control"))

    # First boot: nothing to clone, so the plain create + the caller's migrate run, and the
    # completed schema is captured as the template.
    {first, capture} = boot(config(target), dir, template)
    assert first == {:legacy, :template_missing}
    assert capture == :captured

    migrated = schema_dump(config(target))
    refute migrated == {[], []}
    assert "gate_probe.name:text" in elem(migrated, 0)

    # Second boot: cloned from the template, no plugin migration needed.
    {second_info, second_capture} = boot(config(second), dir, template)
    assert second_info == {:template, :cloned}
    assert second_capture == :current

    cloned = schema_dump(config(second))

    # ...and a control database migrated by Ecto itself, with no template involved at all.
    :ok = TestDb.ensure_up!(config(control), template: false)
    migrate!(config(control), dir)
    control_schema = schema_dump(config(control))

    assert cloned == control_schema
    assert cloned == migrated
  end

  test "a changed migration invalidates the template (no stale reuse)", %{dir: dir} do
    write_migration(dir, "20260101000001", "gate_probe")

    template = track(db("tpl_stale"))
    first = track(db("stale_first"))
    second = track(db("stale_second"))
    third = track(db("stale_third"))

    {_, :captured} = boot(config(first), dir, template)

    # A new migration lands on disk: the template's stamp no longer describes the schema
    # every boot must have.
    write_migration(dir, "20260101000002", "gate_probe_v3")

    {stale, stale_capture} = boot(config(second), dir, template)

    assert match?({:legacy, {:stamp_mismatch, _found, _expected}}, stale),
           "a stale template must not be cloned, got: #{inspect(stale)}"

    assert stale_capture == :captured
    assert "gate_probe_v3.name:text" in elem(schema_dump(config(second)), 0)

    {fresh, _} = boot(config(third), dir, template)
    assert fresh == {:template, :cloned}
    assert "gate_probe_v3.name:text" in elem(schema_dump(config(third)), 0)
  end

  test "the template carries exactly one stamp for the migrations on disk", %{dir: dir} do
    write_migration(dir, "20260101000001", "gate_probe")

    template = track(db("tpl_stamp"))
    target = track(db("stamp_target"))

    {_, :captured} = boot(config(target), dir, template)

    {:ok, fingerprint} = TestDb.template_fingerprint(dir)
    assert query_rows(template, "SELECT migrations_hash FROM #{@stamp_table}") == [[fingerprint]]
  end

  test "a template with an attached session is reported busy, never cloned", %{dir: dir} do
    write_migration(dir, "20260101000001", "gate_probe")

    template = track(db("tpl_busy"))
    first = track(db("busy_first"))
    second = track(db("busy_second"))

    {_, :captured} = boot(config(first), dir, template)

    # A session parked on the template is exactly what Postgres refuses to clone from; the
    # boot must NAME that (busy, with a count) and fall back, not fail on a driver error.
    {:ok, squatter} = Postgrex.start_link(config(template))

    try do
      {info, _capture} = boot(config(second), dir, template)

      assert match?({:legacy, {:template_busy, n}} when n >= 1, info),
             "expected a busy-template refusal, got: #{inspect(info)}"
    after
      GenServer.stop(squatter)
    end
  end

  test "no migrations directory means no template, and a plain create", %{} do
    orphan = track(db("orphan"))

    missing_dir =
      Path.join(System.tmp_dir!(), "samen_tdb_absent_#{System.unique_integer([:positive])}")

    info =
      TestDb.ensure_up_info!(
        config(orphan),
        repo: ScratchRepo,
        template: "samen_tdb_never_#{System.unique_integer([:positive])}",
        migrations_path: missing_dir
      )

    assert info == {:legacy, :no_template}
    assert schema_dump(config(orphan)) == {[], []}
  end

  test "an unmigrated database is never captured as a template", %{dir: dir} do
    write_migration(dir, "20260101000001", "gate_probe")

    template = track(db("tpl_unmigrated"))
    target = track(db("unmigrated_target"))

    :ok = TestDb.ensure_up!(config(target), template: false)

    capture =
      TestDb.capture_template!(
        config(target),
        repo: ScratchRepo,
        template: template,
        migrations_path: dir
      )

    assert match?({:error, {:not_fully_migrated, [], [_version]}}, capture)
    assert query_rows(template, "SELECT 1") == :unreachable
  end

  test "capture leaves the repo lifecycle alone when the boot owns it", %{dir: dir} do
    write_migration(dir, "20260101000001", "gate_probe")

    template = track(db("tpl_boot"))
    target = track(db("boot_target"))

    # `boot!/2`'s shape: create, migrate through a pool of the boot's own, then capture with
    # NO pool running (the boot restarts the caller's pool afterwards, not the capture).
    :ok = TestDb.ensure_up!(config(target), template: false)
    migrate!(config(target), dir)
    stop_repo()

    assert TestDb.capture_template!(
             config(target),
             repo: ScratchRepo,
             template: template,
             migrations_path: dir
           ) == :captured

    assert Process.whereis(ScratchRepo) == nil
    assert [[_hash]] = query_rows(template, "SELECT migrations_hash FROM #{@stamp_table}")
  end

  # ── helpers ────────────────────────────────────────────────────────────────

  defp boot(cfg, dir, template) do
    stop_repo()

    info =
      TestDb.ensure_up_info!(
        cfg,
        repo: ScratchRepo,
        template: template,
        migrations_path: dir,
        template_attempts: 0
      )

    migrate!(cfg, dir)

    capture =
      TestDb.capture_template!(
        cfg,
        repo: ScratchRepo,
        template: template,
        migrations_path: dir
      )

    start_repo!(cfg)
    {info, capture}
  end

  defp migrate!(cfg, dir) do
    start_repo!(cfg)

    # The same migration file is loaded by several boots in this gate (target, control,
    # cloned), which makes `Ecto.Migrator` recompile it; that is expected, not a defect.
    previous = Code.get_compiler_option(:ignore_module_conflict)
    Code.put_compiler_option(:ignore_module_conflict, true)

    try do
      Ecto.Migrator.run(ScratchRepo, dir, :up, all: true)
    after
      Code.put_compiler_option(:ignore_module_conflict, previous)
    end
  end

  defp start_repo!(cfg) do
    case Process.whereis(ScratchRepo) do
      nil ->
        {:ok, _} = ScratchRepo.start_link(cfg)
        :ok

      _pid ->
        :ok
    end
  end

  defp stop_repo do
    case Process.whereis(ScratchRepo) do
      nil -> :ok
      pid -> Supervisor.stop(pid, :normal, 30_000)
    end

    :ok
  catch
    :exit, _ -> :ok
  end

  defp schema_dump(cfg) do
    stop_repo()
    {:ok, _} = ScratchRepo.start_link(cfg)

    try do
      columns =
        ScratchRepo.query!(
          "SELECT table_name || '.' || column_name || ':' || data_type " <>
            "FROM information_schema.columns " <>
            "WHERE table_schema = 'public' ORDER BY 1"
        ).rows
        |> Enum.map(&hd/1)

      indexes =
        ScratchRepo.query!(
          "SELECT indexname FROM pg_indexes " <>
            "WHERE schemaname = 'public' ORDER BY 1"
        ).rows
        |> Enum.map(&hd/1)

      {columns, indexes}
    after
      stop_repo()
    end
  end

  # A missing database is REPORTED as `:unreachable`, never probed: connecting to one would
  # log a Postgres FATAL (`3D000`) into the suite output for an assertion about absence.
  defp query_rows(database, sql) do
    if database_exists?(database) do
      fetch_rows(database, sql)
    else
      :unreachable
    end
  end

  defp database_exists?(name) do
    case Postgrex.start_link(config("postgres")) do
      {:ok, conn} ->
        try do
          %Postgrex.Result{rows: [[n]]} =
            Postgrex.query!(conn, "SELECT count(*) FROM pg_database WHERE datname = $1", [name])

          n > 0
        after
          GenServer.stop(conn)
        end

      {:error, _} ->
        false
    end
  end

  defp fetch_rows(database, sql) do
    case Postgrex.start_link(config(database)) do
      {:ok, conn} ->
        try do
          case Postgrex.query(conn, sql, []) do
            {:ok, %Postgrex.Result{rows: rows}} -> rows
            {:error, _} -> :unreachable
          end
        after
          GenServer.stop(conn)
        end

      {:error, _} ->
        :unreachable
    end
  end

  # Digits only, so the module alias stays valid; the per-test uniqueness keeps `mix test`
  # from printing "redefining module" warnings when several tests migrate the same version.
  defp migration_module(dir, version) do
    "M" <> (dir |> Path.basename() |> String.replace(~r/\D/, "")) <> version
  end

  defp write_migration(dir, version, table) do
    body = """
    defmodule Samen.TestDbTemplateTest.#{migration_module(dir, version)} do
      use Ecto.Migration

      def change do
        create table(:#{table}, primary_key: false) do
          add :name, :text
        end

        create index(:#{table}, [:name])
      end
    end
    """

    File.write!(Path.join(dir, "#{version}_gate_#{table}.exs"), body)
  end

  defp config(database) do
    [
      username: @user,
      password: "",
      hostname: "localhost",
      database: database,
      timeout: 60_000
    ]
  end

  defp db(prefix) do
    track("samen_tdb_#{prefix}_#{System.unique_integer([:positive])}")
  end

  defp track(name) do
    case Process.get(:samen_test_db_cleaner) do
      nil -> drop_databases([name])
      cleaner -> Agent.update(cleaner, &[name | &1])
    end

    name
  end

  defp drop_databases([]), do: :ok

  defp drop_databases(names) do
    case Postgrex.start_link(config("postgres")) do
      {:ok, conn} ->
        try do
          Enum.each(names, fn name ->
            _ =
              Postgrex.query(
                conn,
                "SELECT pg_terminate_backend(pid) FROM pg_stat_activity " <>
                  "WHERE datname = $1 AND pid <> pg_backend_pid()",
                [name]
              )

            _ = Postgrex.query(conn, "DROP DATABASE IF EXISTS \"#{name}\"", [])
          end)
        after
          GenServer.stop(conn)
        end

      {:error, _} ->
        :ok
    end
  end
end
