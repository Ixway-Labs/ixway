defmodule Ixway.Routing.Intelligence.QuestionSet do
  @moduledoc "System One wire questions. Choice criteria keep their rubric order."

  @doc "Builds a choice question that preserves the rubric’s criterion order on the wire."
  @spec choice(instructions :: term(), criteria :: [{String.t(), term()}]) :: map()
  def choice(instructions, criteria) do
    %{
      "type" => "choice",
      "instructions" => instructions,
      "criteria" => Jason.OrderedObject.new(criteria)
    }
  end

  @doc "Builds a scalar NOUL question from the supplied instructions."
  @spec noul(instructions :: term()) :: map()
  def noul(instructions), do: %{"type" => "noul", "instructions" => instructions}

  @doc "Validate and normalize questions submitted to the public System One endpoint."
  @spec prepare(questions :: term()) :: {:ok, map()} | {:error, :invalid_request}
  def prepare(questions) when is_map(questions) and map_size(questions) > 0 do
    Enum.reduce_while(questions, {:ok, %{}}, fn {id, question}, {:ok, acc} ->
      with true <- is_binary(id) and String.trim(id) != "",
           {:ok, question} <- prepare_question(question) do
        {:cont, {:ok, Map.put(acc, id, question)}}
      else
        _ -> {:halt, {:error, :invalid_request}}
      end
    end)
  end

  def prepare(_), do: {:error, :invalid_request}

  @doc "Compare the System One distribution to the submitted rubric after ReqLLM validation."
  @spec valid_answer?(question :: map(), answer :: term()) :: boolean()
  def valid_answer?(%{"type" => "noul"}, %{"type" => "noul", "noul" => value}),
    do: probability?(value)

  def valid_answer?(
        %{"type" => "choice", "criteria" => %Jason.OrderedObject{values: criteria}},
        %{"type" => "choice", "confidence" => confidence, "probabilities" => probabilities}
      ),
      do:
        probability?(confidence) and
          distribution?(probabilities, Enum.map(criteria, &elem(&1, 0)))

  def valid_answer?(
        %{"type" => "score", "criteria" => criteria},
        %{
          "type" => "score",
          "confidence" => confidence,
          "probabilities" => probabilities,
          "legend" => legend
        }
      ) do
    labels = Enum.map(0..(length(criteria) - 1), &Integer.to_string/1)
    probability?(confidence) and domain?(legend, labels) and distribution?(probabilities, labels)
  end

  def valid_answer?(_, _), do: false

  defp prepare_question(%{"type" => type} = question) when is_binary(type) do
    with true <- String.trim(type) != "" and description?(question["instructions"]),
         {:ok, criteria} <- prepare_criteria(type, question["criteria"]) do
      question =
        if is_nil(question["instructions"]),
          do: Map.delete(question, "instructions"),
          else: question

      {:ok,
       if(is_nil(criteria),
         do: Map.delete(question, "criteria"),
         else: Map.put(question, "criteria", criteria)
       )}
    else
      _ -> {:error, :invalid_request}
    end
  end

  defp prepare_question(_), do: {:error, :invalid_request}

  defp prepare_criteria("choice", criteria)
       when is_map(criteria) and map_size(criteria) in 2..255 do
    if Enum.all?(criteria, fn {key, value} ->
         is_binary(key) and String.trim(key) != "" and description?(value)
       end),
       do: {:ok, criteria |> Enum.sort() |> Jason.OrderedObject.new()},
       else: {:error, :invalid_request}
  end

  defp prepare_criteria("noul", criteria) when criteria in [nil, []], do: {:ok, nil}

  defp prepare_criteria("noul", criteria) when is_map(criteria) and map_size(criteria) > 0 do
    if Enum.all?(criteria, fn {key, value} -> key in ~w(true false) and description?(value) end),
      do: {:ok, criteria},
      else: {:error, :invalid_request}
  end

  defp prepare_criteria("score", criteria) when is_list(criteria) and length(criteria) in 2..10 do
    if Enum.all?(criteria, &(not is_nil(&1) and description?(&1))),
      do: {:ok, criteria},
      else: {:error, :invalid_request}
  end

  defp prepare_criteria(type, _criteria) when type in ~w(noul choice score),
    do: {:error, :invalid_request}

  defp prepare_criteria(_type, criteria), do: {:ok, criteria}

  defp description?(value) when is_binary(value), do: String.trim(value) != ""
  defp description?(value), do: is_nil(value) or is_map(value) or is_list(value)

  defp domain?(values, labels) when is_map(values),
    do: MapSet.new(Map.keys(values)) == MapSet.new(labels)

  defp domain?(_, _), do: false

  defp distribution?(values, labels),
    do:
      domain?(values, labels) and Enum.all?(Map.values(values), &probability?/1) and
        abs(Enum.sum(Map.values(values)) - 1.0) <= 0.02 + 1.0e-12

  defp probability?(value), do: is_number(value) and value >= 0 and value <= 1
end
