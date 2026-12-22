defmodule Ixway.Fleet.EngineAdapter do
  @moduledoc """
  Bounded passive reads of engine telemetry. No inference or engine mutation.

  Request counts and token budgets add across data-parallel ranks; fractions
  take the maximum, retaining their mean and maxima of counts as metadata.
  Missing signals remain nil. Ollama supplies residency only. Credentials are
  resolved for the configured backend, sent only to its origin, and omitted
  from every returned failure. Redirects and retries are disabled.
  """
  alias Ixway.Gateway.{Backend, EngineCapacity}

  @max_bytes 1_048_576
  @adapters ~w(ollama vllm sglang llamacpp trt_llm)
  @metric_names ~w(vllm:num_requests_waiting vllm:num_requests_running vllm:kv_cache_usage_perc vllm:gpu_cache_usage_perc vllm:cache_config_info llamacpp:requests_deferred llamacpp:requests_processing trtllm_num_requests_waiting trtllm_num_requests_running trtllm_kv_cache_utilization trtllm_kv_cache_max_blocks trtllm_kv_cache_tokens_per_block)

  @doc "Reads a bounded telemetry sample from the selected backend adapter."
  @spec poll(map()) :: {:ok, map()} | {:error, atom()}
  def poll(backend) do
    observed_at = DateTime.utc_now()

    with true <- EngineCapacity.enabled?(backend),
         {:ok, adapter} <- adapter(backend),
         {:ok, url} <- endpoint(backend, adapter),
         {:headers, headers} <- Backend.resolve_auth(backend),
         {:ok, fields} <- read(adapter, url, headers, backend),
         {:ok, source_at} <- observation_time(adapter, fields, observed_at) do
      {:ok,
       fields |> Map.put(:adapter, adapter_atom(adapter)) |> Map.put(:observed_at, source_at)}
    else
      false -> {:error, :disabled}
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _ -> {:error, :credentials_unavailable}
    end
  rescue
    _ -> {:error, :invalid_response}
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @doc "Resolves the configured telemetry adapter, falling back to the declared engine."
  @spec adapter(map()) :: {:ok, String.t()} | {:error, :unsupported_adapter}
  def adapter(backend) do
    selected = EngineCapacity.telemetry(backend, "adapter", to_string(backend.engine))
    if selected in @adapters, do: {:ok, selected}, else: {:error, :unsupported_adapter}
  end

  defp adapter_atom("ollama"), do: :ollama
  defp adapter_atom("vllm"), do: :vllm
  defp adapter_atom("sglang"), do: :sglang
  defp adapter_atom("llamacpp"), do: :llamacpp
  defp adapter_atom("trt_llm"), do: :trt_llm

  defp observation_time("sglang", %{observed_at: %DateTime{} = source_at}, read_at) do
    if DateTime.diff(source_at, read_at, :millisecond) <= 1_000,
      do: {:ok, if(DateTime.before?(source_at, read_at), do: source_at, else: read_at)},
      else: {:error, :invalid_source_timestamp}
  end

  defp observation_time("sglang", _fields, _read_at),
    do: {:error, :missing_source_timestamp}

  defp observation_time(_adapter, _fields, read_at), do: {:ok, read_at}

  @doc "Builds the engine telemetry URL for the selected adapter and backend origin."
  @spec endpoint(map(), String.t()) :: {:ok, String.t()} | {:error, atom()}
  def endpoint(backend, adapter) do
    base = Map.get(backend, :base_url)
    custom = EngineCapacity.telemetry(backend, "url", nil)

    if is_binary(base) do
      root = base |> String.trim_trailing("/") |> String.trim_trailing("/v1")

      path =
        case adapter do
          "ollama" -> "/api/ps"
          "sglang" -> "/v1/loads"
          _ -> "/metrics"
        end

      url = custom || root <> path
      if same_origin?(base, url), do: {:ok, url}, else: {:error, :unsafe_url}
    else
      {:error, :missing_url}
    end
  end

  defp same_origin?(base, url) when is_binary(url) do
    left = URI.parse(base)
    right = URI.parse(url)

    metadata_uri?(left) and metadata_uri?(right) and origin(left) == origin(right)
  end

  defp same_origin?(_base, _url), do: false

  defp metadata_uri?(%URI{scheme: scheme, host: host, userinfo: nil, query: nil, fragment: nil})
       when scheme in ["http", "https"] and is_binary(host) and host != "", do: true

  defp metadata_uri?(_uri), do: false
  defp origin(uri), do: {uri.scheme, uri.host, uri.port}

  defp read(adapter, url, headers, backend) do
    result = with {:ok, body} <- request(url, headers, backend), do: decode(adapter, body)

    if adapter == "llamacpp" and EngineCapacity.telemetry(backend, "url", nil) == nil and
         result in [{:error, :http_error}, {:error, :missing_signals}] do
      slots = backend.base_url |> String.trim_trailing("/") |> String.trim_trailing("/v1")
      with {:ok, body} <- request(slots <> "/slots", headers, backend), do: json(body, &slots/1)
    else
      result
    end
  end

  defp request(url, headers, backend) do
    timeout = EngineCapacity.telemetry(backend, "timeout_ms", 2_000)

    case Req.get(url,
           headers: headers,
           retry: false,
           redirect: false,
           connect_options: Ixway.EgressGuard.connect_options(),
           receive_timeout: timeout,
           request_timeout: timeout,
           decode_body: false,
           into: &collect/2
         ) do
      {:ok, %{private: %{engine_overflow: true}}} -> {:error, :too_large}
      {:ok, %{status: 200, body: body}} -> {:ok, IO.iodata_to_binary(body || [])}
      {:ok, %{status: status}} when status in [401, 403] -> {:error, :unauthorized}
      {:ok, %{status: status}} when status in 300..399 -> {:error, :redirect}
      {:ok, %{status: _}} -> {:error, :http_error}
      {:error, _} -> {:error, :transport_error}
    end
  end

  defp collect({:data, bytes}, {request, response}) do
    size = Map.get(response.private, :engine_bytes, 0) + byte_size(bytes)

    if size > @max_bytes do
      {:halt, {request, Req.Response.put_private(response, :engine_overflow, true)}}
    else
      {:cont,
       {request,
        response
        |> Req.Response.put_private(:engine_bytes, size)
        |> Map.put(:body, [response.body || [], bytes])}}
    end
  end

  @doc "Pure normalization used by fixtures and the passive reader."
  @spec decode(String.t(), binary()) :: {:ok, map()} | {:error, atom()}
  def decode(adapter, body) when is_binary(body) do
    cond do
      byte_size(body) > @max_bytes -> {:error, :too_large}
      not String.valid?(body) -> {:error, :invalid_response}
      true -> decode_body(adapter, body)
    end
  end

  def decode(_adapter, _body), do: {:error, :invalid_response}

  defp decode_body("ollama", body), do: json(body, &ollama/1)
  defp decode_body("sglang", body), do: json(body, &sglang/1)
  defp decode_body("llamacpp", <<"[", _rest::binary>> = body), do: json(body, &slots/1)

  defp decode_body(adapter, body) when adapter in ["vllm", "llamacpp", "trt_llm"] do
    with {:ok, metrics} <- metrics(body), do: normalized_metrics(adapter, metrics)
  end

  defp decode_body(_adapter, _body), do: {:error, :unsupported_adapter}

  defp json(body, normalize) do
    case Jason.decode(body) do
      {:ok, value} -> normalize.(value)
      _ -> {:error, :invalid_response}
    end
  end

  defp ollama(%{"models" => models}) when is_list(models) and length(models) <= 1_024 do
    if Enum.all?(models, &valid_model?/1) do
      warm = Enum.map(models, &(&1["name"] || &1["model"])) |> Enum.uniq()
      {:ok, %{warm_models: warm, metadata: %{resident_models: length(warm)}}}
    else
      {:error, :invalid_response}
    end
  end

  defp ollama(_body), do: {:error, :invalid_response}

  defp valid_model?(model) when is_map(model) do
    name = model["name"] || model["model"]
    is_binary(name) and byte_size(name) in 1..255
  end

  defp valid_model?(_model), do: false

  defp slots(slots) when is_list(slots) and slots != [] and length(slots) <= 1_024 do
    if Enum.all?(slots, &(is_map(&1) and is_boolean(&1["is_processing"]))) do
      contexts = Enum.map(slots, & &1["n_ctx"])

      capacity =
        if Enum.all?(contexts, &(is_integer(&1) and valid_number?(&1, false))),
          do: Enum.sum(contexts)

      {:ok,
       %{
         running_requests: Enum.count(slots, & &1["is_processing"]),
         max_running_requests: length(slots),
         token_capacity: capacity,
         metadata: %{engine_count: 1, signal: :slots}
       }}
    else
      {:error, :invalid_signal}
    end
  end

  defp slots(_body), do: {:error, :invalid_response}

  defp sglang(%{"loads" => loads})
       when is_list(loads) and loads != [] and length(loads) <= 1_024 do
    specs = %{
      queued_requests: "num_waiting_reqs",
      running_requests: "num_running_reqs",
      waiting_uncached_tokens: "num_waiting_uncached_tokens",
      token_capacity: "max_total_num_tokens",
      max_running_requests: "max_running_requests",
      kv_usage: "token_usage"
    }

    if Enum.all?(loads, &valid_load?(&1, Map.values(specs))) do
      fields =
        Map.new(specs, fn {key, name} -> {key, aggregate(loads, name, key == :kv_usage)} end)

      metadata = %{
        engine_count: length(loads),
        queued_max: maximum(loads, "num_waiting_reqs"),
        kv_mean: average(loads, "token_usage")
      }

      normalize_sglang(fields, metadata, loads)
    else
      {:error, :invalid_signal}
    end
  end

  defp sglang(_body), do: {:error, :invalid_response}

  defp normalize_sglang(fields, metadata, loads) do
    with false <- Enum.all?(Map.values(fields), &is_nil/1),
         {:ok, source_at} <- sglang_source_time(loads) do
      {:ok,
       fields
       |> Map.put(
         :metadata,
         Map.put(metadata, :source_timestamp, if(source_at, do: :engine, else: :missing))
       )
       |> Map.put(:observed_at, source_at)}
    else
      true -> {:error, :missing_signals}
      {:error, _reason} = error -> error
    end
  end

  defp sglang_source_time(loads) do
    times = Enum.map(loads, & &1["timestamp"])

    cond do
      Enum.any?(times, &(not is_nil(&1) and not source_timestamp?(&1))) ->
        {:error, :invalid_source_timestamp}

      Enum.any?(times, &is_nil/1) ->
        {:ok, nil}

      true ->
        DateTime.from_unix(trunc(Enum.min(times) * 1_000), :millisecond)
    end
  end

  defp source_timestamp?(time), do: is_number(time) and time > 0 and time < 1.0e11

  defp valid_load?(load, keys) when is_map(load) do
    Enum.all?(keys, fn key ->
      is_nil(load[key]) or
        (valid_number?(load[key], key == "token_usage") and
           (key == "token_usage" or trunc(load[key]) == load[key]))
    end)
  end

  defp valid_load?(_load, _keys), do: false

  defp aggregate(loads, name, fraction?) do
    values = Enum.map(loads, & &1[name])

    if Enum.all?(values, &is_number/1),
      do: if(fraction?, do: Enum.max(values), else: Enum.sum(Enum.map(values, &trunc/1)))
  end

  defp maximum(loads, name),
    do: loads |> Enum.map(& &1[name]) |> Enum.filter(&is_number/1) |> max_or_nil()

  defp average(loads, name),
    do: loads |> Enum.map(& &1[name]) |> Enum.filter(&is_number/1) |> mean_or_nil()

  defp max_or_nil([]), do: nil
  defp max_or_nil(values), do: Enum.max(values)
  defp mean_or_nil([]), do: nil
  defp mean_or_nil(values), do: Enum.sum(values) / length(values)

  defp metrics(body) do
    body
    |> String.split("\n", trim: true)
    |> Enum.reduce_while({:ok, %{}}, &metric_line/2)
  end

  defp metric_line(line, {:ok, acc}) do
    line = String.trim_leading(line)
    if selected_metric?(line), do: accumulate_metric(line, acc), else: {:cont, {:ok, acc}}
  end

  defp selected_metric?(line) do
    Enum.any?(@metric_names, &String.starts_with?(line, [&1 <> " ", &1 <> "\t", &1 <> "{"]))
  end

  defp accumulate_metric(line, acc) do
    case metric(line) do
      {:ok, name, labels, number} ->
        {:cont, {:ok, Map.update(acc, name, [{labels, number}], &[{labels, number} | &1])}}

      _ ->
        {:halt, {:error, :invalid_signal}}
    end
  end

  defp metric(line) do
    case Regex.run(
           ~r/^([a-zA-Z_:][a-zA-Z0-9_:]*)(?:\{([^}\n]*)\})?\s+([^\s]+)(?:\s+\d+)?\s*$/,
           line
         ) do
      [_, name, labels, raw] -> numeric_metric(name, labels, raw)
      _ -> {:error, :invalid_signal}
    end
  end

  defp numeric_metric(name, labels, raw) do
    case Float.parse(raw) do
      {number, ""} ->
        fraction? = String.contains?(name, ["usage", "utilization"])

        cond do
          not valid_number?(number, fraction?) -> {:error, :invalid_signal}
          not fraction? and trunc(number) != number -> {:error, :invalid_signal}
          fraction? -> {:ok, name, labels, number}
          true -> {:ok, name, labels, trunc(number)}
        end

      _ ->
        {:error, :invalid_signal}
    end
  end

  defp valid_number?(value, fraction?) do
    is_number(value) and value >= 0 and value <= if(fraction?, do: 1, else: 1.0e15)
  end

  defp normalized_metrics(adapter, metrics) do
    names =
      case adapter do
        "vllm" ->
          {"vllm:num_requests_waiting", "vllm:num_requests_running", "vllm:kv_cache_usage_perc"}

        "llamacpp" ->
          {"llamacpp:requests_deferred", "llamacpp:requests_processing", nil}

        "trt_llm" ->
          {"trtllm_num_requests_waiting", "trtllm_num_requests_running",
           "trtllm_kv_cache_utilization"}
      end

    {queued, running, kv} = names

    kv =
      if adapter == "vllm" and not Map.has_key?(metrics, kv),
        do: "vllm:gpu_cache_usage_perc",
        else: kv

    fields = %{
      queued_requests: sum(metrics[queued]),
      running_requests: sum(metrics[running]),
      kv_usage: max_metric(metrics[kv]),
      token_capacity: token_capacity(adapter, metrics)
    }

    if Enum.all?(Map.values(fields), &is_nil/1) do
      {:error, :missing_signals}
    else
      {:ok,
       Map.put(fields, :metadata, %{
         queued_max: max_metric(metrics[queued]),
         running_max: max_metric(metrics[running]),
         kv_mean: mean_metric(metrics[kv]),
         engine_count: length(metrics[running] || [])
       })}
    end
  end

  defp sum(nil), do: nil
  defp sum(values), do: Enum.sum(Enum.map(values, &elem(&1, 1)))
  defp max_metric(values), do: (values || []) |> Enum.map(&elem(&1, 1)) |> max_or_nil()
  defp mean_metric(values), do: (values || []) |> Enum.map(&elem(&1, 1)) |> mean_or_nil()

  defp token_capacity("vllm", metrics) do
    values =
      Enum.map(metrics["vllm:cache_config_info"] || [], fn {labels, _} ->
        # Hybrid cache groups and decode-context parallelism invalidate the
        # old blocks * nominal block_size inference. Current vLLM publishes
        # its resolved, group-aware per-engine capacity explicitly.
        case label_number(labels, "kv_cache_size_tokens") do
          {:ok, tokens} -> tokens
          _ -> nil
        end
      end)

    if values != [] and Enum.all?(values, &is_number/1), do: Enum.sum(values)
  end

  defp token_capacity("trt_llm", metrics) do
    with blocks when is_number(blocks) <- sum(metrics["trtllm_kv_cache_max_blocks"]),
         [{_, size}] <- metrics["trtllm_kv_cache_tokens_per_block"],
         do: blocks * size,
         else: (_ -> nil)
  end

  defp token_capacity(_adapter, _metrics), do: nil

  defp label_number(labels, key) do
    case Regex.run(~r/(?:^|,)\s*#{key}="([0-9]+)"(?:,|$)/, labels) do
      [_, raw] when byte_size(raw) <= 15 -> {:ok, String.to_integer(raw)}
      _ -> {:error, :missing}
    end
  end
end
