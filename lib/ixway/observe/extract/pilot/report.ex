defmodule Ixway.Observe.Extract.Pilot.Report do
  @moduledoc """
  Pilot metrics separate incumbent agreement from independently reviewed quality.

  Every item, including failures and abstentions, is in the denominator. A
  threshold sweep reports risk and coverage by kind, axis and partition. Human
  labels must name their source and the exact input/schema revisions. They are
  not accepted for a different corpus or experimental vocabulary.
  """
  alias Ixway.Observe.Extract.Pilot.Schema
  alias Ixway.Routing.Intelligence.Config

  @doc "Identifies the frozen cohort a set of independent labels belongs to."
  @spec corpus_hash(corpus :: map()) :: String.t()
  def corpus_hash(corpus), do: Config.fingerprint(corpus)

  @doc "Builds a blank review tied to the corpus and the exact question revision."
  @spec review_template(corpus :: map(), schema :: map(), soft_products :: boolean()) :: map()
  def review_template(corpus, schema, soft_products) do
    %{
      "corpus_hash" => corpus_hash(corpus),
      "question_revision" => Schema.fingerprint(schema, soft_products),
      "source" => "human",
      "reviewer" => nil,
      "labels" =>
        Map.new(corpus["items"], fn item ->
          {item["id"],
           Map.new(Schema.questions(item["kind"], schema, soft_products), fn {axis, _q} ->
             {axis, nil}
           end)}
        end)
    }
  end

  @doc "Checks the reviewer, corpus, revision and allowed label choices before scoring."
  @spec validate_labels(
          labels :: map(),
          corpus :: map(),
          schema :: map(),
          soft_products :: boolean()
        ) :: :ok | {:error, atom()}
  def validate_labels(labels, corpus, schema, soft_products) do
    with true <- labels["corpus_hash"] == corpus_hash(corpus),
         true <- labels["question_revision"] == Schema.fingerprint(schema, soft_products),
         true <- labels["source"] == "human",
         reviewer when is_binary(reviewer) and byte_size(reviewer) > 0 <- labels["reviewer"],
         rows when is_map(rows) <- labels["labels"],
         true <- valid_rows?(rows, corpus, schema, soft_products) do
      :ok
    else
      _ -> {:error, :invalid_independent_labels}
    end
  end

  defp valid_rows?(rows, corpus, schema, soft_products) do
    items = Map.new(corpus["items"], &{&1["id"], &1})

    Enum.all?(rows, fn {id, axes} ->
      case items[id] do
        nil ->
          false

        item ->
          valid_axes?(axes, Schema.questions(item["kind"], schema, soft_products))
      end
    end)
  end

  defp valid_axes?(axes, questions) do
    is_map(axes) and
      Enum.all?(axes, fn {axis, value} ->
        question = questions[axis]

        not is_nil(question) and
          (is_nil(value) or List.keymember?(question["criteria"].values, value, 0))
      end)
  end

  @doc "Summarizes attempt coverage, latency, known costs and agreement with available labels."
  @spec run(corpus :: map(), results :: list(), labels :: map() | nil) :: map()
  def run(corpus, results, labels \\ nil) do
    by_id = Map.new(results, &{&1["id"], &1})
    predictions = Enum.map(corpus["items"], &{&1, by_id[&1["id"]]})
    priced = Enum.filter(results, &is_number(&1["cost_usd"]))

    %{
      "items" => length(predictions),
      "attempted" => length(results),
      "succeeded" => Enum.count(results, &(&1["status"] == "ok")),
      "failures" => Enum.count(results, &(&1["status"] == "error")),
      "latency_ms" => quantiles(Enum.map(results, & &1["latency_ms"])),
      "known_cost_usd" => Enum.sum(Enum.map(priced, & &1["cost_usd"])),
      "unpriced_attempts" => length(results) - length(priced),
      "quality_basis" =>
        if(labels,
          do: "independent human review",
          else: "no independent labels; agreement is not accuracy"
        ),
      "cohorts" => cohorts(predictions, labels)
    }
  end

  defp cohorts(predictions, labels) do
    for kind <- ~w(turn session),
        split <- ~w(calibration evaluation),
        axis <- axes(kind, predictions),
        into: %{} do
      rows =
        Enum.filter(predictions, fn {item, _result} ->
          item["kind"] == kind and item["split"] == split
        end)

      {Enum.join([kind, split, axis], "."), metrics(rows, axis, labels)}
    end
  end

  defp axes("session", _predictions), do: ~w(activity domain archetype outcome)

  defp axes("turn", predictions) do
    extra =
      predictions
      |> Enum.flat_map(fn {_item, result} -> Map.keys((result || %{})["answers"] || %{}) end)
      |> Enum.filter(&String.starts_with?(&1, "product."))
      |> Enum.uniq()
      |> Enum.sort()

    ~w(activity domain) ++ extra
  end

  defp metrics(rows, axis, labels) do
    comparison =
      Enum.filter(rows, fn {item, result} ->
        not item["baseline_stale"] and get_in(item, ["baseline", axis]) != nil and
          answer(result, axis) != nil
      end)

    reviewed =
      Enum.filter(rows, fn {item, _result} ->
        get_in(labels || %{}, ["labels", item["id"], axis]) != nil
      end)

    correct =
      Enum.count(reviewed, fn {item, result} ->
        prediction(item, result, axis) == get_in(labels, ["labels", item["id"], axis])
      end)

    %{
      "items" => length(rows),
      "baseline_comparable" => length(comparison),
      "baseline_agreement" =>
        ratio(
          Enum.count(comparison, fn {item, result} ->
            prediction(item, result, axis) == item["baseline"][axis]
          end),
          length(comparison)
        ),
      "human_reviewed" => length(reviewed),
      "accuracy_all_reviewed" => ratio(correct, length(reviewed)),
      "macro_f1" => macro_f1(reviewed, axis, labels),
      "brier" => brier(reviewed, axis, labels),
      "confusions" => confusions(reviewed, axis, labels),
      "thresholds" =>
        Enum.map([0.0, 0.5, 0.7, 0.8, 0.9, 0.95], &threshold(reviewed, axis, labels, &1))
    }
  end

  defp answer(nil, _axis), do: nil
  defp answer(result, axis), do: get_in(result, ["answers", axis])

  defp prediction(item, result, axis) do
    case answer(result, axis) do
      nil -> nil
      answer -> if(axis == "outcome", do: Schema.effective(answer, item), else: answer["choice"])
    end
  end

  defp threshold(rows, axis, labels, cut) do
    accepted =
      Enum.filter(rows, fn {item, result} ->
        a = answer(result, axis)

        a != nil and prediction(item, result, axis) != Schema.abstain() and
          Map.get(a["probabilities"], a["choice"], 0) >= cut
      end)

    correct =
      Enum.count(accepted, fn {item, result} ->
        prediction(item, result, axis) == labels["labels"][item["id"]][axis]
      end)

    %{
      "min_choice_probability" => cut,
      "accepted" => length(accepted),
      "coverage" => ratio(length(accepted), length(rows)),
      "error_rate" => ratio(length(accepted) - correct, length(accepted))
    }
  end

  defp macro_f1([], _axis, _labels), do: nil

  defp macro_f1(rows, axis, labels) do
    classes =
      rows |> Enum.map(fn {item, _} -> labels["labels"][item["id"]][axis] end) |> Enum.uniq()

    scores =
      Enum.map(classes, fn class ->
        tp =
          Enum.count(rows, fn {item, result} ->
            labels["labels"][item["id"]][axis] == class and
              prediction(item, result, axis) == class
          end)

        fp =
          Enum.count(rows, fn {item, result} ->
            labels["labels"][item["id"]][axis] != class and
              prediction(item, result, axis) == class
          end)

        fn_count =
          Enum.count(rows, fn {item, result} ->
            labels["labels"][item["id"]][axis] == class and
              prediction(item, result, axis) != class
          end)

        2 * tp / (2 * tp + fp + fn_count)
      end)

    Enum.sum(scores) / length(scores)
  end

  defp brier(rows, axis, labels) do
    scored =
      Enum.flat_map(rows, fn {item, result} ->
        case answer(result, axis) do
          nil ->
            []

          a ->
            truth = labels["labels"][item["id"]][axis]

            [
              Enum.sum(
                Enum.map(a["probabilities"], fn {option, probability} ->
                  (probability - if(option == truth, do: 1, else: 0)) ** 2
                end)
              )
            ]
        end
      end)

    if scored == [], do: nil, else: Enum.sum(scored) / length(scored)
  end

  defp confusions(rows, axis, labels) do
    rows
    |> Enum.map(fn {item, result} ->
      Jason.encode!([labels["labels"][item["id"]][axis], prediction(item, result, axis)])
    end)
    |> Enum.frequencies()
  end

  defp ratio(_value, 0), do: nil
  defp ratio(value, total), do: value / total
  defp quantiles([]), do: %{"p50" => nil, "p95" => nil}

  defp quantiles(values) do
    sorted = Enum.sort(values)

    %{
      "p50" => Enum.at(sorted, max(ceil(length(sorted) * 0.5) - 1, 0)),
      "p95" => Enum.at(sorted, max(ceil(length(sorted) * 0.95) - 1, 0))
    }
  end
end
