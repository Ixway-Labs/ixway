defmodule Ixway.Observe.Routing.Escalation.Answer do
  @moduledoc """
  Projects one settled request into the bounded ask and answer an escalation
  judge may read (ADR-0092).

  The request's own bytes are deliberately the boundary: its body supplies
  the ask and its response supplies the answer. No accreted thread is
  consulted, so a later message can never leak into an earlier judgment.
  Those bytes come from settlement, in memory (`Ixway.Observe.Routing.Handoff`,
  ADR-0283), or from the raw capture when that is gone.
  """

  import Ecto.Query

  alias Ixway.Gateway.Routing.Classifier.{Ask, Document, Projection}
  alias Ixway.Gateway.Routing.Escalation
  alias Ixway.Observe.{CaptureBody, RawCapture, Replay, RequestRecord}
  alias Ixway.Observe.Routing.Handoff
  alias Ixway.Repo
  alias Ixway.Security.Redact

  @max_answer_chars 8_000
  @max_capture_bytes 2_000_000
  @terminal_stop_reasons ["end_turn", "stop", "completed"]

  @type projection :: %{
          ask: Ask.t(),
          answer: String.t(),
          work_evidence: [map()],
          answer_revision: String.t(),
          input_hash: String.t(),
          request_id: String.t() | nil
        }

  @doc "The revision of the answer projection and its eligibility rules."
  @spec answer_revision() :: String.t()
  def answer_revision, do: Escalation.answer_revision()

  @doc "Projects a settled request: from the bytes settlement held, else its raw capture."
  @spec project(Ecto.UUID.t()) :: {:ok, projection()} | {:error, atom()}
  def project(request_id) when is_binary(request_id) do
    case Handoff.fetch(request_id, :answer) do
      {:ok, result} -> result
      :miss -> stored(request_id)
    end
  end

  def project(_request_id), do: {:error, :not_found}

  defp stored(request_id) do
    with {:ok, request} <- request(request_id),
         {:ok, capture} <- capture(request.id) do
      from_capture(request, capture)
    end
  end

  @doc "Pure projection used by replay tests and the durable worker."
  @spec from_capture(map() | struct(), map() | struct()) ::
          {:ok, projection()} | {:error, atom()}
  def from_capture(request, capture) do
    request_body = field(capture, :request_body)
    response_body = field(capture, :response_body)

    with :ok <- eligible_request(request),
         :ok <- capture_size(request_body, response_body),
         {:ok, parsed_body} <- decode_request(request_body),
         {:ok, ask} <- ask(parsed_body),
         {:ok, replay} <- replay(response_body, request),
         {:ok, answer} <- answer(replay) do
      {:ok, projection(ask, answer, field(request, :id), parsed_body)}
    end
  end

  defp request(request_id) do
    case Ecto.UUID.cast(request_id) do
      {:ok, id} ->
        query =
          from r in RequestRecord,
            where: r.id == ^id,
            select:
              map(r, [
                :id,
                :interrupted,
                :ingress_dialect,
                :request_class,
                :status,
                :http_status,
                :stream
              ])

        case Repo.one(query) do
          nil -> {:error, :not_found}
          request -> {:ok, request}
        end

      :error ->
        {:error, :not_found}
    end
  end

  defp capture(request_id) do
    query =
      from c in RawCapture,
        where: c.gateway_request_id == ^request_id,
        limit: 1,
        select:
          map(c, [
            :request_body,
            :request_chunks,
            :request_sha256,
            :response_body,
            :response_codec
          ])

    case Repo.one(query) do
      nil ->
        {:error, :capture_unavailable}

      capture ->
        {:ok,
         %{
           request_body: CaptureBody.request_body(capture),
           response_body: CaptureBody.response_body(capture)
         }}
    end
  end

  defp eligible_request(request) do
    cond do
      field(request, :interrupted) == true -> {:error, :interrupted}
      dialect(field(request, :ingress_dialect)) == nil -> {:error, :unsupported_dialect}
      ixway_request?(field(request, :request_class)) -> {:error, :ixway_request}
      field(request, :status) not in ["ok", "completed"] -> {:error, :incomplete_request}
      field(request, :http_status) not in 200..299 -> {:error, :http_error}
      true -> :ok
    end
  end

  defp ixway_request?("ixway_" <> _rest), do: true
  defp ixway_request?(_other), do: false

  defp capture_size(request_body, response_body)
       when is_binary(request_body) and is_binary(response_body) do
    if byte_size(request_body) <= @max_capture_bytes and
         byte_size(response_body) <= @max_capture_bytes do
      :ok
    else
      {:error, :capture_too_large}
    end
  end

  defp capture_size(_request_body, _response_body), do: {:error, :capture_unavailable}

  defp decode_request(bytes) do
    case Jason.decode(bytes) do
      {:ok, %{} = body} -> {:ok, body}
      _other -> {:error, :invalid_request}
    end
  end

  defp ask(parsed_body) do
    case Ask.from_body(parsed_body) do
      {:ok, ask} -> {:ok, ask}
      :error -> {:error, :ask_unavailable}
    end
  end

  defp replay(response_body, request) do
    opts = [stream: field(request, :stream) || false, http_status: field(request, :http_status)]

    case dialect(field(request, :ingress_dialect)) do
      :openai_chat -> Replay.OpenAIChat.response(response_body, opts)
      dialect -> Replay.response(response_body, dialect, opts)
    end
  end

  defp answer(%{blocks: blocks} = response) when is_list(blocks) do
    cond do
      Enum.any?(blocks, &match?(%{"type" => "tool_use"}, &1)) -> {:error, :tool_use}
      response.interrupted -> {:error, :interrupted}
      response.stop_reason == "tool_use" -> {:error, :tool_use}
      response.stop_reason not in @terminal_stop_reasons -> {:error, :interrupted}
      true -> answer_without_tools(blocks)
    end
  end

  defp answer_without_tools(blocks) do
    text =
      blocks
      |> Enum.filter(&match?(%{"type" => "text", "text" => text} when is_binary(text), &1))
      |> Enum.map_join("\n", & &1["text"])

    if text == "", do: {:error, :answer_unavailable}, else: bounded_answer(text)
  end

  defp projection(ask, answer, request_id, parsed_body) do
    evidence = work_evidence(parsed_body)

    judge_input = %{
      "answer" => answer,
      "latest" => ask.latest,
      "opening" => ask.opening,
      "work_evidence" => evidence
    }

    %{
      ask: ask,
      answer: answer,
      work_evidence: evidence,
      answer_revision: answer_revision(),
      input_hash: Document.revision(Jason.encode!(judge_input)),
      request_id: request_id
    }
  end

  # Recent tool results already present in this request, not later outcomes.
  # These are untrusted, possibly truncated supporting evidence, not verifier
  # labels. Keep four summaries, never tool inputs or an unbounded transcript.
  defp work_evidence(parsed_body) do
    parsed_body
    |> Projection.tool_results()
    |> Enum.take(-4)
    |> Enum.map(&evidence/1)
  end

  defp evidence(%{text: raw, is_error: is_error}) do
    text = Redact.scrub(raw)

    %{
      text: String.slice(text, 0, 1_000),
      truncated: String.length(text) > 1_000,
      is_error: is_error
    }
  end

  defp bounded_answer(text) do
    redacted = Redact.scrub(text)

    if String.length(redacted) > @max_answer_chars,
      do: {:error, :answer_too_large},
      else: {:ok, redacted}
  end

  defp dialect("anthropic"), do: :anthropic
  defp dialect("openai_chat"), do: :openai_chat
  defp dialect("responses"), do: :responses
  defp dialect(_), do: nil

  defp field(value, key) when is_map(value) do
    Map.get(value, key) || Map.get(value, Atom.to_string(key))
  end
end
