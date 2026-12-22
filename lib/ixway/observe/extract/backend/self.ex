defmodule Ixway.Observe.Extract.Backend.Self do
  @moduledoc """
  The `self` labeling backend (ADR-0030): ixway as its own inference
  endpoint, dogfooding the gateway.

  A loopback `/v1/messages` call presents a per-boot, memory-only assertion
  that resolves to the operator's active `role: extraction` virtual key. The
  gateway then does everything a client's
  request gets: routing to whatever serves the configured model, settlement
  as a billed ledger row, and classification `ixway_extraction` off the key
  role, which is exactly what keeps the loop closed (ADR-0030's loop rule).
  Spend netting reads those rows.

  `id/0` is just `"self"` — the ledger row the call settled already names
  the backend and model that actually served it, with more authority than
  this client could.
  """

  @behaviour Ixway.Observe.Extract.Backend

  alias Ixway.Gateway.InternalAuth
  alias Ixway.Gateway.Routing.Classifier.Client.Loopback
  alias Ixway.Intelligence.Connections
  alias Ixway.Observe.Extract.Backend.{Anthropic, HTTP}
  alias Ixway.Observe.Extract.Prompt

  @impl true
  def id, do: "self"

  @impl true
  def label_turn(digest, authorize \\ fn -> :ok end),
    do: loopback(Prompt.instructions(), digest, authorize)

  @impl true
  def label_call(digest, authorize \\ fn -> :ok end),
    do: loopback(Prompt.call_instructions(), digest, authorize)

  @impl true
  def label_session(digest, authorize \\ fn -> :ok end),
    do: loopback(Prompt.session_instructions(), digest, authorize)

  defp loopback(instructions, digest, authorize),
    do: loopback("extraction", instructions, digest, authorize)

  @doc false
  def loopback(role, instructions, digest, authorize) do
    config = HTTP.config()
    model = config[:model]
    {url, headers} = destination(config, model, role)
    Anthropic.label(url, headers, model, instructions, digest, authorize)
  end

  defp destination(config, model, role) do
    if Connections.private?(model) do
      {Loopback.gateway_url(), InternalAuth.headers(role)}
    else
      key =
        if role == "classification", do: config[:classification_key], else: config[:gateway_key]

      remote = config[:remote_gateway_url]

      url =
        if is_binary(remote) and remote != "",
          do: String.trim_trailing(remote, "/"),
          else: loopback_url()

      {url, headers(key, role, remote)}
    end
  end

  # This node's own listener unless the operator pointed elsewhere (a
  # relocated port). Never the endpoint's public URL: behind a proxy that
  # reaches the gateway from a non-loopback peer, and `InternalAuth` accepts
  # the per-boot token only from loopback. Ask's loopback reads this, and
  # only this: `extract.gateway_url` is labeling's alone (ADR-0274).
  @doc false
  @spec loopback_url() :: String.t()
  def loopback_url do
    HTTP.config(:gateway_url) || Loopback.local_listener_url()
  end

  @doc """
  Where labeling through ixway goes: another gateway when `extract.gateway_url`
  names one, else this node. `SelfClassification` reads it too: the ladder's
  escalation is labeling.
  """
  @spec labeling_url() :: String.t()
  def labeling_url, do: HTTP.remote_gateway_url() || loopback_url()

  @doc false
  @spec auth_headers() :: [{String.t(), String.t()}]
  def auth_headers, do: headers(HTTP.config(:gateway_key), "extraction")

  @doc """
  The credential labeling presents: the gateway key when one is named, else
  this node's per-boot role assertion — but never to another gateway, which
  would refuse it, so there it presents nothing and
  `Ixway.Observe.Extract.configured_backend/0` keeps labeling off.
  """
  @spec headers(key :: String.t() | nil, role :: String.t()) :: [{String.t(), String.t()}]
  def headers(key, role), do: headers(key, role, HTTP.remote_gateway_url())

  defp headers(key, _role, _remote) when is_binary(key) and key != "", do: [{"x-ixway-key", key}]

  defp headers(_no_key, role, remote) do
    if remote in [nil, ""], do: InternalAuth.headers(role), else: []
  end
end
