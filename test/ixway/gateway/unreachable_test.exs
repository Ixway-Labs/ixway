defmodule Ixway.Gateway.UnreachableTest do
  @moduledoc """
  The branch order in `Ixway.Gateway.Unreachable.error/1` is the design, so
  every case here pits two conditions against each other and asserts which
  one speaks. A test that fed it one outcome at a time would pass under any
  ordering, which is the only thing that can actually break.
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureLog, only: [capture_log: 1, with_log: 1]

  alias Ixway.Gateway.Unreachable

  defp attempt(backend, outcome),
    do: %{target: %{backend: backend, model: "m"}, outcome: outcome}

  defp capacity(backend \\ "codex"), do: attempt(backend, {:capacity, :codex_account_unavailable})

  defp no_credential(backend \\ "passthrough"),
    do: attempt(backend, {:skipped, {:missing_credential, backend, :client_passthrough}})

  defp build_error(backend \\ "vllm"),
    do: attempt(backend, {:build_error, {:provider_build_failed, :bad_option}})

  defp pool_full(backend \\ "cloud"), do: attempt(backend, {:pool_saturated, :checkout_timeout})
  defp incapable(backend \\ "local"), do: attempt(backend, {:incapable, :tools})

  describe "branch order" do
    test "a capacity condition outranks a fallback with no credential" do
      assert {:overloaded_error, message} = Unreachable.error([capacity(), no_credential()])
      assert message =~ "no pooled Codex account could take this request"
      refute message =~ "codex_account_unavailable"
      assert message =~ "no other candidate has credentials configured"
    end

    test "an overloaded provider outranks credentialless fallbacks" do
      attempts = [attempt("codex", {:capacity, :provider_overloaded}), no_credential()]

      assert {:overloaded_error, message} = Unreachable.error(attempts)
      assert message =~ "the provider reported it is overloaded"
    end

    test "with no capacity condition, the credential fault speaks" do
      assert {:api_error, "backend credentials are not configured"} =
               capture_and_return([no_credential()])
    end

    test "a build failure outranks an exhausted pool, which outranks plain exhaustion" do
      assert {:api_error, "backend request could not be built"} =
               capture_and_return([build_error(), pool_full()])

      assert {:overloaded_error, "gateway upstream connection pool at capacity"} =
               Unreachable.error([pool_full(), attempt("x", {:connect_error, :econnrefused})])
    end

    test "a credential fault outranks a build failure" do
      assert {:api_error, "backend credentials are not configured"} =
               capture_and_return([build_error(), no_credential()])
    end

    test "the first capacity reason wins, because attempts arrive in candidate order" do
      attempts = [
        attempt("a", {:capacity, :subscription_unavailable}),
        attempt("b", {:capacity, :codex_account_unavailable})
      ]

      assert {:overloaded_error, message} = Unreachable.error(attempts)
      assert message =~ "the subscription backend is paused"
      refute message =~ "Codex"
    end
  end

  describe "absent beats wrong" do
    test "every candidate skipped is a 404, never an overload" do
      assert {:not_found_error, "no capable backend for this request"} =
               Unreachable.error([incapable(), attempt("b", :no_count_tokens_support)])
    end

    test "one attempt that actually failed makes it exhaustion, not a 404" do
      assert {:overloaded_error, "all candidate backends failed"} =
               Unreachable.error([incapable(), attempt("b", {:connect_error, :timeout})])
    end

    test "passthrough-only completions names the dialect, but only when nothing was tried" do
      skipped = attempt("a", {:skipped, :completions_passthrough_only})

      assert {:not_found_error, message} = Unreachable.error([skipped])
      assert message =~ "passthrough-only"

      assert {:overloaded_error, _} =
               Unreachable.error([skipped, attempt("b", {:connect_error, :timeout})])
    end

    test "passthrough-only embeddings names its own route, not completions'" do
      skipped = attempt("a", {:skipped, :embeddings_passthrough_only})

      assert {:not_found_error, message} = Unreachable.error([skipped])
      assert message =~ "/v1/embeddings is passthrough-only"
      refute message =~ "completions"

      assert {:overloaded_error, _} =
               Unreachable.error([skipped, attempt("b", {:connect_error, :timeout})])
    end

    # Reachable only if the router returned an empty candidate list, which it
    # answers as `:no_route` well before here. Pinned so the vacuous truth in
    # `all_skipped?`'s accumulator stays a deliberate 404 rather than becoming
    # an accidental 529 the day the reduce is rewritten.
    test "no attempts at all is vacuously all-skipped, so a 404" do
      assert {:not_found_error, "no capable backend for this request"} = Unreachable.error([])
    end
  end

  describe "what the client is told" do
    test "the client body never names a backend or a credential source" do
      {_kind, message} = capture_and_return([no_credential("secret-backend")])

      refute message =~ "secret-backend"
      refute message =~ "client_passthrough"
    end

    test "the operator's copy goes to the log, with both" do
      log = capture_log(fn -> Unreachable.error([no_credential("secret-backend")]) end)

      assert log =~ "secret-backend"
      assert log =~ "client_passthrough"
    end

    test "a build failure logs the backend and model it could not build for" do
      log = capture_log(fn -> Unreachable.error([build_error("vllm")]) end)

      assert log =~ "vllm"
      assert log =~ "could not build a m request"
    end
  end

  describe "skipped?/1" do
    test "separates passed-over candidates from ones that were tried and failed" do
      for outcome <- [
            {:diverted, 4, 2},
            {:diverted_slo, 900, 500},
            {:incapable, :tools},
            :no_count_tokens_support,
            {:skipped, :anything}
          ] do
        assert Unreachable.skipped?(outcome), "expected #{inspect(outcome)} to be a skip"
      end

      for outcome <- [
            :relayed,
            {:connect_error, :timeout},
            {:pool_saturated, :checkout_timeout},
            {:build_error, :whatever},
            {:capacity, :subscription_unavailable}
          ] do
        refute Unreachable.skipped?(outcome), "expected #{inspect(outcome)} to be an attempt"
      end
    end
  end

  describe "stored state" do
    defp stored(backend), do: attempt(backend, {:skipped, :stored_state_requires_responses})
    defp codex_history(backend), do: attempt(backend, {:skipped, :codex_requires_full_history})

    test "a Codex pool alone keeps its own 400" do
      assert {:invalid_request_error, message} =
               Unreachable.error([codex_history("codex-a"), codex_history("codex-b")])

      assert message =~ "Managed Codex pools require full conversation input"
    end

    test "any translated candidate turns it into the general 404" do
      for attempts <- [
            [stored("chat")],
            [codex_history("codex-a"), stored("chat")],
            [stored("claude"), attempt("local", {:skipped, :cooldown})]
          ] do
        assert {:not_found_error, message} = Unreachable.error(attempts)
        assert message =~ "send the full history in input"
      end
    end

    test "a native candidate that was tried and failed outranks the skip" do
      assert {:overloaded_error, _} =
               Unreachable.error([attempt("native", {:connect_error, :timeout}), stored("chat")])
    end
  end

  # The branches that log are the ones worth asserting on; `with_log/1` keeps
  # the operator's copy out of the test output without discarding the answer.
  defp capture_and_return(attempts) do
    {result, _log} = with_log(fn -> Unreachable.error(attempts) end)
    result
  end
end
