defmodule Ixway.Org.IdentityNamespaceTest do
  use Ixway.DataCase, async: false

  alias Ixway.Execution.Project
  alias Ixway.Gateway.Keys
  alias Ixway.Observe.RequestRecord
  alias Ixway.Org
  alias Ixway.Org.PrincipalIdentity

  test "colliding assertions resolve by project and authenticated source in both memory and SQL" do
    project =
      Repo.insert!(Project.changeset(%Project{}, %{slug: "identity-namespace", name: "Other"}))

    {:ok, a, _} = Keys.create_key(%{name: "namespace-a"})
    {:ok, b, _} = Keys.create_key(%{name: "namespace-b"})
    {:ok, c, _} = Keys.create_key(%{name: "namespace-c"})
    {:ok, other_key, _} = Keys.create_key(%{name: "namespace-other", project_id: project.id})
    {:ok, fallback} = Org.create_principal(%{kind: "human", display_name: "Project claim"})
    {:ok, first} = Org.create_principal(%{kind: "human", display_name: "First source"})
    {:ok, second} = Org.create_principal(%{kind: "human", display_name: "Second source"})

    {:ok, foreign} =
      Org.create_principal(%{
        kind: "human",
        display_name: "Other project",
        project_id: project.id
      })

    claim(fallback, nil)
    claim(first, a.id)
    claim(second, b.id)
    claim(foreign, nil)
    mapping = Org.mapping()
    other_mapping = Org.mapping(project_id: project.id)

    assert {:principal, first.id} ==
             Org.resolve(%{key_id: a.id, asserted_user: "colliding-user"}, mapping)

    assert {:principal, second.id} ==
             Org.resolve(%{key_id: b.id, asserted_user: "colliding-user"}, mapping)

    assert {:principal, fallback.id} ==
             Org.resolve(%{key_id: c.id, asserted_user: "colliding-user"}, mapping)

    assert :unattributed ==
             Org.resolve(%{key_id: other_key.id, asserted_user: "colliding-user"}, mapping)

    assert {:principal, foreign.id} ==
             Org.resolve(%{key_id: other_key.id, asserted_user: "colliding-user"}, other_mapping)

    rows =
      for {key, principal} <- [{a, first}, {b, second}, {c, fallback}, {other_key, foreign}],
          do: {request(key), principal}

    for {row, principal} <- rows do
      selected_mapping = if principal.id == foreign.id, do: other_mapping, else: mapping
      clause = Org.identity_clause(:request, :principal, :eq, principal.id, selected_mapping)

      assert [row.id] ==
               Repo.all(from r in RequestRecord, as: :request, where: ^clause, select: r.id)

      public_clause = Org.identity_clause(:request, :principal, :eq, principal.id)

      assert [row.id] ==
               Repo.all(
                 from r in RequestRecord, as: :request, where: ^public_clause, select: r.id
               )

      [[sql_principal]] =
        Repo.query!(
          "SELECT principal_id FROM ixq_requests WHERE id = $1",
          [Ecto.UUID.dump!(row.id)]
        ).rows

      assert Ecto.UUID.load!(sql_principal) == principal.id
    end
  end

  test "identity claims cannot attach a principal or source key from another project" do
    project =
      Repo.insert!(Project.changeset(%Project{}, %{slug: "identity-foreign", name: "Other"}))

    {:ok, principal} = Org.create_principal(%{kind: "human", display_name: "Local"})
    {:ok, foreign_key, _} = Keys.create_key(%{name: "namespace-foreign", project_id: project.id})

    assert {:error, changeset} =
             Org.claim_identity(%{
               principal_id: principal.id,
               source_key_id: foreign_key.id,
               kind: "asserted_user",
               value: "collision"
             })

    assert errors_on(changeset).source_key_id == ["does not exist"]

    assert {:error, direct} =
             %PrincipalIdentity{}
             |> PrincipalIdentity.changeset(%{
               principal_id: principal.id,
               project_id: project.id,
               kind: "asserted_user",
               value: "collision",
               valid_from: DateTime.utc_now()
             })
             |> Repo.insert()

    assert errors_on(direct).principal_id == ["does not exist"]
  end

  defp claim(principal, source_key_id) do
    {:ok, _} =
      Org.claim_identity(%{
        principal_id: principal.id,
        source_key_id: source_key_id,
        kind: "asserted_user",
        value: "colliding-user"
      })
  end

  defp request(key) do
    now = DateTime.utc_now()
    id = Ecto.UUID.generate()

    Repo.insert!(%RequestRecord{
      id: id,
      virtual_key_id: key.id,
      project_id: key.project_id,
      asserted_user: "colliding-user",
      status: "ok",
      http_status: 200,
      requested_model: "m",
      resolved_model: "m",
      backend_id: "alpha",
      ingress_dialect: "anthropic",
      egress_path: "passthrough",
      request_class: "main",
      requested_at: now,
      completed_at: now,
      cost_usd: Decimal.new("0.01"),
      idempotency_key: :crypto.hash(:sha256, id),
      chain_id: id,
      chain_seq: 1,
      row_hash: :crypto.hash(:sha256, "row" <> id),
      hash_version: 1,
      inserted_at: now
    })
  end
end
