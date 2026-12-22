defmodule Ixway.Intel.Serving do
  @moduledoc """
  Builds the Bumblebee text-embedding serving this module's name identifies
  cluster-wide: `Nx.Serving.batched_run(Ixway.Intel.Serving, texts)`
  reaches it from any connected node through the `:pg` scope the `nx`
  application maintains.

  Weight policy is ADR-0023's, mechanically:

  * the repository is loaded at a pinned `:revision` — a hash, never a
    branch — into an explicit `cache_dir` (Bumblebee's default cache is a
    per-user path a numeric-UID container can't write; the configured
    directory also gives air-gapped installs a pre-seed target);
  * `params_filename` defaults to `model.safetensors` because Bumblebee's
    own search order prefers `pytorch_model.bin` when both exist, and a
    pickle from an untrusted repo is exactly the artifact ADR-0023 says not
    to load;
  * weights fetch at boot (the keeper's build task), never at request time —
    `:offline` makes even that fetch refuse to touch the network.

  Sentence-transformers models are trained for mean-pooled hidden state, not
  BERT's tanh CLS pooler that `:pooled_state` would give — hence
  `output_attribute: :hidden_state` + `:mean_pooling` + `:l2_norm`, so
  cosine similarity is a dot product downstream.

  `distributed_postprocessing` copies results off the EXLA backend before
  they cross the wire: an EXLA tensor is a NIF resource, and shipping one to
  a peer node ships a dangling reference.
  """

  alias Ixway.Intel

  @default_batch_size 8
  @default_batch_timeout 100

  @doc "The `%Nx.Serving{}` for the configured model. Slow: downloads on first run."
  @spec build() :: Nx.Serving.t()
  def build do
    config = Intel.config()
    repo = repository(config)

    {:ok, model_info} =
      Bumblebee.load_model(repo,
        params_filename: Keyword.get(config, :params_filename, "model.safetensors")
      )

    {:ok, tokenizer} = Bumblebee.load_tokenizer(repo)

    model_info
    |> Bumblebee.Text.text_embedding(tokenizer,
      output_attribute: :hidden_state,
      output_pool: :mean_pooling,
      embedding_processor: :l2_norm,
      compile: [
        batch_size: Keyword.get(config, :batch_size, @default_batch_size),
        # From `Intel.params/0`, not read separately: the truncation length is
        # part of the fingerprint's identity (ADR-0023), and a serving that
        # compiled for a different length than the generation string claims
        # would mint incomparable rows under one name.
        sequence_length: Intel.sequence_length()
      ],
      defn_options: [compiler: EXLA]
    )
    |> Nx.Serving.distributed_postprocessing(&off_device/1)
  end

  @doc "Child options for the named `Nx.Serving` process."
  @spec child_opts(serving :: Nx.Serving.t()) :: keyword()
  def child_opts(serving) do
    [
      serving: serving,
      name: __MODULE__,
      batch_timeout: Keyword.get(Intel.config(), :batch_timeout, @default_batch_timeout)
    ]
  end

  defp repository(config) do
    opts = [
      revision: Keyword.fetch!(config, :model_revision),
      cache_dir: cache_dir(config)
    ]

    opts = if Keyword.get(config, :offline, false), do: [{:offline, true} | opts], else: opts

    {:hf, Keyword.fetch!(config, :model_repo), opts}
  end

  defp cache_dir(config) do
    case Keyword.get(config, :cache_dir) do
      nil -> :filename.basedir(:user_cache, ~c"ixway/models") |> List.to_string()
      dir -> dir
    end
  end

  defp off_device(outputs) when is_list(outputs), do: Enum.map(outputs, &off_device/1)

  defp off_device(%{} = output) do
    Map.new(output, fn {key, value} -> {key, Nx.backend_copy(value, Nx.BinaryBackend)} end)
  end
end
