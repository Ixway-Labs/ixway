defmodule Ixway.Setup.Flow do
  @moduledoc """
  Onboarding supplied by a trusted deployment through `Ixway.Extensions.setup_flow/0`.
  The module also implements a LiveComponent mounted at Settings › Setup with
  `current_scope`. It owns its wizard, event handling and permission checks.
  Without an extension, the self-hosted flow runs.

  Welcome runs on first login. Progress runs after mount for readers admitted to
  Setup. Steps and app-local destinations must be scoped to that reader. A nil
  step link displays plain text. An empty list suppresses the notification.
  `complete?` describes the entire setup, independently of the early checklist.
  The MCP callback runs after the tool's usual admission checks and returns the
  public setup_status response, including its legacy path alias.
  """

  alias Ixway.Accounts.Scope
  alias Ixway.MCP.Context

  @type direction :: %{
          title: String.t(),
          detail: String.t(),
          action: String.t(),
          path: String.t()
        }
  @type step :: %{
          id: atom() | String.t(),
          label: String.t(),
          state: :done | :next | :todo,
          note: String.t() | nil,
          link: String.t() | nil
        }
  @type progress :: %{
          title: String.t(),
          steps: [step()],
          next: direction(),
          complete?: boolean()
        }

  @callback welcome(scope :: Scope.t()) :: direction()
  @callback progress(scope :: Scope.t()) :: progress()
  @callback setup_status(context :: Context.t()) :: {:ok, map()} | {:error, String.t()}
end
