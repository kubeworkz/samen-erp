defmodule SamenCore.AIEmbeddingWidenMigrationTest do
  @moduledoc """
  Seed-level regression proof for the 64 -> 384 embedding-store widening.

  The empty-DB migration boot proves the DDL runs, but not what happens to a
  real pre-existing vector. This test migrates a scratch database to the
  version immediately before `20261128130000_widen_ai_embedding_to_384`,
  inserts a real 64-d `aie_embedding` row, applies the widening migration, and
  asserts the row survives at 384 dimensions with a `:legacy-64` model stamp
  that `Samen.AI.Embeddings.stale_rows/2` reports for re-embedding.
  """

  use ExUnit.Case, async: false

  @moduletag timeout: 180_000

  alias Samen.AI.Embeddings
  alias SamenCore.TestRepo

  @migrations Path.expand("../priv/test_repo/migrations", __DIR__)
  @before_widen_version 20_261_128_120_000
  @widen_version 20_261_128_130_000

  defmodule ScratchRepo do
    use Ecto.Repo, otp_app: :samen_core, adapter: Ecto.Adapters.Postgres
  end

  test "widening preserves an existing 64-d row as stale 384-d data" do
    {repo, config} = start_scratch_repo("ai_embedding_widen")

    try do
      migrate!(repo, :up, to: @before_widen_version)

      org_id = Ecto.UUID.generate()
      vector = "[" <> Enum.join(List.duplicate("0.125", 64), ",") <> "]"

      %{rows: [[row_id]]} =
        repo.query!(
          """
          INSERT INTO aie_embedding
            (aie_org_id, aie_source_resource, aie_source_id, aie_field,
             aie_embedding, aie_model, aie_inserted_at, aie_updated_at)
          VALUES ($1::text::uuid, $2, $3, $4, $5::text::vector, $6, now(), now())
          RETURNING aie_id::text
          """,
          [
            org_id,
            "SamenCore.Support.EmbeddingsDomain.Article",
            "article-1",
            "body",
            vector,
            "legacy-model"
          ]
        )

      migrate!(repo, :up, to: @widen_version)

      assert %{rows: [[^row_id, 384, "legacy-model:legacy-64"]]} =
               repo.query!(
                 """
                 SELECT aie_id::text, vector_dims(aie_embedding), aie_model
                 FROM aie_embedding
                 WHERE aie_id = $1::text::uuid
                 """,
                 [row_id]
               )

      assert %{rows: [["vector(384)"]]} =
               repo.query!("""
               SELECT format_type(atttypid, atttypmod)
               FROM pg_attribute
               WHERE attrelid = 'aie_embedding'::regclass
                 AND attname = 'aie_embedding'
                 AND NOT attisdropped
               """)

      assert %{rows: [[indexdef]]} =
               repo.query!(
                 "SELECT indexdef FROM pg_indexes WHERE indexname = 'aie_embedding_hnsw_idx'"
               )

      assert indexdef =~ "hnsw"
      assert indexdef =~ "vector_l2_ops"

      assert [%{id: ^row_id, model: "legacy-model:legacy-64"}] =
               Embeddings.stale_rows(repo, "sentence-transformers/all-MiniLM-L6-v2")
    after
      stop_scratch_repo(repo, config)
    end
  end

  # --- scratch database ------------------------------------------------------

  defp start_scratch_repo(suffix) do
    base = TestRepo.config()
    database = "#{Keyword.fetch!(base, :database)}_#{suffix}_#{:rand.uniform(1_000_000)}"

    config =
      base
      |> Keyword.delete(:pool)
      |> Keyword.put(:pool_size, 5)
      |> Keyword.put(:database, database)

    :ok = Samen.TestDb.ensure_up!(config)
    {:ok, _} = ScratchRepo.start_link(config)
    {ScratchRepo, config}
  end

  defp stop_scratch_repo(repo, config) do
    if Process.whereis(repo), do: Supervisor.stop(repo)
    _ = Ecto.Adapters.Postgres.storage_down(config)
    :ok
  end

  defp migrate!(repo, direction, opts) do
    previous = Code.get_compiler_option(:ignore_module_conflict)
    Code.put_compiler_option(:ignore_module_conflict, true)

    try do
      Ecto.Migrator.run(repo, @migrations, direction, Keyword.put(opts, :log, false))
    after
      Code.put_compiler_option(:ignore_module_conflict, previous || false)
    end
  end
end
