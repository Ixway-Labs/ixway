defmodule Ixway.Routing.Intelligence.PolicyTest do
  use ExUnit.Case, async: true
  alias Ixway.Routing.Intelligence.{Config, Policy, Questions}
  @small %{backend: "local", model: "small"}
  @large %{backend: "cloud", model: "large"}

  test "candidate independence, qualification and unknown prices preserve a full permutation" do
    evidence = %{
      "task" => %{
        "answers" => %{
          Config.target_id(@small) => %{"noul" => 0.95},
          Config.target_id(@large) => %{"noul" => 0.99},
          "work_kind" => %{"choice" => "bounded"}
        }
      }
    }

    policy = %{
      "purpose" => "task",
      "threshold" => 0.9,
      "costs" => %{Config.target_id(@small) => 1, Config.target_id(@large) => 10}
    }

    assert {:ok, [@small, @large], "candidate_adequacy"} =
             Policy.rank(evidence, [@large, @small], [], policy)

    assert {:ok, [@large, @small], _} =
             Policy.rank(evidence, [@large, @small], [], %{policy | "threshold" => 0.98})

    assert {:abstain, "no_qualified_candidate"} =
             Policy.rank(evidence, [@large, @small], [], %{policy | "threshold" => 1})

    assert {:ok, [@large, @small], _} =
             Policy.rank(evidence, [@large, @small], [], %{policy | "costs" => %{}})

    assert {:abstain, "incomplete_candidate_evidence"} =
             Policy.rank(evidence, [%{backend: "new", model: "unknown"}], [], policy)
  end

  test "answer escalation precedes task ranking and environmental failures abstain" do
    evidence = %{"answer" => %{"verdict" => "escalate"}, "task" => %{"answers" => %{}}}
    states = [%{"backend" => "cloud", "model" => "large", "capability_class" => "frontier"}]

    assert {:ok, [@large, @small], "answer_escalation"} =
             Policy.rank(evidence, [@small, @large], states, %{
               "purpose" => "combined",
               "capable" => "frontier"
             })

    response = %{
      "answers" => %{
        "adequacy" => %{"probabilities" => %{"escalate" => 0.99}},
        "environmental_failure" => %{"noul" => 0.98}
      }
    }

    assert {"unknown", "environmental_failure"} = Policy.answer(response, 0.9)
  end

  test "profiles refuse raw credentials, moving aliases, incomplete rates and missing cards" do
    for invalid <- [
          %{"credential" => "secret-value"},
          %{"model" => "jev-latest"},
          %{"rates" => %{"input" => "0.042"}},
          %{"base_url" => "https://user:secret@example.com"}
        ] do
      assert {:error, :invalid_profile} = Config.profile(invalid)
    end

    {:ok, profile} = Config.profile(%{"provider" => "typesafe"})
    assert {:error, :missing_capability_cards} = Questions.prepare("task", [@small], profile)
    refute Config.allowed?(profile, :local_only)
    assert Config.allowed?(%{profile | "residency" => "local"}, :local_only)
  end
end
