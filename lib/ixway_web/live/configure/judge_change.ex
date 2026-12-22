defmodule IxwayWeb.Configure.JudgeChange do
  @moduledoc """
  A System One judge connection edit staged in Gateway › Routing ›
  Judges' draft (`IxwayWeb.Configure.ReviewObject`, ADR-0248 decision 2).

  The payload is the judge form's parameters and the name the judge was
  opened under (`nil` for a new one). It carries credential *references*
  only: a new secret is stored in the vault first, through its own consent
  step, so a draft that rides a sign-in cookie never holds a key. The
  revision is `Ixway.Routing.Intelligence.Config.fingerprint/1` of the stored
  judge as the editor read it. Deletion instead carries `%{delete: name}`
  at the reviewed revision and commits through `delete_checked/3`.

  `commit/2` writes through `Ixway.Operator.SystemOneProfiles.put_checked/5`,
  the write a `judge.put` plan uses: it re-checks the viewer's authority for
  `routing.system_one.profiles` (assurance included) and refuses a judge
  that changed since it was staged.
  """

  @behaviour IxwayWeb.Configure.ReviewObject

  alias Ixway.Operator.SystemOneProfiles
  alias Ixway.Routing.Intelligence.Config

  # The fields the review dialog names, in the editor's words.
  @fields [
    {"enabled", "Enabled"},
    {"provider", "Provider"},
    {"model", "Model"},
    {"base_url", "Endpoint"},
    {"residency", "Location"},
    {"credential_kind", "Credential source"},
    {"credential_name", "Credential"},
    {"api_enabled", "Public API"},
    {"return_meta", "Retain runtime identity and timings"},
    {"resource_key", "Physical resource binding"},
    {"threshold", "Candidate threshold"},
    {"answer_threshold", "Answer threshold"},
    {"max_age_ms", "Evidence freshness (ms)"},
    {"timeout_ms", "Timeout (ms)"},
    {"max_request_bytes", "Maximum evaluation bytes"},
    {"epoch", "Policy epoch"},
    {"sample_rate", "Sampling rate"},
    {"max_queue_age_ms", "Maximum queued age (ms)"},
    {"max_concurrent", "Concurrent calls"},
    {"calls_per_minute", "Calls per minute"},
    {"failure_limit", "Errors before suppression"},
    {"reservation_usd", "Reservation per call"},
    {"daily_budget_usd", "Daily budget"},
    {"input_rate", "Input rate"},
    {"output_rate", "Output rate"},
    {"rate_source", "Rate source"},
    {"cards_json", "Capability cards"}
  ]

  @doc "The draft key for a judge opened under `name`, or a new one."
  @spec key(name :: String.t() | nil) :: String.t()
  def key(name) when name in [nil, ""], do: "routing:judge:new"
  def key(name), do: "routing:judge:" <> name

  @doc "The stored judge's revision, or nil for one not stored."
  @spec revision(name :: String.t() | nil) :: String.t() | nil
  def revision(name), do: SystemOneProfiles.revision(name)

  @doc "The form the stored judge `name` opens with, or the defaults for a new one."
  @spec saved_form(name :: String.t() | nil) :: map() | nil
  def saved_form(name) when name in [nil, ""], do: nil

  def saved_form(name) do
    case Config.fetch(name) do
      {:ok, profile} -> SystemOneProfiles.form(name, profile)
      _missing -> nil
    end
  end

  @doc "The fields the draft changes, as `{label, before, after}`."
  @spec changes(saved :: map() | nil, params :: map()) :: [{String.t(), String.t(), String.t()}]
  def changes(saved, params) do
    saved = saved || SystemOneProfiles.defaults()

    for {field, label} <- @fields,
        Map.has_key?(params, field),
        text(saved[field]) != text(params[field]) do
      if field == "cards_json",
        do: {label, "previous cards", "edited cards"},
        else: {label, text(saved[field]), text(params[field])}
    end
  end

  @impl true
  def review_entry(%{payload: %{delete: name}}) do
    %{
      label: "Delete judge " <> name,
      scope: "Instance",
      before: name,
      after: "Deleted",
      consequences: [
        "Routing profiles must stop referencing this judge first.",
        "Stored credentials, evaluation evidence and usage history are kept."
      ]
    }
  end

  def review_entry(%{payload: %{original: original, params: params}}) do
    saved = saved_form(original)
    changes = changes(saved, params)
    name = params["name"] || original || "(unnamed)"

    %{
      label: "Judge " <> name,
      scope: "Instance",
      before:
        if(saved,
          do: Enum.map_join(changes, " · ", fn {l, b, _} -> "#{l} #{b}" end),
          else: "new judge"
        ),
      after:
        if(saved,
          do: Enum.map_join(changes, " · ", fn {l, _, a} -> "#{l} #{a}" end),
          else: "#{params["provider"]} · #{params["model"]}"
        ),
      consequences:
        Enum.filter(
          [
            (params["enabled"] in [true, "true"] and
               !(saved && saved["enabled"] in [true, "true"])) &&
              "Enabled, it makes paid background evaluations for every routing profile that " <>
                "uses it, including in Shadow."
          ],
          &is_binary/1
        )
    }
  end

  @impl true
  def commit(scope, %{payload: %{delete: name}, revision: revision}),
    do: SystemOneProfiles.delete_checked(scope, name, revision)

  def commit(scope, %{payload: %{original: original, params: params}, revision: revision}) do
    # A field refusal reaches the review dialog as the sentence the form
    # would have shown beside the field.
    case SystemOneProfiles.put_checked(scope, original, params, revision) do
      {:error, {:validation, errors}} -> {:error, errors |> Map.values() |> Enum.join(" ")}
      result -> result
    end
  end

  defp text(nil), do: "—"
  defp text(true), do: "on"
  defp text(false), do: "off"
  defp text("true"), do: "on"
  defp text("false"), do: "off"
  defp text(value), do: to_string(value)
end
