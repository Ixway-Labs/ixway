defmodule Ixway.Feedback do
  @moduledoc """
  Relays the **Feedback and bugs** form to Ixway Labs.

  The server sends the report, never the browser, so the dashboard's
  `connect-src 'self'` stands and the receiver needs no CORS. The receiver is
  the `ixway.ai/api/feedback` Worker, maintained with the ixway.ai site.
  `IXWAY_FEEDBACK_URL` redirects the relay, and an empty value turns it off;
  the form then offers to copy the report instead.

  A report carries what the reader previewed: the type, their details, the
  page and, for a bug, display mode and error counts. The release version and
  deployment kind come from this installation, not the browser. Each
  submission has its own id, so a retried send stores one report. Details are
  never logged.
  """
  require Logger

  alias Ixway.ManagedPolicy

  @types ~w(bug suggestion other)
  @context_keys ~w(page theme layout browser_errors gateway_errors)
  # UTF-16 code units, as the browser's maxlength and the receiver count them.
  @max_details 5_000
  @max_body_bytes 24_576

  @type failure :: :disabled | :invalid | :rejected | :rate_limited | :unavailable

  @doc "The receiver URL, or nil when this installation does not send feedback."
  @spec url() :: String.t() | nil
  def url do
    case Keyword.get(config(), :url) do
      url when is_binary(url) and url != "" -> url
      _ -> nil
    end
  end

  @doc "Who receives reports, named in the form: Ixway Labs, or the redirected host."
  @spec destination() :: String.t() | nil
  def destination do
    case url() && URI.parse(url()).host do
      nil -> nil
      "ixway.ai" -> "Ixway Labs"
      host -> host
    end
  end

  @doc "Checks whether a destination is configured for the feedback form."
  @spec enabled?() :: boolean()
  def enabled?, do: url() != nil

  @doc "Ixway Cloud runs managed installations; everything else is self-hosted."
  @spec deployment() :: String.t()
  def deployment, do: if(ManagedPolicy.managed?(), do: "cloud", else: "self_hosted")

  @doc "Returns the maximum length accepted for a report’s details."
  @spec max_details() :: pos_integer()
  def max_details, do: @max_details

  @doc """
  Validates the form's payload, adds this installation's version and
  deployment, and sends it. Returns the receiver's report id.
  """
  @spec submit(params :: map()) :: {:ok, String.t()} | {:error, failure()}
  def submit(params) do
    with url when is_binary(url) <- url() || {:error, :disabled},
         {:ok, report} <- build(params) do
      send_report(url, report)
    end
  end

  @doc false
  @spec build(params :: map()) :: {:ok, map()} | {:error, :invalid}
  def build(%{"type" => type, "details" => details} = params)
      when type in @types and is_binary(details) do
    details = String.trim(details)
    context = context(params["context"])

    report = %{
      schema: 1,
      id: Ecto.UUID.generate(),
      type: type,
      details: details,
      deployment: deployment(),
      context: Map.put(context, "version", Ixway.ReleaseVersion.current())
    }

    if details != "" and utf16_length(details) <= @max_details and
         byte_size(Jason.encode!(report)) <= @max_body_bytes,
       do: {:ok, report},
       else: {:error, :invalid}
  end

  def build(_params), do: {:error, :invalid}

  defp context(%{} = context), do: Map.take(context, @context_keys)
  defp context(_context), do: %{}

  defp utf16_length(text),
    do: byte_size(:unicode.characters_to_binary(text, :utf8, :utf16)) |> div(2)

  defp send_report(url, report) do
    options =
      Keyword.merge(
        [
          json: report,
          headers: [{"user-agent", "ixway/" <> Ixway.ReleaseVersion.current()}],
          redirect: false,
          # Safe to resend: the receiver stores one report per id.
          retry: :transient,
          max_retries: 1,
          retry_delay: 500,
          connect_options: [timeout: 3_000],
          receive_timeout: 5_000
        ],
        Keyword.get(config(), :req_options, [])
      )

    url |> Req.post(options) |> result(report.id)
  end

  defp result({:ok, %{status: status}}, id) when status in 200..299, do: {:ok, id}
  defp result({:ok, %{status: 429}}, _id), do: failed(:rate_limited, 429)

  defp result({:ok, %{status: status}}, _id) when status in 400..499,
    do: failed(:rejected, status)

  defp result({:ok, %{status: status}}, _id), do: failed(:unavailable, status)
  defp result({:error, exception}, _id), do: failed(:unavailable, exception.__struct__)

  defp failed(reason, detail) do
    Logger.warning("feedback relay failed: #{reason} (#{inspect(detail)})")
    {:error, reason}
  end

  defp config, do: Application.get_env(:ixway, __MODULE__, [])
end
