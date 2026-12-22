defmodule IxwayWeb.ErrorEnvelope do
  @moduledoc """
  The one error body ixway's own JSON surfaces answer with (ADR-0136).

      {"error": {"type": "invalid_request",
                 "message": "Fix these fields and send the request again: name can't be blank.",
                 "details": {"fields": {"name": ["can't be blank"]}}}}

  - `type` is a stable snake_case code. It is what a program branches on, and
    it does not change once published.
  - `message` is a sentence written for the person reading it: it says what
    was refused and what to do about it. It may gain detail between releases,
    so nothing should parse it.
  - `details` is optional structured context — `fields` for per-field
    validation (always a list of messages per field), `problems` for a query
    spec, the setting `key` a refusal concerns. It is omitted when there is
    none.

  ## The status follows the type

  Every type answers under exactly one HTTP status, and `statuses/0` is that
  table (ADR-0136, amended 2026-09-26). `reply/4` looks the status up, so a
  call site says *what* went wrong and never picks the code it is sent under.
  Before the amendment each site kept the status it had always answered
  with, and the same type drifted apart: `not_found` was a 404 on the admin
  API and a 422 on Codex accounts, and `disabled` a 403 on batches and a 503
  on the query surface.

  The statuses are the standard ones. 401 is a missing or unrecognised
  credential and 403 a recognised one that may not do this; 404 names
  nothing; 409 is a request that is fine but conflicts with the state it
  found (read it again, then retry); 413 is too large; 429 is too many, or
  too many at once, and retries after `retry-after`; 503 is turned off or
  temporarily unavailable. A request body splits across two types:
  `malformed_request` (400) is one that could not be read — not JSON, not an
  object, not decompressible or decodable, or matching no action clause's
  top-level shape — and `invalid_request` (422) is one that was read and
  failed the endpoint's own validation, with `details.fields` naming each
  field when there are some.

  A type is added to the table before anything answers with it: `status/1`
  raises on one it does not know. A surface that passes a domain reason
  through as the type — billing, Codex accounts, route economics, batches —
  asks `known_type/2`, which falls back to the surface's own generic type
  for a reason the table does not name.

  One path runs the other way: an error that arrives *as* a status, such as
  an exception Phoenix rendered or the sanitized 500. `type_for_status/1`
  names it, and every status it names is the status that type is answered
  under. A status outside the table takes `client_error` or `server_error`,
  the two types with no fixed status, and so the two `reply/4` refuses.

  ## Which surfaces

  Everything ixway originates on its own API: `/api/admin/*`,
  `/api/telemetry/*`, the OTLP receiver at `/v1/traces`, `/v1/ixway/*`,
  `/v1/systemone`, the retrieval channel at `/mcp`, and the machine-client
  error boundary above them (`IxwayWeb.MachineApi.error_body/3`).

  **Not** the provider dialects. `/v1/messages`, `/v1/chat/completions`,
  `/v1/responses`, `/v1/completions`, `/v1/models` and `count_tokens` answer
  in the shape of the vendor the client speaks, because Claude Code, Codex and
  every vendor SDK parse those bodies with their own error classes, and a
  gateway that answered them in its own shape would break the client it
  proxies for. `IxwayWeb.MachineApi.dialect?/1` is the one place that decides
  which side of that line a path is on.
  """

  import Plug.Conn

  alias IxwayWeb.ChangesetErrors
  alias Plug.Conn.Status

  @typedoc "A snake_case code; an atom is written as its name."
  @type code :: atom() | String.t()

  @typedoc "Structured context beside the message, omitted when empty."
  @type details :: map() | nil

  @typedoc "The encoded body, string-keyed as it reaches the wire."
  @type t :: %{String.t() => %{String.t() => term()}}

  @typedoc "An HTTP error status."
  @type error_status :: 400..599

  # The table, grouped by status for reading. The first type in each group is
  # the one an error takes when all that is known about it is that status
  # (`type_for_status/1`); the rest are what a surface names more precisely.
  # A type appears once, so it has one status — checked below, at compile
  # time, because a duplicate would otherwise be silently resolved by
  # whichever group came last.
  @table [
    {400, ~w(malformed_request)},
    {401, ~w(unauthorized)},
    {403,
     ~w(forbidden managed_pricing managed_setting managed_secret managed_operation externally_managed profile_forbidden native_batch_not_allowed independent_approval_required)},
    {404, ~w(not_found unknown_operation unknown_setting unknown_incarnation)},
    {405, ~w(method_not_allowed)},
    {406, ~w(not_acceptable)},
    {408, ~w(request_timeout)},
    {409,
     ~w(conflict in_use not_cancellable idempotency_conflict environment_locked) ++
       ~w(stale_revision stale_version invalid_transition already_approved) ++
       ~w(approval_authority_changed already_fenced stale_fence) ++
       ~w(account_already_imported account_limit reimport_required fresh_login_required contributor_inactive contribution_withdrawn) ++
       ~w(invalid_quote quote_scope_changed stale_quote cost_cap_exceeded bound_unavailable) ++
       ~w(paid_preflight_not_supported)},
    {413, ~w(payload_too_large body_too_large document_too_large)},
    {414, ~w(uri_too_long)},
    {415, ~w(unsupported_media_type)},
    {422,
     ~w(invalid_request invalid_value invalid_params confirmation_required invalid_spec) ++
       ~w(credential_policy_exceeded invalid_scope invalid_document invalid_tariff) ++
       ~w(retired_document_kind invalid_datetime invalid_statement_period) ++
       ~w(unqualified_pricing invalid_codex_import invalid_contributor account_identity_changed invalid_action) ++
       ~w(invalid_account_policy invalid_policy invalid_or_stale_observation) ++
       ~w(identity_and_observation_required external_fence_required invalid_advice_request) ++
       ~w(no_model no_route cost_ceiling intent_constraints)},
    {429, ~w(rate_limit_error busy queue_full capacity budget_exhausted)},
    {500, ~w(api_error)},
    {502, ~w(upstream_unavailable query_failed)},
    {503,
     ~w(unavailable encryption_key_unavailable disabled all_cooled node_saturated observe_backlog)},
    {504, ~w(timeout)}
  ]

  @statuses for {status, types} <- @table, type <- types, into: %{}, do: {type, status}
  @status_types for {status, [type | _more]} <- @table, into: %{}, do: {status, type}

  all_types = Enum.flat_map(@table, &elem(&1, 1))

  case all_types -- Enum.uniq(all_types) do
    [] ->
      :ok

    duplicated ->
      raise ArgumentError,
            "error types listed under two statuses: #{Enum.join(Enum.uniq(duplicated), ", ")}"
  end

  @doc """
  The envelope for one error.

      iex> IxwayWeb.ErrorEnvelope.body(:not_found, "No key named ci-runner.")
      %{"error" => %{"type" => "not_found", "message" => "No key named ci-runner."}}

      iex> IxwayWeb.ErrorEnvelope.body("conflict", "Reload and retry.", %{"revision" => 4})
      %{
        "error" => %{
          "type" => "conflict",
          "message" => "Reload and retry.",
          "details" => %{"revision" => 4}
        }
      }

  It carries no status. A surface answers through `reply/4`, which sends the
  type's own; building a body by hand and sending it under another status is
  the drift this module exists to stop.
  """
  @spec body(type :: code(), message :: String.t(), details :: details()) :: t()
  def body(type, message, details \\ nil) when is_binary(message) do
    error = %{"type" => code(type), "message" => message}

    if details in [nil, %{}],
      do: %{"error" => error},
      else: %{"error" => Map.put(error, "details", details)}
  end

  @doc """
  Sends the envelope as `application/json`, under the status its type has in
  `statuses/0`.

  Raises `ArgumentError` for a type the table does not name: publish it there
  first. Does not halt: a controller has no use for it, and a plug that
  answers pipes `Plug.Conn.halt/1` itself.
  """
  @spec reply(
          conn :: Plug.Conn.t(),
          type :: code(),
          message :: String.t(),
          details :: details()
        ) :: Plug.Conn.t()
  def reply(%Plug.Conn{} = conn, type, message, details \\ nil) do
    body = body(type, message, details)

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status(type), Jason.encode!(body))
  end

  @doc """
  Every published type and the one status it is answered under.

      iex> IxwayWeb.ErrorEnvelope.statuses()["not_found"]
      404

      iex> IxwayWeb.ErrorEnvelope.statuses()["disabled"]
      503
  """
  @spec statuses() :: %{String.t() => error_status()}
  def statuses, do: @statuses

  @doc """
  The status a type is answered under.

      iex> IxwayWeb.ErrorEnvelope.status(:in_use)
      409

      iex> IxwayWeb.ErrorEnvelope.status("malformed_request")
      400

  Raises `ArgumentError` for a type the table does not name, including the
  two status-only fallbacks, `client_error` and `server_error`.
  """
  @spec status(type :: code()) :: error_status()
  def status(type) do
    case Map.fetch(@statuses, code(type)) do
      {:ok, status} ->
        status

      :error ->
        raise ArgumentError,
              "#{inspect(type)} is not a published error type. Add it to the table in " <>
                "IxwayWeb.ErrorEnvelope, under the status it means, before answering with it."
    end
  end

  @doc """
  Whether `type` is a published error type.

      iex> IxwayWeb.ErrorEnvelope.known?(:queue_full)
      true

      iex> IxwayWeb.ErrorEnvelope.known?(:something_new)
      false
  """
  @spec known?(type :: term()) :: boolean()
  def known?(type) when is_atom(type), do: Map.has_key?(@statuses, Atom.to_string(type))
  def known?(type) when is_binary(type), do: Map.has_key?(@statuses, type)
  def known?(_type), do: false

  @doc """
  `reason` as the type when it is published, or `fallback` when it is not.

  For a surface that passes a domain module's reason straight through as the
  type: a reason the table does not name answers as the surface's generic
  type rather than raising out of `reply/4` on a client's request.

      iex> IxwayWeb.ErrorEnvelope.known_type(:stale_revision, :invalid_document)
      :stale_revision

      iex> IxwayWeb.ErrorEnvelope.known_type({:bad_row, 3}, :invalid_document)
      :invalid_document
  """
  @spec known_type(reason :: term(), fallback :: code()) :: code()
  def known_type(reason, fallback) do
    if known?(reason), do: reason, else: fallback
  end

  @doc """
  A `422 invalid_request` naming every field that failed.

  Takes a changeset — whose messages arrive interpolated through
  `IxwayWeb.ChangesetErrors` — or a map of field to message(s), the shape
  the feedback and annotation validators build. Either way `details.fields`
  holds a *list* of messages per field, so a client reads one shape, and the
  message repeats them as a sentence a person can fix the request from.
  """
  @spec invalid(conn :: Plug.Conn.t(), errors :: Ecto.Changeset.t() | map()) :: Plug.Conn.t()
  def invalid(conn, %Ecto.Changeset{} = changeset),
    do: invalid(conn, ChangesetErrors.to_map(changeset))

  def invalid(conn, errors) when is_map(errors) do
    fields = fields(errors)
    reply(conn, :invalid_request, fields_message(fields), %{"fields" => fields})
  end

  @doc """
  Field errors as `details.fields` holds them: string keys, and a list of
  messages under each, however the validator spelled one.

      iex> IxwayWeb.ErrorEnvelope.fields(%{"label" => "is too long", name: ["can't be blank"]})
      %{"label" => ["is too long"], "name" => ["can't be blank"]}
  """
  @spec fields(errors :: map()) :: %{String.t() => [String.t()] | map()}
  def fields(errors) when is_map(errors) do
    Map.new(errors, fn
      {field, messages} when is_list(messages) -> {to_string(field), messages}
      {field, %{} = nested} -> {to_string(field), nested}
      {field, message} -> {to_string(field), [to_string(message)]}
    end)
  end

  @doc """
  One sentence naming every field and what is wrong with it, in field order.

      iex> IxwayWeb.ErrorEnvelope.fields_message(%{"name" => ["can't be blank"], "budget_usd" => ["must be greater than 0"]})
      "Fix these fields and send the request again: budget_usd must be greater than 0; name can't be blank."
  """
  @spec fields_message(fields :: map()) :: String.t()
  def fields_message(fields) when is_map(fields) do
    problems =
      fields
      |> Enum.sort_by(fn {field, _} -> to_string(field) end)
      |> Enum.flat_map(&field_problems/1)

    case problems do
      [] -> "Some fields are invalid; details.fields names them."
      problems -> "Fix these fields and send the request again: #{Enum.join(problems, "; ")}."
    end
  end

  defp field_problems({field, messages}) when is_list(messages),
    do: for(message <- messages, is_binary(message), do: "#{field} #{message}")

  defp field_problems({field, _nested}), do: ["#{field} has invalid entries"]

  @status_messages %{
    400 =>
      "The request could not be read. Send a JSON object with the fields this endpoint documents.",
    401 => "Missing or invalid credentials for this endpoint.",
    403 => "These credentials are not allowed to do this.",
    404 => "Nothing is served at this address. Check the path against the API reference.",
    405 =>
      "This endpoint does not accept that method. Check the API reference for the one it takes.",
    406 => "This endpoint answers only JSON. Send Accept: application/json, or omit the header.",
    408 => "The request body did not arrive in time. Send it again.",
    409 => "The request conflicts with the current state. Read the resource again, then retry.",
    413 => "The request body is too large for this endpoint.",
    414 =>
      "The request address or its query string is too long. Send the parameters in the body.",
    415 => "This endpoint does not accept that content type.",
    422 =>
      "The request was understood but cannot be applied. Check its fields and send it again.",
    429 => "Too many requests. Wait for the interval in the retry-after header, then retry.",
    502 => "An upstream ixway depends on did not answer. Retry shortly.",
    503 => "This endpoint is temporarily unavailable. Retry shortly.",
    504 => "The request took too long and was stopped. Narrow it, or retry later."
  }

  @doc """
  The type an error takes when all that is known about it is its status — an
  exception Phoenix rendered, or the sanitized 500.

  Every status it names is the status that type is answered under, so
  `status(type_for_status(s)) == s` for each of them. A status outside the
  table takes `client_error` or `server_error`, which have no fixed status.

      iex> IxwayWeb.ErrorEnvelope.type_for_status(:not_found)
      "not_found"

      iex> IxwayWeb.ErrorEnvelope.type_for_status(400)
      "malformed_request"

      iex> IxwayWeb.ErrorEnvelope.type_for_status(418)
      "client_error"
  """
  @spec type_for_status(status :: Plug.Conn.status()) :: String.t()
  def type_for_status(status) do
    code = Status.code(status)
    Map.get(@status_types, code, if(code in 400..499, do: "client_error", else: "server_error"))
  end

  @doc """
  A sentence for a status, for the same case: nothing more specific is known.
  """
  @spec message_for_status(status :: Plug.Conn.status()) :: String.t()
  def message_for_status(status) do
    code = Status.code(status)

    Map.get_lazy(@status_messages, code, fn ->
      if code in 400..499,
        do: "The request was refused. Check it against the API reference and send it again.",
        else:
          "Something went wrong inside ixway. Retry, and if it keeps failing, check the ixway server log."
    end)
  end

  defp code(type) when is_atom(type) and not is_nil(type), do: Atom.to_string(type)
  defp code(type) when is_binary(type), do: type
end
