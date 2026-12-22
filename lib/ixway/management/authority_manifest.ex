defmodule Ixway.Management.AuthorityManifest do
  @moduledoc """
  Bounded immutable directory projections for independently challenged leases.

  Each installation has four staging/cache slots, at most 16 pages of 64
  principals each and 512 KiB of canonical projection per slot. Page writes and
  their receipts serialize under the ordinary installation lock. Incomplete
  content grants nothing. Stage receipts never activate or renew authority.
  Staging expires after 24 hours; bounded cleanup preserves operation receipts.
  Explicit discard releases a slot without changing an already adopted lease.
  """
  alias Ixway.{Management, Repo}
  alias Ixway.Management.{Authority, Canonical}

  @context ~w(installation_id authority_epoch placement_generation revision page_count)
  @page_fields @context ++ ~w(operation_id manifest_sha256 page_index principals)
  @discard_fields ~w(operation_id installation_id authority_epoch placement_generation manifest_sha256)
  @max_counter 9_223_372_036_854_775_807
  @max_bytes 524_288
  @slots 4

  @doc "Stages an immutable directory projection for subsequent challenged publication."
  @spec stage(token :: String.t(), payload :: map()) :: {:ok, map()} | {:error, atom()}
  def stage(token, payload) do
    with :ok <- validate_page(payload) do
      Management.command(token, "authority:write", "authority.manifest.stage", payload, fn i, _ ->
        stage_locked(i, payload)
      end)
    end
  end

  @doc "Removes a staged manifest through the authenticated management command path."
  @spec discard(token :: String.t(), payload :: map()) :: {:ok, map()} | {:error, atom()}
  def discard(token, payload) do
    with true <- is_map(payload) and Enum.sort(Map.keys(payload)) == Enum.sort(@discard_fields),
         true <- hash?(payload["manifest_sha256"]) do
      Management.command(token, "authority:write", "authority.manifest.discard", payload, fn i,
                                                                                             _ ->
        discard_locked(i, payload)
      end)
    else
      _ -> {:error, :invalid_input}
    end
  end

  defp discard_locked(i, payload) do
    if bound?(i, payload) do
      Repo.query!(
        "DELETE FROM managed_authority_manifests WHERE installation_id=$1::text::uuid AND manifest_hash=$2",
        [i.id, decode_hash(payload)]
      )

      {:ok, receipt(payload) |> Map.put("discarded", true)}
    else
      {:error, :invalid_input}
    end
  end

  @doc "Canonical complete projection hash, including installation, eras, revision and page count."
  @spec digest(context :: map(), principals :: [map()]) :: String.t()
  def digest(context, principals) do
    context
    |> Map.take(@context)
    |> Map.put("principals", principals)
    |> Canonical.digest()
    |> Base.encode16(case: :lower)
  end

  @doc false
  @spec hash?(value :: term()) :: boolean()
  def hash?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{64}\z/, value)

  @doc "Load one complete current projection under the installation lock; never renews a lease."
  @spec load_locked(identity :: map(), payload :: map()) :: {:ok, [map()]} | {:error, atom()}
  def load_locked(i, p) do
    if bound?(i, p) and hash?(p["manifest_sha256"]) do
      expected_revision = p["revision"]
      expected_epoch = i.authority_epoch
      expected_generation = i.placement_generation

      case Repo.query!(
             "SELECT revision,page_count,pages,complete,authority_epoch,placement_generation FROM managed_authority_manifests WHERE installation_id=$1::text::uuid AND manifest_hash=$2 AND expires_at>clock_timestamp()",
             [i.id, decode_hash(p)]
           ).rows do
        [[^expected_revision, count, pages, true, ^expected_epoch, ^expected_generation]] ->
          context = Map.put(p, "page_count", count)
          complete(context, pages)

        [[_, _, _, false, _, _]] ->
          {:error, :manifest_incomplete}

        _ ->
          {:error, :manifest_unavailable}
      end
    else
      {:error, :invalid_input}
    end
  end

  defp validate_page(p) when is_map(p) do
    if Enum.sort(Map.keys(p)) == Enum.sort(@page_fields) and hash?(p["manifest_sha256"]) and
         counter?(p["revision"]) and page_position?(p) and
         Authority.valid_principals?(p["principals"], 64),
       do: :ok,
       else: {:error, :invalid_input}
  end

  defp validate_page(_), do: {:error, :invalid_input}

  defp page_position?(p),
    do:
      is_integer(p["page_count"]) and p["page_count"] in 1..16 and
        is_integer(p["page_index"]) and p["page_index"] >= 0 and
        p["page_index"] < p["page_count"]

  defp stage_locked(i, p) do
    if bound?(i, p) do
      cleanup(i)
      revision = p["revision"]
      count = p["page_count"]
      epoch = i.authority_epoch
      generation = i.placement_generation

      case Repo.query!(
             "SELECT revision,page_count,pages,authority_epoch,placement_generation FROM managed_authority_manifests WHERE installation_id=$1::text::uuid AND manifest_hash=$2",
             [i.id, decode_hash(p)]
           ).rows do
        [] ->
          new_slot(i, p)

        [[^revision, ^count, pages, ^epoch, ^generation]] ->
          put_page(i, p, pages)

        _ ->
          {:error, :idempotency_conflict}
      end
    else
      {:error, :invalid_input}
    end
  end

  defp new_slot(i, p) do
    [[count]] =
      Repo.query!(
        "SELECT count(*) FROM managed_authority_manifests WHERE installation_id=$1::text::uuid",
        [i.id]
      ).rows

    if count < @slots do
      Repo.query!(
        "INSERT INTO managed_authority_manifests(installation_id,manifest_hash,authority_epoch,placement_generation,revision,page_count,inserted_at,expires_at) VALUES($1::text::uuid,$2,$3,$4,$5,$6,clock_timestamp(),clock_timestamp()+interval '24 hours')",
        [
          i.id,
          decode_hash(p),
          i.authority_epoch,
          i.placement_generation,
          p["revision"],
          p["page_count"]
        ]
      )

      put_page(i, p, %{})
    else
      {:error, :staging_capacity}
    end
  end

  defp put_page(i, p, pages) do
    index = Integer.to_string(p["page_index"])
    expected = p["principals"]

    case Map.fetch(pages, index) do
      {:ok, entries} when entries != expected -> {:error, :idempotency_conflict}
      _ -> store_pages(i, p, Map.put(pages, index, p["principals"]))
    end
  end

  defp store_pages(i, p, pages) do
    ready = map_size(pages) == p["page_count"]

    with {:ok, principals} <- if(ready, do: complete(p, pages), else: {:ok, nil}) do
      Repo.query!(
        "UPDATE managed_authority_manifests SET pages=$3,complete=$4 WHERE installation_id=$1::text::uuid AND manifest_hash=$2",
        [i.id, decode_hash(p), pages, ready]
      )

      {:ok,
       receipt(p)
       |> Map.merge(%{
         "revision" => p["revision"],
         "complete" => ready,
         "pages_staged" => map_size(pages),
         "principal_count" => if(ready, do: length(principals))
       })}
    end
  end

  defp complete(p, pages) do
    entries = Enum.flat_map(0..(p["page_count"] - 1), &Map.get(pages, Integer.to_string(&1), []))
    projection = Map.take(p, @context) |> Map.put("principals", entries)

    if map_size(pages) == p["page_count"] and Authority.valid_principals?(entries, 1_024) and
         byte_size(Canonical.encode(projection)) <= @max_bytes and
         digest(p, entries) == p["manifest_sha256"],
       do: {:ok, entries},
       else: {:error, :invalid_manifest}
  end

  defp cleanup(i) do
    Repo.query!(
      "DELETE FROM managed_authority_manifests WHERE (installation_id,manifest_hash) IN (SELECT installation_id,manifest_hash FROM managed_authority_manifests WHERE installation_id=$1::text::uuid AND (expires_at<=clock_timestamp() OR authority_epoch<>$2 OR placement_generation<>$3) ORDER BY expires_at LIMIT 4)",
      [i.id, i.authority_epoch, i.placement_generation]
    )
  end

  defp bound?(i, p),
    do:
      p["installation_id"] == i.id and p["authority_epoch"] === i.authority_epoch and
        p["placement_generation"] === i.placement_generation

  defp receipt(p),
    do:
      Map.take(p, ~w(operation_id installation_id manifest_sha256))
      |> Map.put("status", "committed")

  defp decode_hash(p), do: Base.decode16!(p["manifest_sha256"], case: :lower)
  defp counter?(n), do: is_integer(n) and n > 0 and n <= @max_counter
end
