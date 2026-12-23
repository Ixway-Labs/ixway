defmodule Mix.Tasks.Ixway.CaptureCommandsTest do
  use Ixway.DataCase, async: false

  import ExUnit.CaptureIO

  alias Ixway.Gateway.Keys
  alias Ixway.Observe
  alias Ixway.Observe.{Derive, Envelope, RequestRecord}
  alias Mix.Tasks.Ixway.{CacheTruth, ExportFixtures, Reingest, VerifyChain}

  @session "capture-command-session"
  @prompt "A synthetic instruction that must stay private"
  @reply "Private data: this synthetic reply is also private"

  setup do
    gateway = Application.fetch_env!(:ixway, Ixway.Gateway)
    oban = Application.fetch_env!(:ixway, Oban)
    Application.put_env(:ixway, Ixway.Gateway, Keyword.put(gateway, :raw_capture, true))

    on_exit(fn ->
      Observe.sync()
      Application.put_env(:ixway, Ixway.Gateway, gateway)
      Application.put_env(:ixway, Oban, oban)
    end)

    {:ok, key, _} = Keys.create_key(%{name: "capture-command", raw_capture: true})
    %{key: key}
  end

  @tag :tmp_dir
  test "one export preserves order, timing, identity and wire formats without retaining prose", %{
    tmp_dir: dir,
    key: key
  } do
    session = Ecto.UUID.generate()
    emit(key, session, 5, true)
    emit(key, session, 10, false)
    Observe.sync()
    listing = capture_io(fn -> ExportFixtures.run(["--list"]) end)
    assert listing =~ session
    assert listing =~ "2 captures"

    output =
      capture_io(fn ->
        ExportFixtures.run(["--session", session, "--out", dir, "--name", "pair"])
      end)

    assert output =~ "2 exchange(s)"
    manifest = read_json(dir, "pair/manifest.json")
    assert manifest["redacted"]
    refute manifest["session_id"] == session

    assert [first, second] = manifest["exchanges"]
    assert first["agent_id"] == second["agent_id"]
    refute first["agent_id"] in ["agent-one", nil]
    assert first["ttft_ms"] == 25
    assert second["duration_ms"] == 100
    assert first["response_file"] == "001.response.json"
    assert [%{"text" => reply}] = read_json(dir, "pair/001.response.json")["content"]
    assert byte_size(reply) == byte_size(@reply)
    refute reply == @reply
    assert second["response_file"] == "002.response.sse"
    refute Map.has_key?(first, "chunk_timings")

    a = read_json(dir, "pair/001.request.json")
    b = read_json(dir, "pair/002.request.json")
    assert a == b
    assert [%{"role" => "user", "content" => text}] = a["messages"]
    assert byte_size(text) == byte_size(@prompt)
    refute text == @prompt

    for entry <- [first, second] do
      response = File.read!(Path.join([dir, "pair", entry["response_file"]]))
      refute response =~ @reply
    end
  end

  @tag :tmp_dir
  test "non-object and malformed bodies never fall through a redacted export", %{
    tmp_dir: dir,
    key: key
  } do
    for {body, n} <- [{Jason.encode!([@prompt]), 5}, {"incomplete " <> @prompt, 3}] do
      emit(key, @session, n, false, body)
    end

    Observe.sync()
    capture_io(fn -> ExportFixtures.run(["--out", dir, "--session", @session]) end)

    assert [text] = read_json(dir, "#{@session}/001.request.json")
    refute text == @prompt
    assert byte_size(text) == byte_size(@prompt)
    opaque = File.read!(Path.join([dir, @session, "002.request.json"]))
    assert byte_size(opaque) == byte_size("incomplete " <> @prompt)
    refute opaque =~ @prompt
  end

  @tag :tmp_dir
  test "saved files keep the protocol and lose content under protocol names", %{
    tmp_dir: dir,
    key: key
  } do
    id = "toolu_01AbCdEfGhIjKlMnOpQrStUv"
    call = %{type: "tool_use", id: id, name: "Read", input: %{name: "Synthetic Person"}}

    request = %{
      model: "fixture-model",
      messages: [
        %{role: "user", name: "Synthetic Person", content: @prompt},
        %{role: "assistant", content: [call]},
        %{role: "user", content: [%{type: "tool_result", tool_use_id: id, content: @prompt}]}
      ],
      user: %{id: "example-42", role: %{content: "synthetic nested text"}}
    }

    reply = %{type: "message", role: "assistant", content: [call], user: request.user}
    stream = "event: message\ndata: #{Jason.encode!(reply)}\n\ndata: [DONE]\n\n"

    bodies = [
      {request, Jason.encode!(reply), false},
      {[request], Jason.encode!([reply]), false},
      {request, stream, true}
    ]

    for {{request, response, stream?}, n} <- Enum.zip(bodies, [15, 10, 5]),
        do: emit(key, @session, n, stream?, Jason.encode!(request), response)

    Observe.sync()
    capture_io(fn -> ExportFixtures.run(["--session", @session, "--out", dir]) end)
    root = Path.join(dir, @session)

    for file <- File.ls!(root), file != "manifest.json" do
      saved = root |> Path.join(file) |> File.read!()
      refute saved =~ ~r/Synthetic|synthetic|example-42/, file
      refute saved =~ id, file
      for kept <- ["toolu_", "Read", "assistant"], do: assert(saved =~ kept, "#{kept} lost in #{file}")
    end

    assert %{"messages" => messages} = read_json(root, "001.request.json")
    assert [%{"messages" => ^messages}] = read_json(root, "002.request.json")
    assert Enum.map(messages, & &1["role"]) == ~w(user assistant user)
    # The same prompt twice is still the same text twice.
    assert [%{"content" => text}, _call, %{"content" => [%{"content" => text}]}] = messages

    assert root
           |> Path.join("003.response.sse")
           |> File.read!()
           |> String.ends_with?("data: [DONE]\n\n")

    note = read_json(root, "manifest.json")["note"]
    assert note =~ "names" and note =~ "review"
  end

  @tag :tmp_dir
  test "raw exports require explicit selection and warn before writing", %{tmp_dir: dir, key: key} do
    assert_raise Mix.Error, ~r/--session is required/, fn -> ExportFixtures.run([]) end

    assert_raise Mix.Error, ~r/no captures/, fn ->
      ExportFixtures.run(["--session", "absent", "--out", dir])
    end

    assert File.ls!(dir) == []
    emit(key, @session, 5, false)
    Observe.sync()

    warning =
      capture_io(:stderr, fn ->
        capture_io(fn -> ExportFixtures.run(["--session", @session, "--out", dir, "--raw"]) end)
      end)

    assert warning =~ "WITHOUT redaction"
    refute read_json(dir, "#{@session}/manifest.json")["redacted"]
    assert File.read!(Path.join([dir, @session, "001.request.json"])) =~ @prompt
    assert File.read!(Path.join([dir, @session, "001.response.json"])) =~ @reply
  end

  @tag :tmp_dir
  test "re-walking a named capture preserves the record and yields a scoped cache report", %{
    tmp_dir: dir,
    key: key
  } do
    emit(key, @session, 10, false)
    emit(key, "other-session", 5, false)
    Observe.sync()
    row = Repo.get_by!(RequestRecord, session_id: @session)
    assert :ok = Derive.perform(%Oban.Job{args: %{"request_id" => row.id}})

    output =
      capture_io(fn ->
        Reingest.run(["--request", row.id, "--reset-accretion", "--rewalk"])
      end)

    assert output =~ "re-walked 1 request(s); 0 had no usable captured body"
    assert output =~ "enqueued 1 request(s)"
    assert_enqueued(worker: Derive, args: %{request_id: row.id})
    assert :ok = Derive.perform(%Oban.Job{args: %{"request_id" => row.id}})
    path = Path.join(dir, "cache.md")
    output = capture_io(fn -> CacheTruth.run(["--markdown", path, "--sessions", "1"]) end)
    report = File.read!(path)
    assert output =~ report
    assert report =~ "Classified: 1 requests"
    assert report =~ "100.0%"
    assert report =~ "Volatile prefixes"
    assert report =~ "Would-compress"
    assert report =~ "UNPRICED"
    refute report =~ @prompt
  end

  test "verification distinguishes an empty scope from verified rows", %{key: key} do
    assert_raise Mix.Error, ~r/ISO8601/, fn -> VerifyChain.run(~w(--since yesterday)) end
    assert capture_io(fn -> VerifyChain.run(~w(--chain-id absent)) end) =~ "absent: 0 row(s)"
    since = DateTime.utc_now() |> DateTime.add(-60) |> DateTime.to_iso8601()
    emit(key, @session, 10, false)
    Observe.sync()
    output = capture_io(fn -> VerifyChain.run(["--since", since]) end)
    assert output =~ "Chains audited"
    assert output =~ "1 row(s) verified"
  end

  defp emit(key, session, seconds, stream, request \\ nil, response \\ nil) do
    start = DateTime.add(DateTime.utc_now(), -seconds, :second)
    answer = Jason.encode!(%{"content" => [%{"type" => "text", "text" => @reply}]})

    body =
      request ||
        Jason.encode!(%{model: "fixture-model", messages: [%{role: "user", content: @prompt}]})

    Observe.emit(%Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      key: key,
      status: :ok,
      http_status: 200,
      session: %{id: session, agent_id: "agent-one", parent: nil, source: "client_header"},
      stream: stream,
      request_body: body,
      response_body: response || if(stream, do: "data: #{answer}\n\n", else: answer),
      requested_model: "fixture-model",
      resolved_model: "fixture-model",
      backend_id: "fixture-backend",
      requested_at: start,
      first_byte_at: DateTime.add(start, 25, :millisecond),
      completed_at: DateTime.add(start, 100, :millisecond),
      egress_path: :passthrough
    })
  end

  defp read_json(dir, name), do: dir |> Path.join(name) |> File.read!() |> Jason.decode!()
end
