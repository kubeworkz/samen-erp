defmodule Samenerp.SeedsOperatorOrgTest do
  @moduledoc """
  Pins the seeder to the TWO properties that made the 2026-09 production debris:

    1. the operator org is created under its WELL-KNOWN id — never a generated one.
       The old `create_operator_org/0` had a `rescue` that plain-created the org, so a
       row with a generated id and `org_id: nil` was written, the next boot could not
       find the operator org by id, and the seeder minted ANOTHER one (16 duplicates).
    2. there is NO shipped default admin password (`changeme123456` used to be one — a
       public credential). A caller that passes none and configures none gets a raise.

  Test 2 plants the exact debris shape before seeding: a reseed must still produce
  exactly one operator org, on the fixed id.
  """
  use Samenerp.DataCase, async: false

  require Ash.Query

  alias Samenerp.Operator, as: Op

  @password "samenerp-test-admin-password"

  test "seed!/1 creates the operator org on the well-known id, and a reseed adds no second one" do
    well_known = Samenerp.Seeds.operator_org_id()

    assert {:ok, %{org: org}} = Samenerp.Seeds.seed!(password: @password)
    assert to_string(org.id) == well_known

    assert {:ok, :already_seeded} = Samenerp.Seeds.seed!(password: @password)

    assert operator_orgs() |> length() == 1,
           "a reseed created a second operator-plan org"
  end

  test "a debris-shaped operator org (generated id, no org_id) does not break or duplicate the seed" do
    well_known = Samenerp.Seeds.operator_org_id()

    # The exact row the old fallback wrote: same name/plan/slug, generated id, no org_id.
    Op.Org
    |> Ash.Changeset.for_create(
      :create,
      %{name: "Samen ERP", plan: "operator", slug: "samenerp"},
      authorize?: false
    )
    |> Ash.create!(authorize?: false)

    assert {:ok, %{org: org}} = Samenerp.Seeds.ensure_admin!(password: @password)
    assert to_string(org.id) == well_known

    fixed = Op.Org |> Ash.Query.filter(id == ^well_known) |> Ash.read!(authorize?: false)
    assert length(fixed) == 1
  end

  test "no configured password raises instead of minting a default one" do
    saved_config = Application.get_env(:samenerp, :seed_admin_password)
    saved_env = System.get_env("SAMENERP_ADMIN_PASSWORD")

    Application.delete_env(:samenerp, :seed_admin_password)
    System.delete_env("SAMENERP_ADMIN_PASSWORD")

    try do
      assert_raise RuntimeError, ~r/No seeded-admin password configured/, fn ->
        Samenerp.Seeds.seed!()
      end
    after
      Application.put_env(:samenerp, :seed_admin_password, saved_config)
      if saved_env, do: System.put_env("SAMENERP_ADMIN_PASSWORD", saved_env)
    end
  end

  defp operator_orgs do
    Op.Org
    |> Ash.Query.filter(plan == "operator")
    |> Ash.read!(authorize?: false)
  end
end
