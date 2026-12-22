defmodule Ixway.Operator.Refusal do
  @moduledoc """
  One place a refused configuration write becomes words.

  A failure term is an atom, a tuple, a changeset or a validator's sentence;
  only the last is copy. The Configure pages (`IxwayWeb.Configure.Save`) and
  control-MCP plans (`Ixway.Admin.Operation`) both state refusals through
  `sentence/1`, so a person reads the same reason wherever the write came
  from. The catch-all keeps an unanticipated reason from reaching a reader
  as an Elixir term.
  """

  @doc "A refusal as a lower-case clause, ready to follow \"was not saved: \"."
  @spec sentence(reason :: term()) :: String.t()
  def sentence(message) when is_binary(message), do: message

  def sentence(:deployment_observation_unavailable),
    do: "the engine did not provide bounded deployment metadata; check its endpoint and try again"

  def sentence(:deployment_changed),
    do: "the deployment or gateway treatment changed; inspect it again before review"

  def sentence(:local_deployment_required), do: "choose a currently connected local model"
  def sentence(:invalid_value), do: "that value is not one this setting accepts"
  def sentence(:unknown_setting), do: "this version of ixway has no such setting"
  def sentence(:unknown_operation), do: "this version of ixway has no such operation"
  def sentence(:unknown_change), do: "that change is not in this setting's history"

  def sentence(:stale_revision),
    do: "it changed after you staged it; review its current value and stage it again"

  def sentence(:stale_version),
    do: "it changed after you staged it; review its current value and stage it again"

  def sentence(:forbidden), do: "your role or sign-in does not allow this change"

  def sentence(reason) when reason in [:managed_setting, :managed_secret, :managed_operation],
    do: "this control is managed by the deployment operator"

  def sentence(:environment_locked),
    do: "it is set by the deployment's environment, so it cannot be changed here"

  def sentence(:managed_pricing),
    do: "prices on this hosted deployment change only through an approved pricing proposal"

  def sentence(:not_found), do: "it no longer exists"
  def sentence(:expected_boolean), do: "choose on or off"
  def sentence(:expected_positive_integer), do: "enter a whole number above zero"
  def sentence(:expected_non_negative_integer), do: "enter a whole number, zero or more"
  def sentence(:expected_number), do: "enter a number"
  def sentence({:expected_one_of, _allowed}), do: "choose one of the listed options"
  def sentence(%Ecto.Changeset{} = changeset), do: changeset_sentence(changeset)
  def sentence(_unanticipated), do: "the change was refused and nothing was saved"

  @doc "A changeset's errors as one clause, each led by its field."
  @spec changeset_sentence(changeset :: Ecto.Changeset.t()) :: String.t()
  def changeset_sentence(%Ecto.Changeset{} = changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(&interpolate/1)
    |> Enum.sort()
    |> Enum.map_join("; ", fn {field, messages} ->
      "#{field |> to_string() |> String.replace("_", " ")} #{Enum.join(List.wrap(messages), ", ")}"
    end)
  end

  @doc """
  An error message with its options filled in, as `traverse_errors/2` does:
  "should be at most %{count} character(s)" reaches the reader with its count.
  """
  @spec interpolate({String.t(), keyword()}) :: String.t()
  def interpolate({message, opts}) do
    Enum.reduce(opts, message, fn {name, value}, acc ->
      String.replace(acc, "%{#{name}}", fn _placeholder -> to_string(value) end)
    end)
  end
end
