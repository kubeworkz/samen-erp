defmodule Samen.WebTest.Repo.Migrations.WidenAiEmbeddingTo384 do
  @moduledoc """
  Widen the samen_web host's `aie_embedding` store from `vector(64)` to
  `vector(384)`, matching `Samen.AI.Embedder.Deterministic.dim/0` and the
  default HuggingFace feature-extraction model.

  Mirrors `samen_core/priv/test_repo/migrations/20261128130000_widen_ai_embedding_to_384.exs`:
  existing 64-d rows are zero-padded, stamped `:legacy-64` so the re-embed
  worker refreshes them, and the HNSW index is rebuilt on the widened column.
  """

  use Ecto.Migration

  def up do
    execute("DROP INDEX IF EXISTS aie_embedding_hnsw_idx")

    execute("""
    ALTER TABLE aie_embedding
    ADD COLUMN aie_embedding_384 vector(384)
    """)

    execute("""
    UPDATE aie_embedding
    SET aie_embedding_384 = (
      '[' ||
      trim(both '[]' from aie_embedding::text) ||
      CASE
        WHEN vector_dims(aie_embedding) < 384 THEN
          ',' || array_to_string(
            array_fill(0.0::double precision, ARRAY[384 - vector_dims(aie_embedding)]),
            ','
          )
        ELSE ''
      END ||
      ']'
    )::vector(384)
    """)

    execute("ALTER TABLE aie_embedding ALTER COLUMN aie_embedding_384 SET NOT NULL")
    execute("ALTER TABLE aie_embedding DROP COLUMN aie_embedding")
    execute("ALTER TABLE aie_embedding RENAME COLUMN aie_embedding_384 TO aie_embedding")

    execute("""
    UPDATE aie_embedding
    SET aie_model = COALESCE(aie_model, '') || ':legacy-64'
    WHERE aie_model IS NULL OR aie_model NOT LIKE '%:legacy-64'
    """)

    execute("""
    CREATE INDEX aie_embedding_hnsw_idx
    ON aie_embedding USING hnsw (aie_embedding vector_l2_ops)
    """)
  end

  def down do
    execute("DROP INDEX IF EXISTS aie_embedding_hnsw_idx")
    execute("DELETE FROM aie_embedding")

    execute("""
    ALTER TABLE aie_embedding
    ALTER COLUMN aie_embedding TYPE vector(64)
    USING aie_embedding::text::vector(64)
    """)

    execute("""
    CREATE INDEX aie_embedding_hnsw_idx
    ON aie_embedding USING hnsw (aie_embedding vector_l2_ops)
    """)
  end
end
