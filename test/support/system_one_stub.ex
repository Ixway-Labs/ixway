defmodule Ixway.SystemOneStub do
  @moduledoc false
  def init(opts), do: opts

  def call(conn, opts) do
    {:ok, bytes, conn} = Plug.Conn.read_body(conn)
    body = Jason.decode!(bytes)
    send(opts[:owner], {:system_one_call, conn.request_path, body})

    if opts[:capture_wire] do
      send(
        opts[:owner],
        {:system_one_wire, bytes, Plug.Conn.get_req_header(conn, "authorization")}
      )
    end

    if opts[:pause], do: Process.sleep(opts[:pause])
    result = response(body, opts)

    response =
      if opts[:cloudflare],
        do:
          Keyword.get(opts, :envelope, %{
            "success" => true,
            "errors" => [],
            "messages" => [],
            "result" => result
          }),
        else: result

    conn =
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.put_resp_header("x-request-id", "judge-fixture")
      |> Plug.Conn.put_resp_header("cf-ray", "clef-fixture-SJC")

    if duration = opts[:trickle_ms] do
      conn = Plug.Conn.send_chunked(conn, 200)
      {:ok, conn} = Plug.Conn.chunk(conn, " ")
      send(opts[:owner], :system_one_first_chunk)
      trickle(conn, Jason.encode!(response), duration)
    else
      Plug.Conn.send_resp(conn, Keyword.get(opts, :status, 200), Jason.encode!(response))
    end
  end

  # Keep each socket read active beyond the complete-response budget.
  defp trickle(conn, response, remaining_ms) when remaining_ms <= 0 do
    case Plug.Conn.chunk(conn, response) do
      {:ok, conn} -> conn
      {:error, _} -> conn
    end
  end

  defp trickle(conn, response, remaining_ms) do
    Process.sleep(25)

    case Plug.Conn.chunk(conn, " ") do
      {:ok, conn} -> trickle(conn, response, remaining_ms - 25)
      {:error, _} -> conn
    end
  end

  defp response(body, opts) do
    answers = Map.new(body["questions"], fn {id, _question} -> {id, answer(id)} end)

    %{
      "model" => Keyword.get(opts, :model, body["model"]),
      "answers" => Keyword.get(opts, :answers, answers),
      "usage" => Keyword.get(opts, :usage, %{"input_tokens" => 100, "output_tokens" => 0}),
      "meta" => opts[:meta],
      "padding" => String.duplicate("x", opts[:padding_bytes] || 0)
    }
  end

  defp answer("adequacy"),
    do: choice("escalate", %{"adequate" => 0.01, "escalate" => 0.98, "unknown" => 0.01})

  defp answer("work_kind"),
    do: choice("bounded", %{"bounded" => 0.98, "reasoning" => 0.01, "unknown" => 0.01})

  defp answer("environmental_failure"), do: %{"type" => "noul", "noul" => 0.01}
  defp answer(_), do: %{"type" => "noul", "noul" => 0.98}

  defp choice(value, probs),
    do: %{
      "type" => "choice",
      "choice" => value,
      "confidence" => probs[value],
      "probabilities" => probs
    }
end
