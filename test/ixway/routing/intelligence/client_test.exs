defmodule Ixway.Routing.Intelligence.ClientTest do
  use ExUnit.Case, async: false
  alias Ixway.Routing.Intelligence.{Client, Config, Questions, QuestionSet}

  test "ReqLLM evaluates Choice and Noul over a real HTTP endpoint" do
    profile = endpoint([])
    assert {:ok, questions} = Questions.prepare("answer", [], profile)
    assert {:ok, result} = Client.evaluate(profile, %{"answer" => "Five"}, questions)
    assert result["model"] == "fixture-1"
    assert result["request_id"] == "judge-fixture"
    assert result["answers"]["contradiction"] == %{"type" => "noul", "noul" => 0.98}
    assert result["answers"]["adequacy"]["probabilities"]["escalate"] == 0.98
    assert result["usage"] == %{"input_tokens" => 100, "output_tokens" => 0}
    assert_receive {:system_one_call, "/v1/systemone", body}
    assert body["state"] == %{"answer" => "Five"}
    refute_receive {:system_one_call, _, _}
  end

  test "approved Engine metadata is requested and projected without raw fields" do
    profile =
      endpoint(
        meta: %{
          "model_id" => "actual-weights",
          "revision" => String.duplicate("a", 40),
          "queue_ms" => 3,
          "compute_ms" => 12,
          "prompt" => "never retain this"
        }
      )
      |> Map.put("return_meta", true)

    {:ok, questions} = Questions.prepare("answer", [], profile)
    assert {:ok, result} = Client.evaluate(profile, %{}, questions)
    assert result["runtime_meta"]["model_id"] == "actual-weights"
    refute Map.has_key?(result["runtime_meta"], "prompt")
    assert_receive {:system_one_call, _, body}
    assert body["options"] == %{"return_meta" => true}
  end

  test "receive budget halts oversized bodies before JSON materialization" do
    profile = endpoint(padding_bytes: 1_048_576) |> Map.put("return_meta", true)
    {:ok, questions} = Questions.prepare("answer", [], profile)

    assert {:error, %{"type" => "response_validation", "code" => "response_too_large"}} =
             Client.evaluate(profile, %{}, questions)

    assert_receive {:system_one_call, _, _}
    refute_receive {:system_one_call, _, _}
  end

  test "a declared shared resource refuses decision inference without any socket" do
    profile = endpoint([]) |> Map.put("resource_key", "resource:shared-card")
    {:ok, questions} = Questions.prepare("answer", [], profile)

    assert {:error, :physical_decision_compute_unqualified} =
             Client.evaluate(profile, %{}, questions)

    refute_receive {:system_one_call, _, _}
  end

  test "anonymous endpoints receive no ambient credential and preserve the state and rubric order" do
    previous = System.get_env("TYPESAFE_API_KEY")
    System.put_env("TYPESAFE_API_KEY", "ambient-fixture")

    on_exit(fn ->
      if previous,
        do: System.put_env("TYPESAFE_API_KEY", previous),
        else: System.delete_env("TYPESAFE_API_KEY")
    end)

    profile = endpoint(capture_wire: true)
    {:ok, questions} = Questions.prepare("answer", [], profile)
    state = %{"properties" => %{"sample" => "value"}, "propertyOrdering" => ["sample"]}

    assert {:ok, _} = Client.evaluate(profile, state, questions)
    assert_receive {:system_one_call, _, %{"state" => ^state}}
    assert_receive {:system_one_wire, bytes, []}

    assert {:ok, %Jason.OrderedObject{values: fields}} =
             Jason.decode(bytes, objects: :ordered_objects)

    assert %Jason.OrderedObject{values: questions} =
             List.keyfind(fields, "questions", 0) |> elem(1)

    assert {"adequacy", %Jason.OrderedObject{values: question}} =
             List.keyfind(questions, "adequacy", 0)

    assert {"criteria", %Jason.OrderedObject{values: criteria}} =
             List.keyfind(question, "criteria", 0)

    assert Enum.map(criteria, &elem(&1, 0)) == ~w(adequate escalate unknown)
  end

  test "TypeSafe uses the profile credential with ReqLLM" do
    System.put_env("IXWAY_TEST_TYPESAFE_CREDENTIAL", "fixture-only")
    on_exit(fn -> System.delete_env("IXWAY_TEST_TYPESAFE_CREDENTIAL") end)

    profile =
      endpoint(capture_wire: true)
      |> Map.put("provider", "typesafe")
      |> Map.put("credential", %{"env" => "IXWAY_TEST_TYPESAFE_CREDENTIAL"})

    {:ok, questions} = Questions.prepare("answer", [], profile)
    assert {:ok, result} = Client.evaluate(profile, %{"answer" => "Five"}, questions)
    assert result["answers"]["adequacy"]["choice"] == "escalate"
    assert_receive {:system_one_call, "/v1/systemone", _}
    assert_receive {:system_one_wire, _, ["Bearer fixture-only"]}
  end

  test "model substitution, malformed distributions and missing answers are refused" do
    for opts <- [
          [model: "different-model"],
          [answers: %{}],
          [
            answers: %{
              "adequacy" => %{
                "type" => "choice",
                "choice" => "escalate",
                "confidence" => 0.9,
                "probabilities" => %{"escalate" => 2}
              }
            }
          ]
        ] do
      profile = endpoint(opts)
      {:ok, questions} = Questions.prepare("answer", [], profile)
      assert {:error, _} = Client.evaluate(profile, %{}, questions)
      assert_receive {:system_one_call, _, _}
    end
  end

  test "Score keeps its ordered rubric, legend and fractional value and missing metering stays unknown" do
    answer = %{
      "type" => "score",
      "score" => 0.75,
      "confidence" => 0.8,
      "legend" => %{"0" => "poor", "1" => "good"},
      "probabilities" => %{"0" => 0.25, "1" => 0.75}
    }

    profile = endpoint(answers: %{"quality" => answer}, usage: %{})

    rubric = ["poor", %{"label" => "good", "description" => "Complete and correct"}]

    assert {:ok, questions} =
             QuestionSet.prepare(%{"quality" => %{"type" => "score", "criteria" => rubric}})

    assert {:ok, result} = Client.evaluate(profile, %{}, questions)
    assert result["answers"] == %{"quality" => answer}
    assert result["usage"] == %{"input_tokens" => nil, "output_tokens" => nil}

    assert_receive {:system_one_call, _,
                    %{"questions" => %{"quality" => %{"criteria" => ^rubric}}}}
  end

  test "a full probability distribution, exact answer IDs and valid token counts are required" do
    {:ok, questions} =
      QuestionSet.prepare(%{
        "selected" => %{"type" => "choice", "criteria" => %{"a" => "First", "b" => "Second"}}
      })

    answer = %{"type" => "choice", "choice" => "a", "confidence" => 0.8}

    for {probabilities, extra, usage} <- [
          {%{"a" => 1.0}, %{}, %{}},
          {%{"a" => 0.5, "b" => 0.25}, %{}, %{}},
          {%{"a" => 0.5, "b" => 0.5}, %{"other" => answer}, %{}},
          {%{"a" => 0.5, "b" => 0.5}, %{}, %{"input_tokens" => -1}}
        ] do
      answers = Map.put(extra, "selected", Map.put(answer, "probabilities", probabilities))
      profile = endpoint(answers: answers, usage: usage)
      assert {:error, :response_validation} = Client.evaluate(profile, %{}, questions)
      assert_receive {:system_one_call, _, _}
    end
  end

  test "an upstream error is charged at most once; error details cannot escape" do
    profile = endpoint(status: 429)
    {:ok, questions} = Questions.prepare("answer", [], profile)
    assert {:error, :api_error} = Client.evaluate(profile, %{}, questions)
    assert_receive {:system_one_call, _, _}
    refute_receive {:system_one_call, _, _}
  end

  test "a trickling endpoint cannot keep a judgment alive beyond the response budget" do
    budget_ms = 2_000
    profile = endpoint(trickle_ms: 3 * budget_ms) |> Map.put("timeout_ms", budget_ms)
    {:ok, questions} = Questions.prepare("answer", [], profile)
    evaluation = Task.async(fn -> Client.evaluate(profile, %{}, questions) end)

    # Establish that the socket is serving an active response before checking the deadline.
    assert_receive :system_one_first_chunk, 5_000
    assert {:error, :timeout} = Task.await(evaluation, 2 * budget_ms)
    assert_received {:system_one_call, _, _}
    refute_receive {:system_one_call, _, _}
  end

  test "the serialized request budget refuses oversized input before opening a socket" do
    profile = endpoint([]) |> Map.put("max_request_bytes", 1_024)
    {:ok, questions} = Questions.prepare("answer", [], profile)

    assert {:error, :request_too_large} =
             Client.evaluate(profile, %{"opening" => String.duplicate("x", 2_000)}, questions)

    refute_receive {:system_one_call, _, _}
  end

  test "missing credential refuses before opening a socket" do
    profile =
      endpoint([]) |> Map.put("credential", %{"env" => "IXWAY_TEST_NONEXISTENT_JUDGE_CREDENTIAL"})

    {:ok, questions} = Questions.prepare("answer", [], profile)
    assert {:error, :credential_unavailable} = Client.evaluate(profile, %{}, questions)
    refute_receive {:system_one_call, _, _}
  end

  defp endpoint(opts) do
    pid =
      start_supervised!(
        Supervisor.child_spec(
          {Bandit,
           plug: {Ixway.SystemOneStub, Keyword.put(opts, :owner, self())},
           port: 0,
           ip: {127, 0, 0, 1}},
          id: make_ref()
        )
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(pid)

    {:ok, profile} =
      Config.profile(%{
        "provider" => "endpoint",
        "base_url" => "http://127.0.0.1:#{port}",
        "model" => "fixture-1",
        "residency" => "local",
        "credential" => nil
      })

    profile
  end
end
