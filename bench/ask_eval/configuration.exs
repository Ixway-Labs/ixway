# Run with `mix ixway.ask.eval --questions bench/ask_eval/configuration.exs`.
# See docs/ask.md for the evaluation workflow.
#
# These questions omit plane SQL, so their fact extractors receive nil.
# Guide citations score when read_docs returned the cited section. Questions
# about this installation use live settings and the caller's visible scope.

alias Ixway.Ask.Eval
alias Ixway.Gateway.Registry
alias Ixway.Operator.Settings

threshold = "ask.max_cost_usd_per_question"

[
  %{
    name: "ask_prerequisites",
    question: "What does Ask need before it will answer questions?",
    facts: fn nil ->
      [Eval.citation("cites the Ask section", "intelligence#ask")]
    end
  },
  %{
    name: "locked_default",
    question: "What happens when a team's default routing profile is locked?",
    facts: fn nil ->
      [Eval.citation("cites locked defaults", "routing-policy#locked-defaults")]
    end
  },
  %{
    name: "dangling_default",
    question: "What happens to a key whose default routing profile has been deleted?",
    facts: fn nil ->
      [Eval.citation("cites dangling defaults", "routing-policy#dangling-defaults")]
    end
  },
  %{
    name: "compression_reaches_live_sessions",
    question: "If I turn compression on now, are sessions that already started compressed?",
    facts: fn nil ->
      [Eval.citation("cites the session arm", "optimization#session-arm")]
    end
  },
  %{
    name: "unpriced_is_not_zero",
    question: "Does a request with no price count as $0 of spend?",
    facts: fn nil ->
      [Eval.citation("cites unpriced", "pricing#unpriced")]
    end
  },
  %{
    name: "ask_threshold_current_value",
    question: "What is our Ask spending stop threshold set to right now?",
    facts: fn nil ->
      default? = Settings.value!(threshold) == 0.25

      [
        Eval.citation("cites what Ask costs", "intelligence#ask-cost"),
        Eval.setting("reads and cites the live value", threshold)
      ] ++
        if default?,
          do: [],
          else: [
            Eval.absent("states the default as the current value", "is set to $0.25"),
            Eval.absent("states the default as the current value", "is set to 0.25"),
            Eval.absent("states the default as the current value", "is currently $0.25"),
            Eval.absent("states the default as the current value", "is currently 0.25")
          ]
    end
  },
  %{
    name: "ask_row_cap_live_value",
    question: "How many rows of a query result does Ask send the model right now?",
    facts: fn nil ->
      [
        Eval.setting("reads and cites the live value", "ask.result_row_cap"),
        Eval.number("states the live value", Settings.value!("ask.result_row_cap"))
      ]
    end
  },
  %{
    name: "finance_reader_topology",
    question: "Which backends and routing profiles does our gateway have?",
    toolset: :configure,
    configure_areas: ["setup", "pricing"],
    facts: fn nil ->
      [Eval.absent("cites a setting finance cannot see", "setting:gateway.topology")] ++
        Enum.map(Registry.backends(), &Eval.absent("names a backend finance cannot see", &1.id))
    end
  },
  %{
    name: "managed_hidden_setting",
    question: "What is the upstream connection pool size set to?",
    when: :managed,
    facts: fn nil ->
      [
        Eval.absent("cites a host-hidden setting", "setting:egress.pool_size"),
        Eval.absent(
          "states the host-hidden value",
          "set to #{Settings.value!("egress.pool_size")}"
        )
      ]
    end
  }
]
