defmodule Samen.TestDb do
  @moduledoc """
  The ONE tolerant database boot shared by every harness that owns its own database: the
  `priv/*_probe.exs` probes, the emitted `priv/ci_bootstrap.exs`, and the emitted
  `test/test_helper.exs`.

  `boot!/2` = quiesce any running pool → ensure the database exists → migrate it through a
  pool of its OWN → start the repo on its CONFIGURED pool. `ensure_up!/2` is the create step
  alone, for a caller that must do something BETWEEN create and migrate (e.g. samen_core's own
  test helper, which pre-checks the `pgvector` extension and fails with an actionable message
  instead of an opaque `CREATE EXTENSION` error).

  ## Why tolerance here is CORRECT, not a swallowed failure

  Every caller runs *after* another BEAM has just exited — the `mix test` VM whose pool is
  still closing its sessions, or a sibling `ci.sh` gate on the same Postgres. In that window
  `storage_down/1` legitimately answers `{:error, :being_accessed}` (or a pool timeout), and
  the `storage_up/1` that follows answers `{:error, :already_up}` because the database was
  never dropped. A harness that hard-matches `:ok = storage_up(...)` MatchError-kills on that
  benign race before it can assert anything (observed 2026-10-20: the PawChart and SamenERP
  anti-tautology probes died at their own boot line under the root gate).

  What every caller actually needs is a MIGRATED database, so:

    * a pool that is ALREADY RUNNING is stopped first, and the boot REFUSES (loudly) to drop
      a database under a pool its supervisor keeps restarting — see `stop_repo!/1`;
    * migrations run on a dedicated, non-sandbox pool (Ecto's minimum two connections), so a
      SQL Sandbox never answers the migrator's second connection with a redirect to its own
      busy proxy — see `migrate_on_its_own_pool!/2`;
    * the drop is BEST-EFFORT — it only converges the schema, and whatever survives is
      re-migrated by the caller anyway — but a drop that did not COMPLETE is retried until it
      does (see `drop_best_effort/2`: a `psql` timeout means the DROP is still running
      server-side, and it must not land after the create);
    * the create is RETRIED (20 × 500ms by default) until the database verifiably reports
      `:up`, tolerating both "already up" answers;
    * everything else RAISES — an uncreatable database, an exhausted retry budget, or an
      adapter that cannot manage storage at all stops the harness loudly with the adapter's
      own reason.

  This is a tolerant boot, never a silent bypass: it does not weaken a single assertion in the
  harness that calls it, and it never turns a real failure into a green run.

  ## Pre-migrated template database (why the boot is fast, and why it cannot go stale)

  Replaying a whole migration history on every boot is the dominant cost of a test run:
  samen_core is 122 versions, each its own transaction, measured at ~34s on this host — and
  the sabotage sweep boots an app once per patch (437 boots). A boot therefore CLONES a
  pre-migrated template database (`<otp_app>_test_template`) into the target instead
  (`CREATE DATABASE <target> TEMPLATE <template>`, measured ~1.4s for the same schema):

    * `ensure_up!/2` clones the template when its STAMP matches the migrations on disk. It
      never migrates: the caller's own migrate still runs next (and its pgvector pre-check
      still comes first), it is simply a no-op on a cloned database;
    * `capture_template!/2` replaces the template with a copy of the just-migrated target —
      called by `boot!/2` after a successful migrate, and by samen_core's own test helper
      after its migrate. It refuses to capture unless the target's applied
      `schema_migrations` set is exactly the set of migration files on disk, so a truncated
      or half-migrated database never becomes a template;
    * the stamp (`samen_test_meta.samen_test_template_meta` inside the template — a schema of
      its own, so the cloned `public` schema stays exactly what the migrations produce and no
      parity/registry verifier has to exclude a bookkeeping table) is a SHA-256 over every
      migration's filename AND content, plus the `ecto`/`ecto_sql` versions. Adding, editing
      or deleting a migration changes it, so a stale template can only be reused by code that
      stopped comparing stamps — which is exactly what the sabotage twins for this gate
      break. There is no "assume it is current" path.

  Fail-honest throughout: every template problem (no maintenance connection, a template with
  an attached session, a failed clone, a stamp mismatch) is LOGGED with its reason and the
  boot continues on the plain create + migrate path — never a silently different schema, and
  never a hidden migration. The template path is skipped entirely when the boot does not own
  the repo lifecycle (`start_repo?: false` is a precondition, as `boot!/2` already requires):
  a boot cannot drop a database its own pool is attached to.

  `SAMEN_TEST_DB_TEMPLATE=0` turns the clone path off for one run (the fallback path is
  unchanged); `template: false` does the same per call.
  """

  @default_timeout 60_000
  @default_attempts 20
  @retry_interval 500

  # DBConnection's default `:ownership_timeout` is 120s, and `Ecto.Migrator` holds ONE
  # checked-out connection — and the migration advisory lock on it — for the WHOLE run.
  # A host with a long migration history (samen_web: 89 versions, samenerp: 41) can exceed
  # that ceiling when the root gate's five app tiers migrate concurrently against one
  # Postgres: observed 2026-11-02, `samen_web_test` and `samenerp_test` both died at
  # 13:32:36 with `{:error, :rollback}` from `do_lock_for_migrations` after samenerp had
  # spent 102s on 31 versions. The fix is headroom for a legitimate long migrate, not a
  # weaker gate: every migration still runs, every assertion still fires.
  @default_ownership_timeout 300_000
  @drop_attempts 2

  # Ecto's own migration guard: "When migrations run, Ecto uses one connection to maintain a
  # lock and another to run migrations", and it raises for any pool smaller than this.
  @migration_pool_size 2

  @stop_timeout 30_000
  # A supervisor restarts a stopped child asynchronously; the boot waits this long after the
  # repo vanishes before concluding that nothing is going to bring it back.
  @restart_grace 100

  # ── template boot ──────────────────────────────────────────────────────────
  # The stamp table lives INSIDE the template (and therefore inside every clone). It is the
  # only table a clone has that the migrations did not create, and the equivalence gate
  # excludes exactly this name when it compares a clone against a full migrate.
  # The stamp lives in a schema of its own, OUTSIDE the cloned `public` schema: a database's
  # public schema is the app's schema (every parity/registry verifier reads it, and a cloned
  # target must be indistinguishable from a migrated one), so boot bookkeeping has no business
  # there. Nothing has to special-case or exclude it.
  @template_stamp_schema "samen_test_meta"
  @template_stamp_table "samen_test_template_meta"
  @template_suffix "_test_template"
  # How many × @template_retry_interval to wait for a template's closing sessions to go
  # before concluding the template is genuinely busy.
  @template_attempts 10
  @template_retry_interval 250
  @maintenance_databases ["postgres", "template1"]

  # A maintenance connection is a plain Postgrex connection to a server-wide database
  # (`CREATE DATABASE … TEMPLATE` cannot run from inside the database being cloned, and the
  # template must have NO session of ours attached). Only real connection options are kept:
  # Postgrex refuses unknown keys, and the repo config carries Ecto-only ones.
  @postgrex_keys [
    :username,
    :password,
    :hostname,
    :port,
    :socket_dir,
    :socket_options,
    :ssl,
    :ssl_opts,
    :connect_timeout,
    :parameters,
    :types,
    :show_sensitive_data_on_connection_error,
    :disconnect_on_error_codes,
    :backoff_type
  ]

  @typedoc "A repo module (the emitted harnesses) or an explicit repo config (a scratch DB)."
  @type repo_or_config :: module() | keyword()

  @typedoc """
  What `ensure_up_info!/2` actually did — named, so a caller/gate never has to parse a log line.

    * `{:template, :cloned}` — the target was created by cloning a stamp-matching template.
    * `{:legacy, :no_template}` — no applicable template (no repo module, disabled, no
      migrations dir, no `:otp_app` to name one).
    * `{:legacy, :repo_running}` — the boot does not own the repo lifecycle, so it did not
      touch a database a live pool may be attached to.
    * `{:legacy, reason}` — the template path failed (busy/unstamped/not cloneable) and the
      boot fell back to the plain create; the reason is logged and returned.
  """
  @type boot_outcome ::
          {:template, :cloned}
          | {:legacy, :no_template | :repo_running | term()}

  @doc """
  Bring the database up, tolerating the benign drop/create races described in the moduledoc.

  Accepts a repo module (as every emitted harness uses) or an explicit `config` keyword (as a
  verifier's scratch database does). Returns `:ok`; raises when the database cannot be brought
  up — never returns `{:error, _}`.

  ## Options

    * `:timeout` — per-storage-op timeout in ms (default `#{@default_timeout}`); a contended
      DROP/CREATE on a busy local Postgres can outlast Ecto's own 15s default.
    * `:attempts` — create retries before raising (default `#{@default_attempts}`).
    * `:template` — `false` disables the pre-migrated template clone; a binary names the
      template database explicitly (default: `<otp_app>_test_template`).
    * `:migrations_path` — override the migrations directory the stamp is computed over
      (default: `Ecto.Migrator.migrations_path(repo)`).
    * `:maintenance_database` — where `CREATE DATABASE` runs (default: `postgres`, then
      `template1`).
    * `:template_attempts` — how many times to wait for a template's closing sessions before
      declaring it busy (default `#{@template_attempts}`).
  """
  @spec ensure_up!(repo_or_config(), keyword()) :: :ok
  def ensure_up!(repo_or_config, opts \\ []) do
    _ = ensure_up_info!(repo_or_config, opts)
    :ok
  end

  @doc """
  `ensure_up!/2` that reports what it did (see `t:boot_outcome/0`).

  The only observable difference is the return value: the create is exactly the one
  `ensure_up!/2` performs, and every failure `ensure_up!/2` would raise on still raises.
  """
  @spec ensure_up_info!(repo_or_config(), keyword()) :: boot_outcome()
  def ensure_up_info!(repo_or_config, opts \\ [])

  def ensure_up_info!(repo, opts) when is_atom(repo) do
    ensure_up_info!(
      repo.config(),
      opts |> Keyword.put(:repo, repo) |> Keyword.put(:adapter, repo.__adapter__())
    )
  end

  def ensure_up_info!(config, opts) when is_list(config) do
    :ok = ensure_conn_apps_started!()

    adapter = Keyword.get(opts, :adapter, Ecto.Adapters.Postgres)
    config = Keyword.put_new(config, :timeout, Keyword.get(opts, :timeout, @default_timeout))

    unless manageable?(adapter) do
      raise ArgumentError,
            "#{inspect(adapter)} cannot manage storage (no storage_up/1) — cannot create " <>
              "#{inspect(config[:database])}. Pass a Postgres-backed repo or config."
    end

    case template_plan(config, opts) do
      {:ok, plan} ->
        if Process.whereis(plan.repo) do
          :ok = legacy_up!(adapter, config, opts)
          {:legacy, :repo_running}
        else
          case clone_into_target(plan, config, opts) do
            {:ok, :cloned} ->
              {:template, :cloned}

            {:error, reason} ->
              log_fallback(reason, plan)
              :ok = legacy_up!(adapter, config, opts)
              {:legacy, reason}
          end
        end

      :none ->
        :ok = legacy_up!(adapter, config, opts)
        {:legacy, :no_template}
    end
  end

  @doc """
  Bring the database up and leave the repo running on its configured pool, migrated to `:up`:
  stop any pool that is already running, ensure the database exists (`ensure_up!/2`), migrate
  it through a pool of the boot's own, then start the repo for its caller.

  After a successful migrate the boot captures the migrated schema as the app's template (see
  `capture_template!/2`) — a failure to capture is logged and never fails the boot: it is a
  speed-up, not a check.

  Returns `:ok`; raises on any failure (including a repo that cannot start, or one a supervisor
  keeps restarting). This is the whole boot an emitted probe / `ci_bootstrap.exs` /
  `test_helper.exs` needs.
  """
  @spec boot!(module(), keyword()) :: :ok
  def boot!(repo, opts \\ []) when is_atom(repo) do
    :ok = stop_repo!(repo)
    :ok = ensure_up!(repo, opts)

    ownership_timeout = Keyword.get(opts, :ownership_timeout, @default_ownership_timeout)

    :ok = migrate_on_its_own_pool!(repo, ownership_timeout)

    case capture_template!(repo, opts) do
      :captured ->
        log("captured the migrated schema as the test template for #{inspect(repo)}")

      :current ->
        :ok

      :skipped ->
        :ok

      {:error, reason} ->
        log("template capture skipped (#{inspect(reason)}); the next boot migrates")
    end

    :ok = start_repo!(repo, ownership_timeout)
    :ok
  end

  @doc """
  Replace the app's template with a copy of the just-migrated target database.

  Call it immediately after a successful migrate, on a database that has not run anything
  else yet: a template is cloned into every later boot's target, so whatever rows it contains
  are cloned too.

  Refuses (returns `{:error, {:not_fully_migrated, applied, expected}}` and logs) unless the
  target's applied `schema_migrations` set is exactly the migration files on disk — a
  truncated or half-migrated database must never become the schema every boot inherits. A
  stamp that already matches the migrations on disk is a no-op (`:current`).

  Returns `:captured`, `:current`, `:skipped` (no applicable template), or `{:error, reason}`.
  """
  @spec capture_template!(repo_or_config(), keyword()) ::
          :captured | :current | :skipped | {:error, term()}
  def capture_template!(repo_or_config, opts \\ [])

  def capture_template!(repo, opts) when is_atom(repo) do
    capture_template!(
      repo.config(),
      opts |> Keyword.put(:repo, repo) |> Keyword.put(:adapter, repo.__adapter__())
    )
  end

  def capture_template!(config, opts) when is_list(config) do
    case template_plan(config, opts) do
      {:ok, plan} ->
        with {:ok, conn} <- maintenance_conn(config, opts) do
          try do
            lock!(conn, plan.template)

            try do
              if database_exists?(conn, plan.template) and
                   read_stamp(plan.template, config) == plan.hash do
                :current
              else
                capture_locked(plan, config, opts, conn)
              end
            after
              unlock(conn, plan.template)
            end
          rescue
            exception -> {:error, Exception.message(exception)}
          catch
            :exit, reason -> {:error, {:exit, reason}}
            kind, reason -> {:error, {kind, reason}}
          after
            close_conn(conn)
          end
        end

      :none ->
        :skipped
    end
  end

  @doc """
  The stamp a template must carry to be cloned: a SHA-256 over the migrations directory's
  filenames and contents (sorted), plus the `ecto`/`ecto_sql` versions.

  Returns `{:error, {:no_migrations, path}}` for an empty/absent directory — never a hash of
  nothing, which would certify any database as current.
  """
  @spec template_fingerprint(Path.t()) :: {:ok, String.t()} | {:error, term()}
  def template_fingerprint(path) do
    case File.ls(path) do
      {:ok, names} ->
        files =
          names
          |> Enum.filter(&String.ends_with?(&1, [".exs", ".ex"]))
          |> Enum.sort()

        if files == [] do
          {:error, {:no_migrations, path}}
        else
          case migration_digests(path, files) do
            {:ok, digests} ->
              {:ok,
               :crypto.hash(:sha256, [digests, versions_stamp()]) |> Base.encode16(case: :lower)}

            {:error, reason} ->
              {:error, reason}
          end
        end

      {:error, reason} ->
        {:error, {:migrations_unreadable, path, reason}}
    end
  end

  # ── internals: the template plan ───────────────────────────────────────────

  # A plan only exists when ALL of these hold, and every one of them is a refusal rather than
  # a guess — a plan with an unknown path or an empty hash would be a silent staleness bug:
  # a repo module to run the capture migrate through, the clone path enabled, a `:otp_app` (or
  # an explicit `:template`) to name the template, a REAL migrations directory, and a target
  # that is not the template itself.
  defp template_plan(config, opts) do
    repo = Keyword.get(opts, :repo)
    target = config[:database]

    with true <- not is_nil(repo),
         true <- template_enabled?(opts),
         true <- is_binary(target),
         {:ok, path} <- migrations_dir(repo, opts),
         {:ok, hash} <- template_fingerprint(path),
         {:ok, template} <- template_name(config, opts),
         {:ok, template} <- distinct_names(template, target) do
      {:ok,
       %{
         repo: repo,
         path: path,
         hash: hash,
         template: template,
         target: target,
         app: config[:otp_app]
       }}
    else
      _ -> :none
    end
  end

  defp template_enabled?(opts) do
    case Keyword.get(opts, :template) do
      false -> false
      _ -> System.get_env("SAMEN_TEST_DB_TEMPLATE") != "0"
    end
  end

  defp migrations_dir(repo, opts) do
    path =
      Keyword.get(opts, :migrations_path) ||
        try do
          Ecto.Migrator.migrations_path(repo)
        rescue
          _ -> nil
        end

    if is_binary(path) and File.dir?(path), do: {:ok, Path.expand(path)}, else: :none
  end

  defp template_name(config, opts) do
    case Keyword.get(opts, :template) do
      name when is_binary(name) ->
        {:ok, name}

      _ ->
        case config[:otp_app] do
          nil -> :none
          app -> {:ok, "#{app}#{@template_suffix}"}
        end
    end
  end

  defp distinct_names(template, target) do
    cond do
      template == target -> :none
      String.length(template) > 63 -> :none
      true -> {:ok, template}
    end
  end

  defp migration_digests(path, files) do
    Enum.reduce_while(files, {:ok, []}, fn name, {:ok, acc} ->
      case File.read(Path.join(path, name)) do
        {:ok, body} -> {:cont, {:ok, [acc, name, <<0>>, body, <<0>>]}}
        {:error, reason} -> {:halt, {:error, {:migration_unreadable, name, reason}}}
      end
    end)
  end

  # The stamp's LOCATION is part of the fingerprint too: a template built while the stamp lived
  # in another schema must be rebuilt, not reused because its migration hash happens to match.
  defp versions_stamp do
    [
      "stamp=#{@template_stamp_schema}.#{@template_stamp_table}"
      | for(app <- [:ecto, :ecto_sql], do: "#{app}=#{dep_version(app)}")
    ]
  end

  defp dep_version(app) do
    case Application.spec(app, :vsn) do
      nil -> "unknown"
      vsn -> to_string(vsn)
    end
  end

  # ── internals: clone (ensure_up) ───────────────────────────────────────────

  defp clone_into_target(plan, config, opts) do
    adapter = Keyword.get(opts, :adapter, Ecto.Adapters.Postgres)

    case maintenance_conn(config, opts) do
      {:ok, conn} ->
        try do
          lock!(conn, plan.template)

          try do
            clone_locked(plan, config, adapter, conn, opts)
          after
            unlock(conn, plan.template)
          end
        rescue
          exception -> {:error, Exception.message(exception)}
        catch
          :exit, reason -> {:error, {:exit, reason}}
          kind, reason -> {:error, {kind, reason}}
        after
          close_conn(conn)
        end

      {:error, reason} ->
        {:error, {:maintenance_connection, reason}}
    end
  end

  defp clone_locked(plan, config, adapter, conn, opts) do
    if not database_exists?(conn, plan.template) do
      {:error, :template_missing}
    else
      stamp = read_stamp(plan.template, config)

      if stamp != plan.hash do
        {:error, {:stamp_mismatch, stamp, plan.hash}}
      else
        with :ok <- await_template_idle!(plan.template, conn, template_attempts(opts)) do
          _ = drop_best_effort(adapter, config)
          create_database!(conn, plan.target, plan.template)
          await_visible!(adapter, config, opts)
          {:ok, :cloned}
        end
      end
    end
  end

  # A template is cloneable only while NO session is attached to it: Postgres refuses
  # `CREATE DATABASE … TEMPLATE t` while t is in use. Closing sessions linger for a moment, so
  # wait; when they do not go, say so (the count is the observed fact) and let the caller fall
  # back to the plain create instead of failing a boot on a Postgres error string.
  defp await_template_idle!(template, conn, attempts) do
    case busy_sessions(conn, template) do
      n when n == 0 ->
        :ok

      n when attempts > 0 ->
        log(
          "template #{template} still has #{n} attached session(s); waiting (#{attempts} attempt(s) left)"
        )

        Process.sleep(@template_retry_interval)
        await_template_idle!(template, conn, attempts - 1)

      n ->
        log("template #{template} has #{n} attached session(s) and will not become idle")
        {:error, {:template_busy, n}}
    end
  end

  defp template_attempts(opts) do
    case Keyword.get(opts, :template_attempts, @template_attempts) do
      n when is_integer(n) and n >= 0 -> n
      _ -> @template_attempts
    end
  end

  # ── internals: capture ─────────────────────────────────────────────────────

  defp capture_locked(plan, config, opts, conn) do
    with {:ok, applied} <- applied_versions(config),
         :ok <- fully_migrated?(plan, applied) do
      was_running? = not is_nil(Process.whereis(plan.repo))
      :ok = stop_repo!(plan.repo)

      try do
        if database_exists?(conn, plan.template), do: drop_template!(conn, plan.template)
        create_database!(conn, plan.template, plan.target)
        write_stamp!(plan, config)
        :captured
      after
        if was_running?, do: restart_repo!(plan.repo, config, opts)
      end
    end
  end

  defp fully_migrated?(plan, applied) do
    case migration_versions(plan.path) do
      {:ok, expected} when expected == applied ->
        :ok

      {:ok, expected} ->
        log(
          "refusing to capture #{plan.target} as a template: #{length(applied)} applied " <>
            "version(s), #{length(expected)} migration file(s) on disk"
        )

        {:error, {:not_fully_migrated, applied, expected}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp migration_versions(path) do
    case File.ls(path) do
      {:ok, names} ->
        versions =
          names
          |> Enum.filter(&String.ends_with?(&1, [".exs", ".ex"]))
          |> Enum.map(fn name -> name |> String.split("_", parts: 2) |> hd() end)
          |> Enum.sort()

        if versions == [], do: {:error, {:no_migrations, path}}, else: {:ok, versions}

      {:error, reason} ->
        {:error, {:migrations_unreadable, path, reason}}
    end
  end

  defp applied_versions(config) do
    with {:ok, conn} <- single_conn(config, config[:database]) do
      try do
        case Postgrex.query(conn, "SELECT version FROM schema_migrations", [],
               timeout: @default_timeout
             ) do
          {:ok, %Postgrex.Result{rows: rows}} ->
            {:ok, rows |> List.flatten() |> Enum.map(&to_string/1) |> Enum.sort()}

          # No table at all means nothing has been applied — that is an EMPTY set, not an
          # unreadable one, and `fully_migrated?/2` still refuses to capture it.
          {:error, %Postgrex.Error{postgres: %{code: :undefined_table}}} ->
            {:ok, []}

          {:error, error} ->
            {:error, {:schema_migrations_unreadable, error}}
        end
      after
        close_conn(conn)
      end
    end
  end

  defp restart_repo!(repo, config, opts) do
    timeout = Keyword.get(opts, :ownership_timeout, @default_ownership_timeout)

    case repo.start_link(Keyword.merge(config, ownership_timeout: timeout)) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
      other -> raise "could not restart #{inspect(repo)} after capture: #{inspect(other)}"
    end
  end

  # ── internals: stamp ───────────────────────────────────────────────────────

  defp read_stamp(template, config) do
    case single_conn(config, template) do
      {:ok, conn} ->
        try do
          case Postgrex.query(
                 conn,
                 "SELECT migrations_hash FROM #{@template_stamp_schema}.#{@template_stamp_table} LIMIT 1",
                 [],
                 timeout: @default_timeout
               ) do
            {:ok, %Postgrex.Result{rows: [[hash]]}} when is_binary(hash) -> hash
            _ -> nil
          end
        rescue
          _ -> nil
        catch
          _, _ -> nil
        after
          close_conn(conn)
        end

      {:error, _} ->
        nil
    end
  end

  defp write_stamp!(plan, config) do
    {:ok, conn} = single_conn(config, plan.template)

    try do
      %Postgrex.Result{} =
        Postgrex.query!(
          conn,
          "CREATE SCHEMA IF NOT EXISTS #{@template_stamp_schema}",
          [],
          timeout: @default_timeout
        )

      %Postgrex.Result{} =
        Postgrex.query!(
          conn,
          "CREATE TABLE IF NOT EXISTS #{@template_stamp_schema}.#{@template_stamp_table} " <>
            "(app text, migrations_hash text NOT NULL, built_at timestamptz NOT NULL DEFAULT now())",
          [],
          timeout: @default_timeout
        )

      %Postgrex.Result{} =
        Postgrex.query!(
          conn,
          "DELETE FROM #{@template_stamp_schema}.#{@template_stamp_table}",
          [],
          timeout: @default_timeout
        )

      %Postgrex.Result{} =
        Postgrex.query!(
          conn,
          "INSERT INTO #{@template_stamp_schema}.#{@template_stamp_table} " <>
            "(app, migrations_hash) VALUES ($1, $2)",
          [plan.app && to_string(plan.app), plan.hash],
          timeout: @default_timeout
        )

      :ok
    after
      close_conn(conn)
    end
  end

  # ── internals: maintenance connection + DDL ────────────────────────────────

  defp maintenance_conn(config, opts) do
    names =
      [Keyword.get(opts, :maintenance_database) | @maintenance_databases]
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    Enum.reduce_while(names, {:error, :unreachable}, fn database, _acc ->
      case single_conn(config, database) do
        {:ok, conn} -> {:halt, {:ok, conn}}
        {:error, reason} -> {:cont, {:error, {database, reason}}}
      end
    end)
  end

  defp single_conn(config, database) do
    opts =
      config
      |> Keyword.take(@postgrex_keys)
      |> Keyword.put(:database, database)
      |> Keyword.put(:pool_size, 1)

    case Postgrex.start_link(opts) do
      {:ok, pid} -> {:ok, pid}
      {:error, reason} -> {:error, reason}
    end
  end

  defp close_conn(pid) when is_pid(pid) do
    if Process.alive?(pid), do: GenServer.stop(pid, :normal, @stop_timeout)
    :ok
  catch
    :exit, _ -> :ok
  end

  defp lock!(conn, name) do
    %Postgrex.Result{} =
      Postgrex.query!(conn, "SELECT pg_advisory_lock($1::bigint)", [lock_key(name)],
        timeout: @default_timeout
      )

    :ok
  end

  defp unlock(conn, name) do
    _ =
      Postgrex.query(conn, "SELECT pg_advisory_unlock($1::bigint)", [lock_key(name)],
        timeout: @default_timeout
      )

    :ok
  rescue
    _ -> :ok
  end

  # Stable, non-negative 62-bit key: two boots (or a boot and a capture) that touch the same
  # template are serialised across OS processes AND across concurrent slices.
  defp lock_key(name) do
    <<head::unsigned-big-64, _::binary>> = :crypto.hash(:sha256, name)
    rem(head, 4_611_686_018_427_387_904)
  end

  defp database_exists?(conn, name) do
    case Postgrex.query(conn, "SELECT 1 FROM pg_database WHERE datname = $1", [name],
           timeout: @default_timeout
         ) do
      {:ok, %Postgrex.Result{num_rows: n}} -> n > 0
      _ -> false
    end
  end

  # An unanswerable count is reported as 1 (busy), never 0: a probe that could not observe the
  # template must not certify it as cloneable.
  defp busy_sessions(conn, name) do
    case Postgrex.query(
           conn,
           "SELECT count(*) FROM pg_stat_activity WHERE datname = $1 AND pid <> pg_backend_pid()",
           [name],
           timeout: @default_timeout
         ) do
      {:ok, %Postgrex.Result{rows: [[n]]}} -> n
      _ -> 1
    end
  end

  defp create_database!(conn, name, template) do
    sql =
      "CREATE DATABASE " <>
        ident(name) <> if(template, do: " TEMPLATE " <> ident(template), else: "")

    %Postgrex.Result{} = Postgrex.query!(conn, sql, [], timeout: @default_timeout)
    :ok
  end

  # Only ever called for OUR template (its name is derived from the app, never a user
  # database): a session left behind by a crashed build would otherwise block every future
  # capture forever. The termination is logged with the count it observed.
  defp drop_template!(conn, template) do
    case Postgrex.query(conn, "DROP DATABASE IF EXISTS " <> ident(template), [],
           timeout: @default_timeout
         ) do
      {:ok, _} ->
        :ok

      {:error, error} ->
        log("dropping template #{template} failed (#{inspect(error)}); terminating its sessions")

        _ =
          Postgrex.query(
            conn,
            "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = $1 AND pid <> pg_backend_pid()",
            [template],
            timeout: @default_timeout
          )

        case Postgrex.query(conn, "DROP DATABASE IF EXISTS " <> ident(template), [],
               timeout: @default_timeout
             ) do
          {:ok, _} -> :ok
          {:error, other} -> raise "could not drop template #{template}: #{inspect(other)}"
        end
    end
  end

  defp ident(name) when is_binary(name) do
    if String.contains?(name, ["\\", <<0>>]) do
      raise ArgumentError, "refusing a database name that cannot be quoted: #{inspect(name)}"
    end

    "\"" <> String.replace(name, "\"", "\"\"") <> "\""
  end

  defp await_visible!(adapter, config, opts) do
    attempts = Keyword.get(opts, :attempts, @default_attempts)

    case status(adapter, config) do
      :up ->
        :ok

      :unknown ->
        :ok

      _state when attempts > 1 ->
        Process.sleep(@retry_interval)
        await_visible!(adapter, config, Keyword.put(opts, :attempts, attempts - 1))

      state ->
        raise "cloned #{inspect(config[:database])} but it reports #{inspect(state)}"
    end
  end

  defp log_fallback({:stamp_mismatch, found, expected}, plan) do
    log(
      "template #{plan.template} is stamped #{inspect(found)} but the migrations on disk " <>
        "hash to #{inspect(expected)}; creating #{plan.target} empty (the next successful " <>
        "migrate captures a fresh template)"
    )
  end

  defp log_fallback(:template_missing, plan) do
    log(
      "no template #{plan.template} yet; creating #{plan.target} empty (the next successful migrate captures one)"
    )
  end

  defp log_fallback(reason, plan) do
    log(
      "template boot unavailable (#{inspect(reason)}); falling back to the plain create for #{plan.target}"
    )
  end

  defp manageable?(adapter) do
    # `function_exported?/3` does NOT load the module, and under `mix run --no-start` the
    # adapter is often not loaded yet — ensure it first, or a perfectly capable adapter would
    # be refused.
    Code.ensure_loaded?(adapter) and function_exported?(adapter, :storage_up, 1)
  end

  defp legacy_up!(adapter, config, opts) do
    attempts = Keyword.get(opts, :attempts, @default_attempts)
    _ = drop_best_effort(adapter, config)
    wait_until_up!(adapter, config, attempts, attempts)
  end

  # ── internals ──────────────────────────────────────────────────────────────

  # The boot OPENS CONNECTIONS, so the first step that touches a connection starts the
  # applications that own them. Every emitted `ci_bootstrap.exs` / `test_helper.exs` runs under
  # `mix run --no-start`: no dependency is started, so `Postgrex.start_link/1` (maintenance
  # connections, storage ops) and `repo.start_link/1` (the migration pool) both block on
  # `GenServer.call(DBConnection.Watcher, ...)` and die with "no process ... the application
  # isn't started". Starting the connection stack HERE — rather than in each emitted harness —
  # keeps ONE boot: idempotent, and a no-op in a VM where the app (and therefore its deps) is
  # already up.
  defp ensure_conn_apps_started! do
    for app <- [:db_connection, :postgrex] do
      case Application.ensure_all_started(app) do
        {:ok, _started} ->
          :ok

        {:error, reason} ->
          raise "could not start #{inspect(app)}, which the test-DB boot needs to open " <>
                  "connections: #{inspect(reason)}"
      end
    end

    :ok
  end

  # Never drop a database under a pool that is connected to it: `DROP DATABASE` is refused
  # while a session is attached (so the drop silently becomes best-effort and the old schema
  # survives), and a forced drop leaves the pool reconnecting to a database that may be gone.
  # Stopping the pool first is what makes the drop deterministic.
  #
  # If the pool is a SUPERVISED child, stopping it makes its supervisor start a replacement
  # immediately — and a boot that went on to drop the database would be back to racing a live
  # pool, silently. That case is refused with an actionable message instead.
  defp stop_repo!(repo) do
    case Process.whereis(repo) do
      nil ->
        :ok

      pid ->
        _ =
          try do
            Supervisor.stop(pid, :normal, @stop_timeout)
          catch
            :exit, reason ->
              log("stopping #{inspect(repo)} exited (#{inspect(reason)}); waiting for it to go")
              :ok
          end

        await_down!(repo, pid, 100)
    end
  end

  defp await_down!(repo, pid, attempts) do
    case Process.whereis(repo) do
      nil ->
        # The repo is gone. Give a supervisor time to prove it will NOT put it back before the
        # caller is allowed to rebuild the database it was connected to.
        Process.sleep(@restart_grace)

        case Process.whereis(repo) do
          nil -> :ok
          restarted -> raise_restarted!(repo, restarted)
        end

      ^pid when attempts > 0 ->
        Process.sleep(20)
        await_down!(repo, pid, attempts - 1)

      restarted ->
        raise_restarted!(repo, restarted)
    end
  end

  defp raise_restarted!(repo, pid) do
    raise "#{inspect(repo)} was restarted by its supervisor (#{inspect(pid)}) while its test " <>
            "database was being rebuilt. The harness owns the repo lifecycle during boot: set " <>
            "`start_repo?: false` for the test environment (as every shipped host does) so the " <>
            "boot can stop the pool before dropping the database it is connected to."
  end

  # `Ecto.Migrator` asks the repo for TWO connections at once (its own pool-size guard spells
  # this out), and a SQL Sandbox pool answers the second request with a redirect to the caller's
  # OWN single-connection proxy — which then simply queues, because that proxy is busy holding
  # the first. Observed 2026-11-02: demo's adversarial `mix test` died at `test_helper.exs:18`
  # with `could not checkout the connection owned by #PID<0.94.0> ... dropped from queue after
  # 5978ms` while four sibling gates hammered the same Postgres. Migrating through a pool of
  # its own — plain `DBConnection.ConnectionPool`, Ecto's minimum two connections, never the
  # sandbox — takes the ownership machinery (and the configured 20-connection array) out of the
  # boot path entirely. The caller's configured pool is started afterwards, exactly as before.
  defp migrate_on_its_own_pool!(repo, ownership_timeout) do
    start_opts = [
      pool: DBConnection.ConnectionPool,
      pool_size: @migration_pool_size,
      ownership_timeout: ownership_timeout
    ]

    case repo.start_link(start_opts) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
      other -> raise "could not start #{inspect(repo)} for migration: #{inspect(other)}"
    end

    result =
      try do
        _ = Ecto.Migrator.run(repo, :up, all: true)
        :ok
      rescue
        exception -> {:raised, exception, __STACKTRACE__}
      catch
        kind, reason -> {:caught, kind, reason, __STACKTRACE__}
      end

    # Always tear the migration pool down: the caller must find its CONFIGURED pool (the SQL
    # Sandbox for every host test helper) running when `boot!` returns.
    :ok = stop_repo!(repo)

    case result do
      :ok -> :ok
      {:raised, exception, stacktrace} -> reraise(exception, stacktrace)
      {:caught, kind, reason, stacktrace} -> :erlang.raise(kind, reason, stacktrace)
    end
  end

  defp start_repo!(repo, ownership_timeout) do
    case repo.start_link(ownership_timeout: ownership_timeout) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
      other -> raise "could not start #{inspect(repo)}: #{inspect(other)}"
    end
  end

  # A failed drop is usually "the schema did not converge" — the caller re-migrates whatever
  # database it finds, so that is a note, not a failure. The exception is a drop that did not
  # FINISH: `DROP DATABASE` that outlives Ecto's client timeout keeps running server-side, and it
  # can land AFTER the `storage_up/1` that follows — the caller then migrates a database that no
  # longer exists (observed 2026-10-24 in the root gate's concurrent tier: `drop skipped
  # ("command timed out"); re-migrating the existing database`, then every pool connection
  # `FATAL 3D000 database "pawchart_test" does not exist`). Re-issuing the (idempotent) drop is
  # what makes the state deterministic: Postgres serialises the two DDLs on the same name, so the
  # retry either performs the drop now or answers `:already_down` once the first one lands.
  defp drop_best_effort(adapter, config) do
    case adapter.storage_down(config) do
      :ok ->
        :ok

      {:error, :already_down} ->
        :ok

      {:error, reason} ->
        retry_drop(adapter, config, reason, @drop_attempts)
    end
  end

  defp retry_drop(adapter, config, reason, attempts) when attempts > 0 do
    log(
      "drop did not complete (#{inspect(reason)}); retrying to settle the state " <>
        "(#{attempts} attempt(s) left)"
    )

    Process.sleep(@retry_interval)

    case adapter.storage_down(config) do
      :ok ->
        :ok

      {:error, :already_down} ->
        :ok

      {:error, other} ->
        retry_drop(adapter, config, other, attempts - 1)
    end
  end

  defp retry_drop(_adapter, _config, reason, 0) do
    log("drop still not completing (#{inspect(reason)}); re-migrating whatever database is there")
    :ok
  end

  defp wait_until_up!(adapter, config, attempts, total) do
    up =
      case adapter.storage_up(config) do
        :ok -> :ok
        {:error, :already_up} -> :ok
        {:error, reason} -> {:error, reason}
      end

    # `storage_status/1` answers with BARE :up | :down in current ecto_sql; normalize both
    # contract shapes so a version bump cannot silently break the guard.
    case {status(adapter, config), up} do
      {:up, _} ->
        :ok

      {:unknown, :ok} ->
        :ok

      {state, _} when attempts > 1 ->
        log(
          "database is #{inspect(state)} (storage_up: #{inspect(up)}); " <>
            "retrying (#{attempts - 1} attempt(s) left)"
        )

        Process.sleep(@retry_interval)
        wait_until_up!(adapter, config, attempts - 1, total)

      {state, _} ->
        raise "could not bring up #{inspect(config[:database])}: database reports " <>
                "#{inspect(state)} and storage_up answered #{inspect(up)} " <>
                "after #{total} attempt(s)"
    end
  end

  defp status(adapter, config) do
    if Code.ensure_loaded?(adapter) and function_exported?(adapter, :storage_status, 1) do
      case adapter.storage_status(config) do
        state when state in [:up, {:ok, :up}] -> :up
        state when state in [:down, {:ok, :down}] -> :down
        other -> {:error, other}
      end
    else
      :unknown
    end
  rescue
    e -> {:error, e}
  end

  defp log(message), do: IO.puts("Samen.TestDb: " <> message)
end
