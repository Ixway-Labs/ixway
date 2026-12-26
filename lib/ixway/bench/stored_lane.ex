defmodule Ixway.Bench.StoredLane do
  @moduledoc """
  The fixture of the `stored_*` lane of `mix bench.overhead`: a Responses
  stream that continues stored state, so each request pays for the ownership
  lookup before dispatch and the ownership write when its relay ends
  (`Ixway.Gateway.StoredResponses`).

  The request names one parent response and fifty items, all recorded for the
  bench key's project, so every reference is looked up and none is refused.
  Each reply has an id of its own, so every write is a new row. Item ids are
  written by settlement, which the bench detaches with the rest of the
  observation plane.

  `evidence/0` is what the lane prints: a lane whose requests recorded
  nothing would fill the table with numbers for ordinary relaying.
  """

  alias Ixway.Gateway.{Key, StoredResponses}

  @model "gpt-bench-stored"
  @parent "resp_bench_parent"
  @items for n <- 1..50, do: "msg_bench_#{n}"

  @doc "The backend that serves the lane: native Responses, on a credential Ixway holds."
  @spec backend(stub_url :: String.t()) :: map()
  def backend(stub_url),
    do: %{
      id: "bench-responses",
      dialect: :responses,
      engine: :ollama,
      base_url: stub_url,
      auth: {:bearer, "bench-stub-credential"},
      models: [@model],
      priority: 10
    }

  @doc "Records what the lane's request names, as created by the bench key's project."
  @spec arm(key :: Key.t()) :: :ok
  def arm(key) do
    StoredResponses.reset()
    StoredResponses.put([@parent | @items], StoredResponses.owner(key), DateTime.utc_now())
  end

  @doc "The request every arm of the lane sends."
  @spec body() :: binary()
  def body do
    Jason.encode!(%{
      "model" => @model,
      "stream" => true,
      "store" => true,
      "previous_response_id" => @parent,
      "input" =>
        Enum.map(@items, &%{"type" => "item_reference", "id" => &1}) ++
          [%{"role" => "user", "content" => "bench"}]
    })
  end

  @doc "How many ids the request names, and how many replies have been recorded since `arm/1`."
  @spec evidence() :: %{references: pos_integer(), recorded: integer()}
  def evidence do
    references = length(@items) + 1
    %{references: references, recorded: StoredResponses.size() - references}
  end

  @doc """
  One reply's chunk writes, under a new response id. There are as many as the
  passthrough stream has, so per-chunk figures divide by the same count.
  """
  @spec chunks() :: [String.t()]
  def chunks do
    id = "resp_bench_#{System.unique_integer([:positive])}"
    created = ~s({"id":"#{id}","object":"response","status":"in_progress","output":[]})

    deltas =
      for n <- 1..200,
          do: event("response.output_text.delta", ~s("item_id":"msg_reply","delta":"chunk #{n} "))

    [event("response.created", ~s("response":#{created}))] ++
      deltas ++
      [
        event(
          "response.completed",
          ~s("response":{"id":"#{id}","object":"response","status":"completed","output":[],) <>
            ~s("usage":{"input_tokens":100,"output_tokens":200,"total_tokens":300}})
        )
      ]
  end

  defp event(type, fields), do: ~s(event: #{type}\ndata: {"type":"#{type}",#{fields}}\n\n)
end
