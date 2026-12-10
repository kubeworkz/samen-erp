import Config

# ADR-036 D1 / ADR-037 §5.2: AshMoney/ex_money wiring — the mounted test-support
# CRM Opportunity / Billing Price Money attributes. No FX feature — the background
# exchange-rate poller stays off.
config :ash, :known_types, [AshMoney.Types.Money]
config :ex_money, auto_start_exchange_rate_service: false

# samen_web is a LIBRARY — in a host app the host owns this config. These entries
# exist ONLY for the standalone test-support host (Samen.WebTest.*), so the framework
# render tests can materialize real scope resources + exercise PiiResolution against a
# scratch repo, with NO dependency on any vertical.

config :samen_web,
  ecto_repos: [Samen.WebTest.Repo]

# NOTE: the test-support host domains (Samen.WebTest.{Crm,Billing,Support}) live in
# test/support and exist ONLY in :test — they are registered as :ash_domains in
# config/test.exs, not here, so a dev/prod compile of this LIBRARY does not try to verify
# domains that aren't loaded.

config :ash, disable_async?: true

config :samen_web, Samen.WebTest.Repo, migration_primary_key: [name: :id, type: :binary_id]

# Wire the test repo into every samen_core repo seam PiiResolution/vault need. Mirrors
# driftwood/config/config.exs so the tenant-clear / operator-masked resolution paths
# behave identically against the samen_web scratch DB.
config :samen_core, :reveal_grant, Samen.Reveal.Grants
config :samen_core, :reveal_grant_repo, Samen.WebTest.Repo
config :samen_core, :non_pii_repo, Samen.WebTest.Repo
config :samen_core, :verify_repo, Samen.WebTest.Repo
config :samen_core, :vault_repo, Samen.WebTest.Repo
config :samen_core, :impersonation_repo, Samen.WebTest.Repo

# UXD-04 follow-up (W5): `swp_engagement_note` is an operational shadow column added
# by priv/repo/migrations/20260905100000_expand_add_person_engagement_note.exs, not an
# Ash attribute, so it is allow-listed here rather than catalogued — same pattern as
# driftwood/config/config.exs's `stl_settlement_note` entry.
config :samen_web, :catalog_parity_allow_list, [
  {"swp_person", "swp_engagement_note"}
]

# ADR-047 A5: the agent-loop resources back the tenant AgentLive + operator
# AgentHealthLive surfaces, so samen_web's scratch DB carries their tables (the three
# migrations mirror samen_core's test_repo byte-for-byte apart from the module name) and
# the compile_env repo seams point at it. Without this the resources would compile
# against SamenCore.TestRepo and no render test could exercise a real vault-routed
# transcript.
config :samen_core, :samen_ai_agent_run_repo, Samen.WebTest.Repo
config :samen_core, :samen_ai_agent_turn_repo, Samen.WebTest.Repo
config :samen_core, :samen_ai_agent_kill_repo, Samen.WebTest.Repo
config :samen_core, :samen_ai_assistant_repo, Samen.WebTest.Repo
config :samen_core, :samen_ai_assistant_conversation_repo, Samen.WebTest.Repo

# HuggingFace BYOK — the scratch host carries the `aik_api_key` /
# `ail_prompt_log` tables so the settings surface and credential sweep exercise
# real persistence against `Samen.WebTest.Repo`.
config :samen_core, :samen_ai_api_key_repo, Samen.WebTest.Repo
config :samen_core, :samen_ai_prompt_log_repo, Samen.WebTest.Repo

config :phoenix, :json_library, Jason

# Oban base config (the vault/erasure machinery references it). Manual in test.
config :samen_core, Oban,
  repo: Samen.WebTest.Repo,
  queues: false,
  plugins: false

# ADR-057 D9 (sponsored tier) — the sponsor permit-list. Only a surface named
# here may serve a sponsor, so an empty map is the correct v0 default: the
# library ships able to serve nothing until a host names a surface. The
# deny-list backstop (`Samen.Ads.Surfaces.allowed?/1`) refuses money, legal,
# privacy and trust namespaces even if an entry names one, and
# `Samen.Ads.Sponsor.from_config/2` refuses a creative carrying markup or a
# non-`https` link. The `ads.server_enabled` flag is an ADR-020 flag ROW, not
# config — its absence is what means OFF — so there is nothing to configure here.
config :samen_core, :ads,
  sponsors: %{},
  # The host's materialized Billing `Entitlement` resource (ADR-057 D7), consulted once per
  # mount for the per-org ad-free answer; `check: fn org_id, :ad_free -> ... end` overrides it.
  # Absent (nil) ⇒ nothing is served anywhere: a host without a Billing mount cannot PROVE
  # ad-free, and the unverifiable answer disables the strip rather than opening it (D6).
  entitlement: nil

import_config "#{config_env()}.exs"
