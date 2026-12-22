defmodule Ixway.Extensions do
  @moduledoc """
  Optional, deployment-installed application composition.

  The deployment chooses one trusted module through application configuration.
  It can supervise additional services and supply components for the two named
  presentation slots. It is executable application code with the same trust as
  the release itself, never a customer setting or a tenant isolation boundary.
  Standalone installations need no extension.

  `:navigation` returns a function-component module implementing `render/1`; it
  must also render in controller pages. `:account_settings` returns a LiveComponent
  module mounted inside the existing settings LiveView. Components receive the
  current scope, not new authority: every event must recheck current permission.
  The extension plug runs inside the authenticated browser pipeline, including
  CSRF protection. Children start before the endpoint and stop after it drains.
  """

  @doc "Lists deployment services to supervise before the web endpoint."
  @callback children() :: [Supervisor.child_spec() | {module(), term()} | module()]
  @doc "Selects a deployment component for an authenticated presentation slot."
  @callback component(slot :: :account_settings | :navigation) :: module() | nil
  @doc "Supplies news audience names for the current reader."
  @callback news_segments(scope :: term()) :: [String.t()]
  @doc "Supplies the deployment's onboarding flow module."
  @callback setup_flow() :: module()
  @optional_callbacks news_segments: 1, setup_flow: 0

  @doc "The deployment's optional onboarding implementation. See `Ixway.Setup.Flow`."
  @spec setup_flow() :: module() | nil
  def setup_flow do
    extension = module()

    if extension && Code.ensure_loaded?(extension) &&
         function_exported?(extension, :setup_flow, 0),
       do: extension.setup_flow()
  end

  @doc "Initializes the deployment plug with its configured options."
  @callback init(options :: keyword()) :: term()
  @doc "Runs the deployment plug inside the authenticated browser pipeline."
  @callback call(conn :: Plug.Conn.t(), options :: term()) :: Plug.Conn.t()

  @doc "Returns the trusted extension configured by the deployment, if any."
  @spec module() :: module() | nil
  def module, do: Application.get_env(:ixway, __MODULE__, [])[:module]

  @doc "Lists the additional processes to start before the endpoint."
  @spec children() :: list()
  def children do
    case module() do
      nil -> []
      extension -> extension.children()
    end
  end

  @doc "Current audiences supplied by a trusted deployment extension, bounded before presentation."
  @spec news_segments(scope :: term()) :: [String.t()]
  def news_segments(scope) do
    extension = module()

    if extension && function_exported?(extension, :news_segments, 1) do
      extension.news_segments(scope)
      |> Enum.take(16)
      |> Enum.filter(
        &(is_binary(&1) and byte_size(&1) <= 128 and String.match?(&1, ~r/\A[a-zA-Z0-9:_-]+\z/))
      )
    else
      []
    end
  end

  @doc "Resolves a presentation slot to its configured component, or nil when absent."
  @spec component(slot :: :account_settings | :navigation) :: module() | nil
  def component(slot) when slot in [:account_settings, :navigation] do
    case module() do
      nil -> nil
      extension -> extension.component(slot)
    end
  end
end
