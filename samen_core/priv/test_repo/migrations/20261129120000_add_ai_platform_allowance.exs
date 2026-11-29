defmodule SamenCore.TestRepo.Migrations.AddAiPlatformAllowance do
  @moduledoc """
  The durable per-tenant meter on the SHARED platform AI token
  (`Samen.AI.PlatformAllowance`) — one row per bucket (`org_id`, or the single
  `"unattributed"` bucket for org-less callers).

  It replaces the ETS counter the meter shipped with: an in-memory count let a
  node restart hand every tenant a fresh allowance and let two nodes each spend
  the whole budget. `(aia_bucket)` is the primary key so `acquire/2`'s
  `INSERT ... ON CONFLICT` increment is atomic across processes and nodes; the
  stored window start makes the fixed window resettable without a sweeper.
  """

  use Ecto.Migration

  def up do
    create table(:aia_platform_allowance, primary_key: false) do
      add(:aia_bucket, :text, null: false, primary_key: true)
      add(:aia_window_start, :bigint, null: false)
      add(:aia_used, :bigint, null: false, default: 0)
      add(:aia_updated_at, :utc_datetime_usec, null: false)
    end
  end

  def down do
    drop(table(:aia_platform_allowance))
  end
end
