defmodule Ixway.Intel.Eval do
  @moduledoc """
  The held-out evaluation behind every quality claim:
  leave-out label transfer over the live corpus, **split by session** so
  recurring content cannot leak between train and test — a turn's byte-twin
  in its own conversation would otherwise make nearest-neighbour accuracy a
  tautology.

  Sessions hash deterministically into train/test (~70/30, seeded), the
  ladder's local rung runs against the train half only, and the report says
  what an operator needs to set the threshold: coverage at the configured
  threshold, and accuracy *on the covered set* per closed axis. Run it with
  `mix ixway.intel.eval` on a labeled deployment; quality numbers come from
  there, never from ExUnit (this suite pins the split's honesty, not the
  quality).
  """

  import Ecto.Query

  alias Ixway.Intel
  alias Ixway.Intel.{FingerprintedTurn, Generation, Ladder, TurnFingerprint}
  alias Ixway.Observe.{Agent, Message}
  alias Ixway.Observe.Extract.{LabeledTurn, TurnInsight}
  alias Ixway.Repo

  @test_buckets 3
  @buckets 10
  @split_seed "ixway.intel-eval.v1"

  @typedoc "The holdout report."
  @type report :: %{
          generation: Generation.t(),
          train: non_neg_integer(),
          test: non_neg_integer(),
          shared_dropped: non_neg_integer(),
          threshold: float(),
          coverage: float() | nil,
          activity_accuracy: float() | nil,
          domain_accuracy: float() | nil
        }

  @doc """
  Runs the holdout. `{:error, {:corpus_too_small, train, test}}` when either
  half is empty — a report from nothing would read as evidence.
  """
  @spec holdout(generation :: Generation.t() | :off) ::
          {:ok, report()} | {:error, term()}
  def holdout(generation \\ Intel.generation())

  def holdout(:off), do: {:error, :unconfigured}

  def holdout(%Generation{} = generation) do
    {train, test} =
      Enum.split_with(labeled_rows(generation), &(bucket(&1.session_id) >= @test_buckets))

    # Splitting by session is not enough on its own. A fingerprint is keyed
    # by *content*, and identical content recurs across conversations — so
    # one row can be anchored by a turn in a train session and a turn in a
    # test session. Left alone those test turns find themselves at cosine
    # 1.0, and the report reads as near-perfect accuracy on exactly the cases
    # production answers from the memo rather than from the rung under test.
    # They are dropped, and counted: a silently smaller test set is the same
    # dishonesty one step quieter.
    trained = MapSet.new(train, & &1.fingerprint_id)
    {shared, test} = Enum.split_with(test, &MapSet.member?(trained, &1.fingerprint_id))

    if train == [] or test == [] do
      {:error, {:corpus_too_small, length(train), length(test)}}
    else
      {:ok, Map.put(score(generation, train, test), :shared_dropped, length(shared))}
    end
  end

  @doc "Which bucket (0..#{@buckets - 1}) a session hashes into; < #{@test_buckets} is test."
  @spec bucket(session_id :: Ecto.UUID.t() | nil) :: non_neg_integer()
  def bucket(session_id) do
    :crypto.hash(:sha256, [@split_seed, to_string(session_id)])
    |> :binary.decode_unsigned()
    |> rem(@buckets)
  end

  defp score(generation, train, test) do
    matrix = Nx.stack(Enum.map(train, &embedding_tensor/1))
    train_rows = List.to_tuple(train)
    threshold = Ladder.threshold()

    predictions =
      for row <- test do
        similarities = Nx.dot(matrix, embedding_tensor(row))
        index = similarities |> Nx.argmax() |> Nx.to_number()
        neighbour = elem(train_rows, index)

        %{
          covered: Nx.to_number(similarities[index]) >= threshold,
          activity_hit: neighbour.activity == row.activity,
          domain_hit: neighbour.domain == row.domain
        }
      end

    covered = Enum.filter(predictions, & &1.covered)
    prediction_count = length(predictions)
    covered_count = length(covered)

    %{
      generation: generation,
      train: length(train),
      test: length(test),
      threshold: threshold,
      coverage: ratio(covered_count, prediction_count),
      activity_accuracy: ratio(Enum.count(covered, & &1.activity_hit), covered_count),
      domain_accuracy: ratio(Enum.count(covered, & &1.domain_hit), covered_count)
    }
  end

  defp ratio(_hits, 0), do: nil
  defp ratio(hits, total), do: hits / total

  defp embedding_tensor(row) do
    row.embedding |> Nx.from_binary(:f32) |> Nx.reshape({row.dims})
  end

  defp labeled_rows(generation) do
    Repo.all(
      from f in TurnFingerprint,
        join: a in FingerprintedTurn,
        on: a.turn_fingerprint_id == f.id,
        join: lt in LabeledTurn,
        on: lt.turn_id == a.turn_id,
        join: ti in TurnInsight,
        on: ti.id == lt.turn_insight_id,
        join: m in Message,
        on: m.id == a.turn_id,
        join: ag in Agent,
        on: ag.id == m.agent_id,
        where: f.model_id == ^generation.model_id,
        where: f.model_revision == ^generation.model_revision,
        where: f.pipeline_version == ^generation.pipeline_version,
        select: %{
          turn_id: a.turn_id,
          session_id: ag.session_id,
          fingerprint_id: f.id,
          embedding: f.embedding,
          dims: f.dims,
          activity: ti.activity,
          domain: ti.domain
        }
    )
  end
end
