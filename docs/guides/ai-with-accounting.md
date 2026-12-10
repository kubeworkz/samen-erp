# Using the AI with accounting — a tenant how-to

> **What this is.** A tenant-facing walkthrough of the `Samen.AI` plane (ADR-043) and the
> ADR-047 agent loop as they sit next to the Finance mount (`/erp/*`, `/close`, `/board`,
> `/grants`, `/banking` in `samenerp`). It is **not** a promise of finance-specific AI: no
> invoice-reading assistant, no auto-posting, no "explain this journal entry" button ships
> today (see [What is NOT shipped](#what-is-not-shipped--do-not-promise-it)). What ships is a
> generic AI kit the tenant can point at accounting *text* and *records* under the same
> masking, org-scope and approval rules as everything else.
>
> **Host prerequisite.** Every `/ai/*` surface below is mounted in `samenerp` by ONE
> `samen_ai_routes(:ai, Samenerp.Crm, repo: ..., labels: ...)` call
> (`samenerp/lib/samenerp_web/router.ex:551`). The MCP endpoint is a SEPARATE mount that
> `samenerp` does not wire (its table row says so). But **no host in this repo wires an AI
> provider** (`config :samen_core, Samen.AI, provider: {Mod, cfg}` is absent from
> `samenerp`/`demo`/`driftwood`/`pawchart`), so outside `:test` every verb, assistant turn and
> draft returns `{:error, :not_configured}` and each surface renders
> `Samen.AI.configuration_hint/0`. The scenarios below are what a tenant gets after the host
> adds that one line — and in `:test` they already run against the deterministic
> `Samen.AI.Provider.Fake` (banner: **SIMULATED**). See
> [ai-quickstart.md](ai-quickstart.md) for the wiring step and the keyless/live lanes.

## Where a tenant finds it

| Route | Surface | What it does with accounting data |
|---|---|---|
| `/ai` | Verbs (`Samen.Web.AI.VerbsLive`) | Runs one of six verbs — **summarize, extract, classify, generate, recommend, analyze** — over text the user pastes or types. No DB read, no write. |
| `/ai/search` | Semantic search (`SearchLive`) | Org-scoped pgvector search. Only fields a resource *declares* embeddable are in the index, so today this is conversation titles/CMS content, **not** invoices or journals (no finance resource declares `embeddable`). |
| `/ai/assistant` | Assistant chat (`AssistantLive`) | Named assistant (the General default + up to three org-defined ones), each with a **tool allowlist** drawn from `search_records`, `fetch_record`, `assign_record_owner`. Reads the org's own records; a write becomes an approval. |
| `/ai/agents` · `/ai/agents/:id` | Agent runs (`AgentLive`) | Run list and detail: bounded turn log, cancel, and the approve/reject card for a run parked `:awaiting_approval`. |
| `/ai/analytics` | *(not mounted here)* | The ask-box narrates the cross-tenant token-blind *aggregate* plane and `Samen.AI.Analytics.ask/4` answers a platform/operator caller only, so the tenant kit does not mount it — samenerp's one working ask-box is the operator page `/operator/analytics`, grounded by the `:analytics_ask_resource` label (`Samenerp.Aggregate.RecordCountBySegment`). |
| MCP endpoint (`Samen.Web.AI.McpPlug`) | External agents | A token-gated, **read-or-propose** window: `browse`, `search`, `drafts`, `action_proposals`. Never a write path. **Not mounted in `samenerp`** — `samen_mcp_route/1` needs an `:actor_resolver` and only `pawchart` wires one today — so this is the shape an accounting host gets after it mounts the route itself. |
| `/ai/crm`, `/ai/support` | CRM / support drafts | `/ai/crm` grounds on the host's CRM Company (`ai_crm_resource`); `/ai/support` drafts a support reply and persists it through the `ai_support_reply` approval kind. Useful next to accounting, not part of it. |

## The three rules that shape every scenario

1. **Reads are masked, and no grant unlocks AI egress.** A vault-routed (🔒) field reaches a
   provider as `%Samen.Masked{}` → `••••`; a `vt_*` token anywhere in the payload is refused
   `{:error, :pii_egress_refused}`. The chokepoint's grant opt-in (`\`grant_egress?/2\``, private)
   is false for every non-`:complete` kind, so even a live reveal grant cannot put plaintext in
   an MCP response, a vector or a log.
2. **No AI write executes.** `assign_record_owner` opens an E3 approval and the run parks
   `:awaiting_approval`; a **different** human approves on `/ai/agents/:id`, and only then does
   the action run — as the *approver's* actor (`self_approval` is refused). MCP's
   `action_proposals` works the same way: it opens an approval and never executes.
3. **Fail-honest, never a confident fake.** Unwired provider ⇒ `{:error, :not_configured}`
   plus the config hint; keyless runs are labelled `simulated: true`; the shared-allowance
   ceiling is its own error (`:platform_allowance_exhausted` → "shared allowance reached"),
   never a silent downgrade.

## Sample scenarios

Each is a real flow over the shipped surfaces. Prompts are the tenant's words, not an API.

### S1 — "Summarize this collections email before I reply"

**Who/where:** AR clerk · `/ai` (verb: *summarize*) · then `/erp` for the actual dunning.
**They do:** paste the customer's email into the verbs box and pick *summarize*.
**Comes back:** a short neutral paraphrase with the ask, the amount claimed and the deadline —
labelled **SIMULATED** when the keyless lane is what answered.
**What it does not do:** it does not fetch the customer record, does not change invoice status
and does not send anything. Reply and dunning still go through `/erp` and the collections
surface.
**What the chokepoint catches, and what it does not:** a raw `vt_*` vault token anywhere in the
payload — the minted `vt_` + 32-hex shape, or a `vt_` standing on its own — or any non-bounded
shape, is refused `{:error, :pii_egress_refused}`, never laundered into a prompt. Typed free
text is NOT scanned for PII: it is the user's own keystroke, and a string that is not a token
passes (`chokepoint.ex`, §3.2 step 3 / §7.2's operator-responsibility boundary). Schema *names*
are not tokens either — the grounding the model receives is full of columns like
`evt_archived_at`, which the scrub reads as the name it is, not as a vault id. So do not paste a card number or bank account into the box — the kit is not a PAN
detector; paste the customer's *words* and keep the account details in `/erp`.

### S2 — "Pull the fields out of this remittance advice"

**Who/where:** AP clerk · `/ai` (verb: *extract*).
**They do:** paste the advice text and (optionally) name the fields in the verbs form.
**Comes back:** a labelled draft of the fields (payer, reference, amount, date). The clerk then
keys or imports it in the AP inbox at `/erp`; the AI produced text, not a posted receipt.
**Why this shape:** posting moves money and is guarded (`Samen.Scopes.Finance.ReceiptPosting`,
`ArReceiptGuard`, `PostGuard`). No AI surface is on that path, by design.

### S3 — "Sort these 20 expense narratives"

**Who/where:** controller · `/ai` (verb: *classify*, with `labels` params, e.g.
`travel, software, professional fees, other`).
**They do:** paste the narratives, set the label list, run.
**Comes back:** each narrative with a proposed label — a *proposal* the controller reviews, then
posts through the normal expense flow.
**Refusal worth knowing:** a narrative carrying a `vt_` sentinel (someone pasted a raw vault
token) is refused `:pii_egress_refused`, not sent.

### S4 — "What is the status of this AP invoice, and why is it so old?"

**Who/where:** finance lead · `/ai/assistant`, with an assistant that declares
`fetch_record`.
**They do:** open the document on `/erp`, copy its UUID from the URL, and ask the assistant,
quoting both the id and the resource module name: `Samenerp.Erp.ApInvoice` for an AP
document, `Samenerp.Billing.Invoice` for a customer invoice (the `eri` Billing mount).
**Comes back:** the record projected to catalog-declared, condition-eligible fields — status,
dates, amounts, currency — with vault-routed fields (any 🔒 column) shown as `••••`. A
plaintext-PII freeform field is not in the projection at all (mask-by-omission). The model is
instructed never to guess a masked value and never to ask for one.
**If they ask it to assign an owner:** the tool does not run during the turn. The turn opens a
write proposal, the run parks `:awaiting_approval`, and the card appears on `/ai/agents/:id`.
Whoever clicks approve must be a real member of the org **and not the requester**. Be honest
about the ceiling, though: `assign_record_owner` writes the fixed `owner_id` column, and no
accounting resource declares a public writable one (the shipped ones are Work tasks,
Automation workflows, Calendar events, Views and Docs). So an approval on an invoice still
ends in the action's own bounded refusal, `:no_owner_attribute` — there is no owner column to
write. The approval flow is real; its accounting side is not wired.
**Discovery limit:** `search_records`' semantic arm needs declared embeddable fields and its
full-text arm needs host wiring (`config :samen_core, Samen.Automation.Actions.SearchRecords,
search: [...]`); neither is true for finance resources today, so the assistant will report
it could not search rather than inventing hits. Pasting the id is the reliable path.

### S5 — "Write the month-end commentary from the close checklist"

**Who/where:** controller · `/ai` (verb: *analyze*, then *summarize*).
**They do:** open `/close`, copy the checklist phases and the figures from `/board`
(P&L / balance sheet / cash flow / variance), paste them, and ask for a commentary draft.
**Comes back:** prose the controller edits and pastes into the board pack. The numbers came from
`/close` and `/board` — not from the model, and not from a database read the AI performed.
**Why:** tenant finance reports are not wired to any AI read surface. The one AI analytics
ask-box (`Samen.AI.Analytics.ask/4`, over the cross-tenant aggregate projection
`Samenerp.Aggregate.RecordCountBySegment`) is operator-plane only — the tenant kit does not
mount it at all; it lives on `/operator/analytics` for an authenticated operator. Asking the
assistant for "our AR aging" is refused, not answered.

### S6 — "Let our external agent look at the books (read-only)"

**Who/where:** integration owner · the host's MCP endpoint, with a per-operator bearer token.
**Host prerequisite:** `samen_mcp_route/1` refuses to compile without an `:actor_resolver`
(your own token → `%Samen.Scope{}` lookup), and `samenerp` does not mount it — `pawchart` is
the only host that does. So this scenario starts with the integration owner adding that one
router line to the accounting host.
**They do:** point an MCP client at the endpoint and let it call `browse` (no `resource` →
runtime catalog; with `resource` → org-scoped records, 🔒 fields masked), `search`, `drafts`,
and `action_proposals`.
**Comes back:** masked records, drafts, and — for anything mutating — a request for human
approval carrying the record's object-ref. The proposal alone changes nothing.
**Non-negotiables:** org-scoping is applied from the token's scope (`{:error, :no_org}` when
absent), and no grant ever unmasks MCP output.

### S7 — The refusals a tenant will hit (and should see honestly)

| They ask | What happens | Why |
|---|---|---|
| "Show me the vendor's bank account number" | `••••` | Vault-routed field, masked on the AI plane. |
| "Fetch org B's invoice" | `{:error, :record_not_found}` / `:not_authorized` | Org scope runs as the actor; a foreign record does not exist. |
| "Post this journal entry" | no such tool | The only write tool is `assign_record_owner`, and it is approval-gated. |
| "What's our AR aging?" (to the assistant) | no tool for it; `Samen.AI.Analytics.ask/4` refuses a tenant caller `{:error, :unauthorized}` | The aggregate read is cross-tenant, so it needs an operator/platform caller — and the tenant kit does not even mount `/ai/analytics` (the operator page does). |
| "Search our invoices" | honest "could not search" | No finance resource declares `embeddable`; full-text arm unwired. |
| Anything, before the host wires a provider | `{:error, :not_configured}` + config hint | ADR-014 fail-honest contract. |

## What is NOT shipped — do not promise it

- **No finance-grounded helper.** The CRM surface has grounded helpers
  (`summarize_timeline`, `classify_inbound`, `recommend_next_step`, `draft_sequence`); finance
  has no equivalent, and no "ask about this invoice" affordance on `/erp`.
- **No auto-posting, no journal creation, no reconciliation by agent.** Every finance posting
  action remains a governed action reached from the UI or an approval, never from the model.
- **No statement/OCR through the AI plane.** Invoice capture is its own adapter seam
  (`Samen.Scopes.Finance.InvoiceOcr` / `google_vision.ex`), independent of `Samen.AI`.
- **No semantic search over invoices/journals** until a finance resource declares
  `embeddable: [...]` (a 🔒 field can never be declared — it fails the build:
  `Samen.Verifiers.EmbeddableNoPii`).
- **No usage/prompt ledger.** Nothing writes `PromptLog` rows yet, so "AI usage" cannot be
  reported per tenant from the app (see `docs/ai-integration.md`).
- **No streaming, no live progress** on a run page in v1 (ADR-047 §9#5).

## Cost and keys, in tenant terms

- The host may fund a **shared platform token** (`HF_PLATFORM_TOKEN` /
  `SAMEN_HF_PLATFORM_TOKEN`, read in `samenerp/config/runtime.exs`). It is metered **per
  tenant** — default **100 calls per 24h window** (`Samen.AI.PlatformAllowance`, one row per
  org in `aia_platform_allowance`; samenerp overrides the default from
  `HF_PLATFORM_ALLOWANCE_PER_TENANT` / `SAMEN_HF_PLATFORM_ALLOWANCE_PER_TENANT`) — so one
  pre-BYOK org cannot drain the account. Over the ceiling the surfaces say "shared allowance
  reached" (`:platform_allowance_exhausted`), never a quiet downgrade.
- A tenant's **own key outranks** the shared token.
- The shared token only does anything once the host wires a provider adapter; the token alone
  is not enough.

## Where the code lives

| Concern | Module |
|---|---|
| Kernel + provider resolution | `samen_core/lib/samen/ai.ex` |
| Masking / egress chokepoint | `samen_core/lib/samen/ai/chokepoint.ex` |
| Six verbs | `samen_core/lib/samen/ai/verbs.ex` (+ `verbs/*.ex`) |
| Semantic search | `samen_core/lib/samen/ai/embeddings.ex` |
| Agent loop, turns, budgets | `samen_core/lib/samen/ai/agent.ex`, `agent/*.ex` |
| Tool surfaces (`:tenant`, `:mcp`, …) | `samen_core/lib/samen/ai/tool_surface.ex` |
| Tenant read/propose tools | `samen_core/lib/samen/automation/actions/{search_records,fetch_record,assign_record_owner}.ex` |
| MCP engine | `samen_core/lib/samen/ai/mcp.ex` (+ `samen_web/lib/samen/web/ai/mcp_plug.ex`) |
| UI kit + context seam | `samen_web/lib/samen/web/ai/{server,components}.ex`, `ai/*_live.ex` |
| Route table | `samen_web/lib/samen/web/router.ex` (`__routes__(:ai, path)`) |
