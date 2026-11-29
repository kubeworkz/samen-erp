defmodule Samen.AI.Provider.HuggingFaceTest do
  @moduledoc """
  The BYOK HuggingFace adapter's `embed/2` lane: real feature-extraction
  requests through the transport seam, one vector per sealed segment, and the
  same fail-honest status mapping as `complete/2`.
  """

  use ExUnit.Case, async: false

  alias Samen.AI.Chokepoint
  alias Samen.AI.Provider.HuggingFace

  # The platform-default lane meters itself against the DURABLE
  # `aia_platform_allowance` table, so these tests need the real repo.
  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(SamenCore.TestRepo)
    Ecto.Adapters.SQL.Sandbox.mode(SamenCore.TestRepo, {:shared, self()})
    :ok
  end

  @api_key "hf_provider_test_key_12345"
  @model "sentence-transformers/all-MiniLM-L6-v2"
  @url "https://router.huggingface.co/hf-inference/models/#{@model}/pipeline/feature-extraction"

  defp payload(segments) do
    {:ok, payload} = Chokepoint.seal(:embed, segments, [])
    payload
  end

  defp transport(response) do
    test_pid = self()

    fn request ->
      send(test_pid, {:request, request})
      response
    end
  end

  defp config(response, extra \\ %{}) do
    Map.merge(
      %{api_key: @api_key, model: @model, transport: transport(response)},
      extra
    )
  end

  test "batches sealed segments and returns one vector per segment" do
    assert {:ok, [[0.1, 0.2], [0.3, 0.4]]} =
             HuggingFace.embed(
               payload(["alpha", "beta"]),
               config({:ok, 200, [[0.1, 0.2], [0.3, 0.4]]})
             )

    assert_receive {:request, request}
    assert request.url == @url
    assert request.api_key == @api_key
    assert request.model == @model
    assert {"Authorization", "Bearer #{@api_key}"} in request.headers
    assert Jason.decode!(request.body) == %{"inputs" => ["alpha", "beta"]}
  end

  test "a single-vector response for one segment is wrapped as one vector" do
    assert {:ok, [[0.25, 0.75]]} =
             HuggingFace.embed(payload(["alpha"]), config({:ok, 200, [0.25, 0.75]}))
  end

  test "a JSON-encoded response is decoded and numbers become floats" do
    body = Jason.encode!([[1, 2.5], [3, 4.5]])

    assert {:ok, [[1.0, 2.5], [3.0, 4.5]]} =
             HuggingFace.embed(payload(["alpha", "beta"]), config({:ok, 200, body}))
  end

  test "token-level vectors are mean-pooled to one vector per segment" do
    token_batch = [[[1.0, 2.0], [3.0, 4.0]]]

    assert {:ok, [[2.0, 3.0]]} =
             HuggingFace.embed(payload(["alpha"]), config({:ok, 200, token_batch}))
  end

  test "the default embedding model is used when none is configured" do
    assert {:ok, [[zero, one]]} =
             HuggingFace.embed(payload(["alpha"]), %{
               api_key: @api_key,
               transport: transport({:ok, 200, [[0.0, 1.0]]})
             })

    assert zero == 0.0
    assert one == 1.0
    assert_receive {:request, request}
    assert request.url == @url
  end

  test "normalize is forwarded only when explicitly configured" do
    assert {:ok, [[zero, one]]} =
             HuggingFace.embed(
               payload(["alpha"]),
               config({:ok, 200, [[0.0, 1.0]]}, %{normalize: true})
             )

    assert zero == 0.0
    assert one == 1.0
    assert_receive {:request, request}
    assert Jason.decode!(request.body) == %{"inputs" => ["alpha"], "normalize" => true}
  end

  test "an unwired tenant is fail-honest :not_configured and sends nothing" do
    assert {:error, :not_configured} = HuggingFace.embed(payload(["alpha"]), %{})
    refute_receive {:request, _request}
  end

  test "HTTP failures keep the complete/2 status mapping" do
    assert {:error, :not_configured} =
             HuggingFace.embed(payload(["alpha"]), config({:ok, 401, %{}}))

    assert {:error, :not_configured} =
             HuggingFace.embed(payload(["alpha"]), config({:ok, 403, %{}}))

    assert {:error, :tenant_quota_exhausted} =
             HuggingFace.embed(payload(["alpha"]), config({:ok, 429, %{}}))

    assert {:error, {:provider_error, :hugging_face}} =
             HuggingFace.embed(payload(["alpha"]), config({:ok, 500, %{}}))

    assert {:error, :timeout} =
             HuggingFace.embed(payload(["alpha"]), config({:error, :timeout}))
  end

  test "a platform token serves a tenant that has not BYOK'd yet" do
    platform = "hf_platform_default_key_12345"

    assert {:ok, [[zero, one]]} =
             HuggingFace.embed(payload(["alpha"]), %{
               platform_api_key: platform,
               transport: transport({:ok, 200, [[0.0, 1.0]]})
             })

    assert zero == 0.0
    assert one == 1.0
    assert_receive {:request, request}
    assert request.api_key == platform
    assert {"Authorization", "Bearer #{platform}"} in request.headers
  end

  test "an explicit per-call key outranks the platform default" do
    assert {:ok, [[zero, one]]} =
             HuggingFace.embed(payload(["alpha"]), %{
               api_key: @api_key,
               platform_api_key: "hf_platform_default_key_12345",
               transport: transport({:ok, 200, [[0.0, 1.0]]})
             })

    assert zero == 0.0
    assert one == 1.0
    assert_receive {:request, request}
    assert request.api_key == @api_key
  end

  test "a spent platform allowance is a VISIBLE refusal and sends nothing" do
    assert {:error, :platform_allowance_exhausted} =
             HuggingFace.embed(payload(["alpha"]), %{
               platform_api_key: "hf_platform_default_key_12345",
               platform_allowance_limit: 0,
               transport: transport({:ok, 200, [[0.0, 1.0]]})
             })

    refute_receive {:request, _request}
  end

  test "a platform token that is not hf_-shaped is refused, not forwarded" do
    assert {:error, :not_configured} =
             HuggingFace.embed(payload(["alpha"]), %{
               platform_api_key: "bearer something-else",
               transport: transport({:ok, 200, [[0.0, 1.0]]})
             })

    refute_receive {:request, _request}
  end

  test "a malformed or wrong-cardinality response is a provider error" do
    assert {:error, {:provider_error, :hugging_face}} =
             HuggingFace.embed(payload(["alpha"]), config({:ok, 200, %{"error" => "bad"}}))

    assert {:error, {:provider_error, :hugging_face}} =
             HuggingFace.embed(
               payload(["alpha", "beta"]),
               config({:ok, 200, [[0.1, 0.2]]})
             )
  end
end
