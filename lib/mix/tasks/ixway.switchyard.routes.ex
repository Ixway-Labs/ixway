defmodule Mix.Tasks.Ixway.Switchyard.Routes do
  @shortdoc "Generates a Switchyard routes.toml from ixway's External-routed intents"

  @moduledoc """
  Generates a `routes.toml` for NVIDIA-NeMo/Switchyard from every intent
  configured with `strategy: {Ixway.Gateway.Routing.External, opts}`
  (ADR-0082 decision 8).

      mix ixway.switchyard.routes --out switchyard/routes.toml
      mix ixway.switchyard.routes --dry-run

  ## What it emits

  The task reads `Ixway.Operator.GatewayConfig`'s effective topology, so a
  boot-warmed stored topology wins over `config/*.exs` just as it does in the
  gateway. Before starting the application it disables Oban queues, so the
  shell can warm the settings cache without becoming a second job node.
  Diagnostics name the selected source and content revision on stderr;
  `--dry-run` keeps stdout as parseable TOML only.

  One `[llm_clients.*]` per distinct backend an External intent's candidates
  use, one `[targets.*]` per candidate (keyed by
  `Ixway.Gateway.Routing.External.TargetKey.slug/2`, so this generator and
  the `External` strategy's own client agree byte-for-byte on every join
  key), and one `[routes.*]` of `type = "stage_router"` per intent.

  Every `[llm_clients.*]` block carries `format`/`base_url` only. **Never**
  `api_key_env`: `stage_router` is decision-only and never dispatches to the
  client it names, so Switchyard needs no credential for the default
  generator (ADR-0082 decision 8). A judge algorithm
  (`llm_classifier`/`escalation`/`advisor`) is an explicit, separately
  documented operator path requiring its own Switchyard-side credential;
  this task never produces one.

  ## Options

    * `--out` - output path. Defaults to `switchyard/routes.toml`; the
      directory is created if it does not exist.
    * `--dry-run` - print the generated TOML to stdout instead of writing it.

  ## Per-intent strategy opts this task reads

    * `route_id` - required. The model name a client sends to Switchyard
      (the route's `id`). A missing value is a hard error naming the intent.
    * `capable` / `efficient` - required. The two capability classes
      `stage_router`'s two tiers rank between, matched against
      `declared_capabilities` the same way `Ixway.Gateway.Capability` does.
      The **first** candidate in the intent's `targets` list matching each
      class becomes that tier's target; no match is a hard error naming the
      intent and the missing class, and more than one match is a warning
      naming the candidates left out of Switchyard's view (ADR-0082
      decision 8) — Switchyard's own schema takes exactly one target per
      tier.
    * `confidence_threshold` - optional, default `0.5` (`stage_router`'s own
      default).
    * `picker` - optional, default `"efficient_first"`.
  """

  use Mix.Task

  alias Ixway.Gateway.{Backend, Capability}
  alias Ixway.Gateway.Routing.External.TargetKey
  alias Ixway.Operator.GatewayConfig

  @requirements ["app.config"]

  @switches [out: :string, dry_run: :boolean]

  @external_module Ixway.Gateway.Routing.External

  @default_out "switchyard/routes.toml"

  @dialect_formats %{
    anthropic: "anthropic_messages",
    openai_chat: "openai_chat",
    responses: "openai_responses"
  }

  @impl Mix.Task
  def run(argv) do
    {opts, _rest} = OptionParser.parse!(argv, strict: @switches)
    start_for_settings!()

    %{config: config, source: source, revision: revision} = GatewayConfig.current_with_metadata()
    Mix.shell().error("using gateway topology source=#{source} revision=#{revision}")

    backends = load_backends(config)
    load_declared_capabilities(config)

    intents =
      config
      |> Keyword.get(:intents, [])
      |> Enum.filter(&external_intent?/1)

    toml = build_toml(intents, backends)

    if opts[:dry_run] do
      Mix.shell().info(toml)
    else
      out = opts[:out] || @default_out
      out |> Path.dirname() |> File.mkdir_p!()
      File.write!(out, toml)
      Mix.shell().info("wrote #{out} (topology source=#{source} revision=#{revision})")
    end
  end

  defp start_for_settings! do
    unless Enum.any?(Application.started_applications(), fn {app, _description, _version} ->
             app == :ixway
           end) do
      oban = Application.get_env(:ixway, Oban, [])
      Application.put_env(:ixway, Oban, Keyword.put(oban, :queues, false))
      Mix.Task.run("app.start")
    end
  end

  defp load_backends(config) do
    config
    |> Keyword.get(:backends, [])
    |> Map.new(fn backend_config ->
      backend = Backend.from_config!(backend_config)
      {backend.id, backend}
    end)
  end

  # Mirrors `Ixway.Gateway.Capability`'s own resolution of a `(backend,
  # model)` pair's class, over the declared-only slice of what a running
  # gateway would have — this task never probes an engine and never touches
  # Postgres, so `:verified` descriptors are out of reach here by design.
  defp load_declared_capabilities(config) do
    Capability.ensure_table()
    Capability.replace_declared(Keyword.get(config, :declared_capabilities, []))
  end

  defp external_intent?(%{strategy: {@external_module, opts}}) when is_list(opts), do: true
  defp external_intent?(_intent), do: false

  defp build_toml(intents, backends) do
    routes = Enum.map(intents, &build_route(&1, backends))

    clients =
      routes
      |> Enum.flat_map(& &1.clients)
      |> Enum.uniq_by(& &1.backend_id)
      |> Enum.sort_by(& &1.backend_id)

    targets =
      routes
      |> Enum.flat_map(& &1.targets)
      |> Enum.uniq_by(& &1.key)
      |> Enum.sort_by(& &1.key)

    [
      "schema_version = 1\n",
      Enum.map_join(clients, "", &render_client/1),
      Enum.map_join(targets, "", &render_target/1),
      Enum.map_join(routes, "", &render_route/1)
    ]
    |> IO.iodata_to_binary()
  end

  defp build_route(
         %{name: name, strategy: {@external_module, opts}, targets: raw_targets},
         backends
       ) do
    route_id = required_opt!(opts, :route_id, name)
    capable = required_opt!(opts, :capable, name)
    efficient = required_opt!(opts, :efficient, name)
    confidence_threshold = Keyword.get(opts, :confidence_threshold, 0.5)
    picker = Keyword.get(opts, :picker, "efficient_first")

    candidates = Enum.map(raw_targets, &resolve_candidate(&1, backends, name))

    capable_target = tier_target!(candidates, capable, name)
    efficient_target = tier_target!(candidates, efficient, name)

    %{
      slug: sanitize(name),
      route_id: route_id,
      capable_target: capable_target,
      efficient_target: efficient_target,
      confidence_threshold: confidence_threshold,
      picker: picker,
      clients:
        Enum.map(
          candidates,
          &%{backend_id: &1.backend_id, format: &1.format, base_url: &1.base_url}
        ),
      targets: Enum.map(candidates, &%{key: &1.key, id: &1.id, backend_id: &1.backend_id})
    }
  end

  defp required_opt!(opts, key, intent_name) do
    case Keyword.fetch(opts, key) do
      {:ok, value} ->
        value

      :error ->
        Mix.raise(
          "intent #{inspect(intent_name)}: External strategy opts is missing #{inspect(key)}"
        )
    end
  end

  defp resolve_candidate(%{backend: backend_id, model: model}, backends, intent_name) do
    backend =
      case Map.fetch(backends, backend_id) do
        {:ok, backend} ->
          backend

        :error ->
          Mix.raise(
            "intent #{inspect(intent_name)}: target names undeclared backend #{inspect(backend_id)}"
          )
      end

    format =
      case Map.fetch(@dialect_formats, backend.dialect) do
        {:ok, format} ->
          format

        :error ->
          Mix.raise(
            "intent #{inspect(intent_name)}: backend #{inspect(backend_id)} has no Switchyard-mappable " <>
              "dialect (got #{inspect(backend.dialect)}); a routes.toml target needs " <>
              "anthropic, openai_chat, or responses"
          )
      end

    %{
      backend_id: backend_id,
      model: model,
      format: format,
      base_url: client_base_url(backend, format),
      key: TargetKey.slug(backend_id, model),
      id: "#{backend_id}/#{model}"
    }
  end

  # OpenAI Chat and Responses clients take the API base, prefix included. The backend
  # holds the server root and its API prefix apart, so join them here. A
  # backend that owns its whole path (`upstream_path`) keeps its URL as written.
  defp client_base_url(%{upstream_path: nil} = backend, format)
       when format in ["openai_chat", "openai_responses"],
       do: Backend.api_base_url(backend)

  defp client_base_url(backend, _format), do: backend.base_url

  defp tier_target!(candidates, class, intent_name) do
    matches =
      Enum.filter(candidates, &Capability.class?(&1.backend_id, &1.model, class))

    case matches do
      [] ->
        Mix.raise(
          "intent #{inspect(intent_name)}: no candidate is declared class #{inspect(class)}; " <>
            "stage_router needs a target for every tier"
        )

      [only] ->
        only.key

      [first | rest] ->
        left_out = Enum.map_join(rest, ", ", &"#{&1.backend_id}/#{&1.model}")

        Mix.shell().error(
          "warning: intent #{inspect(intent_name)}: #{length(rest)} additional candidate(s) " <>
            "declared class #{inspect(class)} beyond the first (#{first.backend_id}/#{first.model}) " <>
            "and are left out of Switchyard's view: #{left_out}"
        )

        first.key
    end
  end

  defp render_client(%{backend_id: backend_id, format: format, base_url: base_url}) do
    """

    # stage_router decides and returns; it never dispatches to this client,
    # so Switchyard needs no credential for it (ADR-0082 decision 8).
    [llm_clients.#{toml_string(backend_id)}]
    format = #{toml_string(format)}
    base_url = #{toml_string(base_url)}
    """
  end

  defp render_target(%{key: key, id: id, backend_id: backend_id}) do
    """

    [targets.#{key}]
    id = #{toml_string(id)}
    llm_client = #{toml_string(backend_id)}
    """
  end

  defp render_route(route) do
    """

    [routes.#{route.slug}]
    id = #{toml_string(route.route_id)}
    type = "stage_router"
    capable_target = #{toml_string(route.capable_target)}
    efficient_target = #{toml_string(route.efficient_target)}
    picker = #{toml_string(route.picker)}
    confidence_threshold = #{toml_float(route.confidence_threshold)}
    """
  end

  # TOML distinguishes Integer and Float; an operator-supplied whole number
  # (`confidence_threshold: 1`) must still render with a decimal point, or a
  # strict Rust deserializer reading a Float field can refuse the value.
  defp toml_float(value) when is_number(value), do: Float.to_string(value * 1.0)

  defp sanitize(name), do: String.replace(name, ~r/[^A-Za-z0-9_-]/, "_")

  defp toml_string(value) do
    escaped =
      value
      |> to_string()
      |> String.replace("\\", "\\\\")
      |> String.replace("\"", "\\\"")

    "\"#{escaped}\""
  end
end
