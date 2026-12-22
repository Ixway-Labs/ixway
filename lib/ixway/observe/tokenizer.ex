defmodule Ixway.Observe.Tokenizer do
  @moduledoc """
  A local BPE tokenizer, used to weigh a block rather than to price one.

  ## What this is for, and what it is not

  `Ixway.Observe.Apportion` already makes a span's total exact — it is billed
  truth. The only thing estimated is the **split between the blocks inside
  that span**, and until now that split came from character length corrected
  by class (`Ixway.Observe.TokenEstimate`, 2.4 chars/token for JSON-shaped
  blocks against 3.0 for prose). That is arithmetic over an average; a real
  tokenizer counts.

  This is deliberately *not* exactness, and its rows never claim to be.
  Anthropic does not publish its vocabulary, so a local tokenizer's absolute
  counts are wrong for a Claude model by some unknown margin. But absolute
  counts are not what apportionment needs. It needs the *ratio* between two
  blocks in the same span, and the error in a ratio between two similar
  byte-level BPE vocabularies is far smaller than the error in a ratio
  between character counts — which is why this earns its own method name,
  `local_tokenizer`, sitting between `estimate` and the measured set rather
  than joining it. `mix ixway.enrich` (ADR-0028) remains the only path to a
  count the provider itself agrees with.

  ## Pinned, not operator-supplied

  The revision must be **a hash and never a branch**: a moving vocabulary
  would silently change what every stored count means. It does not have to be
  named by the operator, though, and config.exs ships one — a hash committed
  to the repository is pinned, reviewed like any other change, and
  self-healing, because changing it makes every block counted under the old
  one a candidate again (`Ixway.Observe.Tokenize`).

  That is the difference from the intel embedder (ADR-0023), which stays
  operator-named: its revision is part of a fingerprint's *identity*, with no
  equivalent repair when it moves.

  Naming a `repo` without a `revision` still resolves off. Half a
  configuration is a moving vocabulary wearing a pinned one's clothes, and
  the fallback — `TokenEstimate` — costs a deployment nothing it had.

      config :ixway, Ixway.Observe.Tokenizer,
        repo: "Xenova/gpt-4o",
        revision: "<a commit hash>"

  `file:` loads a `tokenizer.json` from disk instead, for air-gapped installs
  and for tests; it takes precedence over `repo`.

  **Turning it off is `enabled: false`, never `[]`.** `Config` deep-merges
  keyword lists, so a later `config :ixway, __MODULE__, []` merges with the
  shipped pin and leaves it exactly where it was — an "off" switch that
  silently does nothing. An explicit flag survives the merge.

  ## Loading

  The tokenizer is a NIF resource, safe to share across processes, so it is
  loaded once and kept in `:persistent_term`. **Failure is memoized too**: a
  backfill walks hundreds of thousands of blocks, and retrying a failed
  network fetch on each one would turn a missing config into an outage of
  wall-clock time. `reload/0` clears it.
  """

  require Logger

  @key {__MODULE__, :resolved}

  @typedoc "A loaded tokenizer, or the reason there is none."
  @type resolved :: {:ok, Tokenizers.Tokenizer.t(), String.t()} | {:error, term()}

  @doc "Whether a tokenizer is named in config at all (config.exs ships one)."
  @spec configured?() :: boolean()
  def configured?, do: config() != [] and config()[:enabled] != false

  @doc """
  The tokenizer's identity, as stored beside every count it produced.

  A count is only comparable to another count from the same vocabulary, so
  the identity is recorded rather than assumed — re-pointing at a different
  repo or revision must read as "these rows were counted by something else",
  not as a silent change of meaning.
  """
  @spec id() :: String.t() | nil
  def id do
    case resolve() do
      {:ok, _tokenizer, id} -> id
      {:error, _reason} -> nil
    end
  end

  @doc "Tokens in one string, or `:unavailable` when no tokenizer is loaded."
  @spec count(text :: binary()) :: {:ok, non_neg_integer()} | :unavailable
  def count(text) when is_binary(text) do
    case count_batch([text]) do
      {:ok, [count]} -> {:ok, count}
      :unavailable -> :unavailable
    end
  end

  @doc """
  Tokens in each of many strings, in order.

  Batched because the Rust tokenizer parallelises a batch internally, which
  is the difference between a backfill measured in minutes and one measured
  in hours. Special tokens are **not** added: a block is a fragment of a
  prompt, never a sequence on its own, and prepending a BOS to each one would
  inflate every short block's weight relative to a long one.
  """
  @spec count_batch(texts :: [binary()]) :: {:ok, [non_neg_integer()]} | :unavailable
  def count_batch([]), do: {:ok, []}

  def count_batch(texts) when is_list(texts) do
    with {:ok, tokenizer, _id} <- resolve(),
         {:ok, encodings} <-
           Tokenizers.Tokenizer.encode_batch(tokenizer, texts, add_special_tokens: false) do
      {:ok, Enum.map(encodings, &Tokenizers.Encoding.get_length/1)}
    else
      # Not configured is the default state, not a fault — warning on it would
      # put a line in the log for every batch of a backfill nobody asked for.
      {:error, reason} when reason in [:not_configured, :disabled] ->
        :unavailable

      {:error, reason} ->
        Logger.warning("ixway: local tokenizer unavailable: #{inspect(reason)}")
        :unavailable
    end
  end

  @doc """
  Why there is no tokenizer, or `nil` when there is one.

  For a caller labelling a fault. Reasons are a small closed set from `load/0`
  except for the transport's own, which is an arbitrary string — so a caller
  putting this on a metric label must bound it rather than pass it through.
  """
  @spec unavailable_reason() :: term() | nil
  def unavailable_reason do
    case resolve() do
      {:ok, _tokenizer, _id} -> nil
      {:error, reason} -> reason
    end
  end

  @doc "Drops the memoized tokenizer so the next call loads again."
  @spec reload() :: :ok
  def reload, do: :persistent_term.erase(@key) && :ok

  # Memoized both ways on purpose — see the moduledoc.
  @spec resolve() :: resolved()
  defp resolve do
    case :persistent_term.get(@key, :unresolved) do
      :unresolved ->
        resolved = load()
        :persistent_term.put(@key, resolved)
        resolved

      resolved ->
        resolved
    end
  end

  defp load do
    config = config()

    cond do
      # See the moduledoc: `[]` cannot mean off, because Config merges it away.
      config[:enabled] == false ->
        {:error, :disabled}

      config == [] ->
        {:error, :not_configured}

      path = config[:file] ->
        with {:ok, tokenizer} <- Tokenizers.Tokenizer.from_file(path) do
          {:ok, tokenizer, config[:revision] || Path.basename(path)}
        end

      repo = config[:repo] ->
        load_pretrained(repo, config)

      true ->
        {:error, :not_configured}
    end
  end

  # A repo without a revision is half a configuration, and half a
  # configuration resolves off rather than to whatever the branch says today.
  defp load_pretrained(repo, config) do
    case config[:revision] do
      revision when is_binary(revision) and revision != "" ->
        cache_dir =
          config[:cache_dir] || :filename.basedir(:user_cache, "tokenizers_elixir")

        # Refuse an unusable cache before downloading. The dependency raises
        # File.Error on a mkdir/write failure; keep that environmental fault
        # on the same memoized unavailable path as a failed transport.
        with :ok <- prepare_cache(cache_dir),
             {:ok, tokenizer} <-
               Tokenizers.Tokenizer.from_pretrained(repo,
                 revision: revision,
                 cache_dir: cache_dir
               ) do
          {:ok, tokenizer, "#{repo}@#{String.slice(revision, 0, 12)}"}
        end

      _absent ->
        {:error, :no_revision}
    end
  rescue
    exception in File.Error -> {:error, {:cache_io, cache_failure(exception.reason)}}
  end

  # Only load_pretrained/2 calls this, with operator startup configuration or
  # the OS user-cache directory. No request-derived path reaches this function.
  # sobelow_skip ["Traversal.FileModule"]
  defp prepare_cache(path) do
    case File.mkdir_p(path) do
      :ok -> :ok
      {:error, reason} -> {:error, {:cache_io, cache_failure(reason)}}
    end
  end

  # No filename, exception message, configuration or arbitrary term escapes.
  defp cache_failure(reason)
       when reason in [:eacces, :enotdir, :enoent, :enospc, :erofs, :edquot, :eio],
       do: reason

  defp cache_failure(_reason), do: :file_error

  defp config, do: Application.get_env(:ixway, __MODULE__, [])
end
