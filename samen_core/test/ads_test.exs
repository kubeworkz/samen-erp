defmodule Samen.AdsTest do
  @moduledoc """
  The kernel decisions (ADR-057 D4–D7). Red paths first: every unverifiable
  answer is `nil`, and `nil` renders nothing.

  Refuted by `442` (the flag check ignores `on: false`), `443` (an `:ad_free`
  org is served anyway) and `446` (`pick/2` grows a third argument that reads a
  tenant attribute).
  """
  use ExUnit.Case, async: false

  alias Samen.Ads
  alias Samen.Ads.Sponsor
  alias Samen.FeatureFlags.Cache

  @flag "ads.server_enabled"
  @org "9f2c1d4e-0000-4000-8000-000000000001"
  @surface Samen.Web.CRM.ContactsLive
  @denied_surface Samen.Web.Billing.InvoicesLive

  @sponsor %{
    id: "acme-freight",
    name: "Acme Freight",
    headline: "Freight that keeps the promise",
    body: "Fixed lanes, quoted in the CRM.",
    href: "https://example.com/acme-freight"
  }

  setup do
    previous = Application.get_env(:samen_core, :ads)

    Application.put_env(:samen_core, :ads, %{sponsors: %{@surface => @sponsor}})
    Cache.put(@flag, %{enabled: false})

    on_exit(fn ->
      if previous,
        do: Application.put_env(:samen_core, :ads, previous),
        else: Application.delete_env(:samen_core, :ads)

      Cache.invalidate_all()
    end)

    :ok
  end

  defp flag_on, do: Cache.put(@flag, %{enabled: true, rollout_pct: 100})

  defp mount(ad_free), do: %{check: fn _org_id, :ad_free -> {:ok, ad_free} end}

  defp input(mount), do: %{view: @surface, org_id: @org, mount: mount}

  describe "the kill switch (D7)" do
    test "flag OFF serves nothing, even with a sponsor configured and a paying org" do
      assert Ads.decide(input(mount(false))) == nil
    end

    test "an unknown flag is OFF, with no row and no seeding" do
      Cache.put(@flag, nil)
      assert Ads.decide(input(mount(false))) == nil
    end

    test "a flag-engine error serves nothing" do
      Cache.put(@flag, :not_a_config_map)
      assert Ads.decide(input(mount(false))) == nil
    end

    test "flag ON and not ad-free serves the configured sponsor" do
      flag_on()
      assert %Sponsor{} = sponsor = Ads.decide(input(mount(false)))
      assert sponsor.surface == @surface
      assert sponsor.id == "acme-freight"
      assert sponsor.label == "Sponsored"
    end
  end

  describe "the ad-free entitlement (D6, D7)" do
    setup do
      flag_on()
      :ok
    end

    test "an :ad_free plan serves nothing" do
      assert Ads.decide(input(mount(true))) == nil
    end

    test "an unverifiable ad-free answer serves nothing: no mount at all" do
      assert Ads.decide(%{view: @surface, org_id: @org}) == nil
      assert Ads.decide(%{view: @surface, org_id: @org, mount: nil}) == nil
    end

    test "an unverifiable ad-free answer serves nothing: a mount with no resource" do
      assert Ads.decide(input(%{})) == nil
      assert Ads.decide(input(%{entitlement: Samen.Web.Billing.Entitlement})) == nil
    end

    test "an entitlement error serves nothing rather than opening the strip" do
      error_mount = %{check: fn _org_id, :ad_free -> {:error, :repo_down} end}
      assert Ads.decide(input(error_mount)) == nil
      assert {:error, :repo_down} = Ads.enabled?(error_mount, @org)
    end

    test "a nonsensical entitlement reply serves nothing" do
      weird = %{check: fn _org_id, :ad_free -> :yes_please end}
      assert Ads.decide(input(weird)) == nil
    end
  end

  describe "the surface rule (D8)" do
    setup do
      flag_on()
      :ok
    end

    test "a denied namespace serves nothing even if the config names it" do
      Application.put_env(:samen_core, :ads, %{sponsors: %{@denied_surface => @sponsor}})

      assert Ads.decide(%{
               view: @denied_surface,
               org_id: @org,
               mount: mount(false)
             }) == nil
    end

    test "a permitted but unconfigured surface serves nothing (the permit-list)" do
      assert Ads.decide(%{
               view: Samen.Web.CRM.CompaniesLive,
               org_id: @org,
               mount: mount(false)
             }) == nil
    end
  end

  describe "selection input is exactly {surface, org_id} (D5)" do
    setup do
      flag_on()
      :ok
    end

    test "pick/2 is arity 2 and there is no richer selection input" do
      assert function_exported?(Ads, :pick, 2)
      refute function_exported?(Ads, :pick, 3)
      refute function_exported?(Ads, :pick, 4)
    end

    test "pick/2 needs a configured surface and nothing about the tenant" do
      assert %Sponsor{id: "acme-freight"} = Ads.pick(@surface, @org)
      assert Ads.pick(@surface, nil)
      assert Ads.pick(Samen.Web.CRM.CompaniesLive, @org) == nil
    end
  end

  describe "the config shape (ADR-057 example)" do
    setup do
      flag_on()
      :ok
    end

    test "the DOCUMENTED keyword form serves, not just an explicit map" do
      # `config :samen_core, :ads, sponsors: %{...}` evaluates to a keyword list, which is
      # how the moduledoc and every host config spell it. It must resolve.
      Application.put_env(:samen_core, :ads,
        entitlement: Samen.Web.Billing.Entitlement,
        sponsors: %{@surface => @sponsor}
      )

      assert %Sponsor{id: "acme-freight"} = sponsor = Ads.decide(input(mount(false)))
      assert sponsor.surface == @surface
      assert Ads.pick(@surface, @org)
      assert Ads.pick(Samen.Web.CRM.CompaniesLive, @org) == nil
    end

    test "a keyword list that is not a tuple list serves nothing instead of raising" do
      Application.put_env(:samen_core, :ads, [:not_a_pair])
      assert Ads.pick(@surface, @org) == nil
      assert Ads.decide(input(mount(false))) == nil
    end
  end

  describe "never raises (D6)" do
    test "junk input serves nothing instead of breaking the mount" do
      assert Ads.decide(nil) == nil
      assert Ads.decide(%{}) == nil
      assert Ads.decide(%{view: nil, org_id: nil}) == nil
      assert Ads.decide(%{view: "not a module", org_id: @org, mount: mount(false)}) == nil
      assert Ads.decide(:nope) == nil
    end

    test "a half-configured sponsor is refused rather than half-rendered" do
      Application.put_env(:samen_core, :ads, %{sponsors: %{@surface => %{id: "broken"}}})
      assert Ads.pick(@surface, @org) == nil
    end
  end
end
