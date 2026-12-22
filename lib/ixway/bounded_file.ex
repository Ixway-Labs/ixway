defmodule Ixway.BoundedFile do
  @moduledoc "Off-path file input with an allocation bound, including files that grow during reading."

  @spec read(Path.t(), non_neg_integer()) :: {:ok, binary()} | {:error, atom()}
  # Local operator callers deliberately choose their labels/checkpoint path;
  # no HTTP input reaches this helper. Its boundary is the byte cap, not a
  # repository-relative allowlist that would prevent reading operator files.
  # sobelow_skip ["Traversal.FileModule"]
  @doc "Reads at most the byte cap and rejects a file that exceeds it, even if it grows during the read."
  def read(path, cap) when is_integer(cap) and cap >= 0 do
    case File.open(path, [:read, :binary], &IO.binread(&1, cap + 1)) do
      {:ok, bytes} when is_binary(bytes) and byte_size(bytes) <= cap -> {:ok, bytes}
      {:ok, bytes} when is_binary(bytes) -> {:error, :too_large}
      {:ok, :eof} -> {:ok, ""}
      {:ok, {:error, reason}} -> {:error, reason}
      {:error, reason} -> {:error, reason}
    end
  end
end
