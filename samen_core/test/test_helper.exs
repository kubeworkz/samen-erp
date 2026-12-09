# Create (idempotently) and migrate the samen_core test DB, then start the repo
# under the SQL sandbox. Mirrors the S0.2/S0.3 spike harness convention.

alias SamenCore.TestRepo

# Fresh, per-run FileBacked KMS key store (T1.4 vault red paths). Without this,
# every `mix test` run shares `$TMPDIR/samen_core_keystore`, so stale subject
# tombstones/DEKs from a PRIOR run collide with a fresh run's reused
# `System.unique_integer/1` subject ids — a seed-dependent flake where
# `store_field` returns `{:error, :shredded}` because a stale tombstone exists.
# Isolating the key store per run makes the vault suite deterministic. (Test
# infra only — the FileBacked adapter and vault runtime are unchanged.)
kms_key_dir =
  Path.join(System.tmp_dir!(), "samen_core_keystore_test_#{System.system_time(:nanosecond)}")

File.rm_rf!(kms_key_dir)
Application.put_env(:samen_core, :kms_key_dir, kms_key_dir)
System.at_exit(fn _ -> File.rm_rf!(kms_key_dir) end)

# Drop + create + migrate so the schema always matches the generated migrations.
# `Samen.TestDb.ensure_up!/1` is the ONE tolerant create: `storage_down` can fail with
# {:error, "database is being accessed..."} if a prior BEAM was hard-killed and left idle pool
# connections (the 21-session `object_in_use` failure seen in ci.sh), and the `storage_up` that
# follows then answers {:error, :already_up}. The helper treats the drop as best-effort, retries
# the create until the DB verifiably reports :up, and raises on anything genuinely wrong.
#
# The CREATE must precede `start_link` here because the pgvector pre-check below queries the
# live repo before migrating (that is exactly why `ensure_up!/2` is separate from `boot!/2`).
:ok = Samen.TestDb.ensure_up!(TestRepo)

{:ok, _} = TestRepo.start_link()

# T140: friendlier pgvector pre-check. The AI-embeddings migration (ADR-043 §7.1/M3) runs
# `CREATE EXTENSION vector`, which otherwise fails with an opaque "could not open extension
# control file .../vector.control" error on a server without pgvector. Fail early with a
# clear, actionable message instead. `pg_available_extensions` lists what CAN be installed
# (i.e. the control file is present) — the exact prerequisite the migration needs.
#
# The pre-check must report the OBSERVED fact, never a guess: a zero-row answer means the
# extension is genuinely absent, while a query ERROR means availability is UNKNOWN (the query
# never answered). Those two used to share one message, so a Postgres timeout under load
# (parallel sabotage slices saturating the server) printed "pgvector not installed" and sent a
# diagnosis after a non-existent environment gap. Both paths still HALT (fail-closed: the
# migration hard-requires the extension, so the suite never proceeds on an unknown).
extension_query = "SELECT 1 FROM pg_available_extensions WHERE name = 'vector'"

case TestRepo.query(extension_query) do
  {:ok, %{num_rows: n}} when n >= 1 ->
    :ok

  {:ok, _no_rows} ->
    IO.puts(:stderr, [
      "\n",
      "pgvector (CREATE EXTENSION vector) not installed — see ADR-043 §7.1.\n",
      "The samen_core AI-embeddings migration hard-requires the Postgres `vector` extension.\n",
      "Install it (e.g. `brew install pgvector`, or build 0.8.0 from source against your pg\n",
      "major) on the server backing SamenCore.TestRepo, then re-run.\n",
      "\n",
      "(Observed: `pg_available_extensions` answered with NO row for 'vector'.)\n"
    ])

    System.halt(1)

  {:error, reason} ->
    IO.puts(:stderr, [
      "\n",
      "pgvector pre-check FAILED — availability is UNKNOWN, and this is NOT a verdict on\n",
      "whether pgvector is installed. The pre-check query errored instead of answering:\n",
      "  ",
      extension_query,
      "\n",
      "The suite halts fail-closed either way (the AI-embeddings migration hard-requires the\n",
      "`vector` extension, ADR-043 §7.1/M3), but do NOT read this as a missing extension.\n",
      "A connection/pool timeout under load (e.g. parallel suites or sabotage slices\n",
      "saturating the server) arrives here. Check the server's health, then re-run.\n",
      "\n",
      "Real error: ",
      inspect(reason, pretty: true, limit: :infinity),
      "\n"
    ])

    System.halt(1)
end

Ecto.Migrator.run(TestRepo, :up, all: true)

# The `aud_event` migration creates only the FIXED launch-month (July 2026) partition; the daily
# `Samen.AuditEvent.PartitionManager` Oban job that rolls partitions forward in production never
# runs under the test harness. Ensure the CURRENT + upcoming months' partitions so audit-writing
# tests never hit "no partition of relation aud_event" once the wall clock rolls past the launch
# month (forward-safe; the ensure is idempotent).
#
# The anchor is `Samen.Clock.today/0`, NOT `Date.utc_today/0`: audit rows are stamped from the
# seam, so a shifted-today run (`scripts/clock_seam_test.sh`) writes rows at the shifted date and
# needs THAT month's partitions. Anchoring on the wall clock left the shifted month unpartitioned
# and turned every shifted audit write into a 23514 (found at 2031-03-15 with approvals stamping
# from the seam).
#
# `ensure_rolling_partitions/2` covers the PREVIOUS month too: audit rows are written with
# BACKDATED timestamps (e.g. an "occurred_at = now - 25h" fixture) that reach across a month
# boundary in the first days of each month — without the previous month's partition those writes
# fail with 23514. The ensure is idempotent and never drops anything. (Real regression observed
# 2026-10-01 00:26 UTC.)
Samen.AuditEvent.PartitionManager.ensure_rolling_partitions(TestRepo,
  today: Samen.Clock.today(),
  months_back: 1,
  months_ahead: 2
)

# Capture the just-migrated schema as this app's pre-migrated template (see `Samen.TestDb`):
# every later boot clones it (~1.4s) instead of replaying 122 migrations (~34s). This runs
# AFTER the migrate and BEFORE any test, so the template only ever carries migration output;
# it refuses outright unless `schema_migrations` equals the migration files on disk, and it
# reports rather than raises — a capture failure is a slow boot, never a broken one.
case Samen.TestDb.capture_template!(TestRepo) do
  :captured -> IO.puts("Samen.TestDb: captured the migrated schema as this app's test template")
  :current -> :ok
  :skipped -> :ok
  {:error, reason} -> IO.puts("Samen.TestDb: template capture skipped (#{inspect(reason)})")
end

# Start Oban (T1.6 same-tx reveal-grant auto-revoke) after the repo is up and
# migrated. In :manual testing mode (config/test.exs) queues do not auto-execute:
# `Oban.insert` writes the job row (so same-tx enqueue + rollback are observable)
# and tests drain the :reveal queue explicitly.
{:ok, _} = Oban.start_link(Application.fetch_env!(:samen_core, Oban))

Ecto.Adapters.SQL.Sandbox.mode(TestRepo, :manual)

# L4 (T90) multi-node Oban proof is OPT-IN: it boots real BEAM peer nodes against
# a dedicated non-sandbox DB (needs epmd + distribution), so it is excluded from
# the default fast suite. `SAMEN_MULTINODE=1 mix test` (the ci tier) includes it.
multinode_exclude =
  if System.get_env("SAMEN_MULTINODE") == "1", do: [], else: [:multinode]

ExUnit.start(exclude: multinode_exclude)
