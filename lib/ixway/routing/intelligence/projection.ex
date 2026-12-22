defmodule Ixway.Routing.Intelligence.Projection do
  @moduledoc """
  What System One's judge reads for one settled request: the bounded
  projection settlement handed over in memory (`Ixway.Observe.Routing.Handoff`,
  ADR-0283), or, when that is gone, the same projection of its stored capture.
  """
  import Ecto.Query
  alias Ixway.Gateway.Routing.SystemOne.Input
  alias Ixway.Observe.{CaptureBody, RawCapture}
  alias Ixway.Observe.Routing.Escalation.Answer
  alias Ixway.Observe.Routing.Handoff
  alias Ixway.Repo

  @doc "Projects the opening and latest asks from the handoff or retained request."
  @spec task(String.t()) :: {:ok, map()} | {:error, atom()}
  def task(id) do
    case Handoff.fetch(id, :task) do
      {:ok, {:ok, ask}} -> {:ok, %{"opening" => ask.opening, "latest" => ask.latest}}
      {:ok, _unreadable} -> {:error, :task_projection_unavailable}
      :miss -> stored_task(id)
    end
  end

  defp stored_task(id) do
    capture =
      Repo.one(
        from c in RawCapture,
          where: c.gateway_request_id == ^id,
          select: map(c, [:request_body, :request_chunks, :request_sha256, :request_bytes]),
          limit: 1
      )

    # The size bound is asked of the stored count before a chunked body is
    # reassembled, so an oversized one costs nothing.
    with %{} <- capture,
         true <- stored_bytes(capture) <= 2_097_152,
         bytes when is_binary(bytes) <- CaptureBody.request_body(capture),
         {:ok, body} when is_map(body) <- Jason.decode(bytes),
         {:ok, ask} <- Input.ask(body) do
      {:ok, %{"opening" => ask.opening, "latest" => ask.latest}}
    else
      _ -> {:error, :task_projection_unavailable}
    end
  end

  defp stored_bytes(%{request_bytes: bytes}) when is_integer(bytes), do: bytes
  defp stored_bytes(%{request_body: body}) when is_binary(body), do: byte_size(body)
  defp stored_bytes(_capture), do: 0

  @doc "Combines the source asks with the answer and work evidence for evaluation."
  @spec answer(String.t()) :: {:ok, map()} | {:error, atom()}
  def answer(id) do
    with {:ok, _task} <- task(id),
         {:ok, answer} <- Answer.project(id) do
      {:ok,
       %{
         "opening" => answer.ask.opening,
         "latest" => answer.ask.latest,
         "answer" => answer.answer,
         "work_evidence" => answer.work_evidence
       }}
    end
  end
end
