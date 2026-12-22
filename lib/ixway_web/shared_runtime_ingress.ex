defmodule IxwayWeb.SharedRuntimeIngress do
  @moduledoc """
  Runs a composed HTTP handler inside one verified tenant binding.

  Trusted composition code supplies the adapter, purpose and handler. The
  adapter receives the original connection as evidence and owns verification
  of transport identity, destination and current actor authority. The handler
  can read its binding through `Ixway.SharedRuntime.Context`. This boundary
  holds no database connection. Inference admission uses local projections.
  Use it only for handlers that enforce shared scope.
  """

  alias Ixway.SharedRuntime.Context
  alias IxwayWeb.MachineApi

  @typedoc "The listener's bound identity, with optional read-service admission settings."
  @type listener :: %{
          required(:adapter) => module(),
          required(:cell_id) => Ecto.UUID.t(),
          required(:boot_id) => Ecto.UUID.t(),
          optional(:key_check) => boolean(),
          optional(:max_assignments) => pos_integer()
        }

  @doc "Resolves the requested purpose and runs the handler inside the verified tenant context."
  @spec call(
          conn :: Plug.Conn.t(),
          adapter :: module(),
          purpose :: Context.purpose(),
          dispatch :: (Plug.Conn.t() -> Plug.Conn.t())
        ) :: Plug.Conn.t()
  def call(%Plug.Conn{} = conn, adapter, purpose, dispatch) when is_function(dispatch, 1) do
    with {:ok, context} <- Context.resolve(adapter, conn, purpose),
         {:ok, result} <- Context.within(adapter, context, fn -> dispatch.(conn) end) do
      result
    else
      {:error, _reason} ->
        MachineApi.reject(conn, 401, "Supply a current tenant credential.")
    end
  end

  @doc "Enter the signed purpose only on the assigned listener's cell and boot."
  @spec on_boot(
          conn :: Plug.Conn.t(),
          runtime :: listener(),
          purpose :: Context.purpose(),
          dispatch :: (Plug.Conn.t() -> Plug.Conn.t())
        ) :: Plug.Conn.t()
  def on_boot(conn, %{adapter: adapter, cell_id: cell, boot_id: boot}, purpose, dispatch) do
    call(conn, adapter, purpose, fn bound ->
      case Context.current(adapter) do
        {:ok, %Context{cell_id: ^cell, boot_id: ^boot}} -> dispatch.(bound)
        _ -> MachineApi.reject(bound, 401, "Supply a current tenant credential.")
      end
    end)
  end
end
