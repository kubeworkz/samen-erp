defmodule Samen.Ads.SponsorTest do
  @moduledoc """
  The sponsor value and its config (ADR-057 D4, D9, step 2): the permit-list
  answers "nothing" for a surface no config names, and the creative-safety
  check refuses markup and a non-`https` link, because the creative is markup
  *we* ship and never an asset a sponsor uploads.

  Refuted by `448` (the markup check becomes `safe?(_value), do: true`), so a
  `<script` body, an `<iframe` headline and an `onclick` handler are all
  accepted and would be rendered.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Samen.Ads
  alias Samen.Ads.Sponsor

  @surface Samen.Web.CRM.ContactsLive
  @other_surface Samen.Web.CRM.CompaniesLive

  @creative %{
    id: "acme-freight",
    name: "Acme Freight",
    headline: "Freight that keeps the promise",
    body: "Fixed lanes, quoted in the CRM.",
    href: "https://example.com/acme-freight"
  }

  @unsafe [
    ~s|<script>alert(1)</script>|,
    ~s|<iframe src="https://evil.example"></iframe>|,
    "Buy now onclick=stealTheSession()",
    "javascript:alert(1)"
  ]

  setup do
    previous = Application.get_env(:samen_core, :ads)
    Application.delete_env(:samen_core, :ads)

    on_exit(fn ->
      Application.delete_env(:samen_core, :ads)
      if previous, do: Application.put_env(:samen_core, :ads, previous)
    end)

    :ok
  end

  defp creative(overrides), do: Map.merge(@creative, overrides)

  defp configure(sponsor),
    do: Application.put_env(:samen_core, :ads, %{sponsors: %{@surface => sponsor}})

  defp log_lines(log), do: log |> String.trim() |> String.split("\n") |> length()

  describe "from_config/2 — the value" do
    test "builds a struct from one safe, first-party creative" do
      assert {:ok, %Sponsor{} = sponsor} = Sponsor.from_config(@surface, @creative)

      assert sponsor.id == "acme-freight"
      assert sponsor.name == "Acme Freight"
      assert sponsor.headline == "Freight that keeps the promise"
      assert sponsor.body == "Fixed lanes, quoted in the CRM."
      assert sponsor.href == "https://example.com/acme-freight"
      assert sponsor.surface == @surface
      assert sponsor.label == "Sponsored"
    end

    test "accepts keyword attrs and keeps a configured label" do
      attrs = Keyword.put(Enum.to_list(@creative), :label, "Partner")
      assert {:ok, %Sponsor{label: "Partner"}} = Sponsor.from_config(@surface, attrs)
    end

    test "accepts a host-relative href" do
      assert {:ok, %Sponsor{href: "/sponsors/acme"}} =
               Sponsor.from_config(@surface, creative(%{href: "/sponsors/acme"}))
    end

    test "is a plain struct — no schema, no repo, no abbrev to reserve" do
      assert %Sponsor{} = struct(Sponsor)
    end
  end

  describe "the permit-list (D8)" do
    test "a surface no config names serves nothing, silently" do
      # An unsponsored surface is the normal case (the flag is OFF by default),
      # not an operator error, so it is not logged per mount.
      log = capture_log(fn -> assert Ads.pick(@surface, nil) == nil end)

      assert log == ""
    end

    test "a surface other than the configured one serves nothing" do
      configure(@creative)
      assert Ads.pick(@other_surface, nil) == nil
      assert %Sponsor{id: "acme-freight"} = Ads.pick(@surface, nil)
    end

    test "a refused creative is nothing, with exactly one warning" do
      configure(creative(%{body: "<script>alert(1)</script>"}))

      log = capture_log(fn -> assert Ads.pick(@surface, nil) == nil end)

      assert log =~ "refused"
      assert log_lines(log) == 1
    end
  end

  describe "creative safety (D9)" do
    for field <- [:id, :name, :headline, :body] do
      test "#{field} carrying markup is refused" do
        for bad <- @unsafe do
          assert {:error, {:unsafe_creative, unquote(field), :markup}} =
                   Sponsor.from_config(@surface, creative(%{unquote(field) => bad})),
                 "#{unquote(field)} accepted: #{inspect(bad)}"
        end
      end
    end

    test "markup in the label is refused" do
      assert {:error, {:unsafe_creative, :label, :markup}} =
               Sponsor.from_config(@surface, creative(%{label: "<script>x</script>"}))
    end

    test "an http: href is refused — a sponsor link is https: or host-relative" do
      assert {:error, {:unsafe_creative, :href, :href}} =
               Sponsor.from_config(@surface, creative(%{href: "http://example.com/acme"}))
    end

    test "protocol-relative, javascript: and other schemes are refused" do
      for bad <- [
            "//evil.example/acme",
            "javascript:alert(1)",
            "ftp://example.com",
            "acme.example"
          ] do
        assert {:error, _} = Sponsor.from_config(@surface, creative(%{href: bad})), bad
      end
    end

    test "markup in the href is refused before the scheme check" do
      assert {:error, {:unsafe_creative, :href, :markup}} =
               Sponsor.from_config(
                 @surface,
                 creative(%{href: "https://example.com/<iframe>alert(1)</iframe>"})
               )
    end
  end

  describe "a half-configured sponsor (fail-honest)" do
    for field <- [:id, :name, :headline, :body, :href] do
      test "a missing #{field} is refused" do
        assert {:error, {:missing, unquote(field)}} =
                 Sponsor.from_config(@surface, Map.delete(@creative, unquote(field)))
      end
    end

    test "blank and non-string fields are refused" do
      assert {:error, {:missing, :name}} = Sponsor.from_config(@surface, creative(%{name: "   "}))
      assert {:error, {:missing, :id}} = Sponsor.from_config(@surface, creative(%{id: nil}))
      assert {:error, {:missing, :label}} = Sponsor.from_config(@surface, creative(%{label: ""}))
    end

    test "junk attrs are refused instead of raising" do
      assert {:error, :invalid_creative} = Sponsor.from_config(@surface, nil)
      assert {:error, :invalid_creative} = Sponsor.from_config(@surface, :nope)
      assert {:error, :invalid_creative} = Sponsor.from_config(@surface, [1, 2])
    end
  end
end
