defmodule Samen.Clock do
  @moduledoc """
  The single seam for "today" — read by code that STAMPS a date and by the
  fixtures that derive an anchor from today, so one suite can run at a SHIFTED
  today instead of the wall clock.

  WHY. A fixture that pins an absolute date (`assessed_on: ~D[2028-06-01]`) and
  is compared against rows the code stamped with `Date.utc_today/0` does not
  fail when it is written — it fails when the calendar catches up. That is how
  `samenerp/test/kubeworkz_reserve_test.exs` went red on 2026-12-02 (the 18-month
  cut `assessed_on - 18 months` walked past the receipt of the day), and
  `samen_core/test/finance_reserve_test.exs` with it on the same morning. A
  lint can only see the half that is written down in the test; the half that
  broke lived in lib (the stock ledger's `inserted_at`), so the only way to make
  the next one fail ON ITS OWN COMMIT is to run the suite at a today that is
  not today: then a pinned anchor and the stamped rows disagree immediately.

  HOW IT IS DRIVEN. `config :samen_core, :today_override` (a `Date`) is set by
  an app's `config/test.exs` from the `SAMEN_TEST_TODAY` environment variable —
  see `scripts/clock_seam_test.sh`, which runs the date-sensitive suites at a
  shifted today and requires a pinned anchor to fail. Production never sets the
  key, so `today/0` and `now/0` are exactly `Date.utc_today/0` and
  `DateTime.utc_now/0` there; there is no environment variable that can move a
  deployed clock, and a malformed override refuses loudly rather than silently
  falling back.

  WHAT READS IT. Every row's `inserted_at`/`updated_at` —
  `Samen.Transformers.CoreAttributes.now/0` is the universal default those columns
  are stamped from, and it is the clock that broke the reserve suite (a FIFO layer
  is dated by the ledger's `inserted_at`). Also the reserve assessment's default
  `as_of` and the fixture helpers that derive an anchor (`booked_on/0`,
  `aged_on/0`). A new site that keeps calling `Date.utc_today/0` directly is
  invisible to this seam and can drift again; `scripts/clock_seam_test.sh` runs the
  date-sensitive suites at a shifted today, which fails loudly both when a fixture
  pins its anchor AND   when a receipt is stamped outside the seam (the suite's own
  "nothing is aged yet" case flips).

  ORDERING — TIME COMES FROM HERE, ORDER COMES FROM A KEY. A shifted run pins
  every stamp to the SAME instant, so a seam-stamped timestamp can never be a
  strict total-order or uniqueness key on its own:

    * dedupe/idempotency stays on NATURAL keys (a provider's event id, an
      `(org, subscriber)` pair, `(key_kind, key_value)`) — never on a stamp, so
      a tie can neither merge nor resurrect a row;
    * a read that orders on a stamped column carries a deterministic tiebreak
      (`id`) so equal instants still produce a repeatable order instead of a
      planner-dependent one;
    * the seam does NOT fabricate sub-second offsets to break ties. Where
      recency genuinely decides an outcome ("latest event wins"), the answer is
      an explicit sequence column, not a nudged timestamp.
  """

  @doc """
  Today, per the seam: the configured override when the suite set one, otherwise
  the wall clock.
  """
  @spec today() :: Date.t()
  def today do
    case override() do
      nil -> Date.utc_today()
      %Date{} = date -> date
    end
  end

  @doc """
  Now, per the seam. A shifted run pins time-of-day to noon UTC so a stamped
  timestamp's calendar date is unambiguous.

  The shifted value carries MICROSECOND precision, exactly like the
  `DateTime.utc_now/0` it stands in for: `DateTime.truncate/2` only ever LOWERS
  precision, so a precision-0 noon would keep precision 0 through the
  `|> DateTime.truncate(:microsecond)` idiom every `:utc_datetime_usec` stamping
  site uses and Ecto would reject the value. Callers compare instants
  (`DateTime.compare/2`), never struct equality, because two equal instants can
  differ in recorded precision.
  """
  @spec now() :: DateTime.t()
  def now do
    case override() do
      nil -> DateTime.utc_now()
      %Date{} = date -> DateTime.from_naive!(NaiveDateTime.new!(date, ~T[12:00:00.000000]), "Etc/UTC")
    end
  end

  @doc """
  The configured override, or `nil`. Fail-honest: a configured value that is not
  a `Date` raises instead of being ignored (a test run silently falling back to
  the wall clock would report a shift that did not happen).
  """
  @spec override() :: Date.t() | nil
  def override do
    case Application.get_env(:samen_core, :today_override) do
      nil ->
        nil

      %Date{} = date ->
        date

      other ->
        raise ArgumentError,
              "config :samen_core, :today_override must be a Date or nil, got: #{inspect(other)}"
    end
  end
end
