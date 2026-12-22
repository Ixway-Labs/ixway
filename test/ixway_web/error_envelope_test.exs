defmodule IxwayWeb.ErrorEnvelopeTest do
  @moduledoc """
  The one error body ixway's own surfaces answer with (ADR-0136): a stable
  snake_case `type`, a sentence a person can act on, optional `details` —
  and, since the 2026-09-26 amendment, the one HTTP status that type has.
  """

  use ExUnit.Case, async: true

  import Plug.Conn
  import Plug.Test

  alias IxwayWeb.ErrorEnvelope

  doctest IxwayWeb.ErrorEnvelope

  defp decoded(conn), do: Jason.decode!(conn.resp_body)

  describe "body/3" do
    test "omits details when there are none, including an empty map" do
      assert ErrorEnvelope.body(:conflict, "Read it again.", %{}) ==
               %{"error" => %{"type" => "conflict", "message" => "Read it again."}}
    end

    test "refuses a missing message rather than sending a type alone" do
      # A bare type is the shape this envelope replaces: a code with nothing a
      # person could act on. The nil arrives the way it would at runtime — a
      # decoded JSON null — so the compiler's type check does not flag the
      # deliberately bad call and fail `mix test --warnings-as-errors`.
      missing_message = Jason.decode!("null")

      assert_raise FunctionClauseError, fn ->
        ErrorEnvelope.body(:not_found, missing_message)
      end
    end
  end

  describe "reply/4" do
    test "sends the envelope as JSON under its type's status, without halting" do
      conn = conn(:get, "/api/admin/keys") |> ErrorEnvelope.reply(:in_use, "Detach it first.")

      assert conn.status == 409
      assert get_resp_header(conn, "content-type") == ["application/json; charset=utf-8"]
      assert decoded(conn) == %{"error" => %{"type" => "in_use", "message" => "Detach it first."}}
      refute conn.halted
    end

    test "every published type is sent under the status the table gives it" do
      for {type, status} <- ErrorEnvelope.statuses() do
        conn = conn(:get, "/") |> ErrorEnvelope.reply(type, "Refused.")
        assert conn.status == status, "#{type} sent as #{conn.status}, table says #{status}"
        assert decoded(conn)["error"]["type"] == type
      end
    end

    test "refuses a type the table does not publish, rather than guessing a status" do
      assert_raise ArgumentError, ~r/not a published error type/, fn ->
        ErrorEnvelope.reply(conn(:get, "/"), :something_new, "Refused.")
      end

      # The status-only fallbacks have no status of their own either.
      for fallback <- ["client_error", "server_error"] do
        assert_raise ArgumentError, fn -> ErrorEnvelope.status(fallback) end
      end
    end
  end

  describe "the table" do
    test "names the standard status for each kind of refusal" do
      expected = %{
        "malformed_request" => 400,
        "unauthorized" => 401,
        "forbidden" => 403,
        "managed_pricing" => 403,
        "not_found" => 404,
        "unknown_setting" => 404,
        "conflict" => 409,
        "in_use" => 409,
        "invalid_quote" => 409,
        "payload_too_large" => 413,
        "invalid_request" => 422,
        "rate_limit_error" => 429,
        "busy" => 429,
        "queue_full" => 429,
        "api_error" => 500,
        "disabled" => 503,
        "unavailable" => 503,
        "node_saturated" => 503,
        "timeout" => 504
      }

      assert Map.take(ErrorEnvelope.statuses(), Map.keys(expected)) == expected
    end

    test "every entry is a snake_case type under an HTTP error status" do
      assert map_size(ErrorEnvelope.statuses()) > 50

      for {type, status} <- ErrorEnvelope.statuses() do
        assert type =~ ~r/^[a-z][a-z0-9_]*$/, "#{inspect(type)} is not a snake_case code"
        assert status in 400..599, "#{type} → #{status}"
      end
    end

    test "docs/api.md publishes exactly this table" do
      documented =
        for [types, status] <-
              Regex.scan(
                ~r/^\| ((?:`[a-z_]+`(?:, )?)+) \| (\d{3}) \|/m,
                File.read!("docs/api.md"),
                capture: :all_but_first
              ),
            [type] <- Regex.scan(~r/`([a-z_]+)`/, types, capture: :all_but_first),
            do: {type, String.to_integer(status)}

      # A type documented twice would collapse in the map below; count first.
      assert length(documented) == length(Enum.uniq_by(documented, &elem(&1, 0)))
      assert Map.new(documented) == ErrorEnvelope.statuses()
    end

    test "known?/1 and known_type/2 read it, for atoms and strings alike" do
      assert ErrorEnvelope.known?(:not_found)
      assert ErrorEnvelope.known?("not_found")
      refute ErrorEnvelope.known?(:bad_number)
      refute ErrorEnvelope.known?({:ragged_row, 3, 2, 4})
      refute ErrorEnvelope.known?(nil)

      assert ErrorEnvelope.known_type(:already_fenced, :conflict) == :already_fenced
      assert ErrorEnvelope.known_type(:bad_number, :conflict) == :conflict
    end
  end

  describe "invalid/2" do
    test "a changeset becomes a 422 naming every field, messages interpolated" do
      changeset =
        {%{}, %{name: :string, slug: :string}}
        |> Ecto.Changeset.cast(%{name: "toolong"}, [:name, :slug])
        |> Ecto.Changeset.validate_required([:slug])
        |> Ecto.Changeset.validate_length(:name, max: 3)

      conn = conn(:post, "/api/admin/projects") |> ErrorEnvelope.invalid(changeset)

      assert conn.status == 422

      assert %{
               "error" => %{
                 "type" => "invalid_request",
                 "message" => message,
                 "details" => details
               }
             } =
               decoded(conn)

      assert details == %{
               "fields" => %{
                 "name" => ["should be at most 3 character(s)"],
                 "slug" => ["can't be blank"]
               }
             }

      assert message ==
               "Fix these fields and send the request again: " <>
                 "name should be at most 3 character(s); slug can't be blank."
    end

    test "a validator's field map is normalised to the same list-per-field shape" do
      conn =
        conn(:post, "/v1/ixway/feedback")
        |> ErrorEnvelope.invalid(%{"decision_id" => "is required", "outcome" => "must be one"})

      assert decoded(conn)["error"]["details"]["fields"] == %{
               "decision_id" => ["is required"],
               "outcome" => ["must be one"]
             }
    end
  end

  describe "type_for_status/1 and message_for_status/1" do
    test "every status gets a snake_case type and a sentence" do
      for status <- [
            400,
            401,
            403,
            404,
            405,
            406,
            408,
            409,
            413,
            414,
            415,
            418,
            422,
            429,
            500,
            502,
            503,
            504
          ] do
        type = ErrorEnvelope.type_for_status(status)
        message = ErrorEnvelope.message_for_status(status)

        assert type =~ ~r/^[a-z][a-z0-9_]*$/, "#{status} → #{inspect(type)}"
        assert message =~ ~r/^[A-Z].*\.$/, "#{status} → #{inspect(message)}"
      end
    end

    test "names the common ones the way the surfaces do" do
      assert ErrorEnvelope.type_for_status(400) == "malformed_request"
      assert ErrorEnvelope.type_for_status(401) == "unauthorized"
      assert ErrorEnvelope.type_for_status(422) == "invalid_request"
      assert ErrorEnvelope.type_for_status(429) == "rate_limit_error"
      assert ErrorEnvelope.type_for_status(500) == "api_error"
    end

    test "the type it names for a status is answered under that same status" do
      # The status-first path (ErrorJSON, the sanitized boundary) cannot
      # choose the status, so the pairing has to hold in this direction too.
      for status <- 400..599,
          type = ErrorEnvelope.type_for_status(status),
          ErrorEnvelope.known?(type) do
        assert ErrorEnvelope.status(type) == status, "#{status} → #{type}"
      end

      assert ErrorEnvelope.type_for_status(418) == "client_error"
      assert ErrorEnvelope.type_for_status(507) == "server_error"
    end
  end
end
