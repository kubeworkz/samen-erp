defmodule Samen.AI.PlatformAllowanceTest do
  @moduledoc """
  The per-tenant meter on the SHARED platform AI token: each org (and the
  org-less bucket) gets exactly its window's allowance, one org's spending never
  touches another's, a caller may tighten but never widen the budget, and the
  refusal is a distinct error term rather than a silent downgrade.

  The bound is DURABLE: the count lives in `aia_platform_allowance`, so a second
  process (a second node, a restarted one) sees the same spend instead of a fresh
  allowance.
  """

  use ExUnit.Case, async: false

  alias Samen.AI.PlatformAllowance
  alias SamenCore.TestRepo

  setup do
    previous = Application.get_env(:samen_core, PlatformAllowance)

    Application.put_env(:samen_core, PlatformAllowance, limit: 2, window_seconds: 86_400)

    :ok = Ecto.Adapters.SQL.Sandbox.checkout(TestRepo)
    Ecto.Adapters.SQL.Sandbox.mode(TestRepo, {:shared, self()})

    PlatformAllowance.reset()

    on_exit(fn ->
      if previous do
        Application.put_env(:samen_core, PlatformAllowance, previous)
      else
        Application.delete_env(:samen_core, PlatformAllowance)
      end
    end)

    :ok
  end

  test "a bucket spends exactly its allowance, then is refused visibly" do
    org = Ash.UUID.generate()

    assert :ok = PlatformAllowance.acquire(org)
    assert :ok = PlatformAllowance.acquire(org)
    assert {:error, :platform_allowance_exhausted} = PlatformAllowance.acquire(org)

    assert %{used: 2, limit: 2, remaining_seconds: remaining} = PlatformAllowance.usage(org)
    assert remaining > 0
  end

  test "one org's spending never touches another org's allowance" do
    spent = Ash.UUID.generate()
    fresh = Ash.UUID.generate()

    assert :ok = PlatformAllowance.acquire(spent)
    assert :ok = PlatformAllowance.acquire(spent)
    assert {:error, :platform_allowance_exhausted} = PlatformAllowance.acquire(spent)

    assert :ok = PlatformAllowance.acquire(fresh)
    assert %{used: 1} = PlatformAllowance.usage(fresh)
  end

  test "a call with no org lands in the same bounded bucket, never unbounded" do
    assert :ok = PlatformAllowance.acquire(nil)
    assert :ok = PlatformAllowance.acquire(nil)
    assert {:error, :platform_allowance_exhausted} = PlatformAllowance.acquire(nil)
  end

  test "a caller can tighten the budget but can never widen it" do
    tightened = Ash.UUID.generate()

    assert :ok = PlatformAllowance.acquire(tightened, 1)
    assert {:error, :platform_allowance_exhausted} = PlatformAllowance.acquire(tightened, 1)

    widened = Ash.UUID.generate()

    # An override above the configured limit is clamped to it: 2, not 999.
    assert :ok = PlatformAllowance.acquire(widened, 999)
    assert :ok = PlatformAllowance.acquire(widened, 999)
    assert {:error, :platform_allowance_exhausted} = PlatformAllowance.acquire(widened, 999)
  end

  test "the spend is STORED, so a restart or a second node cannot reset the bound" do
    org = Ash.UUID.generate()

    assert :ok = PlatformAllowance.acquire(org)
    assert :ok = PlatformAllowance.acquire(org)

    # Nothing is held in a process: there is no meter process to restart and no
    # table whose loss hands out a fresh allowance.
    assert Process.whereis(PlatformAllowance) == nil

    # The count is a row in Postgres, not a counter in this node's memory.
    assert %{rows: [[used]]} =
             Ecto.Adapters.SQL.query!(
               TestRepo,
               "SELECT aia_used FROM aia_platform_allowance WHERE aia_bucket = $1",
               [org]
             )

    assert used == 2

    # A separate process (the other node / the restarted one) sees the same spend
    # and is refused exactly like this one.
    task = Task.async(fn -> PlatformAllowance.acquire(org) end)

    assert {:error, :platform_allowance_exhausted} = Task.await(task)
    assert %{used: 2} = Task.async(fn -> PlatformAllowance.usage(org) end) |> Task.await()
  end

  test "a stored count from an older window does not eat the current one" do
    org = Ash.UUID.generate()

    window = PlatformAllowance.window_seconds()
    current_start = div(System.system_time(:second), window) * window

    # Pre-seed a FULLY SPENT row from the previous window.
    Ecto.Adapters.SQL.query!(
      TestRepo,
      """
      INSERT INTO aia_platform_allowance (aia_bucket, aia_window_start, aia_used, aia_updated_at)
      VALUES ($1, $2, 2, (now() AT TIME ZONE 'utc'))
      """,
      [org, current_start - window]
    )

    assert :ok = PlatformAllowance.acquire(org)
    assert %{used: 1} = PlatformAllowance.usage(org)
    assert :ok = PlatformAllowance.acquire(org)
    assert {:error, :platform_allowance_exhausted} = PlatformAllowance.acquire(org)
  end

  test "an empty bucket and a failed read are distinguishable, with the same shape" do
    org = Ash.UUID.generate()

    # Nothing spent yet — a readable zero, not an error.
    assert %{used: 0, limit: 2, remaining_seconds: remaining, error: nil} =
             PlatformAllowance.usage(org)

    assert remaining > 0

    Application.put_env(:samen_core, PlatformAllowance,
      limit: 2,
      window_seconds: 86_400,
      repo: Samen.AI.PlatformAllowanceTest.NoSuchRepo
    )

    # The read FAILED: same keys, same `used: 0`, but the error key says so.
    assert %{used: 0, limit: 2, remaining_seconds: _, error: :platform_allowance_unavailable} =
             PlatformAllowance.usage(org)
  end

  test "an unreachable store fails CLOSED instead of spending the shared token unmetered" do
    org = Ash.UUID.generate()

    Application.put_env(:samen_core, PlatformAllowance,
      limit: 2,
      window_seconds: 86_400,
      repo: Samen.AI.PlatformAllowanceTest.NoSuchRepo
    )

    assert {:error, :platform_allowance_unavailable} = PlatformAllowance.acquire(org)
  end
end
