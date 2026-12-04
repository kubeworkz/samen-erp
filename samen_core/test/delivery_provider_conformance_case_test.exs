defmodule Samen.Delivery.ProviderConformanceCaseNonVacuityTest do
  @moduledoc """
  Non-vacuity self-test for `Samen.Delivery.ProviderConformanceCase` (T27/C1).

  T94/T95 will cite the harness UNCHANGED and trust it to catch a genuinely
  broken adapter. This proves the harness itself is not a rubber stamp by
  running it against a THROWAWAY adapter (`ToyProvider`, defined here, wholly
  independent of `samen_postmark`) that implements REAL HMAC signature
  verification (reusing `Samen.Webhook.Signer`, the same vendor-generic
  primitive `samen_stripe`'s conformance test already exercises) and REAL
  redaction — so a harness bug (e.g. the tampered-webhook check accepting
  anything) would be caught here even if samen_postmark's own suite happened
  to mask it.
  """

  defmodule ToyProvider do
    use Samen.Delivery.Provider

    alias Samen.Delivery.{InboundMessage, ProviderEvent}
    alias Samen.Webhook.Signer

    @pii_keys ~w(email name)

    @impl true
    def configured?(config) when is_map(config), do: is_binary(Map.get(config, :secret))
    def configured?(_), do: false

    @impl true
    def capabilities, do: [:deliverability_webhooks, :inbound]

    @impl true
    def deliver(message, config) do
      if configured?(config) do
        receipt = %{provider_message_id: "toy-#{message.send_id}", fake: true}

        # When the harness (deliver leak gate, §4.5(f)) injects a capture transport,
        # route a CLEAN, already-resolved request through it (no vt_ token, no PII —
        # the raw token-only message is never forwarded). Without a transport the
        # canned receipt path (used by §4.5(b)) is unchanged.
        case Map.get(config, :transport) do
          fun when is_function(fun, 1) ->
            _ =
              fun.(%{
                "To" => "toy-recipient@example.test",
                "MessageID" => receipt.provider_message_id
              })

            {:ok, receipt}

          _ ->
            {:ok, receipt}
        end
      else
        {:error, :not_configured}
      end
    end

    @impl true
    def verify_and_parse_event(raw_body, headers, config) do
      if configured?(config) do
        with {:ok, sig} <- find_header(headers),
             {:ok, _ts} <- Signer.verify(raw_body, sig, config.secret, 300),
             {:ok, decoded} <- Jason.decode(raw_body) do
          {:ok,
           %ProviderEvent{
             provider: :toy,
             event_id: decoded["id"],
             kind: event_kind(decoded["kind"]),
             provider_message_id: decoded["message_id"],
             occurred_at: parse_occurred_at(decoded["occurred_at"]),
             payload: redact_payload(decoded)
           }}
        else
          {:error, :bad_signature} -> {:error, :invalid_signature}
          {:error, :stale_timestamp} -> {:error, :invalid_signature}
          {:error, :malformed_header} -> {:error, :malformed}
          {:error, _} -> {:error, :malformed}
        end
      else
        {:error, :not_configured}
      end
    end

    @impl true
    def parse_inbound(raw_body, headers, config) do
      if configured?(config) do
        with {:ok, sig} <- find_header(headers),
             {:ok, _ts} <- Signer.verify(raw_body, sig, config.secret, 300),
             {:ok, decoded} <- Jason.decode(raw_body) do
          {:ok,
           %InboundMessage{
             provider: :toy,
             message_id: decoded["message_id"],
             from: decoded["from"],
             subject: decoded["subject"],
             text_body: decoded["text_body"]
           }}
        else
          _ -> {:error, :malformed}
        end
      else
        {:error, :not_configured}
      end
    end

    @impl true
    def redact_payload(payload) when is_map(payload) do
      Map.drop(payload, @pii_keys)
    end

    # The vendor's raw string is mapped onto the bounded, samen-owned enum (ADR-038 §4.4:
    # `ProviderEvent.kind` is "the bounded, samen-owned enum — unknown vendor events map to
    # `:unhandled`"). `String.to_existing_atom/1` was a latent trap: it raises unless some
    # OTHER module happened to have interned the atom, so the suite's colour depended on load
    # order rather than on this adapter — a real mapping regression would have looked identical.
    # An unknown kind is now a VALUE (`:unhandled`), never an exception and never a new atom.
    defp event_kind("delivered"), do: :delivered
    defp event_kind("bounce"), do: :bounce
    defp event_kind("complaint"), do: :complaint
    defp event_kind("open"), do: :open
    defp event_kind("click"), do: :click
    defp event_kind(_unknown), do: :unhandled

    defp find_header(headers) do
      case Enum.find_value(headers, fn {k, v} -> if k == "toy-signature", do: v end) do
        nil -> {:error, :malformed_header}
        sig -> {:ok, sig}
      end
    end

    defp parse_occurred_at(nil), do: DateTime.utc_now()

    defp parse_occurred_at(iso) do
      case DateTime.from_iso8601(iso) do
        {:ok, dt, _offset} -> dt
        _ -> DateTime.utc_now()
      end
    end
  end

  use Samen.Delivery.ProviderConformanceCase,
    provider: Samen.Delivery.ProviderConformanceCaseNonVacuityTest.ToyProvider,
    fixtures: "test/fixtures/toy_conformance",
    capabilities: [:deliverability_webhooks, :inbound]
end

defmodule Samen.Delivery.ToyProviderEventKindTest do
  @moduledoc """
  The toy adapter's `ProviderEvent.kind` mapping, asserted DIRECTLY.

  `ProviderConformanceCase` asserts that a valid webhook parses — but not which bounded kind it
  maps onto, so a mapping regression (`delivered` → `:bounce`) kept the whole suite green (and
  the old `String.to_existing_atom/1` made the same assertion raise or pass depending on which
  OTHER module happened to have interned the atom). These tests make the mapping refutable and
  pin the fallback ADR-038 §4.4 requires: an unknown vendor event is `:unhandled` — never an
  exception, and never an atom minted from remote input.
  """
  use ExUnit.Case, async: true

  alias Samen.Delivery.ProviderConformanceCaseNonVacuityTest.ToyProvider
  alias Samen.Webhook.Signer

  @secret "toy-secret-xyz-0123456789abcdef"

  test "a vendor event kind maps onto the bounded samen enum" do
    assert {:ok, %{kind: :delivered}} = parse("delivered")
    assert {:ok, %{kind: :bounce}} = parse("bounce")
    assert {:ok, %{kind: :complaint}} = parse("complaint")
    assert {:ok, %{kind: :open}} = parse("open")
    assert {:ok, %{kind: :click}} = parse("click")
  end

  test "an unknown vendor kind is :unhandled and mints no atom" do
    assert {:ok, event} = parse("vendor_invented_this_kind")
    assert event.kind == :unhandled

    assert_raise ArgumentError, fn -> String.to_existing_atom("vendor_invented_this_kind") end
  end

  # Mirrors the fixture's signed request exactly (`test/fixtures/toy_conformance`).
  defp parse(kind) do
    body =
      Jason.encode!(%{
        "id" => "evt_toy_kind",
        "kind" => kind,
        "message_id" => "toy-msg-1",
        "occurred_at" => DateTime.to_iso8601(DateTime.utc_now())
      })

    headers = [{"toy-signature", Signer.sign(body, System.os_time(:second), @secret)}]
    ToyProvider.verify_and_parse_event(body, headers, %{secret: @secret})
  end
end
