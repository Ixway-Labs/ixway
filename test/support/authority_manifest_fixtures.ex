defmodule Ixway.AuthorityManifestFixtures do
  @moduledoc false
  alias Ixway.Accounts.{ExternalIdentity, User}
  alias Ixway.AuthorityFixtures
  alias Ixway.Management.AuthorityManifest
  alias Ixway.Repo

  def population(count) do
    now = DateTime.utc_now(:second)

    users =
      for _ <- 1..count do
        id = Ecto.UUID.generate()

        %{
          id: id,
          email: id <> "@example.invalid",
          identity_source: "external",
          status: "active",
          role: "member",
          inserted_at: now,
          updated_at: now
        }
      end

    bindings =
      Enum.map(users, fn user ->
        %{
          id: Ecto.UUID.generate(),
          user_id: user.id,
          directory_id: Ecto.UUID.generate(),
          issuer: "https://identity.example.invalid",
          client_id: "installation-a",
          subject: Ecto.UUID.generate(),
          revision: 1,
          status: "active",
          inserted_at: now,
          updated_at: now
        }
      end)

    {^count, nil} = Repo.insert_all(User, users)
    {^count, nil} = Repo.insert_all(ExternalIdentity, bindings)
    {users, bindings}
  end

  def pages(fixture, entries, revision \\ 2) do
    chunks = if entries == [], do: [[]], else: Enum.chunk_every(entries, 64)

    context = %{
      "installation_id" => fixture.id,
      "authority_epoch" => 1,
      "placement_generation" => 1,
      "revision" => revision,
      "page_count" => length(chunks)
    }

    hash = AuthorityManifest.digest(context, entries)

    pages =
      Enum.with_index(chunks, fn chunk, index ->
        Map.merge(context, %{
          "operation_id" => Ecto.UUID.generate(),
          "manifest_sha256" => hash,
          "page_index" => index,
          "principals" => chunk
        })
      end)

    {hash, pages}
  end

  def lease(fixture, hash, revision \\ 2, overrides \\ %{}) do
    AuthorityFixtures.payload_fixture(fixture, [], Map.put(overrides, "revision", revision))
    |> Map.delete("principals")
    |> Map.put("manifest_sha256", hash)
  end

  def principal(binding),
    do: AuthorityFixtures.principal(%{"directory_id" => binding.directory_id})
end
