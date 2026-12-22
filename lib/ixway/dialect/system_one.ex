defmodule Ixway.Dialect.SystemOne do
  @moduledoc "Settlement-only typed decision dialect. It does not expose a public proxy route."
  @behaviour Ixway.Dialect
  @impl true
  def upstream_path(_kind), do: "/v1/systemone"
  @impl true
  def parse_request(_body), do: {:error, :internal_service_only}
  @impl true
  def error_body(_kind, _message, _id), do: {400, %{"error" => "internal_service_only"}}
  @impl true
  def extract_usage(_stream, _status, _body), do: {nil, nil}
  @impl true
  def extract_usage_from_events(_status, _events), do: {nil, nil}
end
