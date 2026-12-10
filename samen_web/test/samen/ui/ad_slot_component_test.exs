defmodule Samen.UI.AdSlotComponentTest do
  @moduledoc """
  Unit proofs for `Samen.UI.ad_slot/1` (ADR-057 D3/D9) — the sponsored strip the shell's
  `:sponsor` slot renders.

  ## What is proven here

    * **GREEN (render the creative)** — the label, name, headline, body and the sponsored link
      come from the decided `%Samen.Ads.Sponsor{}` and nowhere else.
    * **RED (nothing is nothing)** — `sponsor: nil` emits NO markup at all: no placeholder, no
      empty band, no reserved box. A missing ad can never move or break the page.
    * **ZERO-JS / untracked (D9)** — no `<script>`, no iframe, no image pixel, no `phx-` event
      and no inline handler; `Why this?` is a native `<details>` in the `.note-help` idiom.
    * **SABOTAGE TWIN** — `445 / ADS-4` renders a placeholder band when the sponsor is nil;
      the nil test above is the assertion it must fail.

  The CSS breakpoints are asserted in `Samen.UI.ResponsiveTest` (and refuted by `449`), so the
  stylesheet and the component's classes stay one story.
  """

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Samen.Ads.Sponsor

  defp sponsor do
    %Sponsor{
      id: "acme-freight",
      name: "Acme Freight",
      headline: "Freight that keeps the promise",
      body: "Fixed lanes, quoted in the CRM.",
      href: "https://example.com/acme-freight",
      surface: __MODULE__
    }
  end

  test "renders the decided creative: label, name, headline, body and the sponsored link" do
    html = render_component(&Samen.UI.ad_slot/1, %{sponsor: sponsor()})

    assert html =~ ~s(class="ad")
    assert html =~ ~s(aria-label="Sponsored")
    assert html =~ ~s(class="ad-label">Sponsored<)
    assert html =~ ~s(class="ad-name">Acme Freight<)
    assert html =~ ~s(class="ad-headline">Freight that keeps the promise<)
    assert html =~ ~s(class="ad-body">Fixed lanes, quoted in the CRM.<)
    assert html =~ ~s(href="https://example.com/acme-freight")
  end

  test "the link is sponsored and opens without a referrer or a handle back to the page" do
    html = render_component(&Samen.UI.ad_slot/1, %{sponsor: sponsor()})

    assert html =~ ~s(rel="sponsored noopener noreferrer")
    assert html =~ ~s(target="_blank")
  end

  test "nil renders NOTHING at all — no placeholder, no reserved box" do
    html = render_component(&Samen.UI.ad_slot/1, %{sponsor: nil})

    assert String.trim(html) == ""
    refute html =~ ~s(class="ad")
    refute html =~ "Advertisement"
  end

  test "the creative is inert: no script, iframe, pixel, phx event or inline handler" do
    html = render_component(&Samen.UI.ad_slot/1, %{sponsor: sponsor()})

    refute html =~ "<script"
    refute html =~ "<iframe"
    refute html =~ "<img"
    refute html =~ "phx-"
    refute html =~ "onclick"
    refute html =~ "http://"
  end

  test "\"Why this?\" is a zero-JS <details> in the note-help idiom" do
    html = render_component(&Samen.UI.ad_slot/1, %{sponsor: sponsor()})

    assert html =~ "<details"
    assert html =~ ~s(class="ad-why note-help")
    assert html =~ "Why this?"
    assert html =~ ~s(class="note-help-chevron")
    refute html =~ "phx-"
  end
end
