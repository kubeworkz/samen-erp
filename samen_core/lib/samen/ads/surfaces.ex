defmodule Samen.Ads.Surfaces do
  @moduledoc """
  The **deny-list backstop** of the sponsored-tier surface rule (ADR-057 D8).

  The rule is a permit-list with this backstop: the host's sponsor config names
  the exact modules that may serve, and this module refuses any module inside a
  denied namespace even if a mistaken config entry names it. A new page therefore
  cannot opt itself in — it serves nothing until a config line says otherwise —
  and the fourteen denied namespaces (money, settings, the auth spine, the
  first-run wizard, personnel and import/export, the trust inbox, the assistant
  transcripts, and vaulted notes) are refused twice over.

  A module-prefix predicate and nothing else: no route parsing, no router read,
  no inspection of a rendered page. `Samen.Ads.decide/1` hands it
  `socket.view`, so the surface cannot be steered by a query string, a cookie or
  the client.
  """

  # 54 of the 83 wrapper pages, measured against `samen_web/lib` (D8).
  @denied_prefixes [
    "Samen.Web.Billing",
    "Samen.Web.Erp",
    "Samen.Web.Finance",
    "Samen.Web.Banking",
    "Samen.Web.Settings",
    "Samen.Web.Auth",
    "Samen.Web.Onboarding",
    "Samen.Web.Tenant",
    "Samen.Web.GrantPersonnel",
    "Samen.Web.Csv",
    "Samen.Web.Notifications",
    "Samen.Web.Chat",
    "Samen.Web.AI",
    "Samen.Web.Notes"
  ]

  @typedoc "A page module (e.g. `Samen.Web.CRM.ContactsLive`)."
  @type surface :: module()

  @doc "The denied namespaces, as module-name prefixes (exposed for the sweep)."
  @spec denied_prefixes() :: [String.t()]
  def denied_prefixes, do: @denied_prefixes

  @doc """
  `true` when the surface is a module outside every denied namespace.

  This is the backstop only — it says nothing about whether the host's config
  names the surface. Both checks must pass for a sponsor to be served.
  """
  @spec allowed?(term()) :: boolean()
  def allowed?(surface) when is_atom(surface) and not is_nil(surface) do
    # `Atom.to_string/1` keeps the `Elixir.` prefix; plain atoms have none at all
    # (`:ok` → `""`, which the module-name check then refuses).
    case Atom.to_string(surface) do
      "Elixir." <> name -> module_name?(name) and not denied?(name)
      _ -> false
    end
  end

  def allowed?(_), do: false

  defp module_name?(name), do: Regex.match?(~r/^[A-Z][A-Za-z0-9_]*(\.[A-Z][A-Za-z0-9_]*)+$/, name)

  defp denied?(name) do
    Enum.any?(@denied_prefixes, fn prefix ->
      name == prefix or String.starts_with?(name, prefix <> ".")
    end)
  end
end
