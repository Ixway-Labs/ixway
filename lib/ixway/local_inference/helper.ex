defmodule Ixway.LocalInference.Helper do
  @moduledoc """
  Frozen, bounded repository-helper workload with independent artifact checks.
  The client has one read-only tool over a task-owned directory and writes the
  final JSON itself. Model output cannot select a host path or execute a shell.
  Development and confirmation use distinct cases and session IDs. These four
  synthetic tasks establish only this narrow workflow's observed outcomes.
  """
  alias Ixway.Gateway.Qualification.{Cohort, Contract}

  @system "Use read_file to read the task file. Return only a JSON object with queue, retry, combined and source. combined is queue plus retry. Do not use Markdown."
  @path "config/settings.txt"
  @cases %{"dev-a" => {3, 2}, "dev-b" => {7, 4}, "confirm-a" => {8, 1}, "confirm-b" => {4, 9}}
  @tool %{
    "type" => "function",
    "function" => %{
      "name" => "read_file",
      "description" => "Read the approved task file",
      "parameters" => %{
        "type" => "object",
        "properties" => %{"path" => %{"type" => "string", "enum" => [@path]}},
        "required" => ["path"],
        "additionalProperties" => false
      }
    }
  }

  @doc "Fingerprints the frozen cases, tool contract, prompt and helper implementation."
  @spec revision() :: String.t()
  def revision,
    do: Contract.digest({1, @system, @path, @cases, @tool, __MODULE__.module_info(:md5)})

  @doc "Returns the case IDs assigned to the requested trial split."
  @spec cases(String.t()) :: [String.t()]
  def cases("development"), do: ~w(dev-a dev-b)
  def cases("confirmation"), do: ~w(confirm-a confirm-b)
  def cases(_), do: []

  @doc "Renders the deterministic file the helper may read for a case."
  @spec contents(String.t()) :: String.t()
  def contents(id) do
    {queue, retry} = Map.fetch!(@cases, id)

    if String.starts_with?(id, "confirm-"),
      do: Jason.encode!(%{"queue" => queue, "retry" => retry}),
      else: "queue=#{queue}\nretry=#{retry}\n"
  end

  @doc "Builds the frozen opening request for one case and model."
  @spec body(String.t(), String.t()) :: map()
  def body(id, model) do
    %{
      "model" => model,
      "max_tokens" => 256,
      "stream" => false,
      "temperature" => 0,
      "tools" => [@tool],
      "messages" => [
        %{"role" => "system", "content" => @system},
        %{
          "role" => "user",
          "content" =>
            "Read #{@path} (SHA-256 #{input_hash(id)}) and return its values, their sum and the source path."
        }
      ]
    }
  end

  defp input_hash(id), do: :crypto.hash(:sha256, contents(id)) |> Base.encode16(case: :lower)

  @doc "Checks the opening request and any follow-up against the single permitted tool exchange."
  @spec allowed?(String.t(), map(), String.t()) :: boolean()
  def allowed?(id, body, model) do
    opening = body(id, model)
    messages = body["messages"]

    Map.delete(body, "messages") == Map.delete(opening, "messages") and
      is_list(messages) and Enum.take(messages, 2) == opening["messages"] and
      allowed_history?(Enum.drop(messages, 2), id) and match?({:ok, _}, Cohort.project(body))
  rescue
    _ in [KeyError, FunctionClauseError] -> false
  end

  defp allowed_history?([], _id), do: true

  defp allowed_history?(
         [
           %{"role" => "assistant", "tool_calls" => [call]},
           %{"role" => "tool", "content" => content}
         ],
         id
       ),
       do: tool_path(call) == {:ok, @path} and content == contents(id)

  defp allowed_history?(_, _id), do: false

  @doc "Accepts only a read of the fixture path with no extra tool arguments."
  @spec tool_path(map()) :: {:ok, String.t()} | {:error, atom()}
  def tool_path(%{
        "type" => "function",
        "function" => %{"name" => "read_file", "arguments" => args}
      }) do
    case Cohort.decode(args) do
      {:ok, %{"path" => @path} = parsed} when map_size(parsed) == 1 -> {:ok, @path}
      _ -> {:error, :tool_not_granted}
    end
  end

  def tool_path(_), do: {:error, :tool_not_granted}

  @doc "Checks actual tool use and the final artifact against the case’s expected values."
  @spec check(String.t(), String.t(), boolean()) :: boolean()
  def check(id, output, used_tool) do
    {queue, retry} = Map.fetch!(@cases, id)

    expected = %{
      "queue" => queue,
      "retry" => retry,
      "combined" => queue + retry,
      "source" => @path
    }

    used_tool and Cohort.decode(output) == {:ok, expected}
  end
end
