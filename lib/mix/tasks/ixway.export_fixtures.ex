defmodule Mix.Tasks.Ixway.ExportFixtures do
  @shortdoc "Exports captured sessions as redacted test fixtures"

  @moduledoc """
  Turns real captured traffic in `raw_captures` into a committable fixture
  corpus (docs/architecture.md#observation-and-storage).

  Derivation work — block hashing, the prefix graph, accretion,
  attribution — can only be developed against real harness traffic. Synthetic
  fixtures test our idea of the wire format rather than the format itself, and
  harness wire formats churn between releases. But captures carry the operator's prompts, file
  contents, and shell commands, and this is an OSS repository.

  So export redacts by default. `Ixway.Observe.Redactor` masks every string
  and number except protocol values in positions it recognizes, and keeps byte
  length, content identity across requests, whitespace and field names, which
  is what the derivation code reads. An undecodable body becomes same-length
  filler unless raw export was requested.

  **Review an export before publishing it.** These are kept as captured:

    * tool names and model names;
    * booleans and null, wherever they appear, so `"hiv_positive": true` in a
      tool's input stays;
    * in every schema, a tool's or a structured output's: property and
      definition names that read like field names, in `required` and in a
      `$ref` JSON pointer too, `type`, known `format` names and numeric limits;
    * in a tool's input schema only, `enum` and `const` values;
    * object keys and query parameter names that read like field names, wherever
      they appear. Tool arguments keyed by people or records show those keys, so
      review an export before you publish it;
    * the prefix of an id, such as `toolu_`;
    * numeric fields the protocols define, such as `max_tokens`, `usage` and
      error codes, and a response's `created`, `created_at` and `completed_at`
      times;
    * in the manifest, the request path, query parameter names, model names,
      backend id, session source, statuses, usage and times.

  A name shaped like a credential, a UUID or another opaque identifier is
  masked. That is a judgement by shape and misses some:
  `Ixway.Observe.Redactor.Names` says which.

  After writing, the task prints the `type` values it masked in objects a
  protocol defines. Those are usually words a provider added that
  `Ixway.Observe.Redactor.Positions` doesn't list yet. They come from the
  capture, so they are printed and never saved. Read them before pasting the
  output anywhere.

  Each run redacts under a fresh random key that is never written down, so a
  redacted value cannot be confirmed by redacting a guess. In a stream, a text
  sent in pieces is redacted whole and re-split, so a delta that repeats doesn't
  repeat its filler. That covers Anthropic, Chat Completions, Responses and
  Gemini. In a reply, streamed or not, fields whose name contains `logprob` or
  ends in `token_ids` are emptied. A provider's other token fields, and Gemini
  call arguments that a client asked to have streamed (`partialArgs`), are
  redacted one by one, so a common word repeats its filler; weigh that before
  publishing them.

  Tool arguments from a stream that is damaged or cut short are redacted as text
  and don't parse. The task prints one line that names those files.

  ## Usage

      mix ixway.export_fixtures --session <uuid> --name main-loop
      mix ixway.export_fixtures --list

  ## Options

    * `--session` — session id to export (repeatable)
    * `--name` — directory name for the fixture, used as given, with a single
      `--session`. The default is the session id as the manifest shows it:
      masked, or as captured with `--raw`. The client chose that id, so `--raw`
      requires `--name` unless it is a plain file name
    * `--out` — output root (default `test/support/fixtures/sessions`)
    * `--list` — list candidate sessions with their capture counts and exit
    * `--raw` — **skip redaction.** Local diagnosis only; the result must not
      be committed, and the task says so loudly.

  A directory that already holds an export is refused, because files left from
  an earlier run, possibly a `--raw` one, would sit beside the new manifest.
  Nothing is deleted: move the old directory away or choose another `--name`.
  Two sessions that would share a directory are refused as well, and a session
  without captures stops the run before the first file is written.

  ## What lands on disk

      <out>/<name>/
        manifest.json      ordered exchange metadata — models, usage, timings
        001.request.json   redacted request body
        001.response.sse   redacted response body (`.json` when not streamed)

  `chunk_timings` are deliberately **omitted from redacted exports**. They are
  byte offsets into the original response body, and redaction re-encodes it,
  so carrying them over would ship offsets that silently point at the wrong
  bytes. Timing-sensitive tests use the un-redacted stub fixtures in
  `test/support/fixtures/anthropic_wire/` instead, which carry no operator
  content and need no redaction.
  """

  use Mix.Task

  @requirements ["app.start"]

  import Ecto.Query

  alias Ixway.Observe.{CaptureBody, Redactor}
  alias Ixway.Observe.Redactor.{MaskedTypes, Names}
  alias Ixway.Repo
  alias Ixway.Security.BodyCredentials

  @default_out "test/support/fixtures/sessions"

  @switches [session: :keep, name: :string, out: :string, list: :boolean, raw: :boolean]

  @impl Mix.Task
  def run(argv) do
    {opts, _rest} = OptionParser.parse!(argv, strict: @switches)

    if opts[:list] do
      list_sessions()
    else
      export(opts)
    end
  end

  defp list_sessions do
    rows =
      from(r in "gateway_requests",
        join: c in "raw_captures",
        on: c.gateway_request_id == r.id,
        where: not is_nil(r.session_id) or not is_nil(r.derived_session_id),
        group_by: [r.session_id, r.derived_session_id],
        select: %{
          session_id: r.session_id,
          derived_session_id: type(r.derived_session_id, Ecto.UUID),
          count: count(r.id),
          agents: count(fragment("distinct ?", r.agent_id)),
          # The body's own size, stored beside a chunked body (ADR-0144).
          bytes: sum(coalesce(c.request_bytes, fragment("octet_length(?)", c.request_body))),
          first_seen: min(r.requested_at)
        },
        order_by: [desc: min(r.requested_at)]
      )
      |> Repo.all()

    Mix.shell().info("#{length(rows)} session(s) with captures:\n")

    Enum.each(rows, fn row ->
      Mix.shell().info(
        "  #{row.session_id || row.derived_session_id}" <>
          "#{if row.session_id && row.derived_session_id, do: " (derived #{row.derived_session_id})", else: " (derived)"}" <>
          "  #{String.pad_leading(to_string(row.count), 3)} captures" <>
          "  #{row.agents} subagent(s)" <>
          "  #{div(row.bytes || 0, 1024)} KiB" <>
          "  #{row.first_seen}"
      )
    end)
  end

  defp export(opts) do
    sessions = opts |> Keyword.get_values(:session) |> Enum.uniq()

    if sessions == [] do
      Mix.raise("--session is required (or --list to see what is available)")
    end

    if opts[:name] && length(sessions) > 1 do
      Mix.raise("--name names one directory, so it takes one --session; export them one by one")
    end

    redact? = not Keyword.get(opts, :raw, false)
    key = if redact?, do: Redactor.new_key()
    out = Keyword.get(opts, :out, @default_out)

    targets =
      for session_id <- sessions,
          do: {session_id, Path.join(out, opts[:name] || default_name(session_id, key))}

    # Everything that can refuse the run does so before the first file.
    refuse_shared_directory(targets)
    Enum.each(targets, fn {_session_id, dir} -> refuse_existing_export(dir) end)
    Enum.each(sessions, &require_captures/1)

    unless redact? do
      Mix.shell().error("""

      !! --raw: exporting WITHOUT redaction.
      !! These files carry real prompts, file contents, and commands.
      !! Do not commit them.
      """)
    end

    Enum.each(targets, fn {session_id, dir} -> export_session(session_id, dir, key) end)
  end

  # The client chooses the session id, so an unmasked one can be a path.
  defp default_name(session_id, nil) do
    if session_id =~ ~r/\A[A-Za-z0-9_][A-Za-z0-9._:@+-]{0,199}\z/ do
      session_id
    else
      Mix.raise(
        "--raw needs --name for session #{inspect(session_id)}, because that id can't be used " <>
          "as a directory name"
      )
    end
  end

  defp default_name(session_id, key), do: identify(session_id, key)

  # Two very short ids can be masked alike, and a file system may not tell
  # upper from lower case.
  defp refuse_shared_directory(targets) do
    directories = Enum.map(targets, fn {_session_id, dir} -> String.downcase(dir) end)

    if directories != Enum.uniq(directories) do
      Mix.raise(
        "two sessions would be written to the same directory, so nothing was written. " <>
          "Export them one by one with --name."
      )
    end
  end

  # An earlier run can have written other file names for the same exchanges, or
  # more of them, and a raw one leaves unmasked bodies. Those would then look
  # covered by this run's manifest. A run that stopped early has no manifest,
  # so its bodies count too.
  defp refuse_existing_export(dir) do
    files =
      case File.ls(dir) do
        {:ok, files} -> files
        {:error, :enoent} -> []
        {:error, reason} -> Mix.raise("#{dir} can't be checked for an earlier export: #{reason}")
      end

    if Enum.any?(files, &(&1 == "manifest.json" or &1 =~ ~r/\A[0-9]{3,}\.(?:request|response)\./)) do
      Mix.raise(
        "#{dir} already holds an export. Its files would mix with this one's, so nothing was " <>
          "written. Move or delete that directory yourself, or pass another --name or --out."
      )
    end
  end

  defp export_session(session_id, dir, key) do
    redact? = key != nil
    exchanges = load_exchanges(session_id)
    File.mkdir_p!(dir)

    entries =
      exchanges
      |> Enum.with_index(1)
      |> Enum.map(fn {exchange, seq} -> write_exchange(dir, seq, exchange, key) end)

    # Only an export someone may publish needs the check.
    masked = if redact?, do: Enum.flat_map(exchanges, &masked_types/1), else: []

    manifest = %{
      "session_id" => identify(session_id, key),
      "exchanges" => entries,
      "redacted" => redact?,
      "exported_from" => "raw_captures",
      "note" =>
        if(redact?,
          do:
            "Redacted by Ixway.Observe.Redactor under a discarded per-export key. Strings " <>
              "and numbers are masked unless they are protocol values in a recognized " <>
              "position. Kept as captured: booleans and null; tool and model names; types, " <>
              "formats and numeric limits in schemas; enum and const values in tool input " <>
              "schemas; object keys, query parameter names and a schema's property names, " <>
              "required lists and $ref pointers where they read like field names; id " <>
              "prefixes; usage, error codes and other protocol numbers; the created, " <>
              "created_at and completed_at times in responses; and this manifest's paths, " <>
              "backend ids, session source, statuses and times. These can name people or " <>
              "systems, so review them before publishing. chunk_timings omitted; see the " <>
              "task moduledoc.",
          else: "UNREDACTED — real operator content. Do not commit."
        )
    }

    File.write!(Path.join(dir, "manifest.json"), Jason.encode!(manifest, pretty: true) <> "\n")

    Mix.shell().info(
      "#{dir}: #{length(entries)} exchange(s)#{if redact?, do: "", else: " (RAW)"}"
    )

    if redact?, do: report_unreadable_arguments(exchanges, entries)
    report_masked_types(masked)
  end

  # Without this, nothing explains why a fixture's arguments don't parse.
  defp report_unreadable_arguments(exchanges, entries) do
    files =
      for {%{response_body: body}, entry} <- Enum.zip(exchanges, entries),
          is_binary(body) and sse?(body) and Redactor.unreadable_arguments?(body),
          do: entry["response_file"]

    if files != [] do
      Mix.shell().info(
        "Damaged or cut-off stream, so its tool arguments were masked as text and don't " <>
          "parse: #{Enum.join(files, ", ")}"
      )
    end
  end

  defp masked_types(exchange) do
    request =
      case Jason.decode(exchange.request_body || "null") do
        {:ok, decoded} -> MaskedTypes.request(decoded)
        {:error, _reason} -> []
      end

    request ++ masked_response_types(exchange.response_body)
  end

  defp masked_response_types(nil), do: []

  defp masked_response_types(body) do
    with false <- sse?(body),
         {:ok, decoded} <- Jason.decode(body) do
      MaskedTypes.value(decoded)
    else
      true -> MaskedTypes.sse(body)
      {:error, _reason} -> []
    end
  end

  # For the terminal alone: these are captured values. A `type` can hold prose,
  # or a token, so only what looks like a protocol word is shown and the rest is
  # counted.
  defp report_masked_types([]), do: :ok

  defp report_masked_types(masked) do
    {words, others} =
      Enum.split_with(masked, fn {_path, value} ->
        value =~ ~r/\A[A-Za-z0-9._\/-]{1,64}\z/ and not Names.secret?(value)
      end)

    Mix.shell().info(
      "\nMasked `type` values (shown here only, not in the export). Add the ones a provider " <>
        "defines to Ixway.Observe.Redactor.Positions and export again:"
    )

    words
    |> Enum.frequencies()
    |> Enum.sort()
    |> Enum.each(fn {{path, value}, count} ->
      Mix.shell().info(~s(  #{path}: "#{value}" x#{count}))
    end)

    others
    |> Enum.frequencies_by(fn {path, _value} -> path end)
    |> Enum.sort()
    |> Enum.each(fn {path, count} ->
      Mix.shell().info("  #{path}: #{count} more, not shown because they could be content")
    end)
  end

  # Either identity: the key the client asserted, or the conversation the
  # prefix graph reconstructed. This filtered on the asserted key alone, which
  # made the one corpus derivation most needs impossible to export — a client that
  # sends no header has no asserted key, and the *derived* session is the whole
  # point of the observation plane. `--list` reports both for the same reason.
  defp captures(session_id) do
    from(r in "gateway_requests",
      join: c in "raw_captures",
      on: c.gateway_request_id == r.id,
      where:
        r.session_id == ^session_id or
          r.derived_session_id == type(^cast_uuid(session_id), :binary_id)
    )
  end

  defp require_captures(session_id) do
    unless Repo.exists?(captures(session_id)),
      do: Mix.raise("no captures found for session #{session_id}")
  end

  defp load_exchanges(session_id) do
    from([r, c] in captures(session_id),
      order_by: [asc: r.requested_at],
      select: %{
        session_id: r.session_id,
        agent_id: r.agent_id,
        parent_agent_id: r.parent_agent_id,
        session_source: r.session_source,
        requested_model: r.requested_model,
        resolved_model: r.resolved_model,
        backend_id: r.backend_id,
        ingress_dialect: r.ingress_dialect,
        stream: r.stream,
        status: r.status,
        http_status: r.http_status,
        usage: r.usage,
        interrupted: r.interrupted,
        upstream_request_id: r.upstream_request_id,
        requested_at: r.requested_at,
        first_byte_at: r.first_byte_at,
        completed_at: r.completed_at,
        method: c.method,
        path: c.path,
        request_body: c.request_body,
        request_chunks: c.request_chunks,
        request_sha256: c.request_sha256,
        response_body: c.response_body,
        response_codec: c.response_codec
      }
    )
    |> Repo.all()
    |> with_request_bodies()
  end

  # One read of every chunk the session's captures name (ADR-0144).
  defp with_request_bodies(exchanges) do
    exchanges
    |> Enum.zip(CaptureBody.request_bodies(exchanges))
    |> Enum.map(fn {exchange, body} ->
      # A capture stored before settlement redacted body-carried credentials
      # still holds them, and `Redactor` keeps some names and enum values as
      # they are. Applied under `--raw` too: these are a third party's
      # credentials, not content a diagnosis needs.
      {request, response} =
        BodyCredentials.protect(
          exchange.ingress_dialect,
          body,
          CaptureBody.response_body(exchange)
        )

      exchange
      |> Map.put(:request_body, request)
      |> Map.put(:response_body, response)
      |> Map.drop([:request_chunks, :request_sha256, :response_codec])
    end)
  end

  # A non-UUID argument is an asserted key, and comparing it against a uuid
  # column would raise rather than simply not match. The all-zero uuid is a
  # value no session carries, so it makes that half of the OR inert.
  defp cast_uuid(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> uuid
      :error -> "00000000-0000-0000-0000-000000000000"
    end
  end

  defp write_exchange(dir, seq, exchange, key) do
    prefix = seq |> to_string() |> String.pad_leading(3, "0")

    request = redact_request(exchange.request_body, key)
    {response, response_ext} = redact_response(exchange.response_body, exchange.stream, key)

    request_file = "#{prefix}.request.json"
    File.write!(Path.join(dir, request_file), request)

    response_file =
      if response do
        file = "#{prefix}.response.#{response_ext}"
        File.write!(Path.join(dir, file), response)
        file
      end

    %{
      "seq" => seq,
      "request_file" => request_file,
      "response_file" => response_file,
      "method" => exchange.method,
      "path" => if(key, do: Redactor.path(exchange.path, key), else: exchange.path),
      "agent_id" => identify(exchange.agent_id, key),
      "parent_agent_id" => identify(exchange.parent_agent_id, key),
      "session_source" => exchange.session_source,
      "requested_model" => exchange.requested_model,
      "resolved_model" => exchange.resolved_model,
      "backend_id" => exchange.backend_id,
      "ingress_dialect" => exchange.ingress_dialect,
      "stream" => exchange.stream,
      "status" => exchange.status,
      "http_status" => exchange.http_status,
      # Usage is measurement, never content — and prefix-delta attribution is
      # tested against exactly these numbers, so they are never redacted.
      "usage" => exchange.usage,
      "interrupted" => exchange.interrupted,
      # The absolute timeline, not just the derived durations. The prefix
      # graph's candidate scan is bounded by a ~30-minute idle window,
      # and without this every test has to synthesize a timeline — which would
      # let a test pass against a fiction.
      "requested_at" => exchange.requested_at && NaiveDateTime.to_iso8601(exchange.requested_at),
      "ttft_ms" => elapsed_ms(exchange.requested_at, exchange.first_byte_at),
      "duration_ms" => elapsed_ms(exchange.requested_at, exchange.completed_at)
    }
  end

  defp redact_request(nil, _key), do: "null\n"

  defp redact_request(body, key) do
    case Jason.decode(body) do
      {:ok, decoded} when is_map(decoded) and is_nil(key) ->
        Jason.encode!(decoded, pretty: true) <> "\n"

      _ when is_nil(key) ->
        body

      {:ok, decoded} ->
        Jason.encode!(Redactor.request(decoded, key), pretty: true) <> "\n"

      {:error, _} ->
        # Preserve the exchange even if the body has no recognizable schema.
        Redactor.text(body, key)
    end
  end

  defp redact_response(nil, _stream, _key), do: {nil, nil}

  defp redact_response(body, stream, nil), do: {body, if(stream, do: "sse", else: "json")}

  defp redact_response(body, _stream, key) do
    if sse?(body), do: {Redactor.sse(body, key), "sse"}, else: {redact_json(body, key), "json"}
  end

  # JSON content can contain "data:" anywhere inside a string. Only a field
  # at a line boundary identifies an SSE response.
  defp sse?(body), do: Regex.match?(~r/(?:\A|[\r\n])data:/, body)

  defp redact_json(body, key) do
    case Jason.decode(body) do
      {:ok, decoded} -> Jason.encode!(Redactor.value(decoded, key), pretty: true) <> "\n"
      _ -> Redactor.text(body, key)
    end
  end

  defp identify(nil, _key), do: nil
  defp identify(value, nil), do: value
  defp identify(value, key), do: Redactor.identifier(value, key)

  defp elapsed_ms(_from, nil), do: nil
  defp elapsed_ms(nil, _to), do: nil
  defp elapsed_ms(from, to), do: NaiveDateTime.diff(to, from, :millisecond)
end
