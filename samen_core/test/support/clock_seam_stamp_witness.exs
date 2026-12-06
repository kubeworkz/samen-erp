defmodule Samen.ClockSeamStampWitness do
  @moduledoc """
  Shifted-clock STAMP WITNESS for the first `samen_core` wall-clock burndown batch:
  the five sites `scripts/wall_clock_lint.exs` carried in `scripts/wall_clock_baseline.txt`

    * `Samen.Backup.Verification`   — `verified_at:`  (W1)
    * `Samen.Dsar`                  — `exported_at:`  (W1)
    * `Samen.Kms.InMemory`          — `created_at:`   (W1)
    * `Samen.Delivery.LocalSink`    — `captured_at:`  (W1)
    * `Samen.Scopes.Work.TimesheetTransition` — `now/0` helper → `submitted_at`/`approved_at` (W4)

  each now read `Samen.Clock` instead of the wall clock.

  WHY A WITNESS, NOT A LINT. The lint proves the wall-clock read is gone; it cannot
  prove the seam's value actually reaches the stored column. So each case drives the
  REAL public path that stamps and asserts the stamp is the seam's noon at the shifted
  date (`2031-03-15T12:00:00Z`), never the wall clock. A stamp routed to the wrong
  clock, or a `DateTime.utc_now()` left in place, fails here on this commit — which is
  exactly what a static lint and an unshifted suite cannot do.

  NON-VACUITY. The last case asserts the WALL clock is NOT the shifted date, so this
  file cannot pass against a run where the override was silently ignored (that would
  make `Samen.Clock.now/0` return the wall clock and every other case fail loudly
  rather than quietly agree). It is run ONLY by `scripts/clock_seam_test.sh`, with
  `SAMEN_TEST_TODAY` set, as a `.exs` without a `_test` suffix so the app suite never
  picks it up at an unshifted today.
  """

  use ExUnit.Case, async: false

  alias Samen.Clock
  alias SamenCore.TestRepo, as: Repo
  alias SamenCore.Support.FinanceFixture.CostObject
  alias SamenCore.Support.WorkFixture.{Timesheet, TimesheetEntry}

  @shifted ~D[2031-03-15]
  @at ~U[2031-03-15 12:00:00Z]

  # A fail-honest restore target that really hands back a handle, so
  # `Verification.verify/1` reaches the report it stamps (the NotConfigured default
  # would refuse and never stamp anything).
  defmodule EmptyRestore do
    @behaviour Samen.Backup.Restore

    @impl true
    def configured?(_config), do: true

    @impl true
    def restore(_config, _scratch) do
      {:ok, %{query: fn _sql, _params -> {:ok, %{rows: [[0, ""]]}} end, cleanup: fn -> :ok end}}
    end
  end

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)

    assert Clock.today() == @shifted,
           "this witness must run under scripts/clock_seam_test.sh (SAMEN_TEST_TODAY=#{@shifted}), " <>
             "got: #{inspect(Clock.today())}"

    :ok
  end

  test "backup verification stamps the restored report through the seam" do
    assert {:ok, report} =
             Samen.Backup.Verification.verify(
               adapter: EmptyRestore,
               config: %{},
               scratch: %{},
               expected_manifest: %{}
             )

    assert report.tables == 0
    assert report.verified_at == @at
  end

  test "a DSAR export bundle carries the sealed export instant from the seam" do
    subject = "seam-witness-#{System.unique_integer([:positive])}"

    assert {:ok, bundle} =
             Samen.Dsar.export_subject(subject, repo: Repo, plane: :tenant, org_id: "org-1")

    assert bundle.exported_at == @at
  end

  test "an in-memory KMS subject row is created at the seam instant" do
    :ok = ensure_kms()
    subject = "seam-kms-#{System.unique_integer([:positive])}"

    assert {:ok, _wrapped} = Samen.Kms.InMemory.generate_subject_key(subject)

    row = :sys.get_state(Samen.Kms.InMemory).store[subject]
    assert row.state == :active
    assert row.created_at == @at
  end

  test "the local delivery sink captures the seam instant, never the wall clock" do
    message = %Samen.Delivery.Message{
      send_id: "seam-send",
      org_id: "seam-org",
      to_subscriber_id: "seam-subscriber",
      template_id: nil
    }

    assert {:ok, receipt} = Samen.Delivery.LocalSink.deliver(message, %{})
    assert receipt.sink == true
    assert receipt.captured_at == @at
  end

  test "a timesheet submission and approval stamp the seam instant" do
    org = Ash.UUID.generate()
    tenant = scope(org, :member)
    admin = scope(org, :admin)

    chip =
      CostObject
      |> Ash.Changeset.for_create(
        :create,
        %{org_id: org, code: "seam", name: "Seam programme", kind: :chip},
        scope: admin
      )
      |> Ash.create!()

    sheet =
      Timesheet
      |> Ash.Changeset.for_create(
        :create,
        %{
          org_id: org,
          employee_id: "00000000-0000-4000-8000-000000000001",
          period_start: ~D[2026-09-01],
          period_end: ~D[2026-09-30]
        },
        scope: tenant
      )
      |> Ash.create!()

    TimesheetEntry
    |> Ash.Changeset.for_create(
      :create,
      %{
        org_id: org,
        timesheet_id: sheet.id,
        worked_on: ~D[2026-09-02],
        minutes: 480,
        cost_object_id: chip.id
      },
      scope: tenant
    )
    |> Ash.create!()

    assert {:ok, submitted} =
             sheet |> Ash.Changeset.for_update(:submit, %{}, scope: tenant) |> Ash.update()

    assert submitted.status == :submitted
    assert submitted.submitted_at == @at

    assert {:ok, approved} =
             submitted |> Ash.Changeset.for_update(:approve, %{}, scope: admin) |> Ash.update()

    assert approved.status == :approved
    assert approved.approved_at == @at
  end

  # Non-vacuity: the run really IS shifted — the wall clock is not the seam's date, so
  # every assertion above could have failed and did not.
  test "control: the wall clock is not the shifted date this run is pinned to" do
    assert DateTime.utc_now() |> DateTime.to_date() != @shifted
    assert Clock.now() == @at
    assert Clock.now() != DateTime.utc_now() |> DateTime.truncate(:microsecond)
  end

  defp ensure_kms do
    case Process.whereis(Samen.Kms.InMemory) do
      nil ->
        {:ok, _pid} = Samen.Kms.InMemory.start_link()
        :ok

      _pid ->
        :ok
    end
  end

  defp scope(org_id, role) do
    %Samen.Scope{actor: %{id: "u:#{org_id}", org_id: org_id, role: role, kind: :tenant, plane: :tenant}}
  end
end
