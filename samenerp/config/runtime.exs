import Config

# =============================================================================
# Runtime Configuration (ADR-024 — the --deploy layer)
# =============================================================================
# This file is evaluated at RUNTIME (not compile time) in production.
# It reads environment variables and configures the application accordingly.
# =============================================================================

if config_env() == :prod do
  # ---------------------------------------------------------------------------
  # Settings exposed under both a house-prefixed and a legacy unprefixed name
  # ---------------------------------------------------------------------------
  # The host's untracked env files follow the house SAMEN_ prefix (the compose file
  # documents SAMEN_HF_*), while some settings were first introduced unprefixed.
  # Resolve such a setting from either name in ONE place: the unprefixed name wins
  # when both are set, so an explicit one-off override still beats the persisted
  # house file, and an empty value counts as unset — compose `environment:`
  # interpolation can turn a missing variable into "" and it would otherwise look
  # configured. Returns {value, name} so boot can say which name won, or nil when
  # neither is set.
  resolve_prefixed_env = fn unprefixed, prefixed ->
    case {System.get_env(unprefixed), System.get_env(prefixed)} do
      {value, _} when is_binary(value) and value != "" -> {value, unprefixed}
      {_, value} when is_binary(value) and value != "" -> {value, prefixed}
      _ -> nil
    end
  end

  # ---------------------------------------------------------------------------
  # Database
  # ---------------------------------------------------------------------------
  database_url =
    System.get_env("DATABASE_URL") ||
      raise """
      environment variable DATABASE_URL is missing.
      For example: ecto://USER:PASS@HOST/DATABASE
      """

  config :samenerp, Samenerp.Repo,
    url: database_url,
    pool_size: String.to_integer(System.get_env("POOL_SIZE") || "10")

  # ---------------------------------------------------------------------------
  # Audit Event App Role
  # ---------------------------------------------------------------------------
  if aud_role = System.get_env("SAMEN_AUD_EVENT_APP_ROLE") do
    config :samenerp, :aud_event_app_role, aud_role
  end

  # ---------------------------------------------------------------------------
  # Phoenix Endpoint
  # ---------------------------------------------------------------------------
  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise """
      environment variable SECRET_KEY_BASE is missing.
      You can generate one by calling: mix phx.gen.secret
      """

  host = System.get_env("PHX_HOST") || "localhost"
  port = String.to_integer(System.get_env("PORT") || "4050")

  config :samenerp, SamenerpWeb.Endpoint,
    url: [host: host, port: 443, scheme: "https"],
    http: [
      ip: {0, 0, 0, 0, 0, 0, 0, 0},
      port: port
    ],
    secret_key_base: secret_key_base,
    # PHX_SERVER=false starts the endpoint with NO listener. The container
    # entrypoint needs that for its migration/seed phases: seeding boots this
    # application, so without the explicit false the container binds :4050 and
    # answers /healthz while the schema is still being created — a green probe
    # on a database that is not ready. Unset (or any other value) still listens,
    # so `bin/samenerp start` behaves exactly as before.
    server: System.get_env("PHX_SERVER") != "false",
    # Allow WebSocket connections from production domains
    check_origin: ["//#{host}", "//65.109.232.89"]

  # ---------------------------------------------------------------------------
  # Auth email links (A2 verify / A3 reset / A5 invite)
  # ---------------------------------------------------------------------------
  # `Samen.Delivery.AuthMailer` falls back to this when a caller does not
  # thread its own `:base_url`. Only `AccountController.register/2` does so
  # today — `Confirm.resend/2`, `Reset.request/2` and the invite dispatch all
  # rely on this fallback, and WITHOUT it their emails carry a site-relative
  # `/verify/<token>` link that no mail client can follow (caught while
  # mounting the resend-verification surface, 2026-10-01).
  config :samen_core, Samen.Delivery.AuthMailer,
    base_url: "https://#{host}"

  # ---------------------------------------------------------------------------
  # KMS Configuration
  # ---------------------------------------------------------------------------
  # ADR-045 §4.2 — the KMS adapter is selected at RUNTIME.
  # In production, use AWS KMS + DynamoDB for durable key storage.
  kms_adapter = System.get_env("SAMEN_KMS_ADAPTER") || "file_backed"

  case kms_adapter do
    "aws_kms_dynamo" ->
      config :samen_core, Samen.Kms,
        adapter: Samen.Kms.AwsKmsDynamo

      config :samen_core, Samen.Kms.AwsKmsDynamo,
        enabled: true,
        region: System.get_env("SAMEN_KMS_AWS_REGION") || "us-east-1",
        table_name: System.get_env("SAMEN_KMS_DYNAMO_TABLE") || "samenerp-kms-keys"

    "file_backed" ->
      # WARNING: only durable if the key DIR below is on a persistent volume.
      config :samen_core, Samen.Kms,
        adapter: Samen.Kms.FileBacked

      # `Samen.Kms.FileBacked` reads `:kms_key_dir` (it stores one
      # `<subject>.dek` + `master.key` per subject); the `file_path` key set
      # below is vestigial and must not be relied on.
      #
      # This MUST point at the mounted volume: the adapter's default is
      # `System.tmp_dir!()/samen_core_keystore`, which is EPHEMERAL per
      # container. A rotating keystore mints a new master (and therefore a new
      # `sys:bidx` blind-index key) on every container recreate, silently
      # invalidating every stored `email_bidx` — i.e. ALL logins break, while
      # every gate still passes. (Hit in prod 2026-09-24: 20 credentials, none
      # resolvable, because the dir was /tmp inside the container.)
      config :samen_core,
        kms_key_dir: System.get_env("SAMEN_KMS_KEY_DIR") || "/app/data/kms_keys"

      config :samen_core, Samen.Kms.FileBacked,
        file_path: System.get_env("SAMEN_KMS_FILE_PATH") || "/app/data/kms_store.json"

    _ ->
      raise "Unknown KMS adapter: #{kms_adapter}. Use 'aws_kms_dynamo' or 'file_backed'."
  end

  # ---------------------------------------------------------------------------
  # Oban (Background Jobs)
  # ---------------------------------------------------------------------------
  # The canonical queue taxonomy is installed at boot via Samen.Jobs.install_defaults/1
  # No additional configuration needed here unless you want to override limits.

  # ---------------------------------------------------------------------------
  # HuggingFace AI Integration
  # ---------------------------------------------------------------------------
  # BYOK architecture — tenants bring their own API keys, and a tenant's own key
  # always outranks the shared default below.
  #
  # The platform-default token is one shared HuggingFace account so a tenant can
  # use AI before it connects its own key. Unset ⇒ nothing changes — every AI
  # surface stays fail-honest {:error, :not_configured}, and it never quietly
  # answers with a fake model.
  #
  # Note this is NOT a free tier: free HuggingFace accounts receive no Inference
  # Providers credits (changed 2026-10-07), so the shared token must be a funded
  # account, and every tenant's usage bills to it until the tenant BYOKs.
  #
  # TWO NAMES, ONE SETTING: HF_PLATFORM_TOKEN or its house-prefixed twin
  # SAMEN_HF_PLATFORM_TOKEN, resolved by `resolve_prefixed_env` above. Boot names
  # the variable that won (never its value) so "no AI" is diagnosable from logs.
  {platform_token, platform_token_var} =
    resolve_prefixed_env.("HF_PLATFORM_TOKEN", "SAMEN_HF_PLATFORM_TOKEN") || {nil, nil}

  if platform_token do
    config :samen_core, Samen.AI, platform_api_key: platform_token

    IO.puts(
      "[runtime] platform AI token: using #{platform_token_var} " <>
        "(tenant BYOK keys still outrank it; per-tenant allowance below)"
    )
  else
    IO.puts(
      "[runtime] platform AI token: unset (HF_PLATFORM_TOKEN / SAMEN_HF_PLATFORM_TOKEN) " <>
        "— AI surfaces stay {:error, :not_configured}"
    )
  end

  # The shared token is metered PER TENANT: one pre-BYOK org can spend at most
  # ONE limit's worth of calls per window (default 100/day), so it cannot drain the
  # platform account or exhaust the shared rate limit for everyone. Over the
  # allowance the AI surfaces show "shared allowance reached" (a distinct
  # {:error, :platform_allowance_exhausted}), never a silent downgrade.
  #
  # Same two names and the same precedence as the token above, through the same
  # helper; only the default differs (100). Boot names the variable that supplied
  # the limit and the limit it produced; an unparsable value still raises here.
  {allowance_env, allowance_var} =
    resolve_prefixed_env.(
      "HF_PLATFORM_ALLOWANCE_PER_TENANT",
      "SAMEN_HF_PLATFORM_ALLOWANCE_PER_TENANT"
    ) ||
      {"100",
       "default (neither HF_PLATFORM_ALLOWANCE_PER_TENANT nor SAMEN_HF_PLATFORM_ALLOWANCE_PER_TENANT set)"}

  platform_allowance_limit = String.to_integer(allowance_env)

  IO.puts(
    "[runtime] platform AI allowance: #{platform_allowance_limit} calls per " <>
      "#{86_400}s window per tenant, from #{allowance_var}"
  )

  config :samen_core, Samen.AI.PlatformAllowance,
    limit: platform_allowance_limit,
    window_seconds: 86_400

  # ---------------------------------------------------------------------------
  # Stripe Billing (Optional)
  # ---------------------------------------------------------------------------
  if stripe_key = System.get_env("STRIPE_SECRET_KEY") do
    config :samen_stripe, :secret_key, stripe_key
  end

  if webhook_secret = System.get_env("STRIPE_WEBHOOK_SECRET") do
    config :samen_stripe, :webhook_secret, webhook_secret
  end

  # ---------------------------------------------------------------------------
  # Email Service Provider (Optional)
  # ---------------------------------------------------------------------------
  esp_provider = System.get_env("SAMEN_ESP_PROVIDER")

  case esp_provider do
    "postmark" ->
      config :samen_postmark, :api_key, System.get_env("SAMEN_POSTMARK_API_KEY")

    "ses" ->
      config :samen_ses,
        region: System.get_env("SAMEN_SES_REGION"),
        access_key: System.get_env("SAMEN_SES_ACCESS_KEY"),
        secret_key: System.get_env("SAMEN_SES_SECRET_KEY")

    "resend" ->
      resend_api_key = System.get_env("SAMEN_RESEND_API_KEY")
      resend_from = System.get_env("SAMEN_EMAIL_FROM") || "noreply@samenerp.kubeworkz.io"

      config :samen_resend, api_key: resend_api_key, from: resend_from

      # Wire the ESP adapter for auth + lifecycle emails
      config :samen_core, Samen.Delivery.Lifecycle.EmailWorker,
        adapter: SamenResend.Provider,
        adapter_config: %{
          api_key: resend_api_key,
          from: resend_from,
          resolve_recipient:
            Samen.Delivery.AuthRecipient.resolver(
              # The Operator-namespace Identity resources (Samen.Scopes.Identity
              # composes Samenerp.Operator + Org/User/Credential/...); there are no
              # Samenerp.Identity.* modules. These are the same rows the signup
              # transaction writes, so the resolver reads them back by id —
              # authorize?: false, credentials never leave the process.
              credential_mod: Samenerp.Operator.Credential,
              user_mod: Samenerp.Operator.User,
              # The repo MODULE — reveal needs a started repo to read the vault
              # rows. In a release, Application.get_env(:samenerp, Repo) returns
              # the repo's config, not the module, so this must be explicit.
              repo: Samenerp.Repo
            )
        }

    provider when provider in [nil, "", " "] ->
      # No ESP configured — fail-honest (returns {:error, :not_configured})
      :ok

    other ->
      raise "Unknown ESP provider: #{other}. Use 'postmark', 'ses', or 'resend'."
  end

  # ---------------------------------------------------------------------------
  # Observability (Optional)
  # ---------------------------------------------------------------------------
  if sentry_dsn = System.get_env("SENTRY_DSN") do
    config :sentry, dsn: sentry_dsn
  end

  # OpenTelemetry
  if otel_endpoint = System.get_env("OTEL_EXPORTER_OTLP_ENDPOINT") do
    config :opentelemetry,
      resource: [service: "samenerp"],
      exporters: [
        otlp: [
          endpoint: otel_endpoint,
          protocol: :http_protobuf
        ]
      ]
  end

  # ---------------------------------------------------------------------------
  # CAD EFT environment (B2)
  # ---------------------------------------------------------------------------
  # TD keeps a separate file-creation-number sequence per environment. An
  # explicit value is required; an unknown one fails boot instead of silently
  # paying from the production sequence.
  eft_environment =
    case System.get_env("TD_EFT_ENVIRONMENT") do
      "test" -> :test
      "production" -> :production
      nil -> :production
      other -> raise "Unknown TD_EFT_ENVIRONMENT: #{other}. Use 'test' or 'production'."
    end

  config :samen_core, :eft_environment, eft_environment

  # ---------------------------------------------------------------------------
  # Operator Authority (prod)
  # ---------------------------------------------------------------------------
  # Replace the dev-only bypass with a real resolver that checks operator membership.
  config :samenerp, :operator_authority,
    {Samenerp.OperatorAuthz, :resolve_role, [:samenerp]}

  # ---------------------------------------------------------------------------
  # Logger
  # ---------------------------------------------------------------------------
  config :logger, level: :info
end
