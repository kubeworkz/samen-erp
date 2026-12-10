# A wrapper page inside a DENIED namespace (`Samen.Web.Billing.*`). Defined at file scope so
# its module name — the fact `Samen.Ads.Surfaces.allowed?/1` reads — is the real one: the
# backstop must refuse it even when the host's permit-list names it.
defmodule Samen.Web.Billing.SponsorHookFixture do
  @moduledoc false
  use Samen.Web.Tenant.Live

  @impl Samen.Web.Tenant.Live
  def tenant_sidebar(assigns) do
    ~H"""
    <div id="billing-fixture-sidebar">sidebar</div>
    """
  end

  @impl Samen.Web.Tenant.Live
  def tenant_page(assigns) do
    ~H"""
    <div class="wrap" id="billing-fixture-page">a money surface</div>
    """
  end
end

defmodule Samen.Web.TenantSponsorHookTest do
  @moduledoc """
  The sponsored-tier mount hook (ADR-057 D2, D10): the decision is made once at mount, on the
  pages that render the shell and on no others, and `tenant_shell/2` only forwards it.

  ## The defect class this gate closes

  `tenant_shell/2` is the injected `render/1`, so it runs on every diff — a decision placed
  there would be a flag read plus an entitlement query per update. And a hook attached by the
  router would need 17 `live_session` edits plus every host page that hand-writes its own
  list. This gate is therefore structural: the hook is declared by `use
  Samen.Web.Tenant.Live`, so it reaches all 83 wrapper pages at 0 router and 0 host edits,
  and it is **view-scoped**, so the operator plane and the auth spine — which do not use the
  wrapper — carry no hook at all.

  ## What is proven here

    * **GREEN (attached, once)** — a wrapper page declares `{Samen.Web.Tenant.Sponsor,
      :attach}` in `__live__/0`; the hook assigns the configured sponsor for the socket's own
      view, reading the org the session hook pinned, and never halts.
    * **GREEN (render is a pure read)** — `tenant_shell/2` forwards `:samen_sponsor` into the
      shell's `:sponsor` slot as the FIRST child of `<main>`, and does not decide anything:
      rendering without the assign asks the entitlement nothing.
    * **RED (fail-honest)** — flag OFF, an unnamed surface, a denied namespace, a session with
      no mount and junk input all assign `nil` and render nothing at all.
    * **SABOTAGE TWIN** — `447 / ADS-6` drops the declaration from the wrapper's `__using__`;
      the attached-hook test is the assertion it must fail.

  ## Why the org assertion is about the PINNED org

  `?org=` is a selector among the orgs a caller already holds, never an identity. With an org
  assigned (the armed and disarmed legs both do this), a `?org=` naming another tenant must not
  reach the flag bucket or the entitlement row — so the test observes the argument handed to
  the ad-free check, not the rendered page.
  """

  use ExUnit.Case, async: false

  import Phoenix.LiveViewTest, only: [rendered_to_string: 1]

  alias Samen.Ads.Sponsor
  alias Samen.FeatureFlags.Cache
  alias Samen.Web.Mount
  alias Samen.Web.Tenant.Live, as: TenantLive
  alias Samen.Web.Tenant.Sponsor, as: SponsorHook

  @flag "ads.server_enabled"
  @org "9f2c1d4e-0000-4000-8000-0000000000a1"
  @victim_org "9f2c1d4e-0000-4000-8000-0000000000b2"

  @sponsor %{
    id: "acme-freight",
    name: "Acme Freight",
    headline: "Freight that keeps the promise",
    body: "Fixed lanes, quoted in the CRM.",
    href: "https://example.com/acme-freight"
  }

  defmodule Page do
    @moduledoc false
    use Samen.Web.Tenant.Live

    @impl Samen.Web.Tenant.Live
    def tenant_sidebar(assigns) do
      ~H"""
      <div id="fixture-sidebar">sidebar</div>
      """
    end

    @impl Samen.Web.Tenant.Live
    def tenant_page(assigns) do
      ~H"""
      <div class="wrap" id="fixture-page">the page's own content</div>
      """
    end
  end

  # A permitted wrapper page the shipped permit-list does NOT name: a new page cannot opt
  # itself in by existing.
  defmodule UnnamedPage do
    @moduledoc false
    use Samen.Web.Tenant.Live

    @impl Samen.Web.Tenant.Live
    def tenant_sidebar(assigns) do
      ~H"""
      <div id="unnamed-sidebar">sidebar</div>
      """
    end

    @impl Samen.Web.Tenant.Live
    def tenant_page(assigns) do
      ~H"""
      <div class="wrap" id="unnamed-page">a permitted page nobody named</div>
      """
    end
  end

  setup do
    previous = Application.get_env(:samen_core, :ads)
    test_pid = self()

    # The host's config: the permit-list names two surfaces (one permitted, one denied-namespace
    # page), and the ad-free answer comes from a `:check` fn that reports the org it was given.
    Application.put_env(:samen_core, :ads, %{
      sponsors: %{
        Page => @sponsor,
        Samen.Web.Billing.SponsorHookFixture => @sponsor
      },
      check: fn org_id, :ad_free ->
        send(test_pid, {:ad_free_asked, org_id})
        {:ok, false}
      end
    })

    Cache.put(@flag, %{enabled: false})

    on_exit(fn ->
      if previous,
        do: Application.put_env(:samen_core, :ads, previous),
        else: Application.delete_env(:samen_core, :ads)

      Cache.invalidate_all()
    end)

    :ok
  end

  # ==========================================================================
  # GREEN — the hook is declared by the wrapper, and decided at mount
  # ==========================================================================

  test "every wrapper page declares the sponsor hook (0 router, 0 host edits)" do
    hooks = Page.__live__().lifecycle.mount |> Enum.map(& &1.id)

    assert {SponsorHook, :attach} in hooks

    # …and it is the wrapper's OWN declaration: a page adds nothing and can drop nothing,
    # because the page body never names it.
    assert hooks == [{SponsorHook, :attach}]
  end

  test "flag ON: the hook assigns the configured sponsor, once, for the socket's own view" do
    flag_on()

    socket = attach(Page, %{samen_tenant_org_id: @org})

    assert %Sponsor{} = sponsor = socket.assigns.samen_sponsor
    assert sponsor.surface == Page
    assert sponsor.id == "acme-freight"
    assert sponsor.label == "Sponsored"

    # The decision did run (it asked the ad-free question with the pinned org)…
    assert_received {:ad_free_asked, @org}
  end

  test "the pinned org wins over a client-supplied ?org= (the surface and org are not params)" do
    flag_on()

    socket = attach(Page, %{samen_tenant_org_id: @org}, %{"org" => @victim_org})

    assert %Sponsor{} = socket.assigns.samen_sponsor
    assert_received {:ad_free_asked, @org}
    refute_received {:ad_free_asked, @victim_org}
  end

  test "with no pinned org the hook falls back to the same declared-org read (no new path)" do
    flag_on()

    # No assign (the disarmed dev/dogfood leg leaves it nil) → the `?org=` selector.
    socket = attach(Page, %{}, %{"org" => @victim_org})
    assert %Sponsor{} = socket.assigns.samen_sponsor
    assert_received {:ad_free_asked, @victim_org}

    # Neither an assign nor a selector → nil, never a guessed or fabricated org.
    attach(Page, %{})
    assert_received {:ad_free_asked, nil}
  end

  test "an operator-plane page carries no sponsor hook (excluded by construction)" do
    hooks = Samen.Web.Operator.ActivityLive.__live__().lifecycle.mount |> Enum.map(& &1.id)

    refute {SponsorHook, :attach} in hooks
  end

  # ==========================================================================
  # GREEN — tenant_shell/2 forwards the assign and never decides
  # ==========================================================================

  test "the assign is forwarded into the shell's :sponsor slot, first child of <main>" do
    sponsor = %Sponsor{
      id: "acme-freight",
      name: "Acme Freight",
      headline: "Freight that keeps the promise",
      body: "Fixed lanes, quoted in the CRM.",
      href: "https://example.com/acme-freight",
      surface: Page
    }

    html = rendered_to_string(TenantLive.tenant_shell(Page, %{samen_sponsor: sponsor}))

    assert [before_main, inside] = String.split(html, ~s(<main class="main">), parts: 2)
    refute before_main =~ "Freight that keeps the promise"

    assert inside =~ "Sponsored"
    assert inside =~ ~s(rel="sponsored noopener noreferrer")
    assert inside =~ "https://example.com/acme-freight"

    # ABOVE the page's own content: the strip is the first thing in the pane (ADR-057 D1's
    # accepted cost — the `.head` row inside <main> is page-owned).
    assert {strip_at, _} = :binary.match(inside, "Freight that keeps the promise")
    assert {page_at, _} = :binary.match(inside, "the page's own content")
    assert strip_at < page_at
  end

  test "rendering decides nothing — tenant_shell/2 is a pure read of the assign" do
    flag_on()

    html = rendered_to_string_shell(Page, %{})

    refute html =~ "Sponsored"
    refute_received {:ad_free_asked, _}
  end

  # ==========================================================================
  # RED — fail-honest: nothing served, nothing rendered, nothing reserved
  # ==========================================================================

  test "flag OFF: nil assign, no entitlement query, and the shell renders no unit at all" do
    socket = attach(Page, %{samen_tenant_org_id: @org})
    assert socket.assigns.samen_sponsor == nil
    refute_received {:ad_free_asked, _}

    html = rendered_to_string_shell(Page, socket.assigns)
    assert [before_main, inside] = String.split(html, ~s(<main class="main">), parts: 2)
    refute before_main =~ "Sponsored"

    # No placeholder, no reserved box: what follows `<main>` is the page's own markup.
    refute inside =~ ~s(class="ad")
    assert inside |> String.trim() |> String.starts_with?(~s(<div class="wrap" id="fixture-page">))
  end

  test "a permitted surface the config does not name serves nothing (the permit-list)" do
    flag_on()

    socket = attach(UnnamedPage, %{samen_tenant_org_id: @org})
    assert socket.assigns.samen_sponsor == nil
  end

  test "a denied namespace is refused even when the config names it (the backstop)" do
    flag_on()

    socket = attach(Samen.Web.Billing.SponsorHookFixture, %{samen_tenant_org_id: @org})
    assert socket.assigns.samen_sponsor == nil
  end

  test "junk input never breaks the mount: the hook only ever cont-with-nil" do
    flag_on()

    # No `samen_mount` in the session, a non-map session, and no session at all.
    assert {:cont, socket} = hook(%{}, %{"samen_mount" => nil}, Page)
    assert socket.assigns.samen_sponsor == nil

    assert {:cont, socket} = hook(%{}, nil, Page)
    assert socket.assigns.samen_sponsor == nil

    # A non-map params (never produced by Phoenix) is read as "no selector" — the decision
    # still runs from the verified mount, with no org, and never a raise.
    assert {:cont, socket} = hook(:not_a_map, session(), Page)
    assert %Sponsor{} = socket.assigns.samen_sponsor
    assert_received {:ad_free_asked, nil}
  end

  # ==========================================================================
  # Helpers
  # ==========================================================================

  defp flag_on, do: Cache.put(@flag, %{enabled: true, rollout_pct: 100})

  defp mount, do: Mount.new(:crm, Samen.WebTest.Crm, Samen.WebTest.Repo)

  defp session, do: %{"samen_mount" => Mount.to_session(mount())}

  defp socket(page, assigns) do
    %Phoenix.LiveView.Socket{view: page, assigns: Map.put(assigns, :__changed__, %{})}
  end

  defp attach(page, assigns, params \\ %{}, session \\ session()) do
    {:cont, socket} = SponsorHook.on_mount(:attach, params, session, socket(page, assigns))
    socket
  end

  defp hook(params, session, page) do
    SponsorHook.on_mount(:attach, params, session, socket(page, %{}))
  end

  defp rendered_to_string_shell(page, assigns) do
    page |> TenantLive.tenant_shell(assigns) |> rendered_to_string()
  end
end
