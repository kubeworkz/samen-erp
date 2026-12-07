defmodule Samen.Web.ClockSeamSupportWitness do
  @moduledoc """
  Shifted-clock STAMP WITNESS for batch 3's sixth site:
  `Samen.Scopes.Support.CsatSurveyDispatch`'s `resolved_at` (W3).

  WHY THIS ONE LIVES IN `samen_web`. The change hangs off the HOST's `Ticket`
  resource, and `samen_core` ships no ticket fixture (`Samen.Support.ChatEscalationTest`:
  "samen_core has no ticket fixture" — the DB path is proven against real mounted
  Support resources in a host). `Samen.WebTest.Support.Ticket` is that mount, so the
  stamp is proven here, on the column the product actually writes. The five sites of
  batch 3 whose tables DO live in `samen_core` are proven in
  `samen_core/test/support/clock_seam_stamp_witness.exs`.

  WHAT IT PROVES. `Reads.update_ticket_status/4` drives the ticket's real `:update`
  action, so the dispatched change runs and sets `resolved_at` in the SAME atomic
  write. The witness asserts the persisted row carries the seam's noon at the shifted
  date (`2031-03-15T12:00:00Z`), never the wall clock. It runs ONLY under
  `scripts/clock_seam_test.sh` (with `SAMEN_TEST_TODAY` set), as a `.exs` without a
  `_test` suffix, so no unshifted suite ever picks it up.

  The CSAT survey the change dispatches AFTER the transaction commits is
  deliberately left unconfigured: that send is best-effort by contract ("never
  aborts the primary write"), so a blocked send is the honest posture here and the
  stamp still lands — which is exactly the property under test.
  """

  use Samen.WebTest.DataCase, async: false

  alias Samen.Clock
  alias Samen.Web.Mount
  alias Samen.Web.Support.Reads

  @shifted ~D[2031-03-15]
  @at ~U[2031-03-15 12:00:00Z]

  setup do
    assert Clock.today() == @shifted,
           "this witness must run under scripts/clock_seam_test.sh (SAMEN_TEST_TODAY=#{@shifted}), " <>
             "got: #{inspect(Clock.today())}"

    :ok
  end

  test "resolving a ticket stamps resolved_at from the seam" do
    %{org_id: org_id, support: %{ticket: ticket}} = Seeds.seed_all()
    mount = build_mount(:support)
    scope = Mount.scope(mount, org_id)

    assert ticket.status != :resolved

    assert {:ok, resolved} = Reads.update_ticket_status(mount, scope, ticket.id, "resolved")

    assert resolved.status == :resolved
    assert_instant(resolved.resolved_at)

    # The write is durable, not just the returned struct: re-read it.
    reloaded = Ash.get!(ticket.__struct__, ticket.id, authorize?: false)
    assert_instant(reloaded.resolved_at)
  end

  # Non-vacuity: the run really IS shifted.
  test "control: the wall clock is not the shifted date this run is pinned to" do
    assert DateTime.utc_now() |> DateTime.to_date() != @shifted
    assert_instant(Clock.now())
  end

  # Instants are compared as instants, not structs: a column stored at second
  # precision and the seam's microsecond value are the same moment, and `==`
  # would also compare the recorded precision.
  defp assert_instant(value) do
    assert DateTime.compare(value, @at) == :eq,
           "expected the seam instant #{inspect(@at)}, got #{inspect(value)}"
  end
end
