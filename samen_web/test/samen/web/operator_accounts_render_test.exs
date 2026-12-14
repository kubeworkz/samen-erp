defmodule Samen.Web.OperatorAccountsRenderTest do
  @moduledoc """
  Framework OPERATOR / Accounts render tests (ADR-010 §4a) against the standalone operator
  test-support host. Proves the operator CRM surface: each account IS a tenant org, primary
  contact = the tenant-admin (PII CLEAR), MRR/seats joined from the operator Billing scope.
  """
  use Samen.WebTest.DataCase, async: false

  alias Samen.WebTest.Operator.Seeds, as: OpSeeds

  setup do
    seed = OpSeeds.seed_all(tenants: 2)
    %{seed: seed}
  end

  test "/operator/accounts renders the app shell + accounts as tenant orgs", %{seed: seed} do
    mount = build_operator_mount(seed.operator_org_id)
    html = render_live(Samen.Web.Operator.AccountsLive, mount, [])

    assert html =~ ~s(class="app")
    assert html =~ "<table>"
    # Accounts ARE tenant orgs — the seeded account org names render.
    assert html =~ "Blue Ridge Logistics 1"
    assert html =~ "account-row"
  end

  test "primary contact = the tenant-admin, PII CLEAR (the SaaS's own customer)", %{seed: seed} do
    mount = build_operator_mount(seed.operator_org_id)
    html = render_live(Samen.Web.Operator.AccountsLive, mount, [])

    # Population (1): the tenant-ADMIN name/email in the clear — the SaaS owns this PII.
    assert html =~ OpSeeds.admin_full_name()
    assert html =~ OpSeeds.admin_email()
    # No masked marker on the clear operator plane (accounts view).
    refute html =~ "••••"
  end

  test "MRR + seats + health join from the operator Billing scope (ADR-019 composite, dunning-coherent)",
       %{seed: seed} do
    mount = build_operator_mount(seed.operator_org_id)
    html = render_live(Samen.Web.Operator.AccountsLive, mount, [])

    # MRR from the monthly price ($499.00) is joined onto the account row.
    assert html =~ "$499.00"
    # Platform-MRR metric card is present and non-zero.
    assert html =~ "Platform MRR"

    # THE INCOHERENCE FIX (AC-G17-2, the gate-flagged case): EVERY seeded account
    # carries a past-due invoice — including account 1, whose subscription is
    # :active. The old status pill rendered it "healthy" while Billing showed
    # dunning; the ADR-019 composite may not. The health pills carry band + score
    # and NO healthy pill exists on the page.
    assert html =~ ~r/>\s*at risk ·\s*\d+\s*</
    refute html =~ ~r/>\s*healthy ·/

    # The health pill IS the drill-down link (AC-G17-4).
    assert html =~ "account-drill"
    assert html =~ "/operator/accounts/"
  end

  test "each account offers the two-grade drill-in (ADR-013 §5.2 — act-as + impersonate)", %{
    seed: seed
  } do
    mount = build_operator_mount(seed.operator_org_id)
    html = render_live(Samen.Web.Operator.AccountsLive, mount, [])

    # (1) "Open account →" = act-as / CLEAR — sets the session current org via the framework
    # SessionController and lands in the tenant workspace (TENANT plane). This test mount is
    # DISARMED (test env), so the `?org=` convenience is unchanged and the control is offered.
    assert html =~ "open-account"
    assert html =~ "/session/org/#{seed.tenant_org_id}?return_to="

    # (2) "Impersonate (masked) →" is a HOST-LOCAL page, offered only by a host that declares
    # `:impersonate_path`. This mount declares none, so the row must NOT link one (the default
    # `/operator/impersonate` answered "Not Found" on every host that mounts no such page).
    refute html =~ "impersonate-account"

    hosted =
      build_operator_mount(seed.operator_org_id,
        labels: %{impersonate_path: "/operator/impersonate"}
      )
      |> then(&render_live(Samen.Web.Operator.AccountsLive, &1, []))

    assert hosted =~ "impersonate-account"
    # The drill-in re-gates `org_id` on every mount, so that is the param it reads: `?org=` was
    # silently ignored and the page fell into its access-denied state.
    assert hosted =~ "/operator/impersonate?org_id=#{seed.tenant_org_id}"
  end

  test "an ARMED host withholds act-as for an org the session is not a member of", %{seed: seed} do
    prev = Application.get_env(:samen_web_test, :auth_required?)
    Application.put_env(:samen_web_test, :auth_required?, true)

    on_exit(fn ->
      case prev do
        nil -> Application.delete_env(:samen_web_test, :auth_required?)
        value -> Application.put_env(:samen_web_test, :auth_required?, value)
      end
    end)

    # `:samen_web_test` is the scratch host this mount names, so the arm above is the posture
    # the mount resolves (`Samen.Web.TenantGate.armed?/1`).
    mount = build_operator_mount(seed.operator_org_id, labels: %{otp_app: :samen_web_test})
    assert Samen.Web.CurrentOrg.tenant_gate_armed?(mount)

    html = render_live(Samen.Web.Operator.AccountsLive, mount, [])

    # The account still lists...
    assert html =~ "account-row"
    # ...but the session write would answer 403 ("You are not a member of that workspace."),
    # so the control is withheld instead of offered.
    refute html =~ "open-account"
  end

  test "the act-as landing is the mount's :tenant_landing label — never a hardcoded vertical path",
       %{
         seed: seed
       } do
    # The RENDERED twin of the sidebar footer's "Act as a tenant →" switcher: both read
    # `Samen.Web.Operator.act_as_landing/1`, so the two grades of entry cannot land in different
    # places. It used to be the literal `/broker` (driftwood's console) — on any host that routes
    # no such path, the POST switched the org and THEN redirected into "Not Found".
    mount =
      build_operator_mount(seed.operator_org_id, labels: %{tenant_landing: "/crm/dashboard"})

    html = render_live(Samen.Web.Operator.AccountsLive, mount, [])

    expected =
      "/session/org/#{seed.tenant_org_id}?return_to=#{URI.encode_www_form("/crm/dashboard")}"

    assert html =~ expected
    refute html =~ "broker"
  end

  test "no operator org resolved → the empty-state renders (no crash)", %{} do
    mount = build_operator_mount(Ash.UUID.generate())
    html = render_live(Samen.Web.Operator.AccountsLive, mount, [])

    # A resolvable-but-empty operator org: no accounts, but structurally correct.
    assert html =~ ~s(class="app")
    assert html =~ "Accounts"
  end
end
