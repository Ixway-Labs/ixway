defmodule Mix.Tasks.Ixway.Gen.Key do
  @shortdoc "Mints a gateway virtual key and prints the plaintext token once"

  @moduledoc """
  Mints a gateway key.

  In a browser, get a key from **Connect a harness** (`/me/keys/connect`): it
  mints the key with configuration ready to paste for Claude Code, Codex or an
  SDK, including harnesses that keep their own provider login. For a plain key
  with a budget or rate limit, use **Settings › Access › Credentials**
  (`/configure/access?tab=credentials`). This task is the headless path — CI,
  provisioning scripts, a box with no browser.

  Only the SHA-256 of the token is stored; the plaintext is printed exactly
  once (here or in the browser) and is not recoverable afterwards.

      $ mix ixway.gen.key --name ci-bot
      $ mix ixway.gen.key --name team-client --budget-usd 25 --budget-window monthly
      $ mix ixway.gen.key --name agent --rpm-limit 60 --tpm-limit 200000
      $ mix ixway.gen.key --name scrubbed --no-raw-capture
      $ mix ixway.gen.key --name regulated --privacy-mode
      $ mix ixway.gen.key --name labeler --role extraction
      $ mix ixway.gen.key --name ladder --role classification
      $ mix ixway.gen.key --name ask --role ask
      $ mix ixway.gen.key --name claude-code --default-intent ixway/auto
      $ mix ixway.gen.key --name policy-debug --policy-override

  ## Options

    * `--name` - unique key name (required)
    * `--budget-usd` - soft budget limit in USD (optional; enforcement reads
      recorded spend)
    * `--budget-window` - one of `daily`, `weekly`, `monthly`; required when
      `--budget-usd` is set, and invalid without it
    * `--rpm-limit` - optional requests per fixed UTC minute
    * `--tpm-limit` - optional provider tokens per fixed UTC minute
    * `--no-raw-capture` / `--raw-capture` - whether to retain verbatim
      request/response bodies for requests made with this key. Omitted, the
      instance's New key capture setting decides (on by default). When that
      setting locks new keys on or off, the opposite is refused.
    * `--privacy-mode` - store no bodies and label none of this key's traffic
      (ADR-0280). Spend, tokens and conversation structure are still recorded.
    * `--default-intent` - name of a configured intent every plain model this
      key requests is routed through, so a harness that sends a fixed model
      name is routed without being reconfigured. An operator-declared alias
      still wins, and an intent this deployment does not have is ignored at
      request time (the client's own model is routed) rather than refusing
      the key's traffic. Not checked here: intents are config, and this task
      may run before the deployment that serves them is configured.
    * `--policy-override` - lets this key's `x-ixway-policy` header switch to
      any declared routing policy, leaving `default_policy` or a holdout. An
      ordinary key's header may only add engine exclusions. For a bench or an
      operator's debugging key.
    * `--role` - flags a key minted for an ixway-originated purpose;
      `extraction` marks the labeling loop (classified
      `ixway_extraction`), `classification` marks the classification ladder's
      escalation calls (classified `ixway_classification`), `ask` marks
      the Ask loop's loopback questions (classified `ixway_ask`, ADR-0069),
      and `routing` marks the classifier strategy's judge calls (classified
      `ixway_routing`, ADR-0089).
      All four are excluded from threads and from extraction eligibility,
      and all four net as ixway-consumed spend (ADR-0030, ADR-0009). An
      `ask` key defaults to `--no-raw-capture`: the `ask_questions` audit
      row is its durable record, not a capture per turn. Omit for ordinary
      client keys.

  """

  use Mix.Task

  alias Ixway.Admin
  alias Ixway.Operator.SettingPresentation

  @switches [
    name: :string,
    budget_usd: :string,
    budget_window: :string,
    rpm_limit: :integer,
    tpm_limit: :integer,
    raw_capture: :boolean,
    privacy_mode: :boolean,
    role: :string,
    default_intent: :string,
    policy_override: :boolean
  ]

  @impl Mix.Task
  def run(args) do
    {opts, _argv} = OptionParser.parse!(args, strict: @switches)

    case Keyword.fetch(opts, :name) do
      {:ok, _name} ->
        create(opts)

      :error ->
        Mix.raise("mix ixway.gen.key requires --name. Run `mix help ixway.gen.key` for usage.")
    end
  end

  defp create(opts) do
    Mix.Task.run("app.start")

    attrs =
      opts
      |> Keyword.take([
        :name,
        :budget_usd,
        :budget_window,
        :rpm_limit,
        :tpm_limit,
        :raw_capture,
        :privacy_mode,
        :role,
        :default_intent,
        :policy_override
      ])
      |> Map.new()
      |> default_ask_capture()

    case Ixway.Changes.with_source("task", fn -> Admin.create_key(attrs) end) do
      {:ok, key, token} ->
        print_key(key, token)

      {:error, changeset} ->
        Mix.raise("key creation failed:\n" <> format_errors(changeset))
    end
  end

  # ADR-0069: an ask key's loopback body carries the system prompt, the
  # question and every tool result; the audit row is the record, so capture
  # is off unless the operator asks for it.
  defp default_ask_capture(%{role: "ask"} = attrs), do: Map.put_new(attrs, :raw_capture, false)
  defp default_ask_capture(attrs), do: attrs

  defp print_key(key, token) do
    shell = Mix.shell()

    shell.info("Created virtual key #{inspect(key.name)}\n")
    shell.info("  Token: #{token}\n")
    shell.error("  WARNING: this token is shown once and cannot be recovered. Store it now.")
    shell.info("")
    shell.info("  Budget:         #{budget_summary(key)}")
    shell.info("  Raw capture:    #{if key.raw_capture, do: "enabled", else: "disabled"}")
    shell.info("  Role:           #{key.role || "none (client key)"}")

    if key.policy_override,
      do: shell.info("  Policy header:  may switch routing policy (--policy-override)")

    shell.info("  Default intent: #{key.default_intent || "none (client names the model)"}")

    cond do
      key.privacy_mode -> warn_private(shell)
      not key.raw_capture -> warn_no_capture(shell)
      true -> :ok
    end
  end

  defp warn_private(shell) do
    shell.info("")

    shell.error(
      "  WARNING: privacy mode is on (ADR-0280). " <>
        SettingPresentation.privacy_mode_warning()
    )
  end

  # What a key with capture off does and does not get.
  #
  # Deliberately **not** conditional on `Extract.ephemeral_tier?/0`, unlike the
  # same warning on `/settings`. That switch is usually configured through the
  # environment, and a `mix` shell inherits none of the server's `IXWAY_*`
  # variables — so a task that read it would confidently report the tier off on
  # a deployment where it is on, which is worse than saying less. The settings
  # page runs in the server process and does read it.
  defp warn_no_capture(shell) do
    shell.info("")

    shell.error(
      "  WARNING: raw capture is disabled, so this key's request bodies are not\n" <>
        "  stored. Threads, turns, tool calls, the flame graph and replay structure\n" <>
        "  are still built from block identities (ADR-0278). The request inspector,\n" <>
        "  replay text and outputs read from tool results need stored bodies."
    )

    shell.info("")

    shell.info(
      "  Whether it produces turn and session summaries depends on a second\n" <>
        "  switch this task cannot read (a mix shell does not inherit the server's\n" <>
        "  IXWAY_* environment):\n" <>
        "\n" <>
        "    extract.ephemeral ON   (the default) turns, tool calls and sessions\n" <>
        "                           labeled from the request bytes in memory; only\n" <>
        "                           the label is stored (ADR-0072, ADR-0279).\n" <>
        "    extract.ephemeral OFF  structure without labels — the metadata-only tier.\n" <>
        "\n" <>
        "  /settings states which of the two this deployment is in. The other way\n" <>
        "  to get insight without indefinite retention is to leave capture on and\n" <>
        "  set retention.raw_capture_days / retention.forget_content_days — labels\n" <>
        "  are memoized derivations and survive the sweep."
    )
  end

  defp budget_summary(%{budget_usd: nil}), do: "none"

  defp budget_summary(%{budget_usd: budget, budget_window: window}) do
    "$#{Decimal.to_string(budget, :normal)} per #{window} window (soft limit)"
  end

  defp format_errors(changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {message, opts} ->
      Regex.replace(~r"%{(\w+)}", message, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
    |> Enum.map_join("\n", fn {field, messages} ->
      "  #{field}: #{Enum.join(messages, ", ")}"
    end)
  end
end
