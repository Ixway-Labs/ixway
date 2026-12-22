defmodule IxwayWeb.SubscriptionController do
  @moduledoc "Administrative reads and identity-bound quota observations for subscriptions."

  use IxwayWeb, :controller

  alias IxwayWeb.CheckedCommand
  alias IxwayWeb.Plugs.AdminAuth

  @spec action(conn :: Plug.Conn.t(), opts :: keyword()) :: Plug.Conn.t()
  def action(conn, _opts) do
    CheckedCommand.run_http(
      conn,
      &AdminAuth.permitted_route?(conn, &1),
      fn staged -> apply(__MODULE__, action_name(conn), [staged, conn.params]) end
    )
  end

  alias Ixway.Subscriptions
  alias IxwayWeb.ErrorEnvelope

  @doc "Lists subscriptions and their current quota state."
  @spec index(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def index(conn, _), do: json(conn, %{data: Subscriptions.list()})

  @doc "Records a quota observation for the specified subscription identity."
  @spec observe(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def observe(conn, %{"id" => id, "identity" => identity, "observation" => body})
      when is_binary(identity) do
    case Subscriptions.observe(id, body, identity) do
      {:ok, quota} ->
        json(conn, %{data: quota})

      {:error, _} ->
        ErrorEnvelope.reply(
          conn,
          :invalid_or_stale_observation,
          "The observation was refused: the subscription is unknown, the identity does not " <>
            "match its current credential, or the observation is malformed. Read the " <>
            "allowance again and send a fresh observation."
        )
    end
  end

  def observe(conn, _),
    do:
      ErrorEnvelope.reply(
        conn,
        :identity_and_observation_required,
        "Send identity (the credential-bound observation identity from the allowance) and " <>
          "an observation object."
      )
end
