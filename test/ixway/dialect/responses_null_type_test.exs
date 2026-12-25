defmodule Ixway.Dialect.ResponsesNullTypeTest do
  @moduledoc """
  Some clients write out `"type": null` where others leave the key off an input
  message. Both mean the same message, so every reader of input items has to
  answer the same for both.
  """
  use ExUnit.Case, async: true

  alias Ixway.Dialect.Responses
  alias Ixway.Gateway.RequestFacts
  alias Ixway.Gateway.Routing.Classifier.{Ask, Projection}
  alias Ixway.Gateway.Routing.Stage.Signals
  alias Ixway.Observe.{Accretion, Blocks, Classify}
  alias Ixway.Observe.Extract.WorkContext

  # One conversation per role a client can send, plus one of all of them with
  # tool traffic between, replayed ids and both content shapes.
  @conversations %{
    "user" => [%{"role" => "user", "content" => "Is 391 prime?"}],
    "assistant" => [
      %{"role" => "user", "content" => "Is 391 prime?"},
      %{"id" => "msg_1", "role" => "assistant", "content" => "No, 17 x 23."},
      %{"role" => "user", "content" => "And 397?"}
    ],
    "developer" => [
      %{"role" => "developer", "content" => "Be brief."},
      %{"role" => "user", "content" => "Is 391 prime?"}
    ],
    "system" => [
      %{"role" => "system", "content" => [%{"type" => "input_text", "text" => "Be brief."}]},
      %{"role" => "user", "content" => "Is 391 prime?"}
    ],
    "compaction phrase" => [
      %{"role" => "developer", "content" => "Your task is to create a detailed summary"},
      %{"role" => "user", "content" => "This session is being continued from a previous"}
    ],
    "tool traffic" => [
      %{"role" => "developer", "content" => "<cwd>/srv/example</cwd>"},
      %{"role" => "user", "content" => [%{"type" => "input_text", "text" => "Run it."}]},
      %{
        "type" => "function_call",
        "call_id" => "call_1",
        "name" => "exec_command",
        "arguments" => ~s({"cmd":"ls"})
      },
      %{"type" => "function_call_output", "call_id" => "call_1", "output" => "a.txt"},
      %{
        "id" => "msg_2",
        "role" => "assistant",
        "content" => [%{"type" => "output_text", "text" => "One file."}]
      },
      %{"role" => "user", "content" => "Thanks."}
    ]
  }

  @readers %{
    "translation" => &Responses.parse_request/1,
    "observed sections" => &Responses.block_sections/1,
    "block hashes" => &Blocks.walk_counted/1,
    "thread messages" => &Accretion.thread_messages/1,
    "request class" => &Classify.classify/1,
    "stage signals" => &Signals.extract/1,
    "request facts" => &RequestFacts.project/1,
    "classifier turns" => &Projection.user_texts/1,
    "classifier question" => &Ask.from_body/1,
    "work context" => &WorkContext.from_body/1
  }

  defp body(items), do: %{"model" => "m", "input" => items}

  defp null_types(items), do: Enum.map(items, &Map.put_new(&1, "type", nil))

  for {conversation, items} <- @conversations, reader <- Map.keys(@readers) do
    test "#{reader}: a null type reads as no type (#{conversation})" do
      items = unquote(Macro.escape(items))
      read = Map.fetch!(readers(), unquote(reader))

      assert read.(body(null_types(items))) == read.(body(items))
    end
  end

  test "a null-typed message is read, not dropped, in every role" do
    items =
      null_types([
        %{"role" => "developer", "content" => "Be brief."},
        %{"role" => "system", "content" => "Be exact."},
        %{"role" => "user", "content" => "Is 391 prime?"},
        %{"role" => "assistant", "content" => "No."}
      ])

    assert {:ok, request} = Responses.parse_request(body(items))
    assert request.system == "Be brief.\n\nBe exact."
    assert Enum.map(request.messages, & &1["role"]) == ~w(user assistant)

    assert %{"system" => [_, _], "messages" => [_, _]} = Responses.block_sections(body(items))
    assert Projection.user_texts(body(items)) == ["Is 391 prime?"]
  end

  test "a null type with an id and no role stays an item reference" do
    items = [%{"type" => nil, "id" => "msg_1"}, %{"role" => "user", "content" => "And then?"}]

    assert [%{"content" => [%{"type" => "item_reference", "id" => "msg_1"}]}, _] =
             Responses.block_sections(body(items))["messages"]

    assert {:ok, %{messages: [%{"role" => "user"}]}} = Responses.parse_request(body(items))
    assert RequestFacts.stored_state?(body(items))
  end

  test "an item with a type of its own is not a message for having a role" do
    refute Responses.untyped_message?(%{"type" => "a_type_added_later", "role" => "user"})
    refute Responses.untyped_message?(%{"type" => nil, "role" => nil})
    refute Responses.untyped_message?(%{"type" => nil})
    refute Responses.untyped_message?("message")
  end

  defp readers, do: @readers
end
