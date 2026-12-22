defmodule Ixway.Shape.Retrieval do
  @moduledoc """
  The retrieval channel's core: the switch, and the MCP subset behind
  `ixway_retrieve` as plain JSON-RPC over maps. `IxwayWeb.Plugs.Retrieval`
  is the HTTP around it.

  ## What it is, and what it refuses to be

  One MCP tool, `ixway_retrieve(marker)`, that returns the original bytes a
  lossy family replaced — for the virtual key that shaped them, from this
  node's `Ixway.Shape.Originals`. The model learns the tool exists because
  the operator registered the gateway as an MCP server in the client;
  ixway never injects it into a request's `tools` array (the head of the
  prompt-cache key) and never continues an upstream conversation on the
  client's behalf (ADR-0006: a hidden round is usage the ledger never
  sees). Headroom did both; ixway avoids them to keep the cache
  key stable and every round in the ledger.

  ## The switch

  `shaping.retrieval` (`IXWAY_SHAPING_RETRIEVAL`, ADR-0032). Off, the
  endpoint is not served and no lossy family can be enabled or offered;
  it is the gate, in code, that keeps lossy shaping off until the model has
  a way to redeem what was dropped. Nothing on the hot path reads it except
  `Ixway.Shape.decision/3`, once per new session.

  ## The protocol subset

  MCP Streamable HTTP in its stateless form: `initialize`,
  `notifications/initialized`, `ping`, `tools/list`, `tools/call`. No
  session id, no server-initiated stream, no batching (the 2025-06-18
  revision dropped it; a JSON array is `-32_600` here). A hit is the text
  content block the model reads; a miss or an unauthorized marker is an
  `isError` result with one line of reason — the shape the model can
  recover from by re-running its tool, whose output the client still has.
  """

  require Logger

  alias Ixway.Operator.Settings
  alias Ixway.Shape.{Marker, Originals}

  @protocol_version "2025-06-18"
  @tool "ixway_retrieve"

  @typedoc "A decoded JSON-RPC request — or whatever else the body decoded to, answered `-32600`."
  @type request :: term()

  @doc "Whether the operator has turned the channel on (`shaping.retrieval`)."
  @spec enabled?() :: boolean()
  def enabled? do
    case Settings.resolve("shaping.retrieval") do
      {:ok, %{value: true}} -> true
      _off_or_unknown -> false
    end
  end

  @doc "The tool as `tools/list` advertises it."
  @spec tool() :: map()
  def tool do
    %{
      "name" => @tool,
      "description" =>
        "Retrieve the full original content of a tool result that ixway shortened. " <>
          "Use it when a tool result carries a marker like ixr-… and you need more than " <>
          "what was kept. Returns the exact original bytes.",
      "inputSchema" => %{
        "type" => "object",
        "properties" => %{
          "marker" => %{
            "type" => "string",
            "description" => "The marker from the tool result, e.g. ixr-0123456789abcdef01234567"
          }
        },
        "required" => ["marker"]
      }
    }
  end

  @doc """
  Dispatches one decoded JSON-RPC message for `owner` (the caller's key id).

  `{:reply, map}` is the response body; `:accepted` is a notification,
  answered with an empty 202. A body that is not a JSON-RPC request object
  is `-32_600`, an unknown method `-32_601`, a call of any other tool
  `-32_602`.
  """
  @spec dispatch(request(), owner :: String.t()) :: {:reply, map()} | :accepted
  def dispatch(%{"jsonrpc" => "2.0", "method" => "notifications/" <> _} = request, _owner)
      when not is_map_key(request, "id"),
      do: :accepted

  def dispatch(%{"jsonrpc" => "2.0", "method" => method} = request, owner)
      when is_binary(method) do
    id = Map.get(request, "id")
    params = Map.get(request, "params") || %{}

    case handle(method, params, owner) do
      {:ok, result} -> {:reply, %{"jsonrpc" => "2.0", "id" => id, "result" => result}}
      {:error, code, message} -> {:reply, error(id, code, message)}
    end
  end

  def dispatch(_not_a_request, _owner),
    do: {:reply, error(nil, -32_600, "not a JSON-RPC 2.0 request")}

  defp handle("initialize", _params, _owner) do
    {:ok,
     %{
       "protocolVersion" => @protocol_version,
       "capabilities" => %{"tools" => %{}},
       "serverInfo" => %{"name" => "ixway", "version" => version()}
     }}
  end

  defp handle("ping", _params, _owner), do: {:ok, %{}}
  defp handle("tools/list", _params, _owner), do: {:ok, %{"tools" => [tool()]}}

  defp handle("tools/call", %{"name" => @tool} = params, owner) do
    marker = params |> Map.get("arguments", %{}) |> marker_argument()
    {:ok, retrieve(marker, owner)}
  end

  defp handle("tools/call", %{"name" => other}, _owner) when is_binary(other),
    do: {:error, -32_602, "unknown tool: #{other}"}

  defp handle("tools/call", _params, _owner), do: {:error, -32_602, "tools/call needs a name"}
  defp handle(method, _params, _owner), do: {:error, -32_601, "method not found: #{method}"}

  # The marker as the model passes it, which is not always the bare token:
  # the notice ends `marker ixr-…]`, and models do send exactly that
  # bracketed form. The marker is scanned out of whatever string arrives —
  # bare, bracketed, quoted, or the whole notice — and a string carrying
  # none stays a miss.
  defp marker_argument(%{"marker" => marker}) when is_binary(marker) do
    case Marker.scan(marker) do
      [first | _] -> first
      [] -> String.trim(marker)
    end
  end

  defp marker_argument(_arguments), do: nil

  @doc "The tool result for `marker` on behalf of `owner` — a text block, or an `isError` one."
  @spec retrieve(Marker.id() | nil, owner :: String.t()) :: map()
  def retrieve(marker, owner) do
    if Marker.id?(marker), do: redeem(marker, owner), else: miss(nil, owner)
  end

  # Only a well-formed marker is looked up, and so only one can fan out to the
  # cluster's peers or be quoted back. Anything else is a miss named `nil`.
  defp redeem(marker, owner) do
    case Originals.fetch(marker, owner) do
      {:ok, original} ->
        emit(:hit)
        %{"content" => [%{"type" => "text", "text" => original}], "isError" => false}

      :error ->
        miss(marker, owner)
    end
  end

  defp miss(marker, owner) do
    emit(:miss)
    # A miss is the one outcome worth a line: which marker, for whom.
    Logger.info("ixway_retrieve miss: marker=#{inspect(marker)} owner=#{owner}")

    %{
      "content" => [
        %{
          "type" => "text",
          "text" =>
            "unknown or expired marker #{inspect(marker)}: the original is no longer held " <>
              "by this gateway, or the marker is not `ixr-` plus 24 hex characters. Re-run " <>
              "the tool that produced it."
        }
      ],
      "isError" => true
    }
  end

  defp emit(outcome),
    do: :telemetry.execute([:ixway, :shape, :retrieve], %{count: 1}, %{outcome: outcome})

  defp error(id, code, message),
    do: %{"jsonrpc" => "2.0", "id" => id, "error" => %{"code" => code, "message" => message}}

  defp version do
    case :application.get_key(:ixway, :vsn) do
      {:ok, vsn} -> to_string(vsn)
      _undefined -> "dev"
    end
  end
end
