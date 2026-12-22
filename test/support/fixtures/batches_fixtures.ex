defmodule Ixway.BatchesFixtures do
  @moduledoc false
  alias Ixway.Accounts.{AccessGrant, Scope}
  alias Ixway.{Batches, Execution, Repo}
  alias Ixway.Gateway.Keys

  def project_fixture(name) do
    {:ok, project} =
      Execution.create_project(%{slug: "queue-#{Ecto.UUID.generate()}", name: name})

    project
  end

  def grant_fixture(user, project, role, attrs \\ %{}) do
    Repo.insert!(
      struct(
        AccessGrant,
        Map.merge(%{user_id: user.id, project_id: project.id, role: role}, attrs)
      )
    )
  end

  def personal_key_fixture(user, project) do
    {:ok, key, token} =
      Keys.create_key(Scope.for_user(user), %{
        name: "#{project.name} personal #{System.unique_integer([:positive])}",
        project_id: project.id
      })

    {key, token}
  end

  def batch_fixture({key, token}, name, extra \\ %{}) do
    {:ok, batch} =
      Batches.submit(
        key,
        token,
        Map.merge(
          %{
            "name" => name,
            "idempotency_key" => Ecto.UUID.generate(),
            "requests" => [
              %{
                "custom_id" => "#{name}-request",
                "path" => "/v1/messages",
                "body" => %{
                  "model" => "local-model",
                  "max_tokens" => 10,
                  "messages" => [%{"role" => "user", "content" => "PRIVATE-QUEUE-PROMPT"}]
                }
              }
            ]
          },
          extra
        )
      )

    batch
  end
end
