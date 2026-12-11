defmodule Samen.Ads do
  @moduledoc """
  The sponsored-tier **decision** (ADR-057): one function, called once per page
  mount, that answers "may this page show a sponsor, and which one?".

  Phoenix-free and Ash-free, like `Samen.FeatureFlags` — no table, no migration,
  no resource, no catalog entry. The web half (`Samen.Web.Tenant.Sponsor` and
  `Samen.UI.AdSlot`) is the only caller.

  ## Fail-honest (D6)

  Every unverifiable answer is `nil`, and `nil` renders nothing at all — no
  reserved box, no placeholder, no layout shift. `nil` is returned when:

    * the flag is OFF, unknown, or the flag engine errors (ADR-020, fail-safe);
    * the org's plan is `:ad_free` (`{:ok, true}` from the entitlement check);
    * the entitlement answer **cannot be verified** — no mount, no resource, no
      repo, or `{:error, _}`. That asymmetry is deliberate: the ad-free check
      protects a paid customer's trust, so its absence disables the strip rather
      than opening it;
    * the surface is not permitted (`Samen.Ads.Surfaces.allowed?/1`) or is not
      named by the host's sponsor config (the permit-list, D8);
    * anything raises — the decision is wrapped, so a broken config can never take
      a page down.

  ## Selection is surface-only (D5)

  `pick/2` takes exactly `{surface, org_id}`. No function here accepts an
  attribute name, an industry, a seat count or a behaviour, so "target the
  invoice email" is not a refused request — it is an unrepresentable one. The
  `org_id` is in the signature for the flag bucket and the entitlement row, and
  nothing else.

  ## Configuration

  The host supplies one sponsor per surface, keyed by the surface module:

      config :samen_core, :ads,
        sponsors: %{
          Samen.Web.CRM.ContactsLive => %{
            id: "acme-freight",
            name: "Acme Freight",
            headline: "Freight that keeps the promise",
            body: "Fixed lanes, quoted in the CRM.",
            href: "https://example.com/acme-freight"
          }
        }

  The `ads.server_enabled` flag is **OFF before anyone creates a row** (D7): an
  unknown flag evaluates to `off`, so no seeding, no migration, and turning it on
  is an operator act on the audited flag surface.
  """

  require Logger

  alias Samen.Ads.Sponsor

  @flag "ads.server_enabled"
  @config_app :samen_core
  @config_key :ads

  # ---------------------------------------------------------------------------
  # The decision
  # ---------------------------------------------------------------------------

  @doc """
  Decide ONCE, at `mount/3` (D2): `%Sponsor{} | nil`, and it never raises.

  `input` is the map the mount hook builds from the socket:

      %{view: socket.view, org_id: socket.assigns[:samen_tenant_org_id], mount: billing_mount}

  `mount` is the host's Billing mount — a map carrying the entitlement resource
  and repo (`%{entitlement: MyApp.Billing.Entitlement, repo: MyApp.Repo}`), or a
  `:check` function of arity 2 (`fn org_id, :ad_free -> {:ok, boolean() | error}`)
  for hosts that resolve the ad-free answer another way. Absent or partial, the
  ad-free answer is unverifiable and nothing is served.
  """
  @spec decide(map() | term()) :: Sponsor.t() | nil
  def decide(%{view: view, org_id: org_id} = input) do
    mount = Map.get(input, :mount)

    with {:ok, true} <- enabled?(mount, org_id),
         true <- Samen.Ads.Surfaces.allowed?(view) do
      pick(view, org_id)
    else
      _ -> nil
    end
  rescue
    e ->
      Logger.warning("[Ads] decide/1 raised, serving nothing: #{Exception.message(e)}")
      nil
  end

  def decide(_), do: nil

  @doc """
  The kill switch AND the ad-free entitlement (D7).

  `{:ok, true}` only when the flag is ON **and** the org is provably not
  `:ad_free`. Everything else — flag OFF, engine error, entitlement error,
  unverifiable mount — is `{:ok, false}` or `{:error, reason}`, never an
  "assume not ad-free".
  """
  @spec enabled?(map() | nil, String.t() | nil) :: {:ok, boolean()} | {:error, term()}
  def enabled?(mount, org_id) do
    with {:ok, true} <- flag_on?(org_id),
         {:ok, false} <- ad_free?(mount, org_id) do
      {:ok, true}
    else
      {:error, reason} -> {:error, reason}
      {:ok, _} -> {:ok, false}
    end
  end

  @doc """
  The fixed sponsor for a surface, or `nil` (D5: surface and org, nothing else).

  The permit-list lives here: a surface the host's config does not name serves
  nothing, so a new page cannot opt itself in. A configured entry missing a
  required field is refused rather than half-rendered.
  """
  @spec pick(module() | term(), String.t() | nil) :: Sponsor.t() | nil
  def pick(surface, _org_id) do
    case configured_sponsor(surface) do
      %Sponsor{} = sponsor -> sponsor
      attrs when is_map(attrs) or is_list(attrs) -> build(surface, attrs)
      _ -> nil
    end
  rescue
    e ->
      Logger.warning("[Ads] pick/2 raised, serving nothing: #{Exception.message(e)}")
      nil
  end

  # ---------------------------------------------------------------------------
  # Internals
  # ---------------------------------------------------------------------------

  defp flag_on?(org_id) do
    case Samen.FeatureFlags.evaluate(@flag, %{org_id: org_id}) do
      %Samen.FeatureFlags.Decision{on: true} -> {:ok, true}
      %Samen.FeatureFlags.Decision{} -> {:ok, false}
      _ -> {:error, :flag_engine_error}
    end
  rescue
    _ -> {:error, :flag_engine_error}
  end

  defp ad_free?(mount, _org_id) when not is_map(mount), do: {:error, :no_entitlement_mount}

  defp ad_free?(mount, org_id) do
    case entitlement_check(mount, org_id) do
      {:ok, ad_free?} when is_boolean(ad_free?) -> {:ok, ad_free?}
      {:error, reason} -> {:error, reason}
      other -> {:error, {:unexpected_entitlement_reply, other}}
    end
  end

  defp entitlement_check(%{check: fun}, org_id) when is_function(fun, 2),
    do: fun.(org_id, :ad_free)

  defp entitlement_check(%{entitlement: resource, repo: repo}, org_id)
       when not is_nil(resource) and not is_nil(repo) do
    Samen.Scopes.Billing.Entitlement.entitled?(org_id, :ad_free, resource, repo: repo)
  end

  defp entitlement_check(_mount, _org_id), do: {:error, :no_entitlement_resource}

  @doc """
  The host's `:ads` config, NORMALIZED to a map.

  The one reader of the two shapes a `config :samen_core, :ads, ...` declaration can take:
  the documented keyword form (`sponsors: %{...}`, which `use Config` stores as a keyword
  list) and an explicit map both resolve to the same map, and anything else is `%{}`.
  Without the list clause the documented form parses, passes review and then silently
  serves nothing — the failure mode this module exists to refuse.

  Both halves of the feature read it here: the decision below and the web mount hook
  (`Samen.Web.Tenant.Sponsor`), so a host config cannot resolve in one half and not the
  other.

  No rescue: a list that is not a tuple list makes `Map.new/1` raise, and every caller
  (`pick/2`, `decide/1`, and the hook's `on_mount/4`) already rescues to `nil`.
  """
  @spec config() :: map()
  def config do
    case Application.get_env(@config_app, @config_key, %{}) do
      config when is_map(config) -> config
      config when is_list(config) -> Map.new(config)
      _ -> %{}
    end
  end

  defp configured_sponsor(surface) do
    case config() do
      %{sponsors: sponsors} when is_map(sponsors) -> Map.get(sponsors, surface)
      sponsors when is_map(sponsors) -> Map.get(sponsors, surface)
      _ -> nil
    end
  end

  defp build(surface, attrs) do
    case Sponsor.from_config(surface, attrs) do
      {:ok, sponsor} ->
        sponsor

      {:error, reason} ->
        Logger.warning(
          "[Ads] sponsor for #{inspect(surface)} refused (#{inspect(reason)}); serving nothing"
        )

        nil
    end
  end
end
