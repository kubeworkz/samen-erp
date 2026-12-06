defmodule Samenerp.KubeworkzReserveTest do
  @moduledoc """
  WS-ACCT Phase 9 (ADR-054 D10) on the real host: the seeded books carry the
  manual's own obsolescence rule ("chips older than 18 months with no expected
  sales are written down to NRV"), an assessment drafts the write-down, and a
  distinct approver clears it through the ADR-040 Gate.

  The reproduced entry is JE-062's shape: one debit to `8000`, one credit per
  finished-goods account (`1400` RISC-V64 SoC, `1410` GPU). The figures are the
  manual's placeholders; what the test pins is the MECHANISM — age eligibility,
  the Gate, and the two-legged posting.
  """
  use Samenerp.DataCase, async: false

  require Ash.Query

  alias Samenerp.Erp
  alias Samenerp.Kubeworkz.Books
  alias Samenerp.Operator, as: Op

  defp create_org!(name) do
    Op.Org
    |> Ash.Changeset.for_create(:create, %{name: name}, authorize?: false)
    |> Ash.create!(authorize?: false)
  end

  defp member_scope(org) do
    %Samen.Scope{
      actor: %{id: "u:#{org}", org_id: org, role: :member, kind: :tenant, plane: :tenant}
    }
  end

  defp admin_scope(org) do
    %Samen.Scope{
      actor: %{id: "a:#{org}", org_id: org, role: :admin, kind: :tenant, plane: :tenant}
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
      %{org_id: org, code: "WH-KUB", name: "Kubeworkz Finished Goods"},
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

  defp gate(record, scope) do
    case record
         |> Ash.Changeset.for_update(:post, %{}, scope: scope)
         |> Ash.update() do
      {:error, %Ash.Error.Forbidden{errors: errors}} ->
        case Enum.find(errors, &match?(%{__struct__: Samen.Approvals.ApprovalRequired}, &1)) do
          nil -> flunk("expected ApprovalRequired, got: #{inspect(errors)}")
          found -> {:gated, found.approval_id}
        end

      {:ok, _} ->
        flunk("the :post action succeeded WITHOUT the Gate")

      {:error, other} ->
        flunk("unexpected :post failure: #{inspect(other)}")
    end
  end

  test "the seeded 18-month rule reproduces JE-062 through the Gate" do
    org = create_org!("Kubeworkz Obsolescence")
    admin = admin_scope(org.id)
    member = member_scope(org.id)

    summary = Books.seed!(org.id)

    # The seed opens the manual's rule, idempotently, and verify() sees it.
    assert summary.reserve_policies.created == 1
    assert Books.seed!(org.id).reserve_policies.created == 0
    assert {:ok, %{reserve_policies: 1}} = Books.verify(org.id)

    [spec] = Books.reserve_policies()
    assert spec.basis == :age
    assert spec.age_months == 18
    assert spec.pct == 100

    policy =
      Erp.InventoryReserve
      |> Ash.Query.filter(org_id == ^org.id and name == ^spec.name)
      |> Ash.read_one!(authorize?: false)

    soc_account = account!(org.id, "1400")
    gpu_account = account!(org.id, "1410")
    write_down = account!(org.id, "8000")

    warehouse = warehouse!(admin, org.id)

    # JE-062's two lines: 1 000 units of SoC at 1.00 and 1 000 of GPU at 1.50.
    soc = item!(admin, org.id, "SOC-JE062", "RISC-V64 SoC", soc_account)
    gpu = item!(admin, org.id, "GPU-JE062", "GPU", gpu_account)

    _ = stock!(org.id, soc, warehouse, 1_000, 100)
    _ = stock!(org.id, gpu, warehouse, 1_000, 150)

    # The receipts' ledger `inserted_at` is the FIFO layer date the 18-month cut is
    # compared against, and it is stamped through `Samen.Clock` (Samen.Clock.Stamp).
    # Asserted directly so a shifted suite (scripts/clock_seam_test.sh) is proven to
    # have moved the receipts too, not just the anchor derived from them.
    assert Enum.uniq(receipt_dates(org.id)) == [Samen.Clock.today()]

    # A review date well past the 18-month cut, DERIVED from the day the fixtures run:
    # `stock!` records its movement on `Date.utc_today/0`, so a hard-coded review date
    # expires the moment its 18-month cut overtakes today's receipt. The same fixture in
    # samen_core (`finance_reserve_test.exs` "time anchors") did exactly this; here the
    # fixed `~D[2028-06-01]` reached its cut on 2026-12-01 and this test started finding
    # nothing aged.
    assert {:ok, draft} =
             Erp.ReserveWriteDown
             |> Ash.Changeset.for_create(
               :draft,
               %{org_id: org.id, policy_id: policy.id, assessed_on: aged_on()},
               scope: member
             )
             |> Ash.create()

    assert draft.status == :draft
    assert draft.amount_cents == 250_000

    # Drafting posts NOTHING.
    assert entries(org.id) == []

    assert {:gated, approval_id} = gate(draft, member)

    assert {:ok, _approved, %{executed: "post"}} =
             Samen.Approvals.approve(approval_id, "a2:reserve-decider")

    posted = Ash.get!(Erp.ReserveWriteDown, draft.id, authorize?: false)
    assert posted.status == :posted

    [entry] = entries(org.id)
    assert entry.status == :posted
    assert entry.source_key == "reserve_write_down"

    legs =
      Erp.JournalLine
      |> Ash.Query.filter(org_id == ^org.id and entry_id == ^entry.id)
      |> Ash.read!(authorize?: false)
      |> Enum.map(&{&1.account_id, &1.debit_cents, &1.credit_cents})
      |> Enum.sort()

    assert legs ==
             Enum.sort([
               {write_down.id, 250_000, 0},
               {soc_account.id, 0, 100_000},
               {gpu_account.id, 0, 150_000}
             ])

    # A second review has nothing left to propose: the value is already expensed.
    assert {:error, %Ash.Error.Invalid{} = err} =
             Erp.ReserveWriteDown
             |> Ash.Changeset.for_create(
               :draft,
               %{org_id: org.id, policy_id: policy.id, assessed_on: aged_on()},
               scope: member
             )
             |> Ash.create()

    assert Exception.message(err) =~ "nothing to draft"
  end

  # The day the fixtures run, through the clock seam: the receipts above are stamped
  # with it, so receipt and anchor move together — including when a suite runs at a
  # shifted today (scripts/clock_seam_test.sh).
  defp booked_on, do: Samen.Clock.today()

  # ~19.7 months past the receipt: comfortably beyond the 18-month cut, so the :age
  # assessment sees every unit on hand as aged, whatever today is.
  defp aged_on, do: Date.add(booked_on(), 600)

  defp receipt_dates(org) do
    Erp.StockLedger
    |> Ash.Query.filter(org_id == ^org)
    # `inserted_at` is the FIFO layer date — loaded so the seam assertion can read it.
    |> Ash.Query.load([:inserted_at])
    |> Ash.read!(authorize?: false)
    |> Enum.map(&DateTime.to_date(&1.inserted_at))
  end

  defp entries(org) do
    Erp.JournalEntry
    |> Ash.Query.filter(org_id == ^org and source_key == "reserve_write_down")
    |> Ash.read!(authorize?: false)
  end
end
