defmodule Ixway.Fleet.EngineAdapterTest do
  use ExUnit.Case, async: true

  alias Ixway.Fleet.EngineAdapter
  alias Ixway.Gateway.Backend

  test "data-parallel request counts add, pressure takes the hot rank, and token budgets retain units" do
    metrics = """
    # HELP irrelevant Ignore everything outside the selected families.
    ignored_counter 900000000
    vllm:num_requests_waiting{engine="0"} 1
    vllm:num_requests_waiting{engine="1"} 7
    vllm:num_requests_running{engine="0"} 4
    vllm:num_requests_running{engine="1"} 2
    vllm:kv_cache_usage_perc{engine="0"} 0.1
    vllm:kv_cache_usage_perc{engine="1"} 0.9
    vllm:gpu_cache_usage_perc{engine="0"} 0.99
    vllm:cache_config_info{engine="0",num_gpu_blocks="100",block_size="16",kv_cache_size_tokens="1600"} 1
    vllm:cache_config_info{engine="1",num_gpu_blocks="200",block_size="16",kv_cache_size_tokens="3200"} 1
    """

    assert {:ok, result} = EngineAdapter.decode("vllm", metrics)
    assert result.queued_requests == 8
    assert result.running_requests == 6
    assert result.kv_usage == 0.9
    assert result.token_capacity == 4_800
    assert result.metadata.queued_max == 7
    assert result.metadata.kv_mean == 0.5
    assert result.metadata.engine_count == 2
    refute Map.has_key?(result, :warm_models)
  end

  test "the old vLLM KV spelling is a fallback and missing metrics are never invented" do
    assert {:ok, %{kv_usage: 0.4, queued_requests: nil, running_requests: nil}} =
             EngineAdapter.decode("vllm", "vllm:gpu_cache_usage_perc 0.4\n")

    assert {:error, :missing_signals} = EngineAdapter.decode("vllm", "http_load 0\n")
    assert {:error, :invalid_response} = EngineAdapter.decode("vllm", <<255>>)
  end

  test "vLLM uses resolved capacity and never infers hybrid token budgets from nominal blocks" do
    metrics = """
    vllm:cache_config_info{engine="0",num_gpu_blocks="100",block_size="16",kv_cache_size_tokens="800"} 1
    """

    assert {:ok, %{token_capacity: 800}} = EngineAdapter.decode("vllm", metrics)

    legacy = """
    vllm:num_requests_running 0
    vllm:cache_config_info{num_gpu_blocks="100",block_size="16"} 1
    """

    assert {:ok, %{token_capacity: nil}} = EngineAdapter.decode("vllm", legacy)
  end

  test "non-finite, negative and impossible proportions invalidate the observation" do
    for value <- ["NaN", "+Inf", "-1", "1.5", "1e99999", "10000000000000000"] do
      assert {:error, :invalid_signal} =
               EngineAdapter.decode("vllm", "vllm:num_requests_waiting #{value}\n")
    end

    assert {:error, :invalid_signal} =
             EngineAdapter.decode("vllm", "vllm:kv_cache_usage_perc 1.1\n")

    assert {:error, :too_large} = EngineAdapter.decode("vllm", String.duplicate("a", 1_048_577))
  end

  test "SGLang loads envelope retains uncached work, declared capacity and the busiest rank" do
    body =
      Jason.encode!(%{
        "loads" => [
          %{
            "num_waiting_reqs" => 2,
            "num_running_reqs" => 3,
            "num_waiting_uncached_tokens" => 100,
            "max_total_num_tokens" => 1_000,
            "max_running_requests" => 8,
            "token_usage" => 0.2
          },
          %{
            "num_waiting_reqs" => 5,
            "num_running_reqs" => 4,
            "num_waiting_uncached_tokens" => 900,
            "max_total_num_tokens" => 2_000,
            "max_running_requests" => 16,
            "token_usage" => 0.95
          }
        ]
      })

    assert {:ok, snapshot} = EngineAdapter.decode("sglang", body)
    assert snapshot.queued_requests == 7
    assert snapshot.waiting_uncached_tokens == 1_000
    assert snapshot.token_capacity == 3_000
    assert snapshot.max_running_requests == 24
    assert snapshot.kv_usage == 0.95
    assert snapshot.metadata.queued_max == 5

    assert {:error, :invalid_signal} =
             EngineAdapter.decode("sglang", ~s({"loads":[{"num_waiting_reqs":-1}]}))

    assert {:error, :invalid_response} = EngineAdapter.decode("sglang", ~s({"loads":[]}))

    assert {:ok, %{queued_requests: nil}} =
             EngineAdapter.decode("sglang", ~s({"loads":[{"num_running_reqs":1}]}))
  end

  test "SGLang retains the oldest published rank time instead of the frontend response time" do
    at = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

    body =
      Jason.encode!(%{
        "timestamp" => DateTime.to_iso8601(DateTime.utc_now()),
        "loads" => [
          %{"timestamp" => at / 1_000, "num_waiting_reqs" => 0},
          %{"timestamp" => (at - 60_000) / 1_000, "num_waiting_reqs" => 5}
        ]
      })

    assert {:ok, %{observed_at: observed, queued_requests: 5}} =
             EngineAdapter.decode("sglang", body)

    assert DateTime.to_unix(observed, :millisecond) <= at - 60_000

    for invalid <- [0, -1, "yesterday", 1.0e20] do
      invalid_body =
        Jason.encode!(%{"loads" => [%{"timestamp" => invalid, "num_waiting_reqs" => 0}]})

      assert {:error, :invalid_source_timestamp} = EngineAdapter.decode("sglang", invalid_body)
    end
  end

  test "Ollama residency is not queue telemetry; slots occupancy is not KV pressure" do
    assert {:ok, %{warm_models: ["warm:latest"]} = residency} =
             EngineAdapter.decode(
               "ollama",
               ~s({"models":[{"name":"warm:latest","size_vram":4096}]})
             )

    refute Map.has_key?(residency, :queued_requests)
    refute Map.has_key?(residency, :kv_usage)
    assert {:ok, %{warm_models: []}} = EngineAdapter.decode("ollama", ~s({"models":[]}))

    assert {:ok, %{running_requests: 1, max_running_requests: 2, token_capacity: 12_288} = slots} =
             EngineAdapter.decode(
               "llamacpp",
               ~s([{"is_processing":true,"n_ctx":4096},{"is_processing":false,"n_ctx":8192}])
             )

    refute Map.has_key?(slots, :kv_usage)
    refute Map.has_key?(slots, :queued_requests)

    assert {:ok, %{queued_requests: 2, running_requests: 1, kv_usage: nil}} =
             EngineAdapter.decode(
               "llamacpp",
               "llamacpp:requests_deferred 2\nllamacpp:requests_processing 1\n"
             )
  end

  test "custom metrics URLs must retain origin and never carry URL userinfo" do
    backend = %Backend{id: "safe", engine: :vllm, base_url: "http://localhost:8000/v1"}
    assert {:ok, "http://localhost:8000/metrics"} = EngineAdapter.endpoint(backend, "vllm")

    for url <- [
          "http://outside.invalid/metrics",
          "http://localhost:9000/metrics",
          "https://localhost:8000/metrics",
          "http://secret@localhost:8000/metrics",
          "http://localhost:8000/metrics?key=secret"
        ] do
      assert {:error, :unsafe_url} =
               EngineAdapter.endpoint(%{backend | telemetry: %{"url" => url}}, "vllm")
    end

    assert {:error, :unsafe_url} =
             EngineAdapter.endpoint(%{backend | base_url: "http://secret@localhost:8000"}, "vllm")
  end

  test "TRT-LLM gauges retain request and KV units" do
    metrics = """
    trtllm_num_requests_waiting 2
    trtllm_num_requests_running 4
    trtllm_kv_cache_utilization 0.7
    trtllm_kv_cache_max_blocks 100
    trtllm_kv_cache_tokens_per_block 64
    """

    assert {:ok, %{queued_requests: 2, running_requests: 4, kv_usage: 0.7, token_capacity: 6400}} =
             EngineAdapter.decode("trt_llm", metrics)
  end
end
