defmodule Ixway.Routing.Intelligence.Qualification do
  @moduledoc "Frozen judgment datasets, independent labels and held-out calibration gates."
  import Ecto.Query
  alias Ixway.Gateway.{Fallback, Registry}
  alias Ixway.Repo
  alias Ixway.Routing.Intelligence.{Config, Dataset, Judgment, Label, Statistics}

  alias Ixway.Routing.Intelligence.Questions

  @doc "Lists the latest fifty frozen evaluation datasets."
  @spec datasets() :: [Dataset.t()]
  def datasets, do: Repo.all(from d in Dataset, order_by: [desc: d.inserted_at], limit: 50)

  @doc "Freezes a named set of judgment IDs with its creator and evaluation evidence."
  @spec create(String.t(), [String.t()], binary() | nil) :: tuple()
  def create(name, ids, actor) when is_binary(name) and is_list(ids) do
    with true <- byte_size(name) in 1..128 and length(ids) in 1..500,
         true <- Enum.all?(ids, &match?({:ok, _}, Ecto.UUID.cast(&1))) do
      rows =
        Repo.all(
          from j in Judgment,
            where:
              j.id in ^Enum.uniq(ids) and j.source in ~w(live offline probe) and
                j.purpose in ~w(task answer) and j.verdict not in ["pending", "excluded", "error"]
        )

      revisions = Enum.uniq(Enum.map(rows, &{&1.profile_revision, &1.question_revision}))

      if length(rows) == length(Enum.uniq(ids)) and length(revisions) == 1 do
        [{profile, questions}] = revisions

        manifest =
          Map.new(
            rows,
            &{&1.id,
             %{
               "request_id" => &1.request_id,
               "split" => split(&1.virtual_key_id, &1.session_id),
               "input_hash" => &1.input_hash
             }}
          )

        Repo.insert(%Dataset{
          name: name,
          profile_revision: profile,
          question_revision: questions,
          manifest: manifest,
          actor_id: actor,
          inserted_at: DateTime.utc_now()
        })
      else
        {:error, :mixed_or_missing_judgments}
      end
    else
      _ -> {:error, :invalid_dataset}
    end
  end

  def create(_, _, _), do: {:error, :invalid_dataset}

  @doc "Assigns an owner and session together to a deterministic training, validation or test partition."
  @spec split(term(), term()) :: String.t()
  def split(owner, session) do
    <<bucket::unsigned-32, _::binary>> =
      :crypto.hash(:sha256, :erlang.term_to_binary({owner, session}))

    case rem(bucket, 10) do
      n when n < 6 -> "train"
      n when n < 8 -> "validation"
      _ -> "test"
    end
  end

  @doc "Records an independent label and its responsible actor."
  @spec label(map(), binary() | nil) :: tuple()
  def label(params, actor) do
    with {:ok, dataset_id} <- Ecto.UUID.cast(params["dataset_id"]),
         {:ok, judgment_id} <- Ecto.UUID.cast(params["judgment_id"]),
         %Dataset{} = dataset <- Repo.get(Dataset, dataset_id),
         %{} = entry <- dataset.manifest[judgment_id],
         %Judgment{} = judgment <- Repo.get(Judgment, judgment_id),
         probability when is_number(probability) <- probability(judgment, params["question"]),
         value when value in [0, 1] <- value(params["value"]),
         true <- params["source"] in ~w(human deterministic),
         true <- text?(params["rubric"], 128) and text?(params["evidence_ref"], 512) do
      row = %Label{
        dataset_id: dataset.id,
        judgment_id: judgment.id,
        question: params["question"],
        value: value,
        source: params["source"],
        rubric: params["rubric"],
        evidence_ref: params["evidence_ref"],
        split: entry["split"],
        actor_id: actor,
        inserted_at: DateTime.utc_now()
      }

      Repo.insert(row,
        on_conflict: :nothing,
        conflict_target: [:dataset_id, :judgment_id, :question]
      )
    else
      _ -> {:error, :invalid_label}
    end
  end

  @doc "Summarizes label coverage and calibration for a frozen dataset."
  @spec report(String.t()) :: map()
  def report(id) do
    rows =
      Repo.all(
        from l in Label,
          join: j in Judgment,
          on: j.id == l.judgment_id,
          where: l.dataset_id == ^id,
          select: {l, j}
      )

    %{dataset_id: id, labels: length(rows), groups: summarize(rows)}
  end

  @doc "Credential-free, immutable evaluation artifact. Prompt and answer prose are not exported."
  @spec export(String.t()) :: {:ok, map()} | {:error, :not_found}
  def export(id) do
    case Repo.get(Dataset, id) do
      nil ->
        {:error, :not_found}

      dataset ->
        ids = Map.keys(dataset.manifest)
        judgments = Repo.all(from j in Judgment, where: j.id in ^ids)
        labels = Repo.all(from l in Label, where: l.dataset_id == ^id)

        {:ok,
         %{
           format: "ixway.system_one.dataset@1",
           dataset:
             Map.take(dataset, [
               :id,
               :name,
               :profile_revision,
               :question_revision,
               :manifest,
               :inserted_at
             ]),
           judgments:
             Enum.map(
               judgments,
               &Map.take(&1, [
                 :id,
                 :request_id,
                 :purpose,
                 :source,
                 :input_hash,
                 :verdict,
                 :answers,
                 :requested_model,
                 :returned_model
               ])
             ),
           labels:
             Enum.map(
               labels,
               &Map.take(&1, [
                 :judgment_id,
                 :question,
                 :value,
                 :source,
                 :rubric,
                 :evidence_ref,
                 :split,
                 :inserted_at
               ])
             ),
           calibration: report(id)
         }}
    end
  end

  @doc "Summarizes qualification evidence for the campaign’s frozen evaluation profile."
  @spec for_campaign(map()) :: map()
  def for_campaign(campaign) do
    revision = campaign.config["profile_revision"]

    rows =
      Repo.all(
        from l in Label,
          join: j in Judgment,
          on: j.id == l.judgment_id,
          where:
            j.profile_revision == ^revision and j.intent == ^campaign.intent and
              j.question_revision == ^Questions.revision() and
              l.split == "test" and l.rubric == "routing-judgment@1",
          limit: 10_001,
          select: {l, j}
      )

    # Re-labeling a judgment in a second dataset never increases qualification
    # sample size. Conflicting labels are excluded and reported.
    grouped = Enum.group_by(rows, fn {l, _} -> {l.judgment_id, l.question} end)

    conflicts =
      Enum.count(grouped, fn {_, pairs} ->
        length(Enum.uniq_by(pairs, fn {l, _} -> l.value end)) != 1
      end)

    unique =
      for {_, pairs} <- grouped,
          length(Enum.uniq_by(pairs, fn {l, _} -> l.value end)) == 1,
          do: hd(pairs)

    groups = summarize(unique)
    required = required_questions(campaign)

    qualified =
      length(rows) <= 10_000 and conflicts == 0 and sufficient?(required, groups, campaign.config)

    %{
      qualified: qualified,
      required_questions: required,
      groups: groups,
      conflicts: conflicts,
      truncated: length(rows) > 10_000,
      interpretation: "Held-out label calibration; no causal savings claim."
    }
  end

  defp sufficient?([], _, _), do: false

  defp sufficient?(required, groups, config) do
    Enum.all?(required, fn question ->
      groups
      |> Enum.filter(&(&1.question == question and &1.split == "test"))
      |> Enum.any?(
        &(&1.sessions >= config["min_labels"] and &1.session_brier <= config["max_brier"])
      )
    end)
  end

  defp required_questions(campaign) do
    targets =
      case Registry.intent(campaign.intent) do
        {:ok, intent} -> Fallback.primary_targets(intent)
        _ -> []
      end

    answer =
      if campaign.config["purpose"] in ~w(answer combined), do: ["adequacy.escalate"], else: []

    task =
      if campaign.config["purpose"] in ~w(task combined),
        do: Enum.map(targets, &Config.target_id/1),
        else: []

    answer ++ task
  end

  defp summarize(rows) do
    rows
    |> Enum.group_by(fn {l, j} -> {l.question, l.split, l.rubric, j.question_revision} end)
    |> Enum.map(fn {{question, split, rubric, revision}, pairs} ->
      points =
        for {label, judgment} <- pairs,
            p = probability(judgment, question),
            is_number(p),
            do: {p, label.value}

      n = length(points)

      bins =
        points
        |> Enum.group_by(fn {p, _} -> min(trunc(p * 10), 9) end)
        |> Enum.map(fn {bin, values} ->
          count = length(values)
          observed = Enum.sum(Enum.map(values, &elem(&1, 1)))
          {low, high} = Statistics.wilson(observed, count)

          %{
            bin: bin,
            count: count,
            forecast: Enum.sum(Enum.map(values, &elem(&1, 0))) / count,
            observed: observed / count,
            lower: low,
            upper: high
          }
        end)
        |> Enum.sort_by(& &1.bin)

      %{
        question: question,
        split: split,
        rubric: rubric,
        question_revision: revision,
        labeled: n,
        sessions:
          pairs
          |> Enum.map(fn {_, j} -> {j.virtual_key_id, j.session_id} end)
          |> Enum.uniq()
          |> length(),
        session_brier: session_brier(pairs, question),
        errors_at_50_percent: %{
          false_positive: Enum.count(points, fn {p, y} -> p >= 0.5 and y == 0 end),
          false_negative: Enum.count(points, fn {p, y} -> p < 0.5 and y == 1 end)
        },
        brier:
          if(n > 0, do: Enum.sum(Enum.map(points, fn {p, y} -> :math.pow(p - y, 2) end)) / n),
        ece:
          if(n > 0,
            do: Enum.sum(Enum.map(bins, &(abs(&1.forecast - &1.observed) * &1.count))) / n
          ),
        bins: bins
      }
    end)
    |> Enum.sort_by(&{&1.question, &1.split, &1.rubric})
  end

  defp session_brier(pairs, question) do
    values =
      pairs
      |> Enum.group_by(fn {_, j} -> {j.virtual_key_id, j.session_id} end)
      |> Enum.map(fn {_, rows} ->
        Enum.sum(
          Enum.map(rows, fn {l, j} -> :math.pow(probability(j, question) - l.value, 2) end)
        ) / length(rows)
      end)

    if values != [], do: Enum.sum(values) / length(values)
  end

  @doc "Reads the recorded escalation or scalar probability for a question."
  @spec probability(Judgment.t(), String.t()) :: number() | nil
  def probability(judgment, "adequacy.escalate"),
    do: get_in(judgment.answers, ["adequacy", "probabilities", "escalate"])

  def probability(judgment, question), do: get_in(judgment.answers, [question, "noul"])
  defp value("0"), do: 0
  defp value("1"), do: 1
  defp value(v), do: v
  defp text?(s, max), do: is_binary(s) and byte_size(s) in 1..max
end
