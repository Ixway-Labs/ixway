defmodule Ixway.Observe.ToolAskedStoreTest do
  @moduledoc """
  What a web call asked for is written beside the use block's identity with
  capture off: its facts always, its text only where ephemeral analysis may
  read the bytes, never with a URL's secrets, and forgotten on the content
  window.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Observe
  alias Ixway.Observe.{ContentBlock, Envelope, Retention, ToolAsked}

  @url "https://alice:pw0rd@docs.example.com/guide/install?token=t0k&lang=en#setup"

  setup do
    on_exit(&Observe.sync/0)

    for {app_key, key, value} <- [
          {Ixway.Gateway, :raw_capture, false},
          {Ixway.Observe.Extract, :ephemeral, true}
        ] do
      original = Application.get_env(:ixway, app_key)
      on_exit(fn -> restore_env(app_key, original) end)
      Application.put_env(:ixway, app_key, Keyword.put(original || [], key, value))
    end

    :ok
  end

  defp restore_env(app_key, nil), do: Application.delete_env(:ixway, app_key)
  defp restore_env(app_key, original), do: Application.put_env(:ixway, app_key, original)

  defp set_ephemeral(enabled?) do
    config = Application.get_env(:ixway, Ixway.Observe.Extract, [])
    Application.put_env(:ixway, Ixway.Observe.Extract, Keyword.put(config, :ephemeral, enabled?))
  end

  defp body(id) do
    Jason.encode!(%{
      "model" => "asked-store-model",
      "max_tokens" => 16,
      "messages" => [
        %{"role" => "user", "content" => "look it up"},
        %{
          "role" => "assistant",
          "content" => [
            %{
              "type" => "tool_use",
              "id" => id <> "-search",
              "name" => "WebSearch",
              "input" => %{"query" => "beam gateway latency", "allowed_domains" => ["hexdocs.pm"]}
            },
            %{
              "type" => "tool_use",
              "id" => id <> "-fetch",
              "name" => "WebFetch",
              "input" => %{"url" => @url, "prompt" => "How is it installed?"}
            }
          ]
        },
        %{
          "role" => "user",
          "content" => [
            %{"type" => "tool_result", "tool_use_id" => id <> "-search", "content" => "ok"},
            %{"type" => "tool_result", "tool_use_id" => id <> "-fetch", "content" => "ok"}
          ]
        }
      ]
    })
  end

  defp emit(session_id, request_body, day \\ 2) do
    requested_at = DateTime.new!(Date.new!(2026, 8, day), ~T[12:00:00.000000], "Etc/UTC")

    Observe.emit(%Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: requested_at,
      completed_at: DateTime.add(requested_at, 1),
      status: :ok,
      http_status: 200,
      stream: false,
      session: %{id: session_id, agent_id: nil, parent: nil, source: "client_header"},
      request_body: request_body,
      response_body: ~s({"usage":{"input_tokens":10,"output_tokens":5}}),
      requested_model: "asked-store-model",
      resolved_model: "asked-store-model",
      backend_id: "b",
      egress_path: :passthrough
    })

    Observe.sync()
  end

  defp block(id),
    do:
      Repo.one!(
        from c in ContentBlock, where: c.tool_call_id == ^id and c.block_type == "tool_use"
      )

  test "with capture off, a search and a fetch keep what they asked for, and no secret" do
    emit("asked-store-1", body("toolu_ask_1"))

    search = block("toolu_ask_1-search")
    assert search.content_omitted

    assert %{
             "v" => 3,
             "facts" => %{"allowed_domains" => ["hexdocs.pm"]},
             "text" => %{"query" => "beam gateway latency"}
           } = search.tool_asked

    fetch = block("toolu_ask_1-fetch")

    assert fetch.tool_asked["text"] == %{
             "url" => "https://docs.example.com/guide/install?token=…&lang=…",
             "prompt" => "How is it installed?"
           }

    stored = Jason.encode!(fetch.tool_asked)
    for secret <- ~w(alice pw0rd t0k setup), do: refute(stored =~ secret)
  end

  test "without ephemeral analysis the text is withheld, then kept when a request that may sends it" do
    set_ephemeral(false)
    emit("asked-store-2", body("toolu_ask_2"))

    search = block("toolu_ask_2-search")

    assert %{"facts" => %{"allowed_domains" => ["hexdocs.pm"]}, "withheld" => true} =
             search.tool_asked

    refute Map.has_key?(search.tool_asked, "text")

    set_ephemeral(true)
    emit("asked-store-3", body("toolu_ask_2"), 3)

    assert %{"text" => %{"query" => "beam gateway latency"}} =
             block("toolu_ask_2-search").tool_asked
  end

  test "retention forgets the text on the content window and a later send does not restore it" do
    emit("asked-store-4", body("toolu_ask_4"))

    Retention.forget_content(~U[2030-01-01 00:00:00.000000Z])

    forgotten = block("toolu_ask_4-search").tool_asked
    assert forgotten["forgotten"] == true
    assert forgotten["facts"] == %{"allowed_domains" => ["hexdocs.pm"]}
    refute Map.has_key?(forgotten, "text")

    Repo.update_all(from(c in ContentBlock, where: c.hash == ^block("toolu_ask_4-search").hash),
      set: [tool_asked: Map.put(forgotten, "v", 0)]
    )

    emit("asked-store-5", body("toolu_ask_4"), 3)
    refute Map.has_key?(block("toolu_ask_4-search").tool_asked, "text")
  end

  describe "ToolAsked.column/3" do
    test "reads provider search results as hosts and a count" do
      results = %{
        "content" => [
          %{"type" => "web_search_result", "url" => "https://en.wikipedia.org/wiki/BEAM"},
          %{"type" => "web_search_result", "url" => "https://EN.wikipedia.org/wiki/Erlang"},
          %{"type" => "web_search_result", "url" => "https://hexdocs.pm/elixir"}
        ]
      }

      assert %{
               "facts" => %{
                 "result_count" => 3,
                 "result_hosts" => ["en.wikipedia.org", "hexdocs.pm"]
               }
             } =
               ToolAsked.column("web_search_tool_result", results, false)
    end

    test "a shell call and a fetch-named tool without a URL read as nothing" do
      bash = %{"name" => "Bash", "input" => %{"command" => "curl https://x.test/?k=v"}}
      assert ToolAsked.column("tool_use", bash, true) == %{"v" => 3, "facts" => %{}}

      record = %{"name" => "mcp__db__fetch", "input" => %{"id" => 7}}
      assert ToolAsked.column("tool_use", record, true) == %{"v" => 3, "facts" => %{}}
      assert ToolAsked.column("text", %{"text" => "hi"}, true) == nil
    end

    test "a spawn call keeps its type as a fact and its title, brief and tasks as text" do
      brief = "Trace the   Analyze flow.\n" <> String.duplicate("x", 900)

      call = %{
        "name" => "Agent",
        "input" => %{
          "description" => "Trace current Analyze flow",
          "subagent_type" => "Explore",
          "prompt" => brief
        }
      }

      assert %{
               "facts" => %{"subagent_type" => "Explore"},
               "text" => %{"description" => "Trace current Analyze flow", "goal" => goal}
             } = ToolAsked.column("tool_use", call, true)

      assert String.starts_with?(goal, "Trace the Analyze flow. xxx")
      assert String.length(goal) == 600

      assert %{"facts" => %{"subagent_type" => "Explore"}, "withheld" => true} =
               ToolAsked.column("tool_use", call, false)

      objective = String.duplicate("Find the slow query. ", 50)
      delegate = %{"name" => "delegate", "input" => %{"tasks" => [%{"objective" => objective}]}}

      assert %{"text" => %{"tasks" => [task]}} = ToolAsked.column("tool_use", delegate, true)
      assert String.length(task["objective"]) == 600

      assert task["objective_sha256"] ==
               :crypto.hash(:sha256, objective) |> Base.encode16(case: :lower)
    end

    test "Codex's spawn_agent is titled by its task name and keeps no ciphertext as its goal" do
      sealed = String.duplicate("gAAAAABpQz9vX1Rq-sealed_", 5)

      call = %{
        "name" => "spawn_agent",
        "input" => %{"task_name" => "read_files", "message" => sealed}
      }

      assert ToolAsked.column("tool_use", call, true) ==
               %{"v" => 3, "facts" => %{}, "text" => %{"description" => "read_files"}}

      plain = put_in(call, ["input", "message"], "Read package.json and summarize it.")

      assert %{"text" => %{"goal" => "Read package.json and summarize it."}} =
               ToolAsked.column("tool_use", plain, true)
    end

    test "OpenAI hosted search keeps its query" do
      call = %{"action" => %{"type" => "search", "query" => "otp supervision"}}

      assert %{"text" => %{"query" => "otp supervision"}} =
               ToolAsked.column("web_search_call", call, true)
    end
  end
end
