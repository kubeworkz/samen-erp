defmodule Samen.ClockSeamStampWitness do
  @moduledoc """
  Shifted-clock STAMP WITNESS for the `samen_core` wall-clock burndown: every site
  `scripts/wall_clock_lint.exs` carried in `scripts/wall_clock_baseline.txt` for the
  files it can see here

    BATCH 1 — the five non-ordered stamps
    * `Samen.Backup.Verification`   — `verified_at:`  (W1)
    * `Samen.Dsar`                  — `exported_at:`  (W1)
    * `Samen.Kms.InMemory`          — `created_at:`   (W1)
    * `Samen.Delivery.LocalSink`    — `captured_at:`  (W1)
    * `Samen.Scopes.Work.TimesheetTransition` — `now/0` helper → `submitted_at`/`approved_at` (W4)

    BATCH 2 — the W4 `inserted_at`/ingest helpers
    * `Samen.Webhook.Event`         — `inserted_at`, `processed_at`   (W4)
    * `Samen.Ingest.Event`          — `inserted_at`, `processed_at`   (W4)
    * `Samen.Delivery.Suppression`  — `inserted_at`                   (W4)
    * `Samen.Mailbox.Sync`          — `connected_at`, `occurred_at`, `last_synced_at` (W4)
    * `Samen.Sequences`             — `enrolled_at`, `reply_cutoff_at`, `next_send_at` (W4)
    * `Samen.Sequences.SendWorker`  — `sent_at`                       (W4)
    * `Samen.Delivery.EmailEvent`   — `inserted_at`                   (W4)

    BATCH 3 — the lifecycle stamps
    * `Samen.Scopes.Hr.LeaveState`            — `decided_at`            (W3)
    * `Samen.Automation.ReminderFire`         — `sent_at`               (W3)
    * `Samen.Scopes.Inventory.ReleaseWo`      — `released_at`           (W3)
    * `Samen.Scopes.Inventory.ProduceWo`      — `completed_at`          (W3)
    * `Samen.Scopes.Inventory.FulfillOrder`   — `fulfilled_at`          (W3)

  each now read `Samen.Clock` instead of the wall clock.

  Batch 3's sixth site, `Samen.Scopes.Support.CsatSurveyDispatch` (`resolved_at`),
  is proven in `samen_web/test/support/clock_seam_support_witness.exs` instead:
  the change is attached to the HOST's `Ticket` resource and `samen_core` ships no
  ticket fixture (see `Samen.Support.ChatEscalationTest`'s moduledoc), so the
  stamp is only reachable through a host mount.

  `Samen.Identity.LoginFailure` is the eighth batch-2 site, and it is proven in
  `samen_web/test/support/clock_seam_login_failure_witness.exs` instead: the module
  is a governed function over a HOST-mounted resource (`samen_core` mounts no
  Identity domain — see `SamenCore.Support.AgentMembershipFixture`), so the real
  `*_login_failure` table only exists in a host that materializes the blueprint.
  `Samen.WebTest.Operator.LoginFailure` is that mount.

  WHY A WITNESS, NOT A LINT. The lint proves the wall-clock read is gone; it cannot
  prove the seam's value actually reaches the stored column. So each case drives the
  REAL public path that stamps and asserts the stamp is the seam's noon at the shifted
  date (`2031-03-15T12:00:00Z`), never the wall clock. A stamp routed to the wrong
  clock, or a `DateTime.utc_now()` left in place, fails here on this commit — which is
  exactly what a static lint and an unshifted suite cannot do.

  ORDERING (the batch-2 rule). A shifted run pins every stamp to the SAME instant, so
  the batch-2 cases assert the VALUES the seam produces and the relationships that
  must survive the shift (`next_send_at` is `enrolled_at + delay`, an `occurred_at`
  fallback is the seam instant) — never an order between two equal stamps. The reads
  that do order on a stamped column carry an `id` tiebreak for exactly that reason.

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
  alias SamenCore.Support.MailboxFixture
  alias SamenCore.Support.OutreachFixture.{Enrollment, Sequence, StepSend}
  alias SamenCore.Support.HrFixture.{Employee, LeaveRequest}
  alias SamenCore.Support.AutomationFixture.Reminder
  alias SamenCore.Support.FinanceFixture.{Account, PostingAccount}

  alias SamenCore.Support.InventoryFixture.{
    Bom,
    Item,
    SalesOrder,
    StockLedger,
    Warehouse,
    WorkOrder
  }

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

  # A configured delivery adapter that genuinely dispatches, so the sequence send
  # worker reaches `mark(:delivered, sent_at: now())` instead of `:blocked`.
  defmodule SeamAdapter do
    use Samen.Delivery.Provider

    @impl true
    def configured?(_config), do: true

    @impl true
    def deliver(_message, _config), do: {:ok, %{provider_message_id: "seam-pmid"}}
  end

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
    Ecto.Adapters.SQL.Sandbox.mode(Repo, {:shared, self()})

    assert Clock.today() == @shifted,
           "this witness must run under scripts/clock_seam_test.sh (SAMEN_TEST_TODAY=#{@shifted}), " <>
             "got: #{inspect(Clock.today())}"

    :ok
  end

  # ==========================================================================
  # Batch 1
  # ==========================================================================

  test "backup verification stamps the restored report through the seam" do
    assert {:ok, report} =
             Samen.Backup.Verification.verify(
               adapter: EmptyRestore,
               config: %{},
               scratch: %{},
               expected_manifest: %{}
             )

    assert report.tables == 0
    assert_seam_instant(report.verified_at)
  end

  test "a DSAR export bundle carries the sealed export instant from the seam" do
    subject = "seam-witness-#{System.unique_integer([:positive])}"

    assert {:ok, bundle} =
             Samen.Dsar.export_subject(subject, repo: Repo, plane: :tenant, org_id: "org-1")

    assert_seam_instant(bundle.exported_at)
  end

  test "an in-memory KMS subject row is created at the seam instant" do
    :ok = ensure_kms()
    subject = "seam-kms-#{System.unique_integer([:positive])}"

    assert {:ok, _wrapped} = Samen.Kms.InMemory.generate_subject_key(subject)

    row = :sys.get_state(Samen.Kms.InMemory).store[subject]
    assert row.state == :active
    assert_seam_instant(row.created_at)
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
    assert_seam_instant(receipt.captured_at)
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
    assert_seam_instant(submitted.submitted_at)

    assert {:ok, approved} =
             submitted |> Ash.Changeset.for_update(:approve, %{}, scope: admin) |> Ash.update()

    assert approved.status == :approved
    assert_seam_instant(approved.approved_at)
  end

  # ==========================================================================
  # Batch 2 — ordered/ingest columns
  # ==========================================================================

  test "a webhook envelope and its terminal transition are stamped by the seam" do
    assert {:ok, :inserted, row} =
             Samen.Webhook.Event.insert_received(Repo, %{
               provider: "seam",
               event_id: "evt-#{System.unique_integer([:positive])}",
               kind: "seam.probe",
               domain: "delivery",
               occurred_at: DateTime.utc_now()
             })

    assert_seam_instant(row.inserted_at)

    assert {:ok, processed} = Samen.Webhook.Event.mark_processed(Repo, row)
    assert processed.status == "processed"
    assert_seam_instant(processed.processed_at)

    # The listing orders on `inserted_at` (dead-first, then newest); at a shifted
    # today every row ties, so the `id` tiebreak is what makes it a total order.
    assert [_first | _] =
             Samen.Webhook.Event.list_for_operator(Repo, limit: 1)
             |> Enum.filter(&(&1.id == row.id))
  end

  test "an ingest envelope and its terminal transition are stamped by the seam" do
    unique = System.unique_integer([:positive])

    assert {:ok, :inserted, row} =
             Samen.Ingest.Event.insert_received(Repo, %{
               provider: "seam",
               idempotency_key: "idem-#{unique}",
               schema_version: 1,
               event_id: "evt-#{unique}",
               event_type: "seam.probe",
               occurred_at: DateTime.utc_now(),
               payload: %{"seam" => true},
               payload_digest: "digest-#{unique}"
             })

    assert_seam_instant(row.inserted_at)

    assert {:ok, processed} = Samen.Ingest.Event.mark_processed(Repo, row)
    assert processed.status == "processed"
    assert_seam_instant(processed.processed_at)
  end

  test "a suppression row records the seam instant" do
    assert {:ok, row} =
             Samen.Delivery.Suppression.suppress(Repo, %{
               org_id: Ash.UUID.generate(),
               subscriber_id: Ash.UUID.generate(),
               reason: "bounce",
               source_provider: "seam"
             })

    assert row.reason == "bounce"
    assert_seam_instant(row.inserted_at)
  end

  test "a deliverability event's own inserted_at comes from the seam" do
    unique = System.unique_integer([:positive])

    assert {:ok, :inserted, row} =
             Samen.Delivery.EmailEvent.record(Repo, %{
               provider: "seam",
               provider_event_id: "dlv-#{unique}",
               provider_message_id: "msg-#{unique}",
               kind: "delivered",
               send_id: Ash.UUID.generate(),
               org_id: Ash.UUID.generate(),
               subscriber_id: Ash.UUID.generate(),
               occurred_at: DateTime.utc_now()
             })

    assert_seam_instant(row.inserted_at)
  end

  test "a mailbox connection, a synced message's occurrence and the cursor touch are seam-stamped" do
    Samen.Mailbox.FakeProvider.reset()
    on_exit(fn -> Samen.Mailbox.FakeProvider.reset() end)

    Samen.Mailbox.FakeProvider.set_capabilities([:inbound_sync, :outbound_send])

    config = %Samen.Mailbox.Config{
      org_id: Ash.UUID.generate(),
      repo: Repo,
      provider: Samen.Mailbox.FakeProvider,
      provider_config: %{configured: true},
      connection_resource: MailboxFixture.Connection,
      message_resource: MailboxFixture.MailMessage
    }

    assert {:ok, connection} =
             Samen.Mailbox.Sync.connect(
               %{user_id: Ash.UUID.generate(), address: "seam@example.test"},
               config
             )

    assert_seam_instant(connection.connected_at)

    # A provider message with NO `occurred_at` takes the seam's fallback — the
    # exact stamp the batch-2 rule says must never be a sole ordering key.
    :ok =
      Samen.Mailbox.FakeProvider.deliver_to_inbox([
        %Samen.Mailbox.Message{
          external_id: "seam-in-#{System.unique_integer([:positive])}",
          direction: :inbound,
          from_address: "sender@example.test",
          to_addresses: ["seam@example.test"],
          subject: "Seam probe",
          body: "Hello from the seam",
          occurred_at: nil
        }
      ])

    assert {:ok, %{synced: 1, messages: [record]}} = Samen.Mailbox.Sync.sync(connection, config)
    assert_seam_instant(record.occurred_at)

    synced = Ash.get!(MailboxFixture.Connection, connection.id, authorize?: false)
    assert_seam_instant(synced.last_synced_at)

    assert {:ok, sent} =
             Samen.Mailbox.Sync.send(
               %{to: "recipient@example.test", subject: "Re: Seam probe", body: "Thanks"},
               connection,
               config
             )

    assert_seam_instant(sent.occurred_at)
  end

  test "an enrollment's stamps and its schedule are computed from the same clock" do
    state = Samen.Sequences.initial_state(%{steps: [%{"delay_hours" => 24, "subject" => "s"}]})

    assert state.status == :active
    assert_seam_instant(state.enrolled_at)
    assert_seam_instant(state.reply_cutoff_at)

    # `in_future/2` moved with `now/0`: a wall-clock schedule here would put
    # `next_send_at` ~5 years BEFORE `enrolled_at` under the shift.
    assert_instant(state.next_send_at, DateTime.add(@at, 24 * 3600, :second))

    completed = Samen.Sequences.initial_state(%{steps: []})
    assert completed.status == :completed
    assert_seam_instant(completed.enrolled_at)
    assert_seam_instant(completed.completed_at)
  end

  test "a delivered sequence step's sent_at comes from the seam" do
    org = Ash.UUID.generate()
    admin = scope(org, :admin)

    sequence =
      Sequence
      |> Ash.Changeset.for_create(
        :create,
        %{
          org_id: org,
          name: "Seam probe",
          status: :active,
          steps: [%{"delay_hours" => 0, "subject" => "Seam", "body" => "Body"}]
        },
        scope: admin
      )
      |> Ash.create!()

    enrollment =
      Enrollment
      |> Ash.Changeset.for_create(
        :enroll,
        %{org_id: org, sequence_id: sequence.id, person_id: Ash.UUID.generate()},
        scope: admin
      )
      |> Ash.create!()

    assert_seam_instant(enrollment.enrolled_at)

    send_row =
      StepSend
      |> Ash.Changeset.for_create(
        :queue,
        %{org_id: org, enrollment_id: enrollment.id, step_index: 0},
        authorize?: false
      )
      |> Ash.create!()

    previous = Application.get_env(:samen_core, Samen.Sequences.SendWorker)

    Application.put_env(:samen_core, Samen.Sequences.SendWorker,
      sequence_resource: Sequence,
      enrollment_resource: Enrollment,
      step_send_resource: StepSend,
      adapter: SeamAdapter,
      adapter_config: %{}
    )

    on_exit(fn -> restore_env(Samen.Sequences.SendWorker, previous) end)

    assert :ok =
             Samen.Sequences.SendWorker.perform(%Oban.Job{
               args: %{"send_id" => send_row.id}
             })

    delivered = Ash.get!(StepSend, send_row.id, authorize?: false)
    assert delivered.status == :delivered
    assert delivered.provider_message_id == "seam-pmid"
    assert_seam_instant(delivered.sent_at)

    resolved = Ash.get!(Enrollment, enrollment.id, authorize?: false)
    assert resolved.status == :completed
    assert_seam_instant(resolved.completed_at)
  end

  # ==========================================================================
  # Batch 3 — the lifecycle stamps
  # ==========================================================================

  test "a leave decision stamps decided_at from the seam" do
    org = Ash.UUID.generate()
    tenant = scope(org, :member)

    employee =
      Employee
      |> Ash.Changeset.for_create(:create, %{
        org_id: org,
        employee_number: "SEAM-LEAVE",
        hired_at: ~D[2026-01-05],
        employment_type: :full_time,
        full_name: %Samen.Type.FullName{first: "Seam", last: "Leave"},
        work_emails: [%{label: "work", address: "seam-leave@example.test"}],
        work_phones: [%{label: "mobile", number: "+1-555-0100"}],
        dob: ~D[1990-01-01]
      })
      |> Ash.create!(scope: tenant, authorize?: true)

    leave =
      LeaveRequest
      |> Ash.Changeset.for_create(:create, %{
        org_id: org,
        employee_id: employee.id,
        kind: :vacation,
        start_date: ~D[2026-10-05],
        end_date: ~D[2026-10-09]
      })
      |> Ash.create!(scope: tenant, authorize?: true)

    assert {:ok, decided} =
             leave |> Ash.Changeset.for_update(:cancel, %{}, scope: tenant) |> Ash.update()

    assert decided.status == :cancelled
    assert_seam_instant(decided.decided_at)
  end

  test "a fired reminder stamps sent_at from the seam" do
    org = Ash.UUID.generate()
    recipient = Ash.UUID.generate()

    prev_engine = Application.get_env(:samen_core, Samen.Notifications.Engine)
    prev_remind = Application.get_env(:samen_core, Samen.Automation.Remind)

    Application.put_env(:samen_core, Samen.Notifications.Engine,
      notification_module: SamenCore.Support.NotificationFixture.Notification,
      preference_module: SamenCore.Support.NotificationFixture.NotificationPreference,
      repo: Repo
    )

    Application.put_env(:samen_core, Samen.Automation.Remind,
      reminder_module: Reminder,
      repo: Repo
    )

    on_exit(fn ->
      restore_env(Samen.Notifications.Engine, prev_engine)
      restore_env(Samen.Automation.Remind, prev_remind)
    end)

    assert {:ok, reminder} =
             Samen.Automation.Remind.schedule(%{
               org_id: org,
               recipient_id: recipient,
               subject_ref: "samen:crm.opportunity:seam",
               # The AshOban due-scan runs on the WALL clock (it is infrastructure,
               # not product code), so the reminder must be due NOW for the trigger
               # to fire. The STAMP it writes is still the seam's 2031 instant —
               # that is exactly the split this case proves.
               remind_at: DateTime.add(DateTime.utc_now(), -120, :second),
               note: "seam reminder",
               source: :user
             })

    assert reminder.state == :scheduled

    AshOban.Test.schedule_and_run_triggers(Reminder)
    Oban.drain_queue(queue: :automation_timers, with_recursion: true)

    fired = Ash.get!(Reminder, reminder.id, authorize?: false)
    assert fired.state == :sent
    assert_seam_instant(fired.sent_at)
  end

  test "a work order's release and completion stamp the seam instant" do
    org = Ash.UUID.generate()
    tenant = scope(org, :member)

    item = new_item(tenant, org)
    component = new_item(tenant, org)
    warehouse = new_warehouse(tenant, org)

    bom =
      new_bom(tenant, org, item.id, [
        %{component_item_id: component.id, qty_per: 10, scrap_pct: 0}
      ])

    wo = new_wo(tenant, org, bom, warehouse, qty: 5)

    StockLedger
    |> Ash.Changeset.for_create(:record, %{
      org_id: org,
      item_id: component.id,
      warehouse_id: warehouse.id,
      kind: :receipt,
      qty: 10_000,
      unit_cost_cents: 1_000
    })
    |> Ash.create!(scope: tenant)

    released = wo |> Ash.Changeset.for_update(:release, %{}, scope: tenant) |> Ash.update!()
    assert released.status == :released
    assert_seam_instant(released.released_at)

    completed =
      released |> Ash.Changeset.for_update(:complete, %{}, scope: tenant) |> Ash.update!()

    assert completed.status == :completed
    assert_seam_instant(completed.completed_at)
  end

  test "a sales order's fulfillment stamps fulfilled_at from the seam" do
    org = Ash.UUID.generate()
    tenant = scope(org, :member)
    admin = scope(org, :admin)

    inventory_account =
      create_account(tenant, org, "1300", "Inventory", :asset, :debit)

    for {key, code, kind, side} <- [
          {:ar_clearing, "1200", :asset, :debit},
          {:cash, "1000", :asset, :debit},
          {:income, "4000", :income, :credit},
          {:cogs, "5000", :expense, :debit}
        ] do
      account = create_account(tenant, org, code, "Account #{code}", kind, side)

      PostingAccount
      |> Ash.Changeset.for_create(:create, %{org_id: org, key: key, account_id: account.id},
        scope: admin
      )
      |> Ash.create!()
    end

    item =
      Item
      |> Ash.Changeset.for_create(:create, %{
        org_id: org,
        sku: "SKU-SEAM",
        name: "A stocked item",
        default_inventory_account_id: inventory_account.id
      })
      |> Ash.create!(scope: tenant)

    warehouse = new_warehouse(tenant, org)

    StockLedger
    |> Ash.Changeset.for_create(:record, %{
      org_id: org,
      item_id: item.id,
      warehouse_id: warehouse.id,
      kind: :receipt,
      qty: 10,
      unit_cost_cents: 500
    })
    |> Ash.create!(scope: tenant)

    so =
      SalesOrder
      |> Ash.Changeset.for_create(:create, %{
        org_id: org,
        customer_id: Ash.UUID.generate(),
        number: "SO-SEAM",
        order_date: ~D[2026-09-13],
        warehouse_id: warehouse.id,
        lines: [%{item_id: item.id, qty: 2, unit_price_cents: 5_000}]
      })
      |> Ash.create!(scope: tenant)

    confirmed = so |> Ash.Changeset.for_update(:confirm, %{}, scope: tenant) |> Ash.update!()

    fulfilled =
      confirmed |> Ash.Changeset.for_update(:fulfill, %{}, scope: tenant) |> Ash.update!()

    assert fulfilled.status == :fulfilled
    assert_seam_instant(fulfilled.fulfilled_at)
  end

  # Non-vacuity: the run really IS shifted — the wall clock is not the seam's date, so
  # every assertion above could have failed and did not.
  test "control: the wall clock is not the shifted date this run is pinned to" do
    assert DateTime.utc_now() |> DateTime.to_date() != @shifted
    assert_seam_instant(Clock.now())
    assert Clock.now() != DateTime.utc_now() |> DateTime.truncate(:microsecond)
  end

  defp new_item(scope, org) do
    Item
    |> Ash.Changeset.for_create(:create, %{
      org_id: org,
      sku: "SKU-" <> binary_part(Ash.UUID.generate(), 0, 8),
      name: "A manufactured item"
    })
    |> Ash.create!(scope: scope)
  end

  defp new_warehouse(scope, org) do
    Warehouse
    |> Ash.Changeset.for_create(:create, %{
      org_id: org,
      code: "WH-" <> binary_part(Ash.UUID.generate(), 0, 8),
      name: "Factory floor"
    })
    |> Ash.create!(scope: scope)
  end

  defp new_bom(scope, org, item_id, lines) do
    Bom
    |> Ash.Changeset.for_create(:create, %{
      org_id: org,
      item_id: item_id,
      name: "BOM-" <> binary_part(Ash.UUID.generate(), 0, 8),
      lines: Enum.map(lines, &Map.put_new(&1, :scrap_pct, 0))
    })
    |> Ash.create!(scope: scope)
  end

  defp new_wo(scope, org, bom, warehouse, opts) do
    WorkOrder
    |> Ash.Changeset.for_create(:create, %{
      org_id: org,
      item_id: bom.item_id,
      bom_id: bom.id,
      warehouse_id: warehouse.id,
      number: "WO-" <> binary_part(Ash.UUID.generate(), 0, 8),
      qty: Keyword.fetch!(opts, :qty),
      labor_cents: 0,
      overhead_cents: 0
    })
    |> Ash.create!(scope: scope)
  end

  defp create_account(scope, org, code, name, kind, side) do
    Account
    |> Ash.Changeset.for_create(
      :create,
      %{org_id: org, code: code, name: name, kind: kind, normal_side: side},
      scope: scope
    )
    |> Ash.create!()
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

  # Instants are compared as instants: a stored `:utc_datetime` column comes back
  # at second precision while the seam supplies microseconds, and both are the
  # same moment. `==` would compare the recorded precision too.
  defp assert_seam_instant(value), do: assert_instant(value, @at)

  defp assert_instant(value, expected) do
    assert DateTime.compare(value, expected) == :eq,
           "expected the seam instant #{inspect(expected)}, got #{inspect(value)}"
  end

  defp restore_env(key, nil), do: Application.delete_env(:samen_core, key)
  defp restore_env(key, value), do: Application.put_env(:samen_core, key, value)

  defp scope(org_id, role) do
    %Samen.Scope{actor: %{id: "u:#{org_id}", org_id: org_id, role: role, kind: :tenant, plane: :tenant}}
  end
end
