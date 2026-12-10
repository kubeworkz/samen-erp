defmodule Samen.Web.AdsDarkLaunchTest do
  @moduledoc """
  The dark launch (ADR-057 D6, D7, D11): the library ships able to serve nothing.

  ## Why this reads the SHIPPED file, not `Application.get_env/2`

  `config/test.exs` deliberately names one surface and one safe creative, because
  the hook, component, sweep and masking gates need something to serve. So the
  config this suite runs under is **not** the config a host inherits, and a test
  that read the running value would certify the test env while the declaration
  every host inherits changed shape unnoticed. This gate reads
  `config/config.exs` instead — the one ads declaration the library ships —
  extracts its own keyword list and evaluates it, so the assertions are about
  that declaration as data, not as prose.

  ## What is proven

    * **GREEN (dark by default)** — the shipped permit-list is empty and there is
      no entitlement resource: no surface can serve, and no org can be *proven*
      ad-free, which is the fail-honest answer (D6) rather than the permissive one.
    * **RED (the darkest mistake)** — with that shipped config applied, a decision
      whose `ads.server_enabled` flag is **ON** still serves nothing, because no
      surface is named. A flipped flag alone cannot light the strip up.
    * **Launch is two explicit operator acts** — a flag row *and* a named surface
      — never a silent inheritance from the library default.

  Refuted by `451 / ADS-10` (the shipped config names a sponsor), which the first
  assertion below must fail on.
  """

  use ExUnit.Case, async: false

  alias Samen.Ads
  alias Samen.FeatureFlags.Cache

  @flag "ads.server_enabled"
  @org "9f2c1d4e-0000-4000-8000-0000000000d1"
  @surface Samen.Web.CRM.ContactsLive

  # The declaration every host inherits (`samen_web/config/config.exs`), read from disk because
  # the running config is the test env's.
  @config_path Path.expand("../../../config/config.exs", __DIR__)

  test "the shipped ads configuration names no sponsor and no entitlement resource" do
    config = shipped_ads_config()

    assert config[:sponsors] == %{},
           "config/config.exs names a sponsor: #{inspect(config[:sponsors])} — the library must " <>
             "ship unable to serve, so a host has to opt a surface in"

    assert config[:entitlement] == nil,
           "config/config.exs names an entitlement resource: #{inspect(config[:entitlement])} — " <>
             "ad-free must stay unverifiable (and therefore OFF) until a host wires its own"
  end

  test "with the shipped config, even a flag ON decision serves nothing on the v0 surface" do
    previous = Application.get_env(:samen_core, :ads)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:samen_core, :ads, previous),
        else: Application.delete_env(:samen_core, :ads)

      Cache.invalidate_all()
    end)

    Application.put_env(:samen_core, :ads, Map.new(shipped_ads_config()))
    Cache.put(@flag, %{enabled: true, rollout_pct: 100})

    # The most generous reading of the launch — flag ON, an org that is NOT ad-free — still
    # serves nothing, because the shipped permit-list names no surface.
    mount = %{check: fn _org_id, :ad_free -> {:ok, false} end}

    assert Ads.decide(%{view: @surface, org_id: @org, mount: mount}) == nil
    assert Ads.pick(@surface, @org) == nil
  end

  # The `config :samen_core, :ads, ...` declaration as a keyword list, evaluated from the file
  # that carries it. Fail-closed: a missing or reshaped declaration is a failure, not an empty
  # config that would make this gate vacuous.
  defp shipped_ads_config do
    source = File.read!(@config_path)

    case Regex.run(~r/^config :samen_core, :ads,\n((?:[ ]{2}.*\n)+)/m, source) do
      [_, body] ->
        # The extracted lines are a keyword list body; brackets make it a term.
        {config, _binding} = Code.eval_string("[" <> body <> "]")
        config

      nil ->
        flunk(
          "no `config :samen_core, :ads, ...` declaration found in #{@config_path} — the gate " <>
            "cannot audit a declaration it cannot read"
        )
    end
  end
end
