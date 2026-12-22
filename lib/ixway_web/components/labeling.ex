defmodule IxwayWeb.Labeling do
  @moduledoc """
  What a page says when a label or an analysis is missing, and where the
  reader goes to change it.

  Labels (a turn's description, a tool call's intent, a session's summary,
  the link from a work product to an output) come from background labeling
  an operator turns on in Settings; the flame graph and a request's place in
  its conversation come from background analysis that runs on its own. A
  page that shows an absence has to say *which* absence it is, and before
  this module each page said so in its own words, most of them a shell
  command or an environment variable the reader could not act on from the
  dashboard. This is the one place that answers: a state, one sentence for
  it, and the next step as a link to the control that changes it.

  Nothing here reads the database. The state is a configuration fact
  (`Ixway.Observe.Extract.configured_backend/0`), so a page resolves it at
  mount and the notice never waits on the read it explains.

  A command-line repair is never the primary step. Where the product has no
  control for one yet, `notice/1` renders it inside a collapsed note.
  """

  use Phoenix.Component
  use IxwayWeb, :verified_routes

  import IxwayWeb.CoreComponents, only: [icon: 1]
  import IxwayWeb.DashboardComponents, only: [info: 1]
  import IxwayWeb.DashboardMetrics, only: [percent: 1]

  alias Ixway.Observe.Extract
  alias Ixway.Observe.Extract.CallSelection
  alias Ixway.Operator.SettingPresentation

  @typedoc "Whether labeling has a backend to run on."
  @type state :: :off | :on

  @typedoc "Which absence a notice is about."
  @type topic ::
          :turns_pending
          | :calls_pending
          | :outputs_pending
          | :analysis_pending
          | {:session, :live | :pending | :off | :no_labeled_turns}

  @typedoc "One next step, as a link."
  @type step :: %{label: String.t(), href: String.t()}

  @typedoc """
  A repair the product has no control for yet: what it does, and the
  command an operator runs for it. Rendered collapsed, never as the step.
  """
  @type operator_note :: %{text: String.t(), command: String.t()}

  @typedoc "What a notice says."
  @type message :: %{text: String.t(), step: step() | nil, operator: operator_note() | nil}

  @doc "Whether labeling is on — a configured backend is the switch."
  @spec state() :: state()
  def state do
    case Extract.configured_backend() do
      :off -> :off
      {:ok, _backend} -> :on
    end
  end

  @doc """
  The Settings control for one labeling switch. Each lands on the setting's
  own row, which the settings page scrolls to and focuses.
  """
  @spec setting_path(setting :: :backend | :session_tier | :call_policy) :: String.t()
  def setting_path(:backend), do: row_path("extract.backend")
  def setting_path(:session_tier), do: row_path("extract.session_tier")
  def setting_path(:call_policy), do: row_path("extract.call_policy")

  # The tab that renders the setting, so the link lands without a redirect.
  defp row_path(key) do
    key
    |> SettingPresentation.area()
    |> IxwayWeb.Configure.setting_path()
    |> Kernel.<>("#setting-" <> String.replace(key, ".", "-"))
  end

  @doc """
  The maintenance job that repairs one kind of absence: labeling history
  recorded before labeling was on, or re-running analysis for a request or
  a session.
  """
  @spec operation_path(operation :: :extract | :reingest) :: String.t()
  def operation_path(:extract),
    do: IxwayWeb.Configure.path("operations") <> "#operation-card-extract"

  def operation_path(:reingest),
    do: IxwayWeb.Configure.path("operations") <> "#operation-card-reingest"

  @doc """
  The sentence and the next step for one absence under one state.

  Labeling being off outranks every labeling topic: nothing downstream of it
  can happen, so "not labeled yet" would promise something that is not
  coming. Analysis is not labeling and does not depend on it.
  """
  @spec message(topic :: topic(), state :: state()) :: message()
  def message(:analysis_pending, _state) do
    %{
      text:
        "Analysis runs in the background, usually within seconds of a request finishing, " <>
          "and this fills in by itself. If it never does, re-run analysis from Settings.",
      step: %{label: "Re-run analysis", href: operation_path(:reingest)},
      operator: nil
    }
  end

  def message(_topic, :off) do
    %{
      text:
        "Labeling is off, so nothing here has been described yet. Once it is on, each " <>
          "turn and tool call is described as traffic arrives.",
      step: %{label: "Turn on labeling in Settings", href: setting_path(:backend)},
      operator: nil
    }
  end

  def message(:turns_pending, :on) do
    %{
      text:
        "Not labeled yet. Each turn is labeled by itself shortly after it goes quiet; " <>
          "turns recorded before labeling was turned on need a one-off backfill.",
      step: %{label: "Label earlier turns", href: operation_path(:extract)},
      operator: nil
    }
  end

  def message(:calls_pending, :on) do
    if CallSelection.ranking_policy?() do
      %{
        text:
          "No labeled calls for this tool yet. Tool-call coverage is set to sample, so " <>
            "only each session's largest calls, failed calls and always-included tools " <>
            "are labeled.",
        step: %{label: "Change tool-call coverage", href: setting_path(:call_policy)},
        operator: nil
      }
    else
      %{
        text:
          "No labeled calls for this tool yet. Every eligible call is labeled shortly " <>
            "after its result arrives; calls recorded before labeling was turned on need " <>
            "a one-off backfill.",
        step: %{label: "Label earlier calls", href: operation_path(:extract)},
        operator: nil
      }
    end
  end

  def message(:outputs_pending, :on) do
    %{
      text:
        "No work product points here yet. Labeling links each work product it describes " <>
          "to the output it produced, as the producing turn is labeled.",
      step: nil,
      operator: %{
        text: "To link work products recorded earlier, run this on the gateway host:",
        command: "mix ixway.extract --relink-outputs"
      }
    }
  end

  def message({:session, :live}, :on) do
    %{
      text:
        "In progress. A session is summarized once it stops producing turns, so the " <>
          "summary never describes a conversation that is still moving.",
      step: nil,
      operator: nil
    }
  end

  def message({:session, :pending}, :on) do
    %{
      text:
        "Not summarized yet. This session has finished and its turns are labeled; its " <>
          "summary is written in the background shortly after it goes quiet. Sessions that " <>
          "finished before summaries were allowed need a one-off backfill.",
      step: %{label: "Summarize earlier sessions", href: operation_path(:extract)},
      operator: nil
    }
  end

  def message({:session, :off}, :on) do
    %{
      text:
        "Session summaries are off. A summary sends this session's turn descriptions and " <>
          "its opening line to the labeling backend, so it is a separate permission from " <>
          "labeling turns.",
      step: %{label: "Allow session summaries in Settings", href: setting_path(:session_tier)},
      operator: nil
    }
  end

  def message({:session, :no_labeled_turns}, :on) do
    %{
      text:
        "No turn in this session is labeled yet, so there is nothing to summarize from. " <>
          "The summary follows once its turns are labeled.",
      step: %{label: "Label earlier turns", href: operation_path(:extract)},
      operator: nil
    }
  end

  attr :id, :string, required: true
  attr :topic, :any, required: true, doc: "a `t:topic/0`"
  attr :state, :atom, default: nil, doc: "`:on` or `:off`; resolved from config when nil"
  attr :variant, :string, default: "alert", values: ~w(alert plain)
  attr :class, :any, default: nil
  attr :lead, :string, default: nil, doc: "what is absent, said before why"

  attr :coverage, :float,
    default: nil,
    doc:
      "the labeled share, 0.0 to 1.0, when the caller has it; the chip then reads `Labeling 62%`"

  attr :reader, :map,
    required: true,
    doc: """
    the reader's `IxwayWeb.AccessPolicy.link_admission/1`: the next step links
    only where its Configure page opens for them, and is plain text otherwise
    """

  slot :inner_block, doc: "page-specific context, appended after the sentence"

  @doc """
  One absence, as a compact status chip ("Labeling off", "Labeling 62%") with
  its explanation and next step behind an (i).

  The chip is a word, never colour alone. The sentence, the lead, the step
  link and the operator note all live in the popover, and keep the ids
  derived from `id`, so a test can follow them. `variant` is kept so existing
  callers compile; both render the chip.

  ## Examples

      <Labeling.notice id="session-summary-absent" topic={{:session, @summary.state}} state={@labeling} reader={@reader} />
      <Labeling.notice id="turns-labeling" topic={:turns_pending} state={@labeling} reader={@reader} variant="plain" />

  """
  @spec notice(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def notice(assigns) do
    state = assigns.state || state()

    assigns =
      assigns
      |> assign(:message, message(assigns.topic, state))
      |> then(&assign(&1, :step_open?, step_open?(&1.message, assigns.reader)))
      |> assign(:chip, chip(assigns.topic, state, assigns.coverage))

    ~H"""
    <span id={@id} class={["inline-flex items-center gap-1", @class]}>
      <span id={"#{@id}-chip"} class="badge badge-ghost badge-sm whitespace-nowrap">{@chip}</span>
      <%!-- The next step stays visible: an alert for state the reader must act on (R3). --%>
      <.link
        :if={@message.step && @step_open?}
        id={"#{@id}-step"}
        navigate={@message.step.href}
        class="link link-primary inline-flex items-center gap-1 text-sm font-medium"
      >
        {@message.step.label} <.icon name="hero-arrow-right" class="size-3.5" />
      </.link>
      <span
        :if={@message.step && !@step_open?}
        id={"#{@id}-step"}
        class="text-sm text-base-content/70"
      >
        {@message.step.label} (needs Configure access)
      </span>
      <.info id={"#{@id}-info"} label={"About: #{@chip}"}>
        <span class="block space-y-1">
          <span class="block">
            <span :if={@lead} id={"#{@id}-lead"} class="font-medium">{@lead}</span>
            <span id={"#{@id}-text"}>{@message.text}</span>
            {render_slot(@inner_block)}
          </span>
          <details :if={@message.operator} id={"#{@id}-operator"} class="text-xs">
            <summary class="cursor-pointer">For operators</summary>
            <span class="mt-1 block">
              {@message.operator.text} <code class="font-mono">{@message.operator.command}</code>
            </span>
          </details>
        </span>
      </.info>
    </span>
    """
  end

  # The chip's words. Labeling being off outranks every labeling topic, as it
  # does in `message/2`.
  @spec chip(topic :: topic(), state :: state(), coverage :: float() | nil) :: String.t()
  defp step_open?(%{step: %{href: href}}, reader), do: IxwayWeb.Drill.opens?(href, reader)
  defp step_open?(_message, _reader), do: false

  defp chip(:analysis_pending, _state, _coverage), do: "Analysis pending"
  defp chip(_topic, :off, _coverage), do: "Labeling off"

  defp chip(_topic, :on, coverage) when is_float(coverage),
    do: "Labeling #{percent(coverage)}"

  defp chip(:turns_pending, :on, _coverage), do: "Labeling pending"
  defp chip(:calls_pending, :on, _coverage), do: "Calls unlabeled"
  defp chip(:outputs_pending, :on, _coverage), do: "Outputs unlinked"
  defp chip({:session, :live}, :on, _coverage), do: "Summary in progress"
  defp chip({:session, :pending}, :on, _coverage), do: "Summary pending"
  defp chip({:session, :off}, :on, _coverage), do: "Summaries off"
  defp chip({:session, :no_labeled_turns}, :on, _coverage), do: "No labeled turns"
end
