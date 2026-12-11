# Gate-Failure Index

*Error message → which verifier fired → what it means → the fix* (WS-D D9 / AC-G10-4), for
every `samen.verify.*` verifier plus the gate's drift check. Every quoted error string below
is lifted from the verifier's source, and `samen_core/test/doc_recipes_test.exs` asserts (a)
every `samen_core/lib/mix/tasks/samen.verify.*.ex` task has an entry here and (b) each
quoted load-bearing string still exists in the cited source — the index cannot drift from
what the gate actually prints.

**The shared failure shape.** Sixteen of the seventeen verifiers report through
`Samen.Verifier.halt_if_violations/2` (`samen_core/lib/samen/verifier.ex`) and exit
non-zero via `:erlang.halt(1)`:

```text
FAIL: <task name> found N violation(s):
  • <violation>
```

On success each prints `<task name>: OK — no violations found.` Step numbers below are the
generated app's 18-step `ci.sh` (emitted by `mix samen.gen.app`); Driftwood's 20-step and
PawChart's 17-step gates run the same tiers in the same order.

---

## Step 1b — `schema.dict.json` drift check

**Error** (from the emitted `ci.sh`, `samen_core/lib/samen/gen/templates.ex`):

```text
FAILED: schema.dict.json is stale — run 'mix samen.catalog.dump --output schema.dict.json' and commit.
```

**Meaning:** the committed schema dictionary no longer matches what `mix samen.catalog.dump`
regenerates from the live catalog — you changed a resource/migration without re-baselining.
**Fix:**

```bash
mix samen.catalog.dump --output schema.dict.json
```

and commit the result. (If you did NOT intend a schema change, the diff printed under the
failure shows what drifted — revert that instead.)

---

## Step 2 — `mix samen.verify.catalog_parity`

**Errors** (`samen_core/lib/mix/tasks/samen.verify.catalog_parity.ex`):

```text
uncatalogued column: <table>.<column>
orphan fld_field row: <table>.<column>
ghost table: <table> (resource <Module> not in tam_table)
```

**Meaning:** the physical DB and the `tam_table`/`fld_field` catalog disagree — a migration
created a table/column without `catalog_sync`, or a catalog row outlived its DDL.
**Fix:** every migration must `use Samen.Migration`, end `up/0` with
`catalog_sync(@resources)` and start `down/0` with `catalog_sync_down(@resources)` — the
catalog writes ride the same transaction as the DDL (scope-authoring guide §8). For an
orphan row, remove it via the migration's down/`catalog_sync` pair, not by hand-editing.

---

## Step 3 — `mix samen.verify.prefixes`

**Errors** (`samen_core/lib/mix/tasks/samen.verify.prefixes.ex`):

```text
unprefixed column: <table>.<column> [expected prefix: <abbrev>_, resource: <Module>]
unprefixed fld_field row: <table>.<column> [expected prefix: <abbrev>_]
```

**Meaning:** a physical column (or its catalog row) does not carry the resource's reserved
3-letter abbrev prefix — the global column-naming invariant that makes every storage name
self-identifying.
**Fix:** name the column `<abbrev>_<name>` in the migration (scalar vault fields:
`pii_<abbrev>_<name>`). The abbrev is the one reserved for this resource in
`samen_core/priv/abbrev_registry.json`; `mix samen.gen.resource` gets this right by
construction.

---

## Step 4 — `mix samen.verify.pii_reads`

**Errors** (`samen_core/lib/samen/pii_reads/harness.ex`):

```text
PII LEAK  <file>:<line>  <sink>(...) <- :<pii_field>  [outside :reveal, <Module>]
PARSE ERR <file>:<line>  <message>
```

and the fail-closed refusal (`samen_core/lib/mix/tasks/samen.verify.pii_reads.ex`):

```text
FAIL: samen.verify.pii_reads refusing to run against an EMPTY PII registry (0 PII attributes discovered).
```

**Meaning:** source code passes a PII-declared attribute to a sink call (`Logger`,
telemetry, inspect-into-string, …) outside a declared `:reveal` action — a plaintext leak
path. `LAUNDERED …` lines are advisories only (never fail). The empty-registry refusal
means no PII resources were discovered at all — a vacuous check would pass every leak, so it
refuses instead of printing a misleading OK.
**Fix:** route the value through the resource's declared `reveal` action (under a grant), or
stop sinking it — log the bounded ID/token, not the field. For the refusal: configure
`ash_domains` so your PII resources are discoverable.

---

## Step 5 — `mix samen.verify.pii_classify`

**Error** (`samen_core/lib/samen/pii_classify.ex`):

```text
likely-PII column: <table>.<column> (<Module>, logical :<name>, type: :string) — <reasons>
```

**Meaning:** a NEW column (absent from the committed `schema.dict.json` baseline) is
plain-typed but its logical name matches the PII heuristic token-list
(email/ssn/dob/phone/name-ish/…) — you probably forgot the `pii do` vault declaration.
**Fix:** either vault it (cookbook Recipe 5: `pii_attribute` + `pii_<abbrev>_` column) or,
if it is genuinely not PII, register a reviewed `non_pii!` exemption. Then re-baseline with
`mix samen.catalog.dump`.

---

## Step 6 — `mix samen.verify.no_plaintext_pii`

**Errors** — violations print as `[<tier>] <subject> — <detail>` per surface tier
(`domain_rows`, `aud_event`, `audit_chain`, `trace_sink`, `oban_jobs`, `rollup`, `catalog`,
`log_telemetry`, `vault_declarations`; `samen_core/lib/samen/no_plaintext_pii/tier.ex`),
e.g. a domain row holding plaintext where a `vt_*` token must be. Registered exemptions
print as `[<tier>] EXEMPT (non_pii!): …` and do not fail. Mode misuse fails with
(`samen_core/lib/mix/tasks/samen.verify.no_plaintext_pii.ex`):

```text
samen.verify.no_plaintext_pii post-shred mode requires `--tiers all` (got ...).
```

**Meaning:** the at-rest oracle found plaintext PII on a surface that must carry only
tokens/bounded values — a write bypassed the `Samen.Vault.Change` chokepoint (raw SQL, a
seed not going through `Samen.Factory`, an un-vaulted 🔒 field). A tier that cannot
introspect its surface reports a violation too (never a silent pass).
**Fix:** write through the resource action path (the vault chokepoint) — for seeds, use the
`Samen.Factory.create!/3` idiom the generated `Seeds` module uses. If the flagged column is
truly non-PII, register `non_pii!` (exempt-but-listed). In post-shred (game-day) mode,
always pass `--tiers all` — a partial post-shred scan is not supported, fail-closed.

---

## Step 7 — `mix samen.verify.migrations`

**Errors** (`samen_core/lib/samen/migration/down_check.ex`):

```text
<Module> (v<version>): down/0 FAILED — <exception>. Every :expand migration must ship a tested, reversible down/0 (doc §runs 2b).
<Module> (v<version>): rolling down to v<n-1> did not roll back this expand (rolled ...) — check migration ordering / down/0.
<Module> (v<version>): re-apply after down did not re-run this migration (re-applied ...) — down/0 is not a clean round trip.
```

plus config failures: `migrations path does not exist: <path>` and
`no repo: pass --repo or set config :samen_core, :verify_repo`.
**Meaning:** an `:expand`-phase migration's `down/0` is missing, raises, or is not a clean
down→up round trip when exercised in a throwaway scratch DB (`<db>_downcheck_<rand>`).
`:contract`-phase migrations are covered by PITR, not `down/0`, and are skipped.
**Fix:** write the real reverse DDL in `down/0` (including `catalog_sync_down`), and keep
expand migrations additive so the reverse is possible. Never mark an expand migration
`:contract` just to dodge the check.

**`--min-expand` floor (OPT-IN, per-gate):**

```text
--min-expand <N> declared but found only <count> :expand migration(s) under <path> (observed <count>, floor <N>).
```

**Meaning:** the gate declared `mix samen.verify.migrations --min-expand N` and the
discovered `:expand`-phase migration count fell below `N` — e.g. an app's one known expand
migration lost its `phase: :expand` tag (the tag makes it disappear from discovery, not
just from the down/0 exercise). This is OPT-IN: a gate that passes no `--min-expand` keeps
today's behaviour byte-for-byte, including a count of 0 staying green.
**Fix:** restore the `phase: :expand` tag on the migration that should carry it, or lower
the declared floor if the app's expand-migration count has legitimately changed.

---

## Step 8 — `mix samen.verify.sink_schema`

**Errors** (`samen_core/lib/samen/wide_event/schema.ex`):

```text
field :<name> is typed :string — a FORBIDDEN (name-carrier) type. Wide-event/span fields must be one of [...] (bounded ID / token / enum / number). ...
enum field :<name> declares no closed `allowed:` set. ...
```

**Meaning:** the wide-event/span sink schema declares a field that could carry laundered
plaintext PII into the trace sink — a `:string`/`:binary`/`:map` name-carrier, or an enum
without a closed `allowed:` set.
**Fix:** retype the field as a bounded ID, token, closed enum or number; if you need a
label, make it a closed `allowed: [...]` enum. Free text never enters the sink schema.

---

## Step 9 — `mix samen.verify.metric_labels`

**Error** (`samen_core/lib/mix/tasks/samen.verify.metric_labels.ex` — its own format, not
the shared shape):

```text
[label-lint] FAIL:
  - <Module>: "<metric.name>" uses forbidden tag :org_id
Raw org_id/actor_id/subject_id labels cause unbounded Prometheus cardinality.
Use bounded labels: action, route, result, tenant_tier.
** (Mix) label-lint: forbidden metric tags found — exit 1
```

**Meaning:** a telemetry metric declares a raw per-entity tag (`org_id` / `actor_id` /
`subject_id`) — unbounded Prometheus label cardinality.
**Fix:** drop the tag or replace it with a bounded one (`action`, `route`, `result`,
`tenant_tier`). Per-org analysis belongs in the analytics tier, not metric labels.

---

## Step 9b — `mix samen.verify.oban_queues`

**Errors** (`samen_core/lib/mix/tasks/samen.verify.oban_queues.ex`):

```text
[oban-queue-parity] FAIL: queues enqueued to but NOT configured:
  - :webhooks_in <- Samen.Webhook.IngestWorker
Jobs on an unconfigured queue sit `available` FOREVER — no error, no retry, no DLQ.
Register the queue in Samen.Jobs.default_queue_config/0 (the single source of truth).
** (Mix) oban-queue-parity: unconfigured worker queues — exit 1

[oban-queue-parity] FAIL: discovered ZERO Oban workers.
A parity check that discovers nothing verifies nothing — this is a FAILURE, not a pass.
** (Mix) oban-queue-parity: empty discovery — exit 1
```

**Meaning:** a compiled `Oban.Worker` (hand-written, or one of the worker/scheduler
modules AshOban generates per `trigger`) enqueues to a queue that has no producer in
this app's resolved runtime Oban config. This never surfaces at runtime: `Oban.insert`
returns `{:ok, job}`, the row sits at `state = 'available'` forever, nothing claims it,
and the DLQ stays empty because nothing was ever attempted — so the enqueuing surface
(a webhook ingress answering 200, an operator "replay" button) reports success while the
work silently never happens.

**Fix:** add the queue to `Samen.Jobs.default_queue_config/0` — the single source of
truth. Do NOT add it to a host's `config :samen_core, Oban` `queues:` list: hosts derive
the taxonomy at boot through `Samen.Jobs.install_defaults/1`, and hand-maintained
per-host lists are what caused the drift this gate exists to prevent. A host may list a
queue ONLY to retune its limit (host limits win; omissions are backfilled).

The empty-discovery variant means the `Oban.Worker` introspection itself broke (e.g. a
dependency stopped emitting real worker modules). It fails closed on purpose: containment
over an empty set is trivially true, so a green line there would verify nothing.

---

## Step 13b — `mix samen.verify.erasure_completeness`

**Errors** (`samen_core/lib/mix/tasks/samen.verify.erasure_completeness.ex`):

```text
[erasure-completeness] FAIL: out-of-envelope residues with NO erasure arm:
  - UNREGISTERED derived-linkable column <table>.<col>_bidx (...): a `_bidx`-shaped blind index that is NOT in Samen.DerivedLinkable ...
  - UNREACHED derived-linkable column <table>.email_bidx (...): registered ... but NO :blind_index_erasure_specs entry covers it ...
  - UNREACHED storage_key blob on <resource> (...): NO :file_erasure_specs entry names this file_module ...
** (Mix) erasure-completeness: unreached residues — exit 1

[erasure-completeness] FAIL: discovered ZERO derived_linkable residues.
** (Mix) erasure-completeness: empty derived_linkable discovery — exit 1
```

**Meaning (ADR-046 §6):** `Samen.Erasure.shred/2` is a KEY-destruction job — it makes
every *vaulted* value undecryptable at once, but a plaintext-or-linkable value that lives
OUTSIDE the per-subject-DEK envelope is not reached by key destruction. This gate
DISCOVERS every such residue from the LIVE schema + registries (never `schema.dict.json`,
which grandfathers pre-existing columns — the exact mechanism that let `email_bidx` ship
un-erasable) and ASSERTS a registered `subject_id`-keyed arm reaches each:

- **derived-linkable (`_bidx`) columns** — blind indexes (keyed HMAC of PII) leave an
  equality oracle over the input space that survives a shred. Discovered via the
  `Samen.DerivedLinkable` marker registry plus the structural `_bidx` backstop; each must
  be registered there AND covered by a `:blind_index_erasure_specs` tombstone arm. An
  UNREGISTERED `_bidx` column fails — a new blind index cannot ship silently.
- **`storage_key` blobs** — raw file bytes. A subject-linked blob (the resource carries a
  data-subject field, e.g. `uploaded_by_id`) must be covered by a `:file_erasure_specs`
  blob-delete arm. An **org-asset** blob (no data-subject field, e.g. CRM `attachment` /
  CMS `media`) is NOT a per-subject-erasure residue; it is a NOTE-level org-lifecycle
  residual (deleted on row destroy / retention), named in the output, not gated.
- **`pii_declared`-capable `:custom` bags** — masking is automatic (the resolver reads
  every org's `tnt_field`) and erasure is guaranteed at the `define_field` chokepoint (a
  `pii_declared: true` field is REFUSED unless a `:custom_bag_erasure_specs` arm covers
  the table). The gate asserts both mechanisms are live.

**Fix:** register the missing arm framework-first, never per-host by hand. The specs are
DERIVED from each host's live schema by `Samen.Erasure.install_default_specs/1` (the
`Samen.Jobs.install_defaults/1` twin, called at `application.ex` boot), so a fresh
`gen.app` is complete by construction. A new blind index goes in `Samen.DerivedLinkable`
(logical name → owning-principal subject column); a new subject-linked file resource is
picked up automatically once it carries a recognized subject field.

The empty-discovery variant fails closed on purpose: `email_bidx` + `storage_key` columns
exist in every host that mounts identity + primitives, so an empty residue set is a broken
verifier (containment over an empty set is trivially true), never a green line.

---

## Step 10 — `mix samen.verify.vault_declared_parity`

**Errors** (`samen_core/lib/mix/tasks/samen.verify.vault_declared_parity.ex`):

```text
de-vaulted PII column: <table>.<column> matches the vault storage shape ...
FAIL: samen.verify.vault_declared_parity discovered ZERO resources — cannot verify vault parity. ... A vacuous parity check must not pass (fail-closed).
```

**Meaning:** a physical `pii_<abbrev>_*` column exists in the DB with no matching `pii do`
declared route on any resource — someone dropped the vault declaration while the column
survived (the *de-vault* defect; this verifier reads DB truth, so it catches free-text 🔒
fields the `pii_classify` heuristic cannot). The ZERO-resources refusal is the same
fail-closed anti-vacuity stance as `pii_reads`.
**Fix:** restore the `pii do` block (vault + `pii_attribute` + reveal), or if the field is
being removed for real, drop the column in a proper contract-phase migration. For the
refusal: fix `ash_domains` discovery.

---

## Step 11 — `mix samen.verify.tnt_catalog`

**Errors** (`samen_core/lib/mix/tasks/samen.verify.tnt_catalog.ex`):

```text
orphan tnt_field: org=<org> table=<table> field=<field> (table not in tam_table)
uncatalogued custom field: <table>.<key> (org=<org>, no tnt_field row)
orphan custom-object field: org=<org> object=<key> field=<field> ...
orphan tnt_record: org=<org> object=<key> (no tnt_object row)
```

**Meaning:** the Tier-1/Tier-2 tenant-malleability catalog (`tnt_*`) disagrees with reality
— a jsonb bag carries a custom-field key with no `tnt_field` row, or `tnt_*` rows point at
objects/tables that no longer exist.
**Fix:** custom fields/objects are only ever created through the governed Tier-1/Tier-2
write paths (which maintain `tnt_field`/`tnt_object` rows transactionally) — never write the
jsonb bag or the `tnt_*` tables directly. Repair by replaying the governed path or removing
the orphan through it.

---

## Step 12 — `mix samen.verify.tnt_boundary`

**Errors** (`samen_core/lib/mix/tasks/samen.verify.tnt_boundary.ex`):

```text
system resource <Module> declares relationship <name> ...
FK constraint <name> targets tenant-regime table <table> — no system ...
```

**Meaning:** a system-regime (operator-plane) resource or FK reaches across the two-plane
boundary into a tenant-regime table — the planes must stay referentially separate.
**Fix:** remove the cross-plane relationship/FK; cross-plane reads go through the sanctioned
interfaces (impersonation, the token-blind aggregate plane), never a direct FK.

---

## Step 13 — `mix samen.verify.same_org_fk`

**Error** (`samen_core/lib/mix/tasks/samen.verify.same_org_fk.ex`):

```text
<Module> declares belongs_to :<rel> → <Target> ... `change {Samen.Policy.SameOrgFk, relationships: [:<rel>, ...]}` — the scope-authoring guide §10 mandates a SameOrgFk guard on every org-scoped belongs_to FK (F3.5). ...
```

**Meaning:** a tenant-plane, org-scoped `belongs_to` FK has no `SameOrgFk` change guard — a
write could store a dangling cross-org reference.
**Fix:** add `change {Samen.Policy.SameOrgFk, relationships: [:<rel>]}` to the resource's
create/update actions (exactly what the error message prints).

---

## Step 14 — `mix samen.verify.no_pii_columns`

**Error** (`samen_core/lib/mix/tasks/samen.verify.no_pii_columns.ex`):

```text
aggregate-plane resource <Module> (table <table>) has physical column <col> matching the vault shape `pii_*`. ...
```

**Meaning:** the token-blind aggregate plane physically contains a vault-shaped column —
the aggregate tier must not be able to *hold* PII, by schema.
**Fix:** remove the column from the aggregate resource/migration; aggregates carry bounded
cohort keys and numeric value columns only.

---

## Step 14b — `mix samen.verify.no_pan_columns`

**Error** (`samen_core/lib/mix/tasks/samen.verify.no_pan_columns.ex`):

```text
resource <Module> declares attribute <attr>, which is PAN/CVC-shaped. No samen resource may EVER store a raw card number or a card security code (ADR-038 §3.5 B5 no-PAN invariant) ...
resource <Module> (table <table>) has PHYSICAL column <col> that is PAN/CVC-shaped. ...
```

**Meaning:** a resource (any plane) or a live table carries a column shaped like a raw card
number (PAN) or a card security code (CVC/CVV) — card-on-file must live exclusively in the
hosted billing provider's own vault (ADR-038 §3.5 B5); samen never stores a PAN.
**Fix:** remove/rename the attribute. Non-PAN display metadata (`brand`, `last4`,
`exp_month`, `exp_year`) is explicitly allowed and never flagged.

---

## Step 15 — `mix samen.verify.aggregate_privacy`

**Errors** (`samen_core/lib/mix/tasks/samen.verify.aggregate_privacy.ex`):

```text
aggregate-plane resource <Module> declares no fail-closed cohort ... k-anonymity / l-diversity floors (T4.5) cannot be enforced without one — every ...
aggregate-plane resource <Module>'s cohort spec has no cohort_count_column (k-anon needs a cohort size).
aggregate-plane resource <Module>'s cohort spec has empty value_columns (nothing to suppress when a floor fires).
```

**Meaning:** an aggregate-plane resource is missing its cohort spec (or the spec is
incomplete) — without a cohort count and value columns, the k-anonymity/l-diversity
suppression floors cannot fire, so small cohorts could be re-identified.
**Fix:** declare the full cohort spec on the aggregate resource: the cohort key, the
`cohort_count_column`, and the `value_columns` to suppress when a floor fires (see the
generated app's aggregate resource for the reference shape).

---

## Step 16 — `mix samen.verify.api_contract`

**Errors** (`samen_core/lib/samen/api_contract.ex`,
`samen_core/lib/mix/tasks/samen.verify.api_contract.ex`):

```text
route_dropped: <type> <METHOD> <path> was in the v1 contract but is no longer present — NOTE: semantic breaks ... are not caught by this structural diff ...
field_removed: <type>.<field> was in the v1 contract but is no longer exposed — ...
type_narrowed: <type>.<field> changed type from "<a>" to "<b>" — ...
Snapshot file not found: <path>
```

**Meaning:** the live `/api/v1` contract structurally broke against the committed
`api_contract.v1.json` — a route disappeared, an exposed field was dropped from
`show_fields`, or a field's type narrowed. Additions do not fail; un-versioned removals do.
**Fix:** if the break is intentional, version it consciously:

```bash
mix samen.verify.api_contract --version v1 --update
```

and commit the snapshot (reviewers see the break in the diff). Otherwise restore the
route/field (cookbook Recipe 6). A missing snapshot means the app was never baselined — run
the same `--update` once and commit.

---

## Step 18 — the anti-tautology probe

Not a `samen.verify.*` task: `mix run priv/anti_tautology_probe.exs` sabotages a real
mechanism (the generated app's vault path on `pii_<abbrev>_secret`) and FAILS if the gate
does *not* flip — proving the verifiers above are non-vacuous. If it fails with the gate
still green under sabotage, a verifier regressed: fix the verifier, not the probe.

---

## Off-gate verifiers

This `samen.verify.*` task is not a step of the generated 18-step gate but is part of
the verifier suite (AC-G10-4 covers every task in `samen_core/lib/mix/tasks/`):

> The uncatalogued-column ("hallucinated field") bug class is owned by
> **`mix samen.verify.catalog_parity`** (a live gate step — bidirectional physical ⇄
> `fld_field` parity). The former source-text `column_refs` linter was retired (ADR-045 A3):
> its `^[a-z]{3}_` regex matched the whole Elixir identifier namespace (~1.5k false
> positives) and ran in no gate, adding no coverage catalog_parity + compile-time Ash
> attribute verification don't already give.

### `mix samen.verify.never_read_current`

**Error** (`samen_core/lib/samen/cdc/never_read_current.ex`):

```text
read (<fun>/…) against the CDC analytics repo in a module NOT marked `@cdc_analytics_read true` — never read a 'current' value from the analytics tier (doc line 635). If this is a report, mark the module; otherwise read live truth from the primary repo.
```

**Meaning:** code reads a "current" value from the CDC analytics tier — eventually-consistent
analytics data must never be treated as live truth. With the CDC tier off (the default) the
task prints `Nothing to lint — never-read-current is vacuously satisfied (tier default off)`
and passes; Driftwood runs it as gate step 16b.
**Fix:** read live truth from the primary repo; if the module genuinely is an analytics
report, mark it `@cdc_analytics_read true` (an explicit, reviewable claim).

### `mix samen.verify.ai_prompt_masking`

**Errors** (`samen_core/lib/mix/tasks/samen.verify.ai_prompt_masking.ex`):

```text
<Module>: embeddable field <field> is vault-routed (🔒) — a vault-routed value must never enter vector space (grants never unlock embedding; ADR-043 §7.2). ...
<Module>: Prompt template <name> body contains a `vt_` vault-token sentinel — a committed template must never embed a raw vault FK token (ADR-043 §7.5).
```

**Meaning:** the D2 INV-7 (no-PII-egress) STRUCTURAL gate (ADR-043 §3.4, T65) — the
persisted-egress backstops: (b) a resource declared a vault-routed field embeddable (a vector
outlives any grant and is invertible, so vault values must never enter vector space — grants
never unlock embedding), or (c) a managed Prompt template body embeds a raw `vt_` vault token.
The RUNTIME half — the permanent canary red-team firing a PII canary through every egress class
EG1–EG6 (prompt, tool args, embedding, MCP, grounding, and the EG6 log/telemetry/error shadow),
RP-AI-9/10 — runs under `samen_core`'s `mix test` gate
(`samen_core/test/ai/ai_prompt_masking_test.exs`), sabotage-refutable via
`scripts/sabotages/44-d2-ai-egress-history-remask-bypass.patch` (the §3.2a per-turn history
re-mask) and `scripts/sabotages/45-t65-ai-egress-scrub-shape-blind-tuple-hole.patch` (the
§3.2 step-3 scrub ALLOWLIST — re-opening the tuple/keyword/map shape hole egresses a raw
`vt_*` token wrapped in EG2 tool args). Wired as
a demo/vertical `ci.sh` step (the root gate runs demo's `ci.sh`).
**Fix:** drop the vault-routed field from the embeddable set (or de-vault it); remove the raw
`vt_` token from the Prompt template body — a template must reference values by binding, resolved
+masked at egress by `Samen.AI.Chokepoint`, never embed a raw token.

### `mix samen.verify.agent_coverage`

**Errors** (`samen_core/lib/mix/tasks/samen.verify.agent_coverage.ex`):

```text
<file>: a `tool_schema/0`-exporting module (an agent-callable tool) calls `Samen.AI.Agent.start/run` — this reopens the raw-spawn recursion escape the F-4 static lock forbids (ADR-047 §10a row 19). ...
NON-VACUITY: discovery found ZERO `use Samen.AI.Agent` modules under any app lib/ ...
the agent-run resource Samen.AI.Agent.Run has NO derived `:shred` retention spec ...
<file>: a vertical `lib/` file references the `Samen.AI.Agent` kernel but is NEITHER an agent definition NOR a router ...
```

**Meaning:** the ADR-047 §9#6 coverage gate (batch A7) — the agent loop A1–A6 built is
self-defending. It scans the WHOLE umbrella tree from `samen_core` and asserts: (1) THE F-4
RAW-SPAWN AST LOCK — no `tool_schema/0` module may name `Samen.AI.Agent.start/run` (a tool that
cannot re-enter the loop cannot reopen the raw-spawn recursion escape, ADR-047 §10a row 19);
(2) every opted-in tool declares both callbacks and carries a test; (3) the agent-run resource
carries its `:shred` retention arm (§7.4); (4) a NON-VACUITY floor (≥1 agent + ≥1 opted-in
tool); (5) every agent ships an `AgentCase` proof; (6) the TREE-WIDE leverage guard (a vertical's
only kernel-referencing `lib/` files are its agent definitions + router). Wired into the ROOT
`ci.sh`, sabotage-refutable via `scripts/sabotages/268-a7-agent-coverage-f4-reentry-lock.patch`
(a tool that names `Agent.start` flips the gate red).
**Fix:** remove the `Samen.AI.Agent.start/run` call from the tool module (a tool proposes/reads,
never re-enters the loop); add the missing `AgentCase` proof / tool test / retention arm; move
re-implemented agent behaviour out of the vertical into the framework.

### `mix samen.verify.tool_actor_identity`

**Errors** (`samen_core/lib/mix/tasks/samen.verify.tool_actor_identity.ex`):

```text
<Module> (<kind>): tool_schema/0 declares an actor/org/tenant identity parameter <name> — tool identity MUST come from ctx[:actor] only (ADR-043 §6.2); an LLM-supplied identity parameter can spoof or widen scope.
MCP tool <name>: inputSchema declares an actor/org/tenant identity property <name> — tool identity MUST come from the resolved token scope (ctx[:actor]) only (ADR-043 §6.2/§9); an LLM-supplied identity property can spoof or widen scope.
```

**Meaning:** T185 (backlog OSS-SCAN, findings/009 pattern #2: ZAQ's trusted-execution-context
identity rule, AGPL-3.0 patterns-only) — the STRUCTURAL half of the `ctx[:actor]`-only tool
identity rule (ADR-043 §6.2: "the chokepoint never elevates, substitutes, or synthesizes an
actor"). A tool author could otherwise declare an `actor_id`/`org_id`/`tenant_id` model
parameter — untrusted model output — and a careless `run/2` could read it instead of the
loop-owned `ctx.actor`, spoofing or widening scope. This tier refuses the declaration itself,
FOUNDRY-WIDE across BOTH shared tool-schema surfaces: the `Samen.Automation.Action` agent-tool
registry (`tool_kinds()` — core kinds + host `extra:`, so a generated app cannot slip an actor
param past this gate either) and the `Samen.AI.Mcp` MCP tool catalogue (`tools/0` inputSchema
properties) — not scoped inside any one feature's own work (e.g. T177's OAuth-grant surface).
A name is flagged if it normalizes (camelCase→`_`, downcase, split on non-letters) to a token
set containing `actor`/`org`/`organization`/`tenant`; a target-record field like
`assign_record_owner`'s `user_id` is deliberately NOT flagged (the rule is about the *acting*
identity leaking in as a parameter, not every UUID-shaped arg). Wired into the ROOT `ci.sh`,
sabotage-refutable via `scripts/sabotages/286-t185-tool-actor-identity.patch` (disabling the
`identity_leak?/1` predicate flips both the unit-level defect tests and the exit-code RED PATH).
**Fix:** drop the actor/org/tenant-shaped parameter from the tool's `tool_schema/0` (or the MCP
`inputSchema` `properties`); read the calling actor from `ctx.actor` (Action tools) or the
resolved token scope (MCP), never from a model-supplied argument.

### `mix samen.verify.tool_surface`

**Errors** (`samen_core/lib/mix/tasks/samen.verify.tool_surface.ex`):

```text
<kind>: tool_kinds/0 lists it as an opted-in tool but Samen.AI.ToolSurface.surfaces_for/1 returns [] (on no surface, unreachable anywhere) — a malformed or dropped tool_surfaces/0 declaration.
Samen.AI.Mcp.tool_names/0 (<list>) and Samen.AI.ToolSurface.names(:mcp) (<list>) disagree — the :mcp registry must be read straight from its own source, never hand-rolled.
Samen.AI.ToolSurface.surfaces/0 is <list>, expected exactly [:mcp, :operator, :tenant, :ci_eval] — the closed surface set changed.
<kind>: registered on the :ci_eval surface with effect: :write — a write tool on the CI eval lane could open a REAL E3 approval from a CI run (UXD-11; the :ci_eval surface's moduledoc guarantee).
```

**Meaning:** T183b (backlog UXD-REMEDIATION, `_orch/ux-debt.yaml` UXD-11 + UXD-12) — T183
shipped `Samen.AI.ToolSurface` (ADR-043 §7/§9 + ADR-047 §5.1a, PROPOSED — the one
surface-scoped tool registry: `:mcp`/`:operator`/`:tenant`/`:ci_eval`) with no verifier tier
asserting its invariants, so they could rot silently once the shipping unit test's hardcoded
fixtures stopped being the only thing exercising the property. This tier is the mechanical
fix: (1) every opted-in tool in `Samen.Automation.Action.tool_kinds/0` lands on at least one
surface (a malformed `tool_surfaces/0` fails CLOSED to `[]`, silently uncallable everywhere —
this check turns that silence into a named violation); (2) `Samen.AI.Mcp.tool_names/0` and
`Samen.AI.ToolSurface.names(:mcp)` agree — `ToolSurface` never hand-rolls a second MCP list;
(3) `Samen.AI.ToolSurface.surfaces/0` stays exactly the closed four; (4) every tool registered
on `:ci_eval` is `effect: :read` — the structural half of UXD-11's "a write tool can never
open a real E3 approval from a CI eval run" guarantee (wiring the D8 eval tier itself onto
`:ci_eval` is a behaviour change to another gate and stays out of this tier's scope). Wired
into the ROOT `ci.sh` beside `mix samen.verify.tool_actor_identity`, sabotage-refutable via
`scripts/sabotages/300-t183b-ci-eval-dropped-from-closed-surface-set.patch` (dropping
`:ci_eval` from `Samen.AI.ToolSurface`'s closed `@surfaces` set flips both this tier and the
shipped `samen_core/test/ai/tool_surface_test.exs` suite).
**Fix:** add/repair the tool's `tool_surfaces/0` declaration; keep `Samen.AI.ToolSurface`'s
`:mcp` registry reading straight from `Samen.AI.Mcp.tool_names/0`; restore the closed
`surfaces/0` set to the four named surfaces; move an `effect: :write` action off the
`:ci_eval` surface (or make the action genuinely read-only).

### `mix samen.verify.replay_schema`

**Errors** (`samen_core/lib/samen/replay/frame_schema.ex` — the schema's own `violations/1`; the
task in `samen_core/lib/mix/tasks/samen.verify.replay_schema.ex` only formats and halts):

```text
replay schema: declares only N frame kind(s)
replay schema: a declared frame kind has NO payload key policy ([:ghost_kind])
replay schema: a payload key policy names a kind that is not declared ([:ghost])
replay schema: a frame kind declares an EMPTY payload key set (an empty closed set admits nothing and hides a mistake)
replay schema: a closed payload key set contains a key that is not a bounded key
replay schema: a declared kind or envelope key is `vt_`-prefixed, PII-shaped, or over the key bound
replay schema: the keep-list has fewer than 2 entries
replay schema: a keep-list entry is not a bounded key
replay schema: max_payload_bytes (N) exceeds hard_payload_ceiling (M)
replay schema: the bounded-type vocabulary contains a forbidden text carrier ([:string])
replay schema: a capture term is missing from the bounded-type vocabulary
replay schema: a closed redacted/placeholder kind is carrier-shaped
replay schema: a frame payload carrying a plaintext string is NOT refused (the vocabulary's allowlist is not being applied)
replay schema: a frame payload carrying a BARE `vt_` vault token is NOT refused (a token may only travel inside a `%Samen.Masked{}`)
replay schema: an UNKNOWN frame kind is NOT refused
replay schema: a key outside a CLOSED payload key set is NOT refused
replay schema: an OVERSIZED frame payload is NOT refused
replay schema: a keep-listed key ACCEPTS a PII-shaped value (the keep-list is a smuggling path)
replay schema: the vocabulary ACCEPTS a plaintext string — the probes above would be vacuous
replay schema: Samen.Replay.Values.sanitize/2 returned an acceptable-looking value for a PII-bearing probe instead of refusing (ADR-014: never `{:ok, _}` for work not done)
```

**Meaning:** Lane B P1 of masked session replay (ADR-052 §2.2/§2.4/§3 R6) — a replay frame is the
one artifact whose *storage* is the whole risk, because the value it would record is exactly the
value the vault exists to keep out of Postgres. ADR-052 answers that with an **allowlist**, and
this tier is the check that the allowlist is still an allowlist. It runs in two halves, and the
second is the load-bearing one:

1. **declaration** — `Samen.Replay.FrameSchema.snapshot/0` must declare at least five frame kinds
   (`:mount` `:params` `:render` `:event` `:info`), a payload key policy for every kind and no
   policy for an undeclared one, a non-empty bounded key set wherever the set is closed, a
   keep-list whose entries are bounded keys, and `max_payload_bytes/0` positive and within
   `hard_payload_ceiling/0` (a frame may not be unbounded by declaration). No kind, envelope key,
   bounded type or keep-list entry may be `vt_`-prefixed, PII-shaped or over the key bound, and no
   forbidden text carrier (`:string` `:binary` `:text` …) may appear in the vocabulary;
2. **behaviour** — the REAL `Samen.Replay.FrameSchema.validate/1` is driven with tampered frames (a
   plaintext string, a bare `vt_` token, an unknown kind, a key outside a closed set, an oversized
   payload), every keep-listed key with a PII-shaped value, and `Samen.Replay.Values.sanitize/2` is
   probed for fail-honesty. **Every one of those must still be refused.** A gate that only read the
   declarations could not notice a refusal that quietly stopped firing — that is precisely the
   sabotage twin's shape.

Anti-vacuity is explicit: a plaintext string must be rejected by the vocabulary itself (the
"probes above would be vacuous" check), the `sanitize/2` probe raises at P1 and would have to return
a vocabulary-shaped value to pass once P2 implements the walk, and every declaration rule is
refutable by feeding `violations/1` a tampered snapshot (`samen_core/test/replay_frame_schema_test.exs`).
Module-introspecting, not tree-scoped, so it is deliberately absent from
`Samen.Verifier.Registry`'s `mix samen.verify.fleet` roster. Wired into the ROOT `ci.sh`
`verifiers` tier beside `mix samen.verify.tool_surface`; the subprocess exit-code red path lives in
`samen_core/test/verify_replay_schema_test.exs` (a frame kind injected with no key policy via
`SAMEN_REPLAY_SCHEMA_INJECT_KIND_WITHOUT_POLICY`).

**Fix:** give the frame kind a payload key policy in `@payload_keys` (a closed list of bounded keys,
or `:bounded_keys` for the assign-shaped kinds); restore a shrunk closed set or keep-list instead of
deleting the entry that tripped it; keep `max_payload_bytes/0` at or under
`hard_payload_ceiling/0`; move a `vt_`/PII-shaped value into a `%Samen.Masked{}`/`%Ref{}` rather than
widening a key; and if a **behavioural** check fired, put the refusal back in `validate/1` — the
schema still *looking* closed while nothing is refused is the failure, not the fix.

Adversarial twin: `scripts/sabotages/350-replay-schema-raw-string-refusal-dropped.patch` (the
binary branch of `validate/1` accepts every string, so the schema's declaration checks stay green
while a plaintext value is admitted) — it names the test that must flip.

### `mix samen.verify.fleet_wire`

**Errors** (`samen_core/lib/mix/tasks/samen.verify.fleet_wire.ex`):

```text
field type <type> is not a member of Samen.WideEvent.Schema.bounded_types/0 ... — the fleet wire must never widen the inherited discipline
Samen.Fleet.Report.Schema.bounded_types/0 [...] is NOT a subset of Samen.WideEvent.Schema.bounded_types/0 [...]
<host> declares <sentinel> in :fleet_wire_catalogs but the list is empty or malformed ...
P8 smoke-check FAILED for <sentinel>: a label (...) that is NOT a member of the declared closed catalog [...] was ACCEPTED by Schema.validate/2 ...
route <VERB> <PATH> is mounted on <Router> but is NOT in Samen.Fleet.RouteTable.declared/0 (ADR-044 §4.4a) — an undeclared fleet route was added.
Samen.Fleet.RouteTable.declared/0 promises <VERB> <PATH> but <Router> does not mount it.
<app>: mounts the cockpit-side fleet ingest (...) at <path>:<line> but mounts NO cockpit (samen_operator_routes(..., fleet_cockpit: true)) anywhere in its shipped lib/ ...
<app>: mounts a signature-verifying receiver (...) at <path>:<line> but mounts NO raw-bytes seam (Plug.Parsers with body_reader: {Samen.Web.Webhook.RawBodyReader, :read_body, []}) anywhere in its shipped lib/ ...
<app>: mounts an org-session-reading surface (...) at <path>:<line> but mounts NO session plug (plug :fetch_session, the `:browser`-pipeline shape the macros' @docs show) in that app's router ...
<app>: mounts a realtime surface (samen_chat_routes/3, samen_notifications_routes/3) at <path>:<line> but mounts NO supervised Phoenix.PubSub whose name matches the mount's :pubsub label (the framework default being Driftwood.PubSub) — plus, for a CHAT mount, its {Samen.Web.Chat.Presence, pubsub_server: <that name>} roster server anywhere in its shipped lib/ ...
the co-adoption scan found NO app dirs under <root> — a scan that discovers nothing certifies nothing (fail-closed ...)
--root <path> is not a directory — a tree that cannot be walked certifies nothing (fail-closed: point --root at the checkout root that holds the app dirs).
--format "<value>" is not supported — use text or json.
unrecognized argument <switch> — this task takes --host <app>, --router <Module>, --root <path> and --format <text|json>; refusing to run with an ignored argument (fail-closed).
<switch> requires a value — this task takes --host <app>, ... ; refusing to run with an ignored argument (fail-closed).
```

**Meaning:** ADR-044 §5.2 point 4 / §5.2b's "closed member list" premise (WS-J J2,
T84b) — three independent checks: (1) RP-J-4, the `FleetReport` wire's four-class
type discipline (`Samen.Fleet.Report.Schema.class_discipline_violations/0` — no
field of a text-carrying class can exist, so a PII value has nowhere to land) and
that the schema never WIDENS the inherited `Samen.WideEvent.Schema.bounded_types/0`
discipline; (2) P8 (`phase6-punchlist.md`) — a host that declares
`:fleet_wire_catalogs` (`Samen.Fleet.Report.Catalogs`) for one of the four closed-
catalog sentinels (`checks[].name` / `mrr_by_tier[].tier` / `oban[].queue` /
`activity_counts[].event_kind`) gets a LIVE smoke-check proving
`Samen.Fleet.Report.Schema.validate/2` actually REJECTS an out-of-catalog label,
not merely shape-checks it — an empty/malformed declared catalog fails outright; a
host that has not adopted cohort/catalog data at all is untouched (opt-in); (3)
RP-J-4b, the route-surface cross-check against `Samen.Fleet.RouteTable.declared/0`
(ADR-044 §4.4a + §5.3's tier-2 resolve routes) — only runs with `--router
MyAppWeb.Router`, skipped (not a violation) otherwise; and (4) the CO-ADOPTION
RULES — `Samen.Verify.FleetWire.co_adoption_rules/0`, a small DATA table (the
`Samen.Fleet.RouteTable.declared/0` pattern) of mounts that are only sound alongside a  counterpart in the SAME app, scanned across every app's shipped `lib/`. FOUR rules ship:
(a) the ADR-044 §3.1/§9.2 fleet cockpit pair — the cockpit-side ingest
(`samen_fleet_ingest_routes/1`) requires a cockpit (`samen_operator_routes(...,
fleet_cockpit: true)`), because enroll/heartbeat are that role's own side of the wire and
a host that mounts them with no cockpit ships endpoints nothing in it reads, off the
operator-plane gate the cockpit's LiveViews inherit; (b) the ADR-038 §5.1 / §4.4a
raw-bytes seam — ALL THREE signature-verifying receivers (`samen_webhook_routes/1`,
`samen_fleet_routes/1` AND `samen_fleet_ingest_routes/1`, whose own `@doc` says
"Needs the SAME raw-body reader") require the endpoint's `Plug.Parsers` body reader,
because the HMAC is verified over the exact bytes
(`Registry.verify_and_ingest_heartbeat/2` signs `Crypto.body_digest(raw_body)`) and a host
that skips that one-line change compiles, boots, and refuses correctly-signed deliveries as
if forged; (c) the org-session plug — a files/CSV/ICS mount (`samen_files_routes/3`,
`samen_csv_routes/3`, `samen_ics_routes/3`) requires `plug :fetch_session` in the app's
router, because those byte/export controllers sit OUTSIDE the `live_session` and resolve
the org from the session (`Samen.Web.CurrentOrg.resolve/3`), so without it every download
503s while the LiveViews beside it mount fine; and (d) the realtime PubSub — a chat or
notifications mount requires a supervised `Phoenix.PubSub` whose name MATCHES the mount's
`:pubsub` label (the framework default being `Driftwood.PubSub`) plus, for chat, its
`Samen.Web.Chat.Presence` roster server on that same bus, because the chat room's connected
mount subscribes and tracks presence on it — so a mount that names no label silently
broadcasts on a vertical's bus. Every rule is
ONE-DIRECTIONAL (the counterpart without its side is fine — a mode-A `pull` cockpit needs
no ingest), matched by AST on the mount CALL so a `defmacro` head and the docs' example
snippets are never read as adoptions, app-scoped where the counterpart lives elsewhere (the
seam belongs in the endpoint, the session plug in the router, the PubSub in the supervision
tree), and fail-closed on empty app discovery while SKIPPING (not violating) outside a
monorepo checkout. That skip is only the DEFAULT walk, though: `--root PATH` names the tree to
walk instead, and it is walked AS GIVEN — so a scratch copy that carries no `samen_core/lib`
probe at all, and ONE standalone host whose own root is the app (`mix.exs` + `lib/`, which the
`*/mix.exs` discovery can never produce), both gate through the same command. An explicitly
named path that is not a directory is itself a violation, never a silent skip — a mistyped
`--root` must not read as "outside a monorepo: nothing to answer for" (adversarial twin:
`scripts/sabotages/315-fleet-wire-root-switch-drop.patch`, which drops `root:` from the
`strict:` switch list so the switch reverts to a no-op). (Measured on the real
hosts: stripping the seam from driftwood's endpoint, the session plug from pawchart's router,
or the supervised PubSub from samenerp's supervision tree, and adopting the ingest in a host
with no cockpit, each produces exactly one violation naming that app and that mount line.)
A new rule is a data edit plus its proof, never another bespoke check.

**Machine-readable output (`--format json`).** The same violations are available as ONE line of
JSON on stdout for CI and dashboards — printed BEFORE the process halts, so a failing run still
emits a readable document:

```json
{"status":"fail","task":"samen.verify.fleet_wire","violation_count":1,"violations":[{"app":"driftwood","kind":"co_adoption","message":"…","rule":"raw_body_seam"}]}
```

Every violation carries the same four keys, so the schema a consumer keys on never changes
shape: `kind` names the check that failed (`class_discipline` / `subset` / `nested_closed_member`
/ `catalog` / `route` / `co_adoption` / `bad_root` / `empty_discovery` / `cli_argument`) and
`app` / `rule` — populated on the co-adoption family, `null` elsewhere — attribute a failure
WITHOUT any consumer parsing the prose. That pairing is structural rather than maintained by
hand: prose and identity come from ONE construction (`violation_record/3`), so the text report
and the JSON cannot disagree about which app and which rule fired, and `violation_records/1`
exposes the same list to in-process callers. The format is opt-in at the harness level
(`Samen.Verifier.halt_if_violations/3`'s `:format`), so any verifier gains JSON by passing
the keyword; `Samen.Verifier.document/2` is the pure form a test can assert without spawning a
task. EVERY tree-scoped member offers it now (`agent_coverage`, `pii_reads` and
`never_read_current` gained `--format` alongside `fleet_wire`), and the resolver, the switch
spec and both fail-closed guards live ONCE in `Samen.Verifier` (`format_switch/0`,
`parse_format/1`, `format_violation/1`, `resolve_format/1`, `cli_argument_violations/3`) so a
new adopter cannot spell the switch differently or inherit a weaker guard. Three fail-closed guards ride with it: an unsupported `--format` VALUE is a violation
rather than a silent fall back to text (a JSON-parsing CI agent must never be handed prose with
a green exit code), and any argument OptionParser cannot place — a mistyped switch, or a switch
that lost its value — is a violation rather than being silently ignored, because an ignored
`--root`/`--format` would let the run exit 0 over the wrong tree in the wrong format
(adversarial twin: `scripts/sabotages/316-fleet-wire-json-fields-drop.patch`, which reduces the
record branch of `violation_document/1` to the bare message — the document still parses, still
counts and still exits 1, so only the field-level pairing test catches it).

Each shipped file is read and parsed exactly ONCE per scan (every signal shares the parsed
ASTs) — the first cut re-parsed once per signal, which tripled the gate's runtime.

**The rules come from an audit of every mount macro's `@doc`, not from guesswork.** Each row
below is an obligation a macro states as MUST/required/“needs”, and what enforces it today —
all 22 `samen_*` mount macros in `samen_web/lib/samen/web/router.ex`:

| macro | obligation stated in its `@doc` | enforced by |
|---|---|---|
| `samen_module_routes/3` | the host router must `import Phoenix.LiveView.Router`; `:repo` required | Elixir compile (undefined `live_session`); `Keyword.fetch!/2` |
| `samen_operator_routes/2` | `:repo` required | `Keyword.fetch!/2` |
| `samen_operator_routes/2` | `:fleet_namespace` required when `fleet_cockpit: true` | `Samen.Web.Router.__require_fleet_namespace__!/1` — compile refusal (T84b) |
| `samen_webhook_routes/1` | “the endpoint MUST cache the raw body BEFORE `Plug.Parsers` decodes it” | rule `:raw_body_seam` |
| `samen_fleet_routes/1` | “the host's endpoint must wire the SAME raw-body reader” | rule `:raw_body_seam` |
| `samen_fleet_ingest_routes/1` | “Needs the SAME raw-body reader `samen_fleet_routes/1` documents” | rule `:raw_body_seam` — added as its THIRD receiver by this audit |
| `samen_fleet_ingest_routes/1` | “Mount it ONLY together with `samen_operator_routes(..., fleet_cockpit: true)`”; `:namespace` required | rule `:fleet_cockpit_pair`; `Keyword.fetch!/2` |
| `samen_chat_routes/3` | “One-time host supervision-tree add”: a running `Phoenix.PubSub` + `{Samen.Web.Chat.Presence, pubsub_server: …}` | rule `:realtime_pubsub` |
| `samen_chat_routes/3` | an operator-plane chat `:on_mount` “Requires an `:operator_authority` label” | `Samen.Web.Operator.Authz` deny-by-default (fail-CLOSED: an absent seam denies, never admits) |
| `samen_notifications_routes/3` | a running `Phoenix.PubSub` (+ the broadcaster config) | rule `:realtime_pubsub` for the bus; the `config` half is not statically checkable from `lib/` |
| `samen_files_routes/3` | “the host's `:browser` pipeline must include the session plug so the mount and current-org are readable” | rule `:org_session_plug` |
| `samen_csv_routes/3` | the export controller resolves the org from the session | rule `:org_session_plug` |
| `samen_ics_routes/3` | the `.ics` download resolves the org from the session | rule `:org_session_plug` |
| `samen_settings_routes/3` | wire `:spine_sessions`/`:spine_totp` ONLY when the namespace mounts the spine's `Identity.Session`/`Credential` | host-declared opt-in BY DESIGN (“never inferred … same posture as `:spine_sessions`”), with honest placeholders when off — deliberately not statically inferred |
| `samen_onboarding_routes/2` | `:repo` REQUIRED; an absent `:plan_labels` renders the honest “no plans configured” state | `Keyword.fetch!/2`; honest empty state |
| `samen_auth_routes/1` | "`:repo` is required" (the spine writes it resolves) | `Keyword.fetch!/2` (compile-enforced) |
| `samen_session_routes/1` | `:mount` REQUIRED — the session WRITE gate's authority (the same `%Samen.Web.Mount{}` labels its tenant reads use) | `Samen.Web.Router.__require_session_mount__!/1` — compile refusal (a bare call warns as deprecated, then refuses; `mount: nil`/non-mount values refused too), plus the controller's 403 on an armed host |
| `samen_metrics_route/1` | `:name` REQUIRED, and it “must match the `prometheus_name` `Samen.Observability` was configured with” | `Keyword.fetch!/2` for presence; the NAME MATCH is config-side (not statically checkable) and self-gates to `404` |
| `samen_mcp_route/1` | `:actor_resolver` REQUIRED, and it “MUST be constant-time and org-scoped” | `Samen.Web.Router.__require_actor_resolver__!/1` — compile refusal (T142) — plus `McpPlug`'s 401 fail-closed; constant-time-ness is semantic |
| the remaining mount macros (`samen_flags_routes`, `samen_search_routes`, `samen_ai_routes`, `samen_tenant_analytics_routes`, `samen_erp_routes`, `samen_automation_routes`) | `:repo` required; plane posture (INV-2) | `Keyword.fetch!/2`; plane by construction (`samen_automation_routes/3` takes no `:plane` at all) |

The load-bearing result: the four rules above are the obligations that were stated as MUST and
enforced by NOTHING — and every one of them HOLDS on the real tree (all four are green and
genuinely ENGAGED: `driftwood`, `pawchart` and `samenerp` each mount a wire, an org-session
surface and a realtime surface, and each wires the counterpart). Everything else in the table
is enforced by a compile-time refusal, `Keyword.fetch!/2`, fail-closed-by-construction, an
honest empty state, or is not statically checkable — and saying which is which is the point of
the table. Not wired into any
generated-app gate step (fleet cohorts are opt-in, ADR-044 §5.3); a host that
adopts the fleet wire runs it directly (`mix samen.verify.fleet_wire`, or with
`--root <tree>` to gate a tree other than the one it runs inside), and
`samen_web/ci.sh` runs it against the framework's own test fixtures.
**Fix:** for (1), remove/replace the offending field type with one of
`:opaque_id`/`:token`/`:enum`/`:number`; for (2), populate the declared catalog
with the real per-vertical member list (or remove the empty declaration); for (3),
mount the missing route via `samen_fleet_routes`/`samen_operator_routes(...,
fleet_cockpit: true)`, or remove the undeclared one; for (4), mount the counterpart the
rule names — the cockpit alongside the ingest (`samen_operator_routes(...)`, plus the
`Samen.Fleet.Scope`-mounted namespace the ingest needs), the raw-body reader in the app's
endpoint, `plug :fetch_session` in the router, or the matching supervised `Phoenix.PubSub`
(plus chat's `Samen.Web.Chat.Presence` roster server) in the supervision tree — or remove the
side the rule flags. No shipped host mounts the cockpit
side today, and that ruling is recorded in `docs/samenerp-mount-ledger.md`.

**One half of rule (4)'s cockpit pair is enforced EARLIER than this gate — in the build.** The
counterpart `samen_operator_routes(..., fleet_cockpit: true)` must name the namespace the cockpit
reads: `fleet_cockpit: true` with no — or a `nil` — `:fleet_namespace` raises `ArgumentError` at
macro expansion (`Samen.Web.Router.__require_fleet_namespace__!/1`, the
`samen_mcp_route`/`:actor_resolver` refusal shape, T84b), so a host cannot even compile a
half-named cockpit mount and reach this gate. A nil namespace that still arrives at RUNTIME (a
directly-built `%Mount{}` from `Mount.new/4`) fails closed in `Samen.Fleet.read/2` as
`{:error, {:missing_namespace, mode}}` rather than raising out of the cockpit's `mount/3`.
Adversarial twin: `scripts/sabotages/311-cockpit-namespace-requirement-drop.patch`.

The four co-adoption rules have adversarial twins too — one per rule (plus one for rule 2's third
receiver): `scripts/sabotages/309-fleet-ingest-cockpit-colocation-drop.patch` (rule 1, the cockpit
pair), `310-raw-body-seam-missing.patch` (rule 2) and `314-fleet-ingest-dropped-from-seam-side.patch`
(rule 2's ingest leg specifically), `312-org-session-plug-rule-drop.patch` (rule 3) and
`313-realtime-pubsub-rule-drop.patch` (rule 4). Each short-circuits only its own rule's counterpart
signal and names the test that must flip, so a rule that stopped being enforced is caught by the
harness rather than by a reader noticing.

---

### `mix samen.verify.nav_links`

**Errors** (`samen_web/lib/mix/tasks/samen.verify.nav_links.ex`):

```text
lib/acme_web/router.ex:412 calls samen_automation_routes with a :labels expression this verifier cannot resolve statically — an uncertifiable mount is reported rather than skipped (pass a literal, a module-attribute literal, or a Map.put/Map.merge chain over one)
lib/acme_web/router.ex:412 calls samen_chat_routes with a gated path label whose value this verifier cannot resolve statically — ...
lib/acme_web/router.ex:88 mounts :files on the tenant plane without threading :files_path — the surface would be reachable only by hand-typing its URL (no nav group renders). Add `files_path: "…"` to that mount's labels, or pass --allow-unlabelled files if the host links it from its own pages.
lib/acme_web/router.ex:91 threads :files_path = 42, which is not a path string — module_nav/1 interpolates that label into an href, so a page rendering this nav would raise.
the sidebar links /conversations?org=… (label chat_path from lib/acme_web/router.ex:77) but AcmeWeb.Router declares no matching GET route — Phoenix.Router.NoRouteError on the user's first click
no TENANT-plane mount calls found — the scan found nothing to certify (wrong --source-dir?)
no gated nav label is declared on any tenant mount (checked: flags, search, files, …) — the sidebar would render no module group, so this run certifies nothing
gated labels are declared but the nav emitted no link for them — a nav regression (mounts: <file>:<line> (files_path="/files", …))
source dir(s) not found: <dir> — refusing to certify a tree it could not read (fail-closed)
could not parse <file> at line <N>: <error> / could not read <file>: <reason>
could not load <Router> — check the --router value (a host's router must be compiled in this env before it can be certified)
--router MODULE is required: this task certifies one host against the router it actually serves (switches: --router MODULE [--host NAME] [--source-dir DIR] [--allow-unlabelled KINDS] [--format text|json]).
--allow-unlabelled <name> is not a gated module kind — expected a comma-separated subset of: erp, banking, work, files, chat, search, analytics, ics, ai, flags, automation.
--format "<value>" is not supported — use text or json.
unrecognized argument <switch> — this task takes --router MODULE [--host NAME] [--source-dir DIR] [--allow-unlabelled KINDS] [--format text|json]; refusing to run with an ignored argument (fail-closed).
<switch> requires a value — this task takes --router MODULE … ; refusing to run with an ignored argument (fail-closed).
```

**Meaning:** the SIDEBAR-REACHABILITY build gate (2026-10-10) — the framework's inherited
navigation must never link a route the host did not mount, and must never leave a surface it DID
mount unreachable. `Samen.UI.Nav.module_nav/1` renders each gated module group (ERP · Banking ·
Work · Documents · Chat · Discover · Insights · Calendar · AI · Feature flags · Automation) off the
HOST's mount labels: a label's PRESENCE is the dead-link guard, because a host that never mounted
`/chat` never sets `:chat_path`. That convention had no enforcement — a label drifting from its
route macro (a mount moved to `path: "/conversations"` while `chat_path` still says `/chat`), or a
group defaulted instead of gated, ships a sidebar link that raises `Phoenix.Router.NoRouteError`
on the user's first click (the PP-8/PP-9 class this navigation has been repaired for twice;
`pawchart` carried a live `/automation` instance until it became label-gated). Two legs, both
fail-closed: (1) the links the host's mounts would emit for the gated groups are RENDERED with the
real `module_nav/1` from the label maps those mounts actually carry, and every emitted `href` must
match a `GET` route the compiled router declares — the link set is rendered, never re-declared in
the task, so a new nav item is covered the moment it exists; (2) a TENANT-plane mount of a module
that OWNS a group (`samen_files_routes(:files, …)` → `:files_path`, `samen_module_routes(:work, …)`
→ `:work_path`, …) with no path label is reported too, because no label means no group — the
surface is live and shipped but reachable only by hand-typing its URL. The framework's defaulted
groups (CRM/Billing/Support/Marketing, the Inbox, Workspace Settings) and the public
`:kb`/`:csat` portals and `:csv` (an action on a per-resource route, not a destination) own no
host label and are out of scope by construction.

**Fix:** for a `dead_link`, make the label name the route the mount actually serves (or move the
nav item); for an `unlabelled_mount`, thread the label the message names on that mount's labels
map — or, if the host reaches that route from its own pages instead, declare it with
`--allow-unlabelled <kind>` (never leave it silent); for an `unresolvable` finding, pass a literal
map, a module-attribute literal, or a `Map.put`/`Map.merge` chain over one, because a mount the
verifier cannot reason about certifies nothing. `--source-dir` (repeatable, default `lib`) points
the scan at the HOST's router tree; `--host NAME` only names the host in the reports.

**Wiring.** Every host gate that serves a framework sidebar runs it as its own step — `samenerp`
(`--router SamenerpWeb.Router`), `driftwood` (`--router DriftwoodWeb.Router`), `pawchart`
(`--router PawChartWeb.Router`), and `samen_web` against its reference full-mount fixture
(`--router Samen.WebTest.NavLinksHost.Router --source-dir test/support/nav_links_host`), which
mounts EVERY gated group so the framework's own leg cannot pass vacuously. `demo` mounts no
framework UI (API-only), so it has no sidebar to certify and no such step. The task is deliberately
NOT in `Samen.Verifier.Registry.tree_scoped/0` (and so not in `mix samen.verify.fleet`): it is
HOST-scoped, needing that host's `--router` to resolve a compiled route table, rather than
parameterized by a tree root the aggregate could pass.

**Adversarial twins:** `scripts/sabotages/323-nav-links-dead-link-leg-vacuous.patch` (the segment
matcher accepts any route of the same shape, so a drifted label passes and ships the
`NoRouteError`) and `scripts/sabotages/324-nav-links-unlabelled-mount-leg-dropped.patch` (a mount
carrying no path label is accepted silently — the nav island the coverage leg exists for). Each
names the test(s) that must flip, and both restore byte-exact. The nav ITEMS themselves have their
own twins: `173-pp8-pp9-settings-automation-nav-items-removed.patch` (the whole Workspace group),
`321-phase-module-nav-groups-removed.patch` (the six X1-gated phase groups) and
`322-samenerp-files-nav-label-dropped.patch` (samenerp's `:files_path` label).

---


## `mix samen.verify.no_dormant_modules` — the ADR-055 dormancy guard

**Errors** (`samen_core/lib/mix/tasks/samen.verify.no_dormant_modules.ex`):

```text
dormant module: <Module> (<path>) — unreachable from <Scope>'s mounted surface, no table is declared, and no live code references it (ADR-055)
dormant module: <Module> (<path>) — unreachable from <Scope>'s mounted surface, table <table> has no migration, and no live code references it (ADR-055)
```

**Meaning:** ADR-055 decision 9's standing guard found a module under
`samen_core/lib/samen/scopes/` that is simultaneously unmounted, unmigrated and
unreferenced. The walk is static and deliberately does not count test files as live
references; the ADR's four §7 exceptions and the 11 execution preserves are the only
names in `@ratified_live`. `--root PATH` points the walk at a fixture tree.
**Fix:** delete the module (and its tautological test) if it is dormant, or make it
live by mounting/referencing it and giving it a real test. Add a name to
`@ratified_live` only when there is a documented, ratified reason (never to silence
a real finding).

---

## Any step — `mix samen.verify.fleet` (the tree-scoped aggregate)

**Shared failure shape** (`samen_core/lib/mix/tasks/samen.verify.fleet.ex`), one line per member:

```text
FAIL: samen.verify.fleet — 1 of 5 verifier(s) failed (2 violation(s) total).
```

**Meaning:** the AGGREGATE ran every TREE-SCOPED verifier against one tree and at least one
member failed. The roster is `Samen.Verifier.Registry.tree_scoped/0` (`agent_coverage`,
`fleet_wire`, `pii_reads`, `never_read_current`, `analytics_producer`, `flag_cache_wiring`,
`db_boot` — the verifiers whose
findings come from reading SOURCE FILES under a tree); its moduledoc at
`samen_core/lib/samen/verifier/registry.ex` names the DB- and module-introspecting tiers it
deliberately EXCLUDES, and why. Each member runs as its own OS process
(`mix <task> --format json <tree args>`) and the aggregate is a consumer of the per-verifier
JSON, so a member that halts the VM, boots the app, or exits 1 WITH a report is a VERDICT, not
a crash:

```json
{"status":"fail","task":"samen.verify.fleet","root":"…","failed_count":1,"verifier_count":5,"violation_count":2,"verifiers":[{"task":"samen.verify.agent_coverage","status":"fail","violation_count":2,"violations":[{"app":null,"kind":null,"message":"…","rule":null}]}]}
```

`status` is `"ok"` only when the roster is non-empty and every member is `"ok"`. A member that
produced no parseable report is recorded as a `runner_error` — `could not be evaluated: exit 1,
no JSON report on stdout` — and FAILS the aggregate, so an UNEVALUABLE verifier is never a
silent pass. An empty roster fails too: an aggregate over nothing certifies nothing.

**Fix:** run `mix samen.verify.fleet` in the cwd, read the `[FAIL]` member(s), then follow THAT
member's own entry in this index. `--root <path>` points the whole roster at another tree (a
scratch copy, a standalone host); it defaults to the cwd and must be a DIRECTORY (a root that
is not one is refused BEFORE any member runs, because the `--source-dirs` members would drop
the missing dirs and report `ok` — a tree that cannot be walked certifies nothing). A MALFORMED
invocation — an unsupported `--format` value, or a mistyped `--rrot` — is reported and exits 1
rather than gating the default tree by accident. `--format json` prints the aggregate as ONE
line of JSON above.

Adversarial twins: `scripts/sabotages/317-fleet-aggregate-status-ignores-failure.patch` (the
aggregate's `status` stops consulting its members, so a failed verifier reads as an `ok` fleet)
and `scripts/sabotages/318-fleet-runner-error-becomes-ok.patch` (an unevaluable member is
reported `ok`, so the fail-closed guarantee is gone). Each names the test that must flip.

## `mix samen.verify.analytics_producer` — the silent-empty-funnel gate (ADR-021)

Runs in every host's own `ci.sh` (the bare command, over the cwd app) and, tree-scoped, in the
ROOT gate's `verifiers` tier and `mix samen.verify.fleet` (`--root`). It is static — source +
config files only, no DB, no boot.

**Errors** (`samen_core/lib/mix/tasks/samen.verify.analytics_producer.ex`):

```text
FAIL: samen.verify.analytics_producer found 1 violation(s):
  • samenerp: mounts the own-org analytics reader (samen_tenant_analytics_routes/2) at
    lib/samenerp_web/router.ex:327 but configures NO product-event emitter — Samen.Analytics.track/1
    persists nothing without `config :samen_core, Samen.Analytics, product_event_resource: <Module>`
    ...
  • samenerp: ... but configures NO :product_event_rollup spec in `config :samen_core, :rollups` ...

FAIL: samen.verify.analytics_producer found 1 violation(s):
  • the analytics-producer scan found NO app dirs under /path — a scan that discovers nothing
    certifies nothing ...
```

**Meaning:** an app's SHIPPED `lib/` mounts the P17 own-org analytics reader
(`samen_tenant_analytics_routes/2`, whose single route renders
`Samen.Web.Tenant.AnalyticsLive` over `paf_product_event_rollup`) but is missing one or both
halves of its product-event producer:

1. **the emitter** — `config :samen_core, Samen.Analytics, product_event_resource: <Module>`.
   Without it `Samen.Analytics.track/1` returns `{:ok, :dropped}` (the documented
   quiet-until-mounted posture), so every framework-emitted event is discarded;
2. **the rollup source** — a `:product_event_rollup` entry in `config :samen_core, :rollups`.
   Without it the `paf_product_event_rollup` table the reader queries is never rebuilt, so it
   stays empty even once the ledger fills.

Either way the `/analytics` page is empty for **every org, forever**, under copy that reads as
"no data yet" — samenerp shipped exactly this (readers mounted in Phase 3, producer never
wired), and nothing in the build said a word, because a mounted reader and a fed reader look
identical on disk, in config, and at boot.

**Fix:** mount the Analytics scope and wire the emitter
(`config :samen_core, Samen.Analytics, product_event_resource: MyApp.Analytics.ProductEvent`)
AND register the domain-sourced `:product_event_rollup` spec in `config :samen_core, :rollups`
(the samenerp/driftwood/pawchart/demo configs are the reference). Or remove the reader mount.
`samenerp/test/analytics_activation_test.exs` proves the same two links end to end.

The `:bad_root` variant means an explicit `--root` names something that is not a directory; the
`:empty_discovery` variant means an explicit tree yielded no app dirs. Both FAIL rather than
skip: a tree that cannot be walked certifies nothing.

**Deliberate carve-out:** `samen_operator_routes/2` always mounts `/operator/analytics`
(`Samen.Web.Operator.AnalyticsLive`), which reads the same `paf` rollup — so an operator-only
host can render the same empty funnel. It is NOT in scope here, because that surface is bundled
into the operator workspace EVERY generated app mounts: requiring a producer for it would make
product analytics mandatory rather than opt-in (the generator would have to mount the Analytics
scope + ledger migration by default). Widening the gate to the operator seed is a separate,
deliberate decision.

Adversarial twin:
`scripts/sabotages/335-analytics-producer-reader-mount-matcher-neutered.patch` (both
`reader_call?/1` clauses return `false`, so the mount matcher fires on nothing and the verifier
prints OK over an unfed reader) — it names the test that must flip.

## `mix samen.verify.flag_cache_wiring` — the silently-off-everywhere gate (ADR-020 §3.3)

Runs in every host's own `ci.sh` (the bare command, over the cwd app) and, tree-scoped, in the
ROOT gate's `verifiers` tier and `mix samen.verify.fleet` (`--root`). It is static — source +
config files only, no DB, no boot.

**Error** (`samen_core/lib/mix/tasks/samen.verify.flag_cache_wiring.ex`):

```text
FAIL: samen.verify.flag_cache_wiring found 1 violation(s):
  • samenerp: mounts FeatureFlag rows (use Samen.Scopes.Primitives) at
    lib/samenerp/primitives.ex:12 but configures NO
    `config :samen_core, Samen.FeatureFlags.Cache, flag_module: <App>.Primitives.FeatureFlag` —
    `Samen.FeatureFlags.Cache` reads its DB seam from THAT app env (not from
    `Samen.FeatureFlags`), so every `evaluate/2` fails SAFE to OFF: rows exist, the operator flag
    admin edits them, and no surface reads them. Wire the cache to the Primitives mount, or remove
    the flag rows.
```

**Meaning:** a host's SHIPPED `lib/` mounts the Primitives scope (it owns a `FeatureFlag`
resource: the operator flag admin lists and edits its rows, and `Cache.invalidate/1` fires on
every write), but none of its config files sets a non-nil
`flag_module` under `config :samen_core, Samen.FeatureFlags.Cache, ...`. The flag ENGINE reads
its DB seam from that app env, not from `Samen.FeatureFlags`, so without it `load_config/2`
returns `{:error, :no_flag_module}` and `evaluate/2` fails SAFE to OFF — for every flag, on every
surface, forever. samenerp shipped exactly this on 2026-12-11: the `ads.server_enabled` row was
created through the audited surface, the admin rendered it as ON, and every page still served
nothing; the `emit:` (analytics) seam WAS configured, which is what made it look wired.

Fail-SAFE is the right default for the engine and the wrong default for a BUILD: a gate that can
never open is inert, and nothing in the build said a word, because a mounted flag table and a
read flag table are identical on disk and at boot.

**Fix:** wire the cache to the Primitives mount
(`config :samen_core, Samen.FeatureFlags.Cache, flag_module: MyApp.Primitives.FeatureFlag`), or
remove the flag rows. The obligation is one-directional: a host that mounts no flag table owes
nothing, and a wired cache on such a host is not a violation. The `:bad_root` and
`:empty_discovery` variants mean the tree could not be walked or yielded no app dirs; both FAIL
rather than skip.

Adversarial twin:
`scripts/sabotages/459-flag-cache-wiring-detection-keyword-form-missed.patch` (the cache options
are read only in a map spelling, so a correctly wired host — the documented keyword form — reads
as unwired and the green proof goes red) — it names the tests that must flip.

## `mix samen.verify.db_boot` — the tolerant-boot gate (`Samen.TestDb`)

Runs tree-scoped in the ROOT gate's `verifiers` tier and in `mix samen.verify.fleet`
(`--root`). It is static — source files only, no DB, no boot.

**Errors** (`samen_core/lib/mix/tasks/samen.verify.db_boot.ex`):

```text
FAIL: samen.verify.db_boot found 1 violation(s):
  • pawchart: pawchart/priv/anti_tautology_probe.exs:22 boots the database BY HAND
    (`Ecto.Adapters.Postgres.storage_up`) — route it through the shared tolerant boot
    `Samen.TestDb.boot!/2` ...

FAIL: samen.verify.db_boot found 1 violation(s):
  • demo: demo/test/test_helper.exs is an emitted/host harness that never routes its database
    boot through `Samen.TestDb` ...
```

**Meaning:** a harness that owns a database — the emitted `test_helper` / `ci_bootstrap` /
`anti_tautology_probe`, a vertical's own copy of those, a host `test_helper.exs`, a
`test/support/` harness — reaches the adapter's storage API directly instead of the ONE shared
tolerant boot. `:ok = Ecto.Adapters.Postgres.storage_up(...)` hard-matches
`{:error, :already_up}` whenever the drop was refused (the previous BEAM's pool is still
closing on the database), so the harness MatchErrors at its own boot line, before a single
assertion. That is not hypothetical: on 2026-10-20 the PawChart and SamenERP anti-tautology
probes died exactly there under the root gate, reporting a boot crash instead of a verdict.
A green run cannot reveal the regression, which is why this gate exists.

**Fix:** replace the hand-rolled drop/create/start/migrate with `Samen.TestDb.boot!(Repo)`, or
with `Samen.TestDb.ensure_up!(Repo)` + start + `Ecto.Migrator.run` when something must happen
BETWEEN create and migrate (samen_core's test helper does exactly that for its `pgvector`
pre-check). A `test/support/` harness passes its explicit scratch `config` to
`Samen.TestDb.ensure_up!/1` instead of hand-rolling `storage_down`/`storage_up`.

The `:bad_root` and `:empty_discovery` variants fail closed like every tree-scoped gate: a
root that is not a directory, a tree with no app, or an app with no harness file certifies
nothing. DB-LESS `test_helper.exs` files (`samen_web`'s and the adapter packages' — a KMS dir
plus `ExUnit.start()`) are correctly exempt: a helper owes the call once its code shows a boot
signal (`storage_up`/`storage_down`, `Ecto.Migrator.run`, or the helper itself). Comments are
ignored line-wise, because the emitted templates legitimately quote the old pattern in prose.

Adversarial twin:
`scripts/sabotages/367-db-boot-verifier-raw-matcher-neutered.patch` (the raw-boot pattern stops
matching a real `storage_up`, so a hand-rolled boot in a file whose name is not a known harness
reads as "no violation") — it names the three tests that must flip.

## `Samen.TestDb.boot!/2` — the migration pool (a sandbox cannot migrate itself)

**Symptom** (2026-11-02 root gate, demo's `mix test --only adversarial` step — four sibling app
gates running concurrently against one Postgres):

```text
** (DBConnection.ConnectionError) could not checkout the connection owned by #PID<0.94.0> (:erlang).
   ... Reason: [Elixir.Demo.Repo] connection not available and request was dropped from queue
   after 5978ms.
    (samen_core 0.1.0) lib/samen/test_db.ex:114: Samen.TestDb.boot!/2
    test/test_helper.exs:18: (file)
```

**Meaning:** `Ecto.Migrator` asks the repo for **two** connections at once (its own guard says
so: "one connection to maintain a lock and another to run migrations"). Every host test config
sets `pool: Ecto.Adapters.SQL.Sandbox`, and `boot!` used to start that pool and migrate through
it. A sandbox gives each owner a **single-connection proxy**, so the migrator's second request
was redirected to its own busy proxy and queued until the 6s checkout timeout — a boot crash
with no assertion run, only when the pool was unlucky. The same boot also dropped the database
under a pool that was already running whenever a host had one.

**Fix:** `boot!/2` now (1) stops a pool that is already running — and REFUSES loudly if a
supervisor keeps restarting it, rather than dropping the database under it — and (2) migrates
through a pool of the boot's OWN (`DBConnection.ConnectionPool`, Ecto's minimum two
connections), then starts the repo on its configured pool. The suite always finds its sandbox;
the migrator never touches it. Observed side effect: demo's boot dropped from ~114s to ~46s
(no 20-connection sandbox array, no ownership proxy churn).

Proofs: `samen_core/test/test_db_test.exs` — a canary table disappears across `boot!/2`
(proving the drop really happened, not a best-effort no-op under a live pool), the repo comes
back on the configured pool (`Sandbox.mode/2` succeeds), and a supervised pool is refused.
