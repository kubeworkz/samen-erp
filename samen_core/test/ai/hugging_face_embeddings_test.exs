defmodule Samen.AI.HuggingFaceEmbeddingsTest do
  @moduledoc """
  End-to-end embeddings-plane proof: `embed_record/4` and `search/3` use the
  HuggingFace provider's real `embed/2` transport when one is configured, and
  the stored/searched vectors are the provider's output rather than the
  deterministic fallback.
  """

  use ExUnit.Case, async: false

  alias Samen.AI.{Embeddings, Provider.HuggingFace}
  alias SamenCore.Support.EmbeddingsDomain.Article
  alias SamenCore.TestRepo

  @model "sentence-transformers/all-MiniLM-L6-v2"
  @dim 384

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(TestRepo)
    Ecto.Adapters.SQL.Sandbox.mode(TestRepo, {:shared, self()})
    :ok
  end

  defp scope(org_id) do
    %Samen.Scope{actor: %{id: "u:#{org_id}", org_id: org_id, role: :member, plane: :tenant}}
  end

  defp article(body, id \\ Ash.UUID.generate()), do: struct(Article, id: id, body: body)

  # The transport is a live-shaped feature-extraction response, but the vectors
  # are deliberately deterministic so the test can assert ranking. This is NOT
  # `Embedder.Deterministic`: the provider is invoked through its real embed/2.
  defp transport do
    fn request ->
      %{"inputs" => texts} = Jason.decode!(request.body)
      {:ok, 200, Enum.map(texts, &vector_for/1)}
    end
  end

  defp vector_for(text) do
    cond do
      String.contains?(text, "billing") -> [0.0, 1.0] ++ List.duplicate(0.0, @dim - 2)
      true -> [1.0] ++ List.duplicate(0.0, @dim - 1)
    end
  end

  defp opts do
    [
      repo: TestRepo,
      embedder:
        {HuggingFace,
         %{
           api_key: "hf_embeddings_test_key_12345",
           model: @model,
           transport: transport()
         }}
    ]
  end

  test "semantic search stores and ranks vectors produced by the HuggingFace provider" do
    org = Ash.UUID.generate()
    s = scope(org)

    fox = article("the quick brown fox jumps over the lazy dog")
    billing = article("quarterly billing invoices and payment reconciliation")

    assert {:ok, 1} = Embeddings.embed_record(s, fox, Article, opts())
    assert {:ok, 1} = Embeddings.embed_record(s, billing, Article, opts())

    assert {:ok, [%Embeddings.Hit{} = top | _]} =
             Embeddings.search(s, "quick brown fox", opts())

    assert top.source_id == fox.id

    # The provider's model identifier is what stamps the row (not the
    # deterministic module identity), proving this lane used the real adapter.
    assert %{rows: [[stamped_model]]} =
             TestRepo.query!(
               "SELECT aie_model FROM aie_embedding WHERE aie_org_id = $1::text::uuid AND aie_source_id = $2",
               [org, fox.id]
             )

    assert stamped_model == @model
  end
end
