# ADR-057 — The sponsored tier: one shell slot decided at mount, one strip, and a flag that
# starts OFF

- **Status:** **ACCEPTED (2026-12-02); BUILT DARK (2026-12-03); ON IN SAMENERP (since
  2026-12-11).** The mechanism is built (`Samen.Ads`, `Samen.UI.AdSlot`, and the mount hook the
  tenant wrapper attaches — steps 1–7, gates `442–451`). The library still ships dark: its own
  `config/config.exs` has the empty permit-list with no entitlement resource, so nothing is served
  anywhere by default. Samenerp is the first host to switch it on: its config names one surface
  (`Samen.Web.CRM.ContactsLive`) with its Billing `Entitlement`, the flag cache DB seam is wired
  (`Samen.FeatureFlags.Cache` reads `Samenerp.Primitives.FeatureFlag`), and the
  `ads.server_enabled` row has been **ON since 2026-12-11** (rollout 100, stage `ga`, no target
  rules). The sponsor strip therefore serves on the CRM contacts surface for a signed-in session,
  and `Samen.Ads.decide/1` returns the `samen-house` creative there. The §"Dark launch" section
  records the two operator acts and what the switch does **not** do; the gate that proves the
  shipped default is dark (`Samen.Web.AdsDarkLaunchTest`, refuted by `451`) still passes. Nothing
  is measured (D11) and nothing is billable. **§1 (the honest assessment) remains the ratification
  test**: the build does not ratify the idea, and turning it on is the act that does. (Filed
  2026-12-02 as design-only on the ADR-052/053/056 precedent; this status line supersedes that, not
  a new record.)
- **Date:** 2026-12-02
- **Deciders:** the operator (asked for the design; then asked for it to be pressure-tested and cut
  down to the smallest workable shape). No decision here is ratified.
- **Consumes:** ADR-009 (`samen_web` + the two-plane mount), ADR-020 (the flag evaluation engine and
  its fail-safe kill switch), ADR-030 (the responsive kit pass and the sidebar drawer), ADR-032
  (US-only residency), ADR-035 / ADR-045 (the identity spine and the tenant `on_mount` gate), ADR-016
  (masking-aware surfaces), ADR-034 (the non-PII review gate this record does **not** need), and
  ADR-014/024/026 (the fail-honest adapter contract).
- **Answers:** whether this product can be given away free and paid for by sponsors without turning
  a customer's books into an advertising surface — and, if it can, how little machinery that takes.

## Context

The idea being transcribed is the one that pays for this codebase's own tooling, applied to an ERP:
**the software is free because a sponsor paid for it, and the sponsor never sees the customer's
data.**

| Tier | Price | Ads |
|---|---|---|
| **Sponsored** | $0 | Contextual sponsor units in the tenant shell |
| **Team** | paid | None, ever, structurally |
| **Enterprise / white-label** | paid | None; and the *ability* to serve them is removed by config |

The free tier is what a small freight broker, a two-chair vet clinic or a solo bookkeeper can adopt
on a Sunday afternoon. The paid tiers are the same product with the sponsorship chrome switched off.

What distinguishes this from consumer ad-tech is not a policy, it is an absence of machinery: **no
programmatic exchange, no third-party tag, no cookie, no profile.** A sponsor buys a placement
against *context* — "the CRM pages, US, product-distribution orgs, Q1" — never against a person.
That is both the ethical stance and the commercial pitch, and it is the only version of this idea an
ERP buyer will sign.

### The estate facts that decide the shape

These are measured against the tree at this commit, and each one removes a design option rather than
expressing a preference.

1. **Every signed-in tenant surface renders through one seam.** `use Samen.Web.Tenant.Live` injects
   `render/1`, which calls `Samen.Web.Tenant.Live.tenant_shell/2`
   (`samen_web/lib/samen/web/tenant/live.ex:199`), which composes `<.app_shell>`
   (`samen_web/lib/samen/ui/shell.ex:32`) around the page's `tenant_sidebar/1` and `tenant_page/1`.
   A page-owned `render/1` is a compile error.
2. **`tenant_shell/2` is `render/1`, so it runs on every diff** — not once per navigation. Anything
   expensive placed there is a per-update cost on every tenant page in every vertical.
3. **The sidebar is page-owned; `<main>` is framework-owned.** `app_shell/1` declares
   `slot :sidebar` and `slot :inner_block`, and owns only `<main class="main">`. **83** files in
   `samen_web/lib` mount the wrapper, and each supplies its own sidebar markup (`83` define
   `tenant_sidebar/1`). A unit placed in the sidebar above `.side .foot` is an 83-file edit or a
   third grid column (`grid-template-columns: 252px 1fr`, `samen_ui.css:91`).
4. **The org is pinned before anything else runs, and the wrapper can add its own hook.**
   `Samen.Web.TenantAuthz.on_mount/4`'s `:require_tenant` leg is carried by **17** tenant
   `live_session`s in `Samen.Web.Router` (16 literal lists plus the one `samen_module_routes`
   appends) *and* by the host pages that hand-write their own list — driftwood's `/broker` and
   pawchart's `/clinic` call the byte-identical hook. It is the one place the org arrives first, and
   it runs **twice per page load**: once on the dead render, once on the connected mount.
   `Phoenix.LiveView` runs a **view's own** `on_mount` hooks *after* the session's
   (`static.ex:313`, `on_mount ++ lifecycle.mount`), and `use Samen.Web.Tenant.Live` is a behaviour
   every wrapper page adopts — so a hook declared in its `__using__` reaches all 83 pages, and the
   host pages, with **0 router and 0 host edits** and without touching the authz module.
5. **The completeness sweep already enumerates every wrapper page.**
   `samen_web/test/samen/web/tenant_shell_coverage_test.exs` walks the framework's route tables
   (`Samen.Web.Router.__routes__/2`), so a page added to a route table is covered the moment it
   exists.
6. **The kernel already has both halves of the entitlement story**: ADR-020's
   `Samen.FeatureFlags.evaluate/2` (fail-*safe* OFF — an unknown flag and a cache error both resolve
   `off`) and `Samen.Scopes.Billing.Entitlement.entitled?/4` (fail-*closed* — a missing, ungranted or
   expired row is `{:ok, false}`).

## 1. The honest assessment — decide the idea here

Worth saying plainly, because it decides whether anything below is worth building:

- **Display advertising inside financial software is a trust hazard.** A banner next to an AR aging
  report reads as *"this vendor is monetising my books."* The mitigation is not better creative; it
  is a hard rule that money surfaces are permanently ad-free (§5.4), enforced by a test.
- **The CPMs are small.** Contextual B2B display is roughly $10–25 CPM. At 25,000 free-tier
  pageviews/month with 40% fill and one unit on half of them, that is single-digit-hundreds of
  dollars a month. Sponsorship becomes interesting at tens of thousands of free orgs — or if the
  units are sold as **direct sponsorships** instead of impressions.
- **The strong version of the idea is a small number of named partner placements sold directly** — a
  shipping carrier on a freight broker's CRM pages, an AR-automation vendor on the Work pages — priced
  as a flat monthly fee rather than an impression auction. Same slot inventory, same code, 10–50× the
  revenue per unit, and it reads as a partnership instead of an ad.
- **What must never happen:** ads on the operator plane, on auth/2FA/payment/DSAR surfaces, inside
  exports, in email, or as interstitials — and no unit may ever be *selected* from, or *handed*, a
  masked value (it never receives a field at all, D5/D8). Any one of those and the enterprise
  conversation is over.

**Recommendation: build the mechanism generically — one shell slot plus a config list — and launch
with one direct sponsor.** Programmatic fill is a later, optional step and is not worth any
architecture until a second advertiser exists (§10).

**The falsifiers.** This ADR should be rejected, and no code written, if any of these is true:
(a) no sponsor can be signed at a flat monthly fee for one surface; (b) the business case only works
on impression CPMs; (c) the money-surface carve-out cannot be enforced by a test that fails when it
is removed; (d) a sponsor requires its own script, pixel, cookie or iframe to participate.

## 2. Decisions

### D1 — The unit is a **shell slot**, not a page component

A sponsor unit is placed by the framework once, for the whole fleet, inside `<main>`, which
`app_shell/1` owns. Pages do not place ads and cannot place them badly; a vertical inherits the
behaviour at **0 authored LOC**.

**Rejected:** a page-level component or a `use`-able behaviour each page opts into (83 adoptions,
83 chances to get it wrong, and drift on the next page); a `tenant_page/1` hook (page-owned, same
problem); a `render/1`-time decision (see D2).

**Accepted cost, named:** the shell owns `<main>`'s *edges*, not its interior, so it cannot place the
strip *after* the page's own topbar — that `.head` row is page-owned. The strip therefore renders as
the **first child of `<main>`, above the page's topbar**, on every page that serves it. That is the
price of the one seam, and it is why D9 styles the strip as a quiet band rather than a card.

### D2 — The decision is made **once, at mount**, by a hook the wrapper attaches to every wrapper page

`use Samen.Web.Tenant.Live` declares `on_mount {Samen.Web.Tenant.Sponsor, :attach}`. The hook reads
the org `TenantAuthz` has already pinned, calls `Samen.Ads.decide/1` once, and assigns
`:samen_sponsor`; `tenant_shell/2` only forwards the assign into the shell. `render/1` stays a pure
read.

**Rejected — putting it inside `TenantAuthz`'s `:require_tenant` leg.** It works, and it costs the
same zero router and zero host edits, which is exactly why it is tempting. It is still wrong:
`Samen.Web.TenantAuthz` is the tenant authentication and org-authority boundary (B-SEC / S1·S1a),
the one module where a defect is a security regression rather than a missing banner. Embedding a
marketing decision in it — even a provably inert `assign/2` — makes every future reader re-derive
that ads are not part of the auth contract, and turns "ads and auth are independent" into a comment
instead of a fact. Two things are also lost with it: that hook runs on tenant-plane **operator**
mounts too (the masked impersonation drill-ins), so the ad path would need a condition to stay off
them; and every future change to it would be reviewed as a change to the security boundary.

**Rejected — a second `{Samen.Web.Ads, :sponsor}` hook appended to each `live_session`'s list.** There
are **17** such lists in `Samen.Web.Router`, and the host pages that hand-write their own list
(driftwood `/broker`, pawchart `/clinic`) cannot be reached without editing the hosts — the
framework-first rule broken on day one.

**Rejected — `tenant_assigns/1`.** It is applied per render inside `tenant_shell/2`, so the decision
would re-run on every diff — the exact cost that retired the earlier design (D1).

**Why the module hook wins.** It is **view-scoped**, so it runs on exactly the pages that render the
shell — the 83 wrapper pages and the host pages that use the wrapper — and **never** on the operator
plane or the pre-actor auth spine, which do not use it. That exclusion is structural, not a
condition somebody can delete. `Samen.Web.TenantAuthz` is untouched byte-for-byte. And the hook is
**introspectable** — `View.__live__()[:lifecycle].mount` lists it — so the gate can assert
structurally that every wrapper page carries it (D10).

**The guard rails**, all non-negotiable:

- **It only ever assigns.** Never `{:halt, _}`, never a redirect, never a change to an existing
  assign; wrapped so that **any** raise or error assigns `nil`. Mount outcomes are byte-identical to
  today's.
- **The org is the one already pinned** (`socket.assigns[:samen_tenant_org_id]`). On a disarmed
  dev/dogfood host that leg deliberately leaves it `nil`, and the hook falls back to the same
  `Samen.Web.CurrentOrg.declared_org/3` read the disarmed leg uses for replay — no new resolution
  path, and no authority is derived from it (it selects a flag bucket and an entitlement row, and
  nothing else).
- **Both mount legs decide** — dead render and connected mount — so the first painted HTML already
  contains (or omits) the strip and there is no pop-in. That is at most **two** cheap evaluations per
  page load, each a cached flag read plus one indexed entitlement query; never one per diff.
- **`socket.view` is the surface.** The page module comes from the socket, not from params, cookies
  or the client, so the surface rule cannot be steered by a query string.
- **A page that does not use the wrapper serves nothing**, and cannot start accidentally: the
  structural assertion in D10 fails any wrapper page that loses the hook, and the permit-list names
  the only surfaces that may serve at all (D8).

### D3 — The strip is the only v0 unit; the other three are deferred with measured reasons

| Unit | Footprint | One seam at v0? | Decision |
|---|---|---|---|
| **B. Sponsor strip** inside `<main>` | 728 × 90 (≥1080px), 468 × 60 (900–1079px) | **Yes** — `app_shell/1` renders it | **Ship at v0** |
| A. Sidebar rail card | 226 × 140 | No — 83 page-owned sidebars, or a third grid column plus a mobile-drawer story | Defer until a fee pays for the column |
| C. In-content card | 300 × 250 | No — lives inside each page's `.wrap` | Defer; the strip already reaches every list page |
| D. Micro-units (empty state, footer line) | one line | No — page-owned copy and subtree | Defer; a blocked, error or first-run page is never a place to sell something |

Sizing follows the measured main-pane width (`viewport − 20 − 10 − 252 − 60`): 728 needs ≥1070px, so
`≥1080px → 728×90`, `900–1079px → 468×60`, `<900px → not rendered`. One strip per page view, list /
index / dashboard pages only — not on detail pages, not on forms.

### D4 — One config list, one decision function, no resources

About **200 lines**, one CSS block, and **six** small test files — three kernel, one mount hook, one
component, one masking trio — plus assertions added to two existing sweeps. No table, no migration, no abbrev, no catalog
entry, no Ecto schema, no Ash resource.

```elixir
# samen_core/lib/samen/ads.ex — no Ecto, no Ash, no migration
defmodule Samen.Ads do
  defmodule Sponsor do
    @enforce_keys [:id, :name, :headline, :body, :href, :surface]
    defstruct @enforce_keys ++ [label: "Sponsored"]
  end

  @doc "Decide ONCE, at mount/3. Returns %Sponsor{} | nil. Never raises."
  def decide(%{mount: mount, org_id: org_id, view: view}) do
    with {:ok, true} <- enabled?(mount, org_id),
         true <- Samen.Ads.Surfaces.allowed?(view) do
      pick(view, org_id)
    else
      _ -> nil
    end
  end

  # The flag (ADR-020, fail-safe OFF) AND the existing entitlement (fail-closed).
  # An unverifiable ad-free answer is NOT "serve anyway" — it is nil.
  def enabled?(mount, org_id)

  # Pure: the fixed sponsor for a surface, or nil.
  def pick(surface, org_id)
end
```

The `samen_web` half is the hook (`Samen.Web.Tenant.Sponsor`, one function) and the markup
(`Samen.UI.AdSlot`); `Samen.Ads` stays Phoenix-free, like `Samen.FeatureFlags`.

The host supplies only configuration: the sponsor list (one entry per surface, each naming its
surface module) and the module of its materialized Billing `Entitlement` resource. The repo, the
mount and the org come from the socket. `samenerp` adopts at 0 authored LOC.

### D5 — PII-impossible by construction, not by validation

`pick/2` takes `{surface, org_id}` and **nothing else**. No function in the design accepts an
attribute name, an industry, a seat count or a behaviour, so "target the invoice email" is not a
refused request — it is an unrepresentable one.

**Rejected:** the earlier write-time `NonPiiTargeting` allowlist (ADR-034) over a `Targeting`
resource. Validating a targeting rule is strictly weaker than having no targeting API to validate,
and it costs a resource, a review gate and a class of bug that only exists because the API exists.

### D6 — Fail-honest: nothing rendered rather than something faked

No sponsor configured, flag OFF, flag engine error, unknown surface, denied surface, `:ad_free` plan,
entitlement error, or — importantly — **an ad-free answer that cannot be verified** (no entitlement
resource configured, no repo) ⇒ `nil` ⇒ the strip renders **nothing**: no reserved box, no
placeholder, no layout shift, no "last known ad". A missing ad can never break or move a page.

That last clause is a deliberate asymmetry: the ad-free check protects a **paid** customer's trust,
so its absence disables the strip rather than opening it.

### D7 — The kill switch is ADR-020's flag, default OFF, and it needs no row to be OFF

`ads.server_enabled` is evaluated through `Samen.FeatureFlags.evaluate/2`. An unknown flag and a
cache error both return `off` — so the feature is **OFF before anyone creates a flag row**, on every
host, with no seeding and no migration. Turning it on is an operator act on an existing, audited
surface.

Per-org ad-free reuses `Samen.Scopes.Billing.Entitlement.entitled?(org_id, :ad_free, resource,
repo: repo)`; only `{:ok, true}` suppresses the strip, and there is no second entitlement resource.

### D8 — The surface rule is a **permit-list** with a deny-list backstop, and both are tested

The sponsor config names the exact surface modules that may serve — so a page that is not named
renders nothing, and **a new page cannot opt itself in**. `Surfaces.allowed?/1` then refuses any
module matching a denied namespace, so a mistaken config entry is still refused:

- `Samen.Web.Billing.*` (7 wrapper pages), `Samen.Web.Erp.*` (12), `Samen.Web.Finance.*` (4),
  `Samen.Web.Banking.*` (3) — money and legal;
- `Samen.Web.Settings.*` (7) — settings, security/2FA, invitations, reveal approvals;
- `Samen.Web.Auth.*` (1 wrapper page), `Samen.Web.Onboarding.*` (1), `Samen.Web.Tenant.*` (2) —
  the auth spine, the first-run wizard and the tenant analytics/chrome;
- `Samen.Web.GrantPersonnel.*` (2), `Samen.Web.Csv.*` (1) — personnel reporting and import/export;
- `Samen.Web.Notifications.*` (2), `Samen.Web.Chat.*` (2), `Samen.Web.AI.*` (7) — the trust inbox
  and the assistant/agent transcripts;
- `Samen.Web.Notes.*` (3) — block pages can carry vaulted 🔒 block text.

**54 of the 83** wrapper pages are excluded by namespace; **29** remain (CRM 10, Marketing 6, Work 5,
Support 3, Files 2, Search 1, Automation 1, Flags 1), from which the config names its one v0 surface.

Two things are excluded **by construction and need no entry**: the **operator plane** never uses the
tenant wrapper (`Samen.Web.Operator.Authz`, its own chrome), and the **pre-actor auth pages** render
their own centred chrome. The **exports** (CSV, PDF, print, `.ics`) are controllers, not
`live_session`s — they never render the shell at all.

**What is *not* enforced: co-location.** Nothing in the design walks a rendered page looking for a
`%Masked{}` value — `Surfaces.allowed?/1` is a module-prefix predicate, `app_shell` inspects no
field, and there is no DOM assertion anywhere. A strip can therefore render on a permitted page
whose main table also prints `••••`; the CRM contacts page is exactly that case, and D10's masking
proof asserts on the argument handed to `decide/1`, never on the layout. The guarantee this record
actually makes is narrower and stronger: **a masked value can never reach the decision** (`pick/2`
is handed `{surface, org_id}` and nothing else), reinforced by denying wholesale the namespaces where
masks concentrate — money, privacy and personnel. Anyone who wants the stronger co-location rule
needs a page-level masking signal and a `%Masked{}` inspection, which is a different design and
deliberately not this one.

This is a correction of the design record's earlier wording: a *deny*-list alone would let a new
page serve a sponsor by default, which is the opposite of the stated intent ("a future page cannot opt
itself in"). The permit-list is the rule that makes that sentence true; the deny-list is the belt.

### D9 — Markup is first-party, zero-JS, and carries no tracking

`Samen.UI.AdSlot` renders a plain `<a rel="sponsored noopener noreferrer">` with a visible
`Sponsored` label and a zero-JS `Why this?` `<details>` in the existing `.note-help` idiom. No
iframe, no `<script src>`, no pixel, no cookie, no impression stored anywhere — the creative is
markup *we* ship from our own origin (ADR-032: no cross-border ad request at all), never an asset a
sponsor uploads. A config test refuses any sponsor whose fields carry `<script`, `<iframe`, an `http`
`src`, an `onclick`, or an `href` outside the host allowlist. One CSS block in `samen_ui.css`, tokens
only; a quiet band rather than a card, because of D1's position.

### D10 — The gate is the existing sweep, not a new `mix` task

`tenant_shell_coverage_test.exs` gains three assertions: **every** wrapper page in a denied namespace
fails `Surfaces.allowed?/1`; the shipped sponsor config names only surfaces the permit-list admits;
and **every** wrapper page's `__live__()[:lifecycle].mount` carries
`{Samen.Web.Tenant.Sponsor, :attach}`, so the slot cannot be silently un-hooked for a page. The sweep already enumerates the mounted set from the route tables, so a page added later is
covered the moment it exists. Six sabotage patches (`442–447` in `scripts/sabotages/`) refute those three assertions — the flag check
returning `true` while the flag is OFF; `enabled?/2` returning `true` for an `:ad_free` plan;
`allowed?/1` admitting `Samen.Web.Billing.InvoicesLive`; `AdSlot` rendering a placeholder when the
sponsor is `nil`; `pick/2` gaining a third argument that reads a tenant attribute; and the wrapper's
`__using__` dropping the `on_mount` declaration.

Each further gate ships its own twin as well, so **ten** patches (`442–451`) back the whole design:
`448` accepts a creative carrying `<script`, `<iframe` or an `http` URL (the config-safety test),
`449` drops the strip's `@media` breakpoints (the CSS assertions in `responsive_test.exs`), `450`
hands the decision a resolved field instead of `{surface, org_id}` (the masking trio's red path),
and `451` names a sponsor in the **shipped** `config/config.exs`, so the library a host inherits can
serve (the dark-launch gate). Six refute the sweep; four refute the gates the sweep does not cover.
A gate without a twin is not a gate.

The masking trio runs on the strip's first consuming surface — a **CRM contacts** page, not Billing,
because money surfaces are ad-free and therefore cannot be the ad surface. The red path asserts on
the argument handed to `decide/1` (no `vt_*` token, no plaintext), not on the DOM.

### D11 — Nothing is measured, and that is the honest v0

No impression counts, no click accounting, no delivery reconciliation, no operator reporting page, no
redirect endpoint. One sponsor per surface, changed by deploy. Nothing here is billable per unit, so
nothing here pretends to be.

**Rejected: the four-resource design** (`Campaign` / `Creative` / `Placement` / `Selection`, a
`Provider` behaviour with `Null`/`House`, separate `Entitlement` and `Suppression` resources, phases
0–5). Retired for three reasons, each of which survives any future version: a table lookup or
provider call on the shell path would run on **every diff**; four resources cost roughly 6–8× the
code for a business with one advertiser; and validating a targeting rule is strictly weaker than
having no targeting API to validate.

### D12 — Three triggers — and only three — force the machinery back

(a) A **second** paying advertiser on the same surface. (b) Anyone wanting to be **invoiced on
impressions**. (c) An audit requirement for per-creative delivery records. When one lands, add
`Campaign` + `Creative` **behind the unchanged `decide/1` and `:samen_sponsor` assign**: the seam is
the function and the assign, so the data model can grow underneath without touching 83 pages, the
CSS, or a single vertical.

## Consequences

- **The framework carries the feature and every host inherits it.** A vertical that mounts the
  framework's tenant routes gets the slot, the hook and the CSS for free; it supplies a sponsor
  config or gets nothing.
- **The security boundary is untouched.** `Samen.Web.TenantAuthz` does not change at all — an empty
  diff on it is the whole argument — so ads cannot interact with, or be blamed for, an auth outcome.
  The framework diff is one line in the wrapper's `__using__`, one hook module, one component and one
  CSS block, and the hook is view-scoped: the operator plane and the auth spine are excluded by not
  using the wrapper, not by a condition that can rot.
- **Ad-free is only as strong as the host's Billing mount.** A host without a materialized
  `Entitlement` resource serves no ads at all (D6) — truthful, and worth knowing before a
  Billing-less host asks why it sees none.
- **New pages are ad-free until named.** That is the permit-list's cost: growth in ad inventory is a
  config line, deliberately, not an accident.
- **The first paint costs two evaluations.** Cheap and bounded, but it is a real cost on the mount
  path, and it must not grow into a query without a measurement attached.
- **No revenue mechanism is created.** The product can now carry a sponsor; it cannot yet bill one.
  That gap is intentional and is D12(a)/(b).

## Out of scope (binding honesty list)

1. Programmatic fill, an exchange, header bidding or any third-party tag.
2. Any targeting API — industry, size, seats, behaviour, geography, plan.
3. Rotation, frequency capping, flight dates, or more than one creative per surface.
4. Per-impression or per-click measurement, invoicing, or delivery reconciliation.
5. A self-serve advertiser surface, approval workflow, rate cards, or creative A/B.
6. Ads on the operator plane, the auth spine, money/legal surfaces, exports or email — at any tier,
   in any future version. **Masked values are excluded at the input, not the DOM**: no rule here
   inspects a page for `%Masked{}` (D8), so a permitted page that also renders `••••` may show a
   strip, and the enforced property is that the decision is never handed a field.
7. The rail, the in-content card and the micro-units until the third-column work is paid for.
8. Ads in a white-label or enterprise deployment: the paid tiers are ad-free structurally, and the
   *serving* is removable by config — `ads.server_enabled` OFF, or no sponsor named for the surface,
   and `AdSlot` emits no markup and reserves no space. The **slot itself is code**: it is one line in
   `app_shell/1`, present in every deployment that renders that shell. A host that wants it
   physically absent edits its own fork's shell; the enterprise answer is the ad-free structure, not
   a deleted slot.

## Dark launch (step 7)

The build ends with the mechanism **present and inert**, which is a state that has to be provable
rather than promised. Three things make it dark, and none of them is a code path:

1. **No flag row.** `ads.server_enabled` is an ADR-020 flag row; its absence is what means OFF
   (`Samen.FeatureFlags.evaluate/2` answers `off` for an unknown flag and for a cache error), so
   no host should create the row as part of a deploy. Nothing is seeded and no migration exists.
2. **No named surface.** The library's `config/config.exs` ships `sponsors: %{}`, and only a
   surface named there may serve — a host opts in one surface with one config entry.
3. **No entitlement resource.** `entitlement: nil` means ad-free cannot be *proven*, and D6 makes
   the unverifiable answer OFF. A host that wants the strip wires its own Billing `Entitlement`
   resource (or a `check: fn org_id, :ad_free -> ... end`) at the same time it names a surface.

The gate is `samen_web/test/samen/web/ads_dark_launch_test.exs`. It reads the **shipped**
`config/config.exs` — not `Application.get_env/2`, because `config/test.exs` names a surface and a
creative so the other five ads gates have something to serve — evaluates that declaration, and
asserts (a) the permit-list is empty and the entitlement is `nil`, and (b) with that declaration
applied, a decision whose flag is **ON** still serves nothing on the CRM surface. `451 / ADS-10`
refutes it by naming a sponsor in the shipped config; a flipped flag alone cannot make it pass,
which is the property that matters.

**Switching it on** is therefore two deliberate operator acts, in this order, on the host that
wants it: name exactly one surface (and its entitlement source) in that host's config, then create
`ads.server_enabled` for the orgs/tiers that should see it. **Switching it off** is the flag row
turned off — a data change, not a deploy, and it can precede the sponsor entry's removal. Neither
act measures anything, and neither creates a revenue mechanism: the unit is one fixed creative per
surface, changed by deploy (D11).

**Switched on — samenerp (2026-12-11).** The first host to take both acts is samenerp: its
`config/config.exs` names `Samen.Web.CRM.ContactsLive` with `Samenerp.Billing.Entitlement`, its
`Samen.FeatureFlags.Cache` seam is wired to `Samenerp.Primitives.FeatureFlag`, and its
`ads.server_enabled` row (rollout 100, stage `ga`, no target rules) has been enabled since
2026-12-11. On that host the cache reads the row, evaluation answers ON for every org, and
`Samen.Ads.decide/1` returns the `samen-house` sponsor for the CRM contacts surface, so the strip
serves there to a signed-in session. The library default above is unchanged: this is a host act,
not a library change.

**What the dark launch deliberately does not prove:** that a sponsor is signed (§1(a)), that the
CPMs work (§1(b)), or that anyone will look at the strip. Those are business facts, not gates, and
this record's recommendation stands on them.

## References

- `samen_web/lib/samen/web/tenant/live.ex` — the injected `render/1` and `tenant_shell/2` (the seam).
- `samen_web/lib/samen/ui/shell.ex` — `app_shell/1`, its two slots and `<main class="main">`.
- `samen_web/lib/samen/web/tenant/live.ex` — `__using__`, where the wrapper declares the sponsor
  hook (D2).
- `samen_web/lib/samen/web/tenant_authz.ex` — the org pin the hook consumes; unchanged by this ADR.
- `Phoenix.LiveView.on_mount/1` (LV 1.2.12) and `Phoenix.LiveView.Static`'s `on_mount ++ lifecycle.mount`
  — view hooks run after the `live_session`'s, which is why the org is already pinned.
- `samen_web/lib/samen/web/router.ex` — the 17 tenant `live_session`s that carry it.
- `samen_web/test/samen/web/tenant_shell_coverage_test.exs` — the sweep the gate extends (D10).
- `samen_core/lib/samen/feature_flags.ex` — `evaluate/2` and its fail-safe OFF (ADR-020).
- `samen_core/lib/samen/scopes/billing/entitlement.ex` — `entitled?/4`, fail-closed (D7).
- `samen_web/priv/static/assets/samen_ui.css` — the `.app` grid and the breakpoints (D3).
- ADR-056 — the file-ahead-of-the-build status precedent this record follows.
