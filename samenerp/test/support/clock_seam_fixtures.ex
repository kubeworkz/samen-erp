defmodule Samenerp.ClockSeamFixtures do
  @moduledoc """
  Shared fixtures for the date-sensitive reserve tests and the two checked-in clock-seam
  controls. TEST-ONLY: `mix.exs` compiles `test/support` when `MIX_ENV=test`, so this
  module is absent from a dev/prod build.

  WHY ONE MODULE. Three call sites build the same rows to exercise the obsolete-stock
  rule — the live suite (`test/kubeworkz_reserve_test.exs`, the test whose pinned anchor
  went red on 2026-12-02) and the two fixtures `scripts/clock_seam_test.sh` runs
  (`test/support/clock_seam_witness.exs`, `test/support/clock_seam_pinned_anchor.exs`).
  Copies of `item!/warehouse!/stock!` in each file meant the controls could drift away
  from the suite they are supposed to police — a control built from stale fixtures would
  fail (or, worse, pass) for reasons unrelated to the clock. One definition, three
  readers.

  What is shared is only the ROW SHAPE: an org, a scope pair, an account lookup, an
  item, a warehouse, a ledger receipt, and the receipt dates the obsolescence cut is
  compared against. What stays in each file is its own intent — the live test's Gate and
  posting assertions, the witness's stamped-date assertion, the pinned control's
  deliberately expired anchor.

  Every ledger receipt is stamped through `Samen.Transformers.CoreAttributes.now/0`,
  i.e. through `Samen.Clock` — which is exactly the clock the seam moves, so the same
  helpers serve a shifted run unchanged.
  """

  require Ash.Query

  alias Samenerp.Erp
  alias Samenerp.Operator, as: Op

  @doc "An org to hang the fixtures off. Tests are not async, so a plain create is fine."
  def org!(name) do
    Op.Org
    |> Ash.Changeset.for_create(:create, %{name: name}, authorize?: false)
    |> Ash.create!(authorize?: false)
  end

  @doc "An admin scope on `org` (creates items/warehouses)."
  def admin_scope(org) do
    %Samen.Scope{
      actor: %{id: "a:#{org.id}", org_id: org.id, role: :admin, kind: :tenant, plane: :tenant}
    }
  end

  @doc "A member scope on `org` (drafts a write-down)."
  def member_scope(org) do
    %Samen.Scope{
      actor: %{id: "u:#{org.id}", org_id: org.id, role: :member, kind: :tenant, plane: :tenant}
    }
  end

  @doc """
  The org's chart account `code`. Requires the caller to have seeded the books
  (`Samenerp.Kubeworkz.Books.seed!/1`), which is what creates the chart.
  """
  def account!(org, code) do
    Erp.Account
    |> Ash.Query.filter(org_id == ^org and code == ^code)
    |> Ash.read_one!(authorize?: false)
  end

  @doc "A stocked item whose inventory account is `inventory_account`."
  def item!(admin, org, sku, name, inventory_account) do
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

  @doc "A warehouse in `org`."
  def warehouse!(admin, org, code, name) do
    Erp.Warehouse
    |> Ash.Changeset.for_create(
      :create,
      %{org_id: org, code: code, name: name},
      scope: admin
    )
    |> Ash.create!()
  end

  @doc """
  A receipts-only ledger row — the FIFO layer the obsolescence cut is compared against.
  Its `inserted_at` is stamped by the code under test, so at a shifted today this row
  carries the shifted date.
  """
  def stock!(org, item, warehouse, qty, unit_cost_cents) do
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

  @doc """
  The dates the ledger rows in `org` were stamped with. `inserted_at` is loaded because
  it is the FIFO layer date the cut sees, and it is the field the clock seam moves.
  """
  def receipt_dates(org) do
    Erp.StockLedger
    |> Ash.Query.filter(org_id == ^org)
    |> Ash.Query.load([:inserted_at])
    |> Ash.read!(authorize?: false)
    |> Enum.map(&DateTime.to_date(&1.inserted_at))
  end
end
