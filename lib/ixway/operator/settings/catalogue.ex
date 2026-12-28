defmodule Ixway.Operator.Settings.Catalogue do
  @moduledoc "Declared settings, their environment bindings, defaults, and display groups."

  alias Ixway.Operator.Settings.SecurityKeys

  @definitions %{
    "analytics.maintainer_bearer_secret" => %{
      env: "IXWAY_ANALYTICS_MAINTAINER_BEARER_SECRET",
      default: nil,
      type: :nullable_string
    },
    "analytics.local_enabled" => %{
      env: "IXWAY_ANALYTICS_LOCAL_ENABLED",
      default: true,
      type: :boolean
    },
    "analytics.maintainer_enabled" => %{
      env: "IXWAY_ANALYTICS_MAINTAINER_ENABLED",
      default: true,
      type: :boolean
    },
    "analytics.plausible_endpoint" => %{
      env: "IXWAY_ANALYTICS_PLAUSIBLE_ENDPOINT",
      default: nil,
      type: :analytics_endpoint
    },
    "analytics.plausible_domain" => %{
      env: "IXWAY_ANALYTICS_PLAUSIBLE_DOMAIN",
      default: "ixway-ui",
      type: :analytics_domain
    },
    "analytics.maintainer_endpoint" => %{
      env: "IXWAY_ANALYTICS_MAINTAINER_ENDPOINT",
      default: nil,
      type: :analytics_endpoint
    },
    "analytics.minimum_export_events" => %{
      env: "IXWAY_ANALYTICS_MINIMUM_EXPORT_EVENTS",
      default: 20,
      type: :analytics_minimum_events
    },
    "analytics.retention_days" => %{
      env: "IXWAY_ANALYTICS_RETENTION_DAYS",
      default: 90,
      type: :analytics_retention_days
    },
    "audit.retention_days" => %{
      env: "IXWAY_AUDIT_RETENTION_DAYS",
      default: nil,
      type: :audit_retention_days
    },
    SecurityKeys.browser_session_idle_key() => %{
      env: nil,
      default: 60,
      type: :browser_session_idle_minutes
    },
    SecurityKeys.control_mcp_oauth_key() => %{
      env: "IXWAY_CONTROL_MCP_OAUTH_ENABLED",
      default: false,
      type: :boolean
    },
    # Self-hosted operators can require authenticators for selected roles.
    "security.require_mfa_for_all_roles" => %{env: nil, default: false, type: :boolean},
    "security.require_mfa_for_authority_roles" => %{env: nil, default: false, type: :boolean},
    "pricing.tariffs" => %{env: nil, default: %{}, type: :route_tariffs},
    # What a request with no declared price costs (ADR-0300,
    # `Ixway.Pricing.UndeclaredPrice`). Read at settlement, never on the
    # request path. The defaults keep the behaviour
    # from before these settings, local tokens at $0.00 and subscription
    # requests unpriced.
    "pricing.local_tokens" => %{
      env: nil,
      default: "zero",
      type: {:enum, ~w(unpriced zero api_equivalent)}
    },
    "pricing.subscription_requests" => %{
      env: nil,
      default: "unpriced",
      type: {:enum, ~w(unpriced zero api_equivalent)}
    },
    # The AI bill of materials' declarations (ADR-0297): the organization
    # and subject it answers for, and what the operator states about each
    # backend's supplier. Read when a bill is assembled, never on the
    # request path, and applied by nothing else.
    "aibom.document" => %{env: nil, default: %{}, type: :aibom_document},
    "aibom.suppliers" => %{env: nil, default: %{}, type: :aibom_suppliers},
    "routing.profiles" => %{env: nil, default: %{}, type: :routing_profiles},
    "intelligence.connections" => %{env: nil, default: %{}, type: :intelligence_connections},
    "routing.system_one.profiles" => %{env: nil, default: %{}, type: :system_one_profiles},
    "routing.dispatch" => %{env: nil, default: %{}, type: :routing_dispatch},
    "routing.batches_enabled" => %{env: nil, default: :batch_provider_available, type: :boolean},
    "routing.batch_scheduling" => %{env: nil, default: true, type: :boolean},
    "routing.native_batches" => %{env: nil, default: %{}, type: :routing_native_batches},
    "routing.tariff_sources" => %{env: nil, default: %{}, type: :routing_tariffs},
    "extract.decisions" => %{
      env: nil,
      default: %{
        "enabled" => false,
        "scope" => "all",
        "profile" => nil,
        "key_ids" => [],
        "epoch" => "1"
      },
      type: :extraction_decisions
    },
    "extract.backend" => %{
      env: "IXWAY_EXTRACT_BACKEND",
      default: {:config, Ixway.Observe.Extract, :backend, nil},
      type: {:enum, ~w(off openai anthropic self ladder)}
    },
    "extract.escalation" => %{
      env: "IXWAY_EXTRACT_ESCALATION",
      default: {:config, Ixway.Observe.Extract, :escalation, nil},
      type: {:enum, ~w(off openai anthropic self)}
    },
    "extract.model" => %{
      env: "IXWAY_EXTRACT_MODEL",
      default: {:config, Ixway.Observe.Extract, :model, nil},
      type: :nullable_string
    },
    "extract.base_url" => %{
      env: "IXWAY_EXTRACT_BASE_URL",
      default: {:config, Ixway.Observe.Extract, :base_url, nil},
      type: :nullable_url
    },
    "extract.include_utility" => %{
      env: "IXWAY_EXTRACT_INCLUDE_UTILITY",
      default: {:config, Ixway.Observe.Extract, :include_utility, false},
      type: :boolean
    },
    "extract.include_compaction" => %{
      env: "IXWAY_EXTRACT_INCLUDE_COMPACTION",
      default: {:config, Ixway.Observe.Extract, :include_compaction, false},
      type: :boolean
    },
    "extract.call_policy" => %{
      env: "IXWAY_EXTRACT_CALL_POLICY",
      default: {:config, Ixway.Observe.Extract, :call_policy, "all"},
      type: {:enum, ~w(all sampled)}
    },
    "extract.call_top_n" => %{
      env: "IXWAY_EXTRACT_CALL_TOP_N",
      default: {:config, Ixway.Observe.Extract, :call_top_n, 3},
      type: :positive_integer
    },
    "extract.call_tools" => %{
      env: "IXWAY_EXTRACT_CALL_TOOLS",
      default: {:config, Ixway.Observe.Extract, :call_tools, []},
      type: :string_list
    },
    "extract.call_exclude_tools" => %{
      env: "IXWAY_EXTRACT_CALL_EXCLUDE_TOOLS",
      default: {:config, Ixway.Observe.Extract, :call_exclude_tools, []},
      type: :string_list
    },
    "extract.call_min_bytes" => %{
      env: "IXWAY_EXTRACT_CALL_MIN_BYTES",
      default: {:config, Ixway.Observe.Extract, :call_min_bytes, 0},
      type: :non_negative_integer
    },
    "extract.thinking" => %{
      env: "IXWAY_EXTRACT_THINKING",
      default: {:config, Ixway.Observe.Extract, :thinking, nil},
      type: :nullable_boolean
    },
    "extract.session_tier" => %{
      env: "IXWAY_EXTRACT_SESSIONS",
      default: {:config, Ixway.Observe.Extract, :session_tier, true},
      type: :boolean
    },
    "extract.ephemeral" => %{
      env: "IXWAY_EXTRACT_EPHEMERAL",
      default: {:config, Ixway.Observe.Extract, :ephemeral, true},
      type: :boolean
    },
    "extract.turn_idle_ms" => %{
      env: "IXWAY_EXTRACT_TURN_IDLE_MS",
      default: {:config, Ixway.Observe.Extract, :turn_idle_ms, 120_000},
      type: :positive_integer
    },
    "extract.api_key_secret" => %{
      env: nil,
      default: nil,
      type: :nullable_string
    },
    "extract.gateway_key_secret" => %{
      env: nil,
      default: nil,
      type: :nullable_string
    },
    "extract.gateway_url" => %{
      env: "IXWAY_EXTRACT_GATEWAY_URL",
      default: {:config, Ixway.Observe.Extract, :remote_gateway_url, nil},
      type: :nullable_url
    },
    "extract.classification_key_secret" => %{
      env: nil,
      default: nil,
      type: :nullable_string
    },
    "intel.embedder" => %{
      env: "IXWAY_INTEL_EMBEDDER",
      default: {:config, Ixway.Intel, :embedder, nil},
      type: {:enum, ~w(off serving)},
      apply: :restart
    },
    "intel.model_repo" => %{
      env: "IXWAY_INTEL_MODEL_REPO",
      default: {:config, Ixway.Intel, :model_repo, "sentence-transformers/all-MiniLM-L6-v2"},
      type: :nullable_string,
      apply: :restart
    },
    "intel.model_revision" => %{
      env: "IXWAY_INTEL_MODEL_REVISION",
      default: {:config, Ixway.Intel, :model_revision, nil},
      type: :nullable_pinned_revision,
      apply: :restart
    },
    "intel.cache_dir" => %{
      env: "IXWAY_INTEL_CACHE_DIR",
      default: {:config, Ixway.Intel, :cache_dir, nil},
      type: :nullable_string,
      apply: :restart
    },
    "intel.offline" => %{
      env: "IXWAY_INTEL_OFFLINE",
      default: {:config, Ixway.Intel, :offline, false},
      type: :boolean,
      apply: :restart
    },
    "intel.serve" => %{
      env: "IXWAY_INTEL_SERVE",
      default: {:config, Ixway.Intel, :serve, true},
      type: :boolean,
      apply: :restart
    },
    "intel.bits" => %{
      env: "IXWAY_INTEL_BITS",
      default: {:config, Ixway.Intel, :bits, 256},
      type: :fingerprint_bits,
      apply: :restart
    },
    "intel.epsilon" => %{
      env: "IXWAY_INTEL_EPSILON",
      default: {:config, Ixway.Intel, :epsilon, 2.0},
      type: :positive_float,
      apply: :restart
    },
    "intel.projection_seed" => %{
      env: "IXWAY_INTEL_PROJECTION_SEED",
      default: {:config, Ixway.Intel, :projection_seed, 84_202_608},
      type: :positive_integer,
      apply: :restart
    },
    "intel.sequence_length" => %{
      env: "IXWAY_INTEL_SEQUENCE_LENGTH",
      default: {:config, Ixway.Intel, :sequence_length, 512},
      type: :positive_integer,
      apply: :restart
    },
    "intel.batch_size" => %{
      env: "IXWAY_INTEL_BATCH_SIZE",
      default: {:config, Ixway.Intel, :batch_size, 8},
      type: :positive_integer,
      apply: :restart
    },
    "intel.batch_timeout_ms" => %{
      env: "IXWAY_INTEL_BATCH_TIMEOUT_MS",
      default: {:config, Ixway.Intel, :batch_timeout, 100},
      type: :positive_integer,
      apply: :restart
    },
    "intel.params_filename" => %{
      env: "IXWAY_INTEL_PARAMS_FILENAME",
      default: {:config, Ixway.Intel, :params_filename, "model.safetensors"},
      type: :nullable_string,
      apply: :restart
    },
    "intel.contribute" => %{env: "IXWAY_INTEL_CONTRIBUTE", default: false, type: :boolean},
    "intel.ladder_threshold" => %{
      env: "IXWAY_INTEL_LADDER_THRESHOLD",
      default: 0.85,
      type: :float
    },
    "intel.turn_idle_ms" => %{
      env: "IXWAY_INTEL_TURN_IDLE_MS",
      default: 120_000,
      type: :positive_integer
    },
    "sessions.settle_after_seconds" => %{
      env: "IXWAY_SESSION_SETTLE_SECONDS",
      default: 1800,
      type: :positive_integer
    },
    "sessions.identity_idle_boundary_seconds" => %{
      env: "IXWAY_SESSION_IDLE_BOUNDARY_SECONDS",
      default: {:config, Ixway.Observe.Identity, :idle_boundary_seconds, 24 * 60 * 60},
      type: :positive_integer
    },
    "sessions.min_bridge_chars" => %{
      env: "IXWAY_SESSION_MIN_BRIDGE_CHARS",
      default: {:config, Ixway.Observe.ContentBridge, :min_bridge_chars, 200},
      type: :positive_integer
    },
    "classify.phrases" => %{
      env: nil,
      default: {:config_json, Ixway.Observe.Classify, :phrases, %{}},
      type: :json_object
    },
    # The harness's own name for spawning a subagent, and where in that call's
    # input the child's brief sits (ADR-0113). Configuration for the same
    # reason `classify.phrases` is: these name another vendor's product
    # surface. Both harnesses this project knows ship in the defaults —
    # `Agent`/`Task` with `prompt` for Claude Code, `delegate` with
    # `tasks[].objective` for Lemieux — so only a third harness needs an
    # override, and an override *replaces* the shipped list. An empty list
    # means "the shipped default", never "no spawn tools": `Config`
    # deep-merges keyword lists, so an empty override could not be told from
    # an absent one.
    "classify.spawn_tools" => %{
      env: "IXWAY_SPAWN_TOOLS",
      default: {:config, Ixway.Observe.ToolCalls, :spawn_tools, []},
      type: :string_list
    },
    "classify.spawn_prompt_paths" => %{
      env: "IXWAY_SPAWN_PROMPT_PATHS",
      default: {:config, Ixway.Observe.ToolCalls, :spawn_prompt_paths, []},
      type: :string_list
    },
    # The tools a harness calls to load a skill, each with where the skill's
    # name sits in that call's input (ADR-0289). Configuration for the same
    # reason as the spawn tools: it names another vendor's product surface.
    # Claude Code's `Skill:skill` ships; an override replaces it, and an empty
    # list means the shipped default.
    "classify.skill_tools" => %{
      env: "IXWAY_SKILL_TOOLS",
      default: {:config, Ixway.Observe.Invocations, :skill_tools, []},
      type: :string_list
    },
    # The per-person privacy gate. Registered here so every surface that can
    # return per-principal rows — `/workforce`, the query planner, Ask —
    # consults one set of keys; applying the gate is those surfaces' job. OSS
    # defaults are permissive (a platform engineer looking at their own team);
    # `Ixway.Org.enterprise_posture_checked/2` is the one action that flips to
    # the documented enterprise preset (floor 10, no narratives).
    "efficiency.detection" => %{
      env: "IXWAY_EFFICIENCY_DETECTION",
      default: "all",
      type: {:enum, ~w(all selected off)}
    },
    "insights.individual_level" => %{
      env: "IXWAY_INSIGHTS_INDIVIDUAL_LEVEL",
      default: true,
      type: :boolean
    },
    "insights.min_group_size" => %{
      env: "IXWAY_INSIGHTS_MIN_GROUP_SIZE",
      default: 1,
      type: :positive_integer
    },
    "insights.individual_narratives" => %{
      env: "IXWAY_INSIGHTS_INDIVIDUAL_NARRATIVES",
      default: false,
      type: :boolean
    },
    # The query surface (ADR-0068): `/explore`, `POST /api/admin/query` and,
    # later, Ask. The timeout is a connection parameter of `Ixway.QueryRepo`'s
    # pool, so it applies at the next boot; the rest resolve per run.
    # `prose_visible` is the content-policy knob: off drops summaries,
    # purposes and narratives from the model without touching the AST.
    "query.enabled" => %{env: "IXWAY_QUERY", default: true, type: :boolean},
    "query.max_window_days" => %{
      env: "IXWAY_QUERY_MAX_WINDOW_DAYS",
      default: 90,
      type: :positive_integer
    },
    "query.statement_timeout_ms" => %{
      env: "IXWAY_QUERY_STATEMENT_TIMEOUT_MS",
      default: 10_000,
      type: :positive_integer,
      apply: :restart
    },
    "query.row_cap" => %{env: "IXWAY_QUERY_ROW_CAP", default: 10_000, type: :positive_integer},
    "query.prose_visible" => %{env: "IXWAY_QUERY_PROSE_VISIBLE", default: true, type: :boolean},
    # Ask (ADR-0069): a tool-using loop over the query surface that calls
    # its own gateway on a `role: ask` key. Off until the operator names a
    # model the gateway routes; `ask.model` has no default on purpose, so
    # half a configuration resolves off like the extract backend's. The
    # per-question ceiling is enforced from settled usage before the next
    # turn; the role key's budget is the outer bound.
    "ask.enabled" => %{env: "IXWAY_ASK", default: false, type: :boolean},
    # The stored value is a plain model id string — the type stays
    # `:nullable_string` so a value the catalogue no longer serves is still
    # a valid setting — but `IxwayWeb.Configure.SettingRow` renders it as a select
    # populated from `Ixway.Operator.AskModelOptions`, which reads the
    # gateway's model catalogue at render time.
    "ask.model" => %{env: "IXWAY_ASK_MODEL", default: nil, type: :nullable_string},
    # The degradation ladder's rung (ADR-0069). `tools` is
    # the loop and nothing else; `single_query` is rung 3 alone — one
    # validated spec, run and rendered by ixway; `auto` runs the loop and
    # falls through to rung 3 for the same question when the loop would
    # settle ungrounded.
    "ask.mode" => %{
      env: "IXWAY_ASK_MODE",
      default: "auto",
      type: {:enum, ~w(auto tools single_query)}
    },
    "ask.max_cost_usd_per_question" => %{
      env: "IXWAY_ASK_MAX_USD",
      default: 0.25,
      type: :positive_float
    },
    "ask.max_tool_calls" => %{
      env: "IXWAY_ASK_MAX_TOOL_CALLS",
      default: 8,
      type: :positive_integer
    },
    "ask.max_iterations" => %{
      env: "IXWAY_ASK_MAX_ITERATIONS",
      default: 12,
      type: :positive_integer
    },
    "ask.result_row_cap" => %{
      env: "IXWAY_ASK_RESULT_ROW_CAP",
      default: 200,
      type: :positive_integer
    },
    # ADR-0138: its own consent, one tier up from `ask.enabled` — a model
    # reading stored prompts and tool output to answer a question is a
    # data-egress decision the operator states, as extraction's are
    # (ADR-0031). Read when a question starts, to offer `get_content`, and
    # again on every call, so turning it off stops the next read.
    "ask.include_content" => %{
      env: "IXWAY_ASK_INCLUDE_CONTENT",
      default: false,
      type: :boolean
    },
    # Request shaping (`Ixway.Shape`). The switch is the kill switch
    # — off applies to live sessions at once; on reaches sessions that start
    # afterwards. The allowlist names families by `family/0`, validated
    # against what this build ships, and is read at a session's first
    # request and kept for its life (`Ixway.Shape.Sessions`).
    # ADR-0081: a strategy's tunables are settings, not a rebuild. Both keys
    # override what the intent declared, and only when an operator has
    # actually set one — `Ixway.Gateway.Routing.Stage` keys on `source`, so
    # the defaults here are documentation rather than a silent override of an
    # intent's own opts.
    "routing.stage.confidence_threshold" => %{
      env: "IXWAY_ROUTING_STAGE_THRESHOLD",
      default: 0.5,
      type: :float
    },
    "routing.stage.picker" => %{
      env: "IXWAY_ROUTING_STAGE_PICKER",
      default: "efficient_first",
      type: {:enum, ~w(efficient_first capable_first)}
    },
    # ADR-0083: what a key default does with a model no backend declares a
    # capability class for. `fail_open` passes the client's own name through
    # to whichever backend's pattern serves it — ixway does not substitute a
    # model it cannot reason about for one it can — and `known_only` refuses
    # it. Only the key-default path reads this; a request with no key default
    # already passes through by pattern and is untouched.
    "routing.unknown_model" => %{
      env: "IXWAY_ROUTING_UNKNOWN_MODEL",
      default: "fail_open",
      type: {:enum, ~w(fail_open known_only)}
    },
    # ADR-0082: the External strategy's client, keyed by call mode — inline
    # is a synchronous hop inside `rank/3` and stays short; advisory runs off
    # an Oban worker with no request waiting on it, so it can afford to be
    # patient with a slow router. `Client.HTTP` only reads these when an
    # operator actually set one; its own compiled defaults are unaffected.
    "routing.external.timeout_inline_ms" => %{
      env: "IXWAY_ROUTING_EXTERNAL_TIMEOUT_INLINE_MS",
      default: 2_000,
      type: :positive_integer
    },
    "routing.external.timeout_advisory_ms" => %{
      env: "IXWAY_ROUTING_EXTERNAL_TIMEOUT_ADVISORY_MS",
      default: 10_000,
      type: :positive_integer
    },
    # ADR-0082: the External strategy's own rate limit, read by
    # `Ixway.Observe.Routing.External.Advisory.perform/1` rather than the
    # request path — an advisory refresh no-ops when the cache already holds
    # a verdict written within this many milliseconds, so this is what tunes
    # "don't hammer Switchyard every turn" without a redeploy.
    "routing.external.advisory_min_interval_ms" => %{
      env: "IXWAY_ROUTING_EXTERNAL_ADVISORY_MIN_INTERVAL_MS",
      default: 5_000,
      type: :positive_integer
    },
    # ADR-0089: the classifier strategy. `on_path` is the operator consent a
    # judge call inside `rank/3` needs — `call: :blocking` refuses at intent
    # load while it is false, and `Ixway.Gateway.Routing.Classifier.rank/3`
    # re-reads it per request and stands aside if it has since been turned
    # off, because a setting is live and an intent load is not. The threshold
    # overrides what an intent declared, and only when an operator actually
    # set one. The two timeouts are keyed by call mode for the reason the
    # External pair beside them are: blocking is a request the client is
    # waiting on, deferred runs on an Oban worker with nothing waiting on it.
    "routing.classifier.on_path" => %{
      env: "IXWAY_ROUTING_CLASSIFIER_ON_PATH",
      default: true,
      type: :boolean
    },
    "routing.classifier.threshold" => %{
      env: "IXWAY_ROUTING_CLASSIFIER_THRESHOLD",
      default: 0.5,
      type: :float
    },
    "routing.classifier.timeout_blocking_ms" => %{
      env: "IXWAY_ROUTING_CLASSIFIER_TIMEOUT_BLOCKING_MS",
      default: 2_000,
      type: :positive_integer
    },
    "routing.classifier.timeout_deferred_ms" => %{
      env: "IXWAY_ROUTING_CLASSIFIER_TIMEOUT_DEFERRED_MS",
      default: 10_000,
      type: :positive_integer
    },
    # ADR-0287: Task intent's blocking first-request judge. `on_path` is the
    # install-wide consent a `discovery: "blocking"` profile additionally
    # needs, re-read per request so withdrawing it stops new calls at once;
    # an intent load never refuses for it. The timeout caps how long one
    # waiting request can be held: one bounded Choice question, kept short
    # because the client's first token waits on it. Its ceiling, 5 s, is the
    # judge profile's own default timeout: a step allowed longer would hold
    # every request sharing its single flight past what any judge is
    # configured to wait by default, for a label that only reorders.
    "routing.task_intent.on_path" => %{
      env: "IXWAY_ROUTING_TASK_INTENT_ON_PATH",
      default: true,
      type: :boolean
    },
    "routing.task_intent.timeout_blocking_ms" => %{
      env: "IXWAY_ROUTING_TASK_INTENT_TIMEOUT_BLOCKING_MS",
      default: 1_000,
      type: :task_intent_blocking_ms
    },
    "shaping.enabled" => %{env: "IXWAY_SHAPING", default: false, type: :boolean},
    "shaping.families" => %{env: "IXWAY_SHAPING_FAMILIES", default: [], type: :family_list},
    # The retrieval channel (`POST /mcp`, `Ixway.Shape.Retrieval`).
    # A lossy family cannot be enabled while this is off — `validate/2`
    # refuses the allowlist on both layers — and turning it off does not
    # stop a live lossy session, which keeps its frozen family list; the
    # kill switch for that is `shaping.enabled`.
    "shaping.retrieval" => %{env: "IXWAY_SHAPING_RETRIEVAL", default: false, type: :boolean},
    "shaping.measure_savings" => %{
      env: "IXWAY_SHAPING_MEASURE_SAVINGS",
      default: {:config, Ixway.Shape, :measure_savings, false},
      type: :boolean
    },
    "shaping.deadline_ms" => %{
      env: "IXWAY_SHAPING_DEADLINE_MS",
      default: {:config, Ixway.Shape, :deadline_ms, 20},
      type: :positive_integer
    },
    "shaping.max_block_bytes" => %{
      env: "IXWAY_SHAPING_MAX_BLOCK_BYTES",
      default: {:config, Ixway.Shape, :max_block_bytes, 128 * 1_024},
      type: :positive_integer
    },
    "shaping.breaker_threshold" => %{
      env: "IXWAY_SHAPING_BREAKER_THRESHOLD",
      default: {:config, Ixway.Shape, :breaker_threshold, 5},
      type: :positive_integer
    },
    "shaping.breaker_cooldown_ms" => %{
      env: "IXWAY_SHAPING_BREAKER_COOLDOWN_MS",
      default: {:config, Ixway.Shape, :breaker_cooldown_ms, 30_000},
      type: :positive_integer
    },
    "gateway.raw_capture" => %{
      env: "IXWAY_RAW_CAPTURE",
      default: {:config, Ixway.Gateway, :raw_capture, true},
      type: :boolean
    },
    # Whether a new client key captures (`Ixway.Gateway.NewKeyCapture`).
    # Applies at creation only; existing keys keep their stored flag.
    "gateway.new_key_capture" => %{
      env: "IXWAY_NEW_KEY_CAPTURE",
      default: {:config, Ixway.Gateway, :new_key_capture, "creator_choice"},
      type: {:enum, ~w(on off creator_choice)}
    },
    "gateway.max_capture_bytes" => %{
      env: "IXWAY_MAX_CAPTURE_BYTES",
      default: {:config, Ixway.Gateway, :max_capture_bytes, 4 * 1_024 * 1_024},
      type: :positive_integer
    },
    "gateway.max_body_bytes" => %{
      env: "IXWAY_MAX_BODY_BYTES",
      default: {:config, Ixway.Gateway, :max_body_bytes, 32 * 1_024 * 1_024},
      type: :positive_integer
    },
    # ADR-0175. A streamed response with nothing to send yet — a model
    # reasoning, an upstream queueing the request — sends no byte at all,
    # and an edge in front of ixway closes it: Cloudflare at ~100-125 s,
    # nginx and most load balancers at 60 s. Every this-many ms of silence
    # ixway writes an SSE comment instead; the first one commits the 200.
    # 0 turns it off.
    "gateway.stream_keepalive_ms" => %{
      env: "IXWAY_STREAM_KEEPALIVE_MS",
      default: {:config, Ixway.Gateway, :stream_keepalive_ms, 20_000},
      type: :non_negative_integer
    },
    "gateway.max_settlement_copy_bytes" => %{
      env: "IXWAY_MAX_SETTLEMENT_COPY_BYTES",
      default: {:config, Ixway.Gateway, :max_settlement_copy_bytes, 32 * 1_024 * 1_024},
      type: :positive_integer
    },
    "gateway.admission.max_in_flight" => %{
      env: "IXWAY_MAX_IN_FLIGHT",
      default: {:config, Ixway.Gateway.Admission, :max_in_flight, 10_000},
      type: :positive_integer_or_infinity
    },
    "gateway.admission.max_observe_pending" => %{
      env: "IXWAY_MAX_OBSERVE_PENDING",
      default: {:config, Ixway.Gateway.Admission, :max_observe_pending, 20_000},
      type: :positive_integer_or_infinity
    },
    "observe.degrade_queue_envelopes" => %{
      env: "IXWAY_OBSERVE_DEGRADE_ENVELOPES",
      default: {:config, Ixway.Observe.Pipeline, :degrade_queue_envelopes, 10_000},
      type: :positive_integer
    },
    "observe.degrade_queue_bytes" => %{
      env: "IXWAY_OBSERVE_DEGRADE_BYTES",
      default: {:config, Ixway.Observe.Pipeline, :degrade_queue_bytes, 256 * 1_024 * 1_024},
      type: :positive_integer
    },
    "observe.max_queue_envelopes" => %{
      env: "IXWAY_OBSERVE_MAX_ENVELOPES",
      default: {:config, Ixway.Observe.Pipeline, :max_queue_envelopes, 50_000},
      type: :positive_integer
    },
    "observe.max_queue_bytes" => %{
      env: "IXWAY_OBSERVE_MAX_BYTES",
      default: {:config, Ixway.Observe.Pipeline, :max_queue_bytes, 1_024 * 1_024 * 1_024},
      type: :positive_integer
    },
    "observe.processor_concurrency" => %{
      env: "IXWAY_OBSERVE_PROCESSOR_CONCURRENCY",
      default:
        {:config, Ixway.Observe.Pipeline, :processor_concurrency, {:schedulers_fraction, 2}},
      type: :positive_integer,
      apply: :restart
    },
    "observe.batch_size" => %{
      env: "IXWAY_OBSERVE_BATCH_SIZE",
      default: {:config, Ixway.Observe.Pipeline, :batch_size, 20},
      type: :positive_integer,
      apply: :restart
    },
    "observe.batch_timeout_ms" => %{
      env: "IXWAY_OBSERVE_BATCH_TIMEOUT_MS",
      default: {:config, Ixway.Observe.Pipeline, :batch_timeout, 200},
      type: :positive_integer,
      apply: :restart
    },
    # Read per batch. Each one is a database connection while a batch
    # stores, so `config/runtime.exs` sizes the pool from the same variable.
    "observe.write_concurrency" => %{
      env: "IXWAY_OBSERVE_WRITE_CONCURRENCY",
      default: {:config, Ixway.Observe.Writer, :write_concurrency, 4},
      type: :positive_integer
    },
    "observe.capture_compression" => %{
      env: "IXWAY_CAPTURE_COMPRESSION",
      default: {:config, Ixway.Observe.Writer, :capture_compression, true},
      type: :boolean
    },
    "outputs.free_text" => %{
      env: "IXWAY_OUTPUTS_FREE_TEXT",
      default: true,
      type: :boolean
    },
    "outputs.external_links" => %{
      env: "IXWAY_OUTPUTS_EXTERNAL_LINKS",
      default: false,
      type: :boolean
    },
    "retention.raw_capture_days" => %{
      env: "IXWAY_RAW_CAPTURE_DAYS",
      default: {:config, Ixway.Observe.Retention, :raw_capture_days, 30},
      type: :nullable_positive_integer
    },
    "retention.forget_content_days" => %{
      env: "IXWAY_FORGET_CONTENT_DAYS",
      default: {:config, Ixway.Observe.Retention, :forget_content_days, nil},
      type: :nullable_positive_integer
    },
    "retention.ledger_days" => %{
      env: "IXWAY_LEDGER_DAYS",
      default: {:config, Ixway.Observe.Retention, :ledger_days, nil},
      type: :nullable_positive_integer
    },
    "retention.sweep_batch_size" => %{
      env: "IXWAY_RETENTION_BATCH_SIZE",
      default: {:config, Ixway.Observe.Retention, :sweep_batch_size, 1_000},
      type: :positive_integer
    },
    "retention.sweep_time_budget_ms" => %{
      env: "IXWAY_RETENTION_TIME_BUDGET_MS",
      default: {:config, Ixway.Observe.Retention, :sweep_time_budget_ms, 600_000},
      type: :positive_integer
    },
    "prompt_cache.enabled" => %{
      env: "IXWAY_PROMPT_CACHE_ENABLED",
      default: {:config, Ixway.PromptCache, :enabled, false},
      type: :boolean
    },
    "prompt_cache.provider_limit" => %{
      env: "IXWAY_PROMPT_CACHE_PROVIDER_LIMIT",
      default: {:config, Ixway.PromptCache, :provider_limit, 4},
      type: :positive_integer
    },
    "prompt_cache.anthropic_mode" => %{
      env: "IXWAY_PROMPT_CACHE_ANTHROPIC_MODE",
      default: "last_tool",
      type: {:enum, ~w(last_tool automatic)}
    },
    "prompt_cache.anthropic_ttl" => %{
      env: "IXWAY_PROMPT_CACHE_ANTHROPIC_TTL",
      default: "5m",
      type: {:enum, ~w(5m 1h)}
    },
    "prompt_cache.openai_key_enabled" => %{
      env: "IXWAY_PROMPT_CACHE_OPENAI_KEY_ENABLED",
      default: false,
      type: :boolean
    },
    "prompt_cache.openai_explicit_enabled" => %{
      env: "IXWAY_PROMPT_CACHE_OPENAI_EXPLICIT_ENABLED",
      default: false,
      type: :boolean
    },
    "semantic_cache.enabled" => %{
      env: "IXWAY_SEMANTIC_CACHE_ENABLED",
      default: {:config, Ixway.SemanticCache, :enabled, false},
      type: :boolean
    },
    "semantic_cache.threshold" => %{
      env: "IXWAY_SEMANTIC_CACHE_THRESHOLD",
      default: {:config, Ixway.SemanticCache, :threshold, 0.95},
      type: :float
    },
    "semantic_cache.lookup_timeout_ms" => %{
      env: "IXWAY_SEMANTIC_CACHE_LOOKUP_TIMEOUT_MS",
      default: {:config, Ixway.SemanticCache, :lookup_timeout_ms, 10},
      type: :positive_integer
    },
    "semantic_cache.max_candidates" => %{
      env: "IXWAY_SEMANTIC_CACHE_MAX_CANDIDATES",
      default: {:config, Ixway.SemanticCache, :max_candidates, 32},
      type: :positive_integer
    },
    "inference_debt.min_occurrences" => %{
      env: "IXWAY_INFERENCE_DEBT_MIN_OCCURRENCES",
      default: {:config, Ixway.Intel.InferenceDebt, :min_occurrences, 3},
      type: :positive_integer
    },
    "inference_debt.downgrade_rules" => %{
      env: nil,
      default: {:config_json, Ixway.Intel.InferenceDebt, :downgrade_rules, []},
      type: :json_list
    },
    "execution.export_endpoint" => %{
      env: "IXWAY_TRACE_EXPORT_ENDPOINT",
      default: {:config, Ixway.Execution.Export, :endpoint, nil},
      type: :nullable_url
    },
    "execution.export_bearer_secret" => %{
      env: nil,
      default: nil,
      type: :nullable_string
    },
    "execution.max_queue_batches" => %{
      env: "IXWAY_EXECUTION_MAX_QUEUE_BATCHES",
      default: {:config, Ixway.Execution.Ingest.Pipeline, :max_queue_batches, 1_000},
      type: :positive_integer
    },
    "execution.max_queue_bytes" => %{
      env: "IXWAY_EXECUTION_MAX_QUEUE_BYTES",
      default: {:config, Ixway.Execution.Ingest.Pipeline, :max_queue_bytes, 64 * 1_024 * 1_024},
      type: :positive_integer
    },
    "execution.admission_timeout_ms" => %{
      env: "IXWAY_EXECUTION_ADMISSION_TIMEOUT_MS",
      default: {:config, Ixway.Execution.Ingest.Pipeline, :admission_timeout, 1_000},
      type: :positive_integer
    },
    "execution.persist_timeout_ms" => %{
      env: "IXWAY_EXECUTION_PERSIST_TIMEOUT_MS",
      default: {:config, Ixway.Execution.Ingest.Pipeline, :persist_timeout, 10_000},
      type: :positive_integer
    },
    "execution.processor_concurrency" => %{
      env: "IXWAY_EXECUTION_PROCESSOR_CONCURRENCY",
      default: {:config, Ixway.Execution.Ingest.Pipeline, :processor_concurrency, 2},
      type: :positive_integer,
      apply: :restart
    },
    "execution.batch_size" => %{
      env: "IXWAY_EXECUTION_BATCH_SIZE",
      default: {:config, Ixway.Execution.Ingest.Pipeline, :batch_size, 20},
      type: :positive_integer,
      apply: :restart
    },
    "metrics.enabled" => %{
      env: "IXWAY_METRICS_ENABLED",
      default: {:config, Ixway.Metrics, :enabled, true},
      type: :boolean
    },
    "metrics.max_series" => %{
      env: "IXWAY_METRICS_MAX_SERIES",
      default: {:config, Ixway.Metrics, :max_series, 5_000},
      type: :positive_integer
    },
    "metrics.scrape_token_secret" => %{env: nil, default: nil, type: :nullable_string},
    "metrics.otlp_endpoint" => %{
      env: "IXWAY_OTLP_ENDPOINT",
      default: {:nested_config, Ixway.Metrics, [:otlp, :endpoint], nil},
      type: :nullable_url
    },
    "metrics.otlp_service_name" => %{
      env: "OTEL_SERVICE_NAME",
      default: {:nested_config, Ixway.Metrics, [:otlp, :service_name], "ixway"},
      type: :nullable_string
    },
    "metrics.otlp_interval_ms" => %{
      env: "IXWAY_OTLP_INTERVAL_MS",
      default: {:nested_config, Ixway.Metrics, [:otlp, :interval_ms], 15_000},
      type: :positive_integer
    },
    "metrics.otlp_timeout_ms" => %{
      env: "IXWAY_OTLP_TIMEOUT_MS",
      default: {:nested_config, Ixway.Metrics, [:otlp, :timeout_ms], 10_000},
      type: :positive_integer
    },
    "metrics.otlp_bearer_secret" => %{env: nil, default: nil, type: :nullable_string},
    "mailer.adapter" => %{
      env: "MAILER_ADAPTER",
      default: {:mailer_adapter},
      type: {:enum, ~w(local log resend brevo postmark sendgrid mailgun test)}
    },
    "mailer.from" => %{
      env: "MAILER_FROM",
      default: {:mailer_from},
      type: :nullable_string
    },
    "mailer.domain" => %{
      env: "MAILER_DOMAIN",
      default: {:config, Ixway.Mailer, :domain, nil},
      type: :nullable_string
    },
    "mailer.api_key_secret" => %{env: nil, default: nil, type: :nullable_string},
    "tail.flush_ms" => %{
      env: "IXWAY_TAIL_FLUSH_MS",
      default: {:config, :tail_digest, :flush_ms, 250},
      type: :positive_integer
    },
    "tail.max_events" => %{
      env: "IXWAY_TAIL_MAX_EVENTS",
      default: {:config, :tail_digest, :max_events, 2_000},
      type: :positive_integer
    },
    "jobs.default_concurrency" => %{
      env: "IXWAY_DEFAULT_CONCURRENCY",
      default: {:config_queue, :default, 10},
      type: :positive_integer
    },
    "jobs.derive_concurrency" => %{
      env: "DERIVE_CONCURRENCY",
      default: {:config_queue, :derive, 10},
      type: :positive_integer
    },
    "jobs.extract_concurrency" => %{
      env: "IXWAY_EXTRACT_CONCURRENCY",
      default: {:config_queue, :extract, 1},
      type: :positive_integer
    },
    "jobs.intel_concurrency" => %{
      env: "IXWAY_INTEL_CONCURRENCY",
      default: {:config_queue, :intel, 2},
      type: :positive_integer
    },
    "jobs.inference_batch_concurrency" => %{
      env: "IXWAY_INFERENCE_BATCH_CONCURRENCY",
      default: {:config_queue, :inference_batch, 2},
      type: :positive_integer
    },
    "egress.pool_size" => %{
      env: "IXWAY_EGRESS_POOL_SIZE",
      default: {:config, :egress_pool, :size, 800},
      type: :positive_integer,
      apply: :restart
    },
    "egress.pool_count" => %{
      env: "IXWAY_EGRESS_POOL_COUNT",
      default: {:config, :egress_pool, :count, 1},
      type: :positive_integer,
      apply: :restart
    },
    "egress.pool_timeout_ms" => %{
      env: "IXWAY_EGRESS_POOL_TIMEOUT_MS",
      default: {:config, :egress_pool, :pool_timeout, 1_000},
      type: :positive_integer
    },
    # One atomic document is deliberate: aliases, defaults, policies, and
    # backend targets cannot be made independently valid during a sequence of
    # CRUD calls. The document is validated in full before the in-memory registry is
    # replaced, so requests observe either the old topology or the new one.
    "gateway.topology" => %{env: nil, default: %{}, type: :gateway_topology}
  }

  @presentation %{
    "aibom" =>
      {"Bill of Materials",
       "Who answers for the AI bill of materials, what it covers, and each supplier's terms."},
    "analytics" =>
      {"Platform Usage",
       "Optional aggregate product measurements and separate maintainer sharing."},
    "audit" => {"Security Audit", "Retention of attributable security history."},
    "security" =>
      {"Organization Security", "Authentication policy for everyone in this organization."},
    "pricing" =>
      {"Route Economics", "Conditional route prices for request quotes and accounting."},
    "extract" => {"Extraction", "Background prompt and tool-call insight."},
    "intelligence" => {"Ixway Intelligence", "Inference connections for Ixway’s own features."},
    "intel" => {"Local Intelligence", "Fingerprinting, classification, and contribution."},
    "sessions" => {"Sessions", "Session settlement and summary timing."},
    "classify" =>
      {"Classification", "Compaction phrase rules and the tools that spawn subagents."},
    "efficiency" => {"Efficiency findings", "Which projects Ixway analyzes for avoidable work."},
    "insights" => {"People & Teams", "Who may be named in per-person insight surfaces."},
    "query" => {"Query Surface", "Bounds on the read-only explorer and query API."},
    "ask" =>
      {"Ask", "Questions answered by a model over the query surface, through the gateway."},
    "routing" =>
      {"Model Routing", "Tunables for the strategy an intent ranks its candidates with."},
    "shaping" => {"Compression", "Lossless and evidence-gated lossy compression of requests."},
    "gateway" => {"Gateway", "Routing topology, capture, request bounds, and admission."},
    "observe" => {"Observation Plane", "Bounded settlement queue behavior."},
    "outputs" =>
      {"Outputs", "Durable commit, PR, file, and deployment records derived from tool calls."},
    "retention" => {"Retention", "Content and ledger deletion policy."},
    "prompt_cache" =>
      {"Prompt Cache", "Provider cache markers, once accepted evidence covers the policy."},
    "semantic_cache" =>
      {"Response Cache", "Answers exact repeats of eligible requests from memory."},
    "inference_debt" => {"Inference Debt", "Recurring-work reporting thresholds."},
    "execution" => {"Execution Telemetry", "Supplementary application trace export."},
    "metrics" => {"Metrics", "Prometheus access and optional OTLP metrics export."},
    "mailer" => {"Mail Delivery", "Passwordless login and account notification delivery."},
    "egress" => {"Egress Transport", "Upstream connection capacity and checkout bounds."},
    "tail" => {"Live Event Feed", "Dashboard event coalescing and memory bounds."},
    "jobs" => {"Background Jobs", "Live Oban queue concurrency per node."}
  }

  @doc "Lists the accepted setting keys and how to resolve each layer."
  @spec definitions() :: %{String.t() => map()}
  def definitions, do: @definitions

  @doc "Maps each group to its operator-facing title and explanation."
  @spec presentation() :: %{String.t() => {String.t(), String.t()}}
  def presentation, do: @presentation
end
