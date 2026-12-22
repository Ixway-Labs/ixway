defmodule Ixway.Capabilities.Aliases do
  @moduledoc """
  Resolving a publisher's spelling to a model id this deployment knows
  (ADR-0084 decision 3).

  This is the likeliest place for the whole feature to be confidently wrong,
  which is why every resolution records *how* it was made and only two of the
  four methods ever route.

  ## The four methods

    * `exact` — the label, after removing the source's **documented** effort
      suffix, equals a known model id. The removed suffix is kept as the
      row's `variant`: `claude-sonnet-5_max` is `claude-sonnet-5` at variant
      `max`, and a variant is one more measurement of the same model, which
      the projection averages across exactly as it averages across sources.
    * `catalog_alias` — llm_db lists the label in a model's `aliases`, and
      that model's id is known here. Implemented against `LLMDB.models/0`;
      llm_db carries aliases on a few dozen models today, so this method
      resolves rarely and correctly rather than often and loosely.
    * `operator_mapped` — a person wrote the pair down with
      `mix ixway.capabilities.alias`. Never produced here; only preserved.
    * `proposed_fuzzy` — a trailing `-YYYYMMDD` date suffix was stripped and
      the remainder is a known id (`claude-haiku-4-5-20251001` →
      `claude-haiku-4-5`), or the label differs from exactly one known id
      only in spelling: letter case, `:` written as `-`, or a leading
      `org/` (`MiniMax-M2.7` → `minimax-m2.7`, `openai/gpt-oss-120b` →
      `gpt-oss:120b`). A tag is never removed: `deepseek-v4-pro:0813` and
      `deepseek-v4-pro` stay different models. Stored with `confidence 0.8`
      and a populated `model_ref`, and **never consumed** by the projection
      or by any seed until an operator promotes it to `operator_mapped`.

  A label that matches nothing is stored with `model_ref: nil` — the
  unresolved marker, chosen deliberately — carrying the last
  method attempted. It is a listing for an operator, not a gap to guess
  across.

  ## What "known" means

  The union of three things, none of them a benchmark's opinion: every
  configured backend's non-wildcard `models:` entry (via
  `Ixway.Gateway.ModelCatalog.models_by_backend/0`, which already drops
  wildcards), every model an operator declared in `declared_capabilities`,
  and every `observed_models` row. All three reach `Ixway.Gateway.Capability`'s
  ETS descriptors, so the last two are read from there.

  This module reads ETS and Postgres and lives under `Ixway.Capabilities`,
  not `Ixway.Gateway` — `.reach.exs` forbids exactly the second thing under
  the gateway namespace, and nothing here is on the request path.
  """

  import Ecto.Query

  alias Ixway.Capabilities.ModelAlias
  alias Ixway.Gateway.{Capability, ModelCatalog}
  alias Ixway.Repo

  @type method :: :exact | :catalog_alias | :operator_mapped | :proposed_fuzzy

  @type resolution :: %{
          model_ref: String.t() | nil,
          match_method: String.t(),
          confidence: float() | nil,
          variant: String.t()
        }

  @fuzzy_confidence 0.8

  # A label whose method is one of these carries a `model_ref` the projection
  # and the seeds may consume. `proposed_fuzzy` is deliberately absent.
  @routing_methods ["exact", "catalog_alias", "operator_mapped"]

  @doc "The match methods whose `model_ref` may be routed on."
  @spec routing_methods() :: [String.t()]
  def routing_methods, do: @routing_methods

  @doc """
  Every model id this deployment knows, as a `MapSet`.

  Reads the live catalogue and the live descriptors, so a model an operator
  added to `declared_capabilities` is resolvable on the next seed without a
  migration.
  """
  @spec known_ids() :: MapSet.t(String.t())
  def known_ids do
    from_catalog = ModelCatalog.models_by_backend() |> Map.keys()

    from_descriptors =
      Enum.map(Capability.all(), fn {{_backend, model}, _descriptor} -> model end)

    MapSet.new(from_catalog ++ from_descriptors)
  end

  @doc """
  Resolves one published label against `known`, given a source's documented
  effort suffixes.

  Pure: no database, no ETS. `known` comes from `known_ids/0` and `suffixes`
  from the adapter, because an effort suffix is a property of the publisher's
  spelling convention and not a general string rule — Epoch writes
  `_xhigh` and `_32K`, and inventing a suffix set for a source that does not
  use one would strip a real part of a model's name.
  """
  @spec resolve(label :: String.t(), known :: MapSet.t(String.t()), suffixes :: [String.t()]) ::
          resolution()
  def resolve(label, known, suffixes) do
    {base, variant} = split_variant(label, suffixes)

    cond do
      MapSet.member?(known, label) ->
        %{model_ref: label, match_method: "exact", confidence: 1.0, variant: ""}

      MapSet.member?(known, base) ->
        %{model_ref: base, match_method: "exact", confidence: 1.0, variant: variant}

      catalog_ref = catalog_alias(base, known) ->
        %{
          model_ref: catalog_ref,
          match_method: "catalog_alias",
          confidence: 1.0,
          variant: variant
        }

      fuzzy = undated(base, known) || respelled(base, known) ->
        %{
          model_ref: fuzzy,
          match_method: "proposed_fuzzy",
          confidence: @fuzzy_confidence,
          variant: variant
        }

      true ->
        %{model_ref: nil, match_method: "proposed_fuzzy", confidence: nil, variant: variant}
    end
  end

  @doc """
  Splits a label into `{base, variant}` by removing one documented suffix.

  Only one, and only from the end: `claude-opus-4-8_low` is `claude-opus-4-8`
  at `low`, and `qwen3-30b-a3b_8B` — where `_8B` is part of the model's name
  and not an effort — keeps its suffix because `8B` is not on any adapter's
  documented list.
  """
  @spec split_variant(label :: String.t(), suffixes :: [String.t()]) ::
          {base :: String.t(), variant :: String.t()}
  def split_variant(label, suffixes) do
    Enum.find_value(suffixes, {label, ""}, fn suffix ->
      candidate = "_" <> suffix

      if String.ends_with?(label, candidate) and byte_size(label) > byte_size(candidate) do
        {binary_part(label, 0, byte_size(label) - byte_size(candidate)), suffix}
      end
    end)
  end

  @doc """
  Upserts one resolution, and never downgrades an operator's own mapping.

  Idempotent on `(source, source_model_label)`. `operator_mapped` is the one
  method a re-ingest must not overwrite: an operator promoted a fuzzy
  candidate precisely because the automatic answer was wrong, and a nightly
  seed that re-derived the wrong answer over it would undo the promotion
  silently.
  """
  @spec upsert(source :: String.t(), label :: String.t(), resolution()) ::
          {:ok, ModelAlias.t()} | {:error, term()}
  def upsert(source, label, resolution) do
    now = DateTime.utc_now()

    entry = %{
      id: Ecto.UUID.generate(),
      source: source,
      source_model_label: label,
      model_ref: resolution.model_ref,
      match_method: resolution.match_method,
      confidence: resolution[:confidence],
      resolved_by: resolution[:resolved_by],
      inserted_at: now,
      updated_at: now
    }

    Repo.insert_all(ModelAlias, [entry],
      conflict_target: [:source, :source_model_label],
      on_conflict:
        from(a in ModelAlias,
          where: a.match_method != "operator_mapped",
          update: [
            set: [
              model_ref: fragment("EXCLUDED.model_ref"),
              match_method: fragment("EXCLUDED.match_method"),
              confidence: fragment("EXCLUDED.confidence"),
              resolved_by: fragment("EXCLUDED.resolved_by"),
              updated_at: fragment("EXCLUDED.updated_at")
            ]
          ]
        )
    )

    {:ok, get(source, label)}
  end

  @doc """
  Records an operator's own mapping, which outranks every automatic method.

  `resolved_by` is free text — a name, a ticket, a reason — and is what an
  audit reads when the mapping turns out to be wrong.
  """
  @spec map(
          source :: String.t(),
          label :: String.t(),
          model_ref :: String.t(),
          resolved_by :: String.t() | nil
        ) :: {:ok, ModelAlias.t()} | {:error, term()}
  def map(source, label, model_ref, resolved_by \\ nil) do
    now = DateTime.utc_now()

    entry = %{
      id: Ecto.UUID.generate(),
      source: source,
      source_model_label: label,
      model_ref: model_ref,
      match_method: "operator_mapped",
      confidence: 1.0,
      resolved_by: resolved_by,
      inserted_at: now,
      updated_at: now
    }

    Repo.insert_all(ModelAlias, [entry],
      conflict_target: [:source, :source_model_label],
      on_conflict: {:replace, [:model_ref, :match_method, :confidence, :resolved_by, :updated_at]}
    )

    {:ok, get(source, label)}
  end

  @doc "One recorded alias, or nil."
  @spec get(source :: String.t(), label :: String.t()) :: ModelAlias.t() | nil
  def get(source, label) do
    Repo.get_by(ModelAlias, source: source, source_model_label: label)
  end

  @doc """
  `label -> model_ref` for the operator's own mappings on a source.

  Only `operator_mapped`, deliberately: a seed consults this *before*
  re-deriving, so a label an operator promoted keeps their answer, and a
  label the automatic methods already resolved is re-derived like any other
  (a backend added since the last seed can only make it resolve *better*).
  """
  @spec operator_mapped(source :: String.t()) :: %{String.t() => String.t()}
  def operator_mapped(source) do
    Repo.all(
      from a in ModelAlias,
        where:
          a.source == ^source and a.match_method == "operator_mapped" and not is_nil(a.model_ref),
        select: {a.source_model_label, a.model_ref}
    )
    |> Map.new()
  end

  @doc "Every recorded alias for a source, label order."
  @spec for_source(source :: String.t()) :: [ModelAlias.t()]
  def for_source(source) do
    Repo.all(from a in ModelAlias, where: a.source == ^source, order_by: a.source_model_label)
  end

  @doc """
  The `label -> model_ref` map a seed may consume for a source.

  `proposed_fuzzy` rows are absent by construction: they carry a `model_ref`
  and are still not a mapping anything routes on.
  """
  @spec routable(source :: String.t()) :: %{String.t() => String.t()}
  def routable(source) do
    Repo.all(
      from a in ModelAlias,
        where:
          a.source == ^source and a.match_method in @routing_methods and not is_nil(a.model_ref),
        select: {a.source_model_label, a.model_ref}
    )
    |> Map.new()
  end

  # llm_db carries `aliases` on a few dozen models. Built once per resolve
  # pass would be better than once per label, but a seed resolves a few
  # hundred labels and this walks 6k structs, so it is memoized in the
  # process dictionary's stead by the caller passing the same `known` — see
  # `alias_index/0`, which is cached in `:persistent_term` for the life of
  # the node.
  defp catalog_alias(label, known) do
    case Map.get(alias_index(), label) do
      nil -> nil
      model_ref -> if MapSet.member?(known, model_ref), do: model_ref, else: nil
    end
  end

  @index_key {__MODULE__, :alias_index}

  @doc """
  `published alias -> llm_db model id`, built once per node.

  Cached in `:persistent_term` because building it walks every model llm_db
  knows (~6,000 structs) and the catalogue is a compile-time artifact of the
  dependency and does not change while the node is up.
  """
  @spec alias_index() :: %{String.t() => String.t()}
  def alias_index do
    case :persistent_term.get(@index_key, nil) do
      nil ->
        index = build_alias_index()
        :persistent_term.put(@index_key, index)
        index

      index ->
        index
    end
  end

  defp build_alias_index do
    for model <- LLMDB.models(),
        published <- model.aliases || [],
        into: %{},
        do: {published, model.id}
  rescue
    # llm_db loads its catalogue lazily and can fail on a machine with no
    # packaged snapshot. A missing catalogue costs this method and nothing
    # else — `exact` and the operator's own mappings still resolve.
    _exception -> %{}
  end

  # `claude-haiku-4-5-20251001` -> `claude-haiku-4-5`. Only a trailing eight
  # digits behind a hyphen, and only when the remainder is a model we know:
  # a date suffix is the one rename pattern every vendor in the corpus uses,
  # and anything looser is the `-codex` near-miss ADR-0084 decision 3 refuses.
  defp undated(label, known) do
    case Regex.run(~r/\A(.+)-\d{8}\z/, label) do
      [_whole, base] -> if MapSet.member?(known, base), do: base, else: nil
      nil -> nil
    end
  end

  # Spelling only, and only when exactly one known id answers: a label two
  # ids could mean is left for an operator. The namespace is dropped only
  # after the plain respelling found nothing, so `gpt-oss-20b` prefers
  # `gpt-oss:20b` over `openai/gpt-oss-20b`.
  defp respelled(label, known) do
    Enum.find_value([&spelling/1, &(&1 |> spelling() |> unnamespaced())], fn normal ->
      target = normal.(label)

      case Enum.filter(known, &(normal.(&1) == target)) do
        [only] -> only
        _none_or_ambiguous -> nil
      end
    end)
  end

  defp spelling(id), do: id |> String.downcase() |> String.replace(":", "-")
  defp unnamespaced(id), do: id |> String.split("/") |> List.last()
end
