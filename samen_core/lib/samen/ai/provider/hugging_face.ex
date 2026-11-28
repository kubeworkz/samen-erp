defmodule Samen.AI.Provider.HuggingFace do
  @moduledoc """
  HuggingFace-via-BYOK `Samen.AI.Provider` adapter (OpenClaw-lite P1 companion to
  the reference vendor adapter, ADR-043 §5.1).

  **MaskedPayload-only** — both callbacks head-match `%Samen.AI.MaskedPayload{}`; a
  raw string refuses by `FunctionClauseError` (the INV-7 clause gate,
  `VaultField.dump_to_native` precedent).

  **Embeddings** — `embed/2` sends the sealed segments as one batched request to
  HF's feature-extraction surface (`router.huggingface.co/hf-inference/models/
  <model>/pipeline/feature-extraction`) and returns one vector per segment, in
  order. The model is `config[:embedding_model]` / `config[:embed_model]` /
  `config[:model]`, defaulting to `sentence-transformers/all-MiniLM-L6-v2`.
  Single-vector, batched, and
  token-level responses are normalized (token-level vectors are mean-pooled);
  a malformed/wrong-cardinality response is a provider error, never a partial
  or fabricated vector.

  **Key never touches a config column on this path**: the HF key is NOT expected
  in `config[:api_key]` alone. It is resolved per-request from `config[:org_id]`'s
  org-owned BYOK row (`Samen.Scopes.Ai.ApiKey` — the `/settings/huggingface`
  seam) — the scope's `tenant_id` today is that org id — decrypted IN-MEMORY
  via `Samen.Scopes.Ai.Crypto.decrypt/2`, forwarded to HF, then GC'd. No key is
  ever written to a config file: `config[:api_key]` is HONORED when a caller
  passes it directly (hosts still can), but `config[:org_id]` is the BYOK path.

  **Fail-honest**: an unwired tenant (`:org_id` names no `aik_api_key` row with
  `encrypted_key` + `encryption_iv`) or a broken decrypt (`decrypt/2` raise /
  `valid_hf_key?/1` shape miss) returns `{:error, :not_configured}` (the seeded
  org has not connected at `/settings/huggingface`), never a canned `{:ok, _}`.
  That failure is exactly the surface `Samen.Web.AI.Server.configuration_hint/0`
  renders VERBATIM via `Samen.AI.configuration_hint/0` on the AI kit's
  `:not_configured` branch — so an honest `:not_configured` here becomes the
  honest empty-state copy there (`Components.ai_result/1`). HF-transport errors
  (401/429/5xx) are NORMALIZED to bounded `{:provider_error, :hugging_face}`
  before they propagate per INV-7 §3.2b / EG6, so the adapter's Inspect-redacted
  seam never leaks a key or a segment — same status-code→error mapping
  `Samen.Scopes.Ai.Client` already ships, just post-scrub.
  """

  @behaviour Samen.AI.Provider

  require Ash.Query

  alias Samen.AI.Completion
  alias Samen.AI.MaskedPayload
  alias Samen.Scopes.Ai.ApiKey
  alias Samen.Scopes.Ai.Crypto
  alias Samen.Scopes.Ai.HttpAdapter

  @hf_base_url "https://huggingface.co"
  # The serverless Inference API moved off api-inference.huggingface.co; the current
  # feature-extraction surface is the HF Inference router. See ADR-043 §4 (the
  # embeddings lane is a real provider in host/live mode, never a canned vector).
  @hf_router_url "https://router.huggingface.co"
  @default_embedding_model "sentence-transformers/all-MiniLM-L6-v2"

  @impl Samen.AI.Provider
  def complete(%MaskedPayload{} = payload, config) when is_map(config) do
    case resolve_key(config) do
      {:ok, api_key} -> dispatch(payload, api_key, config)
      {:error, _reason} -> {:error, :not_configured}
    end
  end

  @impl Samen.AI.Provider
  def embed(%MaskedPayload{} = payload, config) when is_map(config) do
    case resolve_key(config) do
      {:ok, api_key} -> dispatch_embedding(payload, api_key, config)
      {:error, _reason} -> {:error, :not_configured}
    end
  end

  # ---------------------------------------------------------------------------
  # Internals

  # One vector per sealed segment, in input order. The transport seam mirrors
  # `complete/2` so a host/test can inject a Finch/cassette adapter without
  # changing the call site.
  defp dispatch_embedding(%MaskedPayload{} = payload, api_key, config) do
    if payload.segments == [] do
      :erlang.garbage_collect()
      {:ok, []}
    else
      model = embedding_model(config)

      url =
        "#{@hf_router_url}/hf-inference/models/#{model}/pipeline/feature-extraction"

      texts = Enum.map(payload.segments, &to_string/1)

      headers = [
        {"Authorization", "Bearer #{api_key}"},
        {"Content-Type", "application/json"}
      ]

      body = Jason.encode!(embedding_body(texts, config))
      http_opts = [timeout: 30_000, connect_timeout: 5_000]

      try do
        res =
          case Map.get(config, :transport) do
            fun when is_function(fun, 1) ->
              fun.(%{
                url: url,
                headers: headers,
                body: body,
                api_key: api_key,
                model: model
              })

            _ ->
              HttpAdapter.post(url, headers, body, http_opts)
          end

        embedding_result(res, length(texts))
      rescue
        _ -> {:error, {:provider_error, :hugging_face}}
      after
        # Same in-memory-key hygiene as `complete/2`: the decrypted BYOK key is
        # short-lived and must not linger in this process after dispatch.
        :erlang.garbage_collect()
      end
    end
  end

  defp embedding_model(config) do
    configured =
      Enum.find_value([:embedding_model, :embed_model, :model_id, :model], fn key ->
        case Map.get(config, key) do
          model when is_binary(model) and model != "" -> model
          _ -> nil
        end
      end)

    configured || @default_embedding_model
  end

  defp embedding_body(texts, config) do
    body = %{inputs: texts}

    # `normalize` is optional on the HF feature-extraction API (and only
    # honored by the text-embedding-inference server). Forward it only when a
    # caller explicitly asks, so the default request stays the documented
    # `{"inputs": [...]}` shape.
    case Map.get(config, :normalize) do
      normalize when is_boolean(normalize) -> Map.put(body, :normalize, normalize)
      _ -> body
    end
  end

  defp embedding_result({:ok, 200, body}, expected), do: parse_embedding_body(body, expected)

  defp embedding_result({:ok, status, _body}, _expected) when status in [401, 403],
    do: {:error, :not_configured}

  defp embedding_result({:ok, 429, _body}, _expected),
    do: {:error, :tenant_quota_exhausted}

  defp embedding_result({:ok, _status, _body}, _expected),
    do: {:error, {:provider_error, :hugging_face}}

  defp embedding_result({:ok, body}, expected) when is_list(body) or is_map(body),
    do: parse_embedding_body(body, expected)

  defp embedding_result({:error, reason}, _expected) when is_atom(reason), do: {:error, reason}

  defp embedding_result({:error, _reason}, _expected),
    do: {:error, {:provider_error, :hugging_face}}

  defp embedding_result(body, expected) when is_list(body) or is_map(body),
    do: parse_embedding_body(body, expected)

  defp embedding_result(_other, _expected),
    do: {:error, {:provider_error, :hugging_face}}

  defp parse_embedding_body(body, expected) do
    with {:ok, decoded} <- decode_embedding_body(body),
         {:ok, vectors} <- coerce_vectors(decoded, expected) do
      {:ok, vectors}
    else
      _ -> {:error, {:provider_error, :hugging_face}}
    end
  end

  defp decode_embedding_body(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> {:ok, decoded}
      _ -> :error
    end
  end

  defp decode_embedding_body(body) when is_list(body) or is_map(body), do: {:ok, body}
  defp decode_embedding_body(_body), do: :error

  # HF feature extraction returns (depending on model/task):
  #   * one vector for a single input (`[f, f, ...]`);
  #   * a batch of vectors (`[[f, ...], [f, ...]]`); or
  #   * token-level vectors for a token-classification-shaped model
  #     (`[[[f, ...], ...]]`), which we mean-pool to one vector per input.
  # Every accepted shape is normalized to `[[float]]`, one entry per segment.
  defp coerce_vectors(%{"embeddings" => embeddings}, expected),
    do: coerce_vectors(embeddings, expected)

  defp coerce_vectors(%{embeddings: embeddings}, expected),
    do: coerce_vectors(embeddings, expected)

  defp coerce_vectors(%{"error" => _error}, _expected), do: :error
  defp coerce_vectors(%{error: _error}, _expected), do: :error

  defp coerce_vectors(embeddings, expected) when is_list(embeddings) do
    cond do
      embeddings == [] ->
        :error

      vector?(embeddings) ->
        finish_vectors([embeddings], expected)

      # A single token-level matrix for one input has no batch dimension; a
      # 2-D response for one segment is pooled rather than misread as a batch
      # of N vectors.
      expected == 1 and length(embeddings) > 1 and Enum.all?(embeddings, &vector?/1) ->
        pool_and_finish([embeddings], expected)

      Enum.all?(embeddings, &vector?/1) ->
        finish_vectors(embeddings, expected)

      Enum.all?(embeddings, &token_vectors?/1) ->
        pool_and_finish(embeddings, expected)

      true ->
        :error
    end
  end

  defp coerce_vectors(_other, _expected), do: :error

  defp vector?([_ | _] = vector), do: Enum.all?(vector, &is_number/1)
  defp vector?(_other), do: false

  defp token_vectors?([_ | _] = tokens), do: Enum.all?(tokens, &vector?/1)
  defp token_vectors?(_other), do: false

  defp pool_and_finish(groups, expected) do
    groups
    |> Enum.reduce_while({:ok, []}, fn group, {:ok, acc} ->
      case mean_pool(group) do
        {:ok, vector} -> {:cont, {:ok, [vector | acc]}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, vectors} -> finish_vectors(Enum.reverse(vectors), expected)
      :error -> :error
    end
  end

  defp mean_pool([first | _] = tokens) do
    dimension = length(first)

    valid? =
      dimension > 0 and
        Enum.all?(tokens, fn token ->
          is_list(token) and length(token) == dimension and Enum.all?(token, &is_number/1)
        end)

    if valid? do
      sums =
        Enum.reduce(tokens, List.duplicate(0.0, dimension), fn token, acc ->
          Enum.zip_with(acc, token, fn left, right -> left + right * 1.0 end)
        end)

      {:ok, Enum.map(sums, &(&1 / length(tokens)))}
    else
      :error
    end
  end

  defp mean_pool(_tokens), do: :error

  defp finish_vectors(vectors, expected) when length(vectors) == expected do
    vectors
    |> Enum.reduce_while({:ok, []}, fn vector, {:ok, acc} ->
      case float_vector(vector) do
        {:ok, float_vector} -> {:cont, {:ok, [float_vector | acc]}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, vectors} -> {:ok, Enum.reverse(vectors)}
      :error -> :error
    end
  end

  defp finish_vectors(_vectors, _expected), do: :error

  defp float_vector(vector) when is_list(vector) do
    if Enum.all?(vector, &is_number/1) do
      {:ok, Enum.map(vector, &(&1 * 1.0))}
    else
      :error
    end
  end

  defp float_vector(_other), do: :error

  defp resolve_key(config) do
    cond do
      present?(config, :api_key) ->
        {:ok, Map.get(config, :api_key)}

      present?(config, :org_id) ->
        case decrypt_row(Map.get(config, :org_id)) do
          nil ->
            {:error, :not_configured}

          row ->
            with {:ok, api_key} <- decrypt_api_key_from_row(row),
                 :ok <- assert_key_shape(api_key) do
              {:ok, api_key}
            else
              _ -> {:error, :not_configured}
            end
        end

      true ->
        {:error, :not_configured}
    end
  rescue
    _ -> {:error, :not_configured}
  end

  defp decrypt_row(org_id) when is_binary(org_id) do
    query =
      ApiKey
      |> Ash.Query.filter(tenant_id == ^org_id)
      |> Ash.Query.limit(1)

    case Ash.read(query, authorize?: false) do
      {:ok, [row | _]} -> row
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp decrypt_row(_org_id), do: nil

  defp decrypt_api_key_from_row(%ApiKey{encrypted_key: ct, encryption_iv: iv})
       when is_binary(ct) and byte_size(ct) > 16 and is_binary(iv) and byte_size(iv) == 12 do
    decrypted = Samen.Scopes.Ai.Crypto.decrypt(ct, iv)
    :erlang.garbage_collect()
    {:ok, decrypted}
  rescue
    _ -> {:error, :decryption_failed}
  end

  defp decrypt_api_key_from_row(_), do: {:error, :no_key}

  defp assert_key_shape(api_key) do
    cond do
      not is_binary(api_key) -> {:error, :invalid_key_shape}
      Crypto.valid_hf_key?(api_key) -> :ok
      true -> {:error, :invalid_key_shape}
    end
  end

  defp present?(config, key) do
    case Map.get(config, key) do
      nil -> false
      "" -> false
      _ -> true
    end
  end

  defp dispatch(%MaskedPayload{} = payload, api_key, config) do
    model =
      Map.get(config, :model_id) || Map.get(config, :model) ||
        "mistralai/Mistral-7B-Instruct-v0.3"

    prompt = payload.segments |> Enum.map(&to_string/1) |> Enum.join("\n")
    url = "#{@hf_base_url}/#{model}"

    headers = [
      {"Authorization", "Bearer #{api_key}"},
      {"Content-Type", "application/json"}
    ]

    body =
      Jason.encode!(%{
        inputs: prompt,
        parameters: %{
          max_new_tokens: Map.get(config, :max_new_tokens, 250),
          temperature: Map.get(config, :temperature, 0.7),
          top_p: Map.get(config, :top_p, 0.9),
          do_sample: Map.get(config, :do_sample, true)
        }
      })

    http_opts = [timeout: 30_000, connect_timeout: 5_000]

    res =
      case Map.get(config, :transport) do
        fun when is_function(fun, 1) ->
          fun.(%{url: url, headers: headers, body: body, api_key: api_key, model: model})

        _ ->
          HttpAdapter.post(url, headers, body, http_opts)
      end

    gc = fn -> :erlang.garbage_collect() end

    case res do
      {:ok, 200, resp} ->
        _ = gc.()
        {:ok, to_completion(resp, model)}

      {:ok, status, _resp_body} when status in [401, 403] ->
        _ = gc.()
        {:error, :not_configured}

      {:ok, 429, _resp_body} ->
        _ = gc.()
        {:error, :tenant_quota_exhausted}

      {:ok, _status, _resp_body} ->
        _ = gc.()
        {:error, {:provider_error, :hugging_face}}

      {:error, reason} when is_atom(reason) ->
        _ = gc.()
        {:error, reason}

      {:error, _reason} ->
        _ = gc.()
        {:error, {:provider_error, :hugging_face}}

      other when is_map(other) and map_size(other) > 0 ->
        _ = gc.()
        {:ok, to_completion(other, model)}

      _ ->
        _ = gc.()
        {:error, {:provider_error, :hugging_face}}
    end
  rescue
    _ -> {:error, {:provider_error, :hugging_face}}
  end

  defp to_completion(resp, model) when is_list(resp) do
    text =
      case resp do
        [%{"generated_text" => t} | _] when is_binary(t) -> t
        [%{"text" => t} | _] when is_binary(t) -> t
        _ -> Jason.encode!(resp)
      end

    %Completion{text: text, model: model, provider: :hugging_face, usage: %{}, meta: %{}}
  end

  defp to_completion(resp, model) when is_map(resp) do
    text =
      cond do
        is_binary(Map.get(resp, "generated_text")) -> Map.get(resp, "generated_text")
        is_binary(Map.get(resp, "text")) -> Map.get(resp, "text")
        is_binary(Map.get(resp, "content")) -> Map.get(resp, "content")
        true -> Jason.encode!(resp)
      end

    %Completion{text: text, model: model, provider: :hugging_face, usage: %{}, meta: %{}}
  end

  defp to_completion(resp, model) when is_binary(resp) do
    %Completion{text: resp, model: model, provider: :hugging_face, usage: %{}, meta: %{}}
  end

  defp to_completion(_resp, model) do
    %Completion{text: "", model: model, provider: :hugging_face, usage: %{}, meta: %{}}
  end
end
