defmodule Ixway.SharedRuntime.QueryPolicy do
  @moduledoc """
  Read the persisted disclosure policy for a verified tenant destination.
  Stored overrides and revision tombstones travel together. The caller can
  distinguish missing overrides from explicit values without consulting a
  sibling or the process environment.
  """

  alias Ixway.Operator.Settings
  alias Ixway.Query.ReadPolicy
  alias Ixway.SharedRuntime.{Context, SQL}

  @select """
  WITH scope AS MATERIALIZED (SELECT ixway_scope.current_tenant() AS tenant_id)
  SELECT keys.key, s.key IS NOT NULL, s.value, r.revision
  FROM scope CROSS JOIN pg_catalog.unnest($2::text[]) AS keys(key)
  LEFT JOIN public.operator_settings AS s
    ON s.tenant_id = scope.tenant_id AND s.key = keys.key
  LEFT JOIN public.operator_setting_revisions AS r
    ON r.tenant_id = scope.tenant_id AND r.key = keys.key
  WHERE scope.tenant_id = $1::text::uuid
    AND pg_catalog.row_security_active('public.operator_settings')
    AND pg_catalog.row_security_active('public.operator_setting_revisions')
  """

  @doc "Returns policy overrides and revisions under a current query-policy credential."
  @spec read(adapter :: module(), repo :: module()) :: {:ok, map()} | {:error, atom()}
  def read(adapter, repo) do
    with {:ok, %Context{purpose: :query_policy_read} = context} <- Context.current(adapter),
         {:ok, overrides} <- load(adapter, repo, context),
         {:ok, ^context} <- Context.current(adapter) do
      {:ok, %{schema_version: 1, tenant_id: context.tenant_id, settings: overrides}}
    else
      {:error, :policy_unavailable} = error -> error
      _ -> {:error, :unauthenticated}
    end
  end

  defp load(adapter, repo, context) do
    case SQL.transact(adapter, context, repo, :read, fn -> read_rows(repo, context) end) do
      {:ok, _} = result -> result
      _ -> {:error, :policy_unavailable}
    end
  rescue
    _error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :policy_unavailable}
  end

  defp read_rows(repo, context) do
    keys = ReadPolicy.keys()

    case repo.query(@select, [context.tenant_id, keys], log: false) do
      {:ok, %{rows: rows}} when length(rows) == length(keys) -> settings(rows)
      _ -> {:error, :policy_unavailable}
    end
  end

  defp settings(rows) do
    Enum.reduce_while(rows, {:ok, %{}}, fn [key, present, stored, revision], {:ok, settings} ->
      case setting(key, present, stored, revision) do
        {:ok, value} -> {:cont, {:ok, Map.put(settings, key, value)}}
        error -> {:halt, error}
      end
    end)
  end

  defp setting(_key, false, nil, revision), do: {:ok, %{revision: revision || 0, state: :unset}}

  defp setting(key, true, %{"value" => raw}, revision)
       when is_integer(revision) and revision > 0 do
    case Settings.cast(key, raw) do
      {:ok, value} -> {:ok, %{revision: revision, state: :override, value: value}}
      _ -> {:error, :policy_unavailable}
    end
  end

  defp setting(_key, _present, _raw, _revision), do: {:error, :policy_unavailable}
end
