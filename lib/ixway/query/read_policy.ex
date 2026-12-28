defmodule Ixway.Query.ReadPolicy do
  @moduledoc "Authoritative global read policy, checked off path before disclosure and retained-result delivery."
  alias Ixway.Operator.Settings
  alias Ixway.Org.Gate

  @keys ~w(query.enabled query.prose_visible query.max_window_days query.row_cap insights.individual_level insights.min_group_size insights.individual_narratives ask.include_content efficiency.detection)
  @topic "ixway:query:read_policy:effective"

  @doc "Lists the settings that can change query execution or disclosure. Efficiency detection is one: off hides its results at once."
  @spec keys() :: [String.t()]
  def keys, do: @keys

  @doc "Returns the notification topic for changes to the effective read policy."
  @spec topic() :: String.t()
  def topic, do: @topic

  @doc "Loads the effective query and insight limits from the primary store."
  @spec current() :: map()
  def current, do: Settings.current_values(@keys)

  @doc "Builds the individual visibility, group size and narrative limits for this policy."
  @spec gate(policy :: map()) :: Gate.t()
  def gate(policy) do
    %Gate{
      individual_level: policy["insights.individual_level"],
      min_group_size: policy["insights.min_group_size"],
      narratives: policy["insights.individual_narratives"]
    }
  end

  @doc "Translates the bound policy into planner limits and disclosure options."
  @spec planner_options(policy :: map()) :: keyword()
  def planner_options(policy) do
    [
      max_window_days: policy["query.max_window_days"],
      row_cap: policy["query.row_cap"],
      prose_visible: policy["query.prose_visible"],
      gate: gate(policy)
    ]
  end
end
