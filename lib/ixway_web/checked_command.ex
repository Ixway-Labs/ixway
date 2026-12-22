defmodule IxwayWeb.CheckedCommand do
  @moduledoc """
  Serialize browser or HTTP commands with revocation using a transaction lock.
  Context cache publications are deferred by `Ixway.Commands.after_commit/1`.
  """
  alias Ixway.{Access, Commands}
  alias IxwayWeb.ErrorEnvelope

  @doc "Executes the browser command only if the current caller still has the project permission."
  @spec run(
          caller :: Ixway.Accounts.Scope.t() | nil,
          action :: atom(),
          project :: Ecto.UUID.t() | nil,
          command :: (-> result),
          refused :: (-> denial)
        ) :: result | denial
        when result: var, denial: var
  def run(caller, action, project, command, refused) do
    Ixway.Commands.run(
      caller,
      fn current -> Access.authorize(current, action, project) == :ok end,
      command,
      refused,
      %{action: action, resource: project, project_id: project}
    )
  end

  @doc "Checks the supplied policy under the authority lock and records the command metadata."
  @spec run_policy(
          caller :: Ixway.Accounts.Scope.t() | nil,
          permitted :: (Ixway.Accounts.Scope.t() -> boolean()),
          command :: (-> result),
          refused :: (-> denial),
          metadata :: map()
        ) :: result | denial
        when result: var, denial: var
  def run_policy(caller, permitted, command, refused, metadata \\ %{action: :browser_command}) do
    Ixway.Commands.run(caller, permitted, command, refused, metadata)
  end

  @doc "Stage a controller response and send it only after the checked transaction commits."
  @spec run_http(
          conn :: Plug.Conn.t(),
          permitted :: (Ixway.Accounts.Scope.t() -> boolean()),
          command :: (Plug.Conn.t() -> Plug.Conn.t())
        ) :: Plug.Conn.t()
  def run_http(conn, permitted, command) when is_function(command, 1) do
    refused = fn staged ->
      ErrorEnvelope.reply(
        staged,
        :forbidden,
        "Your current authority cannot perform this action."
      )
    end

    result =
      Commands.run_committed(
        conn.assigns.current_scope,
        permitted,
        fn -> stage_response(conn, command) end,
        fn -> stage_response(conn, refused) end,
        %{action: :admin_http_command}
      )

    case result do
      {:ok, prepared} ->
        Plug.Conn.send_resp(prepared)

      {:error, %{status: status} = prepared} when is_integer(status) and status in 400..599 ->
        Plug.Conn.send_resp(prepared)

      {:error, _prepared} ->
        ErrorEnvelope.reply(conn, :unavailable, "The command did not commit. Reload and retry.")
    end
  end

  # Capturing before the adapter runs also defers session cookies and every
  # existing before_send callback until commit. This wrapper is deliberately
  # for complete controller responses, never a file, websocket or stream.
  defp stage_response(conn, command) do
    reference = make_ref()
    capture = fn prepared -> throw({__MODULE__, reference, prepared}) end
    staged = Plug.Conn.register_before_send(conn, capture)

    prepared =
      try do
        command.(staged)
      catch
        :throw, {__MODULE__, ^reference, prepared} -> prepared
      end

    case prepared do
      %Plug.Conn{state: :set} ->
        callbacks = Enum.reject(prepared.private[:before_send] || [], &(&1 == capture))
        Plug.Conn.put_private(prepared, :before_send, callbacks)

      _ ->
        raise ArgumentError, "checked HTTP commands require a complete response"
    end
  end
end
