defmodule Samenerp.ClockSeamPinnedAnchorTest do
  @moduledoc """
  CHECKED-IN fixture for `scripts/clock_seam_test.sh` — the PINNED-ANCHOR negative control.

  This is the exact shape that took CI red on 2026-12-02, kept here on purpose: the
  write-down is drafted with `assessed_on: ~D[2028-06-01]` while the receipts it assesses
  are stamped by the code under test. Its 18-month cut is `2026-12-01`, so at a shifted
  today PAST that date the assessment finds nothing aged and the draft is refused with
  "nothing to draft". That is the failure the gate requires: a pinned anchor dies on the
  commit that writes it, not months later on the calendar.

  Nothing here is generated or derived from the live suite — if this fixture stops
  failing, the seam has stopped moving the receipts, and the gate says so.

  DELIBERATELY NOT `*_test.exs`: the app suite never picks it up (it would fail there at
  any today past 2026-12-01, which is the point, not a regression).
  """
  use Samenerp.DataCase, async: false

  require Ash.Query

  alias Samenerp.Erp
  alias Samenerp.Kubeworkz.Books
  alias Samenerp.Operator, as: Op

  # The pre-fix review date, verbatim: well past the cut of the receipt of its day, and
  # therefore meaningless once the suite runs at a shifted today.
  @pinned_review_date ~D[2028-06-01]

  test "a pinned review anchor finds nothing aged at a shifted today" do
    _shifted =
      case Samen.Clock.override() do
        %Date{} = date ->
          date

        nil ->
          flunk(
            "no clock shift configured — run this through scripts/clock_seam_test.sh " <>
              "(it sets SAMEN_TEST_TODAY); at the wall clock this fixture's verdict is " <>
              "just the calendar again"
          )
      end

    org =
      Op.Org
      |> Ash.Changeset.for_create(:create, %{name: "Clock seam pinned anchor"}, authorize?: false)
      |> Ash.create!(authorize?: false)

    admin = admin_scope(org)
    member = member_scope(org)

    _summary = Books.seed!(org.id)
    [spec] = Books.reserve_policies()

    policy =
      Erp.InventoryReserve
      |> Ash.Query.filter(org_id == ^org.id and name == ^spec.name)
      |> Ash.read_one!(authorize?: false)

    warehouse = warehouse!(admin, org.id)
    account = account!(org.id, "1400")
    item = item!(admin, org.id, "PINNED-1", "Pinned Widget", account)

    _receipt = stock!(org.id, item, warehouse, 10, 100)

    # The pinned anchor: the whole point of the fixture. At the shifted today the cut
    # (2026-12-01) sits behind the receipt, so there is nothing aged to draft and the
    # action must refuse — that refusal is this fixture's expected result in the gate.
    assert {:ok, _draft} =
             Erp.ReserveWriteDown
             |> Ash.Changeset.for_create(
               :draft,
               %{org_id: org.id, policy_id: policy.id, assessed_on: @pinned_review_date},
               scope: member
             )
             |> Ash.create()
  end

  # ── fixture ────────────────────────────────────────────────────────────────

  defp admin_scope(org) do
    %Samen.Scope{
      actor: %{id: "a:#{org.id}", org_id: org.id, role: :admin, kind: :tenant, plane: :tenant}
    }
  end

  defp member_scope(org) do
    %Samen.Scope{
      actor: %{id: "u:#{org.id}", org_id: org.id, role: :member, kind: :tenant, plane: :tenant}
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
      %{org_id: org, code: "WH-PIN", name: "Pinned Anchor Warehouse"},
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
