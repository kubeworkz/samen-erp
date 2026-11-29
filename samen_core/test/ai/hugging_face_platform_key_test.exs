defmodule Samen.AI.Provider.HuggingFacePlatformKeyTest do
  @moduledoc """
  The platform-default key lane, against REAL `aik_api_key` rows:

    * a tenant with no row of its own rides the shared `platform_api_key`;
    * the moment the tenant HAS a row, that row wins — connecting a key is what
      takes the tenant off the shared account (the "until they BYOK" promise);
    * with neither, the adapter stays fail-honest.

  Every key here is encrypted/decrypted through the same `Crypto` seam the
  settings surface writes through; nothing is a canned `{:ok, _}`.
  """

  use ExUnit.Case, async: false

  alias Samen.AI.Chokepoint
  alias Samen.AI.Provider.HuggingFace
  alias Samen.Scopes.Ai.{ApiKey, Crypto}
  alias SamenCore.TestRepo

  @tenant_key "hf_tenant_owned_key_12345"
  @platform_key "hf_platform_shared_key_12345"

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(TestRepo)
    Ecto.Adapters.SQL.Sandbox.mode(TestRepo, {:shared, self()})
    :ok
  end

  defp payload do
    {:ok, payload} = Chokepoint.seal(:embed, ["alpha"], [])
    payload
  end

  defp transport do
    test_pid = self()

    fn request ->
      send(test_pid, {:request, request})
      {:ok, 200, [[0.0, 1.0]]}
    end
  end

  defp config(org_id) do
    %{org_id: org_id, platform_api_key: @platform_key, transport: transport()}
  end

  defp insert_key!(org_id, raw_key) do
    iv = Crypto.generate_iv()
    {:ok, ciphertext} = Crypto.encrypt(raw_key, iv)

    ApiKey
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: org_id,
      name: "Tenant HuggingFace Key",
      encrypted_key: ciphertext,
      encryption_iv: iv,
      key_prefix: String.slice(raw_key, 0, 8),
      status: :active
    })
    |> Ash.create!(authorize?: false)
  end

  test "a tenant with no key of its own rides the platform default" do
    org = Ash.UUID.generate()

    assert {:ok, [[zero, one]]} = HuggingFace.embed(payload(), config(org))
    assert zero == 0.0
    assert one == 1.0

    assert_receive {:request, request}
    assert request.api_key == @platform_key
  end

  test "the tenant's own BYOK row outranks the platform default" do
    org = Ash.UUID.generate()
    insert_key!(org, @tenant_key)

    assert {:ok, [[zero, one]]} = HuggingFace.embed(payload(), config(org))
    assert zero == 0.0
    assert one == 1.0

    assert_receive {:request, request}
    assert request.api_key == @tenant_key
    refute request.api_key == @platform_key
  end

  test "another org's key is never borrowed as the tenant's own" do
    other_org = Ash.UUID.generate()
    insert_key!(other_org, @tenant_key)

    org = Ash.UUID.generate()

    assert {:ok, [[zero, one]]} = HuggingFace.embed(payload(), config(org))
    assert zero == 0.0
    assert one == 1.0

    assert_receive {:request, request}
    assert request.api_key == @platform_key
  end

  test "no tenant row and no platform token is still :not_configured, sending nothing" do
    org = Ash.UUID.generate()

    assert {:error, :not_configured} =
             HuggingFace.embed(payload(), %{org_id: org, transport: transport()})

    refute_receive {:request, _request}
  end
end
