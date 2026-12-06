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
  failing, the seam has stopped moving the receipts, and the gate says so. Its rows come
  from `Samenerp.ClockSeamFixtures`, shared with the live reserve suite, so the control
  ages exactly the way that suite does.

  DELIBERATELY NOT `*_test.exs`: the app suite never picks it up (it would fail there at
  any today past 2026-12-01, which is the point, not a regression).
  """
  use Samenerp.DataCase, async: false

  require Ash.Query

  alias Samenerp.ClockSeamFixtures
  alias Samenerp.Erp
  alias Samenerp.Kubeworkz.Books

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

    org = ClockSeamFixtures.org!("Clock seam pinned anchor")

    admin = ClockSeamFixtures.admin_scope(org)
    member = ClockSeamFixtures.member_scope(org)

    _summary = Books.seed!(org.id)
    [spec] = Books.reserve_policies()

    policy =
      Erp.InventoryReserve
      |> Ash.Query.filter(org_id == ^org.id and name == ^spec.name)
      |> Ash.read_one!(authorize?: false)

    warehouse = ClockSeamFixtures.warehouse!(admin, org.id, "WH-PIN", "Pinned Anchor Warehouse")
    account = ClockSeamFixtures.account!(org.id, "1400")
    item = ClockSeamFixtures.item!(admin, org.id, "PINNED-1", "Pinned Widget", account)

    _receipt = ClockSeamFixtures.stock!(org.id, item, warehouse, 10, 100)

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
end
