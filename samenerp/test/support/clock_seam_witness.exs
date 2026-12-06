defmodule Samenerp.ClockSeamWitnessTest do
  @moduledoc """
  CHECKED-IN fixture for `scripts/clock_seam_test.sh` — the shifted-today WITNESS.

  It proves the seam reaches the STAMPING site rather than only the fixtures: every
  row's `inserted_at` comes from `Samen.Transformers.CoreAttributes.now/0`, which reads
  `Samen.Clock`, so a suite running at a shifted today must produce receipts carrying
  that shifted date. Without this case the gate could not tell a real shift from an
  environment variable that was silently ignored (the reserve suites would pass either
  way, because their anchors are derived from the same seam).

  DELIBERATELY NOT `*_test.exs`: the app suite never picks it up, so it cannot pass
  vacuously at the wall clock. The gate runs it explicitly, at a shifted today, where
  it must PASS.

  It reads the shift from the seam instead of hard-coding it (the gate may choose any
  date) and REFUTES that the shift equals the wall clock — run it unshifted and it
  fails loudly instead of proving nothing.
  """
  use Samenerp.DataCase, async: false

  require Ash.Query

  alias Samenerp.Erp
  alias Samenerp.Kubeworkz.Books
  alias Samenerp.Operator, as: Op

  test "a receipt created under the shift carries the shifted date" do
    shifted =
      case Samen.Clock.override() do
        %Date{} = date ->
          date

        nil ->
          flunk(
            "no clock shift configured — run this through scripts/clock_seam_test.sh " <>
              "(it sets SAMEN_TEST_TODAY); unshifted this witness proves nothing"
          )
      end

    refute shifted == Date.utc_today(),
           "the shift equals the wall clock (#{Date.utc_today()}), so this witness proves nothing"

    org =
      Op.Org
      |> Ash.Changeset.for_create(:create, %{name: "Clock seam witness"}, authorize?: false)
      |> Ash.create!(authorize?: false)

    # The chart (1400, ...) comes from the seed; the item needs an inventory account.
    _summary = Books.seed!(org.id)

    admin = admin_scope(org)
    warehouse = warehouse!(admin, org.id)
    account = account!(org.id, "1400")
    item = item!(admin, org.id, "WITNESS-1", "Witness Widget", account)

    _receipt = stock!(org.id, item, warehouse, 10, 100)

    dates =
      Erp.StockLedger
      |> Ash.Query.filter(org_id == ^org.id)
      # `inserted_at` is the FIFO layer date the obsolescence cut is compared against.
      |> Ash.Query.load([:inserted_at])
      |> Ash.read!(authorize?: false)
      |> Enum.map(&DateTime.to_date(&1.inserted_at))

    assert dates == [shifted],
           "the receipt is stamped #{inspect(dates)}, not the shifted today #{shifted} — " <>
             "the seam is not reaching Samen.Transformers.CoreAttributes.now/0"
  end

  # ── fixture ────────────────────────────────────────────────────────────────

  defp admin_scope(org) do
    %Samen.Scope{
      actor: %{id: "a:#{org.id}", org_id: org.id, role: :admin, kind: :tenant, plane: :tenant}
    }
  end

  defp account!(org, code) do
    Erp.Account
    |> Ash.Query.filter(org_id == ^org and code == ^code)
    |> Ash.read_one!(authorize?: false)
  end

  defp item!(admin, org, sku, name, inventory_account) do
    Erp.Item
    |> Ash.Changeset.for_create(
      :create,
      %{
        org_id: org,
        sku: sku,
        name: name,
        kind: :stocked,
        default_inventory_account_id: inventory_account.id
      },
      scope: admin
    )
    |> Ash.create!()
  end

  defp warehouse!(admin, org) do
    Erp.Warehouse
    |> Ash.Changeset.for_create(
      :create,
      %{org_id: org, code: "WH-SEAM", name: "Clock Seam Warehouse"},
      scope: admin
    )
    |> Ash.create!()
  end

  defp stock!(org, item, warehouse, qty, unit_cost_cents) do
    Erp.StockLedger
    |> Ash.Changeset.for_create(
      :record,
      %{
        org_id: org,
        kind: :receipt,
        qty: qty,
        unit_cost_cents: unit_cost_cents,
        item_id: item.id,
        warehouse_id: warehouse.id
      },
      authorize?: false
    )
    |> Ash.create!(authorize?: false)
  end
end
