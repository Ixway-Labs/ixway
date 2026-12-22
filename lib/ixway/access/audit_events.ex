defmodule Ixway.Access.AuditEvents do
  alias Ixway.Security.Redact

  @moduledoc "Bounded audit fields. Credentials detected by the shared redactor never enter new metadata."
  @ids ~w(project_id user_id unit_id)
  @doc "Normalizes a bounded action name, falling back to an unclassified event for invalid names."
  @spec action(value :: String.Chars.t()) :: String.t()
  def action(value) do
    value = to_string(value)

    if byte_size(value) <= 100 and Regex.match?(~r/\A[a-zA-Z0-9_.:-]+\z/, value),
      do: value,
      else: "unclassified_action"
  end

  @doc "Derives the resource prefix preceding the first dot or underscore in an action."
  @spec resource_type(action :: String.Chars.t()) :: String.t()
  def resource_type(action), do: action |> to_string() |> String.split(~r/[._]/, parts: 2) |> hd()

  @doc "Scrubs and bounds a textual reason and withholds unsupported values."
  @spec reason(value :: term()) :: String.t()
  def reason(value) when is_binary(value),
    do: value |> String.slice(0, 500) |> Redact.scrub()

  def reason(value) when is_atom(value), do: Atom.to_string(value)
  def reason(_), do: "details withheld"

  @doc "Retains only supported audit fields after normalizing their keys and checking their values."
  @spec metadata(metadata :: map() | keyword()) :: map()
  def metadata(metadata) do
    Enum.reduce(metadata, %{}, &metadata_field/2)
  end

  defp metadata_field({key, value}, acc) when is_atom(key),
    do: metadata_field({Atom.to_string(key), value}, acc)

  defp metadata_field({"reason", value}, acc), do: Map.put(acc, "reason", reason(value))
  defp metadata_field({key, value}, acc) when key in @ids, do: put_uuid(acc, key, value)

  defp metadata_field({"version", value}, acc) when is_integer(value) and value >= 0,
    do: Map.put(acc, "version", value)

  defp metadata_field({"preset", value}, acc) when is_binary(value) and byte_size(value) <= 64,
    do: Map.put(acc, "preset", reason(value))

  # A bill of materials export's sharing marking (ADR-0297): one of the five
  # TLP 2.0 values CycloneDX 1.7 names, nothing else.
  defp metadata_field({"tlp", value}, acc)
       when value in ~w(CLEAR GREEN AMBER AMBER_AND_STRICT RED),
       do: Map.put(acc, "tlp", value)

  # Control MCP calls (ADR-0281): the token, the self-reported client name and
  # a digest of the arguments. Never the arguments themselves.
  defp metadata_field({"token_id", value}, acc), do: put_uuid(acc, "token_id", value)

  defp metadata_field({"client", value}, acc) when is_binary(value) and byte_size(value) <= 128,
    do: Map.put(acc, "client", reason(value))

  defp metadata_field({"args_digest", value}, acc) when is_binary(value) do
    if Regex.match?(~r/\A[0-9a-f]{64}\z/, value),
      do: Map.put(acc, "args_digest", value),
      else: acc
  end

  defp metadata_field(_field, acc), do: acc

  defp put_uuid(acc, key, value) do
    case uuid(value) do
      nil -> acc
      id -> Map.put(acc, key, id)
    end
  end

  @doc "Returns a canonical UUID or nil when the field cannot be cast."
  @spec uuid(value :: term()) :: Ecto.UUID.t() | nil
  def uuid(value) do
    case Ecto.UUID.cast(value) do
      {:ok, id} -> id
      :error -> nil
    end
  end
end
