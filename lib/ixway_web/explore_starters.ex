defmodule IxwayWeb.ExploreStarters do
  @moduledoc """
  The questions `/explore` opens on, so the page is never a blank form.

  Each entry is a plain wire spec — exactly what `Ixway.Query.Spec.parse/1`
  reads, what the API takes and what Ask writes — under a title a person
  would actually say out loud. Clicking one runs it and leaves the builder
  holding it, which is the intended way in: read a real question, then take
  it apart.

  Pure data, and deliberately so. A starter names measures and dimensions
  `Ixway.Query.Model.Surface` has to publish, and nothing here checks that
  at compile time; `IxwayWeb.ExploreStartersTest` parses and plans every
  one of them, so a measure renamed out from under a starter fails the
  suite rather than presenting the reader with a broken link.

  Groups are ordered as listed and rendered in that order.
  """

  @type starter :: %{
          id: String.t(),
          group: String.t(),
          title: String.t(),
          spec: map()
        }

  @week %{"window" => "week"}

  @starters [
    ## Where the money goes
    %{
      id: "spend-by-model",
      group: "Where the money goes",
      title: "What each model cost this week",
      spec: %{
        "from" => "requests",
        "time_range" => @week,
        "group_by" => ["model"],
        "aggregate" => [%{"sum" => "cost_usd"}, %{"count" => true}],
        "order_by" => [%{"sum_cost_usd" => "desc"}],
        "shape" => "bar"
      }
    },
    %{
      id: "spend-over-time",
      group: "Where the money goes",
      title: "How spend moved, day by day",
      spec: %{
        "from" => "requests",
        "time_range" => %{"window" => "month"},
        "group_by" => [%{"time" => "day"}],
        "aggregate" => [%{"sum" => "cost_usd"}],
        "order_by" => [%{"time" => "asc"}],
        "shape" => "timeseries"
      }
    },
    %{
      id: "spend-by-person",
      group: "Where the money goes",
      title: "What each person spent",
      spec: %{
        "from" => "requests",
        "time_range" => @week,
        "group_by" => ["user"],
        "aggregate" => [%{"sum" => "cost_usd"}, %{"count" => true}],
        "order_by" => [%{"sum_cost_usd" => "desc"}],
        "limit" => 25,
        "shape" => "table"
      }
    },
    %{
      id: "spend-by-application",
      group: "Where the money goes",
      title: "What each application cost",
      spec: %{
        "from" => "requests",
        "time_range" => @week,
        "group_by" => ["application"],
        "aggregate" => [%{"sum" => "cost_usd"}],
        "order_by" => [%{"sum_cost_usd" => "desc"}],
        "shape" => "bar"
      }
    },
    %{
      id: "spend-by-workflow",
      group: "Where the money goes",
      title: "Recorded request spend by workflow",
      spec: %{
        "from" => "requests",
        "time_range" => @week,
        "where" => %{"workflow" => %{"exists" => true}},
        "group_by" => ["workflow"],
        "aggregate" => [%{"sum" => "cost_usd"}, %{"count" => true}],
        "order_by" => [%{"sum_cost_usd" => "desc"}],
        "shape" => "table"
      }
    },
    %{
      id: "skills-and-workflows",
      group: "Who is doing what",
      title: "Skill and workflow tool activations",
      spec: %{
        "from" => "tool_calls",
        "time_range" => @week,
        "where" => %{"invoked_kind" => %{"in" => ["skill", "workflow"]}},
        "group_by" => ["invoked_kind", "invoked_name"],
        "aggregate" => [%{"count" => true}],
        "order_by" => [%{"count" => "desc"}],
        "shape" => "bar"
      }
    },
    %{
      id: "people-spend",
      group: "Who is doing what",
      title: "What each attributed person spent",
      spec: %{
        "from" => "requests",
        "time_range" => @week,
        "group_by" => ["principal"],
        "aggregate" => [%{"sum" => "cost_usd"}, %{"count" => true}],
        "order_by" => [%{"sum_cost_usd" => "desc"}],
        "shape" => "table"
      }
    },

    ## What it is costing you
    %{
      id: "waste-replay",
      group: "What it is costing you",
      title: "Prompt tokens re-sent that a cache had already seen",
      spec: %{
        "from" => "requests",
        "time_range" => @week,
        "group_by" => ["model"],
        "aggregate" => [
          %{"sum" => "replay_tokens"},
          %{"sum" => "replay_overpay_usd"},
          %{"sum" => "input_tokens"},
          %{"sum" => "cost_usd"}
        ],
        "order_by" => [%{"sum_replay_overpay_usd" => "desc"}],
        "shape" => "table"
      }
    },
    %{
      id: "waste-interrupted",
      group: "What it is costing you",
      title: "Output generated after the client walked away",
      spec: %{
        "from" => "requests",
        "time_range" => @week,
        "group_by" => ["model"],
        "aggregate" => [
          %{"sum" => "interrupted_output_tokens"},
          %{"sum" => "output_tokens"},
          %{"sum" => "interrupted_output_usd"},
          %{"sum" => "cost_usd"}
        ],
        "order_by" => [%{"sum_interrupted_output_usd" => "desc"}],
        "shape" => "table"
      }
    },
    %{
      id: "waste-tool-defs",
      group: "What it is costing you",
      title: "Tool definitions no turn ever called",
      spec: %{
        "from" => "requests",
        "time_range" => @week,
        "group_by" => ["application"],
        "aggregate" => [
          %{"sum" => "unused_tool_def_tokens"},
          %{"sum" => "input_tokens"},
          %{"sum" => "unused_tool_def_usd"},
          %{"sum" => "cost_usd"}
        ],
        "order_by" => [%{"sum_unused_tool_def_usd" => "desc"}],
        "shape" => "table"
      }
    },
    %{
      id: "waste-cache-misses",
      group: "What it is costing you",
      title: "Why the prompt cache missed",
      spec: %{
        "from" => "requests",
        "time_range" => @week,
        "group_by" => ["cache_miss_class"],
        "aggregate" => [%{"count" => true}],
        "order_by" => [%{"count" => "desc"}],
        "shape" => "pie"
      }
    },

    ## How it is performing
    %{
      id: "perf-ttft",
      group: "How it is performing",
      title: "Which models answer slowest (p95 to first token)",
      spec: %{
        "from" => "requests",
        "time_range" => @week,
        "group_by" => ["model"],
        "aggregate" => [%{"p95" => "ttft_ms"}, %{"count" => true}],
        "order_by" => [%{"p95_ttft_ms" => "desc"}],
        "shape" => "bar"
      }
    },
    %{
      id: "perf-errors",
      group: "How it is performing",
      title: "Where errors are coming from",
      spec: %{
        "from" => "requests",
        "time_range" => @week,
        "group_by" => ["backend", "status"],
        "aggregate" => [%{"count" => true}, %{"error_rate" => true}],
        "order_by" => [%{"count" => "desc"}],
        "shape" => "table"
      }
    },
    %{
      id: "perf-duration-spread",
      group: "How it is performing",
      title: "How request duration is spread",
      spec: %{
        "from" => "requests",
        "time_range" => @week,
        "aggregate" => [%{"avg" => "duration_ms"}],
        "shape" => "histogram",
        "bins" => 20
      }
    },

    ## Who is doing what
    %{
      id: "who-models",
      group: "Who is doing what",
      title: "Which models the traffic actually uses",
      spec: %{
        "from" => "requests",
        "time_range" => @week,
        "group_by" => ["model"],
        "aggregate" => [%{"count" => true}],
        "order_by" => [%{"count" => "desc"}],
        "shape" => "pie"
      }
    },
    %{
      id: "who-sessions",
      group: "Who is doing what",
      title: "The busiest sessions, and what they cost",
      spec: %{
        "from" => "sessions",
        "time_range" => @week,
        "group_by" => ["user"],
        "aggregate" => [
          %{"count" => true},
          %{"sum" => "request_count"},
          %{"sum" => "tree_total_tokens"}
        ],
        "order_by" => [%{"sum_tree_total_tokens" => "desc"}],
        "limit" => 25,
        "shape" => "table"
      }
    },
    %{
      id: "who-work",
      group: "Who is doing what",
      title: "What kind of work each session was",
      spec: %{
        "from" => "sessions",
        "time_range" => %{"window" => "month"},
        "group_by" => ["archetype"],
        "aggregate" => [%{"count" => true}],
        "order_by" => [%{"count" => "desc"}],
        "shape" => "bar"
      }
    }
  ]

  @doc "Every starter, in declaration order."
  @spec all() :: [starter()]
  def all, do: @starters

  @doc "The starters by group, groups in declaration order."
  @spec by_group() :: [{String.t(), [starter()]}]
  def by_group do
    @starters
    |> Enum.group_by(& &1.group)
    |> Enum.sort_by(fn {group, _} -> Enum.find_index(groups(), &(&1 == group)) end)
  end

  @doc "The group names, in declaration order."
  @spec groups() :: [String.t()]
  def groups, do: @starters |> Enum.map(& &1.group) |> Enum.uniq()

  @doc "One starter by id, or `nil`."
  @spec get(id :: String.t()) :: starter() | nil
  def get(id) when is_binary(id), do: Enum.find(@starters, &(&1.id == id))
end
