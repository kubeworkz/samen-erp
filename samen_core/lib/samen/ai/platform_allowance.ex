defmodule Samen.AI.PlatformAllowance do
  @moduledoc """
  The per-tenant meter on the SHARED platform AI token (ADR-043 §5.2 companion).

  ## Why this exists

  `Samen.AI.Provider.HuggingFace` falls back to a host-configured platform token
  (`platform_api_key`) so a tenant is not blocked at signup. That token is one
  account with one bucket of credits and one rate limit — so without a meter ONE
  pre-BYOK tenant can drain it, or exhaust the shared limit, for everybody. This
  module bounds what a single org may spend through it.

  ## Semantics

    * `acquire/2` consumes one unit from `bucket` when the org is under its
      allowance, else returns `{:error, :platform_allowance_exhausted}`. The
      refusal happens BEFORE any provider request, and is a DISTINCT error term —
      the caller/UI must show it, never convert it into `:not_configured` or a
      silent downgrade.
    * The allowance is a FIXED window (`:window_seconds`, default one day) per
      bucket: `div(now, window) * window` is the window start (UTC wall clock, so
      every node computes the same window), so the count resets when the window
      rolls over without any sweeper.
    * A caller may TIGHTEN the budget for one call (`:platform_allowance_limit`
      in the provider config) but never widen it: the effective limit is
      `min(override, configured)`.
    * Buckets are the caller's `org_id`; a call with no org lands in the single
      `"unattributed"` bucket, which is bounded exactly the same way (a host that
      calls without an org fails closed on a global budget instead of unbounded).

  ## Durable by construction

  The count is STORED, not remembered: one row per bucket in
  `aia_platform_allowance` (`aia_bucket`, `aia_window_start`, `aia_used`).
  `acquire/2` is a single `INSERT ... ON CONFLICT (aia_bucket) DO UPDATE` that
  increments only while the row is under `limit` (resetting when the stored
  window is stale) and returns nothing when it is not — so

    * a node restart does NOT hand any tenant a fresh allowance, and
    * two nodes cannot each spend the full budget: the increment is atomic in
      Postgres and both nodes contend for the SAME row.

  This mirrors `Samen.Identity.LoginFailure`'s durable counter (raw SQL for the
  same reason: one race-free round trip), and is the honest fix for the
  per-node/ETS limitation this meter originally shipped with. It is still a
  guardrail against one tenant monopolising a shared account, not an exact
  billing ledger — it counts CALLS, not tokens.

  ## Fail-closed

  If the counter row cannot be read/written (repo down, table not migrated),
  `acquire/2` refuses with `{:error, :platform_allowance_unavailable}` rather
  than spending the shared token unmetered. `usage/1` reports the same failure in
  its `:error` key (`nil` when the read succeeded), so an unreadable counter is
  never mistaken for a tenant that has spent nothing.

  ## Config

      config :samen_core, Samen.AI.PlatformAllowance,
        limit: 100,
        window_seconds: 86_400
        # repo: MyApp.Repo  # optional; defaults to the AI persistence seam below

  The repo defaults to `:samen_ai_allowance_repo`, then the BYOK resources' repo
  (`:samen_ai_prompt_log_repo`), so a host that already carries the AI tables
  needs no extra config.
  """

  @table "aia_platform_allowance"
  @default_limit 100
  @default_window_seconds 86_400
  @unattributed "unattributed"

  @type bucket :: String.t()

  @doc """
  Consume one unit of the shared token's allowance for `org_id`.

  `limit_override` can only LOWER the configured limit (a caller tightening its own
  budget); it can never raise it. Returns `:ok`,
  `{:error, :platform_allowance_exhausted}` when the window's budget is spent, or
  `{:error, :platform_allowance_unavailable}` when the meter cannot reach its store.
  """
  @spec acquire(term(), non_neg_integer() | nil) ::
          :ok | {:error, :platform_allowance_exhausted | :platform_allowance_unavailable}
  def acquire(org_id, limit_override \\ nil) do
    {window_start, _remaining} = window()

    params = [
      bucket(org_id),
      window_start,
      effective_limit(limit_override)
    ]

    # One atomic statement: insert the first spend, else increment when the stored
    # window is the current one AND the increment stays within the budget, else
    # roll the window over to 1. `WHERE` false ⇒ no row touched ⇒ no rows returned
    # ⇒ the bucket is exactly at its limit, and nothing was spent.
    sql = """
    INSERT INTO #{@table} (aia_bucket, aia_window_start, aia_used, aia_updated_at)
    SELECT $1, $2::bigint, 1, (now() AT TIME ZONE 'utc')
    -- A zero (or tightened-to-zero) budget must refuse the FIRST unit too, not
    -- just the ones after it: without this guard the insert creates a row of 1.
    WHERE $3::bigint > 0
    ON CONFLICT (aia_bucket) DO UPDATE SET
      aia_used = CASE WHEN #{@table}.aia_window_start = $2::bigint
                      THEN #{@table}.aia_used + 1
                      ELSE 1
                    END,
      aia_window_start = $2::bigint,
      aia_updated_at = (now() AT TIME ZONE 'utc')
    WHERE CASE WHEN #{@table}.aia_window_start = $2::bigint
               THEN #{@table}.aia_used + 1
               ELSE 1
             END <= $3::bigint
    RETURNING aia_used
    """

    case Ecto.Adapters.SQL.query(repo(), sql, params) do
      {:ok, %{rows: [_ | _]}} -> :ok
      {:ok, %{rows: []}} -> {:error, :platform_allowance_exhausted}
      _ -> {:error, :platform_allowance_unavailable}
    end
  rescue
    _ -> {:error, :platform_allowance_unavailable}
  catch
    _, _ -> {:error, :platform_allowance_unavailable}
  end

  @doc """
  Current usage for `org_id`: `%{used: n, limit: n, remaining_seconds: n, error: nil}`.

  Read from the STORED counter, so it reports what actually bounds the bucket —
  including a count accumulated before this node started.

  `:error` distinguishes a FAILED read from a genuinely empty bucket: an empty
  bucket (no row, or a row from a previous window) is `%{used: 0, error: nil}`,
  while a counter that could not be read is
  `%{used: 0, error: :platform_allowance_unavailable}`. Callers that only match
  `used`/`limit`/`remaining_seconds` are unaffected; callers showing the number
  to a human should check `:error` first rather than rendering "0 of 100 used".
  """
  @spec usage(term()) :: %{
          used: non_neg_integer(),
          limit: non_neg_integer(),
          remaining_seconds: integer(),
          error: nil | :platform_allowance_unavailable
        }
  def usage(org_id) do
    {window_start, remaining} = window()

    sql = """
    SELECT aia_window_start, aia_used
    FROM #{@table}
    WHERE aia_bucket = $1
    """

    case Ecto.Adapters.SQL.query(repo(), sql, [bucket(org_id)]) do
      {:ok, %{rows: [[stored_window, used]]}} ->
        %{
          used: if(stored_window == window_start, do: used, else: 0),
          limit: limit(),
          remaining_seconds: remaining,
          error: nil
        }

      # No row at all: a real, readable "nothing spent yet" — NOT an error.
      {:ok, %{rows: []}} ->
        %{used: 0, limit: limit(), remaining_seconds: remaining, error: nil}

      _ ->
        usage_unavailable(remaining)
    end
  rescue
    _ -> usage_unavailable(window() |> elem(1))
  catch
    _, _ -> usage_unavailable(window() |> elem(1))
  end

  @doc "The configured per-window allowance for one org."
  @spec limit() :: non_neg_integer()
  def limit, do: configured(:limit, @default_limit)

  @doc "The configured window length in seconds."
  @spec window_seconds() :: pos_integer()
  def window_seconds, do: configured(:window_seconds, @default_window_seconds)

  @doc """
  Clear every bucket (tests / an operator granting a fresh shared budget).

  This is the ONLY way to give a tenant a new allowance early — a restart must not.
  """
  @spec reset() :: :ok
  def reset do
    case Ecto.Adapters.SQL.query(repo(), "DELETE FROM #{@table}", []) do
      {:ok, _} -> :ok
      _ -> :ok
    end
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  # --- internals ------------------------------------------------------------------------

  # The read failed: report the SAME shape, but with an explicit error so `used: 0`
  # cannot be read as "this tenant has spent nothing". The window math is local, so
  # `remaining_seconds` is still accurate; only the count is unknown.
  defp usage_unavailable(remaining) do
    %{
      used: 0,
      limit: limit(),
      remaining_seconds: remaining,
      error: :platform_allowance_unavailable
    }
  end

  defp repo do
    configured(:repo, nil) || Application.get_env(:samen_core, :samen_ai_allowance_repo) ||
      Application.get_env(:samen_core, :samen_ai_prompt_log_repo, SamenCore.TestRepo)
  end

  defp bucket(org_id) when is_binary(org_id) and org_id != "", do: org_id
  defp bucket(nil), do: @unattributed
  defp bucket(""), do: @unattributed
  defp bucket(other), do: to_string(other)

  # A caller may only tighten. `min/2` on nil-override resolves to the configured limit.
  defp effective_limit(nil), do: limit()
  defp effective_limit(override) when is_integer(override) and override >= 0, do: min(override, limit())
  defp effective_limit(_override), do: limit()

  # UTC wall clock (not monotonic time): every node computes the SAME window, so a
  # restart or a second node neither resets nor doubles the bound.
  defp window do
    window = max(window_seconds(), 1)
    now = System.system_time(:second)
    start = div(now, window) * window
    {start, start + window - now}
  end

  defp configured(key, default) do
    case Application.get_env(:samen_core, __MODULE__, []) do
      list when is_list(list) -> Keyword.get(list, key, default)
      %{} = map -> Map.get(map, key, default)
      _ -> default
    end
  end
end
