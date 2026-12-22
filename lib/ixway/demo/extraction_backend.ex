defmodule Ixway.Demo.ExtractionBackend do
  @moduledoc """
  Offline authored labels for an explicitly registered set of exact digests.

  The registry exists only during the owned extraction phase. Unknown bytes
  fail closed; there is no HTTP client, fallback or inference. Persisted backend
  and model names disclose that these are pipeline fixtures, not model findings.
  """
  @behaviour Ixway.Observe.Extract.Backend
  alias Ixway.Demo.Catalog
  alias Ixway.Observe.Extract.Digest
  @key {__MODULE__, :registry}

  @impl true
  def id, do: "demo-fixture"

  @doc "Identifies the fixture model by its authored catalog version."
  @spec model_id() :: String.t()
  def model_id, do: "demo-fixture/catalog-v#{Catalog.version()}"

  @doc false
  @spec with_registry(entries :: map(), fun :: (-> result)) ::
          result | {:error, :fixture_registry_busy} | :aborted
        when result: var
  def with_registry(entries, fun) do
    :global.trans({__MODULE__, self()}, fn ->
      if :persistent_term.get(@key, nil) do
        {:error, :fixture_registry_busy}
      else
        :persistent_term.put(@key, entries)

        try do
          fun.()
        after
          :persistent_term.erase(@key)
        end
      end
    end)
  end

  @doc false
  @spec registry(entries :: [{:turn | :call | :session, binary(), map()}]) ::
          {:ok, map()} | {:error, :conflicting_fixture_digest}
  def registry(entries) do
    Enum.reduce_while(entries, {:ok, %{}}, fn {kind, digest, label}, {:ok, acc} ->
      key = {kind, Digest.hash(digest)}

      case Map.fetch(acc, key) do
        {:ok, ^label} -> {:cont, {:ok, acc}}
        {:ok, _} -> {:halt, {:error, :conflicting_fixture_digest}}
        :error -> {:cont, {:ok, Map.put(acc, key, label)}}
      end
    end)
  end

  @impl true
  def label_turn(digest), do: lookup(:turn, digest)
  @impl true
  def label_call(digest), do: lookup(:call, digest)
  @impl true
  def label_session(digest), do: lookup(:session, digest)

  defp lookup(kind, digest) do
    case Map.fetch(:persistent_term.get(@key, %{}), {kind, Digest.hash(digest)}) do
      {:ok, label} -> {:ok, %{label: label, model_id: model_id()}}
      :error -> {:error, :unknown_fixture_digest}
    end
  end
end
