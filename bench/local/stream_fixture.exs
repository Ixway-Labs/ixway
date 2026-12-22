defmodule Ixway.LocalBench.StreamFixture do
  @moduledoc false
  def events(count, input_tokens \\ 7) do
    start = %{
      "type" => "message_start",
      "message" => %{"usage" => %{"input_tokens" => input_tokens}}
    }

    delta = %{
      "type" => "content_block_delta",
      "index" => 0,
      "delta" => %{"type" => "text_delta", "text" => "fixture"}
    }

    finish = %{
      "type" => "message_delta",
      "usage" => %{"output_tokens" => 3},
      "delta" => %{"stop_reason" => "end_turn"}
    }

    open = %{
      "type" => "content_block_start",
      "index" => 0,
      "content_block" => %{"type" => "text", "text" => ""}
    }

    close = %{"type" => "content_block_stop", "index" => 0}
    [start, open] ++ List.duplicate(delta, count) ++ [close, finish, %{"type" => "message_stop"}]
  end

  def wire(events),
    do:
      Enum.map_join(events, fn event ->
        "event: #{event["type"]}\ndata: #{Jason.encode!(event)}\n\n"
      end)
end
