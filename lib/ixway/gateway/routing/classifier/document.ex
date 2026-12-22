defmodule Ixway.Gateway.Routing.Classifier.Document do
  @moduledoc """
  The two operator-owned files the judge is prompted with — the forecasting
  prompt and the capability card — loaded once at intent load, revisioned by
  content hash, and read on the request path as a memory lookup.

  ADR-0089 decision 2: the card describes a *specific* efficient model's
  limits, so a card written for someone else's pool is worse than none. ixway
  ships the seam and a documented starting pair under
  `priv/routing/classifier/`; the text is the operator's. What ixway owns is
  the discipline around it — **a revision identifier is recorded on every
  decision so a changed card is a visible change in the evidence rather than
  a silent one.**

  The revision is `sha256:<lowercase hex>` of the file's bytes. A hash, not a
  path and not an mtime: ADR-0023's pin rule reads the same way for a model
  revision, and for the same reason — two deployments claiming the same card
  must be claiming the same text, and a card edited in place must stop
  matching the decisions taken before the edit.

  ## Why `:persistent_term`

  `load/1` runs inside `Ixway.Gateway.Intent.from_config!/1`, which is boot
  and `Ixway.Gateway.Registry.reload/0` — never a request. `fetch/1` runs
  inside `rank/3`, which is every request, and reading a file there would be
  disk I/O on the hot path. So the loaded pair is parked in
  `:persistent_term` at load and read from there afterwards, the same posture
  `Ixway.Gateway.InternalAuth` takes with its per-boot token. The write is
  skipped when the value is unchanged, so an `Ixway.Gateway.Registry.reload/0`
  that did not touch the files costs no global GC.

  A `fetch/1` miss is not a file read. It means no intent load ever put this
  path there, which is a state a configured intent cannot reach — so the
  strategy records it as a fallback reason and ranks declared order, rather
  than reaching for the disk to find out.
  """

  @type t :: %{text: String.t(), revision: String.t(), path: String.t()}

  @doc """
  Reads `path`, hashes it, and parks it for `fetch/1` under `path` as given.

  A relative `path` the working directory does not have is read from this
  application's own directory instead. A saved topology names the shipped
  pair as `priv/routing/classifier/…`, which is the repo root in a checkout
  and `lib/ixway-<vsn>/` in a release, whose working directory is neither.

  `{:error, message}` — a sentence, ready for `validate_opts/1` to return —
  when the file is missing, unreadable, or empty. Empty counts: a card with
  no text in it is a misconfiguration that would otherwise forecast happily
  against nothing.
  """
  @spec load(path :: term()) :: {:ok, t()} | {:error, String.t()}
  def load(path) when is_binary(path) and path != "" do
    case read(path) do
      {:ok, ""} ->
        {:error, "#{path} is empty"}

      {:ok, text} ->
        loaded = %{text: text, revision: revision(text), path: path}
        put(path, loaded)
        {:ok, loaded}

      {:error, _message} = error ->
        error
    end
  end

  def load(other), do: {:error, "expected a non-empty path string, got #{inspect(other)}"}

  @doc "The loaded document for `path`, or `:error` if no intent load ever put one there."
  @spec fetch(path :: String.t()) :: {:ok, t()} | :error
  def fetch(path) when is_binary(path) do
    case :persistent_term.get(key(path), :none) do
      :none -> :error
      loaded -> {:ok, loaded}
    end
  end

  @doc "`sha256:<hex>` of some bytes — the revision recorded on every decision."
  @spec revision(text :: binary()) :: String.t()
  def revision(text) when is_binary(text),
    do: "sha256:" <> Base.encode16(:crypto.hash(:sha256, text), case: :lower)

  @doc "Forgets a loaded document. For tests; nothing in the running system unloads one."
  @spec forget(path :: String.t()) :: :ok
  def forget(path) when is_binary(path) do
    :persistent_term.erase(key(path))
    :ok
  end

  @doc "The shipped starting prompt and card, as paths under this build's `priv`."
  @spec shipped(:prompt | :card) :: String.t()
  def shipped(:prompt), do: shipped_path("prompt.md")
  def shipped(:card), do: shipped_path("card.md")

  defp shipped_path(basename),
    do: :ixway |> :code.priv_dir() |> Path.join("routing/classifier/#{basename}")

  @doc """
  The file `load/1` reads for `path`: `path` itself, unless it is relative
  and the working directory lacks it, in which case the same path under this
  application's own directory. Readiness checks this, so it and a load agree.
  """
  @spec resolve(path :: String.t()) :: String.t()
  # sobelow_skip ["Traversal.FileModule"]
  def resolve(path) when is_binary(path) do
    if Path.type(path) == :relative and not File.exists?(path),
      do: Path.join(Application.app_dir(:ixway), path),
      else: path
  end

  # `path` is `prompt_file`/`card_file` off the operator's own intent
  # configuration, read at intent load — boot and `Registry.reload/0`, never a
  # request, and never from anything a client sent. A traversal here would be
  # an operator reading their own filesystem, which is what configuring a
  # prompt file is. Same posture as the bench harness's own path options.
  # sobelow_skip ["Traversal.FileModule"]
  defp read(path) do
    resolved = resolve(path)

    case File.read(resolved) do
      {:error, reason} when resolved == path ->
        {:error, "cannot read #{path}: #{:file.format_error(reason)}"}

      {:error, reason} ->
        {:error,
         "cannot read #{path} from the working directory or at #{resolved}: " <>
           "#{:file.format_error(reason)}"}

      read ->
        read
    end
  end

  # Only on a change: `:persistent_term.put/2` of an identical term still
  # costs a global GC, and `Registry.reload/0` is not rare.
  defp put(path, loaded) do
    if :persistent_term.get(key(path), :none) != loaded do
      :persistent_term.put(key(path), loaded)
    end

    :ok
  end

  defp key(path), do: {__MODULE__, path}
end
