defmodule Ixway.Gateway.Qualification.ContractTest do
  use ExUnit.Case, async: true
  alias Ixway.Gateway.Qualification.Contract
  alias Ixway.Gateway.RequestFacts

  test "only the supported physical-admission protocol is accepted" do
    assert Contract.admission_exclusion(1) == nil

    for version <- [0, 2, nil, "1"],
        do: assert(Contract.admission_exclusion(version) == :resource_contract_unavailable)
  end

  defp fixture do
    body = %{
      "model" => "ixway/helper",
      "max_tokens" => 32,
      "messages" => [%{"role" => "user", "content" => "Return four."}]
    }

    hash = Contract.request_digest(body)

    payload = %{
      "version" => 1,
      "entrypoint" => "ixway/helper",
      "cohort" => "literal-helper-v1",
      "matcher" => "closed_tool_history_sha256_v1",
      "request_digests" => [hash],
      "request_treatments" => %{hash => Contract.forwarded_digest(Jason.encode!(body))},
      "deployment_fingerprint" => String.duplicate("a", 64),
      "treatment_fingerprint" => String.duplicate("b", 64),
      "protocol_headers_fingerprint" => Contract.digest([]),
      "dialects" => ["anthropic"],
      "residency" => "local_only",
      "max_request_bytes" => 2_048,
      "max_output_tokens" => 32,
      "context_tokens" => 4_096,
      "template_reserve_tokens" => 512,
      "resource_key" => "resource:fixture",
      "backend" => "fixture",
      "model" => "tiny",
      "assurance_basis" => "immutable_deployment",
      "assurance_ref" => "fixture:owner-assertion",
      "evidence_ref" => "fixture:independent-checks",
      "subject" => "local_model"
    }

    request = %{
      body: body,
      model: body["model"],
      kind: :chat,
      dialect: :anthropic,
      input_bytes: byte_size(Jason.encode!(body)),
      facts: RequestFacts.project(body)
    }

    {payload, request}
  end

  test "only complete matching workflow requests fit the approved envelope" do
    {grant, request} = fixture()
    assert :ok = Contract.validate(grant)
    assert nil == Contract.request_exclusion(grant, request)

    changed =
      put_in(request.body["messages"], [%{"role" => "user", "content" => "A different task"}])

    assert :task_not_matched == Contract.request_exclusion(grant, changed)
    assert :entrypoint_mismatch == Contract.request_exclusion(grant, %{request | model: "tiny"})

    assert :request_envelope ==
             Contract.request_exclusion(grant, %{request | input_bytes: 10_000})

    assert :context_envelope ==
             Contract.request_exclusion(Map.put(grant, "context_tokens", 100), request)

    assert :output_envelope ==
             Contract.request_exclusion(grant, put_in(request.facts.max_output_tokens, nil))

    assert :unqualified_protocol ==
             Contract.request_exclusion(grant, %{request | kind: :count_tokens})
  end

  test "unknown facts and opaque replay history never inherit an earlier task match" do
    {grant, request} = fixture()

    assert :request_facts_unknown ==
             Contract.request_exclusion(grant, put_in(request.facts.status, :truncated))

    for body <- [
          Map.put(request.body, "previous_response_id", "resp-owner-b"),
          Map.put(request.body, "messages", [
            %{
              "role" => "assistant",
              "content" => [
                %{"type" => "thinking", "signature" => "owner-b", "thinking" => "opaque"}
              ]
            }
          ])
        ] do
      facts = RequestFacts.project(body)

      assert :continuation_owner_required ==
               Contract.request_exclusion(grant, %{request | body: body, facts: facts})
    end
  end

  test "protocol switches and parallel generations require their own qualification" do
    {grant, request} = fixture()
    changed = Map.put(request, :protocol_headers, [{"anthropic-beta", "different-treatment"}])
    assert :protocol_headers_changed == Contract.request_exclusion(grant, changed)

    assert :unqualified_generation_controls ==
             Contract.request_exclusion(grant, put_in(request.body["n"], 2))

    assert :context_envelope ==
             Contract.request_exclusion(grant, put_in(request.facts.context_limit, 8192))
  end

  test "grant construction rejects incomplete treatment evidence and cloud-rescue subjects" do
    {grant, _request} = fixture()
    assert {:error, :invalid_grant} = Contract.validate(Map.delete(grant, "request_treatments"))

    assert {:error, :invalid_grant} =
             Contract.validate(Map.put(grant, "subject", "local_plus_rescue"))

    assert {:error, :invalid_grant} =
             Contract.validate(Map.put(grant, "request_digests", List.duplicate("x", 129)))
  end
end
