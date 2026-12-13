import Config

config :samenerp, Samenerp.Repo,
  username: System.get_env("USER") || "postgres",
  password: "",
  hostname: "localhost",
  # Per-SLICE test database (unset ⇒ "samenerp_test", unchanged): the sabotage harness's parallel
  # driver exports SAMEN_TEST_DB per intra-app slice, so two slices can run concurrently without
  # sharing one test_helper drop/create/migrate.
  database: System.get_env("SAMEN_TEST_DB") || "samenerp_test",
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: 10

config :logger, level: :warning

# Test-only seeded-admin password. `Samenerp.Seeds` deliberately ships NO default
# password (a published default is a public credential), so the suites that call
# `ensure_admin!/0` without one take it from here. Test config only — no release
# config sets this key.
config :samenerp, seed_admin_password: "samenerp-test-admin-password"

# Test-only payroll opt-in: the host suite exercises the reference importer
# against THIS host's journal/migration and the durable PayrollImport record.
# The four core modules are intentional; the kernel boot guard refuses a
# half-wired host. Settlement is wired for the amendment cash-leg guard.
# Production config sets none of them.
config :samen_core, Samen.Hr.PayrollProvider, provider: Samen.Hr.Payroll.JournalProvider

config :samen_core, Samen.Hr.Payroll.JournalProvider,
  entry_module: Samenerp.Erp.JournalEntry,
  import_module: Samenerp.Erp.PayrollImport,
  mapping_module: Samenerp.Erp.PayrollAccountMapping,
  period_module: Samenerp.Erp.FiscalPeriod,
  settlement_module: Samenerp.Erp.PayrollSettlement

config :samenerp, start_repo?: false

# B2 — the host proof allocates CPA-005 file creation numbers from the TEST
# sequence; a test upload must never advance the production counter.
config :samen_core, :eft_environment, :test

# In test: manual Oban (job rows visible but not auto-executed) + no plugins.
config :samen_core, Oban, testing: :manual, plugins: false

# TEST-ONLY clock seam (`Samen.Clock`): a suite can run at a SHIFTED today, so a
# fixture that pins an assessment anchor fails on the commit that writes it instead
# of on the calendar (this host's kubeworkz_reserve_test went red that way on
# 2026-12-02). scripts/clock_seam_test.sh drives the shift; production config never
# sets this key, so the seam IS Date.utc_today/0 there.
if test_today = System.get_env("SAMEN_TEST_TODAY") do
  config :samen_core, today_override: Date.from_iso8601!(test_today)
end
