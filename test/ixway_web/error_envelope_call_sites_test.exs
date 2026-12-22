defmodule IxwayWeb.ErrorEnvelopeCallSitesTest do
  @moduledoc """
  Every envelope ixway sends goes out under its type's status (ADR-0136,
  amended 2026-09-26), checked at the source rather than request by request.

  `IxwayWeb.ErrorEnvelope.reply/4` takes no status, so a call site cannot
  pick one. Two ways around that remain, and this test reads every call in
  `lib/` for both:

  - the old five-argument shape, `reply(conn, :not_found, :not_found, "…")`,
    still compiles — as a *four*-argument call whose type is the status atom
    and whose message is the type — so a `reply` whose type is not a
    published literal, or whose message is an atom or a number, is refused;
  - a site can build the body with `body/3` and send it under any status it
    likes, so `body/3` may be called only from the sites listed in
    `@exceptions`, each with its reason.
  """

  use ExUnit.Case, async: true

  alias IxwayWeb.ErrorEnvelope

  # The sites allowed to build an envelope without `reply/4`. Each starts from
  # a status something else already chose and types it with
  # `ErrorEnvelope.type_for_status/1`, whose round trip — the type it names
  # is answered under that same status — ErrorEnvelopeTest checks. A new
  # entry needs a reason as good as these.
  @exceptions %{
    "lib/ixway_web/machine_api.ex" =>
      "error_body/3 answers the status its caller was handed: the sanitized boundary's 500, " <>
        "or the one Phoenix chose for an exception",
    "lib/ixway_web/controllers/error_json.ex" =>
      "Phoenix chose the status from the exception before rendering; this is the no-conn case",
    "lib/ixway_web/mcp/transport.ex" =>
      "Phantom has already chosen to send a refusal; a before_send callback rewrites it to the " <>
        "rate_limit_error envelope under status(:rate_limit_error), since it cannot reply/4"
  }

  setup_all do
    # The AST matcher below requires an alias ending in the literal ErrorEnvelope.
    # Avoid parsing unrelated source, and share one traversal between both checks.
    sites =
      for path <- Path.wildcard("lib/**/*.ex"),
          source = File.read!(path),
          String.contains?(source, "ErrorEnvelope"),
          {fun, line, args} <- calls(source),
          do: {fun, path, line, args}

    {:ok, sites: sites}
  end

  test "every reply/4 in lib names a published type and a message, never a status", %{
    sites: sites
  } do
    replies = for {:reply, path, line, args} <- sites, do: {path, line, args}

    # A scan that silently matched nothing would pass for the wrong reason.
    assert length(replies) > 40

    problems =
      for {path, line, args} <- replies,
          problem <- reply_problems(args),
          do: "#{path}:#{line}: #{problem}"

    assert problems == []
  end

  test "only the listed status-first sites build an envelope without reply/4", %{sites: sites} do
    builders = for {:body, path, _line, _args} <- sites, into: MapSet.new(), do: path

    # Equality also catches an exception that has outlived its caller.
    assert builders == MapSet.new(Map.keys(@exceptions))
  end

  test "the scan catches the shapes it exists to catch" do
    old_shape = ~S[ErrorEnvelope.reply(conn, :not_found, :not_found, "No key.")]
    piped = ~S[conn |> put_resp_header("x", "y") |> ErrorEnvelope.reply(409, :in_use, "Busy.")]
    unpublished = ~S[IxwayWeb.ErrorEnvelope.reply(conn, :brand_new, "Refused.")]
    fine = ~S[conn |> ErrorEnvelope.reply(:in_use, "Busy.", %{"key" => k})]
    dynamic = ~S[ErrorEnvelope.reply(conn, ErrorEnvelope.known_type(reason, :conflict), msg)]

    assert [{:reply, 1, args}] = calls(old_shape)
    assert ["the message is :not_found" <> _] = reply_problems(args)

    assert [{:reply, 1, args}] = calls(piped)

    assert ["the type is the status 409" <> _, "the message is :in_use" <> _] =
             reply_problems(args)

    assert [{:reply, 1, args}] = calls(unpublished)
    assert ["the type :brand_new" <> _] = reply_problems(args)

    assert [{:reply, 1, args}] = calls(fine)
    assert reply_problems(args) == []

    assert [{:reply, 1, args}] = calls(dynamic)
    assert reply_problems(args) == []
  end

  defp reply_problems([_conn, type, message | _details] = args) when length(args) in 3..4,
    do: type_problems(type) ++ message_problems(message)

  defp reply_problems(args), do: ["reply/#{length(args)} is not a reply/4 call"]

  defp type_problems(status) when is_integer(status),
    do: ["the type is the status #{status}; reply/4 derives the status from the type"]

  defp type_problems(type) when is_atom(type) or is_binary(type) do
    if ErrorEnvelope.known?(type),
      do: [],
      else: ["the type #{inspect(type)} is not in ErrorEnvelope's table"]
  end

  # A variable or a call: the type is chosen at runtime, and `status/1` raises
  # on one the table does not name.
  defp type_problems(_expression), do: []

  defp message_problems(message) when is_atom(message) or is_integer(message),
    do: [
      "the message is #{inspect(message)}, so this reads as the old " <>
        "reply(conn, status, type, message)"
    ]

  defp message_problems(_message), do: []

  # `{fun, line, args}` for each `ErrorEnvelope.<fun>(…)` in `source`, aliased or
  # fully qualified, with a piped-in first argument put back in place.
  defp calls(source) do
    {_ast, found} =
      source
      |> Code.string_to_quoted!()
      |> Macro.prewalk(&unpipe/1)
      |> Macro.prewalk([], fn
        {{:., _, [{:__aliases__, _, aliases}, fun]}, meta, args} = node, found
        when fun in [:reply, :body] and is_list(args) ->
          if List.last(aliases) == :ErrorEnvelope,
            do: {node, [{fun, meta[:line], args} | found]},
            else: {node, found}

        node, found ->
          {node, found}
      end)

    Enum.reverse(found)
  end

  defp unpipe({:|>, _meta, [left, right]} = node) do
    Macro.pipe(left, right, 0)
  rescue
    ArgumentError -> node
  end

  defp unpipe(node), do: node
end
