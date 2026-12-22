defmodule IxwayWeb.PricingNote do
  @moduledoc """
  How a request is priced, in one line, with a link to the page that explains
  it (`docs/configure/pricing.md`), wherever a price is set or read: Spend,
  the Route inspector and Model Pricing › Prices.

  It used to state the whole precedence in a disclosure on each surface. The
  explanation now lives once, in the guide; this keeps the one fact a reader
  of a total needs in front of them, and the table's whole ranking, which the
  old note left `amortized` out of.
  """

  use Phoenix.Component

  alias Ixway.Pricing.UndeclaredPrice

  attr :id, :string, required: true
  attr :class, :any, default: nil

  attr :policies, :map,
    default: nil,
    doc:
      "`policies/0` read with the page; a page that can change them passes it so the note re-renders"

  @doc """
  The line, and the link to how a request is priced.

  ## Examples

      <PricingNote.note id="spend-pricing-note" />

  """
  @spec note(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def note(assigns) do
    policies = assigns.policies || policies()

    assigns =
      assign(assigns,
        local: UndeclaredPrice.describe(:local, policies.local),
        subscription: UndeclaredPrice.describe(:subscription, policies.subscription)
      )

    ~H"""
    <p id={@id} class={["text-xs text-muted", @class]}>
      <span>Ixway prices each request at settlement. A missing rate leaves its cost unknown.{" "}</span>
      <span>Rates: negotiated › override › amortized › catalogue.{" "}</span>
      <span id={"#{@id}-policy"}>
        Without a declared price: local tokens are {@local}; subscription requests are {@subscription}.{" "}
      </span>
      <.link
        id={"#{@id}-docs"}
        href={Ixway.Docs.url("pricing#how-a-request-is-priced")}
        target="_blank"
        class="link"
      >How a request is priced</.link>
    </p>
    """
  end

  @doc "The pricing policies in force for requests with no declared price (ADR-0300)."
  @spec policies() :: %{local: UndeclaredPrice.policy(), subscription: UndeclaredPrice.policy()}
  def policies,
    do: %{
      local: UndeclaredPrice.policy(:local),
      subscription: UndeclaredPrice.policy(:subscription)
    }

  @doc "Where route tariffs are edited: Model Pricing › Prices."
  @spec tariffs_path() :: String.t()
  def tariffs_path, do: IxwayWeb.Configure.tab_path("pricing", "prices") <> "#route-tariffs"

  @doc "Where pricing overrides are edited: Model Pricing › Prices."
  @spec overrides_path() :: String.t()
  def overrides_path,
    do: IxwayWeb.Configure.tab_path("pricing", "prices") <> "#pricing-overrides"
end
