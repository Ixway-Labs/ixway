defmodule Ixway.Routing.Intelligence.CloudflareTest do
  use ExUnit.Case, async: false
  alias Ixway.Routing.Intelligence.{Client, Config, Questions}

  test "native account endpoint and cloud residency are required with explicit credential" do
    profile = configuration()
    assert {:ok, _} = Config.profile(profile)

    for edit <- [
          %{"base_url" => "https://api.cloudflare.com"},
          %{"base_url" => profile["base_url"] <> "?token=secret"},
          %{"base_url" => String.replace(profile["base_url"], "https:", "http:")},
          %{
            "base_url" => String.replace(profile["base_url"], "api.cloudflare.com", "example.com")
          },
          %{"base_url" => String.replace(profile["base_url"], "/ai", "/ai/run")},
          %{"model" => "@cf/cloudflare/clef"},
          %{"model" => "clef-preview"},
          %{"residency" => "local"},
          %{"credential" => nil}
        ] do
      assert {:error, :invalid_profile} = Config.profile(Map.merge(profile, edit))
    end

    assert {:ok, _} = Config.profile(Map.put(profile, "model", "clef-flash"))
  end

  test "both native model routes retain strict distributions, usage and provider request identity" do
    for model <- ~w(clef clef-flash) do
      profile = endpoint([]) |> Map.put("model", model)
      {:ok, questions} = Questions.prepare("answer", [], profile)
      assert {:ok, result} = Client.evaluate(profile, %{"answer" => "Five"}, questions)
      assert result["model"] == model
      assert result["request_id"] == "clef-fixture-SJC"
      assert result["answers"]["adequacy"]["probabilities"]["escalate"] == 0.98
      assert result["usage"] == %{"input_tokens" => 100, "output_tokens" => 0}
      assert_receive {:system_one_call, path, body}

      assert path ==
               "/client/v4/accounts/" <>
                 String.duplicate("a", 32) <> "/ai/run/@cf/cloudflare/" <> model

      assert body["model"] == model
      assert body["state"] == %{"answer" => "Five"}
      refute_receive {:system_one_call, _, _}
    end
  end

  test "an HTTP success cannot hide a failed envelope, missing answers or model substitution" do
    for opts <- [
          [
            envelope: %{
              "success" => false,
              "errors" => [%{"message" => "private"}],
              "result" => %{}
            }
          ],
          [
            envelope: %{
              "success" => true,
              "errors" => [%{"message" => "private"}],
              "result" => %{}
            }
          ],
          [envelope: %{"model" => "clef", "answers" => %{}}],
          [model: "clef-flash"],
          [answers: %{}],
          [
            answers: %{
              "adequacy" => %{
                "type" => "choice",
                "choice" => "escalate",
                "probabilities" => %{"escalate" => 1.0}
              }
            }
          ]
        ] do
      profile = endpoint(opts)
      {:ok, questions} = Questions.prepare("answer", [], profile)
      assert {:error, reason} = Client.evaluate(profile, %{}, questions)
      assert is_atom(reason)
      assert_receive {:system_one_call, _, _}
      refute_receive {:system_one_call, _, _}
    end
  end

  test "rate limits and redirects are not retried or followed" do
    for status <- [429, 302] do
      profile = endpoint(status: status)
      {:ok, questions} = Questions.prepare("answer", [], profile)
      assert {:error, :api_error} = Client.evaluate(profile, %{}, questions)
      assert_receive {:system_one_call, _, _}
      refute_receive {:system_one_call, _, _}
    end
  end

  test "oversized inputs and missing credentials fail before calling Workers AI" do
    profile = endpoint([])
    {:ok, questions} = Questions.prepare("answer", [], profile)

    assert {:error, _} =
             Client.evaluate(
               Map.put(profile, "max_request_bytes", 1_024),
               String.duplicate("x", 2_000),
               questions
             )

    assert {:error, :credential_unavailable} =
             Client.evaluate(
               Map.put(profile, "credential", %{"env" => "IXWAY_CLEF_MISSING_TOKEN"}),
               %{},
               questions
             )

    refute_receive {:system_one_call, _, _}
  end

  defp configuration do
    %{
      "provider" => "cloudflare",
      "base_url" =>
        "https://api.cloudflare.com/client/v4/accounts/" <> String.duplicate("a", 32) <> "/ai",
      "model" => "clef",
      "residency" => "cloud",
      "credential" => %{"env" => "IXWAY_CLEF_TEST_TOKEN"}
    }
  end

  defp endpoint(opts) do
    System.put_env("IXWAY_CLEF_TEST_TOKEN", "fixture-only")
    on_exit(fn -> System.delete_env("IXWAY_CLEF_TEST_TOKEN") end)

    pid =
      start_supervised!(
        Supervisor.child_spec(
          {Bandit,
           plug: {Ixway.SystemOneStub, Keyword.merge(opts, owner: self(), cloudflare: true)},
           port: 0,
           ip: {127, 0, 0, 1}},
          id: make_ref()
        )
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    {:ok, profile} = Config.profile(configuration())

    # Test transport only. Config refuses this override for stored/cloud profiles.
    Map.put(
      profile,
      "base_url",
      "http://127.0.0.1:#{port}/client/v4/accounts/" <> String.duplicate("a", 32) <> "/ai"
    )
  end
end
