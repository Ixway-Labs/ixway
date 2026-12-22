defmodule IxwayWeb.ProviderName do
  @moduledoc """
  How a provider (a backend) is named to a person: its label, with its id
  as secondary mono text, or the id alone.

  The id is the key routing profiles, prices, request history and metrics
  use, and it never changes; the label is presentation only. A ChatGPT
  connection nobody has labelled is named by its signed-in account (the
  account's own name and plan), so two subscriptions read differently before
  anyone names them. No token or secret is read.

  Both answers come from memory (`Ixway.Operator.ProviderLabel`, which core
  text reads too): the label from the gateway registry, the account from the
  Codex account snapshots. A backend that is no longer
  configured, as in an old request, is named by its id.
  """

  use Phoenix.Component

  alias Ixway.Operator.ProviderLabel

  @doc "The person-facing name of backend `id`, or nil when only the id names it."
  @spec label(id :: String.t() | nil) :: String.t() | nil
  defdelegate label(id), to: ProviderLabel

  @doc """
  The name as one line of plain text, for a `<option>`, a `title` or a
  search index: "label · id", or the id.
  """
  @spec text(id :: String.t() | nil) :: String.t()
  defdelegate text(id), to: ProviderLabel

  @doc "Whether `query` (already downcased) matches backend `id` or its name."
  @spec matches?(id :: String.t() | nil, query :: String.t()) :: boolean()
  def matches?(id, query), do: String.contains?(String.downcase(text(id)), query)

  @doc """
  The provider's name: its label, then its id in small mono text, or the id
  alone in mono. Give it `class` for the outer span.

  The label is resolved here unless given. A row that can be relabelled while
  the page is open passes `label` (from `label/1`) so change tracking sees it.
  """
  attr :backend, :string, required: true, doc: "the backend id"
  attr :label, :any, default: :resolve, doc: "the label from `label/1`, or `:resolve`"
  attr :id, :string, default: nil, doc: "a DOM id for the outer span"
  attr :class, :any, default: nil

  @spec name(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def name(assigns) do
    assigns =
      if assigns.label == :resolve,
        do: assign(assigns, :label, label(assigns.backend)),
        else: assigns

    ~H"""
    <span id={@id} class={@class} data-provider={@backend}>
      <%= if @label do %>
        <span class="font-sans" data-provider-label>{@label}</span>
        <span class="break-all font-mono text-xs text-muted">{@backend}</span>
      <% else %>
        <span class="break-all font-mono">{@backend}</span>
      <% end %>
    </span>
    """
  end
end
