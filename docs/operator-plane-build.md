# Operator / SaaS-company plane — BUILD report (ADR-010)

**Status:** GREEN. The operator / control-plane surfaces are built framework-level in
`samen_web` exactly per ADR-010. The SaaS company is itself an org — the OPERATOR ORG —
running the same universal scopes, whose accounts/customers/requesters ARE the tenant orgs.

- `mix compile --warnings-as-errors` clean (samen_web + driftwood, dev + test).
- **samen_web: 67 tests pass** (43 baseline + 24 new operator tests), incl. the mandatory
  identity-line test.
- **samen_core UNTOUCHED (842 green).** Zero kernel code changes; the only appends are
  abbrev-registry rows (data, the sanctioned append — ADR-006).
- **Root `ci.sh` GREEN end-to-end** before and after (spikes · samen_core 842 · samen_web 67 ·
  demo · driftwood 20-step + game-day · pawchart 17-step).
- Driftwood self-verify (booted, PORT=4033): `/operator/accounts` · `/billing` · `/desk` all
  render the SaaS's own book of business with tenant-admin PII **in the clear**, no vault token
  leak.

---

## What shipped

### Framework layer — `samen_web` (the deliverable; the vertical only proves it)

| Module | Role |
|---|---|
| `Samen.Web.Operator` | The context: resolves the well-known operator org id (label → app-env → single seeded Org row) and builds the **operator-org TENANT-plane scope** — the identity-line hinge. |
| `Samen.Web.Operator.Reads` | One read layer over the three scopes; assembles "accounts" (Org + admin Users + Subscription + open tickets), platform billing (subs/invoices/dunning/MRR), and the desk (tenant-filed tickets + requester + agent). Inherits the ADR-009 masking invariant (never reveals, never unwraps a `%Masked{}`). |
| `Samen.Web.Operator.AccountsLive` | Operator CRM — accounts = tenant orgs; primary contact = the tenant-admin (PII clear); health/plan/MRR/seats; "Open account →" drill link. |
| `Samen.Web.Operator.PlatformBillingLive` | Platform billing — per-tenant subscriptions-to-the-SaaS (customer clear), invoices, dunning/past-due, total platform MRR. |
| `Samen.Web.Operator.DeskLive` | SaaS help desk — tickets tenants file WITH the SaaS; requester = tenant-admin (clear); SLA/priority; SaaS agent assignee (clear). |
| `Samen.Web.Operator.Live` | Shared operator sidebar + the four-tab nav (Accounts · Platform billing · Desk · Portfolio) + PII render helpers (never unwrap). |
| `Samen.Web.Router.samen_operator_routes/2` | Sibling of `samen_module_routes/3`: one-line host mount of the operator workspace. New `:operator` `scope_kind` on `Samen.Web.Mount` (a one-line union append). |

### Vertical proof — `driftwood` (proves the mount API; not the implementation)

- `Driftwood.Operator` — a new domain: a SECOND mount of Identity + Billing + Support (fresh
  `do*/dp*/dq*` abbrevs). Driftwood's FIRST Identity mount — correct, because the operator's
  accounts ARE `Identity.Org`s.
- Migration `20260708140000_mount_operator_scopes.exs` (21 operator tables, catalog-in-tx).
- `Driftwood.OperatorSeeds` — stands up the operator org's book of business OVER the two
  EXISTING tenant orgs (Blue Ridge + Summit): each an account Org (slug = tenant_org_id
  back-ref) + tenant-admin User + admin Membership + Customer/Subscription/Plan/Price/Invoice
  (one past-due) + 2 desk tickets whose requester is the tenant-admin. Wired into
  `Driftwood.Seeds.dev_seed/0`.
- Router: `samen_operator_routes(Driftwood.Operator, repo: Driftwood.Repo, operator_org_id: …,
  include_aggregate: false)` — three lines of data, zero UI code. `config :driftwood,
  operator_org_id: …`.

---

## The surface API — how a host mounts the operator workspace

One line over the host's operator namespace (a domain that mounted Identity + Billing +
Support):

```elixir
import Samen.Web.Router

scope "/" do
  pipe_through :browser

  samen_operator_routes Driftwood.Operator,
    repo: Driftwood.Repo,
    operator_org_id: "…",        # else resolved via app-env or the single seeded Org row
    include_aggregate: false,     # host wires its own vertical-shaped token-blind aggregate
    labels: %{operator_workspace: "Samen SaaS", operator_glyph: "S"}
end
```

Mounts `/operator/accounts`, `/operator/billing`, `/operator/desk`. The operator seat is the
operator org over its OWN book of business on the **TENANT plane** (PII of the SaaS's own
customers — the tenant-admins — CLEAR). Crossing to a tenant's masked downstream world is the
explicit "Open account" impersonation link (the existing ADR-009 `plane: :operator` path).

---

## THE IDENTITY LINE — enforced by construction, and TESTED (the load-bearing result)

The line is the **composition of two already-tested kernel primitives**, with NO new masking
code:

| Population | Actor | `OrgScope` → | `PiiResolution` (`plane_of`) → |
|---|---|---|---|
| (1) SaaS's own book of business (tenant-org accounts + tenant-ADMINS) | `%{org_id: operator_org_id, plane: :tenant}` (`Samen.Web.Operator.scope/1`) | operator org's OWN rows | `:tenant` → **CLEAR** (own-org PII, no grant) |
| (2) A tenant's DOWNSTREAM end-customers | `%{org_id: tenant_org_id, plane: :operator, impersonation: %{…}}` (ADR-009) | the target tenant's rows | `:operator` + impersonated → `%Masked{}` → **`••••`** |

Separated ALSO by a mount boundary (operator namespace vs vertical namespace) — belt and
suspenders. `Org` carries no PII, so the account grouping is a trusted non-PII read; ALL
PII-bearing joins (Users/Customers/Agents/Messages) go through the `PiiResolution` chokepoint on
the tenant plane.

### Identity-line test result — `test/samen/web/operator_identity_line_test.exs` — 6/6 GREEN

- **CLEAR side (population 1):** operator `/operator/accounts` renders the tenant-admin
  `Reginald Adminclear` + email **in the clear**; no `••••` on the operator's own plane. ✓
- **MASKED side (population 2):** on the SAME seeded data, the same account's downstream CRM via
  the ADR-009 impersonation mount renders the tenant END-customer `Aurelia Sentinelson` as
  `••••`; the plaintext name/email/phone are **absent**. ✓
- **RED PATH:** the impersonation render never leaks a `vt_`/`pii_` vault token. ✓
- **CROSS-LEAK:** the operator accounts view surfaces the account (the tenant org) but NEVER the
  tenant's downstream contacts. ✓
- **CROSS-MOUNT REFUSAL:** the operator-org tenant-plane actor reading the VERTICAL namespace
  returns **zero rows** (the seeded end-customer exists on the tenant's own scope — proving the
  empty result is an `OrgScope` refusal, not an empty DB). ✓

Additional operator tests (all green):
- `operator_accounts_render_test.exs` (5) — accounts = tenant orgs, primary contact clear,
  MRR/seats/health joins, Open-account back-reference.
- `operator_billing_render_test.exs` (4) — per-tenant subs (customer clear), platform-MRR sum,
  dunning/past-due, **§4b.1 reconciliation** (operator-plane MRR == token-blind aggregate MRR on
  the unsuppressed seed).
- `operator_desk_render_test.exs` (4) — tenant-filed tickets, requester (tenant-admin) clear,
  SaaS agent assignee clear, SLA/priority.
- `operator_context_test.exs` (6) — org-id resolution, the operator-org tenant-plane scope, the
  impersonation-plane crossing, the `samen_operator_routes` macro (aggregate off by default /
  on via `include_aggregate: true`).

---

## Booted driftwood self-verify (PORT=4033, `mix driftwood.seed`)

- `/operator/accounts` — Blue Ridge Logistics + Summit Freight Partners as accounts; primary
  contacts **Marlene Okafor** / **Desmond Vlahos** + emails **in the clear**; health pills;
  Platform MRR **$5500.00** (sum of both active subscriptions). Screenshot: `/tmp/operator_accounts.png`.
- `/operator/billing` — Platform MRR $5500, subscriptions (customer clear, Growth plan),
  dunning/past-due invoices surfaced.
- `/operator/desk` — tickets tenants filed ("Cannot invite a second admin", "Invoice PDF export
  failing"); requester = tenant-admin **clear**; assignee = SaaS agent **Priya Nakamura** clear;
  priority/SLA. Vault-token leak scan: **0**.

---

## Live check — the act-as switcher lists only member orgs (2026-12-14, repeatable)

What to prove: `POST /session/org/<id>` refuses a non-member org on an armed host, so the
"Act as a tenant →" switcher must offer only orgs the signed-in operator belongs to, and no
rows when the operator belongs to none. This is production data: keep the window short.

1. **Record the baseline.** Note the two spine row counts, so you can prove you put them back:

       docker exec samenerp-db-1 psql -U postgres -d samenerp -At \
         -c "select (select count(*) from eou_user), (select count(*) from eom_membership);"

2. **Sign in** at `/login` as the operator, then open `/operator/accounts`. Without a
   membership the switcher shows only `← Samenerp Ops (operator)`.

3. **Grant a temporary membership** for one tenant org. Read the operator's credential first:

       select eou_id, eou_credential_id from eou_user where eou_org_id='0f000000-0000-4000-8000-0000000000aa';

   Then run a script in the app container (the same write path the seeds use — `Op.User` in the
   tenant org with `credential_id` forced, plus an `admin` `Op.Membership` for that row). Put
   this in `grant.exs`:

   ```elixir
   require Ash.Query
   {:ok, _} = Application.ensure_all_started(:samenerp)
   alias Samenerp.Operator, as: Op

   cred_id = "<eou_credential_id from above>"
   org_id = "<tenant_org_id>"

   user =
     Op.User
     |> Ash.Changeset.for_create(:create, %{org_id: org_id, handle: "Temp act-as check"},
       authorize?: false)
     |> Ash.Changeset.force_change_attribute(:credential_id, cred_id)
     |> Ash.create!(authorize?: false)

   membership =
     Op.Membership
     |> Ash.Changeset.for_create(:create, %{org_id: org_id, user_id: user.id, role: :admin},
       authorize?: false)
     |> Ash.create!(authorize?: false)

   IO.puts("GRANT user_id=#{user.id} membership_id=#{membership.id}")
   ```

   A reference for the same shape (two rows, same-org `User` carrying the credential) is
   `grant_tenant_membership!/2` in `samenerp/test/operator_act_as_erp_accounts_test.exs` —
   the suite uses that helper to prove the armed act-as path.

   Copy it over and run it:

       docker cp grant.exs samenerp-app-1:/app/grant.exs
       docker exec -e PHX_SERVER=false samenerp-app-1 \
         /app/samenerp/bin/samenerp eval 'Code.eval_file("/app/grant.exs")'

   The script prints the new user and membership ids. Keep them for step 5.

4. **Read the menu markup** after a reload of `/operator/accounts`. Open the sidebar and read
   `document.querySelector('aside details.ws-switcher').outerHTML`. Expect exactly ONE tenant
   form, `POST /session/org/<tenant_org_id>?return_to=…` named after the member org, then the
   separator and `← Samenerp Ops (operator)`. No other org name and no other org id is in the
   sidebar. Without step 3 there is no `details.ws-switcher` at all.

5. **Remove the membership**, then the user row, by the ids from step 3. `cleanup.exs`:

   ```elixir
   require Ash.Query
   {:ok, _} = Application.ensure_all_started(:samenerp)
   alias Samenerp.Operator, as: Op

   for {mod, id} <- [
         {Op.Membership, "<membership_id from step 3>"},
         {Op.User, "<user_id from step 3>"}
       ] do
     case mod |> Ash.Query.filter(id == ^id) |> Ash.read!(authorize?: false) do
       [row] -> Ash.destroy!(row, authorize?: false); IO.puts("DESTROYED #{inspect(mod)} #{row.id}")
       _ -> IO.puts("already gone: #{inspect(mod)} #{id}")
     end
   end
   ```

   Run it the same way as step 3, with `cleanup.exs` in place of `grant.exs`.

6. **Confirm you are back:** rerun the counts from step 1 (same numbers), then reload. The
   switcher is gone and the menu is `← Samenerp Ops (operator)` again.

7. **Delete the scripts** from `/app` in the container and from the server `/tmp`.

Observed 2026-12-14 on `samenerp.kubeworkz.io` (commit `11c035c9`): no membership gave the
operator-only menu; the Gridworkz membership gave one row, `Gridworkz`, with the other five
orgs' names and ids absent from the sidebar; removal restored the baseline counts (7 users,
8 memberships) and the empty menu.

## Create an operator-console login (repeatable)

`Samenerp.Seeds.ensure_admin!/1` is the one write path. It resolves the credential by the
current blind-index key for the email. When none exists it creates a credential (password
hashed, `verified_at` set — no email round-trip is needed to sign in), an operator-org
`User` that points at it, and an `owner` membership (`owner` maps to the `operator_admin`
role in `Samenerp.OperatorAuthz`). It is idempotent and it NEVER resets the password of an
existing credential.

Sign-in is email + password only (no GitHub OAuth). A non-mailbox address, such as one at
`github.com`, signs in fine; verify and reset email just do not arrive there.

1. Write `create_login.exs` on the server. Keep it mode 600 — the file carries the password.
   The password must be at least 8 characters (or use `openssl rand -hex 16`):

   ```elixir
   {:ok, _} = Application.ensure_all_started(:samenerp)

   {:ok, %{org: org, user: user, credential: cred}} =
     Samenerp.Seeds.ensure_admin!(
       email: "kubeworkz@github.com",
       password: "<the password>",
       first_name: "Kubeworkz",
       last_name: "Admin"
     )

   IO.puts("OK org=#{org.id} user=#{user.id} credential=#{cred.id}")
   ```

2. Run it, then remove the file from the container and from the server:

       chmod 600 create_login.exs
       docker cp create_login.exs samenerp-app-1:/app/create_login.exs
       docker exec -e PHX_SERVER=false samenerp-app-1 \
         /app/samenerp/bin/samenerp eval 'Code.eval_file("/app/create_login.exs")'
       docker exec -u root samenerp-app-1 rm -f /app/create_login.exs
       rm -f create_login.exs

   Expect `OK org=0f000000-0000-4000-8000-0000000000aa user=<id> credential=<id>`.

3. Sign in at `/login` with that email and password. Expect `POST /login` → 302 to
   `/operator/accounts`, then 200 with the accounts list. The "Act as a tenant →" switcher
   stays hidden until the user also holds a tenant membership (see the runbook above).

4. **Delete the login.** To reset the password, delete the login first and repeat steps 1–2
   with a new password (`ensure_admin!/1` leaves an existing credential's password
   untouched). `remove_login.exs` deletes one email's login in foreign-key order —
   sessions, auth tokens, user identities, then memberships, the user, the credential:

   ```elixir
   {:ok, _} = Application.ensure_all_started(:samenerp)
   alias Samenerp.Operator, as: Op
   require Ash.Query

   email = "kubeworkz@github.com"
   {:ok, bidx} = Samen.Auth.BlindIndex.compute(email)

   creds = Op.Credential |> Ash.Query.filter(email_bidx == ^bidx) |> Ash.read!(authorize?: false)

   for cred <- creds do
     for mod <- [Op.Session, Op.AuthToken, Op.UserIdentity],
         row <- Ash.read!(mod |> Ash.Query.filter(credential_id == ^cred.id), authorize?: false) do
       Ash.destroy!(row, authorize?: false)
     end

     users = Op.User |> Ash.Query.filter(credential_id == ^cred.id) |> Ash.read!(authorize?: false)

     for user <- users do
       for m <- Ash.read!(Op.Membership |> Ash.Query.filter(user_id == ^user.id), authorize?: false) do
         Ash.destroy!(m, authorize?: false)
       end

       Ash.destroy!(user, authorize?: false)
     end

     Ash.destroy!(cred, authorize?: false)
     IO.puts("DELETED credential=#{cred.id}")
   end
   ```

   Run it the same way as step 2, with `remove_login.exs` in place of `create_login.exs`.
   An email with no login prints nothing; an existing login prints `DELETED credential=<id>`.

Observed 2026-12-15 on `samenerp.kubeworkz.io` (commit `1ddc029e`): `ensure_admin!` created
credential `23f02cef-d5b4-452f-a1cb-4e144645a246`, user `98742150-982d-4643-a111-fe0b484e4a31`
and one `owner` membership for `kubeworkz@github.com`; `POST /login` answered 302 to
`/operator/accounts`, and that page answered 200.

Observed 2026-12-15: the same runbook's delete path was run on a throwaway login.
`ensure_admin!` created it, a sign-in at `/login` created one session row, and
`remove_login.exs` printed `DELETED credential=<id>` and removed the session, membership,
user and credential rows. `POST /login` for that email then answered 302 to
`/login?error=1`, and the row counts returned to the baseline. The
`kubeworkz@github.com` login was not touched.

---

## Constraints honored

1. **NEVER ran git.** ✓
2. **samen_core code UNTOUCHED (842 green).** ✓ Only abbrev-registry rows appended (42:
   21 `Samen.WebTest.Operator.*` + 21 `Driftwood.Operator.*`), the sanctioned data append.
3. **Framework-level in samen_web; the vertical mounts it.** ✓ All new logic is
   `Samen.Web.Operator.*` + the `samen_operator_routes` macro + the one-line `:operator`
   `scope_kind` union append. Driftwood gains one domain + one migration + one seed + one
   router line + config.
4. **Masking by construction via `PiiResolution` — no plaintext bypass.** ✓ Population (1) clear
   is the tenant-plane resolver branch (reused verbatim); population (2) masked is the
   operator/impersonation branch (reused verbatim). `Samen.Web.Operator.Reads` never reveals,
   never unwraps a `%Masked{}`.
5. **`--warnings-as-errors` clean; all suites + `ci.sh` green before + after.** ✓ Root
   `ci.sh` exits 0.

## Files

- `samen_web/lib/samen/web/operator.ex`, `operator/reads.ex`, `operator/live.ex`,
  `operator/accounts_live.ex`, `operator/platform_billing_live.ex`, `operator/desk_live.ex`
- `samen_web/lib/samen/web/router.ex` (`samen_operator_routes/2`), `mount.ex` (`:operator` kind)
- `samen_web/test/support/{operator.ex,operator_seeds.ex}`, `data_case.ex` (`build_operator_mount/2`)
- `samen_web/priv/repo/migrations/20260708140000_mount_operator_scopes.exs`
- `samen_web/test/samen/web/operator_{identity_line,accounts_render,billing_render,desk_render,context}_test.exs`
- `driftwood/lib/driftwood/{operator.ex,operator_seeds.ex}`, `lib/driftwood_web/router.ex`,
  `config/config.exs`, `lib/driftwood/seeds.ex`, `schema.dict.json`,
  `priv/repo/migrations/20260708140000_mount_operator_scopes.exs`
- `samen_core/priv/abbrev_registry.json` (append-only rows; NO code change)
