defmodule Samen.Web.Tenant.Sponsor do
  @moduledoc """
  The sponsored-tier **mount hook** (ADR-057 D2): one `on_mount` that decides whether this page
  serves a sponsor, once per mount leg, and assigns `:samen_sponsor`.

  `use Samen.Web.Tenant.Live` declares it for every wrapper page:

      on_mount {Samen.Web.Tenant.Sponsor, :attach}

  so the decision reaches the 83 framework wrapper pages and every host page that uses the
  wrapper with **0 router edits, 0 host edits and 0 edits to `Samen.Web.TenantAuthz`**. The
  authz module stays the authentication and org-authority boundary; ads are not part of that
  contract.

  ## Why a view-scoped hook, and not the `:require_tenant` leg

  The hook is VIEW-scoped, so it runs on exactly the pages that render the shell. The
  **operator plane** and the **pre-actor auth spine** do not use the wrapper, so they carry no
  hook at all — that exclusion is structural rather than a condition somebody can delete. And
  because `Phoenix.LiveView` runs a view's own `on_mount` hooks *after* the `live_session`'s
  (`Phoenix.LiveView.Static`'s `on_mount ++ lifecycle.mount`), the org `TenantAuthz` pinned is
  already there.

  ## Why at mount, and never in render

  `tenant_shell/2` — the injected `render/1` — runs on **every diff**. A decision placed there
  would be a flag read plus an entitlement query per keystroke. So the decision happens here,
  once per mount leg (dead render and connected mount, so the first painted HTML already has or
  omits the strip and nothing pops in), and render is a pure read of the assign.

  ## The guard rails

    * **It only ever assigns.** Never `{:halt, _}`, never a redirect, never a change to an
      existing assign; the decision is wrapped, so any raise assigns `nil` and the mount
      outcome is byte-identical to a page without a sponsor.
    * **The org is the one already pinned** (`socket.assigns[:samen_tenant_org_id]`). On a
      disarmed dev/dogfood host that leg deliberately leaves it `nil`, and the hook falls back
      to the same `Samen.Web.CurrentOrg.declared_org/3` read the disarmed leg uses for replay —
      no new resolution path, and no authority derived from it (it selects a flag bucket and an
      entitlement row, nothing else).
    * **`socket.view` is the surface.** The module comes from the socket, never from params, a
      cookie or the client, so the surface rule cannot be steered by a query string; and a
      `?org=` naming another tenant cannot override the pinned org.
    * **No Billing mount, no sponsor.** The org's ad-free entitlement is read through the
      existing kernel helper (`Samen.Scopes.Billing.Entitlement.entitled?/4`), and an answer
      that cannot be verified serves **nothing** (ADR-057 D6): the ad-free check protects a
      paid customer's trust, so its absence disables the strip rather than opening it.

  ## Configuration

  The host names, in the `:ads` config it already writes for `Samen.Ads`:

    * `sponsors:` — the permit-list, one entry per surface module (see `Samen.Ads.Sponsor`);
    * `entitlement:` — the module of its materialized Billing `Entitlement` resource. The repo
      comes from the page's own mount; the org comes from the socket. Absent ⇒ nothing is
      served anywhere, truthfully: a host without a Billing mount cannot prove ad-free.
    * `check:` — optionally, a `fn org_id, :ad_free -> {:ok, boolean()} | {:error, term()}` for
      hosts that resolve the ad-free answer another way (it wins over `entitlement:`).
  """

  require Logger

  alias Samen.Web.{CurrentOrg, Mount}

  @doc """
  The `:attach` leg: `{:cont, socket}` with `:samen_sponsor` assigned to a
  `%Samen.Ads.Sponsor{}` or to `nil`. It cannot halt, redirect or raise.
  """
  @spec on_mount(atom(), map(), map() | nil, Phoenix.LiveView.Socket.t()) ::
          {:cont, Phoenix.LiveView.Socket.t()}
  def on_mount(:attach, params, session, socket) do
    {:cont, Phoenix.Component.assign(socket, :samen_sponsor, decide(params, session, socket))}
  end

  # No other leg is declared; a stray argument must still never break a mount.
  def on_mount(_leg, _params, _session, socket), do: {:cont, socket}

  # ---------------------------------------------------------------------------
  # The decision
  # ---------------------------------------------------------------------------

  @doc """
  The exact argument handed to `Samen.Ads.decide/1` (ADR-057 D5, D10).

  Three keys and nothing else: the socket's own `:view` (the surface, never a param or a
  client-supplied value), the pinned `:org_id`, and the Billing `:mount`. No page field, no
  resolved value and no row reaches the decision — so a `%Samen.Masked{}`, a `vt_*` token
  or a plaintext cannot be an input to selection even on a surface that renders one. The
  D10 masking gate inspects this map, which is why it is one function rather than an inline
  literal: there is a single shape to assert on.
  """
  @spec decision_input(Phoenix.LiveView.Socket.t(), Mount.t(), String.t() | nil) :: map()
  def decision_input(socket, %Mount{} = mount, org_id) do
    %{view: socket.view, org_id: org_id, mount: billing_mount(mount)}
  end

  defp decide(params, session, socket) do
    case mount_from(session) do
      %Mount{} = mount ->
        org_id =
          socket.assigns[:samen_tenant_org_id] || CurrentOrg.declared_org(mount, params, session)

        socket
        |> decision_input(mount, org_id)
        |> Samen.Ads.decide()

      _ ->
        nil
    end
  rescue
    e ->
      Logger.warning("[Ads] sponsor hook raised, serving nothing: #{Exception.message(e)}")
      nil
  catch
    kind, reason ->
      Logger.warning("[Ads] sponsor hook failed, serving nothing: #{inspect({kind, reason})}")
      nil
  end

  # The mount travels in the signed `live_session` session, so this is the same read
  # `TenantAuthz` makes. No mount in the session ⇒ no verified host facts ⇒ nothing served.
  defp mount_from(session) when is_map(session) do
    case Map.get(session, "samen_mount") do
      %{} = raw -> Mount.from_session(raw)
      _ -> nil
    end
  end

  defp mount_from(_session), do: nil

  # The Billing mount `Samen.Ads` checks: the host's materialized Entitlement resource (or its
  # `:check` function) plus the repo the page's own mount carries. Both halves are required —
  # `Samen.Ads` treats a partial map as unverifiable and serves nothing.
  defp billing_mount(%Mount{repo: repo}) do
    # `Samen.Ads.config/0` is the ONE reader of the two config shapes (keyword form and
    # explicit map). Read through it, never `Application.get_env/2` here: a second copy of
    # that tolerance is how the decision and the mount come to disagree about a host's
    # config — this half resolving a keyword list while `Samen.Ads` ignores it.
    config = Samen.Ads.config()

    %{entitlement: Map.get(config, :entitlement), check: Map.get(config, :check), repo: repo}
  end
end
