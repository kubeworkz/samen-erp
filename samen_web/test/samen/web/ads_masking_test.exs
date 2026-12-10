defmodule Samen.Web.AdsMaskingTest do
  @moduledoc """
  ADR-057 D10 — the sponsored strip's **masking trio**, on the strip's first consuming surface
  (`Samen.Web.CRM.ContactsLive`, not a Billing page: money surfaces are ad-free and therefore
  cannot be the ad surface).

  The CRM contacts page is the case D8 warns about: the shell can serve a sponsor while the
  page's own main table prints vault-routed (🔒) PII — on the operator plane, `••••`. The
  guarantee is therefore **not** co-location (nothing sweeps a rendered page for a
  `%Samen.Masked{}`); it is that **a masked value can never reach the decision**. So the red
  path asserts on the argument handed to `Samen.Ads.decide/1`, never on the layout:

    * GREEN — the tenant plane renders the vaulted name/email/phone in the CLEAR and still
      serves its configured sponsor; the decision input is exactly
      `%{view, org_id, mount}` and carries no plaintext.
    * RED — the operator plane renders `••••` for the SAME contacts (whole-DOM scan: no
      plaintext, no `vt_*` token) and the decision input handed to the strip is the SAME
      three keys — no resolved field, no `%Samen.Masked{}`, no token.

  The input under assertion is **captured at the call site**: the mount hook is traced and
  the argument it actually passes to `Samen.Ads.decide/1` is inspected, never a value
  re-derived from the same inputs. A change to the call itself — an extra field, a different
  map, a bypassed helper — is therefore caught here too.
    * SABOTAGE twins — (1) plane flip: the only difference on the SAME record is the plane, so
      the resolver is the gate; (2) argument refutability: an input that DOES carry a resolved
      field / a `vt_*` token IS caught by the same inspection, so the shape assertion is not
      vacuous. `450 / ADS-9` is the mutation that hands `decide/1` a page value.
  """

  use Samen.WebTest.DataCase, async: false
  use Samen.MaskingCase

  require Ash.Query

  alias Samen.Ads.Sponsor
  alias Samen.Factory
  alias Samen.FeatureFlags.Cache
  alias Samen.Web.CRM.ContactsLive
  alias Samen.Web.Mount
  alias Samen.Web.Tenant.Sponsor, as: SponsorHook
  alias Samen.WebTest.Crm.Person

  @flag "ads.server_enabled"
  @org "9f2c1d4e-0000-4000-8000-000000000c01"

  @secret_first "AdsVaultedFirst"
  @secret_last "Ads-Secret-Last"
  @secret_email "ads-secret@vault.example"
  @secret_phone "+15550100042"

  # The decision input's whole shape (ADR-057 D5): surface, org, and the Billing mount.
  @decision_keys [:mount, :org_id, :view]

  # A resolved field reaching selection is exactly what this gate forbids, whatever it is called.
  @pii_keys [
    :full_name,
    :emails,
    :phones,
    :display_name,
    :first,
    :last,
    :address,
    :number,
    :contact,
    :contacts,
    :person,
    :people,
    :tenant,
    :tenant_attributes,
    :tenant_field,
    :org_name,
    :org_label
  ]

  @sponsor %{
    id: "acme-freight",
    name: "Acme Freight",
    headline: "Freight that keeps the promise",
    body: "Fixed lanes, quoted in the CRM.",
    href: "https://example.com/acme-freight"
  }

  setup do
    previous = Application.get_env(:samen_core, :ads)

    # The shipped permit-list names the CRM contacts page; the ad-free answer is verifiable
    # and false, so the strip is genuinely served on this surface (a green that renders
    # nothing would prove nothing).
    Application.put_env(:samen_core, :ads, %{
      sponsors: %{ContactsLive => @sponsor},
      check: fn _org_id, :ad_free -> {:ok, false} end
    })

    Cache.put(@flag, %{enabled: true, rollout_pct: 100})

    on_exit(fn ->
      if previous,
        do: Application.put_env(:samen_core, :ads, previous),
        else: Application.delete_env(:samen_core, :ads)

      Cache.invalidate_all()
    end)

    :ok
  end

  # ==========================================================================
  # GREEN — the page is clear, the strip is served, the decision input is bare
  # ==========================================================================

  test "GREEN: the CRM contacts page renders the vaulted PII in the clear and still serves its sponsor" do
    seed_person!(@org)
    mount = build_mount(:crm)
    {html, socket, [input]} = render_page(@org, mount)

    assert html =~ @secret_first
    assert html =~ @secret_last
    assert html =~ @secret_email
    assert html =~ @secret_phone
    refute html =~ "vt_"

    # The strip is genuinely served on this surface (the permit-list named it, the flag is ON
    # and the org is provably not ad-free) — so the trio is not proven on a page that renders
    # nothing.
    assert %Sponsor{} = sponsor = socket.assigns.samen_sponsor
    assert sponsor.surface == ContactsLive
    assert html =~ "Sponsored"
    assert html =~ "Acme Freight"

    # The argument `Samen.Ads.decide/1` was actually handed at mount, not a re-derivation.
    assert Enum.sort(Map.keys(input)) == @decision_keys
    assert input.view == ContactsLive
    assert input.org_id == @org
    assert_pii_free!(input)
  end

  # ==========================================================================
  # RED — the operator plane masks the page, and the decision never sees a value
  # ==========================================================================

  test "RED: on the operator plane the decision input carries no plaintext, no vt_ token and no resolved field" do
    person = seed_person!(@org)
    mount = build_mount(:crm, plane: :operator, target_org_id: @org)
    {html, _socket, [input]} = render_page(@org, mount)

    # The page itself masks (mask present, every plaintext half absent, no vault token).
    assert_masked_dom!(html, [@secret_first, @secret_last, @secret_email, @secret_phone])

    # …and the argument the strip's decision was ACTUALLY handed is the same three keys: the
    # surface, the pinned org, the Billing mount. A `%Samen.Masked{}` cannot even be an input
    # here, and because this is the traced call-site argument, a change to the call is caught.
    assert Enum.sort(Map.keys(input)) == @decision_keys
    assert input.view == ContactsLive
    assert input.org_id == @org
    assert_pii_free!(input)

    # SABOTAGE twin (plane flip): on the SAME record the only difference is the plane, so the
    # resolver — not a blanket mask, and not this test's helper — is the gate.
    at_rest =
      Person
      |> Ash.Query.filter(id == ^person.id)
      |> Ash.Query.ensure_selected([:full_name])
      |> Ash.read_one!(authorize?: false)

    tenant_name = resolve_on_plane(at_rest, Person, :tenant, repo: Samen.WebTest.Repo).full_name

    operator_name =
      resolve_on_plane(at_rest, Person, :operator, repo: Samen.WebTest.Repo).full_name

    assert_plane_masked!(operator_name)
    refute match?(%Samen.Masked{}, tenant_name)
  end

  # ==========================================================================
  # SABOTAGE — the shape inspection is refutable
  # ==========================================================================

  test "SABOTAGE (argument refutability): a resolved field or a vt_ token in the input IS caught" do
    seed_person!(@org)
    {_html, _socket, [input]} = render_page(@org, build_mount(:crm))

    # The argument captured from the real call passes…
    assert Enum.sort(Map.keys(input)) == @decision_keys
    assert_pii_free!(input)

    # …and the SAME inspection flips on each modeled broken input: a page field handed along
    # (what `450 / ADS-9` does), a vault token in place of the org, and a resolved field nested
    # one level down. If any of these passed, the RED shape assertion above would be vacuous.
    for leaked <- [
          Map.put(input, :tenant_field, %{full_name: @secret_first}),
          Map.put(input, :org_id, "vt_9f2c1d4e0000"),
          Map.put(input, :surface_payload, %{contacts: [%{email: @secret_email}]})
        ] do
      assert_raise ExUnit.AssertionError, fn -> assert_pii_free!(leaked) end
    end
  end

  # ==========================================================================
  # Helpers
  # ==========================================================================

  defp seed_person!(org_id) do
    Factory.create!(
      Person,
      Map.merge(
        Factory.person(@secret_first, @secret_last, email: @secret_email, phone: @secret_phone),
        %{
          display_name: "Public Ads Display",
          org_id: org_id
        }
      ),
      Samen.Web.Plane.scope(Samen.Web.Plane.tenant(), org_id)
    )
  end

  # Mount the page the way the wrapper does: the REAL decision hook runs (with the mount in the
  # signed session), then the page's own `load/2`, then the injected shell renders. The hook's
  # call to `Samen.Ads.decide/1` is traced, so the caller returns exactly the argument the
  # decision was handed — one call per mount leg.
  defp render_page(org_id, mount) do
    socket =
      %Phoenix.LiveView.Socket{view: ContactsLive}
      |> Phoenix.Component.assign(:samen_mount, mount)
      |> Phoenix.Component.assign(:samen_tenant_org_id, org_id)
      |> Phoenix.Component.assign(:samen_acting_as, false)
      |> Phoenix.Component.assign(:return_to, nil)

    session = %{"samen_mount" => Mount.to_session(mount)}

    {inputs, {:cont, socket}} =
      capture_decide(fn -> SponsorHook.on_mount(:attach, %{}, session, socket) end)

    socket = ContactsLive.load(socket, org_id)

    {render_html(ContactsLive, socket.assigns), socket, inputs}
  end

  # Observe the argument `Samen.Ads.decide/1` is ACTUALLY called with — the call site itself,
  # not a value re-derived from the same inputs. A change that alters the call (an extra field,
  # a different map, a helper that is bypassed) is caught by the same inspection.
  #
  # A call trace needs a separate tracer process: a process's own `:call` events are not
  # delivered to itself. The tracer collects in mailbox order, so asking it after `fun.()`
  # returns sees every call the mount made.
  defp capture_decide(fun) do
    parent = self()
    tracer = spawn(fn -> trace_loop([]) end)

    # The pattern only patches loaded code, so load the decision module first (on a cold VM
    # nothing has called it yet).
    Code.ensure_loaded!(Samen.Ads)

    :erlang.trace(self(), true, [:call, {:tracer, tracer}])
    :erlang.trace_pattern({Samen.Ads, :decide, 1}, true, [])

    try do
      result = fun.()
      send(tracer, {:decide_calls, parent})

      arguments =
        receive do
          {:decide_calls, arguments} -> arguments
        after
          1_000 -> flunk("Samen.Ads.decide/1 was never called by the mount hook")
        end

      {arguments, result}
    after
      :erlang.trace_pattern({Samen.Ads, :decide, 1}, false, [])
      :erlang.trace(self(), false, [:call])
      Process.exit(tracer, :kill)
    end
  end

  defp trace_loop(acc) do
    receive do
      {:trace, _pid, :call, {Samen.Ads, :decide, [argument]}} -> trace_loop([argument | acc])
      {:decide_calls, from} -> send(from, {:decide_calls, Enum.reverse(acc)})
    end
  end

  # Walk the whole argument: no `%Samen.Masked{}`, no `vt_*` token, no seeded plaintext, and no
  # key that names a resolved page field — at any depth.
  defp assert_pii_free!(term, path \\ "decision input")

  defp assert_pii_free!(%Samen.Masked{} = masked, path) do
    flunk("#{path} carries a %Samen.Masked{}: #{inspect(masked)}")
  end

  defp assert_pii_free!(value, path) when is_binary(value) do
    refute String.starts_with?(value, "vt_"),
           "#{path} carries a vault token: #{inspect(value)}"

    for plaintext <- [@secret_first, @secret_last, @secret_email, @secret_phone] do
      refute String.contains?(value, plaintext),
             "#{path} carries plaintext #{inspect(plaintext)}: #{inspect(value)}"
    end
  end

  defp assert_pii_free!(%{} = map, path) do
    Enum.each(map, fn {key, inner} ->
      refute key in @pii_keys, "#{path} carries the resolved field #{inspect(key)}"
      assert_pii_free!(inner, "#{path}.#{key}")
    end)
  end

  defp assert_pii_free!(list, path) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.each(fn {inner, index} -> assert_pii_free!(inner, "#{path}[#{index}]") end)
  end

  defp assert_pii_free!(_term, _path), do: :ok
end
