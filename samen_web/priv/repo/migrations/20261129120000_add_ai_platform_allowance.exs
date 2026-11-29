defmodule Samen.WebTest.Repo.Migrations.AddAiPlatformAllowance do
  @moduledoc """
  The durable per-tenant meter on the SHARED platform AI token — mirrors
  `samen_core/priv/test_repo/migrations/20261129120000_add_ai_platform_allowance.exs`
  so the web host's scratch DB carries the table `Samen.AI.PlatformAllowance`
  counts against.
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
