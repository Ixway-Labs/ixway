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

    capture_io(fn ->
      ExportFixtures.run(["--out", dir, "--session", @session, "--name", @session])
    end)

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
    assert [name] = File.ls!(dir)
    root = Path.join(dir, name)

    for file <- File.ls!(root), file != "manifest.json" do
      saved = root |> Path.join(file) |> File.read!()
      refute saved =~ ~r/Synthetic|synthetic|example-42/, file
      refute saved =~ id, file

      for kept <- ["toolu_", "Read", "assistant"],
          do: assert(saved =~ kept, "#{kept} lost in #{file}")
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

    for kept <- ~w(property required enum const $ref model tool created created_at completed_at
                   prefixes usage paths source review),
        do: assert(note =~ kept, "the note doesn't mention #{kept}")
  end

  describe "the export directory" do
    @plain Jason.encode!(%{"content" => [%{"type" => "text", "text" => "Alex reply secret"}]})

    @tag :tmp_dir
    test "a second export into it is refused and changes nothing", %{tmp_dir: dir, key: key} do
      # A raw run names the reply after the request's `stream`, a redacted one
      # after its body, so the second would leave the first one's file behind.
      emit(key, @session, 5, true, nil, @plain)
      Observe.sync()
      args = ["--session", @session, "--out", dir, "--name", "same"]
      root = Path.join(dir, "same")
      capture_io(:stderr, fn -> capture_io(fn -> ExportFixtures.run(args ++ ["--raw"]) end) end)
      before = snapshot(root)
      assert Map.has_key?(before, "001.response.sse")

      assert_raise Mix.Error, ~r/already holds an export.*--name/s, fn ->
        ExportFixtures.run(args)
      end

      assert snapshot(root) == before

      # A run that stopped before its manifest still left bodies there.
      File.rm!(Path.join(root, "manifest.json"))
      assert_raise Mix.Error, ~r/already holds an export/, fn -> ExportFixtures.run(args) end
    end

    @tag :tmp_dir
    test "every directory is checked before anything is written", %{tmp_dir: dir, key: key} do
      for session <- ["session-a", "session-b"], do: emit(key, session, 5, false)
      Observe.sync()
      File.mkdir_p!(Path.join(dir, "session-b"))
      File.write!(Path.join(dir, "session-b/002.request.json"), "{}")
      both = ["--session", "session-a", "--session", "session-b", "--out", dir]

      capture_io(:stderr, fn ->
        assert_raise Mix.Error, ~r/already holds an export/, fn ->
          ExportFixtures.run(both ++ ["--raw"])
        end
      end)

      assert File.ls!(dir) == ["session-b"]

      assert_raise Mix.Error, ~r/--name.*one --session/, fn ->
        ExportFixtures.run(both ++ ["--name", "one"])
      end

      assert File.ls!(dir) == ["session-b"]
    end

    @tag :tmp_dir
    test "a session without captures stops the run before it writes", %{tmp_dir: dir, key: key} do
      emit(key, @session, 5, false)
      Observe.sync()

      assert_raise Mix.Error, ~r/no captures found for session absent/, fn ->
        ExportFixtures.run(["--session", @session, "--session", "absent", "--out", dir])
      end

      assert File.ls!(dir) == []
    end

    @tag :tmp_dir
    test "a raw export stays inside --out", %{tmp_dir: dir, key: key} do
      out = Path.join(dir, "x/out")

      for session <- ["../../escape", "..", ".", "a/b", "/abs", "two\nlines"] do
        emit(key, session, 5, false)
        Observe.sync()
        args = ["--session", session, "--out", out, "--raw"]
        assert_raise Mix.Error, ~r/--raw needs --name/, fn -> ExportFixtures.run(args) end
      end

      assert File.ls!(dir) == []

      capture_io(:stderr, fn ->
        capture_io(fn ->
          ExportFixtures.run(["--session", "a/b", "--out", out, "--raw", "--name", "given"])
        end)
      end)

      assert File.ls!(out) == ["given"]
    end

    @tag :tmp_dir
    test "two sessions that would share a directory are refused", %{tmp_dir: dir, key: key} do
      # Names that differ only in case are one directory on many file systems.
      for session <- ["Shared", "shared"], do: emit(key, session, 5, false)
      Observe.sync()

      assert_raise Mix.Error, ~r/same directory/, fn ->
        ExportFixtures.run(["--session", "Shared", "--session", "shared", "--out", dir, "--raw"])
      end

      assert File.ls!(dir) == []
    end

    @tag :tmp_dir
    test "a target that can't be read is refused", %{tmp_dir: dir, key: key} do
      emit(key, @session, 5, false)
      Observe.sync()
      # Not a directory, so listing it fails with something else than absence.
      File.write!(Path.join(dir, "taken"), "")

      assert_raise Mix.Error, ~r/can't be checked/, fn ->
        ExportFixtures.run(["--session", @session, "--out", dir, "--name", "taken"])
      end
    end

    @tag :tmp_dir
    test "it is named after the masked session id", %{tmp_dir: dir, key: key} do
      session = "alex.sample@example.com"
      emit(key, session, 5, false)
      Observe.sync()
      output = capture_io(fn -> ExportFixtures.run(["--session", session, "--out", dir]) end)

      assert [name] = File.ls!(dir)
      assert read_json(dir, "#{name}/manifest.json")["session_id"] == name
      refute name =~ "alex"
      refute output =~ "alex"
      assert output =~ name
    end
  end

  @tag :tmp_dir
  test "the manifest keeps the path and masks the query string", %{tmp_dir: dir, key: key} do
    emit(key, @session, 5, false, nil, nil, "/v1/messages?user=alex@example.com")
    Observe.sync()

    capture_io(fn ->
      ExportFixtures.run(["--session", @session, "--out", dir, "--name", "query"])
    end)

    assert [%{"path" => "/v1/messages?user=" <> user}] =
             read_json(dir, "query/manifest.json")["exchanges"]

    refute user =~ "alex"
  end

  @tag :tmp_dir
  test "masked type values are printed and never written", %{tmp_dir: dir, key: key} do
    request = %{
      messages: [
        %{
          role: "user",
          content: [
            %{type: "hologram"},
            %{type: "a sentence"},
            %{type: "sk_live_abcdefghijklmnop"}
          ]
        },
        %{role: "assistant", content: [%{type: "tool_use", input: %{type: "private_kind"}}]}
      ]
    }

    reply = ~s(data: {"type":"response.teleported"}\n\n)
    emit(key, @session, 5, true, Jason.encode!(request), reply)
    Observe.sync()

    output =
      capture_io(fn ->
        ExportFixtures.run(["--session", @session, "--out", dir, "--name", "types"])
      end)

    assert output =~ ~s(messages[].content[].type: "hologram")
    assert output =~ ~s(type: "response.teleported")
    assert output =~ "messages[].content[].type: 2 more"
    refute output =~ ~r/a sentence|private_kind|sk_live/

    for {file, body} <- snapshot(Path.join(dir, "types")),
        do: refute(body =~ ~r/hologram|teleported|a sentence|private_kind/, file)
  end

  @tag :tmp_dir
  test "a stream that leaves unreadable arguments is named once", %{tmp_dir: dir, key: key} do
    piece = fn index, json ->
      delta = %{type: "input_json_delta", partial_json: json}
      "data: #{Jason.encode!(%{type: "content_block_delta", index: index, delta: delta})}\n\n"
    end

    whole = piece.(0, ~s({"path":)) <> piece.(0, ~s("private.txt"}))
    emit(key, @session, 5, true, nil, whole)
    emit(key, @session, 4, true, nil, whole <> piece.(1, ~s({"path":"private)))
    Observe.sync()

    output =
      capture_io(fn ->
        ExportFixtures.run(["--session", @session, "--out", dir, "--name", "cut"])
      end)

    assert [line] = for(line <- String.split(output, "\n"), line =~ "cut-off", do: line)
    assert line =~ "002.response.sse"
    refute line =~ "001.response.sse"
    refute output =~ "private"
    for {file, body} <- snapshot(Path.join(dir, "cut")), do: refute(body =~ "private", file)
  end

  defp snapshot(root), do: Map.new(File.ls!(root), &{&1, File.read!(Path.join(root, &1))})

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

  defp emit(
         key,
         session,
         seconds,
         stream,
         request \\ nil,
         response \\ nil,
         path \\ "/v1/messages"
       ) do
    start = DateTime.add(DateTime.utc_now(), -seconds, :second)
    answer = Jason.encode!(%{"content" => [%{"type" => "text", "text" => @reply}]})

    body =
      request ||
        Jason.encode!(%{model: "fixture-model", messages: [%{role: "user", content: @prompt}]})

    Observe.emit(%Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: path,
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
