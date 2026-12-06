defmodule Samenerp.ClockSeamWitnessTest do
  @moduledoc """
  CHECKED-IN fixture for `scripts/clock_seam_test.sh` — the shifted-today WITNESS.

  It proves the seam reaches the STAMPING site rather than only the fixtures: every
  row's `inserted_at` comes from `Samen.Transformers.CoreAttributes.now/0`, which reads
  `Samen.Clock`, so a suite running at a shifted today must produce receipts carrying
  that shifted date. Without this case the gate could not tell a real shift from an
  environment variable that was silently ignored (the reserve suites would pass either
  way, because their anchors are derived from the same seam).

  DELIBERATELY NOT `*_test.exs`: the app suite never picks it up, so it cannot pass
  vacuously at the wall clock. The gate runs it explicitly, at a shifted today, where
  it must PASS.

  It reads the shift from the seam instead of hard-coding it (the gate may choose any
  date) and REFUTES that the shift equals the wall clock — run it unshifted and it
  fails loudly instead of proving nothing.

  The rows come from `Samenerp.ClockSeamFixtures`, the same helpers the live reserve
  suite uses, so this control cannot drift away from the suite it polices.
  """
  use Samenerp.DataCase, async: false

  alias Samenerp.ClockSeamFixtures
  alias Samenerp.Kubeworkz.Books

  test "a receipt created under the shift carries the shifted date" do
    shifted =
      case Samen.Clock.override() do
        %Date{} = date ->
          date

        nil ->
          flunk(
            "no clock shift configured — run this through scripts/clock_seam_test.sh " <>
              "(it sets SAMEN_TEST_TODAY); unshifted this witness proves nothing"
          )
      end

    refute shifted == Date.utc_today(),
           "the shift equals the wall clock (#{Date.utc_today()}), so this witness proves nothing"

    org = ClockSeamFixtures.org!("Clock seam witness")

    # The chart (1400, ...) comes from the seed; the item needs an inventory account.
    _summary = Books.seed!(org.id)

    admin = ClockSeamFixtures.admin_scope(org)
    warehouse = ClockSeamFixtures.warehouse!(admin, org.id, "WH-SEAM", "Clock Seam Warehouse")
    account = ClockSeamFixtures.account!(org.id, "1400")
    item = ClockSeamFixtures.item!(admin, org.id, "WITNESS-1", "Witness Widget", account)

    _receipt = ClockSeamFixtures.stock!(org.id, item, warehouse, 10, 100)

    dates = ClockSeamFixtures.receipt_dates(org.id)

    assert dates == [shifted],
           "the receipt is stamped #{inspect(dates)}, not the shifted today #{shifted} — " <>
             "the seam is not reaching Samen.Transformers.CoreAttributes.now/0"
  end
end
