defmodule Ixway.EfficiencyFixtures do
  @moduledoc """
  Paired replay traffic through real block storage, prefix inheritance and
  derivation. `tools:` supplies tool definitions on every request.
  """
  alias Ixway.{Execution, Repo}
  alias Ixway.Gateway.Keys
  alias Ixway.Observe.{Blocks, CaptureBody, Derive}
  alias Ixway.Observe.Blocks.Store

  def seed(opts \\ []) do
    {:ok, project} =
      if opts[:project],
        do: {:ok, opts[:project]},
        else: Execution.create_project(%{name: "Efficiency", slug: "eff-#{Ecto.UUID.generate()}"})

    attrs = %{name: "Efficiency #{Ecto.UUID.generate()}", project_id: project.id}

    {:ok, key, _} =
      case {opts[:key], opts[:caller]} do
        {key, _} when not is_nil(key) -> {:ok, key, nil}
        {nil, nil} -> Keys.create_key(attrs)
        {nil, caller} -> Keys.create_key(caller, attrs)
      end

    now = Keyword.get(opts, :since, DateTime.utc_now() |> DateTime.add(-60))
    tool = Keyword.get(opts, :tool, "read")
    text = Keyword.get(opts, :text, String.duplicate("Required reference material. ", 800))
    count = Keyword.get(opts, :requests, 4)
    session = Ecto.UUID.generate()
    tools = Keyword.get(opts, :tools, [])

    ids =
      for i <- 1..count do
        id = Ecto.UUID.generate()
        at = DateTime.add(now, i)

        messages =
          [
            %{"role" => "user", "content" => "Use this reference to complete the task."},
            %{
              "role" => "assistant",
              "content" => [
                %{
                  "type" => "tool_use",
                  "id" => "reference-#{session}",
                  "name" => tool,
                  "input" => %{"path" => "reference.txt"}
                }
              ]
            },
            %{
              "role" => "user",
              "content" => [
                %{
                  "type" => "tool_result",
                  "tool_use_id" => "reference-#{session}",
                  "content" => text
                }
              ]
            }
          ] ++ for(n <- 1..i, do: %{"role" => "user", "content" => "Continue step #{n}"})

        payload =
          if tools == [],
            do: %{"messages" => messages},
            else: %{"messages" => messages, "tools" => tools}

        insert_request(id, payload, project, key, session, at, i, opts)
        id
      end

    %{project: project, key: key, ids: ids, since: now, until: DateTime.add(now, count + 1)}
  end

  @doc """
  One agent thread of tool attempts. `attempts` is a list of
  `%{tool:, input:, error:, result:}`; request N carries attempts 1..N.
  """
  def seed_attempts(opts) do
    {:ok, project} =
      if opts[:project],
        do: {:ok, opts[:project]},
        else: Execution.create_project(%{name: "Retry", slug: "retry-#{Ecto.UUID.generate()}"})

    {:ok, key, _} =
      case opts[:key] do
        nil ->
          Keys.create_key(opts[:caller], %{
            name: "Retry #{Ecto.UUID.generate()}",
            project_id: project.id
          })

        key ->
          {:ok, key, nil}
      end

    now = Keyword.get(opts, :since, DateTime.utc_now() |> DateTime.add(-60))
    session = Keyword.get(opts, :session, Ecto.UUID.generate())
    attempts = Keyword.fetch!(opts, :attempts)

    ids =
      for i <- 1..length(attempts) do
        id = Ecto.UUID.generate()
        at = DateTime.add(now, i)

        turns =
          attempts
          |> Enum.take(i)
          |> Enum.with_index(1)
          |> Enum.flat_map(fn {attempt, n} ->
            call = "attempt-#{session}-#{n}"

            [
              %{
                "role" => "assistant",
                "content" => [
                  %{
                    "type" => "tool_use",
                    "id" => call,
                    "name" => attempt.tool,
                    "input" => attempt.input
                  }
                ]
              },
              %{
                "role" => "user",
                "content" => [
                  %{
                    "type" => "tool_result",
                    "tool_use_id" => call,
                    "is_error" => attempt.error,
                    "content" => attempt.result
                  }
                ]
              }
            ]
          end)

        messages = [%{"role" => "user", "content" => "Run the build."} | turns]
        insert_request(id, %{"messages" => messages}, project, key, session, at, i, opts)
        id
      end

    %{
      project: project,
      key: key,
      ids: ids,
      since: now,
      until: DateTime.add(now, length(attempts) + 1)
    }
  end

  @doc """
  One Codex thread of Responses requests. `items` maps the request number to
  that request's `input` items, so request N can replay 1..N's history.
  """
  def seed_responses(opts) do
    {:ok, project} =
      if opts[:project],
        do: {:ok, opts[:project]},
        else: Execution.create_project(%{name: "Codex", slug: "codex-#{Ecto.UUID.generate()}"})

    {:ok, key, _} =
      Keys.create_key(opts[:caller], %{
        name: "Codex #{Ecto.UUID.generate()}",
        project_id: project.id
      })

    now = DateTime.utc_now() |> DateTime.add(-60)
    session = Ecto.UUID.generate()
    count = Keyword.fetch!(opts, :requests)
    items = Keyword.fetch!(opts, :items)

    ids =
      for i <- 1..count do
        id = Ecto.UUID.generate()
        payload = %{"model" => "gpt-test", "input" => items.(i)}
        opts = Keyword.put_new(opts, :ingress_dialect, "responses")
        insert_request(id, payload, project, key, session, DateTime.add(now, i), i, opts)
        id
      end

    %{project: project, key: key, ids: ids, since: now, until: DateTime.add(now, count + 1)}
  end

  defp insert_request(id, payload, project, key, session, at, i, opts) do
    {blocks, count} = Blocks.walk_counted(payload)

    row =
      Map.merge(Store.request_fields(blocks), %{
        id: Ecto.UUID.dump!(id),
        project_id: Ecto.UUID.dump!(project.id),
        virtual_key_id: Ecto.UUID.dump!(key.id),
        requested_at: at,
        session_id: session,
        session_source: "client_header",
        request_class: "main",
        in_thread: true,
        ingress_dialect: Keyword.get(opts, :ingress_dialect, "anthropic"),
        egress_path: "passthrough",
        status: "ok",
        unpriced: true,
        policy_source: "test",
        idempotency_key: :crypto.hash(:sha256, id),
        chain_id: session,
        chain_seq: i,
        row_hash: :crypto.hash(:sha256, id),
        hash_version: 1,
        inserted_at: at
      })

    Repo.insert_all("gateway_requests", [row])

    Store.put_batch(
      [
        {id, blocks, Keyword.get(opts, :capture, true), :input,
         %{key_id: key.id, requested_at: at, message_count: count}}
      ],
      fresh: true
    )

    if Keyword.get(opts, :capture, true) do
      body = Jason.encode!(payload)
      chunks = CaptureBody.chunks(body)
      {:ok, _} = CaptureBody.put_chunks(chunks, DateTime.to_date(at))

      Repo.insert_all("raw_captures", [
        %{
          id: Ecto.UUID.bingenerate(),
          gateway_request_id: Ecto.UUID.dump!(id),
          method: "POST",
          path: "/v1/messages",
          request_chunks: Enum.map(chunks, &elem(&1, 0)),
          request_bytes: byte_size(body),
          request_sha256: :crypto.hash(:sha256, body),
          chunk_timings: [],
          inserted_at: at
        }
      ])
    end

    :ok = Derive.perform(%Oban.Job{args: %{"request_id" => id}})
  end

  @doc "A tool definition of roughly `bytes` stored bytes."
  def tool_definition(name, bytes \\ 6000, variant \\ "") do
    %{
      "name" => name,
      "description" =>
        String.duplicate("Explains when to call #{name}. ", div(bytes, 28)) <> variant,
      "input_schema" => %{
        "type" => "object",
        "properties" => %{"path" => %{"type" => "string"}},
        "required" => ["path"]
      }
    }
  end
end
