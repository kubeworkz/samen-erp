defmodule Mix.Tasks.Samenerp.SeedDebris do
  @shortdoc "Report seed debris counts on a database (read-only)"
  @moduledoc """
  Report the debris the old operator-org seeder left behind. Counts only.

      mix samenerp.seed_debris

  It reports:

    * operator-plan orgs that are not on the well-known operator org id,
    * users whose `org_id` points at one of those orgs,
    * memberships whose `org_id` points at one of those orgs,
    * credentials that no user references.

  ## What starts, and what does not

  The task starts the config and the repo, and nothing else. It deliberately
  does NOT run `app.start`: that starts `Samenerp.Application`, whose repo
  children are Oban (cron and the pruner) and the audit-partition
  roll-forward — jobs that write. Here the database libraries and
  `Samenerp.Repo` start, so those jobs have no process and cannot run.

  ## What the read-only transaction guarantees

  The task changes nothing. Its single statement is a `SELECT`, and the task
  opens its own transaction with `SET TRANSACTION READ ONLY`, so the database
  refuses any write added to that block.

  That switch works only on a connection that has run no statement yet in its
  transaction. A caller that already owns a transaction — the Ecto sandbox in
  the test suite — cannot be switched to read-only by a later statement, so
  there the same single `SELECT` runs on the caller's connection and the
  caller's transaction (which the sandbox rolls back) decides what may happen.

  No ids, emails or other values are printed — only counts.

  ## Checking production

  This task needs Mix, and a release image has none (`Mix available: false` in
  the container), so the task cannot run on the host. The release does ship its
  module, but the only way to reach it there is to boot the application — the
  write paths this task exists to avoid.

  For production, run the same four counts as one read-only query. Write this
  to `/tmp/seed_debris_readonly.sql`:

      BEGIN READ ONLY;

      SELECT
        (SELECT count(*) FROM eoo_org
          WHERE eoo_plan = 'operator'
            AND eoo_id <> '0f000000-0000-4000-8000-0000000000aa'::uuid) AS debris_orgs,
        (SELECT count(*) FROM eou_user u
           JOIN eoo_org o ON o.eoo_id = u.eou_org_id
          WHERE o.eoo_plan = 'operator'
            AND o.eoo_id <> '0f000000-0000-4000-8000-0000000000aa'::uuid)
          AS users_in_debris_orgs,
        (SELECT count(*) FROM eom_membership m
           JOIN eoo_org o ON o.eoo_id = m.eom_org_id
          WHERE o.eoo_plan = 'operator'
            AND o.eoo_id <> '0f000000-0000-4000-8000-0000000000aa'::uuid)
          AS memberships_in_debris_orgs,
        (SELECT count(*) FROM eoc_credential c
          WHERE NOT EXISTS (
                  SELECT 1 FROM eou_user u WHERE u.eou_credential_id = c.eoc_id
                )) AS credentials_without_user;

      COMMIT;

  Then copy it to the host and run it in the database container:

      scp /tmp/seed_debris_readonly.sql ubuntu@65.109.232.89:/tmp/
      ssh ubuntu@65.109.232.89 \
        'docker cp /tmp/seed_debris_readonly.sql samenerp-db-1:/tmp/ && \
         docker exec samenerp-db-1 psql -U postgres -d samenerp \
           -v ON_ERROR_STOP=1 -f /tmp/seed_debris_readonly.sql'

  The server prints `BEGIN`, the row of four counts, then `COMMIT`; every count
  should be 0. Delete the file from the host and the container afterwards. A
  number that is not 0 needs a look before anything is deleted.
  """

  use Mix.Task

  @impl Mix.Task
  def run(args) do
    if args != [] do
      Mix.raise("mix samenerp.seed_debris takes no arguments, got: #{inspect(args)}")
    end

    start_repo!()

    report = count_debris!(Samenerp.Repo, Samenerp.Seeds.operator_org_id())

    Mix.shell().info(format_report(report))
  end

  # Load the config, start the database libraries, then start the repo module —
  # and stop there. `Mix.Task.run("app.start")` would start Samenerp.Application,
  # which starts Oban (cron + pruner) and the audit-partition roll-forward: the
  # scheduled write paths. They are not started here, so this task cannot reach
  # them.
  defp start_repo! do
    Mix.Task.run("app.config")

    for app <- [:ecto_sql, :postgrex] do
      {:ok, _} = Application.ensure_all_started(app)
    end

    case Samenerp.Repo.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
      {:error, reason} -> Mix.raise("could not start Samenerp.Repo: #{inspect(reason)}")
    end
  end

  @doc """
  Render a counts map as the report text. Pure, so the report format is testable
  without starting an application.
  """
  @spec format_report(map()) :: String.t()
  def format_report(report) do
    """

    Seed debris report (read-only, nothing changed)

      operator-plan orgs not on the well-known id : #{report.debris_orgs}
      users in those orgs                         : #{report.users_in_debris_orgs}
      memberships in those orgs                   : #{report.memberships_in_debris_orgs}
      credentials with no user                    : #{report.credentials_without_user}
    """
  end

  @doc """
  Count the debris rows with ONE query. Exposed for the task and for tests; it
  never writes.
  """
  @spec count_debris!(module(), String.t()) :: map()
  def count_debris!(repo, operator_org_id) do
    sql = """
    SELECT
      (SELECT count(*)
         FROM eoo_org
        WHERE eoo_plan = 'operator'
          AND eoo_id <> $1::text::uuid) AS debris_orgs,
      (SELECT count(*)
         FROM eou_user u
         JOIN eoo_org o ON o.eoo_id = u.eou_org_id
        WHERE o.eoo_plan = 'operator'
          AND o.eoo_id <> $1::text::uuid) AS users_in_debris_orgs,
      (SELECT count(*)
         FROM eom_membership m
         JOIN eoo_org o ON o.eoo_id = m.eom_org_id
        WHERE o.eoo_plan = 'operator'
          AND o.eoo_id <> $1::text::uuid) AS memberships_in_debris_orgs,
      (SELECT count(*)
         FROM eoc_credential c
        WHERE NOT EXISTS (
                SELECT 1 FROM eou_user u WHERE u.eou_credential_id = c.eoc_id
              )) AS credentials_without_user
    """

    run = fn -> Ecto.Adapters.SQL.query!(repo, sql, [operator_org_id]) end

    # READ ONLY makes the guarantee structural for a connection the task opens
    # itself: a write added to this function fails on the server instead of
    # changing a row. The switch works only before the transaction's first
    # statement, so when a caller already owns a transaction (`Repo.transaction`
    # around this call, or the Ecto sandbox in tests) it cannot be applied — the
    # same single SELECT then runs on the caller's connection, and that caller's
    # transaction decides what may happen.
    result =
      if repo.in_transaction?() do
        run.()
      else
        {:ok, result} =
          repo.transaction(fn ->
            Ecto.Adapters.SQL.query!(repo, "SET TRANSACTION READ ONLY")
            run.()
          end)

        result
      end

    %{rows: [[orgs, users, memberships, credentials]]} = result

    %{
      debris_orgs: orgs,
      users_in_debris_orgs: users,
      memberships_in_debris_orgs: memberships,
      credentials_without_user: credentials
    }
  end
end
