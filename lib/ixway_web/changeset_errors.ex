defmodule IxwayWeb.ChangesetErrors do
  @moduledoc """
  A changeset's errors as `%{field => [message]}`, with each message's
  `%{…}` placeholders filled in.

  `Ecto.Changeset.traverse_errors/2` hands back the template and its options
  separately; returning the bare template is how the admin and org APIs came
  to answer "should be at most %{count} character(s)" — a sentence an SDK
  shows to a person, with the one number that matters missing. Every JSON
  surface that reports field errors goes through here, by way of
  `IxwayWeb.ErrorEnvelope.invalid/2`, which puts the map under
  `error.details.fields`.

  Interpolation mirrors `IxwayWeb.CoreComponents.translate_error/1`, the
  form path, so an API and a form report the same rule in the same words.
  """

  @doc """
  The changeset's errors by field, messages interpolated.

      iex> {%{}, %{name: :string}}
      ...> |> Ecto.Changeset.cast(%{name: "toolong"}, [:name])
      ...> |> Ecto.Changeset.validate_length(:name, max: 3)
      ...> |> IxwayWeb.ChangesetErrors.to_map()
      %{name: ["should be at most 3 character(s)"]}
  """
  @spec to_map(changeset :: Ecto.Changeset.t()) :: %{atom() => [String.t() | map()]}
  def to_map(%Ecto.Changeset{} = changeset),
    do: Ecto.Changeset.traverse_errors(changeset, &IxwayWeb.CoreComponents.translate_error/1)
end
