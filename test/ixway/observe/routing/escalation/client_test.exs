defmodule Ixway.Observe.Routing.Escalation.ClientTest do
  use ExUnit.Case, async: false
  alias Ixway.Gateway.Routing.Classifier.Ask
  alias Ixway.Observe.Routing.Escalation.{Client, Verdict}
  alias Lemieux.Providers.Scripted
  @answer %{ask: %Ask{opening: "fix it", latest: "fix it"}, answer: "done", work_evidence: []}
  setup do
    original = Application.get_env(:ixway, Ixway.Gateway.Routing.Classifier)

    Application.put_env(:ixway, Ixway.Gateway.Routing.Classifier,
      gateway_url: "http://127.0.0.1:4002"
    )

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway.Routing.Classifier, original || [])
    end)

    :ok
  end

  defp opts(provider),
    do: [
      model: "claude-sonnet-4-20250514",
      prompt: %{text: "grade", revision: "prompt@1"},
      timeout_ms: 5_000,
      provider: provider
    ]

  test "the judge is a one-request Lemieux session over the bounded answer projection" do
    provider = Scripted.new([Scripted.complete(~s({"verdict":"adequate"}))])
    assert {:ok, %{verdict: "adequate"}} = Client.judge(@answer, opts(provider))
    assert [request] = Scripted.requests(provider)
    assert request.system == "grade"
    assert request.tools == []
    assert request.params[:max_tokens] == 64
    user = Enum.find(request.entries, &(&1.type == :user))
    assert user.payload["text"] =~ "<untrusted_current_answer>"
  end

  test "only the categorical vocabulary and a single optional JSON fence are accepted" do
    for verdict <- Verdict.values(), fence <- [false, true] do
      json = Jason.encode!(%{verdict: verdict})
      answer = if fence, do: "```json\n#{json}\n```", else: json

      assert {:ok, %{verdict: ^verdict}} =
               Client.judge(@answer, opts(Scripted.new([Scripted.complete(answer)])))
    end

    for answer <- [
          "adequate",
          ~s({"verdict":"pending"}),
          ~s({"verdict":"adequate","reason":"yes"}),
          ~s({"verdict":"adequate","verdict":"escalate"}),
          "prose\n```json\n{\"verdict\":\"adequate\"}\n```"
        ] do
      assert {:error, :unparseable_verdict} =
               Client.judge(@answer, opts(Scripted.new([Scripted.complete(answer)])))
    end
  end

  test "real HTTP errors retain their gateway identity" do
    pid =
      start_supervised!(
        {Bandit,
         plug: {Ixway.AgentHTTPStub, owner: self(), status: 429, request_id: "failed-judge"},
         port: 0,
         ip: {127, 0, 0, 1}}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(pid)

    Application.put_env(:ixway, Ixway.Gateway.Routing.Classifier,
      gateway_url: "http://127.0.0.1:#{port}"
    )

    # This checks the native HTTP error/identity path, including a cold provider
    # on a loaded CI runner. Deadline cancellation has its own short-budget test
    # in Agents.InferenceTest; it must not replace the 429 under test here.
    http_opts = opts(nil) |> Keyword.delete(:provider) |> Keyword.put(:timeout_ms, 30_000)

    assert {:error, {:status, 429, "failed-judge"}} =
             Client.judge(@answer, http_opts)

    assert_receive {:agent_http_request, headers, _}
    assert {"x-ixway-internal-role", "routing"} in headers
    refute_receive {:agent_http_request, _, _}
  end
end
