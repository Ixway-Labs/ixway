defmodule Mix.Tasks.Ixway.Models.Expand do
  @shortdoc "Rewrites model patterns in the stored topology as literal model IDs"

  @moduledoc """
  The ADR-0111 migration: a backend's `models` is a literal allowlist, and a
  pattern is refused at topology load.

      mix ixway.models.expand           # report what it would write
      mix ixway.models.expand --write   # write it

  Each pattern is expanded against what the backend can actually be asked
  for — its provider's bundled llm_db catalogue, or a live model list from
  the engine for one that has no catalogue entry (Ollama's `/api/tags`,
  through `Ixway.Operator.ModelDiscovery`, which is why this is a task and
  not something the loader could do for itself).

  A backend whose every pattern expands to its provider's whole catalogue
  loses `models` entirely, which is the shape that keeps following the
  catalogue as it gains models. Unmatched patterns are reported and dropped.
  If a backend would have no IDs left, the task refuses the whole write.
  An empty list can otherwise enable every model in the provider catalogue.

  Route targets are checked too. An alias or intent naming a model its
  backend does not serve used to be covered by a wildcard; now it dangles, so
  it is reported here rather than discovered when a request is refused.

  This does not touch `config/*.exs`. The stored `gateway.topology` document
  is the control-plane surface; a bootstrap config carrying patterns still
  has to be edited by hand, and the load error names the backend.

  A backend carrying a pattern is skipped at boot rather than taking the node
  down (`Ixway.Gateway.Registry.rejected_backends/0`), so this task can run
  against the instance it is repairing — a migration that needed the thing it
  fixes to be working first would be no migration at all.
  """

  use Mix.Task

  alias Ixway.Gateway.Backend
  alias Ixway.Operator.{GatewayConfig, ModelDiscovery, Setting, Settings}
  alias Ixway.Repo

  @requirements ["app.start"]

  @impl Mix.Task
  def run(args) do
    {opts, _rest} = OptionParser.parse!(args, strict: [write: :boolean])
    document = stored_document()
    backends = Map.get(document, "backends", [])

    if backends == [] do
      Mix.shell().info("No backends in the stored topology; nothing to expand.")
    else
      targets = route_targets(document)
      expansions = Enum.map(backends, &expand_backend(&1, Map.get(targets, &1["id"], [])))
      Enum.each(expansions, &report/1)
      report_dangling_targets(document, expansions)

      proposal = Map.put(document, "backends", Enum.map(expansions, & &1.backend))
      finish(proposal, expansions, Keyword.get(opts, :write, false))
    end
  end

  defp stored_document do
    case Repo.get(Setting, "gateway.topology") do
      %{value: %{"value" => document}} when is_map(document) and document != %{} -> document
      _no_stored_document -> GatewayConfig.editable()
    end
  end

  # Models an alias or intent already routes to this backend. A wildcard used
  # to cover them; a literal list has to name them, and llm_db does not carry
  # every id a provider answers to — Anthropic's undated aliases, which are
  # what Claude Code sends, are in no catalogue.
  defp route_targets(document) do
    for route <- Map.get(document, "aliases", []) ++ Map.get(document, "intents", []),
        target <- Map.get(route, "targets", []),
        is_binary(target["backend"]) and is_binary(target["model"]),
        reduce: %{} do
      acc -> Map.update(acc, target["backend"], [target["model"]], &[target["model"] | &1])
    end
  end

  defp expand_backend(%{"models" => models} = backend, routed) when is_list(models) do
    {patterns, literals} = Enum.split_with(models, &String.contains?(&1, "*"))

    if patterns == [] do
      %{
        id: backend["id"],
        backend: backend,
        patterns: [],
        matched: [],
        resolved: [],
        covered: [],
        unmatched: [],
        dropped: false
      }
    else
      available = available_models(backend)

      matched =
        Enum.filter(available, fn model -> Enum.any?(patterns, &pattern_covers?(&1, model)) end)

      unmatched =
        Enum.reject(patterns, fn pattern ->
          Enum.any?(available, &pattern_covers?(pattern, &1))
        end)

      covered =
        Enum.filter(routed, fn model -> Enum.any?(patterns, &pattern_covers?(&1, model)) end)

      resolved = Enum.uniq(literals ++ matched ++ covered)

      # Everything the catalogue holds and nothing routed outside it: drop
      # `models` and keep following the catalogue as it grows. A routed id the
      # catalogue lacks has to be written down, or dropping `models` would
      # stop serving it.
      drop? =
        resolved != [] and MapSet.new(resolved) == MapSet.new(catalogue(backend)) and
          Enum.all?(routed, &(&1 in resolved))

      %{
        id: backend["id"],
        backend:
          if(drop?,
            do: Map.delete(backend, "models"),
            else: Map.put(backend, "models", Enum.sort(resolved))
          ),
        patterns: patterns,
        matched: matched,
        resolved: resolved,
        covered: covered -- matched,
        unmatched: unmatched,
        dropped: drop?
      }
    end
  end

  defp expand_backend(backend, _routed),
    do: %{
      id: backend["id"],
      backend: backend,
      patterns: [],
      matched: [],
      resolved: [],
      covered: [],
      unmatched: [],
      dropped: false
    }

  # The catalogue first, because it needs no network. A backend whose provider
  # has none is asked directly, which is the only way an Ollama host's pulled
  # models are knowable.
  defp available_models(backend) do
    case catalogue(backend) do
      [] -> discovered(backend)
      models -> models
    end
  end

  defp catalogue(backend) do
    backend |> runtime_backend() |> Backend.provider_catalogue()
  rescue
    _ -> []
  end

  defp discovered(backend) do
    case ModelDiscovery.discover(runtime_backend(backend)) do
      {:ok, %{source: "Provider API", models: models}} ->
        Enum.map(models, & &1.id) |> Enum.filter(&is_binary/1)

      _unavailable ->
        []
    end
  rescue
    _ -> []
  end

  # Built without its own `models`, so construction cannot refuse the very
  # patterns this task exists to remove.
  defp runtime_backend(backend) do
    backend
    |> Map.drop(["models", "credentials"])
    |> GatewayConfig.runtime_backend!()
    |> Backend.from_config!()
  end

  defp pattern_covers?(pattern, model) do
    case String.split(pattern, "*", parts: 2) do
      [exact] -> exact == model
      [prefix, ""] -> String.starts_with?(model, prefix)
      [prefix, suffix] -> String.starts_with?(model, prefix) and String.ends_with?(model, suffix)
    end
  end

  defp report(%{patterns: []}), do: :ok

  defp report(expansion) do
    Mix.shell().info("#{expansion.id}: #{Enum.join(expansion.patterns, ", ")}")

    cond do
      expansion.dropped ->
        Mix.shell().info(
          "  → drops `models`; follows its provider catalogue (#{length(expansion.matched)} models)"
        )

      expansion.resolved == [] ->
        Mix.shell().error("  → no model IDs resolved. Add a literal ID before writing.")

      true ->
        Mix.shell().info("  → #{Enum.join(Enum.sort(expansion.resolved), ", ")}")

        for routed <- Enum.sort(expansion.covered) do
          Mix.shell().info("    (#{routed} is in no catalogue; a route target names it)")
        end
    end

    if expansion.unmatched != [] and not expansion.dropped do
      Mix.shell().error("  ! dropped, matched nothing: #{Enum.join(expansion.unmatched, ", ")}")
    end
  end

  defp report_dangling_targets(document, expansions) do
    served =
      Map.new(expansions, fn %{id: id, backend: backend} ->
        {id, MapSet.new(Map.get(backend, "models") || catalogue(backend))}
      end)

    dangling =
      for route <- Map.get(document, "aliases", []) ++ Map.get(document, "intents", []),
          target <- Map.get(route, "targets", []),
          models = Map.get(served, target["backend"]),
          models != nil and not MapSet.member?(models, target["model"]) do
        "#{route["name"]} → #{target["backend"]}/#{target["model"]}"
      end

    if dangling != [] do
      Mix.shell().error("\nRoute targets naming a model their backend does not serve:")
      Enum.each(dangling, &Mix.shell().error("  #{&1}"))
      Mix.shell().error("Add the ID to that backend, or repoint the target.")
    end
  end

  defp finish(proposal, expansions, write?) do
    cond do
      Enum.all?(expansions, &(&1.patterns == [])) ->
        Mix.shell().info("No model patterns in the stored topology.")

      Enum.any?(expansions, &(&1.patterns != [] and &1.resolved == [])) ->
        reason = "A pattern resolved to no model IDs and no literals remain. Nothing written."
        if write?, do: Mix.raise(reason), else: Mix.shell().error(reason)

      true ->
        preview(proposal, write?)
    end
  end

  defp preview(proposal, write?) do
    case GatewayConfig.preview(proposal) do
      {:ok, %{catalogue: catalogue}} ->
        Mix.shell().info("\n#{catalogue.discoverable_model_count} discoverable models after.")
        write(proposal, write?)

      {:error, reason} ->
        Mix.shell().error("\nThe expanded topology is invalid: #{reason}")
    end
  end

  defp write(_proposal, false),
    do: Mix.shell().info("Nothing written. Re-run with --write to apply.")

  defp write(proposal, true) do
    case Settings.put("gateway.topology", proposal, nil, "ixway.models.expand") do
      {:ok, _} -> Mix.shell().info("Written.")
      other -> Mix.shell().error("Refused: #{inspect(other)}")
    end
  end
end
