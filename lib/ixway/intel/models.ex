defmodule Ixway.Intel.Models do
  @moduledoc """
  The embedding models Settings › Intelligence › Local Intelligence offers,
  each with the commit Ixway pins it to.

  Every entry fits `Ixway.Intel.Serving` as it is built: a BERT encoder
  trained for mean-pooled hidden state (its `1_Pooling/config.json` sets
  `pooling_mode_mean_tokens`), with `model.safetensors` and a
  `tokenizer.json` at that commit, and a similarity scale like the default's
  (unrelated text near zero), which the recurring-work thresholds assume.
  A CLS-pooled model such as `BAAI/bge-small-en-v1.5` would load but embed
  wrongly; `thenlper/gte-small` scores unrelated text around 0.66. Neither
  is here.

  The list only presents. `intel.model_repo` still accepts any repository,
  and `intel.model_revision` still has no default (ADR-0023): the pin is
  offered and staged beside the model the operator picks, never applied on
  its own. Changing a pin here changes no installed fingerprint generation.
  """

  @typedoc "One offered model: its repository, pinned commit and a short note."
  @type model :: %{repo: String.t(), revision: String.t(), label: String.t(), note: String.t()}

  @models [
    %{
      repo: "sentence-transformers/all-MiniLM-L6-v2",
      revision: "1110a243fdf4706b3f48f1d95db1a4f5529b4d41",
      label: "all-MiniLM-L6-v2",
      note: "English · fastest · default"
    },
    %{
      repo: "sentence-transformers/all-MiniLM-L12-v2",
      revision: "a50ef00143b4d5391434df20ae11632588ac25be",
      label: "all-MiniLM-L12-v2",
      note: "English · closer matches, about twice the compute"
    },
    %{
      repo: "sentence-transformers/paraphrase-multilingual-MiniLM-L12-v2",
      revision: "e8f8c211226b894fcb81acc59f3b34ba3efd5f42",
      label: "paraphrase-multilingual-MiniLM-L12-v2",
      note: "50+ languages"
    }
  ]

  @doc "The offered models, the default first."
  @spec all() :: [model()]
  def all, do: @models

  @doc "The offered model for `repo`, or `nil` for any other repository."
  @spec find(repo :: String.t() | nil) :: model() | nil
  def find(repo), do: Enum.find(@models, &(&1.repo == repo))

  @doc "The commit Ixway pins `repo` to, or `nil` for a repository it does not list."
  @spec pinned_revision(repo :: String.t() | nil) :: String.t() | nil
  def pinned_revision(repo), do: with(%{revision: revision} <- find(repo), do: revision)

  @doc """
  The revision to stage beside a newly chosen model: `{:stage, pin}` for a
  listed model, `{:stage, nil}` to clear a listed model's pin that cannot
  belong to an unlisted repository, otherwise `:keep` (an operator's own
  hash for their own repository stays theirs).

      iex> Ixway.Intel.Models.revision_for("sentence-transformers/all-MiniLM-L12-v2", nil)
      {:stage, "a50ef00143b4d5391434df20ae11632588ac25be"}
      iex> Ixway.Intel.Models.revision_for("acme/encoder", "1110a243fdf4706b3f48f1d95db1a4f5529b4d41")
      {:stage, nil}
      iex> Ixway.Intel.Models.revision_for("acme/encoder", "abc1234")
      :keep
  """
  @spec revision_for(repo :: String.t() | nil, current :: String.t() | nil) ::
          {:stage, String.t() | nil} | :keep
  def revision_for(repo, current) do
    cond do
      pin = pinned_revision(repo) -> {:stage, pin}
      Enum.any?(@models, &(&1.revision == current)) -> {:stage, nil}
      true -> :keep
    end
  end
end
