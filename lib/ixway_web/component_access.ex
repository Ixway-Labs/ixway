defmodule IxwayWeb.ComponentAccess do
  @moduledoc "Current authority on component callbacks, which bypass LiveView event hooks."

  alias Ixway.Access, as: Authority
  alias Ixway.Commands
  alias Ixway.Query.Scope
  alias IxwayWeb.AskPanel
  alias Phoenix.LiveView.Socket
  require Phoenix.LiveView

  @typedoc "The final response returned to the component's event handler."
  @type response :: {:noreply, Socket.t()} | {:reply, map(), Socket.t()}

  @typedoc "A checked handler can reply directly, request a reload or defer an effect until commit."
  @type callback ::
          (Socket.t() ->
             response()
             | {:after_command | :after_validation, Socket.t(), callback()}
             | {:after_commit, Socket.t(), (Socket.t() -> response())})

  @doc "Rechecks authority for the event and resolves deferred callbacks according to the transaction outcome."
  @spec event(module :: module(), event :: term(), socket :: Socket.t(), callback :: callback()) ::
          response()
  def event(module, event, socket, callback) do
    caller = current_caller(socket)
    action = action(module, event)

    result =
      if caller && current_delivery?(module, event, socket) && permitted?(caller, action) do
        dispatch(action, caller, socket, callback)
      else
        denied(clear_retained(module, socket), action)
      end

    complete(module, event, result)
  end

  @doc "Reload committed state after the checked command completes, with another current authority check."
  @spec after_command(socket :: Socket.t(), callback :: callback()) ::
          {:after_command, Socket.t(), callback()}
  def after_command(socket, callback) when is_function(callback, 1),
    do: {:after_command, socket, callback}

  @doc "Reload validation state after a command completes, including rollback, without chaining commands or effects."
  @spec after_validation(socket :: Socket.t(), callback :: callback()) ::
          {:after_validation, Socket.t(), callback()}
  def after_validation(socket, callback) when is_function(callback, 1),
    do: {:after_validation, socket, callback}

  @doc "Launch an external effect only after the enclosing checked command committed."
  @spec after_commit(socket :: Socket.t(), callback :: (Socket.t() -> response())) ::
          {:after_commit, Socket.t(), (Socket.t() -> response())}
  def after_commit(socket, callback) when is_function(callback, 1),
    do: {:after_commit, socket, callback}

  @doc "Start delayed work after commit and check its initiating authority again in the task."
  @spec start_async(
          socket :: Socket.t(),
          key :: term(),
          action :: atom(),
          callback :: (-> term())
        ) :: {:after_commit, Socket.t(), (Socket.t() -> response())}
  def start_async(socket, key, action, callback) when is_function(callback, 0) do
    after_commit(socket, fn current ->
      actor = Commands.actor(current_caller(current))

      current =
        Phoenix.LiveView.start_async(current, key, fn -> run_async(actor, action, callback) end)

      {:noreply, current}
    end)
  end

  @doc false
  @spec run_async(actor :: map() | nil, action :: atom(), callback :: (-> result)) ::
          result | {:error, :authority_revoked}
        when result: var
  def run_async(actor, action, callback) when is_function(callback, 0) do
    if Authority.authorize(Commands.actor_scope(actor), action) == :ok,
      do: callback.(),
      else: {:error, :authority_revoked}
  end

  defp complete(module, event, {:committed, {:after_commit, socket, callback}}) do
    caller = current_caller(socket)

    if caller && permitted?(caller, action(module, event)),
      do: callback.(socket),
      else: denied(socket)
  end

  defp complete(_module, _event, {:rolled_back, {:after_commit, socket, _callback}}),
    do: denied(socket)

  defp complete(_module, _event, {:rolled_back, {:after_command, socket, _callback}}),
    do: denied(socket)

  defp complete(module, event, {status, result}) when status in [:committed, :rolled_back],
    do: complete(module, event, result)

  defp complete(module, event, {:after_command, socket, callback}),
    do: event(module, event, socket, callback)

  defp complete(module, event, {:after_validation, socket, callback}) do
    event(module, event, socket, fn current ->
      case callback.(current) do
        {:noreply, %Phoenix.LiveView.Socket{}} = response -> response
        _ -> denied(current)
      end
    end)
  end

  defp complete(_module, _event, result), do: result

  defp clear_retained(AskPanel, socket) do
    scope = socket.assigns[:scope]

    Phoenix.Component.assign(socket,
      answer: "",
      results: %{},
      tool_calls: [],
      page_context: nil,
      asked_with: [],
      recent: [],
      context: %IxwayWeb.AskContext{},
      question_id: nil,
      question_scope: socket.assigns[:question_scope] || scope,
      scope: if(match?(%Scope{}, scope), do: Scope.refresh(scope), else: scope),
      status: :done,
      outcome: "refused",
      outcome_reason: "access_changed"
    )
  end

  defp clear_retained(_module, socket), do: socket

  defp current_caller(socket),
    do:
      Authority.current(
        socket.assigns[:current_scope] ||
          get_in(socket.assigns, [:scope, Access.key(:caller)])
      )

  defp action(AskPanel, _event), do: :query_read
  # Each component edits one Configure area (ADR-0214); one that edits none
  # stays on the union.
  defp action(IxwayWeb.ProviderManagerComponent, _event), do: :configure_gateway
  defp action(IxwayWeb.SubscriptionPoolsComponent, _event), do: :configure_gateway
  defp action(IxwayWeb.Configure.SubscriptionPoolManagerComponent, _event), do: :configure_gateway
  defp action(IxwayWeb.ExtractionDecisionsComponent, _event), do: :configure_intelligence
  defp action(IxwayWeb.SystemOneCampaignComponent, _event), do: :configure_intelligence
  # Judges are Routing › Judges; route tariffs are Model Pricing › Prices.
  defp action(IxwayWeb.SystemOneComponent, _event), do: :configure_gateway
  defp action(_module, _event), do: :operator_manage

  defp current_delivery?(AskPanel, "ask", socket) do
    scope = socket.assigns[:scope]
    is_nil(scope) or Scope.current?(scope)
  end

  defp current_delivery?(AskPanel, _event, socket) do
    question_scope = socket.assigns[:question_scope]
    is_nil(question_scope) or Scope.current?(question_scope)
  end

  defp current_delivery?(_module, _event, _socket), do: true

  defp permitted?(caller, :query_read), do: Authority.projects(caller, :query_read) != []
  defp permitted?(caller, action), do: Authority.authorize(caller, action) == :ok

  defp dispatch(:query_read, _caller, socket, callback), do: callback.(socket)

  defp dispatch(action, caller, socket, callback) do
    case Commands.run_committed(
           caller,
           &Authority.allowed?(&1, action),
           fn -> callback.(socket) end,
           fn -> denied(socket) end,
           %{action: action}
         ) do
      {:ok, result} -> {:committed, result}
      {:error, result} -> {:rolled_back, result}
    end
  end

  # Component flashes are local to their socket unless they navigate. Notify
  # the owning LiveView so a rejected save always has visible feedback.
  defp denied(socket, action \\ :operator_manage) do
    send(self(), {:component_command_refused, action})

    {:noreply,
     Phoenix.LiveView.put_flash(
       socket,
       :error,
       "This action requires current permissions and recent authentication."
     )}
  end
end
