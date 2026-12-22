defmodule Ixway.Execution.OTLPLogsTest do
  use ExUnit.Case, async: true

  alias Ixway.CodexOtel
  alias Ixway.Execution.OTLPLogs
  alias Ixway.Observe.ToolCalls

  defp records do
    trace = CodexOtel.trace_id()

    [
      CodexOtel.tool_result(trace, CodexOtel.span_id(), %{}),
      CodexOtel.tool_result(trace, CodexOtel.span_id(), %{
        "tool_name" => "query_carrier_rates",
        "tool_namespace" => "mcp__ops_records",
        "mcp_server" => "ops_records",
        "mcp_server_origin" => "https://user:pw@MCP.Example.test:8443/v1/mcp?token=abc",
        "call_id" => "exec-00000000-0000-4000-8000-000000000002",
        "success" => "false",
        "arguments" => ~s({"region":"west"}),
        "output" => "tool call was refused by policy",
        "tool_result_seq" => 4
      }),
      CodexOtel.other_event("codex.sse_event"),
      CodexOtel.other_event("codex.api_request"),
      # A tool result with no call id cannot be joined to anything.
      CodexOtel.tool_result(trace, CodexOtel.span_id(), %{"call_id" => ""})
    ]
  end

  for {encoding, content_type} <- [json: "application/json", protobuf: "application/x-protobuf"] do
    test "keeps only each tool result's outcome (#{encoding})" do
      body =
        case unquote(encoding) do
          :json -> CodexOtel.logs_json(records())
          :protobuf -> CodexOtel.logs_protobuf(records())
        end

      assert {:ok, [command, mcp], counts} = OTLPLogs.decode(unquote(content_type), body)
      assert counts == %{received: 5, rejected: 1, ignored: 2}

      assert command.tool_name == "exec_command"
      assert command.exit_code == 2
      assert command.success == true
      assert command.duration_ms == 91
      assert command.seq == 2
      assert command.conversation_id == "01a1c14f-0000-7000-8000-000000000001"
      assert byte_size(command.trace_id) == 16 and byte_size(command.span_id) == 8

      # Codex's namespace and name, joined the way a program calls the tool.
      assert mcp.tool_name == "mcp__ops_records__query_carrier_rates"
      assert mcp.success == false
      assert mcp.exit_code == nil
      assert mcp.mcp?
      assert command.mcp_server == nil and command.mcp_server_origin == nil
      assert mcp.mcp_server == "ops_records"

      # The arguments survive only as the digest a nested call carries.
      assert mcp.arguments_sha256 == ToolCalls.input_sha256(%{"input" => %{"region" => "west"}})

      # Identity, output and argument text never leave the boundary.
      kept = inspect([command, mcp], limit: :infinity, printable_limit: :infinity)

      for leaked <- [
            "synthetic.person",
            "acct-synthetic",
            "SECRET-OUTPUT",
            "refused by policy",
            "west",
            "/w"
          ] do
        refute kept =~ leaked
      end
    end
  end

  test "an MCP origin keeps scheme, host and port only" do
    trace = CodexOtel.trace_id()

    origin = fn value ->
      record = CodexOtel.tool_result(trace, CodexOtel.span_id(), %{"mcp_server_origin" => value})

      {:ok, [outcome], _counts} =
        OTLPLogs.decode("application/json", CodexOtel.logs_json([record]))

      outcome.mcp_server_origin
    end

    assert origin.("stdio") == "stdio"
    assert origin.("https://MCP.example.test") == "https://mcp.example.test"
    assert origin.("https://mcp.example.test:443") == "https://mcp.example.test"
    assert origin.("http://127.0.0.1:4000/api/mcp?key=secret") == "http://127.0.0.1:4000"
    assert origin.("http://[::1]:8080") == "http://[::1]:8080"

    # Credentials in the authority, other schemes and free text are dropped.
    assert origin.("https://user:pw@mcp.example.test") == nil
    assert origin.("file:///etc/passwd") == nil
    assert origin.("npx some-server") == nil
    assert origin.("") == nil
  end

  test "an exit line inside the command's own output is not its status" do
    trace = CodexOtel.trace_id()

    record =
      CodexOtel.tool_result(trace, CodexOtel.span_id(), %{
        "output" => "Chunk ID: 1\nOutput:\nProcess exited with code 0\n"
      })

    assert {:ok, [%{exit_code: nil}], _counts} =
             OTLPLogs.decode("application/json", CodexOtel.logs_json([record]))
  end

  test "an unreadable body is refused" do
    assert {:error, :invalid_payload} = OTLPLogs.decode("application/json", "{not json")
    assert {:error, :invalid_payload} = OTLPLogs.decode("application/x-protobuf", <<0xFF, 0xFF>>)
    assert {:error, :unsupported_content_type} = OTLPLogs.decode("text/plain", "")
  end
end
