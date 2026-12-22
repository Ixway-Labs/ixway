defmodule Ixway.Observe.AIBOM.Gateway do
  @moduledoc """
  Ixway itself as a component of the bill: the gateway every request in it
  passed through, with the controls it applied and what it keeps.

  One `:gateway` component, `gateway:ixway`, present only when the bill has
  requests (an empty window still has no components). Its version is the
  application version of the node that assembled the bill, which during a
  rolling upgrade may differ from the node that carried a given request.
  Its source revision is the commit the running image was built from
  (`IXWAY_SOURCE_REVISION`, set from the image's `REVISION` build argument),
  read at run time and accepted only as a hexadecimal commit hash; a custom
  build or a development checkout leaves it unknown.

  Relationships: each client `uses` the gateway, and the gateway
  `dispatches_to` each backend service in the bill.

  ## Controls

  Each control is a fact with basis `:configured`, as of the bill's
  `generated_at`, read from the setting or the code that enforces it:
  caller authentication, client credential passthrough, model eligibility,
  budgets and rate limits (approximate preflight estimates and asynchronous
  spend counters, never a hard ceiling), privacy mode, raw capture and
  retention, credential redaction, the ledger's hash chain, export auditing,
  host withholding in exports, and what Ixway itself does with traffic.
  None names a URL, a secret, an environment variable or a person.

  Per-key controls are counted over the keys that carried the filter's
  requests (`Ixway.Observe.AIBOM.Reads.key_controls/1`). When the filter
  narrows the bill to one person or one key, the counts would describe that
  person's or key's own settings, so they are not summarised.
  """

  alias Ixway.Gateway.Backend
  alias Ixway.Observe.AIBOM.Sources
  alias Ixway.Observe.Chain
  alias Ixway.Operator.Settings
  alias Ixway.Query.Filter

  @id "gateway:ixway"
  @licence "AGPL-3.0-only"

  # Filter fields that narrow the bill to one person or one key.
  @narrowing_fields [:principal, :user, :device_id, :key_id, :key]

  @settings ~w(gateway.raw_capture retention.raw_capture_days retention.forget_content_days
               retention.ledger_days audit.retention_days routing.unknown_model extract.backend
               ask.enabled ask.include_content intel.contribute semantic_cache.enabled
               shaping.enabled)

  @narrowed "narrowed to one person or key; per-key controls not summarised"
  @no_keys "no key carried traffic in the period"

  @doc "The gateway component's id."
  @spec id() :: String.t()
  def id, do: @id

  @doc "The public source repository, as `mix.exs` names it."
  @spec repository() :: String.t()
  defdelegate repository, to: Ixway.SourceCode

  @doc "The licence the image declares (its `org.opencontainers.image.licenses` label)."
  @spec licence() :: String.t()
  def licence, do: @licence

  @doc """
  The commit the running image was built from, or `nil`: `IXWAY_SOURCE_REVISION`
  when it is a 40- or 64-character lowercase hexadecimal hash, never anything
  else (the image's default, `unknown`, and any other text read as absent).
  """
  @spec source_revision() :: String.t() | nil
  defdelegate source_revision, to: Ixway.SourceCode, as: :revision

  @doc """
  Whether the filter narrows the bill to one person or one key: a clause on
  a person or key field that is not a negation or a presence test.
  """
  @spec narrowed?(Filter.t()) :: boolean()
  def narrowed?(%Filter{} = filter) do
    filter
    |> Filter.leaves()
    |> Enum.any?(fn {field, op, _value} ->
      field in @narrowing_fields and op not in [:neq, :nin, :exists]
    end)
  end

  @doc """
  The gateway's part of the bill. `inputs`: `:requests` (the bill's
  totals read), `:key_controls` (`Reads.key_controls/1`'s row, or `nil` when
  narrowed), `:narrowed?`, `:services` and `:clients` (component ids in the
  bill), `:backends` (backend ids), `:generated_at`, `:version` and
  `:organization` (the declared organization as a fact, or `nil`).
  """
  @spec part(map()) :: map()
  def part(%{requests: %{requests: 0}}), do: %{components: [], relationships: [], unknowns: []}

  def part(inputs) do
    settings = Settings.current_values(@settings)
    as_of = DateTime.to_date(inputs.generated_at)
    revision = source_revision()

    facts =
      %{
        source_revision: configured(revision),
        licence: configured(@licence),
        repository: configured(repository())
      }
      |> Map.merge(controls(settings, inputs))
      |> Enum.reject(fn {_key, fact} -> is_nil(fact) end)
      |> Map.new(fn
        {key, fact} when key in [:licence, :repository] -> {key, fact}
        {key, fact} -> {key, Map.put(fact, :evidence, %{ref: nil, as_of: as_of})}
      end)

    totals = inputs.requests

    %{
      components: [
        %{
          kind: :gateway,
          id: @id,
          name: "Ixway",
          version: inputs.version,
          supplier: inputs.organization,
          producer: nil,
          purl: nil,
          basis: :observed,
          confidence: nil,
          facts: facts,
          evidence: %{
            unit: :requests,
            count: totals.requests,
            errors: nil,
            pending: nil,
            sessions: nil,
            first_seen: Map.get(totals, :first_at),
            last_seen: Map.get(totals, :last_at),
            input_tokens: nil,
            output_tokens: nil,
            tokens: nil,
            cost_usd: nil,
            unpriced: nil,
            unpriced_unit: nil
          }
        }
      ],
      relationships:
        for(client <- inputs.clients, do: %{from: client, to: @id, type: :uses}) ++
          for(service <- inputs.services, do: %{from: @id, to: service, type: :dispatches_to}),
      unknowns:
        [
          is_nil(revision) &&
            unknown(
              :source_revision,
              :not_recorded_yet,
              "this node's image does not state the commit it was built from (a custom build " <>
                "or a development checkout)"
            ),
          unknown(
            :software_bom,
            :not_supported,
            "this bill can't tell which image digest is running, so it can't cite that image's " <>
              "software bill of materials; published release images carry their own SBOM attestation"
          ),
          is_nil(inputs.organization) &&
            unknown(
              :supplier,
              :needs_operator_declaration,
              "the organization that operates this installation is not declared"
            )
        ]
        |> Enum.filter(&is_map/1)
    }
  end

  @doc """
  What Ixway itself retains, one entry per storage tier that is on (the
  gateway's `stored_tiers` fact): the ledger's metadata always, stored
  blocks and raw bodies while raw capture is on. Each is `{tier, words}`,
  the words naming its retention.
  """
  @spec storage_tiers(%{optional(atom()) => map()}) :: [{String.t(), String.t()}]
  def storage_tiers(facts) do
    retention = get_in(facts, [:retention, :value]) || %{}
    tiers = get_in(facts, [:stored_tiers, :value]) || []

    for {tier, label, key} <- [
          {"ledger_metadata", "Ledger metadata", "ledger"},
          {"stored_blocks", "Stored blocks", "stored_blocks"},
          {"raw_bodies", "Raw bodies", "raw_bodies"}
        ],
        tier in tiers,
        do: {tier, label <> ", " <> Map.get(retention, key, "retention unknown")}
  end

  ## Controls

  defp controls(settings, inputs) do
    keys = inputs.key_controls
    narrowed? = inputs.narrowed?

    %{
      caller_authentication:
        configured(
          "every request needs an active virtual key, or Ixway's own per-boot internal " <>
            "authentication from this node"
        ),
      credential_passthrough: configured(passthrough(inputs.backends)),
      model_eligibility: configured(eligibility(settings, keys, narrowed?)),
      budgets_and_rate_limits: configured(budgets(keys, narrowed?)),
      privacy_mode: configured(privacy(keys, narrowed?)),
      raw_capture: configured(capture(settings, keys, narrowed?)),
      stored_tiers: configured(stored_tiers(settings)),
      retention: configured(retention(settings)),
      credential_redaction:
        configured(
          "recognised credentials in stored headers and bodies are redacted before anything is " <>
            "hashed or stored, whether or not capture is on"
        ),
      ledger_integrity:
        configured(
          "each ledger row is hash-chained (version #{Chain.current_hash_version()}); the chain " <>
            "is not anchored off-box"
        ),
      export_audit: configured(export_audit(settings)),
      host_withholding:
        configured(
          "exported bills replace loopback and private host names with a placeholder unless " <>
            "the exporter includes them"
        ),
      own_use_of_traffic: configured(own_use(settings)),
      key_controls: key_counts(keys, narrowed?)
    }
  end

  defp key_counts(_keys, true), do: configured(@narrowed)
  defp key_counts(nil, _narrowed), do: nil

  defp key_counts(keys, false),
    do: configured(Map.new(keys, fn {k, v} -> {Atom.to_string(k), v} end))

  defp passthrough(backends) do
    passing =
      for id <- backends,
          %Backend{auth: :client_passthrough} <- [Sources.backend(id)],
          do: id

    case passing do
      [] -> "no backend in this bill forwards the client's own credential"
      ids -> "the client's own credential is forwarded to: " <> Enum.join(Enum.sort(ids), ", ")
    end
  end

  defp eligibility(settings, keys, narrowed?) do
    unknown =
      "a model with no declared quality class under a routing default is " <>
        unknown_model(settings["routing.unknown_model"])

    case per_key(keys, narrowed?) do
      {:counts, k} ->
        "#{of(k.allowed_models, k.keys)} keys sit in a project with an allowed-model list; " <>
          "#{of(k.allowed_intents, k.keys)} keys carry an allowed-intent list; " <> unknown

      {:none, text} ->
        text <> "; " <> unknown
    end
  end

  defp unknown_model("known_only"), do: "refused"
  defp unknown_model(_fail_open), do: "passed through"

  defp budgets(keys, narrowed?) do
    lead =
      "approximate preflight estimates and asynchronous spend counters, not a hard dollar ceiling"

    case per_key(keys, narrowed?) do
      {:counts, k} ->
        "#{lead}: a budget on #{of(k.budget, k.keys)} keys, a requests-per-minute limit on " <>
          "#{of(k.rpm, k.keys)} and a tokens-per-minute limit on #{of(k.tpm, k.keys)}"

      {:none, text} ->
        lead <> "; " <> text
    end
  end

  defp privacy(keys, narrowed?) do
    case per_key(keys, narrowed?) do
      {:counts, k} ->
        "#{of(k.private, k.keys)} keys are private, by their own flag or their project's: " <>
          "no stored bodies and no labels for their traffic"

      {:none, text} ->
        text
    end
  end

  defp capture(settings, keys, narrowed?) do
    case {capture?(settings), per_key(keys, narrowed?)} do
      {true, {:counts, k}} ->
        "on by default; off for #{of(k.capture_off, k.keys)} keys, by their own setting or " <>
          "privacy mode"

      {true, {:none, text}} ->
        "on by default; " <> text

      {false, _keys} ->
        "off for every key"
    end
  end

  defp capture?(settings), do: settings["gateway.raw_capture"] != false

  defp stored_tiers(settings) do
    if capture?(settings),
      do: ["ledger_metadata", "stored_blocks", "raw_bodies"],
      else: ["ledger_metadata"]
  end

  defp retention(settings) do
    %{
      "raw_bodies" => days(settings["retention.raw_capture_days"], "deleted after"),
      "stored_blocks" =>
        days(settings["retention.forget_content_days"], "forgotten after", " unused"),
      "ledger" => days(settings["retention.ledger_days"], "deleted after")
    }
  end

  defp days(days, verb, qualifier \\ "")
  defp days(days, verb, qualifier) when is_integer(days), do: "#{verb} #{days} days#{qualifier}"
  defp days(_none, _verb, _qualifier), do: "kept indefinitely"

  defp export_audit(settings) do
    kept =
      case settings["audit.retention_days"] do
        days when is_integer(days) -> "kept #{days} days"
        _none -> "kept indefinitely"
      end

    "every bill export, and every refusal, is recorded in the security audit, which is " <> kept
  end

  defp own_use(settings) do
    %{
      "labeling" => labeling(settings["extract.backend"]),
      "ask" => ask(settings["ask.enabled"], settings["ask.include_content"]),
      "fingerprint_contribution" => on_off(settings["intel.contribute"]),
      "semantic_cache" => on_off(settings["semantic_cache.enabled"]),
      "shaping" => on_off(settings["shaping.enabled"])
    }
  end

  defp labeling("self"), do: "through this gateway"
  defp labeling(direct) when direct in ["openai", "anthropic"], do: "direct to a provider"
  defp labeling("ladder"), do: "local models, escalating when unsure"
  defp labeling("off"), do: "off"
  defp labeling(_unset), do: "not configured"

  defp ask(true, true), do: "on, may read stored content"
  defp ask(true, _metadata), do: "on, metadata only"
  defp ask(_off, _content), do: "off"

  defp on_off(true), do: "on"
  defp on_off(_off), do: "off"

  defp per_key(_keys, true), do: {:none, @narrowed}
  defp per_key(nil, _narrowed), do: {:none, @no_keys}
  defp per_key(%{keys: 0}, _narrowed), do: {:none, @no_keys}
  defp per_key(keys, _narrowed), do: {:counts, keys}

  defp of(n, total), do: "#{n} of #{total}"

  defp configured(nil), do: nil
  defp configured(value), do: %{value: value, basis: :configured}

  defp unknown(field, reason, detail),
    do: %{subject: @id, field: field, reason: reason, detail: detail}
end
