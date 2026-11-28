defmodule SamenCore.TestRepo.Migrations.WidenAiEmbeddingTo384 do
  @moduledoc """
  Widen `aie_embedding.aie_embedding` from `vector(64)` to `vector(384)`.

  The keyless deterministic embedder and the default live HuggingFace model
  (`sentence-transformers/all-MiniLM-L6-v2`) must share one dimension so a host
  can switch from CI to a real BYOK embedder without changing the store schema.
  The 64-d vectors already in the table cannot be cast to 384-d directly, so
  this migration:

    1. drops the HNSW index (it is dimension-bound);
    2. adds a temporary `vector(384)` column and zero-pads every existing
       vector to 384 dimensions;
    3. swaps the columns, preserving row identity/timestamps;
    4. appends `:legacy-64` to each row's `aie_model`, so the re-embed worker
       sees it as stale and replaces the padded vector with a real 384-d one;
    5. rebuilds the HNSW index on the widened column.

  Zero-padding is deliberate: it keeps the derived rows (and their source
  routing metadata) through the migration without pretending the old 64-d
  projection is a valid 384-d model output; the model stamp forces refresh.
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
    # The widened vectors cannot be represented in the old column; this is a
    # derived index, so rollback clears it rather than fabricating a truncation.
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
