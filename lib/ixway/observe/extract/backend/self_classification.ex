defmodule Ixway.Observe.Extract.Backend.SelfClassification do
  @moduledoc """
  `Backend.Self`'s sibling for the classification ladder's escalations: the same
  loopback through the gateway's own front door, presenting a
  `role: classification` key instead of the extraction one.

  The separate key is the whole point. ADR-0030's mechanism — new purposes
  get new role values, not new detection heuristics — is what lets the
  ledger distinguish "the labeler ran" from "the ladder escalated": rows
  settle as `ixway_classification`, netted beside extraction in the savings
  statement but countable on their own, which is how an operator sees what
  the ladder's local rung is saving them.

  URL and credential resolution are delegated to `Self.labeling_url/0` and
  `Self.headers/2` so the `IxwayWeb.Endpoint` fallback stays inside the one
  module `.reach.exs` names as the loopback layer, and so another gateway
  named by `extract.gateway_url` is used here too (ADR-0274).
  """

  @behaviour Ixway.Observe.Extract.Backend

  alias Ixway.Observe.Extract.Backend.{HTTP, Self}
  alias Ixway.Observe.Extract.Prompt

  @impl true
  def id, do: "self_classification"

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
    do: Self.loopback("classification", instructions, digest, authorize)

  @doc false
  @spec auth_headers() :: [{String.t(), String.t()}]
  def auth_headers, do: Self.headers(HTTP.config(:classification_key), "classification")
end
