defmodule Ixway.Query.SurfaceTest do
  @moduledoc """
  The guard on the query surface's sensitivity table: every `ixq_*`
  view's column set, read from the database, is exactly what the
  model publishes — so a migration that adds `content`, `error`, a chain
  field or a key hash to a view fails here, and a model field the view does
  not carry fails here too.
  """

  use ExUnit.Case, async: true

  alias Ixway.Query.Model
  alias Ixway.QueryRepo

  @never ~w(request_body forwarded_body response_body request_headers response_headers content preview
            error routing_decision identity_conflict counterfactual cache_miss_detail shape_detail
            idempotency_key chain_id chain_seq row_hash prev_row_hash hash_version
            first_block_hash tools_fingerprint system_fingerprint prefix_parent_id prefix_delta
            upstream_credential_fp auth_mode trace_id caller_span_id tracestate_hash
            key_hash hashed_password token_hash usage usage_json cost_breakdown
            identity block_hash use_block_hash result_block_hash prompt_sha256s digest_hash
            attributes resource value_json comment evidence resolution refs metadata
            content_hash payload_hash span_id parent_span_id root_span_id)

  test "every view exposes exactly the model's columns and nothing sensitive" do
    for entity <- Model.published() do
      view = Model.view(entity)
      published = view |> Map.fetch!(:columns) |> Map.values()
      measures = entity |> Model.measures() |> Enum.map(& &1.column) |> Enum.reject(&is_nil/1)

      expected =
        (published ++ measures ++ List.wrap(view.project_column))
        |> Enum.map(&Atom.to_string/1)
        |> Enum.uniq()
        |> Enum.sort()

      actual =
        QueryRepo.query!(
          "SELECT column_name FROM information_schema.columns WHERE table_name = $1",
          [view.name]
        )
        |> Map.fetch!(:rows)
        |> List.flatten()
        |> Enum.sort()

      assert actual != [], "#{view.name} does not exist"

      assert actual -- @never == actual,
             "#{view.name} exposes #{inspect(actual -- (actual -- @never))}"

      assert actual == expected,
             "#{view.name}: in view but not model #{inspect(actual -- expected)}; in model but not view #{inspect(expected -- actual)}"
    end
  end

  test "every published field, measure and join is described" do
    described = Model.describe()

    for entity <- described.entities do
      assert is_binary(entity.description) and entity.description != ""
      assert entity.time_field

      for dim <- entity.dimensions do
        assert String.length(dim.description) > 10, "#{entity.name}.#{dim.name}"
        refute dim.groupable and dim.type == :prose
      end

      for m <- entity.measures,
          do: assert(String.length(m.description) > 10, "#{entity.name}.#{m.name}")

      for j <- entity.joins, do: assert(j.to in Model.published())
    end

    assert Enum.map(described.entities, & &1.name) == [
             :requests,
             :sessions,
             :spend,
             :turns,
             :keys,
             :projects,
             :agents,
             :tool_calls,
             :attributions,
             :work_products,
             :outputs,
             :principals,
             :org_units,
             :runs,
             :spans,
             :outcomes,
             :artifacts,
             :feedback,
             :prices
           ]

    # Every traversable join lands on a published entity through columns
    # both views carry, and a dotted field resolves through it.
    for entity <- Model.published(), join <- Model.joins(entity) do
      {from_field, to_field} = join.via
      assert Map.has_key?(Model.view(entity).columns, from_field), "#{entity}.#{join.name}"
      assert Map.has_key?(Model.view(join.to).columns, to_field), "#{entity}.#{join.name}"

      if join.cardinality == :one do
        assert %{name: name} = Model.resolve_field(entity, "#{join.name}.#{to_field}")
        assert Model.join_of(entity, name) == join
      end
    end

    assert Jason.encode!(described) |> is_binary()
  end

  test "joined_fields/1 enumerates exactly what resolve_field/2 accepts" do
    for entity <- Model.published() do
      joined = Model.joined_fields(entity)
      names = Enum.map(joined, & &1.name)

      assert names == Enum.uniq(names), "#{entity} lists a dotted field twice"

      for field <- joined do
        # Every one is a field the planner will take, and it says whose.
        assert %Model.Field{} = Model.resolve_field(entity, Atom.to_string(field.name))
        assert String.contains?(Atom.to_string(field.name), ".")
        assert String.contains?(field.label, " · ")
      end

      # The `:many` side is never enumerated: a flat join to it multiplies
      # the rows an aggregate counts, so the planner refuses one — and a
      # builder that offered it would be composing that refusal.
      for join <- Model.joins(entity), join.cardinality == :many do
        refute Enum.any?(names, &String.starts_with?(Atom.to_string(&1), "#{join.name}."))
      end

      # And nothing is offered that has no column to resolve to.
      for field <- joined do
        [_join, target] = Atom.to_string(field.name) |> String.split(".", parts: 2)
        join = Model.join_of(entity, field.name)
        assert Map.has_key?(Model.view(join.to).columns, String.to_existing_atom(target))
      end
    end
  end

  test "sessions reaches keys but not its many-side requests" do
    names = Model.joined_fields(:sessions) |> Enum.map(&Atom.to_string(&1.name))

    assert Enum.any?(names, &String.starts_with?(&1, "key."))
    refute Enum.any?(names, &String.starts_with?(&1, "requests."))
  end

  test "the read-only repo has no write functions" do
    refute function_exported?(QueryRepo, :insert, 2)
    refute function_exported?(QueryRepo, :update_all, 3)
    refute function_exported?(QueryRepo, :delete_all, 2)
    assert function_exported?(QueryRepo, :all, 2)
  end

  test "the query pool's connections are read-only and bounded by the server" do
    %{rows: [[read_only, timeout, app]]} =
      QueryRepo.query!(
        "SELECT current_setting('transaction_read_only'), current_setting('statement_timeout'), current_setting('application_name')"
      )

    assert read_only == "on"
    assert timeout == "10s"
    assert app == "ixway_query"
  end
end
