defmodule IxwayWeb.CredentialPolicyTest do
  use ExUnit.Case, async: true

  alias IxwayWeb.CredentialPolicy

  doctest CredentialPolicy

  test "names every crossed ceiling with what was asked and what is allowed" do
    message =
      CredentialPolicy.message([
        %{
          field: :expires_at,
          problem: :exceeds,
          requested: ~U[2027-12-02 20:25:59Z],
          ceiling: ~U[2026-12-03 20:25:00Z],
          max_days: 30
        },
        %{field: :rpm_limit, problem: :exceeds, requested: "1000", ceiling: 60},
        %{field: :tpm_limit, problem: :exceeds, requested: "10000000", ceiling: 100_000},
        %{field: :budget_usd, problem: :exceeds, requested: "9", ceiling: Decimal.new("5.00")},
        %{field: :budget_window, problem: :exceeds, requested: "monthly", ceiling: "daily"},
        %{field: :allowed_intents, problem: :exceeds, requested: ["frontier"], ceiling: ["cheap"]}
      ])

    assert message =~
             "expiry 2027-12-02 20:25 UTC is after the latest allowed, 2026-12-03 20:25 UTC (at most 30 days after issuance)"

    assert message =~ "requests per minute is 1,000, above the project ceiling of 60"
    assert message =~ "tokens per minute is 10,000,000, above the project ceiling of 100,000"
    assert message =~ "budget is $9.00, above the project ceiling of $5.00"

    assert message =~
             "budget window must be daily to match the project's budget ceiling, not monthly"

    assert message =~ "intents frontier are outside the project's allowed set (cheap)"
    assert message =~ "Lower them, or have an organization admin raise the ceiling"
  end

  test "says why an expiry is refused when it is not a ceiling" do
    assert CredentialPolicy.message([
             %{field: :expires_at, problem: :past, requested: ~U[2026-01-01 00:00:00Z]}
           ]) =~ "expiry 2026-01-01 00:00 UTC is in the past"

    assert CredentialPolicy.message([
             %{field: :expires_at, problem: :invalid, requested: "soon"}
           ]) =~ ~s(expiry "soon" is not a date and time)
  end

  test "details encode as JSON with the requested value and ceiling" do
    details =
      CredentialPolicy.details([
        %{field: :rpm_limit, problem: :exceeds, requested: "1000", ceiling: 60}
      ])

    assert %{
             "violations" => [
               %{
                 "field" => "rpm_limit",
                 "problem" => "exceeds",
                 "requested" => "1000",
                 "ceiling" => 60
               }
             ]
           } = details |> Jason.encode!() |> Jason.decode!()
  end
end
