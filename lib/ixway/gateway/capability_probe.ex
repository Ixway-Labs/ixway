defmodule Ixway.Gateway.CapabilityProbe do
  @moduledoc "Runs bounded capability probes for supported local engines."

  alias Ixway.Gateway.{Capability, Registry}
  alias Ixway.Outbound

  @doc "Probes configured Ollama backends and reports per-model outcomes and the resulting descriptor count."
  @spec run() :: {:ok, map()}
  def run do
    Capability.ensure_table()
    backends = Enum.filter(Registry.backends(), &(&1.engine == :ollama))
    outcomes = Enum.map(backends, &probe_backend/1)

    {:ok,
     %{
       "backends" => outcomes,
       "descriptors" => length(Capability.all())
     }}
  end

  defp probe_backend(backend) do
    case list_models(backend) do
      {:ok, models} ->
        results = Enum.map(models, &probe_model(backend, &1))
        %{"backend" => backend.id, "status" => "ok", "models" => results}

      {:error, _reason} ->
        %{"backend" => backend.id, "status" => "unreachable", "models" => []}
    end
  end

  defp list_models(backend) do
    case probe_get(backend.base_url <> "/api/tags", receive_timeout: 10_000) do
      {:ok, %{status: 200, body: %{"models" => models}}} when is_list(models) ->
        {:ok, for(%{"name" => name} <- models, is_binary(name) and name != "", do: name)}

      {:ok, %{status: status}} ->
        {:error, {:http, status}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp probe_model(backend, model) do
    case probe_post(backend.base_url <> "/api/show",
           json: %{model: model},
           receive_timeout: 30_000
         ) do
      {:ok, %{status: 200, body: %{"capabilities" => capabilities}}} when is_list(capabilities) ->
        parsed = Enum.flat_map(capabilities, &parse/1)
        Capability.put_verified(backend.id, model, parsed)

        %{
          "model" => model,
          "status" => "verified",
          "capabilities" => Enum.map(parsed, &to_string/1)
        }

      {:ok, %{status: 200}} ->
        %{"model" => model, "status" => "unknown", "capabilities" => []}

      _other ->
        %{"model" => model, "status" => "failed", "capabilities" => []}
    end
  end

  # Redirects are not followed, the managed egress check applies, and a body
  # past 4 MiB (a model list or `show` card is kilobytes) stops being read.
  defp probe_get(url, opts) do
    [url: url]
    |> Keyword.merge(Outbound.options(4_194_304))
    |> Keyword.merge(opts)
    |> Req.get()
    |> Outbound.finish()
  end

  defp probe_post(url, opts) do
    [url: url]
    |> Keyword.merge(Outbound.options(4_194_304))
    |> Keyword.merge(opts)
    |> Req.post()
    |> Outbound.finish()
  end

  defp parse("tools"), do: [:tools]
  defp parse("vision"), do: [:vision]
  defp parse("thinking"), do: [:thinking]
  defp parse("audio"), do: [:audio]
  defp parse("completion"), do: [:completion]
  defp parse(_other), do: []
end
