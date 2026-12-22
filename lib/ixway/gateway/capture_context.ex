defmodule Ixway.Gateway.CaptureContext do
  @moduledoc """
  Capture-intrinsic identity collected on the request path.

  The map deliberately widens the envelope's existing session slot rather
  than adding a struct field. Legacy session keys remain at the top level;
  application, work-context and trace assertions live in bounded nested maps.
  Work context is descriptive client evidence, never key/project authority;
  keeping it in immutable provenance preserves it independently of raw capture.
  """

  import Plug.Conn, only: [get_req_header: 2]

  alias Ixway.Execution.Project
  alias Ixway.Gateway.{Key, TraceContext, WorkContext}
  alias Ixway.Observe.{BoundedString, Harness}

  @assertion_headers [
    application_name: "x-ixway-application",
    environment: "x-ixway-environment",
    release: "x-ixway-release",
    workflow_name: "x-ixway-workflow",
    workflow_version: "x-ixway-workflow-version",
    conversation_id: "x-ixway-conversation-id"
  ]

  @doc "Adds bounded client assertions and trace provenance to the authenticated project's session."
  @spec build(Plug.Conn.t(), Key.t(), map()) :: map()
  def build(conn, %Key{} = key, session) when is_map(session) do
    traceparent = first_header(conn, "traceparent")
    tracestate = first_header(conn, "tracestate")

    raw_assertions =
      Map.new(@assertion_headers, fn {field, header} ->
        {field, first_header(conn, header)}
      end)

    assertions =
      Map.new(raw_assertions, fn {field, value} -> {field, bound(value)} end)

    session
    |> Map.put(:project_id, key.project_id || Project.default_id())
    |> Map.put(:assertions, assertions)
    |> Map.put(:trace, trace(traceparent, tracestate))
    |> Map.put(
      :provenance,
      provenance(raw_assertions, assertions, traceparent)
      |> Map.merge(harness(conn))
      |> Map.merge(harness_hint(conn))
      |> Map.merge(work_context(conn))
    )
  end

  defp work_context(conn) do
    case WorkContext.parse(get_req_header(conn, "x-ixway-work-context")) do
      :absent -> %{}
      {:ok, context} -> %{"work_context" => %{"source" => "client_header", "context" => context}}
      :invalid -> %{"work_context" => %{"source" => "invalid_client_header"}}
    end
  end

  defp harness_hint(conn) do
    case Harness.user_agent_hint(get_req_header(conn, "user-agent")) do
      nil -> %{}
      hint -> %{"harness_hint" => hint}
    end
  end

  # A bounded client declaration, independent of application/project identity.
  # Invalid or duplicate values never enter the ledger or reject inference.
  defp harness(conn) do
    case get_req_header(conn, "x-ixway-harness") do
      [] -> %{}
      [value] -> declared_harness(Harness.declared(value))
      _duplicate -> declared_harness(nil)
    end
  end

  defp declared_harness(nil), do: %{"harness" => %{"source" => "invalid_client_header"}}

  defp declared_harness(name),
    do: %{"harness" => %{"name" => name, "source" => "client_header"}}

  @doc "Returns trace evidence when present, including for sessions with no valid parent ID."
  @spec trace(map()) :: map() | nil
  def trace(%{trace: trace}), do: trace
  def trace(_legacy_session), do: nil

  @doc "Reads a bounded client claim, returning nil for older sessions without assertions."
  @spec assertion(map(), atom()) :: String.t() | nil
  def assertion(%{assertions: assertions}, key), do: assertions[key]
  def assertion(_legacy_session, _key), do: nil

  defp trace(traceparent, tracestate) do
    case TraceContext.parse(traceparent) do
      {:ok, trace} -> Map.put(trace, :tracestate_hash, TraceContext.tracestate_hash(tracestate))
      _absent_or_invalid -> nil
    end
  end

  defp provenance(raw_assertions, assertions, traceparent) do
    %{
      "assertions" =>
        for {field, raw} <- raw_assertions, not is_nil(raw), into: %{} do
          source = if assertions[field], do: "client_header", else: "invalid_client_header"
          {Atom.to_string(field), source}
        end,
      "traceparent" => trace_provenance(TraceContext.parse(traceparent))
    }
  end

  defp trace_provenance({:ok, _trace}), do: "client_header"
  defp trace_provenance(:absent), do: "absent"
  defp trace_provenance({:error, _reason}), do: "invalid"

  defp first_header(conn, name) do
    case get_req_header(conn, name) do
      [value | _rest] -> value
      [] -> nil
    end
  end

  @doc """
  A client-supplied string as it may be stored in a `varchar(255)` column:
  the `Ixway.Observe.BoundedString` rule, else nil. One over-long value would
  fail the whole ledger batch it rides in.
  """
  @spec bound(value :: String.t() | nil) :: String.t() | nil
  def bound(nil), do: nil
  def bound(value) when is_binary(value), do: if(BoundedString.valid?(value), do: value)
end
