defmodule Samen.Ads.Sponsor do
  @moduledoc """
  One fixed sponsor for one surface (ADR-057 D4, D9).

  A plain struct built from host config:

      config :samen_core, :ads,
        sponsors: %{
          Some.PageLive => %{
            id: "acme-freight",
            name: "Acme Freight",
            headline: "Freight that keeps the promise",
            body: "Fixed lanes, quoted in the CRM.",
            href: "https://example.com/acme-freight"
          }
        }

  No table, no Ash resource, no migration, no provider, and no creative upload.

  ## The creative is markup *we* ship (D9)

  `from_config/2` is the one constructor, and it is a permit-list of its own:
  every string must be plain text, and the link must be `https:` or
  host-relative. A field carrying `<script`, `<iframe`, `onclick` or
  `javascript:`, or an `href` that is `http:`, protocol-relative (`//host`) or
  any other scheme, is **refused** — not escaped later at render time. The
  field is not a sanitising boundary; a sponsor-supplied asset cannot enter the
  page at all.

  `Samen.Ads.pick/2` turns `{:ok, sponsor}` into the sponsor and
  `{:error, reason}` into `nil` plus one warning — nothing is half-rendered.
  """

  @enforce_keys [:id, :name, :headline, :body, :href, :surface]
  defstruct @enforce_keys ++ [label: "Sponsored"]

  @type t :: %__MODULE__{
          id: String.t(),
          name: String.t(),
          headline: String.t(),
          body: String.t(),
          href: String.t(),
          surface: module(),
          label: String.t()
        }

  @forbidden_markup ["<script", "<iframe", "onclick", "javascript:"]

  @doc """
  Build the sponsor for `surface` from one config entry, or refuse it.

  Refusals:

    * `{:missing, field}` — the field is absent, empty, or not a string;
    * `{:unsafe_creative, field, :markup}` — a text field carries markup;
    * `{:unsafe_creative, :href, :href}` — the link is not `https:` or
      host-relative;
    * `:invalid_creative` — `attrs` is not a map or a keyword list.
  """
  @spec from_config(module(), map() | keyword() | term()) :: {:ok, t()} | {:error, term()}
  def from_config(surface, attrs) when is_map(attrs) or is_list(attrs) do
    attrs = Map.new(attrs)

    with {:ok, id} <- text(attrs, :id),
         {:ok, name} <- text(attrs, :name),
         {:ok, headline} <- text(attrs, :headline),
         {:ok, body} <- text(attrs, :body),
         {:ok, href} <- href(attrs),
         {:ok, label} <- label(attrs) do
      {:ok,
       %__MODULE__{
         id: id,
         name: name,
         headline: headline,
         body: body,
         href: href,
         surface: surface,
         label: label
       }}
    end
  rescue
    _ -> {:error, :invalid_creative}
  end

  def from_config(_surface, _attrs), do: {:error, :invalid_creative}

  defp label(attrs) do
    case Map.fetch(attrs, :label) do
      :error -> {:ok, "Sponsored"}
      {:ok, _value} -> text(attrs, :label)
    end
  end

  defp href(attrs) do
    case Map.get(attrs, :href) do
      value when is_binary(value) ->
        cond do
          not plain_text?(value) -> {:error, {:unsafe_creative, :href, :markup}}
          String.starts_with?(value, "https://") -> {:ok, value}
          host_relative?(value) -> {:ok, value}
          true -> {:error, {:unsafe_creative, :href, :href}}
        end

      _ ->
        {:error, {:missing, :href}}
    end
  end

  defp host_relative?(value),
    do: String.starts_with?(value, "/") and not String.starts_with?(value, "//")

  defp text(attrs, key) do
    case Map.get(attrs, key) do
      value when is_binary(value) ->
        cond do
          String.trim(value) == "" -> {:error, {:missing, key}}
          not plain_text?(value) -> {:error, {:unsafe_creative, key, :markup}}
          true -> {:ok, value}
        end

      _ ->
        {:error, {:missing, key}}
    end
  end

  defp plain_text?(value) do
    downcased = String.downcase(value)
    not Enum.any?(@forbidden_markup, &String.contains?(downcased, &1))
  end
end
