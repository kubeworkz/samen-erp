defmodule Samen.Web.OperatorAccountsCrudTest do
  @moduledoc """
  A3 WIRING (operator batch) — `Samen.Web.Operator.AccountsLive` on the A2 kit contract
  (`ListLive` + `list_view` + `simple_form`/`modal`). The account row is a non-PII `Org`
  (name/plan/slug — ADR-010 §8.3); the PII-bearing joins (tenant-admin name/email) are
  proven CLEAR/masked in `operator_accounts_render_test.exs` + the identity-line test,
  which exercise the SAME render path.

    * **CRUD (AC-G1-1/2)** — "New account" is a REAL button opening the modal +
      `simple_form` over the Identity `Org` CREATE (the one sanctioned account write);
      an INVALID submit (missing required name) renders inline errors and persists
      NOTHING; a VALID submit persists + refreshes the bounded list. There is
      deliberately NO account delete (the Org anchor's destroy is `OrgIsSelf`-gated;
      the domain defines no operator offboarding action) — asserted absent.
    * **Bounded read (AC-G1-5)** — `accounts_page/3` passes `bounded!/4` non-vacuously;
      a 55-account book NEVER loads the full set; keyset next/prev + sort + filter work
      on the REAL page; the sort red path refuses an undeclared field.
    * **Impersonation-plane posture (belt)** — a `plane: :operator` mount renders NO
      write affordance (`Samen.Web.Operator.Live.writable?/1`).
  """
  use Samen.WebTest.DataCase, async: false

  alias Samen.Web.ListLive
  alias Samen.Web.Operator.AccountsLive
  alias Samen.Web.Operator.Reads
  alias Samen.Web.Reads, as: WebReads
  alias Samen.WebTest.Operator, as: Op

  # -- harness -------------------------------------------------------------------

  # A LIGHT operator book: just the operator Org anchor (well-known id), no heavy
  # cross-namespace seed — these tests exercise the Org list + create, not the joins.
  defp seed_operator_org do
    org =
      Op.Org
      |> Ash.Changeset.for_create(:create, %{name: "Samen SaaS, Inc.", plan: "operator"},
        authorize?: false
      )
      |> Ash.create!()

    org
    |> Ash.Changeset.for_update(:update, %{org_id: org.id}, authorize?: false)
    |> Ash.update!()
  end

  defp seed_accounts(operator_org_id, n) do
    for i <- 1..n do
      Op.Org
      |> Ash.Changeset.for_create(
        :create,
        %{
          org_id: operator_org_id,
          name: "Account #{String.pad_leading(to_string(i), 2, "0")}",
          plan: "growth"
        },
        authorize?: false
      )
      |> Ash.create!()
    end
  end

  defp mount_socket(mount) do
    %Phoenix.LiveView.Socket{}
    |> Phoenix.Component.assign(:samen_mount, mount)
    |> Phoenix.Component.assign(:samen_acting_as, false)
    |> AccountsLive.load()
  end

  defp html(socket), do: render_html(AccountsLive, socket.assigns)

  defp event(socket, name, params) do
    {:noreply, socket} = AccountsLive.handle_event(name, params, socket)
    socket
  end

  defp list_event(socket, name, params) do
    {:noreply, socket} = ListLive.handle_list_event(name, params, socket)
    socket
  end

  defp account_count(operator_org_id) do
    Op.Org
    |> Ash.Query.ensure_selected([:org_id])
    |> Ash.read!(authorize?: false)
    |> Enum.count(&(&1.org_id == operator_org_id and &1.id != operator_org_id))
  end

  # ---------------------------------------------------------------------------
  # Create — green + red (AC-G1-1/2)
  # ---------------------------------------------------------------------------

  test "New account opens the modal; a VALID submit persists and refreshes the bounded list" do
    op = seed_operator_org()
    socket = mount_socket(build_operator_mount(op.id))

    rendered = html(socket)
    assert rendered =~ ~s(id="new-account")
    assert rendered =~ ~s(phx-click="new_account")

    socket = event(socket, "new_account", %{})
    rendered = html(socket)
    assert rendered =~ ~s(role="dialog")
    assert rendered =~ ~s(id="new-account-form")
    assert rendered =~ ~s(name="form[name]")

    socket =
      event(socket, "save_new", %{"form" => %{"name" => "Cascade Freight Co", "plan" => "growth"}})

    refute socket.assigns.show_new
    assert account_count(op.id) == 1
    rendered = html(socket)
    assert rendered =~ "Cascade Freight Co"
  end

  test "a created account MINTS its tenant back-reference (slug = its own org id), so the row can be opened" do
    op = seed_operator_org()
    # The host mounts the masked drill-in, so the row carries both grades of entry.
    mount = build_operator_mount(op.id, labels: %{impersonate_path: "/operator/impersonate"})

    # The pre-fix shape, pinned: an account row with `slug: nil` lists but carries no act-as
    # target — every account-addressed surface ("Open account →", masked impersonate, the
    # drill-in back-links via `Reads.account_for_tenant/3`) keys on `Org.slug` (ADR-010
    # Bridge-B). `seed_accounts/2` is that shape.
    seed_accounts(op.id, 1)
    seeded = html(mount_socket(mount))
    assert seeded =~ "Account 01"
    refute seeded =~ "impersonate-account"

    socket =
      mount_socket(mount)
      |> event("new_account", %{})
      |> event("save_new", %{"form" => %{"name" => "Cascade Freight Co", "plan" => "growth"}})

    row = Enum.find(socket.assigns.page.items, &(&1.name == "Cascade Freight Co"))
    account = Ash.get!(Op.Org, row.id, authorize?: false)

    # An operator-created account IS a tenant org (its own id is what the provisioning seam
    # provisions its workspace under), so the back-reference is its OWN id — not a second
    # minted tenant row.
    assert account.slug == account.id
    assert account_count(op.id) == 2

    # ...and the console row now renders the act-as/impersonate handles the slug unlocks.
    rendered = html(socket)
    assert rendered =~ "/session/org/#{account.id}?return_to="
    assert rendered =~ "impersonate-account"
    assert rendered =~ "?org_id=#{account.id}"
  end

  test "the boot backfill stamps a legacy slug-nil account so it opens, and leaves an already-stamped row untouched" do
    op = seed_operator_org()
    mount = build_operator_mount(op.id, labels: %{impersonate_path: "/operator/impersonate"})

    # The legacy shape (created before the console minted the reference), plus an
    # ALREADY-STAMPED account in the SIGNUP-MIRROR shape: its slug is the TENANT org's id,
    # never its own — so a repair that rewrote it would be visible.
    [legacy, already_stamped] = seed_accounts(op.id, 2)

    already_stamped =
      already_stamped
      |> Ash.Changeset.for_update(:update, %{slug: "tenant-#{already_stamped.id}"},
        authorize?: false
      )
      |> Ash.update!()

    # RED — the legacy row lists but has no act-as/impersonate handle (the reported gap);
    # the stamped row is already openable.
    rendered = html(mount_socket(mount))
    assert rendered =~ "Account 01"
    refute rendered =~ "/session/org/#{legacy.id}"
    refute rendered =~ "?org_id=#{legacy.id}"
    assert rendered =~ "/session/org/#{already_stamped.slug}"

    assert :ok = Samen.Web.Operator.backfill_tenant_back_references!(mount)

    # GREEN — the legacy row's missing back-reference is its OWN id...
    assert Ash.get!(Op.Org, legacy.id, authorize?: false).slug == legacy.id

    # ...and the already-stamped row still carries ITS tenant id, not its own: untouched.
    assert Ash.get!(Op.Org, already_stamped.id, authorize?: false).slug == already_stamped.slug

    rendered = html(mount_socket(mount))
    assert rendered =~ "/session/org/#{legacy.id}?return_to="
    assert rendered =~ "?org_id=#{legacy.id}"

    # Replaying the boot sweep changes nothing.
    assert :ok = Samen.Web.Operator.backfill_tenant_back_references!(mount)
    assert Ash.get!(Op.Org, legacy.id, authorize?: false).slug == legacy.id
    assert Ash.get!(Op.Org, already_stamped.id, authorize?: false).slug == already_stamped.slug
  end

  test "RED PATH (AC-G1-2): an INVALID submit (missing required name) shows inline errors and persists NOTHING" do
    op = seed_operator_org()
    socket = mount_socket(build_operator_mount(op.id)) |> event("new_account", %{})

    socket = event(socket, "save_new", %{"form" => %{"name" => "", "plan" => "growth"}})

    assert socket.assigns.show_new
    rendered = html(socket)
    assert rendered =~ "field-invalid"
    assert rendered =~ "field-error"
    assert account_count(op.id) == 0
    assert socket.assigns.page.items == []
  end

  test "NO account delete is offered — the domain defines no operator offboarding action" do
    op = seed_operator_org()
    seed_accounts(op.id, 1)
    rendered = html(mount_socket(build_operator_mount(op.id)))

    assert rendered =~ "account-row"
    refute rendered =~ ~s(phx-click="delete")
    refute rendered =~ "data-confirm"
  end

  # ---------------------------------------------------------------------------
  # Bounded read + list ergonomics on the REAL page (AC-G1-5 / AC-G1-3)
  # ---------------------------------------------------------------------------

  test "a 55-account book NEVER loads the full set; keyset next/prev, sort, and filter work; undeclared sort refused" do
    op = seed_operator_org()
    seed_accounts(op.id, 55)
    mount = build_operator_mount(op.id)
    scope = Samen.Web.Operator.scope(mount)

    assert :ok == WebReads.bounded!(&Reads.accounts_page/3, mount, scope, page_size: 10)

    socket = mount_socket(mount)
    assert length(socket.assigns.page.items) == WebReads.default_page_size()
    assert socket.assigns.page.has_more
    refute html(socket) =~ "Account 51"

    socket = list_event(socket, "paginate", %{"dir" => "next"})
    assert length(socket.assigns.page.items) == 5
    refute socket.assigns.page.has_more

    socket = list_event(socket, "paginate", %{"dir" => "prev"})
    assert length(socket.assigns.page.items) == WebReads.default_page_size()

    # Sort toggle + the undeclared-field red path (no atom minting).
    socket = list_event(socket, "sort", %{"field" => "name"})
    assert socket.assigns.list_state.sort == {:name, :desc}
    before_state = socket.assigns.list_state
    socket = list_event(socket, "sort", %{"field" => "slug"})
    assert socket.assigns.list_state == before_state

    # Filter narrows server-side.
    socket = list_event(socket, "filter", %{"filter" => "Account 07"})
    assert Enum.map(socket.assigns.page.items, & &1.name) == ["Account 07"]
  end

  test "zero accounts render the kit-default empty_state" do
    op = seed_operator_org()
    socket = mount_socket(build_operator_mount(op.id))
    assert socket.assigns.page.items == []
    assert html(socket) =~ "empty-state"
  end

  # ---------------------------------------------------------------------------
  # Impersonation-plane posture (belt — the enforcement is the kernel's)
  # ---------------------------------------------------------------------------

  test "OPERATOR (impersonation) plane mount: no write affordance; the list still renders" do
    op = seed_operator_org()
    seed_accounts(op.id, 1)

    mount =
      Samen.Web.Mount.new(
        :operator,
        Samen.WebTest.Operator,
        Samen.WebTest.Repo,
        plane: Samen.Web.Plane.operator("op-1", op.id, "test-session"),
        labels: %{operator_org_id: op.id}
      )

    rendered = html(mount_socket(mount))

    # Non-vacuous: the account row renders (Org name is non-PII).
    assert rendered =~ "account-row"
    assert rendered =~ "Account 01"
    refute rendered =~ ~s(phx-click="new_account")
    refute rendered =~ ~s(phx-click="delete")
    refute rendered =~ "vt_"
  end
end
