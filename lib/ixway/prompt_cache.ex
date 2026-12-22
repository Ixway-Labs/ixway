defmodule Ixway.PromptCache do
  @moduledoc """
  Evidence-gated provider prompt-cache discipline.

  This request-path mechanism applies an accepted provider policy: Anthropic
  marker placement, an older-model OpenAI cache key, or explicit write
  placement on eligible newer OpenAI Responses requests. Existing client
  controls are preserved. Cache-aware routing is a separate shadow strategy
  and cannot change dispatch.
  """

  alias Ixway.Operator.Settings
  alias Ixway.PromptCache.{Provider, Quality, Sessions, Splicer, WriteClassifier}

  @doc "A stable cache-routing identity scoped to the virtual key and asserted session."
  @spec session_key(key_id :: String.t(), session_id :: String.t()) :: String.t()
  def session_key(key_id, session_id) when is_binary(key_id) and is_binary(session_id) do
    digest = :crypto.hash(:sha256, [key_id, ?:, session_id]) |> Base.encode16(case: :lower)
    "ixway-" <> digest
  end

  defmodule Result do
    @moduledoc """
    The prompt-cache decision for one request.

    `body` is the exact forwarded candidate after declared raw-byte edits;
    marker counts and removals are persisted separately from shaping.
    """
    @enforce_keys [:arm, :outcome, :body]
    defstruct [
      :arm,
      :outcome,
      :body,
      :reason,
      :classifier_revision,
      markers_before: 0,
      markers_after: 0,
      removed: 0
    ]

    @type t :: %__MODULE__{
            arm: :discipline | :passthrough,
            outcome: atom(),
            body: binary(),
            reason: atom() | nil,
            classifier_revision: String.t() | nil,
            markers_before: non_neg_integer(),
            markers_after: non_neg_integer(),
            removed: non_neg_integer()
          }
  end

  @doc "Applies the selected provider cache policy and returns the wire body with the decision evidence."
  @spec apply(binary(), atom(), atom(), map(), map() | nil, keyword()) :: Result.t()
  def apply(body, kind, dialect, session, policy, opts \\ []) do
    case decision(kind, dialect, session, policy, opts) do
      :passthrough ->
        %Result{arm: :passthrough, outcome: :passthrough, body: body}

      :discipline when dialect == :anthropic ->
        discipline(body)

      :discipline ->
        case Provider.contract(dialect, opts) do
          :openai_explicit -> openai_explicit(body)
          :openai_older_key -> openai_key(body, session, opts)
          _ -> %Result{arm: :discipline, outcome: :ineligible, body: body}
        end
    end
  end

  @doc "Resolves the treatment for this request, preserving the session’s choice where applicable."
  @spec decision(atom(), atom(), map(), map() | nil, keyword()) :: :discipline | :passthrough
  def decision(kind, dialect, session, policy, opts \\ [])

  def decision(:count_tokens, _dialect, _session, _policy, _opts), do: :passthrough

  def decision(_kind, dialect, _session, _policy, _opts)
      when dialect not in [:anthropic, :responses, :openai_chat],
      do: :passthrough

  def decision(_kind, _dialect, %{source: "generated"}, _policy, _opts), do: :passthrough

  def decision(_kind, dialect, %{id: session_id}, policy, opts) do
    contract = Provider.contract(dialect, opts)

    enabled =
      case contract do
        :anthropic_marker ->
          enabled?(:anthropic)

        :openai_older_key ->
          Settings.value!("prompt_cache.openai_key_enabled") and enabled?(dialect)

        :openai_explicit ->
          explicit_enabled?()

        :none ->
          false
      end

    scope = {Keyword.get(opts, :virtual_key_id), dialect, session_id, contract}

    recorded =
      Sessions.resolve(scope, fn ->
        if enabled and not match?(%{cache_discipline: false}, policy),
          do: :discipline,
          else: :passthrough
      end)

    if enabled, do: recorded, else: :passthrough
  end

  def decision(_kind, _dialect, _session, _policy, _opts), do: :passthrough

  @doc "Checks the operator switch and evidence requirement for the selected dialect."
  @spec enabled?(atom()) :: boolean()
  def enabled?(dialect \\ :anthropic) do
    config = Application.get_env(:ixway, __MODULE__, [])

    Settings.value!("prompt_cache.enabled") and
      (Keyword.get(config, :evidence_override, false) or
         Quality.accepted?(evidence_policy(dialect)))
  end

  defp evidence_policy(:anthropic) do
    %{
      "provider" => "anthropic",
      "mode" => Settings.value!("prompt_cache.anthropic_mode"),
      "ttl" => Settings.value!("prompt_cache.anthropic_ttl")
    }
  end

  defp evidence_policy(dialect) when dialect in [:responses, :openai_chat],
    do: %{"provider" => "openai", "mode" => "stable_key_older_models"}

  @doc "Whether the versioned OpenAI explicit-write policy is activated."
  @spec explicit_enabled?() :: boolean()
  def explicit_enabled? do
    config = Application.get_env(:ixway, __MODULE__, [])

    Settings.value!("prompt_cache.enabled") and
      Settings.value!("prompt_cache.openai_explicit_enabled") and
      (Keyword.get(config, :evidence_override, false) or
         Quality.accepted?(%{
           "provider" => "openai",
           "mode" => "explicit_stable_prefix",
           "classifier" => WriteClassifier.revision(),
           "ttl" => "30m"
         }))
  end

  defp discipline(body) do
    case Splicer.scan(body) do
      {:ok, %{markers: [], last_tool: nil} = scan} ->
        if Settings.value!("prompt_cache.anthropic_mode") == "automatic" do
          {position, prefix} = anthropic_placement(nil, scan)
          changed = Splicer.splice(body, [{%{start: position, len: 0}, prefix}])
          %Result{arm: :discipline, outcome: :marked, body: changed, markers_after: 1}
        else
          %Result{arm: :discipline, outcome: :no_tools, body: body}
        end

      {:ok, %{markers: [], last_tool: tool} = scan} ->
        {position, prefix} = anthropic_placement(tool, scan)
        changed = Splicer.splice(body, [{%{start: position, len: 0}, prefix}])

        %Result{
          arm: :discipline,
          outcome: :marked,
          body: changed,
          markers_after: 1
        }

      {:ok, %{markers: markers}} ->
        enforce_limit(body, markers)

      :error ->
        %Result{arm: :discipline, outcome: :scan_error, body: body}
    end
  end

  defp anthropic_placement(tool, scan) do
    marker = ~s("cache_control":{"type":"ephemeral"#{ttl_json()}})

    if Settings.value!("prompt_cache.anthropic_mode") == "automatic" do
      {scan.root_close, [if(scan.root_has_members, do: ?,), marker]}
    else
      {tool.close, [if(tool.members == [], do: [], else: ?,), marker]}
    end
  end

  defp ttl_json do
    if Settings.value!("prompt_cache.anthropic_ttl") == "1h", do: ~s(,"ttl":"1h"), else: ""
  end

  # OpenAI keys are useful for older models' cache routing, but are not
  # necessary for GPT-5.6+. Only a single native OpenAI API candidate is
  # eligible. Never replace a client's key or edit a managed Codex request.
  defp openai_key(body, %{id: session_id}, opts) do
    with true <- Settings.value!("prompt_cache.openai_key_enabled"),
         true <- Keyword.get(opts, :native_openai, false),
         key_id when is_binary(key_id) <- Keyword.get(opts, :virtual_key_id),
         model when is_binary(model) <- Keyword.get(opts, :model),
         :openai_older_key <- Provider.contract(:responses, opts),
         {:ok, scan} <- Splicer.scan(body) do
      insert_or_preserve_key(body, scan, key_id, session_id)
    else
      :error -> %Result{arm: :discipline, outcome: :scan_error, body: body}
      _ -> %Result{arm: :discipline, outcome: :ineligible, body: body}
    end
  end

  # Without a breakpoint, explicit-only mode prevents both reads and writes.
  # This is enabled only for a native Responses target with accepted evidence.
  # Client-supplied controls always win.
  defp openai_explicit(body) do
    case Splicer.scan(body) do
      {:ok, scan} ->
        openai_explicit_scanned(body, scan)

      :error ->
        %Result{arm: :discipline, outcome: :scan_error, body: body}
    end
  end

  defp openai_explicit_scanned(body, scan) do
    if "prompt_cache_options" in scan.top_level_keys or scan.openai_breakpoints > 0 do
      %Result{arm: :discipline, outcome: :preserved, reason: :client_control, body: body}
    else
      case WriteClassifier.classify(scan) do
        {:write, reason} -> explicit_write(body, scan, reason)
        {:skip, reason} -> explicit_skip(body, scan, reason)
      end
    end
  end

  defp explicit_write(body, scan, reason) do
    prefix = scan.openai_prefix
    marker = ~s("prompt_cache_breakpoint":{"mode":"explicit"})
    inserted = if prefix.members == [], do: marker, else: [?,, marker]

    changed =
      Splicer.splice(body, [
        {%{start: prefix.close, len: 0}, inserted},
        explicit_options_edit(scan)
      ])

    %Result{
      arm: :discipline,
      outcome: :explicit_marked,
      body: changed,
      reason: reason,
      classifier_revision: WriteClassifier.revision(),
      markers_after: 1
    }
  end

  defp explicit_skip(body, scan, reason) do
    changed = Splicer.splice(body, [explicit_options_edit(scan)])

    %Result{
      arm: :discipline,
      outcome: :explicit_skipped,
      body: changed,
      reason: reason,
      classifier_revision: WriteClassifier.revision()
    }
  end

  defp explicit_options_edit(scan) do
    options = ~s("prompt_cache_options":{"mode":"explicit"})
    top = if scan.root_has_members, do: [?,, options], else: options
    {%{start: scan.root_close, len: 0}, top}
  end

  defp insert_or_preserve_key(body, scan, key_id, session_id) do
    if "prompt_cache_key" in scan.top_level_keys do
      %Result{arm: :discipline, outcome: :preserved, body: body}
    else
      value = ~s("prompt_cache_key":"#{session_key(key_id, session_id)}")
      prefix = if scan.root_has_members, do: [?,, value], else: value
      changed = Splicer.splice(body, [{%{start: scan.root_close, len: 0}, prefix}])
      %Result{arm: :discipline, outcome: :keyed, body: changed}
    end
  end

  defp enforce_limit(body, markers) do
    limit = Settings.value!("prompt_cache.provider_limit")
    excess = max(length(markers) - limit, 0)
    turns = Enum.filter(markers, &(&1.kind == :turn))

    cond do
      excess == 0 ->
        result(:preserved, body, markers, 0)

      length(turns) < excess ->
        result(:limit_unresolved, body, markers, 0)

      true ->
        removed = Enum.take(turns, excess)
        changed = Splicer.splice(body, Enum.map(removed, &{&1, ""}))
        result(:trimmed, changed, markers, excess)
    end
  end

  defp result(outcome, body, markers, removed) do
    %Result{
      arm: :discipline,
      outcome: outcome,
      body: body,
      markers_before: length(markers),
      markers_after: length(markers) - removed,
      removed: removed
    }
  end

  @doc false
  @spec to_envelope(Result.t(), :passthrough | :req_llm) :: map()
  def to_envelope(%Result{} = result, egress_path) do
    outcome =
      if egress_path == :req_llm and result.body != nil and
           result.outcome in [:marked, :trimmed, :keyed, :explicit_marked, :explicit_skipped],
         do: :translation_unapplied,
         else: result.outcome

    %{
      arm: result.arm,
      outcome: outcome,
      markers_before: result.markers_before,
      markers_after: result.markers_after,
      removed: result.removed,
      reason: result.reason,
      classifier_revision: result.classifier_revision
    }
  end
end
