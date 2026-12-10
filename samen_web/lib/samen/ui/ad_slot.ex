defmodule Samen.UI.AdSlot do
  @moduledoc """
  The sponsored strip — `Samen.UI.ad_slot/1` (ADR-057 D3/D9).

  One quiet band, not a card: the shell's `:sponsor` slot renders it as the first child of
  `<main>`, above the page's own topbar, so the position is the SHELL's fact and no page places
  a unit itself. The wrapper forwards the already-decided `%Samen.Ads.Sponsor{}`; this component
  decides nothing and reads no tenant field.

  ## Nothing rendered means NOTHING

  `sponsor: nil` is the fail-honest answer (flag OFF, an unnamed surface, an ad-free plan, an
  unverifiable entitlement) and renders **no markup at all**: no placeholder, no empty band, no
  reserved box, no layout shift. An absent sponsor can never move or break the page.

  ## The creative is first-party markup, zero-JS, untracked (D9)

  `Samen.Ads.Sponsor.from_config/2` has already refused any creative carrying markup, an event
  handler or a non-`https`/host-relative link, so every field rendered here is plain text and
  the link is one we ship. There is no iframe, no `<script src>`, no pixel and no cookie; the
  `Why this?` affordance is a native `<details>` in the kit's `.note-help` idiom, so it works
  with JS off — nothing on this component does anything but render.

  ## Masking

  No field of the tenant's reaches it: the decision is handed `{surface, org_id}` and this
  component is handed only the sponsor struct, so a `%Samen.Masked{}` cannot be rendered here
  and a `vt_*` token cannot appear in the strip.
  """

  use Phoenix.Component

  attr :sponsor, :map, default: nil, doc: "the decided `%Samen.Ads.Sponsor{}`, or nil"

  @doc """
  Render the sponsor band, or nothing at all when `sponsor` is nil.
  """
  def ad_slot(assigns) do
    ~H"""
    <aside :if={@sponsor} class="ad" aria-label={@sponsor.label}>
      <span class="ad-label">{@sponsor.label}</span>
      <a class="ad-link" href={@sponsor.href} rel="sponsored noopener noreferrer" target="_blank">
        <strong class="ad-name">{@sponsor.name}</strong>
        <span class="ad-headline">{@sponsor.headline}</span>
      </a>
      <span class="ad-body">{@sponsor.body}</span>
      <details class="ad-why note-help">
        <summary>
          <span class="note-help-text">Why this?</span>
          <span class="note-help-chevron" aria-hidden="true">›</span>
        </summary>
        <p class="ad-why-body">
          A sponsor placed on this surface by the workspace operator. It is never chosen from
          your data, and it is turned off for ad-free plans and on operator, money and privacy
          surfaces.
        </p>
      </details>
    </aside>
    """
  end
end
