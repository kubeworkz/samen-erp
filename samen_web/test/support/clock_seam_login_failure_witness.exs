defmodule Samen.Web.ClockSeamLoginFailureWitness do
  @moduledoc """
  Shifted-clock STAMP WITNESS for batch 2's eighth site:
  `Samen.Identity.LoginFailure`'s durable window stamps (`window_started_at`,
  `last_failed_at`, `inserted_at`).

  WHY THIS ONE LIVES IN `samen_web`. `Samen.Identity.LoginFailure` is a governed
  function over a HOST-mounted resource — `samen_core` mounts no Identity domain
  (see `SamenCore.Support.AgentMembershipFixture`), so there is no
  `*_login_failure` table in the kernel's test DB. `Samen.WebTest.Operator` is a
  real Identity mount with that table, so the stamp is proven here, on the column
  the product actually writes. The seven sites whose tables DO live in
  `samen_core` are proven in `samen_core/test/support/clock_seam_stamp_witness.exs`.

  WHAT IT PROVES. `bump!/4` builds ONE `now` and passes it to four columns; the
  witness asserts the persisted row carries the seam's noon at the shifted date
  (`2031-03-15T12:00:00Z`) and that the window it derives (`now - window_seconds`)
  is the SEAM's window, not the wall clock's — a wall-clock cutoff would make a
  row stamped at 2031 look permanently expired. It runs ONLY under
  `scripts/clock_seam_test.sh` (with `SAMEN_TEST_TODAY` set), as a `.exs` without a
  `_test` suffix, so no unshifted suite ever picks it up.
  """

  use Samen.WebTest.DataCase, async: false

  require Ash.Query

  alias Samen.Clock
  alias Samen.Identity.LoginFailure

  @resource Samen.WebTest.Operator.LoginFailure
  @shifted ~D[2031-03-15]
  @at ~U[2031-03-15 12:00:00Z]

  setup do
    assert Clock.today() == @shifted,
           "this witness must run under scripts/clock_seam_test.sh (SAMEN_TEST_TODAY=#{@shifted}), " <>
             "got: #{inspect(Clock.today())}"

    :ok
  end

  test "the durable login-failure window is stamped entirely from the seam" do
    key = "seam-bidx-#{System.unique_integer([:positive])}"

    assert LoginFailure.bump!(@resource, :email_bidx, key, 900) == 1

    row =
      @resource
      |> Ash.Query.filter(key_kind == :email_bidx and key_value == ^key)
      |> Ash.Query.ensure_selected([:failure_count, :window_started_at, :last_failed_at, :inserted_at])
      |> Ash.read_one!(authorize?: false)

    assert row.failure_count == 1
    assert_instant(row.window_started_at)
    assert_instant(row.last_failed_at)
    assert_instant(row.inserted_at)

    # The window cutoff is `now - 900`, computed from the SAME clock that stamped
    # the row: at the shift the row is 0s old, so it is inside its own window.
    assert LoginFailure.over_limit?(@resource, :email_bidx, key, 1, 900)
    refute LoginFailure.over_limit?(@resource, :email_bidx, key, 2, 900)

    # A second failure inside the window accumulates instead of restarting it —
    # which is only true because both stamps are the same seam instant.
    assert LoginFailure.bump!(@resource, :email_bidx, key, 900) == 2

    updated =
      @resource
      |> Ash.Query.filter(key_kind == :email_bidx and key_value == ^key)
      |> Ash.Query.ensure_selected([:window_started_at, :last_failed_at])
      |> Ash.read_one!(authorize?: false)

    assert_instant(updated.window_started_at)
    assert_instant(updated.last_failed_at)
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
