defmodule Ixway.CloudAgents.Client do
  @moduledoc """
  Grok Build Cloud Agents v1. Only the fixed vendor origin receives the user
  credential. Transport failures and undocumented responses are ambiguous.
  """

  alias Ixway.CloudAgents.Progress

  @base "https://api.cursor.com"
  @test_build Mix.env() == :test
  @response_limit 1_000_000
  @run_id ~r/\Arun-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/
  @states ~w(CREATING RUNNING WAITING_FOR_BACKGROUND_WORK FINISHED ERROR CANCELLED EXPIRED)

  @doc "Validate a user credential, repository access and a named model without dispatch."
  @spec verify(key :: String.t(), repository :: String.t(), model :: String.t()) ::
          {:ok, pos_integer()} | {:error, :verification_failed}
  def verify(key, repository, model) do
    with {:ok, %{"userId" => user_id}} when is_integer(user_id) and user_id > 0 <-
           request(key, :get, "/v1/me"),
         {:ok, %{"items" => repositories}} when is_list(repositories) <-
           request(key, :get, "/v1/repositories", receive_timeout: 30_000),
         true <- Enum.any?(repositories, &match?(%{"url" => ^repository}, &1)),
         {:ok, %{"items" => models}} when is_list(models) <- request(key, :get, "/v1/models"),
         true <- Enum.any?(models, &match?(%{"id" => ^model}, &1)) do
      {:ok, user_id}
    else
      _ -> {:error, :verification_failed}
    end
  end

  @doc "Sends the approved prompt against the pinned repository revision with automatic pull requests disabled."
  @spec create(
          key :: String.t(),
          id :: Ecto.UUID.t(),
          connection :: Ixway.CloudAgents.Connection.t(),
          prompt :: String.t()
        ) :: {:ok, term()} | {:error, atom()}
  def create(key, id, connection, prompt) do
    attrs = %{
      agentId: agent_id(id),
      prompt: %{text: prompt},
      model: %{id: connection.model},
      repos: [%{url: connection.repository, startingRef: connection.starting_ref}],
      workOnCurrentBranch: false,
      autoCreatePR: false
    }

    case request(key, :post, "/v1/agents",
           json: attrs,
           pool_timeout: 1_000,
           receive_timeout: 5_000,
           request_timeout: 5_000,
           connect_options: [
             protocols: [:http1],
             timeout: 2_000,
             transport_opts: [send_timeout: 200, send_timeout_close: true]
           ]
         ) do
      {:ok, %{"agent" => %{"id" => agent}, "run" => run}} ->
        if agent == agent_id(id), do: project_run(id, run), else: {:error, :unknown}

      other ->
        other
    end
  end

  @doc "Looks up the latest provider run by the stable agent ID after an uncertain create."
  @spec reconcile(key :: String.t(), id :: Ecto.UUID.t()) ::
          {:ok, %{run_id: String.t(), remote_status: String.t()}} | {:error, atom()}
  def reconcile(key, id) do
    expected = agent_id(id)

    case request(key, :get, path(id)) do
      {:ok, %{"id" => ^expected, "latestRunId" => run_id}} -> status(key, id, run_id)
      {:error, reason} -> {:error, reason}
      _ -> {:error, :unknown}
    end
  end

  @doc "Verifies the remote run and agent identifiers before returning the provider status."
  @spec status(key :: String.t(), id :: Ecto.UUID.t(), run_id :: String.t()) ::
          {:ok, %{run_id: String.t(), remote_status: String.t()}} | {:error, atom()}
  def status(key, id, run_id) do
    with true <- run_id?(run_id),
         {:ok, %{"id" => ^run_id} = run} <- request(key, :get, path(id, run_id)) do
      project_run(id, run)
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :unknown}
    end
  end

  @doc "Requests cancellation only for a syntactically valid provider run ID."
  @spec cancel(key :: String.t(), id :: Ecto.UUID.t(), run_id :: String.t()) ::
          {:ok, term()} | {:error, atom()} | nil
  def cancel(key, id, run_id) do
    if run_id?(run_id), do: request(key, :post, path(id, run_id) <> "/cancel")
  end

  @doc """
  Resumes the status stream after the last accepted event for the specified run.

  `{:ok, nil}` means the provider had nothing to send: no content, or a JSON
  `null`. Any other success response without a status event is an `:unknown`
  error, whatever its body holds.
  """
  @spec progress(
          key :: String.t(),
          id :: Ecto.UUID.t(),
          run_id :: String.t(),
          cursor :: String.t() | nil
        ) :: {:ok, %{cursor: String.t(), status: String.t()} | nil} | {:error, atom()}
  def progress(key, id, run_id, cursor) do
    if run_id?(run_id) and Progress.cursor?(cursor) do
      headers = if cursor, do: [{"last-event-id", cursor}], else: []

      request(key, :get, path(id, run_id) <> "/stream",
        headers: [{"accept", "text/event-stream"} | headers],
        compressed: false,
        into: &Progress.collect(&1, &2, run_id, cursor),
        request_timeout: 5_000,
        receive_timeout: 5_000
      )
      |> progress_result()
    else
      {:error, :unknown}
    end
  end

  # `response/1` also decodes the JSON of the other calls, so a body that
  # carried no status event can reach here as any decoded value.
  defp progress_result({:ok, %{cursor: _, status: _}} = progress), do: progress
  defp progress_result({:ok, nil}), do: {:ok, nil}
  defp progress_result({:ok, _other}), do: {:error, :unknown}
  defp progress_result({:error, _reason} = error), do: error

  @doc "Recognizes the provider states accepted by status polling and streaming."
  @spec run_status?(status :: term()) :: boolean()
  def run_status?(status), do: status in @states

  @doc "Returns bounded result text only for a matching run and agent."
  @spec result(key :: String.t(), id :: Ecto.UUID.t(), run_id :: String.t()) ::
          {:ok, String.t()} | {:error, :result_unavailable}
  def result(key, id, run_id) do
    with true <- run_id?(run_id),
         {:ok, %{"id" => ^run_id, "result" => result} = run}
         when is_binary(result) and byte_size(result) <= 64_000 <-
           request(key, :get, path(id, run_id)),
         {:ok, _} <- project_run(id, run) do
      {:ok, result}
    else
      _ -> {:error, :result_unavailable}
    end
  end

  @doc "Returns verified token counts or nil when any required meter or evidence ID is absent."
  @spec usage(key :: String.t(), id :: Ecto.UUID.t(), run_id :: String.t()) ::
          %{String.t() => non_neg_integer()} | nil
  def usage(key, id, run_id) do
    with true <- run_id?(run_id),
         {:ok, %{"runs" => runs}} when is_list(runs) <-
           request(key, :get, path(id) <> "/usage", params: [runId: run_id]) do
      runs |> Enum.find(&match?(%{"id" => ^run_id}, &1)) |> usage_counts()
    else
      _ -> nil
    end
  end

  defp usage_counts(%{"usageUuid" => evidence, "usage" => usage})
       when is_binary(evidence) and byte_size(evidence) > 0 and is_map(usage) do
    keys = ~w(inputTokens outputTokens cacheWriteTokens cacheReadTokens totalTokens)
    counts = Map.take(usage, keys)

    if map_size(counts) == length(keys) and
         Enum.all?(counts, fn {_, value} -> is_integer(value) and value >= 0 end),
       do: counts
  end

  defp usage_counts(_), do: nil

  @doc "Builds the stable provider agent ID used for both creation and reconciliation."
  @spec agent_id(id :: Ecto.UUID.t()) :: String.t()
  def agent_id(id), do: "bc-" <> id
  defp path(id), do: "/v1/agents/" <> agent_id(id)
  defp path(id, run_id), do: path(id) <> "/runs/" <> run_id
  defp run_id?(id), do: is_binary(id) and Regex.match?(@run_id, id)

  defp project_run(id, %{"id" => run_id, "agentId" => agent, "status" => status})
       when status in @states do
    if agent == agent_id(id) and run_id?(run_id),
      do: {:ok, %{run_id: run_id, remote_status: status}},
      else: {:error, :unknown}
  end

  defp project_run(_, _), do: {:error, :unknown}

  defp request(key, method, path, options \\ []) do
    {origin, transport} = transport()
    {pool_timeout, options} = Keyword.pop(options, :pool_timeout)

    options =
      Keyword.merge(transport,
        method: method,
        url: origin <> path,
        auth: {:bearer, key},
        redirect: false,
        retry: false,
        decode_body: false,
        into: &collect/2,
        receive_timeout: 8_000,
        request_timeout: 40_000,
        connect_options: [timeout: 4_000]
      )
      |> Keyword.merge(options)

    options |> Req.new() |> put_pool_timeout(pool_timeout) |> Req.request() |> response()
  end

  # Req 0.7.5 accepts this top-level option with connect_options. Its current
  # replacement, finch: [pool_timeout: ...], cannot be used with connect_options.
  defp put_pool_timeout(request, nil), do: request

  defp put_pool_timeout(request, timeout),
    do: Req.Request.put_option(request, :pool_timeout, timeout)

  if @test_build do
    defp transport do
      :ixway |> Application.get_env(__MODULE__, []) |> Keyword.pop(:test_origin, @base)
    end
  else
    defp transport, do: {@base, []}
  end

  defp response({:ok, %{private: %{cloud_agent_overflow: true}}}), do: {:error, :unknown}
  defp response({:ok, %{status: 204}}), do: {:ok, nil}

  defp response({:ok, %{status: 200, body: %{cursor: _, status: _} = progress}}),
    do: {:ok, progress}

  defp response({:ok, %{status: 200, body: nil}}), do: {:error, :unknown}
  defp response({:ok, %{status: 404}}), do: {:error, :not_found}
  defp response({:ok, %{status: 409}}), do: {:error, :conflict}
  defp response({:ok, %{status: 410}}), do: {:error, :stream_expired}

  defp response({:ok, %{status: status}}) when status in [400, 401, 403, 422],
    do: {:error, :refused}

  defp response({:ok, %{status: status, body: body}}) when status in 200..299 do
    case body |> IO.iodata_to_binary() |> Jason.decode() do
      {:ok, parsed} -> {:ok, parsed}
      _ -> {:error, :unknown}
    end
  end

  defp response(_), do: {:error, :unknown}

  defp collect({:data, bytes}, {request, response}) do
    size = Map.get(response.private, :cloud_agent_bytes, 0) + byte_size(bytes)

    if size > @response_limit do
      {:halt, {request, Req.Response.put_private(response, :cloud_agent_overflow, true)}}
    else
      response =
        response
        |> Req.Response.put_private(:cloud_agent_bytes, size)
        |> Map.put(:body, [response.body || [], bytes])

      {:cont, {request, response}}
    end
  end
end
